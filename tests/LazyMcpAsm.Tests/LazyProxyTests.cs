using System.Text.Json;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Behavior of <see cref="LazyProxy"/> end to end over pipes: what it answers itself, when it starts
/// and stops the backend, and how it keeps the conversation consistent for the client.
/// </summary>
public sealed class LazyProxyTests
{
    /// <summary>The point of the proxy: a session that only lists tools never starts the server.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task WarmCache_AnswersHandshakeToolListAndPing_WithoutStartingTheBackend()
    {
        await using var harness = new ProxyHarness(warmCache: true);

        var init = await harness.InitializeAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}""");
        var tools = await harness.ReadAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":3,"method":"ping"}""");
        var ping = await harness.ReadAsync();

        Assert.Equal("fake-cached", init.GetProperty("serverInfo").GetProperty("name").GetString());
        Assert.Equal(2, tools.GetProperty("id").GetInt32());
        Assert.Equal("echo", tools.GetProperty("result").GetProperty("tools")[0].GetProperty("name").GetString());
        Assert.Equal(3, ping.GetProperty("id").GetInt32());
        Assert.Empty(harness.Backends.Created);
        Assert.Equal(BackendState.None, harness.Proxy.State);
    }

    /// <summary>A cold cache lets the real server answer the client's own handshake, and remembers it.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task ColdCache_ForwardsTheClientsInitialize_AndRecordsTheAnswers()
    {
        await using var harness = new ProxyHarness();

        var init = await harness.InitializeAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"tools/list"}""");
        var tools = await harness.ReadAsync();

        Assert.Equal("fake", init.GetProperty("serverInfo").GetProperty("name").GetString());
        Assert.Equal(2, tools.GetProperty("id").GetInt32());
        var backend = Assert.Single(harness.Backends.Created);
        await ProxyHarness.EventuallyAsync(() => backend.Received.Count >= 3, "initialize, initialized and tools/list at the backend");
        Assert.Contains("\"id\":1", backend.Received[0]);                        // the client's own initialize
        Assert.Contains("notifications/initialized", backend.Received[1]);       // forwarded once, by the client

        var reopened = new ServerCache(harness.CacheFile, "fingerprint-1", FileLog.Disabled);
        Assert.True(reopened.TryGet(ProxyHarness.Version, "initialize", out _));
        Assert.True(reopened.TryGet(ProxyHarness.Version, "tools/list", out var cachedTools));
        Assert.Equal(FakeBackend.ToolsResult, cachedTools);
    }

    /// <summary>A real call starts the server with the client's identity and gets the client its answer.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task ToolCall_StartsTheBackend_WithTheClientsParameters_AndForwardsTheAnswer()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();

        await harness.CallAsync(5, "echo");
        var reply = await harness.ReadAsync();
        // A ping answered right after proves no stray message (e.g. the handshake reply) leaked to the client.
        await harness.SendAsync("""{"jsonrpc":"2.0","id":6,"method":"ping"}""");
        var ping = await harness.ReadAsync();

        Assert.Equal(5, reply.GetProperty("id").GetInt32());
        Assert.Equal("echo:echo", reply.GetProperty("result").GetProperty("content")[0].GetProperty("text").GetString());
        Assert.Equal(6, ping.GetProperty("id").GetInt32());
        var backend = Assert.Single(harness.Backends.Created);
        var received = backend.Received;
        using var handshake = JsonDocument.Parse(received[0]);
        Assert.Equal("initialize", handshake.RootElement.GetProperty("method").GetString());
        Assert.StartsWith("lazymcp-init-", handshake.RootElement.GetProperty("id").GetString());
        Assert.Equal("test-client", handshake.RootElement.GetProperty("params").GetProperty("clientInfo").GetProperty("name").GetString());
        Assert.Contains("notifications/initialized", received[1]);
        Assert.Contains("\"id\":5", received[2]);
        Assert.Equal(3, received.Count); // the client's own notifications/initialized was not replayed
    }

    /// <summary>Requests that arrive while the handshake is still running are delivered afterwards, in order.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task RequestsDuringTheHandshake_AreForwardedInOrder_AfterIt()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        harness.Backends.InitializeGate = release.Task;
        await harness.InitializeAsync();

        await harness.CallAsync(5, "a");
        await harness.CallAsync(6, "b");
        await harness.CallAsync(7, "c");
        await ProxyHarness.EventuallyAsync(() => harness.Backends.Created.Count == 1 && harness.Backends.Created[0].Received.Count == 1, "the handshake at the backend");
        Assert.Equal(BackendState.Starting, harness.Proxy.State);
        Assert.Single(harness.Backends.Created[0].Received); // only the handshake so far: the calls are queued

        release.SetResult();
        var ids = new[] { (await harness.ReadAsync()).GetProperty("id").GetInt32(), (await harness.ReadAsync()).GetProperty("id").GetInt32(), (await harness.ReadAsync()).GetProperty("id").GetInt32() };

        Assert.Equal(new[] { 5, 6, 7 }, ids);
        var received = harness.Backends.Created[0].Received;
        Assert.Contains("\"id\":5", received[2]);
        Assert.Contains("\"id\":6", received[3]);
        Assert.Contains("\"id\":7", received[4]);
    }

    /// <summary>An idle backend is stopped after the timeout and transparently restarted by the next call.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task IdleBackend_IsStoppedAfterTheTimeout_AndRestartedByTheNextCall()
    {
        await using var harness = new ProxyHarness(idleTimeout: TimeSpan.FromMinutes(15), warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "first");
        await harness.ReadAsync();

        harness.Clock.Advance(TimeSpan.FromMinutes(14));
        await harness.Proxy.CheckIdleAsync();
        Assert.Equal(BackendState.Ready, harness.Proxy.State);

        harness.Clock.Advance(TimeSpan.FromMinutes(2));
        await harness.Proxy.CheckIdleAsync();
        Assert.Equal(BackendState.None, harness.Proxy.State);
        Assert.True(harness.Backends.Created[0].Stopped);

        await harness.CallAsync(6, "second");
        var reply = await harness.ReadAsync();
        Assert.Equal("echo:second", reply.GetProperty("result").GetProperty("content")[0].GetProperty("text").GetString());
        Assert.Equal(2, harness.Backends.Created.Count);
        Assert.Contains("lazymcp-init-", harness.Backends.Created[1].Received[0]); // a fresh handshake for the new instance
    }

    /// <summary>A long-running call keeps the backend alive however long it takes.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task PendingRequest_PreventsTheIdleStop()
    {
        await using var harness = new ProxyHarness(idleTimeout: TimeSpan.FromMinutes(1), warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "hang");
        await ProxyHarness.EventuallyAsync(() => harness.Proxy.State == BackendState.Ready && harness.Backends.Created[0].Received.Count >= 3, "the call at the backend");

        harness.Clock.Advance(TimeSpan.FromHours(1));
        await harness.Proxy.CheckIdleAsync();

        Assert.Equal(BackendState.Ready, harness.Proxy.State);
        Assert.False(harness.Backends.Created[0].Stopped);
    }

    /// <summary>A crash fails the waiting call instead of hanging it, and the next call recovers.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task BackendCrash_FailsTheWaitingCall_AndTheNextCallStartsANewBackend()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "hang");
        await ProxyHarness.EventuallyAsync(() => harness.Backends.Created.Count == 1 && harness.Backends.Created[0].Received.Count >= 3, "the call at the backend");

        harness.Backends.Created[0].Crash(3);
        var failure = await harness.ReadAsync();
        await harness.CallAsync(6, "after");
        var reply = await harness.ReadAsync();

        Assert.Equal(5, failure.GetProperty("id").GetInt32());
        Assert.Contains("exited unexpectedly", failure.GetProperty("error").GetProperty("message").GetString());
        Assert.Equal(6, reply.GetProperty("id").GetInt32());
        Assert.Equal(2, harness.Backends.Created.Count);
    }

    /// <summary>When the session ends, the backend goes with it.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task ClientEndOfStream_StopsTheBackend()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "echo");
        await harness.ReadAsync();

        await harness.EndClientAsync();

        Assert.True(harness.Backends.Created[0].Stopped);
        Assert.Equal(BackendState.None, harness.Proxy.State);
    }

    /// <summary>Requests the server sends to the client (roots, sampling, elicitation) round-trip through the proxy.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task ServerInitiatedRequest_RoundTripsThroughTheProxy()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();

        await harness.CallAsync(5, "ask");
        var question = await harness.ReadAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":"srv-1","result":{"roots":[]}}""");
        var reply = await harness.ReadAsync();

        Assert.Equal("roots/list", question.GetProperty("method").GetString());
        Assert.Equal(5, reply.GetProperty("id").GetInt32());
        Assert.Equal("roots-received", reply.GetProperty("result").GetProperty("content")[0].GetProperty("text").GetString());
    }

    /// <summary>A log level set before the server runs is acknowledged locally and replayed, invisibly, to the server.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task SetLevel_IsAcknowledgedLocally_AndReplayedToTheBackendItStarts()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();

        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"logging/setLevel","params":{"level":"debug"}}""");
        var ack = await harness.ReadAsync();
        Assert.Empty(harness.Backends.Created);

        await harness.CallAsync(3, "echo");
        var reply = await harness.ReadAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":4,"method":"ping"}""");
        var ping = await harness.ReadAsync();

        Assert.Equal(2, ack.GetProperty("id").GetInt32());
        Assert.Equal(3, reply.GetProperty("id").GetInt32());
        Assert.Equal(4, ping.GetProperty("id").GetInt32()); // the replay's own reply never reached the client
        Assert.Contains(harness.Backends.Created[0].Received, line => line.Contains("logging/setLevel") && line.Contains("lazymcp-setlevel-"));
    }

    /// <summary>A server that cannot start yields an error answer, and a later call can still succeed.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task StartFailure_AnswersWithAnError_AndALaterCallCanStillSucceed()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();
        harness.Backends.FailStarts = true;

        await harness.CallAsync(5, "echo");
        var failure = await harness.ReadAsync();
        harness.Backends.FailStarts = false;
        await harness.CallAsync(6, "echo");
        var reply = await harness.ReadAsync();

        Assert.Contains("could not be started", failure.GetProperty("error").GetProperty("message").GetString());
        Assert.Equal(6, reply.GetProperty("id").GetInt32());
    }

    /// <summary>Only a first page is cached; a request for a later page goes to the real server.</summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task ListRequestWithACursor_IsNotAnsweredFromTheCache()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();

        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"cursor":"page-2"}}""");
        var reply = await harness.ReadAsync();

        Assert.Equal(2, reply.GetProperty("id").GetInt32());
        Assert.Single(harness.Backends.Created);
    }

    /// <summary>
    /// A regression once: Claude Code 2.1.322 opens every connection with a <c>server/discover</c>
    /// probe, which used to start the real server at every session start (and its on-backend-start companion
    /// minutes before the first tool call). The whole start of such a session (probe, handshake,
    /// tool list) must be answered without a backend, and the probe answer must make the client fall back to
    /// <c>initialize</c>: an error with Method not found's code, under the probe's own id.
    /// </summary>
    /// <param name="idRaw">The probe's id as raw JSON: a string and a number, since the client picks the kind.</param>
    /// <returns>The test task.</returns>
    [Theory]
    [InlineData("\"probe-1\"")]
    [InlineData("0")]
    public async Task DiscoverProbe_AtSessionStart_IsAnsweredAsMethodNotFound_AndStartsNoBackend(string idRaw)
    {
        await using var harness = new ProxyHarness(warmCache: true);

        await harness.SendDiscoverProbeAsync(idRaw);
        var probe = await harness.ReadAsync();
        var init = await harness.InitializeAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}""");
        var tools = await harness.ReadAsync();

        Assert.Equal(idRaw, probe.GetProperty("id").GetRawText());
        Assert.False(probe.TryGetProperty("result", out _));
        Assert.Equal(-32601, probe.GetProperty("error").GetProperty("code").GetInt32());
        Assert.Equal("Method not found", probe.GetProperty("error").GetProperty("message").GetString());
        Assert.Equal("fake-cached", init.GetProperty("serverInfo").GetProperty("name").GetString());
        Assert.Equal(2, tools.GetProperty("id").GetInt32());
        Assert.Empty(harness.Backends.Created);
        Assert.Equal(BackendState.None, harness.Proxy.State);
    }

    /// <summary>
    /// Claude Code may probe on a disposable sibling connection and close it right away: that connection must
    /// end without ever having started a server.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task DiscoverProbe_OnADisposableConnection_EndsWithoutEverStartingABackend()
    {
        await using var harness = new ProxyHarness(warmCache: true);

        await harness.SendDiscoverProbeAsync("1");
        var probe = await harness.ReadAsync();
        await harness.EndClientAsync();

        Assert.Equal(-32601, probe.GetProperty("error").GetProperty("code").GetInt32());
        Assert.Empty(harness.Backends.Created);
    }

    /// <summary>
    /// The probe is answered by the proxy even while a backend runs: the proxy replays a 2025-era handshake to
    /// every backend it starts, so the client must stay on that era whatever the backend would say, and the
    /// backend never sees the probe.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task DiscoverProbe_WhileABackendRuns_IsAnsweredByTheProxy_AndNeverForwarded()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "echo");
        await harness.ReadAsync();
        Assert.Equal(BackendState.Ready, harness.Proxy.State);

        await harness.SendDiscoverProbeAsync("\"again\"");
        var probe = await harness.ReadAsync();
        // A call answered after the probe proves the backend kept serving and the probe left nothing in flight.
        await harness.CallAsync(6, "after");
        var reply = await harness.ReadAsync();

        Assert.Equal("again", probe.GetProperty("id").GetString());
        Assert.Equal(-32601, probe.GetProperty("error").GetProperty("code").GetInt32());
        Assert.Equal(6, reply.GetProperty("id").GetInt32());
        var backend = Assert.Single(harness.Backends.Created);
        Assert.DoesNotContain(backend.Received, line => line.Contains("server/discover", StringComparison.Ordinal));
    }

    /// <summary>
    /// On a cold cache the probe is still answered locally, and the client's initialize that follows is what
    /// starts the server (the cold path), so the probe never reaches it there either.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task DiscoverProbe_OnAColdCache_LeavesTheStartToTheClientsInitialize()
    {
        await using var harness = new ProxyHarness();

        await harness.SendDiscoverProbeAsync("7");
        var probe = await harness.ReadAsync();
        Assert.Empty(harness.Backends.Created);
        var init = await harness.InitializeAsync();

        Assert.Equal(-32601, probe.GetProperty("error").GetProperty("code").GetInt32());
        Assert.Equal("fake", init.GetProperty("serverInfo").GetProperty("name").GetString());
        var backend = Assert.Single(harness.Backends.Created);
        await ProxyHarness.EventuallyAsync(() => backend.Received.Count >= 2, "initialize and initialized at the backend");
        Assert.DoesNotContain(backend.Received, line => line.Contains("server/discover", StringComparison.Ordinal));
    }

    /// <summary>
    /// True idle: a session that only starts (probe, handshake, lists, ping, log level) and then sits for a day
    /// schedules no wake-up at all and starts nothing. Before December 2026 every proxy polled every 30 s for its
    /// whole life, in every session, whether a backend ran or not.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task IdleSession_WithoutABackend_SchedulesNoWakeUp()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.SendDiscoverProbeAsync("0");
        await harness.ReadAsync();
        await harness.InitializeAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}""");
        await harness.ReadAsync();
        await harness.SendAsync("""{"jsonrpc":"2.0","id":3,"method":"logging/setLevel","params":{"level":"info"}}""");
        await harness.ReadAsync();

        Assert.Equal(0, harness.Clock.ArmedTimers);
        harness.Clock.Advance(TimeSpan.FromDays(1));

        Assert.Equal(0, harness.Clock.Fired);
        Assert.Empty(harness.Backends.Created);
    }

    /// <summary>
    /// The idle stop runs by itself at the deadline (nobody calls <see cref="LazyProxy.CheckIdleAsync"/>), with
    /// exactly one wake-up, and afterwards nothing is scheduled any more.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task IdleStop_FiresByItselfAtTheDeadline_ThenNothingIsScheduled()
    {
        await using var harness = new ProxyHarness(idleTimeout: TimeSpan.FromMinutes(15), warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "echo");
        await harness.ReadAsync();
        Assert.Equal(1, harness.Clock.ArmedTimers);

        harness.Clock.Advance(TimeSpan.FromMinutes(15) - TimeSpan.FromSeconds(1));
        Assert.Equal(BackendState.Ready, harness.Proxy.State);
        Assert.Equal(0, harness.Clock.Fired);

        harness.Clock.Advance(TimeSpan.FromSeconds(2));
        Assert.Equal(BackendState.None, harness.Proxy.State);
        Assert.True(harness.Backends.Created[0].Stopped);
        Assert.Equal(1, harness.Clock.Fired);
        Assert.Equal(0, harness.Clock.ArmedTimers);
    }

    /// <summary>
    /// Traffic moves the deadline to one idle period after the last message without touching the timer per
    /// message: the timer wakes once at the old deadline, re-arms for the rest, and stops the backend on time.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task Traffic_MovesTheDeadline_WithOneWakeUpPerIdlePeriod()
    {
        await using var harness = new ProxyHarness(idleTimeout: TimeSpan.FromMinutes(15), warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "first");
        await harness.ReadAsync();

        harness.Clock.Advance(TimeSpan.FromMinutes(10));
        await harness.CallAsync(6, "second");        // the last message: the deadline becomes 25 min
        await harness.ReadAsync();
        harness.Clock.Advance(TimeSpan.FromMinutes(6)); // 16 min: the first deadline (15) passed
        Assert.Equal(BackendState.Ready, harness.Proxy.State);
        Assert.Equal(1, harness.Clock.Fired);
        Assert.Equal(1, harness.Clock.ArmedTimers);

        harness.Clock.Advance(TimeSpan.FromMinutes(9)); // 25 min: 15 after the last message
        Assert.Equal(BackendState.None, harness.Proxy.State);
        Assert.Equal(2, harness.Clock.Fired);
        Assert.Equal(0, harness.Clock.ArmedTimers);
    }

    /// <summary>
    /// A backend that crashes leaves nothing scheduled: its idle deadline goes with it.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task BackendCrash_LeavesNoWakeUpScheduled()
    {
        await using var harness = new ProxyHarness(warmCache: true);
        await harness.InitializeAsync();
        await harness.CallAsync(5, "hang");
        await ProxyHarness.EventuallyAsync(() => harness.Backends.Created.Count == 1 && harness.Backends.Created[0].Received.Count >= 3, "the call at the backend");
        Assert.Equal(1, harness.Clock.ArmedTimers);

        harness.Backends.Created[0].Crash(3);
        await harness.ReadAsync(); // the waiting call's error

        Assert.Equal(0, harness.Clock.ArmedTimers);
        Assert.Equal(BackendState.None, harness.Proxy.State);
    }

    /// <summary>
    /// The log names the request that started each backend, so a server started outside a tool call (which
    /// opens an on-backend-start companion's window too early) shows in the log at a glance; a client-chosen
    /// method name is cut short and kept on one line.
    /// </summary>
    /// <returns>The test task.</returns>
    [Fact]
    public async Task BackendStart_IsLoggedWithTheRequestThatNeededIt()
    {
        await using var harness = new ProxyHarness(warmCache: true, logToFile: true);
        await harness.InitializeAsync();

        // Three backend starts, each after an idle stop: a tool call, a very long method, a method holding a
        // tab (JSON "\t"). The fake answers the two unknown methods with an error.
        await harness.CallAsync(5, "echo");
        await harness.ReadAsync();
        foreach (var (id, method) in new[] { (6, "x/" + new string('m', 100)), (7, "tab\\there") })
        {
            harness.Clock.Advance(TimeSpan.FromMinutes(16));
            await harness.Proxy.CheckIdleAsync();
            Assert.Equal(BackendState.None, harness.Proxy.State);
            await harness.SendAsync("""{"jsonrpc":"2.0","id":@ID,"method":"@M","params":{}}""".Replace("@ID", id.ToString()).Replace("@M", method));
            await harness.ReadAsync();
        }

        var starts = harness.ReadLog().Where(line => line.Contains(" started (", StringComparison.Ordinal)).ToArray();
        Assert.Equal(3, starts.Length);
        Assert.EndsWith("started (on demand: tools/call)", starts[0]);
        Assert.EndsWith("started (on demand: x/" + new string('m', 62) + "...)", starts[1]); // cut at 64 characters
        Assert.EndsWith("started (on demand: tab?here)", starts[2]);                          // the tab replaced
    }
}

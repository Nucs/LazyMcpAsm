using System.Diagnostics;

namespace LazyMcpAsm.Tests;

/// <summary>
/// When a server starts, when it is stopped, and that nothing of it ever outlives its session. Real processes, real
/// clocks: the idle times are short, and what must not happen is given room to happen.
/// </summary>
public sealed class LifetimeTests : ProxyTest
{
    /// <summary>A server nobody uses is stopped, the session goes on without it, and the next call starts another.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void IdleServer_IsStopped_AndTheNextCallStartsAnother(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0.01");
        session.Initialize();
        Assert.Equal("echo:a", session.Call("1", "a"));
        Folder.WaitForEvent("idle for");
        Assert.True(Folder.Servers()[0].Leaves());
        Assert.Contains("cached é", session.Request("2", "tools/list")); // from the cache again
        Assert.Single(Folder.Servers());

        Assert.Equal("echo:b", session.Call("3", "b"));
        Assert.Equal(2, Folder.Servers().Length);
        Assert.Equal(0, session.End());
        Assert.Contains("backend pid N idle for 0 min: stopping it (it restarts on the next call)", Folder.Events());
    }

    /// <summary>The idle time is shown in minutes with one decimal at most, and a server is stopped on time.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void IdleStop_IsOnTime(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0.05");
        session.Initialize();
        Assert.Equal("echo:a", session.Call("1", "a")); // starts the server, which takes a while

        // The three seconds begin somewhere between these two: a busy machine lets this test go on long after the answer
        // was there. So "not too early" counts from the question, and "not too late" from the answer.
        var asked = Stopwatch.StartNew();
        Assert.Equal("echo:b", session.Call("2", "b"));
        var answered = Stopwatch.StartNew();
        Folder.WaitForEvent("idle for");
        Assert.InRange(asked.Elapsed.TotalSeconds, 2.9, double.MaxValue); // less a step of Windows' clock or two
        Assert.InRange(answered.Elapsed.TotalSeconds, 0, 6);
        Assert.Contains("backend pid N idle for 0.1 min: stopping it (it restarts on the next call)", Folder.Events());
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A call that takes longer than the idle time is never cut off, and neither is a question of the server's that
    /// the client has not answered yet.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void PendingRequests_KeepTheServerRunning(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0.005"); // 0.3 seconds
        session.Initialize();
        Assert.Equal("echo:deaf", session.Call("1", "deaf", """{"ms":1500}"""));
        Assert.Single(Folder.Events(), e => e.Contains("started"));
        Assert.DoesNotContain(Folder.Events(), e => e.Contains("idle for"));

        Folder.WaitForEvent("idle for"); // the answer has come: now it is idle
        session.Send("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"ask"}}""");
        Assert.Contains("roots/list", session.Next());
        Thread.Sleep(1200);
        Assert.Single(Folder.Events(), e => e.Contains("idle for"));
        session.Send("""{"jsonrpc":"2.0","id":"srv-1","result":{"roots":[]}}""");
        Assert.Equal("roots-received", ProxySession.TextOf(session.Next()));
        Folder.WaitForEvent("idle for", 2);
        Assert.Equal(0, session.End());
    }

    /// <summary>Traffic moves the deadline: a server in use stays, however long the session lasts.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Traffic_KeepsTheServerRunning(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0.08"); // 4.8 seconds: less than the session, far more than a pause
        session.Initialize();
        for (var i = 1; i <= 10; i++)
        {
            Assert.Equal($"echo:t{i}", session.Call($"{i}", $"t{i}"));
            Thread.Sleep(600);
        }

        Assert.Single(Folder.Servers());
        Assert.DoesNotContain(Folder.Events(), e => e.Contains("idle for"));
        Assert.Equal(0, session.End());
    }

    /// <summary><c>--idle-minutes 0</c> keeps a server for the whole session.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void IdleTimeZero_NeverStopsTheServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0");
        session.Initialize();
        Assert.Equal("echo:a", session.Call("1", "a"));
        Thread.Sleep(500);
        Assert.Equal("echo:b", session.Call("2", "b"));
        Assert.Single(Folder.Servers());
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// When a server crashes, every waiting call gets an answer, the log says what the server said last, and the
    /// next call works.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Crash_FailsTheWaitingCalls_AndTheNextCallWorks(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        session.Send("""{"jsonrpc":"2.0","id":"h","method":"tools/call","params":{"name":"hang"}}""");
        session.Send("""{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"crash"}}""");
        session.Send("""{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"never read"}}""");
        foreach (var id in new[] { "\"h\"", "8", "9" })
        {
            AssertError(session.Answer(id), System.Text.Json.Nodes.JsonNode.Parse(id)!, -32603, "lazymcp: the MCP server exited unexpectedly (code 3); retry the call");
        }

        Assert.Equal("echo:x", session.Call("10", "x"));
        Assert.Equal(0, session.End());
        var tail = string.Join(" | ", Enumerable.Range(11, 20).Select(i => $"stderr line {i}"));
        Assert.Equal(
        [
            "backend pid N started (on demand: tools/call)", "cache updated: 2025-11-25 initialize", $"backend pid N exited with code 3; stderr tail: {tail}",
            "backend exited unexpectedly (code 3); the next call starts a new one", "backend pid N started (on demand: tools/call)",
            "client disconnected: stopping backend pid N",
        ], Folder.Events());
    }

    /// <summary>A session's end takes its server along at once: that is what MCP servers do when their stdin ends.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void EndOfTheSession_StopsTheServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:a", session.Call("1", "a"));
        var server = Folder.Servers()[0];
        Assert.True(server.Runs());

        var watch = Stopwatch.StartNew();
        Assert.Equal(0, session.End());
        Assert.False(server.Runs()); // the proxy waited for it
        Assert.InRange(watch.Elapsed.TotalSeconds, 0, 1.9); // and it left by itself, not because its time was up
    }

    /// <summary>The session may end while the server still starts, or while a call waits: nothing hangs or stays.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void EndOfTheSession_InTheMiddleOfThings_LeavesNothing(Proxy proxy)
    {
        var command = Folder.Command("--init-delay", "400");
        Folder.Warm(command);
        foreach (var wait in new[] { 0, 60, 250 })
        {
            using var session = new ProxySession(proxy, Folder, command);
            session.Initialize();
            session.Send("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x"}}""");
            Thread.Sleep(wait); // before, during and after the start of its process
            Assert.Equal(0, session.End());
            Assert.All(Folder.Servers(), server => Assert.False(server.Runs()));
        }

        Assert.Equal(3, Folder.Servers().Length);
    }

    /// <summary>A server that does not leave when its stdin ends is ended after two seconds.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ServerThatStays_IsEndedAfterTwoSeconds(Proxy proxy)
    {
        var command = Folder.Command("--stay");
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:a", session.Call("1", "a"));
        var server = Folder.Servers()[0];
        var watch = Stopwatch.StartNew();
        Assert.Equal(0, session.End());
        Assert.InRange(watch.Elapsed.TotalSeconds, 1.9, 6);
        Assert.False(server.Runs());
        if (proxy == Proxy.Assembly)
        {
            Assert.Equal("backend pid N did not leave within 2 s: ending it", Folder.Events()[^1]); // the reference is silent about it
        }
    }

    /// <summary>
    /// Killing the proxy, as a client may, or as happens when the client's terminal closes, takes the server and
    /// everything the server started along. Windows' jobs do that; what the other systems can do is in UnixTests.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void KilledProxy_TakesTheServerAndItsChildrenAlong(Proxy proxy)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "only Windows ends a whole tree of processes with its first one");
        var command = Folder.Command("--stay");
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        var child = new KnownProcess(int.Parse(session.Call("1", "child").Split(':')[1]), DateTime.Now);
        var server = Folder.Servers()[0];
        Assert.True(child.Runs());
        Assert.True(server.Runs());

        session.Process.Kill();
        Assert.True(server.Leaves());
        Assert.True(child.Leaves());
    }

    /// <summary>
    /// A server that crashes and leaves a child behind, which holds its stdout open, is still seen to have ended.
    /// The reference waits for that pipe, so its caller would wait as long as the child runs.
    /// </summary>
    [Fact]
    public void CrashWithAChildLeftBehind_IsNoticedAtOnce()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        var child = new KnownProcess(int.Parse(session.Call("1", "child").Split(':')[1]), DateTime.Now);
        var watch = Stopwatch.StartNew();
        Assert.StartsWith("error: lazymcp: the MCP server exited unexpectedly (code 3)", session.Call("2", "crash"));
        Assert.InRange(watch.Elapsed.TotalSeconds, 0, 5); // the child would run for a minute
        Assert.True(child.Leaves());
        Assert.Equal("echo:x", session.Call("3", "x"));
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A server that closes its stdout can never answer again: it is stopped, and the waiting call is told. The
    /// reference would let that call wait forever.
    /// </summary>
    [Fact]
    public void ServerWithoutAnOutput_IsReplaced()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Assert.StartsWith("error: lazymcp: the MCP server exited unexpectedly", session.Call("1", "mute"));
        Assert.Equal("echo:x", session.Call("2", "x"));
        Assert.Equal(2, Folder.Servers().Length);
        Assert.False(Folder.Servers()[0].Runs());
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// The checks above tell a server from a stranger that got its id: this process, started three seconds after a server
    /// that had its id before, is not that server.
    /// </summary>
    [Fact]
    public void ProcessWithTheSameId_IsNotTheServer()
    {
        using var stranger = Process.GetCurrentProcess();
        Assert.True(new KnownProcess(stranger.Id, DateTime.Now).Runs());
        Assert.True(new KnownProcess(stranger.Id, stranger.StartTime.AddMilliseconds(-16)).Runs()); // the log's clock lags so far
        Assert.False(new KnownProcess(stranger.Id, stranger.StartTime.AddSeconds(-3)).Runs());
        Assert.True(new KnownProcess(stranger.Id, stranger.StartTime.AddSeconds(-3)).Leaves(0));
    }

    /// <summary>
    /// Twenty servers one after the other, each crashed or idled away, leave no handle, open file or thread each, or a
    /// session of days would grow. What the first start leaves on Windows is its own and stays the same: sechost.dll, and
    /// for a minute worker threads of ntdll's pool.
    /// </summary>
    [Fact]
    public void ManyServers_LeaveNothingBehindInTheProxy()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command, idleMinutes: "0.001");
        session.Initialize();
        var handles = 0;
        for (var i = 1; i <= 20; i++)
        {
            if (i % 2 == 0)
            {
                Assert.StartsWith("error:", session.Call($"{i}", "crash"));
            }
            else
            {
                Assert.Equal("echo:x", session.Call($"{i}", "x"));
            }

            Folder.WaitForEvent(i % 2 == 0 ? "exited unexpectedly" : "idle for", (i + 1) / 2);
            Folder.Servers()[^1].Leaves();
            if (i == 4)
            {
                handles = Settled(session.Process);
            }
        }

        Assert.InRange(Settled(session.Process), 0, handles + 3); // one more per server would be 16
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// Waits until a proxy's server is gone for good: only its own thread is left, besides those Windows keeps for itself.
    /// </summary>
    /// <param name="process">The proxy.</param>
    /// <returns>Its handles, or open files, once their number stands still.</returns>
    /// <exception cref="TimeoutException">Another thread stayed for ten seconds.</exception>
    private static int Settled(Process process)
    {
        var (last, same) = (0, 0);
        for (var watch = Stopwatch.StartNew(); same < 5; Thread.Sleep(20))
        {
            var now = OwnThreads(process) == 1 ? Platform.OpenFiles(process) : 0;
            same = now != 0 && now == last ? same + 1 : 0;
            last = now;
            if (watch.Elapsed > TimeSpan.FromSeconds(10))
            {
                throw new TimeoutException($"{process.Threads.Count} threads, {OwnThreads(process)} of its own, {Platform.OpenFiles(process)} handles");
            }
        }

        return last;
    }

    /// <summary>
    /// Counts the threads that a proxy has made itself.
    /// </summary>
    /// <param name="process">The proxy.</param>
    /// <returns>Their number; Linux and macOS add none of their own to it.</returns>
    private static int OwnThreads(Process process)
    {
        process.Refresh();
        return OperatingSystem.IsWindows() ? RawProcess.OwnThreads(process) : process.Threads.Count;
    }
}

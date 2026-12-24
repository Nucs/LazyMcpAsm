using System.Text;
using System.Text.Json;
using System.Threading.Channels;

namespace LazyMcp;

/// <summary>Lifecycle of the backend behind one proxy.</summary>
internal enum BackendState
{
    /// <summary>No backend process: the proxy answers what it can from the cache and starts one on demand.</summary>
    None,

    /// <summary>Started, and the proxy's own initialize handshake is in flight; client traffic is queued.</summary>
    Starting,

    /// <summary>Initialized: traffic flows straight through in both directions.</summary>
    Ready,
}

/// <summary>
/// A lazy, transparent stdio MCP proxy: it impersonates the backend server for the handshake and the
/// tool list (from <see cref="ServerCache"/>), starts the real server only when a request actually needs
/// it, and stops it again after it sat idle.
/// </summary>
/// <remarks>
/// <para><b>Why:</b> MCP clients such as Claude Code and Codex start every configured stdio server in
/// every session and never start one lazily. A heavy server (chrome-devtools-mcp is a ~270 MB node
/// process chain) therefore costs its full price in each of dozens of sessions, even though only a
/// few ever call it. Behind this proxy a session costs a few MB until it really calls a tool.</para>
/// <para><b>Routing rules</b> (all decided under one lock, without blocking on IO):</para>
/// <list type="bullet">
/// <item><c>initialize</c>: answered from the cache for the requested protocol version; on a cache miss the
/// client's own initialize goes to a freshly started backend ("cold" start) and its answer is cached.</item>
/// <item><c>tools/list</c> and the other list methods: from the cache while no backend runs (first page
/// only); otherwise forwarded, and the answer refreshes the cache.</item>
/// <item><c>ping</c>: always answered locally. <c>logging/setLevel</c>: answered locally while no backend
/// runs and replayed to each backend the proxy starts later.</item>
/// <item><c>server/discover</c> (the 2026-07-28-era version probe that Claude Code 2.1.322+ sends before
/// <c>initialize</c> on every connection): always answered locally with "Method not found", as a 2025-era
/// server answers it, so the client falls back to <c>initialize</c> (see <see cref="HandleClientRequest"/>).</item>
/// <item>Any other request: starts the backend if needed. The proxy performs its own initialize with the
/// client's original parameters, then <c>notifications/initialized</c>, then flushes the queued traffic in
/// order. The handshake reply is consumed, never shown to the client.</item>
/// <item>Everything from the backend (responses, notifications, server-initiated requests) is forwarded
/// verbatim, except replies to the proxy's own requests (ids starting <c>lazymcp-</c>).</item>
/// </list>
/// <para><b>Idle stop:</b> <see cref="CheckIdleAsync"/> stops the backend once nothing moved for the idle
/// timeout and no request is pending in either direction. The next call starts a new one; its server-side
/// state (for chrome-devtools, the selected page) does not survive that. It runs from one deadline timer that is
/// armed only while a backend runs and fires once per idle period (at the deadline, or again at a deadline moved
/// by later traffic); a proxy without a backend has nothing scheduled and never wakes (since December 2026; before,
/// every proxy in every session polled every 30 s for its whole life).</para>
/// <para><b>Failure:</b> if the backend exits unexpectedly, every client request still waiting on it gets a
/// JSON-RPC error instead of hanging, and the next call starts a new backend.</para>
/// </remarks>
internal sealed class LazyProxy : IAsyncDisposable
{
    /// <summary>Protocol version assumed when a client's initialize does not state one.</summary>
    internal const string DefaultProtocolVersion = "2025-06-18";

    private const string InternalIdPrefix = "lazymcp-";
    private const int InternalErrorCode = -32603;

    /// <summary>JSON-RPC "Method not found": what a 2025-era MCP server (the official SDKs) answers to a method it
    /// does not implement, and the answer that makes a 2026-era client fall back to <c>initialize</c>.</summary>
    private const int MethodNotFoundCode = -32601;

    /// <summary>Longest method name written to the log when it names why a backend started: the name comes
    /// from the client, and the log holds lifecycle events, not message contents.</summary>
    private const int MaxLoggedMethodLength = 64;
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static readonly TimeSpan StopGrace = TimeSpan.FromSeconds(2);

    private readonly IBackendFactory _factory;
    private readonly ServerCache _cache;
    private readonly TimeProvider _time;
    private readonly TimeSpan _idleTimeout;
    private readonly FileLog _log;
    private readonly object _gate = new();
    private readonly Channel<string> _toClient = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true });

    /// <summary>The idle deadline: armed while a backend runs, dormant (infinite due time, nothing scheduled in
    /// the timer queue) otherwise; <see langword="null"/> when the idle stop is off. Re-armed only when it fires,
    /// never per message (traffic just moves <see cref="_lastActivity"/>), so a busy session pays nothing for it.</summary>
    private readonly ITimer? _idleTimer;

    // ---- everything below is guarded by _gate ----
    private BackendState _state;
    private IBackend? _backend;
    private int _generation;                     // bumped whenever a backend is detached; stale callbacks compare it
    private bool _clientDrivenInit;              // the current backend was initialized by the client itself (cold start)
    private string? _internalInitKey;            // id key of the proxy's own initialize, while in flight
    private readonly HashSet<string> _internalIds = new(StringComparer.Ordinal);       // other proxy-made requests (setLevel replay)
    private readonly List<string> _queued = new();                                     // client lines waiting for the handshake
    private readonly Dictionary<string, string> _inFlight = new(StringComparer.Ordinal);   // client request id key -> raw id
    private readonly Dictionary<string, string> _recordAs = new(StringComparer.Ordinal);   // client request id key -> cache method
    private readonly HashSet<string> _serverRequests = new(StringComparer.Ordinal);    // backend requests awaiting the client
    private string? _clientInitParams;
    private string _protocolVersion = DefaultProtocolVersion;
    private string? _logLevelParams;
    private bool _replayLogLevel;
    private DateTimeOffset _lastActivity;
    private long _internalCounter;
    private bool _shutDown;

    /// <summary>
    /// Creates a proxy; nothing starts until <see cref="RunAsync"/>.
    /// </summary>
    /// <param name="factory">Creates the real server, once per (re)start.</param>
    /// <param name="cache">Cached answers for this server build.</param>
    /// <param name="time">Clock and timer source for the idle stop (injectable for tests, which move time by hand
    /// and fire due timers themselves).</param>
    /// <param name="idleTimeout">Idle period after which the backend is stopped; zero or negative disables it
    /// (and no timer is created).</param>
    /// <param name="log">Event log.</param>
    public LazyProxy(IBackendFactory factory, ServerCache cache, TimeProvider time, TimeSpan idleTimeout, FileLog log)
    {
        _factory = factory;
        _cache = cache;
        _time = time;
        _idleTimeout = idleTimeout;
        _log = log;
        _lastActivity = time.GetUtcNow();
        if (idleTimeout > TimeSpan.Zero)
        {
            // Created dormant: until a backend starts there is nothing to stop, so nothing may wake this process.
            // The callback only starts the check; CheckIdleAsync never throws (a failed stop is logged).
            _idleTimer = time.CreateTimer(static state => _ = ((LazyProxy)state!).CheckIdleAsync(), this, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        }
    }

    /// <summary>Current backend state (for tests and diagnostics).</summary>
    internal BackendState State
    {
        get
        {
            lock (_gate)
            {
                return _state;
            }
        }
    }

    /// <summary>
    /// Serves one client until its stdin ends, then stops the backend.
    /// </summary>
    /// <param name="clientInput">The client's requests (our stdin).</param>
    /// <param name="clientOutput">Where replies go (our stdout); only JSON-RPC lines are ever written to it.</param>
    /// <param name="cancellationToken">Stops reading early (tests); normal shutdown is end-of-stream.</param>
    /// <returns>A task that completes after the backend is stopped and all output is flushed.</returns>
    /// <exception cref="OperationCanceledException"><paramref name="cancellationToken"/> was cancelled.</exception>
    public async Task RunAsync(Stream clientInput, Stream clientOutput, CancellationToken cancellationToken)
    {
        var pump = PumpToClientAsync(clientOutput);
        try
        {
            using var reader = new StreamReader(clientInput, Utf8NoBom, detectEncodingFromByteOrderMarks: false, bufferSize: 64 * 1024, leaveOpen: true);
            while (await reader.ReadLineAsync(cancellationToken).ConfigureAwait(false) is { } line)
            {
                if (line.Length > 0)
                {
                    HandleClientLine(line);
                }
            }
        }
        finally
        {
            // End of stdin means the client session is over: nothing will ever call the backend again.
            await ShutdownAsync("client disconnected").ConfigureAwait(false);
            _toClient.Writer.TryComplete();
            await pump.ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Stops the backend if it has been idle for the configured timeout; otherwise moves the idle deadline to
    /// where it now lies. Run by the idle timer, which only a running backend arms.
    /// </summary>
    /// <returns>A task that completes when a stopped backend is gone (immediately when nothing was stopped).</returns>
    /// <remarks>
    /// <para>A backend with any request pending in either direction is never stopped, however long the request
    /// takes: a slow tool call (a performance trace) must not be cut off; the check then comes back one idle
    /// period later. A backend that saw traffic since the timer was armed gets a deadline of exactly one idle
    /// period after its last message, so the timer fires at most once per idle period and the stop is on time
    /// (the 30 s poll it replaced could be up to 30 s late).</para>
    /// <para>Without a backend nothing is re-armed: the proxy goes back to having no scheduled wake-up at all.
    /// Safe to call at any time and from any thread (tests call it directly); never throws.</para>
    /// </remarks>
    public async Task CheckIdleAsync()
    {
        IBackend? victim;
        TimeSpan idleFor;
        lock (_gate)
        {
            if (_idleTimeout <= TimeSpan.Zero || _backend is null)
            {
                return; // nothing running: stay dormant
            }

            if (_state != BackendState.Ready || _inFlight.Count > 0 || _serverRequests.Count > 0)
            {
                ArmIdleTimer(_idleTimeout); // busy (handshake or a pending request): look again one period later
                return;
            }

            idleFor = _time.GetUtcNow() - _lastActivity;
            if (idleFor < _idleTimeout)
            {
                ArmIdleTimer(_idleTimeout - idleFor); // traffic since the timer was armed: sleep until the new deadline
                return;
            }

            victim = DetachBackend(failureReason: null);
        }

        if (victim is not null)
        {
            _log.Write($"backend pid {victim.ProcessId} idle for {idleFor.TotalMinutes:0.#} min: stopping it (it restarts on the next call)");
            await StopQuietlyAsync(victim).ConfigureAwait(false);
        }
    }

    /// <summary>Stops the backend, if any, and releases the idle timer. Safe to call more than once.</summary>
    /// <returns>A task that completes when the backend is gone.</returns>
    public async ValueTask DisposeAsync()
    {
        await ShutdownAsync("proxy disposed").ConfigureAwait(false);
        // After the shutdown, which disarmed it: a callback already running finds no backend and returns.
        _idleTimer?.Dispose();
    }

    /// <summary>
    /// Sets the idle deadline (caller holds the lock).
    /// </summary>
    /// <param name="due">Time from now until the check; a value below 1 ms is raised to 1 ms, because a zero due
    /// time would make a timer fire again at once from inside its own callback.</param>
    /// <remarks>Replaces any earlier deadline (one timer, one deadline). Nothing to do when the idle stop is off.</remarks>
    private void ArmIdleTimer(TimeSpan due) =>
        _idleTimer?.Change(due < TimeSpan.FromMilliseconds(1) ? TimeSpan.FromMilliseconds(1) : due, Timeout.InfiniteTimeSpan);

    /// <summary>
    /// Routes one line from the client.
    /// </summary>
    /// <param name="line">A non-empty stdin line.</param>
    private void HandleClientLine(string line)
    {
        var message = JsonRpcLine.Parse(line, capturePayload: true);
        lock (_gate)
        {
            if (_shutDown)
            {
                return;
            }

            switch (message.Kind)
            {
                case JsonRpcKind.Request:
                    HandleClientRequest(line, message);
                    break;
                case JsonRpcKind.Notification:
                    // A server that is not running has nothing to be told; one started later gets its own
                    // handshake. The client's notifications/initialized only belongs to a backend that the
                    // client itself initialized (cold start); after the proxy's handshake it would be a duplicate.
                    if (_state != BackendState.None && (message.Method != "notifications/initialized" || _clientDrivenInit))
                    {
                        Forward(line);
                    }

                    break;
                case JsonRpcKind.Response:
                    // The client answering a request the backend made (roots/list, sampling, elicitation).
                    _serverRequests.Remove(message.IdKey!);
                    if (_state != BackendState.None)
                    {
                        Forward(line);
                    }

                    break;
                default:
                    if (_state != BackendState.None)
                    {
                        Forward(line);
                    }
                    else
                    {
                        _log.Write("dropped a client line that is not a JSON-RPC object while no backend runs");
                    }

                    break;
            }
        }
    }

    /// <summary>
    /// Routes one client request (caller holds the lock).
    /// </summary>
    /// <param name="line">The original line.</param>
    /// <param name="message">Its parsed facts.</param>
    /// <remarks>
    /// <para><b>Why <c>server/discover</c> never reaches a backend.</b> Claude Code 2.1.322 (November 2026,
    /// with an MCP SDK of the 2026-07-28 era) opens every stdio connection with a
    /// <c>server/discover</c> probe, before <c>initialize</c>, either on the connection itself or on a
    /// disposable sibling process that it closes right after. Forwarding the probe started the real server at
    /// every session start, which cost every session the full server (the very thing this proxy exists to
    /// avoid) and broke on-backend-start companions: one that waits a limited time for something the server does
    /// at its first tool call was started minutes too early, and had given up by then.</para>
    /// <para>The answer is "Method not found", whether or not a backend runs: it is what the fronted servers
    /// (2025-era SDKs) answer themselves, and Claude Code's probe treats every error code except its
    /// version-negotiation codes (-32022, -32001, -32020, -32021) as a 2025-era server and continues with
    /// <c>initialize</c>, which comes from the cache. It must not depend on the backend: the proxy replays a
    /// 2025-era <c>initialize</c> to every backend it starts, so a client that negotiated the 2026 era with a
    /// running backend would be speaking the wrong protocol to the next one after an idle stop.</para>
    /// </remarks>
    private void HandleClientRequest(string line, in JsonRpcLine message)
    {
        var idKey = message.IdKey!;
        var idRaw = message.IdRaw!;
        switch (message.Method)
        {
            case "server/discover":
                ReplyError(idRaw, MethodNotFoundCode, "Method not found");
                return;

            case "initialize":
                _clientInitParams = message.ParamsRaw;
                _protocolVersion = string.IsNullOrEmpty(message.ProtocolVersion) ? DefaultProtocolVersion : message.ProtocolVersion;
                if (_state == BackendState.None && _cache.TryGet(_protocolVersion, "initialize", out var cachedInit))
                {
                    Reply(idRaw, cachedInit);
                    return;
                }

                // Cache miss (first session after an install or upgrade): the real server answers this
                // handshake itself, and what it says is remembered for every later session.
                _recordAs[idKey] = "initialize";
                _inFlight[idKey] = idRaw;
                if (_state == BackendState.None)
                {
                    StartBackend(clientDrivenInit: true, trigger: "initialize");
                }

                Forward(line);
                return;

            case "ping":
                Reply(idRaw, "{}");
                return;

            case "logging/setLevel":
                _logLevelParams = message.ParamsRaw;
                if (_state == BackendState.None)
                {
                    // Acknowledged here; replayed to whichever backend gets started later.
                    _replayLogLevel = true;
                    Reply(idRaw, "{}");
                    return;
                }

                break;

            case "tools/list" or "prompts/list" or "resources/list" or "resources/templates/list":
                var listMethod = message.Method!; // matched one of the constants above, so never null here
                if (_state == BackendState.None && !message.HasCursor && _cache.TryGet(_protocolVersion, listMethod, out var cachedList))
                {
                    Reply(idRaw, cachedList);
                    return;
                }

                // Only a first page is a complete, reusable answer; later pages depend on the cursor.
                if (!message.HasCursor)
                {
                    _recordAs[idKey] = listMethod;
                }

                break;
        }

        _inFlight[idKey] = idRaw;
        Forward(line, message.Method);
    }

    /// <summary>
    /// Sends a client line to the backend, starting it first if none runs, or queues it while the
    /// handshake is in flight (caller holds the lock).
    /// </summary>
    /// <param name="line">The original line.</param>
    /// <param name="trigger">The request's method, named in the log when this line starts a backend;
    /// <see langword="null"/> for lines that are not requests (those are forwarded only while a backend runs, so
    /// they never start one).</param>
    private void Forward(string line, string? trigger = null)
    {
        if (_state == BackendState.None)
        {
            StartBackend(clientDrivenInit: false, trigger);
            if (_state == BackendState.None)
            {
                return; // start failed; StartBackend already failed the in-flight requests
            }
        }

        _lastActivity = _time.GetUtcNow();
        if (_state == BackendState.Starting)
        {
            _queued.Add(line);
            return;
        }

        _backend!.Send(line);
    }

    /// <summary>
    /// Starts a new backend instance (caller holds the lock).
    /// </summary>
    /// <param name="clientDrivenInit"><see langword="true"/> when the client's own initialize is about to be
    /// forwarded (cold start), so the proxy must not run a handshake of its own.</param>
    /// <param name="trigger">The method of the client request that needs the backend, for the log line
    /// ("started (on demand: tools/call)"; not shown for a cold start, whose trigger is always the client's
    /// initialize). It tells at a glance whether a backend started for a tool call or for something else, which
    /// matters for an on-backend-start companion: its window opens now, and only a tool call makes
    /// chrome-devtools-mcp connect to Chrome.</param>
    private void StartBackend(bool clientDrivenInit, string? trigger)
    {
        if (_shutDown)
        {
            return;
        }

        var generation = ++_generation;
        var backend = _factory.Create();
        try
        {
            backend.Start(line => OnBackendLine(generation, line), code => OnBackendExit(generation, code));
        }
        catch (Exception ex)
        {
            _log.Write($"backend failed to start: {ex.Message}");
            FailInFlight($"the MCP server could not be started: {ex.Message}");
            return;
        }

        _backend = backend;
        _clientDrivenInit = clientDrivenInit;
        _lastActivity = _time.GetUtcNow();
        // From now on there is something to stop: the first check is one idle period away.
        ArmIdleTimer(_idleTimeout);
        // A cold start's trigger is always the client's initialize, which the cause already says.
        var cause = clientDrivenInit ? "cold: answering initialize itself" : $"on demand: {DescribeTrigger(trigger)}";
        _log.Write($"backend pid {backend.ProcessId} started ({cause})");
        if (clientDrivenInit)
        {
            _state = BackendState.Ready;
            return;
        }

        _state = BackendState.Starting;
        var (idRaw, idKey) = NextInternalId("init");
        _internalInitKey = idKey;
        var parameters = _clientInitParams ??
            $"{{\"protocolVersion\":\"{_protocolVersion}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"lazymcp\",\"version\":\"0.1.0\"}}}}";
        backend.Send($"{{\"jsonrpc\":\"2.0\",\"id\":{idRaw},\"method\":\"initialize\",\"params\":{parameters}}}");
    }

    /// <summary>
    /// Routes one line from a backend instance.
    /// </summary>
    /// <param name="generation">The instance's generation; lines from a detached instance are ignored.</param>
    /// <param name="line">A stdout line of the backend.</param>
    private void OnBackendLine(int generation, string line)
    {
        lock (_gate)
        {
            if (generation != _generation || _shutDown)
            {
                return;
            }

            _lastActivity = _time.GetUtcNow();
            var message = JsonRpcLine.Parse(line, capturePayload: false);
            switch (message.Kind)
            {
                case JsonRpcKind.Response when message.IdKey == _internalInitKey:
                    CompleteInternalHandshake(line);
                    return;
                case JsonRpcKind.Response when _internalIds.Remove(message.IdKey!):
                    return; // reply to a replayed logging/setLevel: the client never asked for it
                case JsonRpcKind.Response:
                    _inFlight.Remove(message.IdKey!);
                    if (_recordAs.Remove(message.IdKey!, out var method) && !message.HasError)
                    {
                        var result = JsonRpcLine.Parse(line, capturePayload: true).ResultRaw;
                        if (result is not null)
                        {
                            _cache.Record(_protocolVersion, method, result);
                        }
                    }

                    break;
                case JsonRpcKind.Request:
                    _serverRequests.Add(message.IdKey!);
                    break;
            }

            Enqueue(line);
        }
    }

    /// <summary>
    /// Finishes the proxy's own handshake with a lazily started backend and releases the queued client
    /// traffic (caller holds the lock).
    /// </summary>
    /// <param name="line">The backend's reply to the proxy's initialize.</param>
    private void CompleteInternalHandshake(string line)
    {
        _internalInitKey = null;
        var reply = JsonRpcLine.Parse(line, capturePayload: true);
        if (reply.HasError || reply.ResultRaw is null)
        {
            _log.Write($"backend rejected the initialize handshake: {line}");
            var victim = DetachBackend("the MCP server rejected the initialize handshake");
            if (victim is not null)
            {
                _ = StopQuietlyAsync(victim);
            }

            return;
        }

        // The live server's handshake answer keeps the cache current (e.g. after an upgrade).
        _cache.Record(_protocolVersion, "initialize", reply.ResultRaw);
        var backend = _backend!;
        backend.Send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        if (_replayLogLevel && _logLevelParams is not null)
        {
            var (idRaw, idKey) = NextInternalId("setlevel");
            _internalIds.Add(idKey);
            backend.Send($"{{\"jsonrpc\":\"2.0\",\"id\":{idRaw},\"method\":\"logging/setLevel\",\"params\":{_logLevelParams}}}");
        }

        _state = BackendState.Ready;
        foreach (var queued in _queued)
        {
            backend.Send(queued);
        }

        _queued.Clear();
    }

    /// <summary>
    /// Handles a backend instance that ended.
    /// </summary>
    /// <param name="generation">The instance's generation; the exit of a detached instance is expected and ignored.</param>
    /// <param name="exitCode">Its exit code, when known.</param>
    private void OnBackendExit(int generation, int? exitCode)
    {
        lock (_gate)
        {
            if (generation != _generation || _shutDown)
            {
                return;
            }

            _log.Write($"backend exited unexpectedly (code {exitCode?.ToString() ?? "unknown"}); the next call starts a new one");
            DetachBackend($"the MCP server exited unexpectedly (code {exitCode?.ToString() ?? "unknown"}); retry the call");
        }
    }

    /// <summary>
    /// Forgets the current backend and every piece of per-instance state (caller holds the lock).
    /// </summary>
    /// <param name="failureReason">When set, every client request still waiting gets an error with this
    /// text; <see langword="null"/> when nothing can be waiting (idle stop, shutdown).</param>
    /// <returns>The detached backend, which the caller must stop; <see langword="null"/> if none ran.</returns>
    private IBackend? DetachBackend(string? failureReason)
    {
        var backend = _backend;
        _generation++; // late lines and the exit callback of the old instance are ignored from now on
        _backend = null;
        _state = BackendState.None;
        // Nothing left to stop: back to no scheduled wake-up (a callback already on its way finds no backend).
        _idleTimer?.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        _clientDrivenInit = false;
        _internalInitKey = null;
        _internalIds.Clear();
        _queued.Clear();
        _recordAs.Clear();
        _serverRequests.Clear();
        if (failureReason is not null)
        {
            FailInFlight(failureReason);
        }

        _inFlight.Clear();
        // The next backend starts with default logging; give it the client's level again.
        _replayLogLevel = _logLevelParams is not null;
        return backend;
    }

    /// <summary>
    /// Answers every client request still waiting on the backend with a JSON-RPC error (caller holds the lock).
    /// </summary>
    /// <param name="reason">Human-readable cause, shown to the client.</param>
    private void FailInFlight(string reason)
    {
        foreach (var idRaw in _inFlight.Values)
        {
            Enqueue($"{{\"jsonrpc\":\"2.0\",\"id\":{idRaw},\"error\":{{\"code\":{InternalErrorCode},\"message\":\"{JsonEncodedText.Encode("lazymcp: " + reason)}\"}}}}");
        }

        _inFlight.Clear();
        _recordAs.Clear();
    }

    /// <summary>
    /// Stops the backend for good and refuses further work.
    /// </summary>
    /// <param name="reason">Why, for the log.</param>
    /// <returns>A task that completes when the backend is gone.</returns>
    private async Task ShutdownAsync(string reason)
    {
        IBackend? victim;
        lock (_gate)
        {
            if (_shutDown)
            {
                return;
            }

            victim = DetachBackend(failureReason: null);
            _shutDown = true;
        }

        if (victim is not null)
        {
            _log.Write($"{reason}: stopping backend pid {victim.ProcessId}");
            await StopQuietlyAsync(victim).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Stops a detached backend, logging instead of throwing.
    /// </summary>
    /// <param name="backend">The instance to stop.</param>
    /// <returns>A task that completes when it is gone.</returns>
    private async Task StopQuietlyAsync(IBackend backend)
    {
        try
        {
            await backend.StopAsync(StopGrace).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            _log.Write($"stopping backend pid {backend.ProcessId} failed: {ex.Message}");
        }
    }

    /// <summary>
    /// Queues a successful reply to the client (caller holds the lock).
    /// </summary>
    /// <param name="idRaw">The request id exactly as the client wrote it.</param>
    /// <param name="resultRaw">The raw <c>result</c> JSON (single line).</param>
    private void Reply(string idRaw, string resultRaw) => Enqueue($"{{\"jsonrpc\":\"2.0\",\"id\":{idRaw},\"result\":{resultRaw}}}");

    /// <summary>
    /// Queues an error reply to the client that the proxy decides on its own, without a backend (caller holds
    /// the lock).
    /// </summary>
    /// <param name="idRaw">The request id exactly as the client wrote it.</param>
    /// <param name="code">The JSON-RPC error code.</param>
    /// <param name="message">The error message; JSON-encoded here, so any text is safe.</param>
    private void ReplyError(string idRaw, int code, string message) =>
        Enqueue($"{{\"jsonrpc\":\"2.0\",\"id\":{idRaw},\"error\":{{\"code\":{code},\"message\":\"{JsonEncodedText.Encode(message)}\"}}}}");

    /// <summary>
    /// Names the request that started a backend, for the log.
    /// </summary>
    /// <param name="trigger">The request's method, or <see langword="null"/> when unknown.</param>
    /// <returns>The method, cut to <see cref="MaxLoggedMethodLength"/> characters and with control characters
    /// replaced (it comes from the client and must stay on one log line); "an unnamed request" for
    /// <see langword="null"/> or an empty name.</returns>
    private static string DescribeTrigger(string? trigger)
    {
        if (string.IsNullOrEmpty(trigger))
        {
            return "an unnamed request";
        }

        var text = trigger.Length > MaxLoggedMethodLength ? trigger[..MaxLoggedMethodLength] + "..." : trigger;
        return string.Create(text.Length, text, static (span, source) =>
        {
            for (var i = 0; i < source.Length; i++)
            {
                span[i] = char.IsControl(source[i]) ? '?' : source[i];
            }
        });
    }

    /// <summary>Queues a line for the client; never blocks.</summary>
    /// <param name="line">A complete JSON-RPC message.</param>
    private void Enqueue(string line) => _toClient.Writer.TryWrite(line);

    /// <summary>
    /// Mints an id for a request the proxy itself sends to the backend.
    /// </summary>
    /// <param name="purpose">Short tag, part of the id for readability in traces.</param>
    /// <returns>The raw JSON id and its lookup key.</returns>
    private (string IdRaw, string IdKey) NextInternalId(string purpose)
    {
        var value = $"{InternalIdPrefix}{purpose}-{++_internalCounter}";
        return ($"\"{value}\"", JsonRpcLine.KeyOfString(value));
    }

    /// <summary>
    /// Writes queued lines to the client until the queue completes, flushing once per burst.
    /// </summary>
    /// <param name="output">The client's stream (our stdout).</param>
    /// <returns>A task that ends when the queue is complete or the client went away.</returns>
    private async Task PumpToClientAsync(Stream output)
    {
        try
        {
            await using var writer = new StreamWriter(output, Utf8NoBom, bufferSize: 64 * 1024, leaveOpen: true);
            var reader = _toClient.Reader;
            while (await reader.WaitToReadAsync().ConfigureAwait(false))
            {
                while (reader.TryRead(out var line))
                {
                    await writer.WriteAsync(line).ConfigureAwait(false);
                    await writer.WriteAsync('\n').ConfigureAwait(false);
                }

                await writer.FlushAsync().ConfigureAwait(false);
            }
        }
        catch (IOException ex)
        {
            // The client closed its end; stdin ends right after, which shuts everything down.
            _log.Write($"client output closed: {ex.Message}");
        }
    }
}

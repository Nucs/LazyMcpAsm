using System.IO.Pipes;
using System.Text;
using System.Text.Json;

namespace LazyMcpAsm.Tests;

/// <summary>
/// A clock the tests move by hand, with timers that fire only when the clock passes their due time, so idle
/// timeouts can be crossed without waiting and every wake-up the proxy schedules can be counted.
/// </summary>
internal sealed class ManualClock : TimeProvider
{
    private readonly object _gate = new();
    private readonly List<ManualTimer> _timers = new();
    private DateTimeOffset _now = new(2026, 10, 3, 0, 0, 0, TimeSpan.Zero);
    private int _fired;

    /// <summary>How many timer callbacks ran so far: the proxy's wake-ups.</summary>
    public int Fired
    {
        get
        {
            lock (_gate)
            {
                return _fired;
            }
        }
    }

    /// <summary>How many timers have a due time now (a dormant timer is not armed): the proxy's scheduled
    /// wake-ups. 0 means the process would sleep until something outside it happens.</summary>
    public int ArmedTimers
    {
        get
        {
            lock (_gate)
            {
                return _timers.Count(timer => timer.DueAt is not null);
            }
        }
    }

    /// <inheritdoc/>
    public override DateTimeOffset GetUtcNow()
    {
        lock (_gate)
        {
            return _now;
        }
    }

    /// <inheritdoc/>
    /// <remarks>The timer never fires on its own: <see cref="Advance"/> runs it once the clock passes its due time.</remarks>
    public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
    {
        var timer = new ManualTimer(this, callback, state);
        lock (_gate)
        {
            _timers.Add(timer);
        }

        timer.Change(dueTime, period);
        return timer;
    }

    /// <summary>
    /// Moves the clock forward, then runs every timer that came due, earliest first, on the calling thread.
    /// </summary>
    /// <param name="by">How far.</param>
    /// <exception cref="InvalidOperationException">Timers kept coming due (a callback that re-arms itself with no
    /// delay would otherwise spin here forever).</exception>
    /// <remarks>Callbacks run outside the clock's lock, so a callback may re-arm its own timer; one that comes due
    /// again before the new time runs again within this call.</remarks>
    public void Advance(TimeSpan by)
    {
        lock (_gate)
        {
            _now += by;
        }

        for (var round = 0; ; round++)
        {
            if (round > 1000)
            {
                throw new InvalidOperationException("timers kept coming due: a callback re-arms itself with no delay");
            }

            ManualTimer? due;
            lock (_gate)
            {
                due = _timers.Where(timer => timer.DueAt <= _now).OrderBy(timer => timer.DueAt).FirstOrDefault();
                if (due is null)
                {
                    return;
                }

                due.TakeDue(_now);
                _fired++;
            }

            due.Callback(due.State);
        }
    }

    /// <summary>
    /// Sets or clears a timer's due time (called by <see cref="ManualTimer.Change"/>).
    /// </summary>
    /// <param name="timer">The timer.</param>
    /// <param name="dueTime">Time from now until it fires; <see cref="Timeout.InfiniteTimeSpan"/> disarms it.</param>
    /// <param name="period">Repeat period after each firing; <see cref="Timeout.InfiniteTimeSpan"/> for one shot.</param>
    internal void Schedule(ManualTimer timer, TimeSpan dueTime, TimeSpan period)
    {
        lock (_gate)
        {
            timer.DueAt = dueTime == Timeout.InfiniteTimeSpan ? null : _now + dueTime;
            timer.Period = period;
        }
    }

    /// <summary>
    /// Forgets a disposed timer.
    /// </summary>
    /// <param name="timer">The timer.</param>
    internal void Remove(ManualTimer timer)
    {
        lock (_gate)
        {
            _timers.Remove(timer);
        }
    }
}

/// <summary>A timer of a <see cref="ManualClock"/>: it fires only when the clock is moved past its due time.</summary>
/// <param name="clock">The clock that runs it.</param>
/// <param name="callback">What to run when it fires.</param>
/// <param name="state">The callback's argument.</param>
internal sealed class ManualTimer(ManualClock clock, TimerCallback callback, object? state) : ITimer
{
    /// <summary>What runs when it fires.</summary>
    public TimerCallback Callback { get; } = callback;

    /// <summary>The callback's argument.</summary>
    public object? State { get; } = state;

    /// <summary>When it fires next; <see langword="null"/> while dormant. Guarded by the clock's lock.</summary>
    public DateTimeOffset? DueAt { get; set; }

    /// <summary>Repeat period; <see cref="Timeout.InfiniteTimeSpan"/> for one shot. Guarded by the clock's lock.</summary>
    public TimeSpan Period { get; set; } = Timeout.InfiniteTimeSpan;

    /// <inheritdoc/>
    public bool Change(TimeSpan dueTime, TimeSpan period)
    {
        clock.Schedule(this, dueTime, period);
        return true;
    }

    /// <summary>
    /// Consumes one firing (caller holds the clock's lock): a one-shot timer goes dormant, a periodic one moves on.
    /// </summary>
    /// <param name="now">The clock's time.</param>
    public void TakeDue(DateTimeOffset now) => DueAt = Period == Timeout.InfiniteTimeSpan ? null : now + Period;

    /// <inheritdoc/>
    public void Dispose() => clock.Remove(this);

    /// <inheritdoc/>
    public ValueTask DisposeAsync()
    {
        Dispose();
        return ValueTask.CompletedTask;
    }
}

/// <summary>
/// Runs a <see cref="LazyProxy"/> over two in-process anonymous pipes (the same kind of handles a real MCP
/// client passes), with fake backends, a manual clock and a throwaway cache file.
/// </summary>
internal sealed class ProxyHarness : IAsyncDisposable
{
    /// <summary>The protocol version the harness client speaks.</summary>
    public const string Version = "2025-06-18";

    /// <summary>A cached initialize answer that is distinguishable from the fake backend's live one.</summary>
    public const string CachedInitializeResult = """{"protocolVersion":"2025-06-18","capabilities":{"tools":{"listChanged":true},"logging":{}},"serverInfo":{"name":"fake-cached","version":"1.0"}}""";

    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static readonly TimeSpan ReadTimeout = TimeSpan.FromSeconds(10);
    private readonly AnonymousPipeServerStream _clientToProxyWrite = new(PipeDirection.Out);
    private readonly AnonymousPipeClientStream _clientToProxyRead;
    private readonly AnonymousPipeServerStream _proxyToClientWrite = new(PipeDirection.Out);
    private readonly AnonymousPipeClientStream _proxyToClientRead;
    private readonly StreamWriter _writer;
    private readonly StreamReader _reader;
    private readonly string _directory;

    /// <summary>
    /// Starts a proxy session.
    /// </summary>
    /// <param name="idleTimeout">Idle timeout of the proxy (default 15 minutes).</param>
    /// <param name="warmCache">Pre-populate the cache with an initialize and a tools/list answer.</param>
    /// <param name="logToFile">Give the proxy a real event log at <see cref="LogFile"/> (read it with
    /// <see cref="ReadLog"/>); off by default, so tests that do not read the log write nothing.</param>
    public ProxyHarness(TimeSpan? idleTimeout = null, bool warmCache = false, bool logToFile = false)
    {
        _clientToProxyRead = new AnonymousPipeClientStream(PipeDirection.In, _clientToProxyWrite.ClientSafePipeHandle);
        _proxyToClientRead = new AnonymousPipeClientStream(PipeDirection.In, _proxyToClientWrite.ClientSafePipeHandle);
        _writer = new StreamWriter(_clientToProxyWrite, Utf8NoBom) { AutoFlush = true, NewLine = "\n" };
        _reader = new StreamReader(_proxyToClientRead, Utf8NoBom);
        _directory = Path.Combine(Path.GetTempPath(), "lazymcp-tests", Guid.NewGuid().ToString("N"));
        CacheFile = Path.Combine(_directory, "test.cache.json");
        LogFile = Path.Combine(_directory, "proxy.log");
        Cache = new ServerCache(CacheFile, "fingerprint-1", FileLog.Disabled);
        if (warmCache)
        {
            Cache.Record(Version, "initialize", CachedInitializeResult);
            Cache.Record(Version, "tools/list", FakeBackend.ToolsResult);
        }

        Proxy = new LazyProxy(Backends, Cache, Clock, idleTimeout ?? TimeSpan.FromMinutes(15), logToFile ? new FileLog(LogFile) : FileLog.Disabled);
        Run = Proxy.RunAsync(_clientToProxyRead, _proxyToClientWrite, CancellationToken.None);
    }

    /// <summary>Where the proxy's event log goes when the harness was created with <c>logToFile</c>.</summary>
    public string LogFile { get; }

    /// <summary>
    /// Reads the proxy's event log.
    /// </summary>
    /// <returns>Its lines; empty when nothing was logged (or logging is off).</returns>
    /// <exception cref="IOException">The file exists but cannot be read.</exception>
    public string[] ReadLog() => File.Exists(LogFile) ? File.ReadAllLines(LogFile) : [];

    /// <summary>
    /// Sends the version probe that Claude Code 2.1.322 sends before <c>initialize</c> on every connection
    /// (MCP 2026-07-28 era), shaped like its own: a <c>_meta</c> envelope with the protocol version it
    /// prefers, its client info and its capabilities.
    /// </summary>
    /// <param name="idRaw">The request id as raw JSON (a number or a quoted string).</param>
    /// <returns>A task that completes when the line is written.</returns>
    public Task SendDiscoverProbeAsync(string idRaw) =>
        SendAsync("""{"jsonrpc":"2.0","id":@ID,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"claude-code","version":"2.1.322"},"io.modelcontextprotocol/clientCapabilities":{"roots":{}}}}}""".Replace("@ID", idRaw));

    /// <summary>The hand-driven clock the proxy reads.</summary>
    public ManualClock Clock { get; } = new();

    /// <summary>The factory behind the proxy; inspect <see cref="FakeBackendFactory.Created"/>.</summary>
    public FakeBackendFactory Backends { get; } = new();

    /// <summary>The proxy's cache.</summary>
    public ServerCache Cache { get; }

    /// <summary>The cache file path (inside a per-test temp folder).</summary>
    public string CacheFile { get; }

    /// <summary>The proxy under test.</summary>
    public LazyProxy Proxy { get; }

    /// <summary>The proxy's RunAsync task; completes after the client ends its stream.</summary>
    public Task Run { get; }

    /// <summary>
    /// Sends one JSON-RPC line as the client.
    /// </summary>
    /// <param name="json">Single-line JSON.</param>
    /// <returns>A task that completes when the line is written.</returns>
    public Task SendAsync(string json) => _writer.WriteLineAsync(json);

    /// <summary>
    /// Sends an initialize request (id 1) with an identifiable clientInfo and waits for its answer.
    /// </summary>
    /// <returns>The <c>result</c> of the answer.</returns>
    /// <exception cref="TimeoutException">No answer within the read timeout.</exception>
    public async Task<JsonElement> InitializeAsync()
    {
        // Plain template + Replace: nested JSON closes several objects at once ("}}}"), which an
        // interpolated raw string cannot hold as literal text.
        await SendAsync("""{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"@V","capabilities":{"roots":{}},"clientInfo":{"name":"test-client","version":"9"}}}""".Replace("@V", Version));
        var reply = await ReadAsync();
        await SendAsync("""{"jsonrpc":"2.0","method":"notifications/initialized"}""");
        return reply.GetProperty("result");
    }

    /// <summary>
    /// Sends a tools/call request.
    /// </summary>
    /// <param name="id">Request id (number).</param>
    /// <param name="tool">Tool name; see <see cref="FakeBackend"/> for special names.</param>
    /// <returns>A task that completes when the line is written.</returns>
    public Task CallAsync(int id, string tool) =>
        SendAsync("""{"jsonrpc":"2.0","id":@ID,"method":"tools/call","params":{"name":"@TOOL","arguments":{}}}""".Replace("@ID", id.ToString()).Replace("@TOOL", tool));

    /// <summary>
    /// Reads the next line the proxy wrote to the client.
    /// </summary>
    /// <returns>The parsed message.</returns>
    /// <exception cref="TimeoutException">Nothing arrived within the read timeout.</exception>
    /// <exception cref="InvalidOperationException">The proxy closed its output.</exception>
    public async Task<JsonElement> ReadAsync()
    {
        var line = await _reader.ReadLineAsync().WaitAsync(ReadTimeout) ?? throw new InvalidOperationException("proxy output ended");
        using var document = JsonDocument.Parse(line);
        return document.RootElement.Clone();
    }

    /// <summary>
    /// Ends the client's stream (like a closed session) and waits for the proxy to finish.
    /// </summary>
    /// <returns>A task that completes when <see cref="Run"/> has completed.</returns>
    /// <exception cref="TimeoutException">The proxy did not finish in time.</exception>
    public async Task EndClientAsync()
    {
        await _writer.DisposeAsync();
        await Run.WaitAsync(ReadTimeout);
    }

    /// <summary>
    /// Polls a condition until it holds.
    /// </summary>
    /// <param name="condition">The condition.</param>
    /// <param name="what">Description used in the failure message.</param>
    /// <returns>A task that completes once the condition holds.</returns>
    /// <exception cref="TimeoutException">The condition did not hold within the read timeout.</exception>
    public static async Task EventuallyAsync(Func<bool> condition, string what)
    {
        var deadline = DateTime.UtcNow + ReadTimeout;
        while (!condition())
        {
            if (DateTime.UtcNow > deadline)
            {
                throw new TimeoutException($"timed out waiting for: {what}");
            }

            await Task.Delay(10);
        }
    }

    /// <summary>Ends the session if still running and deletes the temp folder.</summary>
    /// <returns>A task that completes when everything is released.</returns>
    public async ValueTask DisposeAsync()
    {
        try
        {
            await _writer.DisposeAsync();
            await Run.WaitAsync(ReadTimeout);
        }
        catch (Exception ex) when (ex is TimeoutException or ObjectDisposedException)
        {
        }

        await Proxy.DisposeAsync();
        _reader.Dispose();
        _clientToProxyRead.Dispose();
        _proxyToClientRead.Dispose();
        _proxyToClientWrite.Dispose();
        try
        {
            Directory.Delete(_directory, recursive: true);
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}

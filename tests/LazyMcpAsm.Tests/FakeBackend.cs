using System.Text.Json;
using System.Threading.Channels;

namespace LazyMcpAsm.Tests;

/// <summary>
/// An in-memory MCP server standing in for the real backend process. It answers on a background
/// task, like a process would, so the proxy's locking and ordering are exercised realistically.
/// </summary>
/// <remarks>
/// Tool names select behaviors: <c>echo</c>-like names answer at once; <c>hang</c> never answers;
/// <c>crash</c> exits with code 3; <c>ask</c> first sends the client a <c>roots/list</c> request (id
/// <c>srv-1</c>) and answers the call only after the client's reply comes back.
/// </remarks>
internal sealed class FakeBackend : IBackend
{
    /// <summary>The tool list the fake (and the warm caches in tests) advertise.</summary>
    public const string ToolsResult = """{"tools":[{"name":"echo","description":"echoes its name","inputSchema":{"type":"object"}}]}""";

    private readonly Channel<string> _inbox = Channel.CreateUnbounded<string>();
    private readonly List<string> _received = new();
    private readonly bool _failStart;
    private readonly Task? _initializeGate;
    private Action<string>? _onLine;
    private Action<int?>? _onExit;
    private int _exited;
    private string? _pendingAsk;

    /// <summary>
    /// Creates a not-yet-started fake.
    /// </summary>
    /// <param name="index">Creation order, used to make a distinct fake process id.</param>
    /// <param name="failStart">Make <see cref="Start"/> throw, like a missing executable.</param>
    /// <param name="initializeGate">When set, the initialize answer waits for this task (to observe the handshake window).</param>
    public FakeBackend(int index, bool failStart, Task? initializeGate)
    {
        ProcessId = 1000 + index;
        _failStart = failStart;
        _initializeGate = initializeGate;
    }

    /// <inheritdoc/>
    public int? ProcessId { get; }

    /// <summary>Whether the proxy stopped this instance.</summary>
    public bool Stopped { get; private set; }

    /// <summary>Every line the proxy sent, in order.</summary>
    public IReadOnlyList<string> Received
    {
        get
        {
            lock (_received)
            {
                return _received.ToArray();
            }
        }
    }

    /// <inheritdoc/>
    /// <exception cref="InvalidOperationException">The fake was created to fail its start.</exception>
    public void Start(Action<string> onLine, Action<int?> onExit)
    {
        if (_failStart)
        {
            throw new InvalidOperationException("simulated start failure");
        }

        _onLine = onLine;
        _onExit = onExit;
        _ = Task.Run(LoopAsync);
    }

    /// <inheritdoc/>
    public void Send(string line) => _inbox.Writer.TryWrite(line);

    /// <inheritdoc/>
    public Task StopAsync(TimeSpan grace)
    {
        Stopped = true;
        _inbox.Writer.TryComplete();
        return Task.CompletedTask;
    }

    /// <summary>Simulates the server process dying on its own.</summary>
    /// <param name="exitCode">The exit code to report.</param>
    public void Crash(int exitCode)
    {
        _inbox.Writer.TryComplete();
        Exit(exitCode);
    }

    /// <summary>Reports the exit at most once, like a real process.</summary>
    /// <param name="exitCode">The exit code.</param>
    private void Exit(int? exitCode)
    {
        if (Interlocked.Exchange(ref _exited, 1) == 0)
        {
            _onExit?.Invoke(exitCode);
        }
    }

    /// <summary>Emits one line to the proxy.</summary>
    /// <param name="line">The JSON-RPC line.</param>
    private void Emit(string line) => _onLine!(line);

    /// <summary>Emits a successful response.</summary>
    /// <param name="idRaw">Raw id to echo.</param>
    /// <param name="resultRaw">Raw result JSON.</param>
    private void Respond(string idRaw, string resultRaw) => Emit($$"""{"jsonrpc":"2.0","id":{{idRaw}},"result":{{resultRaw}}}""");

    /// <summary>Processes incoming lines until the proxy closes the inbox, then reports a clean exit.</summary>
    /// <returns>The loop task.</returns>
    private async Task LoopAsync()
    {
        await foreach (var line in _inbox.Reader.ReadAllAsync())
        {
            lock (_received)
            {
                _received.Add(line);
            }

            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            var hasId = root.TryGetProperty("id", out var id);
            if (!root.TryGetProperty("method", out var method))
            {
                // A response from the client to our roots/list request: finish the pending "ask" call.
                if (hasId && id.GetString() == "srv-1" && _pendingAsk is not null)
                {
                    Respond(_pendingAsk, """{"content":[{"type":"text","text":"roots-received"}]}""");
                    _pendingAsk = null;
                }

                continue;
            }

            if (!hasId)
            {
                continue; // notifications need no answer
            }

            var idRaw = id.GetRawText();
            switch (method.GetString())
            {
                case "initialize":
                    if (_initializeGate is not null)
                    {
                        await _initializeGate;
                    }

                    var version = root.GetProperty("params").GetProperty("protocolVersion").GetString();
                    Respond(idRaw, """{"protocolVersion":"@V","capabilities":{"tools":{"listChanged":true},"logging":{}},"serverInfo":{"name":"fake","version":"1.0"}}""".Replace("@V", version));
                    break;
                case "tools/list":
                    Respond(idRaw, ToolsResult);
                    break;
                case "logging/setLevel":
                    Respond(idRaw, "{}");
                    break;
                case "tools/call":
                    var name = root.GetProperty("params").GetProperty("name").GetString();
                    switch (name)
                    {
                        case "hang":
                            break;
                        case "crash":
                            Crash(3);
                            return;
                        case "ask":
                            _pendingAsk = idRaw;
                            Emit("""{"jsonrpc":"2.0","id":"srv-1","method":"roots/list","params":{}}""");
                            break;
                        default:
                            Respond(idRaw, $$"""{"content":[{"type":"text","text":"echo:{{name}}"}]}""");
                            break;
                    }

                    break;
                default:
                    Emit("""{"jsonrpc":"2.0","id":@ID,"error":{"code":-32601,"message":"method not found"}}""".Replace("@ID", idRaw));
                    break;
            }
        }

        Exit(0);
    }
}

/// <summary>Creates <see cref="FakeBackend"/> instances and remembers them for assertions.</summary>
internal sealed class FakeBackendFactory : IBackendFactory
{
    private readonly List<FakeBackend> _created = new();

    /// <summary>When set, newly created fakes fail to start.</summary>
    public bool FailStarts { get; set; }

    /// <summary>When set, newly created fakes delay their initialize answer until this task completes.</summary>
    public Task? InitializeGate { get; set; }

    /// <summary>Every fake created so far, in order.</summary>
    public IReadOnlyList<FakeBackend> Created
    {
        get
        {
            lock (_created)
            {
                return _created.ToArray();
            }
        }
    }

    /// <inheritdoc/>
    public IBackend Create()
    {
        lock (_created)
        {
            var backend = new FakeBackend(_created.Count, FailStarts, InitializeGate);
            _created.Add(backend);
            return backend;
        }
    }
}

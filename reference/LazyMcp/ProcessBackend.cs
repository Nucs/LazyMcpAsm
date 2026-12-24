using System.ComponentModel;
using System.Diagnostics;
using System.Text;
using System.Threading.Channels;

namespace LazyMcp;

/// <summary>
/// The real MCP server as a child process speaking newline-delimited JSON-RPC on stdin/stdout.
/// </summary>
/// <remarks>
/// <para>The process is put into a kill-on-close <see cref="JobObject"/> right after start, so it cannot
/// outlive this lazymcp process. Writes go through an unbounded channel drained by one writer task, so
/// <see cref="Send"/> never blocks the proxy's routing lock on a full pipe.</para>
/// <para>stderr is drained continuously (a full stderr pipe would stall the server) and only its last
/// lines are kept, to explain an unexpected exit in the log.</para>
/// <para>An optional <see cref="BackendStartHook"/> companion is started right after the server, joins the
/// same job, and therefore dies with it at the latest.</para>
/// </remarks>
internal sealed class ProcessBackend : IBackend
{
    private const int StderrTailLines = 20;
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);

    private readonly string _command;
    private readonly IReadOnlyList<string> _arguments;
    private readonly FileLog _log;
    private readonly BackendStartHook? _hook;
    private readonly string _serverName;
    private readonly Channel<string> _toProcess = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true });
    private readonly Queue<string> _stderrTail = new();
    private Process? _process;
    private JobObject? _job;
    private int _processId;

    /// <summary>
    /// Describes, but does not start, a backend process.
    /// </summary>
    /// <param name="command">Executable path.</param>
    /// <param name="arguments">Arguments, passed verbatim (no shell).</param>
    /// <param name="log">Where start/exit problems are reported.</param>
    /// <param name="hook">Companion to start after each start of this backend, or <see langword="null"/>.</param>
    /// <param name="serverName">The lazymcp <c>--name</c>, substituted for <c>{name}</c> in the hook's arguments.</param>
    public ProcessBackend(string command, IReadOnlyList<string> arguments, FileLog log, BackendStartHook? hook = null, string serverName = "")
    {
        _command = command;
        _arguments = arguments;
        _log = log;
        _hook = hook;
        _serverName = serverName;
    }

    /// <summary>Completes once the companion's start attempt finished (immediately when there is no hook);
    /// lets tests wait for it instead of sleeping.</summary>
    internal Task HookStarted { get; private set; } = Task.CompletedTask;

    /// <inheritdoc/>
    public int? ProcessId => _processId == 0 ? null : _processId;

    /// <inheritdoc/>
    /// <remarks>CreateNoWindow gives the child a hidden console of its own; lazymcp has none to share.</remarks>
    public void Start(Action<string> onLine, Action<int?> onExit)
    {
        var startInfo = new ProcessStartInfo(_command)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            // Explicit UTF-8 everywhere: the defaults follow the console code page, which would corrupt
            // non-ASCII text in tool calls and results.
            StandardInputEncoding = Utf8NoBom,
            StandardOutputEncoding = Utf8NoBom,
            StandardErrorEncoding = Utf8NoBom,
        };
        foreach (var argument in _arguments)
        {
            startInfo.ArgumentList.Add(argument);
        }

        var process = Process.Start(startInfo) ?? throw new InvalidOperationException($"could not start '{_command}'");
        _process = process;
        _processId = process.Id;
        try
        {
            _job = JobObject.CreateKillOnClose();
            _job.Assign(process);
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            // Still usable, just not crash-proof: a killed lazymcp would leave this process behind.
            _log.Write($"backend pid {_processId}: job object unavailable ({ex.Message}); it may outlive a killed proxy");
        }

        if (_hook is not null)
        {
            // Off the caller's thread: Start runs under the proxy's routing lock, which must never wait on
            // a process launch. The companion still wins the race it exists for: the backend first has to
            // boot (node: ~0.4 s) and finish the proxy's handshake before it can do anything visible.
            var hook = _hook;
            var backendProcessId = _processId;
            HookStarted = Task.Run(() => StartHook(hook, backendProcessId));
        }

        _ = WriteLoopAsync(process.StandardInput);
        _ = DrainStderrAsync(process.StandardError);
        _ = ReadLoopAsync(process, onLine, onExit);
    }

    /// <inheritdoc/>
    public void Send(string line) => _toProcess.Writer.TryWrite(line);

    /// <inheritdoc/>
    public async Task StopAsync(TimeSpan grace)
    {
        // Completing the channel makes the writer close stdin, which is how MCP stdio servers are told to exit.
        _toProcess.Writer.TryComplete();
        var process = _process;
        if (process is null)
        {
            return;
        }

        try
        {
            using var timeout = new CancellationTokenSource(grace);
            await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            try
            {
                process.Kill(entireProcessTree: true);
            }
            catch (Exception ex) when (ex is InvalidOperationException or Win32Exception)
            {
                // Already gone, or not ours to kill any more; closing the job below covers the rest.
            }
        }
        finally
        {
            _job?.Dispose();
        }
    }

    /// <summary>
    /// Starts the <see cref="BackendStartHook"/> companion for one backend start and binds it to the
    /// backend's job.
    /// </summary>
    /// <param name="hook">The companion to start.</param>
    /// <param name="backendProcessId">The backend's process id, substituted for <c>{pid}</c>.</param>
    /// <remarks>
    /// <para>Never throws: a companion that cannot start, or cannot join the job, is logged and the backend
    /// keeps serving. Without the job (backend already stopping, or job creation failed) the companion is
    /// left running; a well-behaved companion watches its backend and exits with it.</para>
    /// <para>No stdio is redirected and the proxy's own standard handles are non-inheritable
    /// (<see cref="StdioHandles"/>), so the companion can never hold the MCP client's pipes open.</para>
    /// </remarks>
    private void StartHook(BackendStartHook hook, int backendProcessId)
    {
        try
        {
            var startInfo = new ProcessStartInfo(hook.Command, hook.FormatArguments(backendProcessId, _serverName))
            {
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            // Our Process object only closes our handle when disposed; the companion keeps running.
            using var companion = Process.Start(startInfo) ?? throw new InvalidOperationException($"could not start '{hook.Command}'");
            try
            {
                _job?.Assign(companion);
            }
            catch (Exception ex) when (ex is Win32Exception or ObjectDisposedException)
            {
                _log.Write($"backend pid {backendProcessId}: on-backend-start companion pid {companion.Id} not bound to the job ({ex.Message})");
            }

            _log.Write($"backend pid {backendProcessId}: on-backend-start companion pid {companion.Id} started ({Path.GetFileName(hook.Command)})");
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            _log.Write($"backend pid {backendProcessId}: on-backend-start companion '{hook.Command}' failed to start: {ex.Message}");
        }
    }

    /// <summary>
    /// Writes queued lines to the server's stdin until the channel completes, then closes stdin.
    /// </summary>
    /// <param name="stdin">The process's redirected stdin.</param>
    /// <returns>A task that ends when stdin is closed.</returns>
    private async Task WriteLoopAsync(StreamWriter stdin)
    {
        try
        {
            stdin.AutoFlush = false;
            var reader = _toProcess.Reader;
            while (await reader.WaitToReadAsync().ConfigureAwait(false))
            {
                // Batch whatever is queued, then flush once: fewer pipe writes under bursts.
                while (reader.TryRead(out var line))
                {
                    await stdin.WriteAsync(line).ConfigureAwait(false);
                    await stdin.WriteAsync('\n').ConfigureAwait(false);
                }

                await stdin.FlushAsync().ConfigureAwait(false);
            }
        }
        catch (IOException)
        {
            // The server exited while we were writing; ReadLoopAsync reports the exit.
        }
        finally
        {
            try { stdin.Close(); } catch (IOException) { }
        }
    }

    /// <summary>
    /// Delivers stdout lines until the server's stdout ends, then reports the exit exactly once.
    /// </summary>
    /// <param name="process">The started process.</param>
    /// <param name="onLine">Line callback.</param>
    /// <param name="onExit">Exit callback.</param>
    /// <returns>A task that ends after <paramref name="onExit"/> ran.</returns>
    private async Task ReadLoopAsync(Process process, Action<string> onLine, Action<int?> onExit)
    {
        int? exitCode = null;
        try
        {
            while (await process.StandardOutput.ReadLineAsync().ConfigureAwait(false) is { } line)
            {
                if (line.Length > 0)
                {
                    onLine(line);
                }
            }

            await process.WaitForExitAsync().ConfigureAwait(false);
            exitCode = process.ExitCode;
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException)
        {
            _log.Write($"backend pid {_processId}: stdout failed: {ex.Message}");
        }
        finally
        {
            if (exitCode is not (null or 0))
            {
                string tail;
                lock (_stderrTail)
                {
                    tail = string.Join(" | ", _stderrTail);
                }

                _log.Write($"backend pid {_processId} exited with code {exitCode}; stderr tail: {tail}");
            }

            _toProcess.Writer.TryComplete();
            _job?.Dispose();
            onExit(exitCode);
        }
    }

    /// <summary>
    /// Reads stderr to the end, keeping only the last <see cref="StderrTailLines"/> lines.
    /// </summary>
    /// <param name="stderr">The process's redirected stderr.</param>
    /// <returns>A task that ends with stderr.</returns>
    private async Task DrainStderrAsync(StreamReader stderr)
    {
        try
        {
            while (await stderr.ReadLineAsync().ConfigureAwait(false) is { } line)
            {
                lock (_stderrTail)
                {
                    _stderrTail.Enqueue(line.Length > 300 ? line[..300] : line);
                    if (_stderrTail.Count > StderrTailLines)
                    {
                        _stderrTail.Dequeue();
                    }
                }
            }
        }
        catch (IOException)
        {
        }
    }
}

/// <summary>Creates <see cref="ProcessBackend"/> instances for one fixed command line.</summary>
/// <param name="command">Backend executable.</param>
/// <param name="arguments">Backend arguments.</param>
/// <param name="log">Shared event log.</param>
/// <param name="hook">Companion started after each backend start, or <see langword="null"/>.</param>
/// <param name="serverName">The lazymcp <c>--name</c>, passed to the hook as <c>{name}</c>.</param>
internal sealed class ProcessBackendFactory(string command, IReadOnlyList<string> arguments, FileLog log, BackendStartHook? hook = null, string serverName = "") : IBackendFactory
{
    /// <inheritdoc/>
    public IBackend Create() => new ProcessBackend(command, arguments, log, hook, serverName);
}

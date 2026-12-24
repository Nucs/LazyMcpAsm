namespace LazyMcp;

/// <summary>
/// One running instance of the real MCP server, seen as two line streams. The production
/// implementation is a child process (<see cref="ProcessBackend"/>); tests substitute an in-memory fake.
/// </summary>
/// <remarks>
/// An instance is single-use: it is started once, and after it exits or is stopped the proxy creates a
/// new one through <see cref="IBackendFactory"/> for the next request.
/// </remarks>
internal interface IBackend
{
    /// <summary>OS process id once started (for logs); <see langword="null"/> before start or for fakes without one.</summary>
    int? ProcessId { get; }

    /// <summary>
    /// Starts the server.
    /// </summary>
    /// <param name="onLine">Called once per stdout line, in order, on a background thread.</param>
    /// <param name="onExit">Called exactly once when the server is gone (its stdout ended), with the exit code
    /// when known. Called for intentional stops too; the proxy tells them apart itself.</param>
    /// <exception cref="InvalidOperationException">The server could not be started.</exception>
    /// <exception cref="System.ComponentModel.Win32Exception">The executable could not be launched.</exception>
    void Start(Action<string> onLine, Action<int?> onExit);

    /// <summary>
    /// Queues one line for the server's stdin; never blocks the caller.
    /// </summary>
    /// <param name="line">A complete JSON-RPC message without the trailing newline.</param>
    void Send(string line);

    /// <summary>
    /// Stops the server: closes its stdin, waits up to <paramref name="grace"/> for a clean exit, then kills
    /// it and everything it started.
    /// </summary>
    /// <param name="grace">How long a clean shutdown may take.</param>
    /// <returns>A task that completes once the server is gone.</returns>
    Task StopAsync(TimeSpan grace);
}

/// <summary>Creates fresh <see cref="IBackend"/> instances, one per (re)start of the real server.</summary>
internal interface IBackendFactory
{
    /// <summary>
    /// Creates a not-yet-started backend.
    /// </summary>
    /// <returns>A new instance; the caller owns it and must stop it.</returns>
    IBackend Create();
}

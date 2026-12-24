namespace LazyMcp;

/// <summary>
/// Entry point of lazymcp.exe: wires the options, cache, backend factory and proxy to this process's
/// stdio, and runs until the MCP client closes stdin.
/// </summary>
internal static class Program
{
    /// <summary>
    /// Runs one proxy session.
    /// </summary>
    /// <param name="args">See <see cref="ProxyOptions"/>.</param>
    /// <returns>0 after a normal session end, 1 on an unexpected failure, 2 on a bad command line.</returns>
    /// <remarks>
    /// lazymcp is a GUI-subsystem process (no console, so no conhost.exe per session). Errors therefore
    /// go to the log file: stdout carries MCP traffic only, and nobody reads stderr of a windowless process.
    /// </remarks>
    private static async Task<int> Main(string[] args)
    {
        if (!ProxyOptions.TryParse(args, out var options, out var error))
        {
            new FileLog(Path.Combine(ProxyOptions.DefaultRoot, "logs", "lazymcp.log")).Write($"bad command line ({string.Join(' ', args)}): {error}");
            return 2;
        }

        var log = new FileLog(options.LogFile);
        try
        {
            // Before any backend can start: the client's pipe handles must never leak into a backend.
            StdioHandles.MakeNonInheritable();
            var cache = new ServerCache(options.CacheFile, Fingerprint.Compute(options.BackendCommand, options.BackendArguments), log);
            var factory = new ProcessBackendFactory(options.BackendCommand, options.BackendArguments, log, options.OnBackendStart, options.Name);
            // The proxy schedules its own idle stop, and only while a backend runs: a session that never calls a
            // tool keeps this process asleep in its stdin read, with no timer to wake it (no periodic poll here).
            await using var proxy = new LazyProxy(factory, cache, TimeProvider.System, options.IdleTimeout, log);

            await using var input = Console.OpenStandardInput();
            await using var output = Console.OpenStandardOutput();
            await proxy.RunAsync(input, output, CancellationToken.None).ConfigureAwait(false);
            return 0;
        }
        catch (Exception ex)
        {
            log.Write($"fatal: {ex}");
            return 1;
        }
    }
}

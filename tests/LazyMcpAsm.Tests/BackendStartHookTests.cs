namespace LazyMcpAsm.Tests;

/// <summary>
/// The <c>--on-backend-start</c> companion: placeholder substitution, and real process starts through
/// <see cref="ProcessBackend"/> (cmd.exe stands in for both the backend and the companion, so the tests
/// need nothing but Windows).
/// </summary>
public sealed class BackendStartHookTests : IDisposable
{
    private static readonly string Cmd = Path.Combine(Environment.SystemDirectory, "cmd.exe");
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "lazymcp-tests", Guid.NewGuid().ToString("N"));

    /// <summary>Creates the per-test scratch folder; skips the tests elsewhere than on Windows.</summary>
    public BackendStartHookTests()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), Platform.ReferenceIsForWindows);
        Directory.CreateDirectory(_directory);
    }

    /// <summary>Every <c>{pid}</c> and <c>{name}</c> is replaced; other text stays verbatim.</summary>
    [Fact]
    public void FormatArguments_ReplacesEveryPlaceholder()
    {
        var hook = new BackendStartHook(@"C:\w.exe", "--client-pid {pid} --server-name {name} --again {pid}");

        Assert.Equal("--client-pid 4242 --server-name chrome-devtools --again 4242", hook.FormatArguments(4242, "chrome-devtools"));
    }

    /// <summary>The companion runs with the started backend's real process id and the server name.</summary>
    /// <returns>A task that completes when the test is done.</returns>
    [Fact]
    public async Task Companion_GetsTheBackendPidAndName()
    {
        var output = Path.Combine(_directory, "hook.txt");
        var hook = new BackendStartHook(Cmd, $"/c echo {{pid}} {{name}}>\"{output}\"");
        var backend = new ProcessBackend(Cmd, ["/c", "ping -n 6 127.0.0.1 >nul"], FileLog.Disabled, hook, "srv");

        backend.Start(_ => { }, _ => { });
        try
        {
            await backend.HookStarted.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
            var text = await WaitForFileAsync(output);

            Assert.Equal($"{backend.ProcessId} srv", text.Trim());
        }
        finally
        {
            await backend.StopAsync(TimeSpan.FromSeconds(1));
        }
    }

    /// <summary>A companion that cannot start is logged and never stops the backend.</summary>
    /// <returns>A task that completes when the test is done.</returns>
    [Fact]
    public async Task MissingCompanion_IsLogged_AndTheBackendStillRuns()
    {
        var logPath = Path.Combine(_directory, "s.log");
        var hook = new BackendStartHook(Path.Combine(_directory, "does-not-exist.exe"), "{pid}");
        var backend = new ProcessBackend(Cmd, ["/c", "ping -n 6 127.0.0.1 >nul"], new FileLog(logPath), hook, "srv");
        var exited = new TaskCompletionSource<int?>();

        backend.Start(_ => { }, code => exited.TrySetResult(code));
        try
        {
            await backend.HookStarted.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);

            Assert.Contains("failed to start", await File.ReadAllTextAsync(logPath, TestContext.Current.CancellationToken));
            Assert.False(exited.Task.IsCompleted, "the backend must keep running when its companion fails");
        }
        finally
        {
            await backend.StopAsync(TimeSpan.FromSeconds(1));
        }
    }

    /// <summary>Removes the scratch folder.</summary>
    public void Dispose()
    {
        try { Directory.Delete(_directory, recursive: true); } catch (IOException) { }
    }

    /// <summary>
    /// Waits until a file exists and has content (the companion is a separate process).
    /// </summary>
    /// <param name="path">File to wait for.</param>
    /// <returns>Its text.</returns>
    /// <exception cref="TimeoutException">Nothing appeared within 10 seconds.</exception>
    private static async Task<string> WaitForFileAsync(string path)
    {
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (DateTime.UtcNow < deadline)
        {
            try
            {
                if (File.Exists(path) && new FileInfo(path).Length > 0)
                {
                    return await File.ReadAllTextAsync(path);
                }
            }
            catch (IOException)
            {
                // cmd.exe may still hold the file open for writing; try again.
            }

            await Task.Delay(50);
        }

        throw new TimeoutException($"{path} did not appear");
    }
}

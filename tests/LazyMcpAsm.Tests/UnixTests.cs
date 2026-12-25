using System.Diagnostics;
using System.Runtime.Versioning;
using System.Text;
using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>
/// What is different on Linux and macOS: signals, scripts, the search on PATH, the user's folders, the modes of files,
/// and what a waiting proxy holds there. Everything the systems have in common is in the other classes.
/// </summary>
[UnsupportedOSPlatform("windows")]
public sealed class UnixTests : ProxyTest
{
    /// <summary>The mode of a program: everybody may run it, its owner may change it.</summary>
    private const UnixFileMode Executable = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute |
        UnixFileMode.GroupRead | UnixFileMode.GroupExecute | UnixFileMode.OtherRead | UnixFileMode.OtherExecute;

    /// <summary>Skips the tests on Windows, which has none of this.</summary>
    public UnixTests() => Assert.SkipWhen(OperatingSystem.IsWindows(), "about Linux and macOS");

    /// <summary>
    /// A signal that asks the proxy to end is the end of the session, as if the client had left: the server is gone
    /// first, and the exit code says which signal it was, as a shell would.
    /// </summary>
    /// <param name="signal">The signal's number.</param>
    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(15)]
    public void SignalToEnd_EndsTheServerFirst(int signal)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        Platform.Signal(session.Process, signal);
        Assert.True(session.Process.WaitForExit(20_000));
        Assert.Equal(128 + signal, session.Process.ExitCode);
        Assert.False(Folder.Servers()[0].Runs());
        Assert.Equal("client disconnected: stopping backend pid N", Folder.Events()[^1]);
    }

    /// <summary>
    /// A proxy that is killed cannot end anything any more. Its server is left without input, which ends every ordinary
    /// one; on Linux the kernel also ends one that ignores that.
    /// </summary>
    [Fact]
    public void KilledProxy_LeavesNoServer()
    {
        var command = OperatingSystem.IsLinux() ? Folder.Command("--stay") : Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        var server = Folder.Servers()[0];
        Assert.True(server.Runs());
        session.Process.Kill();
        Assert.True(server.Leaves());
    }

    /// <summary>
    /// A server that stays when its input ends is asked to end after two seconds (SIGTERM), so that it can still put its
    /// affairs in order, and is ended a second later when it does not.
    /// </summary>
    /// <param name="listens">Whether it does what it is asked.</param>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ServerThatStays_IsAskedBeforeItIsEnded(bool listens)
    {
        var asked = Path.Combine(Folder.Root, "asked");
        var server = Script("stubborn", $"""
            #!/bin/sh
            trap 'echo asked > "{asked}"{(listens ? "; exit 0" : "")}' TERM
            read hello
            echo '{Answer("lazymcp-init-1", """{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"s","version":"1"}}""")}'
            while read line; do echo '{Answer("1", """{"content":[{"type":"text","text":"here"}]}""").Replace("\"id\":\"1\"", "\"id\":1")}'; done
            while :; do sleep 0.05; done

            """);
        using var session = new ProxySession(Proxy.Assembly, Folder, [server]);
        Assert.Equal("here", session.Call("1", "x"));
        var watch = Stopwatch.StartNew();
        Assert.Equal(0, session.End());
        Assert.InRange(watch.Elapsed.TotalSeconds, listens ? 1.9 : 2.9, 7);
        Assert.True(File.Exists(asked));
        Assert.False(Folder.Servers()[0].Runs());
        Assert.Equal("backend pid N did not leave within 2 s: ending it", Folder.Events()[^1]);
    }

    /// <summary>
    /// A program named without a folder is found on PATH alone. The current folder does not count, not even where an empty
    /// entry of PATH asks for it: it is the client's, and may be a repository somebody else wrote.
    /// </summary>
    [Fact]
    public void ProgramOnThePath_WinsOverOneInTheCurrentFolder()
    {
        var folder = Directory.CreateDirectory(Path.Combine(Folder.Root, "on the path")).FullName;
        Script(Path.Combine("on the path", "my-server"), $"#!/bin/sh\nexec \"{SessionFolder.Server}\" --record \"{Folder.Record}\" \"$@\"\n");
        Script("my-server", "#!/bin/sh\nexit 7\n");
        var path = $":{Path.Combine(Folder.Root, "missing")}:{folder}::{Environment.GetEnvironmentVariable("PATH")}";
        using var session = new ProxySession(Proxy.Assembly, Folder, ["my-server", "two words"], variables: [("PATH", path)]);
        var answer = JsonNode.Parse(session.Request("1", "tools/call", ProxySession.ToolCall("arguments")))!["result"]!;
        Assert.Equal("two words", (string)answer["arguments"]![2]!);
        Assert.Equal(0, session.End());
        Assert.Single(Folder.Servers());
    }

    /// <summary>A file on PATH that may not be run does not hide the one behind it.</summary>
    [Fact]
    public void FileThatMayNotRun_IsPassedOverOnThePath()
    {
        var first = Directory.CreateDirectory(Path.Combine(Folder.Root, "first")).FullName;
        File.WriteAllText(Path.Combine(first, "fake-server"), "no program");
        var path = $"{first}:{AppContext.BaseDirectory}:{Environment.GetEnvironmentVariable("PATH")}";
        using var session = new ProxySession(Proxy.Assembly, Folder, ["fake-server", "--record", Folder.Record], variables: [("PATH", path)]);
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());
    }

    /// <summary>A script works as a server's command, also one that does not say what runs it: a shell would take it.</summary>
    /// <param name="first">Its first line.</param>
    [Theory]
    [InlineData("#!/bin/sh\n")]
    [InlineData("#!/usr/bin/env sh\n")]
    [InlineData("")]
    public void Script_WorksAsAServer(string first)
    {
        var script = Script("server script", $"{first}exec \"{SessionFolder.Server}\" --record \"{Folder.Record}\" \"$@\"\n");
        using var session = new ProxySession(Proxy.Assembly, Folder, [script, "two words", ""]);
        var answer = JsonNode.Parse(session.Request("1", "tools/call", ProxySession.ToolCall("arguments")))!["result"]!;
        Assert.Equal(["two words", ""], answer["arguments"]!.AsArray().Skip(2).Select(a => (string)a!));
        Assert.Equal(0, session.End());
    }

    /// <summary>A server that a signal ends is reported with the code a shell would give it.</summary>
    [Fact]
    public void ServerEndedByASignal_IsReportedWithItsCode()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        session.Send("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hang"}}""");
        using (var server = Process.GetProcessById(Folder.Servers()[0].Id))
        {
            Platform.Signal(server, 9);
        }

        AssertError(session.Answer("2"), 2, -32603, "lazymcp: the MCP server exited unexpectedly (code 137); retry the call");
        Assert.Equal("echo:y", session.Call("3", "y"));
        Assert.Equal(0, session.End());
    }

    /// <summary>--version and --help answer on stdout: a person asks, in a terminal.</summary>
    [Fact]
    public void VersionAndHelp_AnswerOnStdout()
    {
        var (code, output, error) = Run(["--version"]);
        Assert.Matches(@"^lazymcp \d+\.\d+\.\d+\n$", output);
        Assert.Equal((0, ""), (code, error));
        (code, output, error) = Run(["--help"]);
        Assert.StartsWith("usage: lazymcp --name <id>", output);
        Assert.Equal((0, ""), (code, error));
    }

    /// <summary>
    /// Without options for them, the cache and the log are where the system wants such files, or where the user has put
    /// them all, and nobody else can read them: a cache names a user's servers, a log says when they work.
    /// </summary>
    /// <param name="moved">Whether the user has moved the folders (XDG_CACHE_HOME, XDG_STATE_HOME; Linux only).</param>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void UsersFolders_AreTheSystems_AndPrivate(bool moved)
    {
        Assert.SkipWhen(moved && OperatingSystem.IsMacOS(), "macOS has no such variables");
        var home = Directory.CreateDirectory(Path.Combine(Folder.Root, "home")).FullName;
        var (cache, logs) = OperatingSystem.IsMacOS() ? ("Library/Caches/LazyMcp", "Library/Logs/LazyMcp")
            : moved ? ("../caches/lazymcp", "../states/lazymcp") : (".cache/lazymcp", ".local/state/lazymcp");
        (string, string)[] variables =
        [
            ("HOME", home), ("XDG_CACHE_HOME", moved ? Path.Combine(Folder.Root, "caches") : ""), ("XDG_STATE_HOME", moved ? Path.Combine(Folder.Root, "states") : ""),
        ];
        using var session = new ProxySession(Proxy.Assembly, Folder, Folder.Command(), variables: variables, ownFolders: false);
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list"));
        Assert.Equal(0, session.End());

        var (file, log) = (Path.Combine(home, cache, "fake.cache.json"), Path.Combine(home, logs, "fake.log"));
        Assert.Contains("\"tools/list\"", File.ReadAllText(file));
        Assert.Contains("client disconnected", File.ReadAllText(log));
        const UnixFileMode own = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        Assert.Equal((own, own), (File.GetUnixFileMode(file), File.GetUnixFileMode(log)));
        Assert.Equal(own | UnixFileMode.UserExecute, File.GetUnixFileMode(Path.GetDirectoryName(file)!));
        Assert.Equal(own | UnixFileMode.UserExecute, File.GetUnixFileMode(Path.GetDirectoryName(log)!));
    }

    /// <summary>A cache that may not be read is reported with the system's reason, and the next answers replace it.</summary>
    [Fact]
    public void UnreadableCache_IsReportedAndReplaced()
    {
        Assert.SkipWhen(Environment.IsPrivilegedProcess, "root may read everything");
        var command = Folder.Command();
        Folder.Warm(command);
        var file = Path.Combine(Folder.Cache, "fake.cache.json");
        File.SetUnixFileMode(file, UnixFileMode.None);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Assert.Equal(0, session.End());
        Assert.Equal("cache unreadable, ignoring it: Permission denied", Folder.RawEvents()[0]);
        Assert.Contains("\"initialize\"", File.ReadAllText(file));
    }

    /// <summary>A folder that may not be written is reported with the system's reason, and the session goes on.</summary>
    [Fact]
    public void FolderThatMayNotBeWritten_IsReported()
    {
        Assert.SkipWhen(Environment.IsPrivilegedProcess, "root may write everywhere");
        Directory.CreateDirectory(Folder.Cache);
        File.SetUnixFileMode(Folder.Cache, UnixFileMode.UserRead | UnixFileMode.UserExecute);
        using var session = new ProxySession(Proxy.Assembly, Folder, Folder.Command());
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Folder.WaitForEvent("cache write failed (the next session asks the server again): Permission denied");
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());
        File.SetUnixFileMode(Folder.Cache, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
    }

    /// <summary>Files, and nothing at all, work as stdin and stdout: scripts and health checks use them.</summary>
    [Fact]
    public void Files_WorkAsStdinAndStdout()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var (input, output) = (Path.Combine(Folder.Root, "in.txt"), Path.Combine(Folder.Root, "out.txt"));
        File.WriteAllText(input, string.Join('\n', ProxySession.InitializeLine, Initialized, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}""") + "\n");
        var line = string.Join(' ', ((string[])[ProxySession.PathOf(Proxy.Assembly), "--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command]).Select(argument => $"'{argument}'"));
        Assert.Equal((0, "", ""), Run(["-c", $"{line} < '{input}' > '{output}'"], "/bin/sh"));
        Assert.Equal(
        [
            $$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""", $$"""{"jsonrpc":"2.0","id":1,"result":{{SessionFolder.CachedTools}}}""",
        ], File.ReadAllLines(output));

        Assert.Equal((0, "", ""), Run(["-c", $"{line} < /dev/null > /dev/null"], "/bin/sh"));
        Assert.Equal((0, "", ""), Run(["-c", $"{line} <&- >&-"], "/bin/sh")); // both closed: a client that is gone already
    }

    /// <summary>
    /// Whoever wrote to the same pipe before the proxy finds it as it was: the proxy takes its output in pieces the pipe
    /// has room for, and puts it back.
    /// </summary>
    [Fact]
    public void StdoutThatIsShared_IsLeftAsItWas()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var line = string.Join(' ', ((string[])[ProxySession.PathOf(Proxy.Assembly), "--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command]).Select(argument => $"'{argument}'"));
        // Behind the proxy a program writes a megabyte into the pipe, and its reader begins a second later: a pipe that
        // does not wait would refuse most of it.
        var (code, output, _) = Run(["-c", $"{{ echo '{ProxySession.InitializeLine.Replace("'", "")}' | {line}; head -c 1000000 /dev/zero | tr '\\0' x; }} | {{ sleep 1; wc -c; }}"], "/bin/sh");
        Assert.Equal(0, code);
        Assert.Equal(1_000_000 + Encoding.UTF8.GetByteCount($$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""") + 1, int.Parse(output.Trim()));
    }

    /// <summary>
    /// A proxy that waits holds a few pages and one thread, and does nothing: the kernel's own counts show it on Linux.
    /// </summary>
    [Fact]
    public void WaitingProxy_HoldsAFewPages_AndDoesNothing()
    {
        Assert.SkipUnless(OperatingSystem.IsLinux(), "read from /proc");
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        session.Request("1", "tools/list");
        Thread.Sleep(200);
        var before = Status(session.Process.Id);
        Thread.Sleep(500);
        var after = Status(session.Process.Id);
        TestContext.Current.TestOutputHelper?.WriteLine($"{after["RssAnon"]} KB in RAM of its own, {after["VmRSS"]} KB in all, {after["VmSize"]} KB of address space, {after["Threads"]} threads");
        Assert.Equal(1, after["Threads"]);
        Assert.Equal(before["voluntary_ctxt_switches"], after["voluntary_ctxt_switches"]); // it was not even woken up
        // Its own pages, and of its file what it has used: a dozen pages of 4 KB, of which some systems have larger ones.
        Assert.InRange(after["RssAnon"] * 1024, 0, 12 * Environment.SystemPageSize);
        Assert.InRange(after["VmRSS"] * 1024, 0, 30 * Environment.SystemPageSize);
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// Reads the numbers in a process's status, a file of Linux.
    /// </summary>
    /// <param name="process">The process id.</param>
    /// <returns>The numbers by their names; those of memory are in KB.</returns>
    private static Dictionary<string, long> Status(int process) => File.ReadAllLines($"/proc/{process}/status")
        .Select(line => line.Split(':', 2))
        .Where(parts => long.TryParse(parts[1].Trim().Split(' ', '\t')[0], out _))
        .ToDictionary(parts => parts[0], parts => long.Parse(parts[1].Trim().Split(' ', '\t')[0]));

    /// <summary>
    /// Writes a script that can be run.
    /// </summary>
    /// <param name="name">Its name in the test's folder.</param>
    /// <param name="text">Its text.</param>
    /// <returns>Its path.</returns>
    private string Script(string name, string text)
    {
        var path = Path.Combine(Folder.Root, name);
        File.WriteAllText(path, text.ReplaceLineEndings("\n"));
        File.SetUnixFileMode(path, Executable);
        return path;
    }

    /// <summary>
    /// A server's answer.
    /// </summary>
    /// <param name="id">The request's id, a text.</param>
    /// <param name="result">The raw result.</param>
    /// <returns>The line.</returns>
    private static string Answer(string id, string result) => $$"""{"jsonrpc":"2.0","id":"{{id}}","result":{{result}}}""";

    /// <summary>
    /// Runs a program to its end, without input.
    /// </summary>
    /// <param name="arguments">Its arguments.</param>
    /// <param name="program">Its path, or null for the proxy.</param>
    /// <returns>Its exit code and all it wrote.</returns>
    /// <exception cref="TimeoutException">It did not end within 30 seconds.</exception>
    private (int Code, string Output, string Error) Run(string[] arguments, string? program = null)
    {
        var start = new ProcessStartInfo(program ?? ProxySession.PathOf(Proxy.Assembly))
        {
            UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        start.Environment["HOME"] = start.Environment["XDG_STATE_HOME"] = Folder.Root;
        foreach (var argument in arguments)
        {
            start.ArgumentList.Add(argument);
        }

        using var process = Process.Start(start)!;
        process.StandardInput.Close();
        var error = process.StandardError.ReadToEndAsync();
        var output = process.StandardOutput.ReadToEnd();
        if (!process.WaitForExit(30_000))
        {
            process.Kill();
            throw new TimeoutException(string.Join(' ', arguments));
        }

        return (process.ExitCode, output, error.Result);
    }
}

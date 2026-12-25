using System.Diagnostics;
using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>How the server and its companion are started: arguments, folder, environment, and what happens when it fails.</summary>
public sealed class LaunchTests : ProxyTest
{
    /// <summary>Why a test of a command file runs on Windows only: UnixTests has its counterpart, scripts.</summary>
    private const string OnlyWindows = "command files are Windows'";

    /// <summary>
    /// The server gets exactly the arguments, folder and environment the client gave: it cannot tell that a proxy
    /// stands before it.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ServerGets_ArgumentsFolderAndEnvironment_Unchanged(Proxy proxy)
    {
        var command = Folder.Command(
            "", "a b", "quote\"d", "\"", "back\\slash", "ends with \\", "ends\\\\", "é日本😀", "--name", "x", "--", "%PATH%", "^&|<>", "tab\tin", "'single'", "{pid}");
        using var session = new ProxySession(proxy, Folder, command, variables: [("LAZYMCP_TEST", "välue")]);
        var answer = JsonNode.Parse(session.Request("1", "tools/call", ProxySession.ToolCall("arguments")))!["result"]!;
        Assert.Equal(command[1..], answer["arguments"]!.AsArray().Select(a => (string)a!));
        Assert.Equal(Folder.Root, (string)answer["folder"]![0]!);
        Assert.Equal("välue", (string)answer["variable"]![0]!);
        Assert.Equal(0, session.End());
    }

    /// <summary>A program given by its bare name is looked up as the system does it, on the client's PATH.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ProgramWithoutAFolder_IsFoundOnThePath(Proxy proxy)
    {
        string[] command = ["fake-server", "--record", Folder.Record];
        var path = AppContext.BaseDirectory + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH");
        using var session = new ProxySession(proxy, Folder, command, variables: [("PATH", path)]);
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());
    }

    /// <summary>A batch file works as a server's command: npm's shims are batch files.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void BatchFile_WorksAsAServer(Proxy proxy)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), OnlyWindows);
        var shim = Path.Combine(Folder.Root, "server shim.cmd");
        File.WriteAllText(shim, $"@\"{SessionFolder.Server}\" --record \"{Folder.Record}\" %*\r\n");
        using var session = new ProxySession(proxy, Folder, [shim, "two words"]);
        var answer = JsonNode.Parse(session.Request("1", "tools/call", ProxySession.ToolCall("arguments")))!["result"]!;
        Assert.Equal("two words", (string)answer["arguments"]![2]!);
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A command file named without its folder, as MCP clients take it (<c>npx</c>), is found on PATH and knows its own
    /// folder, where npm's command files look for the program they start. One of the same name in the current folder is
    /// left alone: that folder is the client's, and may be a repository somebody else wrote.
    /// </summary>
    /// <param name="name">What the command line says.</param>
    /// <param name="file">The file on PATH.</param>
    /// <remarks>The C# proxy starts <c>x.cmd</c> in a way that hides its folder from it, and does not find <c>x</c>.</remarks>
    [Theory]
    [InlineData("my-server", "my-server.cmd")]
    [InlineData("my-server", "my-server.bat")]
    [InlineData("my-server.cmd", "my-server.cmd")]
    [InlineData("MY-SERVER.CMD", "my-server.cmd")]
    [InlineData("my-server.bat", "my-server.bat")]
    [InlineData("my.server-1.2", "my.server-1.2.cmd")]
    public void CommandFileWithoutAFolder_IsFoundOnThePathAlone(string name, string file)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), OnlyWindows);
        var folder = Directory.CreateDirectory(Path.Combine(Folder.Root, "on the path")).FullName;
        File.WriteAllText(Path.Combine(folder, "its file.txt"), "");
        File.WriteAllText(Path.Combine(folder, file), $"@if not exist \"%~dp0its file.txt\" exit /b 9\r\n@\"{SessionFolder.Server}\" --record \"{Folder.Record}\" %*\r\n");
        File.WriteAllText(Path.Combine(Folder.Root, file), "@exit /b 7\r\n");
        using var session = new ProxySession(Proxy.Assembly, Folder, [name, "two words"], variables: [("PATH", Environment.GetEnvironmentVariable("PATH") + ";" + folder)]);
        var answer = JsonNode.Parse(session.Request("1", "tools/call", ProxySession.ToolCall("arguments")))!["result"]!;
        Assert.Equal("two words", (string)answer["arguments"]![2]!);
        Assert.Equal(0, session.End());
        Assert.Single(Folder.Servers());
    }

    /// <summary>A program wins over a command file of the same name, wherever on PATH the two are: Windows' own order.</summary>
    [Fact]
    public void ProgramWithoutAFolder_WinsOverACommandFile()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), OnlyWindows);
        var folder = Directory.CreateDirectory(Path.Combine(Folder.Root, "first")).FullName;
        File.WriteAllText(Path.Combine(folder, "fake-server.cmd"), "@exit /b 7\r\n");
        var path = $"{folder};{AppContext.BaseDirectory};{Environment.GetEnvironmentVariable("PATH")}";
        using var session = new ProxySession(Proxy.Assembly, Folder, ["fake-server", "--record", Folder.Record], variables: [("PATH", path)]);
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// When the program cannot be started, each call says so, and the session goes on: the file may be back at the
    /// next call.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void MissingProgram_FailsTheCall_AndNothingElse(Proxy proxy)
    {
        var missing = Path.Combine(Folder.Root, "é missing.exe");
        using var session = new ProxySession(proxy, Folder, [missing, "arg"]);
        for (var i = 1; i <= 3; i++)
        {
            var text = session.Call($"{i}", "x");
            Assert.StartsWith("error: lazymcp: the MCP server could not be started: ", text);
            Assert.Contains(missing, text);
        }

        Assert.Equal("""{"jsonrpc":"2.0","id":4,"result":{}}""", session.Request("4", "ping"));
        Assert.Equal(0, session.End());
        Assert.Equal(3, Folder.Events().Count(e => e.StartsWith("backend failed to start: ", StringComparison.Ordinal) && e.Contains(missing)));
        Assert.Empty(session.Rest());
    }

    /// <summary>A program the system refuses to run gives its reason in words, too.</summary>
    [Fact]
    public void ProgramThatIsNone_FailsTheCall_WithTheSystemsReason()
    {
        var broken = Path.Combine(Folder.Root, "broken.exe");
        File.WriteAllText(broken, "this is no program");
        using var session = new ProxySession(Proxy.Assembly, Folder, [broken]);
        // The system's own sentence, on Windows in the user's language, as .NET gets it for the same file.
        var code = Assert.Throws<System.ComponentModel.Win32Exception>(() => Process.Start(new ProcessStartInfo(broken) { UseShellExecute = false })).NativeErrorCode;
        var expected = new System.ComponentModel.Win32Exception(code).Message;
        Assert.Equal($"error: lazymcp: the MCP server could not be started: cannot start '{broken}': {expected}", session.Call("1", "x"));
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A bad command line ends the program with code 2, and lazymcp.log in the user's folder says why: Windows gives it no
    /// console to say it on. Elsewhere it is said on stderr as well. Not run for the reference, which asks Windows for
    /// that folder and not the environment: it would write into the user's real log.
    /// </summary>
    [Fact]
    public void BadCommandLine_LeavesWithCodeTwo_AndSaysWhy()
    {
        (string[] Arguments, string Reason)[] cases =
        [
            ([], "--name is required and may only contain letters, digits, '.', '_' and '-'"), (["--name", "x"], "missing backend command: append '-- <command> [args...]'"),
            (["--name", "é x", "--bogus", "1", "--", "node"], "unknown option '--bogus'"), (["--name", "x", "--idle-minutes", "-3", "--", "node"], "--idle-minutes must be a non-negative number, got '-3'"),
        ];
        foreach (var (arguments, reason) in cases)
        {
            var start = new ProcessStartInfo(ProxySession.PathOf(Proxy.Assembly))
            {
                UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = !OperatingSystem.IsWindows(),
            };
            start.Environment["LOCALAPPDATA"] = start.Environment["XDG_STATE_HOME"] = start.Environment["HOME"] = Folder.Root;
            foreach (var argument in arguments)
            {
                start.ArgumentList.Add(argument);
            }

            using var process = Process.Start(start)!;
            Assert.True(process.WaitForExit(20_000));
            Assert.Equal(2, process.ExitCode);
            Assert.Equal("", process.StandardOutput.ReadToEnd());
            if (!OperatingSystem.IsWindows())
            {
                Assert.StartsWith($"lazymcp: {reason}\nusage: lazymcp --name <id>", process.StandardError.ReadToEnd());
            }
        }

        var log = File.ReadAllLines(Path.Combine(Folder.Root, OperatingSystem.IsWindows() ? @"LazyMcp\logs" : OperatingSystem.IsMacOS() ? "Library/Logs/LazyMcp" : "lazymcp", "lazymcp.log"));
        Assert.Equal(cases.Length, log.Length);
        for (var i = 0; i < cases.Length; i++)
        {
            Assert.Contains("] bad command line (", log[i]);
            Assert.EndsWith("): " + cases[i].Reason, log[i]);
            Assert.All(cases[i].Arguments, argument => Assert.Contains(argument, log[i]));
        }
    }

    /// <summary>
    /// The companion starts with each server, gets that server's process id, and ends with it at the latest.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    /// <exception cref="TimeoutException">A companion never wrote its report: it did not start.</exception>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Companion_StartsAndEndsWithItsServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var report = Path.Combine(Folder.Root, "companion {pid}.txt");
        string[] options = ["--on-backend-start", SessionFolder.Server, "--on-backend-start-args", $"--companion \"{report}\" --server {{pid}} --for {{name}} \"{{name}}: {{pid}}{{pi\" {{ {{}}"];
        using var session = new ProxySession(proxy, Folder, command, options: options);
        session.Initialize();
        Assert.Equal("""{"jsonrpc":"2.0","id":1,"result":{}}""", session.Request("1", "ping"));
        Assert.Empty(Folder.RawEvents()); // nothing runs before a server does

        Assert.Equal("echo:x", session.Call("2", "x"));
        Folder.WaitForEvent("companion pid");
        var server = Folder.Servers()[0];
        Assert.Contains($"backend pid N: on-backend-start companion pid N started ({Path.GetFileName(SessionFolder.Server)})", Folder.Events());
        var lines = ReadWhenThere(report.Replace("{pid}", $"{server.Id}"));
        Assert.Equal(["--server", $"{server.Id}", "--for", "fake", $"fake: {server.Id}{{pi", "{", "{}"], lines[1..]);
        var companion = new KnownProcess(int.Parse(lines[0]), DateTime.Now);
        Assert.True(companion.Runs());

        Assert.StartsWith("error:", session.Call("3", "crash"));
        Assert.True(companion.Leaves()); // its server is gone, so it is, too
        Assert.Equal("echo:y", session.Call("4", "y"));
        var second = Folder.Servers()[1];
        var next = new KnownProcess(int.Parse(ReadWhenThere(report.Replace("{pid}", $"{second.Id}"))[0]), DateTime.Now);
        Assert.Equal(0, session.End());
        Assert.False(second.Runs());
        Assert.True(next.Leaves());
    }

    /// <summary>A companion that cannot start is reported and stops nothing.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void MissingCompanion_StopsNothing(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var missing = OperatingSystem.IsWindows() ? @"C:\no such\watcher.exe" : "/no such/watcher";
        using var session = new ProxySession(proxy, Folder, command, options: ["--on-backend-start", missing]);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        Folder.WaitForEvent($"on-backend-start companion '{missing}' failed to start: ");
        Assert.Equal("echo:y", session.Call("2", "y"));
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// Many sessions of a new server open at once, as after an upgrade: every one is answered, and the files they all
    /// write, the cache and the log, are whole. Not run for the reference: two of its log lines may land on the same
    /// place in the file.
    /// </summary>
    [Fact]
    public void ManySessionsAtOnce_ShareOneCacheFile()
    {
        var command = Folder.Command();
        Parallel.For(0, 12, new ParallelOptions { MaxDegreeOfParallelism = 12 }, _ =>
        {
            using var session = new ProxySession(Proxy.Assembly, Folder, command);
            Assert.Contains("\"name\":\"fake\"", session.Initialize());
            Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list"));
            Assert.Equal(0, session.End());
        });

        Assert.Equal(["fake.cache.json"], Directory.GetFiles(Folder.Cache).Select(Path.GetFileName)); // no temporary file stayed
        var started = Folder.Servers().Length;
        using var later = new ProxySession(Proxy.Assembly, Folder, command);
        Assert.Contains("\"name\":\"fake\"", later.Initialize());
        Assert.Contains("\"name\":\"echo\"", later.Request("1", "tools/list"));
        Assert.Equal(0, later.End());
        Assert.Equal(started, Folder.Servers().Length); // it needed no server
    }

    /// <summary>
    /// The log is cut off at 256 KB: the old one is kept once, as .old.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Log_IsRenamedWhenItIsFull(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        Directory.CreateDirectory(Folder.Logs);
        var line = $"2026-12-24 00:00:00.000 [1] {new string('x', 1000)}\n";
        File.WriteAllText(Path.Combine(Folder.Logs, "fake.log"), string.Concat(Enumerable.Repeat(line, 260)));
        File.WriteAllText(Path.Combine(Folder.Logs, "fake.log.old"), "older");
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());

        Assert.Equal("backend pid N started (on demand: tools/call)", Folder.Events()[0]);
        Assert.Equal(260 * line.Length, new FileInfo(Path.Combine(Folder.Logs, "fake.log.old")).Length);
    }

    /// <summary>
    /// Waits for a file another process is about to write.
    /// </summary>
    /// <param name="path">The file.</param>
    /// <returns>Its lines.</returns>
    /// <exception cref="TimeoutException">It did not appear within 20 seconds.</exception>
    private static string[] ReadWhenThere(string path)
    {
        for (var watch = Stopwatch.StartNew(); !File.Exists(path); Thread.Sleep(10))
        {
            if (watch.Elapsed > TimeSpan.FromSeconds(20))
            {
                throw new TimeoutException($"no {path}");
            }
        }

        return File.ReadAllLines(path);
    }
}

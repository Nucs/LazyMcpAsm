using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using LazyMcpAsm.Native;

namespace LazyMcpAsm.Tests;

/// <summary>
/// The kinds of stdin and stdout a client may hand over, beyond the ordinary pipes of the other tests, and what a
/// waiting proxy costs.
/// </summary>
[Collection(Alone.Name)]
[System.Runtime.Versioning.SupportedOSPlatform("windows")]
public sealed class RawStdioTests : ProxyTest
{
    /// <summary>
    /// Pipes opened for overlapped use and pipes that keep messages apart work like ordinary ones. Node opens the
    /// first kind on request; reading one without an OVERLAPPED would return garbage. Not run for the reference, whose
    /// session ends at the first line that comes through a pipe of the second kind.
    /// </summary>
    /// <param name="overlapped">Whether the proxy's ends are opened for overlapped use.</param>
    /// <param name="message">Whether the pipes keep messages apart.</param>
    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    [InlineData(false, false)]
    public void UnusualPipes_WorkLikeOrdinaryOnes(bool overlapped, bool message)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var name = $"lazymcp-test-{Environment.ProcessId}-{overlapped}-{message}";
        var mode = message ? PipeTransmissionMode.Message : PipeTransmissionMode.Byte;
        using var toProxy = new NamedPipeServerStream(name + "-in", PipeDirection.Out, 1, mode, PipeOptions.None, 65536, 65536);
        using var fromProxy = new NamedPipeServerStream(name + "-out", PipeDirection.In, 1, mode, PipeOptions.None, 65536, 65536);
        Process process;
        using (var input = RawProcess.OpenPipe(name + "-in", read: true, overlapped, message))
        using (var output = RawProcess.OpenPipe(name + "-out", read: false, overlapped, message))
        {
            process = RawProcess.Start(ProxySession.PathOf(Proxy.Assembly), ["--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command], input, output);
        }

        using (process)
        {
            toProxy.WaitForConnection(); // both are connected already; .NET wants to be told
            fromProxy.WaitForConnection();
            void Send(string text) => toProxy.Write(Encoding.UTF8.GetBytes(text));
            using var reader = new StreamReader(fromProxy, Encoding.UTF8);
            Send(ProxySession.InitializeLine + "\n");
            Assert.Contains("\"cached\"", reader.ReadLine());
            Send("""{"jsonrpc":"2.0","id":1,"met"""); // one line in two writes
            Thread.Sleep(50);
            Send("hod\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"); // and its end with the next line
            Assert.Equal("""{"jsonrpc":"2.0","id":1,"result":{}}""", reader.ReadLine());
            Assert.Equal("""{"jsonrpc":"2.0","id":2,"result":{}}""", reader.ReadLine());
            Send($$"""{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{ProxySession.ToolCall("x", "\"" + new string('p', 300_000) + "\"")}}}""" + "\n");
            Assert.Equal("echo:x", ProxySession.TextOf(reader.ReadLine()!));
            Send($$"""{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{{ProxySession.ToolCall("big", """{"bytes":400000}""")}}}""" + "\n");
            Assert.Equal(400_000, ProxySession.TextOf(reader.ReadLine()!).Length);

            toProxy.Dispose();
            Assert.Null(reader.ReadLine());
            Assert.True(process.WaitForExit(10_000));
            Assert.Equal(0, process.ExitCode);
        }

        Assert.False(ProxySession.Runs(Folder.ServerIds()[0]));
    }

    /// <summary>Files work, too, which makes a session easy to repeat from a shell.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Files_WorkAsStdinAndStdout(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var (input, output) = (Path.Combine(Folder.Root, "in.txt"), Path.Combine(Folder.Root, "out.txt"));
        File.WriteAllText(input, ProxySession.InitializeLine + "\n" + string.Concat(Enumerable.Range(1, 5000).Select(i => $$"""{"jsonrpc":"2.0","id":{{i}},"method":"ping"}""" + "\r\n")));
        var line = string.Join(' ', ((string[])[ProxySession.PathOf(proxy), "--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command]).Select(CRuntime.Quote));
        using var shell = Process.Start(new ProcessStartInfo("cmd.exe", $"/d /s /c \"{line} < \"{input}\" > \"{output}\"\"") { UseShellExecute = false, CreateNoWindow = true })!;
        Assert.True(shell.WaitForExit(20_000));
        Assert.Equal(0, shell.ExitCode);

        var lines = File.ReadAllText(output).Split('\n');
        Assert.Equal(5002, lines.Length); // the last one is empty: behind the last newline
        Assert.Contains("\"cached\"", lines[0]);
        Assert.Equal(Enumerable.Range(1, 5000).Select(i => $$$"""{"jsonrpc":"2.0","id":{{{i}}},"result":{}}"""), lines[1..^1]);
    }

    /// <summary>
    /// A client that writes nothing, which ends a read without giving it anything, has not left: a pipe's end is an
    /// error, not an empty read.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void WritingNothing_IsNotTheEndOfTheSession(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        var pipe = ((FileStream)session.Process.StandardInput.BaseStream).SafeFileHandle;
        for (var i = 1; i <= 3; i++)
        {
            Assert.True(RawProcess.WriteNothing(pipe));
            Assert.True(RawProcess.WriteNothing(pipe));
            session.SendBytes("""{"jsonrpc":"2.0","""u8);
            Thread.Sleep(20);
            Assert.True(RawProcess.WriteNothing(pipe));
            session.SendBytes(Encoding.UTF8.GetBytes($"\"id\":{i},\"method\":\"ping\"}}\n"));
            Assert.Equal($$$"""{"jsonrpc":"2.0","id":{{{i}}},"result":{}}""", session.Next());
        }

        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A client may run the proxy in a job of its own, as sandboxes do. The server's job goes inside that one, and
    /// a killed proxy still takes its server along.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void InsideAJobOfTheClients_NothingChanges(Proxy proxy)
    {
        var command = Folder.Command("--stay");
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        if (!RawProcess.PutIntoAJob(session.Process))
        {
            Assert.Skip("these tests run inside a job already, and Windows does not put this kind into another");
        }

        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.DoesNotContain(Folder.Events(), e => e.Contains("job object unavailable"));
        var server = Folder.ServerIds()[0];
        session.Process.Kill();
        Assert.Throws<EndOfStreamException>(session.Next);
        Assert.True(ProxySession.Leaves(server));
    }

    /// <summary>
    /// Where Windows refuses the server a job of its own, the server runs without one and the log says so. And a
    /// server inherits its own three pipe ends only: a pipe of the client's that it held would never end. Runs in
    /// this process, through the native library, where a refusing job can be handed out.
    /// </summary>
    [Fact]
    public unsafe void WithoutAJob_TheServerRunsAllTheSame_AndInheritsNothing()
    {
        var command = Folder.Command();
        using var output = new AnonymousPipeServerStream(PipeDirection.In);
        using var probe = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
        var line = "lazymcp.exe " + string.Join(' ', ((string[])["--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command]).Select(CRuntime.Quote));
        using (new NativeOptions(line)) // holds the library's one command line for this test
        {
            Exports.NativeSessionOpen((void*)output.ClientSafePipeHandle.DangerousGetHandle(), 0, 1);
            var call = Encoding.UTF8.GetBytes("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x"}}""" + "\n");
            fixed (byte* text = call)
            {
                Exports.NativeSessionLine(text, (nuint)call.Length - 1);
            }

            using var reader = new StreamReader(output, Encoding.UTF8, false, 1024, leaveOpen: true);
            Assert.Equal("echo:x", ProxySession.TextOf(reader.ReadLine()!));
            var server = Folder.ServerIds()[0];
            probe.DisposeLocalCopyOfClientHandle(); // the only other copy would be the server's
            Assert.Equal(-1, probe.ReadByte());
            Assert.True(ProxySession.Runs(server));

            Exports.NativeSessionEnd();
            Assert.False(ProxySession.Runs(server)); // it is told to leave as usual
        }

        Assert.Contains(Folder.Events(), e => e.StartsWith("backend pid N: job object unavailable (", StringComparison.Ordinal) && e.EndsWith("); it may outlive a killed proxy", StringComparison.Ordinal));
    }

    /// <summary>
    /// What the program is for. A waiting proxy has one thread, commits no more than an empty program that waits (half a
    /// megabyte, which is the Windows loader's), keeps next to nothing in RAM, and does nothing at all: no context switch
    /// and no CPU cycle while it is watched. It is as idle after its server was stopped, and with a server running that
    /// nobody uses.
    /// </summary>
    [Fact]
    public void WaitingProxy_CostsNothing()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var fresh = new ProxySession(Proxy.Assembly, Folder, command);
        fresh.Initialize();
        fresh.Request("1", "tools/list");
        using var stopped = new ProxySession(Proxy.Assembly, Folder, command, idleMinutes: "0.005");
        stopped.Initialize();
        Assert.Equal("echo:x", stopped.Call("1", "x"));
        Folder.WaitForEvent("idle for");
        Assert.True(ProxySession.Leaves(Folder.ServerIds()[0]));
        using var running = new ProxySession(Proxy.Assembly, Folder, command);
        running.Initialize();
        Assert.Equal("echo:x", running.Call("1", "x"));
        using var input = new AnonymousPipeServerStream(PipeDirection.Out, HandleInheritability.Inheritable);
        using var output = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
        using var empty = RawProcess.Start(LaunchCostTests.Floor, [], input.ClientSafePipeHandle, output.ClientSafePipeHandle);
        input.DisposeLocalCopyOfClientHandle(); // so that it ends with this test
        Thread.Sleep(1500); // the companions of a start: closing handles, giving pages back

        var before = RawProcess.Snapshot();
        Thread.Sleep(4000);
        var after = RawProcess.Snapshot();
        foreach (var (name, session, threads) in new[] { ("fresh", fresh, 1), ("after a server", stopped, 1), ("with a server", running, 2) })
        {
            var (a, b) = (before[session.Process.Id], after[session.Process.Id]);
            Assert.True(b.Switches == a.Switches && b.Cycles == a.Cycles, $"{name}: {b.Switches - a.Switches} context switches, {b.Cycles - a.Cycles} cycles in 4 seconds");
            Assert.True(RawProcess.OwnThreads(session.Process) == threads, $"{name}: {RawProcess.OwnThreads(session.Process)} threads of its own, {b.Threads} in all");
            Assert.True(b.Commit < 1 << 20, $"{name}: {b.Commit} bytes committed");
        }

        Assert.Equal(1, after[fresh.Process.Id].Threads); // nothing gave Windows a reason for one of its own
        Assert.InRange(after[fresh.Process.Id].Commit, 0, after[empty.Id].Commit + (32 << 10)); // some pages more or less, from one start to the next
        AssertNearlyEmpty(after[fresh.Process.Id]);
        AssertNearlyEmpty(after[stopped.Process.Id]);
        foreach (var session in new[] { fresh, stopped, running })
        {
            Assert.Equal("""{"jsonrpc":"2.0","id":9,"result":{}}""", session.Request("9", "ping")); // and it is there at once
            Assert.Equal(0, session.End());
        }
    }

    /// <summary>
    /// Threads the proxy never asked for run in it now and then: Windows sends one into every process five and ten minutes
    /// after its start, and nearly every proxy lives longer than that. Such a thread fetches pages, and gives them back when
    /// it leaves; without that a waiting copy would keep eight times as much in RAM for the rest of its life.
    /// </summary>
    [Fact]
    public void ThreadThatLeaves_GivesThePagesBack()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        session.Request("1", "tools/list");
        Thread.Sleep(500);
        for (var i = 0; i < 3; i++)
        {
            RawProcess.RunThread(session.Process, "GetTickCount64");
            Thread.Sleep(100); // its last steps, which it takes after it has given the pages back
            AssertNearlyEmpty(RawProcess.Snapshot()[session.Process.Id]);
        }

        Assert.Equal("""{"jsonrpc":"2.0","id":9,"result":{}}""", session.Request("9", "ping"));
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// Checks that a waiting proxy has given its pages back.
    /// </summary>
    /// <param name="row">The kernel's numbers about it.</param>
    private static void AssertNearlyEmpty(RawProcess.Row row) =>
        Assert.True(row.PrivateWorkingSet <= 100 << 10 && row.WorkingSet <= 300 << 10, $"{row.PrivateWorkingSet >> 10} KB in RAM of its own, {row.WorkingSet >> 10} KB in all");
}

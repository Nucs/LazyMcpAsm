using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Much data, and partners that do not read: the cases in which a proxy between two pipes can stall, mix lines or
/// fill the memory.
/// </summary>
public sealed class TransferTests : ProxyTest
{
    /// <summary>A call and a result of many megabytes arrive whole. A screenshot is a line of that size.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void LargeMessages_ArriveWhole(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        var text = new StringBuilder();
        for (var i = 0; text.Length < 5_000_000; i++)
        {
            text.Append(i % 7 == 0 ? "é" : "0123456789").Append(i);
        }

        var call = """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x","arguments":{"text":" """ + text + "\"}}}";
        session.Send(call);
        Assert.Equal("echo:x", ProxySession.TextOf(session.Answer("1")));
        var big = session.Call("2", "big", """{"bytes":20000000}""");
        Assert.Equal(20_000_000, big.Length);
        Assert.Equal("echo:y", session.Call("3", "y"));
        Assert.Equal(0, session.End());
        Assert.True(Assert.Single(Folder.Received())[2] == call, "the server got another text than the client sent");
    }

    /// <summary>
    /// A client may write thousands of requests before it reads one answer. A proxy that waited for the client to
    /// read would stop reading itself, and both would wait forever.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    /// <returns>The test.</returns>
    /// <exception cref="TimeoutException">The proxy stopped reading.</exception>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public async Task ClientThatWritesFirst_IsNotBlocked(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, readLater: true);
        const int count = 30_000; // about a megabyte each way: far more than the pipes hold
        var requests = new StringBuilder(ProxySession.InitializeLine + "\n");
        for (var i = 1; i <= count; i++)
        {
            requests.Append($$"""{"jsonrpc":"2.0","id":{{i}},"method":"{{(i % 100 == 0 ? "tools/list" : "ping")}}"}""").Append('\n');
        }

        var writing = Task.Run(() => session.SendBytes(Encoding.UTF8.GetBytes(requests.ToString())), TestContext.Current.CancellationToken);
        await writing.WaitAsync(TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken); // ends only if the proxy goes on reading
        session.StartReading();
        Assert.Contains("\"cached\"", session.Next());
        for (var i = 1; i <= count; i++)
        {
            Assert.StartsWith($$"""{"jsonrpc":"2.0","id":{{i}},"result":""", session.Next()); // in order, and none missing
        }

        Assert.Equal(0, session.End());
        Assert.Empty(Folder.RawEvents());
    }

    /// <summary>
    /// A server that fills its stderr is not stopped by a full pipe, and its last words before a crash are in the log.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    /// <remarks>
    /// The reference reads stderr on a thread of its own and does not wait for it: on a slow machine its line about the
    /// crash is often written before that thread has got through the flood. So the last words are asked of the assembly only.
    /// </remarks>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void FloodOnStderr_DoesNotStopTheServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:stderr", session.Call("1", "stderr", """{"bytes":5000000}"""));
        Assert.StartsWith("error: lazymcp: the MCP server exited", session.Call("2", "crash"));
        Assert.Equal(0, session.End());
        var crash = Folder.Events().Single(e => e.Contains("exited with code 3"));
        if (proxy == Proxy.Assembly)
        {
            Assert.Contains("stderr line 30", crash);
        }
    }

    /// <summary>
    /// While a server does not read, the client's lines pile up in the proxy and not in the client, and the proxy
    /// still answers what it can answer itself.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ServerThatDoesNotRead_DoesNotBlockTheClient(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:x", session.Call("1", "x"));
        var hear = Path.Combine(Folder.Root, "hear");
        session.Send($$$$"""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"deaf","arguments":{"until":{{{{JsonSerializer.Serialize(hear)}}}},"ms":20000}}}""");
        var filler = new string('f', 100_000);
        for (var i = 100; i < 300; i++)
        {
            session.Send($$$$"""{"jsonrpc":"2.0","id":{{{{i}}}},"method":"tools/call","params":{"name":"t{{{{i}}}}","arguments":{"x":"{{{{filler}}}}"}}}""");
        }

        // The server answers its call before it reads on. So this answer comes first only when the lines wait in the proxy.
        Assert.Equal("""{"jsonrpc":"2.0","id":"p","result":{}}""", session.Request("\"p\"", "ping"));
        Assert.Empty(session.Passed);
        File.WriteAllText(hear, "");
        Assert.Equal("echo:deaf", ProxySession.TextOf(session.Next()));
        for (var i = 100; i < 300; i++)
        {
            Assert.Equal($"echo:t{i}", ProxySession.TextOf(session.Next()));
        }

        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A client that does not read slows its server down instead of filling the proxy's memory: 100 MB of answers
    /// wait where they were made. The reference takes them all in.
    /// </summary>
    [Fact]
    public void ClientThatDoesNotRead_SlowsTheServerDown()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command, readLater: true);
        session.Send(ProxySession.InitializeLine);
        for (var i = 1; i <= 50; i++)
        {
            session.Send($$$$"""{"jsonrpc":"2.0","id":{{{{i}}}},"method":"tools/call","params":{"name":"big","arguments":{"bytes":2000000}}}""");
        }

        Thread.Sleep(1500); // time enough to take in all of it
        Assert.InRange(Platform.Memory(session.Process), 1, 8 << 20); // one line, and room for the next

        session.StartReading();
        session.Send("""{"jsonrpc":"2.0","id":"late","method":"ping"}""");
        Assert.Contains("\"cached\"", session.Next());
        var answers = 0;
        for (var i = 0; i < 51; i++)
        {
            var line = session.Next();
            Assert.True(line.Length > 2_000_000 || line == """{"jsonrpc":"2.0","id":"late","result":{}}""");
            answers += line.Length > 2_000_000 ? 1 : 0;
        }

        Assert.Equal(50, answers);
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// A client that leaves without reading what it asked for does not keep the proxy or its server alive.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ClientThatLeavesWithoutReading_LeavesNothingBehind(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command, readLater: true);
        session.Send(ProxySession.InitializeLine);
        var sent = Path.Combine(Folder.Root, "sent");
        session.Send($$$$"""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"big","arguments":{"bytes":3000000,"sent":{{{{JsonSerializer.Serialize(sent)}}}}}}}""");
        Assert.True(SpinWait.SpinUntil(() => File.Exists(sent), 20_000)); // before that the client would have nothing to leave unread
        Thread.Sleep(300);
        session.Process.StandardOutput.Close(); // both its ends, as a killed client's
        session.Process.StandardInput.Close();
        Assert.True(session.Process.WaitForExit(10_000));
        Assert.False(Folder.Servers()[0].Runs());
        if (proxy == Proxy.Assembly)
        {
            Assert.Contains(Folder.Events(), e => e.StartsWith("client output closed: ", StringComparison.Ordinal)); // the reference may not get to it
        }
    }

    /// <summary>
    /// A client that keeps its end of the pipe open but never reads cannot keep the proxy alive for good.
    /// </summary>
    [Fact]
    public void ClientThatNeverReads_IsGivenUpAfterAWhile()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command, readLater: true);
        var requests = new StringBuilder();
        for (var i = 0; i < 5_000; i++)
        {
            requests.Append("""{"jsonrpc":"2.0","id":1,"method":"ping"}""").Append('\n');
        }

        session.SendBytes(Encoding.UTF8.GetBytes(requests.ToString()));
        var watch = Stopwatch.StartNew(); // before the end that starts the five seconds, however slow this machine is
        session.Process.StandardInput.Close();
        Assert.True(session.Process.WaitForExit(20_000));
        Assert.InRange(watch.Elapsed.TotalSeconds, 4.5, 20); // five seconds without progress
        Assert.Equal(0, session.Process.ExitCode);
    }

    /// <summary>Thousands of calls at once come back complete and in order.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ManyCallsAtOnce_ComeBackInOrder(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        const int count = 5_000;
        var calls = new StringBuilder();
        for (var i = 1; i <= count; i++)
        {
            calls.Append($$$"""{"jsonrpc":"2.0","id":{{{i}}},"method":"tools/call","params":{"name":"n{{{i}}}"}}""").Append('\n');
        }

        session.SendBytes(Encoding.UTF8.GetBytes(calls.ToString()));
        for (var i = 1; i <= count; i++)
        {
            Assert.Equal($$$"""{"result":{"content":[{"type":"text","text":"echo:n{{{i}}}"}]},"jsonrpc":"2.0","id":{{{i}}}}""", session.Next());
        }

        Assert.Equal(0, session.End());
    }
}

using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Whole sessions through the real program: which messages the proxy answers itself, which reach the server, and
/// what each side gets to see. Run for both proxies unless a test says why not.
/// </summary>
public sealed class SessionTests : ProxyTest
{
    /// <summary>
    /// The reason for the whole program: a session whose tools are never called costs no server, no disk write and
    /// no log line, whatever a client sends at its start.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void WarmSession_NeedsNoServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);

        session.Send("""{"jsonrpc":"2.0","id":"probe","method":"server/discover","params":{}}""");
        AssertError(session.Next(), "probe", -32601, "Method not found");
        session.Send(ProxySession.InitializeLine);
        Assert.Equal($$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""", session.Next());
        session.Send(Initialized);
        session.Send("""{"method":"tools/list","jsonrpc":"2.0","id":1}""");
        Assert.Equal($$"""{"jsonrpc":"2.0","id":1,"result":{{SessionFolder.CachedTools}}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"cursor":null,"_meta":{"x":"tools/list"}}}""");
        Assert.Equal($$"""{"jsonrpc":"2.0","id":2,"result":{{SessionFolder.CachedTools}}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":"a \"q\" \u00e9","method":"ping"}""");
        Assert.Equal("""{"jsonrpc":"2.0","id":"a \"q\" \u00e9","result":{}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":-7,"method":"logging\/setLevel","params":{"level":"debug"}}""");
        Assert.Equal("""{"jsonrpc":"2.0","id":-7,"result":{}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}""");
        session.Send("""{"jsonrpc":"2.0","id":99,"result":{}}""");

        Assert.Equal(0, session.End());
        Assert.Empty(session.Rest());
        Assert.Empty(Folder.RawEvents());
        Assert.Empty(Folder.Received());
    }

    /// <summary>
    /// The first call starts the server. It gets the handshake the client made, under an id of the proxy's own,
    /// then the client's lines byte for byte; the client gets the server's answers byte for byte.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void FirstCall_StartsTheServer_WithTheClientsHandshake(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();

        const string call = """{ "id" : "c\u0031", "jsonrpc":"2.0","params":{"name":"é😀", "arguments":{ } }, "method":"tools/call" }""";
        session.Send(call);
        Assert.Equal("""{"result":{"content":[{"type":"text","text":"echo:é😀"}]},"jsonrpc":"2.0","id":"c\u0031"}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":3,"method":"tools/list"}"""); // while a server runs, it answers this itself
        Assert.Contains("\"name\":\"echo\"", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":4,"method":"ping"}"""); // but a ping never reaches it
        Assert.Equal("""{"jsonrpc":"2.0","id":4,"result":{}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":5,"method":"server/discover"}""");
        AssertError(session.Next(), 5, -32601, "Method not found");
        session.Send("""{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}""");
        Assert.Equal(0, session.End());

        Assert.Equal(
        [
            $$"""{"jsonrpc":"2.0","id":"lazymcp-init-1","method":"initialize","params":{{ProxySession.InitializeParameters}}}""", Initialized, call,
            """{"jsonrpc":"2.0","id":3,"method":"tools/list"}""", """{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}""",
        ], Assert.Single(Folder.Received()));
        Assert.Equal(
        [
            "backend pid N started (on demand: tools/call)", "cache updated: 2025-11-25 initialize", "cache updated: 2025-11-25 tools/list",
            "client disconnected: stopping backend pid N",
        ], Folder.Events());
    }

    /// <summary>A client that never sent <c>initialize</c> still gets its call through, with a handshake of the proxy's.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void CallWithoutAHandshake_GetsOneOfTheProxysOwn(Proxy proxy)
    {
        using var session = new ProxySession(proxy, Folder, Folder.Command());
        Assert.Equal("echo:x", session.Call("1", "x"));
        Assert.Equal(0, session.End());

        var hello = JsonNode.Parse(Assert.Single(Folder.Received())[0])!;
        Assert.Equal("initialize", (string?)hello["method"]);
        Assert.Equal("2025-06-18", (string?)hello["params"]!["protocolVersion"]);
        Assert.Equal("lazymcp", (string?)hello["params"]!["clientInfo"]!["name"]);
    }

    /// <summary>
    /// Lines sent while the server still starts wait for its handshake and then arrive in their order, notifications
    /// between them included. Local answers do not wait.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void Lines_KeepTheirOrder_DuringASlowHandshake(Proxy proxy)
    {
        var command = Folder.Command("--init-delay", "400");
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        var sent = new List<string>();
        for (var i = 1; i <= 60; i++)
        {
            sent.Add($$$"""{"jsonrpc":"2.0","id":{{{i}}},"method":"tools/call","params":{"name":"t{{{i}}}"}}""");
            sent.Add($$$"""{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":{{{i}}}}}""");
        }

        session.SendBytes(System.Text.Encoding.UTF8.GetBytes(string.Join('\n', sent) + "\n"));
        session.Send("""{"jsonrpc":"2.0","id":"now","method":"ping"}""");
        Assert.Equal("""{"jsonrpc":"2.0","id":"now","result":{}}""", session.Next()); // before the server is ready
        for (var i = 1; i <= 60; i++)
        {
            Assert.Equal($$"""{"result":{"content":[{"type":"text","text":"echo:t{{i}}"}]},"jsonrpc":"2.0","id":{{i}}}""", session.Next());
        }

        Assert.Equal(0, session.End());
        Assert.Equal(sent, Assert.Single(Folder.Received()).Skip(2));
    }

    /// <summary>
    /// The log level a client set while no server ran is told to every server started later; the server's answer to
    /// that is not shown to the client, which got one long ago.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void LogLevel_IsRepeatedToEveryServer(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("""{"jsonrpc":"2.0","id":1,"result":{}}""", session.Request("1", "logging/setLevel", """{ "level" : "error" }"""));
        Assert.Equal("echo:a", session.Call("2", "a"));
        Assert.Equal("""{"result":{},"jsonrpc":"2.0","id":3}""", session.Request("3", "logging/setLevel", """{"level":"info"}""")); // the server's own words
        Assert.StartsWith("error: lazymcp: the MCP server exited unexpectedly (code 3)", session.Call("4", "crash"));
        Assert.Equal("echo:b", session.Call("5", "b"));
        Assert.Equal(0, session.End());

        Assert.Empty(session.Rest());
        var received = Folder.Received();
        Assert.Equal(2, received.Length);
        Assert.Matches("""^\{"jsonrpc":"2.0","id":"lazymcp-setlevel-\d+","method":"logging/setLevel","params":\{ "level" : "error" \}\}$""", received[0][2]);
        Assert.Matches("""^\{"jsonrpc":"2.0","id":"lazymcp-setlevel-\d+","method":"logging/setLevel","params":\{"level":"info"\}\}$""", received[1][2]);
    }

    /// <summary>
    /// A server may ask the client something. The question and the answer pass through, and the server counts as busy
    /// until it has the answer.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ServersOwnRequest_ReachesTheClient_AndItsAnswerComesBack(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        session.Send("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ask"}}""");
        Assert.Equal("""{"jsonrpc":"2.0","id":"srv-1","method":"roots/list","params":{}}""", session.Next());
        session.Send("""{"jsonrpc":"2.0","id":"srv-1","result":{"roots":[]}}""");
        Assert.Equal("roots-received", ProxySession.TextOf(session.Next()));
        Assert.Equal(0, session.End());
        Assert.Equal("""{"jsonrpc":"2.0","id":"srv-1","result":{"roots":[]}}""", Assert.Single(Folder.Received())[^1]);
    }

    /// <summary>
    /// A server that refuses the handshake is stopped, the waiting calls get an error, and the next call tries again.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void RejectedHandshake_FailsTheWaitingCalls(Proxy proxy)
    {
        var command = Folder.Command("--reject-init", "--init-delay", "200");
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        session.Send("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x"}}""");
        session.Send("""{"jsonrpc":"2.0","id":"two","method":"tools/call","params":{"name":"y"}}""");
        AssertError(session.Answer("1"), 1, -32603, "lazymcp: the MCP server rejected the initialize handshake");
        AssertError(session.Answer("\"two\""), "two", -32603, "lazymcp: the MCP server rejected the initialize handshake");
        AssertError(session.Request("3", "tools/call", ProxySession.ToolCall("z")), 3, -32603, "lazymcp: the MCP server rejected the initialize handshake");
        Assert.Equal(0, session.End());

        Assert.Equal(2, Folder.ServerIds().Length);
        Assert.Equal(2, Folder.Events().Count(e => e.StartsWith("backend rejected the initialize handshake: {\"jsonrpc\"", StringComparison.Ordinal) && e.Contains("go away")));
        Assert.All(Folder.Received(), lines => Assert.Single(lines)); // the calls never reached it
    }
}

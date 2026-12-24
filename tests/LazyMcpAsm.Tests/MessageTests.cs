using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>
/// What single lines may look like, from either side, and what the log says about them.
/// </summary>
public sealed class MessageTests : ProxyTest
{
    /// <summary>
    /// What a client's lines may look like: escapes in the method, odd ids, a carriage return, no newline at the end.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void UnusualLines_AreUnderstood(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.SendBytes("""
            {"jsonrpc":"2.0","id":1.50,"method":"p\u0069ng"}

            {"jsonrpc":"2.0","id":"","\u006dethod":"ping"}
            """u8);
        session.SendBytes("\r\n\r\n\n  {\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\t \r\n"u8);
        session.SendBytes("""{"jsonrpc":"2.0","id":3,"method":"ping"}"""u8); // cut off by the end of the session
        Assert.Equal(0, session.End());

        Assert.Equal(
            [
                """{"jsonrpc":"2.0","id":1.50,"result":{}}""", """{"jsonrpc":"2.0","id":"","result":{}}""", """{"jsonrpc":"2.0","id":2,"result":{}}""",
                """{"jsonrpc":"2.0","id":3,"result":{}}""",
            ], session.Rest());
        Assert.Empty(Folder.RawEvents());
    }

    /// <summary>
    /// A line that is no message reaches the server as it is when one runs, and starts none when none does.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void LinesThatAreNoMessages_ArePassedOnOrDropped(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        session.Send("not json at all");
        session.Send("""[{"jsonrpc":"2.0","id":1,"method":"tools/list"}]""");
        Assert.Equal("echo:x", session.Call("1", "x"));
        session.Send("not json é");
        session.Send("""{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"y"}}  """);
        Assert.Equal("echo:y", ProxySession.TextOf(session.Answer("7")));
        Assert.Equal(0, session.End());

        Assert.Equal(["not json é", """{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"y"}}  """], Assert.Single(Folder.Received())[^2..]);
        Assert.Equal(2, Folder.Events().Count(e => e == "dropped a client line that is not a JSON-RPC object while no backend runs"));
    }

    /// <summary>Whatever a server prints, valid or not, reaches the client line by line.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ServersLines_ReachTheClient_WhateverTheyAre(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Equal("echo:noise", session.Call("1", "noise"));
        Assert.Equal(["this is not JSON", "[1,2,3]", """{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"é \ud83d\ude00"}}"""], session.Passed);

        // The last answer of a server that leaves without ending its line.
        Assert.Equal("unfinished", session.Call("2", "unfinished"));
        Folder.WaitForEvent("backend exited unexpectedly (code 0)");
        Assert.Equal(0, session.End());
    }

    /// <summary>An answer finds its request even when the server writes the id with other escapes than the client did.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void IdsWithOtherEscapes_AreTheSameIds(Proxy proxy)
    {
        var command = Folder.Command("--escape-ids");
        using var session = new ProxySession(proxy, Folder, command, idleMinutes: "0.01");
        session.Send("""{"jsonrpc":"2.0","id":"init-é","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{}}}""");
        Assert.StartsWith("""{"result":{"protocolVersion":"2025-11-25",""", session.Next());
        Assert.Equal("echo:x", session.Call("\"id \\\"é\\\"\"", "x"));

        // Both answers were matched: the first was kept, and nothing pending stops the server from being idle.
        Folder.WaitForEvent("idle for");
        Assert.Contains("cache updated: 2025-11-25 initialize", Folder.Events());
        Assert.Equal("echo:y", session.Call("2", "y")); // the proxy's own handshake id comes back escaped, too
        Assert.Equal(0, session.End());
    }

    /// <summary>
    /// The request that started a server is named in the log: only the name, cut short and on one line, because it
    /// comes from the client.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void TheRequestThatStartedAServer_IsNamedInTheLog(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        (string Method, string Shown)[] cases =
        [
            ("x/y", "x/y"), (new string('m', 64), new string('m', 64)), (new string('m', 65), new string('m', 64) + "..."),
            ("a\\nb\\u001bc\\u007f", "a?b?c?"), ("", "an unnamed request"),
        ];
        foreach (var (method, shown) in cases)
        {
            using var session = new ProxySession(proxy, Folder, command);
            session.Initialize();
            AssertError(session.Request("1", method), 1, -32601, "Method not found"); // the server's answer
            Assert.Equal(0, session.End());
            Assert.Equal($"backend pid N started (on demand: {shown})", Folder.Events().Last(e => e.Contains("started")));
        }
    }

    /// <summary>
    /// A name cut at 64 bytes is never cut inside a character: the log stays readable text. The reference counts
    /// characters, not bytes.
    /// </summary>
    [Fact]
    public void ALongNameInTheLog_IsNeverCutInsideACharacter()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        foreach (var (method, shown) in new[] { ("a" + new string('é', 40), "a" + new string('é', 31)), (new string('日', 30), new string('日', 21)), (string.Concat(Enumerable.Repeat("😀", 17)), string.Concat(Enumerable.Repeat("😀", 16))) })
        {
            using var session = new ProxySession(Proxy.Assembly, Folder, command);
            session.Initialize();
            AssertError(session.Request("1", method), 1, -32601, "Method not found");
            Assert.Equal(0, session.End());
            Assert.Equal($"backend pid N started (on demand: {shown}...)", Folder.Events().Last(e => e.Contains("started")));
        }
    }

    /// <summary>
    /// Requests for a capability the server does not declare get the server's own answer without a start. The
    /// reference starts one for each: 380 times in two weeks, for <c>resources/list</c> alone.
    /// </summary>
    [Fact]
    public void RequestsForMissingCapabilities_AreRefusedWithoutAServer()
    {
        var command = Folder.Command();
        Folder.Warm(command, """{"protocolVersion":"2025-11-25","capabilities":{"tools":{},"prompts":null},"serverInfo":{"name":"cached","version":"1"}}""");
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        string[] refused =
        [
            "resources/list", "resources/templates/list", "resources/read", "resources/subscribe", "prompts/list", "prompts/get", "tasks/list", "tasks/get", "completion/complete",
        ];
        for (var i = 0; i < refused.Length; i++)
        {
            AssertError(session.Request($"{i + 10}", refused[i], """{"uri":"x"}"""), i + 10, -32601, "Method not found");
        }

        Assert.Empty(Folder.RawEvents());

        // Not everything: what is not known to be missing is the server's to answer.
        AssertError(session.Request("50", "resourceslist"), 50, -32601, "Method not found");
        Assert.Equal(["backend pid N started (on demand: resourceslist)"], Folder.Events()[..1]);
        Assert.Equal("{\"resources\":[]}", JsonNode.Parse(session.Request("51", "resources/list"))!["result"]!.ToJsonString()); // it runs now, so it answers
        Assert.Equal(0, session.End());
    }
}

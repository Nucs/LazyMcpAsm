using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>
/// The answer cache as sessions see it: filled by one, used by the next, and dropped when the server changes.
/// </summary>
public sealed class CacheSessionTests : ProxyTest
{
    /// <summary>
    /// Without a cache the server answers the client's own handshake, and the next session needs it no more.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ColdSession_IsAnsweredByTheServer_AndTheNextOneFromTheCache(Proxy proxy)
    {
        var command = Folder.Command();
        string initialize, tools;
        using (var session = new ProxySession(proxy, Folder, command))
        {
            initialize = session.Initialize();
            Assert.Contains("\"name\":\"fake\"", initialize);
            tools = session.Request("1", "tools/list");
            Assert.Contains("\"name\":\"echo\"", tools);
            Assert.Equal(0, session.End());
            Assert.Empty(session.Rest());
        }

        Assert.Equal([ProxySession.InitializeLine, Initialized, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}"""], Assert.Single(Folder.Received()));
        string[] events =
        [
            "backend pid N started (cold: answering initialize itself)", "cache updated: 2025-11-25 initialize",
            "cache updated: 2025-11-25 tools/list", "client disconnected: stopping backend pid N",
        ];
        Assert.Equal(events, Folder.Events());

        using (var session = new ProxySession(proxy, Folder, command))
        {
            AssertSameResult(initialize, session.Initialize());
            AssertSameResult(tools, session.Request("1", "tools/list"));
            Assert.Equal(0, session.End());
        }

        Assert.Single(Folder.Received());
        Assert.Equal(events, Folder.Events());
        Assert.Equal(["fake.cache.json"], Directory.GetFiles(Folder.Cache).Select(Path.GetFileName));
    }

    /// <summary>Later pages of a list depend on their cursor: only the server can answer them, and they are not kept.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ListWithACursor_IsTheServersToAnswer_AndIsNotKept(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var before = File.ReadAllText(Path.Combine(Folder.Cache, "fake.cache.json"));
        using var session = new ProxySession(proxy, Folder, command);
        session.Initialize();
        Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list", """{"cursor":"p2"}"""));
        Assert.Equal(0, session.End());

        Assert.Equal(["backend pid N started (on demand: tools/list)", "cache updated: 2025-11-25 initialize", "client disconnected: stopping backend pid N"], Folder.Events());
        Assert.Contains("cached é", before);
        Assert.Contains("cached", File.ReadAllText(Path.Combine(Folder.Cache, "fake.cache.json")));
    }

    /// <summary>A declared capability is the server's to answer, and its first page is kept like the tools are.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ListsOfDeclaredCapabilities_ComeFromTheServer_ThenFromTheCache(Proxy proxy)
    {
        var command = Folder.Command("--capabilities", "tools,resources");
        using (var session = new ProxySession(proxy, Folder, command))
        {
            session.Initialize();
            Assert.Contains("\"resources\":[]", session.Request("1", "resources/list"));
            Assert.Equal(0, session.End());
        }

        using (var session = new ProxySession(proxy, Folder, command))
        {
            session.Initialize();
            Assert.Equal("""{"jsonrpc":"2.0","id":1,"result":{"resources":[]}}""", session.Request("1", "resources/list"));
            Assert.Single(Folder.Received());
            AssertError(session.Request("2", "resources/templates/list"), 2, -32601, "Method not found"); // declared, not cached: asked
            Assert.Equal(0, session.End());
        }

        Assert.Equal(2, Folder.Received().Length);
    }

    /// <summary>Another protocol version has answers of its own: the server decides what it says to each client.</summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void ProtocolVersions_HaveTheirOwnAnswers(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        using (var session = new ProxySession(proxy, Folder, command))
        {
            Assert.Contains("\"name\":\"fake\"", session.Request("1", "initialize", """{"protocolVersion":"2024-11-05","capabilities":{}}"""));
            Assert.Equal(0, session.End());
        }

        using (var session = new ProxySession(proxy, Folder, command))
        {
            Assert.Contains("\"protocolVersion\":\"2024-11-05\"", session.Request("1", "initialize", """{"protocolVersion":"2024-11-05","capabilities":{}}"""));
            Assert.Contains("\"name\":\"cached\"", session.Initialize()); // the entry that was there before
            Assert.Equal(0, session.End());
        }

        Assert.Single(Folder.Received());
    }

    /// <summary>
    /// A server's answer is kept under the version it was asked with, even when the client names another one while the
    /// server starts. The C# proxy keeps it under the newer version, where it is wrong.
    /// </summary>
    [Fact]
    public void VersionChangedDuringAStart_DoesNotMisfileTheAnswer()
    {
        var command = Folder.Command("--init-delay", "300");
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        session.Send("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":""" + ProxySession.ToolCall("x") + "}");
        Folder.WaitForEvent("started (on demand");
        session.Send("""{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{}}}""");
        Assert.Equal("echo:x", ProxySession.TextOf(session.Answer("1")));
        Assert.Contains("2024-11-05", session.Answer("2"));
        Assert.Equal(0, session.End());

        var versions = JsonNode.Parse(File.ReadAllText(Path.Combine(Folder.Cache, "fake.cache.json")))!["versions"]!.AsObject();
        foreach (var (version, answers) in versions)
        {
            Assert.Equal(version, (string?)answers!["initialize"]!["protocolVersion"]);
        }
    }

    /// <summary>
    /// An upgrade of the server is noticed by sessions that are open already: the next question goes to the new
    /// server. The reference looks at the files once, when the session starts.
    /// </summary>
    [Fact]
    public void AnUpgradeInMidSession_IsNoticed()
    {
        var part = Path.Combine(Folder.Root, "server part.js");
        File.WriteAllText(part, "old");
        var command = Folder.Command(part);
        Folder.Warm(command);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Assert.Contains("cached", session.Request("1", "tools/list"));
        Assert.Empty(Folder.RawEvents());

        File.WriteAllText(part, "newer");
        Assert.Contains("\"name\":\"echo\"", session.Request("2", "tools/list"));
        Assert.Equal(0, session.End());

        using var later = new ProxySession(Proxy.Assembly, Folder, command);
        Assert.Contains("\"name\":\"fake\"", later.Initialize());
        Assert.Contains("\"name\":\"echo\"", later.Request("1", "tools/list"));
        Assert.Equal(0, later.End());
        Assert.Single(Folder.Received());
    }

    /// <summary>
    /// A server that was started before an upgrade does not write its answers over the new build's: nobody could
    /// ever look them up again, and the new ones would be lost.
    /// </summary>
    [Fact]
    public void AnswersOfAServerFromBeforeAnUpgrade_AreNotKept()
    {
        var part = Path.Combine(Folder.Root, "part.js");
        File.WriteAllText(part, "old");
        var command = Folder.Command(part);
        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.Initialize();
        Folder.WaitForEvent("cache updated: 2025-11-25 initialize");
        File.WriteAllText(part, "newer");
        Folder.Warm(command); // a session with the new build has filled the cache meanwhile
        var newer = File.ReadAllText(Path.Combine(Folder.Cache, "fake.cache.json"));

        Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list"));
        Assert.Equal(0, session.End());
        Assert.Equal(newer, File.ReadAllText(Path.Combine(Folder.Cache, "fake.cache.json")));
    }
}

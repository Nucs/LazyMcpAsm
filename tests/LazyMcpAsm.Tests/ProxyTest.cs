using System.Text.Json.Nodes;

namespace LazyMcpAsm.Tests;

/// <summary>
/// What every test with a real proxy process needs: a folder of its own, and the usual checks.
/// </summary>
/// <remarks>One derived class is one unit of xunit's parallelism, so the tests are spread over several.</remarks>
public abstract class ProxyTest : IDisposable
{
    /// <summary>The client's word that the handshake is done.</summary>
    protected const string Initialized = """{"jsonrpc":"2.0","method":"notifications/initialized"}""";

    /// <summary>The test's cache, log and record.</summary>
    private protected SessionFolder Folder { get; } = new();

    /// <summary>Deletes the test's folder.</summary>
    public void Dispose()
    {
        Folder.Dispose();
        GC.SuppressFinalize(this);
    }

    /// <summary>
    /// Checks an error the client got.
    /// </summary>
    /// <param name="line">The answer.</param>
    /// <param name="id">The request's id.</param>
    /// <param name="code">The JSON-RPC error code.</param>
    /// <param name="message">The error's message.</param>
    protected static void AssertError(string line, JsonNode id, int code, string message)
    {
        var expected = new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["error"] = new JsonObject { ["code"] = code, ["message"] = message } };
        Assert.True(JsonNode.DeepEquals(expected, ProxySession.Parse(line)), $"expected {expected.ToJsonString()}\ngot {line}");
    }

    /// <summary>
    /// Checks that two answers carry the same result.
    /// </summary>
    /// <param name="expected">One answer.</param>
    /// <param name="actual">The other.</param>
    protected static void AssertSameResult(string expected, string actual) =>
        Assert.Equal(JsonNode.Parse(expected)!["result"]!.ToJsonString(), JsonNode.Parse(actual)!["result"]!.ToJsonString());
}

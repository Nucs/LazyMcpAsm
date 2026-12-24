using System.Text.Json;

namespace LazyMcp;

/// <summary>What a single JSON-RPC line is, as far as routing is concerned.</summary>
internal enum JsonRpcKind
{
    /// <summary>Not a JSON object, not JSON-RPC, or a batch array; routed opaquely or dropped.</summary>
    Invalid,

    /// <summary>Has a method and an id: the other side expects exactly one response with that id.</summary>
    Request,

    /// <summary>Has a method and no id: fire-and-forget.</summary>
    Notification,

    /// <summary>Has an id and a result or an error: answers a request.</summary>
    Response,
}

/// <summary>
/// The routing-relevant facts of one MCP stdio line (newline-delimited JSON-RPC 2.0).
/// </summary>
/// <remarks>
/// The proxy never re-serializes traffic: it forwards the original line and only needs to know what
/// kind of message it is, its id, and for a few methods a payload fragment. Ids are kept twice: the raw
/// JSON text (to echo back exactly, string or number) and a normalized key (to match a response to its
/// request even if a peer re-serializes <c>7</c> differently).
/// </remarks>
/// <param name="Kind">The message kind.</param>
/// <param name="Method">Method name of a request or notification.</param>
/// <param name="IdRaw">The id exactly as written (e.g. <c>7</c> or <c>"abc"</c>), for building replies.</param>
/// <param name="IdKey">Normalized id for dictionary lookups: <c>n:7</c>, <c>s:abc</c>, or <c>r:&lt;raw&gt;</c>.</param>
/// <param name="HasError">The message carries an <c>error</c> member (a failed response).</param>
/// <param name="ParamsRaw">Raw JSON of <c>params</c>, captured only when requested.</param>
/// <param name="ResultRaw">Raw JSON of <c>result</c>, captured only when requested.</param>
/// <param name="ProtocolVersion"><c>params.protocolVersion</c> of an initialize request, when captured.</param>
/// <param name="HasCursor">A list request asked for a later page (<c>params.cursor</c>), which a cached
/// first page cannot answer.</param>
internal readonly record struct JsonRpcLine(
    JsonRpcKind Kind,
    string? Method,
    string? IdRaw,
    string? IdKey,
    bool HasError,
    string? ParamsRaw,
    string? ResultRaw,
    string? ProtocolVersion,
    bool HasCursor)
{
    private static readonly JsonDocumentOptions ParseOptions = new() { MaxDepth = 512 };

    /// <summary>
    /// Classifies one line.
    /// </summary>
    /// <param name="line">One stdio line (no trailing newline).</param>
    /// <param name="capturePayload">Also copy out <c>params</c>/<c>result</c> raw text. Off for most
    /// backend traffic: tool results can be megabytes of base64 screenshots that the proxy only
    /// forwards and never needs to copy.</param>
    /// <returns>The facts of the line; <see cref="JsonRpcKind.Invalid"/> when it is not a JSON-RPC object.</returns>
    /// <remarks>Never throws on malformed input.</remarks>
    public static JsonRpcLine Parse(string line, bool capturePayload)
    {
        try
        {
            using var document = JsonDocument.Parse(line, ParseOptions);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return default;
            }

            string? method = root.TryGetProperty("method", out var methodElement) && methodElement.ValueKind == JsonValueKind.String
                ? methodElement.GetString()
                : null;

            string? idRaw = null, idKey = null;
            if (root.TryGetProperty("id", out var id) && id.ValueKind is JsonValueKind.String or JsonValueKind.Number)
            {
                idRaw = id.GetRawText();
                idKey = KeyOf(id);
            }

            var hasError = root.TryGetProperty("error", out _);
            var hasResult = root.TryGetProperty("result", out var result);
            var kind = method is not null
                ? idRaw is not null ? JsonRpcKind.Request : JsonRpcKind.Notification
                : idRaw is not null && (hasResult || hasError) ? JsonRpcKind.Response : JsonRpcKind.Invalid;

            string? paramsRaw = null, resultRaw = null, protocolVersion = null;
            var hasCursor = false;
            if (root.TryGetProperty("params", out var parameters) && parameters.ValueKind == JsonValueKind.Object)
            {
                // These two are tiny and decide routing, so they are read even without capturePayload.
                hasCursor = parameters.TryGetProperty("cursor", out var cursor) && cursor.ValueKind != JsonValueKind.Null;
                if (parameters.TryGetProperty("protocolVersion", out var version) && version.ValueKind == JsonValueKind.String)
                {
                    protocolVersion = version.GetString();
                }

                if (capturePayload)
                {
                    paramsRaw = parameters.GetRawText();
                }
            }

            if (capturePayload && hasResult)
            {
                resultRaw = result.GetRawText();
            }

            return new JsonRpcLine(kind, method, idRaw, idKey, hasError, paramsRaw, resultRaw, protocolVersion, hasCursor);
        }
        catch (JsonException)
        {
            return default;
        }
    }

    /// <summary>
    /// Builds the normalized key of a string id (the form used for ids the proxy invents itself).
    /// </summary>
    /// <param name="value">The id string, without JSON quotes.</param>
    /// <returns>The key, comparable with <see cref="IdKey"/> of a parsed line.</returns>
    public static string KeyOfString(string value) => "s:" + value;

    /// <summary>Normalizes an id element: integral numbers by value, strings by content, anything else by raw text.</summary>
    /// <param name="id">A string or number element.</param>
    /// <returns>The lookup key.</returns>
    private static string KeyOf(JsonElement id) => id.ValueKind == JsonValueKind.String
        ? KeyOfString(id.GetString()!)
        : id.TryGetInt64(out var number) ? "n:" + number : "r:" + id.GetRawText();
}

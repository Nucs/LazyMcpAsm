using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using LazyMcpAsm.Native;

namespace LazyMcpAsm.Tests;

/// <summary>
/// The assembly's JSON code against <see cref="JsonRpcLine"/>, which is System.Text.Json: hand-picked lines first,
/// then millions of damaged ones. Any difference in what counts as valid, or in one routing fact, fails.
/// </summary>
public sealed unsafe partial class NativeJsonTests
{
    /// <summary>Lines that together touch every rule of the grammar and of the message shapes.</summary>
    private static readonly string[] Seeds =
    [
        """{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"x","arguments":{"a":[1,2.5,-3e+10,true,false,null]}}}""",
        """{"jsonrpc":"2.0","id":"abc","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{}}}""",
        """{"jsonrpc":"2.0","method":"notifications/initialized"}""",
        """{"result":{"content":[{"type":"text","text":"line\nbreak \"quoted\" \\ \/ \b\f\r\t \u00e9 \ud83d\ude00"}]},"jsonrpc":"2.0","id":3}""",
        """{"jsonrpc":"2.0","id":-9223372036854775808,"error":{"code":-32601,"message":"Method not found"}}""",
        """ { "id" : 0 , "method" : "ping" , "params" : [ ] } """,
        """{"id":1,"id":"2","method":"a","method":5,"result":null}""",
        """{"\u006dethod":"to\u006fls/list","\u0069d":12345678901234567890}""",
        """{"id":{"a":1},"method":"x"}""", """{"id":null,"result":{}}""", """{"jsonrpc":"2.0"}""", "[1,2]", "7", "\"text\"", "{}", "",
        """{"a":{"b":{"c":[[[[]]],{},{"d":[{}]}]}},"id":1.0,"result":0.5E-3}""",
        """{"é":"ü","id":"日本","method":"😀/x","params":{"cursor":null}}""",
        """{"id":"a very long string that is longer than sixteen bytes, twice over, so that whole blocks are scanned","result":"0123456789abcdef0123456789abcdef"}""",
    ];

    /// <summary>What a damaged line gets inserted or swapped in.</summary>
    private static readonly string[] Pieces =
    [
        "{", "}", "[", "]", ",", ":", "\"", "\\", "\\u", "\\ud83d", "0", "-", "1e", ".", "+", " ", "\t", "\r", "\u0001", "\u001f", "\u007f",
        "null", "true", "false", "nul", "é", "\"id\":", "\"id\":5,", "\"method\":\"m\",", "\"error\":{},", "\"result\":1,", "\"params\":{},", "00", "9999999999999999999",
    ];

    /// <summary>Every seed gives the same facts as the reference.</summary>
    [Fact]
    public void KnownLines_GiveTheReferencesFacts()
    {
        foreach (var seed in Seeds)
        {
            Compare(seed);
        }
    }

    /// <summary>
    /// Damaged lines: one to four random edits each. A difference would mean that a request is routed, or left
    /// unanswered, differently than by the reference. A failure shows its line, which repeats it.
    /// </summary>
    [Fact]
    public void DamagedLines_GiveTheReferencesFacts()
    {
        const int workers = 8;
        const int count = 150_000;
        var valid = 0;
        Parallel.For(1, workers + 1, worker =>
        {
            var random = new Random(worker);
            for (var i = 0; i < count; i++)
            {
                var line = new StringBuilder(Seeds[random.Next(Seeds.Length)]);
                for (var edits = random.Next(1, 5); edits > 0 && line.Length > 0; edits--)
                {
                    var at = random.Next(line.Length);
                    switch (random.Next(4))
                    {
                        case 0: line.Remove(at, Math.Min(random.Next(1, 4), line.Length - at)); break;
                        case 1: line.Insert(at, Pieces[random.Next(Pieces.Length)]); break;
                        case 2: line[at] = (char)random.Next(1, 128); break;
                        default: line.Remove(at, 1).Insert(at, Pieces[random.Next(Pieces.Length)]); break;
                    }
                }

                // An edit can cut an emoji in half. Text from a pipe never holds half of one: decoding replaces it.
                if (Compare(Encoding.UTF8.GetString(Encoding.UTF8.GetBytes(line.ToString()))))
                {
                    Interlocked.Increment(ref valid);
                }
            }
        });

        // Both kinds must be well represented, or the test would show little.
        Assert.InRange(valid, workers * count / 50, workers * count / 50 * 49);
    }

    /// <summary>Nesting is limited where the reference limits it: 512 levels pass, 513 do not.</summary>
    /// <param name="open">Opening bracket.</param>
    /// <param name="close">Closing bracket.</param>
    [Theory]
    [InlineData("[", "]")]
    [InlineData("{\"k\":", "}")]
    public void NestingDepth_IsLimitedLikeTheReference(string open, string close)
    {
        for (var depth = 508; depth <= 516; depth++)
        {
            var inner = open == "[" ? "" : "1";
            Compare($$"""{"id":1,"result":{{string.Concat(Enumerable.Repeat(open, depth))}}{{inner}}{{string.Concat(Enumerable.Repeat(close, depth))}}}""");
        }
    }

    /// <summary>What strings are put together from; the last eight make a string invalid, or end it early.</summary>
    private static readonly string[] StringParts =
    [
        "a", "bc", "0123456789", "0123456789abcdef0123456789abcdef0123456789abcdef", "é", "日本", "😀", " ", "/", "{", "}", "[", ",", ":",
        @"\n", @"\""", @"\\", @"\/", @"\u00e9", @"\uD83D\ude00",
        @"\x", @"\u00g0", @"\u12", @"\u", "\t", "\u0001", "\"", @"\",
    ];

    /// <summary>
    /// Strings are read in blocks of 64 bytes, and what matters in a block is used up string by string. So random lists
    /// are laid at every place of a block and judged whole and cut off, while the rest of the list, or bytes that would
    /// matter in a string, lie around them: the verdict must be the one .NET's reader gives the text alone.
    /// </summary>
    [Fact]
    public void Strings_AreJudgedByThemselves_WhereverTheyLie()
    {
        const int workers = 8, count = 6_000, room = 1 << 16;
        var valid = 0;
        Parallel.For(1, workers + 1, worker =>
        {
            var random = new Random(worker);
            var memory = (byte*)NativeMemory.AlignedAlloc(room, 4096);
            for (var i = 0; i < count; i++)
            {
                var good = random.Next(3) > 0;
                var text = new StringBuilder("[");
                for (var strings = random.Next(1, 12); strings > 0; strings--)
                {
                    text.Append(random.Next(8) switch { 0 => "\n", 1 => " ", 2 => "\r\n\t", _ => "" }).Append('"');
                    for (var parts = random.Next(6); parts > 0; parts--)
                    {
                        text.Append(StringParts[random.Next(StringParts.Length - (good ? 8 : 0))]);
                    }

                    text.Append(random.Next(6) == 0 ? "\" ,{\"k\":\"v\"}" : "\"").Append(strings > 1 ? "," : "]");
                }

                var bytes = Encoding.UTF8.GetBytes(text.ToString());
                new Span<byte>(memory, room).Fill(random.Next(4) switch { 0 => (byte)'"', 1 => (byte)'\\', 2 => 1, _ => (byte)'x' });
                var start = memory + 64 + random.Next(64);
                bytes.CopyTo(new Span<byte>(start, bytes.Length));
                for (var cut = 0; cut < 4; cut++)
                {
                    var length = cut == 0 ? bytes.Length : random.Next(bytes.Length);
                    var expected = IsDocument(bytes.AsSpan(0, length));
                    Assert.True(expected == (Exports.NativeDocument(start, (nuint)length) != null), $"{(expected ? "valid" : "not valid")} at {(nint)start % 64}, {length} bytes of: {text}");
                    if (expected)
                    {
                        Interlocked.Increment(ref valid);
                    }
                }
            }

            NativeMemory.AlignedFree(memory);
        });

        Assert.InRange(valid, workers * count / 3, workers * count); // a cut list is never valid: enough of both kinds
    }

    /// <summary>
    /// Asks .NET's reader, the parser behind the reference, whether a text is one JSON document.
    /// </summary>
    /// <param name="text">UTF-8.</param>
    /// <returns>Whether it is.</returns>
    private static bool IsDocument(ReadOnlySpan<byte> text)
    {
        var reader = new Utf8JsonReader(text, new JsonReaderOptions { MaxDepth = 512 });
        try
        {
            while (reader.Read())
            {
            }

            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    /// <summary>A line cut off anywhere is not valid, and no page behind its end is touched.</summary>
    [Fact]
    public void CutLines_AreInvalid_AndNoPageBehindTheirEndIsTouched()
    {
        var facts = stackalloc long[9];
        var method = stackalloc byte[256];
        foreach (var seed in Seeds)
        {
            var bytes = Encoding.UTF8.GetBytes(seed);
            for (var length = 0; length <= bytes.Length; length++)
            {
                using var guarded = new GuardedText(bytes.AsSpan(0, length)); // reading on would fault
                Exports.NativeMessage(guarded.Start, (nuint)length, facts, method);
                Assert.Equal((long)JsonRpcLine.Parse(Encoding.UTF8.GetString(bytes, 0, length), capturePayload: true).Kind, Kind(facts[0]));
            }
        }
    }

    /// <summary>Ids are matched as the reference's normalized keys match: text by content, integers by value.</summary>
    [Fact]
    public void Ids_MatchLikeTheReferencesKeys()
    {
        string[] ids =
        [
            "7", "7.0", "70e-1", "-0", "0", "-7", "\"7\"", "\"\"", "\"a\"", "\"\\u0061\"", "\"\\u0041\"", "\"caf\\u00e9\"", "\"café\"", "\"\\/\"", "\"/\"",
            "\"\\ud83d\\ude00\"", "\"😀\"", "\"\\n\"", "\"\\u000a\"", "\"\\u000A\"", "9223372036854775807", "9223372036854775808", "-9223372036854775808",
            "-9223372036854775809", "1e400", "\"日本\"", "\"\\u65e5\\u672c\"", "\"日\"", "\"a \"", "\"\\t\"", "\"\\b\\f\\r\"", "\"\\\\\"", "\"\\\"\"",
        ];
        var keys = ids.Select(id => JsonRpcLine.Parse($$"""{"id":{{id}},"result":1}""", capturePayload: false).IdKey).ToArray();
        for (var i = 0; i < ids.Length; i++)
        {
            for (var j = 0; j < ids.Length; j++)
            {
                fixed (byte* a = Encoding.UTF8.GetBytes(ids[i]), b = Encoding.UTF8.GetBytes(ids[j]))
                {
                    var equal = Exports.NativeIdEqual(a, (nuint)Encoding.UTF8.GetByteCount(ids[i]), b, (nuint)Encoding.UTF8.GetByteCount(ids[j])) != 0;
                    Assert.True(equal == (keys[i] == keys[j]), $"{ids[i]} and {ids[j]}: assembly says {equal}, reference keys {keys[i]} and {keys[j]}");
                }
            }
        }
    }

    /// <summary>Text put into an error message comes back unchanged through a JSON parser.</summary>
    [Fact]
    public void EscapedText_ReadsBackUnchanged()
    {
        var text = string.Concat(Enumerable.Range(0, 0x180).Select(c => (char)c)) + "\"\\ 日本 😀";
        var bytes = Encoding.UTF8.GetBytes(text);
        var room = new byte[bytes.Length * 6];
        fixed (byte* source = bytes, destination = room)
        {
            var length = (int)(Exports.NativeEscape(destination, source, (nuint)bytes.Length) - destination);
            Assert.Equal(text, JsonSerializer.Deserialize<string>("\"" + Encoding.UTF8.GetString(room, 0, length) + "\""));
        }
    }

    /// <summary>
    /// Compares every fact of one line.
    /// </summary>
    /// <param name="line">The line.</param>
    /// <returns>Whether both sides took it for a message.</returns>
    private static bool Compare(string line)
    {
        JsonRpcLine expected;
        var halves = false;
        try
        {
            expected = JsonRpcLine.Parse(line, capturePayload: true);
        }
        catch (InvalidOperationException)
        {
            // Valid JSON with half a surrogate pair as an escape ("\ud83d") in a member's name or in the method. The
            // reference cannot make a string of it, and such a line ended the whole session. The assembly takes the
            // half for a character like any other, so its facts are those of the line with another one in its place.
            expected = JsonRpcLine.Parse(HalfOfAPair().Replace(line, OtherCharacter), capturePayload: true);
            halves = true;
        }

        var bytes = Encoding.UTF8.GetBytes(line);
        var facts = stackalloc long[9];
        var method = stackalloc byte[256];
        // An empty array has no address; one byte more changes nothing, because the length is passed.
        fixed (byte* start = bytes.Length == 0 ? new byte[1] : bytes)
        {
            Exports.NativeMessage(start, (nuint)bytes.Length, facts, method);
        }

        string Show() => $"line: {line}";
        Assert.True((long)expected.Kind == Kind(facts[0]), $"kind {Kind(facts[0])} instead of {expected.Kind}; {Show()}");
        if (expected.Kind == JsonRpcKind.Invalid)
        {
            return false;
        }

        string? Range(int at)
        {
            var text = facts[at] < 0 ? null : Encoding.UTF8.GetString(bytes, (int)facts[at], (int)facts[at + 1]);
            return halves && text is not null ? HalfOfAPair().Replace(text, OtherCharacter) : text;
        }

        Assert.True(expected.HasError == (facts[1] != 0), $"error; {Show()}");
        Assert.True(expected.IdRaw == Range(2), $"id {Range(2)} instead of {expected.IdRaw}; {Show()}");
        Assert.True(expected.ParamsRaw == Range(4), $"params {Range(4)}; {Show()}");
        Assert.True(expected.ResultRaw == Range(6), $"result {Range(6)}; {Show()}");
        var name = facts[8] < 0 ? null : Encoding.UTF8.GetString(method, (int)facts[8]);
        // With halves in it, the decoded text has no counterpart in .NET: only whether there is a method counts.
        Assert.True(halves ? expected.Method is null == name is null : expected.Method == name, $"method {name} instead of {expected.Method}; {Show()}");
        return true;
    }

    /// <summary>Written in place of an escaped half of a pair; as long as one, so every offset stays.</summary>
    private const string OtherCharacter = @"\ufffd";

    /// <summary>Finds escapes that name half of a surrogate pair, whether the other half follows or not.</summary>
    /// <returns>The pattern.</returns>
    [GeneratedRegex(@"\\u[dD][89a-fA-F][0-9a-fA-F]{2}")]
    private static partial Regex HalfOfAPair();

    /// <summary>Translates the assembly's kind to the reference's order (both start with "invalid").</summary>
    /// <param name="kind">MSG_*.</param>
    /// <returns>The value of the matching <see cref="JsonRpcKind"/>.</returns>
    private static long Kind(long kind) => kind;
}

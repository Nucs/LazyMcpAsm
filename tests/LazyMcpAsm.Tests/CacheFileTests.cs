using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Unicode;
using LazyMcpAsm.Native;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Cache files something went wrong with: a power cut, a flipped bit, another program's lock, a careless hand.
/// None may reach a client, each has to be explained in the log, and the next answer of a server has to repair it.
/// </summary>
/// <remarks>
/// A test runs for the reference, too, where the reference copes. With a file that is no UTF-8, or whose members are
/// of another type than expected, it ends at every start ("fatal: ..."); the assembly deliberately does not.
/// </remarks>
public sealed unsafe class CacheFileTests : ProxyTest
{
    private const string Unreadable = "cache unreadable, ignoring it: ";

    /// <summary>The cache file of the session tests' server.</summary>
    private string CacheFile => Path.Combine(Folder.Cache, "fake.cache.json");

    /// <summary>
    /// A file without a byte, which is what a power cut leaves behind, is reported like any other broken one: it is
    /// the only trace of why a session started its server.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void EmptyFile_IsReportedAndRepaired(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        File.WriteAllBytes(CacheFile, []);

        using var session = new ProxySession(proxy, Folder, command);
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list"));
        Assert.Equal(0, session.End());

        var events = Folder.RawEvents();
        Assert.StartsWith(Unreadable, events[0]);
        if (proxy == Proxy.Assembly)
        {
            Assert.Equal(Unreadable + "not a JSON document", events[0]);
            Assert.Single(events, line => line.StartsWith(Unreadable, StringComparison.Ordinal)); // said once
        }

        Assert.Equal(["initialize", "tools/list"], Methods(SessionFolder.Version));
    }

    /// <summary>
    /// A file another program holds open is reported with Windows' reason, and the session goes on. No other system lets
    /// a program keep others from a file.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void FileInTheWay_IsReported(Proxy proxy)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "only Windows keeps programs from a file that another one holds");
        var command = Folder.Command();
        Folder.Warm(command);
        using var inTheWay = new FileStream(CacheFile, FileMode.Open, FileAccess.Read, FileShare.None);
        using var session = new ProxySession(proxy, Folder, command); // in this order: the C# proxy reads the file as soon as it runs
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Folder.WaitForEvent("cache write failed");
        inTheWay.Dispose();
        Assert.Equal(0, session.End());
        var reason = Folder.RawEvents()[0];
        Assert.StartsWith(Unreadable, reason);
        Assert.NotEqual(Unreadable + "not a JSON document", reason);
        Assert.True(reason.Length > Unreadable.Length + 10, reason); // a sentence, not only the words before it
    }

    /// <summary>
    /// A protocol version whose value is no object has no answers. It goes when the file is written again, and is not
    /// carried on as an empty one.
    /// </summary>
    /// <param name="proxy">The program under test.</param>
    [Theory]
    [InlineData(Proxy.Assembly)]
    [InlineData(Proxy.Reference)]
    public void VersionsWithoutAnswers_AreLeftOutOfTheNextFile(Proxy proxy)
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var good = File.ReadAllText(CacheFile);
        var end = good.LastIndexOf("}}", StringComparison.Ordinal);
        File.WriteAllText(CacheFile, good[..end].Replace("\"versions\":{", "\"versions\":{\"2025-06-18\":5,") + ",\"a\":null,\"b\":[{}],\"c\":\"{\"}}");

        using var session = new ProxySession(proxy, Folder, command);
        Assert.Contains("\"name\":\"fake\"", session.Request("1", "initialize", """{"protocolVersion":"2024-11-05","capabilities":{}}"""));
        Folder.WaitForEvent("cache updated: 2024-11-05 initialize");
        Assert.Equal(0, session.End());

        Assert.Equal([SessionFolder.Version, "2024-11-05"], Versions());
        Assert.Equal(["initialize", "tools/list"], Methods(SessionFolder.Version));
        Assert.DoesNotContain(Folder.RawEvents(), line => line.StartsWith(Unreadable, StringComparison.Ordinal));
    }

    /// <summary>The recorded version is written once and with all it had, also when its old value was no object.</summary>
    [Fact]
    public void RecordedVersion_IsWrittenOnce()
    {
        using var native = Options();
        Write(native, """{"v1":{"tools/list":[1]},"v0":{"initialize":{}},"v1":{"initialize":{},"prompts/list":[3]}}""");
        native.Record(native.Fingerprint(), "v1", 2, "[2]");
        Assert.Equal(["v0", "v1"], Versions());
        Assert.Equal(["initialize", "prompts/list", "tools/list"], Methods("v1"));
        Assert.Equal("[2]", native.Cached("v1", 2));

        Write(native, """{"v1":5,"v0":{"initialize":{}}}""");
        native.Record(native.Fingerprint(), "v1", 2, "[2]");
        Assert.Equal(["v0", "v1"], Versions());
        Assert.Equal(["tools/list"], Methods("v1"));
    }

    /// <summary>
    /// One flipped bit inside a description leaves valid JSON that is no UTF-8. Clients in Rust end the session at
    /// such a line, so the file is not used, and the server's next answers replace it.
    /// </summary>
    [Fact]
    public void FileThatIsNoUtf8_IsNotServed()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var bytes = File.ReadAllBytes(CacheFile);
        bytes[bytes.AsSpan().IndexOf("é"u8) + 1] ^= 0x40;
        File.WriteAllBytes(CacheFile, bytes);

        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        Assert.Contains("\"name\":\"fake\"", session.Initialize());
        Assert.Contains("\"name\":\"echo\"", session.Request("1", "tools/list"));
        Assert.Equal(0, session.End());

        Assert.Equal(Unreadable + "not a JSON document", Folder.RawEvents()[0]);
        Assert.True(Utf8.IsValid(File.ReadAllBytes(CacheFile)));
        Assert.Equal(["initialize", "tools/list"], Methods(SessionFolder.Version));
    }

    /// <summary>
    /// An answer that is no UTF-8 is not kept: with it no session could use the file, and every answer in it would be
    /// lost. The log says so, because the server is then started by every session.
    /// </summary>
    [Fact]
    public void AnswerThatIsNoUtf8_IsNotKept()
    {
        using var native = Options();
        native.Record(native.Fingerprint(), "v1", 1, "{}");
        var before = File.ReadAllBytes(CacheFile);

        var broken = "{\"tools\":\"?\"}"u8.ToArray();
        broken[^3] = 0xC3; // the first byte of a character whose second one is missing
        fixed (byte* hex = Encoding.ASCII.GetBytes(native.Fingerprint()), version = "v1"u8, answer = broken)
        {
            var record = stackalloc long[] { (long)hex, (long)version, 2, 2, (long)answer, broken.Length };
            Exports.NativeRecord(record);
        }

        Assert.Equal(before, File.ReadAllBytes(CacheFile));
        Assert.Equal("cache write failed (the next session asks the server again): the server's answer is not valid UTF-8", Folder.RawEvents()[^1]);
        Assert.Empty(Directory.GetFiles(Folder.Cache, "*.tmp"));
    }

    /// <summary>
    /// A file somebody has formatted by hand still gives answers of one line each: a line break in one would cut the
    /// message in two.
    /// </summary>
    [Fact]
    public void FormattedFile_StillGivesOneLinePerAnswer()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var formatted = JsonNode.Parse(File.ReadAllText(CacheFile))!.ToJsonString(new JsonSerializerOptions { WriteIndented = true, IndentCharacter = '\t', NewLine = "\r\n" });
        File.WriteAllText(CacheFile, formatted);

        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        AssertSameResult($$"""{"result":{{SessionFolder.CachedInitialize}}}""", session.Initialize());
        AssertSameResult($$"""{"result":{{SessionFolder.CachedTools}}}""", session.Request("1", "tools/list"));
        Assert.Equal(0, session.End());
        Assert.Empty(session.Rest());
        Assert.Empty(Folder.RawEvents());
        Assert.Equal(formatted, File.ReadAllText(CacheFile)); // only the copy in memory was changed
    }

    /// <summary>
    /// Several answers of one batch are written straight out of the file's memory, the head of each over the bytes
    /// before it. Neighbours must not notice, whatever the order and however long the ids are.
    /// </summary>
    [Fact]
    public void AnswersOfOneBatch_DoNotDisturbEachOther()
    {
        var command = Folder.Command();
        Folder.Warm(command);
        var ids = new List<string>();
        var batch = new StringBuilder(ProxySession.InitializeLine + "\n");
        for (var i = 1; i <= 60; i++)
        {
            ids.Add(i % 3 == 0 ? $"\"{new string('i', i * 2)}\"" : i.ToString());
            batch.Append($$$"""{"jsonrpc":"2.0","id":{{{ids[^1]}}},"method":"{{{(i % 2 == 0 ? "initialize" : "tools/list")}}}","params":{"protocolVersion":"{{{SessionFolder.Version}}}"}}""").Append('\n');
        }

        using var session = new ProxySession(Proxy.Assembly, Folder, command);
        session.SendBytes(Encoding.UTF8.GetBytes(batch.ToString()));
        Assert.Equal($$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""", session.Next());
        for (var i = 1; i <= 60; i++)
        {
            Assert.Equal($$"""{"jsonrpc":"2.0","id":{{ids[i - 1]}},"result":{{(i % 2 == 0 ? SessionFolder.CachedInitialize : SessionFolder.CachedTools)}}}""", session.Next());
        }

        Assert.Equal(0, session.End());
        Assert.Empty(session.Rest());
    }

    /// <summary>
    /// Whatever happens to a cache file, the assembly finds in it what the reference finds, and what only the assembly
    /// survives gives nothing.
    /// </summary>
    [Fact]
    public void DamagedFiles_GiveWhatTheReferenceFinds()
    {
        using var native = Options();
        Write(native, """
            { "v1" : {"initialize":{"a":[1,-2.5e3,true,null,"é\u00e9\n"],"b":{}} , "tools/list":{"tools":[{"name":"x \"y\" \\","d":"日本語 😀"}]},"init":1,"tools":2,"resources/list":12},
              "v4":{"tools/list":{"tools":[{"name":"x \"y\" \\","d":"日本語 😀"}]},"initialize":{"a":[1,-2.5e3,true,null,"é\u00e9\n"],"b":{}},"init":12,"resources/list":123},
              "v2":{"tools\/list":"second","prompts/list":[[[]]],"else":0,"tools/list2":3},"v\u0033":{"resources/list":{"r":"}"}},"v1x":7,"v":{"initialize":4} }
            """);
        var good = File.ReadAllBytes(CacheFile);
        Assert.NotNull(native.Cached("v1", 1));
        string[] pieces = ["\"", "{", "}", "[", "]", ",", ":", "\\", "\n", "\0", " ", "0", "e", "é", "null"];
        string[] members = [" ", "\n", "\r\n\t", "\"v1\":{\"initialize\":1},", "\"v2\":5,", "\"versions\":{},", "\"tools/list\":\"later\",", "\"init\":[],"];
        (string Version, int Tag)[] answers = [("v1", 1), ("v1", 2), ("v2", 2), ("v2", 3), ("v3", 4), ("v4", 1), ("v4", 2), ("v4", 4)]; // v4 repeats v1's
        var random = new Random(12);
        var found = 0;
        for (var round = 0; round < 2_000; round++)
        {
            var bytes = good.ToList();
            for (var changes = random.Next(1, 4); changes > 0; changes--)
            {
                var at = random.Next(bytes.Count);
                switch (random.Next(8))
                {
                    case 0:
                        bytes[at] ^= (byte)(1 << random.Next(8));
                        break;
                    case 1:
                        bytes.RemoveRange(at, Math.Min(random.Next(1, 8), bytes.Count - at));
                        break;
                    case 2:
                        bytes.InsertRange(at, Encoding.UTF8.GetBytes(pieces[random.Next(pieces.Length)]));
                        break;
                    case 3 when random.Next(4) == 0:
                        bytes.RemoveRange(at, bytes.Count - at); // cut off
                        break;
                    default: // whitespace or a whole member, behind a brace or a comma: the document may stay valid
                        var token = bytes.IndexOf((byte)"{,"[random.Next(2)], at);
                        bytes.InsertRange(token + 1, Encoding.UTF8.GetBytes(members[random.Next(members.Length)]));
                        break;
                }
            }

            var file = bytes.ToArray();
            File.WriteAllBytes(CacheFile, file);
            var (version, tag) = answers[random.Next(answers.Length)];
            var expected = Expected(native, version, tag);
            var actual = native.Cached(version, tag);
            Assert.True(expected == actual, $"round {round}, {version} {tag}\nreference: {expected}\nassembly: {actual}\n{Convert.ToHexString(file)}\n{Encoding.UTF8.GetString(file)}");
            found += expected is null ? 0 : 1;
        }

        Assert.InRange(found, 300, 1_700); // both kinds of files were among them
    }

    /// <summary>
    /// The UTF-8 check gives .NET's verdict for every two bytes after every first one, at every distance from the end,
    /// and for long texts with one odd place. Nothing behind the text is read: the next byte is a crash.
    /// </summary>
    [Fact]
    public void Utf8_IsJudgedLikeDotNet()
    {
        byte[] followers = [0x00, 0x20, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC2, 0xE0, 0xF0, 0xFF];
        var bytes = new byte[4];
        fixed (byte* text = bytes)
        {
            for (var first = 0; first < 256; first++)
            {
                for (var second = 0; second < 256; second++)
                {
                    foreach (var third in followers)
                    {
                        foreach (var fourth in followers)
                        {
                            (bytes[0], bytes[1], bytes[2], bytes[3]) = ((byte)first, (byte)second, third, fourth);
                            if (Exports.NativeUtf8(text, 4) != Verdict(bytes))
                            {
                                Assert.Fail($"differs for {Convert.ToHexString(bytes)}");
                            }
                        }
                    }
                }
            }
        }

        var random = new Random(4);
        string[] characters = ["a", "\u001f", "\n", " ", "\u007f", "\u0080", "\u07ff", "\u0800", "\ud7ff", "\ue000", "\uffff", "\U00010000", "\U0010ffff"];
        for (var round = 0; round < 40_000; round++)
        {
            var built = new List<byte>();
            for (var length = random.Next(0, 220); built.Count < length;)
            {
                built.AddRange(Encoding.UTF8.GetBytes(random.Next(12) == 0 ? characters[random.Next(characters.Length)] : new string('x', random.Next(1, 80))));
            }

            var sample = built.ToArray();
            if (sample.Length > 0 && random.Next(2) == 0)
            {
                sample[random.Next(sample.Length)] = (byte)random.Next(256);
                sample = random.Next(4) == 0 ? sample[..random.Next(sample.Length)] : sample;
            }

            using var guarded = new GuardedText(sample);
            Assert.True(Exports.NativeUtf8(guarded.Start, (nuint)sample.Length) == Verdict(sample), $"differs for {Convert.ToHexString(sample)}");
        }
    }

    /// <summary>
    /// .NET's verdict in the form of the assembly's export.
    /// </summary>
    /// <param name="bytes">Any bytes.</param>
    /// <returns>0 when they are no UTF-8, else 1, plus 2 when a control character is among them.</returns>
    private static int Verdict(ReadOnlySpan<byte> bytes) => !Utf8.IsValid(bytes) ? 0 : bytes.IndexOfAnyInRange((byte)0, (byte)0x1F) < 0 ? 1 : 3;

    /// <summary>
    /// The assembly on a command line whose cache is the test's, for a server without files of its own.
    /// </summary>
    /// <returns>The options; one test at a time has them.</returns>
    private NativeOptions Options() => new("--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", "node", "a");

    /// <summary>
    /// Writes a cache file for this build of the server.
    /// </summary>
    /// <param name="native">Whose fingerprint it carries.</param>
    /// <param name="versions">The raw "versions".</param>
    private void Write(NativeOptions native, string versions)
    {
        Directory.CreateDirectory(Folder.Cache);
        File.WriteAllText(CacheFile, $$"""{"fingerprint":"{{native.Fingerprint()}}","versions":{{versions}}}""");
    }

    /// <summary>
    /// What the reference finds in the cache file as it is now.
    /// </summary>
    /// <param name="native">Whose fingerprint it looks for.</param>
    /// <param name="version">The protocol version.</param>
    /// <param name="tag">The method, as <see cref="NativeOptions.Cached"/> takes it.</param>
    /// <returns>The raw answer on one line, as the assembly gives it; null when there is none, also when the reference
    /// gives up on the whole file.</returns>
    private string? Expected(NativeOptions native, string version, int tag)
    {
        string[] methods = ["", "initialize", "tools/list", "prompts/list", "resources/list", "resources/templates/list"];
        try
        {
            if (!Utf8.IsValid(File.ReadAllBytes(CacheFile)))
            {
                return null; // the reference would only notice when it comes upon the place
            }

            var reference = new ServerCache(CacheFile, native.Fingerprint(), FileLog.Disabled);
            return !reference.TryGet(version, methods[tag], out var answer) ? null
                : answer.Any(c => c < ' ') ? string.Concat(answer.Select(c => c < ' ' ? ' ' : c)) : answer;
        }
        catch (InvalidOperationException)
        {
            return null;
        }
    }

    /// <summary>
    /// The protocol versions in the cache file.
    /// </summary>
    /// <returns>Their names in the file's order, repeated ones included.</returns>
    private string[] Versions()
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(CacheFile));
        return document.RootElement.GetProperty("versions").EnumerateObject().Select(version => version.Name).ToArray();
    }

    /// <summary>
    /// The methods the cache file has answers to.
    /// </summary>
    /// <param name="version">For which protocol version.</param>
    /// <returns>Their names, sorted: the two proxies write them in different orders.</returns>
    private string[] Methods(string version)
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(CacheFile));
        return document.RootElement.GetProperty("versions").GetProperty(version).EnumerateObject().Select(method => method.Name).Order(StringComparer.Ordinal).ToArray();
    }
}

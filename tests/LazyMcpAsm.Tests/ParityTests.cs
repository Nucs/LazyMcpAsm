using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Random comparisons with the C# proxy beyond <see cref="TwinTests"/>, whose client is orderly: here everything is sent
/// at once and in fragments, the cache file is damaged, and the command line is mistyped. Both programs must leave the
/// same behind.
/// </summary>
/// <remarks>
/// Every case has a number that makes it again: the seed's hundred thousands plus its place. LAZYMCP_TWIN_SESSIONS sets how
/// many a seed plays; a run of thousands belongs on a machine with nothing else to do.
/// </remarks>
[System.Runtime.Versioning.SupportedOSPlatform("windows")]
public sealed partial class ParityTests
{
    /// <summary>Skips the tests where there is no second program to compare with.</summary>
    public ParityTests() => Assert.SkipUnless(OperatingSystem.IsWindows(), Platform.ReferenceIsForWindows);

    /// <summary>
    /// What a case returns for the C# proxy when it ended with an exception nobody caught. A cache file with a part of
    /// another type than expected does that, at every start until somebody deletes the file, and so does a number of
    /// minutes that is none or too large. There is nothing to compare then, so the case itself says what is right.
    /// </summary>
    private const string ReferenceCrashed = "the C# proxy crashed";

    private static readonly int Count = int.Parse(Environment.GetEnvironmentVariable("LAZYMCP_TWIN_SESSIONS") ?? "5");

    /// <summary>
    /// A client that writes all its lines without waiting, cut anywhere, gets the same answers, and its server the same
    /// lines in the same order. A line may arrive in a hundred pieces or a hundred lines in one.
    /// </summary>
    /// <param name="seed">The random seed.</param>
    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void Storms_ComeOutTheSame(int seed) => Compare(seed, number =>
    {
        var storm = Storm.Create(new Random(number));
        return (proxy => Play(storm, new Random(number), proxy), () => storm.ToString());
    });

    /// <summary>
    /// A cache file that was cut off, overwritten in places, edited by hand or written by something else leads to the same
    /// answers, the same server starts and the same file afterwards.
    /// </summary>
    /// <param name="seed">The random seed.</param>
    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void DamagedCaches_ComeOutTheSame(int seed) => Compare(seed, number =>
    {
        string description = "";
        return (proxy => PlayWithDamagedCache(new Random(number), proxy, out description), () => description);
    }, right: result => result.Split('\n').Count(line => line.Contains("\"result\":")) == 3 && result.Contains("\nexit code 0\n"));

    /// <summary>
    /// A command line is accepted or refused by both, for the same reason in the same words.
    /// </summary>
    /// <param name="seed">The random seed.</param>
    /// <remarks>
    /// The C# proxy writes its reason into the real user's log, whatever LOCALAPPDATA says, so this runs only where that
    /// does no harm: on a machine that sets CI or LAZYMCP_THROWAWAY.
    /// </remarks>
    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public void CommandLines_AreUnderstoodTheSameWay(int seed)
    {
        if (Environment.GetEnvironmentVariable("CI") is null && Environment.GetEnvironmentVariable("LAZYMCP_THROWAWAY") is null)
        {
            Assert.Skip("the C# proxy would write into the real user's log; set LAZYMCP_THROWAWAY on a machine where that is fine");
        }

        Compare(seed, number =>
        {
            var arguments = CommandLine(new Random(number));
            return (proxy => Outcome(proxy, arguments), () => string.Join(" ", arguments.Select(CRuntime.Quote)));
        }, right: result => result.StartsWith("exit code 0\n" + Pong + "\n\n", StringComparison.Ordinal) || (result.StartsWith("exit code 2\n\n", StringComparison.Ordinal) && result.Contains(": ")));
    }

    /// <summary>
    /// A last line without its newline still counts when the client then closes the pipe: some clients end that way.
    /// </summary>
    [Fact]
    public void LastLineWithoutANewline_IsTreatedTheSame() => Compare(1, _ => (proxy =>
    {
        using var folder = new SessionFolder();
        var command = folder.Command();
        folder.Warm(command);
        using var session = new ProxySession(proxy, folder, command);
        session.Send(ProxySession.InitializeLine);
        session.SendBytes("""{"jsonrpc":"2.0","id":7,"method":"ping"}"""u8);
        var code = session.End();
        return $"{string.Join('\n', session.Rest().Order(StringComparer.Ordinal))}\nexit code {code}\n{string.Join('\n', folder.CommonEvents())}";
    }, () => "initialize, then a ping without a newline"), 1);

    /// <summary>
    /// Plays cases against both programs and compares what they return.
    /// </summary>
    /// <param name="seed">The random seed.</param>
    /// <param name="make">Makes a case from its number: how to play it, and how to describe it in a failure.</param>
    /// <param name="count">How many cases, or null for as many as the environment asks for.</param>
    /// <param name="right">Judges the assembly's result when the C# proxy crashed; without it a crash is a difference.</param>
    private static void Compare(int seed, Func<int, (Func<Proxy, string> Play, Func<string> Describe)> make, int? count = null, Func<string, bool>? right = null)
    {
        for (var i = 0; i < (count ?? Count); i++)
        {
            var number = seed * 100_000 + i;
            var (play, describe) = make(number);
            var results = new string[2];
            Parallel.For(0, 2, which => results[which] = play(which == 0 ? Proxy.Assembly : Proxy.Reference));
            if (results[1] == ReferenceCrashed && right is not null)
            {
                Assert.True(right(results[0]), $"case {number}:\n{describe()}\n--- assembly\n{results[0]}\n--- reference\n{results[1]}");
                continue;
            }

            Assert.True(results[0] == results[1], $"case {number}:\n{describe()}\n--- assembly\n{results[0]}\n--- reference\n{results[1]}");
        }
    }

    /// <summary>
    /// Plays one storm.
    /// </summary>
    /// <param name="storm">What is sent.</param>
    /// <param name="random">Cuts it into fragments, the same way for both programs.</param>
    /// <param name="proxy">The program.</param>
    /// <returns>What the client got (without its order: local answers may overtake the server's), the server's lines, the log.</returns>
    private static string Play(Storm storm, Random random, Proxy proxy)
    {
        using var folder = new SessionFolder();
        var command = folder.Command(storm.Switches);
        if (storm.Warm)
        {
            folder.Warm(command);
        }

        using var session = new ProxySession(proxy, folder, command);
        var bytes = storm.Bytes;
        var most = random.Next(4) switch { 0 => 7, 1 => 300, 2 => 70_000, _ => bytes.Length };
        for (var at = 0; at < bytes.Length;)
        {
            // Small pieces only at the start: a thousand of them show what a million would.
            var size = Math.Min(bytes.Length - at, at > 4000 && most < 70_000 ? 70_000 : random.Next(1, most + 1));
            session.SendBytes(bytes.AsSpan(at, size));
            at += size;
            if (random.Next(50) == 0)
            {
                Thread.Sleep(1); // so that some reads end in the middle of a line
            }
        }

        var lines = Enumerable.Range(0, storm.Answers).Select(_ => Comparable(session.Next())).Order(StringComparer.Ordinal).ToArray();
        var code = session.End();
        return $"{Shortened(lines)}\nexit code {code}\nafterwards: {Shortened(session.Rest())}\n--- servers\n{Traces(folder)}";
    }

    /// <summary>
    /// Damages a cache file, plays a session with it, and reads the file again.
    /// </summary>
    /// <param name="random">Decides everything; both programs get one of the same seed.</param>
    /// <param name="proxy">The program.</param>
    /// <param name="description">Says what was done to the file.</param>
    /// <returns>The answers in order, the servers' lines, the log and the file.</returns>
    private static string PlayWithDamagedCache(Random random, Proxy proxy, out string description)
    {
        using var folder = new SessionFolder();
        // The switches make the command line, and so the fingerprint, the same for both programs only when the record's
        // folder is left out of it. So the servers here do not record.
        string[] command = [SessionFolder.Server];
        folder.Warm(command);
        var path = Path.Combine(folder.Cache, "fake.cache.json");
        var file = File.ReadAllBytes(path);
        var steps = new List<string>();
        for (var i = random.Next(1, 4); i > 0; i--)
        {
            file = Damage(random, file, steps);
        }

        description = string.Join(", then ", steps) + $"\n{Encoding.Latin1.GetString(file)[..Math.Min(file.Length, 900)]}";
        File.WriteAllBytes(path, file);
        using var session = new ProxySession(proxy, folder, command);
        var result = new StringBuilder();
        var version = random.Next(4) == 0 ? "2025-06-18" : SessionFolder.Version;
        try
        {
            result.Append(Comparable(session.Request("1", "initialize", $$$"""{"protocolVersion":"{{{version}}}","capabilities":{}}"""))).Append('\n');
            result.Append(Comparable(session.Request("2", "tools/list"))).Append('\n');
            result.Append(Comparable(session.Request("3", "tools/call", ProxySession.ToolCall("x")))).Append('\n');
            result.Append("exit code ").Append(session.End()).Append('\n').AppendJoin('\n', session.Rest());
        }
        catch (Exception e) when (proxy == Proxy.Reference && e is EndOfStreamException or IOException && folder.RawEvents().Any(line => line.StartsWith("fatal: ", StringComparison.Ordinal)))
        {
            return ReferenceCrashed;
        }

        // The C# proxy reports an unreadable file whenever it looks at it, in .NET's words; the assembly once, in its own.
        result.Append("\n--- log\n").AppendJoin('\n', folder.CommonEvents().Select(line => line.StartsWith("cache unreadable", StringComparison.Ordinal) ? "cache unreadable" : line).Distinct());
        return result.Append("\n--- file\n").Append(Sorted(File.ReadAllBytes(path))).ToString();
    }

    /// <summary>
    /// Writes a cache file down without the order of its members, which means nothing and differs.
    /// </summary>
    /// <param name="file">The file's bytes.</param>
    /// <returns>Its JSON with sorted members, or its text when it is no JSON.</returns>
    private static string Sorted(byte[] file)
    {
        static JsonNode? Sort(JsonNode? node) => node switch
        {
            JsonObject members => new JsonObject(members.OrderBy(m => m.Key, StringComparer.Ordinal).Select(m => KeyValuePair.Create(m.Key, Sort(m.Value)))),
            JsonArray items => new JsonArray(items.Select(Sort).ToArray()),
            _ => node?.DeepClone(),
        };
        try
        {
            return Sort(JsonNode.Parse(file))?.ToJsonString() ?? "null";
        }
        catch (Exception e) when (e is JsonException or ArgumentException or InvalidOperationException)
        {
            return Encoding.Latin1.GetString(file);
        }
    }

    /// <summary>
    /// Does one thing to a cache file that nobody should do.
    /// </summary>
    /// <param name="random">Decides what, and where.</param>
    /// <param name="file">The file's bytes.</param>
    /// <param name="steps">Gets a description of it.</param>
    /// <returns>The new bytes.</returns>
    private static byte[] Damage(Random random, byte[] file, List<string> steps)
    {
        var at = random.Next(file.Length + 1);
        switch (random.Next(14))
        {
            case 0:
                steps.Add($"cut off at {at}");
                return file[..at];
            case 1 when file.Length > 0:
                var changed = file.ToArray();
                at = random.Next(file.Length);
                changed[at] = (byte)random.Next(32, 127); // printable: bytes that are no UTF-8 have a test of their own
                steps.Add($"byte {at} became '{(char)changed[at]}'");
                return changed;
            case 2:
                var extra = random.Next(6) switch { 0 => "\0\0\0\0"u8.ToArray(), 1 => "  \r\n\t"u8.ToArray(), 2 => ","u8.ToArray(), 3 => "}"u8.ToArray(), 4 => "\""u8.ToArray(), _ => "{\"x\":1}"u8.ToArray() };
                steps.Add($"{extra.Length} bytes put in at {at}");
                return [.. file[..at], .. extra, .. file[at..]];
            case 3:
                var end = Math.Min(file.Length, at + random.Next(1, 40));
                steps.Add($"{end - at} bytes taken out at {at}");
                return [.. file[..at], .. file[end..]];
            case 4:
                steps.Add("a byte order mark in front");
                return [0xEF, 0xBB, 0xBF, .. file];
            case 5:
                var whole = random.Next(7) switch { 0 => "", 1 => " \n", 2 => "null", 3 => "[]", 4 => "{}", 5 => "{\"versions\":{}}", _ => "0" };
                steps.Add($"replaced by '{whole}'");
                return Encoding.UTF8.GetBytes(whole);
            case 6:
                steps.Add("zeros at the end, as after a power cut");
                return [.. file[..at], .. new byte[random.Next(1, 5000)]];
            default:
                return Edit(random, file, steps);
        }
    }

    /// <summary>
    /// Edits a cache file as a program would that knows JSON but not this file.
    /// </summary>
    /// <param name="random">Decides what.</param>
    /// <param name="file">The file's bytes.</param>
    /// <param name="steps">Gets a description of it.</param>
    /// <returns>The new bytes; the same when they are no JSON object any more.</returns>
    private static byte[] Edit(Random random, byte[] file, List<string> steps)
    {
        JsonObject? root;
        try
        {
            root = JsonNode.Parse(file) as JsonObject;
            if (root?["versions"] is not JsonObject versions || versions.FirstOrDefault(v => v.Value is JsonObject) is not { Key: { } version } || root["fingerprint"] is null)
            {
                return file; // an earlier step left too little of it
            }

            JsonNode Other() => random.Next(6) switch { 0 => 5, 1 => "text", 2 => new JsonArray(1, "a"), 3 => true, 4 => new JsonObject(), _ => new JsonObject { ["protocolVersion"] = 1 } };
            switch (random.Next(9))
            {
                case 0:
                    steps.Add("another fingerprint");
                    root["fingerprint"] = new string('A', 64);
                    break;
                case 1:
                    steps.Add("the fingerprint in lower case");
                    root["fingerprint"] = root["fingerprint"]!.ToString().ToLowerInvariant();
                    break;
                case 2:
                    steps.Add("a fingerprint that is no text");
                    root["fingerprint"] = Other();
                    break;
                case 3:
                    steps.Add("no fingerprint");
                    root.Remove("fingerprint");
                    break;
                case 4:
                    steps.Add("members nobody knows");
                    root.Insert(random.Next(2), "comment", "versions");
                    versions[version]!.AsObject()["x/y"] = Other();
                    break;
                case 5:
                    steps.Add("a version that is no object");
                    versions["2025-06-18"] = Other();
                    break;
                case 6:
                    steps.Add("an answer of another kind");
                    versions[version]![random.Next(2) == 0 ? "initialize" : "tools/list"] = Other();
                    break;
                case 7:
                    steps.Add("one answer missing");
                    versions[version]!.AsObject().Remove(random.Next(2) == 0 ? "initialize" : "tools/list");
                    break;
                default:
                    steps.Add("the versions are no object");
                    root["versions"] = Other();
                    break;
            }
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or ArgumentException)
        {
            return file; // an earlier step left something this one cannot work with
        }

        return Encoding.UTF8.GetBytes(root.ToJsonString());
    }

    /// <summary>
    /// Makes up a command line: often a good one, often with one mistake in it.
    /// </summary>
    /// <param name="random">Decides everything.</param>
    /// <returns>The proxy's arguments. Good ones name a server that is never started.</returns>
    private static string[] CommandLine(Random random)
    {
        string Pick(params string[] texts) => texts[random.Next(texts.Length)];
        var arguments = new List<string>();
        for (var i = random.Next(1, 5); i > 0; i--)
        {
            arguments.AddRange(random.Next(12) switch
            {
                0 or 1 or 2 or 3 => ["--name", Pick("fake", "fake", "fake", "a.b_c-9", "", "a b", "é", "a/b", "..", "x\"y", new string('n', 300))],
                4 or 5 or 6 => ["--idle-minutes", Pick("0", "15", "1.5", ".5", "5.", "1e2", "1E-2", "+3", "-1", "-0", " 7 ", "\t7", "1,5", "1,000", "0x10", "NaN", "Infinity", "-Infinity", "∞", "", "1e400", "1e-400", "99999999999", "0.0001", "١", "1_0", "1 0", "2147483647", "35791.4", "1e", "e1", "--", "1.5.2")],
                7 => ["--on-backend-start", Pick(@"C:\none\x.exe", "x.exe", @"\x.exe", "C:x.exe", "C:/none/x.exe", @"\\server\share\x.exe", "")],
                8 => ["--on-backend-start-args", Pick("{pid}", "", "a \"b\" {name}")],
                9 => [Pick("--help", "-h", "--name=fake", "name", "", "/?", "--Name", "--idle-minutes ")],
                10 => [Pick("--name", "--idle-minutes", "--on-backend-start")], // its value is whatever comes next
                _ => ["--name", "fake", "--idle-minutes", "15"],
            });
        }

        if (random.Next(3) > 0 && !arguments.Contains("--name"))
        {
            arguments.InsertRange(0, ["--name", "fake"]);
        }

        return random.Next(8) switch
        {
            0 => [.. arguments],
            1 => [.. arguments, "--"],
            _ => [.. arguments, "--", Pick("none.exe", @"C:\no folder\none.exe", "cmd", ""), Pick("--name", "a b", "\\\"", "")],
        };
    }

    /// <summary>What both programs answer to the ping that <see cref="Outcome"/> sends, when they accept the command line.</summary>
    private const string Pong = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";

    /// <summary>Held while a C# proxy writes into the one log that all its copies with a bad command line share.</summary>
    private static readonly Lock ReferenceLog = new();

    /// <summary>
    /// Runs a program with a command line and nothing to read, and reads why it refused it.
    /// </summary>
    /// <param name="proxy">The program.</param>
    /// <param name="arguments">Its arguments.</param>
    /// <returns>The exit code, what it wrote to stdout, and the reason in its log.</returns>
    private static string Outcome(Proxy proxy, string[] arguments)
    {
        // One C# copy at a time: two that log at the same moment may overwrite each other's line.
        using var turn = proxy == Proxy.Reference ? ReferenceLog.EnterScope() : default;
        using var folder = new SessionFolder();
        // The assembly takes the folder from the environment, the C# proxy from Windows. The C# proxy's log is as old as
        // this Windows user, and Windows gives out process numbers again: only what is new since here is this process's.
        var log = Path.Combine(proxy == Proxy.Assembly ? folder.Root : Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LazyMcp", "logs", "lazymcp.log");
        var before = File.Exists(log) ? new FileInfo(log).Length : 0;
        var start = new ProcessStartInfo(ProxySession.PathOf(proxy), arguments) { UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, WorkingDirectory = folder.Root };
        start.Environment["LOCALAPPDATA"] = folder.Root;
        using var process = Process.Start(start)!;
        try
        {
            process.StandardInput.Write("""{"jsonrpc":"2.0","id":1,"method":"ping"}""" + "\n");
            process.StandardInput.Close();
        }
        catch (IOException)
        {
            // It has refused the command line and left before it could read anything.
        }

        var output = process.StandardOutput.ReadToEnd();
        Assert.True(process.WaitForExit(20_000), "it did not leave");
        if (proxy == Proxy.Reference && process.ExitCode == unchecked((int)0xE0434352)) // .NET's exception that nobody caught
        {
            return ReferenceCrashed;
        }

        var reason = "";
        if (File.Exists(log))
        {
            using var stream = new FileStream(log, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            stream.Position = stream.Length >= before ? before : 0; // shorter than before: a full log was put aside
            reason = string.Concat(new StreamReader(stream).ReadToEnd().Split('\n').Where(line => line.Contains($" [{process.Id}] ")).Select(line => line[(line.IndexOf(']') + 2)..]));
        }

        // In front of the reason both repeat the command line: the assembly as it was typed, the C# proxy its arguments
        // joined by spaces, which loses the quotes.
        return $"exit code {process.ExitCode}\n{output}\n{reason[(reason.LastIndexOf("): ", StringComparison.Ordinal) + 1)..]}";
    }

    /// <summary>
    /// Collects what the servers got and what the log says, in a form both programs agree on.
    /// </summary>
    /// <param name="folder">The session's folder.</param>
    /// <returns>The servers' lines and the events.</returns>
    private static string Traces(SessionFolder folder) =>
        string.Join("\n-\n", folder.Received().Select(server => Shortened(server.Select(line => RepeatedLevel().Replace(OwnNumber().Replace(line, "$1N"), "$1")).ToArray())))
        + "\n--- log\n" + string.Join('\n', folder.CommonEvents().Where(line => !line.StartsWith("cache updated", StringComparison.Ordinal)));

    /// <summary>
    /// Brings an answer into a form both programs agree on: their own errors escape some characters differently.
    /// </summary>
    /// <param name="line">The line.</param>
    /// <returns>The line, or for an error of a proxy's own its value.</returns>
    private static string Comparable(string line) => line.StartsWith("{\"jsonrpc\"", StringComparison.Ordinal) && line.Contains("\"error\"") ? JsonNode.Parse(line)!.ToJsonString() : line;

    /// <summary>
    /// Joins lines, with a hash in place of the middle of long ones, so that a failure can be read.
    /// </summary>
    /// <param name="lines">The lines.</param>
    /// <returns>One text; two lists of lines give the same text only when they are the same.</returns>
    private static string Shortened(string[] lines) => string.Join('\n', lines.Select(line => line.Length <= 600 ? line
        : $"{line[..200]}...{line.Length} characters, {Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(line)))}...{line[^60..]}"));

    /// <summary>The numbers a proxy makes up itself: in its own ids, and its version in a handshake no client asked for.</summary>
    /// <returns>The pattern; what comes before the number is group 1.</returns>
    [GeneratedRegex(@"(""lazymcp-(?:init|setlevel)-|""lazymcp"",""version"":"")[\d.]+")]
    private static partial Regex OwnNumber();

    /// <summary>
    /// The log level a proxy repeats to a new server. When the client changes it while the server starts, the assembly
    /// repeats the level from before the start and the C# proxy whichever is the last by then; the client's own lines
    /// follow in both cases, so the server ends up with the same level.
    /// </summary>
    /// <returns>The pattern; what is compared is group 1.</returns>
    [GeneratedRegex(@"^(\{""jsonrpc"":""2\.0"",""id"":""lazymcp-setlevel-N"",""method"":""logging/setLevel"").*$")]
    private static partial Regex RepeatedLevel();

    /// <summary>A session in which the client writes everything at once.</summary>
    /// <param name="Switches">The scripted server's switches.</param>
    /// <param name="Warm">Whether the cache is filled.</param>
    /// <param name="Lines">What the client sends, line by line.</param>
    /// <param name="Answers">How many lines come back.</param>
    private sealed record Storm(string[] Switches, bool Warm, string[] Lines, int Answers)
    {
        /// <summary>The lines as they go through the pipe.</summary>
        public byte[] Bytes { get; } = Encoding.UTF8.GetBytes(string.Concat(Lines.Select(line => line + "\n")));

        /// <summary>
        /// Makes up a storm.
        /// </summary>
        /// <param name="random">Decides everything.</param>
        /// <returns>The plan. Nothing in it depends on when a server answers: no crash, and one handshake at most.</returns>
        public static Storm Create(Random random)
        {
            var lines = new List<string>();
            var answers = 0;
            var id = 0;
            string Request(string method, string? parameters = null) => $$"""{"jsonrpc":"2.0","id":{{++id}},"method":"{{method}}"{{(parameters is null ? "" : ",\"params\":" + parameters)}}}""";
            void Ask(string line, int count = 1)
            {
                lines.Add(line);
                answers += count;
            }

            if (random.Next(6) > 0)
            {
                Ask(Request("initialize", ProxySession.InitializeParameters));
                lines.Add("""{"jsonrpc":"2.0","method":"notifications/initialized"}""");
            }

            for (var i = random.Next(1, 40); i > 0; i--)
            {
                switch (random.Next(16))
                {
                    case 0 or 1:
                        Ask(Request("ping"));
                        break;
                    case 2 or 3:
                        Ask(Request("tools/list", random.Next(3) == 0 ? "{\"cursor\":\"next\"}" : null));
                        break;
                    case 4:
                        Ask(Request("logging/setLevel", $$"""{"level":"{{(random.Next(2) == 0 ? "info" : "debug")}}"}"""));
                        break;
                    case 5:
                        lines.Add($$$"""{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":{{{random.Next(100)}}}}}""");
                        break;
                    case 6:
                        lines.Add(random.Next(5) switch { 0 => "", 1 => "no message", 2 => """[{"jsonrpc":"2.0","id":1,"method":"ping"}]""", 3 => "{\"id\":", _ => "\0\0" });
                        break;
                    case 7:
                        Ask(Request("tools/call", ProxySession.ToolCall("big", $$"""{"bytes":{{random.Next(1, 300_000)}}}""")));
                        break;
                    case 8:
                        Ask(Request("tools/call", ProxySession.ToolCall("noise")), 4); // and an empty line, which both drop
                        break;
                    case 9:
                        Ask(Request("tools/call", ProxySession.ToolCall("stderr", $$"""{"bytes":{{random.Next(1, 200_000)}}}""")));
                        break;
                    case 10:
                        Ask(Request("tools/call", ProxySession.ToolCall("long", $$"""{"text":"{{new string((char)random.Next('a', 'z'), random.Next(1, 400_000))}}"}""")));
                        break;
                    case 11:
                        Ask(Request("server/discover"));
                        break;
                    case 12:
                        Ask(Request("unknown/method"));
                        break;
                    default:
                        Ask(Request("tools/call", ProxySession.ToolCall($"n{id}")));
                        break;
                }
            }

            string[] switches = [.. random.Next(4) == 0 ? ["--escape-ids"] : Array.Empty<string>(), .. random.Next(4) == 0 ? ["--init-delay", $"{random.Next(1, 150)}"] : Array.Empty<string>()];
            return new Storm(switches, random.Next(5) > 0, [.. lines], answers);
        }

        /// <summary>
        /// Shows the plan in a failure's message.
        /// </summary>
        /// <returns>The switches and the lines, long ones shortened.</returns>
        public override string ToString() => $"{string.Join(' ', Switches)} warm: {Warm}, {Answers} answers\n{Shortened(Lines)}";
    }
}

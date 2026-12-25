using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace LazyMcpAsm.Tests;

/// <summary>
/// The same random sessions through both proxies: each must give its client the same answers, its servers the same
/// lines and its log the same events. What the two do differently on purpose is left out of the scripts, and has a
/// test of its own.
/// </summary>
public sealed partial class TwinTests
{
    /// <summary>Skips the tests where there is no second program to compare with.</summary>
    public TwinTests() => Assert.SkipUnless(OperatingSystem.IsWindows(), Platform.ReferenceIsForWindows);

    /// <summary>
    /// Plays random sessions against both programs and compares everything they leave behind.
    /// </summary>
    /// <param name="seed">The random seed. More sessions than usual: set LAZYMCP_TWIN_SESSIONS.</param>
    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void RandomSessions_GoTheSameWay(int seed)
    {
        var count = int.Parse(Environment.GetEnvironmentVariable("LAZYMCP_TWIN_SESSIONS") ?? "5");
        for (var i = 0; i < count; i++)
        {
            var number = seed * 100_000 + i;
            var script = Script.Create(new Random(number));
            string[] results = new string[2];
            Parallel.For(0, 2, which => results[which] = Play(script, which == 0 ? Proxy.Assembly : Proxy.Reference));
            Assert.True(results[0] == results[1], $"session {number}:\n--- script\n{script}\n--- assembly\n{results[0]}\n--- reference\n{results[1]}");
        }
    }

    /// <summary>
    /// Plays one session.
    /// </summary>
    /// <param name="script">What the client sends.</param>
    /// <param name="proxy">The program.</param>
    /// <returns>What the client got, what the servers got and what the log says, in a form that can be compared.</returns>
    private static string Play(Script script, Proxy proxy)
    {
        using var folder = new SessionFolder();
        var command = folder.Command(script.Switches);
        if (script.Warm)
        {
            folder.Warm(command);
        }

        var got = new StringBuilder();
        using var session = new ProxySession(proxy, folder, command);
        foreach (var batch in script.Batches)
        {
            session.SendBytes(batch.Bytes);

            // Local answers may overtake the server's, so what a batch brings is compared without its order. Which
            // lines belong to it is certain all the same: a batch ends when everything it asks for has come.
            var lines = Enumerable.Range(0, batch.Answers).Select(_ => Comparable(session.Next())).Order(StringComparer.Ordinal);
            got.AppendJoin('\n', lines).Append('\n');
        }

        got.Append("exit code ").Append(session.End()).Append('\n').AppendJoin('\n', session.Rest()).Append("\n--- servers\n");
        foreach (var server in folder.Received())
        {
            got.AppendJoin('\n', server.Select(line => OwnNumber().Replace(line, "$1N"))).Append("\n-\n");
        }

        // Without the cache's events, whose place among the others depends on when a server answers, and without the last
        // words of a crashed server: the C# proxy may log the crash before it has read them.
        return got.AppendJoin('\n', folder.CommonEvents().Where(e => !e.StartsWith("cache updated", StringComparison.Ordinal)).Select(e => LastWords().Replace(e, ""))).ToString();
    }

    /// <summary>
    /// Brings an answer into a form both proxies agree on: the errors they write themselves escape some characters
    /// differently, which is the same JSON.
    /// </summary>
    /// <param name="line">The line.</param>
    /// <returns>The line, or for an error of a proxy's own its value.</returns>
    private static string Comparable(string line) => line.StartsWith("{\"jsonrpc\"", StringComparison.Ordinal) && line.Contains("\"error\"") ? JsonNode.Parse(line)!.ToJsonString() : line;

    /// <summary>The numbers a proxy makes up itself: in its own ids, and its version in a handshake no client asked for.</summary>
    /// <returns>The pattern; what comes before the number is group 1.</returns>
    [GeneratedRegex(@"(""lazymcp-(?:init|setlevel)-|""lazymcp"",""version"":"")[\d.]+")]
    private static partial Regex OwnNumber();

    /// <summary>What a crashed server wrote to stderr last, at the end of the event of its crash.</summary>
    /// <returns>The pattern.</returns>
    [GeneratedRegex(@"(?<=exited with code \d+); stderr tail: .*$")]
    private static partial Regex LastWords();

    /// <summary>Lines that are sent together, and how many lines come back for them.</summary>
    /// <param name="Bytes">What is written.</param>
    /// <param name="Answers">How many lines the client then gets.</param>
    private sealed record Batch(byte[] Bytes, int Answers);

    /// <summary>One session's plan.</summary>
    /// <param name="Switches">The scripted server's switches.</param>
    /// <param name="Warm">Whether the cache is filled.</param>
    /// <param name="Batches">What the client sends.</param>
    private sealed record Script(string[] Switches, bool Warm, Batch[] Batches)
    {
        private static readonly string[] Versions = [SessionFolder.Version, SessionFolder.Version, SessionFolder.Version, "2024-11-05", "2025-06-18"];
        private static readonly string[] Texts = ["x", "é", "日本", "😀", "a b", "q\\\"q", "s\\\\s", "\\u00e9", "\\ud83d\\ude00", "n\\nn", "\\/", new string('l', 300)];

        /// <summary>
        /// Makes up a session.
        /// </summary>
        /// <param name="random">Decides everything.</param>
        /// <returns>The plan.</returns>
        public static Script Create(Random random)
        {
            var switches = new List<string>();
            if (random.Next(4) == 0)
            {
                switches.Add("--escape-ids");
            }

            if (random.Next(4) == 0)
            {
                switches.AddRange(["--init-delay", $"{random.Next(1, 120)}"]);
            }

            // One version for the whole session, as every client does. One that changes it while a server starts makes the
            // C# proxy file that server's answers under the wrong version (CacheSessionTests).
            var version = Versions[random.Next(Versions.Length)];
            var batches = new List<Batch>();
            var id = 0;
            string Text() => Texts[random.Next(Texts.Length)];
            string Id() => random.Next(6) switch
            {
                0 => $"\"{Text()}{++id}\"",
                1 => $"{++id}.0",
                2 => $"-{++id}",
                _ => $"{++id}",
            };
            string Space() => random.Next(5) switch { 0 => " ", 1 => "\t ", _ => "" };
            string Member(string name, string value) => $"{Space()}\"{name}\"{Space()}:{Space()}{value}{Space()}";
            string Line(params string[] members)
            {
                if (random.Next(3) == 0)
                {
                    random.Shuffle(members); // the order of members means nothing
                }

                return "{" + string.Join(',', members) + "}" + Space();
            }

            if (random.Next(6) > 0)
            {
                batches.Add(new Batch(Bytes(random, [Initialize()]), 1));
            }

            for (var i = random.Next(1, 7); i > 0; i--)
            {
                var lines = new List<string>();
                var answers = 0;
                var crash = false;
                for (var j = random.Next(1, 6); j > 0 && !crash; j--)
                {
                    switch (random.Next(20))
                    {
                        case 0 or 1:
                            lines.Add(Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"ping\"")));
                            answers++;
                            break;
                        case 2 or 3:
                            var parameters = random.Next(4) switch { 0 => "{}", 1 => "{\"cursor\":null}", 2 => "{\"cursor\":\"next\"}", _ => null };
                            lines.Add(parameters is null
                                ? Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"tools/list\""))
                                : Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"tools\\/list\""), Member("params", parameters)));
                            answers++;
                            break;
                        case 4:
                            lines.Add(Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"logging/setLevel\""), Member("params", $"{{\"level\":{Space()}\"{Text()}\"}}")));
                            answers++;
                            break;
                        case 5:
                            lines.Add(Line(Member("jsonrpc", "\"2.0\""), Member("method", $"\"notifications/{Text()}\""), Member("params", $"[\"{Text()}\"]")));
                            break;
                        case 6:
                            lines.Add("""{"jsonrpc":"2.0","method":"notifications/initialized"}""");
                            break;
                        case 7:
                            lines.Add(Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", $"\"{(random.Next(2) == 0 ? "server/discover" : "unknown/" + Text())}\"")));
                            answers++;
                            break;
                        case 8:
                            lines.Add(random.Next(4) switch { 0 => "no message", 1 => "[]", 2 => "{\"id\":1,\"method\":", _ => "{\"jsonrpc\":\"2.0\"}" });
                            break;
                        case 9:
                            lines.Add(Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("result", "{}"))); // nobody asked
                            break;
                        case 10:
                            lines.Add(Call("noise"));
                            answers += 4;
                            break;
                        case 11 when random.Next(2) == 0:
                            lines.Add(Initialize());
                            answers++;
                            break;
                        case 12:
                            lines.Add("");
                            break;
                        case 13 when random.Next(2) == 0:
                            lines.Add(Call("crash")); // the last of its batch: what came behind it might reach either server
                            answers++;
                            crash = true;
                            break;
                        default:
                            lines.Add(Call(Text()));
                            answers++;
                            break;
                    }
                }

                batches.Add(new Batch(Bytes(random, lines), answers));
            }

            return new Script([.. switches], random.Next(5) > 0, [.. batches]);

            string Call(string tool) => Line(Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"tools/call\""), Member("params", $"{{\"name\":\"{tool}\",\"arguments\":{{\"a\":[1,{{}}]}}}}"));
            string Initialize() => Line(
                Member("jsonrpc", "\"2.0\""), Member("id", Id()), Member("method", "\"initialize\""),
                Member("params", $"{{\"protocolVersion\":\"{version}\",\"clientInfo\":{{\"name\":\"{Text()}\"}}}}"));
        }

        /// <summary>
        /// Shows the plan in a failure's message.
        /// </summary>
        /// <returns>The switches and all lines.</returns>
        public override string ToString() => $"{string.Join(' ', Switches)} warm: {Warm}\n{string.Join("\n", Batches.Select(b => Encoding.UTF8.GetString(b.Bytes) + $"({b.Answers} lines expected)"))}";

        /// <summary>
        /// Ends each line, sometimes as Windows programs do.
        /// </summary>
        /// <param name="random">Decides.</param>
        /// <param name="lines">The lines.</param>
        /// <returns>The bytes to send.</returns>
        private static byte[] Bytes(Random random, List<string> lines) => Encoding.UTF8.GetBytes(string.Concat(lines.Select(line => line + (random.Next(5) == 0 ? "\r\n" : "\n"))));
    }
}

using System.Diagnostics;
using System.IO.Pipes;
using System.Text;

namespace LazyMcpAsm.Tests;

/// <summary>
/// What a launch costs. Every session of a client starts one proxy for each of its servers, so what the proxy itself
/// adds to a start is held here to a small share of what Windows takes for any program.
/// </summary>
/// <remarks>
/// The share, and not a time, because it holds on a slow machine as well: whatever slows the proxy's own system calls
/// down slows down the hundreds that Windows makes to start a process. Measured on 2026-12-24, with a quiet machine:
/// 8 % (0.38 of 4.75 ms on a Xeon Platinum 8269CY; version 0.2.0 had 49 %).
/// </remarks>
[Collection(Alone.Name)]
[System.Runtime.Versioning.SupportedOSPlatform("windows")]
public sealed class LaunchCostTests : ProxyTest
{
    /// <summary>Skips the tests elsewhere: they count in Windows' terms, beside a program for Windows.</summary>
    public LaunchCostTests() => Assert.SkipUnless(OperatingSystem.IsWindows(), "about what a launch costs on Windows");

    /// <summary>Path of the program that does nothing (tests/LazyMcpAsm.Floor).</summary>
    internal static string Floor { get; } = Path.Combine(Path.GetDirectoryName(ProxySession.PathOf(Proxy.Assembly))!, "lazymcp-floor.exe");

    /// <summary>What a client sends at once when it starts a server: version probe, handshake, the question for the tools.</summary>
    private const string Greeting = """{"jsonrpc":"2.0","id":"probe","method":"server/discover","params":{"_meta":{}}}""" + "\n" + ProxySession.InitializeLine + "\n" + Initialized + "\n" +
        """{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}""" + "\n";

    /// <summary>
    /// From before the process is created until the client has the tool list, a proxy with a warm cache of 92 KB takes at
    /// most a quarter longer than a program that answers without doing anything.
    /// </summary>
    [Fact]
    public void Launch_TakesHardlyLongerThanAnEmptyProgram()
    {
        const int rounds = 40;
        var command = Folder.Command();
        Folder.Warm(command);
        var cache = new ServerCache(Path.Combine(Folder.Cache, "fake.cache.json"), Fingerprint.Compute(command[0], command[1..]), FileLog.Disabled);
        var tools = $$"""{"tools":[{{string.Join(',', Enumerable.Range(0, 60).Select(Tool))}}]}""";
        foreach (var version in new[] { SessionFolder.Version, "2025-06-18" }) // as Claude Code's and Codex's sessions leave it
        {
            cache.Record(version, "initialize", SessionFolder.CachedInitialize);
            cache.Record(version, "tools/list", tools);
        }

        string[] proxy = ["--name", "fake", "--cache-dir", Folder.Cache, "--log-dir", Folder.Logs, "--", .. command];
        var (floors, differences) = (new List<double>(), new List<double>());
        for (var round = -3; round < rounds; round++) // three to warm up: files, and this method's own code
        {
            // One after the other, and each first in half of the rounds, so that a slow moment does not hit one of them only.
            double empty = 0, lazy = 0;
            for (var turn = 0; turn < 2; turn++)
            {
                if ((turn + round) % 2 == 0)
                {
                    empty = Launch(Floor, proxy, lines: 1);
                }
                else
                {
                    lazy = Launch(ProxySession.PathOf(Proxy.Assembly), proxy, lines: 3);
                }
            }

            if (round >= 0)
            {
                floors.Add(empty);
                differences.Add(lazy - empty);
            }
        }

        var (floorTime, ours) = (Median(floors), Median(differences));
        Assert.True(ours < floorTime / 4, $"an empty program takes {floorTime:N2} ms, the proxy {ours:N2} ms more");
    }

    /// <summary>
    /// Describes one tool in about 750 bytes, with the line breaks and quotes real descriptions have.
    /// </summary>
    /// <param name="number">Its number.</param>
    /// <returns>JSON.</returns>
    private static string Tool(int number) =>
        $$$"""{"name":"tool_{{{number}}}","description":"This is tool {{{number}}}.\n\nUse it with \"care\". {{{string.Concat(Enumerable.Repeat("It does what its name says, and nothing else. ", 11))}}}","inputSchema":{"type":"object","properties":{"path":{"type":"string","description":"A path."},"limit":{"type":"integer"}},"required":["path"]}}""";

    /// <summary>
    /// Launches a program whose stdin holds the greeting already.
    /// </summary>
    /// <param name="program">Its path.</param>
    /// <param name="arguments">Its arguments.</param>
    /// <param name="lines">How many lines it answers. The proxy's third one is the tool list.</param>
    /// <returns>Milliseconds from before the process was created until the last of them was read.</returns>
    private static double Launch(string program, string[] arguments, int lines)
    {
        using var input = new AnonymousPipeServerStream(PipeDirection.Out, HandleInheritability.Inheritable, 65536);
        using var output = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable, 65536);
        input.Write(Encoding.UTF8.GetBytes(Greeting));
        var buffer = new byte[1 << 17];
        var start = Stopwatch.GetTimestamp();
        using var process = RawProcess.Start(program, arguments, input.ClientSafePipeHandle, output.ClientSafePipeHandle);
        input.DisposeLocalCopyOfClientHandle();
        output.DisposeLocalCopyOfClientHandle();
        var (length, arrived) = (0, 0);
        while (arrived < lines)
        {
            var count = output.Read(buffer, length, buffer.Length - length);
            Assert.True(count > 0, $"{program} left without an answer");
            arrived += buffer.AsSpan(length, count).Count((byte)'\n');
            length += count;
        }

        var time = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        Assert.True(lines == 1 || Encoding.UTF8.GetString(buffer, 0, length).Contains("tool 59"), "this is not the tool list");
        input.Dispose();
        Assert.True(process.WaitForExit(10_000));
        return time;
    }

    /// <summary>
    /// Finds the middle of some numbers.
    /// </summary>
    /// <param name="values">The numbers, at least one.</param>
    /// <returns>Their median.</returns>
    private static double Median(List<double> values) => values.Order().ElementAt(values.Count / 2);
}

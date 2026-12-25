using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace LazyMcpAsm.FakeServer;

/// <summary>
/// An MCP server over stdio that does what a test tells it to, good and bad, so the proxy in front of it can be
/// tested against real pipes, exits and crashes.
/// </summary>
/// <remarks>
/// <para>Switches: <c>--record FOLDER</c> writes every line it receives, byte for byte, to
/// <c>FOLDER\server-&lt;start ticks&gt;-&lt;pid&gt;.txt</c>; <c>--init-delay MS</c> waits before answering
/// <c>initialize</c>; <c>--reject-init</c> answers it with an error; <c>--stay</c> ignores the end of stdin;
/// <c>--capabilities A,B</c> declares these instead of <c>tools,logging</c>; <c>--escape-ids</c> writes string ids
/// back with other JSON escapes. Any other argument is left alone, so tests can check how arguments arrive.</para>
/// <para>Tools: <c>hang</c>, <c>crash</c> (code 3 after 30 lines on stderr), <c>ask</c> (asks the client for its roots
/// first), <c>big</c> (a text of <c>bytes</c> characters; then it creates the file <c>sent</c>, if one is named),
/// <c>burst</c> (<c>count</c> notifications and the answer in one write), <c>stderr</c> (writes <c>bytes</c> to stderr first),
/// <c>noise</c> (lines that are no JSON-RPC, and one with CRLF), <c>arguments</c> (its own argument list, current
/// folder and environment variable LAZYMCP_TEST),
/// <c>child</c> (starts a process that keeps stdout open for a minute, and says its id), <c>mute</c> (closes stdout and stays),
/// <c>deaf</c> (stops reading stdin for <c>ms</c>, or until the file <c>until</c> exists), <c>unfinished</c> (answers
/// without a newline and leaves); every other name is echoed.</para>
/// <para>As a companion (<c>--on-backend-start</c>) it is started with <c>--companion FILE</c> first: it writes its
/// process id and its other arguments to that file, one per line, and stays until something ends it.</para>
/// </remarks>
internal static class Program
{
    private static readonly UTF8Encoding Utf8 = new(false);
    private static readonly Stream Output = Console.OpenStandardOutput();
    private static string? _pendingAsk;

    /// <summary>
    /// Serves until stdin ends, or as the switches say.
    /// </summary>
    /// <param name="args">See the type's remarks.</param>
    /// <returns>0 after a normal end; 3 from the <c>crash</c> tool.</returns>
    private static int Main(string[] args)
    {
        if (args is ["--companion", var file, .. var rest])
        {
            // Under another name first, so a test never reads half of it.
            File.WriteAllLines(file + ".part", [Environment.ProcessId.ToString(), .. rest]);
            File.Move(file + ".part", file);
            Thread.Sleep(Timeout.Infinite);
        }

        string? Value(string name) => Array.IndexOf(args, name) is var i and >= 0 && i + 1 < args.Length ? args[i + 1] : null;
        var delay = int.Parse(Value("--init-delay") ?? "0");
        var reject = args.Contains("--reject-init");
        var escapeIds = args.Contains("--escape-ids");
        var capabilities = string.Join(',', (Value("--capabilities") ?? "tools,logging").Split(',').Select(c => $"\"{c}\":{{}}"));
        FileStream? record = null;
        if (Value("--record") is { } folder)
        {
            record = new FileStream(Path.Combine(folder, $"server-{DateTime.UtcNow.Ticks:D20}-{Environment.ProcessId}.txt"), FileMode.CreateNew, FileAccess.Write, FileShare.ReadWrite);
        }

        var input = Console.OpenStandardInput();
        foreach (var line in Lines(input))
        {
            record?.Write(line);
            record?.WriteByte((byte)'\n');
            record?.Flush();
            JsonDocument document;
            try
            {
                document = JsonDocument.Parse(line);
            }
            catch (JsonException)
            {
                continue; // recorded; a real server ignores it, too
            }

            using (document)
            {
                var root = document.RootElement;
                if (root.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }

                var hasId = root.TryGetProperty("id", out var id);
                if (!root.TryGetProperty("method", out var method))
                {
                    if (hasId && id.ToString() == "srv-1" && _pendingAsk is not null)
                    {
                        Reply(_pendingAsk, Text("roots-received"));
                        _pendingAsk = null;
                    }

                    continue;
                }

                if (!hasId)
                {
                    continue;
                }

                var idRaw = id.GetRawText();
                if (escapeIds && id.ValueKind == JsonValueKind.String)
                {
                    // Every character as \uXXXX: the same id, written as differently as JSON allows.
                    idRaw = $"\"{string.Concat(id.GetString()!.Select(c => $"\\u{(int)c:x4}"))}\"";
                }

                switch (method.GetString())
                {
                    case "initialize" when reject:
                        Send($$$"""{"jsonrpc":"2.0","id":{{{idRaw}}},"error":{"code":-32602,"message":"go away"}}""");
                        break;
                    case "initialize":
                        Thread.Sleep(delay);
                        var version = root.GetProperty("params").GetProperty("protocolVersion").GetString();
                        Reply(idRaw, $$$"""{"protocolVersion":"{{{version}}}","capabilities":{{{{capabilities}}}},"serverInfo":{"name":"fake","version":"1.0"}}""");
                        break;
                    case "tools/list":
                        Reply(idRaw, """{"tools":[{"name":"echo","description":"echoes its name","inputSchema":{"type":"object"}}]}""");
                        break;
                    case "resources/list":
                        Reply(idRaw, """{"resources":[]}""");
                        break;
                    case "logging/setLevel":
                        Reply(idRaw, "{}");
                        break;
                    case "tools/call":
                        if (Call(idRaw, root.GetProperty("params"), args) is { } exitCode)
                        {
                            return exitCode;
                        }

                        break;
                    default:
                        Send($$$"""{"jsonrpc":"2.0","id":{{{idRaw}}},"error":{"code":-32601,"message":"Method not found"}}""");
                        break;
                }
            }
        }

        if (args.Contains("--stay"))
        {
            Thread.Sleep(Timeout.Infinite);
        }

        return 0;
    }

    /// <summary>
    /// Runs one tool.
    /// </summary>
    /// <param name="idRaw">The call's id as it is to be written back.</param>
    /// <param name="parameters">The call's <c>params</c>.</param>
    /// <param name="args">This process's arguments, for the tool that shows them.</param>
    /// <returns>An exit code when the process must end now, else <see langword="null"/>.</returns>
    private static int? Call(string idRaw, JsonElement parameters, string[] args)
    {
        var name = parameters.GetProperty("name").GetString()!;
        int Number(string key) => parameters.GetProperty("arguments").GetProperty(key).GetInt32();
        switch (name)
        {
            case "hang":
                return null;
            case "crash":
                for (var i = 1; i <= 30; i++)
                {
                    Console.Error.WriteLine($"stderr line {i}");
                }

                Console.Error.Flush();
                return 3;
            case "ask":
                _pendingAsk = idRaw;
                Send("""{"jsonrpc":"2.0","id":"srv-1","method":"roots/list","params":{}}""");
                return null;
            case "big":
                Reply(idRaw, Text(new string('x', Number("bytes"))));
                if (parameters.GetProperty("arguments").TryGetProperty("sent", out var sent))
                {
                    File.WriteAllText(sent.GetString()!, ""); // so the proxy has it, but for what a pipe holds at most
                }

                return null;
            case "burst":
                var lines = Enumerable.Range(0, Number("count")).Select(i => $$$"""{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":{{{i}}}}}""");
                Send(string.Join('\n', lines.Append($$"""{"jsonrpc":"2.0","id":{{idRaw}},"result":{{Text("burst")}}}""")));
                return null;
            case "stderr":
                Console.Error.Write(new string('e', Number("bytes")));
                Console.Error.Flush();
                break;
            case "noise":
                Send("this is not JSON");
                Send("[1,2,3]");
                Send("");
                Send("""{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"é \ud83d\ude00"}}""" + "\r");
                break;
            case "arguments":
                Reply(idRaw, $$"""{"arguments":{{Json(args)}},"folder":{{Json([Environment.CurrentDirectory])}},"variable":{{Json([Environment.GetEnvironmentVariable("LAZYMCP_TEST") ?? ""])}}}""");
                return null;
            case "child":
                // Inherits this process's stdout, as a server's helper would, and outlives it if it can.
                var (program, arguments) = OperatingSystem.IsWindows() ? ("cmd.exe", "/c ping -n 60 127.0.0.1") : ("/bin/sleep", "60");
                using (var child = Process.Start(new ProcessStartInfo(program, arguments) { UseShellExecute = false })!)
                {
                    Reply(idRaw, Text($"child:{child.Id}"));
                }

                return null;
            case "mute":
                // Closing the .NET stream would leave Windows' handle open. On the other systems .NET holds copies of
                // stdout that nobody can reach; another program in this process's place has none of them.
                if (OperatingSystem.IsWindows())
                {
                    CloseHandle(GetStdHandle(-11));
                }
                else
                {
                    CloseFile(1);
                    Execute("/bin/sleep", ["sleep", "1000", null]);
                }

                Thread.Sleep(Timeout.Infinite);
                return null;
            case "deaf":
                // With a file the test itself says when it has seen enough, and need not guess how long that takes here.
                var until = parameters.GetProperty("arguments").TryGetProperty("until", out var file) ? file.GetString() : null;
                for (var watch = Stopwatch.StartNew(); watch.ElapsedMilliseconds < Number("ms") && !File.Exists(until);)
                {
                    Thread.Sleep(10);
                }

                break;
            case "unfinished":
                Output.Write(Utf8.GetBytes($$"""{"jsonrpc":"2.0","id":{{idRaw}},"result":{{Text("unfinished")}}}"""));
                Output.Flush();
                return 0;
        }

        Reply(idRaw, Text("echo:" + name));
        return null;
    }

    /// <summary>Win32 GetStdHandle.</summary>
    /// <param name="which">-11 for stdout.</param>
    /// <returns>The handle.</returns>
    [DllImport("kernel32.dll")]
    private static extern nint GetStdHandle(int which);

    /// <summary>Win32 CloseHandle.</summary>
    /// <param name="handle">The handle.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int CloseHandle(nint handle);

    /// <summary>The C library's close, on Linux and macOS.</summary>
    /// <param name="file">1 for stdout.</param>
    /// <returns>0 on success.</returns>
    [DllImport("libc", EntryPoint = "close")]
    private static extern int CloseFile(int file);

    /// <summary>The C library's execv: goes on as another program, with the same process id.</summary>
    /// <param name="path">The program.</param>
    /// <param name="arguments">Its arguments, its own name first and null last.</param>
    /// <returns>Only when it failed.</returns>
    [DllImport("libc", EntryPoint = "execv")]
    private static extern int Execute([MarshalAs(UnmanagedType.LPUTF8Str)] string path, [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPUTF8Str)] string?[] arguments);

    /// <summary>Builds a tool result holding one text.</summary>
    /// <param name="text">The text.</param>
    /// <returns>The raw <c>result</c>; characters beyond ASCII are left as they are, as most servers do.</returns>
    private static string Text(string text)
    {
        if (text.AsSpan().ContainsAny("\"\\\n\r\t"))
        {
            text = text.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\n", "\\n").Replace("\r", "\\r").Replace("\t", "\\t");
        }

        return $$"""{"content":[{"type":"text","text":"{{text}}"}]}""";
    }

    /// <summary>Writes a list of texts as a JSON array.</summary>
    /// <param name="values">The texts.</param>
    /// <returns>The array.</returns>
    private static string Json(string[] values) => "[" + string.Join(',', values.Select(v => $"\"{JsonEncodedText.Encode(v)}\"")) + "]";

    /// <summary>Sends a successful answer.</summary>
    /// <param name="idRaw">The id as written.</param>
    /// <param name="result">The raw <c>result</c>.</param>
    private static void Reply(string idRaw, string result) => Send($$"""{"result":{{result}},"jsonrpc":"2.0","id":{{idRaw}}}""");

    /// <summary>Sends one line.</summary>
    /// <param name="line">The line, without its newline.</param>
    private static void Send(string line)
    {
        Output.Write(Utf8.GetBytes(line + "\n"));
        Output.Flush();
    }

    /// <summary>
    /// Splits a stream into lines without decoding them, so the record shows the bytes that really came.
    /// </summary>
    /// <param name="input">The stream.</param>
    /// <returns>Each line without its newline; an unfinished last one, too.</returns>
    private static IEnumerable<byte[]> Lines(Stream input)
    {
        var buffer = new byte[65536];
        var line = new MemoryStream();
        int count;
        while ((count = input.Read(buffer, 0, buffer.Length)) > 0)
        {
            var from = 0;
            int newline;
            while ((newline = Array.IndexOf(buffer, (byte)'\n', from, count - from)) >= 0)
            {
                line.Write(buffer, from, newline - from);
                yield return line.ToArray();
                line.SetLength(0);
                from = newline + 1;
            }

            line.Write(buffer, from, count - from);
        }

        if (line.Length > 0)
        {
            yield return line.ToArray();
        }
    }
}

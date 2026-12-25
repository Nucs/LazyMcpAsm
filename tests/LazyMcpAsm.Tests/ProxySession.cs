using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace LazyMcpAsm.Tests;

/// <summary>Which of the two programs a test runs.</summary>
public enum Proxy
{
    /// <summary>lazymcp in assembly: what is shipped.</summary>
    Assembly,

    /// <summary>The C# proxy it replaced. A test that passes for both is right about what a proxy does.</summary>
    Reference,
}

/// <summary>
/// A test's own folder for the cache, the log and what the servers received, so that no test can touch the user's.
/// </summary>
internal sealed partial class SessionFolder : IDisposable
{
    /// <summary>The protocol version the test sessions speak.</summary>
    public const string Version = "2025-11-25";

    /// <summary>What <see cref="Warm"/> makes the cache answer to <c>initialize</c>, unless told otherwise.</summary>
    public const string CachedInitialize = """{"protocolVersion":"2025-11-25","capabilities":{"tools":{},"logging":{}},"serverInfo":{"name":"cached","version":"1"}}""";

    /// <summary>What <see cref="Warm"/> makes the cache answer to <c>tools/list</c>.</summary>
    public const string CachedTools = """{"tools":[{"name":"cached é","inputSchema":{"type":"object"}}]}""";

    /// <summary>Creates the folder.</summary>
    public SessionFolder()
    {
        Directory.CreateDirectory(Record);
    }

    /// <summary>The scripted server's program.</summary>
    public static string Server { get; } = Path.Combine(AppContext.BaseDirectory, Platform.Program("fake-server"));

    /// <summary>The folder itself.</summary>
    public string Root { get; } = Platform.NewFolder("lazymcp-session-");

    /// <summary>The <c>--cache-dir</c>; the proxy creates it.</summary>
    public string Cache => Path.Combine(Root, "cache");

    /// <summary>The <c>--log-dir</c>; the proxy creates it.</summary>
    public string Logs => Path.Combine(Root, "logs");

    /// <summary>Where each server writes down what it received.</summary>
    public string Record => Path.Combine(Root, "record");

    /// <summary>
    /// The scripted server's command line.
    /// </summary>
    /// <param name="switches">Its switches; see the fake server's remarks.</param>
    /// <returns>The program and all its arguments.</returns>
    public string[] Command(params string[] switches) => [Server, "--record", Record, .. switches];

    /// <summary>
    /// Fills the cache the way an earlier session with the same server would have left it.
    /// </summary>
    /// <param name="command">The server's command line, exactly as the session will pass it.</param>
    /// <param name="initialize">The cached answer to <c>initialize</c>.</param>
    public void Warm(string[] command, string initialize = CachedInitialize)
    {
        var cache = new ServerCache(Path.Combine(Cache, "fake.cache.json"), Fingerprint.Compute(command[0], command[1..]), FileLog.Disabled);
        cache.Record(Version, "initialize", initialize);
        cache.Record(Version, "tools/list", CachedTools);
    }

    /// <summary>
    /// Reads the log.
    /// </summary>
    /// <returns>Its events in order, without the time and the writing process's id; empty while there is no log.</returns>
    /// <exception cref="InvalidDataException">A line does not have the log's format.</exception>
    public string[] RawEvents() => TimedEvents().Select(line => line.Event).ToArray();

    /// <summary>
    /// Reads the log with the time of every event.
    /// </summary>
    /// <returns>The events in order, each with the local time it was written at; empty while there is no log.</returns>
    /// <exception cref="InvalidDataException">A line does not have the log's format.</exception>
    private (DateTime Time, string Event)[] TimedEvents()
    {
        var path = Path.Combine(Logs, "fake.log");
        if (!File.Exists(path))
        {
            return [];
        }

        // Shared for everything: a proxy may append to it at this moment.
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(line =>
            EventLine().Match(line) is { Success: true } match && match.Groups[2].Length == (OperatingSystem.IsWindows() ? 0 : 1)
                ? (DateTime.ParseExact(match.Groups[1].Value, "yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture,
                    match.Groups[2].Length == 0 ? DateTimeStyles.None : DateTimeStyles.AssumeUniversal), match.Groups[3].Value)
                : throw new InvalidDataException($"odd log line: {line}")).ToArray();
    }

    /// <summary>
    /// Reads the log with every process id written as N, so a test can compare whole events.
    /// </summary>
    /// <returns>The events in order.</returns>
    public string[] Events() => RawEvents().Select(line => ProcessNumber().Replace(line, "pid N")).ToArray();

    /// <summary>
    /// Reads the events that both programs write, for comparing the two. Left out is the note that a server took longer
    /// than two seconds to leave: a busy machine brings it about, and the C# proxy ends such a server without a word.
    /// </summary>
    /// <returns>The events in order, with every process id written as N.</returns>
    public string[] CommonEvents() => Events().Where(line => !line.EndsWith("did not leave within 2 s: ending it", StringComparison.Ordinal)).ToArray();

    /// <summary>
    /// Every server the log says was started. The event is written right after the start, so its time tells the server
    /// from a later process that got the same id.
    /// </summary>
    /// <returns>The servers in order, also those that have gone.</returns>
    public KnownProcess[] Servers() => TimedEvents()
        .Select(line => (line.Time, Match: StartedServer().Match(line.Event)))
        .Where(line => line.Match.Success)
        .Select(line => new KnownProcess(int.Parse(line.Match.Groups[1].Value), line.Time))
        .ToArray();

    /// <summary>
    /// What the servers received.
    /// </summary>
    /// <returns>For each server, in the order they started, its lines as they came.</returns>
    public string[][] Received() => Directory.GetFiles(Record).Order(StringComparer.Ordinal).Select(path =>
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var reader = new StreamReader(stream, new UTF8Encoding(false, throwOnInvalidBytes: true), detectEncodingFromByteOrderMarks: false);
        var text = reader.ReadToEnd();
        return text.Length == 0 ? [] : text[..^1].Split('\n');
    }).ToArray();

    /// <summary>
    /// Waits until the log holds an event.
    /// </summary>
    /// <param name="part">A part of the event's text.</param>
    /// <param name="count">How many events must hold it.</param>
    /// <exception cref="TimeoutException">It did not appear within 30 seconds.</exception>
    public void WaitForEvent(string part, int count = 1)
    {
        for (var watch = Stopwatch.StartNew(); RawEvents().Count(line => line.Contains(part, StringComparison.Ordinal)) < count; Thread.Sleep(5))
        {
            if (watch.Elapsed > TimeSpan.FromSeconds(30))
            {
                throw new TimeoutException($"no event '{part}' ({count}); the log:\n{string.Join('\n', RawEvents())}");
            }
        }
    }

    /// <summary>Deletes the folder. A file still in use leaves it to Windows' own cleaning of the temporary folder.</summary>
    public void Dispose()
    {
        for (var attempt = 0; attempt < 20; attempt++)
        {
            try
            {
                Directory.Delete(Root, recursive: true);
                return;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                Thread.Sleep(50); // a server that was just ended still holds its record
            }
        }
    }

    /// <summary>One line of the log: the time, process id, event. The time is local on Windows, and UTC with a Z elsewhere.</summary>
    /// <returns>The pattern; the time is group 1, the Z group 2 and the event group 3.</returns>
    [GeneratedRegex(@"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})(Z?) \[\d+\] (.*)$", RegexOptions.Singleline)]
    private static partial Regex EventLine();

    /// <summary>A process id inside an event.</summary>
    /// <returns>The pattern.</returns>
    [GeneratedRegex(@"pid \d+")]
    private static partial Regex ProcessNumber();

    /// <summary>The event of a server's start.</summary>
    /// <returns>The pattern; the process id is group 1.</returns>
    [GeneratedRegex(@"^backend pid (\d+) started")]
    private static partial Regex StartedServer();
}

/// <summary>
/// One MCP session with a real proxy process in front of the scripted server: the client's side of it.
/// </summary>
/// <remarks>
/// Lines are read as they arrive, on a thread of their own, and kept in order; nothing is decoded, trimmed or
/// joined on the way, so a stray carriage return or a broken line shows. Every wait ends after 30 seconds with the
/// proxy's log in the exception's message.
/// </remarks>
internal sealed class ProxySession : IDisposable
{
    /// <summary>The client's <c>initialize</c>, spaced as no serializer would, to see it repeated byte for byte.</summary>
    public const string InitializeParameters = """{ "protocolVersion":"2025-11-25" , "capabilities":{"roots":{}},"clientInfo":{"name":"tést","version":"1"} }""";

    /// <summary>The whole <c>initialize</c> request <see cref="Initialize"/> sends.</summary>
    public const string InitializeLine = """{"jsonrpc":"2.0","id":0,"method":"initialize","params":""" + InitializeParameters + "}";

    private static readonly UTF8Encoding Utf8 = new(false, throwOnInvalidBytes: true);
    private readonly SessionFolder _folder;
    private readonly BlockingCollection<string> _lines = [];
    private readonly List<string> _passed = [];
    private readonly Thread _reader;

    /// <summary>
    /// Starts a proxy. For the C# one, a test ends here as skipped where that one cannot run.
    /// </summary>
    /// <param name="proxy">Which one.</param>
    /// <param name="folder">Its cache, log and record.</param>
    /// <param name="command">The server's command line.</param>
    /// <param name="idleMinutes">The <c>--idle-minutes</c>.</param>
    /// <param name="options">Further options of the proxy.</param>
    /// <param name="variables">Environment variables the proxy gets besides the test's own.</param>
    /// <param name="readLater">True for a client that does not read before <see cref="StartReading"/>.</param>
    /// <param name="ownFolders">False to leave the choice of the cache's and the log's folder to the proxy: a test must
    /// then see to it with <paramref name="variables"/> that they are not the user's.</param>
    public ProxySession(
        Proxy proxy, SessionFolder folder, string[] command, string idleMinutes = "15", string[]? options = null,
        (string Name, string Value)[]? variables = null, bool readLater = false, bool ownFolders = true)
    {
        Assert.SkipUnless(proxy == Proxy.Assembly || OperatingSystem.IsWindows(), Platform.ReferenceIsForWindows);
        _folder = folder;
        var start = new ProcessStartInfo(PathOf(proxy))
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            WorkingDirectory = folder.Root,
        };
        string[] folders = ownFolders ? ["--cache-dir", folder.Cache, "--log-dir", folder.Logs] : [];
        string[] arguments = ["--name", "fake", "--idle-minutes", idleMinutes, .. folders, .. options ?? [], "--", .. command];
        foreach (var argument in arguments)
        {
            start.ArgumentList.Add(argument);
        }

        foreach (var (name, value) in variables ?? [])
        {
            start.Environment[name] = value;
        }

        Process = Process.Start(start)!;
        _reader = new Thread(ReadLines) { IsBackground = true, Name = "proxy output" };
        if (!readLater)
        {
            _reader.Start();
        }
    }

    /// <summary>The proxy's process.</summary>
    public Process Process { get; }

    /// <summary>Lines that came while <see cref="Answer"/> looked for another one, in order.</summary>
    public IReadOnlyList<string> Passed => _passed;

    /// <summary>
    /// Finds a proxy's program.
    /// </summary>
    /// <param name="proxy">Which one.</param>
    /// <returns>Its path.</returns>
    public static string PathOf(Proxy proxy) => proxy == Proxy.Assembly
        ? Path.Combine(AppContext.BaseDirectory, "asm", Platform.Program("lazymcp"))
        : Path.Combine(AppContext.BaseDirectory, Platform.Program("lazymcp-reference"));

    /// <summary>Starts to read what the proxy writes, in a session that was opened to read later.</summary>
    /// <exception cref="ThreadStateException">It reads already.</exception>
    public void StartReading() => _reader.Start();

    /// <summary>
    /// Sends one line.
    /// </summary>
    /// <param name="line">The line without its newline.</param>
    public void Send(string line) => SendBytes(Utf8.GetBytes(line + "\n"));

    /// <summary>
    /// Sends bytes as they are.
    /// </summary>
    /// <param name="bytes">The bytes; no newline is added.</param>
    public void SendBytes(ReadOnlySpan<byte> bytes)
    {
        var stream = Process.StandardInput.BaseStream;
        stream.Write(bytes);
        stream.Flush();
    }

    /// <summary>
    /// Waits for the proxy's next line.
    /// </summary>
    /// <returns>The line without its newline.</returns>
    /// <exception cref="TimeoutException">None came within 30 seconds.</exception>
    /// <exception cref="EndOfStreamException">The proxy closed its output.</exception>
    public string Next()
    {
        if (!_lines.TryTake(out var line, TimeSpan.FromSeconds(30)))
        {
            throw _lines.IsCompleted ? new EndOfStreamException("the proxy closed its output" + Situation()) : new TimeoutException("no line from the proxy" + Situation());
        }

        return line;
    }

    /// <summary>
    /// Waits for the answer to a request. Other lines go to <see cref="Passed"/>.
    /// </summary>
    /// <param name="id">The request's id as it was written.</param>
    /// <returns>The answer's line.</returns>
    /// <exception cref="TimeoutException">Nothing came for 30 seconds.</exception>
    /// <exception cref="EndOfStreamException">The proxy closed its output.</exception>
    public string Answer(string id)
    {
        while (true)
        {
            var line = Next();
            if (Parse(line) is JsonObject message && !message.ContainsKey("method") && message["id"]?.ToJsonString() == JsonNode.Parse(id)!.ToJsonString())
            {
                return line;
            }

            _passed.Add(line);
        }
    }

    /// <summary>
    /// Sends a request and waits for its answer.
    /// </summary>
    /// <param name="id">The id as it is to be written.</param>
    /// <param name="method">The method.</param>
    /// <param name="parameters">The raw <c>params</c>, or null for none.</param>
    /// <returns>The answer's line.</returns>
    public string Request(string id, string method, string? parameters = null)
    {
        Send($$"""{"jsonrpc":"2.0","id":{{id}},"method":"{{method}}"{{(parameters is null ? "" : ",\"params\":" + parameters)}}}""");
        return Answer(id);
    }

    /// <summary>
    /// Calls a tool of the scripted server and waits for the answer.
    /// </summary>
    /// <param name="id">The id as it is to be written.</param>
    /// <param name="tool">The tool's name.</param>
    /// <param name="arguments">The raw <c>arguments</c>.</param>
    /// <returns>The text of the result, or the error's message with "error: " before it.</returns>
    public string Call(string id, string tool, string arguments = "{}") => TextOf(Request(id, "tools/call", ToolCall(tool, arguments)));

    /// <summary>
    /// Opens the session as Claude Code does, and checks nothing.
    /// </summary>
    /// <returns>The answer to <c>initialize</c>.</returns>
    public string Initialize()
    {
        Send(InitializeLine);
        var answer = Answer("0");
        Send("""{"jsonrpc":"2.0","method":"notifications/initialized"}""");
        return answer;
    }

    /// <summary>
    /// Ends the session as a client does, by closing the proxy's stdin.
    /// </summary>
    /// <returns>The proxy's exit code.</returns>
    /// <exception cref="TimeoutException">It did not leave within 30 seconds.</exception>
    public int End()
    {
        Process.StandardInput.Close();
        if (!Process.WaitForExit(TimeSpan.FromSeconds(30)))
        {
            throw new TimeoutException("the proxy did not leave" + Situation());
        }

        _reader.Join();
        return Process.ExitCode;
    }

    /// <summary>
    /// The lines nobody has asked for, once the session has ended.
    /// </summary>
    /// <returns>Those passed over, then those never read.</returns>
    public string[] Rest() => [.. _passed, .. _lines];

    /// <summary>
    /// The raw <c>params</c> of a tool call.
    /// </summary>
    /// <param name="tool">The tool's name.</param>
    /// <param name="arguments">The raw <c>arguments</c>.</param>
    /// <returns>The object.</returns>
    public static string ToolCall(string tool, string arguments = "{}") => $$"""{"name":"{{tool}}","arguments":{{arguments}}}""";

    /// <summary>
    /// Takes the text out of a tool's answer.
    /// </summary>
    /// <param name="line">The answer.</param>
    /// <returns>Its text, or "error: " and the message.</returns>
    public static string TextOf(string line)
    {
        var message = Parse(line)!;
        return message["error"] is { } error ? "error: " + error["message"] : (string)message["result"]!["content"]![0]!["text"]!;
    }

    /// <summary>
    /// Parses a line that may be anything.
    /// </summary>
    /// <param name="line">The line.</param>
    /// <returns>Its JSON, or null when it is none.</returns>
    public static JsonNode? Parse(string line)
    {
        try
        {
            return JsonNode.Parse(line);
        }
        catch (System.Text.Json.JsonException)
        {
            return null;
        }
    }

    /// <summary>Ends the proxy when the test did not, which ends its server, too.</summary>
    public void Dispose()
    {
        try
        {
            Process.Kill();
        }
        catch (InvalidOperationException)
        {
            // It has left already.
        }

        Process.WaitForExit();
        if (_reader.ThreadState.HasFlag(System.Threading.ThreadState.Unstarted))
        {
            _reader.Start(); // so that it can be waited for in every case
        }

        _reader.Join();
        Process.Dispose();
    }

    /// <summary>Reads the proxy's output to its end. A line keeps everything between two newlines.</summary>
    private void ReadLines()
    {
        var stream = Process.StandardOutput.BaseStream;
        var buffer = new byte[65536];
        var line = new MemoryStream();
        try
        {
            int count;
            while ((count = stream.Read(buffer)) > 0)
            {
                var rest = buffer.AsSpan(0, count);
                int newline;
                while ((newline = rest.IndexOf((byte)'\n')) >= 0)
                {
                    line.Write(rest[..newline]);
                    _lines.Add(Text(line));
                    line.SetLength(0);
                    rest = rest[(newline + 1)..];
                }

                line.Write(rest);
            }

            if (line.Length > 0)
            {
                _lines.Add("UNFINISHED: " + Text(line)); // a proxy writes whole lines only
            }
        }
        catch (ObjectDisposedException)
        {
            // The test closed the client's end of the pipe.
        }
        finally
        {
            _lines.CompleteAdding();
        }
    }

    /// <summary>
    /// Decodes a line strictly.
    /// </summary>
    /// <param name="line">Its bytes.</param>
    /// <returns>The text; for bytes that are no UTF-8, a text that no test expects.</returns>
    private static string Text(MemoryStream line)
    {
        try
        {
            return Utf8.GetString(line.GetBuffer(), 0, (int)line.Length);
        }
        catch (DecoderFallbackException)
        {
            return "NOT UTF-8: " + Convert.ToHexString(line.ToArray());
        }
    }

    /// <summary>
    /// Describes the session for an exception's message.
    /// </summary>
    /// <returns>Whether the proxy runs, the lines passed over, and the log.</returns>
    private string Situation() =>
        $"; {(Process.HasExited ? $"it left with code {Process.ExitCode}" : "it runs")}; passed: {string.Join(" / ", _passed.Take(20).Select(l => l[..Math.Min(l.Length, 200)]))}\nlog:\n{string.Join('\n', _folder.RawEvents())}";
}

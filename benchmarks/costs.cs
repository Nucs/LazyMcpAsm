#!/usr/bin/env dotnet
#:property TargetFramework=net10.0
#:property AllowUnsafeBlocks=true
#:property PublishAot=false
#:property InvariantGlobalization=true
#:property Nullable=enable
#:property NoWarn=$(NoWarn);CS1587;CA1416

// costs.cs - what one copy of the proxy costs: to start, to wait, to wake up, and to put a server to work.
//
//   dotnet run --file benchmarks/costs.cs -- --server "<command line of an MCP server>" [--starts 200] [--copies 10]
//       [--settle 90] [--watch 60] [--later 720] [--calls 10] [--call "<params of a tools/call>"] [--json <file>]
//       <label>=<lazymcp.exe> ... [-<label>=<floor.exe>]
//
// Every program gets a cache of its own, filled by one session with the real server. Then:
//   start  The client writes a whole session start into the pipe (version probe, handshake, tool list, as Claude Code does),
//          calls CreateProcessW and reads until the tool list is complete. The programs take turns inside every round, in an
//          order that turns round by round, so that a slow moment of the machine hits all of them.
//   wait   A number of copies of each program go through the same start and are left alone. After the time to settle (Windows
//          keeps worker threads of its own in a process for about a minute) their memory, threads and handles are read, and
//          what they did while they were watched: context switches and processor cycles.
//   later  They are left alone until they are this old, in seconds, and read again. Windows runs a thread of its own in every
//          process five and ten minutes after its start, and what that brought into RAM stays there. 0 leaves this out.
//   wake   The same copies, which have slept for minutes by then, are asked for the tool list once more; after that, awake,
//          ten times in a row.
//   call   Fresh copies are asked to call a tool, so they start their server first: how long that takes, and what the proxy
//          and its server hold while the server runs. The default call is the echo of @modelcontextprotocol/server-everything.
// A label with a minus in front is tests/LazyMcpAsm.Floor: a program that does nothing but answer whatever it reads with the
// same three lines. It shows what a start, a wait and an answer cost on this machine whatever the program does.
//
// The client reads as Node does, which is Claude Code's way: named pipes of 64 KB, a read of zero bytes that tells it when there
// is something, then reads of what is there. Medians are printed, with the best tenth in brackets.

using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

var (server, json, call) = ("", "", """{"name":"echo","arguments":{"message":"hello"}}""");
var (starts, copies, settle, watch, later, calls) = (200, 10, 90, 60, 720, 10);
var programs = new List<Contender>();
for (var i = 0; i < args.Length; i++)
{
    switch (args[i])
    {
        case "--server": server = args[++i]; break;
        case "--starts": starts = int.Parse(args[++i]); break;
        case "--copies": copies = int.Parse(args[++i]); break;
        case "--settle": settle = int.Parse(args[++i]); break;
        case "--watch": watch = int.Parse(args[++i]); break;
        case "--later": later = int.Parse(args[++i]); break;
        case "--calls": calls = int.Parse(args[++i]); break;
        case "--call": call = args[++i]; break;
        case "--json": json = args[++i]; break;
        default: programs.Add(new Contender(args[i])); break;
    }
}

if (server.Length == 0 || programs.Count == 0)
{
    Console.Error.WriteLine("usage: costs.cs --server \"<command line>\" <label>=<lazymcp.exe> ... [-<label>=<floor.exe>]");
    return 2;
}

Windows.PreferPerformance();
var home = Directory.CreateTempSubdirectory("lazymcp-costs-").FullName;
try
{
    foreach (var program in programs) program.Prepare(home, server);

    for (var round = -5; round < starts; round++) // five rounds to warm up: the files' pages, this program's own code
    {
        for (var i = 0; i < programs.Count; i++)
        {
            var program = programs[(i + Math.Abs(round)) % programs.Count];
            using var session = new Session(program);
            if (round >= 0) program.Starts.Add(session.Start);
        }
    }

    var waiting = programs.SelectMany(p => Enumerable.Range(0, copies).Select(_ => (Program: p, Session: new Session(p)))).ToArray();
    var asleep = Stopwatch.StartNew();
    Thread.Sleep(settle * 1000);
    var before = Windows.Snapshot();
    Thread.Sleep(watch * 1000);
    var after = Windows.Snapshot();
    foreach (var (program, session) in waiting) program.Waits.Add((before[session.Id], after[session.Id]));
    if (later > 0)
    {
        Thread.Sleep(TimeSpan.FromSeconds(Math.Max(0, later - asleep.Elapsed.TotalSeconds)));
        var old = Windows.Snapshot();
        foreach (var (program, session) in waiting) program.Later.Add(old[session.Id]);
    }

    foreach (var (program, session) in waiting)
    {
        program.Wakes.Add(session.Ask());
        Thread.Sleep(20);
    }

    for (var again = 0; again < 10; again++)
    {
        foreach (var (program, session) in waiting) program.Awake.Add(session.Ask());
    }

    foreach (var (_, session) in waiting) session.Dispose();

    for (var round = 0; round < calls; round++)
    {
        foreach (var program in programs.Where(p => p.Speaks))
        {
            using var session = new Session(program);
            var milliseconds = session.Ask($$"""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{call}}}""");
            var rows = Windows.Snapshot();
            program.Calls.Add(new Work(milliseconds, rows[session.Id], rows.Values.First(r => r.Parent == session.Id)));
        }
    }
}
finally
{
    Directory.Delete(home, recursive: true);
}

Console.WriteLine($"{Windows.Processor()}, {RuntimeInformation.OSDescription}, {DateTime.Now:yyyy-MM-dd}");
Console.WriteLine($"{starts} starts of each program; {copies} copies of each left alone for {settle} s, then watched for {watch} s");
Console.WriteLine($"the server: {server}");
Console.WriteLine();
Table("", p => p.Label);
Console.WriteLine($"|---|{string.Concat(programs.Select(_ => "---|"))}");
Table("private memory, committed", p => $"{Middle(p.Waits.Select(w => w.After.Commit / 1024.0)):N0} KB");
Table("private memory in RAM", p => $"{Middle(p.Waits.Select(w => w.After.PrivateSet / 1024.0)):N0} KB");
Table("working set, shared pages included", p => $"{Middle(p.Waits.Select(w => w.After.WorkingSet / 1024.0)):N0} KB");
Table("threads / handles", p => $"{Middle(p.Waits.Select(w => (double)w.After.Threads)):N0} / {Middle(p.Waits.Select(w => (double)w.After.Handles)):N0}");
Table($"context switches in {watch} s, all copies", p => $"{p.Waits.Sum(w => w.After.Switches - w.Before.Switches):N0}");
Table($"CPU cycles in {watch} s, all copies", p => $"{p.Waits.Sum(w => w.After.Cycles - w.Before.Cycles):N0}");
if (later > 0)
{
    Table($"after {later / 60.0:0.#} minutes: committed", p => $"{Middle(p.Later.Select(r => r.Commit / 1024.0)):N0} KB");
    Table($"after {later / 60.0:0.#} minutes: private in RAM", p => $"{Middle(p.Later.Select(r => r.PrivateSet / 1024.0)):N0} KB");
    // Cycles and not switches: Windows' own threads are gone by then, and took their count of switches with them.
    Table($"after {later / 60.0:0.#} minutes: CPU cycles since, per copy", p => $"{Middle(p.Later.Zip(p.Waits, (r, w) => (double)(r.Cycles - w.After.Cycles))):N0}");
}

Table("start: CreateProcess returns", p => Cell(p.Starts.Select(s => s.Created)));
Table("start: first answer", p => Cell(p.Starts.Select(s => s.First)));
Table("start: tool list", p => Cell(p.Starts.Select(s => s.Tools)));
Table("answer after minutes of sleep", p => Cell(p.Wakes));
Table("answer when just awake", p => Cell(p.Awake));
if (calls > 0)
{
    Table("first tool call, with the server's start", p => p.Speaks ? Cell(p.Calls.Select(c => c.Milliseconds)) : "-");
    Table("committed by the proxy while its server runs", p => p.Speaks ? $"{Middle(p.Calls.Select(c => c.Proxy.Commit / 1024.0)):N0} KB" : "-");
    Table("committed by the server", p => p.Speaks ? $"{Middle(p.Calls.Select(c => c.Server.Commit / 1024.0)):N0} KB" : "-");
    Table("working set of the server", p => p.Speaks ? $"{Middle(p.Calls.Select(c => c.Server.WorkingSet / 1024.0)):N0} KB" : "-");
}

Table("program file", p => $"{new FileInfo(p.Path).Length:N0} bytes");
if (json.Length > 0)
{
    File.WriteAllText(json, JsonSerializer.Serialize(new
    {
        date = DateTimeOffset.Now,
        processor = Windows.Processor(),
        windows = RuntimeInformation.OSDescription,
        server,
        starts,
        copies,
        settle,
        watch,
        later,
        call,
        programs = programs.Select(p => new { p.Label, starts = p.Starts, waits = p.Waits.Select(w => new { w.Before, w.After }), later = p.Later, wakes = p.Wakes, awake = p.Awake, calls = p.Calls }),
    }, new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase }));
}

return 0;

/// <summary>Prints one row of the table.</summary>
/// <param name="what">What is compared.</param>
/// <param name="cell">A program's value.</param>
void Table(string what, Func<Contender, string> cell) => Console.WriteLine($"| {what} | {string.Join(" | ", programs.Select(cell))} |");

/// <summary>The median, which one slow moment does not move.</summary>
/// <param name="values">Any number of values.</param>
/// <returns>The middle one.</returns>
static double Middle(IEnumerable<double> values) => values.Order().ToArray() is var sorted ? sorted[sorted.Length / 2] : 0;

/// <summary>Writes times in milliseconds.</summary>
/// <param name="milliseconds">The times.</param>
/// <returns>Their median, and the best tenth, which is what the code itself needs.</returns>
static string Cell(IEnumerable<double> milliseconds)
{
    var sorted = milliseconds.Order().ToArray();
    return string.Create(CultureInfo.InvariantCulture, $"{sorted[sorted.Length / 2]:F2} ms ({sorted[sorted.Length / 10]:F2})");
}

/// <summary>When a start reached its stages, in milliseconds after CreateProcessW was called.</summary>
/// <param name="Created">CreateProcessW returned.</param>
/// <param name="First">The answer to the handshake was there.</param>
/// <param name="Tools">The whole tool list was there.</param>
record struct Timing(double Created, double First, double Tools);

/// <summary>What the kernel says about a process at one moment.</summary>
/// <param name="Commit">Private bytes, wherever they are.</param>
/// <param name="PrivateSet">Private bytes in RAM.</param>
/// <param name="WorkingSet">All its bytes in RAM, those it shares with others included.</param>
/// <param name="Threads">Its threads.</param>
/// <param name="Handles">Its handles.</param>
/// <param name="Switches">Context switches of its threads so far.</param>
/// <param name="Cycles">Processor cycles it has used so far.</param>
/// <param name="Parent">The process that started it.</param>
record struct Row(long Commit, long PrivateSet, long WorkingSet, int Threads, int Handles, long Switches, long Cycles, int Parent);

/// <summary>A tool call that had to start the server.</summary>
/// <param name="Milliseconds">From the question to the end of the answer.</param>
/// <param name="Proxy">What the proxy holds right after it.</param>
/// <param name="Server">What the server holds then.</param>
record struct Work(double Milliseconds, Row Proxy, Row Server);

/// <summary>One of the programs that are compared, with everything that was measured of it.</summary>
sealed class Contender
{
    /// <summary>
    /// Reads <c>label=path</c>, or <c>-label=path</c> for a program that knows no MCP.
    /// </summary>
    /// <param name="argument">The argument.</param>
    /// <exception cref="FileNotFoundException">There is no such program.</exception>
    public Contender(string argument)
    {
        var cut = argument.IndexOf('=');
        Speaks = argument[0] != '-';
        Label = argument[..cut].TrimStart('-');
        Path = System.IO.Path.GetFullPath(argument[(cut + 1)..]);
        if (!File.Exists(Path)) throw new FileNotFoundException("no such program", Path);
    }

    /// <summary>What the table calls it.</summary>
    public string Label { get; }

    /// <summary>Its file.</summary>
    public string Path { get; }

    /// <summary>Whether it is a proxy, which has a cache and a server; the floor has neither.</summary>
    public bool Speaks { get; }

    /// <summary>The command line every copy is started with.</summary>
    public string Command { get; private set; } = "";

    /// <summary>The times of every start.</summary>
    public List<Timing> Starts { get; } = [];

    /// <summary>Each waiting copy before and after it was watched.</summary>
    public List<(Row Before, Row After)> Waits { get; } = [];

    /// <summary>The same copies when they are older.</summary>
    public List<Row> Later { get; } = [];

    /// <summary>The first tool calls of fresh copies.</summary>
    public List<Work> Calls { get; } = [];

    /// <summary>Milliseconds to an answer after a long sleep, once for each copy.</summary>
    public List<double> Wakes { get; } = [];

    /// <summary>The same when the copy had just answered another question.</summary>
    public List<double> Awake { get; } = [];

    /// <summary>
    /// Makes the command line, and fills the program's own cache with one session that starts the server.
    /// </summary>
    /// <param name="home">A folder for the caches and logs.</param>
    /// <param name="server">The server's command line.</param>
    /// <exception cref="InvalidOperationException">The session failed.</exception>
    public void Prepare(string home, string server)
    {
        var folder = Directory.CreateDirectory(System.IO.Path.Combine(home, Label)).FullName;
        Command = Speaks ? $"\"{Path}\" --name costs --cache-dir \"{folder}\" --log-dir \"{folder}\" -- {server}" : $"\"{Path}\"";
        using (new Session(this)) { }
    }
}

/// <summary>One running copy, started the way MCP clients do it, and its two pipes.</summary>
sealed unsafe class Session : IDisposable
{
    /// <summary>What Claude Code writes when a session starts, all at once.</summary>
    private static readonly byte[] Opening = Encoding.UTF8.GetBytes("""
        {"jsonrpc":"2.0","id":"probe","method":"server/discover","params":{"_meta":{}}}
        {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"costs","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}

        """.Replace("\r", ""));

    private static int _pipes;
    private readonly byte[] _buffer = new byte[4 << 20];
    private readonly nint _process, _write, _read, _signal;
    private string _answer = ""; // the beginning of the last one, to tell a result from an error

    /// <summary>
    /// Starts a copy and plays the opening; returns when the tool list has come.
    /// </summary>
    /// <param name="program">The program.</param>
    /// <exception cref="Win32Exception">It could not be started.</exception>
    /// <exception cref="InvalidOperationException">It ended, or answered with an error.</exception>
    public Session(Contender program)
    {
        (_write, var input) = Pipe();
        (_read, var output) = Pipe();
        _signal = Windows.CreateEventW(null, 1, 0, null);
        Write(Opening);
        var info = new Windows.StartupInfo { Size = sizeof(Windows.StartupInfo), Flags = 0x100, Input = input, Output = output };
        Windows.ProcessInformation process;
        long begin;
        fixed (char* command = program.Command + "\0")
        {
            begin = Stopwatch.GetTimestamp();
            if (Windows.CreateProcessW(null, command, null, null, 1, 0x08000400, null, null, &info, &process) == 0) throw new Win32Exception();
        }

        var created = Stopwatch.GetElapsedTime(begin).TotalMilliseconds;
        Windows.CloseHandle(input);
        Windows.CloseHandle(output);
        Windows.CloseHandle(process.Thread);
        (_process, Id) = (process.Process, process.Id);
        // The probe's answer comes first, so the handshake's is the second and the tool list the third.
        var times = ReadLines(3, begin);
        Start = new Timing(created, times[1], times[2]);
        if (program.Speaks && !Encoding.UTF8.GetString(_buffer).Contains("\"tools\":[")) throw new InvalidOperationException($"{program.Label}: no tool list");
    }

    /// <summary>The copy's process id.</summary>
    public int Id { get; }

    /// <summary>How long the start took.</summary>
    public Timing Start { get; }

    /// <summary>
    /// Asks something and waits for the answer.
    /// </summary>
    /// <param name="question">One line; without it, the copy is asked for its tool list.</param>
    /// <returns>Milliseconds from the question to the end of the answer.</returns>
    /// <exception cref="InvalidOperationException">The copy has ended, or it answered with an error.</exception>
    public double Ask(string question = """{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}""")
    {
        var bytes = Encoding.UTF8.GetBytes(question + "\n");
        var begin = Stopwatch.GetTimestamp();
        Write(bytes);
        var milliseconds = ReadLines(1, begin)[0];
        if (_answer.Contains("\"error\":")) throw new InvalidOperationException($"asked {question}, answered {_answer}");
        return milliseconds;
    }

    /// <summary>Ends the session as a client does, by closing the copy's input, and waits until it is gone.</summary>
    public void Dispose()
    {
        Windows.CloseHandle(_write);
        if (Windows.WaitForSingleObject(_process, 10_000) != 0) Windows.TerminateProcess(_process, 1);
        Windows.CloseHandle(_read);
        Windows.CloseHandle(_process);
        Windows.CloseHandle(_signal);
    }

    /// <summary>
    /// Makes a pipe as Node does for a child: both directions, 64 KB, our end overlapped and the child's not.
    /// </summary>
    /// <returns>Both ends; the child's can be inherited.</returns>
    /// <exception cref="Win32Exception">Windows refused.</exception>
    private static (nint Ours, nint Child) Pipe()
    {
        var name = $@"\\.\pipe\lazymcp-costs-{Environment.ProcessId}-{++_pipes}";
        var inherit = new Windows.SecurityAttributes { Length = sizeof(Windows.SecurityAttributes), Inherit = 1 };
        var ours = Windows.CreateNamedPipeW(name, 3 | 0x40000000 | 0x00080000, 0, 1, 65536, 65536, 0, null);
        var child = Windows.CreateFileW(name, 0xC0000000, 0, &inherit, 3, 0, 0);
        return ours != -1 && child != -1 ? (ours, child) : throw new Win32Exception();
    }

    /// <summary>Writes into the copy's input. All that is ever written fits into the pipe, so this never waits.</summary>
    /// <param name="bytes">The bytes.</param>
    /// <exception cref="Win32Exception">The copy has closed its input.</exception>
    private void Write(byte[] bytes)
    {
        long* overlapped = stackalloc long[4];
        new Span<long>(overlapped, 4).Clear();
        overlapped[3] = _signal;
        int written;
        fixed (byte* from = bytes)
        {
            if (!Windows.WriteFile(_write, from, bytes.Length, &written, overlapped) && Marshal.GetLastWin32Error() != 997) throw new Win32Exception();
        }
    }

    /// <summary>
    /// Reads until a number of answers have come.
    /// </summary>
    /// <param name="count">The number.</param>
    /// <param name="begin">The time stamp to count from.</param>
    /// <returns>For each answer, the milliseconds until its end was there.</returns>
    /// <exception cref="InvalidOperationException">The output ended before.</exception>
    private double[] ReadLines(int count, long begin)
    {
        var times = new List<double>();
        var (filled, line) = (0, 0); // bytes so far, and where the current line begins
        long* overlapped = stackalloc long[4];
        fixed (byte* buffer = _buffer)
        {
            while (times.Count < count)
            {
                new Span<long>(overlapped, 4).Clear();
                overlapped[3] = _signal;
                byte none;
                int available = 0, got = 0;
                var there = (Windows.ReadFile(_read, &none, 0, null, overlapped) || Marshal.GetLastWin32Error() == 997) && Windows.GetOverlappedResult(_read, overlapped, &got, true)
                    && Windows.PeekNamedPipe(_read, null, 0, null, &available, null);
                new Span<long>(overlapped, 3).Clear();
                if (!there || (!Windows.ReadFile(_read, buffer + filled, Math.Min(Math.Min(available, 65536), _buffer.Length - filled), null, overlapped) && Marshal.GetLastWin32Error() != 997)
                    || !Windows.GetOverlappedResult(_read, overlapped, &got, true))
                {
                    throw new InvalidOperationException($"the program ended after {times.Count} of {count} answers");
                }

                var now = Stopwatch.GetElapsedTime(begin).TotalMilliseconds;
                for (var i = filled; i < filled + got; i++)
                {
                    if (buffer[i] != '\n') continue;
                    // A server may say or ask something between its answers; an answer has an id and names no method.
                    var whole = new ReadOnlySpan<byte>(buffer + line, i - line);
                    var opening = whole[..Math.Min(whole.Length, 200)];
                    if (whole.IndexOf("\"id\":"u8) >= 0 && opening.IndexOf("\"method\":"u8) < 0)
                    {
                        times.Add(now);
                        _answer = Encoding.UTF8.GetString(opening);
                    }

                    line = i + 1;
                }

                filled += got;
            }
        }

        return [.. times];
    }
}

/// <summary>The calls .NET has no equal for.</summary>
static unsafe partial class Windows
{
    /// <summary>
    /// Keeps Windows from running this client at a reduced clock, as it does with programs without a window, and lets it
    /// react before others do. Only the client: a child inherits neither.
    /// </summary>
    public static void PreferPerformance()
    {
        var state = stackalloc int[3] { 1, 1, 0 }; // PROCESS_POWER_THROTTLING_STATE: version, EXECUTION_SPEED is ours to say, off
        SetProcessInformation(-1, 4, state, 12);
        Process.GetCurrentProcess().PriorityClass = ProcessPriorityClass.High;
    }

    /// <summary>Names the processor.</summary>
    /// <returns>Its name as the registry has it.</returns>
    public static string Processor() =>
        (string?)Microsoft.Win32.Registry.GetValue(@"HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor\0", "ProcessorNameString", null) is { } name ? name.Trim() : "unknown processor";

    /// <summary>
    /// Asks the kernel about all processes at the same moment.
    /// </summary>
    /// <returns>Their rows by process id.</returns>
    /// <exception cref="Win32Exception">The kernel refused.</exception>
    public static Dictionary<int, Row> Snapshot()
    {
        for (var size = 4 << 20; ; size *= 2)
        {
            var memory = (byte*)NativeMemory.Alloc((nuint)size);
            try
            {
                var status = NtQuerySystemInformation(5, memory, size, null); // SystemProcessInformation
                if (status == unchecked((int)0xC0000004)) continue; // it needs more room
                if (status != 0) throw new Win32Exception(status);
                var rows = new Dictionary<int, Row>();
                for (var p = memory; ; p += *(int*)p)
                {
                    var threads = *(int*)(p + 0x04);
                    long switches = 0;
                    for (var t = 0; t < threads; t++) switches += *(uint*)(p + 0x100 + t * 0x50 + 0x40);
                    rows[(int)*(long*)(p + 0x50)] = new Row(*(long*)(p + 0xC8), *(long*)(p + 0x08), *(long*)(p + 0x90), threads, *(int*)(p + 0x60), switches, *(long*)(p + 0x18), (int)*(long*)(p + 0x58));
                    if (*(int*)p == 0) return rows;
                }
            }
            finally
            {
                NativeMemory.Free(memory);
            }
        }
    }

    /// <summary>SECURITY_ATTRIBUTES.</summary>
    public struct SecurityAttributes
    {
        /// <summary>Its size.</summary>
        public int Length;

        /// <summary>None: the default one.</summary>
        public nint Descriptor;

        /// <summary>1 for a handle that a child inherits.</summary>
        public int Inherit;
    }

    /// <summary>STARTUPINFOW.</summary>
    public struct StartupInfo
    {
        /// <summary>Its size.</summary>
        public int Size;

        /// <summary>Unused: reserved, desktop, title.</summary>
        public nint Reserved, Desktop, Title;

        /// <summary>Unused: the window's place and size, the console's size and colours.</summary>
        public int X, Y, Width, Height, Columns, Rows, Fill;

        /// <summary>STARTF_USESTDHANDLES.</summary>
        public int Flags;

        /// <summary>Unused: how to show the window, and room for the C runtime.</summary>
        public int Show;

        /// <summary>Unused.</summary>
        public nint Reserved2;

        /// <summary>The standard handles.</summary>
        public nint Input, Output, Error;
    }

    /// <summary>PROCESS_INFORMATION.</summary>
    public struct ProcessInformation
    {
        /// <summary>Handles that the caller closes.</summary>
        public nint Process, Thread;

        /// <summary>Their ids.</summary>
        public int Id, ThreadId;
    }

    /// <summary>Win32 CreateNamedPipeW.</summary>
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)] public static extern nint CreateNamedPipeW(string name, uint open, uint mode, uint instances, uint outSize, uint inSize, uint timeout, SecurityAttributes* security);

    /// <summary>Win32 CreateFileW.</summary>
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)] public static extern nint CreateFileW(string name, uint access, uint share, SecurityAttributes* security, uint how, uint flags, nint template);

    /// <summary>Win32 CreateEventW.</summary>
    [DllImport("kernel32")] public static extern nint CreateEventW(void* security, int manual, int set, char* name);

    /// <summary>Win32 WriteFile.</summary>
    [DllImport("kernel32", SetLastError = true)] public static extern bool WriteFile(nint handle, byte* bytes, int length, int* written, long* overlapped);

    /// <summary>Win32 ReadFile.</summary>
    [DllImport("kernel32", SetLastError = true)] public static extern bool ReadFile(nint handle, byte* bytes, int length, int* read, long* overlapped);

    /// <summary>Win32 GetOverlappedResult.</summary>
    [DllImport("kernel32", SetLastError = true)] public static extern bool GetOverlappedResult(nint handle, long* overlapped, int* count, bool wait);

    /// <summary>Win32 PeekNamedPipe.</summary>
    [DllImport("kernel32")] public static extern bool PeekNamedPipe(nint pipe, byte* bytes, int length, int* read, int* available, int* left);

    /// <summary>Win32 CreateProcessW.</summary>
    [DllImport("kernel32", SetLastError = true)] public static extern int CreateProcessW(char* application, char* command, void* process, void* thread, int inherit, int flags, void* environment, char* folder, StartupInfo* info, ProcessInformation* made);

    /// <summary>Win32 WaitForSingleObject.</summary>
    [DllImport("kernel32")] public static extern int WaitForSingleObject(nint handle, int milliseconds);

    /// <summary>Win32 TerminateProcess.</summary>
    [DllImport("kernel32")] public static extern bool TerminateProcess(nint process, int code);

    /// <summary>Win32 CloseHandle.</summary>
    [DllImport("kernel32")] public static extern bool CloseHandle(nint handle);

    /// <summary>Win32 SetProcessInformation.</summary>
    [DllImport("kernel32")] private static extern bool SetProcessInformation(nint process, int what, int* state, int length);

    /// <summary>NtQuerySystemInformation.</summary>
    [DllImport("ntdll")] private static extern int NtQuerySystemInformation(int what, void* data, int length, int* needed);
}

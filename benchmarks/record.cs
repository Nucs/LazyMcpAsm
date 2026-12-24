#!/usr/bin/env dotnet
#:package Microsoft.Diagnostics.Tracing.TraceEvent@4.0.2
#:property PublishAot=false
#:property Nullable=enable

// record.cs - records what programs do while they wait: every context switch of the machine, and who caused it.
//
//   dotnet run --file record.cs -- <result.json> <seconds> <seconds to settle> <label=command line> ...
//
// Each command line is an MCP server on stdin and stdout, or something that stands in for one. It is started, greeted as
// a client does (handshake, tool list), and then left alone with its pipes open. A label with a minus in front is a program
// that knows nothing of MCP: it is started and never spoken to. After the time to settle, Windows' own
// kernel trace (ETW) reports each switch of a processor from one thread to another, with its time to 0.1 microseconds.
// A program that waits properly does not appear in it at all. After the silence comes an encore: each performer gets one
// question, so that the trace also shows how it wakes up. The trace names who woke a thread, too: a timer, the thread that
// wrote into its pipe, or somebody else. Needs an administrator, because the trace sees everything.

using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Diagnostics.Tracing.Parsers;
using Microsoft.Diagnostics.Tracing.Session;

var output = args[0];
var seconds = double.Parse(args[1], System.Globalization.CultureInfo.InvariantCulture);
var settle = int.Parse(args[2]);
var performers = args[3..].Select(Performer.Start).ToArray();
Console.WriteLine($"{performers.Length} performers on stage; {settle} s for the hall to settle");
Thread.Sleep(settle * 1000);
if (performers.FirstOrDefault(p => p.Process.HasExited) is { } gone)
{
    throw new InvalidOperationException($"{gone.Label} has left the stage: it ended with exit code {gone.Process.ExitCode}");
}

var byProcess = performers.ToDictionary(p => p.Process.Id);
var running = new Dictionary<int, (Performer Performer, double At, int Processor, string By)>(); // thread -> since when it runs
var woken = new Dictionary<int, string>(); // thread -> who made it ready to run
var services = Services();
var hall = new Dictionary<string, long>();
// The hall by processor, in tenths of a second: enough to draw it, and small enough to keep.
var tenths = Enumerable.Range(0, Environment.ProcessorCount).Select(_ => new long[(int)Math.Ceiling(seconds * 10)]).ToArray();
double start = -1;
long total = 0;

using var session = new TraceEventSession(KernelTraceEventParser.KernelSessionName) { BufferSizeMB = 256, StopOnDispose = true };
session.EnableKernelProvider(KernelTraceEventParser.Keywords.ContextSwitch | KernelTraceEventParser.Keywords.Dispatcher | KernelTraceEventParser.Keywords.Process | KernelTraceEventParser.Keywords.Thread);
var names = Process.GetProcesses().ToDictionary(p => p.Id, p => p.ProcessName);
session.Source.Kernel.ProcessStart += data => names[data.ProcessID] = Path.GetFileNameWithoutExtension(data.ImageFileName);
session.Source.Kernel.DispatcherReadyThread += data =>
{
    if (byProcess.ContainsKey(data.AwakenedProcessID))
    {
        // An interrupt that finds the processor idle belongs to nobody: that is how a timer comes.
        woken[data.AwakenedThreadID] = data.ProcessID is 0 or -1 ? "the clock" : Name(data.ProcessID);
    }
};
session.Source.Kernel.ThreadStart += data =>
{
    if (start >= 0 && byProcess.TryGetValue(data.ProcessID, out var performer))
    {
        performer.Threads.Add(new Newcomer(data.TimeStampRelativeMSec - start, data.ThreadID, Name(data.ParentProcessID)));
    }
};
session.Source.Kernel.ThreadCSwitch += data =>
{
    if (start < 0)
    {
        start = data.TimeStampRelativeMSec;
        foreach (var p in performers) p.Before = Cost.Of(p.Process);
    }

    var at = data.TimeStampRelativeMSec - start;
    if (running.Remove(data.OldThreadID, out var run))
    {
        (run.At < seconds * 1000 ? run.Performer.Notes : run.Performer.Encore).Add(new Note(run.At, at - run.At, data.OldThreadID, run.Processor, run.By));
    }

    if (byProcess.TryGetValue(data.NewProcessID, out var performer))
    {
        running[data.NewThreadID] = (performer, at, data.ProcessorNumber, woken.Remove(data.NewThreadID, out var by) ? by : "itself");
    }

    if (at < seconds * 1000 && data.NewThreadID != 0) // thread 0 is the idle loop: a processor that goes to sleep plays nothing
    {
        total++;
        tenths[data.ProcessorNumber][(int)(at / 100)]++;
        var name = names.GetValueOrDefault(data.NewProcessID, $"process {data.NewProcessID}");
        hall[name] = hall.GetValueOrDefault(name) + 1;
    }
};
var listener = new Thread(() => session.Source.Process()) { IsBackground = true };
listener.Start();
var began = DateTimeOffset.Now;
Thread.Sleep(TimeSpan.FromSeconds(seconds + 0.5));
foreach (var p in performers) p.After = Cost.Of(p.Process);
foreach (var p in performers.Where(p => p.Speaks))
{
    var watch = Stopwatch.StartNew();
    p.Ask("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}");
    p.EncoreMilliseconds = watch.Elapsed.TotalMilliseconds;
    Thread.Sleep(1000);
}

Thread.Sleep(3000); // the trace arrives in buffers, a second or so late
var lost = session.EventsLost;
session.Stop();
listener.Join(20_000);

var result = new
{
    began,
    seconds,
    settle,
    windows = RuntimeInformation.OSDescription,
    processors = Environment.ProcessorCount,
    eventsLost = lost,
    hall = new { switches = total, tenths, processes = hall.OrderByDescending(p => p.Value).ToDictionary(p => p.Key, p => p.Value) },
    performers = performers.Select(p => new
    {
        p.Label,
        p.Command,
        switches = p.Notes.Count,
        ranMilliseconds = Math.Round(p.Notes.Sum(n => n.Length), 3),
        before = p.Before,
        after = p.After,
        newThreads = p.Threads,
        notes = p.Notes,
        encore = new { milliseconds = Math.Round(p.EncoreMilliseconds, 3), notes = p.Encore },
    }),
};
var options = new JsonSerializerOptions { WriteIndented = false, PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
File.WriteAllText(output, JsonSerializer.Serialize(result, options));
Console.WriteLine($"recorded {seconds} s from {began:HH:mm:ss}: {total:N0} switches in the hall, {lost} events lost");
foreach (var p in performers)
{
    Console.WriteLine($"{p.Label,-22} {p.Notes.Count,6} switches  {p.Notes.Sum(n => n.Length),9:F3} ms of processor time  {p.After!.Threads,3} threads  {p.After.PrivateBytes / 1048576.0,7:F2} MB private  encore after {p.EncoreMilliseconds:F2} ms, {p.Encore.Count} switches");
    foreach (var moment in p.Notes.GroupBy(n => (long)n.At / 100))
    {
        Console.WriteLine($"    at {moment.First().At / 1000,8:F3} s: {moment.Count()} switches, {moment.Sum(n => n.Length):F3} ms, woken by {string.Join(", ", moment.Select(n => n.By).Distinct())}");
    }

    p.Leave();
}

/// <summary>Names a process for the results; a svchost.exe with the services in it, because its name says nothing.</summary>
/// <param name="id">The process.</param>
/// <returns>The name, or the number when it was gone before anybody could ask.</returns>
string Name(int id) => names.TryGetValue(id, out var name) ? services.TryGetValue(id, out var inside) ? $"{name} ({inside})" : name : $"process {id}";

/// <summary>Asks Windows which services live in which process.</summary>
/// <returns>Process id to the names of its services.</returns>
static Dictionary<int, string> Services()
{
    using var list = Process.Start(new ProcessStartInfo("tasklist.exe", "/svc /fo csv /nh") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true })!;
    return list.StandardOutput.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries)
        .Select(line => line.Trim().Trim('"').Split("\",\"")).Where(parts => parts.Length == 3 && parts[0] == "svchost.exe")
        .ToDictionary(parts => int.Parse(parts[1]), parts => parts[2]);
}

/// <summary>One stretch of time in which a thread of a performer ran.</summary>
/// <param name="At">When it began, in milliseconds since the start of the recording.</param>
/// <param name="Length">How long it ran, in milliseconds.</param>
/// <param name="Thread">The thread's id.</param>
/// <param name="Processor">The processor it ran on.</param>
/// <param name="By">Who made it ready to run.</param>
record Note(double At, double Length, int Thread, int Processor, string By);

/// <summary>A thread that a performer got while it was to do nothing.</summary>
/// <param name="At">When, in milliseconds since the start of the recording.</param>
/// <param name="Thread">Its id.</param>
/// <param name="By">The process that made it.</param>
record Newcomer(double At, int Thread, string By);

/// <summary>What a process holds at one moment, as Windows counts it.</summary>
/// <param name="Threads">Its threads.</param>
/// <param name="Handles">Its handles.</param>
/// <param name="PrivateBytes">The memory it alone has asked for.</param>
/// <param name="WorkingSet">The part of its memory that is in RAM, shared pages included.</param>
/// <param name="Cycles">The processor cycles it has used so far.</param>
record Cost(int Threads, int Handles, long PrivateBytes, long WorkingSet, ulong Cycles)
{
    /// <summary>Measures a process.</summary>
    /// <param name="process">A process that still runs.</param>
    /// <returns>Its cost now.</returns>
    /// <exception cref="InvalidOperationException">The process has ended.</exception>
    public static Cost Of(Process process)
    {
        process.Refresh();
        QueryProcessCycleTime(process.Handle, out var cycles);
        return new Cost(process.Threads.Count, process.HandleCount, process.PrivateMemorySize64, process.WorkingSet64, cycles);
    }

    /// <summary>Counts the processor cycles all threads of a process have used, exactly, unlike its processor time.</summary>
    /// <param name="process">A handle that may query the process.</param>
    /// <param name="cycles">The cycles; 0 when the call fails.</param>
    /// <returns>Whether it worked.</returns>
    [DllImport("kernel32.dll")]
    private static extern bool QueryProcessCycleTime(IntPtr process, out ulong cycles);
}

/// <summary>One program on stage: started, greeted, and then left alone.</summary>
class Performer
{
    /// <summary>What the results call it.</summary>
    public required string Label { get; init; }

    /// <summary>Its command line.</summary>
    public required string Command { get; init; }

    /// <summary>The running program.</summary>
    public required Process Process { get; init; }

    /// <summary>Whether it is greeted and asked something at the end.</summary>
    public required bool Speaks { get; init; }

    /// <summary>Every stretch in which one of its threads ran during the recording.</summary>
    public List<Note> Notes { get; } = [];

    /// <summary>The same after the silence, when it was asked something.</summary>
    public List<Note> Encore { get; } = [];

    /// <summary>Threads it got during the recording.</summary>
    public List<Newcomer> Threads { get; } = [];

    /// <summary>How long its answer took then, as the one who asked saw it.</summary>
    public double EncoreMilliseconds { get; set; }

    /// <summary>Its cost at the first moment of the recording.</summary>
    public Cost? Before { get; set; }

    /// <summary>Its cost after the last one.</summary>
    public Cost? After { get; set; }

    /// <summary>
    /// Starts a program and opens a session as an MCP client does.
    /// </summary>
    /// <param name="argument"><c>label=command line</c>, or <c>-label=command line</c> for one that is not to be spoken to.</param>
    /// <returns>The program, which now waits for a line that will not come.</returns>
    /// <exception cref="InvalidOperationException">It did not answer the handshake or the question for its tools.</exception>
    public static Performer Start(string argument)
    {
        var (label, command) = (argument[..argument.IndexOf('=')].TrimStart('-'), argument[(argument.IndexOf('=') + 1)..] + " ");
        var space = command.IndexOf(' ');
        var process = Process.Start(new ProcessStartInfo(command[..space], command[(space + 1)..].TrimEnd()) { UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, CreateNoWindow = true })!;
        var performer = new Performer { Label = label, Command = command.Trim(), Process = process, Speaks = argument[0] != '-' };
        if (!performer.Speaks)
        {
            return performer;
        }

        performer.Ask("""{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"concert","version":"1"}}}""");
        process.StandardInput.Write("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
        performer.Ask("""{"jsonrpc":"2.0","id":2,"method":"tools/list"}""");
        return performer;
    }

    /// <summary>
    /// Sends a request and waits for its answer.
    /// </summary>
    /// <param name="line">The request, without its newline.</param>
    /// <exception cref="InvalidOperationException">The answer is an error, or the program has ended.</exception>
    public void Ask(string line)
    {
        Process.StandardInput.Write(line + "\n");
        Process.StandardInput.Flush();
        string? answer;
        do
        {
            answer = Process.StandardOutput.ReadLine();
        }
        while (answer is not null && !answer.Contains("\"id\":")); // a server may send notifications first
        if (answer is null || !answer.Contains("\"result\""))
        {
            throw new InvalidOperationException($"{Label} answered: {answer}");
        }
    }

    /// <summary>Ends the session by closing the program's input, and the program if that does not move it.</summary>
    public void Leave()
    {
        Process.StandardInput.Close();
        if (!Process.WaitForExit(5000))
        {
            Process.Kill(entireProcessTree: true);
        }
    }
}

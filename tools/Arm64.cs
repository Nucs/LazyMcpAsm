// =============================================================================
// Arm64.cs - makes the ARM64 programs out of the x86-64 source, so that there is
// one lazymcp to read, to test and to mend, and not two.
//
// Arm64.targets compiles this file into the build of every ARM64 program (it is
// an MSBuild inline task). NASM first runs its preprocessor alone over a source,
// with arm64.inc in place of the SDK's macros, so what arrives here is bare: one
// instruction, label or piece of data per line. Each instruction becomes the few
// ARM64 instructions that do the same, with the original beside them, and
// llvm-mc assembles the result. Nothing is guessed: an instruction, an operand or
// a use of the flags that this file does not know stops the build and names the
// line of the source.
//
// What becomes what:
//   registers   rcx rdx r8 r9 are x0 to x3, which turns a call in Microsoft's x64
//               convention into an ARM64 one; r10 r11 are x4 x5. rbx rbp rsi rdi
//               r12-r15 are x19 to x26, which the called function keeps there,
//               too. rax is x8. xmm0 to xmm5 are v0 to v5. The translation itself
//               uses x9 to x17 and v16 up, and never x18: Windows and macOS keep
//               that one for themselves.
//   answers     A function ends with its answer in x8 and in x0, where callers
//               that are not translated look for it (the system, .NET, kernel.*.s).
//               So rcx holds nothing after a call, and reading it is an error.
//   the stack   rsp moves with every push, and ARM64's sp must stay a multiple of
//               16. So a function takes the stack it will ever use at its first
//               push, and [rsp + n] is counted from where rsp would be by then.
//   the flags   ARM64 has the same four, but only some instructions set them and
//               the carry of a subtraction is the other way round. Everything here
//               leaves the carry as a comparison does on ARM64 (clear when it
//               borrowed), and only where somebody reads it: the file is followed
//               backwards to find out.
//
// What a source must not do, because it would need more than one instruction can
// tell: ask an addition for its carry and its sign at once; expect the carry to
// outlive an inc whose result is tested; divide a number of more than one
// register; use xmm6 and up; let a routine it calls by a local label reach into
// its frame while rsp is no multiple of 16 there. All of it is checked.
// =============================================================================
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Build.Framework;
using Microsoft.Build.Utilities;

/// <summary>
/// The build task: preprocesses every x86-64 source that belongs to an ARM64 program and writes its translation as
/// GNU-syntax assembly. A file whose text would stay the same is left alone, so a build that changes nothing assembles
/// nothing again.
/// </summary>
/// <remarks>
/// Written against netstandard2.0, which is all an inline task can count on: no ranges, no records, no <c>TryAdd</c>.
/// </remarks>
public sealed class TranslateToArm64 : Task
{
    /// <summary>The path of NASM, with or without quotes around it: the SDK's own property has them.</summary>
    [Required]
    public string Nasm { get; set; }

    /// <summary>
    /// All of the project's sources. What is no .asm file, or is named for another system (<c>output.win.asm</c>) or for a
    /// processor (<c>kernel.linux-x64.asm</c>), is left out here and not by the caller.
    /// </summary>
    [Required]
    public ITaskItem[] Sources { get; set; }

    /// <summary>The platform to build for, such as <c>osx-arm64</c>: its first part chooses the sources and the object format.</summary>
    [Required]
    public string RuntimeIdentifier { get; set; }

    /// <summary>arm64.inc: the macros that take the place of the SDK's while NASM only preprocesses.</summary>
    [Required]
    public string Prelude { get; set; }

    /// <summary>Where the .s files go: a folder of the build's own, made when it is missing.</summary>
    [Required]
    public string OutputDirectory { get; set; }

    /// <summary>What the sources are compiled with besides the system's name, as <c>NAME</c> or <c>NAME=value</c>.</summary>
    public string[] Defines { get; set; }

    /// <summary>Further folders that <c>%include</c> looks in; a source's own folder always is one.</summary>
    public string[] IncludeDirectories { get; set; }

    /// <summary>The files that were written or found unchanged, for the caller to assemble.</summary>
    [Output]
    public ITaskItem[] Translated { get; set; }

    /// <summary>
    /// Translates all sources. Every source is looked at even after one has failed, so one build shows all errors.
    /// </summary>
    /// <returns>False when at least one source could not be translated; the build has been told why.</returns>
    /// <exception cref="IOException">The output folder cannot be written, or NASM cannot be started.</exception>
    public override bool Execute()
    {
        string system = RuntimeIdentifier.Split('-')[0];
        string[] qualifiers = system == "win" ? new[] { "win" } : new[] { "unix", system };
        Directory.CreateDirectory(OutputDirectory);

        // All at once: each start of NASM costs far more than what it then does.
        var runs = new List<KeyValuePair<string, Process>>();
        foreach (ITaskItem source in Sources)
        {
            string path = source.GetMetadata("FullPath");
            string name = Path.GetFileNameWithoutExtension(path);
            int dot = name.IndexOf('.');
            if (path.EndsWith(".asm", StringComparison.OrdinalIgnoreCase) && (dot < 0 || qualifiers.Contains(name.Substring(dot + 1))))
                runs.Add(new KeyValuePair<string, Process>(path, StartPreprocessor(path, system)));
        }

        var written = new List<ITaskItem>();
        foreach (KeyValuePair<string, Process> run in runs)
        {
            string complaints = run.Value.StandardError.ReadToEnd();
            run.Value.WaitForExit();
            if (run.Value.ExitCode != 0)
            {
                Log.LogError(null, "ARM64", null, run.Key, 0, 0, 0, 0, "NASM could not preprocess it: {0}", complaints.Trim());
                continue;
            }

            string result = Path.Combine(OutputDirectory, Path.GetFileNameWithoutExtension(run.Key) + ".s");
            try
            {
                string text = new Arm64Source(run.Key, system).Translate(File.ReadAllLines(PreprocessedPath(run.Key)));
                // An unchanged file keeps its time, so the SDK sees that its object file is still good.
                if (!File.Exists(result) || File.ReadAllText(result) != text)
                    File.WriteAllText(result, text);
                written.Add(new TaskItem(result));
            }
            catch (UntranslatedException problem)
            {
                Log.LogError(null, "ARM64", null, problem.File, problem.Line, 0, 0, 0, "{0}", problem.Message);
            }
        }

        Translated = written.ToArray();
        return !Log.HasLoggedErrors;
    }

    /// <summary>Where the preprocessed text of a source goes: beside its translation, to look at when that surprises.</summary>
    /// <param name="source">The path of the source.</param>
    /// <returns>The path of its preprocessed text.</returns>
    private string PreprocessedPath(string source) =>
        Path.Combine(OutputDirectory, Path.GetFileNameWithoutExtension(source) + ".i");

    /// <summary>Starts NASM's preprocessor on one source; its output is a file, only complaints come through a pipe.</summary>
    /// <param name="source">The path of the source.</param>
    /// <param name="system">win, linux or osx, which becomes the define the sources ask for.</param>
    /// <returns>The running process. The caller reads its complaints, or it could wait forever to be rid of them.</returns>
    /// <exception cref="System.ComponentModel.Win32Exception">There is no NASM at <see cref="Nasm"/>.</exception>
    private Process StartPreprocessor(string source, string system)
    {
        var arguments = new StringBuilder("-E -DARM64");
        arguments.Append(system == "win" ? " -DWINDOWS -DFREESTANDING" : system == "osx" ? " -DMACOS -DLIBC" : " -DLINUX -DFREESTANDING");
        foreach (string define in Defines ?? new string[0])
            arguments.Append(" -D").Append(define);
        foreach (string directory in (IncludeDirectories ?? new string[0]).Concat(new[] { Path.GetDirectoryName(source) }))
            arguments.Append(" -I ").Append(Quoted(directory.Replace('\\', '/').TrimEnd('/') + "/"));
        arguments.Append(" -p ").Append(Quoted(Prelude)).Append(" -o ").Append(Quoted(PreprocessedPath(source))).Append(' ').Append(Quoted(source));
        return Process.Start(new ProcessStartInfo(Nasm.Trim('"'), arguments.ToString())
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardError = true,
        });
    }

    /// <summary>Puts a path in quotes for a command line, with the slashes that every system's NASM takes.</summary>
    /// <param name="path">A path; none of ours has a quote in it.</param>
    /// <returns>The path between quotes.</returns>
    private static string Quoted(string path) => "\"" + path.Replace('\\', '/') + "\"";
}

/// <summary>
/// Something in a source has no translation. It always names the line, because the way out is to write that line
/// differently or to teach <see cref="Arm64Source"/> the case.
/// </summary>
internal sealed class UntranslatedException : Exception
{
    /// <summary>The source as NASM named it: the file itself, or one that it includes.</summary>
    public string File { get; }

    /// <summary>The line in <see cref="File"/>, from 1.</summary>
    public int Line { get; }

    /// <summary>Describes the problem.</summary>
    /// <param name="message">What is not possible, in terms of the source.</param>
    /// <param name="file">The source file.</param>
    /// <param name="line">The line in it.</param>
    public UntranslatedException(string message, string file, int line) : base(message)
    {
        File = file;
        Line = line;
    }
}

/// <summary>A label of the sources: a place in a section. Two of the same data section have a known distance.</summary>
internal sealed class Place
{
    /// <summary>The full name (<c>function.local</c> for a local one), null for <c>$</c>.</summary>
    public string Name;

    /// <summary>The section, or null when another file defines it.</summary>
    public string Section;

    /// <summary>Bytes from the section's start. Of code it is not known, and never needed.</summary>
    public long Offset;
}

/// <summary>
/// What an expression of a source comes to: a number, plus registers in an address, plus at most one place, less at most
/// one. A sum of these is all that an operand of either processor can hold.
/// </summary>
internal sealed class Linear
{
    /// <summary>The constant part.</summary>
    public long Number;

    /// <summary>The place that is added, or null.</summary>
    public Place Plus;

    /// <summary>The place that is subtracted, or null: only ever there on the way to a distance.</summary>
    public Place Minus;

    /// <summary>How often each register is added, by its x86-64 number; null when there is none.</summary>
    public Dictionary<int, long> Registers;

    /// <summary>True for a plain number, which is all that most operators can take.</summary>
    public bool IsNumber => Plus == null && Minus == null && Registers == null;
}

/// <summary>What an operand is.</summary>
internal enum OperandKind
{
    /// <summary>A general register, or a part of one.</summary>
    Register,

    /// <summary>An xmm register.</summary>
    Vector,

    /// <summary>A number.</summary>
    Immediate,

    /// <summary>A place in memory.</summary>
    Memory,

    /// <summary>The target of a jump or a call.</summary>
    Label,
}

/// <summary>One operand of an instruction. Which members count depends on <see cref="Kind"/>.</summary>
internal sealed class Operand
{
    /// <summary>What it is.</summary>
    public OperandKind Kind;

    /// <summary>Bytes: of the register, or as written before a memory operand (0 when nothing is).</summary>
    public int Size;

    /// <summary>The register's x86-64 number (rax 0, rcx 1, ... r15 15), or the xmm register's.</summary>
    public int Number;

    /// <summary>True for ah, ch, dh and bh: the second byte of the register.</summary>
    public bool High;

    /// <summary>The number, or what is added to a memory operand's registers and symbol.</summary>
    public long Value;

    /// <summary>The memory operand's first register, -1 for none.</summary>
    public int Base = -1;

    /// <summary>Its second one, -1 for none.</summary>
    public int Index = -1;

    /// <summary>How far <see cref="Index"/> is shifted to the left: 0 to 3.</summary>
    public int Shift;

    /// <summary>The label a memory operand is counted from, or the target; null for none.</summary>
    public string Symbol;

    /// <summary>Whether it is this very register, whole or in part.</summary>
    /// <param name="other">Another operand of the same instruction.</param>
    /// <returns>True when both are one general register.</returns>
    public bool IsSameRegister(Operand other) =>
        Kind == OperandKind.Register && other.Kind == OperandKind.Register && Number == other.Number && High == other.High;
}

/// <summary>What a line of code is.</summary>
internal enum NodeKind
{
    /// <summary>An instruction.</summary>
    Instruction,

    /// <summary>A label, local or not.</summary>
    Label,

    /// <summary>The start of a function that other files may call.</summary>
    Function,

    /// <summary>Its end.</summary>
    EndFunction,

    /// <summary>The address is rounded up here: before a loop, for speed alone.</summary>
    Align,
}

/// <summary>One line of code, with what is found out about it before anything is written.</summary>
internal sealed class Node
{
    /// <summary>What it is.</summary>
    public NodeKind Kind;

    /// <summary>The instruction with its prefix (<c>lock add</c>), or the full name of the label or function.</summary>
    public string Name;

    /// <summary>The operands as written, until all labels of the file are known.</summary>
    public List<string> Written;

    /// <summary>The operands.</summary>
    public List<Operand> Operands = new List<Operand>();

    /// <summary>The line as NASM gave it, for the comment beside the translation.</summary>
    public string Text;

    /// <summary>The label that local labels of this line belong to.</summary>
    public string Scope;

    /// <summary>Of a function: whether a shared library exports it. Of an alignment: the bytes.</summary>
    public int Detail;

    /// <summary>The source file, for messages.</summary>
    public string File;

    /// <summary>The line in it.</summary>
    public int Line;

    /// <summary>The routine whose frame is in place here; null when no way leads here.</summary>
    public Routine Routine;

    /// <summary>Bytes pushed since the routine began, before this instruction runs.</summary>
    public int Depth;

    /// <summary>What is still read after it: <see cref="Arm64Source"/>'s bits for flags and registers.</summary>
    public int After;

    /// <summary>What is read by it or after it.</summary>
    public int Before;
}

/// <summary>
/// Code that is entered by a call and left by a return: a function, or a part of one that has a label and is called by
/// it. Each has a frame of its own on ARM64, too.
/// </summary>
internal sealed class Routine
{
    /// <summary>The index of the line it begins with.</summary>
    public int Entry;

    /// <summary>True for a function, whose answer goes to x0 as well.</summary>
    public bool IsFunction;

    /// <summary>The most bytes it ever has on the stack.</summary>
    public int MaxDepth;

    /// <summary>True when it calls anything, so that x30, which holds its return address, must be kept.</summary>
    public bool Calls;

    /// <summary>
    /// True when it calls something while it has nothing on the stack: then it takes its frame when it is entered and not
    /// at the first push, because x30 has to be kept from the beginning.
    /// </summary>
    public bool FrameAtEntry;

    /// <summary>
    /// The flags and registers that it reads or writes anywhere, or that something it calls does. All others pass through a
    /// call of it as they are.
    /// </summary>
    public int Touches;

    /// <summary>What its callers in this file read after it returns, of what it touches.</summary>
    public int AfterReturn;

    /// <summary>
    /// Bytes of its frame on ARM64: room for the return address and for all it pushes, rounded up to 16; 0 when it needs
    /// none.
    /// </summary>
    public int Frame => MaxDepth == 0 && !FrameAtEntry ? 0 : (8 + MaxDepth + 15) & ~15;
}

/// <summary>
/// One source on its way from x86-64 to ARM64. Use it once: read, follow the code to learn how deep the stack is and
/// which flags are wanted at each line, then write.
/// </summary>
internal sealed class Arm64Source
{
    // ---- Registers -------------------------------------------------------------------------------------------------

    /// <summary>The x86-64 number of rsp, which only ever becomes sp.</summary>
    private const int Rsp = 4;

    /// <summary>The names of the registers by size, at their numbers.</summary>
    private static readonly Dictionary<int, string[]> RegisterNames = new Dictionary<int, string[]>
    {
        [8] = "rax rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15".Split(' '),
        [4] = "eax ecx edx ebx esp ebp esi edi r8d r9d r10d r11d r12d r13d r14d r15d".Split(' '),
        [2] = "ax cx dx bx sp bp si di r8w r9w r10w r11w r12w r13w r14w r15w".Split(' '),
        [1] = "al cl dl bl spl bpl sil dil r8b r9b r10b r11b r12b r13b r14b r15b".Split(' '),
    };

    /// <summary>The names of the second bytes, at their registers' numbers.</summary>
    private static readonly string[] HighNames = { "ah", "ch", "dh", "bh" };

    /// <summary>The ARM64 register for each x86-64 number; the head of this file says why these.</summary>
    private static readonly int[] ArmNumbers = { 8, 0, 1, 19, 31, 20, 21, 22, 2, 3, 4, 5, 23, 24, 25, 26 };

    // ---- What a line can still be waited for: the bits of Node.After -------------------------------------------------

    /// <summary>The carry flag: a borrow, a bit that fell out, or a routine's yes or no.</summary>
    private const int Carry = 1;

    /// <summary>The zero flag.</summary>
    private const int Zero = 2;

    /// <summary>The sign flag.</summary>
    private const int Sign = 4;

    /// <summary>The overflow flag.</summary>
    private const int Overflow = 8;

    /// <summary>All four.</summary>
    private const int Flags = Carry | Zero | Sign | Overflow;

    /// <summary>The bit of a register, by its x86-64 number.</summary>
    /// <param name="number">The number.</param>
    /// <returns>Its bit in <see cref="Node.After"/>.</returns>
    private static int RegisterBit(int number) => 16 << number;

    /// <summary>rcx, rdx, r8 and r9: what a call may read.</summary>
    private static readonly int Arguments = RegisterBit(1) | RegisterBit(2) | RegisterBit(8) | RegisterBit(9);

    /// <summary>rbx, rbp, rsi, rdi and r12 to r15: what a call keeps.</summary>
    private static readonly int Kept = RegisterBit(3) | RegisterBit(5) | RegisterBit(6) | RegisterBit(7) |
        RegisterBit(12) | RegisterBit(13) | RegisterBit(14) | RegisterBit(15);

    /// <summary>The flags that each condition reads, and what ARM64 calls it after a comparison.</summary>
    private static readonly Dictionary<string, KeyValuePair<int, string>> Conditions = new Dictionary<string, KeyValuePair<int, string>>
    {
        ["o"] = Condition(Overflow, "vs"), ["no"] = Condition(Overflow, "vc"),
        ["b"] = Condition(Carry, "lo"), ["c"] = Condition(Carry, "lo"), ["nae"] = Condition(Carry, "lo"),
        ["ae"] = Condition(Carry, "hs"), ["nc"] = Condition(Carry, "hs"), ["nb"] = Condition(Carry, "hs"),
        ["e"] = Condition(Zero, "eq"), ["z"] = Condition(Zero, "eq"),
        ["ne"] = Condition(Zero, "ne"), ["nz"] = Condition(Zero, "ne"),
        ["be"] = Condition(Carry | Zero, "ls"), ["na"] = Condition(Carry | Zero, "ls"),
        ["a"] = Condition(Carry | Zero, "hi"), ["nbe"] = Condition(Carry | Zero, "hi"),
        ["s"] = Condition(Sign, "mi"), ["ns"] = Condition(Sign, "pl"),
        ["l"] = Condition(Sign | Overflow, "lt"), ["ge"] = Condition(Sign | Overflow, "ge"),
        ["le"] = Condition(Zero | Sign | Overflow, "le"), ["g"] = Condition(Zero | Sign | Overflow, "gt"),
    };

    /// <summary>One entry of <see cref="Conditions"/>.</summary>
    /// <param name="flags">The flags it reads.</param>
    /// <param name="name">ARM64's name for it.</param>
    /// <returns>Both.</returns>
    private static KeyValuePair<int, string> Condition(int flags, string name) => new KeyValuePair<int, string>(flags, name);

    /// <summary>Functions that do not return, so that no way leads on behind a call of them.</summary>
    private static readonly HashSet<string> Final = new HashSet<string> { "sys_exit", "ExitProcess" };

    /// <summary>
    /// Functions that take no arguments. Any other call counts as reading rcx, rdx, r8 and r9, and what a call before it
    /// left in them would be an error: a new function without arguments shows by one, and then belongs here.
    /// </summary>
    private static readonly HashSet<string> WithoutArguments = new HashSet<string>
    {
        "now_ms", "next_number", "options_open", "cache_close", "session_end", "server_look", "sys_process_id", "sys_fork",
        "out_hold", "out_release", "out_start", "out_stop", "out_continue", "out_waiting", "out_finish", "heap_shrink", "trim",
    };

    // ---- The file --------------------------------------------------------------------------------------------------

    private readonly string path;                   // the source, for the head of the result and for messages
    private readonly string system;                 // win, linux or osx: the object format
    private readonly List<Node> nodes = new List<Node>();
    private readonly Dictionary<string, int> codeLabels = new Dictionary<string, int>();    // to indexes of nodes
    private readonly Dictionary<string, Place> places = new Dictionary<string, Place>();    // labels of data and code
    private readonly Dictionary<string, long> constants = new Dictionary<string, long>();   // equ, and members of structures
    private readonly HashSet<string> externals = new HashSet<string>();
    private readonly HashSet<string> globals = new HashSet<string>();
    private readonly Dictionary<string, int> imports = new Dictionary<string, int>();       // functions of the system: their arguments
    private readonly Dictionary<int, Routine> routines = new Dictionary<int, Routine>();    // by the index of their first line
    private readonly List<string> prototypes = new List<string>();

    // Data keeps its order within its section; it is written behind the code.
    private readonly List<string> sectionOrder = new List<string>();
    private readonly Dictionary<string, List<DataItem>> data = new Dictionary<string, List<DataItem>>();

    // Where reading stands.
    private string file;
    private int line;
    private string section = ".text";               // null while a structure is described
    private long offset;                            // in the section, or in the structure
    private readonly Dictionary<string, long> offsets = new Dictionary<string, long>();     // of the sections left before
    private string scope = "";                      // the label that local labels belong to

    // Where writing stands.
    private readonly StringBuilder output = new StringBuilder();
    private Node node;                              // the line being translated
    private string note;                            // its text, until it is beside an instruction
    private bool overflowIsUnequal;                 // the instruction before was a multiplication: its overflow is "ne"

    /// <summary>One line of data: a label, bytes, numbers, or room.</summary>
    private sealed class DataItem
    {
        /// <summary>The label that stands here, or null.</summary>
        public string Label;

        /// <summary>Bytes of one element.</summary>
        public int Size;

        /// <summary>The elements as written; null for a label and for room.</summary>
        public List<string> Written;

        /// <summary>How often the elements are repeated, or how many empty bytes there are.</summary>
        public long Count;

        /// <summary>The offset in the section.</summary>
        public long Offset;

        /// <summary>The label that local labels belong to.</summary>
        public string Scope;

        /// <summary>The source file, for messages.</summary>
        public string File;

        /// <summary>The line in it.</summary>
        public int Line;
    }

    /// <summary>Prepares the translation of one source.</summary>
    /// <param name="path">The source's path.</param>
    /// <param name="system">win, linux or osx.</param>
    public Arm64Source(string path, string system)
    {
        this.path = path;
        this.system = system;
        file = path;
    }

    /// <summary>Translates the source.</summary>
    /// <param name="lines">What NASM's preprocessor made of it.</param>
    /// <returns>The same program in GNU syntax for ARM64.</returns>
    /// <exception cref="UntranslatedException">A line has no translation, or a rule of this file's head is broken.</exception>
    public string Translate(string[] lines)
    {
        foreach (string text in lines)
            Read(text.Trim());
        foreach (Node each in nodes)
            ParseOperands(each);
        FindRoutines();
        FindWhatIsRead();
        CheckCalls();
        return Write();
    }

    /// <summary>The error for the line that reading or writing has reached.</summary>
    /// <param name="message">What is wrong with it.</param>
    /// <returns>The exception to throw.</returns>
    private UntranslatedException Untranslated(string message) =>
        node == null ? new UntranslatedException(message, file, line) : new UntranslatedException(node.Text + ": " + message, node.File, node.Line);

    // ---- Reading ---------------------------------------------------------------------------------------------------

    /// <summary>What a label looks like at the start of a line; macros make names that begin with <c>..@</c>.</summary>
    private static readonly Regex LabelPattern = new Regex(@"^([A-Za-z_.?][\w.?@$]*)\s*:\s*(.*)$");

    /// <summary>A constant: <c>name equ value</c>.</summary>
    private static readonly Regex EquPattern = new Regex(@"^([A-Za-z_.?][\w.?@$]*)\s+equ\s+(.*)$");

    /// <summary>NASM's note of where the following lines come from: <c>%line 12+1 json.asm</c>.</summary>
    private static readonly Regex LinePattern = new Regex(@"^%line (\d+)\+(\d+)(?: (.*))?$");

    private int lineStep = 1;                       // how far one line of the text moves on in the source

    /// <summary>Reads one line of the preprocessed text.</summary>
    /// <param name="text">The line without blanks around it.</param>
    /// <exception cref="UntranslatedException">It is nothing this file knows.</exception>
    private void Read(string text)
    {
        if (text.StartsWith("%", StringComparison.Ordinal))
        {
            Match where = LinePattern.Match(text);
            if (!where.Success)
                throw Untranslated("an unknown line of the preprocessor: " + text);
            line = int.Parse(where.Groups[1].Value, CultureInfo.InvariantCulture);
            lineStep = int.Parse(where.Groups[2].Value, CultureInfo.InvariantCulture);
            if (where.Groups[3].Success)
                file = Path.IsPathRooted(where.Groups[3].Value) ? where.Groups[3].Value
                    : Path.Combine(Path.GetDirectoryName(path) ?? "", where.Groups[3].Value);
            return;
        }

        if (text.Length > 0)
            ReadStatement(text);
        line += lineStep;
    }

    /// <summary>Reads one statement: a directive, a note of arm64.inc, a label, data or an instruction.</summary>
    /// <param name="text">The statement; not empty.</param>
    /// <exception cref="UntranslatedException">It is nothing this file knows.</exception>
    private void ReadStatement(string text)
    {
        if (text[0] == '[')
        {
            ReadDirective(text.Substring(1, text.Length - 2).Trim());
            return;
        }
        if (text[0] == '@')
        {
            ReadNote(text);
            return;
        }

        Match constant = EquPattern.Match(text);
        if (constant.Success)
        {
            constants[FullName(constant.Groups[1].Value, scope)] = Number(constant.Groups[2].Value, scope);
            return;
        }
        Match label = LabelPattern.Match(text);
        if (label.Success)
        {
            ReadLabel(label.Groups[1].Value);
            text = label.Groups[2].Value;
            if (text.Length == 0)
                return;
        }
        ReadData(text);
    }

    /// <summary>Reads a directive, which NASM writes in brackets once it has preprocessed.</summary>
    /// <param name="text">What is in the brackets.</param>
    /// <exception cref="UntranslatedException">It is none of those the sources use.</exception>
    private void ReadDirective(string text)
    {
        string[] words = text.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
        switch (words[0].ToLowerInvariant())
        {
            case "section":
                Leave();
                section = words[1] == ".rdata" ? ".rodata" : words[1];
                offsets.TryGetValue(section, out offset);
                if (section != ".text" && !data.ContainsKey(section))
                {
                    data[section] = new List<DataItem>();
                    sectionOrder.Add(section);
                }
                break;
            case "absolute":
                // The members of a structure: labels at offsets of nothing.
                Leave();
                section = null;
                offset = Number(text.Substring("absolute".Length), scope);
                break;
            case "extern":
                externals.Add(words[1]);
                break;
            case "global":
                globals.Add(words[1]);
                break;
            case "sectalign":
                int bytes = (int)Number(words[1], scope);
                if (section == ".text")
                    nodes.Add(NewNode(NodeKind.Align, null, null, bytes));
                else if (bytes > SectionAlignment)
                    throw Untranslated("no section begins at a multiple of " + bytes);
                break;
            case "default":
            case "warning":
                break;
            default:
                throw Untranslated("an unknown directive: " + text);
        }
    }

    /// <summary>What the start of every data section is a multiple of.</summary>
    private const int SectionAlignment = 16;

    /// <summary>Remembers how far the current section has come.</summary>
    private void Leave()
    {
        if (section != null)
            offsets[section] = offset;
    }

    /// <summary>Reads a line of arm64.inc's: what the SDK's macros would have done with it.</summary>
    /// <param name="text">The line, from its <c>@</c> on.</param>
    /// <exception cref="UntranslatedException">arm64.inc and this file do not agree.</exception>
    private void ReadNote(string text)
    {
        int space = text.IndexOf(' ');
        string rest = text.Substring(space + 1).Trim();
        List<string> parts = Split(rest);
        switch (text.Substring(1, space - 1))
        {
            case "function":
                scope = parts[1];
                AddCodeLabel(NewNode(NodeKind.Function, scope, null, parts[0] == "exported" ? 1 : 0));
                break;
            case "end":
                nodes.Add(NewNode(NodeKind.EndFunction, parts[0], null, 0));
                break;
            case "import":
                imports[parts[0]] = int.Parse(parts[1], CultureInfo.InvariantCulture);
                break;
            case "system":
                nodes.Add(NewNode(NodeKind.Instruction, "@system", parts, 0, text));
                break;
            case "proto":
                prototypes.Add(rest);
                break;
            default:
                throw Untranslated("an unknown note: " + text);
        }
    }

    /// <summary>Makes a line of code that knows where it came from.</summary>
    /// <param name="kind">What it is.</param>
    /// <param name="name">The instruction or the full name of the label.</param>
    /// <param name="written">The operands as written, or null.</param>
    /// <param name="detail">See <see cref="Node.Detail"/>.</param>
    /// <param name="text">The line itself, or null.</param>
    /// <returns>The new line, not added yet.</returns>
    private Node NewNode(NodeKind kind, string name, List<string> written, int detail, string text = null) =>
        new Node { Kind = kind, Name = name, Written = written, Detail = detail, Text = text, Scope = scope, File = file, Line = line };

    /// <summary>Adds a label or a function to the code, where jumps can find it.</summary>
    /// <param name="label">The line.</param>
    private void AddCodeLabel(Node label)
    {
        codeLabels.Add(label.Name, nodes.Count);
        places[label.Name] = new Place { Name = label.Name, Section = ".text" };
        nodes.Add(label);
    }

    /// <summary>Reads a label: of code, of data, or of a structure's member.</summary>
    /// <param name="name">The name as written.</param>
    private void ReadLabel(string name)
    {
        // As NASM has it: a name with a dot in front belongs to the last one without, and a macro's (..@) to nothing.
        if (name[0] != '.')
            scope = name;
        string full = FullName(name, scope);
        if (section == null)
            constants[full] = offset;
        else if (section == ".text")
            AddCodeLabel(NewNode(NodeKind.Label, full, null, 0));
        else
        {
            places[full] = new Place { Name = full, Section = section, Offset = offset };
            data[section].Add(new DataItem { Label = full, Offset = offset, Scope = scope, File = file, Line = line });
        }
    }

    /// <summary>The full name of a label.</summary>
    /// <param name="name">As written, perhaps with a dot in front.</param>
    /// <param name="within">The label that local ones belong to there.</param>
    /// <returns>A name that is the only one of its kind in the file.</returns>
    private static string FullName(string name, string within) =>
        name[0] == '.' && !name.StartsWith("..@", StringComparison.Ordinal) ? within + name : name;

    /// <summary>The bytes of one element of each data directive; the second half only takes room.</summary>
    private static readonly Dictionary<string, int> DataSizes = new Dictionary<string, int>
    {
        ["db"] = 1, ["dw"] = 2, ["dd"] = 4, ["dq"] = 8, ["resb"] = 1, ["resw"] = 2, ["resd"] = 4, ["resq"] = 8,
    };

    /// <summary>Reads data or room; anything else is an instruction.</summary>
    /// <param name="text">The statement behind its label.</param>
    /// <exception cref="UntranslatedException">Data stands among code, or in no section.</exception>
    private void ReadData(string text)
    {
        long times = 1;
        if (text.StartsWith("times ", StringComparison.Ordinal))
        {
            // Between functions NASM fills up to the next multiple with a count of its own; [sectalign] has said so already.
            if (section == ".text" && text.Contains("($-$$)"))
                return;
            int end = EndOfCount(text, 6);
            times = Number(text.Substring(6, end - 6), scope);
            text = text.Substring(end).Trim();
        }

        // NASM fills up data with nop as well, unless told otherwise.
        if (text == "nop" && section != null && section != ".text")
            text = "db 0";
        int space = text.IndexOf(' ');
        string word = space < 0 ? text : text.Substring(0, space);
        if (!DataSizes.TryGetValue(word, out int size))
        {
            ReadInstruction(text);
            return;
        }
        if (section == ".text")
            throw Untranslated("data among the code");

        string rest = text.Substring(space + 1).Trim();
        var item = new DataItem { Size = size, Count = times, Offset = offset, Scope = scope, File = file, Line = line };
        long bytes;
        if (word[0] == 'r')
        {
            bytes = item.Count = Number(rest, scope) * size;
            // Windows' locks and every atomic instruction need it, and nothing else would notice until one of them stops the
            // program: x86-64 does not mind.
            if (section != null && size == 8 && offset % 8 != 0)
                throw Untranslated("eight bytes that do not begin at a multiple of 8");
        }
        else
        {
            if (section == null)
                throw Untranslated("data in a structure");
            item.Written = Split(rest);
            bytes = times * item.Written.Sum(element => Bytes(element, size).LongCount());
        }
        if (section != null && bytes > 0)
            data[section].Add(item);
        offset += bytes;
    }

    /// <summary>Where the count of <c>times</c> ends: before the first blank outside of parentheses.</summary>
    /// <param name="text">The statement.</param>
    /// <param name="at">Where the count begins.</param>
    /// <returns>The index behind the count.</returns>
    private static int EndOfCount(string text, int at)
    {
        for (int depth = 0; at < text.Length; at++)
        {
            if (text[at] == '(') depth++;
            else if (text[at] == ')') depth--;
            else if (text[at] == ' ' && depth == 0) break;
        }
        return at;
    }

    /// <summary>Reads an instruction, with its prefix as part of its name.</summary>
    /// <param name="text">The instruction.</param>
    /// <exception cref="UntranslatedException">It stands outside of the code.</exception>
    private void ReadInstruction(string text)
    {
        if (section != ".text")
            throw Untranslated("an instruction outside of the code: " + text);
        string[] words = text.Split(new[] { ' ' }, 2);
        string name = words[0];
        string rest = words.Length > 1 ? words[1].Trim() : "";
        if (name == "lock" || name == "rep")
        {
            words = rest.Split(new[] { ' ' }, 2);
            name += " " + words[0];
            rest = words.Length > 1 ? words[1].Trim() : "";
        }
        nodes.Add(NewNode(NodeKind.Instruction, name, Split(rest), 0, text));
    }

    /// <summary>Splits operands at the commas that are in no quotes and no brackets.</summary>
    /// <param name="text">The operands.</param>
    /// <returns>Each without blanks around it; empty for an empty text.</returns>
    private static List<string> Split(string text)
    {
        var parts = new List<string>();
        int start = 0, depth = 0;
        for (int at = 0; at < text.Length; at++)
        {
            char current = text[at];
            if (current == '\'' || current == '"' || current == '`')
                at = text.IndexOf(current, at + 1);
            else if (current == '(' || current == '[')
                depth++;
            else if (current == ')' || current == ']')
                depth--;
            else if (current == ',' && depth == 0)
            {
                parts.Add(text.Substring(start, at - start).Trim());
                start = at + 1;
            }
        }
        if (text.Substring(start).Trim().Length > 0)
            parts.Add(text.Substring(start).Trim());
        return parts;
    }

    // ---- Expressions -----------------------------------------------------------------------------------------------

    private string expression;                      // what is being evaluated,
    private int at;                                 // how far,
    private string expressionScope;                 // and the label that its local names belong to

    /// <summary>Evaluates an expression that must come to a number.</summary>
    /// <param name="text">The expression.</param>
    /// <param name="within">The label that local names belong to.</param>
    /// <returns>The number.</returns>
    /// <exception cref="UntranslatedException">It has something in it that only the linker knows.</exception>
    private long Number(string text, string within)
    {
        Linear value = Evaluate(text, within);
        if (!value.IsNumber)
            throw Untranslated("not a number: " + text);
        return value.Number;
    }

    /// <summary>Evaluates an expression with NASM's operators and their order.</summary>
    /// <param name="text">The expression.</param>
    /// <param name="within">The label that local names belong to.</param>
    /// <returns>What it comes to.</returns>
    /// <exception cref="UntranslatedException">A name is unknown, or the sum is none that an operand can hold.</exception>
    private Linear Evaluate(string text, string within)
    {
        expression = text;
        at = 0;
        expressionScope = within;
        Linear value = Operators(0);
        if (Peek() != '\0')
            throw Untranslated("cannot read the expression " + text);
        return value;
    }

    /// <summary>The operators, from those that bind least to those that bind most.</summary>
    private static readonly string[][] Levels =
    {
        new[] { "|" }, new[] { "^" }, new[] { "&" }, new[] { "<<", ">>" }, new[] { "+", "-" }, new[] { "*", "/", "%" },
    };

    /// <summary>The next character that is no blank, 0 at the end; nothing is consumed but blanks.</summary>
    /// <returns>The character.</returns>
    private char Peek()
    {
        while (at < expression.Length && expression[at] == ' ')
            at++;
        return at < expression.Length ? expression[at] : '\0';
    }

    /// <summary>Evaluates operators of one level and all that bind more.</summary>
    /// <param name="level">The index in <see cref="Levels"/>.</param>
    /// <returns>What this part comes to.</returns>
    /// <exception cref="UntranslatedException">An operator got something that is no number.</exception>
    private Linear Operators(int level)
    {
        if (level == Levels.Length)
            return Unary();
        Linear left = Operators(level + 1);
        while (true)
        {
            Peek();
            string found = Levels[level].FirstOrDefault(each => string.CompareOrdinal(expression, at, each, 0, each.Length) == 0);
            if (found == null)
                return left;
            at += found.Length;
            left = Combine(found, left, Operators(level + 1));
        }
    }

    /// <summary>Evaluates a sign, or what has none.</summary>
    /// <returns>What it comes to.</returns>
    /// <exception cref="UntranslatedException">The sign stands before something that is no number.</exception>
    private Linear Unary()
    {
        switch (Peek())
        {
            case '-':
                at++;
                return Combine("-", new Linear(), Unary());
            case '+':
                at++;
                return Unary();
            case '~':
                at++;
                return Combine("^", new Linear { Number = -1 }, Unary());
            default:
                return Primary();
        }
    }

    /// <summary>Combines two parts of an expression.</summary>
    /// <param name="operation">The operator.</param>
    /// <param name="left">The part before it.</param>
    /// <param name="right">The part behind it.</param>
    /// <returns>What both come to.</returns>
    /// <exception cref="UntranslatedException">No operand can hold the result.</exception>
    private Linear Combine(string operation, Linear left, Linear right)
    {
        if (operation == "+" || operation == "-")
        {
            int sign = operation == "+" ? 1 : -1;
            Place plus = sign > 0 ? right.Plus : right.Minus, minus = sign > 0 ? right.Minus : right.Plus;
            var sum = new Linear { Number = left.Number + sign * right.Number, Plus = left.Plus ?? plus, Minus = left.Minus ?? minus };
            if (left.Plus != null && plus != null || left.Minus != null && minus != null)
                throw Untranslated("a sum of labels");
            // The distance of two places in one section of data is known here; within code only the assembler knows it.
            if (sum.Plus != null && sum.Minus != null && sum.Plus.Section == sum.Minus.Section && sum.Plus.Section != ".text" && sum.Plus.Section != null)
            {
                sum.Number += sum.Plus.Offset - sum.Minus.Offset;
                sum.Plus = sum.Minus = null;
            }
            foreach (KeyValuePair<int, long> register in left.Registers ?? new Dictionary<int, long>())
                AddRegister(sum, register.Key, register.Value);
            foreach (KeyValuePair<int, long> register in right.Registers ?? new Dictionary<int, long>())
                AddRegister(sum, register.Key, sign * register.Value);
            return sum;
        }

        if (operation == "*" && (left.Registers != null && right.IsNumber || right.Registers != null && left.IsNumber))
        {
            Linear scaled = left.Registers != null ? left : right;
            long factor = left.Registers != null ? right.Number : left.Number;
            var product = new Linear { Number = scaled.Number * factor };
            foreach (KeyValuePair<int, long> register in scaled.Registers)
                AddRegister(product, register.Key, register.Value * factor);
            return product;
        }

        if (!left.IsNumber || !right.IsNumber)
            throw Untranslated("cannot compute " + expression);
        long a = left.Number, b = right.Number;
        switch (operation)
        {
            case "|": return new Linear { Number = a | b };
            case "^": return new Linear { Number = a ^ b };
            case "&": return new Linear { Number = a & b };
            case "<<": return new Linear { Number = a << (int)b };
            // NASM's numbers have no sign here.
            case ">>": return new Linear { Number = (long)((ulong)a >> (int)b) };
            case "*": return new Linear { Number = a * b };
            case "/": return new Linear { Number = (long)((ulong)a / (ulong)b) };
            default: return new Linear { Number = (long)((ulong)a % (ulong)b) };
        }
    }

    /// <summary>Adds a register to a sum.</summary>
    /// <param name="sum">The sum.</param>
    /// <param name="number">The register's x86-64 number.</param>
    /// <param name="times">How often.</param>
    private static void AddRegister(Linear sum, int number, long times)
    {
        if (sum.Registers == null)
            sum.Registers = new Dictionary<int, long>();
        sum.Registers.TryGetValue(number, out long before);
        sum.Registers[number] = before + times;
    }

    /// <summary>Evaluates a number, a character, a name, or what is in parentheses.</summary>
    /// <returns>What it comes to.</returns>
    /// <exception cref="UntranslatedException">It is none of these, or the name is unknown.</exception>
    private Linear Primary()
    {
        char first = Peek();
        if (first == '(')
        {
            at++;
            Linear inner = Operators(0);
            if (Peek() != ')')
                throw Untranslated("a parenthesis is missing in " + expression);
            at++;
            return inner;
        }
        if (first == '\'' || first == '"')
        {
            // A character is its code; more of them are a number with the first in its lowest byte.
            int end = expression.IndexOf(first, at + 1);
            byte[] characters = Encoding.UTF8.GetBytes(expression.Substring(at + 1, end - at - 1));
            at = end + 1;
            long number = 0;
            for (int index = characters.Length - 1; index >= 0; index--)
                number = number << 8 | characters[index];
            return new Linear { Number = number };
        }

        int start = at;
        while (at < expression.Length && (char.IsLetterOrDigit(expression[at]) || "_.?@$".IndexOf(expression[at]) >= 0))
            at++;
        string word = expression.Substring(start, at - start);
        if (word.Length > 0 && char.IsDigit(word[0]))
            return new Linear { Number = ParseNumber(word) };
        if (word == "$" || word == "$$")
        {
            long here = word == "$" ? offset : 0;
            return section == null ? new Linear { Number = here } : new Linear { Plus = new Place { Section = section, Offset = here } };
        }
        if (word.Length == 0)
            throw Untranslated("cannot read the expression " + expression);

        int register = Array.IndexOf(RegisterNames[8], word);
        if (register >= 0)
        {
            var sum = new Linear();
            AddRegister(sum, register, 1);
            return sum;
        }
        string name = FullName(word, expressionScope);
        if (constants.TryGetValue(name, out long constant))
            return new Linear { Number = constant };
        if (places.TryGetValue(name, out Place place))
            return new Linear { Plus = place };
        if (externals.Contains(name) || imports.ContainsKey(name))
            return new Linear { Plus = new Place { Name = name } };
        throw Untranslated("an unknown name: " + word);
    }

    /// <summary>Reads a number as NASM writes them here: decimal, 0x, 0o or 0b.</summary>
    /// <param name="word">The digits with their prefix.</param>
    /// <returns>The number; a hexadecimal one of 16 digits is the same bits.</returns>
    /// <exception cref="UntranslatedException">It is no number.</exception>
    private long ParseNumber(string word)
    {
        try
        {
            string digits = word.Replace("_", "");
            string prefix = digits.Length > 2 ? digits.Substring(0, 2).ToLowerInvariant() : "";
            return prefix == "0x" ? Convert.ToInt64(digits.Substring(2), 16)
                : prefix == "0o" ? Convert.ToInt64(digits.Substring(2), 8)
                : prefix == "0b" ? Convert.ToInt64(digits.Substring(2), 2)
                : long.Parse(digits, CultureInfo.InvariantCulture);
        }
        catch (Exception problem) when (problem is FormatException || problem is OverflowException)
        {
            throw Untranslated("no number: " + word);
        }
    }

    // ---- Operands --------------------------------------------------------------------------------------------------

    /// <summary>The words that say how many bytes a memory operand has.</summary>
    private static readonly Dictionary<string, int> SizeWords = new Dictionary<string, int>
    {
        ["byte"] = 1, ["word"] = 2, ["dword"] = 4, ["qword"] = 8, ["oword"] = 16,
    };

    /// <summary>Parses the operands of a line, once every label of the file is known.</summary>
    /// <param name="each">The line.</param>
    /// <exception cref="UntranslatedException">An operand is none that ARM64 has a counterpart for.</exception>
    private void ParseOperands(Node each)
    {
        if (each.Written == null)
            return;
        node = each;
        bool branches = each.Name == "call" || each.Name[0] == 'j';
        foreach (string written in each.Written)
            each.Operands.Add(ParseOperand(written, each.Scope, branches));
        node = null;
    }

    /// <summary>Parses one operand.</summary>
    /// <param name="text">The operand.</param>
    /// <param name="within">The label that local names belong to.</param>
    /// <param name="branches">True for a jump or a call: a name is then where it goes.</param>
    /// <returns>The operand.</returns>
    /// <exception cref="UntranslatedException">It is none that ARM64 has a counterpart for.</exception>
    private Operand ParseOperand(string text, string within, bool branches)
    {
        int size = 0;
        int space = text.IndexOf(' ');
        if (space > 0 && SizeWords.TryGetValue(text.Substring(0, space), out int stated))
        {
            size = stated;
            text = text.Substring(space + 1).Trim();
        }

        if (text[0] == '[')
            return ParseMemory(Evaluate(text.Substring(1, text.Length - 2), within), size);
        foreach (KeyValuePair<int, string[]> names in RegisterNames)
            if (Array.IndexOf(names.Value, text) is int number && number >= 0)
                return new Operand { Kind = OperandKind.Register, Size = names.Key, Number = number };
        if (Array.IndexOf(HighNames, text) is int high && high >= 0)
            return new Operand { Kind = OperandKind.Register, Size = 1, Number = high, High = true };
        if (text.StartsWith("xmm", StringComparison.Ordinal))
        {
            int vector = int.Parse(text.Substring(3), CultureInfo.InvariantCulture);
            if (vector > 5)
                throw Untranslated("the called function would have to keep " + text + ", and ARM64 keeps only half of it");
            return new Operand { Kind = OperandKind.Vector, Size = 16, Number = vector };
        }

        Linear value = Evaluate(text, within);
        if (value.IsNumber)
            return new Operand { Kind = OperandKind.Immediate, Value = value.Number };
        if (branches && value.Plus?.Name != null && value.Minus == null && value.Registers == null && value.Number == 0)
            return new Operand { Kind = OperandKind.Label, Symbol = value.Plus.Name };
        throw Untranslated("cannot use the operand " + text);
    }

    /// <summary>Turns an address into a base, an index and a distance.</summary>
    /// <param name="address">The sum in the brackets.</param>
    /// <param name="size">The stated bytes, or 0.</param>
    /// <returns>The operand.</returns>
    /// <exception cref="UntranslatedException">x86-64 could not hold it either.</exception>
    private Operand ParseMemory(Linear address, int size)
    {
        var operand = new Operand { Kind = OperandKind.Memory, Size = size, Value = address.Number, Symbol = address.Plus?.Name };
        if (address.Minus != null)
            throw Untranslated("a distance as an address");
        if (address.Registers == null)
            return operand;

        // The one that is scaled is the index. Of two that are not, rsp can only be the base.
        var registers = address.Registers.OrderBy(each => each.Value).ThenByDescending(each => each.Key == Rsp).ToList();
        foreach (KeyValuePair<int, long> register in registers)
        {
            int shift = Array.IndexOf(new long[] { 1, 2, 4, 8 }, register.Value);
            if (shift == 0 && operand.Base < 0)
                operand.Base = register.Key;
            else if (shift < 0 && registers.Count == 1 && Array.IndexOf(new long[] { 3, 5, 9 }, register.Value) is int both && both >= 0)
            {
                // Three, five or nine times: itself, and itself shifted.
                operand.Base = operand.Index = register.Key;
                operand.Shift = both + 1;
            }
            else if (shift >= 0 && operand.Index < 0)
            {
                operand.Index = register.Key;
                operand.Shift = shift;
            }
            else
                throw Untranslated("no address of an instruction");
        }
        if (operand.Symbol != null && operand.Base >= 0)
            throw Untranslated("a label and a register in one address, which Linux and macOS refuse as well");
        return operand;
    }

    // ---- Following the code ----------------------------------------------------------------------------------------

    /// <summary>
    /// Finds the routines and walks all ways through each, so that every line knows its routine and how much is on the
    /// stack there.
    /// </summary>
    /// <exception cref="UntranslatedException">Two ways to one line disagree about the stack.</exception>
    private void FindRoutines()
    {
        for (int index = 0; index < nodes.Count; index++)
        {
            Node each = nodes[index];
            if (each.Kind == NodeKind.Function || each.Kind == NodeKind.Label && each.Name.IndexOf('.') < 0)
                AddRoutine(index, each.Kind == NodeKind.Function);
            else if (each.Kind == NodeKind.Instruction)
                foreach (Operand operand in each.Operands)
                    // What is called by its label is a routine, and so is what something gets the address of.
                    if (operand.Symbol != null && codeLabels.TryGetValue(operand.Symbol, out int target) && each.Name[0] != 'j')
                        AddRoutine(target, false);
        }
        foreach (Routine routine in routines.Values.ToList())
            Walk(routine);
        node = nodes.FirstOrDefault(each => each.Kind == NodeKind.Instruction && each.Routine == null);
        if (node != null)
            throw Untranslated("no way leads here");
    }

    /// <summary>Notes that a routine begins at a line, unless it is known already.</summary>
    /// <param name="index">The index of the line.</param>
    /// <param name="isFunction">Whether it is a function.</param>
    private void AddRoutine(int index, bool isFunction)
    {
        if (!routines.ContainsKey(index))
            routines.Add(index, new Routine { Entry = index, IsFunction = isFunction || nodes[index].Kind == NodeKind.Function });
    }

    /// <summary>Walks every way through a routine from its first line on.</summary>
    /// <param name="routine">The routine.</param>
    /// <exception cref="UntranslatedException">The stack is not what it must be somewhere.</exception>
    private void Walk(Routine routine)
    {
        var pending = new Stack<KeyValuePair<int, int>>();
        pending.Push(new KeyValuePair<int, int>(routine.Entry, 0));
        bool entered = false;
        while (pending.Count > 0)
        {
            int index = pending.Peek().Key, depth = pending.Pop().Value;
            for (; index < nodes.Count; index++)
            {
                node = nodes[index];
                if (entered && routines.TryGetValue(index, out _))
                {
                    // Into another routine, or back to the start of this one: the same as a call followed by a return.
                    if (depth != 0)
                        throw Untranslated("reached with " + depth + " bytes on the stack, and it is called as well");
                    break;
                }
                entered = true;
                if (node.Routine != null)
                {
                    if (node.Routine != routine || node.Depth != depth)
                        throw Untranslated("reached with " + node.Depth + " and with " + depth + " bytes on the stack");
                    break;
                }
                node.Routine = routine;
                node.Depth = depth;
                if (node.Kind == NodeKind.EndFunction)
                    throw Untranslated("the code runs on into what comes next");
                if (node.Kind != NodeKind.Instruction)
                    continue;

                depth += DepthChange(node);
                if (depth < 0)
                    throw Untranslated("takes more off the stack than the routine put there");
                routine.MaxDepth = Math.Max(routine.MaxDepth, depth);
                if (node.Name == "call" || node.Name == "@system")
                {
                    routine.Calls = true;
                    routine.FrameAtEntry |= depth == 0;
                    if (Final.Contains(node.Operands[0].Symbol ?? ""))
                        break;
                }
                else if (node.Name == "ret")
                {
                    if (depth != 0)
                        throw Untranslated("returns with " + depth + " bytes on the stack");
                    break;
                }
                else if (node.Name[0] == 'j')
                {
                    bool always = node.Name == "jmp";
                    if (codeLabels.TryGetValue(node.Operands[0].Symbol ?? "", out int target))
                        pending.Push(new KeyValuePair<int, int>(target, depth));
                    else if (!always || depth != 0)
                        throw Untranslated("cannot leave the routine this way");
                    if (always)
                        break;
                }
            }
        }
        node = null;
    }

    /// <summary>How an instruction moves rsp.</summary>
    /// <param name="each">The instruction.</param>
    /// <returns>Bytes that are on the stack afterwards and were not before; negative when it takes some off.</returns>
    /// <exception cref="UntranslatedException">It moves rsp by an amount that is not known here.</exception>
    private int DepthChange(Node each)
    {
        if (each.Name == "push")
            return 8;
        if (each.Name == "pop")
            return -8;
        if (each.Operands.Count == 0 || each.Operands[0].Kind != OperandKind.Register || each.Operands[0].Number != Rsp)
            return 0;
        if (each.Name != "sub" && each.Name != "add" || each.Operands[1].Kind != OperandKind.Immediate)
            throw Untranslated("cannot follow rsp");
        return (int)(each.Name == "sub" ? each.Operands[1].Value : -each.Operands[1].Value);
    }

    /// <summary>
    /// Follows the code backwards until every line knows which flags and registers are still read behind it. Where a flag
    /// goes unread, the shorter ARM64 instruction does, which leaves the flags alone.
    /// </summary>
    private void FindWhatIsRead()
    {
        for (bool changed = true; changed;)
        {
            changed = false;
            foreach (Node each in nodes.Where(each => each.Kind == NodeKind.Instruction))
            {
                int touches = each.Routine.Touches | Touched(each);
                changed |= touches != each.Routine.Touches;
                each.Routine.Touches = touches;
            }
        }
        for (bool changed = true; changed;)
        {
            changed = false;
            for (int index = nodes.Count - 1; index >= 0; index--)
            {
                Node each = nodes[index];
                if (each.Routine == null)
                    continue;
                node = each;
                each.After = After(index, ref changed);
                int before = Before(each, ref changed);
                changed |= before != each.Before;
                each.Before = before;
            }
        }
        node = null;
    }

    /// <summary>The flags and registers that one instruction may read or write, what it calls or goes on to included.</summary>
    /// <param name="each">The instruction.</param>
    /// <returns>Their bits; more of them each time, until every routine is done.</returns>
    private int Touched(Node each)
    {
        bool local = codeLabels.TryGetValue(each.Operands.Count > 0 ? each.Operands[0].Symbol ?? "" : "", out int target);
        if (each.Name == "call" || each.Name == "@system" || each.Name[0] == 'j')
        {
            int own = each.Name[0] == 'j' ? FlagsRead(each.Name) : 0;
            if (local)
                return own | (routines.TryGetValue(target, out Routine to) ? to.Touches : 0);
            return ~Kept;
        }
        Effects(each, out int reads, out int writes);
        // What stands in front of another routine without a jump runs on into it.
        bool runsOn = each.Name != "ret" && routines.TryGetValue(nodes.IndexOf(each) + 1, out _);
        return reads | writes | (runsOn ? routines[nodes.IndexOf(each) + 1].Touches : 0) |
            (each.Operands.Count > 0 && each.Operands[0].Kind == OperandKind.Register ? RegisterBit(each.Operands[0].Number) : 0);
    }

    /// <summary>What is read behind a line, on any way from there.</summary>
    /// <param name="index">The index of the line.</param>
    /// <param name="changed">Set when a routine it ends in learns something new.</param>
    /// <returns>The bits of what is read.</returns>
    private int After(int index, ref bool changed)
    {
        Node each = nodes[index];
        if (each.Kind == NodeKind.EndFunction || each.Name == "call" && Final.Contains(each.Operands[0].Symbol ?? ""))
            return 0;
        if (each.Name == "ret")
            return each.Routine.AfterReturn;
        int after = 0;
        if (each.Kind == NodeKind.Instruction && each.Name[0] == 'j')
        {
            // A jump to another function takes its arguments along.
            if (!codeLabels.TryGetValue(each.Operands[0].Symbol, out int target))
                return Arguments;
            after = nodes[target].Before;
            changed |= PassOn(each.Routine, target);
            if (each.Name == "jmp")
                return after;
        }
        changed |= PassOn(each.Routine, index + 1);
        return after | nodes[index + 1].Before;
    }

    /// <summary>Tells a routine that another one ends by going there: whoever reads what the first leaves reads its.</summary>
    /// <param name="from">The routine that is left.</param>
    /// <param name="target">The index of the line that is reached; often in the same routine, and then nothing is to tell.</param>
    /// <returns>True when that was new.</returns>
    private bool PassOn(Routine from, int target)
    {
        if (!routines.TryGetValue(target, out Routine to) || (from.AfterReturn & ~to.AfterReturn) == 0)
            return false;
        to.AfterReturn |= from.AfterReturn;
        return true;
    }

    /// <summary>What is read by a line or behind it.</summary>
    /// <param name="each">The line, whose <see cref="Node.After"/> is up to date.</param>
    /// <param name="changed">Set when a routine it calls learns something new.</param>
    /// <returns>The bits of what is read.</returns>
    private int Before(Node each, ref bool changed)
    {
        if (each.Kind != NodeKind.Instruction)
            return each.After;
        if (each.Name == "call" && codeLabels.TryGetValue(each.Operands[0].Symbol ?? "", out int target))
        {
            // What its caller reads afterwards, the routine must leave behind, or not touch.
            Routine called = routines[target];
            int left = each.After & called.Touches;
            changed |= (left & ~called.AfterReturn) != 0;
            called.AfterReturn |= left;
            return nodes[target].Before | each.After & ~called.Touches;
        }
        if (each.Name == "@system")
            return Arguments | each.After & Kept | RegisterBit(each.Operands[0].Number);
        if (each.Name == "call")
        {
            string name = each.Operands[0].Symbol ?? "";
            return (WithoutArguments.Contains(name) || imports.TryGetValue(name, out int count) && count == 0 ? 0 : Arguments) | each.After & Kept;
        }

        Effects(each, out int reads, out int writes);
        return each.After & ~writes | reads;
    }

    /// <summary>What an instruction reads and what it replaces.</summary>
    /// <param name="each">The instruction; no jump target or call matters here.</param>
    /// <param name="reads">The flags and registers it reads.</param>
    /// <param name="writes">Those that hold nothing of their old value afterwards.</param>
    private void Effects(Node each, out int reads, out int writes)
    {
        reads = writes = 0;
        List<Operand> operands = each.Operands;
        foreach (Operand operand in operands.Where(operand => operand.Kind == OperandKind.Memory))
            reads |= (operand.Base >= 0 ? RegisterBit(operand.Base) : 0) | (operand.Index >= 0 ? RegisterBit(operand.Index) : 0);
        for (int index = 1; index < operands.Count; index++)
            if (operands[index].Kind == OperandKind.Register)
                reads |= RegisterBit(operands[index].Number);

        // The first operand: only read, only written, or both. Writing a part of a register keeps the rest of it.
        int first = operands.Count > 0 && operands[0].Kind == OperandKind.Register ? RegisterBit(operands[0].Number) : 0;
        bool whole = first != 0 && operands[0].Size >= 4;
        bool clears = operands.Count == 2 && operands[0].IsSameRegister(operands[1]) &&
            (each.Name == "xor" || each.Name == "sub" || each.Name == "sbb");
        switch (each.Name)
        {
            case "cmp": case "test": case "bt": case "push":
                reads |= first;
                break;
            case "mov": case "lea": case "movzx": case "movsxd": case "pop": case "bsf": case "pmovmskb":
                if (whole) writes |= first; else reads |= first;
                break;
            case "imul" when operands.Count == 3:
                writes |= first;
                break;
            case "mul":
                reads |= first | RegisterBit(0);
                writes |= RegisterBit(0) | RegisterBit(2);
                break;
            case "div":
                reads |= first | RegisterBit(0) | RegisterBit(2);
                writes |= RegisterBit(0) | RegisterBit(2);
                break;
            case "rep movsb":
                reads |= RegisterBit(1) | RegisterBit(6) | RegisterBit(7);
                break;
            case "rep stosb": case "rep stosw":
                reads |= RegisterBit(0) | RegisterBit(1) | RegisterBit(7);
                break;
            case "stosb": case "stosw":
                reads |= RegisterBit(0) | RegisterBit(7);
                break;
            default:
                if (clears) reads &= ~first; else reads |= first;
                if (whole) writes |= first;
                break;
        }

        reads |= FlagsRead(each.Name);
        writes |= FlagsWritten(each.Name);
    }

    /// <summary>The flags an instruction reads.</summary>
    /// <param name="name">The instruction.</param>
    /// <returns>Their bits.</returns>
    private static int FlagsRead(string name)
    {
        if (name == "adc" || name == "sbb")
            return Carry;
        return ConditionOf(name) is string condition ? Conditions[condition].Key : 0;
    }

    /// <summary>The condition in the name of an instruction.</summary>
    /// <param name="name">The instruction, such as <c>jnz</c>, <c>cmovb</c> or <c>sete</c>.</param>
    /// <returns>The condition as x86-64 writes it, or null when it has none.</returns>
    private static string ConditionOf(string name)
    {
        string condition = name.StartsWith("cmov", StringComparison.Ordinal) ? name.Substring(4)
            : name.StartsWith("set", StringComparison.Ordinal) ? name.Substring(3)
            : name[0] == 'j' && name != "jmp" ? name.Substring(1) : null;
        return condition != null && Conditions.ContainsKey(condition) ? condition : null;
    }

    /// <summary>
    /// The flags that hold nothing of their old value after an instruction, those that x86-64 leaves undefined included: no
    /// source reads them.
    /// </summary>
    /// <param name="name">The instruction.</param>
    /// <returns>Their bits.</returns>
    private static int FlagsWritten(string name)
    {
        switch (name)
        {
            case "add": case "sub": case "adc": case "sbb": case "cmp": case "test": case "and": case "or": case "xor":
            case "neg": case "shl": case "shr": case "mul": case "imul": case "div": case "bsf": case "lock add": case "lock xadd":
                return Flags;
            case "inc": case "dec":
                return Zero | Sign | Overflow;
            case "rol": case "ror":
                return Carry | Overflow;
            case "stc": case "clc": case "bt": case "bts": case "btr":
                return Carry;
            default:
                return 0;
        }
    }

    /// <summary>
    /// Checks what no single line can: that nothing is read after a call which the call does not leave behind, and that a
    /// routine which reaches into its caller's frame finds it where it looks.
    /// </summary>
    /// <exception cref="UntranslatedException">One of these does not hold.</exception>
    private void CheckCalls()
    {
        var reaching = new HashSet<Routine>(nodes
            .Where(each => each.Operands.Any(operand => operand.Kind == OperandKind.Memory && operand.Base == Rsp &&
                operand.Value >= each.Depth + 8))
            .Select(each => each.Routine));
        foreach (Node each in nodes.Where(each => each.Name == "call" || each.Name == "@system"))
        {
            node = each;
            bool local = codeLabels.TryGetValue(each.Operands[0].Symbol ?? "", out int target);
            if ((!local || routines[target].IsFunction) && (each.After & RegisterBit(1)) != 0)
                throw Untranslated("rcx is read afterwards, and the answer has taken its register (or a call behind it has no arguments: see WithoutArguments)");
            if (!local && (each.After & Flags) != 0)
                throw Untranslated("a flag is read afterwards, and only this file's own routines leave flags behind");
            // Counted from rsp, a caller's frame lies where it does on x86-64 only while no rounding is between them.
            if (local && reaching.Contains(routines[target]) && each.Routine.Frame != 8 + each.Depth)
                throw Untranslated("the routine reaches into this frame, and rsp is no multiple of 16 here");
        }
        node = null;
    }

    // ---- Writing ---------------------------------------------------------------------------------------------------

    /// <summary>Writes the translation: the code first, then each section of data.</summary>
    /// <returns>The text of the .s file.</returns>
    /// <exception cref="UntranslatedException">A line has no translation.</exception>
    private string Write()
    {
        string source = Path.GetFileName(path);
        output.Append("// ").Append(Path.GetFileNameWithoutExtension(path)).Append(".s - ").Append(source)
            .Append(" for ARM64. tools/Arm64.cs wrote it while the project was built:\n// change ").Append(source)
            .Append(", not this file. Beside each instruction is what it was.\n");
        foreach (string prototype in prototypes)
            output.Append("\nPROTO ").Append(prototype);
        output.Append("\n.text\n");
        foreach (Node each in nodes)
        {
            node = each;
            WriteNode(each);
        }
        node = null;
        foreach (string name in sectionOrder.Where(name => data[name].Count > 0))
            WriteSection(name);
        return output.ToString();
    }

    /// <summary>Writes one line of code.</summary>
    /// <param name="each">The line.</param>
    /// <exception cref="UntranslatedException">It has no translation.</exception>
    private void WriteNode(Node each)
    {
        switch (each.Kind)
        {
            case NodeKind.Function:
                output.Append('\n').Append(each.Detail != 0 ? "FUNCTION " : "HIDDEN_FUNCTION ").Append(each.Name).Append('\n');
                overflowIsUnequal = false;
                break;
            case NodeKind.EndFunction:
                output.Append("ENDFUNCTION ").Append(each.Name).Append('\n');
                return;
            case NodeKind.Label:
                output.Append(CodeLabel(each.Name)).Append(":\n");
                overflowIsUnequal = false;
                break;
            case NodeKind.Align:
                output.Append("    .p2align ").Append(Math.Max(2, Log2(each.Detail))).Append('\n');
                return;
            default:
                note = each.Text;
                bool multiplied = overflowIsUnequal;
                overflowIsUnequal = false;
                WriteInstruction(each, multiplied);
                if (note != null)
                {
                    // It took no instruction; still say what stood here.
                    output.Append("                                            // ").Append(note).Append('\n');
                    note = null;
                }
                RunOn(each);
                return;
        }

        if (routines.TryGetValue(codeLabels[each.Name], out Routine routine) && routine.FrameAtEntry)
            TakeFrame(routine);
    }

    /// <summary>
    /// Ends the routine in front of another one that it runs on into, as a jump there would.
    /// </summary>
    /// <param name="each">The line that was just written.</param>
    /// <exception cref="UntranslatedException">The other one would leave its answer where this one's callers do not look.</exception>
    private void RunOn(Node each)
    {
        bool goesOn = each.Name != "jmp" && each.Name != "ret" && !(each.Name == "call" && Final.Contains(each.Operands[0].Symbol ?? ""));
        if (!goesOn || !routines.TryGetValue(nodes.IndexOf(each) + 1, out Routine next))
            return;
        if (each.Routine.IsFunction && !next.IsFunction)
            throw Untranslated("runs on into a routine that is called as well: call it, and return");
        if (each.Routine.FrameAtEntry)
            LeaveFrame(each.Routine);
    }

    /// <summary>Writes one ARM64 instruction, the first of a line with the original beside it.</summary>
    /// <param name="operation">The instruction.</param>
    /// <param name="operands">Its operands, or null.</param>
    private void Put(string operation, string operands = null)
    {
        string text = "    " + (operands == null ? operation : operation.PadRight(8) + operands);
        output.Append(note == null ? text : text.PadRight(43) + " // " + note).Append('\n');
        note = null;
    }

    /// <summary>The name of an ARM64 register for a number of bytes: x for eight, w for less.</summary>
    /// <param name="arm">The ARM64 number.</param>
    /// <param name="size">The bytes.</param>
    /// <returns>The name.</returns>
    private static string Arm(int arm, int size) => (size == 8 ? "x" : "w") + arm;

    /// <summary>The ARM64 name of an x86-64 register.</summary>
    /// <param name="number">The x86-64 number.</param>
    /// <param name="size">The bytes that are used.</param>
    /// <returns>The name.</returns>
    /// <exception cref="UntranslatedException">It is rsp, which has no counterpart outside of an address.</exception>
    private string Register(int number, int size)
    {
        if (number == Rsp)
            throw Untranslated("rsp can only be moved by a number and used in an address");
        return Arm(ArmNumbers[number], size);
    }

    /// <summary>The name of the zero register for a number of bytes.</summary>
    /// <param name="size">The bytes.</param>
    /// <returns>xzr or wzr.</returns>
    private static string ZeroRegister(int size) => size == 8 ? "xzr" : "wzr";

    /// <summary>The name of a label of code as this object format wants it: a local one stays out of the symbol table.</summary>
    /// <param name="name">The full name.</param>
    /// <returns>The name in the .s file.</returns>
    private string CodeLabel(string name)
    {
        if (name.IndexOf('.') < 0)
            return Symbol(name);
        string plain = name.StartsWith("..@", StringComparison.Ordinal) ? "macro" + name.Substring(3) : name;
        return (system == "osx" ? "L" : ".L") + plain;
    }

    /// <summary>The name of a function or of data as this object format wants it.</summary>
    /// <param name="name">The name in the sources.</param>
    /// <returns>The name in the .s file: macOS puts an underscore before every one.</returns>
    private string Symbol(string name) => system == "osx" ? "_" + name : name;

    /// <summary>The power of two that a number is.</summary>
    /// <param name="value">The number.</param>
    /// <returns>The exponent.</returns>
    private static int Log2(long value)
    {
        int power = 0;
        while (1L << power < value)
            power++;
        return power;
    }

    // ---- Stack frames ----------------------------------------------------------------------------------------------

    /// <summary>
    /// How far sp is below rsp: added to what a source counts from rsp, it counts from sp. The return address, which call
    /// puts on the stack of x86-64, has its eight bytes at the top of the frame here, too, and x30 is kept in them.
    /// </summary>
    /// <param name="depth">The bytes on the stack.</param>
    /// <returns>The bytes to add.</returns>
    private int FrameShift(int depth) => (HasFrame(depth) ? node.Routine.Frame : 0) - 8 - depth;

    /// <summary>Whether the routine's frame is in place.</summary>
    /// <param name="depth">The bytes on the stack.</param>
    /// <returns>True from the first push to the last pop, or all the time when it is taken at the entry.</returns>
    private bool HasFrame(int depth) => node.Routine.FrameAtEntry || depth > 0;

    /// <summary>Takes a routine's frame from the stack, and keeps the return address in it.</summary>
    /// <param name="routine">The routine.</param>
    private void TakeFrame(Routine routine)
    {
        AddNumber("sp", "sp", -routine.Frame);
        if (routine.Calls)
            Put("str", "x30, [sp, #" + (routine.Frame - 8) + "]");
    }

    /// <summary>Gives a routine's frame back.</summary>
    /// <param name="routine">The routine.</param>
    private void LeaveFrame(Routine routine)
    {
        if (routine.Calls)
            Put("ldr", "x30, [sp, #" + (routine.Frame - 8) + "]");
        AddNumber("sp", "sp", routine.Frame);
    }

    /// <summary>
    /// Writes a move of rsp. sp itself moves only with the first bytes that are put on the stack and with the last ones
    /// that are taken off.
    /// </summary>
    /// <param name="each">push, pop, or add or sub with rsp.</param>
    private void WriteStackMove(Node each)
    {
        int after = each.Depth + DepthChange(each);
        if (!HasFrame(each.Depth) && after > 0)
            TakeFrame(each.Routine);
        if (each.Name == "push")
            Put("str", Register(each.Operands[0].Number, 8) + ", [sp, #" + (each.Routine.Frame - 8 - after) + "]");
        else if (each.Name == "pop")
            Put("ldr", Register(each.Operands[0].Number, 8) + ", [sp, #" + (each.Routine.Frame - 8 - each.Depth) + "]");
        if (HasFrame(each.Depth) && !HasFrame(after))
            LeaveFrame(each.Routine);
    }

    // ---- Numbers and addresses -------------------------------------------------------------------------------------

    /// <summary>Adds a number to a register without touching the flags.</summary>
    /// <param name="to">The register for the sum.</param>
    /// <param name="from">The register to add to; both may be sp.</param>
    /// <param name="number">The number, of either sign.</param>
    private void AddNumber(string to, string from, long number)
    {
        string operation = number < 0 ? "sub" : "add";
        long size = Math.Abs(number);
        if (size >> 24 != 0)
        {
            LoadNumber("x17", 8, number);
            Put("add", to + ", " + from + ", x17");
            return;
        }
        if (size >= 4096)
        {
            Put(operation, to + ", " + from + ", #" + (size >> 12) + ", lsl #12");
            from = to;
            size &= 4095;
            if (size == 0)
                return;
        }
        if (size != 0)
            Put(operation, to + ", " + from + ", #" + size);
        else if (to != from)
            Put("mov", to + ", " + from);
    }

    /// <summary>Puts a number in a register in as few instructions as it takes.</summary>
    /// <param name="register">The register.</param>
    /// <param name="size">Its bytes: 8, or less for the lower half, which clears the upper one.</param>
    /// <param name="number">The number.</param>
    private void LoadNumber(string register, int size, long number)
    {
        ulong bits = size == 8 ? (ulong)number : (uint)number;
        // Half a register is enough for what has no upper half: writing it clears that.
        if (size == 8 && bits <= uint.MaxValue && register[0] == 'x')
        {
            size = 4;
            register = "w" + register.Substring(1);
        }
        int parts = size == 8 ? 4 : 2;
        int zeros = 0, ones = 0;
        for (int part = 0; part < parts; part++)
        {
            ulong value = bits >> 16 * part & 0xFFFF;
            if (value == 0) zeros++;
            if (value == 0xFFFF) ones++;
        }
        if (zeros >= parts - 1 || ones >= parts - 1 || IsLogicalNumber(bits, size))
        {
            Put("mov", register + ", #" + (size == 8 ? ((long)bits).ToString(CultureInfo.InvariantCulture)
                : ((int)(uint)bits).ToString(CultureInfo.InvariantCulture)));
            return;
        }

        // The first instruction sets all parts, to zeros or to ones; the others replace those that are something else.
        ulong filled = ones > zeros ? 0xFFFFUL : 0;
        bool started = false;
        for (int part = 0; part < parts; part++)
        {
            ulong value = bits >> 16 * part & 0xFFFF;
            if (value == filled)
                continue;
            string shift = part == 0 ? "" : ", lsl #" + 16 * part;
            if (started)
                Put("movk", register + ", #0x" + value.ToString("x") + shift);
            else if (filled == 0)
                Put("movz", register + ", #0x" + value.ToString("x") + shift);
            else
                Put("movn", register + ", #0x" + (value ^ 0xFFFF).ToString("x") + shift);
            started = true;
        }
    }

    /// <summary>
    /// Whether and, orr, eor and tst can hold a number: a run of ones, turned, and repeated over the register.
    /// </summary>
    /// <param name="bits">The number.</param>
    /// <param name="size">The bytes of the register.</param>
    /// <returns>True when it fits.</returns>
    private static bool IsLogicalNumber(ulong bits, int size)
    {
        if (size != 8)
            bits = (uint)bits | bits << 32;
        if (bits == 0 || bits == ulong.MaxValue)
            return false;
        int width = 64;
        while (width > 2 && (bits & (1UL << width / 2) - 1) == (bits >> width / 2 & (1UL << width / 2) - 1))
            width /= 2;
        ulong mask = width == 64 ? ulong.MaxValue : (1UL << width) - 1;
        return IsRun(bits & mask) || IsRun(~bits & mask);
    }

    /// <summary>Whether all ones of a number stand side by side.</summary>
    /// <param name="bits">The number.</param>
    /// <returns>True for one run of them.</returns>
    private static bool IsRun(ulong bits) => bits != 0 && (bits + (bits & ~bits + 1) & bits) == 0;

    /// <summary>Puts the address of a label in a register; it may be in any file of the program.</summary>
    /// <param name="register">The register.</param>
    /// <param name="symbol">The label's full name.</param>
    private void LoadAddress(string register, string symbol)
    {
        string name = codeLabels.ContainsKey(symbol) ? CodeLabel(symbol) : Symbol(symbol);
        if (system == "osx")
        {
            Put("adrp", register + ", " + name + "@PAGE");
            Put("add", register + ", " + register + ", " + name + "@PAGEOFF");
        }
        else
        {
            Put("adrp", register + ", " + name);
            Put("add", register + ", " + register + ", :lo12:" + name);
        }
    }

    /// <summary>
    /// Finds the registers and the distance of a memory operand. Whatever has to be added up beforehand goes to x16.
    /// </summary>
    /// <param name="memory">The operand.</param>
    /// <param name="distance">What is still to add to the result.</param>
    /// <returns>The register to count from; the index is added in already, unless it is all there is to add.</returns>
    private string Base(Operand memory, out long distance)
    {
        distance = memory.Value;
        if (memory.Symbol != null)
        {
            LoadAddress("x16", memory.Symbol);
            return "x16";
        }
        if (memory.Base == Rsp)
        {
            distance += FrameShift(node.Depth);
            return "sp";
        }
        if (memory.Base >= 0)
            return Register(memory.Base, 8);
        throw Untranslated("an address with nothing but a scaled register");
    }

    /// <summary>Writes the address of a memory operand as an instruction can hold it.</summary>
    /// <param name="memory">The operand.</param>
    /// <param name="size">The bytes that are loaded or stored: distances are counted in them.</param>
    /// <param name="unscaled">True when only the form of the instruction for any small distance will do (ldur, stur).</param>
    /// <returns>The address in brackets. It stays good until the next address is computed.</returns>
    private string Address(Operand memory, int size, out bool unscaled)
    {
        unscaled = false;
        string from = Base(memory, out long distance);
        if (memory.Index >= 0)
        {
            string index = Register(memory.Index, 8) + (memory.Shift == 0 ? "" : ", lsl #" + memory.Shift);
            if (distance == 0 && (memory.Shift == 0 || 1 << memory.Shift == size))
                return "[" + from + ", " + index + "]";
            Put("add", "x16, " + from + ", " + index);
            from = "x16";
        }
        if (distance == 0)
            return "[" + from + "]";
        if (distance > 0 && distance % size == 0 && distance / size < 4096)
            return "[" + from + ", #" + distance + "]";
        if (distance >= -256 && distance < 256)
        {
            unscaled = true;
            return "[" + from + ", #" + distance + "]";
        }
        AddNumber("x16", from, distance);
        return "[x16]";
    }

    /// <summary>Puts the address of a memory operand in x16, for the instructions that take nothing but a register.</summary>
    /// <param name="memory">The operand.</param>
    private void AddressToX16(Operand memory)
    {
        string from = Base(memory, out long distance);
        if (memory.Index >= 0)
        {
            Put("add", "x16, " + from + ", " + Register(memory.Index, 8) + (memory.Shift == 0 ? "" : ", lsl #" + memory.Shift));
            from = "x16";
        }
        AddNumber("x16", from, distance);
    }

    /// <summary>The loads by the bytes they take; the rest of the register is cleared.</summary>
    private static readonly Dictionary<int, string> Loads = new Dictionary<int, string>
    {
        [1] = "ldrb", [2] = "ldrh", [4] = "ldr", [8] = "ldr", [16] = "ldr",
    };

    /// <summary>Loads a register from an address.</summary>
    /// <param name="register">The register, of the kind that fits the size.</param>
    /// <param name="address">The address in brackets.</param>
    /// <param name="size">The bytes.</param>
    /// <param name="unscaled">What <see cref="Address"/> said about it.</param>
    private void Load(string register, string address, int size, bool unscaled) =>
        Put(unscaled ? Loads[size].Replace("ldr", "ldur") : Loads[size], register + ", " + address);

    /// <summary>Stores a register at an address.</summary>
    /// <param name="register">The register, of the kind that fits the size.</param>
    /// <param name="address">The address in brackets.</param>
    /// <param name="size">The bytes.</param>
    /// <param name="unscaled">What <see cref="Address"/> said about it.</param>
    private void Store(string register, string address, int size, bool unscaled) =>
        Put(Loads[size].Replace("ldr", unscaled ? "stur" : "str"), register + ", " + address);

    /// <summary>Loads a memory operand into a register.</summary>
    /// <param name="register">The register, of the kind that fits the size.</param>
    /// <param name="memory">The operand.</param>
    /// <param name="size">The bytes.</param>
    private void Load(string register, Operand memory, int size)
    {
        string address = Address(memory, size, out bool unscaled);
        Load(register, address, size, unscaled);
    }

    // ---- Flags -----------------------------------------------------------------------------------------------------

    /// <summary>
    /// The flags that are read behind the current line, after checking that it is allowed to change them all: ARM64 sets
    /// all four or none, and x86-64 may have left one alone that is still needed.
    /// </summary>
    /// <returns>Their bits; 0 when no flags have to be set.</returns>
    /// <exception cref="UntranslatedException">One that x86-64 keeps here is still read.</exception>
    private int FlagsWanted()
    {
        int written = FlagsWritten(node.Name);
        if ((node.After & written) != 0 && (node.After & Flags & ~written) != 0)
            throw Untranslated("a flag from before it is still read behind it, and ARM64 would replace all of them");
        return node.After & written;
    }

    /// <summary>Compares a register with a number, as cmp does.</summary>
    /// <param name="register">The register.</param>
    /// <param name="number">The number, with its sign.</param>
    /// <param name="size">The bytes that are compared: 4 or 8.</param>
    private void CompareWithNumber(string register, long number, int size) => AddWithFlags("cmp", null, register, number, size, true);

    /// <summary>Adds or subtracts a number.</summary>
    /// <param name="operation">add, sub or cmp; cmp is a subtraction without a result.</param>
    /// <param name="to">The register for the result; null for cmp.</param>
    /// <param name="from">The register to count from.</param>
    /// <param name="number">The number, with its sign.</param>
    /// <param name="size">The bytes: 4 or 8.</param>
    /// <param name="flags">Whether to set the flags. Footgun: the carry of an addition is not as a comparison leaves it.</param>
    private void AddWithFlags(string operation, string to, string from, long number, int size, bool flags)
    {
        long value = size == 8 ? number : (int)number;
        string target = to == null ? "" : to + ", ";
        // To subtract -n is to add n, the flags included, and what is negative does not fit into an instruction.
        bool opposite = value < 0 && value > -(1 << 24);
        long distance = opposite ? -value : value;
        string name = !opposite ? operation : operation == "cmp" ? "cmn" : operation == "add" ? "sub" : "add";
        if (flags && to != null)
            name += "s";
        if (distance >= 0 && distance < 4096)
            Put(name, target + from + ", #" + distance);
        else if (distance >= 0 && distance < 1 << 24 && (distance & 4095) == 0)
            Put(name, target + from + ", #" + (distance >> 12) + ", lsl #12");
        else if (distance >= 0 && distance < 1 << 24 && !flags)
        {
            Put(name, target + from + ", #" + (distance >> 12) + ", lsl #12");
            Put(name, target + to + ", #" + (distance & 4095));
        }
        else
        {
            LoadNumber(Arm(10, size), size, value);
            Put(operation + (flags && to != null ? "s" : ""), target + from + ", " + Arm(10, size));
        }
    }

    /// <summary>
    /// Sets the flags for a result as and, or, xor and test do: no carry and no overflow. Comparing with 0 gives just that.
    /// </summary>
    /// <param name="register">The register with the result.</param>
    /// <param name="size">Its bytes. Of one or two, the bits above them do not count.</param>
    /// <param name="wanted">The flags that are read.</param>
    private void FlagsOfResult(string register, int size, int wanted)
    {
        if (wanted == 0)
            return;
        if (size >= 4)
            Put("cmp", register + ", #0");
        else if (wanted == Zero)
            Put("tst", register + ", #0x" + (size == 1 ? "ff" : "ffff"));
        else
        {
            Put(size == 1 ? "sxtb" : "sxth", "w9, " + register);
            Put("cmp", "w9, #0");
        }
    }

    /// <summary>The ARM64 name of the condition of a jump, a cmov or a set.</summary>
    /// <param name="multiplied">True right behind a multiplication, whose overflow is told by a comparison.</param>
    /// <returns>The condition.</returns>
    /// <exception cref="UntranslatedException">The instruction is not known.</exception>
    private string ArmCondition(bool multiplied)
    {
        string condition = ConditionOf(node.Name) ?? throw Untranslated("an unknown instruction");
        if (multiplied && condition == "o")
            return "ne";
        if (multiplied && condition == "no")
            return "eq";
        return Conditions[condition].Value;
    }

    // ---- Instructions ----------------------------------------------------------------------------------------------

    /// <summary>The bytes an instruction works on: a register says it, or the word before the memory operand.</summary>
    /// <param name="each">The instruction.</param>
    /// <returns>1, 2, 4, 8 or 16.</returns>
    /// <exception cref="UntranslatedException">Nothing says it.</exception>
    private int SizeOf(Node each)
    {
        Operand register = each.Operands.FirstOrDefault(operand => operand.Kind == OperandKind.Register || operand.Kind == OperandKind.Vector);
        int size = register?.Size ?? each.Operands[0].Size;
        return size != 0 ? size : throw Untranslated("does not say how many bytes");
    }

    /// <summary>A register whose bits above an operand of one or two bytes are clear.</summary>
    /// <param name="operand">A register or a memory operand.</param>
    /// <param name="size">1 or 2.</param>
    /// <param name="spare">The ARM64 number of a register to put it in.</param>
    /// <returns>The register's name.</returns>
    private string Extended(Operand operand, int size, int spare)
    {
        if (operand.Kind == OperandKind.Memory)
            Load(Arm(spare, 4), operand, size);
        else if (operand.High)
            Put("ubfx", Arm(spare, 4) + ", " + Register(operand.Number, 4) + ", #8, #8");
        else
            Put(size == 1 ? "uxtb" : "uxth", Arm(spare, 4) + ", " + Register(operand.Number, 4));
        return Arm(spare, 4);
    }

    /// <summary>A register that holds an operand of four or eight bytes; a number or memory is loaded into a spare one.</summary>
    /// <param name="operand">The operand.</param>
    /// <param name="size">4 or 8.</param>
    /// <param name="spare">The ARM64 number of a register to put it in when it is in none.</param>
    /// <returns>The register's name.</returns>
    private string InRegister(Operand operand, int size, int spare)
    {
        if (operand.Kind == OperandKind.Register)
            return Register(operand.Number, size);
        if (operand.Kind == OperandKind.Memory)
            Load(Arm(spare, size), operand, size);
        else if ((size == 8 ? operand.Value : (int)operand.Value) == 0)
            return ZeroRegister(size);
        else
            LoadNumber(Arm(spare, size), size, operand.Value);
        return Arm(spare, size);
    }

    /// <summary>Writes the lower bytes of a register and keeps the others, as x86-64 does.</summary>
    /// <param name="to">The register.</param>
    /// <param name="from">The ARM64 register (w) that has the bytes at its lower end.</param>
    private void Insert(Operand to, string from) =>
        Put("bfi", Register(to.Number, 8) + ", x" + from.Substring(1) + ", #" + (to.High ? 8 : 0) + ", #" + 8 * to.Size);

    /// <summary>Translates one instruction.</summary>
    /// <param name="each">The instruction.</param>
    /// <param name="multiplied">True when the instruction before it was a multiplication whose overflow is asked for.</param>
    /// <exception cref="UntranslatedException">It, or a form of it, has no translation here.</exception>
    private void WriteInstruction(Node each, bool multiplied)
    {
        List<Operand> operands = each.Operands;
        Operand first = operands.Count > 0 ? operands[0] : null, second = operands.Count > 1 ? operands[1] : null;
        if (DepthChange(each) != 0)
        {
            WriteStackMove(each);
            return;
        }
        if (first?.Kind == OperandKind.Vector || second?.Kind == OperandKind.Vector)
        {
            WriteVector(each, first, second);
            return;
        }

        switch (each.Name)
        {
            case "mov":
                WriteMove(first, second, SizeOf(each));
                break;
            case "movzx":
                if (second.Kind == OperandKind.Memory)
                    Load(Register(first.Number, 4), second, second.Size);
                else if (second.High)
                    Put("ubfx", Register(first.Number, 4) + ", " + Register(second.Number, 4) + ", #8, #8");
                else
                    Put(second.Size == 1 ? "uxtb" : "uxth", Register(first.Number, 4) + ", " + Register(second.Number, 4));
                break;
            case "movsxd":
                if (second.Kind == OperandKind.Memory)
                {
                    string address = Address(second, 4, out bool unscaled);
                    Put(unscaled ? "ldursw" : "ldrsw", Register(first.Number, 8) + ", " + address);
                }
                else
                    Put("sxtw", Register(first.Number, 8) + ", " + Register(second.Number, 4));
                break;
            case "lea":
                WriteLea(first, second);
                break;
            case "xchg":
                WriteExchange(first, second);
                break;
            case "add": case "sub":
                WriteAdd(first, second, SizeOf(each), each.Name);
                break;
            case "and": case "or": case "xor":
                WriteLogic(first, second, SizeOf(each), each.Name == "and" ? "and" : each.Name == "or" ? "orr" : "eor");
                break;
            case "cmp":
                WriteCompare(first, second, SizeOf(each));
                break;
            case "test":
                WriteTest(first, second, SizeOf(each));
                break;
            case "inc": case "dec":
                WriteAdd(first, new Operand { Kind = OperandKind.Immediate, Value = 1 }, SizeOf(each), each.Name == "inc" ? "add" : "sub");
                break;
            case "neg":
                Put(FlagsWanted() == 0 ? "neg" : "negs", Register(first.Number, Whole(first)) + ", " + Register(first.Number, Whole(first)));
                break;
            case "not":
                Put("mvn", Register(first.Number, Whole(first)) + ", " + Register(first.Number, Whole(first)));
                break;
            case "shl": case "shr": case "rol": case "ror":
                WriteShift(first, second);
                break;
            case "adc":
                // Only to add a carry to something: cinc adds one when the condition holds.
                if (second.Kind != OperandKind.Immediate || second.Value != 0 || FlagsWanted() != 0)
                    throw Untranslated("only adc with 0, and without its flags");
                Put("cinc", Register(first.Number, Whole(first)) + ", " + Register(first.Number, Whole(first)) + ", lo");
                break;
            case "sbb":
                // Of a register from itself: all ones when there is a carry, else 0.
                if (!first.IsSameRegister(second) || FlagsWanted() != 0)
                    throw Untranslated("only sbb of a register from itself, and without its flags");
                Put("csetm", Register(first.Number, Whole(first)) + ", lo");
                break;
            case "imul": case "mul": case "div":
                WriteMultiplyOrDivide(each, operands);
                break;
            case "bsf":
                // The lowest bit that is set, and Z when there is none. The first position from the top of the turned number.
                string bits = Register(second.Number, Whole(second)), result = Register(first.Number, Whole(first));
                if (FlagsWanted() != 0)
                    Put("cmp", bits + ", #0");
                Put("rbit", result + ", " + bits);
                Put("clz", result + ", " + result);
                break;
            case "bswap":
                Put("rev", Register(first.Number, Whole(first)) + ", " + Register(first.Number, Whole(first)));
                break;
            case "bt": case "bts": case "btr":
                WriteBit(each.Name, first, second);
                break;
            case "stc": case "clc":
                // 0 + 0 carries nothing, which reads as a borrow here; 0 - 0 borrows nothing.
                if (FlagsWanted() != 0)
                    Put(each.Name == "stc" ? "cmn" : "cmp", "xzr, xzr");
                break;
            case "stosb": case "stosw":
                Put(each.Name == "stosb" ? "strb" : "strh", "w8, [x22], #" + (each.Name == "stosb" ? 1 : 2));
                break;
            case "rep stosb": case "rep stosw":
                Put("cbz", "x0, 2f");
                output.Append("1:\n");
                Put(each.Name == "rep stosb" ? "strb" : "strh", "w8, [x22], #" + (each.Name == "rep stosb" ? 1 : 2));
                Put("sub", "x0, x0, #1");
                Put("cbnz", "x0, 1b");
                output.Append("2:\n");
                break;
            case "rep movsb":
                WriteCopy();
                break;
            case "lock add": case "lock xadd":
                WriteAtomicAdd(first, second, each.Name == "lock xadd");
                break;
            case "mfence":
                Put("dmb", "ish");
                break;
            case "call": case "@system":
                WriteCall(each);
                break;
            case "jmp":
                WriteJump(each);
                break;
            case "ret":
                if (each.Routine.IsFunction)
                    Put("mov", "x0, x8");
                if (HasFrame(each.Depth))
                    LeaveFrame(each.Routine);
                Put("ret");
                break;
            default:
                if (each.Name[0] == 'j')
                    WriteConditionalJump(each, ArmCondition(multiplied));
                else if (each.Name.StartsWith("cmov", StringComparison.Ordinal))
                    Put("csel", Register(first.Number, Whole(first)) + ", " + Register(second.Number, Whole(second)) + ", " +
                        Register(first.Number, Whole(first)) + ", " + ArmCondition(multiplied));
                else if (each.Name.StartsWith("set", StringComparison.Ordinal))
                {
                    Put("cset", "w9, " + ArmCondition(multiplied));
                    Insert(first, "w9");
                }
                else
                    throw Untranslated("an unknown instruction");
                break;
        }
    }

    /// <summary>The bytes of a register that is used as a whole.</summary>
    /// <param name="operand">The operand.</param>
    /// <returns>4 or 8.</returns>
    /// <exception cref="UntranslatedException">It is something else.</exception>
    private int Whole(Operand operand) =>
        operand.Kind == OperandKind.Register && operand.Size >= 4 ? operand.Size : throw Untranslated("only with a register of 4 or 8 bytes");

    /// <summary>mov.</summary>
    /// <param name="to">Where to.</param>
    /// <param name="from">Where from.</param>
    /// <param name="size">The bytes.</param>
    private void WriteMove(Operand to, Operand from, int size)
    {
        if (to.Kind == OperandKind.Memory)
        {
            // The number first: the address may need x16, but never the register that a number is loaded into.
            string value = from.Kind == OperandKind.Register && !from.High ? Register(from.Number, size == 8 ? 8 : 4)
                : from.Kind == OperandKind.Immediate ? InRegister(Trimmed(from, size), size == 8 ? 8 : 4, 9)
                : throw Untranslated("cannot store this");
            string address = Address(to, size, out bool unscaled);
            Store(value, address, size, unscaled);
        }
        else if (size < 4)
        {
            if (from.Kind == OperandKind.Immediate)
                LoadNumber("w9", 4, from.Value & (size == 1 ? 0xFF : 0xFFFF));
            else if (from.Kind == OperandKind.Memory)
                Load("w9", from, size);
            Insert(to, from.Kind == OperandKind.Register && !from.High ? Register(from.Number, 4)
                : from.Kind == OperandKind.Register ? Extended(from, size, 9) : "w9");
        }
        else if (from.Kind == OperandKind.Memory)
            Load(Register(to.Number, size), from, size);
        else if (from.Kind == OperandKind.Immediate)
            LoadNumber(Register(to.Number, size), size, from.Value);
        else
            // Of four bytes even to itself: it clears the upper half.
            Put("mov", Register(to.Number, size) + ", " + Register(from.Number, size));
    }

    /// <summary>A number without the bits that a store of one or two bytes leaves out.</summary>
    /// <param name="number">The number.</param>
    /// <param name="size">The bytes that are stored.</param>
    /// <returns>The number to load.</returns>
    private static Operand Trimmed(Operand number, int size) => size >= 4 ? number
        : new Operand { Kind = OperandKind.Immediate, Value = number.Value & (size == 1 ? 0xFF : 0xFFFF) };

    /// <summary>lea: an address as a number. Of four bytes, only the lower half is computed.</summary>
    /// <param name="to">The register for it.</param>
    /// <param name="memory">The address.</param>
    private void WriteLea(Operand to, Operand memory)
    {
        int size = Whole(to);
        string target = Register(to.Number, size);
        if (memory.Symbol != null || memory.Base == Rsp)
        {
            if (size != 8)
                throw Untranslated("half of an address");
            if (memory.Symbol != null)
            {
                LoadAddress(target, memory.Symbol);
                AddNumber(target, target, memory.Value);
                return;
            }
        }
        if (memory.Base < 0 && memory.Index >= 0)
        {
            Put("lsl", target + ", " + Register(memory.Index, size) + ", #" + memory.Shift);
            AddNumber(target, target, memory.Value);
            return;
        }

        string from = memory.Base == Rsp ? "sp" : Register(memory.Base, size);
        long distance = memory.Value + (memory.Base == Rsp ? FrameShift(node.Depth) : 0);
        if (memory.Index >= 0)
        {
            Put("add", target + ", " + from + ", " + Register(memory.Index, size) + (memory.Shift == 0 ? "" : ", lsl #" + memory.Shift));
            from = target;
        }
        if (size == 8 || distance == 0)
            AddNumber(target, from, distance);
        else
            AddWithFlags("add", target, from, distance, 4, false);
    }

    /// <summary>add, sub, inc and dec.</summary>
    /// <param name="to">What is changed: a register or memory.</param>
    /// <param name="by">What is added or subtracted.</param>
    /// <param name="size">The bytes.</param>
    /// <param name="operation">add or sub.</param>
    /// <exception cref="UntranslatedException">More flags are read than one instruction can set.</exception>
    private void WriteAdd(Operand to, Operand by, int size, string operation)
    {
        int wanted = FlagsWanted();
        if (size < 4)
        {
            // In a spare register, then into the lower bytes. Of a subtraction from a number that was cleared above its
            // bytes, the borrow is the same; an overflow or a sign is not.
            if (to.Kind != OperandKind.Register || (wanted & ~(operation == "sub" ? Carry | Zero : Zero)) != 0)
                throw Untranslated("these flags of a sum of " + size + " bytes");
            string start = wanted == 0 ? Register(to.Number, 4) : Extended(to, size, 9);
            if (by.Kind == OperandKind.Immediate)
                AddWithFlags(operation, "w9", start, by.Value, 4, wanted != 0 && operation == "sub");
            else
                Put(operation + (wanted != 0 && operation == "sub" ? "s" : ""), "w9, " + start + ", " + Extended(by, size, 10));
            Insert(to, "w9");
            if (operation == "add")
                FlagsOfResult("w9", size, wanted);
            return;
        }

        string address = null;
        bool unscaled = false;
        string target = to.Kind == OperandKind.Register ? Register(to.Number, size) : Arm(9, size);
        if (to.Kind == OperandKind.Memory)
        {
            address = Address(to, size, out unscaled);
            Load(target, address, size, unscaled);
        }

        // Whether an addition ran over: the sum is then smaller than what was added.
        bool carries = operation == "add" && (wanted & Carry) != 0;
        if (carries && (wanted & ~Carry) != 0)
            throw Untranslated("the carry of an addition and another flag of it are read");
        if (by.Kind == OperandKind.Immediate)
        {
            AddWithFlags(operation, target, target, by.Value, size, wanted != 0 && !carries);
            if (carries)
                CompareWithNumber(target, by.Value, size);
        }
        else
        {
            string added = InRegister(by, size, 10);
            if (carries && added == target)
            {
                Put("mov", Arm(11, size) + ", " + added);
                added = Arm(11, size);
            }
            Put(operation + (wanted != 0 && !carries ? "s" : ""), target + ", " + target + ", " + added);
            if (carries)
                Put("cmp", target + ", " + added);
        }
        if (address != null)
            Store(target, address, size, unscaled);
    }

    /// <summary>and, or and xor.</summary>
    /// <param name="to">What is changed: a register or memory.</param>
    /// <param name="by">The other operand.</param>
    /// <param name="size">The bytes.</param>
    /// <param name="operation">ARM64's and, orr or eor.</param>
    /// <exception cref="UntranslatedException">One or two bytes of memory would be changed.</exception>
    private void WriteLogic(Operand to, Operand by, int size, string operation)
    {
        int wanted = FlagsWanted();
        if (operation == "eor" && to.IsSameRegister(by))
        {
            // The usual way to say 0. Its flags are those of a comparison of two equal numbers.
            Put("mov", Register(to.Number, 4) + ", wzr");
            if (wanted != 0)
                Put("cmp", "wzr, wzr");
            return;
        }

        if (size < 4)
        {
            if (to.Kind != OperandKind.Register || to.High)
                throw Untranslated("cannot change this");
            // All bits above the operand's have to stay: or and xor leave them with zeros there, and keeps them with ones.
            ulong above = operation == "and" ? size == 1 ? ~0xFFUL : ~0xFFFFUL : 0;
            string whole = Register(to.Number, 8);
            if (by.Kind == OperandKind.Immediate)
                PutLogic(operation, whole, whole, (ulong)by.Value & (size == 1 ? 0xFFUL : 0xFFFFUL) | above, 8);
            else
            {
                Extended(by, size, 9);
                if (above != 0)
                    Put("orr", "x9, x9, #0x" + above.ToString("x"));
                Put(operation, whole + ", " + whole + ", x9");
            }
            FlagsOfResult(Register(to.Number, 4), size, wanted);
            return;
        }

        string address = null;
        bool unscaled = false;
        string target = to.Kind == OperandKind.Register ? Register(to.Number, size) : Arm(9, size);
        if (to.Kind == OperandKind.Memory)
        {
            address = Address(to, size, out unscaled);
            Load(target, address, size, unscaled);
        }
        // ands clears the carry, which reads as a borrow: good only when nobody asks for it.
        bool direct = operation == "and" && wanted != 0 && (wanted & Carry) == 0;
        if (by.Kind == OperandKind.Immediate)
            PutLogic(direct ? "ands" : operation, target, target, (ulong)by.Value, size);
        else
            Put(direct ? "ands" : operation, target + ", " + target + ", " + InRegister(by, size, 10));
        if (!direct)
            FlagsOfResult(target, size, wanted);
        if (address != null)
            Store(target, address, size, unscaled);
    }

    /// <summary>Writes a logical instruction with a number, which goes through a register when it does not fit.</summary>
    /// <param name="operation">and, ands, orr, eor or tst.</param>
    /// <param name="to">The register for the result; null for tst.</param>
    /// <param name="from">The register it starts from.</param>
    /// <param name="number">The number.</param>
    /// <param name="size">The bytes: 4 or 8.</param>
    private void PutLogic(string operation, string to, string from, ulong number, int size)
    {
        if (size != 8)
            number = (uint)number;
        string start = (to == null ? "" : to + ", ") + from + ", ";
        if (IsLogicalNumber(number, size))
            Put(operation, start + "#0x" + number.ToString("x"));
        else
        {
            LoadNumber(Arm(10, size), size, (long)number);
            Put(operation, start + Arm(10, size));
        }
    }

    /// <summary>cmp.</summary>
    /// <param name="left">What is compared.</param>
    /// <param name="right">What it is compared with.</param>
    /// <param name="size">The bytes.</param>
    private void WriteCompare(Operand left, Operand right, int size)
    {
        int wanted = FlagsWanted();
        if (size >= 4)
        {
            string register = InRegister(left, size, 9);
            if (right.Kind == OperandKind.Immediate)
                CompareWithNumber(register, right.Value, size);
            else
                Put("cmp", register + ", " + InRegister(right, size, 10));
            return;
        }

        // One or two bytes: with zeros above them less, equal and more come out right. A sign or an overflow only does when
        // the bytes are at the top of the register.
        string a = Extended(left, size, 9);
        if ((wanted & (Sign | Overflow)) != 0)
        {
            int shift = 32 - 8 * size;
            Put("lsl", "w9, " + a + ", #" + shift);
            if (right.Kind == OperandKind.Immediate)
                LoadNumber("w10", 4, right.Value << shift);
            else
                Put("lsl", "w10, " + Extended(right, size, 10) + ", #" + shift);
            Put("cmp", "w9, w10");
        }
        else if (right.Kind == OperandKind.Immediate)
            CompareWithNumber(a, right.Value & (size == 1 ? 0xFF : 0xFFFF), 4);
        else
            Put("cmp", a + ", " + Extended(right, size, 10));
    }

    /// <summary>test.</summary>
    /// <param name="left">What is looked at. Memory is read even when no flag is asked for: that touches a page of the stack.</param>
    /// <param name="right">The bits that count.</param>
    /// <param name="size">The bytes.</param>
    /// <exception cref="UntranslatedException">One or two bytes are tested in a way no source has needed yet.</exception>
    private void WriteTest(Operand left, Operand right, int size)
    {
        int wanted = FlagsWanted();
        if (size < 4)
        {
            if (left.IsSameRegister(right) && !left.High)
                FlagsOfResult(Register(left.Number, 4), size, wanted);
            else if (right.Kind == OperandKind.Immediate && (wanted & ~Zero) == 0)
                PutLogic("tst", null, left.Kind == OperandKind.Memory ? Extended(left, size, 9) : Register(left.Number, 4),
                    (ulong)right.Value & (size == 1 ? 0xFFUL : 0xFFFFUL), 4);
            else
                throw Untranslated("cannot test this");
            return;
        }

        string register = InRegister(left, size, 9);
        if (wanted == 0)
            return;
        if (left.IsSameRegister(right))
            FlagsOfResult(register, size, wanted);
        else
        {
            // As in WriteLogic: with the carry it takes a result to compare with 0.
            bool direct = (wanted & Carry) == 0;
            string result = direct ? null : Arm(11, size);
            if (right.Kind == OperandKind.Immediate)
                PutLogic(direct ? "tst" : "and", result, register, (ulong)right.Value, size);
            else
                Put(direct ? "tst" : "and", (direct ? "" : result + ", ") + register + ", " + InRegister(right, size, 10));
            if (!direct)
                FlagsOfResult(result, size, wanted);
        }
    }

    /// <summary>shl, shr, rol and ror by a number, and shl and shr by cl.</summary>
    /// <param name="to">The register that is shifted.</param>
    /// <param name="by">The number or cl; only its lower bits count on both processors.</param>
    /// <exception cref="UntranslatedException">A flag is read that the ARM64 instruction does not give.</exception>
    private void WriteShift(Operand to, Operand by)
    {
        int size = Whole(to), wanted = FlagsWanted();
        string register = Register(to.Number, size);
        bool byNumber = by.Kind == OperandKind.Immediate;
        // By cl the flags would stay as they were when it is 0, and the bit that falls out is given by no shift here.
        if (wanted != 0 && (!byNumber || by.Value == 0 || (wanted & (Carry | Overflow)) != 0))
            throw Untranslated("a flag of the shift is read");
        string operation = node.Name == "shl" ? "lsl" : node.Name == "shr" ? "lsr" : "ror";
        if (byNumber)
            // ARM64 only turns to the right.
            Put(operation, register + ", " + register + ", #" + (node.Name == "rol" ? 8 * size - by.Value : by.Value));
        else if (node.Name == "rol" || by.Number != 1)
            throw Untranslated("only shl, shr and ror by cl");
        else
            Put(operation, register + ", " + register + ", " + Register(1, size));
        FlagsOfResult(register, size, wanted);
    }

    /// <summary>imul, mul and div.</summary>
    /// <param name="each">The instruction.</param>
    /// <param name="operands">Its operands.</param>
    /// <exception cref="UntranslatedException">It divides more than one register, or a flag is read that is not given.</exception>
    private void WriteMultiplyOrDivide(Node each, List<Operand> operands)
    {
        int wanted = FlagsWanted(), size = SizeOf(each);
        if (each.Name == "div")
        {
            // rdx:rax divided: only with rdx cleared just before, which leaves an ordinary division.
            if (!IsClearedBefore(2))
                throw Untranslated("edx is not cleared just before");
            string divisor = InRegister(operands[0], size, 10), dividend = Arm(8, size);
            Put("udiv", Arm(9, size) + ", " + dividend + ", " + divisor);
            Put("msub", Arm(1, size) + ", " + Arm(9, size) + ", " + divisor + ", " + dividend);
            Put("mov", dividend + ", " + Arm(9, size));
            return;
        }
        if (each.Name == "mul")
        {
            if (size != 8 || wanted != 0)
                throw Untranslated("only mul of 8 bytes, and without its flags");
            string factor = InRegister(operands[0], 8, 10);
            Put("umulh", "x9, x8, " + factor);
            Put("mul", "x8, x8, " + factor);
            Put("mov", "x1, x9");
            return;
        }

        string to = Register(operands[0].Number, Whole(operands[0]));
        string left = InRegister(operands.Count == 3 ? operands[1] : operands[0], size, 9);
        string right = InRegister(operands[operands.Count - 1], size, 10);
        if (wanted == 0)
        {
            Put("mul", to + ", " + left + ", " + right);
            return;
        }

        // Overflow: the upper half of the product is not just the sign of the lower. The comparison that finds out leaves
        // "unequal" for it, which the jump behind this instruction has to know.
        if (size != 8 || (wanted & ~(Overflow | Carry)) != 0)
            throw Untranslated("this flag of a product");
        Put("smulh", "x11, " + left + ", " + right);
        Put("mul", to + ", " + left + ", " + right);
        Put("cmp", "x11, " + to + ", asr #63");
        overflowIsUnequal = true;
        int next = nodes.IndexOf(each) + 1;
        if (nodes[next].Name != "jo" && nodes[next].Name != "jno" || (nodes[next].After & (Overflow | Carry)) != 0)
            throw Untranslated("its overflow may only be read by the very next instruction");
    }

    /// <summary>Whether a register was set to 0 a few instructions before the current one, with no label in between.</summary>
    /// <param name="number">The register's x86-64 number.</param>
    /// <returns>True when that is certain.</returns>
    private bool IsClearedBefore(int number)
    {
        for (int index = nodes.IndexOf(node) - 1; index >= 0 && nodes[index].Kind == NodeKind.Instruction; index--)
        {
            Node earlier = nodes[index];
            if (earlier.Name == "xor" && earlier.Operands[0].Number == number && earlier.Operands[0].IsSameRegister(earlier.Operands[1]))
                return true;
            Effects(earlier, out _, out int writes);
            bool changes = earlier.Operands.Count > 0 && earlier.Operands[0].Kind == OperandKind.Register && earlier.Operands[0].Number == number;
            if (changes || (writes & RegisterBit(number)) != 0 || earlier.Name == "call" || earlier.Name == "@system" || earlier.Name == "xchg")
                return false;
        }
        return false;
    }

    /// <summary>bt, bts and btr: one bit of a register, or of memory as far away as the number says.</summary>
    /// <param name="name">Which one.</param>
    /// <param name="bits">The register or the memory.</param>
    /// <param name="position">The register with the bit's number.</param>
    /// <exception cref="UntranslatedException">The number is no register.</exception>
    private void WriteBit(string name, Operand bits, Operand position)
    {
        int wanted = FlagsWanted(), size = position.Kind == OperandKind.Register ? position.Size : throw Untranslated("only by a register");
        string number = Register(position.Number, size), value = Arm(9, size), mask = Arm(11, size), bit = Arm(12, size);
        bool inMemory = bits.Kind == OperandKind.Memory;
        if (inMemory)
        {
            // The number may go past the first element: its upper part counts elements, with a sign.
            AddressToX16(bits);
            Put("asr", Arm(10, size) + ", " + number + ", #" + (size == 8 ? 6 : 5));
            Put("add", "x16, x16, " + Arm(10, size) + ", " + (size == 8 ? "lsl #3" : "sxtw #2"));
            Put("ldr", value + ", [x16]");
        }
        else
            value = Register(bits.Number, size);
        // A shift takes the number modulo the size of the register, as x86-64 does here.
        if (wanted != 0)
            Put("lsr", bit + ", " + value + ", " + number);
        if (name != "bt")
        {
            Put("mov", mask + ", #1");
            Put("lsl", mask + ", " + mask + ", " + number);
            Put(name == "bts" ? "orr" : "bic", value + ", " + value + ", " + mask);
            if (inMemory)
                Put("str", value + ", [x16]");
        }
        if (wanted != 0)
        {
            // 0 less the bit borrows exactly when it is set.
            Put("and", bit + ", " + bit + ", #1");
            Put("cmp", ZeroRegister(size) + ", " + bit);
        }
    }

    /// <summary>xchg: of two registers, or of a register and memory, which no other thread may come between.</summary>
    /// <param name="one">One of both.</param>
    /// <param name="other">The other.</param>
    /// <exception cref="UntranslatedException">It is not of 8 bytes.</exception>
    private void WriteExchange(Operand one, Operand other)
    {
        if (one.Kind == OperandKind.Memory && other.Kind == OperandKind.Register && other.Size == 8)
        {
            string register = Register(other.Number, 8);
            AddressToX16(one);
            output.Append("1:\n");
            Put("ldaxr", "x9, [x16]");
            Put("stlxr", "w10, " + register + ", [x16]");
            Put("cbnz", "w10, 1b");
            Put("dmb", "ish");
            Put("mov", register + ", x9");
        }
        else if (one.Kind == OperandKind.Register && other.Kind == OperandKind.Register && one.Size == 8)
        {
            string a = Register(one.Number, 8), b = Register(other.Number, 8);
            Put("mov", "x9, " + a);
            Put("mov", a + ", " + b);
            Put("mov", b + ", x9");
        }
        else
            throw Untranslated("only xchg of 8 bytes");
    }

    /// <summary>
    /// lock add and lock xadd: an addition in memory that no other thread comes between, and a barrier, which every locked
    /// instruction of x86-64 is as well.
    /// </summary>
    /// <param name="memory">The number in memory.</param>
    /// <param name="by">The register that is added.</param>
    /// <param name="answers">Whether that register gets what was there before (xadd).</param>
    /// <exception cref="UntranslatedException">A flag of it is read.</exception>
    private void WriteAtomicAdd(Operand memory, Operand by, bool answers)
    {
        if (FlagsWanted() != 0)
            throw Untranslated("a flag of it is read");
        int size = Whole(by);
        AddressToX16(memory);
        output.Append("1:\n");
        Put("ldaxr", Arm(9, size) + ", [x16]");
        Put("add", Arm(10, size) + ", " + Arm(9, size) + ", " + Register(by.Number, size));
        Put("stlxr", "w11, " + Arm(10, size) + ", [x16]");
        Put("cbnz", "w11, 1b");
        Put("dmb", "ish");
        if (answers)
            Put("mov", Register(by.Number, size) + ", " + Arm(9, size));
    }

    /// <summary>
    /// rep movsb: copies upwards, 64 bytes at a time, then what the lower bits of the count say. Each piece is loaded whole
    /// before it is stored, so bytes may move down over themselves, as they may on x86-64. They must not move up.
    /// </summary>
    private void WriteCopy()
    {
        output.Append("1:\n");
        Put("subs", "x9, x0, #64");
        if ((node.After & Flags) != 0)
            throw Untranslated("a flag from before it is read behind it");
        Put("b.lo", "2f");
        Put("ldp", "q16, q17, [x21], #32");
        Put("ldp", "q18, q19, [x21], #32");
        Put("mov", "x0, x9");
        Put("stp", "q16, q17, [x22], #32");
        Put("stp", "q18, q19, [x22], #32");
        Put("b", "1b");
        output.Append("2:\n");
        Put("tbz", "x0, #5, 3f");
        Put("ldp", "q16, q17, [x21], #32");
        Put("stp", "q16, q17, [x22], #32");
        string[] pieces = { "q16", "x9", "w9", "w9", "w9" };
        for (int bit = 4, label = 3; bit >= 0; bit--, label++)
        {
            string suffix = bit == 1 ? "h" : bit == 0 ? "b" : "";
            output.Append(label).Append(":\n");
            Put("tbz", "x0, #" + bit + ", " + (label + 1) + "f");
            Put("ldr" + suffix, pieces[4 - bit] + ", [x21], #" + (1 << bit));
            Put("str" + suffix, pieces[4 - bit] + ", [x22], #" + (1 << bit));
        }
        output.Append("8:\n");
        Put("mov", "x0, xzr");
    }

    /// <summary>
    /// A call. A function of the system gets its fifth to eighth argument in x4 to x7, and the ninth and tenth at the bottom
    /// of the stack; x86-64 has them all in the caller's frame, above 32 bytes that are nobody's. Its answer moves to x8.
    /// </summary>
    /// <param name="each">call, or arm64.inc's @system for a function whose address was asked for.</param>
    /// <exception cref="UntranslatedException">The target is not known, or has too many arguments.</exception>
    private void WriteCall(Node each)
    {
        Operand target = each.Operands[0];
        int count = 0;
        bool ofSystem = each.Name == "@system";
        if (ofSystem)
        {
            count = (int)each.Operands[1].Value;
            Put("mov", "x17, " + Register(target.Number, 8));
        }
        else if (target.Kind != OperandKind.Label)
            throw Untranslated("call by a register: CALL_ADDRESS says how many arguments there are");
        else if (imports.TryGetValue(target.Symbol, out count))
            ofSystem = true;
        if (count > 12)
            throw Untranslated("more than 12 arguments");

        // Windows' functions begin with a capital and lazymcp's own never do. Where the fifth argument lies depends on it.
        if (system == "win" && !ofSystem && !codeLabels.ContainsKey(target.Symbol) && char.IsUpper(target.Symbol[0]))
            throw Untranslated("IMPORTS has to say how many arguments it takes");

        for (int argument = 5; argument <= count; argument++)
        {
            string place = "[sp, #" + (32 + 8 * (argument - 5) + FrameShift(each.Depth)) + "]";
            Put("ldr", (argument <= 8 ? "x" + (argument - 1) : "x9") + ", " + place);
            if (argument > 8)
                Put("str", "x9, [sp, #" + 8 * (argument - 9) + "]");
        }
        if (each.Name == "@system")
            Put("blr", "x17");
        else
            Put("bl", codeLabels.ContainsKey(target.Symbol) ? CodeLabel(target.Symbol) : Symbol(target.Symbol));
        if (ofSystem)
            Put("mov", "x8, x0");
    }

    /// <summary>jmp: within the routine, or away to another one, which then returns to this one's caller.</summary>
    /// <param name="each">The jump.</param>
    /// <exception cref="UntranslatedException">The other one would leave its answer where this one's callers do not look.</exception>
    private void WriteJump(Node each)
    {
        string target = each.Operands[0].Symbol;
        bool here = codeLabels.TryGetValue(target, out int index);
        if (here && !routines.ContainsKey(index))
        {
            Put("b", CodeLabel(target));
            return;
        }
        if (imports.ContainsKey(target) || here && each.Routine.IsFunction && !routines[index].IsFunction)
            throw Untranslated("its answer would not reach x0 and x8: call it, and return");
        if (HasFrame(each.Depth))
            LeaveFrame(each.Routine);
        Put("b", here ? CodeLabel(target) : Symbol(target));
    }

    /// <summary>A conditional jump, within the routine or to the start of another one.</summary>
    /// <param name="each">The jump.</param>
    /// <param name="condition">ARM64's condition.</param>
    /// <exception cref="UntranslatedException">The routine has a frame, which would have to go on one of both ways.</exception>
    private void WriteConditionalJump(Node each, string condition)
    {
        int index = codeLabels[each.Operands[0].Symbol];
        if (routines.TryGetValue(index, out Routine to) && (HasFrame(each.Depth) || each.Routine.IsFunction && !to.IsFunction))
            throw Untranslated("jumps to a routine that is called as well: call it, and return");
        Put("b." + condition, CodeLabel(each.Operands[0].Symbol));
    }

    /// <summary>The instructions on 16 bytes at once, which ARM64 has under other names.</summary>
    /// <param name="each">The instruction.</param>
    /// <param name="first">Its first operand.</param>
    /// <param name="second">Its second one.</param>
    /// <exception cref="UntranslatedException">It is none of those the sources use.</exception>
    private void WriteVector(Node each, Operand first, Operand second)
    {
        if (each.Name == "movdqa" || each.Name == "movdqu" || each.Name == "movq")
        {
            int size = each.Name == "movq" ? 8 : 16;
            string kind = size == 8 ? "d" : "q";
            if (first.Kind == OperandKind.Vector && second.Kind == OperandKind.Vector && size == 16)
                Put("mov", "v" + first.Number + ".16b, v" + second.Number + ".16b");
            else if (first.Kind == OperandKind.Vector && second.Kind == OperandKind.Memory)
                Load(kind + first.Number, second, size);
            else if (first.Kind == OperandKind.Memory)
            {
                string address = Address(first, size, out bool unscaled);
                Store(kind + second.Number, address, size, unscaled);
            }
            else
                throw Untranslated("cannot move this");
            return;
        }

        string right = "v" + second.Number;
        if (second.Kind == OperandKind.Memory)
        {
            Load("q16", second, 16);
            right = "v16";
        }
        if (each.Name == "pmovmskb")
        {
            // The top bit of each byte, gathered step by step into one byte for each half of the register.
            string to = Register(first.Number, 4);
            Put("ushr", "v16.16b, " + right + ".16b, #7");
            Put("usra", "v16.8h, v16.8h, #7");
            Put("usra", "v16.4s, v16.4s, #14");
            Put("usra", "v16.2d, v16.2d, #28");
            Put("umov", "w9, v16.b[0]");
            Put("umov", "w10, v16.b[8]");
            Put("orr", to + ", w9, w10, lsl #8");
            return;
        }

        string left = "v" + first.Number;
        if (each.Name == "pxor" && left == right)
        {
            Put("movi", left + ".2d, #0");
            return;
        }
        if (each.Name == "packuswb")
        {
            Put("sqxtun", "v17.8b, " + left + ".8h");
            Put("sqxtun2", "v17.16b, " + right + ".8h");
            Put("mov", left + ".16b, v17.16b");
            return;
        }
        string elements = each.Name == "pcmpeqw" ? ".8h" : ".16b";
        string operation;
        switch (each.Name)
        {
            case "pxor": operation = "eor"; break;
            case "por": operation = "orr"; break;
            case "pand": operation = "and"; break;
            case "pcmpeqb": case "pcmpeqw": operation = "cmeq"; break;
            case "pminub": operation = "umin"; break;
            case "psubusb": operation = "uqsub"; break;
            default: throw Untranslated("an unknown instruction");
        }
        Put(operation, left + elements + ", " + left + elements + ", " + right + elements);
    }

    // ---- Data ------------------------------------------------------------------------------------------------------

    /// <summary>How each object format names the sections that all sources use.</summary>
    /// <param name="name">NASM's name.</param>
    /// <returns>The directive that begins it. A name of its own only Windows' resources have.</returns>
    private string SectionDirective(string name)
    {
        switch (name)
        {
            case ".rodata": return "RODATA";
            case ".data": return ".data";
            // Mach-O has to be told that the section is empty, or the zeros would be in the file.
            case ".bss": return system == "osx" ? ".section __DATA,__bss,zerofill" : ".bss";
            default: return ".section " + name + (system == "win" ? ",\"dr\"" : "");
        }
    }

    /// <summary>Writes one section of data.</summary>
    /// <param name="name">NASM's name of it.</param>
    /// <exception cref="UntranslatedException">An element has no translation.</exception>
    private void WriteSection(string name)
    {
        output.Append('\n').Append(SectionDirective(name)).Append("\n    .p2align ").Append(Log2(SectionAlignment)).Append('\n');
        section = name;
        foreach (DataItem item in data[name])
        {
            file = item.File;
            line = item.Line;
            offset = item.Offset;
            if (item.Label != null)
            {
                if (globals.Contains(item.Label))
                    output.Append("    .globl ").Append(Symbol(item.Label)).Append('\n')
                        // Known to the program's other files, exported from no image.
                        .Append(system == "osx" ? "    .private_extern _" + item.Label + "\n" : system == "linux" ? "    .hidden " + item.Label + "\n" : "");
                output.Append(Symbol(item.Label)).Append(":\n");
            }
            else if (item.Written == null)
                output.Append("    .space ").Append(item.Count).Append('\n');
            else
                for (long time = 0; time < item.Count; time++)
                    WriteElements(item);
        }
    }

    /// <summary>Writes the elements of one line of data: bytes as text where they are one, the rest as numbers.</summary>
    /// <param name="item">The line.</param>
    /// <exception cref="UntranslatedException">An element is no number, text or address.</exception>
    private void WriteElements(DataItem item)
    {
        var bytes = new List<byte>();
        foreach (string element in item.Written)
        {
            if (Text(element) == null)
            {
                Match relative = Regex.Match(element, @"^(.*\S)\s+wrt\s+\.\.imagebase$");
                Linear value = Evaluate(relative.Success ? relative.Groups[1].Value : element, item.Scope);
                if (value.Plus != null && value.Minus == null && value.Registers == null)
                {
                    WriteBytes(bytes);
                    string target = (codeLabels.ContainsKey(value.Plus.Name) ? CodeLabel(value.Plus.Name) : Symbol(value.Plus.Name)) +
                        (value.Number == 0 ? "" : "+" + value.Number);
                    if (relative.Success && item.Size == 4)
                        output.Append("    .rva ").Append(target).Append('\n');
                    else if (!relative.Success && item.Size == 8)
                        output.Append("    .quad ").Append(target).Append('\n');
                    else
                        throw Untranslated("an address in " + item.Size + " bytes");
                    continue;
                }
            }
            bytes.AddRange(Bytes(element, item.Size, item.Scope));
        }
        WriteBytes(bytes);
    }

    /// <summary>Writes bytes and forgets them: as text where they can be read, else as numbers.</summary>
    /// <param name="bytes">The bytes; empty afterwards.</param>
    private void WriteBytes(List<byte> bytes)
    {
        for (int start = 0; start < bytes.Count;)
        {
            int length = 0;
            while (start + length < bytes.Count && bytes[start + length] >= 32 && bytes[start + length] < 127)
                length++;
            if (length >= 4)
                output.Append("    .ascii \"").Append(Encoding.ASCII.GetString(bytes.GetRange(start, length).ToArray())
                    .Replace("\\", "\\\\").Replace("\"", "\\\"")).Append("\"\n");
            else
            {
                length = Math.Min(16, bytes.Count - start);
                // Stop where a text begins.
                for (int next = 1; next + 4 <= length; next++)
                    if (bytes.Skip(start + next).Take(4).All(each => each >= 32 && each < 127))
                        length = next;
                output.Append("    .byte ").Append(string.Join(", ", bytes.Skip(start).Take(length).Select(each => "0x" + each.ToString("x2")))).Append('\n');
            }
            start += length;
        }
        bytes.Clear();
    }

    /// <summary>The text of an element of data, when it is one.</summary>
    /// <param name="element">The element as written.</param>
    /// <returns>What is between its quotes, or null for a number.</returns>
    private static string Text(string element)
    {
        Match wide = WidePattern.Match(element);
        if (wide.Success)
            element = wide.Groups[1].Value;
        return element.Length >= 2 && (element[0] == '\'' || element[0] == '"') && element[element.Length - 1] == element[0] &&
            element.IndexOf(element[0], 1) == element.Length - 1 ? element.Substring(1, element.Length - 2) : null;
    }

    /// <summary>How NASM writes a text of UTF-16 units once it has preprocessed.</summary>
    private static readonly Regex WidePattern = new Regex(@"^__\?utf16\?__\((.*)\)$");

    /// <summary>The bytes of an element of data.</summary>
    /// <param name="element">The element as written.</param>
    /// <param name="size">The bytes of one element.</param>
    /// <param name="within">
    /// The label that local names belong to, or null while the file is still being read: then only how many bytes there are
    /// counts, because a name may be defined further down.
    /// </param>
    /// <returns>The bytes, the lowest first.</returns>
    /// <exception cref="UntranslatedException">A text stands where numbers belong, or a number does not fit.</exception>
    private IEnumerable<byte> Bytes(string element, int size, string within = null)
    {
        string text = Text(element);
        bool wide = WidePattern.IsMatch(element);
        // A short text in a larger element is a number to NASM; the sources have none but in db and, in UTF-16, dw.
        if (text != null && size != (wide ? 2 : 1))
            throw Untranslated("a text in elements of " + size + " bytes");
        if (text != null)
            return wide ? Encoding.Unicode.GetBytes(text) : Encoding.UTF8.GetBytes(text);
        if (within == null)
            return new byte[size];
        long number = Number(element, within);
        if (size < 8 && (number >= 1L << 8 * size || number < -(1L << 8 * size - 1)))
            throw Untranslated("does not fit: " + element);
        return Enumerable.Range(0, size).Select(index => (byte)(number >> 8 * index)).ToArray();
    }
}

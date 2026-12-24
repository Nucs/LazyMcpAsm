using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace LazyMcpAsm.Tests;

/// <summary>What holds for the whole test process.</summary>
internal static class TestProcess
{
    /// <summary>
    /// Gives .NET's thread pool its threads at once. By itself it starts with one per processor and adds one or two a
    /// second, and tests that block some (waiting for processes) then starve the C# proxy's own tests, which run in this
    /// process and need the pool: on a machine with four processors those ran into their timeouts.
    /// </summary>
    [ModuleInitializer]
    internal static void Initialize() => ThreadPool.SetMinThreads(64, 64);
}

/// <summary>
/// Tests that run one at a time, after all others: they hand out inheritable handles, which a process another test
/// starts at that moment would inherit, or they measure, which others would disturb.
/// </summary>
[CollectionDefinition(Name, DisableParallelization = true)]
public sealed class Alone
{
    /// <summary>The collection's name.</summary>
    public const string Name = "alone";
}

/// <summary>
/// Windows calls .NET has no wrapper for: starting a process on pipe handles of the test's choice, jobs, and the
/// kernel's own numbers about a process.
/// </summary>
internal static unsafe class RawProcess
{
    /// <summary>What the kernel knows about one process at one moment.</summary>
    /// <param name="Commit">Private bytes committed.</param>
    /// <param name="PrivateWorkingSet">Bytes in memory that nobody else shares: what the process costs in RAM.</param>
    /// <param name="WorkingSet">Bytes in memory, shared ones included.</param>
    /// <param name="Threads">Its threads.</param>
    /// <param name="Handles">Its handles.</param>
    /// <param name="Switches">Context switches of its threads so far.</param>
    /// <param name="Cycles">CPU cycles it used so far.</param>
    internal readonly record struct Row(long Commit, long PrivateWorkingSet, long WorkingSet, int Threads, int Handles, long Switches, long Cycles);

    /// <summary>
    /// Opens the child's end of a named pipe the way a client may hand it over.
    /// </summary>
    /// <param name="name">The pipe's name, without the prefix.</param>
    /// <param name="read">Whether the child reads from it, or writes to it.</param>
    /// <param name="overlapped">Whether the handle is opened for overlapped use.</param>
    /// <param name="message">Whether it reads whole messages.</param>
    /// <returns>An inheritable handle; close it after the start, or the pipe never ends.</returns>
    /// <exception cref="Win32Exception">The pipe cannot be opened so.</exception>
    public static SafeFileHandle OpenPipe(string name, bool read, bool overlapped, bool message)
    {
        var security = new SecurityAttributes { Length = sizeof(SecurityAttributes), Inherit = 1 };
        var handle = CreateFileW($@"\\.\pipe\{name}", read ? 0x80000100u : 0x40000080u, 0, &security, 3, overlapped ? 0x40000000u : 0, 0);
        if (handle.IsInvalid)
        {
            throw new Win32Exception();
        }

        var mode = 2; // PIPE_READMODE_MESSAGE
        if (message && read && SetNamedPipeHandleState(handle, &mode, null, null) == 0)
        {
            throw new Win32Exception();
        }

        return handle;
    }

    /// <summary>
    /// Starts a process with exactly these standard handles and no window.
    /// </summary>
    /// <param name="program">Its path.</param>
    /// <param name="arguments">Its arguments.</param>
    /// <param name="input">Its stdin, inheritable.</param>
    /// <param name="output">Its stdout, inheritable; also its stderr.</param>
    /// <returns>The process.</returns>
    /// <exception cref="Win32Exception">Windows did not start it.</exception>
    public static Process Start(string program, string[] arguments, SafeHandle input, SafeHandle output)
    {
        var line = string.Join(' ', arguments.Prepend(program).Select(CRuntime.Quote)) + "\0";
        var startup = new StartupInfo { Size = sizeof(StartupInfo), Flags = 0x100, Input = input.DangerousGetHandle(), Output = output.DangerousGetHandle(), Error = output.DangerousGetHandle() };
        ProcessInformation information;
        fixed (char* text = line.ToCharArray())
        {
            if (CreateProcessW(null, text, null, null, 1, 0x08000000, null, null, &startup, &information) == 0)
            {
                throw new Win32Exception();
            }
        }

        var process = Process.GetProcessById(information.Id);
        _ = process.SafeHandle; // opened now, so that its exit code can be read later
        CloseHandle(information.Process);
        CloseHandle(information.Thread);
        return process;
    }

    /// <summary>
    /// Puts a process into a job that limits its access to other windows, as a sandbox around a client may.
    /// </summary>
    /// <param name="process">The process.</param>
    /// <returns>Whether Windows allowed it; not when the process is in a job already.</returns>
    public static bool PutIntoAJob(Process process)
    {
        var job = CreateJobObjectW(null, null);
        var limits = 1; // JOB_OBJECT_UILIMIT_HANDLES
        return SetInformationJobObject(job, 4, &limits, 4) != 0 && AssignProcessToJobObject(job, process.Handle) != 0;
    }

    /// <summary>
    /// Runs a thread in another process, as Windows and its tools do, and waits until it has left.
    /// </summary>
    /// <param name="process">The process; one that this one started.</param>
    /// <param name="function">What the thread calls: a function of kernel32 that takes one number, 0, and returns.</param>
    /// <exception cref="Win32Exception">Windows did not start the thread.</exception>
    /// <exception cref="TimeoutException">The thread stayed.</exception>
    public static void RunThread(Process process, string function)
    {
        // System libraries lie at the same address in every process until the next restart.
        var start = NativeLibrary.GetExport(NativeLibrary.Load("kernel32.dll"), function);
        using var thread = CreateRemoteThread(process.SafeHandle, null, 0, start, 0, 0, null);
        if (thread.IsInvalid)
        {
            throw new Win32Exception();
        }

        if (WaitForSingleObject(thread, 20_000) != 0)
        {
            throw new TimeoutException();
        }
    }

    /// <summary>
    /// Writes nothing into a pipe, which is not the same as not writing: the reader's call returns.
    /// </summary>
    /// <param name="pipe">The writer's end.</param>
    /// <returns>Whether Windows took it.</returns>
    public static bool WriteNothing(SafeHandle pipe)
    {
        byte none = 0;
        int written;
        return WriteFile(pipe, &none, 0, &written, null) != 0;
    }

    /// <summary>
    /// Counts the threads that run a program's own code. Windows adds threads of its own while a process loads DLLs or
    /// starts another process, one or two of them depending on its version, and takes them back after an idle minute; they
    /// are not the program's doing, and they start in ntdll.
    /// </summary>
    /// <param name="process">The program.</param>
    /// <returns>Its threads without Windows' own.</returns>
    public static int OwnThreads(System.Diagnostics.Process process)
    {
        // ntdll lies at the same address in every process until the machine restarts.
        using var self = System.Diagnostics.Process.GetCurrentProcess();
        var windows = self.Modules.Cast<System.Diagnostics.ProcessModule>().First(m => m.ModuleName.Equals("ntdll.dll", StringComparison.OrdinalIgnoreCase));
        process.Refresh();
        return process.Threads.Cast<System.Diagnostics.ProcessThread>().Count(thread =>
        {
            var handle = OpenThread(0x0040, 0, thread.Id); // THREAD_QUERY_INFORMATION
            if (handle == 0)
            {
                return false; // it has just ended
            }

            nint start = 0;
            var status = NtQueryInformationThread(handle, 9, &start, sizeof(nint), null); // ThreadQuerySetWin32StartAddress
            CloseHandle(handle);
            return status == 0 && (start < windows.BaseAddress || start >= windows.BaseAddress + windows.ModuleMemorySize);
        });
    }

    /// <summary>
    /// Asks the kernel about all processes at once.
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
                var status = NtQuerySystemInformation(5, memory, size, out _); // SystemProcessInformation
                if (status == unchecked((int)0xC0000004))
                {
                    continue; // it needs more room
                }

                if (status != 0)
                {
                    throw new Win32Exception(status);
                }

                var rows = new Dictionary<int, Row>();
                for (var p = memory; ; p += *(int*)p)
                {
                    var threads = *(int*)(p + 0x04);
                    long switches = 0;
                    for (var t = 0; t < threads; t++)
                    {
                        switches += *(uint*)(p + 0x100 + t * 0x50 + 0x40);
                    }

                    rows[(int)*(long*)(p + 0x50)] = new Row(*(long*)(p + 0xC8), *(long*)(p + 0x08), *(long*)(p + 0x90), threads, *(int*)(p + 0x60), switches, *(long*)(p + 0x18));
                    if (*(int*)p == 0)
                    {
                        return rows;
                    }
                }
            }
            finally
            {
                NativeMemory.Free(memory);
            }
        }
    }

    /// <summary>SECURITY_ATTRIBUTES.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        /// <summary>Its size.</summary>
        public int Length;

        /// <summary>No descriptor: the default one.</summary>
        public nint Descriptor;

        /// <summary>1 for an inheritable handle.</summary>
        public int Inherit;
    }

    /// <summary>STARTUPINFOW.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfo
    {
        /// <summary>Its size.</summary>
        public int Size;

        /// <summary>Unused: reserved, desktop, title.</summary>
        public nint Reserved, Desktop, Title;

        /// <summary>Unused: the window's place and size, the console's size and colors.</summary>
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
    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        /// <summary>Handles that the caller closes.</summary>
        public nint Process, Thread;

        /// <summary>Their ids.</summary>
        public int Id, ThreadId;
    }

    /// <summary>Win32 CreateFileW.</summary>
    /// <param name="name">Path.</param>
    /// <param name="access">GENERIC_*.</param>
    /// <param name="share">FILE_SHARE_*.</param>
    /// <param name="security">Inheritance.</param>
    /// <param name="creation">3 for OPEN_EXISTING.</param>
    /// <param name="flags">FILE_FLAG_*.</param>
    /// <param name="template">0.</param>
    /// <returns>The handle, or an invalid one.</returns>
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, int share, SecurityAttributes* security, int creation, uint flags, nint template);

    /// <summary>Win32 SetNamedPipeHandleState.</summary>
    /// <param name="pipe">The pipe.</param>
    /// <param name="mode">PIPE_READMODE_*.</param>
    /// <param name="count">Null.</param>
    /// <param name="timeout">Null.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int SetNamedPipeHandleState(SafeHandle pipe, int* mode, int* count, int* timeout);

    /// <summary>Win32 CreateProcessW.</summary>
    /// <param name="application">Null: the command line names it.</param>
    /// <param name="commandLine">Text Windows may write to.</param>
    /// <param name="processSecurity">Null.</param>
    /// <param name="threadSecurity">Null.</param>
    /// <param name="inherit">1 to pass inheritable handles on.</param>
    /// <param name="flags">CREATE_*.</param>
    /// <param name="environment">Null for this process's own.</param>
    /// <param name="folder">Null for this process's own.</param>
    /// <param name="startup">Handles.</param>
    /// <param name="information">The new process.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int CreateProcessW(char* application, char* commandLine, void* processSecurity, void* threadSecurity, int inherit, int flags, void* environment, char* folder, StartupInfo* startup, ProcessInformation* information);

    /// <summary>Win32 CloseHandle.</summary>
    /// <param name="handle">The handle.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int CloseHandle(nint handle);

    /// <summary>Win32 OpenThread.</summary>
    /// <param name="access">THREAD_*.</param>
    /// <param name="inherit">0.</param>
    /// <param name="thread">The thread's id.</param>
    /// <returns>A handle to close, or 0.</returns>
    [DllImport("kernel32.dll")]
    private static extern nint OpenThread(int access, int inherit, int thread);

    /// <summary>NtQueryInformationThread.</summary>
    /// <param name="thread">The thread.</param>
    /// <param name="kind">What to ask for.</param>
    /// <param name="data">Gets the answer.</param>
    /// <param name="length">Its size.</param>
    /// <param name="written">Null.</param>
    /// <returns>An NTSTATUS.</returns>
    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationThread(nint thread, int kind, void* data, int length, int* written);

    /// <summary>Win32 CreateRemoteThread.</summary>
    /// <param name="process">Where.</param>
    /// <param name="security">Null.</param>
    /// <param name="stack">0 for the usual size.</param>
    /// <param name="start">Address of its function in that process.</param>
    /// <param name="parameter">The function's argument.</param>
    /// <param name="flags">0 to run at once.</param>
    /// <param name="id">Null.</param>
    /// <returns>The thread, or an invalid handle.</returns>
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeWaitHandle CreateRemoteThread(SafeHandle process, void* security, nint stack, nint start, nint parameter, int flags, int* id);

    /// <summary>Win32 WaitForSingleObject.</summary>
    /// <param name="handle">What to wait for.</param>
    /// <param name="milliseconds">For how long at most.</param>
    /// <returns>0 when it happened.</returns>
    [DllImport("kernel32.dll")]
    private static extern int WaitForSingleObject(SafeHandle handle, int milliseconds);

    /// <summary>Win32 CreateJobObjectW.</summary>
    /// <param name="security">Null.</param>
    /// <param name="name">Null.</param>
    /// <returns>The job; it stays open as long as this process runs.</returns>
    [DllImport("kernel32.dll")]
    private static extern nint CreateJobObjectW(void* security, char* name);

    /// <summary>Win32 SetInformationJobObject.</summary>
    /// <param name="job">The job.</param>
    /// <param name="kind">4 for JobObjectBasicUIRestrictions.</param>
    /// <param name="information">The limits.</param>
    /// <param name="length">Their size.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int SetInformationJobObject(nint job, int kind, void* information, int length);

    /// <summary>Win32 AssignProcessToJobObject.</summary>
    /// <param name="job">The job.</param>
    /// <param name="process">The process.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int AssignProcessToJobObject(nint job, nint process);

    /// <summary>Win32 WriteFile.</summary>
    /// <param name="file">The pipe.</param>
    /// <param name="bytes">The bytes.</param>
    /// <param name="length">Their number.</param>
    /// <param name="written">How many were taken.</param>
    /// <param name="overlapped">Null.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int WriteFile(SafeHandle file, byte* bytes, int length, int* written, void* overlapped);

    /// <summary>NtQuerySystemInformation.</summary>
    /// <param name="kind">5 for all processes and their threads.</param>
    /// <param name="buffer">Room.</param>
    /// <param name="length">Its size.</param>
    /// <param name="needed">The size it would take.</param>
    /// <returns>An NTSTATUS.</returns>
    [DllImport("ntdll.dll")]
    private static extern int NtQuerySystemInformation(int kind, byte* buffer, int length, out int needed);
}

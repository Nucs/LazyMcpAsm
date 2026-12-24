using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace LazyMcp;

/// <summary>
/// A Windows job object that kills every process assigned to it when the job handle closes.
/// </summary>
/// <remarks>
/// <para>This is what keeps a backend from outliving its proxy: the job handle lives only in the lazymcp
/// process, so when lazymcp exits for any reason (session closed, killed by Task Manager, crashed), the
/// kernel closes the handle and terminates the backend with it. Without it, killing a session's MCP
/// child would orphan a node server that keeps its memory until reboot.</para>
/// <para>Nested jobs are fine on Windows 8+: MCP clients (libuv-based ones in particular) may already have
/// put lazymcp in a job of their own.</para>
/// </remarks>
internal sealed partial class JobObject : IDisposable
{
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JobObjectLimitKillOnJobClose = 0x2000;
    private const uint JobObjectLimitDieOnUnhandledException = 0x400;

    private nint _handle;

    /// <summary>Wraps an already configured job handle.</summary>
    /// <param name="handle">Owned job handle.</param>
    private JobObject(nint handle) => _handle = handle;

    /// <summary>
    /// Creates an anonymous job that kills its processes when this object is disposed or this process ends.
    /// </summary>
    /// <returns>The job; dispose it to kill everything assigned to it.</returns>
    /// <exception cref="Win32Exception">The job could not be created or configured.</exception>
    public static unsafe JobObject CreateKillOnClose()
    {
        var handle = CreateJobObjectW(0, null);
        if (handle == 0)
        {
            throw new Win32Exception(Marshal.GetLastPInvokeError());
        }

        var info = new JobObjectExtendedLimit
        {
            // DIE_ON_UNHANDLED_EXCEPTION: a crashing backend exits instead of waiting on a WER dialog
            // nobody will ever see, which would otherwise hold its memory indefinitely.
            BasicLimit = new JobObjectBasicLimit { LimitFlags = JobObjectLimitKillOnJobClose | JobObjectLimitDieOnUnhandledException },
        };
        if (!SetInformationJobObject(handle, JobObjectExtendedLimitInformation, &info, (uint)sizeof(JobObjectExtendedLimit)))
        {
            var error = Marshal.GetLastPInvokeError();
            CloseHandle(handle);
            throw new Win32Exception(error);
        }

        return new JobObject(handle);
    }

    /// <summary>
    /// Puts a started process into the job.
    /// </summary>
    /// <param name="process">The process to bind to this job's lifetime.</param>
    /// <exception cref="Win32Exception">Assignment failed (for example the process already exited).</exception>
    /// <exception cref="ObjectDisposedException">The job was already disposed.</exception>
    public void Assign(Process process)
    {
        ObjectDisposedException.ThrowIf(_handle == 0, this);
        if (!AssignProcessToJobObject(_handle, process.Handle))
        {
            throw new Win32Exception(Marshal.GetLastPInvokeError());
        }
    }

    /// <summary>Closes the job handle, which terminates every process still assigned to it.</summary>
    public void Dispose()
    {
        var handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0)
        {
            CloseHandle(handle);
        }
    }

    /// <summary>Win32 CreateJobObjectW.</summary>
    /// <param name="securityAttributes">Always 0 (default security).</param>
    /// <param name="name">Always <see langword="null"/> (anonymous job).</param>
    /// <returns>The job handle, or 0 on failure.</returns>
    [LibraryImport("kernel32.dll", SetLastError = true, StringMarshalling = StringMarshalling.Utf16)]
    private static partial nint CreateJobObjectW(nint securityAttributes, string? name);

    /// <summary>Win32 SetInformationJobObject.</summary>
    /// <param name="job">Job handle.</param>
    /// <param name="infoClass">Information class (9 = extended limits).</param>
    /// <param name="info">Pointer to the limit structure.</param>
    /// <param name="length">Size of the structure.</param>
    /// <returns><see langword="true"/> on success.</returns>
    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool SetInformationJobObject(nint job, int infoClass, JobObjectExtendedLimit* info, uint length);

    /// <summary>Win32 AssignProcessToJobObject.</summary>
    /// <param name="job">Job handle.</param>
    /// <param name="process">Process handle.</param>
    /// <returns><see langword="true"/> on success.</returns>
    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AssignProcessToJobObject(nint job, nint process);

    /// <summary>Win32 CloseHandle.</summary>
    /// <param name="handle">Handle to close.</param>
    /// <returns><see langword="true"/> on success.</returns>
    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseHandle(nint handle);

    /// <summary>JOBOBJECT_BASIC_LIMIT_INFORMATION (sequential layout reproduces the native x64 padding).</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectBasicLimit
    {
        /// <summary>PerProcessUserTimeLimit.</summary>
        public long PerProcessUserTimeLimit;

        /// <summary>PerJobUserTimeLimit.</summary>
        public long PerJobUserTimeLimit;

        /// <summary>LimitFlags (JOB_OBJECT_LIMIT_*).</summary>
        public uint LimitFlags;

        /// <summary>MinimumWorkingSetSize.</summary>
        public nuint MinimumWorkingSetSize;

        /// <summary>MaximumWorkingSetSize.</summary>
        public nuint MaximumWorkingSetSize;

        /// <summary>ActiveProcessLimit.</summary>
        public uint ActiveProcessLimit;

        /// <summary>Affinity.</summary>
        public nuint Affinity;

        /// <summary>PriorityClass.</summary>
        public uint PriorityClass;

        /// <summary>SchedulingClass.</summary>
        public uint SchedulingClass;
    }

    /// <summary>IO_COUNTERS.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        /// <summary>ReadOperationCount.</summary>
        public ulong ReadOperationCount;

        /// <summary>WriteOperationCount.</summary>
        public ulong WriteOperationCount;

        /// <summary>OtherOperationCount.</summary>
        public ulong OtherOperationCount;

        /// <summary>ReadTransferCount.</summary>
        public ulong ReadTransferCount;

        /// <summary>WriteTransferCount.</summary>
        public ulong WriteTransferCount;

        /// <summary>OtherTransferCount.</summary>
        public ulong OtherTransferCount;
    }

    /// <summary>JOBOBJECT_EXTENDED_LIMIT_INFORMATION.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectExtendedLimit
    {
        /// <summary>BasicLimitInformation.</summary>
        public JobObjectBasicLimit BasicLimit;

        /// <summary>IoInfo.</summary>
        public IoCounters IoInfo;

        /// <summary>ProcessMemoryLimit.</summary>
        public nuint ProcessMemoryLimit;

        /// <summary>JobMemoryLimit.</summary>
        public nuint JobMemoryLimit;

        /// <summary>PeakProcessMemoryUsed.</summary>
        public nuint PeakProcessMemoryUsed;

        /// <summary>PeakJobMemoryUsed.</summary>
        public nuint PeakJobMemoryUsed;
    }
}

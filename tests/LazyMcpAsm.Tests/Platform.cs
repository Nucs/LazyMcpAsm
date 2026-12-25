using System.Diagnostics;
using System.Runtime.InteropServices;

namespace LazyMcpAsm.Tests;

/// <summary>What differs between the systems the tests run on.</summary>
internal static class Platform
{
    /// <summary>Why a test of the C# proxy does not run: it stands on Windows' jobs and named pipes.</summary>
    public const string ReferenceIsForWindows = "the C# proxy runs on Windows only";

    /// <summary>
    /// The file name of a program on this system.
    /// </summary>
    /// <param name="name">The name without an extension.</param>
    /// <returns>The name with .exe on Windows, as it is elsewhere.</returns>
    public static string Program(string name) => OperatingSystem.IsWindows() ? name + ".exe" : name;

    /// <summary>
    /// Makes a folder for one test under the user's temporary folder.
    /// </summary>
    /// <param name="prefix">What its name begins with.</param>
    /// <returns>
    /// Its path without any link in it. macOS keeps temporary files behind one (/var), and what a program says about its
    /// own folder is always the real path.
    /// </returns>
    public static string NewFolder(string prefix)
    {
        var folder = Directory.CreateTempSubdirectory(prefix).FullName;
        return OperatingSystem.IsMacOS() && folder.StartsWith("/var/", StringComparison.Ordinal) ? "/private" + folder : folder;
    }

    /// <summary>
    /// The memory a process has to itself.
    /// </summary>
    /// <param name="process">The process.</param>
    /// <returns>
    /// Bytes: on Windows what it has committed; elsewhere what of it is in memory at this moment, the pages of its file
    /// included, because macOS tells nothing closer.
    /// </returns>
    public static long Memory(Process process)
    {
        process.Refresh();
        return OperatingSystem.IsWindows() ? process.PrivateMemorySize64 : process.WorkingSet64;
    }

    /// <summary>
    /// The files, pipes and other things a process holds open: what grows if a program forgets to close one.
    /// </summary>
    /// <param name="process">The process; what .NET remembers about it is fetched anew.</param>
    /// <returns>Their number: handles on Windows, file descriptors elsewhere. 0 once the process has gone.</returns>
    public static int OpenFiles(Process process)
    {
        process.Refresh();
        if (!OperatingSystem.IsMacOS())
        {
            return process.HandleCount;
        }

        // .NET says 0 for every process on macOS. So this asks as lsof does, for a list with 8 bytes per descriptor.
        var list = new byte[8 * 4096];
        return ProcessInfo(process.Id, 1, 0, list, list.Length) / 8;
    }

    /// <summary>
    /// Sends a signal, as a shell or a system that shuts down does. Not on Windows, which has none.
    /// </summary>
    /// <param name="process">The process.</param>
    /// <param name="signal">The signal's number: 1 (hang-up), 2 (Ctrl+C), 15 (please end).</param>
    /// <exception cref="InvalidOperationException">The process is not there any more.</exception>
    public static void Signal(Process process, int signal)
    {
        if (Kill(process.Id, signal) != 0)
        {
            throw new InvalidOperationException($"no signal {signal} for process {process.Id}: error {Marshal.GetLastPInvokeError()}");
        }
    }

    /// <summary>The C library's kill.</summary>
    /// <param name="process">The process id.</param>
    /// <param name="signal">The signal.</param>
    /// <returns>0 on success.</returns>
    [DllImport("libc", EntryPoint = "kill", SetLastError = true)]
    private static extern int Kill(int process, int signal);

    /// <summary>macOS's proc_pidinfo.</summary>
    /// <param name="process">The process id.</param>
    /// <param name="what">What to tell: 1 is PROC_PIDLISTFDS, its file descriptors.</param>
    /// <param name="argument">0 for that.</param>
    /// <param name="buffer">Receives the list.</param>
    /// <param name="size">The buffer's bytes. A longer list is cut there.</param>
    /// <returns>The bytes written, 0 or less when there is no such process.</returns>
    [DllImport("libproc", EntryPoint = "proc_pidinfo")]
    private static extern int ProcessInfo(int process, int what, ulong argument, byte[] buffer, int size);
}

using System.ComponentModel;
using System.Diagnostics;

namespace LazyMcpAsm.Tests;

/// <summary>
/// A process the tests ask about when it may be gone: a server, a companion or a server's child. Its id alone would
/// not do. Windows gives the id of a process that has gone to a new one, on a busy build machine within a second or
/// two, and a test would take that stranger for a server the proxy had left behind.
/// </summary>
/// <param name="Id">Its process id.</param>
/// <param name="SeenAt">
/// A local time at which it already ran, as close to its start as the test knows: the log's time of the event that
/// tells of the start, or the moment its id arrived. Whatever has the id and started later is another process.
/// </param>
internal readonly record struct KnownProcess(int Id, DateTime SeenAt)
{
    /// <summary>
    /// How far <see cref="SeenAt"/> may lie before the start and still mean the same process. The log's clock moves in
    /// steps of up to 16 ms while the start's time is exact, so an event can bear a time before the start it tells of.
    /// Linux and macOS count the start from the system's own, which .NET only knows roughly; but they give an id again
    /// after tens of thousands of others, so more room does no harm there.
    /// </summary>
    private static readonly TimeSpan ClockStep = TimeSpan.FromMilliseconds(OperatingSystem.IsWindows() ? 50 : 2000);

    /// <summary>
    /// Tells whether this very process still runs.
    /// </summary>
    /// <returns>True while it does; false once it has ended, also when another process has its id by now.</returns>
    public bool Runs()
    {
        try
        {
            using var process = Process.GetProcessById(Id);
            return !process.HasExited && process.StartTime <= SeenAt + ClockStep;
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception)
        {
            // Nothing has the id, or it ended while it was asked. The last kind is a refusal: what the tests start runs
            // as their own user and never refuses, so the id belongs to a stranger, such as a service.
            return false;
        }
    }

    /// <summary>
    /// Waits until this process has gone.
    /// </summary>
    /// <param name="seconds">How long.</param>
    /// <returns>Whether it went in time.</returns>
    public bool Leaves(double seconds = 10)
    {
        for (var watch = Stopwatch.StartNew(); Runs(); Thread.Sleep(5))
        {
            if (watch.Elapsed.TotalSeconds > seconds)
            {
                return false;
            }
        }

        return true;
    }
}

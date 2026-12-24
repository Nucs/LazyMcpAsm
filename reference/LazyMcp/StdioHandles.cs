using System.Runtime.InteropServices;

namespace LazyMcp;

/// <summary>
/// Keeps this process's own stdin/stdout/stderr handles out of every child process.
/// </summary>
/// <remarks>
/// <para>The MCP client hands lazymcp its pipe handles as inheritable handles. .NET's
/// <see cref="System.Diagnostics.Process.Start(System.Diagnostics.ProcessStartInfo)"/> creates children with
/// handle inheritance switched on (that is how it passes their redirected pipes), so without this every
/// backend - and every Chrome the backend launches - would also hold copies of the client's pipes.</para>
/// <para>That matters on the failure path: the client only sees end-of-file on lazymcp's stdout once every
/// holder of the write handle is gone. A backend that survived lazymcp (for example if its job object could
/// not be created) would keep the client waiting forever for an answer that can never come.</para>
/// </remarks>
internal static partial class StdioHandles
{
    private const int StdInputHandle = -10;
    private const int StdOutputHandle = -11;
    private const int StdErrorHandle = -12;
    private const uint HandleFlagInherit = 0x1;

    /// <summary>
    /// Clears the inherit flag on the three standard handles; call once at startup, before any child starts.
    /// </summary>
    /// <remarks>Never throws: a missing or invalid standard handle (GUI launch without pipes) is skipped.</remarks>
    public static void MakeNonInheritable()
    {
        foreach (var id in (ReadOnlySpan<int>)[StdInputHandle, StdOutputHandle, StdErrorHandle])
        {
            var handle = GetStdHandle(id);
            if (handle != 0 && handle != -1)
            {
                SetHandleInformation(handle, HandleFlagInherit, 0);
            }
        }
    }

    /// <summary>Win32 GetStdHandle.</summary>
    /// <param name="standardHandle">STD_INPUT_HANDLE, STD_OUTPUT_HANDLE or STD_ERROR_HANDLE.</param>
    /// <returns>The handle; 0 or INVALID_HANDLE_VALUE (-1) when there is none.</returns>
    [LibraryImport("kernel32.dll")]
    private static partial nint GetStdHandle(int standardHandle);

    /// <summary>Win32 SetHandleInformation.</summary>
    /// <param name="handle">Handle to change.</param>
    /// <param name="mask">Flags to change.</param>
    /// <param name="flags">New values of the masked flags.</param>
    /// <returns><see langword="true"/> on success.</returns>
    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetHandleInformation(nint handle, uint mask, uint flags);
}

using System.Text;

namespace LazyMcp;

/// <summary>
/// Append-only, size-capped event log shared by every lazymcp process of one server name.
/// </summary>
/// <remarks>
/// <para>lazymcp is a GUI-subsystem process with stdout reserved for MCP traffic, so this file is the
/// only place a failure can be reported. It records lifecycle events only (backend start, stop, crash,
/// cache refresh), never message contents: the predecessor of this proxy grew a debug log to 5.9 GB
/// by logging traffic from dozens of sessions into one file.</para>
/// <para>Dozens of processes append to the same file, so it is opened per write with shared access, and
/// when it passes the cap it is renamed to <c>.old</c> (one generation kept). Every failure is
/// swallowed: logging must never break the proxy.</para>
/// </remarks>
internal sealed class FileLog
{
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private readonly string? _path;
    private readonly long _capBytes;
    private readonly object _gate = new();
    private readonly int _processId = Environment.ProcessId;

    /// <summary>
    /// Creates a log writing to <paramref name="path"/>.
    /// </summary>
    /// <param name="path">Log file; <see langword="null"/> disables logging (tests).</param>
    /// <param name="capBytes">Size after which the file is rotated to <c>.old</c>.</param>
    public FileLog(string? path, long capBytes = 256 * 1024)
    {
        _path = path;
        _capBytes = capBytes;
    }

    /// <summary>A log that discards everything.</summary>
    public static FileLog Disabled { get; } = new(null);

    /// <summary>
    /// Appends one timestamped line tagged with this process id.
    /// </summary>
    /// <param name="message">Event text; keep it to one line.</param>
    /// <remarks>Never throws; a write that fails (file locked, disk full) is dropped.</remarks>
    public void Write(string message)
    {
        if (_path is null)
        {
            return;
        }

        lock (_gate)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
                var info = new FileInfo(_path);
                if (info.Exists && info.Length > _capBytes)
                {
                    // Another process may rotate at the same moment; losing that race is harmless.
                    try { File.Move(_path, _path + ".old", overwrite: true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                }

                var line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} [{_processId}] {message.ReplaceLineEndings(" ")}\n";
                // ReadWrite|Delete sharing: other lazymcp processes append (and rotate) concurrently.
                using var stream = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
                var bytes = Utf8NoBom.GetBytes(line);
                stream.Write(bytes, 0, bytes.Length);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}

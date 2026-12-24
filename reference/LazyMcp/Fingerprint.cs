using System.Security.Cryptography;
using System.Text;

namespace LazyMcp;

/// <summary>
/// Identifies one exact build of a backend server, so cached answers are discarded the moment the
/// server changes (new version installed, different flags, different node) without anyone having to
/// remember to clear a cache.
/// </summary>
internal static class Fingerprint
{
    /// <summary>How many folders up from an argument file to look for the package.json that owns it.</summary>
    private const int PackageSearchDepth = 8;

    /// <summary>
    /// Computes the fingerprint of a backend command line.
    /// </summary>
    /// <param name="command">Backend executable.</param>
    /// <param name="arguments">Backend arguments.</param>
    /// <returns>Uppercase hex SHA-256.</returns>
    /// <remarks>
    /// <para>Hashes the command line itself plus, for every part of it that names an existing file, that
    /// file's full path, size and last-write time, and the same for the nearest <c>package.json</c>
    /// above it. The package.json matters because an npm upgrade can leave a package's tiny bin shim
    /// byte-identical while everything it imports changed.</para>
    /// <para>Never throws: an unreadable file contributes only its path, which still changes the hash if
    /// the file later becomes readable.</para>
    /// </remarks>
    public static string Compute(string command, IReadOnlyList<string> arguments)
    {
        var text = new StringBuilder("lazymcp-fingerprint-v1\n");
        text.Append(command).Append('\n');
        foreach (var argument in arguments)
        {
            text.Append(argument).Append('\n');
        }

        foreach (var part in arguments.Prepend(command))
        {
            AppendFileStamp(text, part);
        }

        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text.ToString())));
    }

    /// <summary>
    /// Appends the identity of <paramref name="candidate"/> (and of its owning package.json) when it names a file.
    /// </summary>
    /// <param name="text">The accumulating fingerprint text.</param>
    /// <param name="candidate">A command-line part that may or may not be a file path.</param>
    private static void AppendFileStamp(StringBuilder text, string candidate)
    {
        try
        {
            // Flags (--x) and plain words are not files; checking them would only cost IO.
            if (candidate.StartsWith('-') || candidate.IndexOfAny(Path.GetInvalidPathChars()) >= 0 || !File.Exists(candidate))
            {
                return;
            }

            var file = new FileInfo(candidate);
            text.Append("file|").Append(file.FullName).Append('|').Append(file.Length).Append('|').Append(file.LastWriteTimeUtc.Ticks).Append('\n');

            var directory = file.Directory;
            for (var depth = 0; depth < PackageSearchDepth && directory is not null; depth++, directory = directory.Parent)
            {
                var package = new FileInfo(Path.Combine(directory.FullName, "package.json"));
                if (package.Exists)
                {
                    text.Append("package|").Append(package.FullName).Append('|').Append(package.Length).Append('|').Append(package.LastWriteTimeUtc.Ticks).Append('\n');
                    break;
                }
            }
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}

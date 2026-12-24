using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.RegularExpressions;

namespace LazyMcp;

/// <summary>
/// The parsed command line of one lazymcp instance: which backend MCP server it fronts, where that
/// server's answer cache and event log live, and how long the backend may sit idle before it is
/// stopped again.
/// </summary>
/// <remarks>
/// <para>Command line: <c>lazymcp --name &lt;id&gt; [--idle-minutes N] [--cache-dir DIR] [--log-dir DIR]
/// [--on-backend-start EXE [--on-backend-start-args TEMPLATE]] -- &lt;command&gt; [args...]</c>.</para>
/// <para>Everything after <c>--</c> is the backend command line and is passed through untouched, so a
/// backend flag can never be mistaken for a proxy option. The name keys the cache file and the log,
/// so two configurations that must not share cached answers need two names.</para>
/// </remarks>
/// <param name="Name">Identity of the fronted server; restricted to file-name-safe characters because it
/// becomes part of the cache and log file names.</param>
/// <param name="IdleTimeout">How long the backend may receive and send nothing (with no request in
/// flight) before it is stopped; <see cref="TimeSpan.Zero"/> keeps it running until the session ends.</param>
/// <param name="CacheDirectory">Folder holding <c>&lt;name&gt;.cache.json</c>.</param>
/// <param name="LogDirectory">Folder holding <c>&lt;name&gt;.log</c>.</param>
/// <param name="BackendCommand">Executable of the real MCP server (an absolute path avoids PATH surprises).</param>
/// <param name="BackendArguments">Arguments for <paramref name="BackendCommand"/>, verbatim.</param>
/// <param name="OnBackendStart">Companion started after every backend start (<c>--on-backend-start</c>
/// plus <c>--on-backend-start-args</c>), or <see langword="null"/> for none. Not part of the cache
/// fingerprint: it changes nothing the backend answers.</param>
internal sealed partial record ProxyOptions(
    string Name,
    TimeSpan IdleTimeout,
    string CacheDirectory,
    string LogDirectory,
    string BackendCommand,
    IReadOnlyList<string> BackendArguments,
    BackendStartHook? OnBackendStart = null)
{
    /// <summary>Default idle timeout: long enough to span a burst of tool calls with thinking in between,
    /// short enough that a session which used the tool once does not keep the server for hours.</summary>
    public static readonly TimeSpan DefaultIdleTimeout = TimeSpan.FromMinutes(15);

    /// <summary>Root of lazymcp's per-user state (<c>%LOCALAPPDATA%\LazyMcp</c>); the default cache and
    /// log folders live under it.</summary>
    public static string DefaultRoot { get; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LazyMcp");

    /// <summary>Path of this server's answer cache file.</summary>
    public string CacheFile => Path.Combine(CacheDirectory, Name + ".cache.json");

    /// <summary>Path of this server's event log file.</summary>
    public string LogFile => Path.Combine(LogDirectory, Name + ".log");

    /// <summary>
    /// Parses a lazymcp command line.
    /// </summary>
    /// <param name="args">The process arguments, as received by <c>Main</c>.</param>
    /// <param name="options">The parsed options when parsing succeeds; otherwise <see langword="null"/>.</param>
    /// <param name="error">A one-line explanation when parsing fails; otherwise <see langword="null"/>.</param>
    /// <returns><see langword="true"/> when the command line is valid and names a backend command.</returns>
    /// <remarks>Never throws: a bad command line is reported through <paramref name="error"/> because the
    /// process has no console to print to and must log the reason instead.</remarks>
    public static bool TryParse(
        IReadOnlyList<string> args,
        [NotNullWhen(true)] out ProxyOptions? options,
        [NotNullWhen(false)] out string? error)
    {
        options = null;
        string? name = null;
        var idle = DefaultIdleTimeout;
        var cacheDirectory = Path.Combine(DefaultRoot, "cache");
        var logDirectory = Path.Combine(DefaultRoot, "logs");
        string? hookCommand = null;
        string? hookArguments = null;

        var i = 0;
        for (; i < args.Count; i++)
        {
            var arg = args[i];
            if (arg == "--")
            {
                i++;
                break;
            }

            // Every option takes exactly one value; reading it here keeps the loop flat.
            if (i + 1 >= args.Count)
            {
                error = $"option '{arg}' needs a value (or is unknown); put the backend command after '--'";
                return false;
            }

            var value = args[++i];
            switch (arg)
            {
                case "--name":
                    name = value;
                    break;
                case "--idle-minutes":
                    if (!double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var minutes) || minutes < 0)
                    {
                        error = $"--idle-minutes must be a non-negative number, got '{value}'";
                        return false;
                    }

                    idle = TimeSpan.FromMinutes(minutes);
                    break;
                case "--cache-dir":
                    cacheDirectory = value;
                    break;
                case "--log-dir":
                    logDirectory = value;
                    break;
                case "--on-backend-start":
                    // Absolute only: a bare name would be looked up on whatever PATH the MCP client gave
                    // this process, so the program that gets the backend pid could change under us.
                    if (!Path.IsPathFullyQualified(value))
                    {
                        error = $"--on-backend-start needs an absolute path, got '{value}'";
                        return false;
                    }

                    hookCommand = value;
                    break;
                case "--on-backend-start-args":
                    hookArguments = value;
                    break;
                default:
                    error = $"unknown option '{arg}'";
                    return false;
            }
        }

        if (name is null || !SafeName().IsMatch(name))
        {
            error = "--name is required and may only contain letters, digits, '.', '_' and '-'";
            return false;
        }

        if (i >= args.Count)
        {
            error = "missing backend command: append '-- <command> [args...]'";
            return false;
        }

        if (hookArguments is not null && hookCommand is null)
        {
            error = "--on-backend-start-args needs --on-backend-start";
            return false;
        }

        var hook = hookCommand is null ? null : new BackendStartHook(hookCommand, hookArguments ?? string.Empty);
        options = new ProxyOptions(name, idle, cacheDirectory, logDirectory, args[i], args.Skip(i + 1).ToArray(), hook);
        error = null;
        return true;
    }

    /// <summary>File-name-safe server names (the name becomes part of two file names).</summary>
    /// <returns>The compiled pattern.</returns>
    [GeneratedRegex("^[A-Za-z0-9._-]{1,64}$")]
    private static partial Regex SafeName();
}

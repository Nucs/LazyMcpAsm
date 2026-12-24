namespace LazyMcp;

/// <summary>
/// A companion program lazymcp starts right after every backend start, given the new backend's process
/// id: the moment a server is about to do something that needs outside help (for chrome-devtools-mcp,
/// connecting to Chrome, which shows an "Allow remote debugging?" dialog) is known only to lazymcp.
/// </summary>
/// <remarks>
/// <para>The companion is started without a window and without redirected stdio, and is put into the
/// backend's kill-on-close job, so it can never outlive the backend it was started for. Its exit code is
/// ignored and a failure to start it is only logged: a companion must never stop a backend from serving.</para>
/// <para>It runs once per backend start, including restarts after an idle stop, and never for a
/// cold-start backend's later tool calls: anything that has to react to a later moment needs its own
/// trigger.</para>
/// <para>A backend start is that moment only when the backend started for a tool call. The proxy answers
/// what it can itself (handshake, lists, ping, Claude Code's <c>server/discover</c> probe) so that this holds;
/// the log names each start's request (<c>started (on demand: tools/call)</c>). While the
/// probe was still forwarded, every session started its backend, and with it the companion, at session start,
/// minutes before there was anything for it to do.</para>
/// </remarks>
/// <param name="Command">Absolute path of the companion executable (no PATH lookup, no shell).</param>
/// <param name="ArgumentsTemplate">Its command-line tail, passed verbatim after substituting
/// <c>{pid}</c> (backend process id) and <c>{name}</c> (the <c>--name</c> of this lazymcp). Quote the
/// placeholders yourself if a value could contain spaces; the server name cannot (it is file-name-safe).</param>
internal sealed record BackendStartHook(string Command, string ArgumentsTemplate)
{
    /// <summary>
    /// Builds the companion's command-line tail for one backend start.
    /// </summary>
    /// <param name="backendProcessId">The started backend's process id.</param>
    /// <param name="serverName">The server name lazymcp runs under.</param>
    /// <returns>The template with every <c>{pid}</c> and <c>{name}</c> replaced.</returns>
    public string FormatArguments(int backendProcessId, string serverName) =>
        ArgumentsTemplate
            .Replace("{pid}", backendProcessId.ToString(System.Globalization.CultureInfo.InvariantCulture), StringComparison.Ordinal)
            .Replace("{name}", serverName, StringComparison.Ordinal);
}

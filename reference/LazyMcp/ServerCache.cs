using System.Diagnostics.CodeAnalysis;
using System.Text.Json;

namespace LazyMcp;

/// <summary>
/// What one backend build answered to <c>initialize</c> and to its list methods, per MCP protocol
/// version, kept on disk so later sessions can be answered without starting the backend at all.
/// </summary>
/// <remarks>
/// <para>File format (compact JSON, one file per server name):
/// <c>{"fingerprint":"…","versions":{"2025-06-18":{"initialize":{…},"tools/list":{…}}}}</c>.
/// Answers are stored per requested protocol version because a server may answer different clients
/// (Claude Code, Codex) with different versions and shapes.</para>
/// <para>The stored values are the raw <c>result</c> objects exactly as the backend produced them, and
/// the file is written without indentation, so a value can be spliced into a stdio line as-is: an
/// indented value would contain newlines and break newline-delimited framing.</para>
/// <para>Many lazymcp processes share one file. Writes re-read the file and merge before replacing it
/// atomically, so a session recording one version does not erase another session's entries. The cache
/// is an optimization only: every IO failure is logged and swallowed, and a missing or unreadable file
/// just means the next session asks the real backend.</para>
/// </remarks>
internal sealed class ServerCache
{
    private readonly string? _path;
    private readonly string _fingerprint;
    private readonly FileLog _log;
    private readonly object _gate = new();
    private Dictionary<string, Dictionary<string, string>> _entries;

    /// <summary>
    /// Opens the cache for one backend build.
    /// </summary>
    /// <param name="path">Cache file; <see langword="null"/> keeps the cache in memory only.</param>
    /// <param name="fingerprint">The backend build's <see cref="Fingerprint"/>; entries written under any
    /// other fingerprint are ignored.</param>
    /// <param name="log">Where IO problems are reported.</param>
    public ServerCache(string? path, string fingerprint, FileLog log)
    {
        _path = path;
        _fingerprint = fingerprint;
        _log = log;
        _entries = Load();
    }

    /// <summary>
    /// Looks up a cached answer.
    /// </summary>
    /// <param name="protocolVersion">The protocol version the client requested in its initialize.</param>
    /// <param name="method"><c>initialize</c> or a list method such as <c>tools/list</c>.</param>
    /// <param name="rawResult">The raw <c>result</c> JSON when found.</param>
    /// <returns><see langword="true"/> when an answer for this build, version and method exists.</returns>
    public bool TryGet(string protocolVersion, string method, [NotNullWhen(true)] out string? rawResult)
    {
        lock (_gate)
        {
            rawResult = null;
            return _entries.TryGetValue(protocolVersion, out var methods) && methods.TryGetValue(method, out rawResult);
        }
    }

    /// <summary>
    /// Stores an answer the real backend just gave and persists it if it changed.
    /// </summary>
    /// <param name="protocolVersion">The protocol version the client requested.</param>
    /// <param name="method">The answered method.</param>
    /// <param name="rawResult">The backend's raw <c>result</c> JSON (single line).</param>
    /// <remarks>Never throws; a failed write leaves the in-memory entry and logs the reason.</remarks>
    public void Record(string protocolVersion, string method, string rawResult)
    {
        lock (_gate)
        {
            if (_entries.TryGetValue(protocolVersion, out var known) && known.TryGetValue(method, out var existing) && existing == rawResult)
            {
                return;
            }

            if (!_entries.TryGetValue(protocolVersion, out var methods))
            {
                _entries[protocolVersion] = methods = new Dictionary<string, string>(StringComparer.Ordinal);
            }

            methods[method] = rawResult;
            Save(protocolVersion, method, rawResult);
        }
    }

    /// <summary>
    /// Reads the cache file, keeping only entries written under this build's fingerprint.
    /// </summary>
    /// <returns>Version → method → raw result; empty when the file is missing, unreadable or stale.</returns>
    private Dictionary<string, Dictionary<string, string>> Load()
    {
        var entries = new Dictionary<string, Dictionary<string, string>>(StringComparer.Ordinal);
        if (_path is null || !File.Exists(_path))
        {
            return entries;
        }

        try
        {
            using var document = JsonDocument.Parse(File.ReadAllBytes(_path));
            var root = document.RootElement;
            if (!root.TryGetProperty("fingerprint", out var fingerprint) || fingerprint.GetString() != _fingerprint ||
                !root.TryGetProperty("versions", out var versions) || versions.ValueKind != JsonValueKind.Object)
            {
                return entries;
            }

            foreach (var version in versions.EnumerateObject())
            {
                if (version.Value.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }

                var methods = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (var method in version.Value.EnumerateObject())
                {
                    methods[method.Name] = method.Value.GetRawText();
                }

                entries[version.Name] = methods;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            _log.Write($"cache unreadable, ignoring it: {ex.Message}");
        }

        return entries;
    }

    /// <summary>
    /// Merges the current file (other sessions may have added versions) with the new entry and
    /// atomically replaces the file.
    /// </summary>
    /// <param name="protocolVersion">Version of the entry that triggered the save.</param>
    /// <param name="method">Method of that entry.</param>
    /// <param name="rawResult">Its value, which wins over whatever the file holds for the same key.</param>
    private void Save(string protocolVersion, string method, string rawResult)
    {
        if (_path is null)
        {
            return;
        }

        var temp = $"{_path}.{Environment.ProcessId}.tmp";
        try
        {
            var merged = Load();
            foreach (var (version, methods) in _entries)
            {
                if (!merged.TryGetValue(version, out var target))
                {
                    merged[version] = target = new Dictionary<string, string>(StringComparer.Ordinal);
                }

                foreach (var (name, value) in methods)
                {
                    target.TryAdd(name, value);
                }
            }

            merged[protocolVersion][method] = rawResult;
            _entries = merged;

            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            using (var stream = new FileStream(temp, FileMode.Create, FileAccess.Write, FileShare.None))
            using (var writer = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = false }))
            {
                writer.WriteStartObject();
                writer.WriteString("fingerprint", _fingerprint);
                writer.WriteStartObject("versions");
                foreach (var (version, methods) in merged)
                {
                    writer.WriteStartObject(version);
                    foreach (var (name, value) in methods)
                    {
                        writer.WritePropertyName(name);
                        writer.WriteRawValue(value);
                    }

                    writer.WriteEndObject();
                }

                writer.WriteEndObject();
                writer.WriteEndObject();
            }

            // Replace in one step so a concurrent reader sees either the old or the new file, never half of one.
            File.Move(temp, _path, overwrite: true);
            _log.Write($"cache updated: {protocolVersion} {method}");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            _log.Write($"cache write failed (answers stay in memory only): {ex.Message}");
            try { File.Delete(temp); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }
}

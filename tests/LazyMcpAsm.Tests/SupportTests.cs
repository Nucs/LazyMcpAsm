namespace LazyMcpAsm.Tests;

/// <summary>Persistence rules of <see cref="ServerCache"/>.</summary>
public sealed class ServerCacheTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "lazymcp-tests", Guid.NewGuid().ToString("N"));

    /// <summary>Path of the cache file under test.</summary>
    private string CacheFile => Path.Combine(_directory, "s.cache.json");

    /// <summary>Answers recorded by one process are visible to the next one.</summary>
    [Fact]
    public void RecordedAnswers_SurviveReopening()
    {
        new ServerCache(CacheFile, "fp", FileLog.Disabled).Record("v1", "tools/list", """{"tools":[]}""");

        var reopened = new ServerCache(CacheFile, "fp", FileLog.Disabled);

        Assert.True(reopened.TryGet("v1", "tools/list", out var raw));
        Assert.Equal("""{"tools":[]}""", raw);
    }

    /// <summary>A different server build (fingerprint) must not be served stale answers.</summary>
    [Fact]
    public void AnotherFingerprint_SeesNothing()
    {
        new ServerCache(CacheFile, "fp-old", FileLog.Disabled).Record("v1", "tools/list", """{"tools":[]}""");

        var upgraded = new ServerCache(CacheFile, "fp-new", FileLog.Disabled);

        Assert.False(upgraded.TryGet("v1", "tools/list", out _));
    }

    /// <summary>Two sessions recording different protocol versions keep each other's entries.</summary>
    [Fact]
    public void ConcurrentWriters_MergeInsteadOfOverwriting()
    {
        var claude = new ServerCache(CacheFile, "fp", FileLog.Disabled);
        var codex = new ServerCache(CacheFile, "fp", FileLog.Disabled);

        claude.Record("2025-06-18", "initialize", """{"a":1}""");
        codex.Record("2025-03-26", "initialize", """{"b":2}""");

        var reopened = new ServerCache(CacheFile, "fp", FileLog.Disabled);
        Assert.True(reopened.TryGet("2025-06-18", "initialize", out _));
        Assert.True(reopened.TryGet("2025-03-26", "initialize", out _));
    }

    /// <summary>A damaged file is treated as empty instead of breaking the proxy.</summary>
    [Fact]
    public void CorruptFile_IsIgnored()
    {
        Directory.CreateDirectory(_directory);
        File.WriteAllText(CacheFile, "{ not json");

        var cache = new ServerCache(CacheFile, "fp", FileLog.Disabled);

        Assert.False(cache.TryGet("v1", "initialize", out _));
        cache.Record("v1", "initialize", "{}"); // and it can be rewritten
        Assert.True(new ServerCache(CacheFile, "fp", FileLog.Disabled).TryGet("v1", "initialize", out _));
    }

    /// <summary>Stored values are spliced into stdio lines, so the file must hold them on one line.</summary>
    [Fact]
    public void FileIsWrittenWithoutLineBreaks()
    {
        new ServerCache(CacheFile, "fp", FileLog.Disabled).Record("v1", "tools/list", """{"tools":[{"name":"x"}]}""");

        Assert.DoesNotContain('\n', File.ReadAllText(CacheFile));
    }

    /// <summary>Deletes the per-test folder.</summary>
    public void Dispose()
    {
        try
        {
            Directory.Delete(_directory, recursive: true);
        }
        catch (DirectoryNotFoundException)
        {
        }
    }
}

/// <summary>Command-line parsing of <see cref="ProxyOptions"/>.</summary>
public sealed class ProxyOptionsTests
{
    /// <summary>Skips the tests elsewhere: the paths in them are Windows'.</summary>
    public ProxyOptionsTests() => Assert.SkipUnless(OperatingSystem.IsWindows(), Platform.ReferenceIsForWindows);

    /// <summary>Every option, and backend flags after <c>--</c> left untouched.</summary>
    [Fact]
    public void FullCommandLine_IsParsed_AndBackendFlagsArePassedThrough()
    {
        var ok = ProxyOptions.TryParse(
            ["--name", "chrome-devtools", "--idle-minutes", "2.5", "--cache-dir", @"C:\c", "--log-dir", @"C:\l", "--", "node", "server.js", "--name", "x"],
            out var options, out var error);

        Assert.True(ok, error);
        Assert.Equal("chrome-devtools", options!.Name);
        Assert.Equal(TimeSpan.FromMinutes(2.5), options.IdleTimeout);
        Assert.Equal(@"C:\c\chrome-devtools.cache.json", options.CacheFile);
        Assert.Equal(@"C:\l\chrome-devtools.log", options.LogFile);
        Assert.Equal("node", options.BackendCommand);
        Assert.Equal(new[] { "server.js", "--name", "x" }, options.BackendArguments);
    }

    /// <summary>Defaults: 15-minute idle, folders under %LOCALAPPDATA%\LazyMcp.</summary>
    [Fact]
    public void Defaults_AreApplied()
    {
        Assert.True(ProxyOptions.TryParse(["--name", "s", "--", "node"], out var options, out _));

        Assert.Equal(ProxyOptions.DefaultIdleTimeout, options!.IdleTimeout);
        Assert.StartsWith(ProxyOptions.DefaultRoot, options.CacheFile);
        Assert.Empty(options.BackendArguments);
    }

    /// <summary>Bad command lines (attribute arguments cannot carry string arrays, hence member data).</summary>
    public static TheoryData<string[]> InvalidCommandLines => new()
    {
        new[] { "--", "node" },                                    // no name
        new[] { "--name", "a b", "--", "node" },                   // unsafe name (becomes a file name)
        new[] { "--name", "s" },                                   // no backend
        new[] { "--name", "s", "--" },                             // empty backend
        new[] { "--name", "s", "--idle-minutes", "-1", "--", "n" }, // negative idle
        new[] { "--name", "s", "--bogus", "1", "--", "n" },        // unknown option
        new[] { "--name", "s", "--on-backend-start", "watcher.exe", "--", "n" },           // hook not absolute
        new[] { "--name", "s", "--on-backend-start-args", "--client-pid {pid}", "--", "n" }, // args without a hook
    };

    /// <summary>The backend-start hook: absolute command plus an argument template, kept out of the backend
    /// command line.</summary>
    [Fact]
    public void BackendStartHook_IsParsed()
    {
        var ok = ProxyOptions.TryParse(
            ["--name", "chrome-devtools", "--on-backend-start", @"C:\bin\watcher.exe", "--on-backend-start-args", "--client-pid {pid} --server-name {name}", "--", "node", "s.js"],
            out var options, out var error);

        Assert.True(ok, error);
        Assert.Equal(new BackendStartHook(@"C:\bin\watcher.exe", "--client-pid {pid} --server-name {name}"), options!.OnBackendStart);
        Assert.Equal("node", options.BackendCommand);
        Assert.Equal(new[] { "s.js" }, options.BackendArguments);
    }

    /// <summary>Without the option there is no hook, and a hook without arguments gets an empty tail.</summary>
    [Fact]
    public void BackendStartHook_IsOptional_AndArgumentsDefaultToEmpty()
    {
        Assert.True(ProxyOptions.TryParse(["--name", "s", "--", "node"], out var none, out _));
        Assert.Null(none!.OnBackendStart);

        Assert.True(ProxyOptions.TryParse(["--name", "s", "--on-backend-start", @"C:\w.exe", "--", "node"], out var bare, out _));
        Assert.Equal(string.Empty, bare!.OnBackendStart!.ArgumentsTemplate);
    }

    /// <summary>Invalid command lines are rejected with a reason.</summary>
    /// <param name="args">A bad command line.</param>
    [Theory]
    [MemberData(nameof(InvalidCommandLines))]
    public void InvalidCommandLines_AreRejected(string[] args)
    {
        Assert.False(ProxyOptions.TryParse(args, out var options, out var error));
        Assert.Null(options);
        Assert.False(string.IsNullOrWhiteSpace(error));
    }
}

/// <summary>Classification of stdio lines by <see cref="JsonRpcLine"/>.</summary>
public sealed class JsonRpcLineTests
{
    /// <summary>Requests, notifications and responses are told apart; ids keep their raw form.</summary>
    [Fact]
    public void Kinds_AndIds_AreRecognized()
    {
        var request = JsonRpcLine.Parse("""{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{}}""", capturePayload: false);
        var notification = JsonRpcLine.Parse("""{"jsonrpc":"2.0","method":"notifications/initialized"}""", capturePayload: false);
        var response = JsonRpcLine.Parse("""{"jsonrpc":"2.0","id":"abc","result":{}}""", capturePayload: false);
        var error = JsonRpcLine.Parse("""{"jsonrpc":"2.0","id":7,"error":{"code":1,"message":"x"}}""", capturePayload: false);

        Assert.Equal(JsonRpcKind.Request, request.Kind);
        Assert.Equal("7", request.IdRaw);
        Assert.Equal("n:7", request.IdKey);
        Assert.Equal(JsonRpcKind.Notification, notification.Kind);
        Assert.Equal(JsonRpcKind.Response, response.Kind);
        Assert.Equal("\"abc\"", response.IdRaw);
        Assert.Equal(JsonRpcLine.KeyOfString("abc"), response.IdKey);
        Assert.True(error.HasError);
    }

    /// <summary>Payload capture is opt-in, and the routing facts are read either way.</summary>
    [Fact]
    public void Payload_IsCapturedOnlyWhenAsked()
    {
        const string line = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","cursor":"c"}}""";

        var light = JsonRpcLine.Parse(line, capturePayload: false);
        var full = JsonRpcLine.Parse(line, capturePayload: true);

        Assert.Null(light.ParamsRaw);
        Assert.Equal("2025-06-18", light.ProtocolVersion);
        Assert.True(light.HasCursor);
        Assert.Contains("protocolVersion", full.ParamsRaw);
    }

    /// <summary>Anything that is not a single JSON-RPC object is Invalid, never an exception.</summary>
    /// <param name="line">A non-message line.</param>
    [Theory]
    [InlineData("not json")]
    [InlineData("[1,2]")]
    [InlineData("""{"jsonrpc":"2.0"}""")]
    [InlineData("""{"jsonrpc":"2.0","id":null,"result":{}}""")]
    public void NonMessages_AreInvalid(string line) =>
        Assert.Equal(JsonRpcKind.Invalid, JsonRpcLine.Parse(line, capturePayload: true).Kind);
}

/// <summary>Cache invalidation input of <see cref="Fingerprint"/>.</summary>
public sealed class FingerprintTests : IDisposable
{
    private readonly string _directory = Directory.CreateTempSubdirectory("lazymcp-fp-").FullName;

    /// <summary>The same command line over unchanged files hashes the same.</summary>
    [Fact]
    public void SameInputs_SameFingerprint() =>
        Assert.Equal(Fingerprint.Compute("node", ["a", "--b"]), Fingerprint.Compute("node", ["a", "--b"]));

    /// <summary>Changed flags change the fingerprint.</summary>
    [Fact]
    public void DifferentArguments_DifferentFingerprint() =>
        Assert.NotEqual(Fingerprint.Compute("node", ["a"]), Fingerprint.Compute("node", ["a", "--x"]));

    /// <summary>Upgrading the package that owns the entry script invalidates the cache, even if the script itself is unchanged.</summary>
    [Fact]
    public void ChangedOwningPackageJson_ChangesTheFingerprint()
    {
        var bin = Directory.CreateDirectory(Path.Combine(_directory, "pkg", "build", "bin")).FullName;
        var entry = Path.Combine(bin, "server.js");
        File.WriteAllText(entry, "// shim");
        var package = Path.Combine(_directory, "pkg", "package.json");
        File.WriteAllText(package, """{"version":"1.0.0"}""");
        var before = Fingerprint.Compute("node", [entry]);

        File.WriteAllText(package, """{"version":"1.0.1"}""");
        File.SetLastWriteTimeUtc(package, DateTime.UtcNow.AddMinutes(1));

        Assert.NotEqual(before, Fingerprint.Compute("node", [entry]));
    }

    /// <summary>Deletes the per-test folder.</summary>
    public void Dispose() => Directory.Delete(_directory, recursive: true);
}

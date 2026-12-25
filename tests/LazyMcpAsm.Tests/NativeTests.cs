using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using LazyMcpAsm.Native;

namespace LazyMcpAsm.Tests;

/// <summary>
/// Bytes that end exactly at a page nobody may touch, so that reading one byte too far is a crash and not a
/// silent success.
/// </summary>
internal sealed unsafe class GuardedText : IDisposable
{
    private const uint Reserve = 0x2000, Commit = 0x1000, Release = 0x8000, ReadWrite = 4; // Windows
    private const int ReadAndWrite = 3, Private = 2; // the other systems; what says "no file" is another number on macOS
    private static readonly int NoFile = OperatingSystem.IsMacOS() ? 0x1000 : 0x20;
    private readonly byte* _memory;
    private readonly int _size;

    /// <summary>
    /// Copies bytes in front of a guard page.
    /// </summary>
    /// <param name="bytes">The bytes; may be empty.</param>
    /// <exception cref="OutOfMemoryException">The system gave no memory.</exception>
    public GuardedText(ReadOnlySpan<byte> bytes)
    {
        var page = Environment.SystemPageSize; // 16 KB on Apple's processors
        var pages = (bytes.Length + page - 1) / page * page + page;
        _size = pages + page;
        if (OperatingSystem.IsWindows())
        {
            _memory = VirtualAlloc(null, (nuint)_size, Reserve, ReadWrite);
            if (_memory == null || VirtualAlloc(_memory, (nuint)pages, Commit, ReadWrite) == null)
            {
                throw new OutOfMemoryException();
            }
        }
        else
        {
            _memory = Map(null, (nuint)_size, ReadAndWrite, Private | NoFile, -1, 0);
            if ((nint)_memory == -1 || Protect(_memory + pages, (nuint)page, 0) != 0)
            {
                throw new OutOfMemoryException();
            }
        }

        Start = _memory + pages - bytes.Length;
        bytes.CopyTo(new Span<byte>(Start, bytes.Length));
    }

    /// <summary>Address of the first byte.</summary>
    public byte* Start { get; }

    /// <summary>Gives the pages back.</summary>
    public void Dispose()
    {
        if (OperatingSystem.IsWindows())
        {
            VirtualFree(_memory, 0, Release);
        }
        else
        {
            Unmap(_memory, (nuint)_size);
        }
    }

    /// <summary>The C library's mmap.</summary>
    /// <param name="address">Null for anywhere.</param>
    /// <param name="size">Bytes.</param>
    /// <param name="protection">PROT_*.</param>
    /// <param name="flags">MAP_*.</param>
    /// <param name="file">-1 for none.</param>
    /// <param name="offset">0.</param>
    /// <returns>The address, or -1.</returns>
    [DllImport("libc", EntryPoint = "mmap")]
    private static extern byte* Map(byte* address, nuint size, int protection, int flags, int file, nint offset);

    /// <summary>The C library's mprotect.</summary>
    /// <param name="address">The first page.</param>
    /// <param name="size">Bytes.</param>
    /// <param name="protection">0: nobody may touch them.</param>
    /// <returns>0 on success.</returns>
    [DllImport("libc", EntryPoint = "mprotect")]
    private static extern int Protect(byte* address, nuint size, int protection);

    /// <summary>The C library's munmap.</summary>
    /// <param name="address">What mmap returned.</param>
    /// <param name="size">The bytes it was asked for.</param>
    /// <returns>0 on success.</returns>
    [DllImport("libc", EntryPoint = "munmap")]
    private static extern int Unmap(byte* address, nuint size);

    /// <summary>Win32 VirtualAlloc.</summary>
    /// <param name="address">Where, or null.</param>
    /// <param name="size">Bytes.</param>
    /// <param name="type">MEM_*.</param>
    /// <param name="protect">PAGE_*.</param>
    /// <returns>The address, or null.</returns>
    [DllImport("kernel32.dll")]
    private static extern byte* VirtualAlloc(byte* address, nuint size, uint type, uint protect);

    /// <summary>Win32 VirtualFree.</summary>
    /// <param name="address">What VirtualAlloc returned.</param>
    /// <param name="size">0 for all of it.</param>
    /// <param name="type">MEM_RELEASE.</param>
    /// <returns>Nonzero on success.</returns>
    [DllImport("kernel32.dll")]
    private static extern int VirtualFree(byte* address, nuint size, uint type);
}

/// <summary>
/// The assembly's options code on a command line of the test's choice. The library holds one command line for all
/// callers, so an instance holds a lock until it is disposed.
/// </summary>
internal sealed unsafe class NativeOptions : IDisposable
{
    private static readonly Lock Turn = new();
    private readonly List<nint> _texts = [];
    private readonly long* _options;

    /// <summary>
    /// Parses arguments with the assembly, which gets them as the system would give them: on Windows quoted in one text,
    /// elsewhere as they are, with an environment that names no folder but the user's.
    /// </summary>
    /// <param name="arguments">The arguments behind the program's name.</param>
    public NativeOptions(params string[] arguments)
    {
        Turn.Enter();
        if (OperatingSystem.IsWindows())
        {
            _texts.Add(Marshal.StringToHGlobalUni("lazymcp.exe " + string.Join(' ', arguments.Select(CRuntime.Quote))));
            Exports.NativeCommandLine((ushort*)_texts[0]);
        }
        else
        {
            var table = (nint*)NativeMemory.AllocZeroed((nuint)(arguments.Length + 4), (nuint)sizeof(nint));
            string[] all = ["lazymcp", .. arguments];
            for (var i = 0; i < all.Length; i++)
            {
                _texts.Add(Marshal.StringToCoTaskMemUTF8(all[i]));
                table[i] = _texts[i];
            }

            var environment = table + all.Length + 1; // behind the 0 that ends the arguments
            _texts.Add(Marshal.StringToCoTaskMemUTF8("HOME=" + Environment.GetEnvironmentVariable("HOME")));
            environment[0] = _texts[^1];
            _texts.Add((nint)table);
            Exports.NativeArguments(all.Length, table, environment);
        }

        _options = Exports.NativeOptions();
    }

    /// <summary>
    /// Parses a whole command line with the assembly, on Windows, where one text is what a program gets.
    /// </summary>
    /// <param name="commandLine">The line, the program's name included.</param>
    /// <returns>The options.</returns>
    public static NativeOptions OfLine(string commandLine) => new(commandLine, whole: true);

    /// <summary>
    /// Parses a whole command line.
    /// </summary>
    /// <param name="commandLine">The line, the program's name included.</param>
    /// <param name="whole">Always true: it tells this constructor from the other one.</param>
    private NativeOptions(string commandLine, bool whole)
    {
        Assert.True(whole && OperatingSystem.IsWindows());
        Turn.Enter();
        _texts.Add(Marshal.StringToHGlobalUni(commandLine));
        Exports.NativeCommandLine((ushort*)_texts[0]);
        _options = Exports.NativeOptions();
    }

    /// <summary>Template of the error, or null for a valid line.</summary>
    public string? Error => _options[0] == 0 ? null : Marshal.PtrToStringUTF8((nint)_options[0]);

    /// <summary>--name.</summary>
    public string? Name => Field(2);

    /// <summary>The idle timeout in milliseconds.</summary>
    public long Idle => _options[3];

    /// <summary>The cache folder.</summary>
    public string? Cache => Field(4);

    /// <summary>The log folder.</summary>
    public string? Logs => Field(5);

    /// <summary>The companion.</summary>
    public string? Hook => Field(6);

    /// <summary>The companion's argument template.</summary>
    public string? HookArguments => Field(7);

    /// <summary>Index of the server's program in <see cref="Arguments"/>.</summary>
    public int First => (int)_options[8];

    /// <summary>All arguments, this program's name left out.</summary>
    public string[] Arguments => Enumerable.Range(0, (int)_options[9]).Select(i => Text(((long*)_options[10])[i])).ToArray();

    /// <summary>
    /// Computes the fingerprint of this command line.
    /// </summary>
    /// <returns>64 hexadecimal digits.</returns>
    public string Fingerprint()
    {
        var hex = stackalloc byte[64];
        Exports.NativeFingerprint(_options, hex);
        return Encoding.ASCII.GetString(hex, 64);
    }

    /// <summary>
    /// Looks an answer up in this command line's cache.
    /// </summary>
    /// <param name="version">Protocol version.</param>
    /// <param name="tag">1 initialize, 2 tools/list, 3 prompts/list, 4 resources/list, 5 resources/templates/list.</param>
    /// <returns>The raw result, or null.</returns>
    public string? Cached(string version, int tag)
    {
        var room = new byte[1 << 20];
        var key = Encoding.UTF8.GetBytes(version);
        fixed (byte* name = key, answer = room)
        {
            var length = Exports.NativeCached(name, (nuint)key.Length, tag, answer);
            return length < 0 ? null : Encoding.UTF8.GetString(room, 0, (int)length);
        }
    }

    /// <summary>
    /// Records an answer in this command line's cache.
    /// </summary>
    /// <param name="fingerprint">The fingerprint to record it under.</param>
    /// <param name="version">Protocol version.</param>
    /// <param name="tag">As for <see cref="Cached"/>.</param>
    /// <param name="result">The raw result.</param>
    public void Record(string fingerprint, string version, int tag, string result)
    {
        fixed (byte* hex = Encoding.ASCII.GetBytes(fingerprint), name = Encoding.UTF8.GetBytes(version), text = Encoding.UTF8.GetBytes(result))
        {
            var record = stackalloc long[] { (long)hex, (long)name, Encoding.UTF8.GetByteCount(version), tag, (long)text, Encoding.UTF8.GetByteCount(result) };
            Exports.NativeRecord(record);
        }
    }

    /// <summary>Frees the options and lets the next test take its turn.</summary>
    public void Dispose()
    {
        Exports.NativeFree(_options);
        foreach (var text in _texts)
        {
            if (OperatingSystem.IsWindows())
            {
                Marshal.FreeHGlobal(text);
            }
            else
            {
                NativeMemory.Free((void*)text); // the C library's memory, which .NET takes its own from there, too
            }
        }

        Turn.Exit();
    }

    /// <summary>
    /// Reads a text field.
    /// </summary>
    /// <param name="index">Its place in OPTIONS.</param>
    /// <returns>The text, or null.</returns>
    private string? Field(int index) => _options[index] == 0 ? null : Text(_options[index]);

    /// <summary>
    /// Reads text of the system: UTF-16 on Windows, UTF-8 elsewhere.
    /// </summary>
    /// <param name="address">Its address.</param>
    /// <returns>The text.</returns>
    private static string Text(long address) => (OperatingSystem.IsWindows() ? Marshal.PtrToStringUni((nint)address) : Marshal.PtrToStringUTF8((nint)address))!;
}

/// <summary>The assembly's hash, numbers, command line, fingerprint, cache and containers against .NET and the reference.</summary>
public sealed unsafe partial class NativeTests : IDisposable
{
    private readonly string _directory = Platform.NewFolder("lazymcp-native-");

    /// <summary>Every length up to four blocks, in pieces of every size: padding is where such code goes wrong.</summary>
    [Fact]
    public void Sha256_MatchesDotNet_ForEveryLengthAndPiece()
    {
        var data = new byte[260];
        new Random(1).NextBytes(data);
        var hex = stackalloc byte[64];
        fixed (byte* text = data)
        {
            for (var length = 0; length <= data.Length; length++)
            {
                Exports.NativeSha256(text, (nuint)length, (nuint)(1 + length % 70), hex);
                Assert.Equal(Convert.ToHexString(SHA256.HashData(data.AsSpan(0, length))), Encoding.ASCII.GetString(hex, 64));
            }
        }
    }

    /// <summary>--idle-minutes accepts what .NET accepts, and gives the same milliseconds.</summary>
    /// <param name="text">The option's value.</param>
    [Theory]
    [InlineData("15")]
    [InlineData("0")]
    [InlineData("2.5")]
    [InlineData("0.02")]
    [InlineData(".5")]
    [InlineData("5.")]
    [InlineData("1e1")]
    [InlineData("1.5E+2")]
    [InlineData("25e-2")]
    [InlineData(" 7 ")]
    [InlineData("+3")]
    [InlineData("-0")]
    [InlineData("-1")]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData(".")]
    [InlineData("1.2.3")]
    [InlineData("1e")]
    [InlineData("1e+")]
    [InlineData("e5")]
    [InlineData("15m")]
    [InlineData("1,5")]
    [InlineData("0x10")]
    [InlineData("--5")]
    [InlineData("0.0000000000000000000000001")]
    [InlineData("0.1666666666666666666666666666666")]
    public void IdleMinutes_AreReadLikeDotNet(string text)
    {
        var valid = double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out var minutes) && minutes >= 0;
        fixed (byte* bytes = (OperatingSystem.IsWindows() ? Encoding.Unicode : Encoding.UTF8).GetBytes(text + "\0"))
        {
            var milliseconds = Exports.NativeMinutes(bytes);
            // One millisecond of room: the assembly computes in decimal, a double cannot hold 0.02 exactly.
            Assert.True(valid ? Math.Abs(milliseconds - minutes * 60000) <= 1 : milliseconds == -1, $"'{text}' gave {milliseconds}");
        }
    }

    /// <summary>Command lines are split as the C runtime splits them, which is what .NET's Main receives.</summary>
    [Fact]
    public void Arguments_AreSplitLikeTheCRuntime()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "the other systems hand a program its arguments one by one");
        string[] pieces = ["a", "b c", " ", "  ", "\t", "\"", "\"\"", "\\", "\\\\", "\\\"", "\\\\\"", "é", "--name", "C:\\x y\\", "x"];
        var random = new Random(5);
        for (var i = 0; i < 20_000; i++)
        {
            var line = "\"C:\\Program Files\\lazymcp.exe\" " + string.Concat(Enumerable.Range(0, random.Next(0, 9)).Select(_ => pieces[random.Next(pieces.Length)]));
            using var native = NativeOptions.OfLine(line);
            Assert.True(CRuntime.Split(line).Skip(1).SequenceEqual(native.Arguments), $"line: {line}\nassembly: {string.Join(" | ", native.Arguments)}");
        }
    }

    /// <summary>Valid and invalid command lines give the reference's options, or its verdict.</summary>
    /// <param name="line">The command line behind the program's name.</param>
    [Theory]
    [InlineData("--name s -- node")]
    [InlineData("--name chrome-devtools --idle-minutes 2.5 --cache-dir C:\\c --log-dir \"C:\\l l\" -- node server.js --name x")]
    [InlineData("--name s --on-backend-start C:\\w.exe -- node")]
    [InlineData("--name s --on-backend-start \\\\server\\w.exe --on-backend-start-args \"--client-pid {pid} --server-name {name}\" -- node s.js")]
    [InlineData("--name s --name t -- node --")]
    [InlineData("-- node")]
    [InlineData("--name \"a b\" -- node")]
    [InlineData("--name s")]
    [InlineData("--name s --")]
    [InlineData("--name")]
    [InlineData("--name s --idle-minutes -1 -- n")]
    [InlineData("--name s --bogus 1 -- n")]
    [InlineData("--name s --on-backend-start watcher.exe -- n")]
    [InlineData("--name s --on-backend-start C:watcher.exe -- n")]
    [InlineData("--name s --on-backend-start \\watcher.exe -- n")]
    [InlineData("--name s --on-backend-start-args x -- n")]
    [InlineData("--name aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -- n")]
    [InlineData("--name aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -- n")]
    [InlineData("")]
    public void Options_MatchTheReference(string line)
    {
        // The rows are written as Windows' command lines, in which only quotes matter here.
        var arguments = OperatingSystem.IsWindows() ? CRuntime.Split("lazymcp.exe " + line).Skip(1).ToArray()
            : Quoted().Matches(line).Select(part => part.Value.Trim('"')).ToArray();
        var valid = ProxyOptions.TryParse(arguments, out var expected, out var error);

        using var native = new NativeOptions(arguments);

        Assert.True(valid == (native.Error is null), $"assembly: {native.Error}, reference: {error}");
        if (!valid)
        {
            // The same sentence, but for the argument it names.
            Assert.Equal(error!.Split('\'')[0], native.Error!.Split('\'')[0]);
            return;
        }

        Assert.Equal(expected!.Name, native.Name);
        Assert.Equal(expected.IdleTimeout.TotalMilliseconds, native.Idle);
        if (OperatingSystem.IsWindows() || line.Contains("-dir")) // the reference knows no other system's folders
        {
            Assert.Equal(expected.CacheDirectory, native.Cache);
            Assert.Equal(expected.LogDirectory, native.Logs);
        }

        Assert.Equal(expected.OnBackendStart?.Command, native.Hook);
        Assert.Equal(expected.OnBackendStart?.ArgumentsTemplate ?? "", native.HookArguments ?? "");
        Assert.Equal([expected.BackendCommand, .. expected.BackendArguments], native.Arguments.Skip(native.First));
    }

    /// <summary>
    /// The fingerprint is the reference's for every kind of command line, so an existing cache stays warm when the
    /// assembly replaces the C# proxy. It is also what tells one build of a server from the next.
    /// </summary>
    [Fact]
    public void Fingerprint_MatchesTheReference()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "its paths are Windows'; the next test has the others'");
        var deep = Directory.CreateDirectory(Path.Combine(_directory, "Pakét", "a", "b", "c", "d", "e", "f", "g", "h", "i")).FullName;
        var shallow = Path.Combine(_directory, "Pakét", "a", "server.js");
        var file = Path.Combine(deep, "index file.js");
        File.WriteAllText(file, "// entry");
        File.WriteAllText(shallow, "// shim");
        File.WriteAllText(Path.Combine(_directory, "Pakét", "package.json"), "{}");
        Directory.CreateDirectory(Path.Combine(_directory, "Pakét", "a", "b", "package.json")); // a folder of that name does not count
        var node = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "nodejs", "node.exe");
        // Other ways to a file: a folder that is a link needs no rights, a file that is one needs them on some machines.
        var (junction, link) = (Path.Combine(_directory, "junction"), Path.Combine(_directory, "link.js"));
        using (var shell = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("cmd.exe", $"/d /c mklink /J \"{junction}\" \"{deep}\"") { CreateNoWindow = true })!)
        {
            shell.WaitForExit();
        }

        Assert.True(File.Exists(Path.Combine(junction, "index file.js")));
        try
        {
            File.CreateSymbolicLink(link, file);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Then this name is one of a file that does not exist, which is a case of its own.
        }

        string[][] lines =
        [
            [Path.Combine(junction, "index file.js")], [junction], [link], [link, file],
            ["node"], ["node", "--flag", "plain", "a|b", ""], [Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/c"],
            [node, shallow, "--x=" + shallow], [node, file], [shallow.Replace('\\', '/')], [Path.Combine(deep, "..", "i", ".", "index file.js")],
            [_directory], [_directory + "\\"], [file + "\\"], [Path.Combine(_directory, "missing.js")], ["C:\\Windows\\win.ini"], ["C:\\PROGRA~1\\nodejs\\node.exe"],
            ["\ud800 lone"], [new string('x', 300)], ["http://localhost:1/x"], ["package.json"], ["\\\\localhost\\C$\\Windows\\win.ini"],
        ];
        foreach (var line in lines)
        {
            using var native = new NativeOptions(["--name", "s", "--", .. line]);
            Assert.Equal(line, native.Arguments.Skip(native.First));
            Assert.True(Fingerprint.Compute(line[0], line[1..]) == native.Fingerprint(), $"differs for {string.Join(" | ", line)}");
        }

        Directory.Delete(junction); // the link alone: removing the test's folder would stumble over it
    }

    /// <summary>
    /// The same on Linux and macOS, for every kind of command line without a link in it: the reference does not know that
    /// npm's commands are links there, and that the package they belong to is where such a link leads. Nor does it tell a
    /// device from a file, which is why /dev/null is not among them: its time changes whenever something uses it.
    /// </summary>
    [Fact]
    public void Fingerprint_MatchesTheReference_ForThePathsOfLinuxAndMacOS()
    {
        Assert.SkipWhen(OperatingSystem.IsWindows(), "the test before this one has Windows' paths");
        var root = Platform.NewFolder("lazymcp-native-");
        var deep = Directory.CreateDirectory(Path.Combine(root, "Pakét", "a", "b", "c", "d", "e", "f", "g", "h", "i")).FullName;
        var (shallow, file) = (Path.Combine(root, "Pakét", "a", "server.js"), Path.Combine(deep, "index file.js"));
        var node = SessionFolder.Server; // any program that is no link: those in /bin are, on Alpine
        File.WriteAllText(file, "// entry");
        File.WriteAllText(shallow, "// shim");
        File.WriteAllText(Path.Combine(root, "Pakét", "package.json"), "{}");
        Directory.CreateDirectory(Path.Combine(root, "Pakét", "a", "b", "package.json")); // a folder of that name does not count

        string[][] lines =
        [
            ["node"], ["node", "--flag", "plain", "a|b", ""], [node, "/c"], [node, shallow, "--x=" + shallow], [node, file],
            [Path.Combine(deep, "..", "i", ".", "index file.js")], [Path.Combine(deep, "..", "..", "..", "..", "..", "..", "..", "..", "server.js")], [deep + "//index file.js"],
            [root], [root + "/"], [file + "/"], [Path.Combine(root, "missing.js")], [new string('x', 300)], ["http://localhost:1/x"],
            ["package.json"], ["back\\slash"], ["/"], ["é日本😀"],
        ];
        foreach (var line in lines)
        {
            using var native = new NativeOptions(["--name", "s", "--", .. line]);
            Assert.Equal(line, native.Arguments.Skip(native.First));
            Assert.True(Fingerprint.Compute(line[0], line[1..]) == native.Fingerprint(), $"differs for {string.Join(" | ", line)}");
        }

        // A link: the fingerprint follows the package behind it, as npm leaves it at an upgrade.
        var link = Path.Combine(root, "my-server");
        File.CreateSymbolicLink(link, shallow);
        using (var native = new NativeOptions("--name", "s", "--", link))
        {
            var before = native.Fingerprint();
            File.WriteAllText(Path.Combine(root, "Pakét", "package.json"), "{\"changed\":true}");
            Assert.NotEqual(before, native.Fingerprint());
        }

        Directory.Delete(root, recursive: true);
    }

    /// <summary>A path longer than Windows' old limit is stamped like the reference stamps it.</summary>
    [Fact]
    public void Fingerprint_MatchesTheReference_ForALongPath()
    {
        var folder = Path.Combine(_directory, new string('d', 120), new string('e', 120));
        Directory.CreateDirectory(folder);
        var file = Path.Combine(folder, "server.js");
        File.WriteAllText(file, "// long");
        File.WriteAllText(Path.Combine(folder, "package.json"), "{}");
        using var native = new NativeOptions("--name", "s", "--", "node", file);
        var before = native.Fingerprint();
        Assert.Equal(Fingerprint.Compute("node", [file]), before);

        File.WriteAllText(Path.Combine(folder, "package.json"), "{\"changed\":true}");
        Assert.NotEqual(before, native.Fingerprint()); // so the file was really looked at
    }

    /// <summary>Answers written by either side are read by the other, and merging keeps every entry.</summary>
    [Fact]
    public void Cache_IsSharedWithTheReference()
    {
        var path = Path.Combine(_directory, "new", "folders", "s.cache.json");
        var build = Fingerprint.Compute("node", ["a"]);
        using var native = new NativeOptions("--name", "s", "--cache-dir", Path.GetDirectoryName(path)!, "--log-dir", _directory, "--", "node", "a");
        Assert.Null(native.Cached("v1", 2));

        native.Record(build, "v1", 1, """{"a":"é"}""");
        native.Record(build, "v1", 2, """{"tools":[{"name":"x"}]}""");
        native.Record(build, "v\\u0032", 2, "[]"); // a version written with an escape is the same version
        var reference = new ServerCache(path, build, FileLog.Disabled);
        Assert.True(reference.TryGet("v1", "initialize", out var one) && one == """{"a":"é"}""");
        Assert.True(reference.TryGet("v1", "tools/list", out var two) && two == """{"tools":[{"name":"x"}]}""");
        Assert.True(reference.TryGet("v2", "tools/list", out _));

        reference.Record("v1", "prompts/list", """{"prompts":[]}""");
        reference.Record("v1", "initialize", "{}");
        Assert.Equal("""{"prompts":[]}""", native.Cached("v1", 3));
        Assert.Equal("{}", native.Cached("v1", 1));
        Assert.Equal("""{"tools":[{"name":"x"}]}""", native.Cached("v1", 2));
        Assert.Equal("[]", native.Cached("v2", 2));
        Assert.Null(native.Cached("v3", 2));

        var before = File.ReadAllBytes(path);
        var written = File.GetLastWriteTimeUtc(path);
        native.Record(build, "v1", 1, "{}"); // nothing new: the file must not even be touched
        Assert.Equal(written, File.GetLastWriteTimeUtc(path));
        native.Record(build, "v1", 1, """{"b":2}""");
        native.Record(build, "v1", 1, "{}");
        Assert.Equal(before.Length, File.ReadAllBytes(path).Length); // replaced, never added twice
        Assert.Empty(Directory.GetFiles(Path.GetDirectoryName(path)!, "*.tmp"));
    }

    /// <summary>Answers of another build of the server are not used, and are replaced as a whole.</summary>
    [Fact]
    public void Cache_OfAnotherBuild_IsIgnoredAndReplaced()
    {
        var path = Path.Combine(_directory, "s.cache.json");
        new ServerCache(path, new string('0', 64), FileLog.Disabled).Record("v1", "tools/list", "{}");
        using var native = new NativeOptions("--name", "s", "--cache-dir", _directory, "--log-dir", _directory, "--", "node", "a");
        Assert.Null(native.Cached("v1", 2));

        native.Record(native.Fingerprint(), "v2", 2, "[1]");
        Assert.Null(native.Cached("v1", 2));
        Assert.Equal("[1]", native.Cached("v2", 2));
    }

    /// <summary>Whatever a cache file holds, reading it is harmless, and recording repairs it.</summary>
    /// <param name="content">The file's text; @F stands for the right fingerprint.</param>
    [Theory]
    [InlineData("")]
    [InlineData("{ not json")]
    [InlineData("[]")]
    [InlineData("{\"fingerprint\":5}")]
    [InlineData("{\"fingerprint\":\"@F\"}")]
    [InlineData("{\"fingerprint\":\"@F\",\"versions\":[]}")]
    [InlineData("{\"fingerprint\":\"@F\",\"versions\":{\"v1\":7,\"v2\":{\"tools/list\":[]}}}")]
    [InlineData("{\"fingerprint\":\"@F\",\"versions\":{}} trailing")]
    [InlineData("\ufeff{\"fingerprint\":\"@F\",\"versions\":{}}")]
    public void Cache_WithAnyContent_IsHarmlessAndRepaired(string content)
    {
        using var native = new NativeOptions("--name", "s", "--cache-dir", _directory, "--log-dir", _directory, "--", "node", "a");
        var path = Path.Combine(_directory, "s.cache.json");
        File.WriteAllText(path, content.Replace("@F", native.Fingerprint()));

        Assert.Null(native.Cached("v1", 2));
        native.Record(native.Fingerprint(), "v1", 2, "{\"x\":1}");

        Assert.Equal("{\"x\":1}", native.Cached("v1", 2));
        Assert.True(new ServerCache(path, native.Fingerprint(), FileLog.Disabled).TryGet("v1", "tools/list", out _));
    }

    /// <summary>
    /// However the bytes arrive, the same lines come out, and the byte behind each one is a newline; also when they are
    /// read into the owner's memory first, behind which nothing may be touched.
    /// </summary>
    [Fact]
    public void Lines_ComeOutTheSame_HoweverTheyArrive()
    {
        var random = new Random(9);
        var buffer = stackalloc long[6];
        for (var round = 0; round < 300; round++)
        {
            using var lent = new GuardedText(new byte[4096]);
            var expected = new List<string>();
            var stream = new StringBuilder();
            for (var i = random.Next(0, 12); i > 0; i--)
            {
                var line = new string((char)random.Next('a', 'z'), random.Next(4) == 0 ? random.Next(60_000, 200_000) : random.Next(0, 40));
                stream.Append(line).Append(random.Next(3) == 0 ? "\r\n" : "\n");
                if (line.Length > 0)
                {
                    expected.Add(line);
                }
            }

            var rest = random.Next(2) == 0 ? "" : "unfinished";
            var bytes = Encoding.ASCII.GetBytes(stream + rest);
            var actual = new List<string>();
            new Span<long>(buffer, 6).Clear();
            buffer[5] = round % 2 == 0 ? 0 : (long)lent.Start;
            long length, free;
            for (var at = 0; at < bytes.Length;)
            {
                var room = Exports.NativeRoom(buffer, &free);
                Assert.True(room != null && free >= (buffer[0] == buffer[5] ? 1 : 65_536));
                var count = (int)Math.Min(Math.Min(random.Next(2) == 0 ? random.Next(1, 50) : random.Next(1, 65_537), bytes.Length - at), free);
                bytes.AsSpan(at, count).CopyTo(new Span<byte>(room, (int)free));
                buffer[4] += count;
                at += count;
                for (byte* line; (line = Exports.NativeNext(buffer, &length)) != null;)
                {
                    Assert.Equal((byte)'\n', line[length]);
                    actual.Add(Encoding.ASCII.GetString(line, (int)length));
                }

                Exports.NativeCompact(buffer);
            }

            var last = Exports.NativeRest(buffer, &length);
            Assert.Equal(rest, last == null ? "" : Encoding.ASCII.GetString(last, (int)length));
            Exports.NativeRelease(buffer);
            Assert.Equal(expected, actual);
            Assert.True(buffer[0] == 0 && buffer[5] == (round % 2 == 0 ? 0 : (long)lent.Start)); // empty, and still lent
        }
    }

    /// <summary>The table of waiting ids does what a dictionary does, through growth, gaps and repeated ids.</summary>
    [Fact]
    public void WaitingIds_BehaveLikeADictionary()
    {
        var random = new Random(3);
        var expected = new Dictionary<string, int>();
        var table = stackalloc long[4];
        new Span<long>(table, 4).Clear();
        for (var i = 0; i < 30_000; i++)
        {
            var id = random.Next(2) == 0 ? random.Next(300).ToString() : $"\"{new string('k', random.Next(0, 90))}{random.Next(200)}\"";
            fixed (byte* text = Encoding.ASCII.GetBytes(id))
            {
                if (random.Next(100) < (i / 5000 % 2 == 0 ? 65 : 35)) // grows, then shrinks, and again
                {
                    Assert.Equal(1, Exports.NativeAdd(table, text, (nuint)id.Length, i % 6));
                    expected[id] = i % 6;
                }
                else
                {
                    var tag = Exports.NativeTake(table, text, (nuint)id.Length);
                    Assert.Equal(expected.Remove(id, out var known) ? known : -1, tag);
                }
            }

            Assert.Equal(expected.Count, table[3]);
        }

        Exports.NativeClear(table);
        Assert.Equal(0, table[0]);
    }

    /// <summary>An argument of a command line with nothing but quotes in it.</summary>
    /// <returns>The pattern.</returns>
    [GeneratedRegex("\"[^\"]*\"|[^ ]+")]
    private static partial Regex Quoted();

    /// <summary>Deletes the test's folder.</summary>
    public void Dispose()
    {
        try
        {
            Directory.Delete(_directory, recursive: true);
        }
        catch (IOException)
        {
        }
    }
}

/// <summary>The C runtime's own command-line parser, which NativeAOT and .NET hosts use, and quoting for it.</summary>
internal static unsafe class CRuntime
{
    private static readonly Lock Turn = new();

    /// <summary>
    /// Splits a command line with ucrtbase.dll.
    /// </summary>
    /// <param name="line">The command line, the program's name included.</param>
    /// <returns>The arguments, the program's name first.</returns>
    /// <remarks>The runtime keeps one command line per process, so calls take turns; it is put back afterwards.</remarks>
    public static string[] Split(string line)
    {
        lock (Turn)
        {
            var slot = CommandLineSlot();
            var before = *slot;
            fixed (char* text = line)
            {
                *slot = text;
                ConfigureArguments(1); // the arguments as they are, wildcards not expanded
                *slot = before;
            }

            var count = *CountSlot();
            var values = *ValuesSlot();
            var result = new string[count];
            for (var i = 0; i < count; i++)
            {
                result[i] = new string(values[i]);
            }

            return result;
        }
    }

    /// <summary>
    /// Quotes one argument so that <see cref="Split"/> gives it back.
    /// </summary>
    /// <param name="argument">The argument.</param>
    /// <returns>Its quoted form.</returns>
    public static string Quote(string argument)
    {
        var text = new StringBuilder("\"");
        var backslashes = 0;
        foreach (var c in argument)
        {
            if (c == '"')
            {
                text.Append('\\', backslashes + 1); // those before a quote count double, and the quote needs one
            }

            backslashes = c == '\\' ? backslashes + 1 : 0;
            text.Append(c);
        }

        return text.Append('\\', backslashes).Append('"').ToString();
    }

    /// <summary>ucrtbase: where the runtime keeps the process's command line.</summary>
    /// <returns>The slot's address.</returns>
    [DllImport("ucrtbase.dll", EntryPoint = "__p__wcmdln")]
    private static extern char** CommandLineSlot();

    /// <summary>ucrtbase: parses the command line into __wargv.</summary>
    /// <param name="mode">1 for unexpanded arguments.</param>
    /// <returns>0 on success.</returns>
    [DllImport("ucrtbase.dll", EntryPoint = "_configure_wide_argv")]
    private static extern int ConfigureArguments(int mode);

    /// <summary>ucrtbase: the number of arguments.</summary>
    /// <returns>Its address.</returns>
    [DllImport("ucrtbase.dll", EntryPoint = "__p___argc")]
    private static extern int* CountSlot();

    /// <summary>ucrtbase: the arguments.</summary>
    /// <returns>The address of the array's address.</returns>
    [DllImport("ucrtbase.dll", EntryPoint = "__p___wargv")]
    private static extern char*** ValuesSlot();
}

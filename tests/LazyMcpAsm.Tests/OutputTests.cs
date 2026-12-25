using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace LazyMcpAsm.Tests;

/// <summary>
/// How answers get to the client: whole and in order, however it reads and however small its pipe is, and as few
/// writes as possible, because each one wakes the client up.
/// </summary>
/// <remarks>
/// The proxy switches the client's pipe to "no wait" for a moment when the client waits with a read of its own. These
/// tests hold a second handle to that end of the pipe, which shows the mode it is left in.
/// They run alone, because a process that another test starts at the same time would inherit the ends of these pipes.
/// </remarks>
[Collection(Alone.Name)]
[SupportedOSPlatform("windows")]
public sealed class OutputTests : ProxyTest
{
    /// <summary>Skips the tests elsewhere: they stand on Windows' named pipes.</summary>
    public OutputTests() => Assert.SkipUnless(OperatingSystem.IsWindows(), "about Windows' named pipes");

    /// <summary>
    /// The greeting of a client that sends everything at once is answered with one write: its three answers are one
    /// message in a pipe that keeps messages apart.
    /// </summary>
    [Fact]
    public void GreetingInOnePiece_IsAnsweredWithOneWrite()
    {
        using var client = new RawClient(Folder, 65536, message: true);
        client.Send("""{"jsonrpc":"2.0","id":"probe","method":"server/discover","params":{"_meta":{}}}""", ProxySession.InitializeLine, Initialized, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}""");
        var lines = client.ReadMessage().Split('\n');
        Assert.Equal(4, lines.Length); // three, and nothing behind the last newline
        AssertError(lines[0], "probe", -32601, "Method not found");
        Assert.Equal($$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""", lines[1]);
        Assert.Equal($$"""{"jsonrpc":"2.0","id":1,"result":{{SessionFolder.CachedTools}}}""", lines[2]);
        Assert.Equal("", lines[3]);

        client.Send("""{"jsonrpc":"2.0","id":2,"method":"ping"}""");
        Assert.Equal("""{"jsonrpc":"2.0","id":2,"result":{}}""" + "\n", client.ReadMessage()); // nothing is held back alone
        client.End();
    }

    /// <summary>Many short answers go out together, in order, and none is lost where one group ends and the next begins.</summary>
    [Fact]
    public void ManyShortAnswers_KeepTheirOrder()
    {
        using var client = new RawClient(Folder, 65536, message: true);
        client.Send(Enumerable.Range(0, 900).Select(i => $$"""{"jsonrpc":"2.0","id":{{i}},"method":"ping"}""").ToArray());
        var (text, messages) = (new StringBuilder(), 0);
        for (; text.ToString().Count(c => c == '\n') < 900; messages++)
        {
            text.Append(client.ReadMessage());
        }

        Assert.Equal(Enumerable.Range(0, 900).Select(i => $$$"""{"jsonrpc":"2.0","id":{{{i}}},"result":{}}"""), text.ToString().Split('\n')[..^1]);
        Assert.InRange(messages, 1, 120); // eight in one write at least
        client.End();
    }

    /// <summary>
    /// What a server writes at once reaches the client at once: hundreds of short lines with a few writes, in order.
    /// </summary>
    [Fact]
    public void LinesAServerWritesTogether_GoOutTogether()
    {
        const int count = 400; // 35 KB: less than the pipe holds
        using var client = new RawClient(Folder, 65536, message: true);
        client.Send(ProxySession.InitializeLine, Initialized, $$"""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{ProxySession.ToolCall("burst", $$"""{"count":{{count}}}""")}}}""");
        Assert.Contains("\"cached\"", client.ReadMessage());
        var (text, messages) = (new StringBuilder(), 0);
        for (; text.ToString().Count(c => c == '\n') <= count; messages++)
        {
            text.Append(client.ReadMessage());
        }

        var lines = text.ToString().Split('\n');
        Assert.Equal(Enumerable.Range(0, count).Select(i => $$$"""{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":{{{i}}}}}"""), lines[..count]);
        Assert.Equal("burst", ProxySession.TextOf(lines[count]));
        Assert.Equal("", lines[count + 1]);
        Assert.InRange(messages, 1, 20); // one, unless Windows hands them to the proxy in pieces
        client.End();
    }

    /// <summary>
    /// A client waits with reads of any size, on pipes of any size, for answers that fit, just do not fit, or are far
    /// larger than both together. Every byte arrives, and the pipe waits again afterwards.
    /// </summary>
    /// <param name="buffer">The pipe's size.</param>
    /// <param name="read">The size of the client's reads, the first of which waits before the request is sent.</param>
    [Theory]
    [InlineData(65536, 1 << 20)]
    [InlineData(65536, 65536)]
    [InlineData(65536, 5000)]
    [InlineData(4096, 4096)]
    [InlineData(4096, 100_000)]
    [InlineData(4096, 100)]
    [InlineData(1, 70_000)]
    public void AnswersOfAnySize_ReachAClientThatWaits(int buffer, int read)
    {
        using var client = new RawClient(Folder, buffer, message: false);
        const int Frame = 38; // what a ping's answer has besides the characters of its id, the newline included
        foreach (var length in new[] { Frame + 1, 1023, 1024, 1025, read - 1, read, read + 1, buffer - 1, buffer, buffer + 1, read + buffer - 1, read + buffer, read + buffer + 1, 3 * (read + buffer), 300_000 })
        {
            if (length <= Frame)
            {
                continue;
            }

            var id = new string('i', length - Frame);
            var pending = client.BeginRead(read);
            client.Send($$"""{"jsonrpc":"2.0","id":"{{id}}","method":"ping"}""");
            var answer = client.ReadLine(pending, read);
            Assert.Equal(length, answer.Length + 1);
            Assert.Equal($$$"""{"jsonrpc":"2.0","id":"{{{id}}}","result":{}}""", answer);
            Assert.True(client.ProxyWaits(), $"the pipe was left in \"no wait\" mode after {length} bytes");
        }

        client.End();
    }

    /// <summary>The same for answers from the cache, which are written out of the cache file's memory.</summary>
    /// <param name="buffer">The pipe's size.</param>
    /// <param name="read">The size of the client's reads, the first of which waits before the request is sent.</param>
    [Theory]
    [InlineData(65536, 1 << 20)]
    [InlineData(65536, 0)]
    [InlineData(4096, 4096)]
    public void LargeCachedAnswers_ReachAClientThatWaits(int buffer, int read)
    {
        var tools = $$$"""{"tools":[{"name":"big","description":"{{{new string('d', 400_000)}}}"}]}""";
        using var client = new RawClient(Folder, buffer, message: false, tools);
        var pending = client.BeginRead(read);
        client.Send(ProxySession.InitializeLine, Initialized, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}""", """{"jsonrpc":"2.0","id":2,"method":"ping"}""");
        Assert.Equal($$"""{"jsonrpc":"2.0","id":0,"result":{{SessionFolder.CachedInitialize}}}""", client.ReadLine(pending, Math.Max(read, 4096)));
        Assert.Equal($$"""{"jsonrpc":"2.0","id":1,"result":{{tools}}}""", client.ReadLine(null, Math.Max(read, 4096)));
        Assert.Equal("""{"jsonrpc":"2.0","id":2,"result":{}}""", client.ReadLine(null, 4096));
        Assert.True(client.ProxyWaits());
        client.End();
    }

    /// <summary>
    /// A client that sends for a while before it reads is not waited for, and gets everything later, in order: the
    /// proxy answers 600,000 bytes into a pipe of 4,096.
    /// </summary>
    [Fact]
    public void ClientThatReadsLater_GetsEverythingInOrder()
    {
        using var client = new RawClient(Folder, 4096, message: false);
        var id = new string('x', 2000);
        for (var i = 0; i < 300; i++)
        {
            client.Send($$"""{"jsonrpc":"2.0","id":"{{i}} {{id}}","method":"ping"}"""); // would never return if the proxy waited
        }

        for (var i = 0; i < 300; i++)
        {
            Assert.Equal($$$"""{"jsonrpc":"2.0","id":"{{{i}}} {{{id}}}","result":{}}""", client.ReadLine(null, 65536));
        }

        Assert.True(client.ProxyWaits());
        client.End();
    }

    /// <summary>One proxy whose client reads in exactly the way a test wants.</summary>
    private sealed unsafe class RawClient : IDisposable
    {
        private static int _number;
        private readonly NamedPipeServerStream _toProxy;
        private readonly NamedPipeServerStream _fromProxy;
        private readonly SafeFileHandle _proxyEnd;
        private readonly Process _process;
        private readonly MemoryStream _rest = new();
        private byte[] _buffer = [];

        /// <summary>
        /// Starts a proxy with a warm cache.
        /// </summary>
        /// <param name="folder">Its cache and log.</param>
        /// <param name="size">Bytes of the pipe that carries its answers.</param>
        /// <param name="message">Whether that pipe keeps messages apart.</param>
        /// <param name="tools">The cached answer to tools/list, or null for the usual one.</param>
        public RawClient(SessionFolder folder, int size, bool message, string? tools = null)
        {
            var command = folder.Command();
            folder.Warm(command);
            if (tools is not null)
            {
                new ServerCache(Path.Combine(folder.Cache, "fake.cache.json"), Fingerprint.Compute(command[0], command[1..]), FileLog.Disabled).Record(SessionFolder.Version, "tools/list", tools);
            }

            var name = $"lazymcp-output-{Environment.ProcessId}-{Interlocked.Increment(ref _number)}";
            var mode = message ? PipeTransmissionMode.Message : PipeTransmissionMode.Byte;
            _toProxy = new NamedPipeServerStream(name + "-in", PipeDirection.Out, 1, PipeTransmissionMode.Byte, PipeOptions.None, 65536, 65536);
            _fromProxy = new NamedPipeServerStream(name + "-out", PipeDirection.In, 1, mode, PipeOptions.Asynchronous, size, size);
            using var input = RawProcess.OpenPipe(name + "-in", read: true, overlapped: false, message: false);
            _proxyEnd = RawProcess.OpenPipe(name + "-out", read: false, overlapped: false, message);
            _process = RawProcess.Start(ProxySession.PathOf(Proxy.Assembly), ["--name", "fake", "--cache-dir", folder.Cache, "--log-dir", folder.Logs, "--", .. command], input, _proxyEnd);
            _toProxy.WaitForConnection(); // both are connected already; .NET wants to be told
            _fromProxy.WaitForConnection();
        }

        /// <summary>
        /// Sends lines in one write.
        /// </summary>
        /// <param name="lines">The lines without newlines.</param>
        public void Send(params string[] lines) => _toProxy.Write(Encoding.UTF8.GetBytes(string.Join('\n', lines) + "\n"));

        /// <summary>
        /// Starts to wait for data before there is any, as clients do.
        /// </summary>
        /// <param name="size">The size of the read; 0 only waits for data, as Node does.</param>
        /// <returns>The read, for <see cref="ReadLine"/>.</returns>
        public Task<int> BeginRead(int size)
        {
            _buffer = new byte[size];
            return _fromProxy.ReadAsync(_buffer, 0, size);
        }

        /// <summary>
        /// Reads until a line is complete. What comes behind it is kept for the next call.
        /// </summary>
        /// <param name="pending">A read that waits already, or null.</param>
        /// <param name="size">The size of every further read.</param>
        /// <returns>The line without its newline.</returns>
        /// <exception cref="TimeoutException">Nothing came for 30 seconds.</exception>
        /// <exception cref="EndOfStreamException">The proxy closed its output.</exception>
        public string ReadLine(Task<int>? pending, int size)
        {
            while (true)
            {
                var bytes = _rest.GetBuffer().AsSpan(0, (int)_rest.Length);
                var newline = bytes.IndexOf((byte)'\n');
                if (newline >= 0 && pending is null)
                {
                    var line = Encoding.UTF8.GetString(bytes[..newline]);
                    var behind = bytes[(newline + 1)..].ToArray();
                    _rest.SetLength(0);
                    _rest.Write(behind);
                    return line;
                }

                pending ??= BeginRead(size);
                if (!pending.Wait(TimeSpan.FromSeconds(30)))
                {
                    throw new TimeoutException($"{_rest.Length} bytes came, and no newline");
                }

                if (pending.Result == 0 && _buffer.Length > 0)
                {
                    throw new EndOfStreamException();
                }

                _rest.Write(_buffer, 0, pending.Result);
                pending = null;
            }
        }

        /// <summary>
        /// Reads one message: what the proxy wrote with one write.
        /// </summary>
        /// <returns>Its text.</returns>
        public string ReadMessage()
        {
            var text = new MemoryStream();
            var buffer = new byte[200_000];
            do
            {
                using var patience = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                text.Write(buffer, 0, _fromProxy.ReadAsync(buffer, patience.Token).AsTask().GetAwaiter().GetResult());
            }
            while (!_fromProxy.IsMessageComplete);

            return Encoding.UTF8.GetString(text.ToArray());
        }

        /// <summary>
        /// Tells whether the proxy's end of the pipe is in the mode it was handed over in.
        /// </summary>
        /// <returns>True when a write to it waits for room.</returns>
        /// <remarks>The proxy switches back right after a write, which the client may see a moment earlier.</remarks>
        public bool ProxyWaits()
        {
            for (var i = 0; i < 200; i++)
            {
                uint state;
                Assert.NotEqual(0, GetNamedPipeHandleStateW(_proxyEnd, &state, null, null, null, null, 0));
                if ((state & 1) == 0)
                {
                    return true;
                }

                Thread.Sleep(5);
            }

            return false;
        }

        /// <summary>Ends the session and checks that nothing more comes.</summary>
        public void End()
        {
            _proxyEnd.Dispose(); // or the stream would not end with the proxy
            _toProxy.Dispose();
            Assert.True(_process.WaitForExit(20_000));
            Assert.Equal(0, _process.ExitCode);
            Assert.Equal(0, _rest.Length);
            Assert.Equal(0, _fromProxy.Read(new byte[10]));
        }

        /// <summary>Ends the proxy when the test did not.</summary>
        public void Dispose()
        {
            _proxyEnd.Dispose();
            _toProxy.Dispose();
            _fromProxy.Dispose();
            if (!_process.HasExited)
            {
                _process.Kill();
                _process.WaitForExit();
            }

            _process.Dispose();
            _rest.Dispose();
        }

        /// <summary>Win32 GetNamedPipeHandleStateW.</summary>
        /// <param name="pipe">Either end.</param>
        /// <param name="state">Receives PIPE_NOWAIT (1) and PIPE_READMODE_MESSAGE (2) for that end.</param>
        /// <param name="instances">Null.</param>
        /// <param name="collected">Null.</param>
        /// <param name="timeout">Null.</param>
        /// <param name="user">Null.</param>
        /// <param name="length">0.</param>
        /// <returns>Nonzero on success.</returns>
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern int GetNamedPipeHandleStateW(SafeHandle pipe, uint* state, uint* instances, uint* collected, uint* timeout, char* user, uint length);
    }
}

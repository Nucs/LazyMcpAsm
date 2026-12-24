# Changelog

The version is that of `lazymcp.exe`. It goes on from LazyMcp, the C# proxy this one replaces: 0.1 was C#, 0.2 the first one in assembly, and neither was published.

## 0.3.0

The first public release.

- A lazy stdio MCP proxy for Windows on x64, in x86-64 assembly: one file, no runtime. It answers the handshake and the lists of tools, prompts and resources from a cache, starts the real server at the first request that needs it, and stops it after 15 idle minutes.
- A drop-in replacement for LazyMcp: the same command line, cache file, log and answers. [The documentation](https://nucs.github.io/LazyMcpAsm/#compared-with-lazymcp) lists the cases in which it behaves better on purpose.
- A waiting copy holds as much memory as a program that does nothing (448 KB, and 452 KB for that program), and a session has its tool list 5.6 ms after the start, of which Windows needs 5.3 for any program. LazyMcp held 4,112 KB and took 20.7 ms. [How that was measured](https://nucs.github.io/LazyMcpAsm/#what-it-costs).
- New: a server may be named as MCP clients name it, `npx` and other command files on `PATH` included.

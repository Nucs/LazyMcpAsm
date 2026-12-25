# Changelog

The version is that of the program. It goes on from LazyMcp, the C# proxy this one replaces: 0.1 was C#, 0.2 the first one in assembly, and neither was published.

## 0.4.0

Linux, macOS and ARM64.

- Six programs instead of one: Windows, Linux and macOS, each for x64 and for ARM64. All have the same command line, cache file, answers and log events. [The documentation](https://nucs.github.io/LazyMcpAsm/#install) says which file is for what, and `install.sh` installs the right one on Linux and macOS.
- One source for all of them. The ARM64 programs are the x86-64 code, translated instruction by instruction when the project is built. Every program is tested on real machines of its kind before a release.
- On Linux the program is static and calls the kernel itself, so one file runs on every distribution, Alpine included. A waiting copy holds 60 KB in RAM there, 24 KB of them its own. It has one thread, also while a server runs.
- On Linux and macOS the cache, the log and the settings of a user's folders follow the system's own places, files are readable by their owner only, scripts work as servers, and a signal that ends lazymcp stops its server first. [Start and stop](https://nucs.github.io/LazyMcpAsm/#start-and-stop) has the details.
- The files of a release have new names. `lazymcp.exe` is now `lazymcp-win-x64.exe`; `install.ps1` picks it, and still installs it as `lazymcp.exe`.

## 0.3.0

The first public release.

- A lazy stdio MCP proxy for Windows on x64, in x86-64 assembly: one file, no runtime. It answers the handshake and the lists of tools, prompts and resources from a cache, starts the real server at the first request that needs it, and stops it after 15 idle minutes.
- A drop-in replacement for LazyMcp: the same command line, cache file, log and answers. [The documentation](https://nucs.github.io/LazyMcpAsm/#compared-with-lazymcp) lists the cases in which it behaves better on purpose.
- A waiting copy holds as much memory as a program that does nothing (448 KB, and 452 KB for that program), and a session has its tool list 5.6 ms after the start, of which Windows needs 5.3 for any program. LazyMcp held 4,112 KB and took 20.7 ms. [How that was measured](https://nucs.github.io/LazyMcpAsm/#what-it-costs).
- New: a server may be named as MCP clients name it, `npx` and other command files on `PATH` included.

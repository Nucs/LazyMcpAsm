# Contributing

Issues and pull requests are welcome. A bug report is easiest to follow with the server's log ([where it lies](https://nucs.github.io/LazyMcpAsm/#the-log)). It never holds what was said to the server.

## Build and test

The .NET 10 SDK is all you need. The assemblers and the linker come from NuGet with [AsmFoundation.Sdk](https://github.com/AsmFoundation/AsmSdk).

```sh
dotnet build src/LazyMcpAsm/LazyMcpAsm.asmproj -c Release     # all six programs, on any machine
dotnet test --solution LazyMcpAsm.slnx -c Release             # the tests, for the machine you are on
```

All six build in a few seconds, into `src/LazyMcpAsm/bin/Release/freestanding/<platform>`, or `libc` for macOS. For a single one, add its framework and platform, such as `-f freestanding -r linux-arm64`. One class of tests runs fastest from the test program itself:

```sh
tests/LazyMcpAsm.Tests/bin/Release/net10.0/<platform>/LazyMcpAsm.Tests -class LazyMcpAsm.Tests.LifetimeTests
```

That folder holds everything the tests need except the .NET 10 runtime. So you can build it here for a system you have elsewhere, in a container or a virtual machine, and run it there. The CI does the same:

```sh
dotnet build tests/LazyMcpAsm.Tests/LazyMcpAsm.Tests.csproj -c Release -r linux-musl-x64
```

After a change to what is answered where, to the cache or to the JSON reader, compare more random cases than a push does: on Windows, where the C# program runs, set `LAZYMCP_TWIN_SESSIONS` to 1000 and run `ParityTests` and `TwinTests`, or start the CI workflow by hand with that number. `ParityTests` also plays odd command lines, and the C# program writes about each of them into your own log folder, so that part runs only where `CI` or `LAZYMCP_THROWAWAY` is set.

A test that asks whether a server is gone asks a `KnownProcess`, never a bare process id. Windows gives the id of a process that has ended to a new one, on a busy build machine within two seconds, and the test would take that stranger for a server left behind.

A test that measures a waiting copy on Windows lets an empty program wait beside it. Windows sends threads of its own into every process now and then, so a round in which the empty program had one does not count. `-showLiveOutput` shows the numbers.

## What must stay true

There may be a hundred copies of this program on one computer, and nearly all of them wait. That decides most questions.

1. **A waiting copy owns nothing.** While no server runs there is one thread: on Windows in a read of zero bytes on stdin, elsewhere in a `poll` without a time limit. There is no timer, heap, buffer, parsed option, cache content or log handle. What a message needs is allocated for it and freed before the next wait. What must outlive a message goes into the few hundred bytes of `.bss` in `router.asm`. `RawStdioTests` holds the numbers for Windows: one thread, no context switch, no more commit than an empty program, at most 100 KB of its own in RAM. That goes for a copy whose server has been stopped, too, and for one that Windows has sent a thread into, which happens to every process now and then (`thread_event` in `main.win.asm` says when, and cleans up behind it). `UnixTests` does the same for Linux.
2. **Nothing looks regularly.** The idle stop is the time limit of the wait in which a server's own thread sleeps, or of the one `poll`, so it exists only while a server runs.
3. **No library but the system's own.** On Windows that is kernel32 and ntdll, which every process has anyway; each further DLL would cost every copy private pages. On Linux there is none: the program calls the kernel. On macOS it is the C library, below which Apple keeps nothing stable.
4. **Forward the original line.** Nothing is parsed that routing does not need, and nothing is written again. `json_message` returns pointers into the line. They die with the line, so what must last goes through `keep_text`.
5. **stdout belongs to the protocol.** Everything else goes to the log: what happened, never what was said.
6. **The main thread blocks on stdin and on nothing else.** It answers through `out_submit` and `out_direct`, which write only what the client's pipe takes at once. The rest is left to a short-lived thread on Windows, and to a queue elsewhere. Otherwise a client that writes a large request before it reads would wait for us while we wait for it. A server's output goes through `out_write`, which slows a fast server down to a slow client: on Windows it may block, in the server's own thread; elsewhere the server is not read while anything is queued. Lines that arrived together leave with one write (`out_hold` and `out_release` for our own answers, `pass_on` and `pass_end` for a server's), so whoever writes something that must come after them flushes them first.
7. **No blocking call under `router_lock`**, and on Linux and macOS none at all but `poll`: there is only the one thread.
8. **A server cannot be left behind.** On Windows it is born in a job object that ends it with us. Elsewhere it leads a process group of its own, which is told to leave as a whole, and on Linux the kernel ends it if we are killed. It inherits its three pipe ends and nothing else. Do not weaken any of this.
9. **A companion never blocks or breaks a server.** It is started outside the lock, a failed start is only logged, and its exit code is ignored.
10. **A server starts only for a request that needs it.** Clients ask every server about things at the start of a session, some of them things the server never offered. The table at the head of `router.asm` says what is answered where. When a client begins to send something new, the log shows it as `started (on demand: <method>)`; a healthy log says `tools/call` there.
11. **The C# program is the oracle.** `reference/LazyMcp` is the proxy this one replaced. It is not shipped and not improved. Where the assembly answers differently on purpose, a test of its own says so and why, and [the documentation](https://nucs.github.io/LazyMcpAsm/#compared-with-lazymcp) lists it.

## One source for six programs

A file name says whom it is for. `router.asm` is for everyone. `output.win.asm` and `output.unix.asm` are two answers to one question, the second one for Linux and macOS. Only the four `kernel.*` files are about one system and one processor, and they hold nothing but the ways into it. Everything follows Microsoft's x64 calling convention, on every system, so that the shared files need to know only one.

The ARM64 programs have no source of their own. [`tools/Arm64.cs`](tools/Arm64.cs) translates the x86-64 code during the build. You find the result, with the original beside each line, in `artifacts/arm64/LazyMcpAsm/Release/<platform>`. What that means for the code:

- **An instruction it does not know stops the build** and names the line. Write it with others, or teach the translator the new one. Its head says what it can never translate: `rcx` is gone after a call, for example, because the answer takes its place.
- **A new function without arguments** belongs in its list `WithoutArguments`, and one that does not return in `Final`. A new function of Windows is declared with the number of its arguments (`IMPORTS` in `windows.inc`).
- **x86-64 keeps the order of what a thread writes, ARM64 does not.** Behind a lock that is no matter. A store that another thread acts on without one needs `BEFORE_PUBLISHING` in front of it. There is one such place.
- **Pages are 4 KB here, 16 KB on Apple's processors and up to 64 KB on Linux.** Where a page's size matters, the code takes 64 KB.

## Where the time goes

Windows takes about 2.8 ms to start a program that does nothing on a Core i9-13900K, and no program can change that. What `lazymcp.exe` adds, from its first instruction to the tool list in the client's hands, is about 0.25 ms there, for a cache file of 92 KB:

| microseconds | for |
| --- | --- |
| 107 | seven questions to the file system, which make the fingerprint |
| 62 | opening and reading the cache file |
| 48 | writing the answer, 46 KB, into the client's pipe |
| 22 | checking that the file is valid JSON |
| 18 | the command line and the first read |

Most of what a start once cost was memory touched for the first time, at half a microsecond to a microsecond a page. So use the stack and memory that is there already. Give Windows no larger buffer than needed, because it touches all of it. Call ntdll where kernel32 only wraps it (`nt.win.asm`: documented functions only; what is newer than Windows 10 1607 is looked up by name, with the documented way beside it). And look things up once for all lines that arrived together (`cache_look` until `cache_close`), not once for each.

`LaunchCostTests` holds a start to at most a quarter more than the empty program (`tests/LazyMcpAsm.Floor`) takes; it is about a tenth. To see a start on Windows x64 part by part, build with `-c Trace` for time stamps or `-c Faults` for page faults: both leave their numbers in a section that a client can read out of the living process (`MARK` in `lazymcp.inc`). Compare two builds in turns, in random order, with a copy of one of them under another name beside them. Below one percent of a start, two equal programs differ, too.

## How the code is written

- Every file begins with what it is responsible for. Every function has a header like its neighbours: `name(arguments) - what it is for`, the register of each argument, what it returns, the lock it needs or takes, and what can go wrong. A comment beside an instruction says why it is there, not what it does.
- A function that another file calls is `PROC name, <bytes of locals>, <callee-saved registers it uses>` and ends in `LEAVE_PROC` and `ENDPROC`. It reaches its locals as `[LOCAL(n)]`, and a callee's fifth and later arguments as `[ARG(5)]` and so on. The macro computes the frame from that list, so name every callee-saved register you touch. The head of `lazymcp.inc` has the rest.
- Text of the protocol is UTF-8, as a pointer and a length. Paths and names are in the system's own units (`CHAR`): bytes on Linux and macOS, UTF-16 on Windows, where the comments call it "wide".
- A failed allocation is reported, never retried.
- C# in this repository documents every member, and the build fails without it.

## When it crashes

On Windows a fault leaves `fatal: exception N at lazymcp+N` in the server's log, both numbers decimal, and ends the program. To find the place, build with names and disassemble. The code lies where the shipped file has it, at 0x140000000 plus the offset:

```powershell
dotnet build src/LazyMcpAsm/LazyMcpAsm.asmproj -c Release -p:DebugSymbols=true -o C:\temp\lazymcp
dumpbin /disasm C:\temp\lazymcp\freestanding\win-x64\lazymcp.exe
```

On Linux and macOS a fault ends the program with its signal, and the system's own crash report has the place.

## Releases

The version stands in `Directory.Build.props` and has a section in `CHANGELOG.md`. Pushing a tag `vX.Y.Z` runs all tests again on every platform, builds the six programs on Linux and on Windows, compares them, and publishes them with their SHA-256 and an attestation. Then the install scripts of that tag fetch and start each one on a machine of its kind.

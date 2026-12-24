# Contributing

Issues and pull requests are welcome. A bug report is easiest to follow with the server's log, `%LOCALAPPDATA%\LazyMcp\logs\<name>.log`. It never holds what was said to the server.

## Build and test

The .NET 10 SDK is all you need. NASM and the linker come from NuGet with [AsmFoundation.Sdk](https://github.com/AsmFoundation/AsmSdk).

```powershell
dotnet build -c Release                                    # src\LazyMcpAsm\bin\Release\freestanding\win-x64\lazymcp.exe
dotnet test --solution LazyMcpAsm.slnx -c Release
```

The assembly alone builds in about a second. One class of tests runs fastest from the test program itself:

```powershell
tests\LazyMcpAsm.Tests\bin\Release\net10.0\LazyMcpAsm.Tests.exe -class LazyMcpAsm.Tests.LifetimeTests
```

After a change to what is answered where, to the cache or to the JSON reader, compare more random cases than a push does: set `LAZYMCP_TWIN_SESSIONS` to 1000 and run `ParityTests` and `TwinTests`, or start the CI workflow by hand with that number. `ParityTests` also plays odd command lines, and the C# program writes about each of them into your own log folder, so that part runs only where `CI` or `LAZYMCP_THROWAWAY` is set.

A test that asks whether a server is gone asks a `KnownProcess`, never a bare process id. Windows gives the id of a process that has ended to a new one, on a busy build machine within two seconds, and the test would take that stranger for a server left behind.

A test that measures a waiting copy lets an empty program wait beside it. Windows sends threads of its own into every process now and then, so a round in which the empty program had one does not count.

## What must stay true

There may be a hundred copies of this program on one computer, and nearly all of them wait. That decides most questions.

1. **A waiting copy owns nothing.** While no server runs there is one thread, in a read of zero bytes on stdin. There is no timer, heap, buffer, parsed option, cache content or log handle. What a message needs is allocated for it and freed before the next wait. What must outlive a message goes into the few hundred bytes of `.bss` in `router.asm`. `RawStdioTests` holds the numbers: one thread, no context switch, no more commit than an empty program, at most 100 KB of its own in RAM. That goes for a copy whose server has been stopped, too, and for one that Windows has sent a thread into, which happens to every process now and then (`thread_event` in `main.asm` says when, and cleans up behind it).
2. **No poll, ever.** The idle stop is the time limit of the wait in which a server's own thread sleeps, so it exists only while a server runs.
3. **kernel32 and ntdll only.** Every process has them anyway. Each further DLL would cost every copy private pages.
4. **Forward the original line.** Nothing is parsed that routing does not need, and nothing is written again. `json_message` returns pointers into the line. They die with the line, so what must last goes through `keep_text`.
5. **stdout belongs to the protocol.** Everything else goes to the log: what happened, never what was said.
6. **The main thread blocks on stdin and on nothing else.** It answers through `out_submit` and `out_direct`, which write only what the client's pipe takes at once and leave the rest to a short-lived thread. Otherwise a client that writes a large request before it reads would wait for us while we wait for it. A server's thread uses `out_write`, which may block: that is what slows a fast server down to a slow client. Lines that arrived together leave with one write (`out_hold` and `out_release` for our own answers, `pass_on` and `pass_end` for a server's), so whoever writes something that must come after them flushes them first.
7. **No blocking call under `router_lock`.**
8. **A server cannot be left behind.** It is born in a job object that ends it with us, and it inherits its three pipe ends and nothing else. Do not weaken either.
9. **A companion never blocks or breaks a server.** It is started outside the lock, a failed start is only logged, and its exit code is ignored.
10. **A server starts only for a request that needs it.** Clients ask every server about things at the start of a session, some of them things the server never offered. The table at the head of `router.asm` says what is answered where. When a client begins to send something new, the log shows it as `started (on demand: <method>)`; a healthy log says `tools/call` there.
11. **The C# program is the oracle.** `reference/LazyMcp` is the proxy this one replaced. It is not shipped and not improved. Where the assembly answers differently on purpose, a test of its own says so and why, and [the documentation](https://nucs.github.io/LazyMcpAsm/#compared-with-lazymcp) lists it.

## Where the time goes

Windows takes about 2.8 ms to start a program that does nothing on a Core i9-13900K, and no program can change that. What `lazymcp.exe` adds, from its first instruction to the tool list in the client's hands, is about 0.25 ms there, for a cache file of 92 KB:

| microseconds | for |
| --- | --- |
| 107 | seven questions to the file system, which make the fingerprint |
| 62 | opening and reading the cache file |
| 48 | writing the answer, 46 KB, into the client's pipe |
| 22 | checking that the file is valid JSON |
| 18 | the command line and the first read |

Most of what a start once cost was memory touched for the first time, at half a microsecond to a microsecond a page. So use the stack and memory that is there already. Give Windows no larger buffer than needed, because it touches all of it. Call ntdll where kernel32 only wraps it (`nt.asm`: documented functions only; what is newer than Windows 10 1607 is looked up by name, with the documented way beside it). And look things up once for all lines that arrived together (`cache_look` until `cache_close`), not once for each.

`LaunchCostTests` holds a start to at most a quarter more than the empty program (`tests/LazyMcpAsm.Floor`) takes; it is about a tenth. To see a start part by part, build with `-c Trace` for time stamps or `-c Faults` for page faults: both leave their numbers in a section that a client can read out of the living process (`MARK` in `lazymcp.inc`). Compare two builds in turns, in random order, with a copy of one of them under another name beside them. Below one percent of a start, two equal programs differ, too.

## How the code is written

- Every file begins with what it is responsible for. Every function has a header like its neighbours: `name(arguments) - what it is for`, the register of each argument, what it returns, the lock it needs or takes, and what can go wrong. A comment beside an instruction says why it is there, not what it does.
- A function that another file calls is `PROC name, <bytes of locals>, <callee-saved registers it uses>` and ends in `LEAVE_PROC` and `ENDPROC`. It reaches its locals as `[LOCAL(n)]`, and a callee's fifth and later arguments as `[ARG(5)]` and so on. The macro computes the frame from that list, so name every callee-saved register you touch. The head of `lazymcp.inc` has the rest.
- Text of the protocol is UTF-8, as a pointer and a length. Text for Windows is UTF-16 and is called "wide".
- A failed allocation is reported, never retried.
- C# in this repository documents every member, and the build fails without it.

## When it crashes

A fault leaves `fatal: exception N at lazymcp+N` in the server's log, both numbers decimal, and ends the program. To find the place, build with names and disassemble. The code lies where the shipped file has it, at 0x140000000 plus the offset:

```powershell
dotnet build src/LazyMcpAsm/LazyMcpAsm.asmproj -c Release -p:DebugSymbols=true -o C:\temp\lazymcp
dumpbin /disasm C:\temp\lazymcp\win-x64\lazymcp.exe
```

## Releases

The version stands in `Directory.Build.props` and has a section in `CHANGELOG.md`. Pushing a tag `vX.Y.Z` runs all tests again, builds the file on two versions of Windows, compares the two, and publishes it with its SHA-256 and an attestation.

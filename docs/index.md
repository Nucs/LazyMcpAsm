---
title: LazyMcpAsm
headline: MCP servers that start when you call them
description: A lazy stdio MCP proxy for Windows, Linux and macOS, written in x86-64 assembly. It answers handshakes and tool lists from a cache and starts the real server at the first call.
lead: Claude Code, Codex and other clients start every MCP server you have configured, in every session, used or not. lazymcp takes a server's place. It answers the handshake and the tool list from a cache, and starts the real server at the first call. Until then it is one sleeping thread with no timer and next to no memory, on Windows, Linux and macOS.
address: https://nucs.github.io/LazyMcpAsm/
repository: https://github.com/Nucs/LazyMcpAsm
footer: LazyMcpAsm is free software under the MIT license. This page is a single file and loads nothing from anywhere.
waiting: 448 KB
running: 652 KB
server: 50 MB
start: 0.6 s
wake: 0.5 ms
size: 34 to 83 KB
---
# LazyMcpAsm

## Install

On Linux and macOS:

```sh
curl -fsSL https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.sh | sh
```

On Windows:

```powershell
irm https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.ps1 | iex
```

The scripts ([Linux and macOS](https://github.com/Nucs/LazyMcpAsm/blob/main/install.sh), [Windows](https://github.com/Nucs/LazyMcpAsm/blob/main/install.ps1)) download the program for your system and processor ({{size}}) from the [latest release](https://github.com/Nucs/LazyMcpAsm/releases/latest), check its SHA-256 and put it into `~/.local/bin`, on Windows into `%LOCALAPPDATA%\LazyMcp\bin`. The program is that one file, so you can also put it anywhere by hand.

| | x64 | ARM64 |
|---|---|---|
| Windows 10 and later | `lazymcp-win-x64.exe` | `lazymcp-win-arm64.exe` |
| Linux, any distribution, Alpine included | `lazymcp-linux-x64` | `lazymcp-linux-arm64` |
| macOS 11 and later | `lazymcp-osx-x64` | `lazymcp-osx-arm64` |

It needs nothing else: no runtime, no administrator rights, no service. To update, run the script again. Open sessions keep the file they started with, and new ones start the new version.

## Put a server behind it

Write `lazymcp --name <name> --` in front of the server's own command, with the path of `lazymcp`. The name is yours to choose. The cache and the log are called after it.

**Claude Code** on Linux and macOS

```sh
claude mcp add chrome-devtools --scope user -- \
  ~/.local/bin/lazymcp --name chrome-devtools -- \
  npx -y chrome-devtools-mcp@1.15.0
```

**Claude Code** on Windows

```powershell
claude mcp add chrome-devtools --scope user '--' `
  "$env:LOCALAPPDATA\LazyMcp\bin\lazymcp.exe" --name chrome-devtools -- `
  npx -y chrome-devtools-mcp@1.15.0
```

Keep the quotes around the first `--` there. PowerShell takes it for itself otherwise, if npm installed your `claude`.

**Codex**, in `~/.codex/config.toml`

```toml
[mcp_servers.chrome-devtools]
command = '/home/you/.local/bin/lazymcp'
args = ["--name", "chrome-devtools", "--", "npx", "-y", "chrome-devtools-mcp@1.15.0"]
```

**Any other client** with an `mcpServers` list

```json
{
  "mcpServers": {
    "chrome-devtools": {
      "command": "C:\\Users\\you\\AppData\\Local\\LazyMcp\\bin\\lazymcp.exe",
      "args": ["--name", "chrome-devtools", "--", "npx", "-y", "chrome-devtools-mcp@1.15.0"]
    }
  }
}
```

The first session afterwards starts the server once, to fill the cache. Later sessions start it only when they need it.

Two things make it work better:

- **Name a version**, as in `@1.15.0`. The cache belongs to the exact command line, so a new version there gets a new cache. With `@latest` the old tool list stays until you [delete the cache](#the-cache).
- **Leave npx out** if you can. It takes about a second for itself at every start. Install the package, then name its script: `-- node /opt/mcp/node_modules/some-server/dist/index.js`. lazymcp then sees by itself when the package is updated.

## Who answers what

| The client sends | while no server runs | while the server runs |
|---|---|---|
| `initialize` | the cache answers; without an entry, the server is started and its answer kept | the server |
| `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list` | the cache, for the first page | the server; the cache takes note |
| `ping` | lazymcp | lazymcp |
| `logging/setLevel` | lazymcp, which repeats it to every server it starts later | the server |
| a `resources/…`, `prompts/…`, `tasks/…` or `completion/…` request that the server's handshake does not offer | lazymcp says "Method not found", as the server would | the server |
| `server/discover`, the probe for a later protocol | lazymcp says "Method not found" | lazymcp, too |
| `tools/call` and everything else | the server, started for it | the server |

Whatever passes between client and server arrives byte for byte as it was sent. That goes for requests the server makes to the client, too, such as sampling and elicitation.

## The cache

Each name has one file, `<name>.cache.json`, with the server's own answers for each protocol version. It lies in

- `%LOCALAPPDATA%\LazyMcp\cache` on Windows,
- `~/.cache/lazymcp` on Linux, or `lazymcp` in `$XDG_CACHE_HOME`,
- `~/Library/Caches/LazyMcp` on macOS.

The answers count only while their fingerprint fits. That is a SHA-256 of the server's command line, of the path, size and time of every file named in it, and of the nearest `package.json` above each of those. Where such a file is a link, as npm's commands are on Linux and macOS, it is the `package.json` above what the link leads to. lazymcp takes the fingerprint again at every question, so after an update the next question goes to the new server, even in sessions that were open already.

Any number of copies can share the file. A damaged one is ignored and replaced, and you can always delete it.

## Start and stop

- **Start.** The first request that needs the server starts it. lazymcp repeats the client's own handshake to it and then sends what is waiting, in order.
- **Idle stop.** After 15 minutes without a message and without an open request, the server is stopped. The next call starts a new one. What the old one kept in memory is gone, such as a selected page. `--idle-minutes` changes the time, and `0` keeps the server.
- **Crash.** If the server ends or closes its output, every waiting request gets an error that says so, and the next one starts a new server.
- **End of the session.** When the client leaves, the server's input is closed, which is how MCP asks a server to leave. After two seconds it is ended. On Linux and macOS it is asked once more first, with SIGTERM, and has another second. A signal that ends lazymcp itself (SIGTERM, SIGINT, SIGHUP) counts as the client leaving.
- **Kill.** Even when lazymcp is killed, its server does not stay. On Windows it is born in a job object that only lazymcp holds, so Windows ends it and everything it started. On Linux the kernel ends the server's process. On macOS the server is left with a closed input, and leaves by itself.

## Command line

```
lazymcp --name <name> [options] -- <command> [arguments]
```

| Option | Meaning |
|---|---|
| `--name <name>` | Required. Names the cache and the log: up to 64 letters, digits, dots, hyphens and underscores. |
| `--idle-minutes <n>` | Stops a server nobody uses after this time. The default is 15, fractions are fine, and `0` never stops it. |
| `--cache-dir <folder>` | Where [the cache](#the-cache) goes. |
| `--log-dir <folder>` | Where [the log](#the-log) goes. |
| `--on-backend-start <program>` | Starts a [companion](#a-companion-for-the-server) after each start of the server. Needs a full path. |
| `--on-backend-start-args <text>` | The companion's arguments. `{pid}` becomes the server's process id and `{name}` the name. |

Everything after `--` reaches the server exactly as you wrote it. A command without a folder is looked up on `PATH`, command files and scripts such as `npx` included, and never in the current folder. If lazymcp does not understand its command line, it ends with exit code 2 and writes the reason into `lazymcp.log`, beside the other logs; on Linux and macOS it says so on stderr, too. There, `--version` and `--help` work as everywhere.

## The log

`<name>.log` says what happened to the server, never what was said to it. It lies in

- `%LOCALAPPDATA%\LazyMcp\logs` on Windows,
- `~/.local/state/lazymcp` on Linux, or `lazymcp` in `$XDG_STATE_HOME`,
- `~/Library/Logs/LazyMcp` on macOS.

```
2026-12-24 21:14:02.118 [8804] backend pid 14988 started (on demand: tools/call)
2026-12-24 21:29:40.902 [8804] backend pid 14988 idle for 15 min: stopping it (it restarts on the next call)
```

The number in brackets is lazymcp's own process id. The time is your own on Windows; on Linux and macOS it is UTC and ends in `Z`. After a crash the last lines the server wrote to its error output are there, too. A session that never needs its server writes nothing. At 256 KB the file becomes `<name>.log.old` and a new one begins.

## A companion for the server

`--on-backend-start` starts one more program right after each start of the server. That helps when starting it has a side effect somebody has to deal with, such as a dialog in another program:

```powershell
lazymcp --name chrome-devtools `
  --on-backend-start C:\tools\allow.exe --on-backend-start-args "--client-pid {pid}" -- `
  npx -y chrome-devtools-mcp@1.15.0
```

The companion gets no window and lives in the server's job, on Linux and macOS in its process group, so it ends with the server at the latest. lazymcp ignores its exit code. If it cannot be started, the log says so and the server works without it.

## What it costs

Nearly every copy spends its whole life waiting, so that is the state lazymcp is built for. This is one copy of version 0.3.0 in front of the [example server](https://github.com/modelcontextprotocol/servers/tree/main/src/everything) of the MCP project, on Windows 11 with a Xeon Platinum 8269CY. The last column is a program that does nothing: it answers whatever it reads with the same three lines. What that costs, Windows costs.

| | C# LazyMcp | LazyMcpAsm | an empty program |
|---|---|---|---|
| private memory | 4,112 KB | 448 KB | 452 KB |
| of it in RAM, after 2.5 minutes | 1,260 KB | 16 KB | 256 KB |
| of it in RAM, after 12 minutes | 1,292 KB | 56 KB | 260 KB |
| threads | 3 | 1 | 1 |
| copies that used the processor in one minute | 1 of 10 | none | none |
| from the start to the tool list | 20.7 ms | 5.6 ms | 5.3 ms |
| program file | 2.1 MB | 37 KB | 2 KB |

Making a process is Windows' work, and it takes most of a start. What lazymcp adds lies between the last two columns.

Now and then Windows 11 also wakes every process on the computer, the empty program included: five and ten minutes after the process has started, and whenever one of Windows' own feature settings changes. A thread of Windows' then works in the process for less than a millisecond and stays for a minute or two. lazymcp cannot prevent that, but it gives back what the thread has fetched when it leaves.

**On Linux** a program costs less to begin with, because it does not have to load anything. A waiting copy on GitHub's Ubuntu 24.04 machines, as the kernel counts it (`/proc/<pid>/status`):

| | x64 | ARM64 |
|---|---|---|
| in RAM | 60 to 64 KB | 68 KB |
| of it its own, not the program's file | 24 to 28 KB | 20 KB |
| address space | 212 KB | 216 KB |
| threads | 1 | 1 |

The tests hold it to that at every change, and to not being woken up even once while it is watched.

The [benchmarks](https://github.com/Nucs/LazyMcpAsm/tree/main/benchmarks) folder holds the programs that measured this on Windows, and [everything they wrote down](https://github.com/Nucs/LazyMcpAsm/tree/main/benchmarks/results/2026-12-25).

## How it waits

A waiting copy is one thread. On Windows it sleeps in this place of [`main.win.asm`](https://github.com/Nucs/LazyMcpAsm/blob/main/src/LazyMcpAsm/main.win.asm):

```asm
.sleep:
    xor     ecx, ecx
    xor     edx, edx
    call    read_client     ; zero bytes: returns when there is something to read
```

A read of zero bytes returns as soon as the client has written something, and leaves it in the pipe. So lazymcp sleeps without a buffer, and fetches one when it knows that it needs it.

Before it sleeps, it gives back everything the last message needed: the line, the cache file, even its own command line. The next message has them read again, which takes a fraction of a millisecond.

There is no timer for the idle stop either. While a server runs, one thread waits for it to end, and the time limit of that wait is the idle time.

On Linux and macOS there never is a second thread. All waiting happens in one call of `poll` in [`main.unix.asm`](https://github.com/Nucs/LazyMcpAsm/blob/main/src/LazyMcpAsm/main.unix.asm), which wakes up for the client, for a server's output or for a signal, and whose time limit is the next moment at which something is due. Without a server there is none.

## One source, six programs

The program is written once, in x86-64 assembly. What a system does its own way is in files of its own: `output.win.asm` and `output.unix.asm`, for example, are two answers to the same question. On Linux the program calls the kernel directly and uses no library, which is why the same file runs on every distribution. On macOS it goes through the system's C library, the only way Apple keeps stable.

The ARM64 programs have no source of their own. While the project is built, [`tools/Arm64.cs`](https://github.com/Nucs/LazyMcpAsm/blob/main/tools/Arm64.cs) reads the x86-64 code after its macros are gone and turns each instruction into the few ARM64 instructions that do the same:

```asm
.Lfind_newline.tail:
    cmp     x0, x1                          // cmp rcx, rdx
    b.hs    .Lfind_newline.none             // jae .none
    ldrb    w9, [x0]                        // cmp byte [rcx], 10
    cmp     w9, #10
    b.eq    .Lfind_newline.here             // je .here
    add     x0, x0, #1                      // inc rcx
    b       .Lfind_newline.tail             // jmp .tail
```

It guesses nothing. It follows the stack through every path and works out which flags somebody still reads, and whatever it does not know stops the build at that line. The result has to pass the same tests as the original, on Windows, Linux and macOS machines with ARM64 processors: a million damaged JSON lines, every length of a hash, every bad UTF-8 sequence, and whole sessions with a server that crashes, floods and goes deaf.

## Compared with LazyMcp

LazyMcpAsm replaces LazyMcp, the same proxy in C#. Its source is in [reference/LazyMcp](https://github.com/Nucs/LazyMcpAsm/tree/main/reference/LazyMcp), because it is what the tests compare with. Command line, cache file, log and answers are the same, so you can swap the program and keep everything else.

Every push to GitHub plays more than a thousand random cases to both programs: whole sessions, storms of requests in broken pieces, damaged cache files and odd command lines. Every answer, every line the server got, the log and the cache file have to be the same. Five servers from npm answer 61 questions directly and through both proxies, again with the same result.

In these cases they differ on purpose. Each has a test, and each was seen in the C# program:

| What happens | LazyMcp | LazyMcpAsm |
|---|---|---|
| The client asks for resources, prompts, tasks or completions the server does not offer | starts the server to hear "Method not found" | says so itself |
| The server is updated while sessions are open | open sessions answer from the old cache, and their servers write old answers over the new ones | the next question goes to the new server |
| The server is named `npx`, or `npx.cmd` without its folder | cannot start it | finds it on `PATH`, as MCP clients do |
| The server closes its output but keeps running | the call waits forever | the call gets an error, and the next one a new server |
| The server crashes, and a program it started holds its output open | the call waits for that program to end | the call gets its error at once |
| The client does not read 100 MB of answers | holds 254 MB | stays under 8 MB and lets the server wait |
| The client closes its end and never reads the rest | stays | gives up after 5 seconds without progress |
| The cache file holds JSON of another shape | crashes at every start until you delete it | ignores it and writes a new one |
| `--idle-minutes` is `NaN` or far too large | crashes | says what is wrong, or takes it as "very long" |
| Many copies write into the log at once | lines overwrite each other | every line is whole |

## Build and test

You need the .NET 10 SDK and nothing else. The assembler and the linker come from NuGet with [AsmFoundation.Sdk](https://github.com/AsmFoundation/AsmSdk).

```sh
git clone https://github.com/Nucs/LazyMcpAsm
cd LazyMcpAsm
dotnet build src/LazyMcpAsm/LazyMcpAsm.asmproj -c Release
dotnet test --solution LazyMcpAsm.slnx -c Release
```

The first command builds all six programs, whatever machine you are on, into `src/LazyMcpAsm/bin/Release`. (One exception: the assembler has no build for Macs with an Intel processor. They run the program, but cannot build it.) The same source gives the same files on every machine, byte for byte, so you can check a release by building its tag and comparing SHA-256 sums. Or ask GitHub where a file comes from: `gh attestation verify lazymcp-linux-x64 --repo Nucs/LazyMcpAsm`.

[CONTRIBUTING.md](https://github.com/Nucs/LazyMcpAsm/blob/main/CONTRIBUTING.md) says how the program is written and what must stay true.

There are three kinds of tests. The assembly's functions run against .NET's own, for example a million damaged JSON lines against `System.Text.Json`. The program runs as a process in front of a server that crashes, hangs, floods or goes deaf on request. And on Windows, where the C# proxy runs, random cases go to both; `$env:LAZYMCP_TWIN_SESSIONS = 100` plays more of them.

Every push runs all of it on Windows Server 2022 and 2025, Windows 11 on ARM64, Ubuntu 24.04 and Alpine Linux on x64 and ARM64, and macOS 15 on Intel and Apple silicon.

## Limits

- **x64 and ARM64 only**, on Windows, Linux and macOS. No WebAssembly: a program there cannot start another one, which is this one's whole job.
- **Servers on stdin and stdout only.** One that is reached over HTTP is not started by the client, so there is nothing to put off.
- **A server that should work without being called** does not run until the first call. That goes for one that watches a folder, too.
- **What a server keeps in memory** ends with the idle stop. Set `--idle-minutes 0` for one that must not forget.
- **Command files get their arguments from `cmd.exe`** on Windows, which gives `%`, `&` and `^` a meaning of their own. That is so for `npx` everywhere there.
- **What a server started itself** can outlive a proxy that was killed, on Linux and macOS. Only Windows ends a whole tree of processes at once.
- **The program is not signed.** Windows and macOS may warn you if you download it with a browser; the install scripts avoid that.

If a server behaves oddly, look into [its log](#the-log) first. To see what the server does alone, take `lazymcp --name <name> --` out of its command again.

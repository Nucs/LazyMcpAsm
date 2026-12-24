# LazyMcpAsm

[![CI](https://github.com/Nucs/LazyMcpAsm/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Nucs/LazyMcpAsm/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Nucs/LazyMcpAsm)](https://github.com/Nucs/LazyMcpAsm/releases/latest)
[![Documentation](https://img.shields.io/badge/docs-nucs.github.io%2FLazyMcpAsm-c62828)](https://nucs.github.io/LazyMcpAsm/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**MCP servers that start when you call them.** Claude Code, Codex and other clients start every MCP server you have configured, in every session, used or not. `lazymcp.exe` takes a server's place: it answers the handshake and the tool list from a cache, and starts the real server at the first call.

Until then it is one sleeping thread that holds no more memory than an empty program. It is written in x86-64 assembly for Windows, one file of 37 KB that needs nothing else.

[Documentation](https://nucs.github.io/LazyMcpAsm/) · [What it costs](https://nucs.github.io/LazyMcpAsm/#what-it-costs) · [Download](https://github.com/Nucs/LazyMcpAsm/releases/latest) · [Changelog](CHANGELOG.md)

## Quick start

```powershell
irm https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.ps1 | iex
```

This puts `lazymcp.exe` into `%LOCALAPPDATA%\LazyMcp\bin`, for you alone and without administrator rights. Then write it in front of a server's own command. In Claude Code:

```powershell
claude mcp add chrome-devtools --scope user '--' `
  "$env:LOCALAPPDATA\LazyMcp\bin\lazymcp.exe" --name chrome-devtools -- `
  npx -y chrome-devtools-mcp@1.15.0
```

In Codex, `~/.codex/config.toml`:

```toml
[mcp_servers.chrome-devtools]
command = 'C:\Users\you\AppData\Local\LazyMcp\bin\lazymcp.exe'
args = ["--name", "chrome-devtools", "--", "npx", "-y", "chrome-devtools-mcp@1.15.0"]
```

The first session starts the server once, to fill the cache. Later sessions start it only when they need it, and it stops again after 15 idle minutes.

## Development

The .NET 10 SDK is all you need. The assembler and the linker come as a NuGet package with [AsmFoundation.Sdk](https://github.com/AsmFoundation/AsmSdk).

```powershell
dotnet build -c Release                       # src\LazyMcpAsm\bin\Release\freestanding\win-x64\lazymcp.exe
dotnet test --solution LazyMcpAsm.slnx -c Release
```

| Folder | What is in it |
| --- | --- |
| [`src/LazyMcpAsm`](src/LazyMcpAsm) | the program |
| [`reference/LazyMcp`](reference/LazyMcp) | the same proxy in C#, which the tests compare with |
| [`tests`](tests) | unit, process and parity tests, and a check with [real servers](tests/real-servers) from npm |
| [`benchmarks`](benchmarks) | what a copy costs, measured beside an empty program, and every result |
| [`docs`](docs) | the documentation, one page built by DocFX |

[CONTRIBUTING.md](CONTRIBUTING.md) says what must stay true while a copy waits, how the assembly is written, and where a start's time goes.

## License

[MIT](LICENSE)

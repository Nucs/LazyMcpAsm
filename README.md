# LazyMcpAsm

[![CI](https://github.com/Nucs/LazyMcpAsm/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Nucs/LazyMcpAsm/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Nucs/LazyMcpAsm)](https://github.com/Nucs/LazyMcpAsm/releases/latest)
[![Documentation](https://img.shields.io/badge/docs-nucs.github.io%2FLazyMcpAsm-c62828)](https://nucs.github.io/LazyMcpAsm/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**MCP servers that start when you call them.** Claude Code, Codex and other clients start every MCP server you have configured, in every session, used or not. `lazymcp` takes a server's place: it answers the handshake and the tool list from a cache, and starts the real server at the first call.

Until then it is one sleeping thread that holds next to no memory. It is written in x86-64 assembly and runs on Windows, Linux and macOS, on x64 and on ARM64: one small file that needs nothing else.

[Documentation](https://nucs.github.io/LazyMcpAsm/) · [What it costs](https://nucs.github.io/LazyMcpAsm/#what-it-costs) · [Download](https://github.com/Nucs/LazyMcpAsm/releases/latest) · [Changelog](CHANGELOG.md)

## Quick start

On Linux and macOS:

```sh
curl -fsSL https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.sh | sh
```

On Windows:

```powershell
irm https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.ps1 | iex
```

This puts `lazymcp` into `~/.local/bin`, on Windows into `%LOCALAPPDATA%\LazyMcp\bin`, for you alone and without administrator rights. Then write it in front of a server's own command. In Claude Code:

```sh
claude mcp add chrome-devtools --scope user -- \
  ~/.local/bin/lazymcp --name chrome-devtools -- \
  npx -y chrome-devtools-mcp@1.15.0
```

```powershell
claude mcp add chrome-devtools --scope user '--' `
  "$env:LOCALAPPDATA\LazyMcp\bin\lazymcp.exe" --name chrome-devtools -- `
  npx -y chrome-devtools-mcp@1.15.0
```

In Codex, `~/.codex/config.toml`:

```toml
[mcp_servers.chrome-devtools]
command = '/home/you/.local/bin/lazymcp'
args = ["--name", "chrome-devtools", "--", "npx", "-y", "chrome-devtools-mcp@1.15.0"]
```

The first session starts the server once, to fill the cache. Later sessions start it only when they need it, and it stops again after 15 idle minutes.

## Platforms

| | x64 | ARM64 |
| --- | --- | --- |
| Windows 10 and later | `lazymcp-win-x64.exe` | `lazymcp-win-arm64.exe` |
| Linux, any distribution, Alpine included | `lazymcp-linux-x64` | `lazymcp-linux-arm64` |
| macOS 11 and later | `lazymcp-osx-x64` | `lazymcp-osx-arm64` |

All six come from one source. The ARM64 programs are the x86-64 code, translated instruction by instruction while the project is built ([`tools/Arm64.cs`](tools/Arm64.cs)). Every change runs the whole test suite on real machines of each kind.

## Development

The .NET 10 SDK is all you need. The assembler and the linker come as a NuGet package with [AsmFoundation.Sdk](https://github.com/AsmFoundation/AsmSdk), and any machine builds all six programs. Only for Macs with an Intel processor there is no such package.

```sh
dotnet build src/LazyMcpAsm/LazyMcpAsm.asmproj -c Release     # src/LazyMcpAsm/bin/Release/<freestanding|libc>/<platform>/
dotnet test --solution LazyMcpAsm.slnx -c Release             # the tests, for the machine you are on
```

| Folder | What is in it |
| --- | --- |
| [`src/LazyMcpAsm`](src/LazyMcpAsm) | the program |
| [`tools`](tools) | the translator that makes the ARM64 programs |
| [`reference/LazyMcp`](reference/LazyMcp) | the same proxy in C#, which the tests compare with |
| [`tests`](tests) | unit, process and parity tests, and a check with [real servers](tests/real-servers) from npm |
| [`benchmarks`](benchmarks) | what a copy costs, measured beside an empty program, and every result |
| [`docs`](docs) | the documentation, one page built by DocFX |

[CONTRIBUTING.md](CONTRIBUTING.md) says what must stay true while a copy waits, how the assembly is written, and where a start's time goes.

## License

[MIT](LICENSE)

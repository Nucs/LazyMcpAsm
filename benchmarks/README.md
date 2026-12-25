# Benchmarks

Two programs that measure `lazymcp.exe` on Windows. Every Windows figure in the documentation comes from a run whose output is in [results](results). Those for Linux are what the test `WaitingProxy_HoldsAFewPages_AndDoesNothing` says in the log of every CI run.

## costs.cs: start, wait, wake

```powershell
dotnet build src\LazyMcpAsm\LazyMcpAsm.asmproj -c Release
dotnet build tests\LazyMcpAsm.Floor\LazyMcpAsm.Floor.asmproj -c Release
dotnet run --file benchmarks\costs.cs -- --server "node C:\mcp\node_modules\@modelcontextprotocol\server-everything\dist\index.js" `
  "assembly=src\LazyMcpAsm\bin\Release\freestanding\win-x64\lazymcp.exe" `
  "-floor=tests\LazyMcpAsm.Floor\bin\Release\freestanding\win-x64\lazymcp-floor.exe"
```

It starts every program a few hundred times in turns, as Claude Code starts an MCP server, and times the handshake and the tool list. Then it leaves ten copies of each alone, reads what they hold, watches them for a minute, and asks them something. The head of the file has the details and the options.

The **floor** is a program that does nothing: it answers whatever it reads with the same three lines. Whatever it costs, Windows costs, so only the distance to it is lazymcp's own.

To compare with the C# proxy, publish it first. NativeAOT needs Visual Studio's C++ build tools:

```powershell
dotnet publish reference\LazyMcp -c Release -r win-x64 -o artifacts\reference
```

Then add `"csharp=artifacts\reference\lazymcp-reference.exe"`.

## record.cs: who wakes a waiting program

```powershell
dotnet run --file benchmarks\record.cs -- result.json 273 120 "assembly=<path>\lazymcp.exe --name everything -- node <path>\index.js"
```

It opens a session with each program, leaves it alone for 120 seconds and then records every context switch of the machine for 273 seconds, with Windows' own kernel trace. It prints each moment in which one of the programs woke up, for how long, and who woke it. It needs an administrator's rights.

## Before you trust a run

- Use a machine that nobody works at. Compare programs within a run, never figures of two runs.
- Look at the floor first. Windows sends threads of its own into every process now and then, for instance when one of its feature settings changes. If the floor used the processor while it waited, the others did, too, and the run says nothing about waiting.
- A start is mostly Windows creating a process: about 5 ms, more with a virus scanner that looks at every new program. The floor shows how much.

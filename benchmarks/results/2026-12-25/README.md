# 2026-12-25: LazyMcpAsm 0.3.0

One virtual machine with nothing else to do: Windows 11 (build 26200), 8 processors of a Xeon Platinum 8269CY at 2.5 GHz, 8 GB of memory. The server behind the proxies is `@modelcontextprotocol/server-everything` 2.4.1 on Node.js 24.24.0.

| File | What it is |
| --- | --- |
| `costs.txt`, `costs.json` | [costs.cs](../../costs.cs): 200 starts of each program in turns, ten waiting copies of each, read after 2.5 and 12 minutes |
| `recording-1`, `recording-2` | [record.cs](../../record.cs): every context switch for 273 seconds, beginning 120 seconds after the programs started; `.txt` is what it printed |

| Name in the files | Program |
| --- | --- |
| `assembly` | `lazymcp.exe` 0.3.0, 37,888 bytes, SHA-256 `7c3b45b090774a8abe69580c22aca02c5fa80e4e22289824722725954b2e1d3e` |
| `csharp`, `second` | LazyMcp, the C# proxy in [reference/LazyMcp](../../../reference/LazyMcp), published with NativeAOT |
| `first` | an older LazyMcp, which looked at its clock every 30 seconds |
| `floor` | [tests/LazyMcpAsm.Floor](../../../tests/LazyMcpAsm.Floor), a program that does nothing |
| `server` | the server itself |

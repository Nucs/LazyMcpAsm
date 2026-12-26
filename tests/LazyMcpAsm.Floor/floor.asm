; =============================================================================
; floor.asm - lazymcp-floor.exe: the least a stdio program can do. It asks for
; its two handles, reads, and answers whatever came with the same three lines,
; until its stdin ends.
;
; What it takes from CreateProcessW to its answer is Windows' part of a launch,
; which no proxy can take away: creating the process, its first thread, mapping
; and initializing ntdll, kernel32 and KernelBase. So lazymcp's launch is judged
; by what it takes more than this (LaunchCostTests), and what it commits while
; it waits by what this one does (RawStdioTests). It is linked like lazymcp.exe,
; and never shipped.
; =============================================================================
%ifdef ARM64                            ; tools/Arm64.cs has to know how many arguments each takes
@import GetStdHandle, 1
@import ReadFile, 5
@import WriteFile, 5
@import ExitProcess, 1
%undef TRACE                            ; the time stamps below are x86-64's
%else
extern GetStdHandle, ReadFile, WriteFile, ExitProcess
%endif

%define ROOM        4096                ; bytes of a read: more than a greeting has

section .rodata
answers:            db '{"jsonrpc":"2.0","id":"probe","error":{"code":-32601,"message":"Method not found"}}', 10
                    db '{"jsonrpc":"2.0","id":0,"result":{}}', 10
                    db '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}', 10
answers_length      equ $ - answers

section .bss
buffer:             resb ROOM

; MARK number - notes the time stamp counter in a section named .trace, as
; lazymcp's own macro of that name does (lazymcp.inc). Only in the configuration
; Trace. Changes rax and rdx.
%ifdef TRACE
section .trace data align=16
marks:              times 24 dq 0
%macro MARK 1
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    mov     [marks + 8 * %1], rax
%endmacro
%else
%macro MARK 1
%endmacro
%endif

section .text

; -----------------------------------------------------------------------------
; _start - where Windows enters the program. Ends it with code 0 when stdin has
; ended or cannot be read.
; -----------------------------------------------------------------------------
FUNCTION _start
    sub     rsp, 56                     ; the call area, one stack argument, one local
    MARK    0
    mov     ecx, -10                    ; STD_INPUT_HANDLE
    call    GetStdHandle
    mov     rbx, rax
    mov     ecx, -11                    ; STD_OUTPUT_HANDLE
    call    GetStdHandle
    mov     rsi, rax
    MARK    1
.next:
    mov     rcx, rbx
    lea     rdx, [buffer]
    mov     r8d, ROOM
    lea     r9, [rsp + 40]              ; the number of bytes
    mov     qword [rsp + 32], 0
    call    ReadFile
    test    eax, eax
    jz      .end                        ; a pipe whose other side has closed it
    cmp     dword [rsp + 40], 0         ; the null device and a file's end succeed without a byte, each time
    je      .end                        ;   anew: without this the program would spin on a processor for good
    mov     rcx, rsi
    lea     rdx, [answers]
    mov     r8d, answers_length
    lea     r9, [rsp + 40]
    mov     qword [rsp + 32], 0
    call    WriteFile
    jmp     .next
.end:
    xor     ecx, ecx
    call    ExitProcess
ENDFUNCTION

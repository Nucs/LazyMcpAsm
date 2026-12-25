; =============================================================================
; main.win.asm - lazymcp.exe: a stdio MCP proxy that stands in for a heavy server
; until one of its tools is called. See README.md for what it does and why.
;
; This file is the client's side: one thread that sleeps until the client says
; something. In the waiting state that thread is all there is: it sits in a
; read of zero bytes, which Windows completes when data arrives, so not even
; Windows holds a buffer; no timer runs, and the process's pages have been given
; back. What the client then says is read into the thread's own stack, whose
; pages are there anyway, and only a line that is longer gets memory of its own.
; Measured: 0 context switches and 0 CPU cycles for as long as nobody speaks,
; but for the threads that Windows itself sends into every process now and then
; (thread_event says when, and cleans up behind them).
; =============================================================================
%include "lazymcp.inc"

extern __ImageBase

%define READ_LIMIT          1048576

TEXT text_bad_line, "bad command line (%w): "
TEXT text_fault, "fatal: exception %u at lazymcp+%u"

section .rodata
align 2
bad_line_log:   dw __utf16__('\logs\lazymcp.log'), 0

%ifdef TRACE
section .trace data align=16
global trace_marks
trace_marks:    times 24 dq 0
%elifdef FAULTS
section .trace data align=16
trace_marks:    times 24 dq 0
extern K32GetProcessMemoryInfo
section .text
global trace_faults
trace_faults:                           ; ecx: the mark. Keeps every register but the flags
    push    rax
    push    rdx
    push    r8
    push    r9
    push    r10
    push    r11
    push    rbx
    push    rbp
    mov     rbp, rsp
    mov     ebx, ecx
    sub     rsp, 128
    and     rsp, -16
    lea     rax, [trace_marks]
    cmp     qword [rax + rbx * 8], 0
    jne     .done
    mov     rcx, -1
    lea     rdx, [rsp + 48]
    mov     r8d, 72
    call    K32GetProcessMemoryInfo
    mov     eax, [rsp + 48 + 4]
    lea     rdx, [trace_marks]
    mov     [rdx + rbx * 8], rax
.done:
    mov     rsp, rbp
    pop     rbp
    pop     rbx
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rdx
    pop     rax
    ret
%endif

section .bss
alignb 8
client_input:   resq 1                  ; stdin
guarded:        resd 1                  ; 1 once `fault` is registered
alignb 8
input:          resb LINEBUF_size       ; what the client sent and was not handled yet

section .text

; -----------------------------------------------------------------------------
; _start - where Windows enters the program. Never returns.
; Exit code: 0 after a normal session, 1 after a fault, 2 for a bad command
; line (which only the log can explain: this process has no console).
; -----------------------------------------------------------------------------
%define INPUT_LENT      40              ; the locals: 40 bytes, then the memory lent to the line buffer

FUNCTION _start
    test    [rsp - LINE_LENT], eax      ; the frame is larger than a page, and a stack grows page by page
    sub     rsp, LOCALS + INPUT_LENT + LINE_LENT ; entered at 16n + 8: aligned from here on
    MARK    0
    call    options_open
    test    rax, rax
    jz      .no_memory
    mov     rbx, rax
    cmp     qword [rbx + OPTIONS.error], 0
    jne     .bad_line
    mov     rax, [rbx + OPTIONS.idle]
    mov     [idle_timeout], rax
    mov     [options_spare], rbx        ; the first message needs the same, and it is here already

    mov     ecx, -10                    ; STD_INPUT_HANDLE
    call    GetStdHandle
    mov     [client_input], rax
    mov     ecx, -11                    ; STD_OUTPUT_HANDLE
    call    GetStdHandle
    mov     [client_output], rax
    lea     rax, [LOCAL(INPUT_LENT)]
    mov     [input + LINEBUF.lent], rax
    MARK    1
    jmp     .read                       ; a client writes its first message right after it has started this
                                        ;   process, so it is usually here already

.wait:                                  ; nothing is at hand, so nothing is kept
    lea     rcx, [input]
    call    lines_free
    cmp     dword [guarded], 0
    jne     .guarded
    mov     dword [guarded], 1          ; not before the first answers are out: Windows changes the
    mov     ecx, 1                      ;   protection of its list of handlers twice for this. Of a crash
    lea     rdx, [fault]                ;   before that the event log knows as much as our log would
    call    AddVectoredExceptionHandler
.guarded:
    xor     ecx, ecx
    xchg    [options_spare], rcx
    call    memory_free
    cmp     qword [router_ctx], 0
    jne     .sleep                      ; a server runs, so this is not the waiting state
    cmp     dword [router_greeted], 0
    je      .sleep                      ; the client is still introducing itself: its next message is a
    call    heap_shrink                 ;   moment away, and would have to fetch every page back
    call    trim
    ; A read of zero bytes: it returns when there is something to read, and leaves it in the pipe.
.sleep:
    xor     ecx, ecx
    xor     edx, edx
    call    read_client
    test    rax, rax
    js      .ended
.read:
    lea     rcx, [input]
    call    lines_room
    test    rax, rax
    jz      .ended                      ; a line beyond every limit: the stream is lost
    mov     rcx, rax
    mov     eax, READ_LIMIT
    cmp     rdx, rax
    cmova   rdx, rax
    call    read_client
    test    rax, rax
    js      .last_line
    add     [input + LINEBUF.end], rax
    call    out_hold
.line:
    lea     rcx, [input]
    call    lines_next
    test    rax, rax
    jz      .handled
    mov     rcx, rax
    call    route_client
    jmp     .line
.handled:
    call    out_release
    call    cache_close                 ; the next question is answered with a new look at the disk
    lea     rcx, [input]
    call    lines_compact
    mov     rax, [input + LINEBUF.end]
    cmp     rax, [input + LINEBUF.start]
    je      .wait
    jmp     .read                       ; half a line: the rest is on its way

.last_line:                             ; the stream ended behind a line without a newline
    lea     rcx, [input]
    call    lines_rest
    test    rax, rax
    jz      .ended
    mov     rcx, rax
    call    route_client
.ended:                                 ; nobody will call the server again
    call    session_end
    xor     ecx, ecx
    call    ExitProcess

.bad_line:                              ; into lazymcp.log: a server's own log needs its name
    mov     rcx, [rbx + OPTIONS.scratch]
    call    default_root
    test    rax, rax
    jz      .bad_exit
    mov     rcx, rax
    lea     rdx, [bad_line_log]
    call    chars_copy
    ; "bad command line (<all of it>): <what is wrong>"
    call    GetCommandLineW
    mov     [LOCAL(0)], rax
    mov     rsi, [rbx + OPTIONS.scratch]
    add     rsi, PATH_BYTES + LOG_SCRATCH ; rsi: the message, behind the path and what log_to uses
    mov     rcx, rsi
    lea     rdx, [rsi + 32768]
    lea     r8, [text_bad_line]
    lea     r9, [LOCAL(0)]
    call    format
    mov     rcx, rax
    lea     rdx, [rax + 16384]
    mov     r8, [rbx + OPTIONS.error]
    lea     r9, [rbx + OPTIONS.culprit]
    call    format
    mov     [LOCAL(0)], rsi
    sub     rax, rsi
    mov     [LOCAL(8)], rax
    mov     rcx, [rbx + OPTIONS.scratch]
    lea     rdx, [rcx + PATH_BYTES]
    lea     r8, [text_only]
    lea     r9, [LOCAL(0)]
    call    log_to
.bad_exit:
    mov     ecx, 2
    call    ExitProcess
.no_memory:
    mov     ecx, 1
    call    ExitProcess
ENDFUNCTION

TEXT text_only, "%s"

; -----------------------------------------------------------------------------
; thread_event(image, reason, reserved) - the loader calls this on every thread
; that begins or ends in this process, because of the directory below. A thread
; that leaves a waiting proxy gives the pages back, as the main thread does
; before it goes to sleep: whatever ran meanwhile has fetched some.
;   edx DLL_THREAD_DETACH for a thread that is leaving; rcx and r8 are not used
; Three kinds of threads do: one that wrote what the client was slow to take,
; the one that ran a server, and Windows' own. A timer in ntdll, set before a
; program's first instruction, goes off 300 seconds after every process's start
; and again at 600; the thread it wakes works for a third of a millisecond,
; leaves a minute or two later, and had left 136 KB in RAM for good in a copy
; that had given everything back (Windows 11, build 26200). Two threads come
; whenever Windows' feature configuration changes, and one when a trace session
; starts or stops that listens to such changes (the provider Microsoft-Windows-
; FeatureConfiguration): Windows' own DLLs register for both in every process.
; This runs under the loader's lock, so it must not wait, load or allocate; trim
; is one system call. Nothing depends on the pages: should the main thread be
; answering at this very moment, it fetches them again.
; -----------------------------------------------------------------------------
%define DLL_THREAD_DETACH   3

PROC thread_event, 0
    cmp     edx, DLL_THREAD_DETACH
    jne     .done
    cmp     qword [router_ctx], 0
    jne     .done                       ; a server runs: this is not the waiting state
    call    trim
.done:
    LEAVE_PROC
ENDPROC

section .rodata
align 8
global _tls_used                        ; the name by which the linker finds a program's TLS directory
_tls_used:                              ; IMAGE_TLS_DIRECTORY64. No thread-local data: the template is empty
    dq      thread_functions, thread_functions
    dq      tls_index
    dq      thread_functions
    dd      0, 0
thread_functions:
    dq      thread_event, 0
section .bss
alignb 8
tls_index:      resq 1                  ; the loader writes a number here
section .text

; -----------------------------------------------------------------------------
; read_client(buffer, length) - reads from stdin and waits for it.
;   rcx buffer, rdx length; length 0 waits until there is something to read, or
;   the pipe has ended, and takes nothing
;   returns rax = bytes read, or -1 when the stream has ended; 0 for a length of
;   0, and when the client wrote nothing (a write of zero bytes ends a read)
; -----------------------------------------------------------------------------
PROC read_client, 0, rbx
    mov     ebx, edx                    ; ebx: 0 when nothing is to be taken
    mov     r8d, edx
    mov     rdx, rcx
    mov     rcx, [client_input]
    xor     r9d, r9d                    ; a file is read from where it stands
    lea     rax, [NtReadFile]
    call    nt_transfer
    test    eax, eax
    jz      .read
    cmp     eax, STATUS_BUFFER_OVERFLOW ; a message pipe: there is more, which is no failure
    jne     .ended
.read:
    mov     rax, rdx
    test    rax, rax
    jnz     .done
    test    ebx, ebx
    jz      .done
    ; Nothing came though something was asked for: the end of a socket, but not
    ; of a pipe, whose end is an error.
    mov     rcx, [client_input]
    xor     edx, edx
    xor     r8d, r8d
    xor     r9d, r9d
    mov     qword [ARG(5)], 0
    mov     qword [ARG(6)], 0
    call    PeekNamedPipe
    test    eax, eax
    jz      .ended
    xor     eax, eax
.done:
    LEAVE_PROC
.ended:
    mov     rax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; fault(pointers) - leaves a trace of a crash in this program's own code, then
; ends the process, which closes the job and so ends the server.
;   rcx EXCEPTION_POINTERS*
;   returns eax = 0 (go on searching) for an exception that is not ours to
;   judge: system libraries raise and handle some by themselves
; -----------------------------------------------------------------------------
PROC fault, 16
    mov     rax, [rcx]                  ; EXCEPTION_RECORD
    mov     rdx, [rax + 16]             ; where it happened
    lea     r8, [__ImageBase]
    sub     rdx, r8
    mov     r9d, [r8 + 0x3C]            ; the PE header, for the image's size
    mov     r9d, [r8 + r9 + 0x50]
    cmp     rdx, r9
    jae     .not_ours
    mov     eax, [rax]
    mov     [LOCAL(0)], rax
    mov     [LOCAL(8)], rdx
    lea     rcx, [text_fault]
    lea     rdx, [LOCAL(0)]
    call    log_event
    mov     rcx, -1
    mov     edx, 1
    call    TerminateProcess
.not_ours:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

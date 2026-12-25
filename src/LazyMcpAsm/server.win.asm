; =============================================================================
; server.win.asm - the real server on Windows: starting it, talking to it,
; stopping it. (server.unix.asm does it for Linux and macOS.)
;
; Each running server has one thread, the pump, which owns its process, pipes
; and buffers. It sleeps in one wait on the process; reads and writes finish as
; completion routines during that wait, so one thread serves three pipes and no
; event objects are needed. The thread and all its memory go when the server
; goes, which is what brings the proxy back to the waiting state.
;
; What keeps a server from outliving its session:
;   - It is born inside a kill-on-close job (not put into one afterwards), so
;     whatever it starts is in there too, and the kernel ends all of it when
;     this process ends for any reason.
;   - It inherits its three pipe ends and nothing else, so it can never hold
;     the client's pipes open.
;   - When it must stop, its stdin is closed, which is how MCP asks a server to
;     leave; STOP_GRACE later the job is ended.
; =============================================================================
%define IN_SERVER
%include "lazymcp.inc"

%define STOP_GRACE          2000        ; ms a server gets to leave by itself
%define PIPE_SIZE           65536       ; bytes a pipe holds, as Node's own pipes do
%define READ_LIMIT          1048576     ; most bytes per read
%define TIMER_SLACK         16          ; ms: one tick, so a wait never ends just before its time

%define PIPE_ACCESS_INBOUND         0x1
%define PIPE_ACCESS_OUTBOUND        0x2
%define FILE_FLAG_OVERLAPPED        0x40000000
%define FILE_FLAG_FIRST_PIPE_INSTANCE 0x80000
%define PIPE_REJECT_REMOTE_CLIENTS  0x8
%define CREATE_NO_WINDOW            0x08000000
%define EXTENDED_STARTUPINFO_PRESENT 0x00080000
%define STARTF_USESTDHANDLES        0x100
%define PROC_THREAD_ATTRIBUTE_HANDLE_LIST 0x20002
%define PROC_THREAD_ATTRIBUTE_JOB_LIST    0x2000D
%define JOB_LIMITS                  0x2400  ; KILL_ON_JOB_CLOSE | DIE_ON_UNHANDLED_EXCEPTION

struc STARTUP                           ; STARTUPINFOEXW
    .size:          resq 1
                    resq 3
                    resd 7
    .flags:         resd 1
                    resq 2
    .input:         resq 1
    .output:        resq 1
    .errors:        resq 1
    .attributes:    resq 1
endstruc

struc CHILD                             ; PROCESS_INFORMATION
    .process:       resq 1
    .thread:        resq 1
    .pid:           resd 1
                    resd 1
endstruc

%define OVERLAPPED_EVENT    24          ; offset of hEvent, which carries the CTX

TEXT text_no_job, "backend pid %u: job object unavailable (%s); it may outlive a killed proxy"
TEXT pipe_name, "\\.\pipe\lazymcp-%u-%u-%u"

section .rodata
align 8                                 ; read as one number each, without the terminator
extension_cmd:      dw __utf16__('.cmd'), 0
align 8
extension_bat:      dw __utf16__('.bat'), 0
variable_path:      dw __utf16__('PATH'), 0

section .text

; ---- Called by backend.asm and main.win.asm, with router_lock held --------------

; -----------------------------------------------------------------------------
; server_begin(ctx) - starts the thread that will run a server.
;   rcx CTX*, ready to be run
;   returns eax = 1, or 0 when Windows gives no thread
; The thread may run already when this returns, but it cannot use .thread before
; it has taken router_lock, which the caller still holds.
; -----------------------------------------------------------------------------
PROC server_begin, 0, rbx
    mov     rbx, rcx
    xor     ecx, ecx
    xor     edx, edx
    lea     r8, [pump]
    mov     r9, rbx
    mov     qword [ARG(5)], 0
    mov     qword [ARG(6)], 0
    call    CreateThread
    mov     [rbx + CTX.thread], rax
    test    rax, rax
    setnz   al
    movzx   eax, al
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; backend_stop(ctx) - asks a server's thread to stop it, because the client has
; left. The server is forgotten at once.
;   rcx CTX* in router_ctx
;   returns rax = the thread's handle; it stays open for the caller to wait on
; -----------------------------------------------------------------------------
PROC backend_stop, 0, rbx
    mov     rbx, rcx
    mov     dword [rbx + CTX.keepThread], 1
    mov     dword [rbx + CTX.stop], 1
    call    router_forget
    mov     rcx, rbx
    call    server_wake
    mov     rax, [rbx + CTX.thread]
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; server_wake(ctx) - wakes a server's thread, once however often it is called before
; that thread gets to it. router_lock is held.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC server_wake, 0
    cmp     dword [rcx + CTX.kicked], 0
    jne     .done
    mov     dword [rcx + CTX.kicked], 1
    mov     r8, rcx
    mov     rdx, [rcx + CTX.thread]
    lea     rcx, [kicked]
    call    QueueUserAPC
.done:
    LEAVE_PROC
ENDPROC

; ---- Everything below runs on the server's own thread ---------------------------

; -----------------------------------------------------------------------------
; kicked(ctx) - the wake-up itself: there is something to send, or to stop.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC kicked, 0, rbx
    mov     rbx, rcx
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    mov     dword [rbx + CTX.kicked], 0
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rbx
    call    backend_send
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; pump(ctx) - runs one server from its start to its end.
;   rcx CTX*, which this thread frees
;   returns eax = 0, the thread's exit code
; -----------------------------------------------------------------------------
%define P_CODE          0               ; the server's exit code

PROC pump, 8, rbx, rsi, rdi
    mov     rbx, rcx
    call    create_server
    test    eax, eax
    jnz     .start_failed

    mov     rcx, rbx
    call    log_started                 ; before any answer can go out: tests and people rely on it

    mov     rcx, rbx
    call    kicked                      ; from here on it can be woken; sends what is queued
    mov     rcx, rbx
    call    read_output
    mov     rcx, rbx
    call    read_errors
    mov     rcx, rbx
    call    start_companion
    call    GetTickCount64
    add     rax, [idle_timeout]
    mov     [rbx + CTX.checkAt], rax

.loop:
    cmp     dword [rbx + CTX.stopping], 0
    jne     .stopping
    cmp     dword [rbx + CTX.stop], 0
    je      .not_told
    cmp     dword [rbx + CTX.stop], 1
    jne     .begin_stop
    mov     rcx, rbx
    lea     rdx, [text_disconnected]
    call    log_server
    jmp     .begin_stop
.not_told:
    cmp     dword [rbx + CTX.ended], 0  ; a server without a stdout can never answer again
    jne     .begin_stop

    mov     esi, INFINITE               ; esi: how long to sleep
    cmp     qword [idle_timeout], 0
    je      .sleep
    call    GetTickCount64
    mov     rcx, [rbx + CTX.checkAt]
    sub     rcx, rax
    jle     .idle_check
    mov     esi, 0x7FFFFFFF             ; 24 days: then it looks again
    add     rcx, TIMER_SLACK
    cmp     rcx, rsi
    cmovb   rsi, rcx
    jmp     .sleep

.idle_check:
    ; The one wake-up of an idle period. Traffic only moves .last, never this
    ; timer, so a busy server pays nothing for it.
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    call    GetTickCount64
    mov     rdi, rax
    cmp     dword [rbx + CTX.detached], 0
    jne     .look_again                 ; told to stop at this very moment
    cmp     dword [rbx + CTX.state], STATE_READY
    jne     .busy
    cmp     qword [rbx + CTX.asked + IDS.count], 0
    jne     .busy                       ; however long a call takes, it must not be cut off
    cmp     qword [rbx + CTX.asking + IDS.count], 0
    jne     .busy
    sub     rdi, [rbx + CTX.last]       ; rdi: idle for so long
    cmp     rdi, [idle_timeout]
    jae     .idle
    mov     rax, [rbx + CTX.last]       ; traffic since then: one period after the last line
    jmp     .rearm
.busy:
    mov     rax, rdi
.rearm:
    add     rax, [idle_timeout]
    mov     [rbx + CTX.checkAt], rax
.look_again:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    xor     esi, esi                    ; lets a pending kick in, then around again
    jmp     .sleep
.idle:
    mov     rcx, rbx
    call    router_forget
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rbx
    mov     rdx, rdi
    call    log_idle

.begin_stop:
    mov     dword [rbx + CTX.stopping], 1
    call    GetTickCount64
    add     rax, STOP_GRACE
    mov     [rbx + CTX.deadline], rax
    cmp     dword [rbx + CTX.state], STATE_READY
    je      .stopping
    mov     rcx, rbx                    ; lines held back for a handshake that will not finish
    call    drop_queue

.stopping:
    ; What was handed over before is still delivered; then stdin is closed.
    cmp     dword [rbx + CTX.writing], 0
    jne     .grace
    mov     rax, [rbx + CTX.first]
    or      rax, [rbx + CTX.queue]
    jnz     .grace
    mov     rcx, rbx
    call    close_input
.grace:
    call    GetTickCount64
    mov     rsi, [rbx + CTX.deadline]
    sub     rsi, rax
    jg      .sleep
    cmp     dword [rbx + CTX.killed], 0
    jne     .gone                       ; not even that ended it: leave it to the closing job
    mov     dword [rbx + CTX.killed], 1
    add     rax, 5000
    mov     [rbx + CTX.deadline], rax
    mov     rcx, rbx
    lea     rdx, [text_killed]
    call    log_server
    mov     rcx, rbx
    call    end_server
    jmp     .loop

    ; Alertable, so completion routines and kicks run in this wait.
.sleep:
    mov     rcx, [rbx + CTX.process]
    mov     edx, esi
    mov     r8d, 1
    call    WaitForSingleObjectEx
    cmp     eax, WAIT_OBJECT_0
    jne     .loop

.gone:
    mov     dword [LOCAL(P_CODE)], 0
    mov     rcx, [rbx + CTX.process]
    lea     rdx, [LOCAL(P_CODE)]
    call    GetExitCodeProcess
    mov     rcx, rbx
    call    finish_reading
    mov     rcx, rbx
    call    close_input
    cmp     dword [LOCAL(P_CODE)], 0
    je      .explained
    cmp     dword [rbx + CTX.killed], 0
    jne     .explained
    mov     rcx, rbx
    mov     edx, [LOCAL(P_CODE)]
    call    log_exit
.explained:
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    mov     esi, [rbx + CTX.detached]
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    test    esi, esi
    jnz     .free                       ; it was meant to stop
    mov     rcx, rbx
    mov     edx, [LOCAL(P_CODE)]
    call    exit_unexpected
    jmp     .free

.start_failed:                          ; eax: Windows' error code
    mov     rcx, rbx
    mov     edx, eax
    call    start_failed

.free:
    mov     rcx, rbx
    call    free_server
    call    heap_shrink                 ; back in the waiting state, unless the next server runs already
    xor     eax, eax                    ; thread_event (main.win.asm) gives the pages back
    LEAVE_PROC
ENDPROC

; ---- Its pipes ------------------------------------------------------------------

; ASYNC field - prepares an OVERLAPPED of the server rbx for a call; it carries
; the CTX to the completion routine. Leaves its address in r9.
%macro ASYNC 1
    lea     r9, [rbx + CTX.%1]
    xor     eax, eax
    mov     [r9], rax
    mov     [r9 + 8], rax
    mov     [r9 + 16], rax
    mov     [r9 + OVERLAPPED_EVENT], rbx
%endmacro

; -----------------------------------------------------------------------------
; read_output(ctx) - asks for the next bytes of the server's stdout. When the
; pipe has ended, the last unfinished line is handled and .ended is set.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC read_output, 0, rbx
    mov     rbx, rcx
    lea     rcx, [rbx + CTX.lines]
    call    lines_room
    test    rax, rax
    jz      .too_long
    mov     r8d, READ_LIMIT
    cmp     rdx, r8
    cmovb   r8, rdx
    mov     rdx, rax
    ASYNC   overOut
    mov     rcx, [rbx + CTX.output]
    lea     rax, [output_arrived]
    mov     [ARG(5)], rax
    mov     dword [rbx + CTX.reading], 1
    call    ReadFileEx
    test    eax, eax
    jnz     .done
    mov     dword [rbx + CTX.reading], 0
    mov     dword [rbx + CTX.ended], 1
    lea     rcx, [rbx + CTX.lines]
    call    lines_rest
    test    rax, rax
    jz      .done
    mov     rcx, rbx
    mov     r8, rdx
    mov     rdx, rax
    call    route_backend
    mov     rcx, rbx
    call    pass_end
.done:
    LEAVE_PROC
.too_long:
    mov     dword [rbx + CTX.ended], 1
    mov     rcx, rbx
    lea     rdx, [text_too_long]
    call    log_server
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; output_arrived(error, bytes, overlapped) - completion routine: routes every
; complete line that has arrived, then reads on. While the client is slow to
; take a line this does not return, and the server's pipe fills: that is the
; brake.
;   ecx Win32 error, edx bytes read, r8 OVERLAPPED*
; -----------------------------------------------------------------------------
PROC output_arrived, 0, rbx
    mov     rbx, [r8 + OVERLAPPED_EVENT]
    mov     dword [rbx + CTX.reading], 0
    test    ecx, ecx
    jnz     .read                       ; ended or cancelled: the next read says so
    mov     edx, edx
    add     [rbx + CTX.lines + LINEBUF.end], rdx
.line:
    lea     rcx, [rbx + CTX.lines]
    call    lines_next
    test    rax, rax
    jz      .taken
    mov     rcx, rbx
    mov     r8, rdx
    mov     rdx, rax
    call    route_backend
    jmp     .line
.taken:
    mov     rcx, rbx
    call    pass_end                    ; before the lines' memory is used again
    lea     rcx, [rbx + CTX.lines]
    call    lines_compact
.read:
    mov     rcx, rbx
    call    read_output
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; read_errors(ctx) - asks for the next bytes of the server's stderr. It must be
; read all the time: a full pipe would stop the server at its next message.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC read_errors, 0, rbx
    mov     rbx, rcx
    ASYNC   overErrors
    mov     rcx, [rbx + CTX.errors]
    lea     rdx, [rbx + CTX.errorChunk]
    mov     r8d, ERROR_CHUNK
    lea     rax, [errors_arrived]
    mov     [ARG(5)], rax
    mov     dword [rbx + CTX.readingErrors], 1
    call    ReadFileEx
    test    eax, eax
    jnz     .done
    mov     dword [rbx + CTX.readingErrors], 0
    mov     dword [rbx + CTX.errorsEnded], 1
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; errors_arrived(error, bytes, overlapped) - completion routine: keeps the last
; bytes of stderr, for log_exit, and reads on.
;   ecx Win32 error, edx bytes read (at most 4,096), r8 OVERLAPPED*
; -----------------------------------------------------------------------------
PROC errors_arrived, 0, rbx
    mov     rbx, [r8 + OVERLAPPED_EVENT]
    mov     dword [rbx + CTX.readingErrors], 0
    test    ecx, ecx
    jnz     .read
    mov     rcx, rbx
    call    errors_keep
.read:
    mov     rcx, rbx
    call    read_errors
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; backend_send(ctx) - writes the next line to the server's stdin, unless a
; write is under way: its completion comes back here. The proxy's own lines go
; first, the client's once the handshake is done.
;   rcx CTX*; runs on the server's thread
; -----------------------------------------------------------------------------
PROC backend_send, 0, rbx, rsi
    mov     rbx, rcx
    cmp     dword [rbx + CTX.writing], 0
    jne     .done
    cmp     qword [rbx + CTX.input], 0
    je      .done
    mov     rsi, [rbx + CTX.current]
    test    rsi, rsi
    jnz     .write                      ; the rest of a line the pipe took only in part
    call    next_block
    mov     rsi, rax
    test    rax, rax
    jz      .done
.write:
    mov     rax, [rsi + BLOCK.sent]
    lea     rdx, [rsi + BLOCK.data + rax]
    mov     r8, [rsi + BLOCK.length]
    sub     r8, rax
    ASYNC   overIn
    mov     rcx, [rbx + CTX.input]
    lea     rax, [input_taken]
    mov     [ARG(5)], rax
    mov     dword [rbx + CTX.writing], 1
    call    WriteFileEx
    test    eax, eax
    jnz     .done
    mov     dword [rbx + CTX.writing], 0
    mov     rcx, rbx                    ; the server stopped listening; its end is reported by the
    call    close_input                 ; pump, which waits for the process
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; input_taken(error, bytes, overlapped) - completion routine of a write.
;   ecx Win32 error, edx bytes written, r8 OVERLAPPED*
; -----------------------------------------------------------------------------
PROC input_taken, 0, rbx
    mov     rbx, [r8 + OVERLAPPED_EVENT]
    mov     dword [rbx + CTX.writing], 0
    test    ecx, ecx
    jnz     .broken
    mov     rcx, [rbx + CTX.current]
    mov     edx, edx
    add     [rcx + BLOCK.sent], rdx
    mov     rax, [rcx + BLOCK.sent]
    cmp     rax, [rcx + BLOCK.length]
    jb      .next
    mov     qword [rbx + CTX.current], 0
    mov     rdx, rcx
    mov     rcx, rbx
    call    block_done
.next:
    mov     rcx, rbx
    call    backend_send
    LEAVE_PROC
.broken:
    mov     rcx, rbx
    call    close_input
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; close_input(ctx) - closes the server's stdin, MCP's way of asking it to leave,
; and drops what was still queued for it. Safe to call again.
;   rcx CTX*; no write may be under way
; -----------------------------------------------------------------------------
PROC close_input, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + CTX.input]
    test    rcx, rcx
    jz      .closed
    mov     qword [rbx + CTX.input], 0
    call    CloseHandle
.closed:
    mov     rcx, rbx
    mov     rdx, [rbx + CTX.current]
    mov     qword [rbx + CTX.current], 0
    call    block_done
    mov     rcx, rbx
    call    drop_queue
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; finish_reading(ctx) - after the process has ended: takes what it still wrote,
; and leaves no call pending that would write into freed memory.
;   rcx CTX*
; Ending the job first ends whatever the server left behind, and with it the
; last holders of the pipes, so the pipes end too. If they do not within two
; seconds, the reads are cancelled.
; -----------------------------------------------------------------------------
PROC finish_reading, 0, rbx, rsi
    mov     rbx, rcx
    mov     rcx, [rbx + CTX.job]
    mov     qword [rbx + CTX.job], 0
    test    rcx, rcx
    jz      .no_job
    call    CloseHandle
.no_job:
    call    GetTickCount64
    lea     rsi, [rax + 2000]
.next:
    mov     eax, [rbx + CTX.reading]
    or      eax, [rbx + CTX.readingErrors]
    or      eax, [rbx + CTX.writing]
    jz      .done
    call    GetTickCount64
    cmp     rax, rsi
    jb      .wait
    lea     rsi, [rax + 2000]
    mov     rcx, [rbx + CTX.output]
    xor     edx, edx
    call    CancelIoEx
    mov     rcx, [rbx + CTX.errors]
    xor     edx, edx
    call    CancelIoEx
    mov     rcx, [rbx + CTX.input]
    test    rcx, rcx
    jz      .wait
    xor     edx, edx
    call    CancelIoEx
.wait:
    mov     ecx, 100
    mov     edx, 1
    call    SleepEx
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; end_server(ctx) - ends the server and everything it started, now.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC end_server, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + CTX.job]
    mov     edx, 1
    test    rcx, rcx
    jz      .alone
    call    TerminateJobObject
    LEAVE_PROC
.alone:
    mov     rcx, [rbx + CTX.process]
    call    TerminateProcess
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; free_server(ctx) - closes and frees everything a server had, its CTX included.
;   rcx CTX* that the router has forgotten, with no call pending
; -----------------------------------------------------------------------------
PROC free_server, 0, rbx, rsi
    mov     rbx, rcx
    call    close_input
    mov     rsi, [rbx + CTX.job]
    call    .close
    mov     rsi, [rbx + CTX.process]
    call    .close
    mov     rsi, [rbx + CTX.output]
    call    .close
    mov     rsi, [rbx + CTX.errors]
    call    .close
    lea     rcx, [rbx + CTX.lines]
    call    lines_free
    lea     rcx, [router_lock]          ; .thread was written under it, maybe just now
    call    AcquireSRWLockExclusive
    lea     rcx, [rbx + CTX.asked]
    call    ids_clear
    lea     rcx, [rbx + CTX.asking]
    call    ids_clear
    xor     esi, esi
    cmp     dword [rbx + CTX.keepThread], 0
    jne     .kept
    mov     rsi, [rbx + CTX.thread]
.kept:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    call    .close
    mov     rcx, rbx
    call    memory_free
    LEAVE_PROC

.close:                                 ; closes the handle in rsi, unless it is 0
    sub     rsp, 40
    test    rsi, rsi
    jz      .nothing
    mov     rcx, rsi
    call    CloseHandle
.nothing:
    add     rsp, 40
    ret
ENDPROC

; ---- Starting processes -----------------------------------------------------------

; -----------------------------------------------------------------------------
; pipe_pair(mode, access, ours, theirs) - makes a pipe whose near end works
; asynchronously and whose far end is an ordinary, inheritable handle, which is
; what a child expects as stdin or stdout. (CreatePipe cannot do that.)
;   ecx PIPE_ACCESS_* of our end, edx access rights of the far end,
;   r8 and r9 where to put the two handles
;   returns eax = 0, or a Win32 error code with nothing left open
; -----------------------------------------------------------------------------
PROC pipe_pair, 456, rbx, rsi, rdi, r12, r13
    mov     ebx, ecx
    mov     r12d, edx
    mov     rsi, r8
    mov     rdi, r9
    call    GetCurrentProcessId
    mov     eax, eax
    mov     [LOCAL(0)], rax
    call    next_number
    mov     [LOCAL(8)], rax
    lea     rcx, [LOCAL(16)]
    call    QueryPerformanceCounter     ; so nobody can guess the name and be there first
    lea     rcx, [LOCAL(24)]
    lea     rdx, [LOCAL(152)]
    lea     r8, [pipe_name]
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [LOCAL(152)]
    lea     rdx, [LOCAL(24)]
    mov     r8, rax
    sub     r8, rdx
    call    widen

    lea     rcx, [LOCAL(152)]
    mov     edx, FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE
    or      edx, ebx
    mov     r8d, PIPE_REJECT_REMOTE_CLIENTS
    mov     r9d, 1
    mov     qword [ARG(5)], PIPE_SIZE
    mov     qword [ARG(6)], PIPE_SIZE
    mov     qword [ARG(7)], 0
    mov     qword [ARG(8)], 0
    call    CreateNamedPipeW
    cmp     rax, -1
    je      .failed
    mov     r13, rax
    mov     qword [LOCAL(432)], 24      ; SECURITY_ATTRIBUTES: inheritable
    mov     qword [LOCAL(440)], 0
    mov     qword [LOCAL(448)], 1
    lea     rcx, [LOCAL(152)]
    mov     edx, r12d
    xor     r8d, r8d
    lea     r9, [LOCAL(432)]
    mov     qword [ARG(5)], OPEN_EXISTING
    mov     qword [ARG(6)], 0
    mov     qword [ARG(7)], 0
    call    CreateFileW
    cmp     rax, -1
    je      .half
    mov     [rsi], r13
    mov     [rdi], rax
    xor     eax, eax
    LEAVE_PROC
.half:
    call    GetLastError
    mov     ebx, eax
    mov     rcx, r13
    call    CloseHandle
    mov     eax, ebx
    LEAVE_PROC
.failed:
    call    GetLastError
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; create_job(ctx) - makes the job that ends the server when its handle closes.
;   rcx CTX*; sets .job, or leaves it 0 when Windows refuses
; -----------------------------------------------------------------------------
PROC create_job, 144, rbx, rsi
    mov     rbx, rcx
    xor     ecx, ecx
    xor     edx, edx
    call    CreateJobObjectW
    test    rax, rax
    jz      .done
    mov     rsi, rax
    lea     rdx, [LOCAL(0)]             ; JOBOBJECT_EXTENDED_LIMIT_INFORMATION, all zero but the flags
    mov     ecx, 144 / 8
.clear:
    mov     qword [rdx], 0
    add     rdx, 8
    dec     ecx
    jnz     .clear
    ; DIE_ON_UNHANDLED_EXCEPTION: a crashing server ends, instead of holding its
    ; memory behind an error dialog that nobody will ever see.
    mov     dword [LOCAL(16)], JOB_LIMITS
    mov     rcx, rsi
    mov     edx, 9                      ; JobObjectExtendedLimitInformation
    lea     r8, [LOCAL(0)]
    mov     r9d, 144
    call    SetInformationJobObject
    test    eax, eax
    jz      .useless
    mov     [rbx + CTX.job], rsi
.done:
    LEAVE_PROC
.useless:
    mov     rcx, rsi
    call    CloseHandle
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; launch(ctx, commandLine, handles, child) - starts a process without a window,
; inside the server's job from its first instruction on.
;   rcx CTX* (.job may be 0), rdx wide command line (Windows writes to it),
;   r8 address of three handles for stdin, stdout and stderr, which are then
;   the only ones it inherits, or 0 for a process that gets none,
;   r9 CHILD* to fill
;   returns eax = 0, or a Win32 error code
; -----------------------------------------------------------------------------
%define N_STARTUP       0
%define N_ATTRIBUTES    (STARTUP_size)
%define N_SIZE          (N_ATTRIBUTES + 192)

PROC launch, N_SIZE + 8, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rdi, r9
    lea     rdx, [LOCAL(0)]
    mov     ecx, (N_SIZE + 8) / 8
.clear:
    mov     qword [rdx], 0
    add     rdx, 8
    dec     ecx
    jnz     .clear
    mov     dword [LOCAL(N_STARTUP + STARTUP.size)], STARTUP_size
    xor     r13d, r13d                  ; r13d: attributes in use
    mov     qword [LOCAL(N_SIZE)], 192
    lea     rcx, [LOCAL(N_ATTRIBUTES)]
    mov     edx, 2
    xor     r8d, r8d
    lea     r9, [LOCAL(N_SIZE)]
    call    InitializeProcThreadAttributeList
    test    eax, eax
    jz      .failed
    lea     rax, [LOCAL(N_ATTRIBUTES)]
    mov     [LOCAL(N_STARTUP + STARTUP.attributes)], rax
    test    rsi, rsi
    jz      .job
    mov     dword [LOCAL(N_STARTUP + STARTUP.flags)], STARTF_USESTDHANDLES
    mov     rax, [rsi]
    mov     [LOCAL(N_STARTUP + STARTUP.input)], rax
    mov     rax, [rsi + 8]
    mov     [LOCAL(N_STARTUP + STARTUP.output)], rax
    mov     rax, [rsi + 16]
    mov     [LOCAL(N_STARTUP + STARTUP.errors)], rax
    mov     r8d, PROC_THREAD_ATTRIBUTE_HANDLE_LIST
    mov     r9, rsi
    mov     eax, 24
    call    .attribute
    test    eax, eax
    jz      .failed_list
.job:
    cmp     qword [rbx + CTX.job], 0
    je      .create
    mov     r8d, PROC_THREAD_ATTRIBUTE_JOB_LIST
    lea     r9, [rbx + CTX.job]
    mov     eax, 8
    call    .attribute
    test    eax, eax
    jz      .failed_list
.create:
    xor     ecx, ecx
    mov     rdx, r12
    xor     r8d, r8d
    xor     r9d, r9d
    xor     eax, eax
    test    rsi, rsi
    setnz   al
    mov     [ARG(5)], rax               ; inherit handles: only with a list of them
    mov     qword [ARG(6)], CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT
    mov     qword [ARG(7)], 0           ; this process's environment
    mov     qword [ARG(8)], 0           ; and its current folder
    lea     rax, [LOCAL(N_STARTUP)]
    mov     [ARG(9)], rax
    mov     [ARG(10)], rdi
    call    CreateProcessW
    test    eax, eax
    jz      .failed_list
    lea     rcx, [LOCAL(N_ATTRIBUTES)]
    call    DeleteProcThreadAttributeList
    xor     eax, eax
    LEAVE_PROC
.failed_list:
    call    GetLastError
    mov     r13d, eax
    lea     rcx, [LOCAL(N_ATTRIBUTES)]
    call    DeleteProcThreadAttributeList
    mov     eax, r13d
    LEAVE_PROC
.failed:
    call    GetLastError
    LEAVE_PROC

.attribute:                             ; adds attribute r8d with its value at r9, rax bytes long
    sub     rsp, 8 + 64
    lea     rcx, [rsp + 8 + 64 + 8 + LOCALS + N_ATTRIBUTES]
    xor     edx, edx
    mov     [ARG(5)], rax
    mov     qword [ARG(6)], 0
    mov     qword [ARG(7)], 0
    call    UpdateProcThreadAttribute
    add     rsp, 8 + 64
    ret
ENDPROC

; -----------------------------------------------------------------------------
; command_file(options, extension) - finds a command file (npm's npx.cmd, a
; .bat) that the command line names without its folder.
;   rcx OPTIONS*; parts two to four of its scratch space are overwritten
;   rdx wide extension to put behind the name, or 0 for a name that has one
;   returns rax = the file's full path in part four, or 0 when the name has a
;   folder, is not a command file's, or is not on PATH
; MCP clients start such names, and what works without this proxy has to work
; behind it. CreateProcess does half of it: for "npx" it tries npx.exe alone,
; and for "npx.cmd" it starts a cmd.exe that takes the current folder for the
; script's own (%~dp0), where npx then misses its files. A full path mends both.
; Only PATH is searched: the current folder, which Windows would try first, is
; the client's, and often holds somebody else's repository.
; -----------------------------------------------------------------------------
PROC command_file, 0, rbx, rsi, rdi
    mov     rbx, [rcx + OPTIONS.scratch]
    mov     rax, [rcx + OPTIONS.argv]
    mov     rcx, [rcx + OPTIONS.first]
    mov     rsi, [rax + rcx * 8]        ; rsi: the name
    mov     rdi, rdx                    ; rdi: the extension
    mov     rax, rsi
.character:
    movzx   ecx, word [rax]
    cmp     ecx, '\'
    je      .none
    cmp     ecx, '/'
    je      .none
    cmp     ecx, ':'
    je      .none
    add     rax, 2
    test    ecx, ecx
    jnz     .character
    test    rdi, rdi
    jnz     .path
    sub     rax, 10                     ; the last four characters, in front of the terminator
    cmp     rax, rsi
    jb      .none
    mov     rax, [rax]
    mov     rcx, 0x0020002000200020
    or      rax, rcx                    ; .CMD is .cmd; a dot has this bit already
    cmp     rax, [extension_cmd]
    je      .path
    cmp     rax, [extension_bat]
    jne     .none
.path:
    lea     rcx, [variable_path]
    lea     rdx, [rbx + PATH_BYTES]
    mov     r8d, PATH_CHARS
    call    GetEnvironmentVariableW
    dec     eax
    cmp     eax, PATH_CHARS - 1
    jae     .none                       ; 0 for no PATH, or one that does not fit
    lea     rcx, [rbx + 2 * PATH_BYTES]
    mov     rdx, rsi
    call    chars_copy
    test    rdi, rdi
    jz      .search
    mov     rcx, rax                    ; not left to SearchPathW: it adds none to "my.server"
    mov     rdx, rdi
    call    chars_copy
.search:
    lea     rcx, [rbx + PATH_BYTES]
    lea     rdx, [rbx + 2 * PATH_BYTES]
    xor     r8d, r8d
    mov     r9d, PATH_CHARS
    lea     rax, [rbx + 3 * PATH_BYTES]
    mov     [ARG(5)], rax
    mov     qword [ARG(6)], 0
    call    SearchPathW
    dec     eax
    cmp     eax, PATH_CHARS - 1
    jae     .none                       ; 0 for not found, or a path that does not fit
    lea     rax, [rbx + 3 * PATH_BYTES]
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; create_server(ctx) - starts the server's process and connects its pipes.
;   rcx CTX*
;   returns eax = 0, or a Win32 error code
; The command line after the program's name is passed on exactly as this
; process received it: a server must not see that a proxy stands before it.
; -----------------------------------------------------------------------------
%define S_HANDLES       0               ; the far ends: stdin, stdout, stderr
%define S_CHILD         24
%define S_ARGS          (S_CHILD + CHILD_size)
%define S_PROGRAM       (S_ARGS + 24)   ; wide: the program as it is started

PROC create_server, S_PROGRAM + 8, rbx, rsi, rdi, r12
    mov     rbx, rcx
    xor     eax, eax
    mov     [LOCAL(S_HANDLES)], rax
    mov     [LOCAL(S_HANDLES + 8)], rax
    mov     [LOCAL(S_HANDLES + 16)], rax
    mov     esi, 8                      ; ERROR_NOT_ENOUGH_MEMORY
    call    options_open
    mov     rdi, rax                    ; rdi: OPTIONS*
    test    rax, rax
    jz      .done
    mov     rcx, rax
    lea     rdx, [rbx + CTX.fingerprint] ; of the files this very process will load
    call    fingerprint

    mov     ecx, PIPE_ACCESS_OUTBOUND
    mov     edx, GENERIC_READ | FILE_WRITE_ATTRIBUTES
    lea     r8, [rbx + CTX.input]
    lea     r9, [LOCAL(S_HANDLES)]
    call    pipe_pair
    mov     esi, eax
    test    eax, eax
    jnz     .done
    mov     ecx, PIPE_ACCESS_INBOUND
    mov     edx, GENERIC_WRITE | FILE_READ_ATTRIBUTES
    lea     r8, [rbx + CTX.output]
    lea     r9, [LOCAL(S_HANDLES + 8)]
    call    pipe_pair
    mov     esi, eax
    test    eax, eax
    jnz     .done
    mov     ecx, PIPE_ACCESS_INBOUND
    mov     edx, GENERIC_WRITE | FILE_READ_ATTRIBUTES
    lea     r8, [rbx + CTX.errors]
    lea     r9, [LOCAL(S_HANDLES + 16)]
    call    pipe_pair
    mov     esi, eax
    test    eax, eax
    jnz     .done
    mov     rcx, rbx
    call    create_job
    xor     r12d, r12d                  ; r12d: why it runs without a job, 0 when it has one
    cmp     qword [rbx + CTX.job], 0
    jne     .start
    call    GetLastError
    mov     r12d, eax
.start:
    mov     rcx, rdi
    xor     edx, edx                    ; "npx.cmd" would start, but look for its files elsewhere
    call    command_file
    test    rax, rax
    jnz     .found
    mov     rax, [rdi + OPTIONS.argv]
    mov     rdx, [rdi + OPTIONS.first]
    mov     rax, [rax + rdx * 8]
.found:
    mov     [LOCAL(S_PROGRAM)], rax
.launch:
    ; "<program>"<the rest of our own command line>
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     word [rcx], '"'
    add     rcx, 2
    mov     rdx, [LOCAL(S_PROGRAM)]
    call    chars_copy
    mov     word [rax], '"'
    lea     rcx, [rax + 2]
    mov     rax, [rdi + OPTIONS.ends]
    mov     rdx, [rdi + OPTIONS.first]
    mov     rdx, [rax + rdx * 8]
    call    chars_copy
    mov     rcx, rbx
    mov     rdx, [rdi + OPTIONS.scratch]
    lea     r8, [LOCAL(S_HANDLES)]
    lea     r9, [LOCAL(S_CHILD)]
    call    launch
    mov     esi, eax
    test    eax, eax
    jz      .started
    cmp     eax, 2                      ; ERROR_FILE_NOT_FOUND
    jne     .refused
    mov     rax, [rdi + OPTIONS.argv]
    mov     rdx, [rdi + OPTIONS.first]
    mov     rax, [rax + rdx * 8]
    cmp     rax, [LOCAL(S_PROGRAM)]
    jne     .done                       ; a command file that has gone since it was found
    mov     rcx, rdi
    lea     rdx, [extension_cmd]        ; no program "npx": a command file then
    call    command_file
    test    rax, rax
    jnz     .found
    mov     rcx, rdi
    lea     rdx, [extension_bat]
    call    command_file
    test    rax, rax
    jnz     .found
    jmp     .done                       ; esi still says that there is no such file
.refused:
    ; Inside a job that forbids nested ones (a sandbox with UI limits), a server
    ; without a job of ours is better than none: it is told to leave as usual,
    ; and only a killed proxy could leave it behind.
    mov     rcx, [rbx + CTX.job]
    test    rcx, rcx
    jz      .done
    cmp     eax, 5                      ; ERROR_ACCESS_DENIED
    jne     .done
    mov     r12d, eax
    mov     qword [rbx + CTX.job], 0
    call    CloseHandle
    jmp     .launch
.started:
    mov     rax, [LOCAL(S_CHILD + CHILD.process)]
    mov     [rbx + CTX.process], rax
    mov     eax, [LOCAL(S_CHILD + CHILD.pid)]
    mov     [rbx + CTX.pid], rax
    mov     rcx, [LOCAL(S_CHILD + CHILD.thread)]
    call    CloseHandle
    test    r12d, r12d
    jz      .done
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     edx, r12d
    call    system_message
    mov     rcx, [rbx + CTX.pid]
    mov     [LOCAL(S_ARGS)], rcx
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     [LOCAL(S_ARGS + 8)], rcx
    sub     rax, rcx
    mov     [LOCAL(S_ARGS + 16)], rax
    lea     rcx, [text_no_job]
    lea     rdx, [LOCAL(S_ARGS)]
    call    log_event
.done:
    ; Our copies of the far ends must go in any case: while one is open, the
    ; server's stdout would never end.
    mov     r12d, 2
.handle:
    mov     rcx, [LOCAL(S_HANDLES) + r12 * 8]
    test    rcx, rcx
    jz      .next_handle
    call    CloseHandle
.next_handle:
    dec     r12d
    jns     .handle
    mov     rcx, rdi
    call    memory_free
    mov     eax, esi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; start_companion(ctx) - starts the --on-backend-start program for this server,
; with {pid} and {name} in its arguments replaced. Its failure is logged and
; changes nothing else: a companion must never stop a server from serving.
;   rcx CTX* of a server that just started
; -----------------------------------------------------------------------------
PROC start_companion, CHILD_size + 40, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    call    options_open
    test    rax, rax
    jz      .out
    mov     rdi, rax
    mov     r13, [rdi + OPTIONS.hook]
    test    r13, r13
    jz      .free
    ; The process id as wide text, behind the command line in the scratch space.
    mov     r12, [rdi + OPTIONS.scratch]
    add     r12, 2 * PATH_BYTES + 64
    lea     rcx, [LOCAL(CHILD_size)]
    mov     rdx, [rbx + CTX.pid]
    call    put_decimal
    mov     rcx, r12
    lea     rdx, [LOCAL(CHILD_size)]
    mov     r8, rax
    sub     r8, rdx
    call    widen

    mov     rcx, [rdi + OPTIONS.scratch]
    mov     word [rcx], '"'
    add     rcx, 2
    mov     rdx, r13
    call    chars_copy
    mov     dword [rax], '"' | (' ' << 16)
    lea     rcx, [rax + 4]
    mov     word [rcx], 0
    mov     rsi, [rdi + OPTIONS.hookArgs]
    test    rsi, rsi
    jz      .launch
.character:                             ; rsi: the template, rcx: the command line
    movzx   eax, word [rsi]
    cmp     eax, '{'
    jne     .plain
    mov     rdx, r12
    mov     r8, 'p' | ('i' << 16) | ('d' << 32) | ('}' << 48)
    lea     r9, [rsi + 10]
    cmp     [rsi + 2], r8
    je      .insert
    mov     rdx, [rdi + OPTIONS.name]
    mov     r8, 'n' | ('a' << 16) | ('m' << 32) | ('e' << 48)
    lea     r9, [rsi + 12]
    cmp     [rsi + 2], r8
    jne     .plain
    cmp     word [rsi + 10], '}'
    jne     .plain
.insert:
    mov     rsi, r9
    call    chars_copy
    mov     rcx, rax
    jmp     .character
.plain:
    mov     [rcx], ax
    add     rcx, 2
    add     rsi, 2
    test    eax, eax
    jnz     .character

.launch:
    mov     rcx, rbx
    mov     rdx, [rdi + OPTIONS.scratch]
    xor     r8d, r8d
    lea     r9, [LOCAL(0)]
    call    launch
    test    eax, eax
    jnz     .failed
    mov     rcx, [LOCAL(CHILD.thread)]
    call    CloseHandle
    mov     rcx, [LOCAL(CHILD.process)]
    call    CloseHandle
    mov     rax, [rbx + CTX.pid]
    mov     [LOCAL(CHILD_size)], rax
    mov     eax, [LOCAL(CHILD.pid)]
    mov     [LOCAL(CHILD_size + 8)], rax
    mov     rax, r13                    ; the program's name without its folder
.name:
    movzx   ecx, word [r13]
    add     r13, 2
    cmp     ecx, '\'
    je      .folder
    cmp     ecx, '/'
    jne     .name_end
.folder:
    mov     rax, r13
.name_end:
    test    ecx, ecx
    jnz     .name
    mov     [LOCAL(CHILD_size + 16)], rax
    lea     rcx, [text_companion]
    jmp     .log
.failed:
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     edx, eax
    call    system_message
    mov     rcx, [rbx + CTX.pid]
    mov     [LOCAL(CHILD_size)], rcx
    mov     [LOCAL(CHILD_size + 8)], r13
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     [LOCAL(CHILD_size + 16)], rcx
    sub     rax, rcx
    mov     [LOCAL(CHILD_size + 24)], rax
    lea     rcx, [text_companion_failed]
.log:
    lea     rdx, [LOCAL(CHILD_size)]
    call    log_event
.free:
    mov     rcx, rdi
    call    memory_free
.out:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; session_end() - ends a session whose client has left: stops the server, waits
; until it is gone, and until the client has taken what was still on its way.
; -----------------------------------------------------------------------------
%define STOP_WAIT       10000           ; ms: longer than a server's thread needs to end it

PROC session_end, 0, rbx
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    xor     ebx, ebx                    ; rbx: the server's thread
    mov     rcx, [router_ctx]
    test    rcx, rcx
    jz      .stopped
    call    backend_stop
    mov     rbx, rax
.stopped:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    test    rbx, rbx
    jz      .flush
    mov     rcx, rbx
    mov     edx, STOP_WAIT
    call    WaitForSingleObject
    mov     rcx, rbx
    call    CloseHandle
.flush:
    call    out_finish
    LEAVE_PROC
ENDPROC

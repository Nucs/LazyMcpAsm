; =============================================================================
; server.unix.asm - the real server on Linux and macOS: starting it, talking to
; it, stopping it. (server.win.asm does it for Windows, with a thread for each.)
;
; There is one thread, and it sleeps in one poll for everything (main.unix.asm).
; After each wake-up it reads what the servers have written (read_output,
; read_errors), notes whose process has ended (server_look), and before it sleeps
; again every server has its turn: server_turn does what is due for one, and says
; when to come again at the latest. A stopped server may still be leaving while
; the next one runs, so there is a list of them.
;
; What keeps a server from outliving its session:
;   - It is born into a process group of its own, with whatever it starts, and
;     that group is ended as a whole when the server has ended or did not leave.
;   - It inherits its three pipe ends and nothing else, so it can never hold
;     the client's pipes open.
;   - When it must stop, its stdin is closed, which is how MCP asks a server to
;     leave. STOP_GRACE later its group is told to end (SIGTERM), and FORCE_GRACE
;     after that it is ended (SIGKILL).
;   - When this process is killed itself, its ends of the pipes are closed by the
;     kernel, so the server sees the end of its input; and on Linux the kernel
;     ends the server's own process, too (sys_die_with).
; =============================================================================
%define IN_SERVER
%include "lazymcp.inc"

%define STOP_GRACE          2000        ; ms a server gets to leave by itself
%define FORCE_GRACE         1000        ; ms it gets to clean up after SIGTERM
%define GIVE_UP             5000        ; ms after which not even SIGKILL ended it: it hangs in the kernel
%define READ_LIMIT          1048576     ; most bytes per read
%define TEMPLATE_ROOM       8192        ; bytes for the companion's arguments, before they are split

TEXT null_device, "/dev/null"
TEXT shell, "/bin/sh"
TEXT variable_path, "PATH"
TEXT usual_path, "/usr/local/bin:/usr/bin:/bin" ; where to look when there is no PATH

section .bss
alignb 8
global servers, hurried
servers:        resq 1                  ; the first CTX of the list, 0 when no server runs
hurried:        resd 1                  ; 1 once this process was told to end: a server gets no STOP_GRACE then

section .text

; ---- Called by backend.asm -------------------------------------------------------

; -----------------------------------------------------------------------------
; server_begin(ctx) - puts a server on the list. Its process is started when it
; has its turn, after the request that needs it was queued.
;   rcx CTX*, ready to be run
;   returns eax = 1: nothing can go wrong here (on Windows it can)
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION server_begin, 1
    mov     rax, [servers]
    mov     [rcx + CTX.following], rax
    mov     [servers], rcx
    mov     eax, 1
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; server_wake(ctx) - says that there is something to send. Nothing has to be done
; for that: every server has its turn before this process sleeps again.
;   rcx CTX*
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION server_wake, 1
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; backend_stop(ctx) - has a server stopped, because the client has left. It is
; forgotten at once.
;   rcx CTX* in router_ctx
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION backend_stop, 1
    mov     dword [rcx + CTX.stop], 1
    jmp     router_forget
ENDFUNCTION

; ---- Called by main.unix.asm --------------------------------------------------------

; -----------------------------------------------------------------------------
; server_turn(ctx) - does what is due for one server: starts it, sends it what
; waits, stops it, or buries it.
;   rcx CTX* in the list; it is freed when the server is gone
;   returns rax = milliseconds until it wants its next turn, -1 for never:
;   whatever its pipes or its process bring wakes this process anyway
; -----------------------------------------------------------------------------
PROC server_turn, 0, rbx, rsi, rdi
    mov     rbx, rcx
    cmp     dword [rbx + CTX.launched], 0
    jne     .running
    mov     dword [rbx + CTX.launched], 1
    call    create_server
    test    eax, eax
    jnz     .start_failed
    mov     rcx, rbx
    call    log_started                 ; before any answer can go out: tests and people rely on it
    mov     rcx, rbx
    call    start_companion
    call    now_ms
    add     rax, [idle_timeout]
    mov     [rbx + CTX.checkAt], rax
.running:
    cmp     dword [rbx + CTX.gone], 0
    jne     .gone
    mov     rcx, rbx
    call    backend_send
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
    cmp     qword [idle_timeout], 0
    je      .never
    call    now_ms
    mov     rcx, rax
    mov     rax, [rbx + CTX.checkAt]
    sub     rax, rcx
    jg      .out

    ; The one wake-up of an idle period. Traffic only moves .last, never this
    ; timer, so a busy server pays nothing for it.
    mov     rdi, rcx                    ; rdi: now
    cmp     dword [rbx + CTX.state], STATE_READY
    jne     .busy
    cmp     qword [rbx + CTX.asked + IDS.count], 0
    jne     .busy                       ; however long a call takes, it must not be cut off
    cmp     qword [rbx + CTX.asking + IDS.count], 0
    jne     .busy
    mov     rsi, rdi
    sub     rsi, [rbx + CTX.last]       ; rsi: idle for so long
    mov     rax, [idle_timeout]
    cmp     rsi, rax
    jae     .idle
    add     rax, [rbx + CTX.last]       ; traffic since then: one period after the last line
    mov     [rbx + CTX.checkAt], rax
    sub     rax, rdi
    LEAVE_PROC
.busy:
    mov     rax, [idle_timeout]
    add     rdi, rax
    mov     [rbx + CTX.checkAt], rdi
.out:
    LEAVE_PROC
.never:
    mov     rax, -1
    LEAVE_PROC
.idle:
    mov     rcx, rbx
    call    router_forget
    mov     rcx, rbx
    mov     rdx, rsi
    call    log_idle

.begin_stop:
    mov     dword [rbx + CTX.stopping], 1
    call    now_ms
    add     rax, STOP_GRACE
    mov     [rbx + CTX.deadline], rax
    cmp     dword [rbx + CTX.state], STATE_READY
    je      .stopping
    mov     rcx, rbx                    ; lines held back for a handshake that will not finish
    call    drop_queue
.stopping:
    ; What was handed over before is still delivered; then stdin is closed.
    mov     rax, [rbx + CTX.current]
    or      rax, [rbx + CTX.first]
    or      rax, [rbx + CTX.queue]
    jnz     .grace
    mov     rcx, rbx
    call    close_input
.grace:
    call    now_ms
    mov     rdi, rax
    cmp     dword [rbx + CTX.killed], 0
    jne     .deadline
    cmp     dword [hurried], 0
    jne     .tell                       ; whoever told us to end does not wait for long, either
.deadline:
    mov     rax, [rbx + CTX.deadline]
    sub     rax, rdi
    jg      .out
    cmp     dword [rbx + CTX.killed], 1
    ja      .lost
    je      .force
    mov     rcx, rbx
    lea     rdx, [text_killed]
    call    log_server
.tell:
    mov     dword [rbx + CTX.killed], 1
    mov     rcx, [rbx + CTX.process]
    neg     rcx
    mov     edx, SIGTERM
    call    sys_kill
    lea     rax, [rdi + FORCE_GRACE]
    mov     [rbx + CTX.deadline], rax
    mov     eax, FORCE_GRACE
    LEAVE_PROC
.force:
    mov     dword [rbx + CTX.killed], 2
    mov     rcx, [rbx + CTX.process]
    neg     rcx
    mov     edx, SIGKILL
    call    sys_kill
    lea     rax, [rdi + GIVE_UP]
    mov     [rbx + CTX.deadline], rax
    mov     eax, GIVE_UP
    LEAVE_PROC

.start_failed:                          ; eax: the error number
    mov     rcx, rbx
    mov     edx, eax
    call    start_failed
    jmp     .free
.lost:                                  ; the kernel buries it whenever it lets go of it
.gone:
    mov     rcx, rbx
    call    bury
.free:
    mov     rcx, rbx
    call    free_server
    mov     rax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; server_look() - after a child of this process has ended: finds out which.
; -----------------------------------------------------------------------------
PROC server_look, 0, rbx
    mov     rbx, [servers]
.next:
    test    rbx, rbx
    jz      .done
    mov     rcx, [rbx + CTX.companion]
    test    rcx, rcx
    jz      .server
    xor     edx, edx
    mov     r8d, WNOHANG
    call    sys_wait                    ; nobody asks how a companion ended
    test    rax, rax
    jz      .server
    mov     qword [rbx + CTX.companion], 0
.server:
    mov     rcx, [rbx + CTX.process]
    test    rcx, rcx
    jz      .following
    call    sys_ended
    or      [rbx + CTX.gone], eax
.following:
    mov     rbx, [rbx + CTX.following]
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; read_output(ctx) - takes what a server has written to its stdout and routes
; every line that is complete. When the pipe has ended, the last unfinished line
; is handled and .ended is set.
;   rcx CTX* with an open .output
;   returns eax = 1 when something came and there may be more, else 0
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
    mov     rcx, [rbx + CTX.output]
    call    sys_read
    test    rax, rax
    jg      .arrived
    jz      .ended
    cmp     rax, -EAGAIN
    je      .nothing
    cmp     rax, -EINTR
    je      .nothing
.ended:
    mov     dword [rbx + CTX.ended], 1
    lea     rcx, [rbx + CTX.lines]
    call    lines_rest
    test    rax, rax
    jz      .nothing
    mov     rcx, rbx
    mov     r8, rdx
    mov     rdx, rax
    call    route_backend
    mov     rcx, rbx
    call    pass_end
.nothing:
    xor     eax, eax
    LEAVE_PROC
.too_long:
    mov     dword [rbx + CTX.ended], 1
    mov     rcx, rbx
    lea     rdx, [text_too_long]
    call    log_server
    xor     eax, eax
    LEAVE_PROC
.arrived:
    add     [rbx + CTX.lines + LINEBUF.end], rax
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
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; read_errors(ctx) - takes what a server has written to its stderr. It must be
; read all the time: a full pipe would stop the server at its next message.
;   rcx CTX* with an open .errors
;   returns eax = 1 when something came and there may be more, else 0
; -----------------------------------------------------------------------------
PROC read_errors, 0, rbx
    mov     rbx, rcx
    lea     rdx, [rbx + CTX.errorChunk]
    mov     rcx, [rbx + CTX.errors]
    mov     r8d, ERROR_CHUNK
    call    sys_read
    test    rax, rax
    jg      .arrived
    jz      .ended
    cmp     rax, -EAGAIN
    je      .nothing
    cmp     rax, -EINTR
    je      .nothing
.ended:
    mov     dword [rbx + CTX.errorsEnded], 1
.nothing:
    xor     eax, eax
    LEAVE_PROC
.arrived:
    mov     rcx, rbx
    mov     edx, eax
    call    errors_keep
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; ---- Its input ---------------------------------------------------------------------

; -----------------------------------------------------------------------------
; backend_send(ctx) - writes to the server's stdin what waits for it, as far as
; the pipe takes it now. The rest goes when poll says that there is room.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC backend_send, 0, rbx, rsi
    mov     rbx, rcx
.next:
    cmp     qword [rbx + CTX.input], 0
    je      .done
    mov     rsi, [rbx + CTX.current]
    test    rsi, rsi
    jnz     .write                      ; the rest of a line the pipe took only in part
    mov     rcx, rbx
    call    next_block
    mov     rsi, rax
    test    rax, rax
    jz      .done
.write:
    mov     rax, [rsi + BLOCK.sent]
    lea     rdx, [rsi + BLOCK.data + rax]
    mov     r8, [rsi + BLOCK.length]
    sub     r8, rax
    mov     rcx, [rbx + CTX.input]
    call    sys_write
    test    rax, rax
    js      .refused
    add     [rsi + BLOCK.sent], rax
    mov     rax, [rsi + BLOCK.sent]
    cmp     rax, [rsi + BLOCK.length]
    jb      .write                      ; the pipe is full most likely, and the next write says so
    mov     qword [rbx + CTX.current], 0
    mov     rcx, rbx
    mov     rdx, rsi
    call    block_done
    jmp     .next
.refused:
    cmp     rax, -EINTR
    je      .write
    cmp     rax, -EAGAIN
    je      .done
    mov     rcx, rbx                    ; the server stopped listening; its end shows when its process ends
    call    close_input
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; close_input(ctx) - closes the server's stdin, MCP's way of asking it to leave,
; and drops what was still queued for it. Safe to call again.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC close_input, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + CTX.input]
    test    rcx, rcx
    jz      .closed
    mov     qword [rbx + CTX.input], 0
    call    sys_close
.closed:
    mov     rdx, [rbx + CTX.current]
    test    rdx, rdx
    jz      .drop
    mov     qword [rbx + CTX.current], 0
    mov     rcx, rbx
    call    block_done
.drop:
    mov     rcx, rbx
    call    drop_queue
    LEAVE_PROC
ENDPROC

; ---- Its end -----------------------------------------------------------------------

; -----------------------------------------------------------------------------
; bury(ctx) - after a server's process has ended: ends what it left behind, takes
; what it still wrote, and says so to the log and to the requests that wait.
;   rcx CTX* whose .process has ended, or hangs in the kernel for good
; The group is ended while the dead process still holds its number, so it cannot
; be another group by now.
; -----------------------------------------------------------------------------
PROC bury, 8, rbx, rsi
    mov     rbx, rcx
    mov     rcx, [rbx + CTX.process]
    neg     rcx
    mov     edx, SIGKILL
    call    sys_kill
    mov     dword [LOCAL(0)], 0
    mov     rcx, [rbx + CTX.process]
    lea     rdx, [LOCAL(0)]
    mov     r8d, WNOHANG
    call    sys_wait
    mov     qword [rbx + CTX.process], 0
    mov     rcx, [rbx + CTX.companion]
    test    rcx, rcx
    jz      .output
    mov     qword [rbx + CTX.companion], 0
    xor     edx, edx
    xor     r8d, r8d                    ; it was in that group, so this takes no time
    call    sys_wait
.output:
    cmp     dword [rbx + CTX.ended], 0
    jne     .errors
    mov     rcx, rbx
    call    read_output
    test    eax, eax
    jnz     .output
.errors:
    cmp     dword [rbx + CTX.errorsEnded], 0
    jne     .read
    mov     rcx, rbx
    call    read_errors
    test    eax, eax
    jnz     .errors
.read:
    mov     rcx, rbx
    call    close_input

    mov     eax, [LOCAL(0)]             ; the exit code, or 128 and the signal that ended it, as shells say it
    mov     esi, eax
    shr     esi, 8
    and     esi, 0xFF
    and     eax, 0x7F
    jz      .left
    lea     esi, [rax + 128]
.left:
    test    esi, esi
    jz      .explained
    cmp     dword [rbx + CTX.killed], 0
    jne     .explained
    mov     rcx, rbx
    mov     edx, esi
    call    log_exit
.explained:
    cmp     dword [rbx + CTX.detached], 0
    jne     .done                       ; it was meant to stop
    mov     rcx, rbx
    mov     edx, esi
    call    exit_unexpected
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; free_server(ctx) - closes and frees everything a server had, and takes it off
; the list.
;   rcx CTX* that the router has forgotten
; -----------------------------------------------------------------------------
PROC free_server, 0, rbx
    mov     rbx, rcx
    call    close_input
    mov     rcx, [rbx + CTX.output]
    call    .close
    mov     rcx, [rbx + CTX.errors]
    call    .close
    lea     rcx, [rbx + CTX.lines]
    call    lines_free
    lea     rcx, [rbx + CTX.asked]
    call    ids_clear
    lea     rcx, [rbx + CTX.asking]
    call    ids_clear
    lea     rax, [servers - CTX.following]
.find:
    mov     rcx, [rax + CTX.following]
    test    rcx, rcx
    jz      .unlinked
    cmp     rcx, rbx
    je      .unlink
    mov     rax, rcx
    jmp     .find
.unlink:
    mov     rcx, [rbx + CTX.following]
    mov     [rax + CTX.following], rcx
.unlinked:
    mov     rcx, rbx
    call    memory_free
    LEAVE_PROC

.close:                                 ; closes the file rcx, unless it is 0
    sub     rsp, 8 + LOCALS
    test    rcx, rcx
    jz      .nothing
    call    sys_close
.nothing:
    add     rsp, 8 + LOCALS
    ret
ENDPROC

; ---- Starting processes ---------------------------------------------------------------

; -----------------------------------------------------------------------------
; create_server(ctx) - starts the server's process and connects its pipes.
;   rcx CTX*
;   returns eax = 0, or an error number
; It gets the arguments behind the "--" exactly as this process got them: a
; server must not see that a proxy stands before it.
; -----------------------------------------------------------------------------
%define S_THEIRS        0               ; the far ends, 32 bits each: stdin, stdout, stderr, and one unused
%define S_PAIR          16              ; what sys_pipe gives

PROC create_server, 24, rbx, rsi, rdi, r12
    mov     rbx, rcx
    xor     eax, eax
    mov     [LOCAL(S_THEIRS)], rax
    mov     [LOCAL(S_THEIRS + 8)], rax
    mov     esi, ENOMEM                 ; esi: the answer
    call    options_open
    mov     rdi, rax                    ; rdi: OPTIONS*
    test    rax, rax
    jz      .done
    mov     rcx, rax
    lea     rdx, [rbx + CTX.fingerprint] ; of the files this very process will load
    call    fingerprint

    call    .pipe
    jnz     .done
    mov     eax, [LOCAL(S_PAIR)]        ; it reads, we write
    mov     [LOCAL(S_THEIRS)], eax
    mov     ecx, [LOCAL(S_PAIR + 4)]
    mov     [rbx + CTX.input], rcx
    call    .ours
    call    .pipe
    jnz     .done
    mov     eax, [LOCAL(S_PAIR + 4)]    ; it writes, we read
    mov     [LOCAL(S_THEIRS + 4)], eax
    mov     ecx, [LOCAL(S_PAIR)]
    mov     [rbx + CTX.output], rcx
    call    .ours
    call    .pipe
    jnz     .done
    mov     eax, [LOCAL(S_PAIR + 4)]
    mov     [LOCAL(S_THEIRS + 8)], eax
    mov     ecx, [LOCAL(S_PAIR)]
    mov     [rbx + CTX.errors], rcx
    call    .ours

    mov     rax, [rdi + OPTIONS.argv]
    mov     rcx, [rdi + OPTIONS.first]
    lea     rcx, [rax + rcx * 8]
    lea     rdx, [LOCAL(S_THEIRS)]
    xor     r8d, r8d                    ; a group of its own
    mov     r9, [rdi + OPTIONS.scratch]
    call    spawn
    mov     esi, eax
    neg     esi
    test    rax, rax
    js      .done
    xor     esi, esi
    mov     [rbx + CTX.process], rax
    mov     [rbx + CTX.pid], rax
.done:
    ; Our copies of the far ends must go in any case: while one is open, the
    ; server's stdout would never end.
    mov     r12d, 2
.far_end:
    mov     ecx, [LOCAL(S_THEIRS) + r12 * 4]
    test    ecx, ecx
    jz      .next
    call    sys_close
.next:
    dec     r12d
    jns     .far_end
    mov     rcx, rdi
    call    memory_free
    mov     eax, esi
    LEAVE_PROC

.pipe:                                  ; makes a pipe; esi = 0 and the zero flag, or an error number without it
    sub     rsp, 8 + LOCALS
    lea     rcx, [rsp + 8 + LOCALS + 8 + LOCALS + S_PAIR]
    call    sys_pipe
    add     rsp, 8 + LOCALS
    mov     esi, eax
    neg     esi
    test    esi, esi
    ret
.ours:                                  ; our end of a pipe, in rcx, never waits: this thread has others to serve
    sub     rsp, 8 + LOCALS
    mov     edx, F_SETFL
    mov     r8d, O_NONBLOCK
    call    sys_fcntl
    add     rsp, 8 + LOCALS
    ret
ENDPROC

; -----------------------------------------------------------------------------
; spawn(arguments, files, group, room) - starts a program.
;   rcx address of its arguments' addresses, the program itself first, a 0 behind
;   the last one, and one address in front of them that may be overwritten,
;   rdx address of three 32-bit numbers: the files it gets as stdin, stdout and
;   stderr, all above 2; r8d the process group to join, or 0 for a new one that it
;   leads; r9 PATH_BYTES of room
;   returns rax = its process id, or a negative error number
; The new process says over a pipe why it could not become the program. That pipe
; is closed by the kernel at the moment it does become it, so that an empty
; answer is a good one.
; -----------------------------------------------------------------------------
%define W_REPORT        0               ; the pipe's two ends, 32 bits each
%define W_REASON        8               ; what comes over it
%define W_ROOM          16

PROC spawn, 24, rbx, rsi, rdi, r12, r13
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12d, r8d
    mov     [LOCAL(W_ROOM)], r9
    lea     rcx, [LOCAL(W_REPORT)]
    call    sys_pipe
    test    rax, rax
    js      .out
    call    process_id
    mov     r13d, eax                   ; r13d: this process
    call    sys_fork
    mov     rbx, rax                    ; rbx: the new one
    test    rax, rax
    jz      .child
    js      .no_process

    mov     ecx, ebx                    ; both do this, because neither knows who comes first
    mov     edx, r12d
    test    edx, edx
    cmovz   edx, ebx
    call    sys_group
    mov     ecx, [LOCAL(W_REPORT + 4)]
    call    sys_close
    mov     qword [LOCAL(W_REASON)], 0
.listen:
    mov     ecx, [LOCAL(W_REPORT)]
    lea     rdx, [LOCAL(W_REASON)]
    mov     r8d, 8
    call    sys_read
    cmp     rax, -EINTR
    je      .listen
    mov     ecx, [LOCAL(W_REPORT)]
    call    sys_close
    cmp     qword [LOCAL(W_REASON)], 0
    je      .started
    mov     ecx, ebx                    ; it has nothing left to do, so this takes no time
    xor     edx, edx
    xor     r8d, r8d
    call    sys_wait
    mov     rax, [LOCAL(W_REASON)]
    neg     rax
    LEAVE_PROC
.started:
    mov     rax, rbx
.out:
    LEAVE_PROC
.no_process:
    mov     ecx, [LOCAL(W_REPORT)]
    call    sys_close
    mov     ecx, [LOCAL(W_REPORT + 4)]
    call    sys_close
    mov     rax, rbx
    LEAVE_PROC

.child:                                 ; the new process, until it becomes the program
    xor     ecx, ecx
    mov     edx, r12d
    call    sys_group
    mov     ecx, r13d
    call    sys_die_with
    xor     ebx, ebx
.file:
    mov     ecx, [rdi + rbx * 4]
    mov     edx, ebx
    call    sys_duplicate
    inc     ebx
    cmp     ebx, 3
    jb      .file
    mov     ecx, SIGPIPE                ; this one ignores it, and that would be passed on
    mov     edx, SIGNAL_DEFAULT
    call    sys_signal
    mov     rcx, rsi
    mov     rdx, [LOCAL(W_ROOM)]
    call    become
    mov     [LOCAL(W_REASON)], rax
    mov     ecx, [LOCAL(W_REPORT + 4)]
    lea     rdx, [LOCAL(W_REASON)]
    mov     r8d, 8
    call    sys_write
    mov     ecx, 127
    call    sys_exit
ENDPROC

; -----------------------------------------------------------------------------
; become(arguments, room) - turns this process into another program, which is
; looked for as a shell does: a name with a slash is a path, any other is looked
; for in the folders of PATH.
;   rcx as for spawn, rdx PATH_BYTES of room
;   returns eax = the error number when none could be started; not at all otherwise
; An empty entry in PATH stands for the current folder, and is skipped here: that
; folder is the client's, and often holds somebody else's repository.
; -----------------------------------------------------------------------------
PROC become, 8, rbx, rsi, rdi, r12
    mov     rbx, rcx                    ; rbx: the arguments
    mov     rdi, rdx                    ; rdi: room for a path
    mov     r12d, ENOENT                ; r12d: why it did not work so far
    mov     rax, [rcx]
    cmp     byte [rax], 0
    je      .failed
.character:
    movzx   ecx, byte [rax]
    inc     rax
    cmp     ecx, '/'
    je      .path
    test    ecx, ecx
    jnz     .character

    lea     rcx, [variable_path]
    call    environment_value
    mov     rsi, rax                    ; rsi: what is left of PATH
    lea     rcx, [usual_path]
    test    rax, rax
    cmovz   rsi, rcx
.folder:
    mov     rcx, rsi
.length:
    movzx   eax, byte [rcx]
    cmp     eax, ':'
    je      .measured
    test    eax, eax
    jz      .measured
    inc     rcx
    jmp     .length
.measured:
    mov     r8, rcx
    sub     r8, rsi                     ; r8: the length of the folder's name
    mov     rdx, rsi
    lea     rsi, [rcx + 1]
    test    eax, eax
    jnz     .more
    xor     esi, esi                    ; that was the last one
.more:
    test    r8, r8
    jz      .next
    cmp     r8, PATH_CHARS - 2
    ja      .next
    mov     rcx, rdi
    call    mem_copy
    mov     byte [rax], '/'
    inc     rax
    mov     rcx, rax
    mov     rdx, [rbx]
    lea     r8, [rdi + PATH_CHARS]
.name:                                  ; the program's name behind it, as far as there is room
    cmp     rcx, r8
    jae     .next
    movzx   eax, byte [rdx]
    mov     [rcx], al
    inc     rcx
    inc     rdx
    test    eax, eax
    jnz     .name
    mov     rcx, rdi
    call    .execute
    cmp     eax, ENOENT
    je      .next
    cmp     eax, ENOTDIR
    je      .next
    mov     r12d, eax
    cmp     eax, EACCES                 ; there, but not to be started: another folder may have a better one
    jne     .failed
.next:
    test    rsi, rsi
    jnz     .folder
.failed:
    mov     eax, r12d
    LEAVE_PROC
.path:
    mov     rcx, [rbx]
    call    .execute
    LEAVE_PROC

.execute:                               ; becomes the program at rcx, or eax = why not
    sub     rsp, 8 + LOCALS
    mov     [rsp + 8 + LOCALS + 8 + LOCALS], rcx
    mov     rdx, rbx
    mov     r8, [start_environment]
    call    sys_execute
    cmp     rax, -ENOEXEC
    jne     .refused
    lea     rax, [shell]                ; a script that does not say what runs it: the shell does, everywhere
    mov     [rbx - 8], rax
    mov     rdx, [rbx]
    mov     rcx, [rsp + 8 + LOCALS + 8 + LOCALS]
    mov     [rbx], rcx
    mov     [rsp + 8 + LOCALS + 8 + LOCALS], rdx
    mov     rcx, rax
    lea     rdx, [rbx - 8]
    mov     r8, [start_environment]
    call    sys_execute
    mov     rdx, [rsp + 8 + LOCALS + 8 + LOCALS]
    mov     [rbx], rdx
.refused:
    neg     eax
    add     rsp, 8 + LOCALS
    ret
ENDPROC

; -----------------------------------------------------------------------------
; start_companion(ctx) - starts the --on-backend-start program for this server,
; with {pid} and {name} in its arguments replaced. Its failure is logged and
; changes nothing else: a companion must never stop a server from serving.
;   rcx CTX* of a server that just started
; It joins the server's process group, so that it ends with it at the latest. It
; gets no files but the null device.
; -----------------------------------------------------------------------------
%define C_ARGS          0               ; arguments for `format`
%define C_FILES         40              ; three times the null device
%define C_NUMBER        56              ; the server's process id as text

PROC start_companion, C_NUMBER + 24, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    call    options_open
    test    rax, rax
    jz      .out
    mov     rdi, rax                    ; rdi: OPTIONS*
    mov     r13, [rdi + OPTIONS.hook]
    test    r13, r13
    jz      .free
    lea     rcx, [LOCAL(C_NUMBER)]
    mov     rdx, [rbx + CTX.pid]
    call    put_decimal
    mov     byte [rax], 0

    ; In the scratch space: a path's room for `spawn`, then the template with its
    ; two words replaced, the arguments' addresses, and the arguments.
    mov     r12, [rdi + OPTIONS.scratch]
    add     r12, PATH_BYTES
    mov     rcx, r12
    lea     r9, [r12 + TEMPLATE_ROOM - 128] ; r9: the template is cut there
    mov     rsi, [rdi + OPTIONS.hookArgs]
    test    rsi, rsi
    jz      .replaced
.character:                             ; rsi: the template, rcx: where the next byte goes
    movzx   eax, byte [rsi]
    cmp     eax, '{'
    jne     .plain
    lea     rdx, [LOCAL(C_NUMBER)]
    lea     r8, [rsi + 5]
    cmp     dword [rsi + 1], 'pid}'     ; may look three bytes behind the terminator: the arguments lie one
    je      .insert                     ;   behind the other, and the environment behind them
    mov     rdx, [rdi + OPTIONS.name]
    lea     r8, [rsi + 6]
    cmp     dword [rsi + 1], 'name'
    jne     .plain
    cmp     byte [rsi + 5], '}'
    jne     .plain
.insert:
    mov     rsi, r8
    mov     [LOCAL(C_ARGS)], r9
    call    chars_copy
    mov     r9, [LOCAL(C_ARGS)]
    mov     rcx, rax
    jmp     .bounded
.plain:
    test    eax, eax
    jz      .replaced
    mov     [rcx], al
    inc     rcx
    inc     rsi
.bounded:
    cmp     rcx, r9
    jb      .character
.replaced:
    mov     byte [rcx], 0
    mov     rcx, r12
    lea     rdx, [r12 + TEMPLATE_ROOM + 16] ; behind the address that `spawn` may overwrite, and the program's
    xor     r8d, r8d
    lea     r9, [r12 + 6 * TEMPLATE_ROOM] ; an address for each second byte takes four times the template's room
    call    arguments_split
    lea     rsi, [r12 + TEMPLATE_ROOM + 8] ; rsi: its arguments
    mov     [rsi], r13
    mov     qword [rsi + rax * 8 + 8], 0

    lea     rcx, [null_device]
    mov     edx, O_RDWR
    xor     r8d, r8d
    call    sys_open
    test    rax, rax
    js      .failed
    mov     r12, rax                    ; r12: the null device
    mov     [LOCAL(C_FILES)], eax
    mov     [LOCAL(C_FILES + 4)], eax
    mov     [LOCAL(C_FILES + 8)], eax
    mov     rcx, rsi
    lea     rdx, [LOCAL(C_FILES)]
    mov     r8, [rbx + CTX.process]
    mov     r9, [rdi + OPTIONS.scratch]
    call    spawn
    mov     rsi, rax
    mov     rcx, r12
    call    sys_close
    mov     rax, rsi
    test    rax, rax
    js      .failed
    mov     [rbx + CTX.companion], rax
    mov     [LOCAL(C_ARGS + 8)], rax
    mov     rax, [rbx + CTX.pid]
    mov     [LOCAL(C_ARGS)], rax
    mov     rax, r13                    ; the program's name without its folder
.name:
    movzx   ecx, byte [r13]
    inc     r13
    cmp     ecx, '/'
    jne     .name_end
    mov     rax, r13
.name_end:
    test    ecx, ecx
    jnz     .name
    mov     [LOCAL(C_ARGS + 16)], rax
    lea     rcx, [text_companion]
    jmp     .log
.failed:                                ; rax: why, negative
    mov     rcx, [rdi + OPTIONS.scratch]
    neg     eax
    mov     edx, eax
    call    system_message
    mov     rcx, [rbx + CTX.pid]
    mov     [LOCAL(C_ARGS)], rcx
    mov     [LOCAL(C_ARGS + 8)], r13
    mov     rcx, [rdi + OPTIONS.scratch]
    mov     [LOCAL(C_ARGS + 16)], rcx
    sub     rax, rcx
    mov     [LOCAL(C_ARGS + 24)], rax
    lea     rcx, [text_companion_failed]
.log:
    lea     rdx, [LOCAL(C_ARGS)]
    call    log_event
.free:
    mov     rcx, rdi
    call    memory_free
.out:
    LEAVE_PROC
ENDPROC

; =============================================================================
; main.unix.asm - lazymcp for Linux and macOS: a stdio MCP proxy that stands in
; for a heavy server until one of its tools is called. See README.md for what it
; does and why. (main.win.asm is the same for Windows.)
;
; One thread sleeps in one poll until something happens: the client speaks or
; reads, a server speaks, reads or ends, a signal comes, or the time of an idle
; server is up. In the waiting state there is no server, so the poll has no time
; limit and waits for the client alone, and nothing is held but a few pages: no
; buffer, no parsed option, no cache.
; =============================================================================
%define IN_MAIN
%include "lazymcp.inc"

%define STDIN           0
%define READ_LIMIT      1048576
%define FINISH_WAIT     5000            ; ms without progress before the client counts as gone
%define POLLS_FIXED     3               ; files polled besides the servers': signals, stdin, stdout
%define POLLS_SERVER    3               ; files of each server: stdin, stdout, stderr
%define POLLS_USUAL     (POLLS_FIXED + 4 * POLLS_SERVER) ; more than four servers at once are rare: one runs, the
                                        ;   others are leaving

TEXT option_version, "--version"
TEXT option_help, "--help"
TEXT text_version, "lazymcp ", LAZYMCP_VERSION_TEXT, 10
TEXT text_usage, "usage: lazymcp --name <id> [--idle-minutes N] [--cache-dir DIR] [--log-dir DIR]", 10, \
                 "               [--on-backend-start PROGRAM [--on-backend-start-args TEMPLATE]]", 10, \
                 "               -- <command> [args...]", 10
TEXT text_bad_line, "bad command line ("
TEXT text_bad_end, "): "
TEXT text_complaint, "lazymcp: "
TEXT text_only, "%s"
TEXT text_no_memory, "lazymcp: out of memory", 10
TEXT null_device, "/dev/null"
TEXT bad_line_log, "lazymcp"
TEXT log_extension, ".log"

section .bss
alignb 8
global start_count, start_arguments, start_environment, signal_pipe
start_count:        resq 1              ; what this process was started with: the number of its arguments, the
start_arguments:    resq 1              ;   address of their addresses, and that of its environment's, a 0 behind
start_environment:  resq 1              ;   the last one
finish_from:        resq 1              ; when the client left, in now_ms time
polls_memory:       resq 1              ; a larger table for poll, 0 while the usual one was enough
polls_room:         resq 1              ; how many files fit it
signal_pipe:        resd 2              ; where a signal leaves its number (sys_signal), 0 before the first server
ending:             resd 1              ; 1 once nothing more is read from the client
exit_code:          resd 1
polls:              resb POLLS_USUAL * POLL_size
alignb 8
input:              resb LINEBUF_size   ; what the client sent and was not handled yet

section .text

; -----------------------------------------------------------------------------
; program_start(count, arguments, environment) - the program. Never returns.
;   ecx the number of arguments, this program's name included, rdx the address of
;   their addresses, r8 of the environment's
; Exit code: 0 after a normal session, 1 without memory, 2 for a bad command
; line, 128 and the signal's number after a signal that told it to end.
; -----------------------------------------------------------------------------
PROC program_start, LINE_LENT, rbx, rsi, rdi, r12, r13
    mov     ecx, ecx
    mov     [start_count], rcx
    mov     [start_arguments], rdx
    mov     [start_environment], r8
    call    open_missing
    call    answer_person
    call    options_open
    test    rax, rax
    jz      .no_memory
    mov     rbx, rax
    cmp     qword [rbx + OPTIONS.error], 0
    jne     .bad_line
    mov     rax, [rbx + OPTIONS.idle]
    mov     [idle_timeout], rax
    mov     [options_spare], rbx        ; the first message needs the same, and it is here already
    mov     ecx, SIGPIPE                ; a write says by itself that nobody reads any more
    mov     edx, SIGNAL_IGNORE
    call    sys_signal
    call    out_start
    lea     rax, [LOCAL(0)]             ; what the client says is read into this thread's own stack, whose pages
    mov     [input + LINEBUF.lent], rax ;   are there anyway; only a longer line gets memory of its own
    MARK    1

.loop:
    call    take_turns
    mov     r12, rax                    ; r12: ms until a server wants its next turn, -1 for never
    cmp     dword [ending], 0
    je      .sleep
    cmp     qword [servers], 0
    jne     .sleep
    call    out_waiting
    test    eax, eax
    jz      .leave
    call    now_ms                      ; the client still has something to take: FINISH_WAIT from its last
    mov     rcx, [finish_from]          ;   progress on, or from when it left
    cmp     rcx, [out_progress_at]
    jae     .from
    mov     rcx, [out_progress_at]
.from:
    lea     r12, [rcx + FINISH_WAIT]
    sub     r12, rax
    jle     .leave
.sleep:
    call    list_polls                  ; rax: the table, rdx: how many files
    test    rax, rax
    jz      .leave
    mov     rbx, rax                    ; rbx: the table
    mov     rcx, rax
    mov     r8d, 0x7FFFFFFF             ; 24 days: then it looks again
    cmp     r12, r8
    cmovbe  r8, r12
    cmp     r12, -1
    cmove   r8, r12
    call    sys_poll
    test    rax, rax
    js      .no_poll
    jz      .loop

    ; What is ready is looked at in the order in which it matters: a signal may
    ; end everything, and a client that reads makes room for what servers say.
    cmp     word [rbx + POLL.happened], 0
    je      .client_reads
    call    take_signals
.client_reads:
    cmp     word [rbx + 2 * POLL_size + POLL.happened], 0
    je      .servers
    call    out_continue
.servers:
    lea     rsi, [rbx + POLLS_FIXED * POLL_size] ; rsi: a server's three files, rdi: the server
    mov     rdi, [servers]              ; the list is still the one the table was made from
.server:
    test    rdi, rdi
    jz      .client_speaks
    cmp     word [rsi + POLL_size + POLL.happened], 0
    je      .errors
    mov     rcx, rdi
    call    read_output
.errors:
    cmp     word [rsi + 2 * POLL_size + POLL.happened], 0
    je      .server_done
    mov     rcx, rdi
    call    read_errors
.server_done:                           ; whether it reads again shows in its next turn
    mov     rdi, [rdi + CTX.following]
    add     rsi, POLLS_SERVER * POLL_size
    jmp     .server
.client_speaks:
    cmp     word [rbx + POLL_size + POLL.happened], 0
    je      .loop
    cmp     dword [ending], 0
    jne     .loop                       ; a signal came first
    call    read_client
    jmp     .loop
.no_poll:
    cmp     rax, -EINTR
    je      .loop                       ; the signal has left its number, so the next poll returns at once
    cmp     rax, -EAGAIN
    je      .loop
.leave:                                 ; also when the kernel cannot poll at all, which only happens without memory
    call    out_stop
    mov     ecx, [exit_code]
    call    sys_exit

.bad_line:
    mov     rcx, rbx
    call    complain
    mov     ecx, 2
    call    sys_exit
.no_memory:
    mov     ecx, 2
    lea     rdx, [text_no_memory]
    mov     r8d, text_no_memory_length
    call    sys_write
    mov     ecx, 1
    call    sys_exit
ENDPROC

; -----------------------------------------------------------------------------
; open_missing() - makes sure that stdin, stdout and stderr are files. One that
; the client left closed would otherwise be given to the first file this program
; opens, and what is meant for the client would be written into a server.
; -----------------------------------------------------------------------------
PROC open_missing, 0, rbx
    xor     ebx, ebx
.next:
    mov     ecx, ebx
    mov     edx, F_GETFD
    xor     r8d, r8d
    call    sys_fcntl
    test    rax, rax
    jns     .there
    lea     rcx, [null_device]          ; takes the lowest free number, which is this one
    mov     edx, O_RDWR
    xor     r8d, r8d
    call    sys_open
.there:
    inc     ebx
    cmp     ebx, 3
    jb      .next
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; answer_person() - "lazymcp --version" and "lazymcp --help", typed by a person,
; are answered on stdout, and the program ends. Anything else is left to
; options_open.
; -----------------------------------------------------------------------------
PROC answer_person, 0, rbx
    cmp     qword [start_count], 2
    jne     .no
    mov     rax, [start_arguments]
    mov     rbx, [rax + 8]
    mov     rcx, rbx
    lea     rdx, [option_version]
    call    chars_is
    lea     rdx, [text_version]
    mov     r8d, text_version_length
    test    eax, eax
    jnz     .answer
    mov     rcx, rbx
    lea     rdx, [option_help]
    call    chars_is
    lea     rdx, [text_usage]
    mov     r8d, text_usage_length
    test    eax, eax
    jnz     .answer
.no:
    LEAVE_PROC
.answer:
    mov     ecx, 1
    call    sys_write
    xor     ecx, ecx
    call    sys_exit
ENDPROC

; -----------------------------------------------------------------------------
; complain(options) - says what is wrong with the command line: on stderr, which
; a person or the client's log sees, and in lazymcp.log, because a server's own
; log needs its name.
;   rcx OPTIONS* with an .error
; -----------------------------------------------------------------------------
PROC complain, 16, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     rsi, [rbx + OPTIONS.scratch] ; rsi: the whole message, behind the path and what log_to uses
    add     rsi, PATH_BYTES + LOG_SCRATCH
    lea     r12, [rsi + 32768]          ; r12: where its end must be, at the latest, before the last part
    ; "bad command line (<all of it>): <what is wrong>"
    mov     rcx, rsi
    lea     rdx, [text_bad_line]
    mov     r8d, text_bad_line_length
    call    mem_copy
    mov     rdi, rax
    mov     r13, [start_arguments]
.argument:
    mov     rcx, [r13]
    test    rcx, rcx
    jz      .listed
    call    chars_length
    lea     rcx, [rdi + rax + 1]
    cmp     rcx, r12
    jae     .listed                     ; a longer one is cut between two arguments
    mov     rcx, rdi
    mov     rdx, [r13]
    mov     r8, rax
    call    put_utf8
    mov     byte [rax], ' '
    lea     rdi, [rax + 1]
    add     r13, 8
    jmp     .argument
.listed:
    cmp     byte [rdi - 1], ' '
    jne     .close
    dec     rdi
.close:
    mov     rcx, rdi
    lea     rdx, [text_bad_end]
    mov     r8d, text_bad_end_length
    call    mem_copy
    mov     r13, rax                    ; r13: where the reason starts
    mov     rcx, rax
    lea     rdx, [rax + 8192]
    mov     r8, [rbx + OPTIONS.error]
    lea     r9, [rbx + OPTIONS.culprit]
    call    format
    mov     rdi, rax                    ; rdi: its end

    mov     [LOCAL(0)], rsi
    sub     rax, rsi
    mov     [LOCAL(8)], rax
    lea     rcx, [rsi - LOG_SCRATCH - PATH_BYTES]
    mov     edx, FOLDER_LOGS
    call    default_folder
    test    eax, eax
    jz      .say
    lea     rcx, [rsi - LOG_SCRATCH - PATH_BYTES] ; the same room: the folder is the path's beginning
    call    chars_length
    lea     rcx, [rsi + rax - LOG_SCRATCH - PATH_BYTES]
    mov     byte [rcx], '/'
    inc     rcx
    lea     rdx, [bad_line_log]
    call    chars_copy
    mov     rcx, rax
    lea     rdx, [log_extension]
    call    chars_copy
    lea     rcx, [rsi - LOG_SCRATCH - PATH_BYTES]
    lea     rdx, [rsi - LOG_SCRATCH]
    lea     r8, [text_only]
    lea     r9, [LOCAL(0)]
    call    log_to
.say:                                   ; "lazymcp: <what is wrong>", in one write
    mov     byte [rdi], 10
    lea     rsi, [r13 - text_complaint_length] ; over the end of what the log has got
    mov     rcx, rsi
    lea     rdx, [text_complaint]
    mov     r8d, text_complaint_length
    call    mem_copy
    mov     ecx, 2
    mov     rdx, rsi
    lea     r8, [rdi + 1]
    sub     r8, rsi
    call    sys_write
    mov     ecx, 2
    lea     rdx, [text_usage]
    mov     r8d, text_usage_length
    call    sys_write
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; take_turns() - lets every server do what is due (server_turn).
;   returns rax = milliseconds until one of them wants its next turn, -1 for never
; -----------------------------------------------------------------------------
PROC take_turns, 0, rbx, rsi, rdi
    mov     rdi, -1                     ; as an unsigned number the longest time there is
    mov     rbx, [servers]
    test    rbx, rbx
    jz      .done
    cmp     dword [signal_pipe + 4], 0
    jne     .next
    call    hear_signals                ; from the first server on
.next:
    mov     rsi, [rbx + CTX.following]  ; it may be gone after its turn
    mov     rcx, rbx
    call    server_turn
    cmp     rax, rdi
    cmovb   rdi, rax
    mov     rbx, rsi
    test    rbx, rbx
    jnz     .next
.done:
    mov     rax, rdi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; hear_signals() - from now on the end of a child wakes this process, and a
; signal that tells it to end lets it stop its servers first. Before the first
; server there is nothing to stop, and the system ends the process by itself.
; -----------------------------------------------------------------------------
PROC hear_signals, 0, rbx
    lea     rcx, [signal_pipe]
    call    sys_pipe
    test    rax, rax
    js      .done                       ; no file is left to be had: then no server can start, either
    xor     ebx, ebx
.end:                                   ; neither end may wait: not the signal's, and not the reader's
    lea     rax, [signal_pipe]
    mov     ecx, [rax + rbx * 4]
    mov     edx, F_SETFL
    mov     r8d, O_NONBLOCK
    call    sys_fcntl
    inc     ebx
    cmp     ebx, 2
    jb      .end
    mov     ecx, SIGCHLD
    mov     edx, SIGNAL_TELL
    call    sys_signal
    mov     ecx, SIGTERM
    mov     edx, SIGNAL_TELL
    call    sys_signal
    mov     ecx, SIGINT
    mov     edx, SIGNAL_TELL
    call    sys_signal
    mov     ecx, SIGHUP
    mov     edx, SIGNAL_TELL
    call    sys_signal
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; take_signals() - acts on the signals that have come.
; -----------------------------------------------------------------------------
PROC take_signals, 64, rbx, rsi, rdi
.read:
    mov     ecx, [signal_pipe]
    lea     rdx, [LOCAL(0)]
    mov     r8d, 64
    call    sys_read
    test    rax, rax
    jle     .looked
    lea     rsi, [LOCAL(0)]
    lea     rdi, [rsi + rax]
.signal:
    movzx   ebx, byte [rsi]
    cmp     ebx, SIGCHLD
    je      .next
    add     ebx, 128                    ; what a shell says of a process that a signal ended
    mov     [exit_code], ebx
    mov     dword [hurried], 1
    call    client_left
.next:
    inc     rsi
    cmp     rsi, rdi
    jb      .signal
    jmp     .read
.looked:
    call    server_look
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; client_left() - begins the end of the session: the server is stopped, nothing
; more is read from the client, and what is on its way to it is still written.
; -----------------------------------------------------------------------------
PROC client_left, 0
    cmp     dword [ending], 0
    jne     .done
    mov     dword [ending], 1
    call    now_ms
    mov     [finish_from], rax
    lea     rcx, [input]
    call    lines_free
    mov     rcx, [router_ctx]
    test    rcx, rcx
    jz      .done
    call    backend_stop
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; list_polls() - writes down which files are worth waking up for, in the order in
; which program_start looks at them: the signals, stdin, stdout, then three of each
; server.
;   returns rax = the table and rdx = the number of its entries; rax = 0 when more
;   servers are leaving than the usual table has room for, and no memory for a
;   larger one can be had
; -----------------------------------------------------------------------------
PROC list_polls, 0, rbx, rsi, rdi, r12
    mov     esi, POLLS_FIXED            ; rsi: how many files
    mov     rax, [servers]
.count:
    test    rax, rax
    jz      .counted
    add     esi, POLLS_SERVER
    mov     rax, [rax + CTX.following]
    jmp     .count
.counted:
    lea     rdi, [polls]                ; rdi: the next entry
    cmp     esi, POLLS_USUAL
    jbe     .room
    mov     rdi, [polls_memory]
    cmp     rsi, [polls_room]
    jbe     .room
    mov     rcx, rdi
    call    memory_free
    xor     eax, eax
    mov     [polls_room], rax
    mov     [polls_memory], rax
    lea     rdi, [rsi * 2]              ; so that a crowd that grows does not ask each time
    mov     rcx, rdi
    shl     rcx, 3
    call    memory_new
    test    rax, rax
    jz      .none
    mov     [polls_memory], rax
    mov     [polls_room], rdi
    mov     rdi, rax
.room:
    mov     rbx, rdi                    ; rbx: the table
    call    out_waiting
    mov     r12d, eax                   ; r12d: 1 while the client has to read first

    mov     ecx, [signal_pipe]          ; 0 before the first server, and then not to be asked
    mov     edx, POLLIN
    test    ecx, ecx
    setnz   al
    call    .add
    mov     ecx, STDIN
    mov     edx, POLLIN
    cmp     dword [ending], 0
    sete    al
    call    .add
    mov     ecx, 1
    mov     edx, POLLOUT
    mov     al, r12b
    call    .add
    mov     r8, [servers]
.server:
    test    r8, r8
    jz      .done
    mov     rcx, [r8 + CTX.input]
    mov     edx, POLLOUT
    cmp     qword [r8 + CTX.current], 0 ; only while a line is held up
    setne   al
    call    .add
    mov     rcx, [r8 + CTX.output]
    mov     edx, POLLIN
    mov     eax, [r8 + CTX.ended]
    or      eax, r12d                   ; the brake: see output.unix.asm
    test    eax, eax
    sete    al
    call    .add
    mov     rcx, [r8 + CTX.errors]
    mov     edx, POLLIN
    cmp     dword [r8 + CTX.errorsEnded], 0
    sete    al
    call    .add
    mov     r8, [r8 + CTX.following]
    jmp     .server
.done:
    mov     rax, rbx
    mov     rdx, rsi
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC

.add:                                   ; one entry: ecx the file, edx what to wait for, al 0 to leave the file out,
    test    al, al                      ;   which poll skips when its number is negative. Changes rcx and rdi only
    jnz     .wanted
    mov     ecx, -1
.wanted:
    mov     [rdi + POLL.file], ecx
    mov     [rdi + POLL.events], edx    ; and nothing has happened yet
    add     rdi, POLL_size
    ret
ENDPROC

; -----------------------------------------------------------------------------
; read_client() - reads what the client has written and handles every line that
; is complete. Afterwards nothing is kept but the beginning of a line whose rest
; is on its way.
; -----------------------------------------------------------------------------
PROC read_client, 0
    lea     rcx, [input]
    call    lines_room
    test    rax, rax
    jz      .ended                      ; a line beyond every limit: the stream is lost
    mov     r8d, READ_LIMIT
    cmp     rdx, r8
    cmovb   r8, rdx
    mov     rdx, rax
    mov     ecx, STDIN
    call    sys_read
    test    rax, rax
    jle     .nothing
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
    jne     .done                       ; half a line
    lea     rcx, [input]
    call    lines_free
    mov     rcx, [options_spare]
    mov     qword [options_spare], 0
    call    memory_free
    LEAVE_PROC
.nothing:
    jz      .last_line
    cmp     rax, -EAGAIN
    je      .done
    cmp     rax, -EINTR
    je      .done
.last_line:                             ; the stream ended, perhaps behind a line without a newline
    lea     rcx, [input]
    call    lines_rest
    test    rax, rax
    jz      .ended
    mov     rcx, rax
    call    route_client
    call    cache_close
.ended:                                 ; nobody will call the server again
    call    client_left
.done:
    LEAVE_PROC
ENDPROC

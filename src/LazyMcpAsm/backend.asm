; =============================================================================
; backend.asm - the real server, as far as every system sees it alike: what is
; prepared before it starts, the lines that wait for it, what is said about it in
; the log, and what its clients are told when it is gone. How its process is
; started, talked to and stopped is in server.*.asm.
; =============================================================================
%define IN_BACKEND
%include "lazymcp.inc"

%define TRIGGER_LENGTH      64          ; the client chose that text, and the log wants names only
%define TAIL_LINES          20          ; last lines of stderr that explain a crash
%define TAIL_LINE_LENGTH    300

%define INVALID_CHARACTER   '?'

TEXT hello_id, '"lazymcp-init-%u"'
TEXT hello_line, '{"jsonrpc":"2.0","id":%s,"method":"initialize","params":%s}', 10
TEXT hello_line_default, '{"jsonrpc":"2.0","id":%s,"method":"initialize","params":{"protocolVersion":"%s","capabilities":{},"clientInfo":{"name":"lazymcp","version":"', LAZYMCP_VERSION_TEXT, '"}}}', 10
TEXT unnamed_request, "an unnamed request"
TEXT ellipsis, "..."

TEXT text_started, "backend pid %u started (on demand: %s)"
TEXT text_started_cold, "backend pid %u started (cold: answering initialize itself)"
TEXT text_start_failed, "backend failed to start: cannot start '%w': %s"
TEXT text_start_failed_reply, "lazymcp: the MCP server could not be started: cannot start '%w': %s"
TEXT text_no_memory_reply, "lazymcp: the MCP server could not be started: out of memory"
SHARED_TEXT text_disconnected, "client disconnected: stopping backend pid %u"
TEXT text_idle, "backend pid %u idle for %s min: stopping it (it restarts on the next call)"
TEXT text_idle_whole, "%u"
TEXT text_idle_tenths, "%u.%u"
SHARED_TEXT text_killed, "backend pid %u did not leave within 2 s: ending it"
TEXT text_exit_code, "backend pid %u exited with code %i; stderr tail: %s"
TEXT text_unexpected, "backend exited unexpectedly (code %i); the next call starts a new one"
TEXT text_unexpected_reply, "lazymcp: the MCP server exited unexpectedly (code %i); retry the call"
SHARED_TEXT text_too_long, "backend pid %u sent a line of more than 1 GB, or memory ran out: ending it"
SHARED_TEXT text_companion, "backend pid %u: on-backend-start companion pid %u started (%w)"
SHARED_TEXT text_companion_failed, "backend pid %u: on-backend-start companion '%w' failed to start: %s"
TEXT tail_separator, " | "

section .text

; ---- Called by the router, with router_lock held --------------------------------

; -----------------------------------------------------------------------------
; backend_start(cold, message) - makes a server the current one and has it run
; (server_begin). Returns before the process exists: starting one takes
; milliseconds, and the lines queue meanwhile. If the start fails, the waiting
; requests are answered with the reason later.
;   ecx 1 when the client's own initialize is about to be queued, 0 when the
;   proxy must do the handshake; rdx MSG* of the request that needs the server
;   returns rax = its CTX, now in router_ctx, or 0 when there is no memory
; -----------------------------------------------------------------------------
PROC backend_start, 32, rbx, rsi, rdi, r12
    mov     esi, ecx
    mov     r12, rdx
    mov     ecx, CTX_size
    call    memory_new
    test    rax, rax
    jz      .out
    mov     rbx, rax
    mov     [rbx + CTX.cold], esi
%ifdef WINDOWS
    mov     dword [rbx + CTX.kicked], 1 ; no wake-up before its thread runs: it looks by itself then
%endif
    call    now_ms
    mov     [rbx + CTX.last], rax

    ; The method's name goes to the log: cut short, and on one line.
    lea     rcx, [rbx + CTX.trigger]
    mov     rdx, [r12 + MSG.method]
    mov     r8, [r12 + MSG.methodLength]
    test    r8, r8
    jnz     .named
    lea     rdx, [unnamed_request]
    mov     r8d, unnamed_request_length
.named:
    mov     rdi, r8
    cmp     r8, TRIGGER_LENGTH
    jbe     .short
    mov     r8d, TRIGGER_LENGTH
.boundary:                              ; not inside a character: the log stays readable text
    mov     al, [rdx + r8]
    and     al, 0xC0
    cmp     al, 0x80
    jne     .short
    dec     r8d
    jnz     .boundary
.short:
    mov     rsi, r8                     ; rsi: what is shown of it
    call    mem_copy
    cmp     rdi, rsi
    je      .whole
    mov     rcx, rax
    lea     rdx, [ellipsis]
    mov     r8d, ellipsis_length
    call    mem_copy
.whole:
    lea     rcx, [rbx + CTX.trigger]
    mov     rdx, rax
    sub     rdx, rcx
    mov     [rbx + CTX.triggerLength], rdx
.character:
    cmp     rcx, rax
    jae     .clean
    cmp     byte [rcx], 127
    je      .control
    cmp     byte [rcx], ' '
    jae     .printable
.control:
    mov     byte [rcx], INVALID_CHARACTER
.printable:
    inc     rcx
    jmp     .character
.clean:
    cmp     dword [rbx + CTX.cold], 0
    je      .handshake
    mov     dword [rbx + CTX.state], STATE_READY
    jmp     .begin

.handshake:                             ; the client's own parameters, under an id of ours
    call    next_number
    mov     [LOCAL(0)], rax
    lea     rcx, [rbx + CTX.helloId]
    lea     rdx, [rcx + 48]
    lea     r8, [hello_id]
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [rbx + CTX.helloId]
    sub     rax, rcx
    mov     [rbx + CTX.helloIdLength], rax
    mov     [LOCAL(0)], rcx
    mov     [LOCAL(8)], rax
    mov     r8, [router_version_length]
    cmp     r8, 128
    ja      .version_known              ; not worth a cache entry: its length stays 0
    mov     [rbx + CTX.versionLength], r8
    lea     rcx, [rbx + CTX.version]
    mov     rdx, [router_version]
    call    mem_copy
.version_known:
    lea     rsi, [hello_line]
    mov     rax, [router_params + KEPT.text]
    mov     rcx, [router_params + KEPT.length]
    test    rax, rax
    jnz     .parameters
    lea     rsi, [hello_line_default]
    mov     rax, [router_version]
    mov     rcx, [router_version_length]
.parameters:
    mov     [LOCAL(16)], rax
    mov     [LOCAL(24)], rcx
    lea     rdi, [rcx + 256]
    mov     rcx, rdi
    call    block_new
    test    rax, rax
    jz      .failed
    mov     r12, rax
    mov     [rbx + CTX.first], rax
    mov     [rbx + CTX.firstTail], rax
    lea     rcx, [rax + BLOCK.data]
    lea     rdx, [rcx + rdi]
    mov     r8, rsi
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [r12 + BLOCK.data]
    sub     rax, rcx
    mov     [r12 + BLOCK.length], rax
    mov     dword [rbx + CTX.helloPending], 1

.begin:
    mov     rcx, rbx
    call    server_begin
    test    eax, eax
    jz      .failed
    mov     [router_ctx], rbx
    mov     rax, rbx
    LEAVE_PROC
.failed:
    mov     rcx, [rbx + CTX.first]
    call    memory_free
    mov     rcx, rbx
    call    memory_free
    xor     eax, eax
.out:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; backend_queue(ctx, line, length) - hands a server one of the client's lines.
; It is sent once the handshake is done, in order.
;   rcx CTX* in router_ctx, rdx the line with its newline, r8 its length
; -----------------------------------------------------------------------------
PROC backend_queue, 0, rbx, rsi, rdi, r12
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rdi, r8
    cmp     r8, SHORT_LINE
    ja      .new
    cmp     qword [rbx + CTX.blockTaken], 0
    jne     .new
    mov     qword [rbx + CTX.blockTaken], 1
    lea     r12, [rbx + CTX.block]
    xor     eax, eax
    mov     [r12 + BLOCK.next], rax
    mov     [r12 + BLOCK.sent], rax
    jmp     .fill
.new:
    mov     rcx, r8
    call    block_new
    test    rax, rax
    jz      .done
    mov     r12, rax
.fill:
    mov     [r12 + BLOCK.length], rdi
    lea     rcx, [r12 + BLOCK.data]
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    mov     rax, [rbx + CTX.queueTail]
    cmp     qword [rbx + CTX.queue], 0
    je      .first
    mov     [rax + BLOCK.next], r12
    jmp     .queued
.first:
    mov     [rbx + CTX.queue], r12
.queued:
    mov     [rbx + CTX.queueTail], r12
    call    now_ms
    mov     [rbx + CTX.last], rax
    mov     rcx, rbx
    call    server_wake
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; block_done(ctx, block) - gives up a line that was sent, or never will be.
;   rcx CTX*, rdx its BLOCK*, off every queue, or 0 for nothing to do
; For the server's own thread. The block is not to be looked at afterwards: the
; main thread may be filling it again.
; -----------------------------------------------------------------------------
PROC block_done, 0
    lea     rax, [rcx + CTX.block]
    cmp     rdx, rax
    je      .own
    mov     rcx, rdx
    call    memory_free
    LEAVE_PROC
.own:
    BEFORE_PUBLISHING                   ; what was read from it was read before the main thread sees this
    mov     qword [rcx + CTX.blockTaken], 0
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; next_block(ctx) - takes the next line for a server off its queue. The proxy's
; own lines go first, the client's once the handshake is done.
;   rcx CTX* without a .current
;   returns rax = its BLOCK*, which is now .current, or 0 when nothing may be sent
;   now
; -----------------------------------------------------------------------------
PROC next_block, 0, rbx, rsi
    mov     rbx, rcx
    ENTER_LOCK router_lock
    mov     rsi, [rbx + CTX.first]
    test    rsi, rsi
    jz      .client_line
    mov     rax, [rsi + BLOCK.next]
    mov     [rbx + CTX.first], rax
    jmp     .taken
.client_line:
    cmp     dword [rbx + CTX.state], STATE_READY
    jne     .taken
    mov     rsi, [rbx + CTX.queue]
    test    rsi, rsi
    jz      .taken
    mov     rax, [rsi + BLOCK.next]
    mov     [rbx + CTX.queue], rax
.taken:
    LEAVE_LOCK router_lock
    mov     [rbx + CTX.current], rsi
    mov     rax, rsi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; errors_keep(ctx, count) - keeps the last bytes of a server's stderr, for
; log_exit.
;   rcx CTX* with new bytes in .errorChunk, edx their number (at most ERROR_CHUNK)
; -----------------------------------------------------------------------------
PROC errors_keep, 0, rbx, rsi
    mov     rbx, rcx
    mov     esi, edx
    mov     eax, [rbx + CTX.errorLength]
    lea     ecx, [rax + rsi]
    cmp     ecx, ERROR_TEXT
    jbe     .append
    lea     rcx, [rbx + CTX.errorText]  ; full: the newer half moves to the front
    lea     rdx, [rcx + rax - ERROR_TEXT / 2]
    mov     r8d, ERROR_TEXT / 2
    call    mem_copy
    mov     eax, ERROR_TEXT / 2
.append:
    lea     ecx, [rax + rsi]
    mov     [rbx + CTX.errorLength], ecx
    lea     rcx, [rbx + CTX.errorText + rax]
    lea     rdx, [rbx + CTX.errorChunk]
    mov     r8d, esi
    call    mem_copy
    LEAVE_PROC
ENDPROC

; ---- What is said about a server --------------------------------------------------

; -----------------------------------------------------------------------------
; log_server(ctx, template) - logs an event about a server.
;   rcx CTX*, rdx a template whose only argument is the server's process id
; -----------------------------------------------------------------------------
PROC log_server, 8
    mov     rax, [rcx + CTX.pid]
    mov     [LOCAL(0)], rax
    mov     rcx, rdx
    lea     rdx, [LOCAL(0)]
    call    log_event
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; log_started(ctx) - logs that a server was started, and for what.
;   rcx CTX* with its .pid
; -----------------------------------------------------------------------------
PROC log_started, 24
    mov     rax, [rcx + CTX.pid]
    mov     [LOCAL(0)], rax
    lea     rax, [rcx + CTX.trigger]
    mov     [LOCAL(8)], rax
    mov     rax, [rcx + CTX.triggerLength]
    mov     [LOCAL(16)], rax
    mov     eax, [rcx + CTX.cold]
    lea     rcx, [text_started]
    lea     rdx, [text_started_cold]
    test    eax, eax
    cmovnz  rcx, rdx
    lea     rdx, [LOCAL(0)]
    call    log_event
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; start_failed(ctx, code) - says that a server could not be started, in the log
; and to every request that waits for it.
;   rcx CTX* of the server, which the router forgets here, edx the system's error
;   code
; -----------------------------------------------------------------------------
PROC start_failed, 24 + 1600, rbx, rdi
    mov     rbx, rcx
    lea     rcx, [LOCAL(24)]
    call    system_message
    lea     rcx, [LOCAL(24)]
    mov     [LOCAL(8)], rcx
    sub     rax, rcx
    mov     [LOCAL(16)], rax
    call    options_open                ; for the command's name
    mov     rdi, rax
    lea     rdx, [text_no_memory_reply]
    test    rax, rax
    jz      .answer
    mov     rcx, [rax + OPTIONS.argv]
    mov     rdx, [rax + OPTIONS.first]
    mov     rcx, [rcx + rdx * 8]
    mov     [LOCAL(0)], rcx
    lea     rcx, [text_start_failed]
    lea     rdx, [LOCAL(0)]
    call    log_event
    ; The message is built in the options' scratch space: a path can be long.
    mov     rcx, [rdi + OPTIONS.scratch]
    lea     rdx, [rcx + SCRATCH_SIZE - 1]
    lea     r8, [text_start_failed_reply]
    lea     r9, [LOCAL(0)]
    call    format
    mov     byte [rax], 0
    mov     rdx, [rdi + OPTIONS.scratch]
.answer:
    mov     rcx, rbx
    call    backend_fail
    mov     rcx, rdi
    call    memory_free
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; exit_unexpected(ctx, code) - says that a server ended that nobody had told to,
; in the log and to every request that waits for it.
;   rcx CTX* of the server, which the router forgets here, edx its exit code
; -----------------------------------------------------------------------------
PROC exit_unexpected, 8 + 256, rbx
    mov     rbx, rcx
    mov     eax, edx
    mov     [LOCAL(0)], rax
    lea     rcx, [text_unexpected]
    lea     rdx, [LOCAL(0)]
    call    log_event
    lea     rcx, [LOCAL(8)]
    lea     rdx, [LOCAL(8 + 255)]
    lea     r8, [text_unexpected_reply]
    lea     r9, [LOCAL(0)]
    call    format
    mov     byte [rax], 0
    mov     rcx, rbx
    lea     rdx, [LOCAL(8)]
    call    backend_fail
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; backend_fail(ctx, text) - forgets a server and answers every request that
; still waits for it, so that no call hangs.
;   rcx CTX*, rdx the message, UTF-8, zero-terminated
; -----------------------------------------------------------------------------
PROC backend_fail, IDS_size, rbx, rsi, rdi, r12
    mov     rbx, rcx
    mov     r12, rdx
    ENTER_LOCK router_lock
    mov     rcx, rbx
    call    router_forget
    movdqu  xmm0, [rbx + CTX.asked]     ; the table becomes ours, so the answers can go out
    movdqu  xmm1, [rbx + CTX.asked + 16] ; without the lock
    movdqu  [LOCAL(0)], xmm0
    movdqu  [LOCAL(16)], xmm1
    pxor    xmm0, xmm0
    movdqu  [rbx + CTX.asked], xmm0
    movdqu  [rbx + CTX.asked + 16], xmm0
    LEAVE_LOCK router_lock
    mov     rsi, [LOCAL(IDS.base)]
    mov     rdi, [LOCAL(IDS.used)]
    add     rdi, rsi
.next:
    cmp     rsi, rdi
    jae     .done
    lea     rcx, [rsi + ID.text]
    mov     rdx, [rsi + ID.length]
    mov     r8d, -32603                 ; JSON-RPC "internal error"
    mov     r9, r12
    call    reply_error
    mov     eax, [rsi + ID.size]
    add     rsi, rax
    jmp     .next
.done:
    lea     rcx, [LOCAL(0)]
    call    ids_clear
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; log_idle(ctx, idle) - says that a server is stopped because nobody used it.
;   rcx CTX*, rdx milliseconds since its last line; shown in minutes with at
;   most one decimal
; -----------------------------------------------------------------------------
PROC log_idle, 72, rbx
    mov     rbx, rcx
    lea     rax, [rdx + 3000]
    xor     edx, edx
    mov     ecx, 6000
    div     rcx                         ; tenths of a minute, rounded
    xor     edx, edx
    mov     ecx, 10
    div     rcx
    mov     [LOCAL(0)], rax
    mov     [LOCAL(8)], rdx
    lea     r8, [text_idle_whole]
    lea     rax, [text_idle_tenths]
    test    edx, edx
    cmovnz  r8, rax
    lea     rcx, [LOCAL(24)]
    lea     rdx, [LOCAL(72)]
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [LOCAL(24)]
    sub     rax, rcx
    mov     [LOCAL(8)], rcx
    mov     [LOCAL(16)], rax
    mov     rax, [rbx + CTX.pid]
    mov     [LOCAL(0)], rax
    lea     rcx, [text_idle]
    lea     rdx, [LOCAL(0)]
    call    log_event
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; log_exit(ctx, code) - records why a server may have ended: its exit code and
; the last lines it wrote to stderr.
;   rcx CTX*, edx exit code
; -----------------------------------------------------------------------------
PROC log_exit, 32, rbx, rsi, rdi, r12, r13, r14
    mov     rbx, rcx
    mov     r14d, edx
    mov     ecx, TAIL_LINES * (TAIL_LINE_LENGTH + tail_separator_length) + 64
    call    memory_new
    test    rax, rax
    jz      .done
    mov     r12, rax                    ; r12: the text
    lea     rsi, [rbx + CTX.errorText]  ; rsi, r13: the lines to show
    mov     r13d, [rbx + CTX.errorLength]
    add     r13, rsi
    cmp     r13, rsi
    je      .start
    cmp     byte [r13 - 1], 10
    jne     .start
    dec     r13                         ; the last line's own newline
.start:
    mov     rax, r13                    ; back over TAIL_LINES lines
    mov     ecx, TAIL_LINES
.back:
    cmp     rax, rsi
    jbe     .lines
    dec     rax
    cmp     byte [rax], 10
    jne     .back
    dec     ecx
    jnz     .back
    lea     rsi, [rax + 1]
.lines:
    mov     rdi, r12
.line:
    cmp     rsi, r13
    jae     .write
    cmp     rdi, r12
    je      .first
    mov     rcx, rdi
    lea     rdx, [tail_separator]
    mov     r8d, tail_separator_length
    call    mem_copy
    mov     rdi, rax
.first:
    mov     ecx, TAIL_LINE_LENGTH
.copy:
    cmp     rsi, r13
    jae     .write
    mov     al, [rsi]
    inc     rsi
    cmp     al, 10
    je      .line
    test    ecx, ecx
    jz      .copy                       ; the rest of a long line is skipped
    cmp     al, 13
    je      .copy
    dec     ecx
    mov     [rdi], al
    inc     rdi
    jmp     .copy
.write:
    mov     rax, [rbx + CTX.pid]
    mov     [LOCAL(0)], rax
    mov     [LOCAL(8)], r14
    mov     [LOCAL(16)], r12
    sub     rdi, r12
    mov     [LOCAL(24)], rdi
    lea     rcx, [text_exit_code]
    lea     rdx, [LOCAL(0)]
    call    log_event
    mov     rcx, r12
    call    memory_free
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; drop_queue(ctx) - frees every line that was not sent.
;   rcx CTX*
; -----------------------------------------------------------------------------
PROC drop_queue, 0, rbx, rsi, rdi
    mov     rbx, rcx
    ENTER_LOCK router_lock
    mov     rsi, [rbx + CTX.first]
    mov     rdi, [rbx + CTX.queue]
    xor     eax, eax
    mov     [rbx + CTX.first], rax
    mov     [rbx + CTX.queue], rax
    LEAVE_LOCK router_lock
.next:
    test    rsi, rsi
    jnz     .free
    mov     rsi, rdi                    ; the second list after the first
    xor     edi, edi
    test    rsi, rsi
    jz      .done
.free:
    mov     rcx, rbx
    mov     rdx, rsi
    mov     rsi, [rsi + BLOCK.next]
    call    block_done
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

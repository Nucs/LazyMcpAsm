; =============================================================================
; output.unix.asm - how lines reach the client on Linux and macOS. Whole lines
; only, never mixed. (output.win.asm does it for Windows, with threads.)
;
; There is one thread, and it must never wait for the client: a client that
; writes a large request before it reads would wait for us while we wait for it.
; So stdout is switched to "do not wait" while this program runs, when it is a
; pipe or a socket; what the client does not take at once is copied and queued,
; and written on when main.unix.asm's poll says that there is room again
; (out_continue). While anything is queued no server is read (out_waiting), so a
; server is slowed down to its client's speed instead of filling our memory.
;
; Lines that arrive together are answered together: short answers wait until a
; long one takes them along or the last line is handled (out_hold, out_release).
; =============================================================================
%define IN_OUTPUT
%include "lazymcp.inc"

%define STDOUT          1

TEXT text_closed, "client output closed: %s"

section .bss
alignb 8
global out_progress_at
out_head:           resq 1              ; BLOCK queue
out_tail:           resq 1
out_progress_at:    resq 1              ; when the client last took something from the queue, in now_ms time
out_held_length:    resq 1              ; bytes of whole lines in out_held
out_holding:        resd 1              ; 1 while short lines are held
out_closed:         resd 1              ; 1 once the client stopped reading: output is dropped
out_flags:          resd 1              ; stdout's flags as they were found, -1 when they were left alone
out_held:           resb HELD_ROOM

section .text

; -----------------------------------------------------------------------------
; out_start() - prepares stdout. A pipe or a socket is a client's, and is
; switched to "do not wait". Anything else (a terminal, a file) is left alone: it
; belongs to others, too, and takes what it is given.
; -----------------------------------------------------------------------------
PROC out_start, STAT_BYTES
    mov     dword [out_flags], -1
    mov     ecx, STDOUT
    lea     rdx, [LOCAL(0)]
    call    sys_fstat
    test    rax, rax
    js      .done
    movzx   eax, word [LOCAL(STAT_MODE)]
    and     eax, S_IFMT
    cmp     eax, S_IFIFO
    je      .client
    cmp     eax, S_IFSOCK
    jne     .done
.client:
    mov     ecx, STDOUT
    mov     edx, F_GETFL
    xor     r8d, r8d
    call    sys_fcntl
    test    rax, rax
    js      .done
    test    eax, O_NONBLOCK
    jnz     .done                       ; the client wanted it that way
    mov     [out_flags], eax
    mov     r8d, eax
    or      r8d, O_NONBLOCK
    mov     ecx, STDOUT
    mov     edx, F_SETFL
    call    sys_fcntl
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_stop() - leaves stdout as it was found: a wrapper script that goes on after
; this program holds the same pipe, and expects it to wait.
; -----------------------------------------------------------------------------
PROC out_stop, 0
    mov     r8d, [out_flags]
    cmp     r8d, -1
    je      .done
    mov     ecx, STDOUT
    mov     edx, F_SETFL
    call    sys_fcntl
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; write_now(bytes, length) - writes as much as the client takes at once.
;   rcx bytes, rdx length
;   returns rax = the bytes taken
; A failure means the client closed its end: it is logged once, and from then on
; everything counts as taken and is dropped. The client's end of stdin follows,
; which ends the session.
; -----------------------------------------------------------------------------
PROC write_now, 16 + 1600, rbx, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    xor     ebx, ebx                    ; rbx: bytes taken so far
    cmp     dword [out_closed], 0
    jne     .dropped
.next:
    mov     r8, rdi
    sub     r8, rbx
    jz      .done
    mov     ecx, STDOUT
    lea     rdx, [rsi + rbx]
    call    sys_write
    test    rax, rax
    js      .refused
    add     rbx, rax
    jmp     .next
.refused:
    cmp     rax, -EINTR
    je      .next
    cmp     rax, -EAGAIN
    je      .done                       ; full
    mov     dword [out_closed], 1
    neg     eax
    mov     edx, eax
    lea     rcx, [LOCAL(16)]
    call    system_message
    lea     rcx, [LOCAL(16)]
    mov     [LOCAL(0)], rcx
    sub     rax, rcx
    mov     [LOCAL(8)], rax
    lea     rcx, [text_closed]
    lea     rdx, [LOCAL(0)]
    call    log_event
.dropped:
    mov     rbx, rdi
.done:
    mov     rax, rbx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; append(block) - puts a block at the end of the queue.
;   rcx BLOCK*, whose .sent bytes are written already
; -----------------------------------------------------------------------------
PROC append, 0, rbx
    mov     rbx, rcx
    xor     eax, eax
    mov     [rbx + BLOCK.next], rax
    mov     rax, [out_tail]
    test    rax, rax
    jz      .first
    mov     [rax + BLOCK.next], rbx
    mov     [out_tail], rbx
    LEAVE_PROC
.first:
    mov     [out_head], rbx
    mov     [out_tail], rbx
    call    now_ms                      ; the client's time to take it begins here
    mov     [out_progress_at], rax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_waiting() - tells whether something is queued that the client did not take
; yet.
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION out_waiting, 0
    xor     eax, eax
    cmp     qword [out_head], 0
    setne   al
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; out_continue() - writes on from the queue, as much as the client takes at once.
; -----------------------------------------------------------------------------
PROC out_continue, 0, rbx, rsi
.next:
    mov     rbx, [out_head]
    test    rbx, rbx
    jz      .done
    mov     rax, [rbx + BLOCK.sent]
    lea     rcx, [rbx + BLOCK.data + rax]
    mov     rdx, [rbx + BLOCK.length]
    sub     rdx, rax
    call    write_now
    test    rax, rax
    jz      .done
    add     [rbx + BLOCK.sent], rax
    call    now_ms
    mov     [out_progress_at], rax
    mov     rax, [rbx + BLOCK.sent]
    cmp     rax, [rbx + BLOCK.length]
    jb      .done
    mov     rsi, [rbx + BLOCK.next]
    mov     [out_head], rsi
    test    rsi, rsi
    jnz     .free
    mov     [out_tail], rsi
.free:
    mov     rcx, rbx
    call    memory_free
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_submit(block) - sends a line to the client without ever waiting for it.
;   rcx BLOCK* holding a whole line; it is freed when it was written
; -----------------------------------------------------------------------------
PROC out_submit, 0, rbx
    mov     rbx, rcx
    call    flush_held
    cmp     qword [out_head], 0
    jne     .queue
    lea     rcx, [rbx + BLOCK.data]
    mov     rdx, [rbx + BLOCK.length]
    call    write_now
    cmp     rax, [rbx + BLOCK.length]
    jae     .written
    mov     [rbx + BLOCK.sent], rax
.queue:
    mov     rcx, rbx
    call    append
    LEAVE_PROC
.written:
    mov     rcx, rbx
    call    memory_free
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_direct(bytes, length, room) - the same for a line that lies in the
; caller's own memory: it is written from there, and only what the client does
; not take at once is copied. The memory is the caller's again when this returns.
;   rcx a whole line, newline included, rdx its length, r8 how many bytes in
;   front of it may be overwritten: lines that are held go there, so that one
;   write takes them along (0: they get a write of their own)
; While lines are held (out_hold), a short one is only put to the others.
; -----------------------------------------------------------------------------
PROC out_direct, 0, rbx, rsi, rdi, r12
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12, r8
    mov     rbx, [out_held_length]      ; rbx: bytes held so far
    cmp     dword [out_holding], 0
    je      .send
    lea     rax, [rbx + rdi]
    cmp     rax, HELD_ROOM
    ja      .send
    mov     [out_held_length], rax
    lea     rcx, [out_held]
    add     rcx, rbx
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    LEAVE_PROC
.send:
    cmp     rbx, r12
    ja      .apart
    sub     rsi, rbx
    add     rdi, rbx
    mov     qword [out_held_length], 0
    mov     rcx, rsi
    lea     rdx, [out_held]
    mov     r8, rbx
    call    mem_copy
    jmp     .last
.apart:
    call    flush_held
.last:
    mov     rcx, rsi
    mov     rdx, rdi
    call    send_line
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_hold() - from now on short lines wait for company. The caller has more
; lines at hand to handle, and calls out_release soon, whatever happens.
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION out_hold, 0
    mov     dword [out_holding], 1
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; out_release() - sends the lines that were held, and holds no more.
; -----------------------------------------------------------------------------
PROC out_release, 0
    mov     dword [out_holding], 0
    call    flush_held
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; flush_held() - sends the lines that are held, so that what comes next cannot
; overtake them.
; -----------------------------------------------------------------------------
PROC flush_held, 0
    mov     rdx, [out_held_length]
    test    rdx, rdx
    jz      .done
    mov     qword [out_held_length], 0
    lea     rcx, [out_held]
    call    send_line
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; send_line(bytes, length) - writes whole lines from where they lie, as far as
; the client takes them at once, and queues a copy of the rest.
;   rcx bytes, rdx length; the memory is the caller's again afterwards
; -----------------------------------------------------------------------------
PROC send_line, POLL_size, rbx, rsi, rdi, r12
    mov     rsi, rcx
    mov     rdi, rdx
    xor     r12d, r12d                  ; r12: bytes written
    cmp     qword [out_head], 0
    jne     .copy                       ; others come first
.write:
    mov     rcx, rsi
    mov     rdx, rdi
    call    write_now
    add     r12, rax
    add     rsi, rax
    sub     rdi, rax
    jz      .done
.copy:                                  ; rsi, rdi: what has to wait its turn
    mov     rcx, rdi
    call    block_new
    test    rax, rax
    jz      .no_memory
    mov     rbx, rax
    mov     [rbx + BLOCK.length], rdi
    lea     rcx, [rbx + BLOCK.data]
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    mov     rcx, rbx
    call    append
    LEAVE_PROC
.no_memory:                             ; a line of which a part is written must not be cut: better to wait for
    test    r12, r12                    ;   the client. One that was not begun is lost, as any other message
    jz      .done                       ;   this process has no memory for
    mov     dword [LOCAL(POLL.file)], STDOUT
    mov     dword [LOCAL(POLL.events)], POLLOUT ; and nothing happened yet
    lea     rcx, [LOCAL(0)]
    mov     edx, 1
    mov     r8, -1
    call    sys_poll
    jmp     .write
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_write(bytes, length) - writes a server's line to the client from where it
; lies. What the client does not take at once is copied, and nothing more is read
; from any server until it is gone.
;   rcx a whole line, newline included, rdx its length
; -----------------------------------------------------------------------------
PROC out_write, 0, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    call    flush_held                  ; an answer that is held came before this line
    mov     rcx, rsi
    mov     rdx, rdi
    call    send_line
    LEAVE_PROC
ENDPROC

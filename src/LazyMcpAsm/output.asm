; =============================================================================
; output.asm - everything the client reads. Whole lines only, never mixed.
;
; A write to the client's pipe blocks while the pipe is full. The main thread
; must never block there: a client that writes a large request before it reads
; would wait for us while we wait for it. So the main thread writes what the
; pipe takes at once, which is nearly always everything (write_soon). An answer
; that is larger than the pipe gets a moment's patience, because a client that
; reads makes room within microseconds, and what is left then goes to a writer
; thread that lives until the queue is empty (out_submit). A server's thread,
; which may block, writes its lines itself (out_write).
;
; One thread writes at a time: whoever finds out_busy clear sets it, writes,
; and then empties the queue the others filled meanwhile. No thread, and no
; memory, is left when nothing is being written.
;
; What the main thread answers is written from where it lies, a cached answer
; from the cache file in memory. Only what the pipe has no room for is copied
; into a block and queued.
;
; Lines that arrive together are answered together: short answers wait until a
; long one takes them along or the last line is handled (out_hold, out_release).
; Every write costs this process a few microseconds and wakes the client up,
; which costs the client a good deal more.
; =============================================================================
%define IN_OUTPUT
%include "lazymcp.inc"

%define WRITE_SIZE      262144          ; bytes per write, so that progress shows (out_finish)
%define FINISH_WAIT     5000            ; ms without progress before the client counts as gone

%define FILE_PIPE_LOCAL_INFORMATION     24      ; what to ask NtQueryInformationFile for
%define FILE_PIPE_LOCAL_SIZE            40
%define FILE_PIPE_WRITE_ROOM            28      ; WriteQuotaAvailable in the answer
%define FILE_PIPE_INFORMATION           23      ; what to tell NtSetInformationFile: the pipe's mode
%define PIPE_WAIT                       0       ; the values of its second half
%define PIPE_NOWAIT                     1

; How often write_soon looks at a full pipe again before it gives up. That takes
; 50 to 200 microseconds, about what the thread costs that has to go on
; otherwise: with less, clients that are just reading would cost a thread; with
; more, the main thread would be kept from its input.
%define PATIENCE                        64

TEXT text_closed, "client output closed: %s"
%define SHORT_REPLY     1024            ; bytes of a reply that is put together on the stack
TEXT reply_start, '{"jsonrpc":"2.0","id":'
TEXT reply_answer, ',"result":'
TEXT reply_failure, ',"error":{"code":'
TEXT reply_message, ',"message":"'
TEXT reply_failure_end, '"}}'

section .rodata
align 8
at_the_end:     dq -1                   ; the place to write at: a file is appended to; a pipe has no places

section .bss
alignb 8
global client_output
client_output:  resq 1                  ; stdout; set once by main.asm
out_lock:       resq 1                  ; SRWLOCK over the fields below
out_changed:    resq 1                  ; CONDITION_VARIABLE: out_busy was cleared
out_head:       resq 1                  ; BLOCK queue
out_tail:       resq 1
out_progress:   resq 1                  ; bytes the client has taken so far
out_held_length: resq 1                 ; bytes of whole lines in out_held
out_holding:    resd 1                  ; 1 while short lines are held
out_busy:       resd 1                  ; 1 while a thread is writing
out_closed:     resd 1                  ; 1 once the client stopped reading: output is dropped
out_held:       resb HELD_ROOM

section .text

; -----------------------------------------------------------------------------
; write_piece(bytes, length) - one write to stdout. Only the thread that holds
; out_busy may call it.
;   rcx bytes, rdx length
;   returns rax = how many of them were taken: all, after waiting for room when
;   there is none; a pipe in "no wait" mode may take fewer, or none, at once
; A failure means the client closed its end: it is logged once, and from then on
; everything counts as taken and is dropped. The client's end of stdin follows,
; which ends the session.
; -----------------------------------------------------------------------------
PROC write_piece, 16, rbx, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    cmp     dword [out_closed], 0
    jne     .dropped
    mov     rcx, [client_output]
    mov     rdx, rsi
    mov     r8, rdi
    lea     r9, [at_the_end]
    lea     rax, [NtWriteFile]
    call    nt_transfer
    test    eax, eax
    jnz     .failed
    lock add [out_progress], rdx
    mov     rax, rdx
    LEAVE_PROC
.failed:
    mov     dword [out_closed], 1
    mov     ecx, eax
    call    RtlNtStatusToDosError
    mov     ebx, eax
    mov     ecx, 2048
    call    memory_new
    mov     rsi, rax
    test    rax, rax
    jz      .dropped
    mov     rcx, rax
    mov     edx, ebx
    call    system_message
    sub     rax, rsi
    mov     [LOCAL(0)], rsi
    mov     [LOCAL(8)], rax
    lea     rcx, [text_closed]
    lea     rdx, [LOCAL(0)]
    call    log_event
    mov     rcx, rsi
    call    memory_free
.dropped:
    mov     rax, rdi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; write_client(bytes, length) - writes to stdout and waits until all of it is
; taken. Only the thread that holds out_busy may call it, and the main thread
; never for more than the pipe has room for.
;   rcx bytes, rdx length
; -----------------------------------------------------------------------------
PROC write_client, 0, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
.next:
    test    rdi, rdi
    jz      .done
    mov     rcx, rsi
    mov     edx, WRITE_SIZE
    cmp     rdx, rdi
    cmova   rdx, rdi
    call    write_piece
    add     rsi, rax
    sub     rdi, rax
    test    rax, rax
    jnz     .next
    mov     ecx, 1                      ; a pipe that a client set to "no wait" takes nothing while it is full
    xor     edx, edx
    call    SleepEx
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_room() - tells how many bytes the client's pipe takes now, so that writing
; them will not wait. The calling thread must hold out_busy: nobody else writes
; then, so the answer stays true.
;   returns rax = bytes, 0 when the pipe is full; negative when Windows cannot
;   tell: stdout is no pipe, or its handle lacks the right to ask
; It says too little for a client that waits with a read of its own, because
; Windows counts that read as room taken: write_soon finds out.
; -----------------------------------------------------------------------------
PROC out_room, 16 + FILE_PIPE_LOCAL_SIZE
    mov     rcx, [client_output]
    lea     rdx, [LOCAL(0)]             ; IO_STATUS_BLOCK
    lea     r8, [LOCAL(16)]
    mov     r9d, FILE_PIPE_LOCAL_SIZE
    mov     qword [ARG(5)], FILE_PIPE_LOCAL_INFORMATION
    call    NtQueryInformationFile
    test    eax, eax
    jnz     .unknown
    mov     eax, [LOCAL(16 + FILE_PIPE_WRITE_ROOM)]
    LEAVE_PROC
.unknown:
    mov     rax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; pipe_mode(mode) - switches the client's pipe between waiting and not waiting.
;   ecx PIPE_WAIT or PIPE_NOWAIT
;   returns eax = 1, or 0 when Windows refuses: stdout is no pipe, its handle
;   lacks the right, or - for PIPE_NOWAIT - unread data lies in the pipe
; -----------------------------------------------------------------------------
PROC pipe_mode, 24
    mov     dword [LOCAL(16)], 0        ; reads byte by byte: this end only writes
    mov     [LOCAL(20)], ecx
    mov     rcx, [client_output]
    lea     rdx, [LOCAL(0)]             ; IO_STATUS_BLOCK
    lea     r8, [LOCAL(16)]
    mov     r9d, 8
    mov     qword [ARG(5)], FILE_PIPE_INFORMATION
    call    NtSetInformationFile
    cmp     eax, 1
    sbb     eax, eax
    neg     eax                         ; 1 for the status 0, else 0
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; write_soon(bytes, length) - writes as much as the client's pipe takes now or
; within the next moment (PATIENCE), and never waits longer than that. The
; calling thread must hold out_busy.
;   rcx bytes, rdx length
;   returns rax = the bytes taken; fewer than length when the client does not
;   read, or when Windows cannot tell how much it would take
; Many clients wait with a read of 64 KB or more. The pipe then has no room in
; Windows' books, but it hands a write straight to that read, and in "no wait"
; mode it says how much of it: of N bytes, with a reader waiting for R and Q
; bytes of buffer, all when N <= R + Q, else R (0 without a reader). Windows
; refuses the switch while unread data is in the pipe, which tells a full pipe
; from a waiting client. The pipe is never left in that mode: other holders of
; this handle, a wrapper script's shell for one, expect it to wait.
; -----------------------------------------------------------------------------
PROC write_soon, 0, rbx, rsi, rdi, r12, r13, r14
    mov     rbx, rcx
    mov     rsi, rcx                    ; rsi, rdi: what is left
    mov     rdi, rdx
    mov     r14d, PATIENCE              ; r14d: looks left
.next:
    test    rdi, rdi
    jz      .done
    call    out_room
    mov     r12, rax                    ; r12: what certainly fits
    test    rax, rax
    js      .done
    cmp     rax, rdi
    jae     .fits
    mov     ecx, PIPE_NOWAIT
    call    pipe_mode
    test    eax, eax
    jz      .fill
    mov     rcx, rsi
    mov     rdx, rdi
    call    write_piece
    mov     r13, rax
    mov     ecx, PIPE_WAIT
    call    pipe_mode
    add     rsi, r13
    sub     rdi, r13
    test    r13, r13
    jnz     .next                       ; the reader has its bytes, and the buffer behind it is empty
.fill:                                  ; nobody waits, and it is more than there is room for
    test    r12, r12
    jz      .full
    mov     rcx, rsi
    mov     rdx, r12
    call    write_client
    add     rsi, r12
    sub     rdi, r12
.full:
    dec     r14d
    jz      .done
    call    SwitchToThread              ; the client may be waiting for this very core
    jmp     .next
.fits:
    mov     rcx, rsi
    mov     rdx, rdi
    call    write_client
    add     rsi, rdi
.done:
    mov     rax, rsi
    sub     rax, rbx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; drain(wait) - writes the queue until it is empty, then gives out_busy back.
; The calling thread must hold out_busy.
;   ecx 1 to wait for the client whenever its pipe is full, 0 to wait no longer
;   than write_soon does
;   returns eax = 1; or 0 when the client does not take the rest: the caller
;   then still holds out_busy, and somebody who may wait must go on
; -----------------------------------------------------------------------------
PROC drain, 0, rbx, rsi, rdi
    mov     esi, ecx
.next:
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    mov     rbx, [out_head]             ; nobody but the holder of out_busy takes a block out
    test    rbx, rbx
    jz      .empty
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    mov     rdi, [rbx + BLOCK.length]
    sub     rdi, [rbx + BLOCK.sent]
    lea     rcx, [rbx + BLOCK.data]
    add     rcx, [rbx + BLOCK.sent]
    mov     rdx, rdi
    test    esi, esi
    jnz     .wait
    call    write_soon
    add     [rbx + BLOCK.sent], rax
    cmp     rax, rdi
    je      .sent
    xor     eax, eax
    LEAVE_PROC
.wait:
    call    write_client
.sent:
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    mov     rax, [rbx + BLOCK.next]
    mov     [out_head], rax
    test    rax, rax
    jnz     .taken
    mov     [out_tail], rax
.taken:
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rbx
    call    memory_free
    jmp     .next
.empty:
    mov     dword [out_busy], 0
    lea     rcx, [out_changed]
    call    WakeAllConditionVariable
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; writer(unused) - the short-lived thread behind out_submit. What it touched
; after the main thread went to sleep is given back when it leaves
; (thread_event in main.asm).
;   returns eax = 0, the thread's exit code
; -----------------------------------------------------------------------------
PROC writer, 0
    mov     ecx, 1
    call    drain
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; APPEND_BLOCK - puts the block rbx at the end of the queue; out_lock is held.
%macro APPEND_BLOCK 0
    mov     qword [rbx + BLOCK.next], 0
    mov     rax, [out_tail]
    test    rax, rax
    jz      %%first
    mov     [rax + BLOCK.next], rbx
    jmp     %%linked
%%first:
    mov     [out_head], rbx
%%linked:
    mov     [out_tail], rbx
%endmacro

; -----------------------------------------------------------------------------
; go_on() - writes what the queue holds as far as the client takes it, and
; leaves the rest to a thread that may wait. The calling thread must hold
; out_busy; it is in other hands, or given back, afterwards.
; -----------------------------------------------------------------------------
PROC go_on, 0
    xor     ecx, ecx
    call    drain
    test    eax, eax
    jnz     .done
    call    hand_over
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; hand_over() - gives out_busy, and the queue with it, to a thread that may wait
; for the client. The calling thread must hold out_busy.
; -----------------------------------------------------------------------------
PROC hand_over, 0
    xor     ecx, ecx
    xor     edx, edx
    lea     r8, [writer]
    xor     r9d, r9d
    mov     qword [ARG(5)], 0
    mov     qword [ARG(6)], 0
    call    CreateThread
    test    rax, rax
    jz      .alone
    mov     rcx, rax
    call    CloseHandle
    jmp     .done
.alone:                                 ; no thread to be had: better to risk waiting than to lose it
    mov     ecx, 1
    call    drain
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_submit(block) - sends a line to the client without ever waiting for it.
;   rcx BLOCK* holding a whole line; it is freed when it was written
; Safe on any thread, with or without router_lock.
; -----------------------------------------------------------------------------
PROC out_submit, 0, rbx, rsi
    mov     rbx, rcx
    call    flush_held
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    cmp     dword [out_closed], 0
    jne     .closed
    APPEND_BLOCK
    mov     esi, [out_busy]
    mov     dword [out_busy], 1
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    test    esi, esi
    jnz     .done                       ; somebody is writing and will find it
    call    go_on
.done:
    LEAVE_PROC
.closed:
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rbx
    call    memory_free
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_direct(bytes, length, room) - the same for a line that lies in the
; caller's own memory: it is written from there, and only what the client does
; not take soon is copied. The memory is the caller's again when this returns.
;   rcx a whole line, newline included, rdx its length, r8 how many bytes in
;   front of it may be overwritten: lines that are held go there, so that one
;   write takes them along (0: they get a write of their own)
; While lines are held (out_hold), a short one is only put to the others.
; Never waits for the client. Safe on any thread, with or without router_lock.
; -----------------------------------------------------------------------------
PROC out_direct, HELD_ROOM, rbx, rsi, rdi, r12
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12, r8
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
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
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    LEAVE_PROC
.send:
    mov     qword [out_held_length], 0
    lea     rcx, [LOCAL(0)]
    cmp     rbx, r12
    ja      .take                       ; into memory of our own: others may hold lines again after the lock
    sub     rsi, rbx
    add     rdi, rbx
    mov     rcx, rsi
    mov     r8, rbx
    xor     ebx, ebx                    ; rbx: bytes that need a write of their own
    jmp     .taken
.take:
    mov     r8, rbx
.taken:
    lea     rdx, [out_held]
    call    mem_copy
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    test    rbx, rbx
    jz      .last
    lea     rcx, [LOCAL(0)]
    mov     rdx, rbx
    call    send_line
.last:
    mov     rcx, rsi
    mov     rdx, rdi
    call    send_line
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_hold() - from now on short lines wait for company. The caller has more
; lines at hand to handle, and calls out_release soon, whatever happens: it must
; not wait for anything meanwhile.
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION out_hold, 0
    mov     dword [out_holding], 1
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; out_release() - sends the lines that were held, and holds no more.
; -----------------------------------------------------------------------------
PROC out_release, 0
    mov     dword [out_holding], 0      ; a line that another thread holds at this very moment is seen by
    call    flush_held                  ;   flush_held, which takes the lock after it
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; flush_held() - sends the lines that are held, so that what comes next cannot
; overtake them. Safe on any thread, without out_lock.
; -----------------------------------------------------------------------------
PROC flush_held, HELD_ROOM, rbx
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    mov     rbx, [out_held_length]
    mov     qword [out_held_length], 0
    lea     rcx, [LOCAL(0)]
    lea     rdx, [out_held]
    mov     r8, rbx
    call    mem_copy
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    test    rbx, rbx
    jz      .done
    lea     rcx, [LOCAL(0)]
    mov     rdx, rbx
    call    send_line
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; send_line(bytes, length) - writes whole lines from where they lie, as far as
; the client takes them soon, and queues a copy of the rest.
;   rcx bytes, rdx length; the memory is the caller's again afterwards
; -----------------------------------------------------------------------------
PROC send_line, 0, rbx, rsi, rdi, r12
    mov     rsi, rcx
    mov     rdi, rdx
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    mov     r12d, [out_busy]            ; r12d: 1 while another thread is writing
    mov     dword [out_busy], 1
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    test    r12d, r12d
    jnz     .copy
    mov     rcx, rsi                    ; the queue is empty: nobody was writing
    mov     rdx, rdi
    call    write_soon
    add     rsi, rax
    sub     rdi, rax
    jz      .go_on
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
    test    r12d, r12d
    jnz     .submit
    lea     rcx, [out_lock]             ; the rest of a line goes before whatever came meanwhile
    call    AcquireSRWLockExclusive
    mov     rax, [out_head]
    mov     [rbx + BLOCK.next], rax
    mov     [out_head], rbx
    test    rax, rax
    jnz     .linked
    mov     [out_tail], rbx
.linked:
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    call    hand_over                   ; the client has had its moment already
    LEAVE_PROC
.go_on:                                 ; others may have queued something meanwhile
    call    go_on
    LEAVE_PROC
.submit:
    mov     rcx, rbx
    call    out_submit
    LEAVE_PROC
.no_memory:                             ; a line of which a part is written must not be cut: better to
    test    r12d, r12d                  ;   risk waiting. One that was not begun is lost, as any other
    jnz     .done                       ;   message this process has no memory for
    mov     rcx, rsi
    mov     rdx, rdi
    call    write_client
    jmp     .go_on
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_write(bytes, length) - writes a server's line to the client from where it
; lies, without copying it, and waits until the client took it. A server is
; thereby slowed down to its client's speed instead of filling our memory.
;   rcx a whole line, newline included, rdx its length
; For a server's thread only, and never with router_lock held.
; -----------------------------------------------------------------------------
PROC out_write, 0, rbx, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    cmp     qword [out_held_length], 0
    je      .in_turn
    call    flush_held                  ; an answer that is held came before this line
.in_turn:
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
    cmp     dword [out_busy], 0
    jne     .queue
    mov     dword [out_busy], 1
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rsi
    mov     rdx, rdi
    call    write_client
    mov     ecx, 1
    call    drain
    LEAVE_PROC
.queue:                                 ; another thread is writing: it gets a copy to send next
    cmp     dword [out_closed], 0
    jne     .unlock
    mov     rcx, rdi
    call    block_new
    test    rax, rax
    jz      .unlock
    mov     rbx, rax
    mov     [rbx + BLOCK.length], rdi
    lea     rcx, [rbx + BLOCK.data]
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    APPEND_BLOCK
.unlock:
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; out_finish() - waits until the client has everything, before the process ends.
; Gives up after FINISH_WAIT without progress: a client that keeps the pipe
; open but never reads must not keep this process alive for good.
; -----------------------------------------------------------------------------
PROC out_finish, 0, rbx
    lea     rcx, [out_lock]
    call    AcquireSRWLockExclusive
.next:
    cmp     dword [out_busy], 0
    je      .done
    mov     rbx, [out_progress]
    lea     rcx, [out_changed]
    lea     rdx, [out_lock]
    mov     r8d, FINISH_WAIT
    xor     r9d, r9d
    call    SleepConditionVariableSRW
    test    eax, eax
    jnz     .next
    cmp     rbx, [out_progress]
    jne     .next
.done:
    lea     rcx, [out_lock]
    call    ReleaseSRWLockExclusive
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; reply_result(id, idLength, result, resultLength) - answers a client's request.
;   rcx the request's id as the client wrote it, rdx its length, r8 the
;   "result" as JSON on one line, r9 its length
; -----------------------------------------------------------------------------
PROC reply_result, SHORT_REPLY, rbx, rsi, rdi, r12, r13
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12, r8
    mov     r13, r9
    xor     ebx, ebx                    ; rbx: the block of a reply that is not short
    lea     rcx, [LOCAL(0)]
    lea     rax, [rdx + r9 + 64]
    cmp     rax, SHORT_REPLY
    jbe     .write
    mov     rcx, rax
    call    block_new
    test    rax, rax
    jz      .done
    mov     rbx, rax
    lea     rcx, [rax + BLOCK.data]
.write:
    lea     rdx, [reply_start]
    mov     r8d, reply_start_length
    call    mem_copy
    mov     rcx, rax
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    mov     rcx, rax
    lea     rdx, [reply_answer]
    mov     r8d, reply_answer_length
    call    mem_copy
    mov     rcx, rax
    mov     rdx, r12
    mov     r8, r13
    call    mem_copy
    mov     word [rax], '}' | (10 << 8)
    lea     rdx, [rax + 2]              ; behind the newline
    test    rbx, rbx
    jnz     .block
    lea     rcx, [LOCAL(0)]
    sub     rdx, rcx
    xor     r8d, r8d
    call    out_direct
    LEAVE_PROC
.block:
    lea     rcx, [rbx + BLOCK.data]
    sub     rdx, rcx
    mov     [rbx + BLOCK.length], rdx
    mov     rcx, rbx
    call    out_submit
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; reply_cached(id, idLength, result, end) - answers a client's request from the
; cache file that cache_look read, without copying the answer: the head of the
; reply, and lines that are held, are written over the bytes in front of it,
; and those are put back afterwards, because the next answer may begin or end
; there.
;   rcx the request's id as the client wrote it, rdx its length, r8 the
;   "result" and r9 its end, both from cache_answer: REPLY_ROOM bytes in front
;   of it may be written to
; -----------------------------------------------------------------------------
%define LONGEST_ID      64
%if reply_start_length + LONGEST_ID + reply_answer_length > REPLY_ROOM - HELD_ROOM
    %error REPLY_ROOM does not hold the head of a reply
%endif

PROC reply_cached, REPLY_ROOM, rbx, rsi, rdi, r12, r13, r14
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12, r8
    mov     r13, r9
    cmp     rdx, LONGEST_ID
    ja      .copy
    lea     rbx, [r12 - reply_start_length - reply_answer_length]
    sub     rbx, rdi                    ; rbx: where the reply begins
    lea     rcx, [LOCAL(0)]
    lea     rdx, [r12 - REPLY_ROOM]
    mov     r8d, REPLY_ROOM
    call    mem_copy
    movzx   r14d, word [r13]            ; r14d: what lies behind the answer
    mov     rcx, rbx
    lea     rdx, [reply_start]
    mov     r8d, reply_start_length
    call    mem_copy
    mov     rcx, rax
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    mov     rcx, rax
    lea     rdx, [reply_answer]
    mov     r8d, reply_answer_length
    call    mem_copy
    mov     word [r13], '}' | (10 << 8)
    mov     rcx, rbx
    lea     rdx, [r13 + 2]
    sub     rdx, rbx
    lea     r8, [rbx + REPLY_ROOM]
    sub     r8, r12
    call    out_direct
    mov     [r13], r14w
    lea     rcx, [r12 - REPLY_ROOM]
    lea     rdx, [LOCAL(0)]
    mov     r8d, REPLY_ROOM
    call    mem_copy
    LEAVE_PROC
.copy:
    mov     rcx, rsi
    mov     rdx, rdi
    mov     r8, r12
    mov     r9, r13
    sub     r9, r12
    call    reply_result
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; reply_error(id, idLength, code, text) - answers a client's request with an
; error this proxy decided on.
;   rcx the request's id as the client wrote it, rdx its length, r8d JSON-RPC
;   error code, r9 the message: UTF-8, zero-terminated, escaped here
; -----------------------------------------------------------------------------
PROC reply_error, SHORT_REPLY, rbx, rsi, rdi, r12, r13, r14, r15
    mov     rsi, rcx
    mov     rdi, rdx
    mov     r12d, r8d
    mov     r13, r9
    mov     r14, r9
.length:
    cmp     byte [r14], 0
    je      .measured
    inc     r14
    jmp     .length
.measured:
    sub     r14, r13                    ; r14: the message's length
    xor     ebx, ebx                    ; rbx: the block of a reply that is not short
    lea     rcx, [LOCAL(0)]
    lea     rax, [r14 * 8]
    lea     rax, [rax + rdi + 128]
    cmp     rax, SHORT_REPLY
    jbe     .write
    mov     rcx, rax
    call    block_new
    test    rax, rax
    jz      .done
    mov     rbx, rax
    lea     rcx, [rax + BLOCK.data]
.write:
    mov     r15, rcx                    ; r15: the reply's first byte
    lea     rdx, [reply_start]
    mov     r8d, reply_start_length
    call    mem_copy
    mov     rcx, rax
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
    mov     rcx, rax
    lea     rdx, [reply_failure]
    mov     r8d, reply_failure_length
    call    mem_copy
    mov     byte [rax], '-'             ; every JSON-RPC error code used here is negative
    lea     rcx, [rax + 1]
    mov     edx, r12d
    neg     edx
    call    put_decimal
    mov     rcx, rax
    lea     rdx, [reply_message]
    mov     r8d, reply_message_length
    call    mem_copy
    mov     rcx, rax
    mov     rdx, r13
    mov     r8, r14
    call    json_escape
    mov     rcx, rax
    lea     rdx, [reply_failure_end]
    mov     r8d, reply_failure_end_length
    call    mem_copy
    mov     byte [rax], 10
    lea     rdx, [rax + 1]
    sub     rdx, r15                    ; rdx: its length
    test    rbx, rbx
    jnz     .block
    mov     rcx, r15
    xor     r8d, r8d
    call    out_direct
    LEAVE_PROC
.block:
    mov     [rbx + BLOCK.length], rdx
    mov     rcx, rbx
    call    out_submit
.done:
    LEAVE_PROC
ENDPROC

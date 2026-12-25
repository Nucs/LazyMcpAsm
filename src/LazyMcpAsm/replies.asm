; =============================================================================
; replies.asm - the proxy's own answers to a client: a result, a result from the
; cache, an error. How they reach the client is output.*.asm's business.
; =============================================================================
%define IN_REPLIES
%include "lazymcp.inc"

%define SHORT_REPLY     1024            ; bytes of a reply that is put together on the stack
TEXT reply_start, '{"jsonrpc":"2.0","id":'
TEXT reply_answer, ',"result":'
TEXT reply_failure, ',"error":{"code":'
TEXT reply_message, ',"message":"'
TEXT reply_failure_end, '"}}'

section .text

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
%ifndef ARM64                               ; read by the preprocessor alone then, which knows no sizes
    %if reply_start_length + LONGEST_ID + reply_answer_length > REPLY_ROOM - HELD_ROOM
        %error REPLY_ROOM does not hold the head of a reply
    %endif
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

; =============================================================================
; log.asm - the event log, the only place this program can report anything:
; stdout belongs to the protocol, a windowless process has no console, and
; whatever reads a proxy's stderr on Linux or macOS is seldom looked at.
;
; It holds lifecycle events, never message contents (a predecessor wrote
; traffic from dozens of sessions into one file and reached 5.9 GB). Many
; processes write to the same file, so it is opened for every line, in append
; mode, which makes one write atomic; past LOG_CAP it is renamed to .old, one
; generation kept (log_append in disk.*.asm). Every failure is swallowed:
; logging must never stop a call.
; =============================================================================
%define IN_LOG
%include "lazymcp.inc"

TEXT line_start, " [%u] "
CHARS log_extension, '.log'

section .text

; -----------------------------------------------------------------------------
; log_event(template, arguments) - writes one line to this server's log,
; <log folder>/<name>.log. Safe on any thread; the lines of two threads never
; mix. Costs a command-line parse and a file open, so it is for events, not
; for messages.
;   rcx template, rdx its arguments, both as for `format`
; -----------------------------------------------------------------------------
PROC log_event, 0, rbx, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    call    options_open
    test    rax, rax
    jz      .out
    mov     rbx, rax
    mov     rdx, [rbx + OPTIONS.logs]
    test    rdx, rdx
    jz      .free
    mov     r8, [rbx + OPTIONS.name]
    test    r8, r8
    jz      .free
    mov     rcx, [rbx + OPTIONS.scratch]
    call    path_join
    mov     rcx, rax
    lea     rdx, [log_extension]
    call    chars_copy
    mov     rcx, [rbx + OPTIONS.scratch]
    lea     rdx, [rcx + PATH_BYTES]
    mov     r8, rsi
    mov     r9, rdi
    call    log_to
.free:
    mov     rcx, rbx
    call    memory_free
.out:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; log_to(path, scratch, template, arguments) - writes one line to a given log.
;   rcx path, rdx scratch space (LOG_SCRATCH bytes), r8 template, r9 its
;   arguments, none of which may point into that space
; The line starts with the time and this process's id; line breaks in the message
; become spaces, so one event stays one line. The time is the local one on
; Windows. A program without a C library cannot know the local time on Linux, so
; there and on macOS it is UTC, which a Z behind it says.
; -----------------------------------------------------------------------------
PROC log_to, 32, rbx, rsi, rdi, r12, r13, r14
    mov     r12, rdx                    ; scratch: the path to open, the .old path, the text
    mov     r13, r8
    mov     r14, r9
    mov     rdx, rcx
    mov     rcx, r12
    call    path_open_name
    test    rax, rax
    jz      .out
    mov     rbx, rax                    ; rbx: the path to open

    lea     rcx, [LOCAL(0)]             ; 16 bits each: year, month, weekday, day, hour, minute, second, ms
    call    calendar_time
    lea     rsi, [r12 + 2 * PATH_BYTES] ; rsi: the text
    mov     rcx, rsi
    movzx   edx, word [LOCAL(0)]
    mov     r8d, 4
    call    put_padded
    mov     byte [rax], '-'
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(2)]
    mov     r8d, 2
    call    put_padded
    mov     byte [rax], '-'
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(6)]
    mov     r8d, 2
    call    put_padded
    mov     byte [rax], ' '
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(8)]
    mov     r8d, 2
    call    put_padded
    mov     byte [rax], ':'
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(10)]
    mov     r8d, 2
    call    put_padded
    mov     byte [rax], ':'
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(12)]
    mov     r8d, 2
    call    put_padded
    mov     byte [rax], '.'
    lea     rcx, [rax + 1]
    movzx   edx, word [LOCAL(14)]
    mov     r8d, 3
    call    put_padded
%ifndef WINDOWS
    mov     byte [rax], 'Z'
    inc     rax
%endif
    mov     rdi, rax
    call    process_id
    mov     eax, eax
    mov     [LOCAL(16)], rax
    mov     rcx, rdi
    lea     rdx, [rdi + 64]
    lea     r8, [line_start]
    lea     r9, [LOCAL(16)]
    call    format
    mov     rdi, rax                    ; rdi: where the message starts
    mov     rcx, rax
    lea     rdx, [rsi + LOG_TEXT - 1]
    mov     r8, r13
    mov     r9, r14
    call    format
.clean:                                 ; from the message's start to its end in rax
    cmp     rdi, rax
    jae     .cleaned
    cmp     byte [rdi], ' '
    jae     .keep
    mov     byte [rdi], ' '
.keep:
    inc     rdi
    jmp     .clean
.cleaned:
    mov     byte [rdi], 10
    inc     rdi
    sub     rdi, rsi                    ; rdi: the line's length

    mov     rcx, rbx
    lea     rdx, [r12 + PATH_BYTES]
    mov     r8, rsi
    mov     r9, rdi
    call    log_append
.out:
    LEAVE_PROC
ENDPROC

; =============================================================================
; log.asm - the event log, the only place this program can report anything:
; stdout belongs to the protocol, and a windowless process has no console.
;
; It holds lifecycle events, never message contents (a predecessor wrote
; traffic from dozens of sessions into one file and reached 5.9 GB). Many
; processes write to the same file, so it is opened for every line, in append
; mode, which Windows makes atomic; past LOG_CAP it is renamed to .old, one
; generation kept. Every failure is swallowed: logging must never stop a call.
; =============================================================================
%define IN_LOG
%include "lazymcp.inc"

%define LOG_CAP     (256 * 1024)

TEXT line_start, " [%u] "

section .rodata
align 2
log_extension:  dw __utf16__('.log'), 0
old_extension:  dw __utf16__('.old'), 0

section .text

; -----------------------------------------------------------------------------
; log_event(template, arguments) - writes one line to this server's log,
; <log folder>\<name>.log. Safe on any thread; the lines of two threads never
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
    call    wide_copy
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
;   rcx wide path, rdx scratch space (LOG_SCRATCH bytes), r8 template, r9 its
;   arguments, none of which may point into that space
; The line starts with the local time and this process's id; line breaks in the
; message become spaces, so one event stays one line.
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

    lea     rcx, [LOCAL(0)]             ; SYSTEMTIME: year, month, weekday, day, hour, ...
    call    GetLocalTime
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
    mov     rdi, rax
    call    GetCurrentProcessId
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

    call    .open
    cmp     rax, -1
    jne     .opened
    mov     rcx, rbx                    ; the first line ever: its folder may be missing
    call    ensure_parent
    call    .open
    cmp     rax, -1
    je      .out
.opened:
    mov     r13, rax
    mov     qword [LOCAL(16)], 0
    mov     rcx, r13
    lea     rdx, [LOCAL(16)]
    call    GetFileSizeEx
    cmp     qword [LOCAL(16)], LOG_CAP
    jbe     .write
    mov     rcx, r13
    call    CloseHandle
    lea     rcx, [r12 + PATH_BYTES]
    mov     rdx, rbx
    call    wide_copy
    mov     rcx, rax
    lea     rdx, [old_extension]
    call    wide_copy
    mov     rcx, rbx                    ; another process may do the same right now: losing that
    lea     rdx, [r12 + PATH_BYTES]     ; race is harmless, one of the two renames wins
    mov     r8d, MOVEFILE_REPLACE_EXISTING
    call    MoveFileExW
    call    .open
    cmp     rax, -1
    je      .out
    mov     r13, rax
.write:
    mov     rcx, r13
    mov     rdx, rsi
    mov     r8d, edi
    lea     r9, [LOCAL(16)]
    mov     qword [ARG(5)], 0
    call    WriteFile
    mov     rcx, r13
    call    CloseHandle
.out:
    LEAVE_PROC

.open:                                  ; rax = the log at rbx, opened to append, or -1
    sub     rsp, 8 + 64                 ; the call pushed 8: this aligns the stack again
    mov     rcx, rbx
    mov     edx, FILE_APPEND_DATA
    mov     r8d, FILE_SHARE_ALL
    xor     r9d, r9d
    mov     qword [ARG(5)], OPEN_ALWAYS
    mov     qword [ARG(6)], FILE_ATTRIBUTE_NORMAL
    mov     qword [ARG(7)], 0
    call    CreateFileW
    add     rsp, 8 + 64
    ret
ENDPROC

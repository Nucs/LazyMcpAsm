; =============================================================================
; command.win.asm - Windows' command line: one string, which every program splits
; for itself. (On Linux and macOS a program is given its arguments one by one:
; command.unix.asm.)
; =============================================================================
%define IN_COMMAND
%include "lazymcp.inc"

section .text

; -----------------------------------------------------------------------------
; options_open() - parses this process's command line into memory of its own.
;   returns rax = OPTIONS*, which the caller frees with memory_free, or 0 when
;   there is no memory. A bad command line is not a failure here: .error then
;   holds a template for `format` and .culprit its argument.
; The arguments are split as the C runtime (and so .NET) splits them (arguments_split).
; -----------------------------------------------------------------------------
PROC options_open, 0, rbx, rsi, rdi, r12, r13
    xor     eax, eax
    xchg    [options_spare], rax        ; in one step: two threads must not both get it
    test    rax, rax
    jnz     .out
    call    GetCommandLineW
    mov     rsi, rax
    mov     rcx, rax
    call    chars_length
    mov     r12, rax
    ; Per character: at most half an argument, so 8 bytes of pointers, and 2 bytes
    ; of text plus half a terminator. 16 bytes cover it.
    mov     rcx, rax
    shl     rcx, 4
    add     rcx, OPTIONS_size + 128 + 2 * ROOM_FOLDER + SCRATCH_SIZE
    call    memory_new
    test    rax, rax
    jz      .out
    mov     rbx, rax
    lea     rax, [rbx + OPTIONS_size]
    mov     [rbx + OPTIONS.argv], rax
    lea     rax, [rax + r12 * 4 + 16]
    mov     [rbx + OPTIONS.ends], rax
    lea     rdi, [rax + r12 * 4 + 16]   ; the unquoted text goes behind both arrays
    lea     rax, [rdi + r12 * 4 + 16]
    and     rax, -16
    mov     r13, rax                    ; the default folders, then the scratch space
    lea     rcx, [rax + 2 * ROOM_FOLDER]
    mov     [rbx + OPTIONS.scratch], rcx

    ; The program's own name: quotes group, backslashes mean nothing.
    xor     ecx, ecx
.program:
    movzx   eax, word [rsi]
    test    eax, eax
    jz      .arguments
    add     rsi, 2
    cmp     eax, '"'
    jne     .program_character
    xor     ecx, 1
    jmp     .program
.program_character:
    test    ecx, ecx
    jnz     .program
    cmp     eax, ' '
    je      .arguments
    cmp     eax, 9
    jne     .program

.arguments:
    mov     rcx, rsi
    mov     rdx, [rbx + OPTIONS.argv]
    mov     r8, [rbx + OPTIONS.ends]
    mov     r9, rdi
    call    arguments_split
    mov     [rbx + OPTIONS.count], rax
    mov     rcx, rbx
    mov     rdx, r13
    call    options_read
.out:
    LEAVE_PROC
ENDPROC

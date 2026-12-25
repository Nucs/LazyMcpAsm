; =============================================================================
; command.unix.asm - the command line on Linux and macOS, where the system hands
; a program its arguments one by one. (command.win.asm has to split Windows' one
; string first.)
; =============================================================================
%define IN_COMMAND
%include "lazymcp.inc"

section .text

; -----------------------------------------------------------------------------
; options_open() - parses this process's command line into memory of its own.
;   returns rax = OPTIONS*, which the caller frees with memory_free, or 0 when
;   there is no memory. A bad command line is not a failure here: .error then
;   holds a template for `format` and .culprit its argument.
; -----------------------------------------------------------------------------
PROC options_open, 0
    xor     ecx, ecx
    mov     rax, [options_spare]
    mov     [options_spare], rcx
    test    rax, rax
    jnz     .out
    mov     ecx, OPTIONS_size + 2 * ROOM_FOLDER + SCRATCH_SIZE
    call    memory_new
    test    rax, rax
    jz      .out
    lea     rcx, [rax + OPTIONS_size + 2 * ROOM_FOLDER]
    mov     [rax + OPTIONS.scratch], rcx
    mov     rcx, [start_arguments]      ; the first one is this program's own name
    add     rcx, 8
    mov     [rax + OPTIONS.argv], rcx
    mov     rcx, [start_count]
    sub     rcx, 1
    jae     .counted
    xor     ecx, ecx                    ; started without even a name
.counted:
    mov     [rax + OPTIONS.count], rcx
    mov     rcx, rax
    lea     rdx, [rax + OPTIONS_size]
    call    options_read
.out:
    LEAVE_PROC
ENDPROC

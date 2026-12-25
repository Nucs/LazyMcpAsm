; =============================================================================
; options.asm - what the command line says.
;
;   lazymcp --name <id> [--idle-minutes N] [--cache-dir DIR] [--log-dir DIR]
;           [--on-backend-start EXE [--on-backend-start-args TEMPLATE]]
;           -- <command> [args...]
;
; Everything after `--` belongs to the server and is never read as an option.
; Nothing here is kept: whoever needs an option parses the line again
; (options_open in command.*.asm, which finds the arguments and comes here with
; them) and frees it, because a waiting proxy holds no memory. Only the program's
; start hands its own parse on to the first lookup (options_spare).
; =============================================================================
%define IN_OPTIONS
%include "lazymcp.inc"

TEXT option_end, "--"
TEXT option_name, "--name"
TEXT option_idle, "--idle-minutes"
TEXT option_cache, "--cache-dir"
TEXT option_logs, "--log-dir"
TEXT option_hook, "--on-backend-start"
TEXT option_hook_args, "--on-backend-start-args"

TEXT error_value, "option '%w' needs a value (or is unknown); put the backend command after '--'"
TEXT error_idle, "--idle-minutes must be a non-negative number, got '%w'"
TEXT error_hook, "--on-backend-start needs an absolute path, got '%w'"
TEXT error_unknown, "unknown option '%w'"
TEXT error_name, "--name is required and may only contain letters, digits, '.', '_' and '-'"
TEXT error_command, "missing backend command: append '-- <command> [args...]'"
TEXT error_hook_args, "--on-backend-start-args needs --on-backend-start"

%define DEFAULT_IDLE    (15 * 60000)    ; spans a burst of tool calls with thinking in between

section .bss
alignb 8
global options_spare
options_spare:  resq 1                  ; OPTIONS* that nobody uses: the next options_open takes it

section .text

; -----------------------------------------------------------------------------
; options_read(options, folders) - reads the options out of the arguments.
;   rcx OPTIONS* with .argv and .count set and the rest zero, rdx room for the
;   default folders: ROOM_FOLDER bytes each for the cache's and the logs'
;   returns rax = the OPTIONS*. A bad command line is not a failure here: .error
;   then holds a template for `format` and .culprit its argument
; -----------------------------------------------------------------------------
PROC options_read, 0, rbx, rsi, rdi, r12, r13, r14, r15
    mov     rbx, rcx
    mov     r13, rdx                    ; r13: where the default folders go
    mov     r12, [rbx + OPTIONS.count]  ; r12: the number of arguments
    mov     qword [rbx + OPTIONS.idle], DEFAULT_IDLE
    xor     r14d, r14d                  ; r14: the next argument
.option:
    cmp     r14, r12
    jae     .options_read
    mov     rax, [rbx + OPTIONS.argv]
    mov     rsi, [rax + r14 * 8]        ; rsi: the option
    mov     rcx, rsi
    lea     rdx, [option_end]
    call    chars_is
    test    eax, eax
    jnz     .separator
    lea     rcx, [error_value]
    lea     rax, [r14 + 1]
    cmp     rax, r12
    jae     .bad                        ; every option takes exactly one value
    mov     rax, [rbx + OPTIONS.argv]
    mov     rdi, [rax + r14 * 8 + 8]    ; rdi: its value
    add     r14, 2

    mov     rcx, rsi
    lea     rdx, [option_name]
    call    chars_is
    lea     r15, [rbx + OPTIONS.name]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_cache]
    call    chars_is
    lea     r15, [rbx + OPTIONS.cache]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_logs]
    call    chars_is
    lea     r15, [rbx + OPTIONS.logs]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_hook_args]
    call    chars_is
    lea     r15, [rbx + OPTIONS.hookArgs]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_hook]
    call    chars_is
    test    eax, eax
    jnz     .hook
    mov     rcx, rsi
    lea     rdx, [option_idle]
    call    chars_is
    lea     rcx, [error_unknown]
    test    eax, eax
    jz      .bad
    mov     rcx, rdi
    call    parse_minutes
    mov     [rbx + OPTIONS.idle], rax
    lea     rcx, [error_idle]
    mov     rsi, rdi
    test    rax, rax
    js      .bad
    jmp     .option
.text_option:
    mov     [r15], rdi
    jmp     .option
.hook:                                  ; absolute only: a bare name would be looked up on whatever
    mov     rcx, rdi                    ; PATH the client gave this process
    call    is_absolute
    lea     rcx, [error_hook]
    mov     rsi, rdi
    test    eax, eax
    jz      .bad
    mov     [rbx + OPTIONS.hook], rdi
    jmp     .option
.separator:
    inc     r14
.options_read:
    mov     [rbx + OPTIONS.first], r14
    mov     rcx, [rbx + OPTIONS.name]
    call    is_safe_name
    lea     rcx, [error_name]
    test    eax, eax
    jz      .bad
    lea     rcx, [error_command]
    cmp     r14, r12
    jae     .bad
    lea     rcx, [error_hook_args]
    cmp     qword [rbx + OPTIONS.hookArgs], 0
    je      .folders
    cmp     qword [rbx + OPTIONS.hook], 0
    je      .bad

.folders:                               ; what was not given comes from the user's profile
    cmp     qword [rbx + OPTIONS.cache], 0
    jne     .log_folder
    mov     rcx, r13
    mov     edx, FOLDER_CACHE
    call    default_folder
    test    eax, eax
    jz      .log_folder
    mov     [rbx + OPTIONS.cache], r13
.log_folder:
    cmp     qword [rbx + OPTIONS.logs], 0
    jne     .done
    lea     rcx, [r13 + ROOM_FOLDER]
    mov     edx, FOLDER_LOGS
    call    default_folder
    test    eax, eax
    jz      .done
    lea     rax, [r13 + ROOM_FOLDER]
    mov     [rbx + OPTIONS.logs], rax
    jmp     .done
.bad:                                   ; rcx: the template, rsi: the argument it names
    mov     [rbx + OPTIONS.error], rcx
    mov     [rbx + OPTIONS.culprit], rsi
.done:
    mov     rax, rbx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; arguments_split(text, pointers, ends, room) - splits a command line as the C
; runtime (and so .NET, on every system) splits it: spaces separate, quotes
; group, and backslashes mean something in front of a quote only.
;   rcx text of the system, terminated, rdx room for the address of each argument,
;   r8 room for as many addresses of where each one ends in the text, or 0, r9
;   room for the arguments themselves, terminated: as much as the text takes, and
;   one character more
;   returns rax = the number of arguments
; -----------------------------------------------------------------------------
PROC arguments_split, 0, rbx, rsi, rdi, r12, r13
    mov     rsi, rcx
    mov     rbx, rdx                    ; rbx: the addresses, r13: the ends
    mov     r13, r8
    mov     rdi, r9
    xor     r12d, r12d                  ; r12: arguments so far
.argument:
    movzx   eax, CHAR [rsi]
    cmp     eax, ' '
    je      .space
    cmp     eax, 9
    je      .space
    test    eax, eax
    jz      .split
    mov     [rbx + r12 * 8], rdi
    xor     edx, edx                    ; edx: inside quotes
.character:
    xor     r8d, r8d                    ; r8: backslashes in a row
.backslash:
    cmp     CHAR [rsi], '\'
    jne     .after_backslashes
    inc     r8
    add     rsi, CHAR_SIZE
    jmp     .backslash
.after_backslashes:
    mov     r9d, 1                      ; r9: the character after them is text
    cmp     CHAR [rsi], '"'
    jne     .write_backslashes
    test    r8d, 1
    jnz     .halve                      ; an odd one escapes the quote
    test    edx, edx
    jz      .toggle
    cmp     CHAR [rsi + CHAR_SIZE], '"'
    jne     .toggle
    add     rsi, CHAR_SIZE              ; "" inside quotes is one quote
    jmp     .halve
.toggle:
    xor     r9d, r9d
    xor     edx, 1
.halve:
    shr     r8, 1                       ; before a quote, two backslashes mean one
.write_backslashes:
    test    r8, r8                      ; none before nearly every character, and `rep` takes its time even
    jz      .after_them                 ;   for nothing
    mov     rcx, r8
    mov     eax, '\'
    rep STORE_CHAR
.after_them:
    movzx   eax, CHAR [rsi]
    test    eax, eax
    jz      .argument_end
    test    edx, edx
    jnz     .copy
    cmp     eax, ' '
    je      .argument_end
    cmp     eax, 9
    je      .argument_end
.copy:
    add     rsi, CHAR_SIZE
    test    r9d, r9d
    jz      .character
    STORE_CHAR
    jmp     .character
.argument_end:
    xor     eax, eax
    STORE_CHAR
    test    r13, r13
    jz      .counted
    mov     [r13 + r12 * 8], rsi
.counted:
    inc     r12
    jmp     .argument
.space:
    add     rsi, CHAR_SIZE
    jmp     .argument
.split:
    mov     rax, r12
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; is_safe_name - tells whether a server name may become part of a file name:
; 1 to 64 letters, digits, dots, underscores and hyphens.
;   rcx text of the system, or 0
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
is_safe_name:
    test    rcx, rcx
    jz      .no
    xor     edx, edx
.next:
    movzx   eax, CHAR [rcx + rdx * CHAR_SIZE]
    test    eax, eax
    jz      .end
    inc     edx
    cmp     edx, 64
    ja      .no
    cmp     eax, '.'
    je      .next
    cmp     eax, '-'
    je      .next
    cmp     eax, '_'
    je      .next
    lea     r8d, [rax - '0']
    cmp     r8d, 9
    jbe     .next
    or      eax, 0x20
    sub     eax, 'a'
    cmp     eax, 25
    jbe     .next
.no:
    xor     eax, eax
    ret
.end:
    test    edx, edx
    setnz   al
    movzx   eax, al
    ret

; -----------------------------------------------------------------------------
; parse_minutes(text) - reads a decimal number of minutes ("15", "2.5", "1e1").
;   rcx text of the system
;   returns rax = milliseconds, cut to whole ones, or -1 when it is not a
;   number or is negative. A value beyond 140 years counts as that.
; Digits after the 17th are ignored; they are far below a millisecond.
; -----------------------------------------------------------------------------
PROC parse_minutes, 0, rbx, rsi, rdi, r12
    mov     rsi, rcx
    xor     edi, edi                    ; the digits as a number
    xor     ebx, ebx                    ; its power of ten
    xor     r12d, r12d                  ; bit 0: negative, bit 1: a digit was seen
.space:
    movzx   eax, CHAR [rsi]
    cmp     eax, ' '
    je      .skip
    lea     ecx, [rax - 9]
    cmp     ecx, 4
    ja      .sign
.skip:
    add     rsi, CHAR_SIZE
    jmp     .space
.sign:
    cmp     eax, '+'
    je      .signed
    cmp     eax, '-'
    jne     .whole
    or      r12d, 1
.signed:
    add     rsi, CHAR_SIZE
.whole:
    xor     r8d, r8d                    ; r8: 1 after the decimal point
.digit:
    movzx   eax, CHAR [rsi]
    cmp     eax, '.'
    je      .point
    sub     eax, '0'
    cmp     eax, 9
    ja      .exponent
    add     rsi, CHAR_SIZE
    or      r12d, 2
    mov     rcx, 100000000000000000
    cmp     rdi, rcx
    jae     .full
    imul    rdi, rdi, 10
    add     rdi, rax
    sub     ebx, r8d
    jmp     .digit
.full:                                  ; no room for another digit: it only moves the point
    inc     ebx
    sub     ebx, r8d
    jmp     .digit
.point:
    test    r8d, r8d
    jnz     .bad                        ; a second one
    inc     r8d
    add     rsi, CHAR_SIZE
    jmp     .digit
.exponent:
    test    r12d, 2
    jz      .bad
    movzx   eax, CHAR [rsi]
    or      eax, 0x20
    cmp     eax, 'e'
    jne     .tail
    add     rsi, CHAR_SIZE
    xor     r8d, r8d                    ; r8: 1 for a negative exponent
    movzx   eax, CHAR [rsi]
    cmp     eax, '+'
    je      .exponent_signed
    cmp     eax, '-'
    jne     .exponent_digits
    inc     r8d
.exponent_signed:
    add     rsi, CHAR_SIZE
.exponent_digits:
    xor     ecx, ecx
    xor     r9d, r9d                    ; digits seen
.exponent_digit:
    movzx   eax, CHAR [rsi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .exponent_end
    add     rsi, CHAR_SIZE
    inc     r9d
    cmp     ecx, 1000
    jae     .exponent_digit             ; already far out of range either way
    imul    ecx, ecx, 10
    add     ecx, eax
    jmp     .exponent_digit
.exponent_end:
    test    r9d, r9d
    jz      .bad
    mov     eax, ecx
    neg     eax
    test    r8d, r8d
    cmovnz  ecx, eax
    add     ebx, ecx
.tail:
    movzx   eax, CHAR [rsi]
    add     rsi, CHAR_SIZE
    test    eax, eax
    jz      .number
    cmp     eax, ' '
    je      .tail
    sub     eax, 9
    cmp     eax, 4
    jbe     .tail
.bad:
    mov     rax, -1
    LEAVE_PROC
.number:
    test    rdi, rdi
    jz      .zero                       ; "-0" is zero, too
    test    r12d, 1
    jnz     .bad
    mov     eax, 60000
    mul     rdi                         ; rdx:rax milliseconds times the power of ten
    mov     rdi, rax
    mov     rsi, rdx
    mov     r8, (1 << 42)               ; the ceiling: 140 years
    mov     ecx, 10
.scale:
    test    ebx, ebx
    js      .down
    jz      .scaled
    test    rsi, rsi
    jnz     .ceiling
    cmp     rdi, r8
    jae     .ceiling
    imul    rdi, rdi, 10
    dec     ebx
    jmp     .scale
.down:
    mov     rax, rsi                    ; a 128-bit division by ten, in steps whose dividend fits 64 bits: the high
    xor     edx, edx                    ;   half, then the low one in two parts of 32 bits, each behind the
    div     rcx                         ;   remainder so far. ARM64 has no larger division
    mov     rsi, rax
    mov     r9, rdx
    shl     r9, 32
    mov     rax, rdi
    shr     rax, 32
    or      rax, r9
    xor     edx, edx
    div     rcx
    mov     r9, rdx
    shl     r9, 32
    mov     edx, edi
    or      r9, rdx
    mov     rdi, rax
    shl     rdi, 32
    mov     rax, r9
    xor     edx, edx
    div     rcx
    or      rdi, rax
    mov     rax, rdi
    or      rax, rsi
    jz      .zero
    inc     ebx
    jmp     .scale
.scaled:
    test    rsi, rsi
    jnz     .ceiling
    cmp     rdi, r8
    jae     .ceiling
    mov     rax, rdi
    LEAVE_PROC
.ceiling:
    mov     rax, r8
    LEAVE_PROC
.zero:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

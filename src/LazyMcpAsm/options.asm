; =============================================================================
; options.asm - the command line and paths.
;
;   lazymcp --name <id> [--idle-minutes N] [--cache-dir DIR] [--log-dir DIR]
;           [--on-backend-start EXE [--on-backend-start-args TEMPLATE]]
;           -- <command> [args...]
;
; Everything after `--` belongs to the server and is never read as an option.
; Nothing here is kept: whoever needs an option parses the line again
; (options_open) and frees it, because a waiting proxy holds no memory. Only the
; program's start hands its own parse on to the first lookup (options_spare).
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

section .rodata
align 2
variable_local:     dw __utf16__('LOCALAPPDATA'), 0
variable_profile:   dw __utf16__('USERPROFILE'), 0
folder_local:       dw __utf16__('\AppData\Local'), 0
folder_root:        dw __utf16__('\LazyMcp'), 0
folder_cache:       dw __utf16__('\cache'), 0
folder_logs:        dw __utf16__('\logs'), 0

%define DEFAULT_IDLE    (15 * 60000)    ; spans a burst of tool calls with thinking in between
%define ROOM_FOLDER     4096            ; bytes for one default folder

section .bss
alignb 8
global options_spare
options_spare:  resq 1                  ; OPTIONS* that nobody uses: the next options_open takes it

section .text

; -----------------------------------------------------------------------------
; options_open() - parses this process's command line into memory of its own.
;   returns rax = OPTIONS*, which the caller frees with memory_free, or 0 when
;   there is no memory. A bad command line is not a failure here: .error then
;   holds a template for `format` and .culprit its argument.
; The arguments are split as the C runtime (and so .NET) splits them.
; -----------------------------------------------------------------------------
PROC options_open, 0, rbx, rsi, rdi, r12, r13, r14, r15
    xor     eax, eax
    xchg    [options_spare], rax        ; in one step: two threads must not both get it
    test    rax, rax
    jnz     .out
    call    GetCommandLineW
    mov     rsi, rax
    mov     rcx, rax
    call    wide_length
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
    xor     r12d, r12d                  ; arguments so far
.argument:
    movzx   eax, word [rsi]
    cmp     eax, ' '
    je      .space
    cmp     eax, 9
    je      .space
    test    eax, eax
    jz      .split
    mov     rax, [rbx + OPTIONS.argv]
    mov     [rax + r12 * 8], rdi
    xor     edx, edx                    ; edx: inside quotes
.character:
    xor     r8d, r8d                    ; r8: backslashes in a row
.backslash:
    cmp     word [rsi], '\'
    jne     .after_backslashes
    inc     r8
    add     rsi, 2
    jmp     .backslash
.after_backslashes:
    mov     r9d, 1                      ; r9: the character after them is text
    cmp     word [rsi], '"'
    jne     .write_backslashes
    test    r8d, 1
    jnz     .halve                      ; an odd one escapes the quote
    test    edx, edx
    jz      .toggle
    cmp     word [rsi + 2], '"'
    jne     .toggle
    add     rsi, 2                      ; "" inside quotes is one quote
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
    rep stosw
.after_them:
    movzx   eax, word [rsi]
    test    eax, eax
    jz      .argument_end
    test    edx, edx
    jnz     .copy
    cmp     eax, ' '
    je      .argument_end
    cmp     eax, 9
    je      .argument_end
.copy:
    add     rsi, 2
    test    r9d, r9d
    jz      .character
    stosw
    jmp     .character
.argument_end:
    xor     eax, eax
    stosw
    mov     rax, [rbx + OPTIONS.ends]
    mov     [rax + r12 * 8], rsi
    inc     r12
    jmp     .argument
.space:
    add     rsi, 2
    jmp     .argument

.split:
    mov     [rbx + OPTIONS.count], r12
    mov     qword [rbx + OPTIONS.idle], DEFAULT_IDLE
    xor     r14d, r14d                  ; r14: the next argument
.option:
    cmp     r14, r12
    jae     .options_read
    mov     rax, [rbx + OPTIONS.argv]
    mov     rsi, [rax + r14 * 8]        ; rsi: the option
    mov     rcx, rsi
    lea     rdx, [option_end]
    call    wide_is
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
    call    wide_is
    lea     r15, [rbx + OPTIONS.name]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_cache]
    call    wide_is
    lea     r15, [rbx + OPTIONS.cache]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_logs]
    call    wide_is
    lea     r15, [rbx + OPTIONS.logs]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_hook_args]
    call    wide_is
    lea     r15, [rbx + OPTIONS.hookArgs]
    test    eax, eax
    jnz     .text_option
    mov     rcx, rsi
    lea     rdx, [option_hook]
    call    wide_is
    test    eax, eax
    jnz     .hook
    mov     rcx, rsi
    lea     rdx, [option_idle]
    call    wide_is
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
    call    default_root
    test    rax, rax
    jz      .log_folder
    mov     rcx, rax
    lea     rdx, [folder_cache]
    call    wide_copy
    mov     [rbx + OPTIONS.cache], r13
.log_folder:
    cmp     qword [rbx + OPTIONS.logs], 0
    jne     .done
    lea     rcx, [r13 + ROOM_FOLDER]
    call    default_root
    test    rax, rax
    jz      .done
    mov     rcx, rax
    lea     rdx, [folder_logs]
    call    wide_copy
    lea     rax, [r13 + ROOM_FOLDER]
    mov     [rbx + OPTIONS.logs], rax
    jmp     .done
.bad:                                   ; rcx: the template, rsi: the argument it names
    mov     [rbx + OPTIONS.error], rcx
    mov     [rbx + OPTIONS.culprit], rsi
.done:
    mov     rax, rbx
.out:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; is_absolute - tells whether a wide path is fully qualified (C:\x, \\server\x,
; \\?\x), as Path.IsPathFullyQualified does.
;   rcx wide path
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
is_absolute:
    movzx   eax, word [rcx]
    cmp     eax, '\'
    je      .rooted
    cmp     eax, '/'
    je      .rooted
    or      eax, 0x20
    sub     eax, 'a'
    cmp     eax, 25
    ja      .no
    cmp     word [rcx + 2], ':'
    jne     .no
    movzx   eax, word [rcx + 4]
    jmp     .separator
.rooted:
    movzx   eax, word [rcx + 2]
    cmp     eax, '?'
    je      .yes
.separator:
    cmp     eax, '\'
    je      .yes
    cmp     eax, '/'
    je      .yes
.no:
    xor     eax, eax
    ret
.yes:
    mov     eax, 1
    ret

; -----------------------------------------------------------------------------
; is_safe_name - tells whether a server name may become part of a file name:
; 1 to 64 letters, digits, dots, underscores and hyphens.
;   rcx wide text, or 0
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
is_safe_name:
    test    rcx, rcx
    jz      .no
    xor     edx, edx
.next:
    movzx   eax, word [rcx + rdx * 2]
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
; parse_minutes(wide) - reads a decimal number of minutes ("15", "2.5", "1e1").
;   rcx wide text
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
    movzx   eax, word [rsi]
    cmp     eax, ' '
    je      .skip
    lea     ecx, [rax - 9]
    cmp     ecx, 4
    ja      .sign
.skip:
    add     rsi, 2
    jmp     .space
.sign:
    cmp     eax, '+'
    je      .signed
    cmp     eax, '-'
    jne     .whole
    or      r12d, 1
.signed:
    add     rsi, 2
.whole:
    xor     r8d, r8d                    ; r8: 1 after the decimal point
.digit:
    movzx   eax, word [rsi]
    cmp     eax, '.'
    je      .point
    sub     eax, '0'
    cmp     eax, 9
    ja      .exponent
    add     rsi, 2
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
    add     rsi, 2
    jmp     .digit
.exponent:
    test    r12d, 2
    jz      .bad
    movzx   eax, word [rsi]
    or      eax, 0x20
    cmp     eax, 'e'
    jne     .tail
    add     rsi, 2
    xor     r8d, r8d                    ; r8: 1 for a negative exponent
    movzx   eax, word [rsi]
    cmp     eax, '+'
    je      .exponent_signed
    cmp     eax, '-'
    jne     .exponent_digits
    inc     r8d
.exponent_signed:
    add     rsi, 2
.exponent_digits:
    xor     ecx, ecx
    xor     r9d, r9d                    ; digits seen
.exponent_digit:
    movzx   eax, word [rsi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .exponent_end
    add     rsi, 2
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
    movzx   eax, word [rsi]
    add     rsi, 2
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
    mov     rax, rsi                    ; a 128-bit division by ten, in two halves
    xor     edx, edx
    div     rcx
    mov     rsi, rax
    mov     rax, rdi
    div     rcx
    mov     rdi, rax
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

; -----------------------------------------------------------------------------
; default_root(dst) - writes the folder lazymcp keeps its files under,
; %LOCALAPPDATA%\LazyMcp.
;   rcx dst (ROOM_FOLDER bytes)
;   returns rax = the address of its terminator, to append at, or 0 when the
;   environment names no profile; the proxy then works without cache and log.
; -----------------------------------------------------------------------------
PROC default_root, 0, rbx
    mov     rbx, rcx
    lea     rcx, [variable_local]
    mov     rdx, rbx
    mov     r8d, 1024
    call    GetEnvironmentVariableW
    test    eax, eax
    jz      .profile
    cmp     eax, 1024                   ; the size it would need: longer than any real profile
    jb      .found
.profile:
    lea     rcx, [variable_profile]
    mov     rdx, rbx
    mov     r8d, 1024
    call    GetEnvironmentVariableW
    test    eax, eax
    jz      .none
    cmp     eax, 1024
    jae     .none
    lea     rcx, [rbx + rax * 2]
    lea     rdx, [folder_local]
    call    wide_copy
    mov     rcx, rax
    jmp     .append
.found:
    lea     rcx, [rbx + rax * 2]
.append:
    lea     rdx, [folder_root]
    call    wide_copy
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; path_join(dst, folder, name) - puts a file name behind a folder.
;   rcx dst (room for both), rdx wide folder, r8 wide name
;   returns rax = the address of the terminator, to append an extension at
; -----------------------------------------------------------------------------
PROC path_join, 0, rbx, rsi
    mov     rbx, rcx
    mov     rsi, r8
    call    wide_copy
    cmp     rax, rbx
    je      .name
    movzx   ecx, word [rax - 2]
    cmp     ecx, '\'
    je      .name
    cmp     ecx, '/'
    je      .name
    cmp     ecx, ':'
    je      .name
    mov     dword [rax], '\'            ; a separator and a terminator
    add     rax, 2
.name:
    mov     rcx, rax
    mov     rdx, rsi
    call    wide_copy
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; full_path(path, dst) - makes a path absolute, as .NET's Path.GetFullPath does.
;   rcx wide path, rdx dst, room for PATH_CHARS characters
;   returns eax = the characters written; 0 when it is no path, PATH_CHARS or
;   more when even that room is too small. dst holds nothing of use then.
; Windows clears all the room it is told about before it writes. With 64 KB that
; is sixteen page faults for a path of eighty characters, so it is told about
; the first 640 bytes and only asked again for a longer path.
; -----------------------------------------------------------------------------
%define USUAL_PATH      320             ; characters

PROC full_path, 0, rbx, rsi
    mov     rbx, rcx
    mov     rsi, rdx
    mov     edx, USUAL_PATH
    mov     r8, rsi
    xor     r9d, r9d
    call    GetFullPathNameW
    cmp     eax, USUAL_PATH
    jb      .done
    mov     rcx, rbx
    mov     edx, PATH_CHARS
    mov     r8, rsi
    xor     r9d, r9d
    call    GetFullPathNameW
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; path_open_name(dst, path) - turns a path into one Windows opens whatever its
; length: absolute, and with the \\?\ prefix when it is long.
;   rcx dst (PATH_BYTES), rdx wide path
;   returns rax = the path to use (inside dst), or 0 when it is not a path
; -----------------------------------------------------------------------------
PROC path_open_name, 0, rbx
    mov     rbx, rcx
    mov     rcx, rdx
    lea     rdx, [rbx + 16]             ; room for the longest prefix in front
    call    full_path
    test    eax, eax
    jz      .done
    cmp     eax, PATH_CHARS
    jae     .none
    cmp     eax, 248                    ; CreateDirectoryW's limit, the lowest one
    lea     rax, [rbx + 16]
    jb      .done
    cmp     dword [rax], '\' | ('\' << 16)
    je      .network
    mov     rcx, '\' | ('\' << 16) | ('?' << 32) | ('\' << 48)
    lea     rax, [rbx + 8]
    mov     [rax], rcx                  ; \\?\C:\...
    jmp     .done
.network:
    movzx   ecx, word [rax + 4]
    cmp     ecx, '?'
    je      .done                       ; it has the prefix already
    cmp     ecx, '.'
    je      .done                       ; a device
    mov     rcx, '\' | ('\' << 16) | ('?' << 32) | ('\' << 48)
    lea     rax, [rbx + 4]
    mov     [rax], rcx                  ; \\?\UNC\server\...: replaces the first backslash
    mov     dword [rax + 8], 'U' | ('N' << 16)
    mov     word [rax + 12], 'C'
    jmp     .done
.none:
    xor     eax, eax
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ensure_parent(path) - creates the folders above a file that do not exist yet.
;   rcx wide path from path_open_name; it is changed for a moment and restored
; Failures show when the file is opened, so none is reported here.
; -----------------------------------------------------------------------------
PROC ensure_parent, 0, rbx, rsi
    mov     rbx, rcx
    lea     rsi, [rcx + 6]              ; past "C:\"
.next:
    movzx   eax, word [rsi]
    test    eax, eax
    jz      .done
    cmp     eax, '\'
    jne     .skip
    mov     word [rsi], 0
    mov     rcx, rbx
    xor     edx, edx
    call    CreateDirectoryW
    mov     word [rsi], '\'
.skip:
    add     rsi, 2
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

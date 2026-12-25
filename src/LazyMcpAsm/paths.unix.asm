; =============================================================================
; paths.unix.asm - paths on Linux and macOS: where lazymcp keeps its files, and
; how to say a path in full. (paths.win.asm does it for Windows.)
;
; The files go where each system's users look for such files. On Linux that is
; the XDG base directory specification:
;   cache   $XDG_CACHE_HOME/lazymcp, or ~/.cache/lazymcp
;   logs    $XDG_STATE_HOME/lazymcp, or ~/.local/state/lazymcp
; and on macOS ~/Library/Caches/LazyMcp and ~/Library/Logs/LazyMcp.
; =============================================================================
%define IN_PATHS
%include "lazymcp.inc"

%define HOME_LIMIT      2048                ; longest folder an environment variable may name

TEXT variable_home, "HOME"
%ifdef MACOS
TEXT folder_cache, "/Library/Caches/LazyMcp"
TEXT folder_logs, "/Library/Logs/LazyMcp"
%else
TEXT variable_cache, "XDG_CACHE_HOME"
TEXT variable_logs, "XDG_STATE_HOME"
TEXT folder_cache, "/.cache"
TEXT folder_logs, "/.local/state"
TEXT folder_own, "/lazymcp"
%endif

section .text

; -----------------------------------------------------------------------------
; environment_value(name) - looks a variable up in this process's environment.
;   rcx its name, terminated
;   returns rax = its value, terminated, or 0 when there is no such variable
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION environment_value, 1
    mov     r8, [start_environment]
.variable:
    mov     rax, [r8]
    add     r8, 8
    test    rax, rax
    jz      .done
    mov     rdx, rcx
.character:
    movzx   r9d, byte [rdx]
    test    r9d, r9d
    jz      .end
    cmp     [rax], r9b
    jne     .variable
    inc     rax
    inc     rdx
    jmp     .character
.end:
    cmp     byte [rax], '='
    jne     .variable
    inc     rax
.done:
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; is_absolute(path) - tells whether a path is a whole one.
;   rcx path
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION is_absolute, 1
    xor     eax, eax
    cmp     byte [rcx], '/'
    sete    al
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; default_folder(dst, which) - writes the folder that is used when the command
; line names none; see the head of this file.
;   rcx dst (ROOM_FOLDER bytes), edx FOLDER_CACHE or FOLDER_LOGS
;   returns eax = 1, or 0 when the environment names no home; the proxy then
;   works without cache or log
; -----------------------------------------------------------------------------
PROC default_folder, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     esi, edx
%ifndef MACOS
    lea     rcx, [variable_cache]
    lea     rax, [variable_logs]
    test    esi, esi
    cmovnz  rcx, rax
    call    .variable                   ; a relative path in it is to be ignored, says the specification
    test    rax, rax
    jnz     .own
%endif
    lea     rcx, [variable_home]
    call    .variable
    test    rax, rax
    jz      .done
    mov     rcx, rax
    lea     rdx, [folder_cache]
    lea     rax, [folder_logs]
    test    esi, esi
    cmovnz  rdx, rax
    call    chars_copy
.own:
%ifndef MACOS
    mov     rcx, rax
    lea     rdx, [folder_own]
    call    chars_copy
%endif
    mov     eax, 1
.done:
    LEAVE_PROC

.variable:                              ; copies the absolute path in the variable rcx to rbx, and answers where it
    sub     rsp, 8 + LOCALS             ;   ends; 0 when there is none
    call    environment_value
    test    rax, rax
    jz      .none
    cmp     byte [rax], '/'
    jne     .no
    mov     rdi, rax
    mov     rcx, rax
    call    chars_length
    cmp     rax, HOME_LIMIT
    ja      .no
    mov     rcx, rbx
    mov     rdx, rdi
    call    chars_copy
.none:
    add     rsp, 8 + LOCALS
    ret
.no:
    xor     eax, eax
    add     rsp, 8 + LOCALS
    ret
ENDPROC

; -----------------------------------------------------------------------------
; path_join(dst, folder, name) - puts a file name behind a folder.
;   rcx dst (PATH_BYTES), rdx folder, r8 name (at most 64 bytes)
;   returns rax = the address of the terminator, to append an extension at.
;   Footgun: a folder too long for a path is cut, so that the file is not found
;   and nothing is written past dst
; -----------------------------------------------------------------------------
PROC path_join, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, r8
    mov     rdi, rdx
    mov     rcx, rdx
    call    chars_length
    cmp     rax, PATH_CHARS - 96        ; what the name and its extensions may need
    jbe     .fits
    mov     eax, PATH_CHARS - 96
.fits:
    mov     rcx, rbx
    mov     rdx, rdi
    mov     r8, rax
    call    mem_copy
    cmp     rax, rbx
    je      .name
    cmp     byte [rax - 1], '/'
    je      .name
    mov     byte [rax], '/'
    inc     rax
.name:
    mov     rcx, rax
    mov     rdx, rsi
    call    chars_copy
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; full_path(path, dst) - makes a path absolute and takes every "." and ".." out
; of it, as .NET's Path.GetFullPath does: by the text alone, links not followed.
;   rcx path, rdx dst, room for PATH_CHARS bytes
;   returns eax = the bytes written; 0 when the current folder is gone,
;   PATH_CHARS when the path is too long. dst holds nothing of use then
; -----------------------------------------------------------------------------
PROC full_path, 0, rbx, rsi, rdi, r12
    mov     rsi, rcx                    ; rsi: what is left of the path
    mov     rbx, rdx                    ; rbx: the start of the result, rdi: its end so far
    mov     rdi, rdx
    cmp     byte [rcx], '/'
    je      .next
    mov     rcx, rdx
    mov     edx, PATH_CHARS
    call    sys_folder
    test    rax, rax
    jle     .none
    cmp     byte [rbx], '/'             ; a folder this process cannot reach any more is told as "(unreachable)/..."
    jne     .none
    mov     rcx, rbx
    call    chars_length
    lea     rdi, [rbx + rax]
    cmp     rax, 1
    ja      .next
    mov     rdi, rbx                    ; the root: each name brings its own slash
.next:
    cmp     byte [rsi], '/'
    jne     .segment
    inc     rsi
    jmp     .next
.segment:
    mov     r12, rsi
.length:
    movzx   eax, byte [r12]
    cmp     eax, '/'
    je      .measured
    test    eax, eax
    jz      .measured
    inc     r12
    jmp     .length
.measured:
    mov     r8, r12
    sub     r8, rsi                     ; r8: the length of the next name
    jz      .end
    cmp     byte [rsi], '.'
    jne     .append
    cmp     r8, 1
    je      .dropped
    cmp     r8, 2
    jne     .append
    cmp     byte [rsi + 1], '.'
    jne     .append
.up:                                    ; "..": the last name goes, too; above the root is the root
    cmp     rdi, rbx
    je      .dropped
    dec     rdi
    cmp     byte [rdi], '/'
    jne     .up
.dropped:
    mov     rsi, r12
    jmp     .next
.append:
    lea     rax, [rdi + r8 + 2]
    sub     rax, rbx
    cmp     rax, PATH_CHARS
    ja      .too_long
    mov     byte [rdi], '/'
    lea     rcx, [rdi + 1]
    mov     rdx, rsi
    call    mem_copy
    mov     rdi, rax
    jmp     .dropped
.end:
    cmp     rdi, rbx
    jne     .terminate
    mov     byte [rdi], '/'
    inc     rdi
.terminate:
    mov     byte [rdi], 0
    mov     rax, rdi
    sub     rax, rbx
    LEAVE_PROC
.too_long:
    mov     eax, PATH_CHARS
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; path_open_name(dst, path) - turns a path into one the system opens. Here every
; path is one; the function is Windows' (paths.win.asm).
;   rcx not used, rdx path
;   returns rax = the path to use
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION path_open_name, 2
    mov     rax, rdx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; ensure_parent(path) - creates the folders above a file that do not exist yet.
;   rcx path; it is changed for a moment and restored
; Failures show when the file is opened, so none is reported here.
; -----------------------------------------------------------------------------
PROC ensure_parent, 0, rbx, rsi
    mov     rbx, rcx
    mov     rsi, rcx
    cmp     byte [rsi], 0
    je      .done
.next:                                  ; from the second byte on: the root is there
    inc     rsi
    movzx   eax, byte [rsi]
    test    eax, eax
    jz      .done
    cmp     eax, '/'
    jne     .next
    mov     byte [rsi], 0
    mov     rcx, rbx
    mov     edx, PRIVATE_FOLDER
    call    sys_make_folder
    mov     byte [rsi], '/'
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; =============================================================================
; paths.win.asm - Windows' paths: where lazymcp keeps its files, what is a whole
; path, and how to open one that is longer than 260 characters.
; =============================================================================
%define IN_PATHS
%include "lazymcp.inc"

section .rodata
align 2
variable_local:     dw __utf16__('LOCALAPPDATA'), 0
variable_profile:   dw __utf16__('USERPROFILE'), 0
folder_local:       dw __utf16__('\AppData\Local'), 0
folder_root:        dw __utf16__('\LazyMcp'), 0
folder_cache:       dw __utf16__('\cache'), 0
folder_logs:        dw __utf16__('\logs'), 0

section .text

; -----------------------------------------------------------------------------
; is_absolute(path) - tells whether a path is fully qualified (C:\x, \\server\x,
; \\?\x), as Path.IsPathFullyQualified does.
;   rcx wide path
;   returns eax = 1 or 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION is_absolute, 1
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
    RETURN
.yes:
    mov     eax, 1
    RETURN
ENDFUNCTION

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
    call    chars_copy
    mov     rcx, rax
    jmp     .append
.found:
    lea     rcx, [rbx + rax * 2]
.append:
    lea     rdx, [folder_root]
    call    chars_copy
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; default_folder(dst, which) - writes the folder that is used when the command
; line names none: <default_root>\cache or \logs.
;   rcx dst (ROOM_FOLDER bytes), edx FOLDER_CACHE or FOLDER_LOGS
;   returns eax = 1, or 0 when the environment names no profile
; -----------------------------------------------------------------------------
PROC default_folder, 0, rbx
    mov     ebx, edx
    call    default_root
    test    rax, rax
    jz      .none
    mov     rcx, rax
    lea     rdx, [folder_cache]
    lea     rax, [folder_logs]
    test    ebx, ebx
    cmovnz  rdx, rax
    call    chars_copy
    mov     eax, 1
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
    call    chars_copy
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
    call    chars_copy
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

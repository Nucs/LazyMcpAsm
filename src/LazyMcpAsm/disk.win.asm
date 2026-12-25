; =============================================================================
; disk.win.asm - what the cache asks of the disk on Windows: which files a server
; consists of, reading and replacing the cache file, and appending to the log.
; (disk.unix.asm does it for Linux and macOS.)
; =============================================================================
%define IN_DISK
%include "lazymcp.inc"

%define TICKS_1601      504911232000000000  ; .NET's ticks at the start of Windows' file times
%define PACKAGE_DEPTH   8                   ; folders searched upwards for a package.json
%define FILE_LIMIT      (64 << 20)          ; a cache file beyond 64 MB is not one of ours

; FACTS: what a fingerprint wants to know about a file.
struc FACTS
    .size:          resq 1
    .written:       resq 1                  ; a Windows file time
endstruc

; FILE_STAT_INFORMATION, the answer of NtQueryInformationByName
struc FILE_STAT
                    resq 3                  ; the file's id, creation and last access
    .written:       resq 1
                    resq 2                  ; last change, allocated bytes
    .size:          resq 1
    .attributes:    resd 1
                    resd 3                  ; reparse tag, links, access
endstruc
%define FILE_STAT_INFORMATION   68

; WIN32_FILE_ATTRIBUTE_DATA, the answer of GetFileAttributesExW
struc FILE_DATA
    .attributes:    resd 1
    .created:       resq 1
    .accessed:      resq 1
    .written:       resq 1
    .sizeHigh:      resd 1
    .sizeLow:       resd 1
endstruc

%define FILE_STANDARD_INFORMATION 5         ; what to ask NtQueryInformationFile for

TEXT stamp_file, "file|"
TEXT stamp_package, "package|"
TEXT stamp_end, "|%u|%u", 10
TEXT temporary_name, ".%u.tmp"
TEXT name_by_name, "NtQueryInformationByName"

section .rodata
align 2
package_file:       dw __utf16__('\package.json'), 0
%define PACKAGE_CHARS 13
cache_extension:    dw __utf16__('.cache.json'), 0
old_extension:      dw __utf16__('.old'), 0

section .bss
alignb 8
by_name:            resq 1                  ; NtQueryInformationByName; 0 before it is looked up, 1 without one

section .text

; -----------------------------------------------------------------------------
; hash_chars(sha, options, text, count) - adds wide text to a hash, as UTF-8.
;   rcx SHA*, rdx OPTIONS* (uses the third part of its scratch space),
;   r8 wide text, r9 characters (at most PATH_CHARS)
; -----------------------------------------------------------------------------
%define SHORT_TEXT      320                 ; characters of a text that is converted on the stack: every
                                            ; usual path, and no page is touched for it

PROC hash_chars, 3 * SHORT_TEXT, rbx, rsi
    mov     rbx, rcx
    lea     rsi, [LOCAL(0)]
    cmp     r9, SHORT_TEXT
    jbe     .convert
    mov     rsi, [rdx + OPTIONS.scratch]
    add     rsi, 2 * PATH_BYTES
.convert:
    mov     rcx, rsi
    mov     rdx, r8
    mov     r8, r9
    call    put_utf8
    mov     rcx, rbx
    mov     rdx, rsi
    mov     r8, rax
    sub     r8, rsi
    call    sha256_add
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; hash_file(sha, options, candidate) - adds the identity of a file, and of the
; nearest package.json above it, when a part of the command line names one.
;   rcx SHA*, rdx OPTIONS*, r8 wide text that may or may not be a path
; -----------------------------------------------------------------------------
PROC hash_file, FACTS_size, rbx, rsi, rdi, r12, r13, r14
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    cmp     word [rsi], '-'
    je      .done                       ; a flag: checking it would only cost a disk access
    mov     rax, rsi
.character:                             ; no path has these; "a|b" must not reach the disk
    movzx   ecx, word [rax]
    add     rax, 2
    cmp     ecx, '|'
    je      .done
    cmp     ecx, ' '
    jae     .character
    test    ecx, ecx
    jnz     .done

    mov     rdi, [r12 + OPTIONS.scratch] ; rdi: the full path, as .NET's FullName writes it,
    add     rdi, 8                      ;   with the room in front of it that is_file asks for
    mov     rcx, rsi
    mov     rdx, rdi
    call    full_path
    test    eax, eax
    jz      .done
    cmp     eax, PATH_CHARS - 16        ; room to put \package.json behind a folder
    jae     .done
    mov     rax, rdi
.tilde:                                 ; PROGRA~1: .NET spells short names out
    movzx   ecx, word [rax]
    add     rax, 2
    cmp     ecx, '~'
    je      .long_name
    test    ecx, ecx
    jnz     .tilde
    jmp     .full
.long_name:
    mov     rcx, rdi
    mov     rdx, rdi
    mov     r8d, PATH_CHARS - 16
    call    GetLongPathNameW            ; leaves the path alone when it fails
.full:
    mov     rcx, rdi
    call    chars_length
    mov     r13, rax                    ; r13: its length
    cmp     word [rdi + r13 * 2 - 2], '\'
    je      .done                       ; a folder, whatever the disk says
    mov     rcx, r12
    mov     rdx, rdi
    mov     r8, r13
    lea     r9, [LOCAL(0)]
    call    is_file
    test    eax, eax
    jz      .done
    lea     r9, [stamp_file]
    mov     eax, stamp_file_length
    call    .stamp

    ; Upwards: the file's folder, then each one above it, the root included.
    lea     rsi, [rdi + 4]              ; rsi: the root's separator, C:\ here
    cmp     word [rdi], '\'
    jne     .last_separator
    mov     ecx, 4                      ; \\server\share\: the fourth separator
    lea     rsi, [rdi - 2]
.root:
    add     rsi, 2
    movzx   eax, word [rsi]
    test    eax, eax
    jz      .last_separator
    cmp     eax, '\'
    jne     .root
    dec     ecx
    jnz     .root
.last_separator:
    lea     r14, [rdi + r13 * 2]
.back:
    sub     r14, 2
    cmp     r14, rdi
    jbe     .done
    cmp     word [r14], '\'
    jne     .back
    mov     r13d, PACKAGE_DEPTH
.folder:
    mov     rcx, r14
    lea     rdx, [package_file]
    call    chars_copy                   ; over the name: the folder's part of the path stays
    sub     rax, rdi
    shr     rax, 1
    mov     r8, rax
    mov     rcx, r12
    mov     rdx, rdi
    lea     r9, [LOCAL(0)]
    call    is_file
    test    eax, eax
    jnz     .package
    dec     r13d
    jz      .done
.up:
    cmp     r14, rsi
    jbe     .done
    sub     r14, 2
    cmp     word [r14], '\'
    jne     .up
    jmp     .folder
.package:
    mov     r13, r14
    sub     r13, rdi
    shr     r13, 1
    add     r13, PACKAGE_CHARS
    lea     r9, [stamp_package]
    mov     eax, stamp_package_length
    call    .stamp
.done:
    LEAVE_PROC

.stamp:                                 ; r9, eax: "file|" or "package|"; path rdi, length r13
    sub     rsp, 8 + LOCALS + 80        ; a call area of its own, below the function's frame
    %define STAMP_FACTS(field) rsp + 8 + LOCALS + 80 + 8 + LOCALS + FACTS. %+ field
    mov     rcx, rbx
    mov     rdx, r9
    mov     r8d, eax
    call    sha256_add
    mov     rcx, rbx
    mov     rdx, r12
    mov     r8, rdi
    mov     r9, r13
    call    hash_chars
    mov     rax, [STAMP_FACTS(size)]
    mov     [rsp + LOCALS], rax
    mov     rax, TICKS_1601
    add     rax, [STAMP_FACTS(written)]
    mov     [rsp + LOCALS + 8], rax
    lea     rcx, [rsp + LOCALS + 16]
    lea     rdx, [rsp + LOCALS + 80]
    lea     r8, [stamp_end]
    lea     r9, [rsp + LOCALS]
    call    format
    mov     rcx, rbx
    lea     rdx, [rsp + LOCALS + 16]
    mov     r8, rax
    sub     r8, rdx
    call    sha256_add
    add     rsp, 8 + LOCALS + 80
    ret
ENDPROC

; -----------------------------------------------------------------------------
; is_file(options, path, length, facts) - asks the disk about a file.
;   rcx OPTIONS* (may use the second part of its scratch space), rdx full wide
;   path with 8 bytes in front of it that may be overwritten, r8 its length in
;   characters, r9 FACTS* to fill
;   returns eax = 1 when it exists and is no folder, else 0
; A fingerprint asks seven times or so, and that was most of a session's start:
; GetFileAttributesExW opens and closes the file behind the scenes, through
; every file system filter. NtQueryInformationByName (Windows 10 1709) answers
; from the file system in a third to a fifth of the time. Whenever it gives
; anything but an answer or "no such file" (an older Windows, a file system
; that does not know the question, a network path, a link), the documented way
; decides, so the two never disagree.
; -----------------------------------------------------------------------------
%define F_NAME          0
%define F_STATUS        (F_NAME + NT_NAME_SIZE)
%define F_ANSWER        (F_STATUS + 16)
%define FILE_ATTRIBUTE_REPARSE_POINT 0x400

PROC is_file, F_ANSWER + FILE_STAT_size, rbx, rsi, rdi, r12
    mov     rbx, r9
    mov     rsi, rdx
    mov     rdi, rcx
    mov     rcx, rdx
    mov     rdx, r8
    lea     r8, [LOCAL(F_NAME)]
    call    nt_name
    mov     r12, rax
    test    rax, rax
    jz      .documented
    lea     rcx, [by_name]
    lea     rdx, [name_by_name]
    call    ntdll_function
    cmp     rax, 1
    je      .documented
    mov     rcx, r12
    lea     rdx, [LOCAL(F_STATUS)]
    lea     r8, [LOCAL(F_ANSWER)]
    mov     r9d, FILE_STAT_size
    mov     qword [ARG(5)], FILE_STAT_INFORMATION
    CALL_ADDRESS rax, 5
    test    eax, eax
    jz      .answered
    cmp     eax, STATUS_NAME_NOT_FOUND
    je      .no
    cmp     eax, STATUS_PATH_NOT_FOUND
    je      .no
.documented:
    mov     rcx, [rdi + OPTIONS.scratch]
    add     rcx, PATH_BYTES
    mov     rdx, rsi
    call    path_open_name
    test    rax, rax
    jz      .no
    mov     rcx, rax
    xor     edx, edx
    lea     r8, [LOCAL(F_ANSWER)]
    call    GetFileAttributesExW
    test    eax, eax
    jz      .no
    test    dword [LOCAL(F_ANSWER + FILE_DATA.attributes)], FILE_ATTRIBUTE_DIRECTORY
    jnz     .no
    mov     eax, [LOCAL(F_ANSWER + FILE_DATA.sizeHigh)]
    shl     rax, 32
    mov     ecx, [LOCAL(F_ANSWER + FILE_DATA.sizeLow)]
    or      rax, rcx
    mov     rcx, [LOCAL(F_ANSWER + FILE_DATA.written)]
.yes:
    mov     [rbx + FACTS.size], rax
    mov     [rbx + FACTS.written], rcx
    mov     eax, 1
    LEAVE_PROC
.answered:
    mov     edx, [LOCAL(F_ANSWER + FILE_STAT.attributes)]
    test    edx, FILE_ATTRIBUTE_REPARSE_POINT
    jnz     .documented
    test    edx, FILE_ATTRIBUTE_DIRECTORY
    jnz     .no
    mov     rax, [LOCAL(F_ANSWER + FILE_STAT.size)]
    mov     rcx, [LOCAL(F_ANSWER + FILE_STAT.written)]
    jmp     .yes
.no:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; ---- Looking answers up ---------------------------------------------------------

; -----------------------------------------------------------------------------
; cache_path(options) - the cache file of this server.
;   rcx OPTIONS* (uses the first two parts of its scratch space)
;   returns rax = the path to open, or 0 when there is no cache folder
; -----------------------------------------------------------------------------
PROC cache_path, 0, rbx
    mov     rbx, [rcx + OPTIONS.scratch]
    mov     r8, [rcx + OPTIONS.name]
    mov     rdx, [rcx + OPTIONS.cache]
    xor     eax, eax
    test    rdx, rdx
    jz      .done
    mov     rcx, rbx
    call    path_join
    mov     rcx, rax
    lea     rdx, [cache_extension]
    call    chars_copy
    lea     rcx, [rbx + PATH_BYTES]
    mov     rdx, rbx
    call    path_open_name
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; file_read(path, room, file) - reads a whole file. It is shared for everything
; while it is open, so another proxy can replace it at any time.
;   rcx wide path from path_open_name, edx free bytes the caller wants in front
;   of the file's bytes, r8 address for the handle of the file, which the caller
;   then closes with NtClose when it has the time, or 0 to have it closed here
;   returns rax = memory (freed with memory_free) that holds the bytes behind
;   that room, with 16 free bytes after them, and rdx = their number; or rax = 0
;   and edx = the reason: 0 when there is no such file, ERROR_HANDLE_EOF when it
;   is there without a byte (what a power cut leaves), else a Windows error code.
;   No handle is left then.
; -----------------------------------------------------------------------------
%define FR_STATUS       0               ; IO_STATUS_BLOCK
%define FR_FACTS        16              ; FILE_STANDARD_INFORMATION: 24 bytes, the file's size in the second eight
%define FR_REASON       40              ; why nothing was read, should it come to that

PROC file_read, 48, rbx, rsi, rdi, r12, r13, r14
    mov     r12, rcx                    ; r12: the path, later the size
    mov     r13d, edx                   ; r13: the room in front
    mov     r14, r8                     ; r14: where the handle goes
    call    chars_length
    mov     rcx, r12
    mov     rdx, rax
    call    nt_open
    mov     rbx, rax                    ; rbx: the file
    test    rax, rax
    jnz     .open
    cmp     edx, STATUS_NAME_NOT_FOUND
    je      .missing
    cmp     edx, STATUS_PATH_NOT_FOUND
    je      .missing
    mov     rcx, r12
    mov     edx, GENERIC_READ
    mov     r8d, FILE_SHARE_ALL
    xor     r9d, r9d
    mov     qword [ARG(5)], OPEN_EXISTING
    mov     qword [ARG(6)], FILE_ATTRIBUTE_NORMAL
    mov     qword [ARG(7)], 0
    call    CreateFileW
    mov     rbx, rax
    cmp     rax, -1
    je      .no_file
.open:
    xor     edi, edi                    ; rdi: the memory
    xor     esi, esi                    ; rsi: bytes read
    mov     qword [LOCAL(FR_FACTS + 8)], 0
    mov     rcx, rbx
    lea     rdx, [LOCAL(FR_STATUS)]
    lea     r8, [LOCAL(FR_FACTS)]
    mov     r9d, 24
    mov     qword [ARG(5)], FILE_STANDARD_INFORMATION
    call    NtQueryInformationFile
    mov     qword [LOCAL(FR_REASON)], ERROR_HANDLE_EOF
    mov     r12, [LOCAL(FR_FACTS + 8)]
    test    r12, r12
    jz      .close
    mov     qword [LOCAL(FR_REASON)], ERROR_FILE_TOO_LARGE
    cmp     r12, FILE_LIMIT
    ja      .close
    lea     rcx, [r12 + r13 + 16]
    call    memory_new
    mov     qword [LOCAL(FR_REASON)], ERROR_NOT_ENOUGH_MEMORY
    mov     rdi, rax
    test    rax, rax
    jz      .close
    mov     qword [LOCAL(FR_REASON)], ERROR_HANDLE_EOF
.next:
    mov     rcx, rbx
    lea     rdx, [rdi + r13]
    add     rdx, rsi
    mov     r8, r12
    sub     r8, rsi
    jz      .read
    xor     r9d, r9d
    lea     rax, [NtReadFile]
    call    nt_transfer
    add     rsi, rdx
    test    eax, eax
    jnz     .failed
    test    rdx, rdx
    jnz     .next
.failed:                                ; it became shorter meanwhile, or cannot be read to its end: what is
    test    rsi, rsi                    ;   there says for itself whether it is a document
    jnz     .read
    test    eax, eax
    jz      .close
    mov     ecx, eax
    call    RtlNtStatusToDosError
    mov     [LOCAL(FR_REASON)], rax
.close:
    mov     rcx, rbx
    call    NtClose
    mov     rcx, rdi                    ; 0 when it did not come so far
    call    memory_free
    mov     edx, [LOCAL(FR_REASON)]
    xor     eax, eax
    LEAVE_PROC
.read:
    test    r14, r14
    jz      .close_now
    mov     [r14], rbx
    jmp     .done
.close_now:
    mov     rcx, rbx
    call    NtClose
.done:
    mov     rax, rdi
    mov     rdx, rsi
    LEAVE_PROC
.no_file:                               ; the documented way decides, and has a reason to give
    call    GetLastError
    mov     edx, eax
    cmp     eax, ERROR_FILE_NOT_FOUND
    je      .missing
    cmp     eax, ERROR_PATH_NOT_FOUND
    je      .missing
    xor     eax, eax
    LEAVE_PROC
.missing:
    xor     eax, eax
    xor     edx, edx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; cache_store(room, path, bytes, length) - replaces the cache file in one step:
; written next to it and renamed over it, so that a reader sees the old file or
; the new one, never half of one.
;   rcx PATH_BYTES of room for the name of the new file, rdx wide path from
;   cache_path, r8 bytes, r9 their number
;   returns eax = 0, or a Win32 error code; nothing is left behind then
; -----------------------------------------------------------------------------
PROC cache_store, 40, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rdi, r9
    call    chars_copy
    mov     r13, rax
    call    GetCurrentProcessId
    mov     eax, eax
    mov     [LOCAL(0)], rax
    lea     rcx, [LOCAL(8)]
    lea     rdx, [LOCAL(32)]
    lea     r8, [temporary_name]
    lea     r9, [LOCAL(0)]
    call    format
    mov     rcx, r13
    lea     rdx, [LOCAL(8)]
    mov     r8, rax
    sub     r8, rdx
    call    widen
    mov     rcx, rbx
    mov     rdx, rsi
    mov     r8, rdi
    call    file_write
    test    eax, eax
    jz      .failed
    mov     rcx, rbx
    mov     rdx, r12
    mov     r8d, MOVEFILE_REPLACE_EXISTING
    call    MoveFileExW
    test    eax, eax
    jz      .failed
    xor     eax, eax
    LEAVE_PROC
.failed:
    call    GetLastError
    mov     esi, eax
    mov     rcx, rbx
    call    DeleteFileW
    mov     eax, esi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; file_write(path, bytes, length) - writes a whole new file, with the folders
; above it when they are missing.
;   rcx wide path from path_open_name, rdx bytes, r8 their number
;   returns eax = 1, or 0 with the reason in GetLastError
; -----------------------------------------------------------------------------
PROC file_write, 8, rbx, rsi, rdi, r12
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rdi, r8
    call    ensure_parent
    mov     rcx, rbx
    mov     edx, GENERIC_WRITE
    xor     r8d, r8d                    ; nobody else has business with a half-written file
    xor     r9d, r9d
    mov     qword [ARG(5)], CREATE_ALWAYS
    mov     qword [ARG(6)], FILE_ATTRIBUTE_NORMAL
    mov     qword [ARG(7)], 0
    call    CreateFileW
    cmp     rax, -1
    je      .failed
    mov     rbx, rax
    mov     rcx, rax
    mov     rdx, rsi
    mov     r8d, edi
    lea     r9, [LOCAL(0)]
    mov     qword [ARG(5)], 0
    call    WriteFile
    mov     r12d, eax
    mov     rcx, rbx
    call    CloseHandle
    mov     eax, r12d
    LEAVE_PROC
.failed:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; log_append(path, room, bytes, length) - appends one line to a log, in one write
; that no other process's can be mixed into. Creates the folders above the file
; when they are missing, and renames a file that has grown past LOG_CAP to .old
; first. Every failure is swallowed: logging must never stop a call.
;   rcx wide path from path_open_name, rdx PATH_BYTES of room, r8 bytes, r9 their
;   number
; -----------------------------------------------------------------------------
PROC log_append, 8, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rdi, r9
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
    mov     qword [LOCAL(0)], 0
    mov     rcx, r13
    lea     rdx, [LOCAL(0)]
    call    GetFileSizeEx
    cmp     qword [LOCAL(0)], LOG_CAP
    jbe     .write
    mov     rcx, r13
    call    CloseHandle
    mov     rcx, r12
    mov     rdx, rbx
    call    chars_copy
    mov     rcx, rax
    lea     rdx, [old_extension]
    call    chars_copy
    mov     rcx, rbx                    ; another process may do the same right now: losing that
    mov     rdx, r12                    ; race is harmless, one of the two renames wins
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
    lea     r9, [LOCAL(0)]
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

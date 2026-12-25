; =============================================================================
; disk.unix.asm - what the cache asks of the disk on Linux and macOS: which files
; a server consists of, reading and replacing the cache file, and appending to
; the log. (disk.win.asm does it for Windows.)
; =============================================================================
%define IN_DISK
%include "lazymcp.inc"

%define TICKS_1970      621355968000000000  ; .NET's ticks at the start of these systems' file times
%define PACKAGE_DEPTH   8                   ; folders searched upwards for a package.json
%define FILE_LIMIT      (64 << 20)          ; a cache file beyond 64 MB is not one of ours

; FACTS: what a fingerprint wants to know about a file.
struc FACTS
    .size:          resq 1
    .written:       resq 1                  ; as .NET's ticks, 100 nanoseconds each
endstruc

TEXT stamp_file, "file|"
TEXT stamp_package, "package|"
TEXT stamp_end, "|%u|%u", 10
TEXT package_file, "/package.json"
TEXT cache_extension, ".cache.json"
TEXT old_extension, ".old"
TEXT temporary_name, "%w.%u.tmp"

section .text

; ---- The fingerprint -----------------------------------------------------------------

; -----------------------------------------------------------------------------
; hash_chars(sha, options, text, count) - adds text of the system to a hash.
;   rcx SHA*, rdx not used, r8 text, r9 bytes
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION hash_chars, 4
    mov     rdx, r8
    mov     r8, r9
    jmp     sha256_add
ENDFUNCTION

; -----------------------------------------------------------------------------
; hash_file(sha, options, candidate) - adds the identity of a file, and of the
; package.json that owns it, when a part of the command line names one.
;   rcx SHA*, rdx OPTIONS* (uses the first two parts of its scratch space),
;   r8 text of the system that may or may not be a path
; npm puts a link to a package's program on PATH, so the package is looked for
; from where the file really is, not from where its link is.
; -----------------------------------------------------------------------------
PROC hash_file, FACTS_size, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     rdi, [rdx + OPTIONS.scratch] ; rdi: the full path
    lea     rsi, [rdi + PATH_BYTES]     ; rsi: the real one
    movzx   eax, byte [r8]
    test    eax, eax
    jz      .done
    cmp     eax, '-'
    je      .done                       ; a flag: checking it would only cost a disk access
    mov     r12, r8
    mov     rcx, r8
    call    chars_length
    cmp     byte [r12 + rax - 1], '/'
    je      .done                       ; a folder, whatever the disk says
    mov     rcx, r12
    mov     rdx, rdi
    call    full_path
    test    eax, eax
    jz      .done
    cmp     eax, PATH_CHARS - 16        ; room to put /package.json behind a folder
    jae     .done
    mov     r13d, eax                   ; r13: its length
    mov     rcx, rdi
    lea     rdx, [LOCAL(0)]
    call    is_file
    test    eax, eax
    jz      .done
    lea     rdx, [stamp_file]
    mov     r8d, stamp_file_length
    mov     r9, rdi
    call    .stamp

    mov     rcx, rdi
    mov     rdx, rsi
    call    sys_real_path
    test    rax, rax
    jz      .as_given
    cmp     rax, PATH_CHARS - 16
    jb      .search
.as_given:
    mov     rcx, rsi
    mov     rdx, rdi
    mov     r8d, r13d
    call    mem_copy
    mov     eax, r13d
.search:                                ; upwards: the file's folder, then each one above it, the root included
    lea     r13, [rsi + rax]
    mov     r12d, PACKAGE_DEPTH
.up:
    cmp     r13, rsi
    jbe     .done
    dec     r13
    cmp     byte [r13], '/'
    jne     .up
    mov     rcx, r13
    lea     rdx, [package_file]
    call    chars_copy                  ; over the name: the folder's part of the path stays
    mov     rcx, rsi
    lea     rdx, [LOCAL(0)]
    call    is_file
    test    eax, eax
    jnz     .package
    dec     r12d
    jnz     .up
    jmp     .done
.package:
    sub     r13, rsi
    add     r13, package_file_length
    lea     rdx, [stamp_package]
    mov     r8d, stamp_package_length
    mov     r9, rsi
    call    .stamp
.done:
    LEAVE_PROC

.stamp:                                 ; rdx, r8: "file|" or "package|"; the path at r9, its length in r13
    sub     rsp, 8 + LOCALS + 80        ; a call area of its own, below the function's frame
    mov     [rsp + LOCALS + 72], r9
    mov     rcx, rbx
    call    sha256_add
    mov     rcx, rbx
    mov     rdx, [rsp + LOCALS + 72]
    mov     r8, r13
    call    sha256_add
    lea     rcx, [rsp + LOCALS]
    lea     rdx, [rsp + LOCALS + 64]
    lea     r8, [stamp_end]
    lea     r9, [rsp + 8 + LOCALS + 80 + 8 + LOCALS] ; the function's FACTS
    call    format
    mov     rcx, rbx
    lea     rdx, [rsp + LOCALS]
    mov     r8, rax
    sub     r8, rdx
    call    sha256_add
    add     rsp, 8 + LOCALS + 80
    ret
ENDPROC

; -----------------------------------------------------------------------------
; is_file(path, facts) - asks the disk about a file.
;   rcx path, rdx FACTS* to fill
;   returns eax = 1 when it is an ordinary file, at the end of a link, too; else 0
; -----------------------------------------------------------------------------
PROC is_file, STAT_BYTES, rbx
    mov     rbx, rdx
    lea     rdx, [LOCAL(0)]
    call    sys_stat
    test    rax, rax
    js      .no
    movzx   eax, word [LOCAL(STAT_MODE)]
    and     eax, S_IFMT
    cmp     eax, S_IFREG
    jne     .no
    mov     rax, [LOCAL(STAT_SIZE)]
    mov     [rbx + FACTS.size], rax
    mov     rax, [LOCAL(STAT_WRITTEN + 8)]
    xor     edx, edx
    mov     ecx, 100
    div     rcx
    imul    rcx, [LOCAL(STAT_WRITTEN)], 10000000
    add     rax, rcx
    mov     rcx, TICKS_1970
    add     rax, rcx
    mov     [rbx + FACTS.written], rax
    mov     eax, 1
    LEAVE_PROC
.no:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; ---- The cache file ------------------------------------------------------------------

; -----------------------------------------------------------------------------
; cache_path(options) - the cache file of this server.
;   rcx OPTIONS* (uses the second part of its scratch space)
;   returns rax = its path, or 0 when there is no cache folder
; -----------------------------------------------------------------------------
PROC cache_path, 0, rbx
    mov     rbx, [rcx + OPTIONS.scratch]
    add     rbx, PATH_BYTES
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
    mov     rax, rbx
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; file_read(path, room, file) - reads a whole file. Another proxy can replace it
; meanwhile: this one goes on with the file it has opened.
;   rcx path, edx free bytes the caller wants in front of the file's bytes,
;   r8 not used (on Windows, where the open file's handle goes; it is closed here)
;   returns rax = memory (freed with memory_free) that holds the bytes behind
;   that room, with 16 free bytes after them, and rdx = their number; or rax = 0
;   and edx = the reason: 0 when there is no such file, FILE_IS_EMPTY when it is
;   there without a byte (what a power cut leaves), else an error number
; -----------------------------------------------------------------------------
%define FR_REASON       STAT_BYTES      ; why nothing was read, should it come to that

PROC file_read, STAT_BYTES + 8, rbx, rsi, rdi, r12, r13
    mov     r13d, edx                   ; r13: the room in front
    mov     edx, O_RDONLY | O_NONBLOCK  ; so that a pipe of that name is not waited for
    xor     r8d, r8d
    call    sys_open
    mov     rbx, rax                    ; rbx: the file
    test    rax, rax
    js      .no_file
    xor     edi, edi                    ; rdi: the memory
    xor     esi, esi                    ; rsi: bytes read
    mov     rcx, rbx
    lea     rdx, [LOCAL(0)]
    call    sys_fstat
    neg     rax
    mov     [LOCAL(FR_REASON)], rax
    test    rax, rax
    jnz     .close
    mov     qword [LOCAL(FR_REASON)], EINVAL
    movzx   eax, word [LOCAL(STAT_MODE)]
    and     eax, S_IFMT
    cmp     eax, S_IFREG
    jne     .close
    mov     qword [LOCAL(FR_REASON)], FILE_IS_EMPTY
    mov     r12, [LOCAL(STAT_SIZE)]     ; r12: its size
    test    r12, r12
    jz      .close
    mov     qword [LOCAL(FR_REASON)], EFBIG
    cmp     r12, FILE_LIMIT
    ja      .close
    lea     rcx, [r12 + r13 + 16]
    call    memory_new
    mov     qword [LOCAL(FR_REASON)], ENOMEM
    mov     rdi, rax
    test    rax, rax
    jz      .close
    mov     qword [LOCAL(FR_REASON)], FILE_IS_EMPTY
.next:
    mov     rcx, rbx
    lea     rdx, [rdi + r13]
    add     rdx, rsi
    mov     r8, r12
    sub     r8, rsi
    jz      .read
    call    sys_read
    cmp     rax, -EINTR
    je      .next
    test    rax, rax
    jle     .stopped
    add     rsi, rax
    jmp     .next
.stopped:                               ; it became shorter meanwhile, or cannot be read to its end: what is
    test    rsi, rsi                    ;   there says for itself whether it is a document
    jnz     .read
    test    rax, rax
    jz      .close
    neg     rax
    mov     [LOCAL(FR_REASON)], rax
.close:
    mov     rcx, rbx
    call    sys_close
    mov     rcx, rdi                    ; 0 when it did not come so far
    call    memory_free
    mov     edx, [LOCAL(FR_REASON)]
    xor     eax, eax
    LEAVE_PROC
.read:
    mov     rcx, rbx
    call    sys_close
    mov     rax, rdi
    mov     rdx, rsi
    LEAVE_PROC
.no_file:
    neg     eax
    mov     edx, eax
    xor     eax, eax
    cmp     edx, ENOENT
    je      .missing
    cmp     edx, ENOTDIR
    jne     .reported
.missing:
    xor     edx, edx
.reported:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; cache_store(room, path, bytes, length) - replaces the cache file in one step:
; written next to it and renamed over it, so that a reader sees the old file or
; the new one, never half of one.
;   rcx PATH_BYTES of room for the name of the new file, rdx path from cache_path,
;   r8 bytes, r9 their number
;   returns eax = 0, or an error number; nothing is left behind then
; -----------------------------------------------------------------------------
PROC cache_store, 16, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rdi, r9
    mov     [LOCAL(0)], rdx
    call    process_id
    mov     [LOCAL(8)], rax
    mov     rcx, rbx
    lea     rdx, [rbx + PATH_BYTES - 1]
    lea     r8, [temporary_name]
    lea     r9, [LOCAL(0)]
    call    format
    mov     byte [rax], 0
    call    .create
    test    rax, rax
    jns     .created
    mov     rcx, rbx                    ; the first file ever: its folder may be missing
    call    ensure_parent
    call    .create
    mov     r13, rax
    test    rax, rax
    js      .failed
.created:
    mov     r13, rax                    ; r13: the new file, later the reason of a failure
.write:
    mov     rcx, r13
    mov     rdx, rsi
    mov     r8, rdi
    call    sys_write
    cmp     rax, -EINTR
    je      .write
    test    rax, rax
    js      .write_failed
    add     rsi, rax
    sub     rdi, rax
    jnz     .write
    mov     rcx, r13
    call    sys_close
    mov     rcx, rbx
    mov     rdx, r12
    call    sys_rename
    mov     r13, rax
    test    rax, rax
    js      .remove
    xor     eax, eax
    LEAVE_PROC
.write_failed:
    mov     rcx, r13
    mov     r13, rax
    call    sys_close
.remove:
    mov     rcx, rbx
    call    sys_remove
.failed:
    mov     rax, r13
    neg     eax
    LEAVE_PROC

.create:                                ; rax = the new file, opened to be written, or an error
    sub     rsp, 8 + LOCALS
    mov     rcx, rbx
    mov     edx, O_WRONLY | O_CREAT | O_TRUNC
    mov     r8d, PRIVATE_FILE
    call    sys_open
    add     rsp, 8 + LOCALS
    ret
ENDPROC

; -----------------------------------------------------------------------------
; log_append(path, room, bytes, length) - appends one line to a log, in one write
; that no other process's can be mixed into. Creates the folders above the file
; when they are missing, and renames a file that has grown past LOG_CAP to .old
; first. Every failure is swallowed: logging must never stop a call.
;   rcx path, rdx PATH_BYTES of room, r8 bytes, r9 their number
; -----------------------------------------------------------------------------
PROC log_append, STAT_BYTES, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rdi, r9
    call    .open
    test    rax, rax
    jns     .opened
    mov     rcx, rbx                    ; the first line ever: its folder may be missing
    call    ensure_parent
    call    .open
    test    rax, rax
    js      .out
.opened:
    mov     r13, rax
    mov     qword [LOCAL(STAT_SIZE)], 0
    mov     rcx, rax
    lea     rdx, [LOCAL(0)]
    call    sys_fstat
    cmp     qword [LOCAL(STAT_SIZE)], LOG_CAP
    jbe     .write
    mov     rcx, r13
    call    sys_close
    mov     rcx, r12
    mov     rdx, rbx
    call    chars_copy
    mov     rcx, rax
    lea     rdx, [old_extension]
    call    chars_copy
    mov     rcx, rbx                    ; another process may do the same right now: losing that
    mov     rdx, r12                    ; race is harmless, one of the two renames wins
    call    sys_rename
    call    .open
    test    rax, rax
    js      .out
    mov     r13, rax
.write:
    mov     rcx, r13
    mov     rdx, rsi
    mov     r8, rdi
    call    sys_write
    mov     rcx, r13
    call    sys_close
.out:
    LEAVE_PROC

.open:                                  ; rax = the log at rbx, opened to append, or an error
    sub     rsp, 8 + LOCALS
    mov     rcx, rbx
    mov     edx, O_WRONLY | O_CREAT | O_APPEND | O_NONBLOCK ; a pipe of that name is not waited for
    mov     r8d, PRIVATE_FILE
    call    sys_open
    add     rsp, 8 + LOCALS
    ret
ENDPROC

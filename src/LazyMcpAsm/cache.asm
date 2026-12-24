; =============================================================================
; cache.asm - what a server answered to `initialize` and to its list methods,
; kept on disk so that later sessions are answered without starting it.
;
; The file is the C# proxy's, byte for byte, so both share one:
;   {"fingerprint":"<64 hex>","versions":{"2025-11-25":{"initialize":{...},
;    "tools/list":{...}}}}
; Answers are kept per protocol version, because a server may answer different
; clients differently, and as the server wrote them, on one line, so they can
; be put into a reply as they are.
;
; The fingerprint is that of the server's command line and files. It is taken
; again at every lookup: upgrade the server and the next lookup misses, in
; sessions that were already open too. An answer is kept only while it is still
; the fingerprint its server was started with.
;
; Nearly all of a session's start is a lookup, so it is built to touch little:
; the disk is looked at once for all lines that came in together (cache_look),
; and one pass over the file both checks it and finds every answer in it.
;
; Many proxies share the file. It is replaced in one step, and a writer merges
; with what the file holds. It is an optimization only: whatever goes wrong
; here means that a real server is asked.
; =============================================================================
%define IN_CACHE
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

; LOOK: what cache_scan is asked for, and what it found.
struc LOOK
    .fingerprint:   resq 1                  ; 64 hex digits the file must carry
    .version:       resq 1                  ; the protocol version, as written, without quotes
    .versionLength: resq 1
    .answers:       resb ANSWERS_size
endstruc

%define FILE_STANDARD_INFORMATION 5         ; what to ask NtQueryInformationFile for

TEXT fingerprint_start, "lazymcp-fingerprint-v1", 10
TEXT stamp_file, "file|"
TEXT stamp_package, "package|"
TEXT stamp_end, "|%u|%u", 10
TEXT line_feed, 10

TEXT name_fingerprint, "fingerprint"
TEXT name_versions, "versions"
%define name_fingerprint_at r14             ; cache_scan holds both addresses in registers
%define name_versions_at    r15
TEXT name_capabilities, "capabilities"

TEXT method_none, ""
TEXT method_initialize, "initialize"
TEXT method_tools, "tools/list"
TEXT method_prompts, "prompts/list"
TEXT method_resources, "resources/list"
TEXT method_templates, "resources/templates/list"

TEXT text_updated, "cache updated: %s %s"
TEXT text_unreadable, "cache unreadable, ignoring it: %s"
TEXT text_no_document, "not a JSON document"
TEXT text_failed, "cache write failed (the next session asks the server again): %s"
TEXT text_no_utf8, "the server's answer is not valid UTF-8"
TEXT file_head, '{"fingerprint":"%s","versions":{'
TEXT temporary_name, ".%u.tmp"
TEXT name_by_name, "NtQueryInformationByName"

section .rodata
align 4
method_table:                           ; by TAG_*: distances, because addresses would need fixups
    dd method_none - method_table, method_none_length
    dd method_initialize - method_table, method_initialize_length
    dd method_tools - method_table, method_tools_length
    dd method_prompts - method_table, method_prompts_length
    dd method_resources - method_table, method_resources_length
    dd method_templates - method_table, method_templates_length
align 2
package_file:       dw __utf16__('\package.json'), 0
%define PACKAGE_CHARS 13
cache_extension:    dw __utf16__('.cache.json'), 0

section .bss
alignb 8
by_name:            resq 1                  ; NtQueryInformationByName; 0 before it is looked up, 1 without one

; The lookup under way. Only the main thread makes lookups, and none is open
; while it waits for the client: cache_close leaves zeros here.
now_options:        resq 1                  ; OPTIONS*, 0 when no lookup is open
now_file:           resq 1                  ; the cache file, still open: closing it takes as long as reading it,
                                            ;   and can wait until the client has its answers. 0 for none
now_memory:         resq 1                  ; memory that holds the cache file, 0 when there is none
now_length:         resq 1                  ; the file's length; its text starts at now_memory + REPLY_ROOM
now_control:        resq 1                  ; 1 while the text may still hold control characters
now_look:           resb LOOK_size          ; what was looked for in it, and the answers found
now_fingerprint:    resb 64                 ; the server's, taken when the lookup was opened
now_version:        resb 64                 ; the version the answers are for; LOOK.versionLength says how
                                            ;   much of it counts, 0 when it was too long to keep

section .text

; -----------------------------------------------------------------------------
; method_name(tag) - the method whose answers are kept under a tag.
;   ecx TAG_*
;   returns rax = its name and rdx = the name's length
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION method_name, 1
    lea     r8, [method_table]
    movsxd  rax, dword [r8 + rcx * 8]
    mov     edx, [r8 + rcx * 8 + 4]
    add     rax, r8
    RETURN
ENDFUNCTION

; ---- The fingerprint ----------------------------------------------------------

; -----------------------------------------------------------------------------
; fingerprint(options, hex) - identifies one exact build of the server: its
; command line, and for every part of it that names a file, that file's path,
; size and time, and the same for the package.json that owns it (an npm upgrade
; can leave a package's entry script unchanged while all it loads changed).
;   rcx OPTIONS* with a valid command line, rdx 64 bytes for the result
; Uses the whole scratch space. A file that cannot be read only leaves its
; stamp out. The text hashed is the C# proxy's, so existing caches stay valid.
; -----------------------------------------------------------------------------
PROC fingerprint, SHA_SIZE, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rdi, rdx
    lea     rcx, [LOCAL(0)]
    call    sha256_begin
    lea     rcx, [LOCAL(0)]
    lea     rdx, [fingerprint_start]
    mov     r8d, fingerprint_start_length
    call    sha256_add
    mov     rsi, [rbx + OPTIONS.first]
.argument:
    cmp     rsi, [rbx + OPTIONS.count]
    jae     .files
    mov     rax, [rbx + OPTIONS.argv]
    mov     rcx, [rax + rsi * 8]
    call    wide_length
    mov     r9, rax
    lea     rcx, [LOCAL(0)]
    mov     rdx, rbx
    mov     rax, [rbx + OPTIONS.argv]
    mov     r8, [rax + rsi * 8]
    call    hash_wide
    lea     rcx, [LOCAL(0)]
    lea     rdx, [line_feed]
    mov     r8d, 1
    call    sha256_add
    inc     rsi
    jmp     .argument
.files:
    mov     rsi, [rbx + OPTIONS.first]
.file:
    cmp     rsi, [rbx + OPTIONS.count]
    jae     .end
    lea     rcx, [LOCAL(0)]
    mov     rdx, rbx
    mov     rax, [rbx + OPTIONS.argv]
    mov     r8, [rax + rsi * 8]
    call    hash_file
    inc     rsi
    jmp     .file
.end:
    lea     rcx, [LOCAL(0)]
    mov     rdx, rdi
    call    sha256_end
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; hash_wide(sha, options, text, count) - adds wide text to a hash, as UTF-8.
;   rcx SHA*, rdx OPTIONS* (uses the third part of its scratch space),
;   r8 wide text, r9 characters (at most PATH_CHARS)
; -----------------------------------------------------------------------------
%define SHORT_TEXT      320                 ; characters of a text that is converted on the stack: every
                                            ; usual path, and no page is touched for it

PROC hash_wide, 3 * SHORT_TEXT, rbx, rsi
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
    call    wide_length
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
    call    wide_copy                   ; over the name: the folder's part of the path stays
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
    call    hash_wide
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
    call    rax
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
    call    wide_copy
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
    call    wide_length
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
; cache_scan(text, length, look) - reads a cache file in one pass: checks that
; it is one JSON document, and notes where the answers for a protocol version
; lie. One pass, because a file has 60 to 90 KB and every further one would
; cost a session's start as much as this.
;   rcx the file's bytes, rdx their number, r8 LOOK*: .answers is filled
;   returns eax = 1 when the file belongs to this build of the server; 0 when
;   its fingerprint is another one; -1 when it is damaged. .answers is all zero
;   in the last two cases.
; Of two members with the same name the last one counts, as in .NET, so what an
; earlier one gave is forgotten when another one comes.
; Servers answer their clients alike whatever protocol version they speak, so a
; file usually has each answer twice: once for Claude Code's version, once for
; Codex's. An object with the same bytes as one that was checked already needs
; no second check, and comparing is twenty times as fast.
; -----------------------------------------------------------------------------
%define SC_FILE         0               ; MEMBER: the file's members
%define SC_VERSION      (MEMBER_size)   ; MEMBER: those of "versions"
%define SC_METHOD       (2 * MEMBER_size) ; MEMBER: those of one version
%define SC_COUNT        (3 * MEMBER_size) ; bytes used in SC_CHECKED
%define SC_CHECKED      (SC_COUNT + 8)  ; answers that are known to be valid: first byte and end of each
%define CHECKED_SIZE    (8 * 16)        ; room for the first eight: two versions of four methods

; ENTER to, from - starts to read the object that is the value of the member
; `from`; goes on to .damaged when the text ends there, and to `other` when the
; value is no object.
%macro ENTER_OBJECT 3
    mov     rax, [LOCAL(%2 + MEMBER.value)]
    cmp     rax, rdi
    jae     .damaged
    cmp     byte [rax], '{'
    jne     %3
    inc     rax
    mov     [LOCAL(%1 + MEMBER.cursor)], rax
    mov     [LOCAL(%1 + MEMBER.end)], rdi
    mov     qword [LOCAL(%1 + MEMBER.count)], 0
%endmacro
; NEXT_KEY member, closed - reads its next name; goes to `closed` at the
; object's end and to .damaged when the text is not valid.
%macro NEXT_KEY 2
    lea     rcx, [LOCAL(%1)]
    call    json_next_key
    test    eax, eax
    js      .damaged
    jz      %2
%endmacro
; KEY_IS member, text, length - eax = 1 when that is its name. The text and its
; length may be in rax and rdx, as method_name returns them, so they go first.
%macro KEY_IS 3
    mov     r8, %2
    mov     r9, %3
    mov     rcx, [LOCAL(%1 + MEMBER.key)]
    mov     rdx, [LOCAL(%1 + MEMBER.keyLength)]
    call    json_text_equal
%endmacro
; SKIP_VALUE member, depth - checks its value and moves the member behind it;
; rax is the value's end.
%macro SKIP_VALUE 2
    mov     rcx, [LOCAL(%1 + MEMBER.value)]
    mov     rdx, rdi
    mov     r8d, %2
    call    json_value
    test    rax, rax
    jz      .damaged
    mov     [LOCAL(%1 + MEMBER.cursor)], rax
%endmacro

PROC cache_scan, SC_CHECKED + CHECKED_SIZE, rbx, rbp, rsi, rdi, r12, r13, r14, r15
    mov     rbx, r8
    mov     qword [LOCAL(SC_COUNT)], 0
    lea     name_fingerprint_at, [name_fingerprint]
    lea     name_versions_at, [name_versions]
    lea     rdi, [rcx + rdx]            ; rdi: the end of the text
    xor     ebp, ebp                    ; ebp: 1 when the last fingerprint read is the right one
    call    .forget
    mov     rdx, rdi
    call    json_space
    mov     [LOCAL(SC_FILE + MEMBER.value)], rax
    ENTER_OBJECT SC_FILE, SC_FILE, .no_object
.member:
    NEXT_KEY SC_FILE, .closed
    KEY_IS  SC_FILE, name_versions_at, name_versions_length
    test    eax, eax
    jnz     .versions
    KEY_IS  SC_FILE, name_fingerprint_at, name_fingerprint_length
    mov     r12d, eax
.skip:
    SKIP_VALUE SC_FILE, 1
    test    r12d, r12d
    jz      .member
    xor     ebp, ebp
    mov     rcx, [LOCAL(SC_FILE + MEMBER.value)]
    sub     rax, rcx
    cmp     rax, 66                     ; 64 digits in quotes
    jne     .member
    inc     rcx
    mov     rdx, [rbx + LOOK.fingerprint]
    mov     r8d, 64
    call    mem_equal
    mov     ebp, eax
    jmp     .member

.versions:
    call    .forget
    xor     r12d, r12d
    ENTER_OBJECT SC_VERSION, SC_FILE, .skip
.version:
    NEXT_KEY SC_VERSION, .versions_closed
    KEY_IS  SC_VERSION, [rbx + LOOK.version], [rbx + LOOK.versionLength]
    mov     r12d, eax                   ; r12d: 1 for the version that is looked for
    ENTER_OBJECT SC_METHOD, SC_VERSION, .no_answers
    test    r12d, r12d
    jz      .method
    call    .forget
.method:
    NEXT_KEY SC_METHOD, .version_closed
    xor     esi, esi
.compare:
    cmp     rsi, [LOCAL(SC_COUNT)]
    jae     .check
    mov     rcx, [LOCAL(SC_METHOD + MEMBER.value)]
    mov     rdx, [LOCAL(SC_CHECKED) + rsi]
    mov     r8, [LOCAL(SC_CHECKED + 8) + rsi]
    sub     r8, rdx
    lea     r13, [rcx + r8]             ; r13: the answer's end, should it be the same
    add     rsi, 16
    cmp     r13, rdi
    ja      .compare
    call    mem_equal
    test    eax, eax
    jz      .compare
    mov     [LOCAL(SC_METHOD + MEMBER.cursor)], r13
    jmp     .checked
.check:                                 ; rsi: where the next one is noted
    SKIP_VALUE SC_METHOD, 3
    mov     r13, rax                    ; r13: the answer's end
    mov     rcx, [LOCAL(SC_METHOD + MEMBER.value)]
    cmp     byte [rcx], '{'             ; only an object says itself where it ends: 12 is the start of 123
    jne     .checked
    cmp     rsi, CHECKED_SIZE
    jae     .checked
    mov     [LOCAL(SC_CHECKED) + rsi], rcx
    mov     [LOCAL(SC_CHECKED + 8) + rsi], rax
    add     qword [LOCAL(SC_COUNT)], 16
.checked:
    test    r12d, r12d
    jz      .method
    mov     esi, TAG_COUNT - 1
.tag:
    mov     ecx, esi
    call    method_name
    KEY_IS  SC_METHOD, rax, rdx
    test    eax, eax
    jnz     .answer
    dec     esi
    jnz     .tag
    jmp     .method                     ; a method this program does not keep answers for
.answer:
    shl     esi, 4
    mov     rax, [LOCAL(SC_METHOD + MEMBER.value)]
    mov     [rbx + LOOK.answers + rsi], rax
    mov     [rbx + LOOK.answers + rsi + 8], r13
    jmp     .method
.version_closed:
    mov     rax, [LOCAL(SC_METHOD + MEMBER.cursor)]
    mov     [LOCAL(SC_VERSION + MEMBER.cursor)], rax
    jmp     .version
.no_answers:                            ; a version that is no object
    SKIP_VALUE SC_VERSION, 2
    jmp     .version
.versions_closed:
    mov     rax, [LOCAL(SC_VERSION + MEMBER.cursor)]
    mov     [LOCAL(SC_FILE + MEMBER.cursor)], rax
    jmp     .member

.closed:
    mov     rcx, [LOCAL(SC_FILE + MEMBER.cursor)]
.after:                                 ; only whitespace may follow
    mov     rdx, rdi
    call    json_space
    cmp     rax, rdi
    jb      .damaged
    test    ebp, ebp
    jz      .other_build
    mov     eax, 1
    LEAVE_PROC
.no_object:                             ; a number, a list: a document, but not ours
    SKIP_VALUE SC_FILE, 0
    mov     rcx, rax
    jmp     .after
.other_build:
    call    .forget
    xor     eax, eax
    LEAVE_PROC
.damaged:
    call    .forget
    mov     eax, -1
    LEAVE_PROC

.forget:                                ; keeps rcx
    xor     eax, eax
    lea     rdx, [rbx + LOOK.answers]
.forget_next:
    mov     [rdx], rax
    add     rdx, 8
    lea     r8, [rbx + LOOK.answers + ANSWERS_size]
    cmp     rdx, r8
    jb      .forget_next
    ret
ENDPROC

; -----------------------------------------------------------------------------
; cached_versions(file, length, fingerprint) - finds the answers in a cache
; file, provided they belong to this build of the server.
;   rcx the file's bytes, rdx their number, r8 64 hex digits
;   returns rax = its "versions" object and rdx = the object's end; rax = 0
;   when the fingerprint is another one; rax = -1 when the file is damaged
; -----------------------------------------------------------------------------
PROC cached_versions, 0, rbx, rsi, rdi
    mov     rdi, r8
    call    json_document
    test    rax, rax
    jz      .damaged
    mov     rbx, rax
    mov     rsi, rdx
    mov     rcx, rax
    lea     r8, [name_fingerprint]
    mov     r9d, name_fingerprint_length
    call    json_member
    test    rax, rax
    jz      .none
    sub     rdx, rax
    cmp     rdx, 66                     ; 64 digits in quotes
    jne     .none
    lea     rcx, [rax + 1]
    mov     rdx, rdi
    mov     r8d, 64
    call    mem_equal
    test    eax, eax
    jz      .none
    mov     rcx, rbx
    mov     rdx, rsi
    lea     r8, [name_versions]
    mov     r9d, name_versions_length
    call    json_member
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
.damaged:
    mov     rax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; report_unreadable(reason) - tells the log that there is a cache file which
; cannot be used, and why. Without this line nothing would explain why every
; new session starts its server.
;   ecx what Windows said when it was read, or 0 when its content is no JSON
;   document (an empty file and one that is not UTF-8 are none either)
; -----------------------------------------------------------------------------
PROC report_unreadable, 16 + 1600
    lea     rax, [text_no_document]
    mov     [LOCAL(0)], rax
    mov     qword [LOCAL(8)], text_no_document_length
    test    ecx, ecx
    jz      .write
    mov     edx, ecx
    lea     rcx, [LOCAL(16)]
    mov     [LOCAL(0)], rcx
    call    system_message
    lea     rcx, [LOCAL(16)]
    sub     rax, rcx
    mov     [LOCAL(8)], rax
.write:
    lea     rcx, [text_unreadable]
    lea     rdx, [LOCAL(0)]
    call    log_event
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; cache_look(version) - makes the answers for a protocol version ready for
; cache_answer and cache_lacks. For the main thread only.
;   rcx address of the version: its pointer, then its length (router_version)
; It never fails: without a file, or with another build's or a damaged one,
; every answer misses.
; The first call opens the lookup: it takes the fingerprint and reads the cache
; file. Later calls use both again until cache_close, which main.asm calls when
; it has handled all lines that one read brought. So every question is answered
; with a look at the disk that was taken after it had arrived, and a client that
; sends its whole greeting at once pays for one look instead of three.
; -----------------------------------------------------------------------------
PROC cache_look, 0, rbx, rsi, rdi
    mov     rsi, [rcx]                  ; rsi, rdi: the version
    mov     rdi, [rcx + 8]
    cmp     qword [now_options], 0
    jne     .open
    call    options_open
    MARK    3
    mov     [now_options], rax
    test    rax, rax
    jz      .done                       ; no memory: cache_close left no answers behind
    mov     rcx, rax
    lea     rdx, [now_fingerprint]
    call    fingerprint
    MARK    4
    mov     rcx, [now_options]
    call    cache_path
    test    rax, rax
    jz      .done
    mov     rcx, rax
    mov     edx, REPLY_ROOM
    lea     r8, [now_file]
    call    file_read
    MARK    5
    test    rax, rax
    jz      .nothing_read
    mov     [now_memory], rax
    mov     [now_length], rdx
    lea     rcx, [rax + REPLY_ROOM]
    call    utf8_check                  ; its answers go to the client as they are
    mov     [now_control], rdx
    test    eax, eax
    jnz     .scan
.no_document:
    xor     ecx, ecx
.unreadable:
    call    report_unreadable
.useless:                               ; no other line of this batch has to look into it again
    mov     rcx, [now_memory]
    call    memory_free
    mov     qword [now_memory], 0
    jmp     .done
.nothing_read:
    test    edx, edx
    jz      .done                       ; there is no such file
    cmp     edx, ERROR_HANDLE_EOF
    je      .no_document
    mov     ecx, edx
    jmp     .unreadable
.open:
    cmp     qword [now_memory], 0
    je      .done                       ; there is no file to look into
    cmp     rdi, [now_look + LOOK.versionLength]
    jne     .scan
    lea     rcx, [now_version]
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_equal
    test    eax, eax
    jnz     .done
.scan:
    lea     rax, [now_fingerprint]
    mov     [now_look + LOOK.fingerprint], rax
    mov     [now_look + LOOK.version], rsi
    mov     [now_look + LOOK.versionLength], rdi
    mov     rcx, [now_memory]
    add     rcx, REPLY_ROOM
    mov     rdx, [now_length]
    lea     r8, [now_look]
    call    cache_scan
    MARK    6
    mov     ebx, eax
    mov     r8, rdi                     ; what the answers are for, as text of our own: the client's next
    cmp     r8, 64                      ;   greeting replaces the one the router holds
    jbe     .keep
    xor     r8d, r8d
.keep:
    mov     [now_look + LOOK.versionLength], r8
    lea     rcx, [now_version]
    mov     rdx, rsi
    call    mem_copy
    test    ebx, ebx
    js      .no_document
    jz      .useless                    ; another build's: no version in it is of use
    cmp     qword [now_control], 0
    je      .done
    mov     qword [now_control], 0
    mov     rax, [now_memory]           ; a document edited by hand: its line breaks are between tokens,
    mov     rdx, [now_length]           ;   or it would be none, and mean as much as spaces. As spaces
.blank:                                 ;   they do not cut an answer in two.
    cmp     byte [rax + REPLY_ROOM], ' '
    jae     .blanked
    mov     byte [rax + REPLY_ROOM], ' '
.blanked:
    inc     rax
    dec     rdx
    jnz     .blank
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; cache_answer(tag) - an answer for the version cache_look was called with.
;   ecx TAG_* of the method
;   returns rax = the "result" as the server wrote it, inside the file's memory,
;   on one line, and rdx = its end; or rax = 0 when the cache has none
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION cache_answer, 1
    shl     ecx, 4
    lea     r8, [now_look + LOOK.answers]
    mov     rax, [r8 + rcx]
    mov     rdx, [r8 + rcx + 8]
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; cache_lacks(name, length) - tells whether the server is known not to have a
; capability, so that a request which needs it can be answered with "Method not
; found" (the server's own answer) without starting the server.
;   rcx the capability's name, rdx its length
;   returns eax = 1 when the cached handshake for the version cache_look was
;   called with does not declare it; 0 when it does, or when there is no cached
;   handshake to tell
; -----------------------------------------------------------------------------
PROC cache_lacks, 0, rbx, rsi
    mov     rbx, rcx
    mov     rsi, rdx
    mov     ecx, TAG_INITIALIZE
    call    cache_answer
    test    rax, rax
    jz      .no
    mov     rcx, rax
    lea     r8, [name_capabilities]
    mov     r9d, name_capabilities_length
    call    json_member
    test    rax, rax
    jz      .yes                        ; it declares nothing at all
    mov     rcx, rax
    mov     r8, rbx
    mov     r9, rsi
    call    json_member
    test    rax, rax
    jz      .yes
    cmp     byte [rax], 'n'             ; null counts as not declared
    je      .yes
.no:
    xor     eax, eax
    LEAVE_PROC
.yes:
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; cache_close() - ends the lookup that cache_look opened and frees all it read.
; Answers found in it are gone. Harmless when none is open.
; -----------------------------------------------------------------------------
PROC cache_close, 0
    cmp     qword [now_options], 0
    je      .done
    mov     rcx, [now_file]
    test    rcx, rcx
    jz      .closed
    call    NtClose
.closed:
    mov     rcx, [now_memory]
    call    memory_free
    mov     rcx, [now_options]
    call    memory_free
    lea     rcx, [now_options]          ; zeros, up to and including the answers
    xor     eax, eax
.next:
    mov     [rcx], rax
    add     rcx, 8
    lea     rdx, [now_look + LOOK_size]
    cmp     rcx, rdx
    jb      .next
.done:
    LEAVE_PROC
ENDPROC

; ---- Recording answers ------------------------------------------------------------

; APPEND name - copies a literal to rdi and moves rdi behind it.
%macro APPEND 1
    mov     rcx, rdi
    lea     rdx, [%1]
    mov     r8d, %1 %+ _length
    call    mem_copy
    mov     rdi, rax
%endmacro
; APPEND_BYTE byte - the same for one byte.
%macro APPEND_BYTE 1
    mov     byte [rdi], %1
    inc     rdi
%endmacro

; -----------------------------------------------------------------------------
; cache_record(record) - keeps an answer a server just gave. Does nothing when
; the file has it already, which is the usual case, or when the server's files
; are not those it was started from any more: every lookup is made with today's
; fingerprint, so such an answer could never be found again, and writing it
; would throw the new build's answers away.
;   rcx RECORD*
; Reports what it did in the log and nothing to the caller: a write that fails
; costs a later session one server start.
; -----------------------------------------------------------------------------
%define R_VERSION       0               ; MEMBER: the versions in the old file
%define R_METHOD        (MEMBER_size)   ; MEMBER: the methods of one version
%define R_ARGS          (2 * MEMBER_size)
%define R_NAME          (R_ARGS + 32)   ; the method's name and length
%define R_PATH          (R_ARGS + 48)   ; the cache file
%define R_FILE          (R_ARGS + 56)   ; its old bytes
%define R_TEXT          (R_ARGS + 64)   ; the new ones
%define R_LAST          (R_ARGS + 72)   ; the value of its version in the old file, 0 for none
%define R_NOW           (R_ARGS + 80)   ; the fingerprint of the server's files now
%define R_SIZE          (R_ARGS + 80 + 64)

PROC cache_record, R_SIZE, rbx, rbp, rsi, rdi, r12, r13, r14
    mov     rbx, rcx
    mov     ecx, [rbx + RECORD.tag]
    call    method_name
    mov     [LOCAL(R_NAME)], rax
    mov     [LOCAL(R_NAME + 8)], rdx
    xor     eax, eax
    mov     [LOCAL(R_FILE)], rax
    mov     [LOCAL(R_TEXT)], rax
    mov     [LOCAL(R_LAST)], rax
    call    options_open
    mov     r12, rax                    ; r12: OPTIONS*
    test    rax, rax
    jz      .out
    mov     rcx, rax
    lea     rdx, [LOCAL(R_NOW)]
    call    fingerprint
    lea     rcx, [LOCAL(R_NOW)]
    mov     rdx, [rbx + RECORD.fingerprint]
    mov     r8d, 64
    call    mem_equal
    test    eax, eax
    jz      .out
    mov     rcx, r12
    call    cache_path
    mov     [LOCAL(R_PATH)], rax
    test    rax, rax
    jz      .out
    mov     rcx, rax
    xor     edx, edx
    xor     r8d, r8d                    ; closed at once: an open handle could keep it from being replaced
    call    file_read
    mov     [LOCAL(R_FILE)], rax
    xor     r13d, r13d                  ; r13, r14: the old "versions" object
    mov     esi, 0                      ; rsi: the old file's size
    test    rax, rax
    jz      .merge
    mov     rsi, rdx
    mov     rcx, rax
    call    utf8_check
    test    eax, eax
    jz      .merge                      ; nobody could read it: do not carry the damage on
    mov     rcx, [LOCAL(R_FILE)]
    mov     rdx, rsi
    mov     r8, [rbx + RECORD.fingerprint]
    call    cached_versions
    lea     rcx, [rax - 1]
    cmp     rcx, -3
    ja      .merge                      ; 0 or -1: another build's answers, or a damaged file
    mov     r13, rax
    mov     r14, rdx
    mov     rcx, rax
    mov     r8, [rbx + RECORD.version]
    mov     r9, [rbx + RECORD.versionLength]
    call    json_member
    mov     [LOCAL(R_LAST)], rax
    test    rax, rax
    jz      .merge
    mov     rcx, rax
    mov     r8, [LOCAL(R_NAME)]
    mov     r9, [LOCAL(R_NAME + 8)]
    call    json_member
    test    rax, rax
    jz      .merge
    sub     rdx, rax
    cmp     rdx, [rbx + RECORD.resultLength]
    jne     .merge
    mov     rcx, rax
    mov     r8, rdx
    mov     rdx, [rbx + RECORD.result]
    call    mem_equal
    test    eax, eax
    jnz     .out                        ; nothing new

.merge:                                 ; the old answers, with the new one in its place
    mov     rcx, rsi
    add     rcx, [rbx + RECORD.resultLength]
    add     rcx, [rbx + RECORD.versionLength]
    add     rcx, 512
    mov     rsi, rcx
    call    memory_new
    mov     [LOCAL(R_TEXT)], rax
    test    rax, rax
    jz      .out
    mov     rdi, rax                    ; rdi: where the next byte goes
    mov     rax, [rbx + RECORD.fingerprint]
    mov     [LOCAL(R_ARGS)], rax
    mov     qword [LOCAL(R_ARGS + 8)], 64
    mov     rcx, rdi
    lea     rdx, [rdi + rsi]
    lea     r8, [file_head]
    lea     r9, [LOCAL(R_ARGS)]
    call    format
    mov     rdi, rax
    xor     esi, esi                    ; esi: 1 once the version was written
    xor     ebp, ebp                    ; ebp: versions written
    test    r13, r13
    jz      .versions_done
    cmp     byte [r13], '{'
    jne     .versions_done
    inc     r13
    mov     [LOCAL(R_VERSION + MEMBER.cursor)], r13
    mov     [LOCAL(R_VERSION + MEMBER.end)], r14
    mov     qword [LOCAL(R_VERSION + MEMBER.count)], 0
.version:
    lea     rcx, [LOCAL(R_VERSION)]
    call    json_next_member
    cmp     eax, 1
    jne     .versions_done
    mov     rax, [LOCAL(R_VERSION + MEMBER.value)]
    cmp     byte [rax], '{'
    jne     .version                    ; no answers at all: a hand or a disk error left it there
    mov     rcx, [LOCAL(R_VERSION + MEMBER.key)]
    mov     rdx, [LOCAL(R_VERSION + MEMBER.keyLength)]
    mov     r8, [rbx + RECORD.version]
    mov     r9, [rbx + RECORD.versionLength]
    call    json_text_equal
    mov     r13d, eax                   ; r13d: 1 for the version the answer belongs to
    test    eax, eax
    jz      .kept_version
    mov     rax, [LOCAL(R_VERSION + MEMBER.value)]
    cmp     rax, [LOCAL(R_LAST)]
    jne     .version                    ; of two with this name every reader takes the last one
.kept_version:
    test    ebp, ebp
    jz      .first_version
    APPEND_BYTE ','
.first_version:
    inc     ebp
    mov     rdx, [LOCAL(R_VERSION + MEMBER.key)]
    mov     r8, [LOCAL(R_VERSION + MEMBER.keyLength)]
    call    .quoted
    APPEND_BYTE ':'
    APPEND_BYTE '{'
    xor     r14d, r14d                  ; r14d: methods written
    mov     rax, [LOCAL(R_VERSION + MEMBER.value)]
    inc     rax
    mov     [LOCAL(R_METHOD + MEMBER.cursor)], rax
    mov     rax, [LOCAL(R_VERSION + MEMBER.valueEnd)]
    mov     [LOCAL(R_METHOD + MEMBER.end)], rax
    mov     qword [LOCAL(R_METHOD + MEMBER.count)], 0
.method:
    lea     rcx, [LOCAL(R_METHOD)]
    call    json_next_member
    cmp     eax, 1
    jne     .methods_done
    test    r13d, r13d
    jz      .keep
    mov     rcx, [LOCAL(R_METHOD + MEMBER.key)]
    mov     rdx, [LOCAL(R_METHOD + MEMBER.keyLength)]
    mov     r8, [LOCAL(R_NAME)]
    mov     r9, [LOCAL(R_NAME + 8)]
    call    json_text_equal
    test    eax, eax
    jnz     .method                     ; the new answer replaces it
.keep:
    test    r14d, r14d
    jz      .first_method
    APPEND_BYTE ','
.first_method:
    inc     r14d
    mov     rdx, [LOCAL(R_METHOD + MEMBER.key)]
    mov     r8, [LOCAL(R_METHOD + MEMBER.keyLength)]
    call    .quoted
    APPEND_BYTE ':'
    mov     rcx, rdi
    mov     rdx, [LOCAL(R_METHOD + MEMBER.value)]
    mov     r8, [LOCAL(R_METHOD + MEMBER.valueEnd)]
    sub     r8, rdx
    call    mem_copy
    mov     rdi, rax
    jmp     .method
.methods_done:
    test    r13d, r13d
    jz      .close_version
    test    esi, esi
    jnz     .close_version
    mov     esi, 1
    test    r14d, r14d
    jz      .only_method
    APPEND_BYTE ','
.only_method:
    call    .new_answer
.close_version:
    APPEND_BYTE '}'
    jmp     .version

.versions_done:
    test    esi, esi
    jnz     .close
    test    ebp, ebp                    ; the first answer for this version
    jz      .only_version
    APPEND_BYTE ','
.only_version:
    mov     rdx, [rbx + RECORD.version]
    mov     r8, [rbx + RECORD.versionLength]
    call    .quoted
    APPEND_BYTE ':'
    APPEND_BYTE '{'
    call    .new_answer
    APPEND_BYTE '}'
.close:
    APPEND_BYTE '}'
    APPEND_BYTE '}'
    mov     rcx, [LOCAL(R_TEXT)]        ; the answer and the version came as they were from the server and
    mov     rdx, rdi                    ;   the client. What cannot be read again is not worth writing, and
    sub     rdx, rcx                    ;   would take the other answers with it.
    call    utf8_check
    test    eax, eax
    jz      .no_utf8

    ; Written next to the file and renamed over it: a reader sees the old file
    ; or the new one, never half of one.
    mov     rcx, [r12 + OPTIONS.scratch]
    mov     rdx, [LOCAL(R_PATH)]
    call    wide_copy
    mov     r13, rax
    call    GetCurrentProcessId
    mov     eax, eax
    mov     [LOCAL(R_ARGS)], rax
    lea     rcx, [LOCAL(R_ARGS + 8)]
    lea     rdx, [LOCAL(R_ARGS + 32)]
    lea     r8, [temporary_name]
    lea     r9, [LOCAL(R_ARGS)]
    call    format
    mov     rcx, r13
    lea     rdx, [LOCAL(R_ARGS + 8)]
    mov     r8, rax
    sub     r8, rdx
    call    widen
    mov     rcx, [r12 + OPTIONS.scratch]
    mov     rdx, [LOCAL(R_TEXT)]
    mov     r8, rdi
    sub     r8, rdx
    call    file_write
    test    eax, eax
    jz      .failed
    mov     rcx, [r12 + OPTIONS.scratch]
    mov     rdx, [LOCAL(R_PATH)]
    mov     r8d, MOVEFILE_REPLACE_EXISTING
    call    MoveFileExW
    test    eax, eax
    jz      .failed
    mov     rax, [rbx + RECORD.version]
    mov     [LOCAL(R_ARGS)], rax
    mov     rax, [rbx + RECORD.versionLength]
    mov     [LOCAL(R_ARGS + 8)], rax
    mov     rax, [LOCAL(R_NAME)]
    mov     [LOCAL(R_ARGS + 16)], rax
    mov     rax, [LOCAL(R_NAME + 8)]
    mov     [LOCAL(R_ARGS + 24)], rax
    lea     rcx, [text_updated]
    lea     rdx, [LOCAL(R_ARGS)]
    call    log_event
    jmp     .out
.no_utf8:
    lea     rax, [text_no_utf8]
    mov     [LOCAL(R_ARGS)], rax
    mov     qword [LOCAL(R_ARGS + 8)], text_no_utf8_length
    lea     rcx, [text_failed]
    lea     rdx, [LOCAL(R_ARGS)]
    call    log_event
    jmp     .out
.failed:
    call    GetLastError
    mov     rcx, [LOCAL(R_TEXT)]        ; the text is not needed any more, and large enough
    mov     edx, eax
    call    system_message
    mov     rcx, [LOCAL(R_TEXT)]
    mov     [LOCAL(R_ARGS)], rcx
    sub     rax, rcx
    mov     [LOCAL(R_ARGS + 8)], rax
    lea     rcx, [text_failed]
    lea     rdx, [LOCAL(R_ARGS)]
    call    log_event
    mov     rcx, [r12 + OPTIONS.scratch]
    call    DeleteFileW
.out:
    mov     rcx, [LOCAL(R_TEXT)]
    call    memory_free
    mov     rcx, [LOCAL(R_FILE)]
    call    memory_free
    mov     rcx, r12
    call    memory_free
    LEAVE_PROC

.quoted:                                ; appends "rdx, r8" in quotes
    sub     rsp, 40
    APPEND_BYTE '"'
    mov     rcx, rdi
    call    mem_copy
    mov     rdi, rax
    APPEND_BYTE '"'
    add     rsp, 40
    ret
.new_answer:                            ; appends "method":result
    sub     rsp, 40
    mov     ecx, [rbx + RECORD.tag]
    call    method_name
    mov     r8, rdx
    mov     rdx, rax
    call    .quoted
    APPEND_BYTE ':'
    mov     rcx, rdi
    mov     rdx, [rbx + RECORD.result]
    mov     r8, [rbx + RECORD.resultLength]
    call    mem_copy
    mov     rdi, rax
    add     rsp, 40
    ret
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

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

; LOOK: what cache_scan is asked for, and what it found.
struc LOOK
    .fingerprint:   resq 1                  ; 64 hex digits the file must carry
    .version:       resq 1                  ; the protocol version, as written, without quotes
    .versionLength: resq 1
    .answers:       resb ANSWERS_size
endstruc

TEXT fingerprint_start, "lazymcp-fingerprint-v1", 10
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

section .rodata
align 4
method_table:                           ; by TAG_*: distances, because addresses would need fixups
    dd method_none - method_table, method_none_length
    dd method_initialize - method_table, method_initialize_length
    dd method_tools - method_table, method_tools_length
    dd method_prompts - method_table, method_prompts_length
    dd method_resources - method_table, method_resources_length
    dd method_templates - method_table, method_templates_length

section .bss
alignb 8
; The lookup under way. Only the main thread makes lookups, and none is open
; while it waits for the client: cache_close leaves zeros here.
now_options:        resq 1                  ; OPTIONS*, 0 when no lookup is open
now_file:           resq 1                  ; the cache file, still open: on Windows closing it takes as long as
                                            ;   reading it, and can wait until the client has its answers. 0 for none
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
; stamp out. The text hashed is the C# proxy's, so existing caches stay valid;
; what a stamp holds is hash_file's business (disk.*.asm).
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
    call    chars_length
    mov     r9, rax
    lea     rcx, [LOCAL(0)]
    mov     rdx, rbx
    mov     rax, [rbx + OPTIONS.argv]
    mov     r8, [rax + rsi * 8]
    call    hash_chars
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
;   ecx the system's error code when it was read, or 0 when its content is no JSON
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
; file. Later calls use both again until cache_close, which main.*.asm calls when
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
    cmp     edx, FILE_IS_EMPTY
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
    call    file_close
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

    mov     rcx, [r12 + OPTIONS.scratch]
    mov     rdx, [LOCAL(R_PATH)]
    mov     r8, [LOCAL(R_TEXT)]
    mov     r9, rdi
    sub     r9, r8
    call    cache_store
    test    eax, eax
    jnz     .failed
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
.failed:                                ; eax: why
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

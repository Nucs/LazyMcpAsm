; =============================================================================
; exports.asm - lets .NET call lazymcp's internal functions one by one.
;
; Each export only carries arguments over; nothing is decided here, so a test
; of an export is a test of the shipped code. The PROTO lines give the C# tests
; their bindings (namespace Lazymcp.Native). Every export is there on every
; system, or the tests would not compile there; what one system has no use for
; does nothing on it.
; =============================================================================
%include "lazymcp.inc"

; C_ARGUMENTS - moves up to four arguments from where .NET passes them to where
; lazymcp's functions take them. Only Linux and macOS on x86-64 differ there.
; Stands behind the registers an export saves, and in front of all else.
%macro C_ARGUMENTS 0
%ifndef WINDOWS
%ifndef ARM64
    mov     r9, rcx
    mov     r8, rdx
    mov     rdx, rsi
    mov     rcx, rdi
%endif
%endif
%endmacro

section .bss
alignb 8
%ifdef WINDOWS
command_line:   resq 1                  ; what GetCommandLineW answers in this library
jobs_refused:   resd 1                  ; 1: CreateJobObjectW gives jobs no process may enter
%else
; What main.unix.asm keeps in the program.
global start_count, start_arguments, start_environment, signal_pipe
start_count:        resq 1
start_arguments:    resq 1
start_environment:  resq 1
signal_pipe:        resd 2
%endif

section .text

%ifdef WINDOWS
IMPORTS CreateJobObjectA, 2, DuplicateHandle, 7

; -----------------------------------------------------------------------------
; GetCommandLineW() - stands in for Windows' function inside this library: the
; linker takes a symbol of the project before it looks into kernel32. That is
; how a test gives options_open any command line it likes.
;   returns rax = the text native_command_line set last
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION GetCommandLineW, 0
    mov     rax, [command_line]
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; CreateJobObjectW() - stands in for Windows' function in the same way. It makes
; an ordinary job, or with jobs_refused one whose handle does not allow to put
; a process into it: starting a server in it then fails with "access denied",
; as it does where Windows allows no job inside the client's.
;   returns rax = the job's handle
; -----------------------------------------------------------------------------
%define JOB_OBJECT_SET_ATTRIBUTES   2
%define DUPLICATE_CLOSE_SOURCE      1

PROC CreateJobObjectW, 8
    xor     ecx, ecx
    xor     edx, edx
    call    CreateJobObjectA
    mov     [LOCAL(0)], rax
    cmp     dword [jobs_refused], 0
    je      .done
    mov     rcx, -1                     ; this process
    mov     rdx, rax
    mov     r8, -1
    lea     r9, [LOCAL(0)]
    mov     qword [ARG(5)], JOB_OBJECT_SET_ATTRIBUTES
    mov     qword [ARG(6)], 0
    mov     qword [ARG(7)], DUPLICATE_CLOSE_SOURCE
    call    DuplicateHandle
.done:
    mov     rax, [LOCAL(0)]
    LEAVE_PROC
ENDPROC
%endif ; WINDOWS

; A whole session inside this process: what main.win.asm does with stdin, done by
; the test. One at a time, with the command line set before and kept in place.
; Windows alone.
;   native_session_open: rcx the client's stdout, rdx idle time in milliseconds
;   (0 for never), r8d 1 to refuse servers a job of their own
;   native_session_line: one line from the client; a newline must follow it in
;   memory
;   native_session_end: the client has left
PROTO void native_session_open(void* output, int64_t idle, int32_t refuseJobs)
FUNCTION native_session_open, 3
%ifdef WINDOWS
    mov     [client_output], rcx
    mov     [idle_timeout], rdx
    mov     [jobs_refused], r8d
%endif
    RETURN
ENDFUNCTION

PROTO void native_session_line(const uint8_t* line, size_t length)
FUNCTION native_session_line, 2
    C_ARGUMENTS
    jmp     route_client
ENDFUNCTION

PROTO void native_session_end()
FUNCTION native_session_end, 0
%ifdef WINDOWS
    jmp     session_end
%else
    RETURN
%endif
ENDFUNCTION

; Sets the command line that the functions below parse: on Windows one text, on
; the others what the system starts a program with.
;   native_command_line: rcx wide text, terminated
;   native_arguments: rcx the number of arguments, the program's name included,
;   rdx the address of their addresses, r8 of the environment's, a 0 behind the
;   last one
; All of it must stay in place while they run. One value for the whole library:
; callers take turns (a lock in the tests).
PROTO void native_command_line(const uint16_t* text)
FUNCTION native_command_line, 1
%ifdef WINDOWS
    mov     [command_line], rcx
%endif
    RETURN
ENDFUNCTION

PROTO void native_arguments(int64_t count, void* arguments, void* environment)
FUNCTION native_arguments, 3
%ifndef WINDOWS
    C_ARGUMENTS
    mov     [start_count], rcx
    mov     [start_arguments], rdx
    mov     [start_environment], r8
%endif
    RETURN
ENDFUNCTION

; json_message: the facts of one line.
;   rcx line, rdx length, r8 ten numbers to fill: kind, failed, then offset and
;   length of the id, "params" and "result" (offset -1 for none), and the
;   method's length (-1 for none); r9 256 bytes for the method's text
PROTO void native_message(const uint8_t* line, size_t length, int64_t* facts, uint8_t* method)
FUNCTION native_message, 4, rbx, rsi, rdi, r12
    C_ARGUMENTS
    sub     rsp, LOCALS + MSG_size + 8 * ((MSG_size / 8 + 1) & 1)
    mov     rsi, rcx                    ; rsi: the line, rdi: the numbers, r12: the method
    mov     rdi, r8
    mov     r12, r9
    mov     r8, rdx
    mov     rdx, rcx
    lea     rcx, [LOCAL(0)]
    call    json_message
    mov     eax, [LOCAL(MSG.kind)]
    mov     [rdi], rax
    mov     eax, [LOCAL(MSG.failed)]
    mov     [rdi + 8], rax
    lea     rbx, [LOCAL(MSG.id)]
    mov     ecx, 0
.range:                                 ; id, params and result lie one behind the other
    mov     rax, [rbx + rcx * 8]
    mov     rdx, -1
    test    rax, rax
    jz      .none
    mov     rdx, rax
    sub     rdx, rsi
.none:
    mov     [rdi + 16 + rcx * 8], rdx
    mov     rax, [rbx + rcx * 8 + 8]
    mov     [rdi + 24 + rcx * 8], rax
    add     ecx, 2
    cmp     ecx, 6
    jb      .range
    mov     qword [rdi + 64], -1
    mov     rdx, [LOCAL(MSG.method)]
    test    rdx, rdx
    jz      .done
    mov     r8, [LOCAL(MSG.methodLength)]
    mov     [rdi + 64], r8
    mov     eax, 256
    cmp     r8, rax
    cmova   r8, rax
    mov     rcx, r12
    call    mem_copy
.done:
    add     rsp, LOCALS + MSG_size + 8 * ((MSG_size / 8 + 1) & 1)
    RETURN
ENDFUNCTION

; json_id_equal: whether two ids as written are the same id.
PROTO int32_t native_id_equal(const uint8_t* a, size_t aLength, const uint8_t* b, size_t bLength)
FUNCTION native_id_equal, 4
    C_ARGUMENTS
    jmp     json_id_equal
ENDFUNCTION

; json_member: the last member of that name.
;   rcx object, rdx end of the object, r8 name, r9 its length
;   returns the value's address, or 0
PROTO const uint8_t* native_member(const uint8_t* object, const uint8_t* end, const uint8_t* name, size_t length)
FUNCTION native_member, 4
    C_ARGUMENTS
    jmp     json_member
ENDFUNCTION

; json_document: the end of the one JSON value a text holds, or 0.
PROTO const uint8_t* native_document(const uint8_t* text, size_t length)
FUNCTION native_document, 2
    C_ARGUMENTS
    sub     rsp, 40
    call    json_document
    test    rax, rax
    cmovnz  rax, rdx
    add     rsp, 40
    RETURN
ENDFUNCTION

; json_escape: writes a text as a JSON string's content; returns its end.
PROTO uint8_t* native_escape(uint8_t* destination, const uint8_t* text, size_t length)
FUNCTION native_escape, 3
    C_ARGUMENTS
    jmp     json_escape
ENDFUNCTION

; SHA-256 of a text handed over in pieces.
;   rcx text, rdx length, r8 bytes per piece (at least 1), r9 64 bytes for the digits
PROTO void native_sha256(const uint8_t* text, size_t length, size_t piece, uint8_t* hex)
FUNCTION native_sha256, 4, rbx, rsi, rdi, r12
    C_ARGUMENTS
    sub     rsp, LOCALS + SHA_SIZE
    mov     rsi, rcx
    lea     rdi, [rcx + rdx]
    mov     rbx, r8
    mov     r12, r9
    lea     rcx, [LOCAL(0)]
    call    sha256_begin
.next:
    mov     r8, rdi
    sub     r8, rsi
    jz      .end
    cmp     r8, rbx
    cmova   r8, rbx
    lea     rcx, [LOCAL(0)]
    mov     rdx, rsi
    add     rsi, r8
    call    sha256_add
    jmp     .next
.end:
    lea     rcx, [LOCAL(0)]
    mov     rdx, r12
    call    sha256_end
    add     rsp, LOCALS + SHA_SIZE
    RETURN
ENDFUNCTION

; parse_minutes: milliseconds, or -1.
;   rcx text of the system: UTF-16 on Windows, bytes elsewhere
PROTO int64_t native_minutes(const void* text)
FUNCTION native_minutes, 1
    C_ARGUMENTS
    jmp     parse_minutes
ENDFUNCTION

; options_open on the command line set before; free the result with native_free.
;   returns OPTIONS*: 13 pointers and numbers, in lazymcp.inc's order
PROTO int64_t* native_options()
FUNCTION native_options, 0
    jmp     options_open
ENDFUNCTION

PROTO void native_free(void* memory)
FUNCTION native_free, 1
    C_ARGUMENTS
    jmp     memory_free
ENDFUNCTION

; fingerprint of the command line in an OPTIONS.
PROTO void native_fingerprint(int64_t* options, uint8_t* hex)
FUNCTION native_fingerprint, 2
    C_ARGUMENTS
    jmp     fingerprint
ENDFUNCTION

; Looks an answer up in the cache of the command line set before.
;   rcx protocol version, rdx its length, r8d TAG_* of the method, r9 room for
;   the answer (1 MB)
;   returns the answer's length, or -1 for a miss
; One lookup belongs to the whole library: callers take turns (a lock in the tests).
PROTO int64_t native_cached(const uint8_t* version, size_t length, int32_t tag, uint8_t* answer)
FUNCTION native_cached, 4, rbx, rsi
    C_ARGUMENTS
    sub     rsp, LOCALS + 24
    mov     ebx, r8d
    mov     rsi, r9
    mov     [LOCAL(0)], rcx
    mov     [LOCAL(8)], rdx
    lea     rcx, [LOCAL(0)]
    call    cache_look
    mov     ecx, ebx
    call    cache_answer
    mov     rbx, -1
    test    rax, rax
    jz      .close
    sub     rdx, rax
    mov     rbx, rdx
    mov     rcx, rsi
    mov     r8, rdx
    mov     rdx, rax
    call    mem_copy
.close:
    call    cache_close
    mov     rax, rbx
    add     rsp, LOCALS + 24
    RETURN
ENDFUNCTION

; utf8_check: 0 for a text that is not UTF-8, 1 for one that is, 3 when it is and holds control characters.
PROTO int32_t native_utf8(const uint8_t* text, size_t length)
FUNCTION native_utf8, 2
    C_ARGUMENTS
    sub     rsp, 40
    call    utf8_check
    neg     eax                         ; all ones for a valid text: edx says nothing about any other
    and     edx, eax
    neg     eax
    lea     eax, [rax + rdx * 2]
    add     rsp, 40
    RETURN
ENDFUNCTION

; cache_record: rcx RECORD*, six pointers and numbers in lazymcp.inc's order.
PROTO void native_record(int64_t* record)
FUNCTION native_record, 1
    C_ARGUMENTS
    jmp     cache_record
ENDFUNCTION

; The line buffer: rcx six numbers (LINEBUF), zeroed except that the last one
; may be the address of 4,096 bytes that are lent to it.
;   native_room returns where the next bytes go, or 0; how many fit goes to
;   rdx's address: at least 65,536, in lent memory at least 1
PROTO uint8_t* native_room(int64_t* buffer, int64_t* room)
FUNCTION native_room, 2, rbx
    C_ARGUMENTS
    sub     rsp, 32
    mov     rbx, rdx
    call    lines_room
    mov     [rbx], rdx
    add     rsp, 32
    RETURN
ENDFUNCTION

;   native_next returns the next line, or 0; its length goes to rdx's address
PROTO uint8_t* native_next(int64_t* buffer, int64_t* length)
FUNCTION native_next, 2, rbx
    C_ARGUMENTS
    sub     rsp, 32
    mov     rbx, rdx
    call    lines_next
    mov     [rbx], rdx
    add     rsp, 32
    RETURN
ENDFUNCTION

;   native_rest returns the last, unfinished line, or 0
PROTO uint8_t* native_rest(int64_t* buffer, int64_t* length)
FUNCTION native_rest, 2, rbx
    C_ARGUMENTS
    sub     rsp, 32
    mov     rbx, rdx
    call    lines_rest
    mov     [rbx], rdx
    add     rsp, 32
    RETURN
ENDFUNCTION

PROTO void native_compact(int64_t* buffer)
FUNCTION native_compact, 1
    C_ARGUMENTS
    jmp     lines_compact
ENDFUNCTION

PROTO void native_release(int64_t* buffer)
FUNCTION native_release, 1
    C_ARGUMENTS
    jmp     lines_free
ENDFUNCTION

; The table of waiting ids: rcx four zeroed numbers (IDS).
PROTO int32_t native_add(int64_t* table, const uint8_t* id, size_t length, int32_t tag)
FUNCTION native_add, 4
    C_ARGUMENTS
    jmp     ids_add
ENDFUNCTION

PROTO int32_t native_take(int64_t* table, const uint8_t* id, size_t length)
FUNCTION native_take, 3
    C_ARGUMENTS
    jmp     ids_take
ENDFUNCTION

PROTO void native_clear(int64_t* table)
FUNCTION native_clear, 1
    C_ARGUMENTS
    jmp     ids_clear
ENDFUNCTION

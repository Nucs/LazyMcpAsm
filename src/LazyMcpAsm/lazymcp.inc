; =============================================================================
; lazymcp.inc - what every source of lazymcp.exe shares: function frames, the
; structures that cross files, Win32 constants and the imports.
;
; The rule behind all of it: a proxy that waits owns nothing. No buffer, no
; parsed command line, no cache and no second thread survive the message they
; were needed for, because the waiting state is where a copy spends its life
; (one runs per server in every open session). So every structure below lives
; in memory that VirtualAlloc gives and VirtualFree takes back; what must
; outlive a message is the few hundred bytes of .bss in router.asm.
;
; Conventions:
;   - Every function follows the Microsoft x64 convention (rcx, rdx, r8, r9;
;     rbx, rbp, rsi, rdi, r12-r15 preserved), except the few helpers that say
;     otherwise at their label.
;   - Text from the client and the server is UTF-8 as (pointer, length), never
;     terminated. Text from Windows is UTF-16, terminated, and says "wide".
;   - A failed allocation is reported (0), never retried: this process runs
;     dozens of times per machine and must not fight for memory.
; =============================================================================
%ifndef LAZYMCP_INC
%define LAZYMCP_INC

; The version, as a string; the project passes LAZYMCP_VERSION as bare digits and
; dots, and LAZYMCP_VERSION_NUMBERS as its four numbers.
%defstr LAZYMCP_VERSION_TEXT LAZYMCP_VERSION

; ---- Function frames ----------------------------------------------------------

; LOCALS: bytes at the bottom of every frame that belong to calls: 32 of shadow
; space and six stack arguments (5 to 10; CreateProcessW is the widest call).
%define LOCALS          80
%define LOCAL(offset)   rsp + LOCALS + (offset)
%define ARG(number)     rsp + 32 + 8 * ((number) - 5)

; PROC name, local_bytes [, register ...]
;   Starts a function other files may call (HIDDEN_FUNCTION: exported from no
;   image), saves the listed callee-saved registers, and reserves the call area
;   plus local_bytes, keeping rsp 16-byte aligned however many registers were
;   listed. Locals are [LOCAL(0)] and up; stack arguments are [ARG(5)] to
;   [ARG(10)].
;   Footgun: list callee-saved registers only (rbx rbp rsi rdi r12-r15); any
;   other name would break the alignment arithmetic, because it is not pushed.
; LEAVE_PROC  frees the frame, restores the registers and returns.
; ENDPROC     closes the function.
%macro PROC 2-*
    %if %0 > 2
        HIDDEN_FUNCTION %1, 4, %{3:-1}
    %else
        HIDDEN_FUNCTION %1, 4
    %endif
    %assign %$lz_frame LOCALS + (((%2) + 7) & ~7)
    %if (%$lz_frame + 8 * (%0 - 2) + 8) & 15
        %assign %$lz_frame %$lz_frame + 8
    %endif
    sub     rsp, %$lz_frame
%endmacro

%macro LEAVE_PROC 0
    add     rsp, %$lz_frame
    RETURN
%endmacro

%macro ENDPROC 0
    ENDFUNCTION
%endmacro

; TEXT name, "literal"
;   Defines read-only bytes `name`, zero-terminated, and `name_length` without
;   the terminator. Only between functions: it defines a label, which would cut
;   a function's local labels in two.
%macro TEXT 2+
    [section .rodata]
    %1:                 db %2, 0
    %1 %+ _length       equ $ - %1 - 1
    __SECT__
%endmacro

; MARK number
;   Notes when the program gets here, for measuring a launch part by part. Only
;   a build of the configuration "Trace" has any of it: 24 time stamps (rdtsc)
;   in a section named .trace, which the measuring client reads out of the
;   living process; a build of "Faults" keeps the number of page faults so far
;   instead. Elsewhere it is nothing at all. The first pass through a mark
;   counts. It keeps every register, but not the flags. Marks: 0 the entry
;   point, 1 the first read; within the first lookup in the cache 3 the command
;   line parsed, 4 the fingerprint taken, 5 the file read, 6 looked through.
%ifdef TRACE
    extern trace_marks
    %macro MARK 1
        push    rax
        push    rdx
        cmp     qword [trace_marks + 8 * %1], 0
        jne     %%again
        rdtsc
        shl     rdx, 32
        or      rax, rdx
        mov     [trace_marks + 8 * %1], rax
    %%again:
        pop     rdx
        pop     rax
    %endmacro
%elifdef FAULTS
    extern trace_faults
    %macro MARK 1
        push    rcx
        mov     ecx, %1
        call    trace_faults            ; keeps every other register
        pop     rcx
    %endmacro
%else
    %macro MARK 1
    %endmacro
%endif

; ---- Structures ---------------------------------------------------------------

; BLOCK: one line on its way to a pipe, in memory of its own. Whoever takes it
; off its queue frees it.
struc BLOCK
    .next:          resq 1          ; the next block of the queue, 0 at its end
    .length:        resq 1          ; bytes in .data, the newline included
    .sent:          resq 1          ; bytes the pipe has taken so far
    .data:
endstruc

%define SHORT_LINE      (4096 - BLOCK_size) ; bytes of a line that fits CTX.block

; LINEBUF: a pipe's unread bytes. The address range is reserved once
; (LINE_LIMIT) and committed as lines grow, so a 20 MB screenshot is never
; copied to a bigger buffer. An owner that has memory at hand anyway can lend
; the buffer some, which is used until a line does not fit any more.
struc LINEBUF
    .base:          resq 1          ; start of the range, 0 while nothing is held
    .committed:     resq 1          ; bytes that may be touched
    .start:         resq 1          ; first byte not handed out as a line yet
    .scan:          resq 1          ; bytes before it are known to hold no newline
    .end:           resq 1          ; end of the bytes read
    .lent:          resq 1          ; the owner's memory, LINE_LENT bytes, or 0
endstruc

%define LINE_LIMIT      (1 << 30)   ; longest line, 1 GB: .NET's strings ended there too
%define LINE_ROOM       65536       ; least free room for a read: a pipe's whole buffer
%define LINE_KEEP       262144      ; what an emptied buffer keeps while a server runs
%define LINE_LENT       4096        ; bytes of lent memory: room for nearly every request

; OPTIONS: the command line, parsed. It is parsed again whenever it is needed
; (microseconds) instead of being kept for the life of the process.
struc OPTIONS
    .error:         resq 1          ; format of the first problem, 0 when the line is valid
    .culprit:       resq 1          ; wide text for that format's %w
    .name:          resq 1          ; wide --name
    .idle:          resq 1          ; idle timeout in milliseconds, 0 for never
    .cache:         resq 1          ; wide cache folder, 0 when none is known
    .logs:          resq 1          ; wide log folder, 0 when none is known
    .hook:          resq 1          ; wide companion program, 0 for none
    .hookArgs:      resq 1          ; wide template of its arguments, 0 for none
    .first:         resq 1          ; index of the server's program in .argv
    .count:         resq 1          ; number of arguments
    .argv:          resq 1          ; wide pointers, this program's own name left out
    .ends:          resq 1          ; where each argument ends in the raw command line
    .scratch:       resq 1          ; SCRATCH_SIZE free bytes for the caller
endstruc

%define SCRATCH_SIZE    393216
%define PATH_CHARS      32768       ; longest Win32 path, in characters
%define PATH_BYTES      (2 * PATH_CHARS + 64)
%define LOG_TEXT        32768       ; longest line of a log, in bytes
%define LOG_SCRATCH     (2 * PATH_BYTES + LOG_TEXT) ; what log_to works in; its arguments must lie elsewhere

; MEMBER: a cursor over a JSON object's members (json_next_member).
struc MEMBER
    .cursor:        resq 1          ; next byte to read; starts after the '{'
    .end:           resq 1          ; end of the text
    .key:           resq 1          ; the name without its quotes, escapes as written
    .keyLength:     resq 1
    .value:         resq 1          ; the value as written
    .valueEnd:      resq 1
    .count:         resq 1          ; members read so far; starts at 0
endstruc

; MSG: what routing needs to know about one JSON-RPC line (json_message).
struc MSG
    .kind:          resd 1          ; MSG_*
    .failed:        resd 1          ; 1 when it has an "error" member
    .method:        resq 1          ; decoded method name, 0 when there is none
    .methodLength:  resq 1
    .id:            resq 1          ; the id as written, quotes included, 0 for none
    .idLength:      resq 1
    .params:        resq 1          ; "params" as written when it is an object, else 0
    .paramsLength:  resq 1
    .result:        resq 1          ; "result" as written, 0 when there is none
    .resultLength:  resq 1
    .text:          resb 256        ; holds a method name that was written with escapes
endstruc

%define MSG_INVALID         0       ; not a JSON-RPC object: passed on unread, or dropped
%define MSG_REQUEST         1       ; a method and an id: exactly one answer is owed
%define MSG_NOTIFICATION    2       ; a method without an id
%define MSG_RESPONSE        3       ; an id with a result or an error

; IDS: request ids that wait for an answer. Few at a time, so searched in order.
struc IDS
    .base:          resq 1          ; entries, 0 while there never was one
    .used:          resq 1          ; bytes in use
    .capacity:      resq 1
    .count:         resq 1
endstruc

struc ID                            ; one entry; its text follows it
    .size:          resd 1          ; bytes of the whole entry, a multiple of 8
    .tag:           resd 1          ; TAG_*: what to do with the answer
    .length:        resq 1          ; bytes of the id
    .text:
endstruc

%define TAG_NONE            0       ; only pass the answer on
%define TAG_INITIALIZE      1       ; also keep it in the cache; the values index
%define TAG_TOOLS           2       ;   method_names in router.asm
%define TAG_PROMPTS         3
%define TAG_RESOURCES       4
%define TAG_TEMPLATES       5
%define TAG_COUNT           6

%define HELD_ROOM       1024        ; bytes of short answers that wait for company (output.asm)
%define REPLY_ROOM      (HELD_ROOM + 128) ; free bytes in front of a cache file in memory: reply_cached puts
                                    ;   them, and the head of its reply, in front of an answer

; ANSWERS: where a cache file has the answers for one protocol version
; (cache_scan): by TAG_*, each answer's first byte, 0 for none, and its end.
struc ANSWERS
    .spans:         resq 2 * TAG_COUNT
endstruc

; RECORD: an answer to remember (cache_record).
struc RECORD
    .fingerprint:   resq 1          ; 64 hex digits: of the files the answering server came from
    .version:       resq 1          ; the protocol version the client asked for, without quotes
    .versionLength: resq 1
    .tag:           resq 1          ; TAG_*: the method that was answered
    .result:        resq 1          ; its "result" as the server wrote it
    .resultLength:  resq 1
endstruc

%define SHA_SIZE    104             ; bytes of a hash under way (sha256.asm)

; CTX: one running server and the thread that owns it. main.asm and router.asm
; touch it under router_lock only, and only while router_ctx points at it.
struc CTX
    .thread:        resq 1          ; the pump thread
    .process:       resq 1
    .job:           resq 1          ; kill-on-close job: the server cannot outlive the proxy
    .input:         resq 1          ; our end of the server's stdin, 0 once closed
    .output:        resq 1          ; our end of its stdout
    .errors:        resq 1          ; our end of its stderr
    .pid:           resq 1
    .state:         resd 1          ; STATE_*
    .cold:          resd 1          ; 1: the client's own initialize goes to this server
    .detached:      resd 1          ; 1: the router no longer knows it; its lines are dropped
    .stop:          resd 1          ; 1: the client left; stop
    .kicked:        resd 1          ; 1: a pump_kick is queued already
    .stopping:      resd 1          ; 1: its stdin gets closed and .deadline runs
    .killed:        resd 1          ; 1: it did not leave in time
    .ended:         resd 1          ; 1: its stdout has ended
    .errorsEnded:   resd 1          ; 1: its stderr has ended
    .reading:       resd 1          ; 1: a read of its stdout is pending
    .readingErrors: resd 1          ; 1: a read of its stderr is pending
    .writing:       resd 1          ; 1: a write to its stdin is pending
    .keepThread:    resd 1          ; 1: main waits on .thread, so the pump leaves it open
    .levelPending:  resd 1          ; 1: the answer to the replayed logging/setLevel is due
    .helloPending:  resd 1          ; 1: the answer to the proxy's own initialize is due
    .errorLength:   resd 1          ; bytes in .errorText
    .last:          resq 1          ; when a line last moved, in GetTickCount64 time
    .checkAt:       resq 1          ; when to look whether it is idle
    .deadline:      resq 1          ; when a stopping server is killed
    .first:         resq 1          ; queue sent before the client's lines (the handshake)
    .firstTail:     resq 1
    .queue:         resq 1          ; the client's lines, held back until STATE_READY
    .queueTail:     resq 1
    .current:       resq 1          ; the block being written
    .blockTaken:    resq 1          ; 1 while .block holds a line: the main thread sets it, the pump clears it
    .asked:         resb IDS_size   ; client requests the server owes an answer
    .asking:        resb IDS_size   ; server requests the client owes an answer
    .lines:         resb LINEBUF_size
    .passing:       resq 1          ; lines in .lines that go to the client with the next write (pass_on):
    .passingEnd:    resq 1          ;   their first byte and their end, both 0 when there are none
    .overIn:        resb 32         ; OVERLAPPED; hEvent carries the CTX (free for *Ex calls)
    .overOut:       resb 32
    .overErrors:    resb 32
    .helloId:       resb 48         ; the raw id of the proxy's initialize
    .helloIdLength: resq 1
    .levelId:       resb 48
    .levelIdLength: resq 1
    .version:       resb 128        ; the protocol version that initialize asked for, as written
    .versionLength: resq 1
    .trigger:       resb 80         ; the method that started it, for the log
    .triggerLength: resq 1
    .fingerprint:   resb 64         ; of the files this server was started from
    .block:         resb BLOCK_size + SHORT_LINE ; the block of one short line: requests rarely come faster than
                                    ;   they are sent, and Windows takes as long to give and take back a page
                                    ;   as for a quarter of everything else a call costs here
    .errorChunk:    resb 4096       ; what a read of stderr fills
    .errorText:     resb 16384      ; the last bytes of stderr, to explain a crash
endstruc

%define STATE_STARTING      0       ; the proxy's own handshake is under way
%define STATE_READY         1       ; lines pass straight through

; KEPT: text that outlives its message, in .bss while it is short (it always is).
%define KEPT_ROOM           1024
struc KEPT
    .text:          resq 1          ; 0 when there is none
    .length:        resq 1
    .owned:         resq 1          ; memory_new's memory when it did not fit, else 0
    .store:         resb KEPT_ROOM
endstruc

; ---- Windows ------------------------------------------------------------------

%define STATUS_PENDING          0x103       ; NT status codes: what ntdll's functions return
%define STATUS_BUFFER_OVERFLOW  0x80000005  ;   a message that was longer than the buffer
%define STATUS_NAME_NOT_FOUND   0xC0000034  ;   no such file, and
%define STATUS_PATH_NOT_FOUND   0xC000003A  ;   no such folder. Any other failure to open a file says
                                            ;   something about the question, not about the file
%define STATUS_NOT_TRIED        0xC00000BB  ;   nt_open's own use of "not supported"
%define NT_NAME_SIZE            64          ; room for nt_name's structures

%define ERROR_FILE_NOT_FOUND    2
%define ERROR_PATH_NOT_FOUND    3
%define ERROR_NOT_ENOUGH_MEMORY 8
%define ERROR_HANDLE_EOF        38
%define ERROR_BROKEN_PIPE       109
%define ERROR_FILE_TOO_LARGE    223
%define ERROR_MORE_DATA         234
%define ERROR_IO_PENDING        997

%define GENERIC_READ            0x80000000
%define GENERIC_WRITE           0x40000000
%define FILE_APPEND_DATA        0x4
%define FILE_READ_ATTRIBUTES    0x80
%define FILE_WRITE_ATTRIBUTES   0x100
%define FILE_SHARE_ALL          0x7     ; read, write and delete: other proxies use the same files
%define FILE_ATTRIBUTE_DIRECTORY 0x10
%define FILE_ATTRIBUTE_NORMAL   0x80
%define FILE_TYPE_PIPE          3
%define CREATE_ALWAYS           2
%define OPEN_EXISTING           3
%define OPEN_ALWAYS             4
%define MOVEFILE_REPLACE_EXISTING 1

%define MEM_COMMIT              0x1000
%define MEM_RESERVE             0x2000
%define MEM_DECOMMIT            0x4000
%define MEM_RELEASE             0x8000
%define PAGE_READWRITE          0x04

%define WAIT_OBJECT_0           0
%define WAIT_IO_COMPLETION      0xC0
%define WAIT_TIMEOUT            0x102
%define INFINITE                0xFFFFFFFF

%define CP_UTF8                 65001

extern AcquireSRWLockExclusive, ReleaseSRWLockExclusive, SleepConditionVariableSRW
extern WakeAllConditionVariable, AddVectoredExceptionHandler, CancelIoEx, CloseHandle
extern CreateDirectoryW, CreateFileW, CreateJobObjectW, CreateNamedPipeW, CreateProcessW
extern CreateThread, DeleteFileW, DeleteProcThreadAttributeList, ExitProcess, FormatMessageW
extern GetCommandLineW, GetCurrentProcessId, GetEnvironmentVariableW, GetExitCodeProcess
extern GetFileAttributesExW, GetFileSizeEx, GetFullPathNameW, GetLastError
extern GetLocalTime, GetLongPathNameW, GetOverlappedResult, GetProcAddress, RtlPcToFileHeader
extern GetStdHandle, GetTickCount64, HeapSetInformation
extern InitializeProcThreadAttributeList, MoveFileExW, PeekNamedPipe, QueryPerformanceCounter, QueueUserAPC
extern K32EmptyWorkingSet, ReadFile, ReadFileEx, SearchPathW, SetInformationJobObject, SleepEx, SwitchToThread
extern TerminateJobObject, TerminateProcess, UpdateProcThreadAttribute, VirtualAlloc
extern VirtualFree, WaitForSingleObject, WaitForSingleObjectEx, WideCharToMultiByte
extern WriteFile, WriteFileEx

extern NtClose, NtQueryInformationFile, NtReadFile, NtSetInformationFile, NtWaitForSingleObject, NtWriteFile
extern NtOpenFile, RtlNtStatusToDosError ; ntdll.dll's (ntdll.def)
extern __imp_NtReadFile                 ; the address of the function itself, not of the jump to it

; ---- lazymcp's own functions, by file -------------------------------------------

%ifndef IN_TEXT
extern mem_copy, mem_equal, find_newline, utf8_check, put_decimal, put_padded, put_utf8, widen
extern wide_length, wide_copy, wide_is, format, system_message, memory_new, memory_free, heap_shrink, trim
extern ntdll_function
%endif
%ifndef IN_NT
extern nt_transfer, nt_name, nt_open
%endif
%ifndef IN_JSON
extern json_space, json_value, json_next_key, json_next_member, json_member, json_message, json_text_equal
extern json_id_equal, json_escape, json_document
%endif
%ifndef IN_SHA256
extern sha256_begin, sha256_add, sha256_end
%endif
%ifndef IN_OPTIONS
extern options_open, options_spare, default_root, parse_minutes, path_join, path_open_name, full_path
extern ensure_parent
%endif
%ifndef IN_LOG
extern log_event, log_to
%endif
%ifndef IN_LINES
extern lines_room, lines_next, lines_compact, lines_rest, lines_free
extern ids_add, ids_take, ids_clear, block_new
%endif
%ifndef IN_CACHE
extern fingerprint, cache_scan, cache_look, cache_answer, cache_lacks, cache_close, cache_record, method_name
%endif
%ifndef IN_OUTPUT
extern client_output, out_hold, out_release, out_submit, out_direct, out_write, out_finish
extern reply_result, reply_cached, reply_error
%endif
%ifndef IN_ROUTER
extern router_lock, router_ctx, router_params, router_version, router_version_length
extern router_level, router_replay, router_greeted, idle_timeout, route_client, route_backend, router_forget, next_number
extern pass_end, session_end
%endif
%ifndef IN_BACKEND
extern backend_start, backend_queue, backend_send, backend_fail, backend_stop
%endif

%endif ; LAZYMCP_INC

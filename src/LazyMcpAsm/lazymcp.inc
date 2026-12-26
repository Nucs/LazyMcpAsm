; =============================================================================
; lazymcp.inc - what every source of lazymcp shares: function frames, the
; structures that cross files, and what the files offer each other. What one
; system has and the others have not is in windows.inc and unix.inc.
;
; The rule behind all of it: a proxy that waits owns nothing. No buffer, no
; parsed command line, no cache and no second thread survive the message they
; were needed for, because the waiting state is where a copy spends its life
; (one runs per server in every open session). So every structure below lives
; in memory that the system gives and takes back at once (memory_new); what must
; outlive a message is the few hundred bytes of .bss in router.asm.
;
; Conventions:
;   - Every function follows the Microsoft x64 convention (rcx, rdx, r8, r9;
;     rbx, rbp, rsi, rdi, r12-r15 preserved), except the few helpers that say
;     otherwise at their label. On Linux and macOS, too: one convention lets
;     every system share the files that have no system in their name, and only
;     kernel.*.asm has to know the one the kernel or the C library wants.
;   - A file name says what it is for: name.win.asm and name.unix.asm (Linux and
;     macOS) are two answers to one question, kernel.linux-x64.asm is Linux' alone.
;     The ARM64 programs are the same sources: tools/Arm64.cs translates each
;     instruction when the project is built. So the code keeps to instructions
;     that file knows, and it says what a source must not do.
;   - Text from the client and the server is UTF-8 as (pointer, length), never
;     terminated. Text from the system (paths, names, the command line) is
;     terminated and in the system's own units, CHAR: UTF-16 on Windows, which
;     the comments there call "wide", and bytes elsewhere.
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
; space, and on Windows six stack arguments (5 to 10; CreateProcessW is the
; widest call). Elsewhere no function takes more than four.
%ifdef WINDOWS
    %define LOCALS      80
    %define ARG(number) rsp + 32 + 8 * ((number) - 5)
%else
    %define LOCALS      32
%endif
%define LOCAL(offset)   rsp + LOCALS + (offset)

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
    ; In words of 8 bytes: the frame, the registers and the return address must be an even number of them. It stays an
    ; expression because a structure's size is not known yet while NASM only preprocesses (tools/Arm64.cs).
    %xdefine %$lz_frame (LOCALS + (((%2) + 7) & ~7) + 8 * ((LOCALS / 8 + ((%2) + 7) / 8 + %0 - 1) & 1))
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

; SHARED_TEXT name, "literal" - the same, for other files, too.
%macro SHARED_TEXT 2+
    global %1
    TEXT %1, %2
%endmacro

; BEFORE_PUBLISHING - stands in front of a store that another thread acts on
; without taking a lock: nothing this thread did before may seem to happen after
; it. x86-64 keeps that order by itself; on ARM64 it is a barrier (tools/Arm64.cs
; knows the word).
%ifdef ARM64
    %define BEFORE_PUBLISHING   mfence
%else
    %define BEFORE_PUBLISHING
%endif

; MARK number
;   Notes when the program gets here, for measuring a launch part by part. Only
;   a build of the configuration "Trace" has any of it: 24 time stamps (rdtsc)
;   in a section named .trace, which the measuring client reads out of the
;   living process; a build of "Faults" keeps the number of page faults so far
;   instead. Elsewhere it is nothing at all. The first pass through a mark
;   counts. It keeps every register, but not the flags. Marks: 0 the entry
;   point, 1 the first read; within the first lookup in the cache 3 the command
;   line parsed, 4 the fingerprint taken, 5 the file read, 6 looked through.
;   Windows on x86-64 only, whose starts were measured with it: main.win.asm has
;   the memory, and rdtsc is x86's. The other platforms' programs of these two
;   configurations are ordinary ones, so that all of them can be built at once.
%ifndef WINDOWS
    %undef TRACE
    %undef FAULTS
%elifdef ARM64
    %undef TRACE
    %undef FAULTS
%endif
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

; ---- The system -----------------------------------------------------------------

%ifdef WINDOWS
    %include "windows.inc"
%else
    %include "unix.inc"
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
; Texts are the system's (CHAR).
struc OPTIONS
    .error:         resq 1          ; format of the first problem, 0 when the line is valid
    .culprit:       resq 1          ; the text for that format's %w
    .name:          resq 1          ; --name
    .idle:          resq 1          ; idle timeout in milliseconds, 0 for never
    .cache:         resq 1          ; the cache folder, 0 when none is known
    .logs:          resq 1          ; the log folder, 0 when none is known
    .hook:          resq 1          ; the companion program, 0 for none
    .hookArgs:      resq 1          ; the template of its arguments, 0 for none
    .first:         resq 1          ; index of the server's program in .argv
    .count:         resq 1          ; number of arguments
    .argv:          resq 1          ; pointers to them, this program's own name left out
    .ends:          resq 1          ; Windows: where each argument ends in the raw command line; else 0
    .scratch:       resq 1          ; SCRATCH_SIZE free bytes for the caller
endstruc

%define ROOM_FOLDER     4096        ; bytes for one default folder
%define FOLDER_CACHE    0           ; which one (default_folder)
%define FOLDER_LOGS     1
%define LOG_TEXT        32768       ; longest line of a log, in bytes
%define LOG_CAP         262144      ; bytes from which on a log is renamed and a new one begun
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

%define HELD_ROOM       1024        ; bytes of short answers that wait for company (output.*.asm)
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

%define ERROR_CHUNK         4096    ; most bytes of stderr per read
%define ERROR_TEXT          16384   ; bytes of it that are kept

; CTX: one running server. On Windows it has a thread that owns it, and the main
; thread and router.asm touch it under router_lock only, and only while
; router_ctx points at it. On Linux and macOS there is one thread, and no lock.
struc CTX
%ifdef WINDOWS
    .thread:        resq 1          ; the pump thread
    .process:       resq 1
    .job:           resq 1          ; kill-on-close job: the server cannot outlive the proxy
%else
    .following:     resq 1          ; the next of the servers that run or are being stopped (servers)
    .process:       resq 1          ; its process id, and that of the process group it leads; 0 when it does not run
    .companion:     resq 1          ; the process id of its companion, 0 for none
%endif
    .input:         resq 1          ; our end of the server's stdin, 0 once closed
    .output:        resq 1          ; our end of its stdout
    .errors:        resq 1          ; our end of its stderr
    .pid:           resq 1          ; its process id, for the log
    .state:         resd 1          ; STATE_*
    .cold:          resd 1          ; 1: the client's own initialize goes to this server
    .detached:      resd 1          ; 1: the router no longer knows it; its lines are dropped
    .stop:          resd 1          ; 1: the client left; stop
%ifdef WINDOWS
    .kicked:        resd 1          ; 1: a pump_kick is queued already
%else
    .launched:      resd 1          ; 1: its start was tried
%endif
    .stopping:      resd 1          ; 1: its stdin gets closed and .deadline runs
    .killed:        resd 1          ; 1: it did not leave in time (unix: 2 once it was ended by force)
    .ended:         resd 1          ; 1: its stdout has ended
    .errorsEnded:   resd 1          ; 1: its stderr has ended
%ifdef WINDOWS
    .reading:       resd 1          ; 1: a read of its stdout is pending
    .readingErrors: resd 1          ; 1: a read of its stderr is pending
    .writing:       resd 1          ; 1: a write to its stdin is pending
    .keepThread:    resd 1          ; 1: main waits on .thread, so the pump leaves it open
%else
    .gone:          resd 1          ; 1: its process has ended
                    resd 3
%endif
    .levelPending:  resd 1          ; 1: the answer to the replayed logging/setLevel is due
    .helloPending:  resd 1          ; 1: the answer to the proxy's own initialize is due
    .errorLength:   resd 1          ; bytes in .errorText
    .last:          resq 1          ; when a line last moved, in now_ms time
    .checkAt:       resq 1          ; when to look whether it is idle
    .deadline:      resq 1          ; when a stopping server is killed
    .first:         resq 1          ; queue sent before the client's lines (the handshake)
    .firstTail:     resq 1
    .queue:         resq 1          ; the client's lines, held back until STATE_READY
    .queueTail:     resq 1
    .current:       resq 1          ; the block being written
    .blockTaken:    resq 1          ; 1 while .block holds a line: backend_queue sets it, block_done clears it
    .asked:         resb IDS_size   ; client requests the server owes an answer
    .asking:        resb IDS_size   ; server requests the client owes an answer
    .lines:         resb LINEBUF_size
    .passing:       resq 1          ; lines in .lines that go to the client with the next write (pass_on):
    .passingEnd:    resq 1          ;   their first byte and their end, both 0 when there are none
%ifdef WINDOWS
    .overIn:        resb 32         ; OVERLAPPED; hEvent carries the CTX (free for *Ex calls)
    .overOut:       resb 32
    .overErrors:    resb 32
%endif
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
                                    ;   they are sent, and a system takes as long to give and take back a page
                                    ;   as for a quarter of everything else a call costs here
    .errorChunk:    resb ERROR_CHUNK ; what a read of stderr fills
    .errorText:     resb ERROR_TEXT ; the last bytes of stderr, to explain a crash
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

; ---- lazymcp's own functions, by file -------------------------------------------

%ifndef IN_TEXT
extern mem_copy, mem_equal, find_newline, utf8_check, put_decimal, put_padded, format
%endif
%ifndef IN_SYSTEM
extern put_utf8, chars_length, chars_copy, chars_is, system_message
extern memory_new, memory_free, memory_reserve, memory_commit, memory_shrink
%endif
%ifndef IN_JSON
extern json_space, json_value, json_next_key, json_next_member, json_member, json_message, json_text_equal
extern json_id_equal, json_escape, json_document
%endif
%ifndef IN_SHA256
extern sha256_begin, sha256_add, sha256_end
%endif
%ifndef IN_OPTIONS
extern options_read, options_spare, arguments_split, parse_minutes
%endif
%ifndef IN_COMMAND
extern options_open
%endif
%ifndef IN_PATHS
extern is_absolute, default_folder, path_join, path_open_name, full_path, ensure_parent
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
%ifndef IN_DISK
extern hash_chars, hash_file, cache_path, file_read, cache_store, log_append
%endif
%ifndef IN_OUTPUT
extern out_hold, out_release, out_submit, out_direct, out_write
%endif
%ifndef IN_REPLIES
extern reply_result, reply_cached, reply_error
%endif
%ifndef IN_ROUTER
extern router_lock, router_ctx, router_params, router_version, router_version_length
extern router_level, router_replay, router_greeted, idle_timeout, route_client, route_backend, router_forget, next_number
extern pass_end
%endif
%ifndef IN_BACKEND
extern backend_start, backend_queue, backend_fail, block_done, next_block, drop_queue, errors_keep
extern log_server, log_started, log_idle, log_exit, start_failed, exit_unexpected
extern text_disconnected, text_killed, text_too_long, text_companion, text_companion_failed
%endif
%ifndef IN_SERVER
extern server_begin, server_wake, backend_send, backend_stop, session_end
%endif

%endif ; LAZYMCP_INC

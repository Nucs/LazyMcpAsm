; =============================================================================
; router.asm - decides where every line goes, and holds the little that must
; outlive a message.
;
; Rules (client to server):
;   server/discover            answered here, always: "Method not found". It is
;                              Claude Code's probe for the 2026 protocol era;
;                              the servers behind this proxy are of the 2025
;                              era, and so is the handshake replayed to them.
;   initialize                 from the cache; on a miss the client's own line
;                              goes to a new server ("cold"), whose answer is kept
;   ping                       answered here, always
;   logging/setLevel           acknowledged here while no server runs, and
;                              replayed to every server started later
;   tools/list, prompts/list,  from the cache while no server runs (first page
;   resources/list, .../templates/list   only); a server's answer refreshes it
;   any request for a          "Method not found" while no server runs, which is
;   capability the server      what the server would say. Codex (0.135.0) asks
;   does not declare           every server for its resources, declared or not:
;                              in two weeks of December 2026 such requests started
;                              380 servers on one PC, for that one sentence.
;   anything else              starts the server when none runs
;
; A server is started for a request that needs it, and for nothing else: its
; on-backend-start companion's window opens at that moment. When a client
; starts to send something new at session start, the log shows it as
; "started (on demand: <method>)" and it belongs into this table.
;
; All state is under router_lock. The main thread routes the client's lines,
; a server's thread that server's lines.
; =============================================================================
%define IN_ROUTER
%include "lazymcp.inc"

%define INTERNAL_ERROR      (-32603)
%define METHOD_NOT_FOUND    (-32601)

TEXT default_version, "2025-06-18"      ; for a client that names no protocol version
TEXT key_version, "protocolVersion"
TEXT key_cursor, "cursor"

TEXT request_discover, "server/discover"
TEXT request_initialize, "initialize"
TEXT request_ping, "ping"
TEXT request_level, "logging/setLevel"
TEXT request_initialized, "notifications/initialized"
TEXT request_tools, "tools/list"
TEXT request_prompts, "prompts/list"
TEXT request_resources, "resources/list"
TEXT request_templates, "resources/templates/list"

TEXT family_resources, "resources"      ; a capability, and the methods "<name>/..." it brings
TEXT family_prompts, "prompts"
TEXT family_tasks, "tasks"
TEXT family_completion, "completion"
TEXT capability_completions, "completions"

TEXT empty_result, "{}"
TEXT text_not_found, "Method not found"
TEXT text_no_memory, "lazymcp: the MCP server could not be started: out of memory"
TEXT text_dropped, "dropped a client line that is not a JSON-RPC object while no backend runs"
TEXT text_rejected, "backend rejected the initialize handshake: %s"
TEXT text_rejected_reply, "lazymcp: the MCP server rejected the initialize handshake"
TEXT initialized_line, '{"jsonrpc":"2.0","method":"notifications/initialized"}', 10
TEXT level_id, '"lazymcp-setlevel-%u"'
TEXT level_line, '{"jsonrpc":"2.0","id":%s,"method":"logging/setLevel","params":%s}', 10

section .bss
alignb 8
global router_lock, router_ctx, router_params, router_version, router_version_length
global router_level, router_replay, router_greeted, idle_timeout
router_lock:            resq 1          ; SRWLOCK over everything below, and over a CTX in router_ctx
router_ctx:             resq 1          ; the running server, 0 in the waiting state
router_version:         resq 1          ; the protocol version of the client's initialize, without
router_version_length:  resq 1          ;   quotes: points into router_params, or at default_version
idle_timeout:           resq 1          ; milliseconds, 0 for never; set once by main.asm
request_counter:        resq 1          ; numbers the proxy's own requests
router_replay:          resd 1          ; 1: a new server must be told the log level
router_greeted:         resd 1          ; 1: the client has asked for more than a greeting contains, so its
                                        ;   next message may be hours away (main.asm)
alignb 8
router_params:          resb KEPT_size  ; "params" of the client's initialize, for its replays
router_level:           resb KEPT_size  ; "params" of its last logging/setLevel

section .text

; -----------------------------------------------------------------------------
; keep_text(kept, text, length) - replaces a text that must outlive its message.
;   rcx KEPT*, rdx text (0 for none), r8 length
; When a long text finds no memory it is kept as "none", which every reader
; handles: a handshake without the client's parameters still works.
; -----------------------------------------------------------------------------
PROC keep_text, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rdi, r8
    mov     rcx, [rbx + KEPT.owned]
    call    memory_free
    xor     eax, eax
    mov     [rbx + KEPT.owned], rax
    mov     [rbx + KEPT.text], rax
    mov     [rbx + KEPT.length], rax
    test    rsi, rsi
    jz      .done
    lea     rax, [rbx + KEPT.store]
    cmp     rdi, KEPT_ROOM
    jbe     .copy
    mov     rcx, rdi
    call    memory_new
    test    rax, rax
    jz      .done
    mov     [rbx + KEPT.owned], rax
.copy:
    mov     [rbx + KEPT.text], rax
    mov     [rbx + KEPT.length], rdi
    mov     rcx, rax
    mov     rdx, rsi
    mov     r8, rdi
    call    mem_copy
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; next_number() - numbers the proxy's own requests and pipes; never repeats
; within this process.
;   returns rax = 1, 2, 3, ...
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION next_number, 0
    mov     eax, 1
    lock xadd [request_counter], rax
    inc     rax
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; router_forget(ctx) - takes a server out of the routing: the next request
; starts a new one, and this one's late lines are dropped. router_lock is held.
;   rcx CTX*; its thread goes on and stops the server
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION router_forget, 1
    mov     dword [rcx + CTX.detached], 1
    cmp     [router_ctx], rcx
    jne     .done                       ; it was forgotten before
    mov     qword [router_ctx], 0
    xor     eax, eax                    ; the next server starts with its default log level
    cmp     qword [router_level + KEPT.text], 0
    setne   al
    mov     [router_replay], eax
.done:
    RETURN
ENDFUNCTION

; IF_METHOD name, label - jumps to `label` when the message's method (MSG* in
; rbx) has this name.
%macro IF_METHOD 2
    cmp     qword [rbx + MSG.methodLength], %1 %+ _length
    jne     %%other
    mov     rcx, [rbx + MSG.method]
    lea     rdx, [%1]
    mov     r8d, %1 %+ _length
    call    mem_equal
    test    eax, eax
    jnz     %2
%%other:
%endmacro

; IF_FAMILY name, label - the same when the method is "<name>/...".
%macro IF_FAMILY 2
    cmp     qword [rbx + MSG.methodLength], %1 %+ _length + 1
    jb      %%other
    mov     rcx, [rbx + MSG.method]
    cmp     byte [rcx + %1 %+ _length], '/'
    jne     %%other
    lea     rdx, [%1]
    mov     r8d, %1 %+ _length
    call    mem_equal
    test    eax, eax
    jnz     %2
%%other:
%endmacro

; -----------------------------------------------------------------------------
; route_client(line, length) - handles one line from the client.
;   rcx the line, rdx its length; a newline follows it in memory
; Never waits for a server or for the client. It reads the cache file, and it
; may start a server's thread. The caller ends the lookup (cache_close) when it
; has no more lines at hand.
; -----------------------------------------------------------------------------
PROC route_client, MSG_size, rbx, rsi, rdi, r12, r13, r14, r15
    mov     rsi, rcx                    ; rsi, rdi: the line
    mov     rdi, rdx
    lea     rbx, [LOCAL(0)]             ; rbx: its facts
    mov     rcx, rbx
    mov     rdx, rsi
    mov     r8, rdi
    call    json_message
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    cmp     qword [router_version], 0   ; a client may call before it has introduced itself
    jne     .versioned
    lea     rax, [default_version]
    mov     [router_version], rax
    mov     qword [router_version_length], default_version_length
.versioned:
    mov     r12, [router_ctx]           ; r12: the running server, or 0
    mov     eax, [rbx + MSG.kind]
    cmp     eax, MSG_REQUEST
    je      .request
    cmp     eax, MSG_NOTIFICATION
    je      .notification
    cmp     eax, MSG_RESPONSE
    je      .response
    test    r12, r12
    jnz     .pass                       ; the server may say what is wrong with it
    lea     rcx, [text_dropped]
    xor     edx, edx
    call    log_event
    jmp     .unlock

.response:                              ; the client answers something the server asked
    test    r12, r12
    jz      .unlock
    lea     rcx, [r12 + CTX.asking]
    mov     rdx, [rbx + MSG.id]
    mov     r8, [rbx + MSG.idLength]
    call    ids_take
    jmp     .pass

.notification:
    ; A server that does not run has nothing to be told; one started later gets
    ; its own handshake. The client's notifications/initialized only belongs to
    ; a server that the client itself initialized: after the proxy's handshake
    ; it would be a second one.
    test    r12, r12
    jz      .unlock
    cmp     dword [r12 + CTX.cold], 0
    jne     .pass
    IF_METHOD request_initialized, .unlock
.pass:
    mov     rcx, r12
    mov     rdx, rsi
    lea     r8, [rdi + 1]
    call    backend_queue
    jmp     .unlock

.request:
    IF_METHOD request_discover, .not_found
    IF_METHOD request_ping, .acknowledge
    IF_METHOD request_initialize, .initialize
    IF_METHOD request_level, .level
    mov     dword [router_greeted], 1
    xor     r14d, r14d                  ; r14, r15: the capability it needs, 0 when unknown
    mov     r13d, TAG_TOOLS             ; r13d: TAG_*, what to do with the answer
    IF_METHOD request_tools, .list
    lea     r14, [family_prompts]
    mov     r15d, family_prompts_length
    mov     r13d, TAG_PROMPTS
    IF_METHOD request_prompts, .list
    lea     r14, [family_resources]
    mov     r15d, family_resources_length
    mov     r13d, TAG_RESOURCES
    IF_METHOD request_resources, .list
    mov     r13d, TAG_TEMPLATES
    IF_METHOD request_templates, .list
    mov     r13d, TAG_NONE
    IF_FAMILY family_resources, .needs_capability
    lea     r14, [family_prompts]
    mov     r15d, family_prompts_length
    IF_FAMILY family_prompts, .needs_capability
    lea     r14, [family_tasks]
    mov     r15d, family_tasks_length
    IF_FAMILY family_tasks, .needs_capability
    lea     r14, [capability_completions]
    mov     r15d, capability_completions_length
    IF_FAMILY family_completion, .needs_capability
    test    r12, r12
    jnz     .send
    jmp     .start

.not_found:
    mov     r8d, METHOD_NOT_FOUND
    lea     r9, [text_not_found]
.error:
    mov     rcx, [rbx + MSG.id]
    mov     rdx, [rbx + MSG.idLength]
    call    reply_error
    jmp     .unlock
.acknowledge:
    mov     rcx, [rbx + MSG.id]
    mov     rdx, [rbx + MSG.idLength]
    lea     r8, [empty_result]
    mov     r9d, empty_result_length
    call    reply_result
    jmp     .unlock

.level:
    lea     rcx, [router_level]
    mov     rdx, [rbx + MSG.params]
    mov     r8, [rbx + MSG.paramsLength]
    call    keep_text
    mov     r13d, TAG_NONE
    test    r12, r12
    jnz     .send
    mov     dword [router_replay], 1
    jmp     .acknowledge

.initialize:
    mov     dword [router_greeted], 0
    lea     rcx, [router_params]
    mov     rdx, [rbx + MSG.params]
    mov     r8, [rbx + MSG.paramsLength]
    call    keep_text
    call    .read_version
    mov     r13d, TAG_INITIALIZE
    test    r12, r12
    jnz     .send
    call    .answer_from_cache
    test    eax, eax
    jnz     .unlock
    mov     ecx, 1                      ; cold: the client's own handshake goes to the server
    jmp     .start_server

.list:
    mov     rcx, [rbx + MSG.params]     ; only a first page is a complete answer
    test    rcx, rcx
    jz      .first_page
    mov     rdx, rcx
    add     rdx, [rbx + MSG.paramsLength]
    lea     r8, [key_cursor]
    mov     r9d, key_cursor_length
    call    json_member
    test    rax, rax
    jz      .first_page
    cmp     byte [rax], 'n'             ; "cursor":null is the first page
    je      .first_page
    mov     r13d, TAG_NONE
.first_page:
.needs_capability:
    test    r12, r12
    jnz     .send
    call    .answer_from_cache          ; TAG_NONE never has an answer
    test    eax, eax
    jnz     .unlock
    test    r14, r14
    jz      .start
    mov     rcx, r14
    mov     rdx, r15
    call    cache_lacks
    test    eax, eax
    jnz     .not_found

.start:
    xor     ecx, ecx
.start_server:
    mov     r14d, ecx
    call    cache_close                 ; the server may soon write a new one
    mov     ecx, r14d
    mov     rdx, rbx
    call    backend_start
    mov     r12, rax
    mov     r8d, INTERNAL_ERROR
    lea     r9, [text_no_memory]
    test    rax, rax
    jz      .error
.send:
    lea     rcx, [r12 + CTX.asked]
    mov     rdx, [rbx + MSG.id]
    mov     r8, [rbx + MSG.idLength]
    mov     r9d, r13d
    call    ids_add
    jmp     .pass

.unlock:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    LEAVE_PROC

.answer_from_cache:                     ; answers with what the cache has for r13d; eax = 1 when it could
    sub     rsp, 40
    lea     rcx, [router_version]
    call    cache_look
    mov     ecx, r13d
    call    cache_answer
    test    rax, rax
    jz      .miss
    mov     r8, rax
    mov     r9, rdx
    mov     rcx, [rbx + MSG.id]
    mov     rdx, [rbx + MSG.idLength]
    call    reply_cached
    mov     eax, 1
.miss:
    add     rsp, 40
    ret

.read_version:                          ; finds the version inside the params just kept
    sub     rsp, 40
    lea     rax, [default_version]
    mov     [router_version], rax
    mov     qword [router_version_length], default_version_length
    mov     rcx, [router_params + KEPT.text]
    test    rcx, rcx
    jz      .version_known
    mov     rdx, rcx
    add     rdx, [router_params + KEPT.length]
    lea     r8, [key_version]
    mov     r9d, key_version_length
    call    json_member
    test    rax, rax
    jz      .version_known
    cmp     byte [rax], '"'
    jne     .version_known
    sub     rdx, rax
    sub     rdx, 2
    jz      .version_known              ; "" is no version
    inc     rax
    mov     [router_version], rax
    mov     [router_version_length], rdx
.version_known:
    add     rsp, 40
    ret
ENDPROC

; -----------------------------------------------------------------------------
; session_end() - ends a session whose client has left: stops the server, waits
; until it is gone, and until the client has taken what was still on its way.
; -----------------------------------------------------------------------------
%define STOP_WAIT       10000           ; ms: longer than a server's thread needs to end it

PROC session_end, 0, rbx
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    xor     ebx, ebx                    ; rbx: the server's thread
    mov     rcx, [router_ctx]
    test    rcx, rcx
    jz      .stopped
    call    backend_stop
    mov     rbx, rax
.stopped:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    test    rbx, rbx
    jz      .flush
    mov     rcx, rbx
    mov     edx, STOP_WAIT
    call    WaitForSingleObject
    mov     rcx, rbx
    call    CloseHandle
.flush:
    call    out_finish
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; pass_on(ctx, line, length) - gives the client one of a server's lines, in one
; write with those before it when they lie right in front of it: what a server
; sent at once reaches the client at once. A write costs this process and the
; client some thousand cycles each, more than anything else about a short line.
;   rcx CTX*, rdx a whole line in its line buffer, newline included, r8 its
;   length
; It may go out only with the next line, so whoever calls this calls pass_end
; before the buffer changes, and before anything that must come after the line.
; -----------------------------------------------------------------------------
%define PASS_LIMIT      65536           ; bytes from which on a write waits for no further line: as much as
                                        ;   the client's pipe holds, so it can read while we go on

PROC pass_on, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, rdx
    lea     rdi, [rdx + r8]
    mov     rax, [rbx + CTX.passingEnd]
    cmp     rax, rdx                    ; a dropped line, or a carriage return, leaves a gap
    jne     .apart
    sub     rax, [rbx + CTX.passing]
    cmp     rax, PASS_LIMIT
    jb      .together
.apart:
    call    pass_end
    mov     [rbx + CTX.passing], rsi
.together:
    mov     [rbx + CTX.passingEnd], rdi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; pass_end(ctx) - sends the lines pass_on has collected, if any.
;   rcx CTX*; runs on the server's thread, without router_lock, and waits until
;   the client has taken them
; -----------------------------------------------------------------------------
PROC pass_end, 0
    mov     rax, [rcx + CTX.passing]
    mov     rdx, [rcx + CTX.passingEnd]
    xor     r8d, r8d
    mov     [rcx + CTX.passing], r8
    mov     [rcx + CTX.passingEnd], r8
    sub     rdx, rax
    jz      .none
    mov     rcx, rax
    call    out_write
.none:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; route_backend(ctx, line, length) - handles one line from a server.
;   rcx CTX*, rdx the line, r8 its length; a newline follows it in memory
; Runs on that server's thread, and may wait there for the client to read.
; Every line is passed on as it is, valid or not, except the answers to the
; proxy's own requests. The caller ends with pass_end when it has no more lines
; at hand.
; -----------------------------------------------------------------------------
%define B_MESSAGE       0
%define B_RECORD        ((MSG_size + 15) & ~15)
%define B_VERSION       (B_RECORD + RECORD_size)
%define VERSION_ROOM    128             ; a longer protocol version is not worth a cache entry

PROC route_backend, B_VERSION + VERSION_ROOM, rbx, rsi, rdi, r12, r13
    mov     r12, rcx
    mov     rsi, rdx
    mov     rdi, r8
    lea     rbx, [LOCAL(B_MESSAGE)]
    mov     rcx, rbx
    call    json_message
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    cmp     dword [r12 + CTX.detached], 0
    jne     .drop                       ; it is being stopped: the client was answered already
    call    GetTickCount64
    mov     [r12 + CTX.last], rax
    mov     r13d, TAG_NONE
    mov     eax, [rbx + MSG.kind]
    cmp     eax, MSG_REQUEST
    je      .request
    cmp     eax, MSG_RESPONSE
    jne     .pass

    cmp     dword [r12 + CTX.helloPending], 0
    je      .not_hello
    lea     rcx, [r12 + CTX.helloId]
    mov     rdx, [r12 + CTX.helloIdLength]
    mov     r8, [rbx + MSG.id]
    mov     r9, [rbx + MSG.idLength]
    call    json_id_equal
    test    eax, eax
    jnz     .hello
.not_hello:
    cmp     dword [r12 + CTX.levelPending], 0
    je      .not_level
    lea     rcx, [r12 + CTX.levelId]
    mov     rdx, [r12 + CTX.levelIdLength]
    mov     r8, [rbx + MSG.id]
    mov     r9, [rbx + MSG.idLength]
    call    json_id_equal
    test    eax, eax
    jz      .not_level
    mov     dword [r12 + CTX.levelPending], 0
.drop:                                  ; the client never asked for this one
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    LEAVE_PROC

.not_level:
    lea     rcx, [r12 + CTX.asked]
    mov     rdx, [rbx + MSG.id]
    mov     r8, [rbx + MSG.idLength]
    call    ids_take
    cmp     eax, TAG_NONE
    jle     .pass
    cmp     dword [rbx + MSG.failed], 0
    jne     .pass
    cmp     qword [rbx + MSG.result], 0
    je      .pass
    mov     r8, [router_version_length] ; copied under the lock: a new initialize replaces it
    cmp     r8, VERSION_ROOM
    ja      .pass
    mov     r13d, eax
    mov     [LOCAL(B_RECORD + RECORD.versionLength)], r8
    lea     rcx, [LOCAL(B_VERSION)]
    mov     [LOCAL(B_RECORD + RECORD.version)], rcx
    mov     rdx, [router_version]
    call    mem_copy
    jmp     .pass
.request:                               ; the server asks the client: it is not idle until answered
    lea     rcx, [r12 + CTX.asking]
    mov     rdx, [rbx + MSG.id]
    mov     r8, [rbx + MSG.idLength]
    mov     r9d, TAG_NONE
    call    ids_add
.pass:
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, r12
    mov     rdx, rsi
    lea     r8, [rdi + 1]
    call    pass_on
    test    r13d, r13d
    jz      .done
    mov     rcx, r12
    call    pass_end                    ; first the client, then the disk
    call    .record
.done:
    LEAVE_PROC

.hello:                                 ; the server answered the proxy's own initialize
    mov     dword [r12 + CTX.helloPending], 0
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, r12
    call    pass_end                    ; what the server said before that goes before what follows from it
    cmp     dword [rbx + MSG.failed], 0
    jne     .rejected
    cmp     qword [rbx + MSG.result], 0
    je      .rejected
    mov     rcx, r12
    call    handshake_done
    mov     r8, [r12 + CTX.versionLength]
    test    r8, r8
    jz      .done
    mov     [LOCAL(B_RECORD + RECORD.versionLength)], r8
    lea     rcx, [r12 + CTX.version]
    mov     [LOCAL(B_RECORD + RECORD.version)], rcx
    mov     r13d, TAG_INITIALIZE        ; a live answer keeps the cache current
    call    .record
    jmp     .done
.rejected:
    mov     [LOCAL(B_RECORD)], rsi
    mov     eax, 300
    cmp     rdi, rax
    cmova   rdi, rax
    mov     [LOCAL(B_RECORD + 8)], rdi
    lea     rcx, [text_rejected]
    lea     rdx, [LOCAL(B_RECORD)]
    call    log_event
    mov     rcx, r12
    lea     rdx, [text_rejected_reply]
    call    backend_fail
    mov     dword [r12 + CTX.stop], 2   ; its thread stops it, without a further word in the log
    jmp     .done

.record:                                ; r13d: TAG_*; the version is in the record already
    sub     rsp, 40
    %define RECORD_AT(field) rsp + 48 + LOCALS + B_RECORD + RECORD. %+ field
    lea     rax, [r12 + CTX.fingerprint]
    mov     [RECORD_AT(fingerprint)], rax
    mov     [RECORD_AT(tag)], r13
    mov     rax, [rbx + MSG.result]
    mov     [RECORD_AT(result)], rax
    mov     rax, [rbx + MSG.resultLength]
    mov     [RECORD_AT(resultLength)], rax
    lea     rcx, [RECORD_AT(fingerprint)]
    call    cache_record
    add     rsp, 40
    ret
ENDPROC

; -----------------------------------------------------------------------------
; handshake_done(ctx) - completes the proxy's handshake with a server it
; started: tells it so, repeats the client's log level, and releases the lines
; that waited.
;   rcx CTX*; runs on its thread
; -----------------------------------------------------------------------------
PROC handshake_done, 40, rbx, rsi, rdi
    mov     rbx, rcx
    lea     rcx, [router_lock]
    call    AcquireSRWLockExclusive
    mov     ecx, initialized_line_length
    call    block_new
    test    rax, rax
    jz      .level
    mov     rsi, rax
    mov     qword [rsi + BLOCK.length], initialized_line_length
    lea     rcx, [rsi + BLOCK.data]
    lea     rdx, [initialized_line]
    mov     r8d, initialized_line_length
    call    mem_copy
    call    .append
.level:
    cmp     dword [router_replay], 0
    je      .ready
    cmp     qword [router_level + KEPT.text], 0
    je      .ready
    call    next_number
    mov     [LOCAL(0)], rax
    lea     rcx, [rbx + CTX.levelId]
    lea     rdx, [rcx + 48]
    lea     r8, [level_id]
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [rbx + CTX.levelId]
    sub     rax, rcx
    mov     [rbx + CTX.levelIdLength], rax
    mov     [LOCAL(0)], rcx
    mov     [LOCAL(8)], rax
    mov     rax, [router_level + KEPT.text]
    mov     [LOCAL(16)], rax
    mov     rdi, [router_level + KEPT.length]
    mov     [LOCAL(24)], rdi
    add     rdi, 160
    mov     rcx, rdi
    call    block_new
    test    rax, rax
    jz      .ready
    mov     rsi, rax
    lea     rcx, [rsi + BLOCK.data]
    lea     rdx, [rcx + rdi]
    lea     r8, [level_line]
    lea     r9, [LOCAL(0)]
    call    format
    lea     rcx, [rsi + BLOCK.data]
    sub     rax, rcx
    mov     [rsi + BLOCK.length], rax
    call    .append
    mov     dword [rbx + CTX.levelPending], 1
.ready:
    mov     dword [rbx + CTX.state], STATE_READY
    lea     rcx, [router_lock]
    call    ReleaseSRWLockExclusive
    mov     rcx, rbx
    call    backend_send
    LEAVE_PROC

.append:                                ; puts block rsi behind the ones sent before the client's lines
    mov     rax, [rbx + CTX.firstTail]
    test    rax, rax
    jz      .only
    cmp     qword [rbx + CTX.first], 0
    je      .only
    mov     [rax + BLOCK.next], rsi
    jmp     .appended
.only:
    mov     [rbx + CTX.first], rsi
.appended:
    mov     [rbx + CTX.firstTail], rsi
    ret
ENDPROC

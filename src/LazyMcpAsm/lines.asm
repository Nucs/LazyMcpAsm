; =============================================================================
; lines.asm - the three small containers: the line buffer a pipe is read into
; (LINEBUF), the blocks that queue for a pipe (BLOCK) and the table of request
; ids that wait for an answer (IDS). Each owner frees its own.
; =============================================================================
%define IN_LINES
%include "lazymcp.inc"

section .text

; -----------------------------------------------------------------------------
; lines_room(buffer) - makes room for the next read.
;   rcx LINEBUF*
;   returns rax = where to read to and rdx = the bytes of room, or rax = 0 when a
;   line grew past LINE_LIMIT or memory ran out: the stream cannot be followed any
;   further then.
; The room is at least LINE_ROOM. Only memory that the owner lent has less: at
; least one byte, because a line that fills it moves to memory of the buffer's
; own. That is on purpose: Windows touches every page of the room a read is
; given, however little arrives.
; -----------------------------------------------------------------------------
PROC lines_room, 0, rbx, rsi, rdi, r12, r13
    mov     rbx, rcx
    xor     r13d, r13d                  ; r12, r13: bytes that have to move from lent memory
    mov     rax, [rbx + LINEBUF.base]
    mov     rcx, [rbx + LINEBUF.lent]
    test    rax, rax
    jz      .empty
    cmp     rax, rcx
    jne     .own
    add     rcx, LINE_LENT
    cmp     [rbx + LINEBUF.end], rcx
    jb      .ready
    jmp     .reserve
.empty:
    test    rcx, rcx
    jz      .reserve
    mov     [rbx + LINEBUF.base], rcx
    mov     [rbx + LINEBUF.start], rcx
    mov     [rbx + LINEBUF.scan], rcx
    mov     [rbx + LINEBUF.end], rcx
    mov     qword [rbx + LINEBUF.committed], LINE_LENT
    jmp     .ready
.reserve:
    xor     ecx, ecx
    mov     edx, LINE_LIMIT             ; an address range, not memory: committed as it is needed
    mov     r8d, MEM_RESERVE
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    test    rax, rax
    jz      .none
    mov     r12, [rbx + LINEBUF.start]  ; all zero in an empty buffer: nothing moves then
    mov     r13, [rbx + LINEBUF.end]
    sub     r13, r12
    mov     rcx, [rbx + LINEBUF.scan]
    sub     rcx, r12
    add     rcx, rax
    mov     [rbx + LINEBUF.scan], rcx
    mov     [rbx + LINEBUF.base], rax
    mov     [rbx + LINEBUF.start], rax
    add     rax, r13
    mov     [rbx + LINEBUF.end], rax
    mov     qword [rbx + LINEBUF.committed], 0
.own:
    mov     rsi, [rbx + LINEBUF.end]
    sub     rsi, [rbx + LINEBUF.base]   ; bytes in use
    add     rsi, LINE_ROOM              ; what must be committed at least
    mov     rdi, [rbx + LINEBUF.committed]
    cmp     rsi, rdi
    jbe     .ready
    lea     rax, [rdi * 2]              ; double, so a long line costs few calls
    cmp     rsi, rax
    cmovb   rsi, rax
    add     rsi, LINE_ROOM - 1
    and     rsi, -LINE_ROOM
    cmp     rsi, LINE_LIMIT
    ja      .none
    mov     rcx, [rbx + LINEBUF.base]
    add     rcx, rdi
    mov     rdx, rsi
    sub     rdx, rdi
    mov     r8d, MEM_COMMIT
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    test    rax, rax
    jz      .none
    mov     [rbx + LINEBUF.committed], rsi
    mov     rcx, [rbx + LINEBUF.start]
    mov     rdx, r12
    mov     r8, r13
    call    mem_copy
.ready:
    mov     rax, [rbx + LINEBUF.end]
    mov     rdx, [rbx + LINEBUF.base]
    add     rdx, [rbx + LINEBUF.committed]
    sub     rdx, rax
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; lines_next(buffer) - takes the next complete line out of the buffer. Empty
; lines are skipped; one carriage return before the newline is dropped.
;   rcx LINEBUF*
;   returns rax = the line and rdx = its length, or rax = 0 when no complete
;   line is left. The byte after the line is a newline, so (rax, rdx + 1) can
;   be passed on as it is. The line stays valid until lines_compact.
; -----------------------------------------------------------------------------
PROC lines_next, 0, rbx
    mov     rbx, rcx
.next:
    mov     rcx, [rbx + LINEBUF.scan]
    mov     rdx, [rbx + LINEBUF.end]
    call    find_newline
    test    rax, rax
    jz      .none
    mov     rcx, [rbx + LINEBUF.start]
    lea     rdx, [rax + 1]
    mov     [rbx + LINEBUF.start], rdx
    mov     [rbx + LINEBUF.scan], rdx
    mov     rdx, rax
    sub     rdx, rcx
    jz      .next
    cmp     byte [rax - 1], 13
    jne     .line
    mov     byte [rax - 1], 10          ; the newline moves up one byte
    dec     rdx
    jz      .next
.line:
    mov     rax, rcx
    LEAVE_PROC
.none:                                  ; the rest was searched: do not search it again
    mov     rax, [rbx + LINEBUF.end]
    mov     [rbx + LINEBUF.scan], rax
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; lines_compact(buffer) - makes the room of the lines taken so far available
; again; call it when lines_next has nothing left. After a very long line it
; also gives the memory beyond LINE_KEEP back, so one large screenshot does not
; stay for the rest of a server's life.
;   rcx LINEBUF*
; -----------------------------------------------------------------------------
PROC lines_compact, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + LINEBUF.base]
    mov     rdx, [rbx + LINEBUF.start]
    cmp     rcx, rdx
    je      .done                       ; nothing was taken: the line is still growing
    mov     r8, [rbx + LINEBUF.end]
    sub     r8, rdx                     ; the start of the next line
    call    mem_copy                    ; down, so a forward copy is right
    mov     [rbx + LINEBUF.end], rax
    mov     [rbx + LINEBUF.scan], rax   ; it holds no newline, or it would have been taken
    mov     rcx, [rbx + LINEBUF.base]
    mov     [rbx + LINEBUF.start], rcx
    cmp     rax, rcx
    jne     .done
    mov     rdx, [rbx + LINEBUF.committed]
    sub     rdx, LINE_KEEP
    jbe     .done
    add     rcx, LINE_KEEP
    mov     r8d, MEM_DECOMMIT
    call    VirtualFree
    mov     qword [rbx + LINEBUF.committed], LINE_KEEP
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; lines_rest(buffer) - takes what is left when the stream has ended: a last
; line without a newline. A newline is put behind it.
;   rcx LINEBUF*
;   returns rax = the line and rdx = its length, or rax = 0 for nothing left
; -----------------------------------------------------------------------------
PROC lines_rest, 0, rbx
    mov     rbx, rcx
    mov     rax, [rbx + LINEBUF.end]
    cmp     rax, [rbx + LINEBUF.start]
    je      .none                       ; also when the buffer was never used
    call    lines_room                  ; one more byte must be writable
    test    rax, rax
    jz      .none
    mov     byte [rax], 10
    mov     rdx, rax
    mov     rax, [rbx + LINEBUF.start]
    sub     rdx, rax
    mov     rcx, [rbx + LINEBUF.end]
    mov     [rbx + LINEBUF.start], rcx
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; lines_free(buffer) - gives the whole buffer back. Lines taken from it are
; gone with it. The buffer can be used again right away; memory its owner lent it
; stays lent.
;   rcx LINEBUF*, also one that was never used
; -----------------------------------------------------------------------------
PROC lines_free, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + LINEBUF.base]
    cmp     rcx, [rbx + LINEBUF.lent]
    je      .emptied
    call    memory_free
.emptied:
    xor     eax, eax
    mov     [rbx + LINEBUF.base], rax
    mov     [rbx + LINEBUF.committed], rax
    mov     [rbx + LINEBUF.start], rax
    mov     [rbx + LINEBUF.scan], rax
    mov     [rbx + LINEBUF.end], rax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; block_new(bytes) - an empty block with room for a message.
;   rcx bytes of room behind .data
;   returns rax = BLOCK* (zeroed; the owner frees it with memory_free), or 0
; -----------------------------------------------------------------------------
PROC block_new, 0
    add     rcx, BLOCK_size
    call    memory_new
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ids_find - looks an id up.
;   rcx IDS*, rdx the id as written, r8 its length
;   returns rax = its ID entry, or 0
; -----------------------------------------------------------------------------
PROC ids_find, 0, rbx, rsi, r12, r13
    mov     rbx, [rcx + IDS.base]
    mov     rsi, [rcx + IDS.used]
    add     rsi, rbx
    mov     r12, rdx
    mov     r13, r8
.next:
    cmp     rbx, rsi
    jae     .none
    lea     rcx, [rbx + ID.text]
    mov     rdx, [rbx + ID.length]
    mov     r8, r12
    mov     r9, r13
    call    json_id_equal
    test    eax, eax
    jnz     .found
    mov     eax, [rbx + ID.size]
    add     rbx, rax
    jmp     .next
.found:
    mov     rax, rbx
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ids_add(table, id, length, tag) - remembers that an id waits for an answer.
; An id that is already there is replaced: a client that uses one twice gets
; one answer, and must not leave an entry that keeps the server alive.
;   rcx IDS*, rdx the id as written, r8 its length, r9d TAG_*
;   returns eax = 1, or 0 when there is no memory (the id is then not known)
; -----------------------------------------------------------------------------
PROC ids_add, 0, rbx, rsi, rdi, r12, r13, r14
    mov     rbx, rcx
    mov     r12, rdx
    mov     r13, r8
    mov     r14d, r9d
    call    ids_take
    lea     rsi, [r13 + ID_size + 7]
    and     rsi, -8                     ; the entry's size
    mov     rdi, [rbx + IDS.used]
    add     rdi, rsi
    cmp     rdi, [rbx + IDS.capacity]
    jbe     .fits
    lea     rdi, [rdi * 2 + 4095]       ; at least double, in whole pages
    and     rdi, -4096
    mov     rcx, rdi
    call    memory_new
    test    rax, rax
    jz      .done
    mov     [rbx + IDS.capacity], rdi
    mov     rdi, rax
    mov     rcx, rax
    mov     rdx, [rbx + IDS.base]
    mov     r8, [rbx + IDS.used]
    call    mem_copy
    mov     rcx, [rbx + IDS.base]
    mov     [rbx + IDS.base], rdi
    call    memory_free
.fits:
    mov     rdi, [rbx + IDS.base]
    add     rdi, [rbx + IDS.used]
    mov     [rdi + ID.size], esi
    mov     [rdi + ID.tag], r14d
    mov     [rdi + ID.length], r13
    lea     rcx, [rdi + ID.text]
    mov     rdx, r12
    mov     r8, r13
    call    mem_copy
    add     [rbx + IDS.used], rsi
    inc     qword [rbx + IDS.count]
    mov     eax, 1
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ids_take(table, id, length) - forgets an id, because its answer has come.
;   rcx IDS*, rdx the id as written, r8 its length
;   returns eax = the tag it was added with, or -1 when nobody waits for it
; -----------------------------------------------------------------------------
PROC ids_take, 0, rbx, rsi
    mov     rbx, rcx
    call    ids_find
    test    rax, rax
    jz      .none
    mov     esi, [rax + ID.tag]
    mov     r8, [rbx + IDS.base]
    add     r8, [rbx + IDS.used]
    mov     r9d, [rax + ID.size]
    sub     [rbx + IDS.used], r9
    dec     qword [rbx + IDS.count]
    mov     rcx, rax                    ; close the gap
    lea     rdx, [rax + r9]
    sub     r8, rdx
    call    mem_copy
    mov     eax, esi
    LEAVE_PROC
.none:
    mov     eax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ids_clear(table) - forgets every id and gives the memory back.
;   rcx IDS*
; -----------------------------------------------------------------------------
PROC ids_clear, 0, rbx
    mov     rbx, rcx
    mov     rcx, [rbx + IDS.base]
    call    memory_free
    xor     eax, eax
    mov     [rbx + IDS.base], rax
    mov     [rbx + IDS.used], rax
    mov     [rbx + IDS.capacity], rax
    mov     [rbx + IDS.count], rax
    LEAVE_PROC
ENDPROC

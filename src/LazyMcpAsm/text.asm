; =============================================================================
; text.asm - bytes, numbers, UTF-16 and memory: the helpers everything else
; stands on. None of them keeps state.
; =============================================================================
%define IN_TEXT
%include "lazymcp.inc"

section .rodata
align 16
newlines:   times 16 db 10
spaces:     times 16 db ' '
not_ascii:  times 8 dw 0xFF80               ; the bits no ASCII character has

section .text

; -----------------------------------------------------------------------------
; mem_copy(dst, src, length) - copies forward, so it also moves bytes down
; within one buffer (dst below src). Moving them up would repeat the start.
;   rcx dst, rdx src, r8 length (0 is fine)
;   returns rax = dst + length, ready for the next piece
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION mem_copy, 3, rsi, rdi
    mov     rdi, rcx
    mov     rsi, rdx
    mov     rcx, r8
    rep movsb                           ; fast on every CPU of the last decade, and one line
    mov     rax, rdi
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; mem_equal(a, b, length) - compares two byte ranges.
;   rcx a, rdx b, r8 length
;   returns eax = 1 when every byte is the same (also for length 0), else 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION mem_equal, 3
.large:                                 ; 64 bytes a step: cache_scan compares answers of 46 KB
    cmp     r8, 64
    jb      .block
    movdqu  xmm0, [rcx]
    movdqu  xmm1, [rdx]
    pcmpeqb xmm0, xmm1
    movdqu  xmm1, [rcx + 16]
    movdqu  xmm2, [rdx + 16]
    pcmpeqb xmm1, xmm2
    movdqu  xmm2, [rcx + 32]
    movdqu  xmm3, [rdx + 32]
    pcmpeqb xmm2, xmm3
    movdqu  xmm3, [rcx + 48]
    movdqu  xmm4, [rdx + 48]
    pcmpeqb xmm3, xmm4
    pand    xmm0, xmm1
    pand    xmm2, xmm3
    pand    xmm0, xmm2
    pmovmskb eax, xmm0
    cmp     eax, 0xFFFF
    jne     .differ
    add     rcx, 64
    add     rdx, 64
    sub     r8, 64
    jmp     .large
.block:
    cmp     r8, 16
    jb      .tail
    movdqu  xmm0, [rcx]
    movdqu  xmm1, [rdx]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    cmp     eax, 0xFFFF
    jne     .differ
    add     rcx, 16
    add     rdx, 16
    sub     r8, 16
    jmp     .block
.tail:
    test    r8, r8
    jz      .same
    mov     al, [rcx]
    cmp     al, [rdx]
    jne     .differ
    inc     rcx
    inc     rdx
    dec     r8
    jmp     .tail
.same:
    mov     eax, 1
    RETURN
.differ:
    xor     eax, eax
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; find_newline(from, end) - finds the next line feed. It reads 64 bytes at a
; time but never past `end`: the bytes after it may not be committed.
;   rcx from, rdx end
;   returns rax = the line feed's address, or 0 when there is none
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION find_newline, 2
    movdqa  xmm1, [newlines]
.large:
    lea     rax, [rcx + 64]
    cmp     rax, rdx
    ja      .block
    movdqu  xmm0, [rcx]
    movdqu  xmm2, [rcx + 16]
    movdqu  xmm3, [rcx + 32]
    movdqu  xmm4, [rcx + 48]
    pcmpeqb xmm0, xmm1
    pcmpeqb xmm2, xmm1
    pcmpeqb xmm3, xmm1
    pcmpeqb xmm4, xmm1
    por     xmm0, xmm2
    por     xmm3, xmm4
    por     xmm0, xmm3
    pmovmskb eax, xmm0
    test    eax, eax
    jnz     .block                      ; one of the four has it
    add     rcx, 64
    jmp     .large
.block:
    lea     rax, [rcx + 16]
    cmp     rax, rdx
    ja      .tail
    movdqu  xmm0, [rcx]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    test    eax, eax
    jnz     .found
    add     rcx, 16
    jmp     .block
.found:
    bsf     eax, eax
    add     rax, rcx
    RETURN
.tail:
    cmp     rcx, rdx
    jae     .none
    cmp     byte [rcx], 10
    je      .here
    inc     rcx
    jmp     .tail
.here:
    mov     rax, rcx
    RETURN
.none:
    xor     eax, eax
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; utf8_check(text, length) - tells whether bytes are UTF-8, and whether there
; are control characters among them. For text that is passed on as it is: a
; strict client ends its session at a line that is no UTF-8, and a line break
; inside an answer would cut the answer in two.
;   rcx text, rdx length; nothing behind it is read
;   returns eax = 1 when every character is well-formed (none cut off, none
;   written with more bytes than it needs, no half of a surrogate pair), else 0;
;   and edx = 1 when there is a byte below 0x20, else 0. edx means nothing when
;   eax is 0.
; 64 ASCII bytes take about four cycles, so a cache file of 92 KB takes two to
; three microseconds; other characters take some 20 cycles each.
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION utf8_check, 2
    add     rdx, rcx                    ; rdx: the end
    movdqa  xmm5, [spaces]
    movdqa  xmm4, xmm5                  ; xmm4: spaces, or whatever smaller bytes have been seen
    xor     r8d, r8d                    ; r8d: 1 when one was seen among the last few bytes
.block:
    lea     rax, [rcx + 64]
    cmp     rax, rdx
    ja      .sixteen
    movdqu  xmm0, [rcx]
    movdqu  xmm1, [rcx + 16]
    movdqu  xmm2, [rcx + 32]
    movdqu  xmm3, [rcx + 48]
    pminub  xmm4, xmm0
    pminub  xmm4, xmm1
    pminub  xmm4, xmm2
    pminub  xmm4, xmm3
    por     xmm0, xmm1
    por     xmm2, xmm3
    por     xmm0, xmm2
    pmovmskb eax, xmm0
    test    eax, eax
    jnz     .sixteen                    ; one of them is not ASCII
    add     rcx, 64
    jmp     .block
.sixteen:
    lea     rax, [rcx + 16]
    cmp     rax, rdx
    ja      .one
    movdqu  xmm0, [rcx]
    pminub  xmm4, xmm0
    pmovmskb eax, xmm0
    test    eax, eax
    jnz     .found
    add     rcx, 16
    jmp     .block
.found:
    bsf     eax, eax
    add     rcx, rax
    jmp     .character
.one:                                   ; fewer than 16 bytes are left
    cmp     rcx, rdx
    jae     .done
    movzx   eax, byte [rcx]
    cmp     eax, 0x80
    jae     .character
    inc     rcx
    cmp     eax, ' '
    jae     .one
    mov     r8d, 1
    jmp     .one

.character:                             ; two to four bytes: rcx is at the first
    movzx   eax, byte [rcx]
    inc     rcx
    mov     r9d, 0x80                   ; r9d: the first character that needs so many bytes
    mov     r10d, 1                     ; r10d: how many follow
    cmp     eax, 0xC0
    jb      .no                         ; one that follows, with nothing before it
    cmp     eax, 0xE0
    jb      .two
    cmp     eax, 0xF0
    jb      .three
    cmp     eax, 0xF8
    jae     .no
    and     eax, 0x07
    mov     r9d, 0x10000
    mov     r10d, 3
    jmp     .follow
.three:
    and     eax, 0x0F
    mov     r9d, 0x800
    mov     r10d, 2
    jmp     .follow
.two:
    and     eax, 0x1F
.follow:
    cmp     rcx, rdx
    jae     .no                         ; cut off
    movzx   r11d, byte [rcx]
    inc     rcx
    xor     r11d, 0x80                  ; 10xxxxxx becomes the six bits it carries
    cmp     r11d, 0x40
    jae     .no
    shl     eax, 6
    or      eax, r11d
    dec     r10d
    jnz     .follow
    cmp     eax, r9d
    jb      .no
    cmp     eax, 0x110000
    jae     .no
    shr     eax, 11
    cmp     eax, 0xD800 >> 11           ; D800 to DFFF
    je      .no
    cmp     rcx, rdx
    jae     .done
    cmp     byte [rcx], 0x80            ; they rarely come alone
    jae     .character
    jmp     .block
.done:
    pcmpeqb xmm4, xmm5
    pmovmskb edx, xmm4
    xor     edx, 0xFFFF
    or      edx, r8d
    cmp     edx, 1
    sbb     edx, edx
    inc     edx                         ; 1 for anything but 0
    mov     eax, 1
    RETURN
.no:
    xor     eax, eax
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; put_decimal(dst, value) - writes an unsigned number in decimal, at most 20
; bytes.
;   rcx dst, rdx value
;   returns rax = the byte after the last digit
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION put_decimal, 2
    mov     r8d, 1                      ; at least one digit: "0" for zero
    jmp     put_digits
ENDFUNCTION

; -----------------------------------------------------------------------------
; put_padded(dst, value, digits) - the same with leading zeros, for dates.
;   rcx dst, rdx value, r8d least number of digits (at most 20)
;   returns rax = the byte after the last digit; a longer value is not cut
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION put_padded, 3
put_digits:
    mov     rax, rdx
    lea     r9, [rsp + 40]              ; the caller's shadow space is ours: 32 bytes of scratch
    mov     r10d, 10
.digit:
    xor     edx, edx
    div     r10
    add     dl, '0'
    dec     r9
    mov     [r9], dl
    dec     r8d
    test    rax, rax
    jnz     .digit
    test    r8d, r8d
    jg      .digit                      ; rax is 0 now, so this writes the leading zeros
    lea     r8, [rsp + 40]
.copy:
    mov     al, [r9]
    mov     [rcx], al
    inc     rcx
    inc     r9
    cmp     r9, r8
    jb      .copy
    mov     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; put_utf8(dst, wide, count) - converts UTF-16 to UTF-8. An unpaired surrogate
; becomes U+FFFD, as in .NET, so fingerprints match the C# proxy's.
;   rcx dst (3 bytes of room per character), rdx wide text, r8 characters
;   returns rax = the byte after the last one written
; Paths and command lines are ASCII nearly always, and then Windows is not asked:
; its converter would be the first use of that code, and of its pages, in a
; session's start.
; -----------------------------------------------------------------------------
PROC put_utf8, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rdi, r8
    movdqa  xmm2, [not_ascii]
    pxor    xmm3, xmm3
.eight:
    cmp     rdi, 8
    jb      .one
    movdqu  xmm0, [rsi]
    movdqa  xmm1, xmm0
    pand    xmm1, xmm2
    pcmpeqw xmm1, xmm3
    pmovmskb eax, xmm1
    cmp     eax, 0xFFFF
    jne     .windows
    packuswb xmm0, xmm0
    movq    [rbx], xmm0
    add     rbx, 8
    add     rsi, 16
    sub     rdi, 8
    jmp     .eight
.one:
    test    rdi, rdi
    jz      .done
    movzx   eax, word [rsi]
    cmp     eax, 0x80
    jae     .windows
    mov     [rbx], al
    inc     rbx
    add     rsi, 2
    dec     rdi
    jmp     .one
.windows:                               ; the rest, from the first eight that are not all ASCII
    lea     rax, [rdi + rdi * 2]
    mov     [ARG(6)], rax               ; room, in bytes
    mov     [ARG(5)], rbx               ; destination
    mov     ecx, CP_UTF8
    xor     edx, edx
    mov     r8, rsi
    mov     r9d, edi
    mov     qword [ARG(7)], 0
    mov     qword [ARG(8)], 0
    call    WideCharToMultiByte
    add     rbx, rax
.done:
    mov     rax, rbx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; ntdll_function(slot, name) - finds a function of ntdll.dll that kernel32 has
; no equal for. ntdll is in every process, but which of its newer functions are
; there depends on the Windows, so they are asked for by name and not imported:
; a missing import would keep the program from starting.
;   rcx address of a number that keeps the answer, 0 before the first call,
;   rdx the function's name (ASCII, terminated)
;   returns rax = its address, or 1 when this Windows does not have it
; -----------------------------------------------------------------------------
PROC ntdll_function, 8, rbx, rsi
    mov     rax, [rcx]
    test    rax, rax
    jnz     .known
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rcx, [__imp_NtReadFile]     ; any function of ntdll's says where ntdll is, and Windows needs no
    lea     rdx, [LOCAL(0)]             ;   name for that
    call    RtlPcToFileHeader
    mov     rcx, rax
    mov     rdx, rsi
    call    GetProcAddress
    cmp     rax, 1
    adc     rax, 0                      ; 0 becomes 1, so that it is not looked for again
    mov     [rbx], rax
.known:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; widen(dst, bytes, length) - turns ASCII into UTF-16 and terminates it. For
; text this program made itself; anything above 127 would come out wrong.
;   rcx dst (2 bytes per character plus 2), rdx bytes, r8 length
;   returns rax = address of the terminator
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION widen, 3
.next:
    test    r8, r8
    jz      .done
    movzx   eax, byte [rdx]
    mov     [rcx], ax
    inc     rdx
    add     rcx, 2
    dec     r8
    jmp     .next
.done:
    mov     word [rcx], 0
    mov     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; wide_length(wide) - counts the characters before the terminator.
;   rcx wide text, terminated
;   returns rax = characters
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION wide_length, 1
    mov     rax, rcx
.next:
    cmp     word [rax], 0
    je      .done
    add     rax, 2
    jmp     .next
.done:
    sub     rax, rcx
    shr     rax, 1
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; wide_copy(dst, src) - copies terminated wide text, the terminator included.
;   rcx dst (the caller made it large enough), rdx src
;   returns rax = address of the terminator in dst, to append at
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION wide_copy, 2
.next:
    movzx   eax, word [rdx]
    mov     [rcx], ax
    test    eax, eax
    jz      .done
    add     rcx, 2
    add     rdx, 2
    jmp     .next
.done:
    mov     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; wide_is(wide, ascii) - compares wide text with a literal, case included.
;   rcx wide text, rdx ASCII text, both terminated
;   returns eax = 1 when they are the same, else 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION wide_is, 2
.next:
    movzx   eax, word [rcx]
    movzx   r8d, byte [rdx]
    cmp     eax, r8d
    jne     .no
    test    eax, eax
    jz      .yes
    add     rcx, 2
    inc     rdx
    jmp     .next
.yes:
    mov     eax, 1
    RETURN
.no:
    xor     eax, eax
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; format(dst, end, template, arguments) - a small printf for the log and for
; error answers. It never writes past `end`: text is cut there, and a number
; that might not fit is left out.
;   rcx dst, rdx end of the room, r8 template (ASCII, terminated),
;   r9 arguments, 8 bytes each, taken in order by:
;     %u  an unsigned 64-bit number
;     %i  a signed 32-bit number
;     %s  two arguments: UTF-8 text and its length
;     %w  terminated wide text, written as UTF-8
;   returns rax = the byte after the last one written (no terminator)
;   Footgun: any other letter after % is read as %w and takes a pointer.
; -----------------------------------------------------------------------------
PROC format, 0, rbx, rsi, rdi, r12, r13
    mov     rdi, rcx
    mov     r12, rdx
    mov     rsi, r8
    mov     rbx, r9
.next:
    movzx   eax, byte [rsi]
    inc     rsi
    test    al, al
    jz      .done
    cmp     al, '%'
    je      .argument
    cmp     rdi, r12
    jae     .next                       ; no room: read on, so the arguments stay in step
    stosb
    jmp     .next
.argument:
    movzx   eax, byte [rsi]
    inc     rsi
    cmp     al, 'u'
    je      .unsigned
    cmp     al, 'i'
    je      .signed
    cmp     al, 's'
    je      .bytes

    mov     r13, [rbx]                  ; %w
    add     rbx, 8
    mov     rcx, r13
    call    wide_length
    mov     r8, rax
    mov     rax, r12
    sub     rax, rdi
    xor     edx, edx
    mov     ecx, 3
    div     rcx                         ; characters that fit whatever they are
    cmp     r8, rax
    cmova   r8, rax
    mov     rcx, rdi
    mov     rdx, r13
    call    put_utf8
    mov     rdi, rax
    jmp     .next
.signed:
    movsxd  rdx, dword [rbx]
    test    rdx, rdx
    jns     .number
    cmp     rdi, r12
    jae     .number
    mov     byte [rdi], '-'
    inc     rdi
    neg     rdx
    jmp     .number
.unsigned:
    mov     rdx, [rbx]
.number:
    add     rbx, 8
    lea     rax, [rdi + 20]
    cmp     rax, r12
    ja      .next
    mov     rcx, rdi
    call    put_decimal
    mov     rdi, rax
    jmp     .next
.bytes:
    mov     rdx, [rbx]
    mov     r8, [rbx + 8]
    add     rbx, 16
    mov     rax, r12
    sub     rax, rdi
    cmp     r8, rax
    cmova   r8, rax
    mov     rcx, rdi
    call    mem_copy
    mov     rdi, rax
    jmp     .next
.done:
    mov     rax, rdi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; system_message(dst, code) - writes Windows' own sentence for an error code,
; so "node.exe is gone" reaches the user as words. Falls back to "error N".
;   rcx dst (1,600 bytes of room), edx Win32 error code
;   returns rax = the byte after the last one written
; Loads KernelBase's message table on its first use: for failures only.
; -----------------------------------------------------------------------------
TEXT message_unknown, "error %u"

PROC system_message, 1040, rbx, rsi
    mov     rbx, rcx
    mov     esi, edx
    mov     ecx, 0x1200                 ; FROM_SYSTEM | IGNORE_INSERTS
    mov     r8d, edx
    xor     edx, edx
    xor     r9d, r9d                    ; the user's language
    lea     rax, [LOCAL(0)]
    mov     [ARG(5)], rax
    mov     qword [ARG(6)], 512
    mov     qword [ARG(7)], 0
    call    FormatMessageW
    mov     r8d, eax
.trim:                                  ; the sentences end with a line break
    test    r8d, r8d
    jz      .unknown
    cmp     word [LOCAL(0) + r8 * 2 - 2], ' '
    ja      .convert
    dec     r8d
    jmp     .trim
.convert:
    mov     rcx, rbx
    lea     rdx, [LOCAL(0)]
    call    put_utf8
    LEAVE_PROC
.unknown:
    mov     [LOCAL(0)], rsi
    mov     rcx, rbx
    lea     rdx, [rbx + 64]
    lea     r8, [message_unknown]
    lea     r9, [LOCAL(0)]
    call    format
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_new(bytes) - zeroed memory straight from Windows. No heap: a heap
; keeps freed pages for later, and a waiting proxy has no later.
;   rcx bytes
;   returns rax = its address, or 0 when Windows has none to give
; -----------------------------------------------------------------------------
PROC memory_new, 0
    mov     rdx, rcx
    xor     ecx, ecx
    mov     r8d, MEM_RESERVE | MEM_COMMIT
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_free(address) - gives memory_new's memory back at once.
;   rcx address, 0 for nothing to do
; -----------------------------------------------------------------------------
PROC memory_free, 0
    test    rcx, rcx
    jz      .nothing
    xor     edx, edx
    mov     r8d, MEM_RELEASE
    call    VirtualFree
.nothing:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; heap_shrink() - has the process's heap give back what it holds in reserve.
; This program puts nothing into it. The loader does, before the first
; instruction, and so do the functions that start a server: of what a waiting
; copy commits, the reserve is 8 KB after a start and 16 to 20 KB after a server
; (of 456 and 548; measured on Windows 11). Takes 3 microseconds the first time
; and less than one when there is nothing to give back.
; It takes the heap's lock, so it is no part of trim, which also runs under the
; loader's. Windows before 8.1 does not know the request; nothing is lost then.
; -----------------------------------------------------------------------------
%define HEAP_OPTIMIZE_RESOURCES 3

PROC heap_shrink, 8
    xor     ecx, ecx                    ; every heap of this process
    mov     edx, HEAP_OPTIMIZE_RESOURCES
    lea     r8, [LOCAL(0)]
    mov     qword [r8], 1               ; HEAP_OPTIMIZE_RESOURCES_INFORMATION: version 1, no flags
    mov     r9d, 8
    call    HeapSetInformation
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; trim() - gives the process's pages back to Windows before it goes to sleep,
; and when a thread leaves it asleep (main.asm).
; A page that is needed again comes back from the standby list in well under a
; microsecond, so waking up costs nothing that can be measured; without it a
; waiting copy would sit on about 3.7 MB of mostly shared pages.
; SetProcessWorkingSetSize(-1, -1, -1) does the same, but takes a privilege
; first and returns it afterwards, on a heap: some twenty pages, half of them
; private, would be back before this process sleeps.
; -----------------------------------------------------------------------------
PROC trim, 0
    mov     rcx, -1                     ; this process
    call    K32EmptyWorkingSet
    LEAVE_PROC
ENDPROC

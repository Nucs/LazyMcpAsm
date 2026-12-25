; =============================================================================
; text.asm - bytes, numbers and a small printf: the helpers everything else
; stands on. None of them keeps state, and none asks the system for anything;
; those that do are in system.*.asm.
; =============================================================================
%define IN_TEXT
%include "lazymcp.inc"

section .rodata
align 16
newlines:   times 16 db 10
spaces:     times 16 db ' '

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
    jmp     put_padded
ENDFUNCTION

; -----------------------------------------------------------------------------
; put_padded(dst, value, digits) - the same with leading zeros, for dates.
;   rcx dst, rdx value, r8d least number of digits (at most 20)
;   returns rax = the byte after the last digit; a longer value is not cut
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION put_padded, 3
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
; format(dst, end, template, arguments) - a small printf for the log and for
; error answers. It never writes past `end`: text is cut there, and a number
; that might not fit is left out.
;   rcx dst, rdx end of the room, r8 template (ASCII, terminated),
;   r9 arguments, 8 bytes each, taken in order by:
;     %u  an unsigned 64-bit number
;     %i  a signed 32-bit number
;     %s  two arguments: UTF-8 text and its length
;     %w  terminated text of the system (CHAR), written as UTF-8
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
    call    chars_length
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

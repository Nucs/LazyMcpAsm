; =============================================================================
; json.asm - reads JSON without building anything: a validator that says where
; a value ends, a cursor over an object's members, and the facts of one
; JSON-RPC line.
;
; It accepts exactly what System.Text.Json accepts with a depth limit of 512
; (the C# proxy's parser, and the oracle of the fuzz tests). Being strict
; matters: a request that is not valid JSON never gets an answer from a server,
; and counting it as pending would keep that server from ever being idle.
; Strings are not checked for valid UTF-8; they are passed on as they came.
; =============================================================================
%define IN_JSON
%include "lazymcp.inc"

%define JSON_MAX_DEPTH  512

section .rodata
align 16
quote_to_space: times 16 db '"' ^ ' '   ; what makes a quote a space, and leaves every control character one
backslashes:    times 16 db '\'
spaces:         times 16 db ' '

; What a byte may be behind a backslash.
%define MAY_STAND_ALONE 1               ; quote, backslash, slash, b, f, n, r, t: the escape is complete
%define NEEDS_DIGITS    2               ; u: four hexadecimal digits follow
%define IS_DIGIT        4               ; one of those

escape_kinds:                           ; one byte for each of the 256
%assign byte_value 0
%rep 256
    %assign kind 0
    %if byte_value >= '0' && byte_value <= '9'
        %assign kind IS_DIGIT
    %elif (byte_value | 0x20) >= 'a' && (byte_value | 0x20) <= 'f'
        %assign kind IS_DIGIT
    %endif
    %if byte_value = '"' || byte_value = '\' || byte_value = '/' || byte_value = 'b' || byte_value = 'f'
        %assign kind kind | MAY_STAND_ALONE
    %elif byte_value = 'n' || byte_value = 'r' || byte_value = 't'
        %assign kind kind | MAY_STAND_ALONE
    %elif byte_value = 'u'
        %assign kind NEEDS_DIGITS
    %endif
    db kind
    %assign byte_value byte_value + 1
%endrep

section .text

; SKIP_SPACE - moves rsi to the first byte that is not JSON whitespace, or to
; rdi. Changes al.
%macro SKIP_SPACE 0
%%next:
    cmp     rsi, rdi
    jae     %%done
    mov     al, [rsi]
    cmp     al, ' '
    ja      %%done
    je      %%skip
    cmp     al, 10
    je      %%skip
    cmp     al, 13
    je      %%skip
    cmp     al, 9
    jne     %%done
%%skip:
    inc     rsi
    jmp     %%next
%%done:
%endmacro

; -----------------------------------------------------------------------------
; json_space(from, end) - moves past JSON whitespace.
;   rcx from, rdx end of the text
;   returns rax = the first byte that is none, or end
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION json_space, 2, rsi, rdi
    mov     rsi, rcx
    mov     rdi, rdx
    SKIP_SPACE
    mov     rax, rsi
    RETURN
ENDFUNCTION

; NEXT_BYTE label - moves rsi to the next byte that is not JSON whitespace and
; puts it into eax; goes on at `label` when the text ends before one comes.
%macro NEXT_BYTE 1
%%look:
    cmp     rsi, rdi
    jae     %1
    movzx   eax, byte [rsi]
    cmp     eax, ' '
    ja      %%found
    je      %%skip
    cmp     eax, 10
    je      %%skip
    cmp     eax, 13
    je      %%skip
    cmp     eax, 9
    jne     %%found
%%skip:
    inc     rsi
    jmp     %%look
%%found:
%endmacro

; LOOK_AT_BLOCK - reads the 64 bytes at r13. In xmm0-xmm3 every byte that
; matters in a string (a quote, a backslash, a control character) becomes 0, and
; no other one does. Changes xmm4; xmm5 is 0 afterwards.
%macro LOOK_AT_BLOCK 0
    movdqa  xmm0, [r13]
    movdqa  xmm1, [r13 + 16]
    movdqa  xmm2, [r13 + 32]
    movdqa  xmm3, [r13 + 48]
    %assign %%part 0
    %rep 4
        movdqa  xmm4, xmm %+ %%part
        pxor    xmm4, [backslashes]
        pxor    xmm %+ %%part, [quote_to_space]
        psubusb xmm %+ %%part, [spaces]
        pminub  xmm %+ %%part, xmm4
        %assign %%part %%part + 1
    %endrep
    pxor    xmm5, xmm5
%endmacro

; MARKS_OF_BLOCK - gathers what LOOK_AT_BLOCK found: a bit in r14 for each byte,
; the first one's in bit 0. Changes rax.
%macro MARKS_OF_BLOCK 0
    pcmpeqb xmm0, xmm5
    pcmpeqb xmm1, xmm5
    pcmpeqb xmm2, xmm5
    pcmpeqb xmm3, xmm5
    pmovmskb r14d, xmm3
    pmovmskb eax, xmm2
    shl     r14d, 16
    or      r14d, eax
    pmovmskb eax, xmm1
    shl     r14, 16
    or      r14, rax
    pmovmskb eax, xmm0
    shl     r14, 16
    or      r14, rax
%endmacro

; -----------------------------------------------------------------------------
; skip_string - moves past one JSON string. Tool results carry megabytes of
; base64 in a single string, page texts an escape in every line, tool lists
; thousands of short names, so it works on blocks of 64 bytes: it marks the
; bytes of a block that matter in a string, and uses the marks up one by one,
; also those of the strings that follow in the same block.
;   Own convention: rsi at the opening quote, rdi the end of the text; r13 a
;   block and r14 the marks in it that were not passed yet: both are this
;   function's own from call to call, and 0 before the first one.
;   Returns with carry clear and rsi after the closing quote, or with carry set
;   when the string is not valid (cut off, a raw control character, an unknown
;   escape). Changes rax, rcx, rdx and xmm0-xmm5.
; Where the string begins is only compared with the first mark left, not worked
; out from it: the processor need not wait for the end of one string before it
; looks at the next, which is half of the time a list of short ones takes.
; Blocks are aligned, so one may begin before the text or end behind it but
; never reaches into a page the text is not in: all of it may be read. What is
; found behind the end does not count.
; -----------------------------------------------------------------------------
skip_string:
    bsf     rax, r14
    jz      .find
    add     rax, r13
    cmp     rax, rsi
    jne     .find
.opened:                                ; the first mark left is the opening quote's
    lea     rax, [r14 - 1]
    and     r14, rax
.next:
    bsf     rax, r14                    ; rax: where in the block the next byte is that matters
    jz      .next_block
    lea     rcx, [r14 - 1]
    and     r14, rcx                    ; passed
    lea     rsi, [r13 + rax]
    cmp     rsi, rdi
    jae     .bad
    cmp     byte [rsi], '"'
    jne     .escape
    inc     rsi                         ; leaves the carry as the comparison did: clear
    ret
.escape:
    cmp     byte [rsi], '\'
    jne     .bad                        ; a control character
    lea     rdx, [rsi + 2]
    cmp     rdx, rdi
    ja      .bad
    movzx   ecx, byte [rsi + 1]
    lea     rdx, [escape_kinds]
    movzx   ecx, byte [rdx + rcx]
    test    ecx, MAY_STAND_ALONE
    jz      .digits
.escaped:
    inc     eax                         ; the byte behind the backslash may have a mark of its own
    btr     r14, rax
    cmp     eax, 64
    jne     .next
    add     r13, 64                     ; it is the first one of the next block
    LOOK_AT_BLOCK
    MARKS_OF_BLOCK
    and     r14, -2
    jmp     .next
.digits:                                ; \u and four hexadecimal digits, which have no marks
    test    ecx, NEEDS_DIGITS
    jz      .bad
    lea     rcx, [rsi + 6]
    cmp     rcx, rdi
    ja      .bad
    movzx   ecx, byte [rsi + 2]
    mov     r8b, [rdx + rcx]
    movzx   ecx, byte [rsi + 3]
    and     r8b, [rdx + rcx]
    movzx   ecx, byte [rsi + 4]
    and     r8b, [rdx + rcx]
    movzx   ecx, byte [rsi + 5]
    and     r8b, [rdx + rcx]
    test    r8b, IS_DIGIT
    jnz     .escaped
.bad:
    stc
    ret

.next_block:                            ; nothing that matters in the rest of this one
    add     r13, 64
    cmp     r13, rdi
    jae     .bad
    LOOK_AT_BLOCK
    movdqa  xmm4, xmm0
    pminub  xmm4, xmm1
    pminub  xmm4, xmm2
    pminub  xmm4, xmm3
    pcmpeqb xmm4, xmm5
    pmovmskb eax, xmm4
    test    eax, eax
    jz      .next_block                 ; the usual case in a long string
    MARKS_OF_BLOCK
    jmp     .next

.find:                                  ; other marks come first, or the string is in another block
    mov     rcx, rsi
    sub     rcx, r13
    cmp     rcx, 64
    jb      .drop
    mov     r13, rsi
    and     r13, -64
    LOOK_AT_BLOCK
    MARKS_OF_BLOCK
    mov     ecx, esi
    and     ecx, 63
.drop:                                  ; marks before the string: other strings, line feeds between values
    mov     rax, -1
    shl     rax, cl
    and     r14, rax
    jmp     .opened

; -----------------------------------------------------------------------------
; json_value(from, end, depth) - checks one JSON value and finds its end.
; Works through nested values without recursion: the stack of a waiting proxy
; is meant to stay at a few pages, whatever a server sends.
;   rcx the value's first byte (no whitespace before it), rdx end of the text,
;   r8d objects and arrays already open around it (they count to the limit)
;   returns rax = the byte after the value, or 0 when it is not valid JSON
; -----------------------------------------------------------------------------
PROC json_value, 64, rbx, rsi, rdi, r12, r13, r14, r15 ; locals: one bit per open container, 1 for an object
    mov     rsi, rcx
    mov     rdi, rdx
    mov     ebx, r8d                    ; ebx: containers open now
    mov     r12d, r8d                   ; r12d: containers open around the value
    xor     r13d, r13d                  ; r13, r14: skip_string's
    xor     r14d, r14d                  ; r15d: not 0 while the innermost container is an object
    cmp     rsi, rdi
    jae     .bad
    movzx   eax, byte [rsi]
.value:                                 ; eax: the value's first byte, at rsi
    cmp     al, '"'
    je      .string
    cmp     al, '{'
    je      .object
    cmp     al, '['
    je      .array
    cmp     al, '-'
    je      .minus
    lea     ecx, [rax - '0']
    cmp     ecx, 9
    jbe     .number
    lea     rcx, [rsi + 4]
    cmp     rcx, rdi
    ja      .bad
    mov     edx, [rsi]
    cmp     edx, 'true'
    je      .literal
    cmp     edx, 'null'
    je      .literal
    cmp     edx, 'fals'
    jne     .bad
    cmp     rcx, rdi
    jae     .bad
    cmp     byte [rcx], 'e'
    jne     .bad
    inc     rcx
.literal:
    mov     rsi, rcx
    jmp     .after
.string:
    call    skip_string
    jc      .bad
.after:                                 ; a value has ended: what may follow depends on its container
    cmp     ebx, r12d
    je      .done
    NEXT_BYTE .bad
    inc     rsi
    test    r15d, r15d
    jz      .in_array
    cmp     al, ','
    jne     .object_end
    NEXT_BYTE .bad
.key:                                   ; eax: the byte at rsi, where a name must begin
    cmp     al, '"'
    jne     .bad
    call    skip_string
    jc      .bad
    NEXT_BYTE .bad
    cmp     al, ':'
    jne     .bad
    inc     rsi
    NEXT_BYTE .bad
    jmp     .value
.in_array:
    cmp     al, ','
    jne     .array_end
    NEXT_BYTE .bad
    jmp     .value
.object_end:
    cmp     al, '}'
    jne     .bad
    jmp     .close
.array_end:
    cmp     al, ']'
    jne     .bad
.close:                                 ; rsi: behind the bracket
    dec     ebx
    cmp     ebx, r12d
    je      .done
    lea     ecx, [rbx - 1]
    bt      dword [LOCAL(0)], ecx
    sbb     r15d, r15d
    jmp     .after

.object:
    cmp     ebx, JSON_MAX_DEPTH
    jae     .bad
    bts     dword [LOCAL(0)], ebx
    inc     ebx
    mov     r15d, 1
    inc     rsi
    NEXT_BYTE .bad
    cmp     al, '}'
    jne     .key
    inc     rsi
    jmp     .close
.array:
    cmp     ebx, JSON_MAX_DEPTH
    jae     .bad
    btr     dword [LOCAL(0)], ebx
    inc     ebx
    xor     r15d, r15d
    inc     rsi
    NEXT_BYTE .bad
    cmp     al, ']'
    jne     .value
    inc     rsi
    jmp     .close

.minus:
    inc     rsi
    cmp     rsi, rdi
    jae     .bad
.number:                                ; 0, or digits that do not start with 0
    movzx   eax, byte [rsi]
    inc     rsi
    cmp     al, '0'
    je      .fraction
    sub     eax, '1'
    cmp     eax, 8
    ja      .bad
    call    .digits
.fraction:
    cmp     rsi, rdi
    jae     .after
    cmp     byte [rsi], '.'
    jne     .exponent
    inc     rsi
    call    .digits
    jz      .bad                        ; "1." has no fraction
.exponent:
    cmp     rsi, rdi
    jae     .after
    mov     al, [rsi]
    or      al, 0x20
    cmp     al, 'e'
    jne     .after
    inc     rsi
    cmp     rsi, rdi
    jae     .bad
    mov     al, [rsi]
    cmp     al, '+'
    je      .signed
    cmp     al, '-'
    jne     .power
.signed:
    inc     rsi
.power:
    call    .digits
    jz      .bad
    jmp     .after

.digits:                                ; skips digits; zero flag set when there was none
    xor     ecx, ecx
.more_digits:
    cmp     rsi, rdi
    jae     .no_more_digits
    movzx   eax, byte [rsi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .no_more_digits
    inc     rsi
    inc     rcx
    jmp     .more_digits
.no_more_digits:
    test    rcx, rcx
    ret

.done:
    mov     rax, rsi
    LEAVE_PROC
.bad:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; json_next_key(member) - reads an object's next name, up to its value.
;   rcx MEMBER*: .cursor after the '{' and .count 0 before the first call; before
;   every later one .cursor must stand behind the value of the last name
;   returns eax = 1 with .key and .value set, the value unread; 0 at the closing
;   brace, with .cursor after it; -1 when the text is not valid JSON
; For a caller that looks into the value itself: whoever only wants to get past
; it uses json_next_member.
; -----------------------------------------------------------------------------
PROC json_next_key, 0, rbx, rsi, rdi, r13, r14
    mov     rbx, rcx
    mov     rsi, [rbx + MEMBER.cursor]
    mov     rdi, [rbx + MEMBER.end]
    xor     r13d, r13d                  ; r13, r14: skip_string's
    xor     r14d, r14d
    SKIP_SPACE
    cmp     rsi, rdi
    jae     .bad
    mov     al, [rsi]
    cmp     al, '}'
    je      .end
    cmp     qword [rbx + MEMBER.count], 0
    je      .key
    cmp     al, ','
    jne     .bad
    inc     rsi
    SKIP_SPACE
    cmp     rsi, rdi
    jae     .bad
.key:
    cmp     byte [rsi], '"'             ; also refuses a comma before the brace
    jne     .bad
    lea     rax, [rsi + 1]
    mov     [rbx + MEMBER.key], rax
    call    skip_string
    jc      .bad
    lea     rax, [rsi - 1]
    sub     rax, [rbx + MEMBER.key]
    mov     [rbx + MEMBER.keyLength], rax
    SKIP_SPACE
    cmp     rsi, rdi
    jae     .bad
    cmp     byte [rsi], ':'
    jne     .bad
    inc     rsi
    SKIP_SPACE
    mov     [rbx + MEMBER.value], rsi
    inc     qword [rbx + MEMBER.count]
    mov     eax, 1
    LEAVE_PROC
.end:
    inc     rsi
    mov     [rbx + MEMBER.cursor], rsi
    xor     eax, eax
    LEAVE_PROC
.bad:
    mov     eax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; json_next_member(member) - reads an object's next member.
;   rcx MEMBER*: .cursor after the '{' and .count 0 before the first call
;   returns eax = 1 with .key and .value set; 0 at the closing brace, with
;   .cursor after it; -1 when the text is not valid JSON
; -----------------------------------------------------------------------------
PROC json_next_member, 0, rbx
    mov     rbx, rcx
    call    json_next_key
    cmp     eax, 1
    jne     .done
    mov     rcx, [rbx + MEMBER.value]
    mov     rdx, [rbx + MEMBER.end]
    mov     r8d, 1                      ; the object itself is open
    call    json_value
    test    rax, rax
    jz      .bad
    mov     [rbx + MEMBER.valueEnd], rax
    mov     [rbx + MEMBER.cursor], rax
    mov     eax, 1
.done:
    LEAVE_PROC
.bad:
    mov     eax, -1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; json_member(object, end, name, length) - finds a member by name. When a name
; occurs twice the last one counts, as in System.Text.Json and JavaScript.
;   rcx the object as written (its '{'), rdx its end, r8 name, r9 its length
;   (JSON text without quotes: a plain name, or one with escapes)
;   returns rax = the value's first byte and rdx = its end, or rax = 0 when the
;   object has no such member, is no object, or is not valid
; -----------------------------------------------------------------------------
PROC json_member, MEMBER_size, rbx, rsi, r12, r13
    mov     r12, r8
    mov     r13, r9
    xor     ebx, ebx                    ; the value found so far
    xor     esi, esi                    ; and its end
    cmp     rcx, rdx
    jae     .done
    cmp     byte [rcx], '{'
    jne     .done
    inc     rcx
    mov     [LOCAL(MEMBER.cursor)], rcx
    mov     [LOCAL(MEMBER.end)], rdx
    mov     qword [LOCAL(MEMBER.count)], 0
.next:
    lea     rcx, [LOCAL(0)]
    call    json_next_member
    cmp     eax, 1
    jne     .done
    mov     rcx, [LOCAL(MEMBER.key)]
    mov     rdx, [LOCAL(MEMBER.keyLength)]
    mov     r8, r12
    mov     r9, r13
    call    json_text_equal
    test    eax, eax
    jz      .next
    mov     rbx, [LOCAL(MEMBER.value)]
    mov     rsi, [LOCAL(MEMBER.valueEnd)]
    jmp     .next
.done:
    mov     rax, rbx
    mov     rdx, rsi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; json_document(text, length) - checks that a text is one JSON value and
; nothing else.
;   rcx text, rdx length
;   returns rax = the value's first byte and rdx = its end, or rax = 0
; -----------------------------------------------------------------------------
PROC json_document, 0, rbx, rsi, rdi
    mov     rsi, rcx
    lea     rdi, [rcx + rdx]
    SKIP_SPACE
    mov     rbx, rsi
    mov     rcx, rsi
    mov     rdx, rdi
    xor     r8d, r8d
    call    json_value
    test    rax, rax
    jz      .done
    mov     rsi, rax
    mov     rdx, rax
    SKIP_SPACE
    cmp     rsi, rdi
    mov     eax, 0                      ; something follows the value: not one document
    cmove   rax, rbx
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; decode_char - reads one character of a JSON string's content.
;   Own convention: rsi the next byte, rdi the end of the content.
;   Returns eax = its code point and rsi after it, or eax = -1 at the end. An
;   escaped surrogate pair is one character; a lone half is returned as it is.
;   The content must have passed skip_string. Changes rcx, rdx, r8, r9.
; -----------------------------------------------------------------------------
decode_char:
    cmp     rsi, rdi
    jae     .end
    movzx   eax, byte [rsi]
    inc     rsi
    cmp     al, '\'
    je      .escape
    cmp     al, 0x80
    jb      .done
    mov     ecx, 1                      ; continuation bytes, and the lead byte's own bits
    mov     edx, eax
    and     edx, 0x1F
    cmp     al, 0xC0
    jb      .malformed
    cmp     al, 0xE0
    jb      .continue
    mov     ecx, 2
    and     edx, 0x0F
    cmp     al, 0xF0
    jb      .continue
    mov     ecx, 3
    and     edx, 0x07
    cmp     al, 0xF8
    jae     .malformed
.continue:
    cmp     rsi, rdi
    jae     .malformed
    movzx   eax, byte [rsi]
    mov     r8d, eax
    and     r8d, 0xC0
    cmp     r8d, 0x80
    jne     .malformed
    inc     rsi
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    dec     ecx
    jnz     .continue
    mov     eax, edx
.done:
    ret
.malformed:
    mov     eax, 0xFFFD                 ; what a decoder puts in its place
    ret
.end:
    mov     eax, -1
    ret
.escape:
    movzx   eax, byte [rsi]
    inc     rsi
    cmp     al, 'u'
    je      .unicode
    cmp     al, 'b'
    je      .backspace
    cmp     al, 'f'
    je      .form_feed
    cmp     al, 'n'
    je      .line_feed
    cmp     al, 'r'
    je      .return
    cmp     al, 't'
    jne     .done                       ; a quote, a backslash or a slash stands for itself
    mov     eax, 9
    ret
.backspace:
    mov     eax, 8
    ret
.form_feed:
    mov     eax, 12
    ret
.line_feed:
    mov     eax, 10
    ret
.return:
    mov     eax, 13
    ret
.unicode:
    call    .four_digits
    mov     r9d, eax
    and     eax, 0xFC00
    cmp     eax, 0xD800                 ; a high half: does a low one follow?
    mov     eax, r9d
    jne     .done
    lea     rcx, [rsi + 6]
    cmp     rcx, rdi
    ja      .done
    cmp     word [rsi], '\u'
    jne     .done
    mov     r8, rsi
    add     rsi, 2
    call    .four_digits
    mov     edx, eax
    and     edx, 0xFC00
    cmp     edx, 0xDC00
    jne     .lone
    sub     r9d, 0xD800
    shl     r9d, 10
    lea     eax, [r9 + rax - 0xDC00 + 0x10000]
    ret
.lone:
    mov     rsi, r8                     ; the second escape is a character of its own
    mov     eax, r9d
    ret
.four_digits:                           ; eax = the value of four hexadecimal digits at rsi
    xor     eax, eax
    mov     ecx, 4
.digit:
    movzx   edx, byte [rsi]
    inc     rsi
    sub     edx, '0'
    cmp     edx, 9
    jbe     .add
    or      edx, 0x20
    sub     edx, 0x31 - 10
.add:
    shl     eax, 4
    or      eax, edx
    dec     ecx
    jnz     .digit
    ret

; -----------------------------------------------------------------------------
; json_text_equal(a, aLength, b, bLength) - compares the text of two JSON
; strings, however each one wrote it: "caf\u00e9" equals "café". A server may
; send an id back with other escapes than the client used.
;   rcx, rdx and r8, r9: the contents without quotes, both valid
;   returns eax = 1 when they are the same text, else 0
; -----------------------------------------------------------------------------
PROC json_text_equal, 0, rbx, rsi, rdi, r12, r13
    mov     rsi, rcx
    lea     rdi, [rcx + rdx]
    mov     r12, r8
    lea     r13, [r8 + r9]
    cmp     rdx, r9
    jne     .escapes
    mov     rdx, r8
    mov     r8, r9
    call    mem_equal
    test    eax, eax
    jnz     .same
.escapes:                               ; different bytes: the same text only if one has an escape
    mov     rax, rsi
.search:
    cmp     rax, rdi
    jae     .other
    cmp     byte [rax], '\'
    je      .next
    inc     rax
    jmp     .search
.other:
    mov     rax, r12
.search_other:
    cmp     rax, r13
    jae     .differ
    cmp     byte [rax], '\'
    je      .next
    inc     rax
    jmp     .search_other
.next:
    call    decode_char
    mov     ebx, eax
    xchg    rsi, r12
    xchg    rdi, r13
    call    decode_char
    xchg    rsi, r12
    xchg    rdi, r13
    cmp     eax, ebx
    jne     .differ
    cmp     eax, -1
    jne     .next
.same:
    mov     eax, 1
    LEAVE_PROC
.differ:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; parse_integer - reads a whole JSON number as a signed 64-bit integer.
;   Own convention: rsi the number, rdi its end.
;   Returns rax = its value with carry clear, or carry set when it has a
;   fraction or an exponent, or does not fit. Changes rcx, rdx, r8.
; -----------------------------------------------------------------------------
parse_integer:
    xor     eax, eax
    xor     r8d, r8d
    cmp     byte [rsi], '-'
    jne     .next
    inc     r8d
    inc     rsi
.next:                                  ; the value is built negative: it reaches one further
    cmp     rsi, rdi
    jae     .done
    movzx   ecx, byte [rsi]
    inc     rsi
    sub     ecx, '0'
    cmp     ecx, 9
    ja      .bad
    imul    rax, rax, 10
    jo      .bad
    sub     rax, rcx
    jo      .bad
    jmp     .next
.done:
    test    r8d, r8d
    jnz     .good
    neg     rax
    jo      .bad                        ; 9223372036854775808 without a minus
.good:
    clc
    ret
.bad:
    stc
    ret

; -----------------------------------------------------------------------------
; json_id_equal(a, aLength, b, bLength) - tells whether two request ids are the
; same: strings by their text, integers by value, other numbers as written.
;   rcx, rdx and r8, r9: the ids as written, quotes included
;   returns eax = 1 when an answer with id b belongs to the request with id a
; -----------------------------------------------------------------------------
PROC json_id_equal, 0, rbx, rsi, rdi, r12, r13
    mov     al, [rcx]
    cmp     al, '"'
    sete    al
    cmp     byte [r8], '"'
    sete    ah
    cmp     al, ah
    jne     .differ                     ; 7 and "7" are different ids
    test    al, al
    jz      .numbers
    inc     rcx
    sub     rdx, 2
    inc     r8
    sub     r9, 2
    call    json_text_equal
    LEAVE_PROC
.numbers:
    mov     rsi, rcx
    lea     rdi, [rcx + rdx]
    mov     r12, r8
    lea     r13, [r8 + r9]
    cmp     rdx, r9
    jne     .values
    mov     rdx, r8
    mov     r8, r9
    call    mem_equal
    test    eax, eax
    jnz     .same
.values:
    call    parse_integer
    jc      .differ
    mov     rbx, rax
    mov     rsi, r12
    mov     rdi, r13
    call    parse_integer
    jc      .differ
    cmp     rax, rbx
    jne     .differ
.same:
    mov     eax, 1
    LEAVE_PROC
.differ:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; json_escape(dst, text, length) - writes text as the content of a JSON string.
;   rcx dst (6 bytes of room per byte), rdx UTF-8 text, r8 length
;   returns rax = the byte after the last one written; no quotes are added
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION json_escape, 3
.next:
    test    r8, r8
    jz      .done
    movzx   eax, byte [rdx]
    inc     rdx
    dec     r8
    cmp     al, '"'
    je      .backslash
    cmp     al, '\'
    je      .backslash
    cmp     al, ' '
    jb      .control
    mov     [rcx], al
    inc     rcx
    jmp     .next
.backslash:
    mov     byte [rcx], '\'
    mov     [rcx + 1], al
    add     rcx, 2
    jmp     .next
.control:                               ; \u00XX
    mov     dword [rcx], '\u00'
    mov     r9d, eax
    shr     r9d, 4
    add     r9b, '0'                    ; 0 or 1
    mov     [rcx + 4], r9b
    and     eax, 15
    cmp     eax, 10
    jb      .low
    add     eax, 'a' - '0' - 10
.low:
    add     eax, '0'
    mov     [rcx + 5], al
    add     rcx, 6
    jmp     .next
.done:
    mov     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; json_message(msg, line, length) - finds out what one line is.
;   rcx MSG* to fill, rdx the line without its newline, r8 length
;   returns nothing; msg.kind is MSG_INVALID for anything that is not one
;   JSON-RPC object, and then nothing else in it is meant to be read.
; One pass over the line, however long it is. The pointers in MSG point into
; the line, except .method of a name with escapes, which is decoded into .text
; (cut at 255 bytes: no known method is that long, and the rest only goes to
; the log).
; -----------------------------------------------------------------------------
TEXT key_method, "method"
TEXT key_id, "id"
TEXT key_params, "params"
TEXT key_result, "result"
TEXT key_error, "error"

; IS_KEY name, label - goes on to `label` unless the member rbp points at has
; this name.
%macro IS_KEY 2
    mov     rcx, [rbp + MEMBER.key]
    mov     rdx, [rbp + MEMBER.keyLength]
    lea     r8, [%1]
    mov     r9d, %1 %+ _length
    call    json_text_equal
    test    eax, eax
    jz      %2
%endmacro

PROC json_message, MEMBER_size, rbx, rbp, rsi, rdi, r12
    mov     rbx, rcx
    lea     rbp, [LOCAL(0)]
    mov     rsi, rdx
    lea     rdi, [rdx + r8]
    xor     eax, eax
    mov     [rbx + MSG.kind], eax
    mov     [rbx + MSG.failed], eax
    mov     [rbx + MSG.method], rax
    mov     [rbx + MSG.id], rax
    mov     [rbx + MSG.params], rax
    mov     [rbx + MSG.result], rax
    SKIP_SPACE
    cmp     rsi, rdi
    jae     .done
    cmp     byte [rsi], '{'             ; a batch array is no message to route, either
    jne     .done
    inc     rsi
    mov     [rbp + MEMBER.cursor], rsi
    mov     [rbp + MEMBER.end], rdi
    mov     qword [rbp + MEMBER.count], 0
.next:
    mov     rcx, rbp
    call    json_next_member
    test    eax, eax
    js      .done                       ; not valid JSON: the kind is still MSG_INVALID
    jz      .closed
    mov     r12, [rbp + MEMBER.value]
    mov     r9, [rbp + MEMBER.valueEnd]
    sub     r9, r12
    mov     rsi, r9                     ; r12, rsi: the value

    ; A member of the wrong type counts as missing, and of two members with one
    ; name the last one counts, so each match also clears what came before.
    IS_KEY  key_method, .not_method
    xor     eax, eax
    mov     [rbx + MSG.method], rax
    cmp     byte [r12], '"'
    jne     .next
    lea     rax, [r12 + 1]
    mov     [rbx + MSG.method], rax
    lea     rax, [rsi - 2]
    mov     [rbx + MSG.methodLength], rax
    jmp     .next
.not_method:
    IS_KEY  key_id, .not_id
    xor     eax, eax
    mov     [rbx + MSG.id], rax
    mov     al, [r12]
    cmp     al, '"'
    je      .id
    cmp     al, '-'
    je      .id
    sub     al, '0'
    cmp     al, 9
    ja      .next                       ; null, a truth value, an object: no id
.id:
    mov     [rbx + MSG.id], r12
    mov     [rbx + MSG.idLength], rsi
    jmp     .next
.not_id:
    IS_KEY  key_params, .not_params
    xor     eax, eax
    mov     [rbx + MSG.params], rax
    cmp     byte [r12], '{'
    jne     .next
    mov     [rbx + MSG.params], r12
    mov     [rbx + MSG.paramsLength], rsi
    jmp     .next
.not_params:
    IS_KEY  key_result, .not_result
    mov     [rbx + MSG.result], r12
    mov     [rbx + MSG.resultLength], rsi
    jmp     .next
.not_result:
    IS_KEY  key_error, .next
    mov     dword [rbx + MSG.failed], 1
    jmp     .next

.closed:                                ; only whitespace may follow the object
    mov     rsi, [rbp + MEMBER.cursor]
    SKIP_SPACE
    cmp     rsi, rdi
    jb      .done
    cmp     qword [rbx + MSG.method], 0
    je      .no_method
    call    .decode_method
    mov     eax, MSG_REQUEST
    mov     ecx, MSG_NOTIFICATION
    cmp     qword [rbx + MSG.id], 0
    cmove   eax, ecx
    mov     [rbx + MSG.kind], eax
    jmp     .done
.no_method:                             ; an answer needs an id and a result or an error
    cmp     qword [rbx + MSG.id], 0
    je      .done
    cmp     dword [rbx + MSG.failed], 0
    jne     .response
    cmp     qword [rbx + MSG.result], 0
    je      .done
.response:
    mov     dword [rbx + MSG.kind], MSG_RESPONSE
.done:
    LEAVE_PROC

.decode_method:                         ; a method written with escapes is decoded into .text
    mov     rsi, [rbx + MSG.method]
    mov     rdi, rsi
    add     rdi, [rbx + MSG.methodLength]
    mov     rax, rsi
.look:
    cmp     rax, rdi
    jae     .plain
    cmp     byte [rax], '\'
    je      .decode
    inc     rax
    jmp     .look
.plain:
    ret
.decode:
    lea     r12, [rbx + MSG.text]
    mov     [rbx + MSG.method], r12
.character:
    lea     rax, [rbx + MSG.text + 252]
    cmp     r12, rax
    jae     .decoded
    call    decode_char
    cmp     eax, -1
    je      .decoded
    cmp     eax, 0x80
    jb      .one
    cmp     eax, 0x800
    jb      .two
    cmp     eax, 0x10000
    jb      .three
    mov     ecx, eax                    ; four bytes
    shr     ecx, 18
    or      cl, 0xF0
    mov     [r12], cl
    inc     r12
    mov     ecx, eax
    shr     ecx, 12
    and     cl, 0x3F
    or      cl, 0x80
    jmp     .second_last
.three:
    mov     ecx, eax
    shr     ecx, 12
    or      cl, 0xE0
.second_last:
    mov     [r12], cl
    inc     r12
    mov     ecx, eax
    shr     ecx, 6
    and     cl, 0x3F
    or      cl, 0x80
    jmp     .last
.two:
    mov     ecx, eax
    shr     ecx, 6
    or      cl, 0xC0
.last:
    mov     [r12], cl
    inc     r12
    and     al, 0x3F
    or      al, 0x80
.one:
    mov     [r12], al
    inc     r12
    jmp     .character
.decoded:
    sub     r12, [rbx + MSG.method]
    mov     [rbx + MSG.methodLength], r12
    ret
ENDPROC

; =============================================================================
; sha256.asm - SHA-256 (FIPS 180-4), for the fingerprint of a server's files.
;
; Plain integer code on purpose: a fingerprint hashes about 1.5 KB, some ten
; microseconds, and Windows' own implementation would load bcrypt.dll and its
; primitives into every copy for that.
; =============================================================================
%define IN_SHA256
%include "lazymcp.inc"

; SHA: a hash under way. The caller provides the memory.
struc SHA
    .state:     resd 8
    .length:    resq 1                  ; bytes added so far
    .block:     resb 64                 ; the bytes that do not fill a block yet
endstruc

section .rodata
align 16
initial:
    dd 0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19
rounds:
    dd 0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5
    dd 0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174
    dd 0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA
    dd 0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967
    dd 0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85
    dd 0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070
    dd 0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3
    dd 0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2

section .text

; -----------------------------------------------------------------------------
; sha256_begin(sha) - starts a hash.
;   rcx SHA* (104 bytes, any alignment)
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sha256_begin, 1
    movdqa  xmm0, [initial]
    movdqa  xmm1, [initial + 16]
    movdqu  [rcx + SHA.state], xmm0
    movdqu  [rcx + SHA.state + 16], xmm1
    mov     qword [rcx + SHA.length], 0
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; sha256_add(sha, data, length) - adds bytes to a hash. How a text is cut into
; calls does not change the result.
;   rcx SHA*, rdx data, r8 length (0 is fine)
; -----------------------------------------------------------------------------
PROC sha256_add, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, rdx
    lea     rdi, [rdx + r8]
.next:
    mov     r8, rdi
    sub     r8, rsi
    jz      .done
    mov     ecx, [rbx + SHA.length]     ; as much as the block still has room for
    and     ecx, 63
    mov     eax, 64
    sub     eax, ecx
    cmp     r8, rax
    cmova   r8, rax
    add     [rbx + SHA.length], r8
    lea     rcx, [rbx + SHA.block + rcx]
    mov     rdx, rsi
    add     rsi, r8
    call    mem_copy
    test    byte [rbx + SHA.length], 63
    jnz     .done                       ; the block is not full, so nothing is left to add
    mov     rcx, rbx
    call    sha256_block
    jmp     .next
.done:
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; sha256_end(sha, hex) - finishes a hash and writes it as text.
;   rcx SHA* (spent afterwards), rdx 64 bytes for the upper-case hexadecimal
;   digits, the form .NET's Convert.ToHexString gives; no terminator
; -----------------------------------------------------------------------------
PROC sha256_end, 16, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rdi, rdx
    mov     rsi, [rbx + SHA.length]
    shl     rsi, 3                      ; the length in bits, before the padding counts
    mov     byte [LOCAL(0)], 0x80
.pad:                                   ; 0x80, then zeros up to the last 8 bytes of a block
    mov     rcx, rbx
    lea     rdx, [LOCAL(0)]
    mov     r8d, 1
    call    sha256_add
    mov     byte [LOCAL(0)], 0
    mov     rax, [rbx + SHA.length]
    and     eax, 63
    cmp     eax, 56
    jne     .pad
    bswap   rsi
    mov     [LOCAL(0)], rsi
    mov     rcx, rbx
    lea     rdx, [LOCAL(0)]
    mov     r8d, 8
    call    sha256_add
    xor     ecx, ecx
.word:
    mov     eax, [rbx + SHA.state + rcx * 4]
    mov     edx, 8
.digit:
    rol     eax, 4                      ; the highest digit first
    mov     r8d, eax
    and     r8d, 15
    cmp     r8d, 10
    jb      .low
    add     r8d, 'A' - '0' - 10
.low:
    add     r8d, '0'
    mov     [rdi], r8b
    inc     rdi
    dec     edx
    jnz     .digit
    inc     ecx
    cmp     ecx, 8
    jb      .word
    LEAVE_PROC
ENDPROC

; ROTATIONS dst, src, a, b, c - dst = (src ror a) xor (src ror b) xor (src ror c)
; SHIFTED does the same with a shift as the last one. Both use r10d.
%macro ROTATIONS 5
    mov     %1, %2
    ror     %1, %3
    mov     r10d, %2
    ror     r10d, %4
    xor     %1, r10d
    mov     r10d, %2
    ror     r10d, %5
    xor     %1, r10d
%endmacro
%macro SHIFTED 5
    mov     %1, %2
    ror     %1, %3
    mov     r10d, %2
    ror     r10d, %4
    xor     %1, r10d
    mov     r10d, %2
    shr     r10d, %5
    xor     %1, r10d
%endmacro

; -----------------------------------------------------------------------------
; sha256_block(sha) - takes the full .block into .state.
;   rcx SHA*
; Registers in the round loop: eax ebx ecx edx esi edi r8d r9d are the working
; variables a to h, r10d to r13d scratch, r14 the round, r15 the hash.
; -----------------------------------------------------------------------------
PROC sha256_block, 256, rbx, rsi, rdi, r12, r13, r14, r15
    mov     r15, rcx
    xor     ecx, ecx
.load:                                  ; words 0-15: the block, big-endian
    mov     eax, [r15 + SHA.block + rcx * 4]
    bswap   eax
    mov     [LOCAL(0) + rcx * 4], eax
    inc     ecx
    cmp     ecx, 16
    jb      .load
.extend:                                ; words 16-63 from the ones before
    mov     eax, [LOCAL(0) + rcx * 4 - 60]
    SHIFTED edx, eax, 7, 18, 3
    mov     eax, [LOCAL(0) + rcx * 4 - 8]
    SHIFTED r8d, eax, 17, 19, 10
    add     edx, r8d
    add     edx, [LOCAL(0) + rcx * 4 - 64]
    add     edx, [LOCAL(0) + rcx * 4 - 28]
    mov     [LOCAL(0) + rcx * 4], edx
    inc     ecx
    cmp     ecx, 64
    jb      .extend

    mov     eax, [r15 + SHA.state]
    mov     ebx, [r15 + SHA.state + 4]
    mov     ecx, [r15 + SHA.state + 8]
    mov     edx, [r15 + SHA.state + 12]
    mov     esi, [r15 + SHA.state + 16]
    mov     edi, [r15 + SHA.state + 20]
    mov     r8d, [r15 + SHA.state + 24]
    mov     r9d, [r15 + SHA.state + 28]
    xor     r14d, r14d
.round:
    ROTATIONS r11d, esi, 6, 11, 25
    add     r11d, r9d
    mov     r12d, esi                   ; ch = (e and f) xor (not e and g)
    and     r12d, edi
    mov     r13d, esi
    not     r13d
    and     r13d, r8d
    xor     r12d, r13d
    add     r11d, r12d
    lea     r12, [rounds]
    add     r11d, [r12 + r14 * 4]
    add     r11d, [LOCAL(0) + r14 * 4]  ; r11d: the first sum
    ROTATIONS r12d, eax, 2, 13, 22
    mov     r13d, eax                   ; maj = (a and b) xor (a and c) xor (b and c)
    and     r13d, ebx
    mov     r10d, eax
    and     r10d, ecx
    xor     r13d, r10d
    mov     r10d, ebx
    and     r10d, ecx
    xor     r13d, r10d
    add     r12d, r13d                  ; r12d: the second sum
    mov     r9d, r8d
    mov     r8d, edi
    mov     edi, esi
    lea     esi, [rdx + r11]
    mov     edx, ecx
    mov     ecx, ebx
    mov     ebx, eax
    lea     eax, [r11 + r12]
    inc     r14d
    cmp     r14d, 64
    jb      .round

    add     [r15 + SHA.state], eax
    add     [r15 + SHA.state + 4], ebx
    add     [r15 + SHA.state + 8], ecx
    add     [r15 + SHA.state + 12], edx
    add     [r15 + SHA.state + 16], esi
    add     [r15 + SHA.state + 20], edi
    add     [r15 + SHA.state + 24], r8d
    add     [r15 + SHA.state + 28], r9d
    LEAVE_PROC
ENDPROC

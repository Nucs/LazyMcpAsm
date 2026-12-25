; =============================================================================
; system.win.asm - Windows' side of the small helpers: its text (UTF-16), its
; words for an error, its memory, and the functions of ntdll that not every
; Windows has. system.unix.asm answers the same names for Linux and macOS.
; =============================================================================
%define IN_SYSTEM
%include "lazymcp.inc"

section .rodata
align 16
not_ascii:  times 8 dw 0xFF80               ; the bits no ASCII character has

section .text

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
; chars_length(wide) - counts the characters before the terminator.
;   rcx wide text, terminated
;   returns rax = characters
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_length, 1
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
; chars_copy(dst, src) - copies terminated wide text, the terminator included.
;   rcx dst (the caller made it large enough), rdx src
;   returns rax = address of the terminator in dst, to append at
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_copy, 2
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
; chars_is(wide, ascii) - compares wide text with a literal, case included.
;   rcx wide text, rdx ASCII text, both terminated
;   returns eax = 1 when they are the same, else 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_is, 2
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
; memory_reserve(bytes) - an address range without memory behind it, for a
; buffer that must never move while it grows.
;   rcx bytes
;   returns rax = its address, or 0. memory_free gives it back, with everything
;   that was committed in it
; -----------------------------------------------------------------------------
PROC memory_reserve, 0
    mov     rdx, rcx
    xor     ecx, ecx
    mov     r8d, MEM_RESERVE
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_commit(address, bytes) - puts memory behind a part of such a range.
;   rcx address, rdx bytes, both multiples of 64 KB counted from its start
;   returns eax = 1, or 0 when Windows has no memory to give
; -----------------------------------------------------------------------------
PROC memory_commit, 0
    mov     r8d, MEM_COMMIT
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    test    rax, rax
    setnz   al
    movzx   eax, al
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_shrink(address, bytes) - takes the memory from a part of the range
; again; the range stays, and what was written there is gone.
;   rcx address, rdx bytes, as for memory_commit
; -----------------------------------------------------------------------------
PROC memory_shrink, 0
    mov     r8d, MEM_DECOMMIT
    call    VirtualFree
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
; and when a thread leaves it asleep (main.win.asm).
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

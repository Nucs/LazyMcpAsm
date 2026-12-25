; =============================================================================
; system.unix.asm - the small helpers on Linux and macOS: the system's text
; (bytes), its words for an error, its memory and its clocks. system.win.asm
; answers the same names for Windows.
; =============================================================================
%define IN_SYSTEM
%include "lazymcp.inc"

%define RANGE_HEAD      65536               ; bytes in front of a reserved range that say how long it is: whole
                                            ;   pages, whatever a page is (4, 16 or 64 KB)

section .rodata
; What the C library says about the errors that can come up here. Each is its
; number, its words and a 0; a number 0 ends the list.
error_words:
    db 1, "Operation not permitted", 0
    db ENOENT, "No such file or directory", 0
    db 5, "Input/output error", 0
    db 7, "Argument list too long", 0
    db ENOEXEC, "Exec format error", 0
    db ENOMEM, "Cannot allocate memory", 0
    db EACCES, "Permission denied", 0
    db 17, "File exists", 0
    db ENOTDIR, "Not a directory", 0
    db 21, "Is a directory", 0
    db EINVAL, "Invalid argument", 0
    db 23, "Too many open files in system", 0
    db 24, "Too many open files", 0
    db 26, "Text file busy", 0
    db EFBIG, "File too large", 0
    db 28, "No space left on device", 0
    db 30, "Read-only file system", 0
    db 32, "Broken pipe", 0
    db EAGAIN, "Resource temporarily unavailable", 0
%ifdef MACOS
    db 54, "Connection reset by peer", 0
    db 62, "Too many levels of symbolic links", 0
    db 63, "File name too long", 0
    db 69, "Disk quota exceeded", 0
    db 85, "Bad executable (or shared library)", 0
    db 86, "Bad CPU type in executable", 0
%else
    db 36, "File name too long", 0
    db 40, "Too many levels of symbolic links", 0
    db 104, "Connection reset by peer", 0
    db 122, "Disk quota exceeded", 0
%endif
    db 0

section .text

; -----------------------------------------------------------------------------
; put_utf8(dst, text, count) - copies text of the system into a message. Bytes
; that are no UTF-8 as a whole have every byte beyond ASCII replaced by a
; question mark: a strict client ends its session at a line that is none.
;   rcx dst, rdx text, r8 bytes
;   returns rax = the byte after the last one written
; -----------------------------------------------------------------------------
PROC put_utf8, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rsi, r8
    call    mem_copy
    mov     rdi, rax
    mov     rcx, rbx
    mov     rdx, rsi
    call    utf8_check
    test    eax, eax
    jnz     .done
.next:
    cmp     rbx, rdi
    jae     .done
    cmp     byte [rbx], 0x80
    jb      .keep
    mov     byte [rbx], '?'
.keep:
    inc     rbx
    jmp     .next
.done:
    mov     rax, rdi
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; chars_length(text) - counts the bytes before the terminator.
;   rcx text, terminated
;   returns rax = bytes
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_length, 1
    mov     rax, rcx
.next:
    cmp     byte [rax], 0
    je      .done
    inc     rax
    jmp     .next
.done:
    sub     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; chars_copy(dst, src) - copies terminated text, the terminator included.
;   rcx dst (the caller made it large enough), rdx src
;   returns rax = address of the terminator in dst, to append at
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_copy, 2
.next:
    movzx   eax, byte [rdx]
    mov     [rcx], al
    test    eax, eax
    jz      .done
    inc     rcx
    inc     rdx
    jmp     .next
.done:
    mov     rax, rcx
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; chars_is(text, literal) - compares two terminated texts, case included.
;   rcx text, rdx literal
;   returns eax = 1 when they are the same, else 0
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION chars_is, 2
.next:
    movzx   eax, byte [rcx]
    movzx   r8d, byte [rdx]
    cmp     eax, r8d
    jne     .no
    test    eax, eax
    jz      .yes
    inc     rcx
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
; system_message(dst, code) - says an error in words, as every other program
; does: "No such file or directory". Falls back to "error N".
;   rcx dst (1,600 bytes of room), edx error number, positive
;   returns rax = the byte after the last one written
; -----------------------------------------------------------------------------
TEXT message_unknown, "error %u"

PROC system_message, 8, rbx
    mov     rbx, rcx
    lea     rcx, [error_words]
.next:
    movzx   eax, byte [rcx]
    inc     rcx
    test    eax, eax
    jz      .unknown
    cmp     eax, edx
    je      .found
.skip:
    movzx   eax, byte [rcx]
    inc     rcx
    test    eax, eax
    jnz     .skip
    jmp     .next
.found:
    mov     rdx, rcx
    mov     rcx, rbx
    call    chars_copy
    LEAVE_PROC
.unknown:
    mov     edx, edx
    mov     [LOCAL(0)], rdx
    mov     rcx, rbx
    lea     rdx, [rbx + 64]
    lea     r8, [message_unknown]
    lea     r9, [LOCAL(0)]
    call    format
    LEAVE_PROC
ENDPROC

; ---- Memory ------------------------------------------------------------------------
; The kernel wants to be told how much it gets back, and nobody here remembers
; that: the 16 bytes in front of each piece of memory hold its real start and its
; whole length.

; -----------------------------------------------------------------------------
; memory_new(bytes) - zeroed memory straight from the kernel. No heap: a heap
; keeps freed pages for later, and a waiting proxy has no later.
;   rcx bytes
;   returns rax = its address, or 0 when there is none to be had
; -----------------------------------------------------------------------------
PROC memory_new, 0, rbx
    lea     rbx, [rcx + 16]
    mov     rcx, rbx
    mov     edx, PROT_READ_WRITE
    call    sys_map
    cmp     rax, -4096                  ; the highest 4,095 numbers are errors, not addresses
    ja      .none
    mov     [rax], rax
    mov     [rax + 8], rbx
    add     rax, 16
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_free(address) - gives the memory of memory_new or memory_reserve back at
; once.
;   rcx address, 0 for nothing to do
; -----------------------------------------------------------------------------
PROC memory_free, 0
    test    rcx, rcx
    jz      .nothing
    mov     rdx, [rcx - 8]
    mov     rcx, [rcx - 16]
    call    sys_unmap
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
PROC memory_reserve, 0, rbx, rsi
    lea     rbx, [rcx + RANGE_HEAD]
    mov     rcx, rbx
    mov     edx, PROT_NONE              ; so that it does not count as memory this process wants
    call    sys_map
    cmp     rax, -4096
    ja      .none
    mov     rsi, rax
    mov     rcx, rax
    mov     edx, RANGE_HEAD
    mov     r8d, PROT_READ_WRITE
    call    sys_protect
    test    rax, rax
    jnz     .give_back
    lea     rax, [rsi + RANGE_HEAD]
    mov     [rax - 16], rsi
    mov     [rax - 8], rbx
    LEAVE_PROC
.give_back:
    mov     rcx, rsi
    mov     rdx, rbx
    call    sys_unmap
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_commit(address, bytes) - puts memory behind a part of such a range.
;   rcx address, rdx bytes, both multiples of 64 KB counted from its start
;   returns eax = 1, or 0 when the kernel has none to give
; -----------------------------------------------------------------------------
PROC memory_commit, 0
    mov     r8d, PROT_READ_WRITE
    call    sys_protect
    test    rax, rax
    setz    al
    movzx   eax, al
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; memory_shrink(address, bytes) - takes the memory from a part of the range
; again; the range stays, and what was written there is gone.
;   rcx address, rdx bytes, as for memory_commit
; -----------------------------------------------------------------------------
PROC memory_shrink, 0
    call    sys_map_over
    LEAVE_PROC
ENDPROC

; ---- Time --------------------------------------------------------------------------

; -----------------------------------------------------------------------------
; now_ms() - a clock that only runs forward.
;   returns rax = milliseconds since some moment in the past
; -----------------------------------------------------------------------------
PROC now_ms, 16
    mov     ecx, CLOCK_MONOTONIC
    lea     rdx, [LOCAL(0)]
    call    sys_clock
    mov     rax, [LOCAL(8)]
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    imul    rcx, [LOCAL(0)], 1000
    add     rax, rcx
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; calendar_time(parts) - the date and the time of day, in UTC.
;   rcx address of eight 16-bit numbers: year, month, weekday (left 0), day,
;   hour, minute, second, milliseconds
; The date is worked out as if a year began in March: a leap day is then the last
; day of a year, and the months before any one always have the same number of
; days (the algorithm of Howard Hinnant's days_to_civil).
; -----------------------------------------------------------------------------
%define T_CLOCK         0               ; seconds since 1970, and nanoseconds
%define T_CENTURIES     16              ; the 400-year period
%define T_YEAR          24              ; the year in that period

PROC calendar_time, 32, rbx, rsi, rdi
    mov     rbx, rcx
    mov     ecx, CLOCK_REALTIME
    lea     rdx, [LOCAL(T_CLOCK)]
    call    sys_clock
    mov     rax, [LOCAL(T_CLOCK + 8)]
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    mov     [rbx + 14], ax              ; milliseconds
    mov     rax, [LOCAL(T_CLOCK)]
    xor     edx, edx
    mov     ecx, 86400
    div     rcx
    lea     rsi, [rax + 719468]         ; rsi: days since the 1st of March of the year 0
    mov     eax, edx                    ; the seconds of the day
    xor     edx, edx
    mov     ecx, 60
    div     ecx
    mov     [rbx + 12], dx              ; seconds
    xor     edx, edx
    div     ecx
    mov     [rbx + 10], dx              ; minutes
    mov     [rbx + 8], ax               ; hours

    mov     rax, rsi
    xor     edx, edx
    mov     ecx, 146097                 ; days in 400 years
    div     rcx
    mov     [LOCAL(T_CENTURIES)], rax
    mov     rsi, rdx                    ; rsi: the day of the period
    mov     rdi, rdx                    ; the year: the days without the leap days, by 365
    mov     rax, rsi
    xor     edx, edx
    mov     ecx, 1460
    div     rcx
    sub     rdi, rax
    mov     rax, rsi
    xor     edx, edx
    mov     ecx, 36524
    div     rcx
    add     rdi, rax
    mov     rax, rsi
    xor     edx, edx
    mov     ecx, 146096
    div     rcx
    sub     rdi, rax
    mov     rax, rdi
    xor     edx, edx
    mov     ecx, 365
    div     rcx
    mov     [LOCAL(T_YEAR)], rax
    imul    rcx, rax, 365               ; the day of the year: less the days of the years before
    sub     rsi, rcx
    mov     rcx, rax
    shr     rcx, 2
    sub     rsi, rcx
    xor     edx, edx
    mov     ecx, 100
    div     rcx
    add     rsi, rax                    ; rsi: days since the 1st of March
    lea     rax, [rsi + rsi * 4 + 2]
    xor     edx, edx
    mov     ecx, 153                    ; days in five months from March on, and from August on
    div     rcx
    mov     rdi, rax                    ; rdi: the month, March being 0
    imul    rax, rax, 153
    add     rax, 2
    xor     edx, edx
    mov     ecx, 5
    div     rcx
    sub     rsi, rax
    inc     esi
    mov     [rbx + 6], si               ; the day
    imul    rax, [LOCAL(T_CENTURIES)], 400
    add     rax, [LOCAL(T_YEAR)]
    lea     ecx, [rdi + 3]
    cmp     ecx, 12
    jbe     .month
    sub     ecx, 12                     ; January and February belong to the next year
    inc     eax
.month:
    mov     [rbx + 2], cx
    mov     [rbx], ax
    mov     word [rbx + 4], 0
    LEAVE_PROC
ENDPROC

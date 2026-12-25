; =============================================================================
; nt.win.asm - reading, writing and opening files with ntdll's own functions.
;
; kernel32's ReadFile, WriteFile and CreateFileW end in NtReadFile, NtWriteFile
; and NtOpenFile. On the way they run through pages of kernel32 and KernelBase
; that nothing else in a session's start needs, and Windows maps each of them
; into the process with a page fault: CreateFileW alone took eleven. A proxy is
; started for every server of every session, and page faults were the largest
; part of what its start took, so it goes the short way.
;
; Only documented functions that every Windows NT has had are imported directly
; (ntdll.def; every Rust program imports most of them, too). What a newer
; Windows added is looked up by name, and has a documented way beside it for
; when it is not there or refuses (ntdll_function, is_file, file_read).
; =============================================================================
%define IN_NT
%include "lazymcp.inc"

struc UNICODE_STRING
    .length:        resw 1                  ; in bytes, both
    .maximum:       resw 1
                    resd 1
    .buffer:        resq 1
endstruc

struc OBJECT_ATTRIBUTES
    .length:        resq 1
    .root:          resq 1
    .name:          resq 1
    .flags:         resq 1
    .security:      resq 1
    .quality:       resq 1
endstruc
%ifndef ARM64                               ; read by the preprocessor alone then, which knows no sizes
    %if UNICODE_STRING_size + OBJECT_ATTRIBUTES_size != NT_NAME_SIZE
        %error windows.inc gives NT_NAME_SIZE another size
    %endif
%endif
%define OBJ_CASE_INSENSITIVE    0x40
%define NAME_LIMIT              32700       ; characters of a path that still fit a UNICODE_STRING with room to spare

%define FILE_GENERIC_READ       0x120089    ; what GENERIC_READ stands for with a file
%define FILE_SYNCHRONOUS_IO_NONALERT 0x20
%define FILE_NON_DIRECTORY_FILE 0x40

section .text

; -----------------------------------------------------------------------------
; nt_transfer(handle, buffer, length, offset) - reads or writes once and waits
; until that is done.
;   rax NtReadFile or NtWriteFile (its own convention: the function is no
;   argument), rcx handle, rdx buffer, r8d length, r9 address of the place in a
;   file, 0 for where the handle stands
;   returns eax = the NT status, rdx = the bytes moved, 0 after a failure
; A client may pass a handle of either kind. One that was opened for overlapped
; use returns before anything is done, so it is waited for here.
; -----------------------------------------------------------------------------
PROC nt_transfer, 16, rbx
    mov     rbx, rcx
    xor     r10d, r10d
    mov     qword [LOCAL(0)], STATUS_PENDING ; the IO_STATUS_BLOCK: how it went, and the bytes
    mov     [LOCAL(8)], r10
    lea     r11, [LOCAL(0)]
    mov     [ARG(5)], r11
    mov     [ARG(6)], rdx
    mov     [ARG(7)], r8
    mov     [ARG(8)], r9
    mov     [ARG(9)], r10
    xor     edx, edx                    ; no event and no completion routine
    xor     r8d, r8d
    xor     r9d, r9d
    CALL_ADDRESS rax, 9
    cmp     eax, STATUS_PENDING
    jne     .done
.wait:
    mov     rcx, rbx
    xor     edx, edx
    xor     r8d, r8d
    call    NtWaitForSingleObject
    mov     eax, [LOCAL(0)]
    cmp     eax, STATUS_PENDING
    jne     .done
    mov     ecx, 1                      ; a client that passed one handle as both stdin and stdout: the other
    xor     edx, edx                    ;   transfer on it is what ended, and the handle stays signaled
    call    SleepEx
    jmp     .wait
.done:
    mov     rdx, [LOCAL(8)]
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; nt_name(path, length, place) - says a file's name the way the kernel wants it.
;   rcx full wide path of a file on a drive (C:\...), with 8 bytes in front of
;   it that are overwritten, rdx its length in characters, r8 NT_NAME_SIZE bytes
;   for the structures; they point into the path
;   returns rax = OBJECT_ATTRIBUTES*, or 0 for a path that is not of this form
;   (a network path, a device, a \\?\ path): kernel32 knows how to ask for those
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION nt_name, 3
    xor     eax, eax
    cmp     word [rcx + 2], ':'
    jne     .done
    cmp     rdx, NAME_LIMIT
    ja      .done
    mov     r9, '\' | ('?' << 16) | ('?' << 32) | ('\' << 48)
    sub     rcx, 8
    mov     [rcx], r9                   ; \??\C:\...
    lea     edx, [rdx * 2 + 8]
    mov     [r8 + UNICODE_STRING.length], dx
    mov     [r8 + UNICODE_STRING.maximum], dx
    mov     [r8 + UNICODE_STRING.buffer], rcx
    lea     rcx, [r8 + UNICODE_STRING_size]
    mov     qword [rcx + OBJECT_ATTRIBUTES.length], OBJECT_ATTRIBUTES_size
    mov     [rcx + OBJECT_ATTRIBUTES.root], rax
    mov     [rcx + OBJECT_ATTRIBUTES.name], r8
    mov     qword [rcx + OBJECT_ATTRIBUTES.flags], OBJ_CASE_INSENSITIVE
    mov     [rcx + OBJECT_ATTRIBUTES.security], rax
    mov     [rcx + OBJECT_ATTRIBUTES.quality], rax
    mov     rax, rcx
.done:
    RETURN
ENDFUNCTION

; -----------------------------------------------------------------------------
; nt_open(path, length) - opens a file for reading, shared for everything.
;   rcx and rdx as for nt_name
;   returns rax = the handle, closed with NtClose, or 0 and edx = why:
;   STATUS_NAME_NOT_FOUND and STATUS_PATH_NOT_FOUND say that there is no such
;   file; after anything else (STATUS_NOT_TRIED for a path of another form)
;   kernel32 has to be asked, which knows the detours and gives a reason in words
; -----------------------------------------------------------------------------
%define O_HANDLE        0
%define O_STATUS        8
%define O_NAME          24

PROC nt_open, O_NAME + NT_NAME_SIZE
    lea     r8, [LOCAL(O_NAME)]
    call    nt_name
    mov     edx, STATUS_NOT_TRIED
    test    rax, rax
    jz      .none
    lea     rcx, [LOCAL(O_HANDLE)]
    mov     edx, FILE_GENERIC_READ
    mov     r8, rax
    lea     r9, [LOCAL(O_STATUS)]
    mov     qword [ARG(5)], FILE_SHARE_ALL
    mov     qword [ARG(6)], FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE
    call    NtOpenFile
    mov     edx, eax
    test    eax, eax
    jnz     .none
    mov     rax, [LOCAL(O_HANDLE)]
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

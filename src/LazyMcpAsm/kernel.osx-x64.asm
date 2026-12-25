; =============================================================================
; kernel.osx-x64.asm - macOS on x86-64: where the system enters the program, and
; every function of its C library that is called. kernel.linux-x64.asm says what each
; sys_* function is for; here is only what is different on a Mac.
;
; The C library takes its arguments in other registers than the functions here
; (rdi, rsi, rdx, rcx), may change rsi and rdi, and gives -1 for a failure with
; the reason in errno. The functions here answer as the Linux ones do: with the
; negative error number.
; =============================================================================
%define IN_KERNEL
%include "lazymcp.inc"

%define FD_CLOEXEC          1
%define F_SETFD             2
%define MAP_PRIVATE         0x0002
%define MAP_FIXED           0x0010
%define MAP_ANON            0x1000
%define P_PID               1
%define WEXITED             4
%define WNOWAIT             0x20
%define SA_RESTART          2

; ACTION: struct sigaction.
struc ACTION
    .handler:       resq 1
    .mask:          resd 1
    .flags:         resd 1
endstruc

extern __error

section .text

; -----------------------------------------------------------------------------
; main - where the system enters the program, as if it were written in C:
;   edi the number of arguments, rsi their addresses, rdx the environment's
; The tests' library has none.
; -----------------------------------------------------------------------------
%ifdef ASMSDK_EXECUTABLE
extern program_start
FUNCTION main
    mov     ecx, edi
    mov     r8, rdx
    mov     rdx, rsi
    sub     rsp, 40
    call    program_start
ENDFUNCTION
%endif

; C_FRAME - the beginning of every function below: keeps what the caller expects
; back and moves up to four arguments where the C library looks for them.
%macro C_FRAME 0
    push    rsi
    push    rdi
    sub     rsp, 8                      ; aligned from here on
    mov     rdi, rcx
    mov     rsi, rdx
    mov     rdx, r8
    mov     rcx, r9
%endmacro

; C_INT name, function - a function that is one of the C library's with the same
; arguments in the same order, which gives an int. C_LONG: one that gives 64 bits.
%macro C_INT 2
extern %2
HIDDEN_FUNCTION %1, 4
    C_FRAME
    xor     eax, eax                    ; no floating-point arguments, for those that take any number
    call    %2
    jmp     int_answer
ENDFUNCTION
%endmacro
%macro C_LONG 2
extern %2
HIDDEN_FUNCTION %1, 4
    C_FRAME
    xor     eax, eax
    call    %2
    jmp     long_answer
ENDFUNCTION
%endmacro

; int_answer, long_answer - the end of those functions: turns -1 into the
; negative error number. They leave through C_FRAME's frame.
int_answer:
    movsxd  rax, eax
long_answer:
    cmp     rax, -1
    jne     .done
    call    __error
    mov     eax, [rax]
    neg     rax
.done:
    add     rsp, 8
    pop     rdi
    pop     rsi
    ret

; ---- Files -------------------------------------------------------------------------

C_LONG sys_read, read
C_LONG sys_write, write
C_INT sys_close, close
C_INT sys_fstat, fstat$INODE64          ; the plain names are those of 32-bit inodes here
C_INT sys_stat, stat$INODE64
C_INT sys_fcntl, fcntl
C_INT sys_poll, poll
C_INT sys_rename, rename
C_INT sys_make_folder, mkdir
C_INT sys_remove, unlink
C_INT sys_duplicate, dup2

extern open, pipe, getcwd, realpath$DARWIN_EXTSN

; sys_open(path, flags, mode): rax = the file's number
HIDDEN_FUNCTION sys_open, 3
    or      edx, O_CLOEXEC
    C_FRAME
    xor     eax, eax
    call    open
    jmp     int_answer
ENDFUNCTION

; sys_pipe(pair). There is a moment in which another thread could start a program
; that inherits the pipe; this program has no other thread.
PROC sys_pipe, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rdi, rcx
    call    pipe
    movsxd  rax, eax
    test    rax, rax
    js      .failed
    mov     ecx, [rbx]
    mov     edx, F_SETFD
    mov     r8d, FD_CLOEXEC
    call    sys_fcntl
    mov     ecx, [rbx + 4]
    mov     edx, F_SETFD
    mov     r8d, FD_CLOEXEC
    call    sys_fcntl
    xor     eax, eax
    LEAVE_PROC
.failed:
    call    __error
    mov     eax, [rax]
    neg     rax
    LEAVE_PROC
ENDPROC

; sys_folder(room, length): rax = the length of the current folder and its terminator
PROC sys_folder, 0, rbx, rsi, rdi
    mov     rbx, rcx
    mov     rdi, rcx
    mov     rsi, rdx
    call    getcwd
    test    rax, rax
    jz      .failed
    mov     rcx, rbx
    call    chars_length
    inc     rax
    LEAVE_PROC
.failed:
    call    __error
    mov     eax, [rax]
    neg     rax
    LEAVE_PROC
ENDPROC

; sys_real_path(path, room): rax = the length of the real path, 0 when there is none
PROC sys_real_path, 0, rbx, rsi, rdi
    mov     rbx, rdx
    mov     rdi, rcx
    mov     rsi, rdx
    call    realpath$DARWIN_EXTSN
    test    rax, rax
    jz      .none
    mov     rcx, rbx
    call    chars_length
.none:
    LEAVE_PROC
ENDPROC

; ---- Memory ------------------------------------------------------------------------

C_INT sys_protect, mprotect
C_INT sys_unmap, munmap

extern mmap

; sys_map(length, protection): rax = the address
HIDDEN_FUNCTION sys_map, 2
    mov     r8d, edx
    mov     rdx, rcx
    xor     ecx, ecx
    mov     r9d, MAP_PRIVATE | MAP_ANON
    jmp     map
ENDFUNCTION

; sys_map_over(address, length)
HIDDEN_FUNCTION sys_map_over, 2
    mov     r8d, PROT_NONE
    mov     r9d, MAP_PRIVATE | MAP_ANON | MAP_FIXED
    jmp     map
ENDFUNCTION

; map - mmap with no file, which has two arguments more than C_FRAME passes.
map:
    C_FRAME
    mov     r8, -1
    xor     r9d, r9d
    call    mmap
    jmp     long_answer

; ---- Processes ---------------------------------------------------------------------

C_INT sys_fork, fork
C_INT sys_group, setpgid
C_INT sys_execute, execve
C_INT sys_exit, _exit
C_INT sys_kill, kill
C_INT sys_process_id, getpid

extern wait4, waitid, getppid

; sys_wait(process, status, options): rax = its id, or 0 when it still runs
HIDDEN_FUNCTION sys_wait, 3
    xor     r9d, r9d
    C_FRAME
    call    wait4
    jmp     int_answer
ENDFUNCTION

; sys_ended(process): eax = 1 when it has ended; it is left as it is
PROC sys_ended, 128, rsi, rdi           ; siginfo_t
    mov     esi, ecx
    mov     edi, P_PID
    lea     rdx, [LOCAL(0)]
    mov     qword [rdx], 0
    mov     qword [rdx + 8], 0
    mov     ecx, WEXITED | WNOHANG | WNOWAIT
    call    waitid
    test    eax, eax
    jnz     .yes                        ; it is no child of ours any more: nothing is left to wait for
    cmp     dword [LOCAL(0)], 0         ; the signal's number, 0 when there was nothing to report
    jne     .yes
    xor     eax, eax
    LEAVE_PROC
.yes:
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; sys_die_with(parent): macOS does not end a process with its parent, so a server
; whose proxy was killed only sees the end of its input. What is left to do is not
; to start when the parent is gone already.
PROC sys_die_with, 0, rbx, rsi, rdi
    mov     ebx, ecx
    call    getppid
    cmp     eax, ebx
    je      .done
    mov     ecx, 1
    call    sys_exit
.done:
    LEAVE_PROC
ENDPROC

; ---- Time and signals --------------------------------------------------------------

C_INT sys_clock, clock_gettime

extern sigaction

; sys_signal(number, what)
PROC sys_signal, ACTION_size, rsi, rdi
    movsxd  rax, edx                    ; 0 and 1 are what the system means by them, too
    cmp     edx, SIGNAL_TELL
    jne     .handler
    lea     rax, [on_signal]
.handler:
    mov     [LOCAL(ACTION.handler)], rax
    mov     dword [LOCAL(ACTION.mask)], 0
    mov     dword [LOCAL(ACTION.flags)], SA_RESTART
    mov     edi, ecx
    lea     rsi, [LOCAL(0)]
    xor     edx, edx
    call    sigaction
    LEAVE_PROC
ENDPROC

; on_signal(number) - runs whenever a signal comes, in the middle of whatever is
; done, so it only leaves the number in signal_pipe, where poll finds it, and
; errno as it was.
;   The C convention: edi the signal; rbx, rbp and r12 to r15 are kept
on_signal:
    push    rbx
    push    r12
    push    rdi                         ; its lowest byte is the number; aligned from here on
    call    __error
    mov     rbx, rax
    mov     r12d, [rax]
    mov     edi, [signal_pipe + 4]
    mov     rsi, rsp
    mov     edx, 1
    call    write
    mov     [rbx], r12d
    pop     rdi
    pop     r12
    pop     rbx
    ret

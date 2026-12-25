; =============================================================================
; kernel.linux-x64.asm - Linux on x86-64: where the kernel enters the program, and
; every system call it makes. kernel.linux-arm64.s is the same for ARM64, and
; kernel.osx-x64.asm and kernel.osx-arm64.s are the same for macOS.
;
; Each sys_* function takes its arguments as every function here does (rcx, rdx,
; r8, r9) and answers as the kernel does: a negative error number for a failure.
; Paths are terminated bytes. The files these functions open are not passed on to
; the programs this one starts, but for those that `sys_duplicate` made.
; =============================================================================
%define IN_KERNEL
%include "lazymcp.inc"

%define NR_READ             0
%define NR_WRITE            1
%define NR_CLOSE            3
%define NR_FSTAT            5
%define NR_POLL             7
%define NR_MMAP             9
%define NR_MPROTECT         10
%define NR_MUNMAP           11
%define NR_RT_SIGACTION     13
%define NR_RT_SIGRETURN     15
%define NR_DUP2             33
%define NR_GETPID           39
%define NR_FORK             57
%define NR_EXECVE           59
%define NR_WAIT4            61
%define NR_KILL             62
%define NR_FCNTL            72
%define NR_GETCWD           79
%define NR_RENAME           82
%define NR_MKDIR            83
%define NR_UNLINK           87
%define NR_READLINK         89
%define NR_SETPGID          109
%define NR_GETPPID          110
%define NR_PRCTL            157
%define NR_CLOCK_GETTIME    228
%define NR_EXIT_GROUP       231
%define NR_WAITID           247
%define NR_OPENAT           257
%define NR_NEWFSTATAT       262
%define NR_PIPE2            293

%define AT_FDCWD            (-100)          ; a relative path starts at the current folder
%define O_PATH              0x200000        ; only to name a file, not to read it
%define MAP_PRIVATE         0x02
%define MAP_FIXED           0x10
%define MAP_ANONYMOUS       0x20
%define PR_SET_PDEATHSIG    1
%define P_PID               1
%define WEXITED             4
%define WNOWAIT             0x1000000
%define SA_RESTORER         0x04000000
%define SA_RESTART          0x10000000

; ACTION: struct sigaction as the kernel has it.
struc ACTION
    .handler:       resq 1
    .flags:         resq 1
    .restorer:      resq 1
    .mask:          resq 1
endstruc

TEXT own_files, "/proc/self/fd/%u"

section .text

; -----------------------------------------------------------------------------
; _start - where the kernel enters the program: the stack holds the number of
; arguments, then their addresses and a 0, then the environment's and a 0. The
; tests' library has none.
; -----------------------------------------------------------------------------
%ifdef ASMSDK_EXECUTABLE
FUNCTION _start
    xor     ebp, ebp                    ; the last frame, for whoever looks at the stack
    mov     rcx, [rsp]
    lea     rdx, [rsp + 8]
    lea     r8, [rdx + rcx * 8 + 8]
    sub     rsp, 32
    call    program_start
ENDFUNCTION
extern program_start
%endif

; -----------------------------------------------------------------------------
; kernel_call - hands up to four arguments over to the kernel, which wants them
; in other registers.
;   Own convention: eax the call's number, rcx, rdx, r8 and r9 its arguments.
;   Returns rax = the kernel's answer. Keeps what a function has to keep; the
;   kernel itself changes rcx and r11 only.
; -----------------------------------------------------------------------------
kernel_call:
    push    rsi
    push    rdi
    mov     rdi, rcx
    mov     rsi, rdx
    mov     rdx, r8
    mov     r10, r9
    syscall
    pop     rdi
    pop     rsi
    ret

; KERNEL_FUNCTION name, number - a function that is one system call with the same
; arguments in the same order.
%macro KERNEL_FUNCTION 2
HIDDEN_FUNCTION %1, 4
    mov     eax, %2
    jmp     kernel_call
ENDFUNCTION
%endmacro

; ---- Files -------------------------------------------------------------------------

; sys_read(file, buffer, length): rax = bytes read, 0 at the end
KERNEL_FUNCTION sys_read, NR_READ
; sys_write(file, bytes, length): rax = bytes written
KERNEL_FUNCTION sys_write, NR_WRITE
; sys_close(file)
KERNEL_FUNCTION sys_close, NR_CLOSE
; sys_fstat(file, STAT_BYTES of room)
KERNEL_FUNCTION sys_fstat, NR_FSTAT
; sys_fcntl(file, command, argument)
KERNEL_FUNCTION sys_fcntl, NR_FCNTL
; sys_poll(POLL*, their number, milliseconds or -1): rax = how many have something to say
KERNEL_FUNCTION sys_poll, NR_POLL
; sys_rename(from, to): replaces `to` in one step
KERNEL_FUNCTION sys_rename, NR_RENAME
; sys_make_folder(path, mode)
KERNEL_FUNCTION sys_make_folder, NR_MKDIR
; sys_remove(path)
KERNEL_FUNCTION sys_remove, NR_UNLINK
; sys_folder(room, length): the current folder; rax = its length and the terminator's
KERNEL_FUNCTION sys_folder, NR_GETCWD
; sys_duplicate(file, number): `number` becomes another name for the file, which started programs get
KERNEL_FUNCTION sys_duplicate, NR_DUP2

; -----------------------------------------------------------------------------
; sys_open(path, flags, mode) - opens a file.
;   rcx path, edx O_*, r8d the permissions of a new file
;   returns rax = its number
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_open, 3
    mov     r9, r8
    mov     r8d, edx
    or      r8d, O_CLOEXEC
    mov     rdx, rcx
    mov     rcx, AT_FDCWD
    mov     eax, NR_OPENAT
    jmp     kernel_call
ENDFUNCTION

; -----------------------------------------------------------------------------
; sys_stat(path, stat) - asks about a file, at the end of every link.
;   rcx path, rdx STAT_BYTES of room
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_stat, 2
    mov     r8, rdx
    mov     rdx, rcx
    mov     rcx, AT_FDCWD
    xor     r9d, r9d
    mov     eax, NR_NEWFSTATAT
    jmp     kernel_call
ENDFUNCTION

; -----------------------------------------------------------------------------
; sys_pipe(pair) - makes a pipe.
;   rcx address of two 32-bit numbers: the end to read from, the end to write to
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_pipe, 1
    mov     edx, O_CLOEXEC
    mov     eax, NR_PIPE2
    jmp     kernel_call
ENDFUNCTION

; -----------------------------------------------------------------------------
; sys_real_path(path, room) - follows every link in a path.
;   rcx path, rdx PATH_CHARS of room
;   returns rax = the length of the real path, which is terminated, or 0 when
;   the system cannot tell: there is no such file, or no /proc (a very small
;   container)
; -----------------------------------------------------------------------------
PROC sys_real_path, 48, rbx, rsi
    mov     rbx, rdx
    mov     edx, O_PATH
    xor     r8d, r8d
    call    sys_open
    test    rax, rax
    js      .none
    mov     rsi, rax                    ; rsi: the file
    mov     [LOCAL(0)], rax
    lea     rcx, [LOCAL(8)]
    lea     rdx, [LOCAL(47)]
    lea     r8, [own_files]
    lea     r9, [LOCAL(0)]
    call    format
    mov     byte [rax], 0
    lea     rcx, [LOCAL(8)]             ; a link to the file, wherever it is
    mov     rdx, rbx
    mov     r8d, PATH_CHARS - 1
    mov     eax, NR_READLINK
    call    kernel_call
    mov     [LOCAL(0)], rax
    mov     rcx, rsi
    call    sys_close
    mov     rax, [LOCAL(0)]
    test    rax, rax
    jle     .none
    mov     byte [rbx + rax], 0
    LEAVE_PROC
.none:
    xor     eax, eax
    LEAVE_PROC
ENDPROC

; ---- Memory ------------------------------------------------------------------------

; sys_protect(address, length, protection)
KERNEL_FUNCTION sys_protect, NR_MPROTECT
; sys_unmap(address, length)
KERNEL_FUNCTION sys_unmap, NR_MUNMAP

; -----------------------------------------------------------------------------
; sys_map(length, protection) - zeroed memory of this process's own.
;   rcx bytes, edx PROT_*
;   returns rax = its address, at the start of a page
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_map, 2
    mov     r8d, edx
    mov     rdx, rcx
    xor     ecx, ecx
    mov     r9d, MAP_PRIVATE | MAP_ANONYMOUS
    jmp     map
ENDFUNCTION

; -----------------------------------------------------------------------------
; sys_map_over(address, length) - replaces a part of such memory by a range with
; nothing behind it.
;   rcx address, rdx bytes, both whole pages
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_map_over, 2
    mov     r8d, PROT_NONE
    mov     r9d, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED
    jmp     map
ENDFUNCTION

; map - mmap with no file, which has two arguments more than kernel_call passes.
;   Own convention: rcx, rdx, r8 and r9 its first four.
map:
    push    rsi
    push    rdi
    mov     rdi, rcx
    mov     rsi, rdx
    mov     rdx, r8
    mov     r10, r9
    mov     r8, -1
    xor     r9d, r9d
    mov     eax, NR_MMAP
    syscall
    pop     rdi
    pop     rsi
    ret

; ---- Processes ---------------------------------------------------------------------

; sys_fork(): rax = the new process's id, or 0 inside it
KERNEL_FUNCTION sys_fork, NR_FORK
; sys_group(process, group): moves a process into a group; 0 stands for this process, and for a group of its own
KERNEL_FUNCTION sys_group, NR_SETPGID
; sys_execute(path, arguments, environment): becomes another program; returns only when that fails
KERNEL_FUNCTION sys_execute, NR_EXECVE
; sys_exit(code): ends this process
KERNEL_FUNCTION sys_exit, NR_EXIT_GROUP
; sys_kill(process, signal): a negative id stands for the whole group of that number
KERNEL_FUNCTION sys_kill, NR_KILL
; sys_process_id()
KERNEL_FUNCTION sys_process_id, NR_GETPID

; -----------------------------------------------------------------------------
; sys_wait(process, status, options) - learns how a process ended, and lets the
; system forget it.
;   ecx its id, rdx address of 32 bits for its status, or 0, r8d WNOHANG not to
;   wait for it, or 0
;   returns rax = its id, or 0 when it still runs
; -----------------------------------------------------------------------------
HIDDEN_FUNCTION sys_wait, 3
    movsxd  rcx, ecx
    xor     r9d, r9d
    mov     eax, NR_WAIT4
    jmp     kernel_call
ENDFUNCTION

; -----------------------------------------------------------------------------
; sys_ended(process) - tells whether a process has ended, and leaves it as it is:
; until sys_wait its number cannot be given to another one, nor its group's.
;   ecx its id
;   returns eax = 1 when it has, 0 when it still runs
; -----------------------------------------------------------------------------
PROC sys_ended, 128, rsi, rdi           ; siginfo_t
    mov     esi, ecx
    mov     edi, P_PID
    lea     rdx, [LOCAL(0)]
    mov     qword [rdx], 0
    mov     qword [rdx + 8], 0
    mov     r10d, WEXITED | WNOHANG | WNOWAIT
    xor     r8d, r8d
    mov     eax, NR_WAITID
    syscall
    test    rax, rax
    js      .yes                        ; it is no child of ours any more: nothing is left to wait for
    cmp     dword [LOCAL(0)], 0         ; the signal's number, 0 when there was nothing to report
    jne     .yes
    xor     eax, eax
    LEAVE_PROC
.yes:
    mov     eax, 1
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; sys_die_with(parent) - for a process that was just forked: has the kernel kill
; it when its parent ends for any reason.
;   ecx the parent's id. When that has ended already, this does not return
; -----------------------------------------------------------------------------
PROC sys_die_with, 0, rbx
    mov     ebx, ecx
    mov     ecx, PR_SET_PDEATHSIG
    mov     edx, SIGKILL
    mov     eax, NR_PRCTL
    call    kernel_call
    mov     eax, NR_GETPPID
    call    kernel_call
    cmp     eax, ebx
    je      .done
    mov     ecx, 1
    call    sys_exit
.done:
    LEAVE_PROC
ENDPROC

; ---- Time and signals --------------------------------------------------------------

; sys_clock(which, two 64-bit numbers of room): seconds and nanoseconds
KERNEL_FUNCTION sys_clock, NR_CLOCK_GETTIME

; -----------------------------------------------------------------------------
; sys_signal(number, what) - says what a signal does to this process.
;   ecx the signal, edx SIGNAL_*
; -----------------------------------------------------------------------------
PROC sys_signal, ACTION_size
    movsxd  rax, edx                    ; 0 and 1 are what the kernel means by them, too
    cmp     edx, SIGNAL_TELL
    jne     .handler
    lea     rax, [on_signal]
.handler:
    mov     [LOCAL(ACTION.handler)], rax
    mov     qword [LOCAL(ACTION.flags)], SA_RESTORER | SA_RESTART
    lea     rax, [after_signal]
    mov     [LOCAL(ACTION.restorer)], rax
    mov     qword [LOCAL(ACTION.mask)], 0
    lea     rdx, [LOCAL(0)]
    xor     r8d, r8d
    mov     r9d, 8                      ; bytes of the mask
    mov     eax, NR_RT_SIGACTION
    call    kernel_call
    LEAVE_PROC
ENDPROC

; -----------------------------------------------------------------------------
; on_signal(number) - runs whenever a signal comes, in the middle of whatever is
; done, so it only leaves the number in signal_pipe, where poll finds it.
;   The kernel's convention: edi the signal; every register may be changed
; When the pipe is full, 65,536 signals wait there already, and one of them says
; the same.
; -----------------------------------------------------------------------------
on_signal:
    push    rdi                         ; its lowest byte is the number
    mov     edi, [signal_pipe + 4]
    mov     rsi, rsp
    mov     edx, 1
    mov     eax, NR_WRITE
    syscall
    pop     rdi
    ret

; after_signal - where a handler returns to: the kernel puts every register back.
after_signal:
    mov     eax, NR_RT_SIGRETURN
    syscall

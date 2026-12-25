// =============================================================================
// kernel.linux-arm64.s - Linux on ARM64: where the kernel enters the program, and every
// system call it makes. kernel.linux-x64.asm is the same for x86-64 and says what
// each sys_* function is for; here is only what is different.
//
// Everything else of the ARM64 program is translated from the x86-64 source
// (tools/Arm64.cs), and these functions are called from there. That fixes how
// they are called: arguments in x0 to x3, the answer in x0 and again in x8, which
// is what rax becomes; x19 to x28 are kept. ARM64 has fewer system calls than
// x86-64: the older ones that others can stand in for were left out.
// =============================================================================

.set NR_FCNTL, 25
.set NR_GETCWD, 17
.set NR_DUP3, 24
.set NR_MKDIRAT, 34
.set NR_UNLINKAT, 35
.set NR_RENAMEAT, 38
.set NR_OPENAT, 56
.set NR_CLOSE, 57
.set NR_PIPE2, 59
.set NR_READ, 63
.set NR_WRITE, 64
.set NR_PPOLL, 73
.set NR_READLINKAT, 78
.set NR_NEWFSTATAT, 79
.set NR_FSTAT, 80
.set NR_EXIT_GROUP, 94
.set NR_WAITID, 95
.set NR_CLOCK_GETTIME, 113
.set NR_KILL, 129
.set NR_RT_SIGACTION, 134
.set NR_SETPGID, 154
.set NR_PRCTL, 167
.set NR_GETPID, 172
.set NR_GETPPID, 173
.set NR_MUNMAP, 215
.set NR_CLONE, 220
.set NR_EXECVE, 221
.set NR_MMAP, 222
.set NR_MPROTECT, 226
.set NR_WAIT4, 260

.set AT_FDCWD, -100
.set O_CLOEXEC, 0x80000
.set O_PATH, 0x200000
.set MAP_PRIVATE, 0x02
.set MAP_FIXED, 0x10
.set MAP_ANONYMOUS, 0x20
.set PATH_CHARS, 4096
.set PR_SET_PDEATHSIG, 1
.set P_PID, 1
.set WNOHANG, 1
.set WEXITED, 4
.set WNOWAIT, 0x1000000
.set SA_RESTART, 0x10000000
.set SIGKILL, 9
.set SIGCHLD, 17
.set SIGNAL_TELL, 2

.text

// _start: the stack holds the number of arguments, then their addresses and a 0,
// then the environment's and a 0. The tests' library has none.
.ifdef ASMSDK_EXECUTABLE
FUNCTION _start
    mov     x29, #0                     // the last frame, for whoever looks at the stack
    mov     x30, #0
    ldr     x0, [sp]
    add     x1, sp, #8
    add     x2, x1, x0, lsl #3
    add     x2, x2, #8
    CALL    program_start
ENDFUNCTION _start
.endif

// KERNEL_FUNCTION name, number: a function that is one system call with the same
// arguments in the same order.
.macro KERNEL_FUNCTION name, number
HIDDEN_FUNCTION \name
    mov     x8, #\number
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION \name
.endm

// ---- Files -------------------------------------------------------------------------

KERNEL_FUNCTION sys_read, NR_READ
KERNEL_FUNCTION sys_write, NR_WRITE
KERNEL_FUNCTION sys_close, NR_CLOSE
KERNEL_FUNCTION sys_fstat, NR_FSTAT
KERNEL_FUNCTION sys_fcntl, NR_FCNTL
KERNEL_FUNCTION sys_folder, NR_GETCWD

// sys_open(path, flags, mode)
HIDDEN_FUNCTION sys_open
    mov     w3, w2
    mov     w2, #O_CLOEXEC
    orr     w2, w2, w1
    mov     x1, x0
    mov     x0, #AT_FDCWD
    mov     x8, #NR_OPENAT
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_open

// sys_stat(path, stat)
HIDDEN_FUNCTION sys_stat
    mov     x2, x1
    mov     x1, x0
    mov     x0, #AT_FDCWD
    mov     x3, #0
    mov     x8, #NR_NEWFSTATAT
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_stat

// sys_poll(table, count, milliseconds): the kernel wants the time in seconds and
// nanoseconds, and none at all for "until something happens"
HIDDEN_FUNCTION sys_poll
    sub     sp, sp, #16
    mov     x4, #0
    tbnz    w2, #31, 1f                 // -1
    mov     w5, #1000
    udiv    w6, w2, w5
    msub    w7, w6, w5, w2              // the milliseconds that are no whole second
    movz    w5, #0x4240                 // 1,000,000
    movk    w5, #0xF, lsl #16
    mul     x7, x7, x5
    stp     x6, x7, [sp]
    mov     x4, sp
1:
    mov     x2, x4
    mov     x3, #0
    mov     x4, #0
    mov     x8, #NR_PPOLL
    svc     #0
    add     sp, sp, #16
    mov     x8, x0
    ret
ENDFUNCTION sys_poll

// sys_pipe(pair)
HIDDEN_FUNCTION sys_pipe
    mov     w1, #O_CLOEXEC
    mov     x8, #NR_PIPE2
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_pipe

// sys_rename(from, to)
HIDDEN_FUNCTION sys_rename
    mov     x3, x1
    mov     x1, x0
    mov     x0, #AT_FDCWD
    mov     x2, #AT_FDCWD
    mov     x8, #NR_RENAMEAT
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_rename

// sys_make_folder(path, mode)
HIDDEN_FUNCTION sys_make_folder
    mov     w2, w1
    mov     x1, x0
    mov     x0, #AT_FDCWD
    mov     x8, #NR_MKDIRAT
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_make_folder

// sys_remove(path)
HIDDEN_FUNCTION sys_remove
    mov     x1, x0
    mov     x0, #AT_FDCWD
    mov     x2, #0
    mov     x8, #NR_UNLINKAT
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_remove

// sys_duplicate(file, number)
HIDDEN_FUNCTION sys_duplicate
    mov     x2, #0
    mov     x8, #NR_DUP3
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_duplicate

// sys_real_path(path, room)
HIDDEN_FUNCTION sys_real_path
    stp     x29, x30, [sp, #-64]!
    mov     x29, sp
    stp     x19, x20, [sp, #16]         // x19: the room, x20: the file
    mov     x19, x1
    mov     w1, #O_PATH
    mov     w2, #0
    CALL    sys_open
    tbnz    x0, #63, 9f
    mov     x20, x0
    // "/proc/self/fd/<number>", a link to the file wherever it is: the prefix's 14
    // characters, then the digits, written from the last one on
    ADDRESS x9, own_files
    ldp     x10, x11, [x9]
    stp     x10, x11, [sp, #32]
    add     x12, sp, #46                // where the digits go
    mov     w10, #10
    mov     w9, w20
    mov     x13, x12                    // first how many there are
1:
    udiv    w9, w9, w10
    add     x13, x13, #1
    cbnz    w9, 1b
    strb    wzr, [x13]
    mov     w9, w20
2:
    udiv    w11, w9, w10
    msub    w14, w11, w10, w9
    add     w14, w14, #'0'
    strb    w14, [x13, #-1]!
    mov     w9, w11
    cbnz    w9, 2b
    mov     x0, #AT_FDCWD
    add     x1, sp, #32
    mov     x2, x19
    mov     x3, #PATH_CHARS - 1
    mov     x8, #NR_READLINKAT
    svc     #0
    mov     x9, x0
    mov     x0, x20
    mov     x20, x9                     // x20: the length
    CALL    sys_close
    cmp     x20, #0
    b.le    9f
    strb    wzr, [x19, x20]
    mov     x0, x20
    b       8f
9:
    mov     x0, #0
8:
    mov     x8, x0
    ldp     x19, x20, [sp, #16]
    ldp     x29, x30, [sp], #64
    ret
ENDFUNCTION sys_real_path

RODATA
    .p2align 3
own_files:
    .asciz  "/proc/self/fd/"
    .byte   0
.text

// ---- Memory ------------------------------------------------------------------------

KERNEL_FUNCTION sys_protect, NR_MPROTECT
KERNEL_FUNCTION sys_unmap, NR_MUNMAP

// sys_map(length, protection)
HIDDEN_FUNCTION sys_map
    mov     w2, w1
    mov     x1, x0
    mov     x0, #0
    mov     w3, #MAP_PRIVATE | MAP_ANONYMOUS
    mov     x4, #-1
    mov     x5, #0
    mov     x8, #NR_MMAP
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_map

// sys_map_over(address, length)
HIDDEN_FUNCTION sys_map_over
    mov     w2, #0
    mov     w3, #MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED
    mov     x4, #-1
    mov     x5, #0
    mov     x8, #NR_MMAP
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_map_over

// ---- Processes ---------------------------------------------------------------------

KERNEL_FUNCTION sys_group, NR_SETPGID
KERNEL_FUNCTION sys_execute, NR_EXECVE
KERNEL_FUNCTION sys_exit, NR_EXIT_GROUP
KERNEL_FUNCTION sys_kill, NR_KILL
KERNEL_FUNCTION sys_process_id, NR_GETPID

// sys_fork()
HIDDEN_FUNCTION sys_fork
    mov     x0, #SIGCHLD
    mov     x1, #0
    mov     x2, #0
    mov     x3, #0
    mov     x4, #0
    mov     x8, #NR_CLONE
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_fork

// sys_wait(process, status, options)
HIDDEN_FUNCTION sys_wait
    sxtw    x0, w0
    mov     x3, #0
    mov     x8, #NR_WAIT4
    svc     #0
    mov     x8, x0
    ret
ENDFUNCTION sys_wait

// sys_ended(process)
HIDDEN_FUNCTION sys_ended
    sub     sp, sp, #128                // siginfo_t
    mov     w1, w0
    mov     x0, #P_PID
    mov     x2, sp
    stp     xzr, xzr, [sp]
    movz    w3, #WEXITED | WNOHANG
    movk    w3, #WNOWAIT >> 16, lsl #16
    mov     x4, #0
    mov     x8, #NR_WAITID
    svc     #0
    ldr     w9, [sp]                    // the signal's number, 0 when there was nothing to report
    add     sp, sp, #128
    cmp     x0, #0                      // an error: it is no child of ours any more
    ccmp    w9, #0, #0, eq
    cset    w0, ne
    mov     x8, x0
    ret
ENDFUNCTION sys_ended

// sys_die_with(parent)
HIDDEN_FUNCTION sys_die_with
    mov     w9, w0
    mov     x0, #PR_SET_PDEATHSIG
    mov     x1, #SIGKILL
    mov     x8, #NR_PRCTL
    svc     #0
    mov     x8, #NR_GETPPID
    svc     #0
    cmp     w0, w9
    b.eq    1f
    mov     x0, #1
    mov     x8, #NR_EXIT_GROUP
    svc     #0
1:
    ret
ENDFUNCTION sys_die_with

// ---- Time and signals --------------------------------------------------------------

KERNEL_FUNCTION sys_clock, NR_CLOCK_GETTIME

// sys_signal(number, what). The kernel brings its own way back from a handler here.
HIDDEN_FUNCTION sys_signal
    sub     sp, sp, #32                 // struct sigaction: handler, flags, restorer, mask
    sxtw    x9, w1
    cmp     w1, #SIGNAL_TELL
    b.ne    1f
    ADDRESS x9, on_signal
1:
    mov     x10, #SA_RESTART
    stp     x9, x10, [sp]
    stp     xzr, xzr, [sp, #16]
    mov     x1, sp
    mov     x2, #0
    mov     x3, #8                      // bytes of the mask
    mov     x8, #NR_RT_SIGACTION
    svc     #0
    add     sp, sp, #32
    mov     x8, x0
    ret
ENDFUNCTION sys_signal

// on_signal(number): writes the number to signal_pipe
LOCAL_FUNCTION on_signal
    sub     sp, sp, #16
    strb    w0, [sp]
    adrp    x9, signal_pipe
    add     x9, x9, :lo12:signal_pipe
    ldr     w0, [x9, #4]
    mov     x1, sp
    mov     x2, #1
    mov     x8, #NR_WRITE
    svc     #0
    add     sp, sp, #16
    ret
ENDFUNCTION on_signal

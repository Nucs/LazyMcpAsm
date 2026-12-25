// =============================================================================
// kernel.osx-arm64.s - macOS on Apple silicon: where the system enters the program, and
// every function of its C library that is called. kernel.linux-x64.asm says what each
// sys_* function is for, kernel.linux-arm64.s how these are called and what the
// translated code expects: arguments in x0 to x3, the answer in x0 and in x8.
//
// The C library gives -1 for a failure and the reason in errno; the functions
// here answer as the Linux ones do, with the negative error number. Two things
// are Apple's own: x18 is never to be touched, and what a function that takes any
// number of arguments gets beyond the named ones lies on the stack.
// =============================================================================

.set FD_CLOEXEC, 1
.set F_SETFD, 2
.set O_CLOEXEC, 0x1000000
.set MAP_PRIVATE, 0x0002
.set MAP_FIXED, 0x0010
.set MAP_ANON, 0x1000
.set P_PID, 1
.set WNOHANG, 1
.set WEXITED, 4
.set WNOWAIT, 0x20
.set SA_RESTART, 2
.set SIGNAL_TELL, 2

.text

// main(count, arguments, environment): the system enters here as if this were C.
// The tests' library has none.
.ifdef ASMSDK_EXECUTABLE
FUNCTION main
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    CALL    program_start
ENDFUNCTION main
.endif

// C_INT name, function: a function that is one of the C library's with the same
// arguments, which gives an int. C_LONG: one that gives 64 bits.
.macro C_INT name, function
HIDDEN_FUNCTION \name
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    CALL    \function
    b       int_answer
ENDFUNCTION \name
.endm
.macro C_LONG name, function
HIDDEN_FUNCTION \name
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    CALL    \function
    b       long_answer
ENDFUNCTION \name
.endm

// int_answer, long_answer: the end of those functions
int_answer:
    sxtw    x0, w0
long_answer:
    cmn     x0, #1
    b.ne    1f
    CALL    __error
    ldr     w0, [x0]
    neg     x0, x0
1:
    mov     x8, x0
    ldp     x29, x30, [sp], #16
    ret

// ---- Files -------------------------------------------------------------------------

C_LONG sys_read, read
C_LONG sys_write, write
C_INT sys_close, close
C_INT sys_fstat, fstat
C_INT sys_stat, stat
C_INT sys_poll, poll
C_INT sys_rename, rename
C_INT sys_make_folder, mkdir
C_INT sys_remove, unlink
C_INT sys_duplicate, dup2

// sys_open(path, flags, mode): the mode is not a named argument of open
HIDDEN_FUNCTION sys_open
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    mov     w9, #O_CLOEXEC
    orr     w1, w1, w9
    sub     sp, sp, #16
    str     x2, [sp]
    CALL    open
    mov     sp, x29
    b       int_answer
ENDFUNCTION sys_open

// sys_fcntl(file, command, argument): nor is the argument one of fcntl
HIDDEN_FUNCTION sys_fcntl
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    sub     sp, sp, #16
    str     x2, [sp]
    CALL    fcntl
    mov     sp, x29
    b       int_answer
ENDFUNCTION sys_fcntl

// sys_pipe(pair). There is a moment in which another thread could start a program
// that inherits the pipe; this program has no other thread.
HIDDEN_FUNCTION sys_pipe
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     x19, [sp, #16]
    mov     x19, x0
    CALL    pipe
    cbnz    w0, 1f
    ldr     w0, [x19]
    mov     w1, #F_SETFD
    mov     x2, #FD_CLOEXEC
    CALL    sys_fcntl
    ldr     w0, [x19, #4]
    mov     w1, #F_SETFD
    mov     x2, #FD_CLOEXEC
    CALL    sys_fcntl
    mov     x0, #0
    b       2f
1:
    CALL    __error
    ldr     w0, [x0]
    neg     x0, x0
2:
    mov     x8, x0
    ldr     x19, [sp, #16]
    ldp     x29, x30, [sp], #32
    ret
ENDFUNCTION sys_pipe

// sys_folder(room, length)
HIDDEN_FUNCTION sys_folder
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    CALL    getcwd
    cbz     x0, 1f
    CALL    chars_length                // its answer is in x0 and in x8
    add     x0, x0, #1
    b       2f
1:
    CALL    __error
    ldr     w0, [x0]
    neg     x0, x0
2:
    mov     x8, x0
    ldp     x29, x30, [sp], #16
    ret
ENDFUNCTION sys_folder

// sys_real_path(path, room)
HIDDEN_FUNCTION sys_real_path
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    CALL    realpath$DARWIN_EXTSN
    cbz     x0, 1f
    CALL    chars_length
1:
    mov     x8, x0
    ldp     x29, x30, [sp], #16
    ret
ENDFUNCTION sys_real_path

// ---- Memory ------------------------------------------------------------------------

C_INT sys_protect, mprotect
C_INT sys_unmap, munmap

// sys_map(length, protection)
HIDDEN_FUNCTION sys_map
    mov     w2, w1
    mov     x1, x0
    mov     x0, #0
    mov     w3, #MAP_PRIVATE | MAP_ANON
    b       map
ENDFUNCTION sys_map

// sys_map_over(address, length)
HIDDEN_FUNCTION sys_map_over
    mov     w2, #0
    mov     w3, #MAP_PRIVATE | MAP_FIXED
    orr     w3, w3, #MAP_ANON
    b       map
ENDFUNCTION sys_map_over

// map: mmap with no file
map:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    mov     x4, #-1
    mov     x5, #0
    CALL    mmap
    b       long_answer

// ---- Processes ---------------------------------------------------------------------

C_INT sys_fork, fork
C_INT sys_group, setpgid
C_INT sys_execute, execve
C_INT sys_exit, _exit
C_INT sys_kill, kill
C_INT sys_process_id, getpid

// sys_wait(process, status, options)
HIDDEN_FUNCTION sys_wait
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    mov     x3, #0
    CALL    wait4
    b       int_answer
ENDFUNCTION sys_wait

// sys_ended(process)
HIDDEN_FUNCTION sys_ended
    stp     x29, x30, [sp, #-144]!      // siginfo_t behind the frame
    mov     x29, sp
    mov     w1, w0
    mov     w0, #P_PID
    add     x2, sp, #16
    stp     xzr, xzr, [x2]
    mov     w3, #WEXITED | WNOHANG | WNOWAIT
    CALL    waitid
    ldr     w9, [sp, #16]               // the signal's number, 0 when there was nothing to report
    cmp     w0, #0                      // an error: it is no child of ours any more
    ccmp    w9, #0, #0, eq
    cset    w0, ne
    mov     x8, x0
    ldp     x29, x30, [sp], #144
    ret
ENDFUNCTION sys_ended

// sys_die_with(parent): macOS does not end a process with its parent, so a server
// whose proxy was killed only sees the end of its input. What is left to do is not
// to start when the parent is gone already.
HIDDEN_FUNCTION sys_die_with
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     w0, [sp, #16]
    CALL    getppid
    ldr     w9, [sp, #16]
    cmp     w0, w9
    b.eq    1f
    mov     w0, #1
    CALL    _exit
1:
    ldp     x29, x30, [sp], #32
    ret
ENDFUNCTION sys_die_with

// ---- Time and signals --------------------------------------------------------------

C_INT sys_clock, clock_gettime

// sys_signal(number, what)
HIDDEN_FUNCTION sys_signal
    stp     x29, x30, [sp, #-32]!       // struct sigaction behind the frame: handler, mask, flags
    mov     x29, sp
    sxtw    x9, w1
    cmp     w1, #SIGNAL_TELL
    b.ne    1f
    ADDRESS x9, on_signal
1:
    str     x9, [sp, #16]
    mov     w10, #SA_RESTART
    stp     wzr, w10, [sp, #24]
    add     x1, sp, #16
    mov     x2, #0
    CALL    sigaction
    ldp     x29, x30, [sp], #32
    ret
ENDFUNCTION sys_signal

// on_signal(number): writes the number to signal_pipe, and leaves errno as it was
LOCAL_FUNCTION on_signal
    stp     x29, x30, [sp, #-48]!
    mov     x29, sp
    stp     x19, x20, [sp, #16]
    str     w0, [sp, #32]
    CALL    __error
    mov     x19, x0
    ldr     w20, [x0]
    adrp    x9, _signal_pipe@PAGE
    add     x9, x9, _signal_pipe@PAGEOFF
    ldr     w0, [x9, #4]
    add     x1, sp, #32
    mov     x2, #1
    CALL    write
    str     w20, [x19]
    ldp     x19, x20, [sp, #16]
    ldp     x29, x30, [sp], #48
    ret
ENDFUNCTION on_signal

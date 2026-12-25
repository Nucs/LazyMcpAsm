; =============================================================================
; unix.inc - what only the Linux and macOS programs need: the constants of both
; kernels, the functions of their own files, and their answers to the names the
; shared files use. Included by lazymcp.inc.
;
; Both programs are the same but for kernel.linux-*.* and kernel.osx-*.*, which is
; all that calls the system: Linux by its system calls, because it keeps those
; the same for good and a program without a C library runs on every distribution;
; macOS by its C library, because Apple keeps nothing else the same. A function
; that can fail answers with a negative error number on both.
; =============================================================================

; Text of the system - paths, names, the command line - is bytes. They should be
; UTF-8 and need not be.
%define CHAR                    byte
%define CHAR_SIZE               1
%define STORE_CHAR              stosb
%define PATH_CHARS              4096        ; longest path, its terminator included
%define PATH_BYTES              (PATH_CHARS + 64)
%define SCRATCH_SIZE            131072      ; OPTIONS.scratch

%define process_id              sys_process_id
%define file_close              sys_close   ; closes what file_read left open: here nothing ever
%define FILE_IS_EMPTY           4096        ; file_read's reason for a file without a byte: no error number is
                                            ;   that high

; One thread does everything, so there is nothing to lock.
%macro ENTER_LOCK 1
%endmacro
%macro LEAVE_LOCK 1
%endmacro

; CHARS name, 'literal' - read-only text of the system, terminated. Only between
; functions, as TEXT.
%macro CHARS 2
    [section .rodata]
    %1:                 db %2, 0
    __SECT__
%endmacro

; This program's functions keep to Microsoft's convention here, too, and there
; the called function keeps rsi and rdi. The SDK's function macros save what the
; system's own convention asks for, so the one of them that decides is replaced.
; Footgun: ASMSDK_SAVE and the names it counts in are the SDK's private ones. An
; error here after an update of the SDK means that they were renamed.
%ifndef ARM64
    %unmacro ASMSDK_SAVE 1
    %macro ASMSDK_SAVE 1
        push    %1
        %if %$gpr_count
            %xdefine %$gprs %$gprs, %1
        %else
            %xdefine %$gprs %1
        %endif
        %assign %$gpr_count %$gpr_count + 1
    %endmacro
%endif

; ---- Constants of both systems ---------------------------------------------------

%define ENOENT                  2
%define EINTR                   4
%define ENOEXEC                 8
%define ENOMEM                  12
%define EACCES                  13
%define ENOTDIR                 20
%define EINVAL                  22
%define EFBIG                   27

%define SIGHUP                  1
%define SIGINT                  2
%define SIGKILL                 9
%define SIGPIPE                 13
%define SIGTERM                 15

%define SIGNAL_DEFAULT          0           ; sys_signal: what the system does by itself
%define SIGNAL_IGNORE           1           ;   nothing
%define SIGNAL_TELL             2           ;   its number is written to signal_pipe

%define O_RDONLY                0
%define O_WRONLY                1
%define O_RDWR                  2
%define F_GETFD                 1
%define F_GETFL                 3
%define F_SETFL                 4

%define PROT_NONE               0
%define PROT_READ_WRITE         3

%define POLLIN                  1
%define POLLOUT                 4

%define WNOHANG                 1

%define S_IFMT                  0xF000      ; what kind of file it is, in STAT_MODE
%define S_IFIFO                 0x1000
%define S_IFREG                 0x8000
%define S_IFSOCK                0xC000

%define PRIVATE_FILE            0o600       ; the user's alone: a cache names their servers, a log says when they work
%define PRIVATE_FOLDER          0o700

; ---- Constants that differ -------------------------------------------------------

%define STAT_BYTES              144         ; the largest of the three
%ifdef MACOS
    %define EAGAIN              35
    %define SIGCHLD             20
    %define O_NONBLOCK          0x4
    %define O_APPEND            0x8
    %define O_CREAT             0x200
    %define O_TRUNC             0x400
    %define O_CLOEXEC           0x1000000
    %define CLOCK_REALTIME      0
    %define CLOCK_MONOTONIC     6
    %define STAT_MODE           4           ; struct stat with 64-bit inodes; the mode has 16 bits
    %define STAT_WRITTEN        48          ; seconds, and nanoseconds behind them
    %define STAT_SIZE           96
%else
    %define EAGAIN              11
    %define SIGCHLD             17
    %define O_NONBLOCK          0x800
    %define O_APPEND            0x400
    %define O_CREAT             0x40
    %define O_TRUNC             0x200
    %define O_CLOEXEC           0x80000
    %define CLOCK_REALTIME      0
    %define CLOCK_MONOTONIC     1
    %ifdef ARM64
        %define STAT_MODE       16
    %else
        %define STAT_MODE       24
    %endif
    %define STAT_SIZE           48
    %define STAT_WRITTEN        88
%endif

; POLL: struct pollfd, one file poll waits for. A negative .file is skipped.
struc POLL
    .file:          resd 1
    .events:        resw 1                  ; POLL*, what is waited for
    .happened:      resw 1                  ; what has happened, 0 for nothing
endstruc

; ---- The functions of the files only these systems have ---------------------------

%ifndef IN_KERNEL
extern sys_read, sys_write, sys_close, sys_open, sys_stat, sys_fstat, sys_fcntl, sys_pipe, sys_poll
extern sys_map, sys_map_over, sys_protect, sys_unmap
extern sys_fork, sys_duplicate, sys_group, sys_execute, sys_exit, sys_kill, sys_wait, sys_ended, sys_die_with
extern sys_rename, sys_make_folder, sys_remove, sys_folder, sys_real_path
extern sys_process_id, sys_clock, sys_signal
%endif
%ifndef IN_SYSTEM
extern now_ms, calendar_time
%endif
%ifndef IN_PATHS
extern environment_value
%endif
%ifndef IN_OUTPUT
extern out_start, out_stop, out_continue, out_waiting, out_progress_at
%endif
%ifndef IN_SERVER
extern servers, hurried, server_turn, server_look, read_output, read_errors
%endif
%ifndef IN_MAIN
extern start_count, start_arguments, start_environment, signal_pipe
%endif

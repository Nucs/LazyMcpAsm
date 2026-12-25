; =============================================================================
; windows.inc - what only the Windows program needs: Win32 and NT constants, the
; imports, the functions of its own files, and Windows' answers to the names the
; shared files use. Included by lazymcp.inc.
; =============================================================================

; Text of the system - paths, names, the command line - is UTF-16: "wide".
%define CHAR                    word
%define CHAR_SIZE               2
%define STORE_CHAR              stosw
%define PATH_CHARS              32768       ; longest Win32 path, in characters
%define PATH_BYTES              (CHAR_SIZE * PATH_CHARS + 64)
%define SCRATCH_SIZE            393216      ; OPTIONS.scratch

%define now_ms                  GetTickCount64  ; milliseconds of a clock that only runs forward
%define calendar_time           GetLocalTime    ; date and time of day, eight 16-bit numbers
%define process_id              GetCurrentProcessId
%define file_close              NtClose         ; closes what file_read left open
%define FILE_IS_EMPTY           ERROR_HANDLE_EOF ; file_read's reason for a file without a byte

; CHARS name, 'literal' - read-only text of the system, terminated. Only between
; functions, as TEXT.
%macro CHARS 2
    [section .rodata]
    align 2
    %1:                 dw __utf16__(%2), 0
    __SECT__
%endmacro

; ENTER_LOCK lock, LEAVE_LOCK lock - around what two threads may touch at once.
; Both are calls: they change every register a call may change.
%macro ENTER_LOCK 1
    lea     rcx, [%1]
    call    AcquireSRWLockExclusive
%endmacro
%macro LEAVE_LOCK 1
    lea     rcx, [%1]
    call    ReleaseSRWLockExclusive
%endmacro

; ---- Constants -----------------------------------------------------------------

%define STATUS_PENDING          0x103       ; NT status codes: what ntdll's functions return
%define STATUS_BUFFER_OVERFLOW  0x80000005  ;   a message that was longer than the buffer
%define STATUS_NAME_NOT_FOUND   0xC0000034  ;   no such file, and
%define STATUS_PATH_NOT_FOUND   0xC000003A  ;   no such folder. Any other failure to open a file says
                                            ;   something about the question, not about the file
%define STATUS_NOT_TRIED        0xC00000BB  ;   nt_open's own use of "not supported"
%define NT_NAME_SIZE            64          ; room for nt_name's structures

%define ERROR_FILE_NOT_FOUND    2
%define ERROR_PATH_NOT_FOUND    3
%define ERROR_NOT_ENOUGH_MEMORY 8
%define ERROR_HANDLE_EOF        38
%define ERROR_BROKEN_PIPE       109
%define ERROR_FILE_TOO_LARGE    223
%define ERROR_MORE_DATA         234
%define ERROR_IO_PENDING        997

%define GENERIC_READ            0x80000000
%define GENERIC_WRITE           0x40000000
%define FILE_APPEND_DATA        0x4
%define FILE_READ_ATTRIBUTES    0x80
%define FILE_WRITE_ATTRIBUTES   0x100
%define FILE_SHARE_ALL          0x7     ; read, write and delete: other proxies use the same files
%define FILE_ATTRIBUTE_DIRECTORY 0x10
%define FILE_ATTRIBUTE_NORMAL   0x80
%define FILE_TYPE_PIPE          3
%define CREATE_ALWAYS           2
%define OPEN_EXISTING           3
%define OPEN_ALWAYS             4
%define MOVEFILE_REPLACE_EXISTING 1

%define MEM_COMMIT              0x1000
%define MEM_RESERVE             0x2000
%define MEM_DECOMMIT            0x4000
%define MEM_RELEASE             0x8000
%define PAGE_READWRITE          0x04

%define WAIT_OBJECT_0           0
%define WAIT_IO_COMPLETION      0xC0
%define WAIT_TIMEOUT            0x102
%define INFINITE                0xFFFFFFFF

%define CP_UTF8                 65001

; ---- Imports -------------------------------------------------------------------

; IMPORTS function, count [, function, count ...] - functions of the system, and
; how many arguments each takes. From the fifth on they lie on the stack on
; x86-64 and in registers on ARM64, so the translation of a call needs the count.
; CALL_ADDRESS register, count - calls such a function by its address.
%ifdef ARM64
    %macro IMPORTS 2-*
        %rep %0 / 2
            @import %1, %2
            %rotate 2
        %endrep
    %endmacro
    %macro CALL_ADDRESS 2
        @system %1, %2
    %endmacro
%else
    %macro IMPORTS 2-*
        %rep %0 / 2
            extern %1
            %rotate 2
        %endrep
    %endmacro
    %macro CALL_ADDRESS 2
        call    %1
    %endmacro
%endif

IMPORTS AcquireSRWLockExclusive, 1, ReleaseSRWLockExclusive, 1, SleepConditionVariableSRW, 4
IMPORTS WakeAllConditionVariable, 1, AddVectoredExceptionHandler, 2, CancelIoEx, 2, CloseHandle, 1
IMPORTS CreateDirectoryW, 2, CreateFileW, 7, CreateJobObjectW, 2, CreateNamedPipeW, 8, CreateProcessW, 10
IMPORTS CreateThread, 6, DeleteFileW, 1, DeleteProcThreadAttributeList, 1, ExitProcess, 1, FormatMessageW, 7
IMPORTS GetCommandLineW, 0, GetCurrentProcessId, 0, GetEnvironmentVariableW, 3, GetExitCodeProcess, 2
IMPORTS GetFileAttributesExW, 3, GetFileSizeEx, 2, GetFullPathNameW, 4, GetLastError, 0
IMPORTS GetLocalTime, 1, GetLongPathNameW, 3, GetOverlappedResult, 4, GetProcAddress, 2, RtlPcToFileHeader, 2
IMPORTS GetStdHandle, 1, GetTickCount64, 0, HeapSetInformation, 4
IMPORTS InitializeProcThreadAttributeList, 4, MoveFileExW, 3, PeekNamedPipe, 6, QueryPerformanceCounter, 1
IMPORTS QueueUserAPC, 3, K32EmptyWorkingSet, 1, ReadFile, 5, ReadFileEx, 5, SearchPathW, 6
IMPORTS SetInformationJobObject, 4, SleepEx, 2, SwitchToThread, 0, TerminateJobObject, 2, TerminateProcess, 2
IMPORTS UpdateProcThreadAttribute, 7, VirtualAlloc, 4, VirtualFree, 3, WaitForSingleObject, 2
IMPORTS WaitForSingleObjectEx, 3, WideCharToMultiByte, 8, WriteFile, 5, WriteFileEx, 5

IMPORTS NtClose, 1, NtQueryInformationFile, 5, NtReadFile, 9, NtSetInformationFile, 5, NtWaitForSingleObject, 3
IMPORTS NtWriteFile, 9, NtOpenFile, 6, RtlNtStatusToDosError, 1 ; ntdll.dll's (ntdll.def)
extern __imp_NtReadFile                 ; the address of the function itself, not of the jump to it

; ---- lazymcp's own functions that only Windows has, by file ----------------------

%ifndef IN_SYSTEM
extern widen, ntdll_function, heap_shrink, trim
%endif
%ifndef IN_NT
extern nt_transfer, nt_name, nt_open
%endif
%ifndef IN_PATHS
extern default_root
%endif
%ifndef IN_OUTPUT
extern client_output, out_finish
%endif

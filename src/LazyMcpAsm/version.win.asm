; =============================================================================
; version.win.asm - what Windows shows about this file: Explorer's details, Task
; Manager's description, the version that is installed.
;
; Footgun: it says nothing certain about a running copy. An install renames the
; file old sessions still run, and Windows then reads the new file's version
; for them, too. Only the time a copy was started tells which one it runs.
;
; It costs a waiting copy nothing: the pages are read by whoever asks, from the
; file, and never by this program.
;
; Two formats, one inside the other: a resource directory (type, then name,
; then language) that ends in the VS_VERSIONINFO tree, whose nodes all start
; with their length, their value's length and their value's kind.
; =============================================================================
%include "lazymcp.inc"

%define RT_VERSION          16
%define ENGLISH             0x0409
%define UTF16               1200        ; the code page of the strings
%define SUBDIRECTORY        0x80000000  ; the entry leads to a directory, not to data

; DIRECTORY id, target - a resource directory with one entry.
%macro DIRECTORY 2
    dd      0, 0, 0                     ; characteristics, time, version: unused
    dw      0, 1                        ; entries with names, entries with ids
    dd      %1, %2
%endmacro

; VERSION_WORDS major, minor, build, revision - a version as Windows stores it:
; two 32-bit numbers, the higher half of each being the earlier part.
%macro VERSION_WORDS 4
    dw      %2, %1, %4, %3
%endmacro

; NODE_KEY 'name' - a node's name; its value starts at the next multiple of 4.
%macro NODE_KEY 1
    dw      __utf16__(%1), 0
    align   4, db 0
%endmacro

; VERSION_STRING 'name', 'value' - one line of Explorer's details.
%macro VERSION_STRING 2
    align   4, db 0
%%node:
    dw      %%end - %%node, (%%end - %%value) / 2, 1
    NODE_KEY %1
%%value:
    dw      __utf16__(%2), 0
%%end:
%endmacro

section .rsrc rdata align=8

resources:
    DIRECTORY RT_VERSION, SUBDIRECTORY + (names - resources)
names:
    DIRECTORY 1, SUBDIRECTORY + (languages - resources)
languages:
    DIRECTORY ENGLISH, information - resources
information:                            ; NASM warns of every 32-bit address; this one counts from the image's
[warning -reloc-abs-dword]              ; start, wherever that is
    dd      version wrt ..imagebase, version_end - version, UTF16, 0
[warning *reloc-abs-dword]

    align   8, db 0
version:                                ; VS_VERSIONINFO
    dw      version_end - version, fixed_end - fixed, 0
    NODE_KEY 'VS_VERSION_INFO'
fixed:                                  ; VS_FIXEDFILEINFO
    dd      0xFEEF04BD, 0x00010000
    VERSION_WORDS LAZYMCP_VERSION_NUMBERS
    VERSION_WORDS LAZYMCP_VERSION_NUMBERS
    dd      0x3F, 0                     ; no debug, prerelease or patched build
    dd      0x00040004, 1, 0            ; a program for 32- and 64-bit Windows
    dd      0, 0                        ; no date: the same source gives the same file
fixed_end:

strings:
    dw      strings_end - strings, 0, 1
    NODE_KEY 'StringFileInfo'
table:
    dw      strings_end - table, 0, 1
    NODE_KEY '040904b0'                 ; ENGLISH and UTF16, in hexadecimal
    VERSION_STRING 'CompanyName', 'LazyMcpAsm'
    VERSION_STRING 'FileDescription', 'Lazy stdio MCP proxy'
    VERSION_STRING 'FileVersion', LAZYMCP_VERSION_TEXT
    VERSION_STRING 'InternalName', 'lazymcp'
    VERSION_STRING 'LegalCopyright', '© 2026 Eli Belash'
    VERSION_STRING 'OriginalFilename', 'lazymcp.exe'
    VERSION_STRING 'ProductName', 'LazyMcpAsm'
    VERSION_STRING 'ProductVersion', LAZYMCP_VERSION_TEXT
strings_end:

    align   4, db 0
translations:                           ; which of the tables above there are
    dw      version_end - translations, 0, 1
    NODE_KEY 'VarFileInfo'
translation:
    dw      version_end - translation, 4, 0
    NODE_KEY 'Translation'
    dw      ENGLISH, UTF16
version_end:

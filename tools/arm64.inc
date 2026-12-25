; =============================================================================
; arm64.inc - what the sources see instead of the SDK's asmsdk.inc while
; Arm64.cs reads them: the same macros, which write down what they stand for
; instead of assembling it. NASM only runs its preprocessor then, so a line that
; begins with @ reaches the translator as it is.
;
;   @function hidden|exported, name     a function begins; its pushes follow
;   @end name                           it ends
;   @import name, count                 a function of the system, and how many
;                                       arguments it takes: from the fifth on they
;                                       lie on the stack on x86-64 and not on ARM64
;   @system register, count             a call of such a function by its address
; =============================================================================
%ifndef ASMSDK_INC
%define ASMSDK_INC
default rel

; ASMSDK_BEGIN scope, name [, arguments [, register ...]]
%macro ASMSDK_BEGIN 2-*
    %push asmsdk_function
    %xdefine %$function %2
    %xdefine %$gprs
    %assign %$gpr_count 0
    @function %1, %2
    %if %0 > 3
        %rotate 3
        %rep %0 - 3
            push    %1
            %if %$gpr_count
                %xdefine %$gprs %$gprs, %1
            %else
                %xdefine %$gprs %1
            %endif
            %assign %$gpr_count %$gpr_count + 1
            %rotate 1
        %endrep
    %endif
%endmacro

%macro ASMSDK_POP_REVERSE 1-*
    %rep %0
        %rotate -1
        pop     %1
    %endrep
%endmacro

%macro FUNCTION 1-*
    ASMSDK_BEGIN exported, %{1:-1}
%endmacro
%macro HIDDEN_FUNCTION 1-*
    ASMSDK_BEGIN hidden, %{1:-1}
%endmacro
%macro RETURN 0
    %if %$gpr_count > 0
        ASMSDK_POP_REVERSE %$gprs
    %endif
    ret
%endmacro
%macro ENDFUNCTION 0
    @end %$function
    %pop
%endmacro

; PROTO is for the C# bindings, which take a prototype from any one platform.
%macro PROTO 1+
    @proto %1
%endmacro

%endif

; Independent script/script-extension tests.
format ELF64
use64
include '../lib/text/unicode_script.inc'
extrn unicode_script
extrn unicode_script_extensions

section '.text' executable
public _start
_start:
    mov edi, 0x41
    call unicode_script
    cmp eax, SCRIPT_LATIN
    jne fail1
    mov edi, 0x0627
    call unicode_script
    cmp eax, SCRIPT_ARABIC
    jne fail1
    mov edi, 0x05D0
    call unicode_script
    cmp eax, SCRIPT_HEBREW
    jne fail1
    mov edi, 0x30
    call unicode_script
    cmp eax, SCRIPT_COMMON
    jne fail1
    mov edi, 0x1F600
    call unicode_script
    cmp eax, SCRIPT_COMMON
    jne fail1
    mov edi, 0x10FFFF
    call unicode_script
    cmp eax, SCRIPT_UNKNOWN
    jne fail1

    ; A code point with no Script_Extensions falls back to Script.
    mov edi, 0x41
    lea rsi, [buf]
    mov edx, 8
    call unicode_script_extensions
    cmp eax, 1
    jne fail2
    cmp dword [buf], SCRIPT_LATIN
    jne fail2

    ; U+0640 ARABIC TATWEEL has a multi-script extension set.
    mov edi, 0x0640
    lea rsi, [buf]
    mov edx, 32
    call unicode_script_extensions
    cmp eax, -1
    je fail3
    test eax, eax
    jz fail3
    cmp eax, 32
    ja fail3
    xor ecx, ecx
.find_arab:
    cmp ecx, eax
    jae fail3
    cmp dword [buf + rcx*4], SCRIPT_ARABIC
    je .found
    inc ecx
    jmp .find_arab
.found:

    ; Insufficient capacity is rejected without a partial success claim.
    mov edi, 0x0640
    lea rsi, [buf]
    xor edx, edx
    call unicode_script_extensions
    cmp rax, -1
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 16
buf: rd 64

; Independent UTF-32 conversion tests.
format ELF64
use64
include '../lib/text/utf32.inc'
extrn utf8_to_u32
extrn u32_to_utf8

section '.text' executable
public _start
_start:
    cld
    lea rdi, [utf8_in]
    mov esi, 8
    lea rdx, [cps]
    mov ecx, 3
    call utf8_to_u32
    cmp rax, 3
    jne fail1
    cmp dword [cps], 0x41
    jne fail2
    cmp dword [cps + 4], 0x20AC
    jne fail2
    cmp dword [cps + 8], 0x1F600
    jne fail2

    lea rdi, [cps]
    mov esi, 3
    lea rdx, [utf8_back]
    mov ecx, 8
    call u32_to_utf8
    cmp rax, 8
    jne fail3
    lea rdi, [utf8_back]
    lea rsi, [utf8_in]
    mov ecx, 8
.compare:
    test ecx, ecx
    jz .invalid
    mov al, [rdi]
    cmp al, [rsi]
    jne fail4
    inc rdi
    inc rsi
    dec ecx
    jmp .compare
.invalid:
    lea rdi, [surrogate]
    mov esi, 1
    lea rdx, [utf8_back]
    mov ecx, 4
    call u32_to_utf8
    cmp rax, -1
    jne fail5
    lea rdi, [utf8_in]
    mov esi, 8
    lea rdx, [cps]
    mov ecx, 2
    call utf8_to_u32
    cmp rax, -1
    jne fail6
    lea rdi, [cps]
    mov esi, 3
    lea rdx, [utf8_back]
    mov ecx, 7
    call u32_to_utf8
    cmp rax, -1
    jne fail7

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
utf8_in: db 0x41, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80
surrogate: dd 0xD800

section '.bss' writeable align 16
cps: rd 3
utf8_back: rb 8

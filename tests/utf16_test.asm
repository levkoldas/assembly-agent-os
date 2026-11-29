; Independent UTF-16LE conversion tests.
format ELF64
use64
include '../lib/text/utf16.inc'
extrn utf16le_to_utf8
extrn utf8_to_utf16le

section '.text' executable
public _start
_start:
    cld
    lea rdi, [utf8_in]
    mov esi, 8
    lea rdx, [u16_out]
    mov ecx, 4
    call utf8_to_utf16le
    cmp rax, 4
    jne fail1
    cmp word [u16_out], 0x0041
    jne fail2
    cmp word [u16_out + 2], 0x20AC
    jne fail2
    cmp word [u16_out + 4], 0xD83D
    jne fail2
    cmp word [u16_out + 6], 0xDE00
    jne fail2

    lea rdi, [u16_out]
    mov esi, 4
    lea rdx, [utf8_back]
    mov ecx, 8
    call utf16le_to_utf8
    cmp rax, 8
    jne fail3
    lea rdi, [utf8_back]
    lea rsi, [utf8_in]
    mov ecx, 8
.compare:
    test ecx, ecx
    jz .capacity
    mov al, [rdi]
    cmp al, [rsi]
    jne fail4
    inc rdi
    inc rsi
    dec ecx
    jmp .compare
.capacity:
    lea rdi, [u16_out]
    mov esi, 4
    lea rdx, [utf8_back]
    mov ecx, 7
    call utf16le_to_utf8
    cmp rax, -1
    jne fail5

    ; Lone high surrogate is invalid.
    lea rdi, [lone]
    mov esi, 1
    lea rdx, [u16_out]
    mov ecx, 4
    call utf16le_to_utf8
    cmp rax, -1
    jne fail6

    ; Overlong UTF-8 is invalid.
    lea rdi, [bad_utf8]
    mov esi, 2
    lea rdx, [u16_out]
    mov ecx, 4
    call utf8_to_utf16le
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
bad_utf8: db 0xC0, 0x80
lone: dw 0xD800

section '.bss' writeable align 16
u16_out: rw 4
utf8_back: rb 8

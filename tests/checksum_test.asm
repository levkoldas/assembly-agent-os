; Independent IEEE CRC-32 and Adler-32 tests.
format ELF64
use64
include '../lib/base/checksum.inc'
extrn crc32_ieee
extrn crc32_ieee_update
extrn adler32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [check]
    mov esi, 9
    call crc32_ieee
    cmp eax, 0xCBF43926
    jne fail1
    lea rdi, [check]
    xor esi, esi
    call crc32_ieee
    test eax, eax
    jnz fail2
    ; incremental equality
    lea rdi, [check]
    mov esi, 9
    call crc32_ieee
    mov [whole], eax
    mov edi, 0xFFFFFFFF
    lea rsi, [check]
    mov edx, 4
    call crc32_ieee_update
    mov edi, eax
    lea rsi, [check + 4]
    mov edx, 5
    call crc32_ieee_update
    not eax
    cmp eax, [whole]
    jne fail3
    ; Adler-32("Wikipedia")
    lea rdi, [wiki]
    mov esi, 9
    call adler32
    cmp eax, 0x11E60398
    jne fail4
    lea rdi, [wiki]
    xor esi, esi
    call adler32
    cmp eax, 1
    jne fail5
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

section '.rodata' align 16
check: db '123456789'
wiki:  db 'Wikipedia'
section '.bss' writeable align 16
whole:  rd 1
result: rd 1

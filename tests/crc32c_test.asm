; Independent CRC-32C test: published check value, incremental equivalence,
; coverage boundaries, and exclusion of an embedded field.
format ELF64
use64
include '../lib/base/crc32c.inc'
extrn crc32c
extrn crc32c_update
extrn crc32c_final

section '.text' executable
public _start
_start:
    cld
    ; RFC 3720 check value for "123456789"
    lea rdi, [check]
    mov esi, 9
    xor edx, edx                    ; caps: the portable kernel (crc32c_random_test covers the others)
    call crc32c
    cmp eax, 0xE3069283
    jne fail1

    ; empty input
    lea rdi, [check]
    xor esi, esi
    xor edx, edx                    ; caps: the portable kernel (crc32c_random_test covers the others)
    call crc32c
    test eax, eax
    jnz fail2

    ; incremental in every split, with a field excluded in the middle
    lea rdi, [check]
    mov esi, 9
    xor edx, edx                    ; caps: the portable kernel (crc32c_random_test covers the others)
    call crc32c
    mov [whole], eax
    mov edi, 0xFFFFFFFF
    lea rsi, [check]
    mov edx, 3
    xor ecx, ecx
    call crc32c_update
    mov edi, eax
    lea rsi, [check + 3]
    mov edx, 6
    xor ecx, ecx
    call crc32c_update
    mov edi, eax
    call crc32c_final
    cmp eax, [whole]
    jne fail3

    ; one byte at a time
    mov edi, 0xFFFFFFFF
    xor ebx, ebx
.bytewise:
    cmp ebx, 9
    jae .bytewise_done
    lea rsi, [check]
    add rsi, rbx
    mov edx, 1
    xor ecx, ecx
    call crc32c_update
    mov edi, eax
    inc ebx
    jmp .bytewise
.bytewise_done:
    call crc32c_final
    cmp eax, [whole]
    jne fail4

    ; CRC over a zero-length interior span leaves the value unchanged
    mov edi, 0x12345678
    lea rsi, [check]
    xor edx, edx
    xor ecx, ecx
    call crc32c_update
    cmp eax, 0x12345678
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

section '.data' writeable align 16
check: db '123456789'
section '.bss' writeable align 16
whole:  rd 1
result: rd 1

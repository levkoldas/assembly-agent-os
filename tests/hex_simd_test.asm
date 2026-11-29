; SSE2 hexadecimal block codec tests.
format ELF64
use64
extrn hex_encode_8_simd
extrn hex_decode_16_simd

section '.text' executable
public _start
_start:
    cld
    lea rdi, [bytes]
    lea rsi, [encoded]
    call hex_encode_8_simd
    test eax, eax
    jnz fail1
    lea rsi, [expected]
    lea rdi, [encoded]
    mov ecx, 16
    call compare_bytes
    test eax, eax
    jnz fail1
    lea rdi, [encoded]
    lea rsi, [decoded]
    call hex_decode_16_simd
    test eax, eax
    jnz fail2
    lea rdi, [bytes]
    lea rsi, [decoded]
    mov ecx, 8
    call compare_bytes
    test eax, eax
    jnz fail2
    ; Uppercase input decodes identically.
    lea rdi, [expected_upper]
    lea rsi, [decoded]
    call hex_decode_16_simd
    test eax, eax
    jnz fail3
    lea rdi, [bytes]
    lea rsi, [decoded]
    mov ecx, 8
    call compare_bytes
    test eax, eax
    jnz fail3
    ; Invalid hex characters are rejected.
    lea rdi, [bad_hex]
    lea rsi, [decoded]
    call hex_decode_16_simd
    cmp eax, 1
    jne fail4
    ; Non-ASCII is rejected.
    lea rdi, [bad_ascii]
    lea rsi, [decoded]
    call hex_decode_16_simd
    cmp eax, 1
    jne fail4

    mov eax, 60
    xor edi, edi
    syscall

compare_bytes:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    mov al, [rdi + rdx]
    cmp al, [rsi + rdx]
    jne .bad
    inc edx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
bytes:          db 0x00,0x01,0x0A,0x0F,0x10,0x7F,0x80,0xFF
expected:       db '00010a0f107f80ff'
expected_upper: db '00010A0F107F80FF'
bad_hex:        db '00010a0f107f80fg'
bad_ascii:      db '00010a0f107f80f',0x80

section '.bss' writeable align 64
encoded: rq 2
decoded: rq 1

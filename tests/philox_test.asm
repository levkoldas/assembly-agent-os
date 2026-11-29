; Philox4x64-10 known-answer tests from Random123's kat_vectors.
format ELF64
use64
extrn philox4x64_10
extrn philox4x64_inc

section '.text' executable
public _start
_start:
    cld

    ; Zero counter and key.
    lea rdi, [ctr]
    lea rsi, [key]
    call philox4x64_10
    lea rdi, [ctr]
    lea rsi, [expected_zero]
    call compare4
    test eax, eax
    jnz fail1

    ; All-ones counter and key.
    lea rdi, [ctr]
    mov rax, -1
    mov [rdi], rax
    mov [rdi + 8], rax
    mov [rdi + 16], rax
    mov [rdi + 24], rax
    lea rsi, [key]
    mov [rsi], rax
    mov [rsi + 8], rax
    call philox4x64_10
    lea rdi, [ctr]
    lea rsi, [expected_ff]
    call compare4
    test eax, eax
    jnz fail2

    ; pi-derived counter and key.
    lea rdi, [ctr]
    lea rsi, [pi_ctr]
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    lea rdi, [key]
    lea rsi, [pi_key]
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    lea rdi, [ctr]
    lea rsi, [key]
    call philox4x64_10
    lea rdi, [ctr]
    lea rsi, [expected_pi]
    call compare4
    test eax, eax
    jnz fail3

    ; Counter increment and carry.
    lea rdi, [ctr]
    mov qword [ctr], 0
    mov qword [ctr + 8], 0
    mov qword [ctr + 16], 0
    mov qword [ctr + 24], 0
    call philox4x64_inc
    test eax, eax
    jnz fail4
    cmp qword [ctr], 1
    jne fail4
    mov rax, -1
    mov [ctr], rax
    mov [ctr + 8], rax
    mov [ctr + 16], rax
    mov [ctr + 24], rax
    call philox4x64_inc
    cmp eax, 1
    jne fail4
    cmp qword [ctr], 0
    jne fail4
    cmp qword [ctr + 8], 0
    jne fail4
    cmp qword [ctr + 16], 0
    jne fail4
    cmp qword [ctr + 24], 0
    jne fail4

    mov eax, 60
    xor edi, edi
    syscall

; compare4(rdi=actual, rsi=expected) -> eax 0 if all four qwords match.
compare4:
    mov rax, [rdi]
    cmp rax, [rsi]
    jne .bad
    mov rax, [rdi + 8]
    cmp rax, [rsi + 8]
    jne .bad
    mov rax, [rdi + 16]
    cmp rax, [rsi + 16]
    jne .bad
    mov rax, [rdi + 24]
    cmp rax, [rsi + 24]
    jne .bad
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

section '.rodata' align 8
pi_ctr:
    dq 0x243F6A8885A308D3, 0x13198A2E03707344
    dq 0xA4093822299F31D0, 0x082EFA98EC4E6C89
pi_key:
    dq 0x452821E638D01377, 0xBE5466CF34E90C6C
expected_zero:
    dq 0x16554D9ECA36314C, 0xDB20FE9D672D0FDC
    dq 0xD7E772CEE186176B, 0x7E68B68AEC7BA23B
expected_ff:
    dq 0x87B092C3013FE90B, 0x438C3C67BE8D0224
    dq 0x9CC7D7C69CD777B6, 0xA09CAEBF594F0BA0
expected_pi:
    dq 0xA528F45403E61D95, 0x38C72DBD566E9788
    dq 0xA5A1610E72FD18B5, 0x57BD43B5E52B7FE6

section '.bss' writeable align 64
ctr: rq 4
key: rq 2

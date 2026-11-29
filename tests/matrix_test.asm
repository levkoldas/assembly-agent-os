; Dense f32 matrix multiply tests.
format ELF64
use64
extrn matmul_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [A]
    lea rsi, [B]
    lea rdx, [C]
    mov ecx, 2
    mov r8d, 2
    mov r9d, 3
    call matmul_f32
    test eax, eax
    jnz fail1
    lea rdi, [C]
    lea rsi, [expected]
    mov ecx, 4
    call compare_f32
    ; Zero dimension is accepted only as an empty product.
    lea rdi, [A]
    lea rsi, [B]
    lea rdx, [C]
    mov ecx, 2
    xor r8d, r8d
    mov r9d, 3
    call matmul_f32
    test eax, eax
    jnz fail2
    ; Null input with nonzero dimensions is rejected.
    xor edi, edi
    lea rsi, [B]
    lea rdx, [C]
    mov ecx, 2
    mov r8d, 2
    mov r9d, 3
    call matmul_f32
    cmp eax, 1
    jne fail3
    mov eax, 60
    xor edi, edi
    syscall

compare_f32:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    movss xmm0, [rdi + rdx*4]
    subss xmm0, [rsi + rdx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja .bad
    inc edx
    jmp .loop
.ok:
    ret
.bad:
    mov eax, 1
    jmp fail1

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
A: dd 1.0,2.0,3.0, 4.0,5.0,6.0
B: dd 7.0,8.0, 9.0,10.0, 11.0,12.0
expected: dd 58.0,64.0,139.0,154.0
tol: dd 0.0001
    align 16
abs_mask: dq 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 64
C: rd 4

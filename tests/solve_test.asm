; Gaussian elimination tests.
format ELF64
use64
extrn gauss_solve_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [A]
    lea rsi, [b]
    lea rdx, [x]
    mov ecx, 2
    call gauss_solve_f32
    test eax, eax
    jnz fail1
    lea rdi, [x]
    lea rsi, [expected]
    mov ecx, 2
    call compare_f32
    ; Singular matrix.
    lea rdi, [singA]
    lea rsi, [singb]
    lea rdx, [x]
    mov ecx, 2
    call gauss_solve_f32
    cmp eax, 1
    jne fail2
    ; x may alias b.
    lea rdi, [A2]
    lea rsi, [b2]
    lea rdx, [b2]
    mov ecx, 2
    call gauss_solve_f32
    test eax, eax
    jnz fail3
    lea rdi, [b2]
    lea rsi, [expected]
    mov ecx, 2
    call compare_f32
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

section '.data' writeable align 16
A:  dd 2.0,1.0, 1.0,3.0
A2: dd 2.0,1.0, 1.0,3.0
singA: dd 1.0,2.0, 2.0,4.0
b:  dd 3.0,5.0
b2: dd 3.0,5.0
singb: dd 1.0,2.0
expected: dd 0.8,1.4
tol: dd 0.00001
    align 16
abs_mask: dq 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 64
x: rd 2

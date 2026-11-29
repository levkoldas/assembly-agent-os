include 'banded_cholesky_f64.inc'

format ELF64
use64

section '.text' executable

public banded_cholesky_f64
public banded_cholesky_solve_f64

; banded_cholesky_f64(rdi=ctx)
banded_cholesky_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r15, [r12 + BC_A]
    mov rbx, [r12 + BC_L]
    mov r13, [r12 + BC_N]
    mov r14, [r12 + BC_W]
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test r13, r13
    jz .bad
    mov rax, r13
    mul r14
    test rdx, rdx
    jnz .bad
    add rax, r13
    jc .bad
    xor ebp, ebp
.ifor:
    cmp rbp, r13
    jae .ok
    mov r9, rbp
    imul r9, r14
    mov r11, rbp
    sub r11, r14
    jns .jstart
    xor r11d, r11d
.jstart:
    mov r8, r11
.jloop:
    cmp r8, rbp
    ja .inext
    mov rax, r9
    add rax, r8
    add rax, r14
    movsd xmm0, [r15 + rax*8]
    mov r10, r11
.kloop:
    cmp r10, r8
    jae .ksum
    mov rax, r9
    add rax, r10
    add rax, r14
    movsd xmm1, [rbx + rax*8]
    mov rax, r8
    imul rax, r14
    add rax, r10
    add rax, r14
    movsd xmm2, [rbx + rax*8]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    inc r10
    jmp .kloop
.ksum:
    cmp r8, rbp
    jne .offdiag
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .notpd
    sqrtsd xmm0, xmm0
    mov rax, r9
    add rax, r8
    add rax, r14
    movsd [rbx + rax*8], xmm0
    jmp .jnext
.offdiag:
    mov rax, r8
    imul rax, r14
    add rax, r8
    add rax, r14
    movsd xmm1, [rbx + rax*8]
    divsd xmm0, xmm1
    mov rax, r9
    add rax, r8
    add rax, r14
    movsd [rbx + rax*8], xmm0
.jnext:
    inc r8
    jmp .jloop
.inext:
    inc rbp
    jmp .ifor
.ok:
    xor eax, eax
    jmp .out
.notpd:
    mov eax, 2
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; banded_cholesky_solve_f64(rdi=ctx, rsi=b, rdx=x)
banded_cholesky_solve_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov rbx, rsi
    mov rbp, rdx
    test r12, r12
    jz .bad
    mov r15, [r12 + BC_L]
    mov r13, [r12 + BC_N]
    mov r14, [r12 + BC_W]
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    xor r8d, r8d
.forward:
    cmp r8, r13
    jae .backward_start
    movsd xmm0, [rbx + r8*8]
    mov r9, r8
    imul r9, r14
    mov r11, r8
    sub r11, r14
    jns .fstart
    xor r11d, r11d
.fstart:
    mov r10, r11
.fk:
    cmp r10, r8
    jae .fdiag
    mov rax, r9
    add rax, r10
    add rax, r14
    movsd xmm1, [r15 + rax*8]
    mulsd xmm1, [rbp + r10*8]
    subsd xmm0, xmm1
    inc r10
    jmp .fk
.fdiag:
    mov rax, r9
    add rax, r8
    add rax, r14
    divsd xmm0, [r15 + rax*8]
    movsd [rbp + r8*8], xmm0
    inc r8
    jmp .forward
.backward_start:
    mov r8, r13
    dec r8
.backward:
    cmp r8, 0
    jl .ok
    movsd xmm0, [rbp + r8*8]
    mov r9, r8
    imul r9, r14
    mov r11, r8
    add r11, r14
    mov rax, r13
    dec rax
    cmp r11, rax
    jbe .bstart
    mov r11, rax
.bstart:
    mov r10, r8
    inc r10
.bk:
    cmp r10, r11
    ja .bdiag
    mov rax, r10
    imul rax, r14
    add rax, r8
    add rax, r14
    movsd xmm1, [r15 + rax*8]
    mulsd xmm1, [rbp + r10*8]
    subsd xmm0, xmm1
    inc r10
    jmp .bk
.bdiag:
    mov rax, r9
    add rax, r8
    add rax, r14
    divsd xmm0, [r15 + rax*8]
    movsd [rbp + r8*8], xmm0
    dec r8
    jmp .backward
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

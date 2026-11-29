include 'solve_adjoint_f64.inc'

format ELF64
use64

extrn lu_solve_transpose_f64

section '.text' executable

public solve_adjoint_f64

; solve_adjoint_f64(rdi=ctx)
solve_adjoint_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r14, [r12 + SA_LU]
    mov r15, [r12 + SA_PIV]
    mov r13, [r12 + SA_N]
    mov rbx, [r12 + SA_X]
    mov rbp, [r12 + SA_G]
    mov r8, [r12 + SA_LAMBDA]
    mov r9, [r12 + SA_DB]
    mov r10, [r12 + SA_DA]
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test r13, r13
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test r10, r10
    jz .bad
    mov rdi, r14
    mov rsi, r15
    mov rdx, rbp
    mov rcx, r8
    mov r8d, r13d
    call lu_solve_transpose_f64
    test eax, eax
    jnz .bad
    mov r8, [r12 + SA_LAMBDA]
    mov r9, [r12 + SA_DB]
    mov r10, [r12 + SA_DA]
    xor r11d, r11d
.copy_db:
    cmp r11, r13
    jae .gradient
    mov rax, [r8 + r11*8]
    mov [r9 + r11*8], rax
    inc r11
    jmp .copy_db
.gradient:
    xor r11d, r11d
.row:
    cmp r11, r13
    jae .ok
    mov rdi, r11
    imul rdi, r13
    movsd xmm2, [r8 + r11*8]
    xorpd xmm3, xmm3
    subsd xmm3, xmm2
    xor rcx, rcx
.col:
    cmp rcx, r13
    jae .row_next
    movsd xmm0, [rbx + rcx*8]
    mulsd xmm0, xmm3
    mov rax, rdi
    add rax, rcx
    movsd [r10 + rax*8], xmm0
    inc rcx
    jmp .col
.row_next:
    inc r11
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

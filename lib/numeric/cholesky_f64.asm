include 'cholesky_f64.inc'

format ELF64
use64

section '.text' executable

public cholesky_f64
public cholesky_solve_f64

; cholesky_f64(rdi=a, rsi=l, edx=n)
cholesky_f64:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi                    ; a
    mov r13, rsi                    ; l
    mov r14, rdx                    ; n
    test r14, r14
    jle .bad_out
    cmp r12, r13
    je .bad_out
    mov r15, r14
    shl r15, 3                      ; stride
    ; zero l so the strict upper triangle is clean
    mov rdi, r13
    mov rcx, r14
    imul rcx, r14
    xor eax, eax
    rep stosq

    xor r8d, r8d                    ; i
.i_loop:
    cmp r8, r14
    jae .ok
    xor r9d, r9d                    ; j
.j_loop:
    cmp r9, r8
    ja .next_i
    ; sum = a[i][j] - sum_{k<j} L[i][k]*L[j][k]
    mov rax, r8
    imul rax, r15
    add rax, r13                    ; row i of L
    mov rdx, r9
    imul rdx, r15
    add rdx, r13                    ; row j of L
    mov rsi, r8
    imul rsi, r14
    shl rsi, 3
    add rsi, r12
    mov rcx, r9
    shl rcx, 3
    movsd xmm0, [rsi + rcx]         ; a[i][j]
    xor r10d, r10d                  ; k
.k_loop:
    cmp r10, r9
    jae .k_done
    movsd xmm1, [rax + r10*8]
    mulsd xmm1, [rdx + r10*8]
    subsd xmm0, xmm1
    inc r10
    jmp .k_loop
.k_done:
    cmp r9, r8
    jne .offdiag
    ; diagonal: require a positive value
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .notpd
    sqrtsd xmm0, xmm0
    mov rcx, r9
    shl rcx, 3
    movsd [rax + rcx], xmm0
    jmp .next_j
.offdiag:
    mov rcx, r9
    shl rcx, 3
    movsd xmm1, [rdx + rcx]         ; L[j][j]
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    je .notpd
    divsd xmm0, xmm1
    movsd [rax + rcx], xmm0
.next_j:
    inc r9
    jmp .j_loop
.next_i:
    inc r8
    jmp .i_loop
.ok:
    xor eax, eax
    jmp .out
.notpd:
    mov eax, CHOLF64_ENOTPD
    jmp .out
.bad_out:
    mov eax, CHOLF64_EINVAL
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, CHOLF64_EINVAL
    ret

; cholesky_solve_f64(rdi=l, rsi=b, rdx=x, ecx=n)
cholesky_solve_f64:
    test rdi, rdi
    jz .sbad
    test rsi, rsi
    jz .sbad
    test rdx, rdx
    jz .sbad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; l
    mov r13, rsi                    ; b
    mov r14, rdx                    ; x
    mov r15, rcx                    ; n
    test r15, r15
    jle .sbad_pop
    cmp r13, r14
    je .sbad_pop
    mov rbp, r15
    shl rbp, 3                      ; stride
    mov rdi, r14
    mov rsi, r13
    mov rcx, r15
    rep movsq
    ; forward: L*y = b
    xor r8d, r8d
.f_i:
    cmp r8, r15
    jae .backward
    mov rax, r8
    imul rax, rbp
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    movsd xmm7, [rax + rcx]
    xorpd xmm2, xmm2
    ucomisd xmm7, xmm2
    je .ssingular
    movsd xmm0, [r14 + r8*8]
    xor r9d, r9d
.f_j:
    cmp r9, r8
    jae .f_store
    movsd xmm1, [rax + r9*8]
    mulsd xmm1, [r14 + r9*8]
    subsd xmm0, xmm1
    inc r9
    jmp .f_j
.f_store:
    divsd xmm0, xmm7
    movsd [r14 + r8*8], xmm0
    inc r8
    jmp .f_i
.backward:
    mov r8, r15
    dec r8
.b_i:
    cmp r8, 0
    jl .sok
    mov rax, r8
    imul rax, rbp
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    movsd xmm7, [rax + rcx]
    xorpd xmm2, xmm2
    ucomisd xmm7, xmm2
    je .ssingular
    movsd xmm0, [r14 + r8*8]
    lea r9, [r8 + 1]
    mov rdx, rax
    add rdx, rcx                    ; &L[i][i]
    add rdx, rbp                    ; &L[i+1][i]
.b_j:
    cmp r9, r15
    jae .b_store
    movsd xmm1, [rdx]
    mulsd xmm1, [r14 + r9*8]
    subsd xmm0, xmm1
    add rdx, rbp
    inc r9
    jmp .b_j
.b_store:
    divsd xmm0, xmm7
    movsd [r14 + r8*8], xmm0
    dec r8
    jmp .b_i
.sok:
    xor eax, eax
    jmp .sout
.ssingular:
    mov eax, CHOLF64_ENOTPD
    jmp .sout
.sbad_pop:
    mov eax, CHOLF64_EINVAL
.sout:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.sbad:
    mov eax, CHOLF64_EINVAL
    ret

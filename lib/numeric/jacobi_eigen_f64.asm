include 'jacobi_eigen_f64.inc'

format ELF64
use64

section '.text' executable

public jacobi_eigen_f64

; jacobi_eigen_f64(rdi=a, rsi=n, rdx=eval, rcx=evec)
jacobi_eigen_f64:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rsi, rsi
    jle .bad
    cmp rdi, rdx
    je .bad
    test rcx, rcx
    jz .validated
    cmp rcx, rdi
    je .bad
    cmp rcx, rdx
    je .bad
.validated:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi                    ; a
    mov r13, rsi                    ; n
    mov r14, rdx                    ; eval
    mov r15, rcx                    ; evec or null
    mov rbp, r13
    shl rbp, 3                      ; stride

    ; Build the identity in evec when requested.
    test r15, r15
    jz .sweep_start
    mov rdi, r15
    mov rcx, r13
    imul rcx, r13
    xor eax, eax
    rep stosq
    xor ecx, ecx
.qid:
    cmp rcx, r13
    jae .sweep_start
    mov rax, rcx
    imul rax, rbp
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    movsd xmm0, [jac64_one]
    movsd [r15 + rax], xmm0
    inc rcx
    jmp .qid

.sweep_start:
    mov qword [rsp + 40], 0         ; sweeps
.sweep:
    mov qword [rsp + 32], 0         ; changed
    mov qword [rsp + 16], 0         ; p
.p_loop:
    mov r8, [rsp + 16]
    mov rax, r13
    dec rax
    cmp r8, rax
    jae .sweep_done
    lea r9, [r8 + 1]                ; q
    mov [rsp + 24], r9
.q_loop:
    mov r8, [rsp + 16]
    mov r9, [rsp + 24]
    cmp r9, r13
    jae .p_next

    ; app = A[p][p], aqq = A[q][q], apq = A[p][q]
    mov rax, r8
    imul rax, rbp
    add rax, r12                    ; row p
    mov rcx, r8
    shl rcx, 3
    movsd xmm0, [rax + rcx]         ; app
    mov rdx, r9
    imul rdx, rbp
    add rdx, r12                    ; row q
    mov rcx, r9
    shl rcx, 3
    movsd xmm1, [rdx + rcx]         ; aqq
    mov rcx, r9
    shl rcx, 3
    movsd xmm2, [rax + rcx]         ; apq

    ; tol = eps*(|app|+|aqq|)
    movapd xmm3, xmm0
    andpd xmm3, [jac64_abs]
    movapd xmm4, xmm1
    andpd xmm4, [jac64_abs]
    addsd xmm3, xmm4
    mulsd xmm3, [jac64_eps]
    movapd xmm4, xmm2
    andpd xmm4, [jac64_abs]
    ucomisd xmm4, xmm3
    jbe .q_next

    ; tau = (aqq-app)/(2*apq)
    subsd xmm1, xmm0
    movapd xmm5, xmm2
    addsd xmm5, xmm5
    divsd xmm1, xmm5                ; tau
    ; t = sign/(|tau|+sqrt(1+tau^2)), sign=+1 for tau>=0
    xorpd xmm6, xmm6
    movapd xmm5, xmm1
    ucomisd xmm5, xmm6
    jb .tau_neg
    movsd xmm7, [jac64_one]         ; sign
    jmp .tau_abs
.tau_neg:
    movsd xmm7, [jac64_negone]
.tau_abs:
    andpd xmm5, [jac64_abs]         ; |tau|
    movapd xmm6, xmm5
    mulsd xmm6, xmm6
    addsd xmm6, [jac64_one]
    sqrtsd xmm6, xmm6
    addsd xmm5, xmm6                ; |tau|+sqrt
    divsd xmm7, xmm5                ; t
    ; c=1/sqrt(1+t^2), s=t*c
    movapd xmm5, xmm7
    mulsd xmm5, xmm5
    addsd xmm5, [jac64_one]
    sqrtsd xmm5, xmm5
    movsd xmm6, [jac64_one]
    divsd xmm6, xmm5                ; c
    movapd xmm5, xmm7
    mulsd xmm5, xmm6                ; s
    movsd [rsp + 0], xmm6           ; c
    movsd [rsp + 8], xmm5           ; s

    ; Left: rows p,q; columns advance by 8.
    mov rdi, r8
    imul rdi, rbp
    add rdi, r12
    mov rsi, r13
    mov rdx, 8
    xor ecx, ecx                    ; offset p = 0
    mov r8, r9
    sub r8, [rsp + 16]              ; q-p
    imul r8, rbp                    ; row offset
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    call rot_line

    ; Right: columns p,q; rows advance by stride.
    mov rdi, [rsp + 16]
    shl rdi, 3
    add rdi, r12
    mov rsi, r13
    mov rdx, rbp
    xor ecx, ecx
    mov r8, [rsp + 24]
    sub r8, [rsp + 16]
    shl r8, 3
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    call rot_line

    ; Q = Q*J.
    test r15, r15
    jz .rot_done
    mov rdi, [rsp + 16]
    shl rdi, 3
    add rdi, r15
    mov rsi, r13
    mov rdx, rbp
    xor ecx, ecx
    mov r8, [rsp + 24]
    sub r8, [rsp + 16]
    shl r8, 3
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    call rot_line
.rot_done:
    ; Force the annihilated pair to exact zero.
    mov rdi, [rsp + 16]
    imul rdi, rbp
    add rdi, r12
    mov r8, [rsp + 24]
    shl r8, 3
    add rdi, r8                     ; &A[p][q]
    mov qword [rdi], 0
    mov rdi, [rsp + 24]
    imul rdi, rbp
    add rdi, r12
    mov r8, [rsp + 16]
    shl r8, 3
    add rdi, r8                     ; &A[q][p]
    mov qword [rdi], 0
    mov qword [rsp + 32], 1

.q_next:
    inc qword [rsp + 24]
    jmp .q_loop
.p_next:
    inc qword [rsp + 16]
    jmp .p_loop

.sweep_done:
    cmp qword [rsp + 32], 0
    jne .sweep_again
    jmp .converged
.sweep_again:
    inc qword [rsp + 40]
    cmp qword [rsp + 40], JAC64_SWEEPS
    jb .sweep
    jmp .noconv

.converged:
    ; Store eigenvalues and make the matrix exactly diagonal.
    xor ecx, ecx
.eval_loop:
    cmp rcx, r13
    jae .zero_offdiag
    mov rax, rcx
    imul rax, rbp
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    movsd xmm0, [r12 + rax]
    movsd [r14 + rcx*8], xmm0
    inc rcx
    jmp .eval_loop
.zero_offdiag:
    xor r8d, r8d                    ; i
.zo_i:
    cmp r8, r13
    jae .ok
    lea r9, [r8 + 1]                ; j
.zo_j:
    cmp r9, r13
    jae .zo_next
    mov rax, r8
    imul rax, rbp
    add rax, r12
    mov rcx, r9
    shl rcx, 3
    add rax, rcx
    mov qword [rax], 0
    mov rax, r9
    imul rax, rbp
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    add rax, rcx
    mov qword [rax], 0
    inc r9
    jmp .zo_j
.zo_next:
    inc r8
    jmp .zo_i

.ok:
    xor eax, eax
    jmp .out
.noconv:
    mov eax, JAC64_ENOCONV
    jmp .out
.bad:
    mov eax, JAC64_EINVAL
    jmp .ret
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.ret:
    ret

; ---------------------------------------------------------------------------
; rot_line(rdi=base, rsi=count, rdx=step, rcx=off1, r8=off2, xmm0=c, xmm1=s)
; Applies [[c,-s],[s,c]] to every pair (base+i*step+off1, base+i*step+off2).
; ---------------------------------------------------------------------------
rot_line:
    movapd xmm8, xmm0
    movapd xmm9, xmm1
    mov r9, rdi
    add r9, rcx
    mov r10, rdi
    add r10, r8
    test rsi, rsi
    jz .rl_done
.rl_loop:
    movsd xmm2, [r9]
    movsd xmm3, [r10]
    movapd xmm4, xmm8
    mulsd xmm4, xmm2
    movapd xmm5, xmm9
    mulsd xmm5, xmm3
    subsd xmm4, xmm5
    movapd xmm5, xmm9
    mulsd xmm5, xmm2
    movapd xmm6, xmm8
    mulsd xmm6, xmm3
    addsd xmm5, xmm6
    movsd [r9], xmm4
    movsd [r10], xmm5
    add r9, rdx
    add r10, rdx
    dec rsi
    jnz .rl_loop
.rl_done:
    ret

section '.rodata' align 16
jac64_one:    dq 1.0
jac64_negone: dq -1.0
jac64_eps:    dq 2.220446049250313e-16
align 16
jac64_abs:    dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

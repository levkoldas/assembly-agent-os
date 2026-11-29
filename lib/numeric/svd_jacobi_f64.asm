include 'svd_jacobi_f64.inc'

format ELF64
use64

section '.text' executable

public svd_jacobi_f64

; svd_jacobi_f64(rdi=context)
svd_jacobi_f64:
    test rdi, rdi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov r12, [rdi + SVDJ64_A]
    mov rbx, [rdi + SVDJ64_M]
    mov rbp, [rdi + SVDJ64_N]
    mov r13, [rdi + SVDJ64_U]
    mov r14, [rdi + SVDJ64_S]
    mov r15, [rdi + SVDJ64_V]
    test r12, r12
    jz .bad_out
    test r13, r13
    jz .bad_out
    test r14, r14
    jz .bad_out
    test r15, r15
    jz .bad_out
    test rbx, rbx
    jle .bad_out
    test rbp, rbp
    jle .bad_out
    cmp rbx, rbp
    jb .bad_out
    cmp r12, r13
    je .bad_out
    cmp r12, r14
    je .bad_out
    cmp r12, r15
    je .bad_out
    cmp r13, r14
    je .bad_out
    cmp r13, r15
    je .bad_out
    cmp r14, r15
    je .bad_out
    mov rax, rbp
    shl rax, 3
    mov [rsp + 0], rax              ; row stride
    mov rax, rbx
    mul rbp                          ; m*n
    test rdx, rdx
    jnz .bad_out
    mov [rsp + 104], rax            ; element count

    ; u = a
    mov rdi, r13
    mov rsi, r12
    mov rcx, [rsp + 104]
    rep movsq
    ; v = identity
    mov rdi, r15
    mov rcx, rbp
    imul rcx, rbp
    xor eax, eax
    rep stosq
    xor ecx, ecx
.vid:
    cmp rcx, rbp
    jae .sweeps
    mov rax, rcx
    imul rax, [rsp + 0]
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    movsd xmm0, [svdj_one]
    movsd [r15 + rax], xmm0
    inc rcx
    jmp .vid

.sweeps:
    mov qword [rsp + 24], 0         ; sweeps
.sweep:
    mov qword [rsp + 32], 0         ; changed
    mov qword [rsp + 8], 0          ; p
.p_loop:
    mov r8, [rsp + 8]
    mov rax, rbp
    dec rax
    cmp r8, rax
    jae .sweep_done
    lea r9, [r8 + 1]                ; q
    mov [rsp + 16], r9
.q_loop:
    mov r8, [rsp + 8]
    mov r9, [rsp + 16]
    cmp r9, rbp
    jae .p_next

    ; alpha, beta, gamma over the two columns of u
    mov rdx, r13
    mov rcx, r8
    shl rcx, 3
    add rdx, rcx                    ; u[:,p]
    mov rsi, r13
    mov rcx, r9
    shl rcx, 3
    add rsi, rcx                    ; u[:,q]
    xorpd xmm0, xmm0                ; alpha
    xorpd xmm1, xmm1                ; beta
    xorpd xmm2, xmm2                ; gamma
    mov rcx, rbx
.sum:
    movsd xmm3, [rdx]
    movsd xmm4, [rsi]
    movapd xmm5, xmm3
    mulsd xmm5, xmm3
    addsd xmm0, xmm5
    movapd xmm5, xmm4
    mulsd xmm5, xmm4
    addsd xmm1, xmm5
    mulsd xmm3, xmm4
    addsd xmm2, xmm3
    add rdx, [rsp + 0]
    add rsi, [rsp + 0]
    dec rcx
    jnz .sum
    movsd [rsp + 56], xmm0          ; alpha
    movsd [rsp + 64], xmm1          ; beta
    movsd [rsp + 72], xmm2          ; gamma

    ; tol = eps*sqrt(alpha*beta)
    mulsd xmm0, xmm1
    sqrtsd xmm0, xmm0
    mulsd xmm0, [svdj_eps]
    movapd xmm3, xmm2
    andpd xmm3, [svdj_abs]
    ucomisd xmm3, xmm0
    jbe .q_next

    ; tau = (beta-alpha)/(2*gamma), then the stable Jacobi tangent.
    movsd xmm0, [rsp + 64]
    subsd xmm0, [rsp + 56]
    movsd xmm1, [rsp + 72]
    addsd xmm1, xmm1
    divsd xmm0, xmm1                ; tau
    xorpd xmm2, xmm2
    movapd xmm1, xmm0
    ucomisd xmm1, xmm2
    jb .tau_neg
    movsd xmm3, [svdj_one]
    jmp .tau_abs
.tau_neg:
    movsd xmm3, [svdj_negone]
.tau_abs:
    andpd xmm1, [svdj_abs]
    movapd xmm2, xmm1
    mulsd xmm2, xmm2
    addsd xmm2, [svdj_one]
    sqrtsd xmm2, xmm2
    addsd xmm1, xmm2
    divsd xmm3, xmm1                ; t
    movapd xmm1, xmm3
    mulsd xmm1, xmm3
    addsd xmm1, [svdj_one]
    sqrtsd xmm1, xmm1
    movsd xmm4, [svdj_one]
    divsd xmm4, xmm1                ; c
    mulsd xmm3, xmm4                ; s
    movsd [rsp + 40], xmm4
    movsd [rsp + 48], xmm3

    ; Rotate u columns p,q.
    mov rdi, r13
    mov rcx, r8
    shl rcx, 3
    add rdi, rcx
    mov rsi, rbx
    mov rdx, [rsp + 0]
    xor ecx, ecx
    mov r8, r9
    sub r8, [rsp + 8]
    shl r8, 3
    movsd xmm0, [rsp + 40]
    movsd xmm1, [rsp + 48]
    call rot_pair

    ; Rotate v columns p,q.
    mov rdi, r15
    mov rcx, [rsp + 8]
    shl rcx, 3
    add rdi, rcx
    mov rsi, rbp
    mov rdx, [rsp + 0]
    xor ecx, ecx
    mov r8, [rsp + 16]
    sub r8, [rsp + 8]
    shl r8, 3
    movsd xmm0, [rsp + 40]
    movsd xmm1, [rsp + 48]
    call rot_pair
    mov qword [rsp + 32], 1
.q_next:
    inc qword [rsp + 16]
    jmp .q_loop
.p_next:
    inc qword [rsp + 8]
    jmp .p_loop

.sweep_done:
    cmp qword [rsp + 32], 0
    jne .again
    jmp .normalize
.again:
    inc qword [rsp + 24]
    cmp qword [rsp + 24], SVDJ64_MAX_SWEEPS
    jb .sweep
    jmp .noconv

.normalize:
    ; s[j] = ||u[:,j]||; divide the column by it (zero columns stay zero).
    xor r8d, r8d                    ; j
.col:
    cmp r8, rbp
    jae .sort
    mov rdx, r13
    mov rcx, r8
    shl rcx, 3
    add rdx, rcx
    xorpd xmm0, xmm0
    mov rcx, rbx
.norm:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rdx, [rsp + 0]
    dec rcx
    jnz .norm
    sqrtsd xmm0, xmm0
    movsd [r14 + r8*8], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    ja .scale
    ; Zero the rank-deficient column.
    mov rdx, r13
    mov rcx, r8
    shl rcx, 3
    add rdx, rcx
    mov rcx, rbx
.zcol:
    mov qword [rdx], 0
    add rdx, [rsp + 0]
    dec rcx
    jnz .zcol
    inc r8
    jmp .col
.scale:
    movsd xmm1, [svdj_one]
    divsd xmm1, xmm0                ; 1/sigma
    mov rdx, r13
    mov rcx, r8
    shl rcx, 3
    add rdx, rcx
    mov rcx, rbx
.sc:
    movsd xmm2, [rdx]
    mulsd xmm2, xmm1
    movsd [rdx], xmm2
    add rdx, [rsp + 0]
    dec rcx
    jnz .sc
    inc r8
    jmp .col

.sort:
    ; Selection sort by descending singular value, permuting u and v columns.
    xor r8d, r8d                    ; i
.sort_i:
    mov rax, rbp
    dec rax
    cmp r8, rax
    jae .ok
    mov r9, r8                      ; max index
    lea r10, [r8 + 1]               ; j
.sort_j:
    cmp r10, rbp
    jae .sort_swap
    movsd xmm0, [r14 + r10*8]
    movsd xmm1, [r14 + r9*8]
    ucomisd xmm0, xmm1
    jbe .sort_next
    mov r9, r10
.sort_next:
    inc r10
    jmp .sort_j
.sort_swap:
    cmp r9, r8
    je .sort_advance
    movsd xmm0, [r14 + r8*8]
    movsd xmm1, [r14 + r9*8]
    movsd [r14 + r8*8], xmm1
    movsd [r14 + r9*8], xmm0
    ; swap u columns r8 and r9 over m rows
    mov rdi, r13
    mov rcx, r8
    shl rcx, 3
    add rdi, rcx
    mov rsi, r13
    mov rcx, r9
    shl rcx, 3
    add rsi, rcx
    mov rcx, rbx
.uswap:
    movsd xmm0, [rdi]
    movsd xmm1, [rsi]
    movsd [rdi], xmm1
    movsd [rsi], xmm0
    add rdi, [rsp + 0]
    add rsi, [rsp + 0]
    dec rcx
    jnz .uswap
    ; swap v columns r8 and r9 over n rows
    mov rdi, r15
    mov rcx, r8
    shl rcx, 3
    add rdi, rcx
    mov rsi, r15
    mov rcx, r9
    shl rcx, 3
    add rsi, rcx
    mov rcx, rbp
.vswap:
    movsd xmm0, [rdi]
    movsd xmm1, [rsi]
    movsd [rdi], xmm1
    movsd [rsi], xmm0
    add rdi, [rsp + 0]
    add rsi, [rsp + 0]
    dec rcx
    jnz .vswap
.sort_advance:
    inc r8
    jmp .sort_i
.ok:
    xor eax, eax
    jmp .out
.noconv:
    mov eax, SVDJ64_ENOCONV
    jmp .out
.bad_out:
    mov eax, SVDJ64_EINVAL
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, SVDJ64_EINVAL
    ret

; ---------------------------------------------------------------------------
; rot_pair(rdi=base, rsi=count, rdx=step, rcx=off1, r8=off2, xmm0=c, xmm1=s)
; Applies [[c,-s],[s,c]] to each pair (base+i*step+off1, base+i*step+off2).
; ---------------------------------------------------------------------------
rot_pair:
    movapd xmm8, xmm0
    movapd xmm9, xmm1
    mov r9, rdi
    add r9, rcx
    mov r10, rdi
    add r10, r8
    test rsi, rsi
    jz .rp_done
.rp_loop:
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
    jnz .rp_loop
.rp_done:
    ret

section '.rodata' align 16
svdj_one:    dq 1.0
svdj_negone: dq -1.0
svdj_eps:    dq 2.220446049250313e-16
align 16
svdj_abs:    dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

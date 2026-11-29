include 'schur_f64.inc'

format ELF64
use64

extrn jacobi_eigen_f64

section '.text' executable

public schur_f64

; schur_f64(rdi=a, rsi=n, rdx=wr, rcx=wi, r8=q)
schur_f64:
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .einval
    test rcx, rcx
    jz .einval
    test rsi, rsi
    jle .einval
    cmp rdi, r8
    je .einval
    cmp rdx, r8
    je .einval
    cmp rcx, r8
    je .einval
    cmp rdx, rdi
    je .einval
    cmp rcx, rdi
    je .einval
    cmp rdx, rcx
    je .einval
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov r12, rdi                    ; a
    mov r13, rsi                    ; n
    mov r15, rdx                    ; wr
    mov rbx, rcx                    ; wi
    mov rbp, r8                     ; q (may be null)
    mov r14, r13
    shl r14, 3                      ; row stride in bytes

    ; A numerically symmetric matrix uses the dedicated Jacobi path: it is
    ; more accurate than a general Hessenberg QR iteration for clustered
    ; spectra and avoids the extra work of a Schur basis.
    xor r8d, r8d                    ; i
.sym_i:
    mov rax, r13
    dec rax
    cmp r8, rax
    jae .symmetric
    lea r9, [r8 + 1]                ; j
.sym_j:
    cmp r9, r13
    jae .sym_next
    mov rax, r8
    imul rax, r14
    add rax, r12                    ; row i
    mov rdx, r9
    imul rdx, r14
    add rdx, r12                    ; row j
    mov rcx, r9
    shl rcx, 3
    mov r10, r8
    shl r10, 3
    movsd xmm0, [rax + rcx]         ; a[i][j]
    movsd xmm1, [rdx + r10]         ; a[j][i]
    movapd xmm2, xmm0
    subsd xmm2, xmm1
    andpd xmm2, [schur_abs]
    movapd xmm3, xmm0
    andpd xmm3, [schur_abs]
    movapd xmm4, xmm1
    andpd xmm4, [schur_abs]
    addsd xmm3, xmm4
    addsd xmm3, [schur_one]
    mulsd xmm3, [schur_symtol]
    ucomisd xmm2, xmm3
    jp .nonsym
    ja .nonsym
    inc r9
    jmp .sym_j
.sym_next:
    inc r8
    jmp .sym_i
.symmetric:
    mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    mov rcx, rbp
    call jacobi_eigen_f64
    test eax, eax
    jnz .out
    xor ecx, ecx
.sym_wi:
    cmp rcx, r13
    jae .out
    mov qword [rbx + rcx*8], 0
    inc rcx
    jmp .sym_wi

.nonsym:
    ; Q starts as the identity, so reflectors accumulate into it directly.
    test rbp, rbp
    jz .hessenberg
    mov rdi, rbp
    mov rcx, r13
    imul rcx, r13
    xor eax, eax
    rep stosq
    xor ecx, ecx
.q_ident:
    cmp rcx, r13
    jae .hessenberg
    mov rax, rcx
    imul rax, r14
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    movsd xmm0, [schur_one]
    movsd [rbp + rax], xmm0
    inc rcx
    jmp .q_ident

; ---------------------------------------------------------------------------
; Hessenberg reduction: for k=0..n-3, reflect the column below H[k+1][k] and
; apply the same reflector on the right. The vector is stored in the column it
; annihilates, so no scratch array is needed.
; ---------------------------------------------------------------------------
.hessenberg:
    cmp r13, 3
    jb .qr_setup
    xor r8d, r8d                    ; k
.hess_k:
    mov rax, r13
    sub rax, 2
    cmp r8, rax
    jae .hs_done
    mov r9, r13
    sub r9, r8
    dec r9                          ; len = n-k-1

    ; r10 = &H(k+1,k)
    lea rax, [r8 + 1]
    imul rax, r14
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    add rax, rcx
    mov r10, rax

    ; norm of the column segment
    xorpd xmm0, xmm0
    mov rdx, r10
    mov rcx, r9
.hs_norm:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rdx, r14
    dec rcx
    jnz .hs_norm
    sqrtsd xmm0, xmm0
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .hs_next

    ; alpha = -sign(x0)*norm, avoiding cancellation in v0 = x0-alpha
    movsd xmm1, [r10]
    ucomisd xmm1, xmm2
    jb .hs_negx
    subsd xmm2, xmm0                ; -norm
    jmp .hs_alpha
.hs_negx:
    movapd xmm2, xmm0               ; +norm
.hs_alpha:
    movapd xmm4, xmm2               ; alpha
    subsd xmm1, xmm4                ; v0
    movsd [r10], xmm1
    movapd xmm6, xmm1
    mulsd xmm6, xmm1                ; vtv
    mov rdx, r10
    add rdx, r14
    mov rcx, r9
    dec rcx
    jz .hs_vtv
.hs_vtv_loop:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm6, xmm1
    add rdx, r14
    dec rcx
    jnz .hs_vtv_loop
.hs_vtv:
    movsd xmm7, [schur_two]
    divsd xmm7, xmm6                ; beta
    movsd [rsp + 24], xmm7
    movsd [rsp + 32], xmm4          ; preserve alpha

    ; Left: rows k+1..n-1, columns k+1..n-1. Column k holds v and is excluded.
    lea r11, [r8 + 1]               ; j
.hs_lcol:
    cmp r11, r13
    jae .hs_lcol_done
    xorpd xmm0, xmm0
    mov rdx, r10
    lea rax, [r8 + 1]
    imul rax, r14
    add rax, r12
    mov rcx, r11
    shl rcx, 3
    add rax, rcx
    mov rcx, r9
.hs_ldot:
    movsd xmm1, [rdx]
    mulsd xmm1, [rax]
    addsd xmm0, xmm1
    add rdx, r14
    add rax, r14
    dec rcx
    jnz .hs_ldot
    movsd xmm2, [rsp + 24]
    mulsd xmm2, xmm0                ; coef
    mov rdx, r10
    lea rax, [r8 + 1]
    imul rax, r14
    add rax, r12
    mov rcx, r11
    shl rcx, 3
    add rax, rcx
    mov rcx, r9
.hs_lupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm2
    movsd xmm3, [rax]
    subsd xmm3, xmm1
    movsd [rax], xmm3
    add rdx, r14
    add rax, r14
    dec rcx
    jnz .hs_lupd
    inc r11
    jmp .hs_lcol
.hs_lcol_done:

    ; Right: rows 0..n-1, columns k+1..n-1, and the same update on Q.
    xor r11d, r11d                  ; i
.hs_rrow:
    cmp r11, r13
    jae .hs_rrow_done
    mov rax, r11
    imul rax, r14
    add rax, r12                    ; row i of H
    xorpd xmm0, xmm0
    mov rdx, r10
    lea rcx, [r8 + 1]
    shl rcx, 3
    add rcx, rax
    mov rsi, r9
.hs_rdot:
    movsd xmm1, [rcx]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rcx, 8
    add rdx, r14
    dec rsi
    jnz .hs_rdot
    movsd xmm2, [rsp + 24]
    mulsd xmm2, xmm0
    mov rdx, r10
    lea rcx, [r8 + 1]
    shl rcx, 3
    add rcx, rax
    mov rsi, r9
.hs_rupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm2
    movsd xmm3, [rcx]
    subsd xmm3, xmm1
    movsd [rcx], xmm3
    add rcx, 8
    add rdx, r14
    dec rsi
    jnz .hs_rupd

    test rbp, rbp
    jz .hs_rnext
    mov rax, r11
    imul rax, r14
    add rax, rbp                    ; row i of Q
    xorpd xmm0, xmm0
    mov rdx, r10
    lea rcx, [r8 + 1]
    shl rcx, 3
    add rcx, rax
    mov rsi, r9
.hs_qdot:
    movsd xmm1, [rcx]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rcx, 8
    add rdx, r14
    dec rsi
    jnz .hs_qdot
    movsd xmm2, [rsp + 24]
    mulsd xmm2, xmm0
    mov rdx, r10
    lea rcx, [r8 + 1]
    shl rcx, 3
    add rcx, rax
    mov rsi, r9
.hs_qupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm2
    movsd xmm3, [rcx]
    subsd xmm3, xmm1
    movsd [rcx], xmm3
    add rcx, 8
    add rdx, r14
    dec rsi
    jnz .hs_qupd
.hs_rnext:
    inc r11
    jmp .hs_rrow
.hs_rrow_done:

    ; Write the reflected first component and clear the annihilated tail.
    movsd xmm4, [rsp + 32]
    movsd [r10], xmm4               ; H[k+1][k] = alpha
    lea rax, [r8 + 2]
    imul rax, r14
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    add rax, rcx
    mov rcx, r9
    dec rcx
    jz .hs_next
.hs_zero:
    mov qword [rax], 0
    add rax, r14
    dec rcx
    jnz .hs_zero
.hs_next:
    inc r8
    jmp .hess_k
.hs_done:

.qr_setup:
; ---------------------------------------------------------------------------
; Hessenberg QR phase with Francis double shifts.
; rsp+0 m, rsp+8 iteration count for the current m, rsp+16 limit,
; rsp+24 l, rsp+32.. scratch.
; ---------------------------------------------------------------------------
    mov rax, r13
    dec rax
    mov [rsp + 0], rax              ; m = n-1
    mov qword [rsp + 8], 0
    mov rax, 300000
    mov [rsp + 16], rax             ; per-block cap; clustered spectra can
                                    ; require many shifted steps

.qr_loop:
    mov r8, [rsp + 0]
    test r8, r8
    jle .qr_finish

    ; Find the top l of the current unreduced block.
    mov r9, r8
.find_l:
    test r9, r9
    jz .have_l
    mov rax, r9
    dec rax
    imul rax, r14
    add rax, r12                    ; row l-1
    mov rdx, r9
    imul rdx, r14
    add rdx, r12                    ; row l
    mov rcx, r9
    dec rcx
    shl rcx, 3
    movsd xmm0, [rax + rcx]         ; H(l-1,l-1)
    movsd xmm1, [rdx + rcx + 8]     ; H(l,l)
    andpd xmm0, [schur_abs]
    andpd xmm1, [schur_abs]
    addsd xmm0, xmm1
    mulsd xmm0, [schur_eps]
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jne .th_ready
    movsd xmm0, [schur_eps]
.th_ready:
    movsd xmm1, [rdx + rcx]         ; H(l,l-1)
    andpd xmm1, [schur_abs]
    ucomisd xmm1, xmm0
    jbe .small_subdiag
    dec r9
    jmp .find_l
.small_subdiag:
    test r9, r9
    jz .have_l
    mov rdx, r9
    imul rdx, r14
    add rdx, r12
    mov rcx, r9
    dec rcx
    shl rcx, 3
    mov qword [rdx + rcx], 0
.have_l:
    mov [rsp + 24], r9

    ; 1x1 deflation.
    cmp r9, r8
    jne .not_1x1
    mov rax, r8
    imul rax, r14
    add rax, r12
    mov rcx, r8
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    movsd [r15 + r8*8], xmm0
    mov qword [rbx + r8*8], 0
    dec r8
    mov [rsp + 0], r8
    mov qword [rsp + 8], 0
    jmp .qr_loop

.not_1x1:
    mov rax, r8
    dec rax
    cmp r9, rax
    jne .francis

    ; Isolated 2x2 block at the bottom: H(m-1..m,m-1..m).
    mov rax, r8
    dec rax
    imul rax, r14
    add rax, r12                    ; row m-1
    mov rdx, rax
    add rdx, r14                    ; row m
    mov rcx, r8
    dec rcx
    shl rcx, 3
    movsd xmm0, [rax + rcx]         ; a
    movsd xmm1, [rax + rcx + 8]     ; b
    movsd xmm2, [rdx + rcx]         ; c
    movsd xmm3, [rdx + rcx + 8]     ; d
    movapd xmm4, xmm0
    subsd xmm4, xmm3
    mulsd xmm4, xmm4                ; (a-d)^2
    movapd xmm5, xmm1
    mulsd xmm5, xmm2
    mulsd xmm5, [schur_four]
    addsd xmm4, xmm5                ; discriminant
    xorpd xmm6, xmm6
    ucomisd xmm4, xmm6
    jp .noconv
    jb .complex_pair

    ; Real pair: eigenvalues and a Givens similarity that zeroes c.
    sqrtsd xmm4, xmm4
    movapd xmm5, xmm0
    addsd xmm5, xmm3                ; trace
    movapd xmm6, xmm5
    addsd xmm6, xmm4
    mulsd xmm6, [schur_half]        ; lambda1
    movapd xmm7, xmm5
    subsd xmm7, xmm4
    mulsd xmm7, [schur_half]        ; lambda2
    mov rax, r8
    dec rax
    movsd [r15 + rax*8], xmm6
    movsd [r15 + r8*8], xmm7
    mov qword [rbx + rax*8], 0
    mov qword [rbx + r8*8], 0

    ; Pick the better-conditioned eigenvector row:
    ; |b| >= |c| -> (b, lambda1-a), else (lambda1-d, c).
    movapd xmm8, xmm1
    andpd xmm8, [schur_abs]
    movapd xmm9, xmm2
    andpd xmm9, [schur_abs]
    ucomisd xmm8, xmm9
    jb .eig_vec_c
    movapd xmm10, xmm1              ; vx = b
    movapd xmm11, xmm6
    subsd xmm11, xmm0               ; vy = lambda1-a
    jmp .eig_vec_norm
.eig_vec_c:
    movapd xmm10, xmm6
    subsd xmm10, xmm3               ; vx = lambda1-d
    movapd xmm11, xmm2              ; vy = c
.eig_vec_norm:
    movapd xmm12, xmm10
    mulsd xmm12, xmm12
    movapd xmm13, xmm11
    mulsd xmm13, xmm13
    addsd xmm12, xmm13
    sqrtsd xmm12, xmm12
    xorpd xmm13, xmm13
    ucomisd xmm12, xmm13
    jne .eig_vec_div
    movsd xmm10, [schur_one]
    xorpd xmm11, xmm11
    movsd xmm12, [schur_one]
.eig_vec_div:
    divsd xmm10, xmm12
    divsd xmm11, xmm12
    mov rdi, r8
    movapd xmm0, xmm10
    movapd xmm1, xmm11
    call rot2_f64
    jmp .deflate2

.complex_pair:
    movapd xmm6, xmm0
    addsd xmm6, xmm3
    mulsd xmm6, [schur_half]        ; real part
    xorpd xmm7, xmm7
    subsd xmm7, xmm4
    sqrtsd xmm7, xmm7
    mulsd xmm7, [schur_half]        ; imaginary magnitude
    mov rax, r8
    dec rax
    movsd [r15 + rax*8], xmm6
    movsd [r15 + r8*8], xmm6
    movsd [rbx + rax*8], xmm7
    xorpd xmm8, xmm8
    subsd xmm8, xmm7
    movsd [rbx + r8*8], xmm8
.deflate2:
    mov r8, [rsp + 0]
    sub r8, 2
    mov [rsp + 0], r8
    mov qword [rsp + 8], 0
    jmp .qr_loop

.francis:
    mov rax, [rsp + 8]
    cmp rax, [rsp + 16]
    jae .noconv
    mov rdi, [rsp + 24]
    mov rsi, [rsp + 0]
    call francis_step
    inc qword [rsp + 8]
    jmp .qr_loop

.qr_finish:
    cmp qword [rsp + 0], 0
    jne .success
    movsd xmm0, [r12]               ; H(0,0)
    movsd [r15], xmm0
    mov qword [rbx], 0
.success:
    xor eax, eax
    jmp .out
.noconv:
    mov eax, SCHUR_ENOCONV
    jmp .out
.einval:
    mov eax, SCHUR_EINVAL
    jmp .ret
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.ret:
    ret

; ---------------------------------------------------------------------------
; francis_step(rdi=l, rsi=m): one implicit double-shift step on the
; unreduced Hessenberg block H[l..m,l..m], accumulating reflectors into Q.
; ---------------------------------------------------------------------------
francis_step:
    sub rsp, 96
    mov [rsp + 40], rdi             ; l
    mov [rsp + 48], rsi             ; m

    ; s = H(m-1,m-1)+H(m,m)
    ; t = H(m-1,m-1)*H(m,m)-H(m-1,m)*H(m,m-1)
    mov rax, rsi
    dec rax
    imul rax, r14
    add rax, r12                    ; row m-1
    mov rdx, rax
    add rdx, r14                    ; row m
    mov rcx, rsi
    dec rcx
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    movsd xmm1, [rdx + rcx + 8]
    movapd xmm2, xmm0
    addsd xmm2, xmm1
    movsd [rsp + 24], xmm2          ; s
    mulsd xmm0, xmm1
    movsd xmm3, [rax + rcx + 8]
    movsd xmm4, [rdx + rcx]
    mulsd xmm3, xmm4
    subsd xmm0, xmm3
    movsd [rsp + 32], xmm0          ; t

    ; First column of (H-s1*I)(H-s2*I).
    mov rax, [rsp + 40]
    imul rax, r14
    add rax, r12                    ; row l
    mov rcx, [rsp + 40]
    shl rcx, 3
    movsd xmm0, [rax + rcx]         ; H(l,l)
    movsd xmm1, [rax + rcx + 8]     ; H(l,l+1)
    mov rdx, rax
    add rdx, r14                    ; row l+1
    movsd xmm2, [rdx + rcx]         ; H(l+1,l)
    movsd xmm3, [rdx + rcx + 8]     ; H(l+1,l+1)
    movapd xmm4, xmm0
    mulsd xmm4, xmm0
    movapd xmm5, xmm1
    mulsd xmm5, xmm2
    addsd xmm4, xmm5
    movapd xmm5, xmm0
    mulsd xmm5, [rsp + 24]
    subsd xmm4, xmm5
    addsd xmm4, [rsp + 32]
    movsd [rsp + 0], xmm4           ; x
    movapd xmm5, xmm0
    addsd xmm5, xmm3
    subsd xmm5, [rsp + 24]
    mulsd xmm5, xmm2
    movsd [rsp + 8], xmm5           ; y
    mov rsi, rdx
    add rsi, r14                    ; row l+2
    movsd xmm6, [rsi + rcx + 8]     ; H(l+2,l+1)
    mulsd xmm6, xmm2
    movsd [rsp + 16], xmm6          ; z

    ; Chase the bulge from row l through row m-2.
    mov r11, [rsp + 40]
.chase:
    mov rax, [rsp + 48]
    sub rax, 2
    cmp r11, rax
    ja .final_reflector

    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    movsd xmm2, [rsp + 16]
    movapd xmm3, xmm0
    mulsd xmm3, xmm3
    movapd xmm4, xmm1
    mulsd xmm4, xmm4
    addsd xmm3, xmm4
    movapd xmm4, xmm2
    mulsd xmm4, xmm4
    addsd xmm3, xmm4
    sqrtsd xmm3, xmm3
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    je .chase_next
    ucomisd xmm0, xmm4
    jb .chase_neg
    movapd xmm6, xmm3
    xorpd xmm5, xmm5
    subsd xmm5, xmm6                ; alpha = -norm
    jmp .chase_alpha
.chase_neg:
    movapd xmm5, xmm3               ; alpha = +norm
.chase_alpha:
    subsd xmm0, xmm5                ; v0
    movapd xmm7, xmm0
    mulsd xmm7, xmm0
    movapd xmm8, xmm1
    mulsd xmm8, xmm1
    addsd xmm7, xmm8
    movapd xmm8, xmm2
    mulsd xmm8, xmm2
    addsd xmm7, xmm8
    xorpd xmm8, xmm8
    ucomisd xmm7, xmm8
    je .chase_next
    movsd xmm3, [schur_two]
    divsd xmm3, xmm7                ; beta
    mov rdi, r11
    call house3_f64
.chase_next:
    ; Next bulge entries from column a.
    mov rax, r11
    inc rax
    imul rax, r14
    add rax, r12
    mov rcx, r11
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    movsd [rsp + 0], xmm0           ; H(a+1,a)
    mov rdx, rax
    add rdx, r14
    movsd xmm1, [rdx + rcx]
    movsd [rsp + 8], xmm1           ; H(a+2,a)
    mov rdx, [rsp + 48]
    sub rdx, 2
    cmp r11, rdx
    jae .chase_advance
    mov rdx, rax
    add rdx, r14
    add rdx, r14
    movsd xmm2, [rdx + rcx]
    movsd [rsp + 16], xmm2          ; H(a+3,a)
.chase_advance:
    inc r11
    jmp .chase

.final_reflector:
    ; Last 2x2 reflector clears the remaining second subdiagonal bulge.
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    movapd xmm2, xmm0
    mulsd xmm2, xmm0
    movapd xmm3, xmm1
    mulsd xmm3, xmm1
    addsd xmm2, xmm3
    sqrtsd xmm2, xmm2
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    je .fs_done
    ucomisd xmm0, xmm3
    jb .fs_neg
    movapd xmm4, xmm2
    xorpd xmm5, xmm5
    subsd xmm5, xmm4
    jmp .fs_alpha
.fs_neg:
    movapd xmm5, xmm2
.fs_alpha:
    subsd xmm0, xmm5                ; v0
    movapd xmm6, xmm0
    mulsd xmm6, xmm0
    movapd xmm7, xmm1
    mulsd xmm7, xmm1
    addsd xmm6, xmm7
    xorpd xmm7, xmm7
    ucomisd xmm6, xmm7
    je .fs_done
    movsd xmm3, [schur_two]
    divsd xmm3, xmm6                ; beta

    mov r8, [rsp + 48]              ; m
    mov r9, r8
    sub r9, 2
    jns .fs_start
    xor r9d, r9d
.fs_start:
    mov rax, r8
    dec rax
    imul rax, r14
    add rax, r12
    mov rcx, r9
    shl rcx, 3
    add rax, rcx                    ; &H(m-1,start)
    mov rdx, rax
    add rdx, r14                    ; &H(m,start)
    mov rcx, r13
    sub rcx, r9
.fs_left:
    movsd xmm4, [rax]
    movsd xmm5, [rdx]
    movapd xmm6, xmm0
    mulsd xmm6, xmm4
    movapd xmm7, xmm1
    mulsd xmm7, xmm5
    addsd xmm6, xmm7
    mulsd xmm6, xmm3
    movapd xmm7, xmm0
    mulsd xmm7, xmm6
    subsd xmm4, xmm7
    movsd [rax], xmm4
    movapd xmm7, xmm1
    mulsd xmm7, xmm6
    subsd xmm5, xmm7
    movsd [rdx], xmm5
    add rax, 8
    add rdx, 8
    dec rcx
    jnz .fs_left

    mov r8, [rsp + 48]
    mov rax, r8
    dec rax
    shl rax, 3
    mov rdx, r12
    add rdx, rax                    ; &H(0,m-1)
    test rbp, rbp
    jz .fs_right_rows
    mov rsi, rbp
    add rsi, rax                    ; &Q(0,m-1)
.fs_right_rows:
    mov rcx, r13
.fs_right:
    movsd xmm4, [rdx]
    movsd xmm5, [rdx + 8]
    movapd xmm6, xmm0
    mulsd xmm6, xmm4
    movapd xmm7, xmm1
    mulsd xmm7, xmm5
    addsd xmm6, xmm7
    mulsd xmm6, xmm3
    movapd xmm7, xmm0
    mulsd xmm7, xmm6
    subsd xmm4, xmm7
    movsd [rdx], xmm4
    movapd xmm7, xmm1
    mulsd xmm7, xmm6
    subsd xmm5, xmm7
    movsd [rdx + 8], xmm5
    test rbp, rbp
    jz .fs_right_next
    movsd xmm8, [rsi]
    movsd xmm9, [rsi + 8]
    movapd xmm10, xmm0
    mulsd xmm10, xmm8
    movapd xmm11, xmm1
    mulsd xmm11, xmm9
    addsd xmm10, xmm11
    mulsd xmm10, xmm3
    movapd xmm11, xmm0
    mulsd xmm11, xmm10
    subsd xmm8, xmm11
    movsd [rsi], xmm8
    movapd xmm11, xmm1
    mulsd xmm11, xmm10
    subsd xmm9, xmm11
    movsd [rsi + 8], xmm9
    add rsi, r14
.fs_right_next:
    add rdx, r14
    dec rcx
    jnz .fs_right

.fs_done:
    add rsp, 96
    ret

; ---------------------------------------------------------------------------
; house3_f64(rdi=a, xmm0=v0, xmm1=v1, xmm2=v2, xmm3=beta)
; Applies I-beta*v*v^T to rows a..a+2 on the left over columns max(a-1,0)..n-1,
; then to columns a..a+2 on the right over all rows. Q is updated on the right.
; ---------------------------------------------------------------------------
house3_f64:
    sub rsp, 64
    movsd [rsp + 0], xmm0
    movsd [rsp + 8], xmm1
    movsd [rsp + 16], xmm2
    movsd [rsp + 24], xmm3
    mov [rsp + 32], rdi             ; a

    mov r8, rdi
    mov r9, r8
    dec r9
    jns .h3_start
    xor r9d, r9d
.h3_start:
    mov rax, r8
    imul rax, r14
    add rax, r12
    mov rcx, r9
    shl rcx, 3
    add rax, rcx                    ; &H(a,start)
    mov r10, r13
    sub r10, r9                     ; remaining columns
.h3_left:
    movsd xmm0, [rax]
    mulsd xmm0, [rsp + 0]
    movsd xmm1, [rax + r14]
    mulsd xmm1, [rsp + 8]
    addsd xmm0, xmm1
    mov rdx, rax
    add rdx, r14
    add rdx, r14
    movsd xmm1, [rdx]
    mulsd xmm1, [rsp + 16]
    addsd xmm0, xmm1
    mulsd xmm0, [rsp + 24]          ; coef
    movsd xmm2, [rsp + 0]
    mulsd xmm2, xmm0
    movsd xmm3, [rax]
    subsd xmm3, xmm2
    movsd [rax], xmm3
    movsd xmm2, [rsp + 8]
    mulsd xmm2, xmm0
    mov rdx, rax
    add rdx, r14
    movsd xmm3, [rdx]
    subsd xmm3, xmm2
    movsd [rdx], xmm3
    movsd xmm2, [rsp + 16]
    mulsd xmm2, xmm0
    mov rdx, rax
    add rdx, r14
    add rdx, r14
    movsd xmm3, [rdx]
    subsd xmm3, xmm2
    movsd [rdx], xmm3
    add rax, 8
    dec r10
    jnz .h3_left

    ; Right multiplication, rows 0..n-1, columns a..a+2.
    mov r8, [rsp + 32]
    mov rax, r12
    mov rcx, r8
    shl rcx, 3
    add rax, rcx                    ; &H(0,a)
    mov r10, r13
    test rbp, rbp
    jz .h3_right
    mov rdx, rbp
    add rdx, rcx                    ; &Q(0,a)
.h3_right:
    movsd xmm0, [rax]
    mulsd xmm0, [rsp + 0]
    movsd xmm1, [rax + 8]
    mulsd xmm1, [rsp + 8]
    addsd xmm0, xmm1
    movsd xmm1, [rax + 16]
    mulsd xmm1, [rsp + 16]
    addsd xmm0, xmm1
    mulsd xmm0, [rsp + 24]          ; coef
    movsd xmm2, [rsp + 0]
    mulsd xmm2, xmm0
    movsd xmm3, [rax]
    subsd xmm3, xmm2
    movsd [rax], xmm3
    movsd xmm2, [rsp + 8]
    mulsd xmm2, xmm0
    movsd xmm3, [rax + 8]
    subsd xmm3, xmm2
    movsd [rax + 8], xmm3
    movsd xmm2, [rsp + 16]
    mulsd xmm2, xmm0
    movsd xmm3, [rax + 16]
    subsd xmm3, xmm2
    movsd [rax + 16], xmm3
    test rbp, rbp
    jz .h3_right_next
    movsd xmm0, [rdx]
    mulsd xmm0, [rsp + 0]
    movsd xmm1, [rdx + 8]
    mulsd xmm1, [rsp + 8]
    addsd xmm0, xmm1
    movsd xmm1, [rdx + 16]
    mulsd xmm1, [rsp + 16]
    addsd xmm0, xmm1
    mulsd xmm0, [rsp + 24]
    movsd xmm2, [rsp + 0]
    mulsd xmm2, xmm0
    movsd xmm3, [rdx]
    subsd xmm3, xmm2
    movsd [rdx], xmm3
    movsd xmm2, [rsp + 8]
    mulsd xmm2, xmm0
    movsd xmm3, [rdx + 8]
    subsd xmm3, xmm2
    movsd [rdx + 8], xmm3
    movsd xmm2, [rsp + 16]
    mulsd xmm2, xmm0
    movsd xmm3, [rdx + 16]
    subsd xmm3, xmm2
    movsd [rdx + 16], xmm3
    add rdx, r14
.h3_right_next:
    add rax, r14
    dec r10
    jnz .h3_right
    add rsp, 64
    ret

; ---------------------------------------------------------------------------
; rot2_f64(rdi=m, xmm0=vx, xmm1=vy): apply the orthogonal similarity
; G^T H G with G=[vx,-vy; vy,vx] on rows/columns m-1,m, and Q = Q G.
; ---------------------------------------------------------------------------
rot2_f64:
    sub rsp, 32
    movsd [rsp + 0], xmm0
    movsd [rsp + 8], xmm1
    mov [rsp + 16], rdi

    ; Left: rows m-1,m, all columns.
    mov r8, rdi
    dec r8
    imul r8, r14
    add r8, r12
    mov r9, r8
    add r9, r14
    mov rcx, r13
.r2_left:
    movsd xmm2, [r8]
    movsd xmm3, [r9]
    movapd xmm4, xmm0
    mulsd xmm4, xmm2
    movapd xmm5, xmm1
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    movapd xmm6, xmm1
    mulsd xmm6, xmm2
    subsd xmm5, xmm6
    movsd [r8], xmm4
    movsd [r9], xmm5
    add r8, 8
    add r9, 8
    dec rcx
    jnz .r2_left

    ; Right: columns m-1,m, all rows; and Q.
    mov rax, rdi
    dec rax
    shl rax, 3
    mov r8, r12
    add r8, rax
    test rbp, rbp
    jz .r2_right
    mov r9, rbp
    add r9, rax
.r2_right:
    mov rcx, r13
.r2_row:
    movsd xmm2, [r8]
    movsd xmm3, [r8 + 8]
    movapd xmm4, xmm0
    mulsd xmm4, xmm2
    movapd xmm5, xmm1
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    movsd [r8], xmm4
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    movapd xmm6, xmm1
    mulsd xmm6, xmm2
    subsd xmm5, xmm6
    movsd [r8 + 8], xmm5
    test rbp, rbp
    jz .r2_next
    movsd xmm2, [r9]
    movsd xmm3, [r9 + 8]
    movapd xmm4, xmm0
    mulsd xmm4, xmm2
    movapd xmm5, xmm1
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    movsd [r9], xmm4
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    movapd xmm6, xmm1
    mulsd xmm6, xmm2
    subsd xmm5, xmm6
    movsd [r9 + 8], xmm5
    add r9, r14
.r2_next:
    add r8, r14
    dec rcx
    jnz .r2_row

    ; H(m,m-1)=0 exactly.
    mov rax, [rsp + 16]
    imul rax, r14
    add rax, r12
    mov rcx, [rsp + 16]
    dec rcx
    shl rcx, 3
    mov qword [rax + rcx], 0
    add rsp, 32
    ret

section '.rodata' align 16
schur_one:  dq 1.0
schur_two:  dq 2.0
schur_four: dq 4.0
schur_half: dq 0.5
schur_eps:  dq 2.220446049250313e-16
schur_symtol: dq 1.7763568394002505e-15
align 16
schur_abs:  dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

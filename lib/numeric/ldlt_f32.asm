; ldlt_f32.asm - Bunch-Kaufman symmetric-indefinite LDL^T.

format ELF64
use64

include 'ldlt_f32.inc'

public ldlt_f32
public ldlt_solve_f32

section '.text' executable

; Copy A into LD and factor in place.
ldlt_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rdi, rsi
    je .bad
    test r8d, r8d
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; ld
    mov r14, rdx                    ; perm
    mov r15, rcx                    ; blocks
    mov r12d, r8d                   ; n

    mov rdi, rbp
    mov rsi, rbx
    mov ecx, r12d
    imul ecx, r12d
    rep movsd

    xor ecx, ecx
.init:
    cmp ecx, r12d
    jae .init_done
    mov [r14 + rcx*4], ecx
    mov dword [r15 + rcx*4], 0
    inc ecx
    jmp .init
.init_done:
    xor r13d, r13d                  ; k
.step:
    cmp r13d, r12d
    jae .ok

    ; lambda = |ld[k][k]|
    mov eax, r13d
    imul rax, r12
    add rax, r13
    movss xmm4, [rbp + rax*4]
    andps xmm4, [ldlt_abs_mask]     ; lambda

    ; mu = max_{i>k} |ld[i][k]|, pivot row r9d.
    xorps xmm5, xmm5                ; mu
    mov r9d, r13d
    lea r8d, [r13d + 1]
.scan_mu:
    cmp r8d, r12d
    jae .mu_done
    mov eax, r8d
    imul rax, r12
    add rax, r13
    movss xmm0, [rbp + rax*4]
    andps xmm0, [ldlt_abs_mask]
    ucomiss xmm0, xmm5
    jbe .mu_next
    movaps xmm5, xmm0
    mov r9d, r8d
.mu_next:
    inc r8d
    jmp .scan_mu
.mu_done:
    movaps xmm0, xmm5
    mulss xmm0, [ldlt_alpha]
    ucomiss xmm4, xmm0
    jae .one_by_one

    ; sigma = max_{i>k, i!=r} |ld[i][r]|
    xorps xmm6, xmm6                ; sigma
    lea r8d, [r13d + 1]
.scan_sigma:
    cmp r8d, r12d
    jae .sigma_done
    cmp r8d, r9d
    je .sigma_next
    mov eax, r8d
    imul rax, r12
    add rax, r9
    movss xmm0, [rbp + rax*4]
    andps xmm0, [ldlt_abs_mask]
    ucomiss xmm0, xmm6
    jbe .sigma_next
    movaps xmm6, xmm0
.sigma_next:
    inc r8d
    jmp .scan_sigma
.sigma_done:
    ; lambda*sigma >= alpha*mu^2 -> 1x1
    movaps xmm0, xmm4
    mulss xmm0, xmm6
    movaps xmm1, xmm5
    mulss xmm1, xmm5
    mulss xmm1, [ldlt_alpha]
    ucomiss xmm0, xmm1
    jae .one_by_one
    jmp .two_by_two

.one_by_one:
    mov eax, r13d
    imul rax, r12
    add rax, r13
    movss xmm2, [rbp + rax*4]       ; d
    xorps xmm0, xmm0
    ucomiss xmm2, xmm0
    je .bad_pop
    mov dword [r15 + r13*4], 1

    lea r8d, [r13d + 1]             ; i
.one_i:
    cmp r8d, r12d
    jae .one_done
    mov eax, r8d
    imul rax, r12
    add rax, r13
    movss xmm0, [rbp + rax*4]       ; ld[i][k]
    divss xmm0, xmm2
    movss [rbp + rax*4], xmm0       ; L[i][k]
    mov r10d, r8d                   ; j
.one_j:
    cmp r10d, r12d
    jae .one_next
    mov eax, r8d
    imul rax, r12
    add rax, r10                    ; i*n+j
    mov ecx, r13d
    imul rcx, r12
    add rcx, r10                    ; k*n+j
    movss xmm1, [rbp + rcx*4]
    mulss xmm1, xmm0
    movss xmm3, [rbp + rax*4]
    subss xmm3, xmm1
    movss [rbp + rax*4], xmm3
    cmp r10d, r8d
    je .one_j_next
    mov ecx, r10d
    imul rcx, r12
    add rcx, r8                    ; j*n+i
    movss [rbp + rcx*4], xmm3
.one_j_next:
    inc r10d
    jmp .one_j
.one_next:
    inc r8d
    jmp .one_i
.one_done:
    inc r13d
    jmp .step

.two_by_two:
    ; Symmetric row and column swap k <-> r9.
    xor r8d, r8d
.swap_rows:
    cmp r8d, r12d
    jae .swap_rows_done
    mov eax, r13d
    imul rax, r12
    add rax, r8
    mov ecx, r9d
    imul rcx, r12
    add rcx, r8
    movss xmm0, [rbp + rax*4]
    movss xmm1, [rbp + rcx*4]
    movss [rbp + rax*4], xmm1
    movss [rbp + rcx*4], xmm0
    inc r8d
    jmp .swap_rows
.swap_rows_done:
    xor r8d, r8d
.swap_cols:
    cmp r8d, r12d
    jae .swap_cols_done
    mov eax, r8d
    imul rax, r12
    add rax, r13
    mov ecx, r8d
    imul rcx, r12
    add rcx, r9
    movss xmm0, [rbp + rax*4]
    movss xmm1, [rbp + rcx*4]
    movss [rbp + rax*4], xmm1
    movss [rbp + rcx*4], xmm0
    inc r8d
    jmp .swap_cols
.swap_cols_done:
    mov eax, [r14 + r13*4]
    mov ecx, [r14 + r9*4]
    mov [r14 + r13*4], ecx
    mov [r14 + r9*4], eax

    ; d11, d21, d22 and determinant.
    mov eax, r13d
    imul rax, r12
    add rax, r13
    movss xmm6, [rbp + rax*4]       ; d11
    mov eax, r13d
    inc eax
    imul rax, r12
    add rax, r13
    movss xmm7, [rbp + rax*4]       ; d21
    mov eax, r13d
    inc eax
    imul rax, r12
    add rax, r13
    add rax, 1
    movss xmm8, [rbp + rax*4]       ; d22
    movaps xmm2, xmm6
    mulss xmm2, xmm8
    movaps xmm0, xmm7
    mulss xmm0, xmm7
    subss xmm2, xmm0                ; det
    xorps xmm0, xmm0
    ucomiss xmm2, xmm0
    je .bad_pop

    mov dword [r15 + r13*4], 2
    lea eax, [r13d + 1]
    mov dword [r15 + rax*4], 0

    ; L rows below the 2x2 block.
    lea r8d, [r13d + 2]             ; i
.two_i:
    cmp r8d, r12d
    jae .two_done
    mov eax, r8d
    imul rax, r12
    add rax, r13
    movss xmm9, [rbp + rax*4]       ; s1 = ld[i][k]
    movss xmm10, [rbp + rax*4 + 4]  ; s2 = ld[i][k+1]
    movaps xmm0, xmm9
    mulss xmm0, xmm8                ; s1*d22
    movaps xmm3, xmm10
    mulss xmm3, xmm7                ; s2*d21
    subss xmm0, xmm3
    divss xmm0, xmm2                ; l1
    movaps xmm1, xmm10
    mulss xmm1, xmm6                ; s2*d11
    movaps xmm3, xmm9
    mulss xmm3, xmm7                ; s1*d21
    subss xmm1, xmm3
    divss xmm1, xmm2                ; l2
    movss [rbp + rax*4], xmm0
    movss [rbp + rax*4 + 4], xmm1

    mov r10d, r8d                   ; j
.two_j:
    cmp r10d, r12d
    jae .two_next
    mov eax, r13d
    imul rax, r12
    add rax, r10
    movss xmm3, [rbp + rax*4]       ; ld[k][j]
    mulss xmm3, xmm0
    lea eax, [r13d + 1]
    imul rax, r12
    add rax, r10
    movss xmm4, [rbp + rax*4]       ; ld[k+1][j]
    mulss xmm4, xmm1
    addss xmm3, xmm4
    mov eax, r8d
    imul rax, r12
    add rax, r10
    movss xmm5, [rbp + rax*4]
    subss xmm5, xmm3
    movss [rbp + rax*4], xmm5
    cmp r10d, r8d
    je .two_j_next
    mov eax, r10d
    imul rax, r12
    add rax, r8
    movss [rbp + rax*4], xmm5
.two_j_next:
    inc r10d
    jmp .two_j
.two_next:
    inc r8d
    jmp .two_i
.two_done:
    add r13d, 2
    jmp .step

.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Solve from a successful factorization.
; rdi=ld, rsi=perm, rdx=blocks, rcx=b, r8=x, r9d=n, [rsp+8]=work
ldlt_solve_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    mov r10, [rsp + 8]
    test r10, r10
    jz .bad
    test r9d, r9d
    jz .bad
    cmp rcx, r8
    je .bad
    cmp rcx, r10
    je .bad
    cmp r8, r10
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov [rsp], r9                   ; n
    mov rbx, rdi                    ; ld
    mov rbp, rsi                    ; perm
    mov r12, rdx                    ; blocks
    mov r13, rcx                    ; b
    mov r14, r8                     ; x
    mov r15, r10                    ; work
    mov r11d, r9d                   ; n

    ; x = P*b
    xor ecx, ecx
.perm_in:
    cmp ecx, r11d
    jae .perm_in_done
    mov eax, [rbp + rcx*4]
    movss xmm0, [r13 + rax*4]
    movss [r14 + rcx*4], xmm0
    inc ecx
    jmp .perm_in
.perm_in_done:
    ; Forward solve L*z = P*b (unit diagonal).
    xor r8d, r8d                    ; i
.fwd_i:
    cmp r8d, r11d
    jae .fwd_done
    mov eax, r8d
    imul rax, r11
    mov r9, rax                     ; i*n
    movss xmm0, [r14 + r8*4]
    xor r10d, r10d                  ; j
.fwd_j:
    cmp r10d, r8d
    jae .fwd_store
    ; Skip L[i][j] for the subdiagonal of a 2x2 block.
    cmp dword [r12 + r10*4], 2
    jne .fwd_mul
    lea eax, [r10d + 1]
    cmp eax, r8d
    je .fwd_next
.fwd_mul:
    lea rax, [r9 + r10]
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r14 + r10*4]
    subss xmm0, xmm1
.fwd_next:
    inc r10d
    jmp .fwd_j
.fwd_store:
    movss [r14 + r8*4], xmm0
    inc r8d
    jmp .fwd_i
.fwd_done:
    ; Solve D*w = z.
    xor r8d, r8d                    ; k
.diag:
    cmp r8d, r11d
    jae .diag_done
    mov eax, r8d
    imul rax, r11
    add rax, r8
    cmp dword [r12 + r8*4], 2
    je .diag_two
    movss xmm0, [r14 + r8*4]
    divss xmm0, [rbx + rax*4]
    movss [r14 + r8*4], xmm0
    inc r8d
    jmp .diag
.diag_two:
    movss xmm6, [rbx + rax*4]       ; d11
    movss xmm7, [rbx + rax*4 + 4]   ; d21
    ; address of d22: (k+1)*(n+1)
    lea eax, [r8d + 1]
    imul rax, r11
    add rax, r8
    add rax, 1
    movss xmm8, [rbx + rax*4]
    movaps xmm2, xmm6
    mulss xmm2, xmm8
    movaps xmm3, xmm7
    mulss xmm3, xmm7
    subss xmm2, xmm3                ; det
    xorps xmm0, xmm0
    ucomiss xmm2, xmm0
    je .bad_pop
    movss xmm9, [r14 + r8*4]        ; z1
    movss xmm10, [r14 + r8*4 + 4]   ; z2
    movaps xmm0, xmm9
    mulss xmm0, xmm8
    movaps xmm3, xmm10
    mulss xmm3, xmm7
    subss xmm0, xmm3
    divss xmm0, xmm2
    movaps xmm1, xmm10
    mulss xmm1, xmm6
    movaps xmm3, xmm9
    mulss xmm3, xmm7
    subss xmm1, xmm3
    divss xmm1, xmm2
    movss [r14 + r8*4], xmm0
    movss [r14 + r8*4 + 4], xmm1
    add r8d, 2
    jmp .diag
.diag_done:
    ; Back solve L^T*x = w.
    mov r8d, r11d
    dec r8d
.back_i:
    cmp r8d, 0
    jl .back_done
    mov eax, r8d
    imul rax, r11
    mov r9, rax
    movss xmm0, [r14 + r8*4]
    lea r10d, [r8d + 1]             ; j
.back_j:
    cmp r10d, r11d
    jae .back_store
    cmp dword [r12 + r8*4], 2
    jne .back_mul
    lea eax, [r8d + 1]
    cmp eax, r10d
    je .back_next
.back_mul:
    mov eax, r10d
    imul rax, r11
    add rax, r8
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r14 + r10*4]
    subss xmm0, xmm1
.back_next:
    inc r10d
    jmp .back_j
.back_store:
    movss [r14 + r8*4], xmm0
    dec r8d
    jmp .back_i
.back_done:
    ; Scatter: x[perm[i]] = w[i].
    xor ecx, ecx
.scatter:
    cmp ecx, r11d
    jae .copy_back
    mov eax, [rbp + rcx*4]
    movss xmm0, [r14 + rcx*4]
    movss [r15 + rax*4], xmm0
    inc ecx
    jmp .scatter
.copy_back:
    xor ecx, ecx
.copy:
    cmp ecx, r11d
    jae .solve_ok
    movss xmm0, [r15 + rcx*4]
    movss [r14 + rcx*4], xmm0
    inc ecx
    jmp .copy
.solve_ok:
    xor eax, eax
    jmp .solve_out
.bad_pop:
    mov eax, 1
    jmp .solve_out
.bad:
    mov eax, 1
    ret
.solve_out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
align 16
ldlt_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
ldlt_alpha: dd 0.6403882032022076

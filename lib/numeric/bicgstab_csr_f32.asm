; bicgstab_csr_f32.asm - BiCGSTAB on a canonical square CSR matrix.

format ELF64
use64

include 'bicgstab_csr_f32.inc'

public bicgstab_csr_f32

extrn csr_validate_f32
extrn spmv_csr_f32
extrn vec_f32_dot

section '.text' executable

; Vector offsets from work: r, rhat, p, v, s, t, phat, shat.
; rdi=work, rax=stride, edx=index -> rdi points at that vector.
bcg_vec:
    imul rdx, rax
    add rdi, rdx
    ret

bicgstab_csr_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104

    xor ebx, ebx
    test rdi, rdi
    jz .invalid
    mov rbx, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r13, r13
    jz .invalid
    test r14, r14
    jz .invalid
    test r15, r15
    jz .invalid

    mov rbp, [rbx + BCG_MATRIX]
    test rbp, rbp
    jz .invalid
    mov rax, [rbp + 0]
    mov r12, [rbp + 8]
    cmp rax, r12
    jne .invalid
    test r12, r12
    jz .invalid
    mov rax, [rbx + BCG_MAXIT]
    test rax, rax
    jz .invalid
    mov [rsp + 48], rax

    movss xmm0, [rbx + BCG_TOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid
    movss [rsp + 28], xmm0
    mulss xmm0, xmm0
    movss [rsp + 32], xmm0        ; tol^2, reused as threshold later

    mov rax, [rbx + BCG_DIAG]
    mov [rsp + 0], rax
    test rax, rax
    jz .diag_ok
    xor ecx, ecx
.diag_check:
    cmp ecx, r12d
    jae .diag_ok
    movss xmm0, [rax + rcx*4]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid
    inc ecx
    jmp .diag_check
.diag_ok:

    mov rax, r12
    shl rax, 2
    mov [rsp + 56], rax           ; vector stride in bytes

    mov rdi, rbp
    call csr_validate_f32
    test eax, eax
    jnz .invalid

; r = b - A*x.
    mov rdi, rbp
    mov rsi, r13
    mov rax, [rsp + 56]
    imul rcx, rax, 5
    lea rdx, [r15 + rcx]
    call spmv_csr_f32
    test eax, eax
    jnz .invalid
    xor ecx, ecx
    mov rax, [rsp + 56]
.copy_r:
    cmp ecx, r12d
    jae .r_done
    movss xmm0, [r14 + rcx*4]
    mov rdx, r15
    imul r8, rax, 5
    add rdx, r8
    subss xmm0, [rdx + rcx*4]
    movss [r15 + rcx*4], xmm0
    inc ecx
    jmp .copy_r
.r_done:
; rhat = r, p = 0, v = 0.
    xor ecx, ecx
.copy_hat:
    cmp ecx, r12d
    jae .hat_done
    movss xmm0, [r15 + rcx*4]
    mov rax, [rsp + 56]
    mov rdx, r15
    add rdx, rax
    movss [rdx + rcx*4], xmm0
    mov rdx, r15
    imul r8, rax, 2
    add rdx, r8
    mov dword [rdx + rcx*4], 0
    mov rdx, r15
    imul r8, rax, 3
    add rdx, r8
    mov dword [rdx + rcx*4], 0
    inc ecx
    jmp .copy_hat
.hat_done:

; bnorm^2, threshold = tol^2 * max(bnorm^2, 1).
    mov rdi, r14
    mov rsi, r14
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 36], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jae .have_bnorm
    xorps xmm0, xmm0
.have_bnorm:
    maxss xmm0, [one_f32]
    mulss xmm0, [rsp + 32]
    movss [rsp + 64], xmm0        ; convergence threshold

    mov rdi, r15
    mov rsi, r15
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 36], xmm0
    ucomiss xmm0, [rsp + 64]
    jbe .initial_converged

    mov dword [rsp + 8], 0x3F800000  ; rho_old = 1
    mov dword [rsp + 12], 0x3F800000 ; alpha = 1
    mov dword [rsp + 16], 0x3F800000 ; omega = 1
    mov qword [rsp + 40], 0          ; completed iterations

.loop:
; rho = dot(rhat, r)
    mov rax, [rsp + 56]
    lea rdi, [r15 + rax]
    mov rsi, r15
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 20], xmm0
    movaps xmm1, xmm0
    andps xmm1, [abs_mask]
    ucomiss xmm1, [zero_f32]
    jbe .breakdown

; First iteration: p = r. Otherwise p = r + beta*(p - omega*v).
    cmp qword [rsp + 40], 0
    jne .p_update
    mov rax, [rsp + 56]
    xor ecx, ecx
.p_copy_r:
    cmp ecx, r12d
    jae .p_done
    movss xmm0, [r15 + rcx*4]
    mov rdx, r15
    imul r8, rax, 2
    add rdx, r8
    movss [rdx + rcx*4], xmm0
    inc ecx
    jmp .p_copy_r
.p_update:
    movss xmm0, [rsp + 20]
    divss xmm0, [rsp + 8]
    movss xmm1, [rsp + 12]
    divss xmm1, [rsp + 16]
    mulss xmm0, xmm1
    movss [rsp + 24], xmm0        ; beta
    mov rax, [rsp + 56]
    xor ecx, ecx
.p_update_loop:
    cmp ecx, r12d
    jae .p_done
    mov rdx, r15
    imul r8, rax, 2
    add rdx, r8
    movss xmm0, [rdx + rcx*4]     ; p
    mov rsi, r15
    imul r8, rax, 3
    add rsi, r8
    movss xmm1, [rsi + rcx*4]     ; v
    mulss xmm1, [rsp + 16]        ; omega*v
    subss xmm0, xmm1
    mulss xmm0, [rsp + 24]        ; beta*(...)
    addss xmm0, [r15 + rcx*4]     ; + r
    movss [rdx + rcx*4], xmm0
    inc ecx
    jmp .p_update_loop
.p_done:

; phat = p or diag^-1 p.
    mov rax, [rsp + 56]
    xor ecx, ecx
.phat_loop:
    cmp ecx, r12d
    jae .phat_done
    mov rdx, r15
    imul r8, rax, 2
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mov rsi, [rsp + 0]
    test rsi, rsi
    jz .phat_store
    divss xmm0, [rsi + rcx*4]
.phat_store:
    mov rdx, r15
    imul r8, rax, 6
    add rdx, r8
    movss [rdx + rcx*4], xmm0
    inc ecx
    jmp .phat_loop
.phat_done:

; v = A*phat.
    mov rdi, rbp
    mov rsi, r15
    mov rax, [rsp + 56]
    imul rcx, rax, 6
    add rsi, rcx
    mov rdx, r15
    imul rcx, rax, 3
    add rdx, rcx
    call spmv_csr_f32
    test eax, eax
    jnz .invalid

; alpha = rho / dot(rhat, v).
    mov rax, [rsp + 56]
    lea rdi, [r15 + rax]
    mov rsi, r15
    imul rcx, rax, 3
    add rsi, rcx
    mov edx, r12d
    call vec_f32_dot
    movaps xmm1, xmm0
    andps xmm1, [abs_mask]
    ucomiss xmm1, [zero_f32]
    jbe .breakdown
    movss xmm1, [rsp + 20]
    divss xmm1, xmm0
    movss [rsp + 12], xmm1

; s = r - alpha*v.
    mov rax, [rsp + 56]
    xor ecx, ecx
.s_loop:
    cmp ecx, r12d
    jae .s_done
    mov rdx, r15
    imul r8, rax, 3
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mulss xmm0, [rsp + 12]
    movss xmm1, [r15 + rcx*4]
    subss xmm1, xmm0
    mov rdx, r15
    imul r8, rax, 4
    add rdx, r8
    movss [rdx + rcx*4], xmm1
    inc ecx
    jmp .s_loop
.s_done:

; Early convergence: ||s|| <= threshold.
    mov rdi, r15
    imul rcx, rax, 4
    add rdi, rcx
    mov rsi, rdi
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 36], xmm0
    ucomiss xmm0, [rsp + 64]
    jbe .half_converged

; shat = s or diag^-1 s.
    mov rax, [rsp + 56]
    xor ecx, ecx
.shat_loop:
    cmp ecx, r12d
    jae .shat_done
    mov rdx, r15
    imul r8, rax, 4
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mov rsi, [rsp + 0]
    test rsi, rsi
    jz .shat_store
    divss xmm0, [rsi + rcx*4]
.shat_store:
    mov rdx, r15
    imul r8, rax, 7
    add rdx, r8
    movss [rdx + rcx*4], xmm0
    inc ecx
    jmp .shat_loop
.shat_done:

; t = A*shat.
    mov rdi, rbp
    mov rsi, r15
    mov rax, [rsp + 56]
    imul rcx, rax, 7
    add rsi, rcx
    mov rdx, r15
    imul rcx, rax, 5
    add rdx, rcx
    call spmv_csr_f32
    test eax, eax
    jnz .invalid

; omega = dot(t,s) / dot(t,t).
    mov rax, [rsp + 56]
    mov rdi, r15
    imul rcx, rax, 5
    add rdi, rcx
    mov rsi, rdi
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 36], xmm0
    movaps xmm1, xmm0
    andps xmm1, [abs_mask]
    ucomiss xmm1, [zero_f32]
    jbe .breakdown
    mov rdi, r15
    mov rax, [rsp + 56]
    imul rcx, rax, 5
    add rdi, rcx
    mov rsi, r15
    imul rcx, rax, 4
    add rsi, rcx
    mov edx, r12d
    call vec_f32_dot
    divss xmm0, [rsp + 36]
    movss [rsp + 16], xmm0        ; omega

; x += alpha*phat + omega*shat.
    mov rax, [rsp + 56]
    xor ecx, ecx
.x_loop:
    cmp ecx, r12d
    jae .x_done
    mov rdx, r15
    imul r8, rax, 6
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mulss xmm0, [rsp + 12]
    mov rdx, r15
    imul r8, rax, 7
    add rdx, r8
    movss xmm1, [rdx + rcx*4]
    mulss xmm1, [rsp + 16]
    addss xmm0, xmm1
    addss xmm0, [r13 + rcx*4]
    movss [r13 + rcx*4], xmm0
    inc ecx
    jmp .x_loop
.x_done:

; r = s - omega*t.
    mov rax, [rsp + 56]
    xor ecx, ecx
.new_r:
    cmp ecx, r12d
    jae .new_r_done
    mov rdx, r15
    imul r8, rax, 5
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mulss xmm0, [rsp + 16]
    mov rdx, r15
    imul r8, rax, 4
    add rdx, r8
    movss xmm1, [rdx + rcx*4]
    subss xmm1, xmm0
    movss [r15 + rcx*4], xmm1
    inc ecx
    jmp .new_r
.new_r_done:

; rnorm^2.
    mov rdi, r15
    mov rsi, r15
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + 36], xmm0
    inc qword [rsp + 40]
    ucomiss xmm0, [rsp + 64]
    jbe .converged
    mov rax, [rsp + 40]
    cmp rax, [rsp + 48]
    jae .maxiter
    movss xmm0, [rsp + 20]
    movss [rsp + 8], xmm0         ; rho_old = rho
    jmp .loop

.initial_converged:
    mov qword [rbx + BCG_ITERS], 0
    movss xmm0, [rsp + 36]
    sqrtss xmm0, xmm0
    movss [rbx + BCG_RESIDUAL], xmm0
    mov eax, BCG_OK
    jmp .out

.half_converged:
; x += alpha*phat, residual = sqrt(||s||^2).
    mov rax, [rsp + 56]
    xor ecx, ecx
.half_x:
    cmp ecx, r12d
    jae .half_done
    mov rdx, r15
    imul r8, rax, 6
    add rdx, r8
    movss xmm0, [rdx + rcx*4]
    mulss xmm0, [rsp + 12]
    addss xmm0, [r13 + rcx*4]
    movss [r13 + rcx*4], xmm0
    inc ecx
    jmp .half_x
.half_done:
    mov rax, [rsp + 40]
    inc rax
    mov [rbx + BCG_ITERS], rax
    movss xmm0, [rsp + 36]
    sqrtss xmm0, xmm0
    movss [rbx + BCG_RESIDUAL], xmm0
    mov eax, BCG_OK
    jmp .out

.converged:
    mov rax, [rsp + 40]
    mov [rbx + BCG_ITERS], rax
    movss xmm0, [rsp + 36]
    sqrtss xmm0, xmm0
    movss [rbx + BCG_RESIDUAL], xmm0
    mov eax, BCG_OK
    jmp .out

.maxiter:
    mov rax, [rsp + 40]
    mov [rbx + BCG_ITERS], rax
    movss xmm0, [rsp + 36]
    sqrtss xmm0, xmm0
    movss [rbx + BCG_RESIDUAL], xmm0
    mov eax, BCG_EMAXITER
    jmp .out

.breakdown:
    mov rax, [rsp + 40]
    mov [rbx + BCG_ITERS], rax
    mov rdi, r15
    mov rsi, r15
    mov edx, r12d
    call vec_f32_dot
    sqrtss xmm0, xmm0
    movss [rbx + BCG_RESIDUAL], xmm0
    mov eax, BCG_EBREAKDOWN
    jmp .out

.invalid:
    xor eax, eax
    test rbx, rbx
    jz .inv_out
    mov qword [rbx + BCG_ITERS], 0
    mov dword [rbx + BCG_RESIDUAL], 0
.inv_out:
    mov eax, BCG_EINVAL
.out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
zero_f32: dd 0.0
one_f32:  dd 1.0

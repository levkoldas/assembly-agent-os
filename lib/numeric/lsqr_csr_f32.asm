; lsqr_csr_f32.asm - LSQR least squares on a canonical CSR matrix.

format ELF64
use64

include 'lsqr_csr_f32.inc'

public lsqr_csr_f32

extrn csr_validate_f32
extrn spmv_csr_f32
extrn vec_f32_dot

section '.text' executable

; rdi=dst, rsi=src, xmm0=alpha, edx=count: dst = alpha*src.
lsqr_scale:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movss xmm1, [rsi + rcx*4]
    mulss xmm1, xmm0
    movss [rdi + rcx*4], xmm1
    inc ecx
    jmp .loop
.done:
    ret

; rdi=dst, rsi=src, xmm0=alpha, edx=count: dst += alpha*src.
lsqr_axpy:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movss xmm1, [rsi + rcx*4]
    mulss xmm1, xmm0
    addss xmm1, [rdi + rcx*4]
    movss [rdi + rcx*4], xmm1
    inc ecx
    jmp .loop
.done:
    ret

; rdi=vector, edx=count -> xmm0=sqrt(dot).
lsqr_norm:
    mov rsi, rdi
    call vec_f32_dot
    sqrtss xmm0, xmm0
    ret

; rdi=out, rsi=a, rdx=b, xmm0=alpha, xmm1=beta, ecx=count:
; out = alpha*a + beta*b.  (beta may be zero.)
lsqr_combine2:
    xor r8d, r8d
.loop:
    cmp r8d, ecx
    jae .done
    movss xmm2, [rsi + r8*4]
    mulss xmm2, xmm0
    movss xmm3, [rdx + r8*4]
    mulss xmm3, xmm1
    addss xmm2, xmm3
    movss [rdi + r8*4], xmm2
    inc r8d
    jmp .loop
.done:
    ret

; A^T * u. rdi=matrix, rsi=u, rdx=out. n is matrix cols.
lsqr_atmul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, [rbx + 8]            ; n
    xor ecx, ecx
.zero:
    cmp rcx, r13
    jae .rows
    mov dword [r12 + rcx*4], 0
    inc rcx
    jmp .zero
.rows:
    xor r14d, r14d                ; row
.row_loop:
    cmp r14, [rbx + 0]
    jae .done
    mov r15, [rbx + 24]           ; row offsets
    mov eax, [r15 + r14*4]
    mov edx, [r15 + r14*4 + 4]
    movss xmm0, [rbp + r14*4]
    mov r8, [rbx + 32]            ; columns
    mov r9, [rbx + 40]            ; values
.entry:
    cmp eax, edx
    jae .next_row
    mov ecx, [r8 + rax*4]
    movss xmm1, [r9 + rax*4]
    mulss xmm1, xmm0
    addss xmm1, [r12 + rcx*4]
    movss [r12 + rcx*4], xmm1
    inc eax
    jmp .entry
.next_row:
    inc r14
    jmp .row_loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Stack locals.
LS_N       = 0
LS_MAXIT   = 8
LS_THRESH  = 16
LS_BETA    = 20
LS_ALPHA   = 24
LS_RHOBAR  = 28
LS_PHIBAR  = 32
LS_RHO     = 36
LS_C       = 40
LS_S       = 44
LS_THETA   = 48
LS_PHI     = 52
LS_RESID   = 56
LS_ITER    = 60
LS_STATUS  = 64
LS_U       = 72
LS_T       = 80
LS_V       = 88
LS_Q       = 96
LS_W       = 104
LS_TMP     = 112
LS_TOL2    = 116
LS_G0      = 120
LS_FRAME   = 136

lsqr_csr_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, LS_FRAME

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

    mov rbp, [rbx + LSQR_MATRIX]
    test rbp, rbp
    jz .invalid
    mov rax, [rbp + 0]
    mov r12, [rbp + 8]
    mov [rsp + LS_N], r12d
    test r12, r12
    jz .invalid
    mov rcx, [rbx + LSQR_MAXIT]
    test rcx, rcx
    jz .invalid
    mov [rsp + LS_MAXIT], rcx

    movss xmm0, [rbx + LSQR_TOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid
    mulss xmm0, xmm0
    movss [rsp + LS_TOL2], xmm0

    ; Work bytes = 4*(2*m + 3*n).
    mov rax, [rbp + 0]
    shl rax, 1
    mov rcx, r12
    lea rcx, [rcx + rcx*2]
    add rax, rcx
    shl rax, 2
    mov ecx, [rbx + LSQR_WORKCAP]
    cmp rax, rcx
    ja .invalid

    mov rdi, rbp
    call csr_validate_f32
    test eax, eax
    jnz .invalid

; Work pointers.
    mov rax, [rbp + 0]
    shl rax, 2
    mov [rsp + LS_U], r15
    lea rcx, [r15 + rax]
    mov [rsp + LS_T], rcx
    lea rcx, [rcx + rax]
    mov [rsp + LS_V], rcx
    mov rax, r12
    shl rax, 2
    add rcx, rax
    mov [rsp + LS_Q], rcx
    add rcx, rax
    mov [rsp + LS_W], rcx

; x = 0.
    xor ecx, ecx
.zero_x:
    cmp ecx, r12d
    jae .zero_done
    mov dword [r13 + rcx*4], 0
    inc ecx
    jmp .zero_x
.zero_done:

; beta = ||b||; u = b/beta.
    mov rdi, r14
    mov edx, [rbp + 0]
    call lsqr_norm
    movss [rsp + LS_BETA], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    je .trivial
    mov rdi, [rsp + LS_U]
    mov rsi, r14
    movss xmm0, [one_f32]
    divss xmm0, [rsp + LS_BETA]
    mov edx, [rbp + 0]
    call lsqr_scale
    movss xmm0, [rsp + LS_BETA]
    movss [rsp + LS_PHIBAR], xmm0

; q = A^T u; alpha = ||q||; v = q/alpha; w = v.
    mov rdi, rbp
    mov rsi, [rsp + LS_U]
    mov rdx, [rsp + LS_Q]
    call lsqr_atmul
    mov rdi, [rsp + LS_Q]
    mov edx, r12d
    call lsqr_norm
    movss [rsp + LS_ALPHA], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    je .breakdown
    mov rdi, [rsp + LS_V]
    mov rsi, [rsp + LS_Q]
    movss xmm0, [one_f32]
    divss xmm0, [rsp + LS_ALPHA]
    mov edx, r12d
    call lsqr_scale
    mov rdi, [rsp + LS_W]
    mov rsi, [rsp + LS_V]
    mov edx, r12d
    movss xmm0, [one_f32]
    call lsqr_scale
    movss xmm0, [rsp + LS_ALPHA]
    movss [rsp + LS_RHOBAR], xmm0
    ; threshold = tol^2 * max(||A^T b||^2, 1).
    mulss xmm0, [rsp + LS_BETA]
    movss [rsp + LS_G0], xmm0
    mulss xmm0, xmm0
    movss xmm1, [one_f32]
    maxss xmm0, xmm1
    mulss xmm0, [rsp + LS_TOL2]
    movss [rsp + LS_THRESH], xmm0
    mov dword [rsp + LS_ITER], 0

.loop:
    mov eax, [rsp + LS_ITER]
    cmp rax, [rsp + LS_MAXIT]
    jae .maxit

; t = A*v.
    mov rdi, rbp
    mov rsi, [rsp + LS_V]
    mov rdx, [rsp + LS_T]
    call spmv_csr_f32
    test eax, eax
    jnz .invalid
; t -= alpha*u.
    mov rdi, [rsp + LS_T]
    mov rsi, [rsp + LS_U]
    movss xmm0, [rsp + LS_ALPHA]
    xorps xmm0, [sign_f32]
    mov edx, [rbp + 0]
    call lsqr_axpy
; beta=||t||; u=t/beta.
    mov rdi, [rsp + LS_T]
    mov edx, [rbp + 0]
    call lsqr_norm
    movss [rsp + LS_BETA], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    je .breakdown
    mov rdi, [rsp + LS_U]
    mov rsi, [rsp + LS_T]
    movss xmm0, [one_f32]
    divss xmm0, [rsp + LS_BETA]
    mov edx, [rbp + 0]
    call lsqr_scale

; q = A^T u.
    mov rdi, rbp
    mov rsi, [rsp + LS_U]
    mov rdx, [rsp + LS_Q]
    call lsqr_atmul
; q -= beta*v.
    mov rdi, [rsp + LS_Q]
    mov rsi, [rsp + LS_V]
    movss xmm0, [rsp + LS_BETA]
    xorps xmm0, [sign_f32]
    mov edx, r12d
    call lsqr_axpy
; alpha=||q||; v=q/alpha.
    mov rdi, [rsp + LS_Q]
    mov edx, r12d
    call lsqr_norm
    movss [rsp + LS_ALPHA], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    je .breakdown
    mov rdi, [rsp + LS_V]
    mov rsi, [rsp + LS_Q]
    movss xmm0, [one_f32]
    divss xmm0, [rsp + LS_ALPHA]
    mov edx, r12d
    call lsqr_scale

; Givens update.
    movss xmm0, [rsp + LS_RHOBAR]
    movss xmm1, [rsp + LS_BETA]
    movaps xmm2, xmm0
    mulss xmm2, xmm2
    movaps xmm3, xmm1
    mulss xmm3, xmm3
    addss xmm2, xmm3
    sqrtss xmm2, xmm2
    movss [rsp + LS_RHO], xmm2
    xorps xmm3, xmm3
    ucomiss xmm2, xmm3
    je .breakdown
    movaps xmm3, xmm0
    divss xmm3, xmm2
    movss [rsp + LS_C], xmm3
    movaps xmm4, xmm1
    divss xmm4, xmm2
    movss [rsp + LS_S], xmm4
    mulss xmm4, [rsp + LS_ALPHA]
    movss [rsp + LS_THETA], xmm4
    movss xmm5, [rsp + LS_C]
    xorps xmm5, [sign_f32]
    mulss xmm5, [rsp + LS_ALPHA]
    movss [rsp + LS_RHOBAR], xmm5
    movss xmm6, [rsp + LS_C]
    mulss xmm6, [rsp + LS_PHIBAR]
    movss [rsp + LS_PHI], xmm6
    movss xmm7, [rsp + LS_S]
    mulss xmm7, [rsp + LS_PHIBAR]
    movss [rsp + LS_PHIBAR], xmm7

; x += (phi/rho)*w.
    movss xmm0, [rsp + LS_PHI]
    divss xmm0, [rsp + LS_RHO]
    mov rdi, r13
    mov rsi, [rsp + LS_W]
    mov edx, r12d
    call lsqr_axpy
; w = v - (theta/rho)*w.
    movss xmm0, [rsp + LS_THETA]
    divss xmm0, [rsp + LS_RHO]
    xorps xmm0, [sign_f32]
    movss xmm1, [one_f32]
    mov rdi, [rsp + LS_W]
    mov rsi, [rsp + LS_W]
    mov rdx, [rsp + LS_V]
    mov ecx, r12d
    call lsqr_combine2

    inc dword [rsp + LS_ITER]
    movss xmm0, [rsp + LS_PHIBAR]
    andps xmm0, [abs_mask]
    movss [rsp + LS_RESID], xmm0
    mulss xmm0, [rsp + LS_ALPHA]
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    ucomiss xmm1, [rsp + LS_THRESH]
    jbe .success
    jmp .loop

.maxit:
    mov dword [rsp + LS_STATUS], LSQR_EMAXIT
    jmp .finish
.breakdown:
    mov dword [rsp + LS_STATUS], LSQR_EBREAK
    jmp .finish
.trivial:
    mov dword [rsp + LS_RESID], 0
    mov dword [rsp + LS_STATUS], LSQR_OK
    jmp .finish
.success:
    mov dword [rsp + LS_STATUS], LSQR_OK

.finish:
    mov eax, [rsp + LS_ITER]
    mov [rbx + LSQR_ITERS], eax
    movss xmm0, [rsp + LS_RESID]
    movss [rbx + LSQR_RESIDUAL], xmm0
    mov eax, [rsp + LS_STATUS]
    mov [rbx + LSQR_STATUS], eax
    jmp .out

.invalid:
    xor eax, eax
    test rbx, rbx
    jz .invalid_out
    mov dword [rbx + LSQR_ITERS], 0
    mov dword [rbx + LSQR_RESIDUAL], 0
    mov dword [rbx + LSQR_STATUS], LSQR_EINVAL
.invalid_out:
    mov eax, LSQR_EINVAL
.out:
    add rsp, LS_FRAME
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
sign_f32: dd 0x80000000, 0, 0, 0
one_f32:  dd 1.0

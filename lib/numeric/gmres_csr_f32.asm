; gmres_csr_f32.asm - restarted GMRES on a canonical square CSR matrix.

format ELF64
use64

include 'gmres_csr_f32.inc'

public gmres_csr_f32

extrn csr_validate_f32
extrn spmv_csr_f32
extrn vec_f32_dot

section '.text' executable

; rdi=dst, rsi=src, xmm0=alpha, edx=count: dst += alpha*src.
gm_axpy:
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

; rdi=dst, rsi=src, xmm0=alpha, edx=count: dst = alpha*src.
gm_scale_copy:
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

; rdi=vector, edx=count -> xmm0 = sqrt(dot(vector,vector)).
gm_norm:
    mov rsi, rdi
    call vec_f32_dot
    sqrtss xmm0, xmm0
    ret

; Local stack layout.
GM_M       = 0
GM_J       = 4
GM_I       = 8
GM_TOTAL   = 12
GM_THRESH  = 16
GM_BETA    = 20
GM_RESID   = 24
GM_ROWS    = 28
GM_REASON  = 32
GM_MAXIT   = 40
GM_VSTR    = 48
GM_HSTR    = 56
GM_R       = 64
GM_W       = 72
GM_V       = 80
GM_H       = 88
GM_CS      = 96
GM_SN      = 104
GM_G       = 112
GM_SUM     = 120
GM_T0      = 124
GM_T1      = 128
GM_T2      = 132
GM_T3      = 136
GM_CFRAME  = 264

gmres_csr_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, GM_CFRAME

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

    mov rbp, [rbx + GMRES_MATRIX]
    test rbp, rbp
    jz .invalid
    mov rax, [rbp + 0]
    mov r12, [rbp + 8]
    cmp rax, r12
    jne .invalid
    test r12, r12
    jz .invalid

    mov rax, [rbx + GMRES_MAXIT]
    test rax, rax
    jz .invalid
    mov [rsp + GM_MAXIT], rax
    mov eax, [rbx + GMRES_RESTART]
    test eax, eax
    jz .invalid
    cmp rax, r12
    jbe .m_ok
    mov rax, r12
.m_ok:
    mov [rsp + GM_M], eax

    movss xmm0, [rbx + GMRES_TOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid
    mulss xmm0, xmm0
    movss [rsp + GM_THRESH], xmm0

    mov rdi, rbp
    call csr_validate_f32
    test eax, eax
    jnz .invalid

; Required work bytes = 4*((m+3)*n + (m+1)*m + 3*m + 1).
    mov eax, [rsp + GM_M]
    mov rcx, rax
    add rcx, 3
    imul rcx, r12
    lea rdx, [rax + 1]
    imul rdx, rax
    add rcx, rdx
    lea rdx, [rax + rax*2]
    add rcx, rdx
    inc rcx
    shl rcx, 2
    mov edx, [rbx + GMRES_WORKCAP]
    cmp rcx, rdx
    ja .invalid

; Pointers and strides.
    mov rax, r12
    shl rax, 2
    mov [rsp + GM_VSTR], rax
    lea rcx, [r12 + 1]
    mov [rsp + GM_HSTR], rcx

    mov [rsp + GM_R], r15
    lea rax, [r15 + r12*4]
    mov [rsp + GM_W], rax
    lea rax, [r15 + r12*8]
    mov [rsp + GM_V], rax
    mov ecx, [rsp + GM_M]
    inc ecx
    mov rax, r12
    imul rax, rcx
    shl rax, 2
    add rax, [rsp + GM_V]
    mov [rsp + GM_H], rax
    mov ecx, [rsp + GM_M]
    inc ecx
    mov edx, [rsp + GM_M]
    imul rcx, rdx
    shl rcx, 2
    add rcx, rax
    mov [rsp + GM_CS], rcx
    mov eax, [rsp + GM_M]
    shl rax, 2
    add rcx, rax
    mov [rsp + GM_SN], rcx
    add rcx, rax
    mov [rsp + GM_G], rcx

; r = b - A*x.
    mov rdi, rbp
    mov rsi, r13
    mov rdx, [rsp + GM_W]
    call spmv_csr_f32
    test eax, eax
    jnz .invalid
    mov rdi, [rsp + GM_R]
    mov rsi, r14
    mov rdx, [rsp + GM_W]
    xor ecx, ecx
.copy_r:
    cmp ecx, r12d
    jae .r_done
    movss xmm0, [rsi + rcx*4]
    subss xmm0, [rdx + rcx*4]
    movss [rdi + rcx*4], xmm0
    inc ecx
    jmp .copy_r
.r_done:

; threshold = tol^2 * max(||b||^2, 1).
    mov rdi, r14
    mov rsi, r14
    mov edx, r12d
    call vec_f32_dot
    movss xmm1, [one_f32]
    maxss xmm0, xmm1
    mulss xmm0, [rsp + GM_THRESH]
    movss [rsp + GM_THRESH], xmm0

    mov rdi, [rsp + GM_R]
    mov edx, r12d
    call gm_norm
    movss [rsp + GM_BETA], xmm0
    mulss xmm0, xmm0
    ucomiss xmm0, [rsp + GM_THRESH]
    jbe .initial_converged

    mov dword [rsp + GM_TOTAL], 0

.outer:
; V[0] = r / beta; g[0] = beta, rest zero.
    mov rdi, [rsp + GM_V]
    mov rsi, [rsp + GM_R]
    movss xmm0, [one_f32]
    divss xmm0, [rsp + GM_BETA]
    mov edx, r12d
    call gm_scale_copy
    mov rax, [rsp + GM_G]
    movss xmm0, [rsp + GM_BETA]
    movss [rax], xmm0
    mov ecx, 1
.zero_g:
    cmp ecx, dword [rsp + GM_M]
    ja .g_done
    mov dword [rax + rcx*4], 0
    inc ecx
    jmp .zero_g
.g_done:
    mov dword [rsp + GM_J], 0

.inner:
    mov eax, [rsp + GM_TOTAL]
    cmp rax, [rsp + GM_MAXIT]
    jae .limit_before_step
    mov eax, [rsp + GM_J]
    cmp eax, [rsp + GM_M]
    jae .cycle_end

; w = A * V[j].
    mov rdi, rbp
    mov rsi, [rsp + GM_V]
    mov eax, [rsp + GM_J]
    imul rax, [rsp + GM_VSTR]
    add rsi, rax
    mov rdx, [rsp + GM_W]
    call spmv_csr_f32
    test eax, eax
    jnz .invalid

    mov dword [rsp + GM_I], 0
.h_loop:
    mov eax, [rsp + GM_I]
    cmp eax, [rsp + GM_J]
    ja .h_done
    mov rdi, [rsp + GM_W]
    mov rsi, [rsp + GM_V]
    mov ecx, eax
    imul rcx, [rsp + GM_VSTR]
    add rsi, rcx
    mov edx, r12d
    call vec_f32_dot
    movss [rsp + GM_T0], xmm0
    mov rdi, [rsp + GM_H]
    mov eax, [rsp + GM_I]
    mov ecx, [rsp + GM_J]
    imul rcx, [rsp + GM_HSTR]
    add rax, rcx
    movss [rdi + rax*4], xmm0
    ; w -= h * V[i].
    movss xmm0, [rsp + GM_T0]
    xorps xmm0, [sign_f32]
    mov rdi, [rsp + GM_W]
    mov rsi, [rsp + GM_V]
    mov eax, [rsp + GM_I]
    imul rax, [rsp + GM_VSTR]
    add rsi, rax
    mov edx, r12d
    call gm_axpy
    inc dword [rsp + GM_I]
    jmp .h_loop
.h_done:

; hnext = ||w||.
    mov rdi, [rsp + GM_W]
    mov edx, r12d
    call gm_norm
    movss [rsp + GM_T1], xmm0
    mov rdi, [rsp + GM_H]
    mov eax, [rsp + GM_J]
    inc eax
    mov ecx, [rsp + GM_J]
    imul rcx, [rsp + GM_HSTR]
    add rax, rcx
    movss [rdi + rax*4], xmm0

; Apply previous Givens rotations.
    mov dword [rsp + GM_I], 0
.giv_loop:
    mov eax, [rsp + GM_I]
    cmp eax, [rsp + GM_J]
    jae .giv_done
    mov rdi, [rsp + GM_H]
    mov ecx, [rsp + GM_I]
    imul rcx, [rsp + GM_HSTR]
    mov edx, [rsp + GM_J]
    add rcx, rdx
    movss xmm0, [rdi + rcx*4]
    movss xmm1, [rdi + rcx*4 + 4]
    mov rax, [rsp + GM_CS]
    mov edx, [rsp + GM_I]
    movss xmm2, [rax + rdx*4]
    mov rax, [rsp + GM_SN]
    movss xmm3, [rax + rdx*4]
    ; temp = c*a - s*b
    movaps xmm4, xmm2
    mulss xmm4, xmm0
    movaps xmm5, xmm3
    mulss xmm5, xmm1
    subss xmm4, xmm5
    ; b' = s*a + c*b
    mulss xmm2, xmm1
    mulss xmm3, xmm0
    addss xmm2, xmm3
    movss [rdi + rcx*4], xmm4
    movss [rdi + rcx*4 + 4], xmm2
    inc dword [rsp + GM_I]
    jmp .giv_loop
.giv_done:

; New Givens rotation on H[j,j], H[j+1,j].
    mov rdi, [rsp + GM_H]
    mov ecx, [rsp + GM_J]
    imul rcx, [rsp + GM_HSTR]
    mov eax, [rsp + GM_J]
    add rcx, rax
    movss xmm0, [rdi + rcx*4]
    movss xmm1, [rdi + rcx*4 + 4]
    movaps xmm2, xmm0
    mulss xmm2, xmm2
    movaps xmm3, xmm1
    mulss xmm3, xmm3
    addss xmm2, xmm3
    sqrtss xmm2, xmm2
    movss [rsp + GM_T2], xmm2
    xorps xmm3, xmm3
    ucomiss xmm2, xmm3
    jne .giv_nonzero
    movss xmm0, [one_f32]
    xorps xmm1, xmm1
    jmp .giv_store
.giv_nonzero:
    movaps xmm3, xmm0
    divss xmm3, xmm2
    movaps xmm4, xmm1
    divss xmm4, xmm2
    movaps xmm0, xmm3
    movaps xmm1, xmm4
.giv_store:
    mov rax, [rsp + GM_CS]
    mov edx, [rsp + GM_J]
    movss [rax + rdx*4], xmm0
    mov rax, [rsp + GM_SN]
    movss [rax + rdx*4], xmm1
    movss xmm2, [rsp + GM_T2]
    movss [rdi + rcx*4], xmm2
    mov dword [rdi + rcx*4 + 4], 0
    ; g[j+1] = -s*g[j]; g[j] = c*g[j].
    mov rax, [rsp + GM_G]
    movss xmm2, [rax + rdx*4]
    movaps xmm3, xmm1
    xorps xmm3, [sign_f32]
    mulss xmm3, xmm2
    movss [rax + rdx*4 + 4], xmm3
    mulss xmm2, xmm0
    movss [rax + rdx*4], xmm2

    inc dword [rsp + GM_TOTAL]
    mov rax, [rsp + GM_G]
    mov edx, [rsp + GM_J]
    movss xmm0, [rax + rdx*4 + 4]
    andps xmm0, [abs_mask]
    movss [rsp + GM_RESID], xmm0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    ucomiss xmm1, [rsp + GM_THRESH]
    jbe .inner_converged
    movss xmm1, [rsp + GM_T1]
    andps xmm1, [abs_mask]
    ucomiss xmm1, [tiny_f32]
    jbe .inner_breakdown
    mov eax, [rsp + GM_TOTAL]
    cmp rax, [rsp + GM_MAXIT]
    jae .inner_limit

; V[j+1] = w / hnext.
    mov rdi, [rsp + GM_V]
    mov eax, [rsp + GM_J]
    inc eax
    imul rax, [rsp + GM_VSTR]
    add rdi, rax
    mov rsi, [rsp + GM_W]
    movss xmm0, [one_f32]
    divss xmm0, [rsp + GM_T1]
    mov edx, r12d
    call gm_scale_copy
    inc dword [rsp + GM_J]
    jmp .inner

.inner_converged:
    mov eax, [rsp + GM_J]
    inc eax
    mov [rsp + GM_ROWS], eax
    mov dword [rsp + GM_REASON], 0
    jmp .solve

.inner_breakdown:
    mov eax, [rsp + GM_J]
    inc eax
    mov [rsp + GM_ROWS], eax
    mov dword [rsp + GM_REASON], 2
    jmp .solve

.inner_limit:
    mov eax, [rsp + GM_J]
    inc eax
    mov [rsp + GM_ROWS], eax
    mov dword [rsp + GM_REASON], 3
    jmp .solve

.limit_before_step:
    mov eax, [rsp + GM_J]
    mov [rsp + GM_ROWS], eax
    mov dword [rsp + GM_REASON], 3
    jmp .solve

.cycle_end:
    mov eax, [rsp + GM_J]
    mov [rsp + GM_ROWS], eax
    mov dword [rsp + GM_REASON], 0

; Solve H*y = g for the leading rows x rows triangular system.
.solve:
    mov eax, [rsp + GM_ROWS]
    test eax, eax
    jz .breakdown_status
    mov ecx, eax
    dec ecx
.back_sub:
    test ecx, ecx
    js .back_done
    mov rax, [rsp + GM_G]
    movss xmm0, [rax + rcx*4]
    mov [rsp + GM_SUM], dword 0
    movss [rsp + GM_SUM], xmm0
    mov edx, ecx
    inc edx
.sum_loop:
    cmp edx, [rsp + GM_ROWS]
    jae .sum_done
    mov rdi, [rsp + GM_H]
    mov eax, ecx
    imul rax, [rsp + GM_HSTR]
    add rax, rdx
    movss xmm1, [rdi + rax*4]
    mov rax, [rsp + GM_G]
    mulss xmm1, [rax + rdx*4]
    movss xmm0, [rsp + GM_SUM]
    subss xmm0, xmm1
    movss [rsp + GM_SUM], xmm0
    inc edx
    jmp .sum_loop
.sum_done:
    mov rdi, [rsp + GM_H]
    mov eax, ecx
    imul rax, [rsp + GM_HSTR]
    add rax, rcx
    movss xmm1, [rdi + rax*4]
    andps xmm1, [abs_mask]
    ucomiss xmm1, [tiny_f32]
    jbe .breakdown_status
    movss xmm0, [rsp + GM_SUM]
    movss xmm1, [rdi + rax*4]
    divss xmm0, xmm1
    mov rax, [rsp + GM_G]
    movss [rax + rcx*4], xmm0
    dec ecx
    jmp .back_sub
.back_done:

; x += sum_i V[i]*y[i].
    mov dword [rsp + GM_I], 0
.x_update:
    mov eax, [rsp + GM_I]
    cmp eax, [rsp + GM_ROWS]
    jae .x_done
    mov rdi, r13
    mov rsi, [rsp + GM_V]
    mov ecx, eax
    imul rcx, [rsp + GM_VSTR]
    add rsi, rcx
    mov rax, [rsp + GM_G]
    mov ecx, [rsp + GM_I]
    movss xmm0, [rax + rcx*4]
    mov edx, r12d
    call gm_axpy
    inc dword [rsp + GM_I]
    jmp .x_update
.x_done:

; Recompute r = b - A*x and beta.
    mov rdi, rbp
    mov rsi, r13
    mov rdx, [rsp + GM_W]
    call spmv_csr_f32
    test eax, eax
    jnz .invalid
    mov rdi, [rsp + GM_R]
    mov rsi, r14
    mov rdx, [rsp + GM_W]
    xor ecx, ecx
.new_r:
    cmp ecx, r12d
    jae .new_r_done
    movss xmm0, [rsi + rcx*4]
    subss xmm0, [rdx + rcx*4]
    movss [rdi + rcx*4], xmm0
    inc ecx
    jmp .new_r
.new_r_done:
    mov rdi, [rsp + GM_R]
    mov edx, r12d
    call gm_norm
    movss [rsp + GM_BETA], xmm0
    movss [rsp + GM_RESID], xmm0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    ucomiss xmm1, [rsp + GM_THRESH]
    jbe .converged

    mov eax, [rsp + GM_REASON]
    cmp eax, 2
    je .breakdown_status
    cmp eax, 3
    je .maxit_status
    mov eax, [rsp + GM_TOTAL]
    cmp rax, [rsp + GM_MAXIT]
    jae .maxit_status
    jmp .outer

.converged:
    mov dword [rsp + GM_REASON], 0
    jmp .success
.breakdown_status:
    mov dword [rsp + GM_REASON], 2
    jmp .failure
.maxit_status:
    mov dword [rsp + GM_REASON], 3
    jmp .failure
.initial_converged:
    mov dword [rsp + GM_TOTAL], 0
    movss xmm0, [rsp + GM_BETA]
    movss [rsp + GM_RESID], xmm0
    mov dword [rsp + GM_REASON], 0
    jmp .success

.success:
    mov eax, [rsp + GM_TOTAL]
    mov [rbx + GMRES_ITERS], eax
    movss xmm0, [rsp + GM_RESID]
    movss [rbx + GMRES_RESIDUAL], xmm0
    mov dword [rbx + GMRES_STATUS], GMRES_OK
    mov eax, GMRES_OK
    jmp .out
.failure:
    mov eax, [rsp + GM_TOTAL]
    mov [rbx + GMRES_ITERS], eax
    movss xmm0, [rsp + GM_RESID]
    movss [rbx + GMRES_RESIDUAL], xmm0
    mov eax, [rsp + GM_REASON]
    mov [rbx + GMRES_STATUS], eax
    mov eax, [rsp + GM_REASON]
    jmp .out
.invalid:
    xor eax, eax
    test rbx, rbx
    jz .invalid_out
    mov dword [rbx + GMRES_ITERS], 0
    mov dword [rbx + GMRES_RESIDUAL], 0
    mov dword [rbx + GMRES_STATUS], GMRES_EINVAL
.invalid_out:
    mov eax, GMRES_EINVAL
.out:
    add rsp, GM_CFRAME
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
tiny_f32: dd 1.0e-20

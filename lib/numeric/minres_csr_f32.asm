; minres_csr_f32.asm - MINRES for symmetric canonical-CSR systems.

format ELF64
use64

include 'minres_csr_f32.inc'
include 'csr_f32.inc'

extrn csr_validate_f32
extrn spmv_csr_f32

public minres_csr_f32

section '.text' executable

M_PARAMS = 0
M_X = 8
M_B = 16
M_WORK = 24
M_MAT = 32
M_N = 40
M_DIAG = 48
M_MAXIT = 56
M_TOL = 64
M_THRESH2 = 68
M_RES2 = 72
M_BETA = 76
M_BETANEW = 80
M_BETAONE = 84
M_C = 88
M_COLD = 92
M_S = 96
M_SOLD = 100
M_ETA = 104
M_ITER = 112
M_VOLD = 120
M_V = 128
M_VNEW = 136
M_SCRATCH = 144
M_W = 152
M_WNEW = 160
M_POOLD = 168
M_POLD = 176
M_P = 184
M_ALPHA = 192
M_R1 = 196
M_R2 = 200
M_R3 = 204
M_R1HAT = 208
M_LOCAL = 216

minres_csr_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rsi, rdx
    je .bad
    mov rax, [rdi + MINRES_MATRIX]
    test rax, rax
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, M_LOCAL
    mov [rsp+M_PARAMS], rdi
    mov [rsp+M_X], rsi
    mov [rsp+M_B], rdx
    mov [rsp+M_WORK], rcx
    mov [rsp+M_MAT], rax
    mov r10, [rdi + MINRES_DIAG]
    mov [rsp+M_DIAG], r10
    mov r10, [rdi + MINRES_MAXIT]
    mov [rsp+M_MAXIT], r10
    movss xmm0, [rdi + MINRES_TOL]
    ucomiss xmm0, [mres_zero]
    jp .bad_pop
    jbe .bad_pop
    ucomiss xmm0, [mres_max]
    jp .bad_pop
    ja .bad_pop
    movss [rsp+M_TOL], xmm0

    mov rax, [rsp+M_MAT]
    mov r10, [rax + CSR_COLS]
    test r10, r10
    jz .bad_pop
    cmp r10, [rax + CSR_ROWS]
    jne .bad_pop
    mov [rsp+M_N], r10

    ; Nine f32 vectors: 36*n bytes, checked.
    mov r11, r10
    imul r11, 36
    jo .bad_pop
    mov rax, [rsp+M_WORK]
    mov r8, r10
    shl r8, 2
    mov [rsp+M_VOLD], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_V], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_VNEW], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_SCRATCH], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_W], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_WNEW], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_POOLD], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_POLD], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+M_P], rax

    mov qword [rsp+M_ITER], 0
    mov rdi, [rsp+M_MAT]
    call csr_validate_f32
    test eax, eax
    jnz .bad_pop

    ; Validate a provided positive diagonal preconditioner.
    mov r8, [rsp+M_DIAG]
    test r8, r8
    jz .diag_done
    xor r9d, r9d
.diag_check:
    cmp r9, [rsp+M_N]
    jae .diag_done
    movss xmm0, [r8 + r9*4]
    ucomiss xmm0, [mres_zero]
    jp .bad_pop
    jbe .bad_pop
    ucomiss xmm0, [mres_max]
    jp .bad_pop
    ja .bad_pop
    inc r9
    jmp .diag_check
.diag_done:

    ; bnorm2 and threshold2 = tol^2 * max(bnorm2, 1).
    mov rdi, [rsp+M_B]
    mov rsi, [rsp+M_B]
    mov rcx, [rsp+M_N]
    call mres_dot
    movss xmm1, [mres_one]
    ucomiss xmm0, [mres_zero]
    ja .have_bnorm
    movaps xmm0, xmm1
.have_bnorm:
    movss xmm2, [rsp+M_TOL]
    mulss xmm2, xmm2
    mulss xmm2, xmm0
    movss [rsp+M_THRESH2], xmm2

    ; v_new = b - A*x
    mov rdi, [rsp+M_MAT]
    mov rsi, [rsp+M_X]
    mov rdx, [rsp+M_VNEW]
    call spmv_csr_f32
    test eax, eax
    jnz .bad_pop
    xor r8d, r8d
    mov rsi, [rsp+M_B]
    mov rdi, [rsp+M_VNEW]
.rsub:
    cmp r8, [rsp+M_N]
    jae .rsub_done
    movss xmm0, [rsi + r8*4]
    subss xmm0, [rdi + r8*4]
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .rsub
.rsub_done:
    mov rdi, [rsp+M_VNEW]
    mov rsi, [rsp+M_VNEW]
    mov rcx, [rsp+M_N]
    call mres_dot
    movss [rsp+M_RES2], xmm0

    ; w_new = M^-1 * v_new and beta_new^2 = v_new . w_new.
    mov rdi, [rsp+M_WNEW]
    mov rsi, [rsp+M_VNEW]
    mov rdx, [rsp+M_DIAG]
    mov rcx, [rsp+M_N]
    call mres_precond
    mov rdi, [rsp+M_VNEW]
    mov rsi, [rsp+M_WNEW]
    mov rcx, [rsp+M_N]
    call mres_dot
    ucomiss xmm0, [mres_zero]
    jp .bad_pop
    jb .breakdown_init
    je .breakdown_init
    sqrtss xmm1, xmm0
    movss [rsp+M_BETANEW], xmm1
    movss [rsp+M_BETAONE], xmm1

    ; Initial residual already below threshold?
    movss xmm0, [rsp+M_RES2]
    ucomiss xmm0, [rsp+M_THRESH2]
    jbe .finish_initial

    ; Normalize the initial Lanczos pair.
    mov rdi, [rsp+M_VNEW]
    mov rsi, [rsp+M_WNEW]
    mov rcx, [rsp+M_N]
    movss xmm0, [rsp+M_BETANEW]
    call mres_scale2

    ; Zero the recurrence vectors and initialize rotations.
    mov rdi, [rsp+M_VOLD]
    mov rsi, [rsp+M_V]
    mov rcx, [rsp+M_N]
    call mres_zero2
    mov rdi, [rsp+M_POOLD]
    mov rsi, [rsp+M_POLD]
    mov rdx, [rsp+M_P]
    mov rcx, [rsp+M_N]
    call mres_zero3
    movss xmm0, [mres_one]
    movss [rsp+M_C], xmm0
    movss [rsp+M_COLD], xmm0
    xorps xmm0, xmm0
    movss [rsp+M_S], xmm0
    movss [rsp+M_SOLD], xmm0
    movss xmm0, [mres_one]
    movss [rsp+M_ETA], xmm0
    mov qword [rsp+M_ITER], 0

    ; Enter the recurrence with v = v_new and w = w_new.
    mov rax, [rsp+M_V]
    mov rbx, [rsp+M_VNEW]
    mov [rsp+M_V], rbx
    mov [rsp+M_VNEW], rax
    mov rax, [rsp+M_W]
    mov rbx, [rsp+M_WNEW]
    mov [rsp+M_W], rbx
    mov [rsp+M_WNEW], rax

.iter:
    mov rax, [rsp+M_ITER]
    cmp rax, [rsp+M_MAXIT]
    jae .limit
    movss xmm0, [rsp+M_BETANEW]
    movss [rsp+M_BETA], xmm0

    ; scratch = A*w - beta*v_old
    mov rdi, [rsp+M_MAT]
    mov rsi, [rsp+M_W]
    mov rdx, [rsp+M_SCRATCH]
    call spmv_csr_f32
    test eax, eax
    jnz .bad_pop
    xor r8d, r8d
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_VOLD]
    movss xmm2, [rsp+M_BETA]
.scan:
    cmp r8, [rsp+M_N]
    jae .scan_done
    movss xmm0, [rsi + r8*4]
    mulss xmm0, xmm2
    movss xmm1, [rdi + r8*4]
    subss xmm1, xmm0
    movss [rdi + r8*4], xmm1
    inc r8
    jmp .scan
.scan_done:
    ; alpha = scratch . w
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_W]
    mov rcx, [rsp+M_N]
    call mres_dot
    movss [rsp+M_ALPHA], xmm0
    ; scratch -= alpha*v
    xor r8d, r8d
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_V]
    movss xmm2, [rsp+M_ALPHA]
.orth:
    cmp r8, [rsp+M_N]
    jae .orth_done
    movss xmm0, [rsi + r8*4]
    mulss xmm0, xmm2
    movss xmm1, [rdi + r8*4]
    subss xmm1, xmm0
    movss [rdi + r8*4], xmm1
    inc r8
    jmp .orth
.orth_done:
    ; w_new = M^-1*scratch in the free w buffer.
    mov rdi, [rsp+M_WNEW]
    mov rsi, [rsp+M_SCRATCH]
    mov rdx, [rsp+M_DIAG]
    mov rcx, [rsp+M_N]
    call mres_precond
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_WNEW]
    mov rcx, [rsp+M_N]
    call mres_dot
    ucomiss xmm0, [mres_zero]
    jp .breakdown
    jb .breakdown
    sqrtss xmm0, xmm0
    movss [rsp+M_BETANEW], xmm0
    ucomiss xmm0, [mres_zero]
    jbe .skip_norm
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_WNEW]
    mov rcx, [rsp+M_N]
    call mres_scale2
.skip_norm:

    ; Givens coefficients from the previous and current rotation.
    movss xmm0, [rsp+M_S]
    mulss xmm0, [rsp+M_ALPHA]              ; s*alpha
    movss xmm1, [rsp+M_C]
    mulss xmm1, [rsp+M_COLD]
    mulss xmm1, [rsp+M_BETA]
    addss xmm0, xmm1
    movss [rsp+M_R2], xmm0
    movss xmm0, [rsp+M_SOLD]
    mulss xmm0, [rsp+M_BETA]
    movss [rsp+M_R3], xmm0
    movss xmm0, [rsp+M_C]
    mulss xmm0, [rsp+M_ALPHA]
    movss xmm1, [rsp+M_COLD]
    mulss xmm1, [rsp+M_S]
    mulss xmm1, [rsp+M_BETA]
    subss xmm0, xmm1
    movss [rsp+M_R1HAT], xmm0

    ; r1 = hypot(r1hat, beta_new), scaled.
    andps xmm0, [mres_abs_mask]
    movss xmm1, [rsp+M_BETANEW]
    andps xmm1, [mres_abs_mask]
    movaps xmm2, xmm0
    maxss xmm2, xmm1
    xorps xmm3, xmm3
    ucomiss xmm2, xmm3
    jbe .r1_zero
    divss xmm0, xmm2
    mulss xmm0, xmm0
    divss xmm1, xmm2
    mulss xmm1, xmm1
    addss xmm0, xmm1
    sqrtss xmm0, xmm0
    mulss xmm0, xmm2
    movss [rsp+M_R1], xmm0
    jmp .rotate

.r1_zero:
    xorps xmm0, xmm0
    movss [rsp+M_R1], xmm0
    jmp .breakdown

.rotate:
    movss xmm0, [rsp+M_C]
    movss [rsp+M_COLD], xmm0
    movss xmm0, [rsp+M_S]
    movss [rsp+M_SOLD], xmm0
    movss xmm0, [rsp+M_R1HAT]
    divss xmm0, [rsp+M_R1]
    movss [rsp+M_C], xmm0
    movss xmm0, [rsp+M_BETANEW]
    divss xmm0, [rsp+M_R1]
    movss [rsp+M_S], xmm0

    ; p_new = (w - r2*p_old - r3*p_oold)/r1, written over p_oold.
    xor r8d, r8d
    mov rdi, [rsp+M_POOLD]
    mov rsi, [rsp+M_W]
    mov r9, [rsp+M_P]
    mov r10, [rsp+M_POLD]
    movss xmm2, [rsp+M_R2]
    movss xmm3, [rsp+M_R3]
    movss xmm4, [rsp+M_R1]
.pcalc:
    cmp r8, [rsp+M_N]
    jae .pcalc_done
    movss xmm0, [rsi + r8*4]
    movss xmm1, [r9 + r8*4]
    mulss xmm1, xmm2
    subss xmm0, xmm1
    movss xmm1, [r10 + r8*4]
    mulss xmm1, xmm3
    subss xmm0, xmm1
    divss xmm0, xmm4
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .pcalc
.pcalc_done:
    ; x += beta_one*c*eta*p_new
    movss xmm2, [rsp+M_BETAONE]
    mulss xmm2, [rsp+M_C]
    mulss xmm2, [rsp+M_ETA]
    xor r8d, r8d
    mov rdi, [rsp+M_X]
    mov rsi, [rsp+M_POOLD]
.xupdate:
    cmp r8, [rsp+M_N]
    jae .xdone
    movss xmm0, [rsi + r8*4]
    mulss xmm0, xmm2
    addss xmm0, [rdi + r8*4]
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .xupdate
.xdone:
    ; residual estimate
    ; residual estimate
    movss xmm0, [rsp+M_S]
    mulss xmm0, xmm0
    movss xmm1, [rsp+M_RES2]
    mulss xmm1, xmm0
    movss [rsp+M_RES2], xmm1
    inc qword [rsp+M_ITER]
    ucomiss xmm1, [rsp+M_THRESH2]
    jbe .finish_initial
    movss xmm0, [rsp+M_S]
    movss xmm1, [rsp+M_ETA]
    xorps xmm2, xmm2
    subss xmm2, xmm0
    mulss xmm1, xmm2
    movss [rsp+M_ETA], xmm1
    movss xmm0, [rsp+M_BETANEW]
    ucomiss xmm0, [mres_zero]
    jbe .breakdown

    ; Rotate vector roles without copying.
    mov rax, [rsp+M_VOLD]
    mov rbx, [rsp+M_V]
    mov rcx, [rsp+M_SCRATCH]
    mov [rsp+M_VOLD], rbx
    mov [rsp+M_V], rcx
    mov [rsp+M_SCRATCH], rax
    mov rax, [rsp+M_W]
    mov rbx, [rsp+M_WNEW]
    mov [rsp+M_W], rbx
    mov [rsp+M_WNEW], rax
    mov rax, [rsp+M_POOLD]
    mov rbx, [rsp+M_POLD]
    mov rcx, [rsp+M_P]
    mov [rsp+M_POOLD], rbx
    mov [rsp+M_POLD], rcx
    mov [rsp+M_P], rax
    jmp .iter

.limit:
    mov eax, MINRES_EMAXITER
    jmp .finish_status
.breakdown:
    mov eax, MINRES_EBREAKDOWN
    jmp .finish_status
.breakdown_init:
    ; A zero preconditioned residual can only be accepted if the true
    ; residual already satisfies the target.
    movss xmm0, [rsp+M_RES2]
    ucomiss xmm0, [rsp+M_THRESH2]
    jbe .finish_initial
    mov eax, MINRES_EBREAKDOWN
    jmp .finish_status
.finish_initial:
    mov eax, MINRES_OK
.finish_status:
    ; Recompute the true residual from A*x in scratch.
    mov r15d, eax
    mov rdi, [rsp+M_MAT]
    mov rsi, [rsp+M_X]
    mov rdx, [rsp+M_SCRATCH]
    call spmv_csr_f32
    test eax, eax
    jnz .bad_pop
    xor r8d, r8d
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_B]
.final_sub:
    cmp r8, [rsp+M_N]
    jae .final_sub_done
    movss xmm0, [rsi + r8*4]
    subss xmm0, [rdi + r8*4]
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .final_sub
.final_sub_done:
    mov rdi, [rsp+M_SCRATCH]
    mov rsi, [rsp+M_SCRATCH]
    mov rcx, [rsp+M_N]
    call mres_dot
    movss [rsp+M_RES2], xmm0
    sqrtss xmm0, xmm0
    mov rdx, [rsp+M_PARAMS]
    movss [rdx + MINRES_RESIDUAL], xmm0
    mov rax, [rsp+M_ITER]
    mov [rdx + MINRES_ITERS], rax
    ; Accept the requested status only if the recomputed residual meets it.
    movss xmm0, [rsp+M_RES2]
    ucomiss xmm0, [rsp+M_THRESH2]
    jbe .status_ok
    cmp r15d, MINRES_OK
    jne .status_saved
    mov r15d, MINRES_EMAXITER
    mov rax, [rsp+M_ITER]
    cmp rax, [rsp+M_MAXIT]
    jb .status_break
    jmp .status_saved
.status_break:
    mov r15d, MINRES_EBREAKDOWN
    jmp .status_saved
.status_ok:
    mov r15d, MINRES_OK
.status_saved:
    mov eax, r15d
    jmp .out
.bad_pop:
    mov eax, MINRES_EINVAL
.out:
    add rsp, M_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, MINRES_EINVAL
    ret

; ---------------------------------------------------------------------------
; rdi=a, rsi=b, rcx=n -> xmm0 = a . b. Clobbers r8, xmm0, xmm1.
mres_dot:
    xorps xmm0, xmm0
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jae .ret
    movss xmm1, [rdi + r8*4]
    mulss xmm1, [rsi + r8*4]
    addss xmm0, xmm1
    inc r8
    jmp .loop
.ret:
    ret

; rdi=dst, rsi=src, rdx=diag(optional), rcx=n. z = M^-1 src.
mres_precond:
    xor r8d, r8d
    test rdx, rdx
    jz .copy
.divide:
    cmp r8, rcx
    jae .ret
    movss xmm0, [rsi + r8*4]
    divss xmm0, [rdx + r8*4]
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .divide
.copy:
    cmp r8, rcx
    jae .ret
    movss xmm0, [rsi + r8*4]
    movss [rdi + r8*4], xmm0
    inc r8
    jmp .copy
.ret:
    ret

; rdi=a, rsi=b, rcx=n, xmm0=scale: a/=scale, b/=scale.
mres_scale2:
    movaps xmm1, xmm0
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jae .ret
    movss xmm2, [rdi + r8*4]
    divss xmm2, xmm1
    movss [rdi + r8*4], xmm2
    movss xmm2, [rsi + r8*4]
    divss xmm2, xmm1
    movss [rsi + r8*4], xmm2
    inc r8
    jmp .loop
.ret:
    ret

; rdi=a, rsi=b, rcx=n: zero both vectors.
mres_zero2:
    xorps xmm0, xmm0
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jae .ret
    movss [rdi + r8*4], xmm0
    movss [rsi + r8*4], xmm0
    inc r8
    jmp .loop
.ret:
    ret

; rdi=a, rsi=b, rdx=c, rcx=n: zero three vectors.
mres_zero3:
    xorps xmm0, xmm0
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jae .ret
    movss [rdi + r8*4], xmm0
    movss [rsi + r8*4], xmm0
    movss [rdx + r8*4], xmm0
    inc r8
    jmp .loop
.ret:
    ret

section '.rodata' align 16
align 16
mres_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
mres_one: dd 1.0
mres_zero: dd 0.0
mres_max: dd 3.402823466e38

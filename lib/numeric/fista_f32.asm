; fista_f32 - fixed-step FISTA for smooth plus proximable objectives.
; See fista_f32.inc for the contract.

include 'fista_f32.inc'

format ELF64
use64

section '.text' executable

public fista_f32

; Jump to target when the f32 value in xmm reg is NaN or infinite.
macro f32_finite reg, target
{
    movd r8d, reg
    and r8d, 0x7F800000
    cmp r8d, 0x7F800000
    je target
}

; fista_f32(rdi=context)
fista_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov r12, rdi
    test r12, r12
    jz .bad

    mov rbp, [r12 + FISTA_N]
    test rbp, rbp
    jz .bad
    mov rax, [r12 + FISTA_MAXITER]
    test rax, rax
    jz .bad
    mov [rsp + 32], rax

    mov r13, [r12 + FISTA_SMOOTH]
    test r13, r13
    jz .bad
    mov r14, [r12 + FISTA_USER]
    mov r15, [r12 + FISTA_PROX]
    test r15, r15
    jz .bad
    mov rbx, [r12 + FISTA_PROXUSER]

    cmp qword [r12 + FISTA_X], 0
    je .bad
    cmp qword [r12 + FISTA_XPREV], 0
    je .bad
    cmp qword [r12 + FISTA_Y], 0
    je .bad
    cmp qword [r12 + FISTA_TMP], 0
    je .bad
    cmp qword [r12 + FISTA_GRAD], 0
    je .bad

    ; tol must be finite and non-negative.
    movss xmm0, [r12 + FISTA_TOL]
    f32_finite xmm0, .bad
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .bad
    movss [rsp + 8], xmm0

    ; L > 0 selects step = 1/L; L == 0 uses the caller's fixed step.
    movss xmm0, [r12 + FISTA_L]
    f32_finite xmm0, .bad
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .bad
    jne .have_l
    movss xmm0, [r12 + FISTA_STEP]
    f32_finite xmm0, .bad
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .bad
    jmp .step_ready
.have_l:
    movss xmm1, [fista_one]
    divss xmm1, xmm0
    movss xmm0, xmm1
.step_ready:
    movss [rsp + 0], xmm0

    mov qword [rsp + 40], 0
    movss xmm0, [fista_one]
    movss [rsp + 16], xmm0

    ; x_prev = y = x, rejecting a non-finite initial iterate.
    mov rax, [r12 + FISTA_X]
    mov rdx, [r12 + FISTA_Y]
    mov rsi, [r12 + FISTA_XPREV]
    xor ecx, ecx
.init_loop:
    cmp rcx, rbp
    jae .init_done
    movss xmm0, [rax + rcx*4]
    f32_finite xmm0, .nonfinite
    movss [rdx + rcx*4], xmm0
    movss [rsi + rcx*4], xmm0
    inc rcx
    jmp .init_loop
.init_done:

.loop:
    mov rax, [rsp + 40]
    cmp rax, [rsp + 32]
    jae .limit
    inc rax
    mov [rsp + 40], rax

    ; grad f(y) -> grad
    mov rdi, r14
    mov rsi, [r12 + FISTA_Y]
    mov rdx, [r12 + FISTA_GRAD]
    mov rcx, rbp
    call r13
    f32_finite xmm0, .nonfinite

    ; tmp = y - step*grad
    mov rax, [r12 + FISTA_Y]
    mov rdx, [r12 + FISTA_GRAD]
    mov rsi, [r12 + FISTA_TMP]
    movss xmm2, [rsp + 0]
    xor ecx, ecx
.tmp_loop:
    cmp rcx, rbp
    jae .tmp_done
    movss xmm0, [rax + rcx*4]
    movss xmm1, [rdx + rcx*4]
    f32_finite xmm1, .nonfinite
    mulss xmm1, xmm2
    subss xmm0, xmm1
    f32_finite xmm0, .nonfinite
    movss [rsi + rcx*4], xmm0
    inc rcx
    jmp .tmp_loop
.tmp_done:

    ; x = prox(tmp, step)
    mov rdi, rbx
    mov rsi, [r12 + FISTA_TMP]
    movss xmm0, [rsp + 0]
    mov rdx, [r12 + FISTA_X]
    mov rcx, rbp
    call r15
    test eax, eax
    jnz .proxfail

    ; t_next = (1 + sqrt(1 + 4*t^2)) / 2; coef = (t - 1) / t_next
    movss xmm0, [rsp + 16]
    movss xmm1, xmm0
    mulss xmm1, xmm0
    mulss xmm1, [fista_four]
    addss xmm1, [fista_one]
    sqrtss xmm1, xmm1
    addss xmm1, [fista_one]
    mulss xmm1, [fista_half]
    movss [rsp + 16], xmm1
    movss xmm2, xmm0
    subss xmm2, [fista_one]
    divss xmm2, xmm1
    movss [rsp + 24], xmm2

    ; y = x + coef*(x - x_prev); x_prev = x; track max |x - x_prev|.
    mov rax, [r12 + FISTA_X]
    mov rdx, [r12 + FISTA_XPREV]
    mov rsi, [r12 + FISTA_Y]
    xorps xmm3, xmm3
    xor ecx, ecx
.update_loop:
    cmp rcx, rbp
    jae .update_done
    movss xmm0, [rax + rcx*4]
    f32_finite xmm0, .nonfinite
    movss xmm1, [rdx + rcx*4]
    movss xmm4, xmm0
    subss xmm4, xmm1
    f32_finite xmm4, .nonfinite
    movaps xmm5, xmm4
    andps xmm5, [fista_abs_mask]
    maxss xmm3, xmm5
    mulss xmm4, [rsp + 24]
    addss xmm4, xmm0
    f32_finite xmm4, .nonfinite
    movss [rsi + rcx*4], xmm4
    movss [rdx + rcx*4], xmm0
    inc rcx
    jmp .update_loop
.update_done:
    ucomiss xmm3, [rsp + 8]
    jbe .converged
    jmp .loop

.converged:
    mov eax, FISTA_OK
    jmp .finish
.limit:
    mov eax, FISTA_EMAXITER
    jmp .finish
.proxfail:
    mov eax, FISTA_EPROX
    jmp .finish
.nonfinite:
    mov eax, FISTA_ENONFINITE
.finish:
    mov [r12 + FISTA_STATUS], eax
    mov rcx, [rsp + 40]
    mov [r12 + FISTA_ITERS], rcx
    jmp .out
.bad:
    mov eax, FISTA_EINVAL
    test r12, r12
    jz .out
    mov dword [r12 + FISTA_STATUS], FISTA_EINVAL
    mov qword [r12 + FISTA_ITERS], 0
    mov eax, FISTA_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
fista_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
fista_one:      dd 1.0
fista_four:     dd 4.0
fista_half:     dd 0.5

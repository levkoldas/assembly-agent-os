include 'lbfgs_f32.inc'

format ELF64
use64

section '.text' executable

public lbfgs_f32

; Stack locals.  Pointer-sized slots are qword-aligned.
L_X      = 0
L_G      = 8
L_FP     = 16
L_HS     = 24
L_HY     = 32
L_HRHO   = 40
L_WORK   = 48
L_D      = 56
L_XT     = 64
L_GT     = 72
L_ALPHA  = 80
L_HEAD   = 88
L_H      = 96
L_ITERS  = 104
L_F0     = 112
L_GTD    = 116
L_STEP   = 120
L_GAMMA  = 124
L_IDX    = 128
L_J      = 136
L_COUNT  = 144
L_TMP    = 152
L_FTRY   = 156
L_FRAME  = 168

; lbfgs_f32(rdi=context)
lbfgs_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME
    mov r12, rdi
    test r12, r12
    jz .null

    mov r15, [r12 + LB_N]
    test r15, r15
    jz .invalid
    cmp r15, LB_MAX_DIM
    jae .invalid
    mov rbx, [r12 + LB_M]
    test rbx, rbx
    jz .invalid
    cmp rbx, LB_MAX_DIM
    jae .invalid

    mov r13, [r12 + LB_FN]
    test r13, r13
    jz .invalid
    mov r14, [r12 + LB_FN_USER]

    mov rax, [r12 + LB_X]
    test rax, rax
    jz .invalid
    mov [rsp + L_X], rax
    mov rax, [r12 + LB_G]
    test rax, rax
    jz .invalid
    mov [rsp + L_G], rax
    mov rax, [r12 + LB_F]
    test rax, rax
    jz .invalid
    mov [rsp + L_FP], rax
    mov rax, [r12 + LB_HIST_S]
    test rax, rax
    jz .invalid
    mov [rsp + L_HS], rax
    mov rax, [r12 + LB_HIST_Y]
    test rax, rax
    jz .invalid
    mov [rsp + L_HY], rax
    mov rax, [r12 + LB_HIST_RHO]
    test rax, rax
    jz .invalid
    mov [rsp + L_HRHO], rax
    mov rax, [r12 + LB_WORK]
    test rax, rax
    jz .invalid
    mov [rsp + L_WORK], rax

    mov rax, [r12 + LB_MAX_ITER]
    test rax, rax
    jz .invalid

    movss xmm0, [r12 + LB_GTOL]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid

    movss xmm0, [r12 + LB_STEP0]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid

    mov qword [rsp + L_HEAD], 0
    mov qword [rsp + L_H], 0
    mov qword [rsp + L_ITERS], 0

    ; work split: d, x_try, g_try, alpha
    mov rax, [rsp + L_WORK]
    mov [rsp + L_D], rax
    mov rcx, r15
    shl rcx, 2
    add rax, rcx
    mov [rsp + L_XT], rax
    add rax, rcx
    mov [rsp + L_GT], rax
    add rax, rcx
    mov [rsp + L_ALPHA], rax

    ; initial objective and gradient
    mov rdi, r14
    mov rsi, [rsp + L_X]
    mov rdx, [rsp + L_G]
    mov rcx, r15
    call r13
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .nonfinite
    movss [rsp + L_F0], xmm0
    mov rax, [rsp + L_FP]
    movss [rax], xmm0
    mov rdi, [rsp + L_G]
    mov rcx, r15
    call lbfgs_finite_vec
    test eax, eax
    jnz .nonfinite

.loop:
    ; infinity-norm stopping test
    mov rdi, [rsp + L_G]
    mov rcx, r15
    call lbfgs_norm_inf
    movss xmm1, [r12 + LB_GTOL]
    ucomiss xmm0, xmm1
    jbe .converged

    ; q = g
    mov rdi, [rsp + L_D]
    mov rsi, [rsp + L_G]
    mov rcx, r15
    call lbfgs_copy

    ; H0 scaling from the newest pair
    movss xmm0, [lbfgs_one]
    movss [rsp + L_GAMMA], xmm0
    mov rax, [rsp + L_H]
    test rax, rax
    jz .gamma_done
    mov rdx, [rsp + L_HEAD]
    add rdx, rbx
    dec rdx
    cmp rdx, rbx
    jb .gamma_idx
    sub rdx, rbx
.gamma_idx:
    mov [rsp + L_IDX], rdx
    mov rcx, [rsp + L_HS]
    mov rdi, [rcx + rdx*8]
    mov rcx, [rsp + L_HY]
    mov rsi, [rcx + rdx*8]
    mov rcx, r15
    call lbfgs_dot
    movss [rsp + L_TMP], xmm0
    mov rdx, [rsp + L_IDX]
    mov rcx, [rsp + L_HY]
    mov rdi, [rcx + rdx*8]
    mov rsi, rdi
    mov rcx, r15
    call lbfgs_dot
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .gamma_done
    movss xmm1, [rsp + L_TMP]
    divss xmm1, xmm0
    movss [rsp + L_GAMMA], xmm1
.gamma_done:

    ; first recursion: newest to oldest
    mov qword [rsp + L_J], 1
.alpha_loop:
    mov rax, [rsp + L_J]
    cmp rax, [rsp + L_H]
    ja .alpha_done
    mov rdx, [rsp + L_HEAD]
    add rdx, rbx
    sub rdx, rax
    cmp rdx, rbx
    jb .alpha_idx
    sub rdx, rbx
.alpha_idx:
    mov [rsp + L_IDX], rdx
    mov rcx, [rsp + L_HS]
    mov rdi, [rcx + rdx*8]
    mov rsi, [rsp + L_D]
    mov rcx, r15
    call lbfgs_dot
    mov rdx, [rsp + L_IDX]
    mov rcx, [rsp + L_HRHO]
    movss xmm1, [rcx + rdx*4]
    mulss xmm0, xmm1
    mov rcx, [rsp + L_ALPHA]
    movss [rcx + rdx*4], xmm0
    mov rcx, [rsp + L_HY]
    mov rsi, [rcx + rdx*8]
    mov rcx, [rsp + L_ALPHA]
    movss xmm2, [rcx + rdx*4]
    mov rdi, [rsp + L_D]
    mov rcx, r15
.axpy_loop:
    movss xmm0, [rsi]
    mulss xmm0, xmm2
    movss xmm1, [rdi]
    subss xmm1, xmm0
    movss [rdi], xmm1
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .axpy_loop
    inc qword [rsp + L_J]
    jmp .alpha_loop
.alpha_done:

    ; q *= gamma
    cmp qword [rsp + L_H], 0
    je .scaled
    movss xmm2, [rsp + L_GAMMA]
    mov rdi, [rsp + L_D]
    mov rcx, r15
.scale_loop:
    movss xmm0, [rdi]
    mulss xmm0, xmm2
    movss [rdi], xmm0
    add rdi, 4
    dec rcx
    jnz .scale_loop
.scaled:

    ; second recursion: oldest to newest
    mov qword [rsp + L_J], 0
.beta_loop:
    mov rax, [rsp + L_J]
    cmp rax, [rsp + L_H]
    jae .beta_done
    mov rdx, [rsp + L_HEAD]
    add rdx, rbx
    sub rdx, [rsp + L_H]
    add rdx, rax
    cmp rdx, rbx
    jb .beta_idx
    sub rdx, rbx
.beta_idx:
    mov [rsp + L_IDX], rdx
    mov rcx, [rsp + L_HY]
    mov rdi, [rcx + rdx*8]
    mov rsi, [rsp + L_D]
    mov rcx, r15
    call lbfgs_dot
    mov rdx, [rsp + L_IDX]
    mov rcx, [rsp + L_HRHO]
    movss xmm1, [rcx + rdx*4]
    mulss xmm0, xmm1
    mov rcx, [rsp + L_ALPHA]
    movss xmm2, [rcx + rdx*4]
    subss xmm2, xmm0
    mov rcx, [rsp + L_HS]
    mov rsi, [rcx + rdx*8]
    mov rdi, [rsp + L_D]
    mov rcx, r15
.baxpy_loop:
    movss xmm0, [rsi]
    mulss xmm0, xmm2
    movss xmm1, [rdi]
    addss xmm1, xmm0
    movss [rdi], xmm1
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .baxpy_loop
    inc qword [rsp + L_J]
    jmp .beta_loop
.beta_done:

    ; d = -d
    mov rdi, [rsp + L_D]
    mov rcx, r15
.neg_loop:
    mov eax, [rdi]
    xor eax, 0x80000000
    mov [rdi], eax
    add rdi, 4
    dec rcx
    jnz .neg_loop

    ; g.d must be negative and d must be finite
    mov rdi, [rsp + L_G]
    mov rsi, [rsp + L_D]
    mov rcx, r15
    call lbfgs_dot
    movss [rsp + L_GTD], xmm0
    mov rdi, [rsp + L_D]
    mov rcx, r15
    call lbfgs_finite_vec
    test eax, eax
    jnz .reset_dir
    movss xmm0, [rsp + L_GTD]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jp .reset_dir
    jb .dir_ok

.reset_dir:
    mov qword [rsp + L_H], 0
    mov qword [rsp + L_HEAD], 0
    mov rdi, [rsp + L_D]
    mov rsi, [rsp + L_G]
    mov rcx, r15
    call lbfgs_copy
    mov rdi, [rsp + L_D]
    mov rcx, r15
.neg2_loop:
    mov eax, [rdi]
    xor eax, 0x80000000
    mov [rdi], eax
    add rdi, 4
    dec rcx
    jnz .neg2_loop
    mov rdi, [rsp + L_G]
    mov rsi, [rsp + L_D]
    mov rcx, r15
    call lbfgs_dot
    movss [rsp + L_GTD], xmm0

.dir_ok:
    ; Armijo backtracking
    movss xmm0, [r12 + LB_STEP0]
    movss [rsp + L_STEP], xmm0
    mov qword [rsp + L_COUNT], LB_LS_MAX
.trial:
    movss xmm2, [rsp + L_STEP]
    mov rdi, [rsp + L_XT]
    mov rsi, [rsp + L_X]
    mov rdx, [rsp + L_D]
    mov rcx, r15
.trial_loop:
    movss xmm0, [rsi]
    movss xmm1, [rdx]
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [rdi], xmm0
    add rsi, 4
    add rdx, 4
    add rdi, 4
    dec rcx
    jnz .trial_loop

    mov rdi, r14
    mov rsi, [rsp + L_XT]
    mov rdx, [rsp + L_GT]
    mov rcx, r15
    call r13
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .nonfinite
    movss [rsp + L_FTRY], xmm0
    mov rdi, [rsp + L_GT]
    mov rcx, r15
    call lbfgs_finite_vec
    test eax, eax
    jnz .nonfinite

    ; f_try <= f0 + c1 * step * g.d
    movss xmm1, [rsp + L_STEP]
    mulss xmm1, [rsp + L_GTD]
    mulss xmm1, [lbfgs_c1]
    addss xmm1, [rsp + L_F0]
    movss xmm0, [rsp + L_FTRY]
    ucomiss xmm0, xmm1
    jbe .accept

    dec qword [rsp + L_COUNT]
    js .lsfail
    movss xmm2, [rsp + L_STEP]
    mulss xmm2, [lbfgs_half]
    movss [rsp + L_STEP], xmm2
    jmp .trial

.accept:
    ; Compute s.y before touching the ring: when the history is full, head
    ; holds the oldest live pair, which must survive a rejected pair.
    mov rdx, [rsp + L_XT]
    mov r8, [rsp + L_X]
    mov r9, [rsp + L_GT]
    mov r10, [rsp + L_G]
    mov rcx, r15
    xorps xmm0, xmm0
.sy_loop:
    movss xmm1, [rdx]
    subss xmm1, [r8]
    movss xmm2, [r9]
    subss xmm2, [r10]
    mulss xmm1, xmm2
    addss xmm0, xmm1
    add rdx, 4
    add r8, 4
    add r9, 4
    add r10, 4
    dec rcx
    jnz .sy_loop
    movss [rsp + L_TMP], xmm0
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .no_pair

    ; store s and y in the slot at head, then advance the ring
    mov rax, [rsp + L_HEAD]
    mov rcx, [rsp + L_HS]
    mov rdi, [rcx + rax*8]
    mov rcx, [rsp + L_HY]
    mov rsi, [rcx + rax*8]
    mov rdx, [rsp + L_XT]
    mov r8, [rsp + L_X]
    mov rcx, r15
.s_loop:
    movss xmm0, [rdx]
    subss xmm0, [r8]
    movss [rdi], xmm0
    add rdx, 4
    add r8, 4
    add rdi, 4
    dec rcx
    jnz .s_loop

    mov rdx, [rsp + L_GT]
    mov r8, [rsp + L_G]
    mov rcx, r15
.y_loop:
    movss xmm0, [rdx]
    subss xmm0, [r8]
    movss [rsi], xmm0
    add rdx, 4
    add r8, 4
    add rsi, 4
    dec rcx
    jnz .y_loop

    movss xmm1, [lbfgs_one]
    divss xmm1, [rsp + L_TMP]
    mov rax, [rsp + L_HEAD]
    mov rcx, [rsp + L_HRHO]
    movss [rcx + rax*4], xmm1
    inc rax
    cmp rax, rbx
    jb .head_ready
    xor eax, eax
.head_ready:
    mov [rsp + L_HEAD], rax
    mov rax, [rsp + L_H]
    cmp rax, rbx
    jae .no_pair
    inc rax
    mov [rsp + L_H], rax
.no_pair:

    ; commit the accepted point
    mov rdi, [rsp + L_X]
    mov rsi, [rsp + L_XT]
    mov rcx, r15
    call lbfgs_copy
    mov rdi, [rsp + L_G]
    mov rsi, [rsp + L_GT]
    mov rcx, r15
    call lbfgs_copy
    movss xmm0, [rsp + L_FTRY]
    movss [rsp + L_F0], xmm0
    mov rax, [rsp + L_FP]
    movss [rax], xmm0

    inc qword [rsp + L_ITERS]
    mov rax, [rsp + L_ITERS]
    cmp rax, [r12 + LB_MAX_ITER]
    jb .loop

    ; last permitted iteration: report convergence if it was reached
    mov rdi, [rsp + L_G]
    mov rcx, r15
    call lbfgs_norm_inf
    movss xmm1, [r12 + LB_GTOL]
    ucomiss xmm0, xmm1
    jbe .converged
    mov eax, LB_EITMAX
    jmp .finish

.converged:
    xor eax, eax
    jmp .finish
.lsfail:
    mov eax, LB_ELSFALL
    jmp .finish
.nonfinite:
    mov eax, LB_ENONFINITE
.finish:
    mov [r12 + LB_STATUS], eax
    mov rcx, [rsp + L_ITERS]
    mov [r12 + LB_ITERS], ecx
    jmp .out
.invalid:
    mov eax, LB_EINVAL
    mov dword [r12 + LB_STATUS], LB_EINVAL
    mov dword [r12 + LB_ITERS], 0
    jmp .out
.null:
    mov eax, LB_EINVAL
.out:
    add rsp, L_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- helpers
; lbfgs_dot(rdi=a, rsi=b, rcx=n) -> xmm0 = a.b
lbfgs_dot:
    xorps xmm0, xmm0
    test rcx, rcx
    jz .done
.loop:
    movss xmm1, [rdi]
    mulss xmm1, [rsi]
    addss xmm0, xmm1
    add rdi, 4
    add rsi, 4
    dec rcx
    jnz .loop
.done:
    ret

; lbfgs_norm_inf(rdi=a, rcx=n) -> xmm0 = max|a[i]|
lbfgs_norm_inf:
    xorps xmm0, xmm0
    test rcx, rcx
    jz .done
.loop:
    movss xmm1, [rdi]
    andps xmm1, [lbfgs_abs_mask]
    maxss xmm0, xmm1
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

; lbfgs_finite_vec(rdi=a, rcx=n) -> eax = 1 if any NaN/Inf, else 0
lbfgs_finite_vec:
    xor eax, eax
    test rcx, rcx
    jz .done
.loop:
    mov edx, [rdi]
    and edx, 0x7FFFFFFF
    cmp edx, 0x7F800000
    jae .bad
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret
.bad:
    mov eax, 1
    ret

; lbfgs_copy(rdi=dst, rsi=src, rcx=n)
lbfgs_copy:
    test rcx, rcx
    jz .done
.loop:
    mov eax, [rsi]
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

section '.rodata' align 16
lbfgs_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
lbfgs_one:      dd 1.0
lbfgs_half:     dd 0.5
lbfgs_c1:       dd 1.0e-4

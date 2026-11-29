include 'sqrtm_f64.inc'

format ELF64
use64

section '.text' executable

public sqrtm_f64_work_bytes
public sqrtm_f64

; sqrtm_f64_work_bytes(rdi=n) -> RAX bytes or 0.
sqrtm_f64_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shr rax, 32
    jnz .bad
    mov rax, rdi
    mul rdi
    test rdx, rdx
    jnz .bad
    mov ecx, 32
    mul rcx
    test rdx, rdx
    jnz .bad
    add rax, SQRTM_F64_HDR
    jc .bad
    mov rdx, rdi
    shl rdx, 3
    add rax, rdx
    jc .bad
    mov rdx, rdi
    shl rdx, 2
    add rdx, 7
    and rdx, -8
    add rax, rdx
    jc .bad
    add rax, rdx
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; Local stack slots of sqrtm_f64.
SM_Y     = 0
SM_Z     = 8
SM_LUY   = 16
SM_LUZ   = 24
SM_X     = 32
SM_PY    = 40
SM_PZ    = 48
SM_MAX   = 56
SM_N2    = 64
SM_MATB  = 72
SM_ANORM = 80
SM_RES2  = 88
SM_FRAME = 168

; sqrtm_f64(rdi=a, rsi=n, rdx=out, rcx=work)
sqrtm_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SM_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    mov rax, r13
    shr rax, 32
    jnz .bad
    mov rax, r13
    imul rax, r13
    mov [rsp + SM_N2], rax
    mov edx, 8
    mul rdx
    test rdx, rdx
    jnz .bad
    mov rcx, rax
    mov rax, r13
    shl rax, 3
    mov [rsp + SM_MATB], rax

    ; Partition the work block.
    lea rbx, [r15 + SQRTM_F64_HDR]
    mov [rsp + SM_Y], rbx
    mov rax, rbx
    add rax, rcx
    mov [rsp + SM_Z], rax
    mov rdx, rax
    add rdx, rcx
    mov [rsp + SM_LUY], rdx
    mov rsi, rdx
    add rsi, rcx
    mov [rsp + SM_LUZ], rsi
    mov rdi, rsi
    add rdi, rcx
    mov [rsp + SM_X], rdi
    lea rdi, [rdi + r13*8]
    add rdi, 7
    and rdi, -8
    mov [rsp + SM_PY], rdi
    mov rax, r13
    shl rax, 2
    add rax, 7
    and rax, -8
    add rdi, rax
    mov [rsp + SM_PZ], rdi

    mov rax, [r15 + SQRTM_F64_MAXITER]
    test rax, rax
    jz .bad
    mov [rsp + SM_MAX], rax
    mov qword [r15 + SQRTM_F64_ITERS], 0
    mov qword [r15 + SQRTM_F64_RESID], 0
    mov qword [r15 + 24], 0
    xor ebx, ebx

    ; Input must be finite before any arithmetic.
    mov rdi, r12
    mov rsi, r13
    call sq_finite
    test eax, eax
    jz .nonfinite

    ; Y = a, Z = I.
    cld
    mov rsi, r12
    mov rdi, [rsp + SM_Y]
    mov rcx, [rsp + SM_N2]
    rep movsq
    mov rdi, [rsp + SM_Z]
    mov rcx, [rsp + SM_N2]
    xor eax, eax
    rep stosq
    mov rdi, [rsp + SM_Z]
    mov rax, r13
    inc rax
    shl rax, 3
    xor ebp, ebp
.diag:
    cmp rbp, r13
    jae .diag_done
    movsd xmm0, [sq_one]
    movsd [rdi], xmm0
    add rdi, rax
    inc rbp
    jmp .diag
.diag_done:
    mov rdi, r12
    mov rsi, r13
    call sq_norm_inf
    ucomisd xmm0, xmm0
    jp .nonfinite
    ucomisd xmm0, [sq_inf]
    jae .nonfinite
    movsd [rsp + SM_ANORM], xmm0

.loop:
    cmp rbx, [rsp + SM_MAX]
    jae .nocov
    ; Both inverses need live factors, so factor Y and Z first.
    mov rdi, [rsp + SM_Y]
    mov rsi, [rsp + SM_LUY]
    mov rdx, [rsp + SM_PY]
    mov rcx, r13
    call sq_lu_factor
    test eax, eax
    jz .luy_ok
    cmp eax, 1
    je .singular
    jmp .nonfinite
.luy_ok:
    mov rdi, [rsp + SM_LUY]
    mov rsi, r13
    call sq_finite
    test eax, eax
    jz .nonfinite
    mov rdi, [rsp + SM_Z]
    mov rsi, [rsp + SM_LUZ]
    mov rdx, [rsp + SM_PZ]
    mov rcx, r13
    call sq_lu_factor
    test eax, eax
    jz .luz_ok
    cmp eax, 1
    je .singular
    jmp .nonfinite
.luz_ok:
    mov rdi, [rsp + SM_LUZ]
    mov rsi, r13
    call sq_finite
    test eax, eax
    jz .nonfinite

    mov qword [rsp + SM_RES2], 0
    xor ebp, ebp
; Y <- (Y + Z^-1)/2, tracking ||Y - Z^-1||_inf.
.upd_y:
    cmp rbp, r13
    jae .upd_y_done
    mov rdi, [rsp + SM_LUZ]
    mov rsi, [rsp + SM_PZ]
    mov rdx, [rsp + SM_X]
    mov rcx, r13
    mov r8, rbp
    call sq_lu_solve_col
    mov rdi, [rsp + SM_Y]
    mov rax, rbp
    shl rax, 3
    add rdi, rax
    mov rsi, [rsp + SM_X]
    mov rdx, [rsp + SM_MATB]
    xor r9d, r9d
    xorpd xmm4, xmm4
.upd_y_row:
    cmp r9, r13
    jae .upd_y_col_done
    movsd xmm0, [rdi]
    movsd xmm1, [rsi + r9*8]
    movapd xmm2, xmm0
    subsd xmm2, xmm1
    andpd xmm2, [sq_abs_mask]
    maxsd xmm4, xmm2
    addsd xmm1, xmm0
    mulsd xmm1, [sq_half]
    movsd [rdi], xmm1
    add rdi, rdx
    inc r9
    jmp .upd_y_row
.upd_y_col_done:
    movsd xmm5, [rsp + SM_RES2]
    maxsd xmm5, xmm4
    movsd [rsp + SM_RES2], xmm5
    inc rbp
    jmp .upd_y
.upd_y_done:

    xor ebp, ebp
; Z <- (Z + Y^-1)/2.
.upd_z:
    cmp rbp, r13
    jae .upd_z_done
    mov rdi, [rsp + SM_LUY]
    mov rsi, [rsp + SM_PY]
    mov rdx, [rsp + SM_X]
    mov rcx, r13
    mov r8, rbp
    call sq_lu_solve_col
    mov rdi, [rsp + SM_Z]
    mov rax, rbp
    shl rax, 3
    add rdi, rax
    mov rsi, [rsp + SM_X]
    mov rdx, [rsp + SM_MATB]
    xor r9d, r9d
.upd_z_row:
    cmp r9, r13
    jae .upd_z_col_done
    movsd xmm0, [rdi]
    movsd xmm1, [rsi + r9*8]
    addsd xmm1, xmm0
    mulsd xmm1, [sq_half]
    movsd [rdi], xmm1
    add rdi, rdx
    inc r9
    jmp .upd_z_row
.upd_z_col_done:
    inc rbp
    jmp .upd_z
.upd_z_done:

    mov rdi, [rsp + SM_Y]
    mov rsi, r13
    call sq_finite
    test eax, eax
    jz .nonfinite
    mov rdi, [rsp + SM_Z]
    mov rsi, r13
    call sq_finite
    test eax, eax
    jz .nonfinite

    ; res1 = ||Y^2 - a||_inf / (1 + ||a||_inf).
    mov rdi, [rsp + SM_Y]
    mov rsi, r12
    mov rcx, r13
    call sq_resid
    ucomisd xmm0, xmm0
    jp .nonfinite
    movapd xmm1, xmm0
    andpd xmm1, [sq_abs_mask]
    ucomisd xmm1, [sq_inf]
    jae .nonfinite
    movsd xmm1, [rsp + SM_ANORM]
    addsd xmm1, [sq_one]
    divsd xmm0, xmm1
    inc rbx
    mov [r15 + SQRTM_F64_ITERS], rbx
    movsd [r15 + SQRTM_F64_RESID], xmm0
    ucomisd xmm0, [sq_tol]
    jbe .success
    movsd xmm2, [rsp + SM_RES2]
    ucomisd xmm2, [sq_tol]
    jbe .success
    jmp .loop

.success:
    cld
    mov rsi, [rsp + SM_Y]
    mov rdi, r14
    mov rcx, [rsp + SM_N2]
    rep movsq
    xor eax, eax
    jmp .out
.singular:
.nocov:
    mov [r15 + SQRTM_F64_ITERS], rbx
    mov eax, SQRTM_F64_ENOCONV
    jmp .out
.nonfinite:
    mov [r15 + SQRTM_F64_ITERS], rbx
    mov eax, SQRTM_F64_ENONFIN
    jmp .out
.bad:
    mov eax, SQRTM_F64_EINVAL
.out:
    add rsp, SM_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; sq_lu_factor(rdi=a, rsi=lu, rdx=piv, rcx=n) -> eax 0 ok, 1 singular,
; 2 non-finite pivot. Copies a to lu, then performs partial-pivoting LU in
; place. piv[k] is the row swapped into k. Preserves rbx/rbp/r12-r15.
sq_lu_factor:
    push rbx
    push rbp
    xor r8, r8
.copy_row:
    cmp r8, rcx
    jae .copied
    mov rax, r8
    imul rax, rcx
    shl rax, 3
    lea r9, [rdi + rax]
    lea r10, [rsi + rax]
    xor r11, r11
.copy_col:
    cmp r11, rcx
    jae .copy_next
    movsd xmm0, [r9 + r11*8]
    movsd [r10 + r11*8], xmm0
    inc r11
    jmp .copy_col
.copy_next:
    inc r8
    jmp .copy_row
.copied:
    mov rbx, rcx
    shl rbx, 3
    xor r8, r8
.k_loop:
    cmp r8, rcx
    jae .ok
    mov r9, r8
    mov rax, r8
    imul rax, rcx
    shl rax, 3
    lea r10, [rsi + rax]
    movsd xmm1, [r10 + r8*8]
    andpd xmm1, [sq_abs_mask]
    mov r11, r8
    inc r11
    add r10, rbx
.pivot:
    cmp r11, rcx
    jae .pivot_done
    movsd xmm0, [r10 + r8*8]
    andpd xmm0, [sq_abs_mask]
    ucomisd xmm0, xmm1
    jbe .pivot_next
    movapd xmm1, xmm0
    mov r9, r11
.pivot_next:
    add r10, rbx
    inc r11
    jmp .pivot
.pivot_done:
    xorpd xmm0, xmm0
    ucomisd xmm1, xmm0
    jp .nonfinite
    je .singular
    cmp r9, r8
    je .no_swap
    mov rax, r8
    imul rax, rcx
    shl rax, 3
    lea r10, [rsi + rax]
    mov rax, r9
    imul rax, rcx
    shl rax, 3
    lea r11, [rsi + rax]
    xor rax, rax
.swap:
    cmp rax, rcx
    jae .no_swap
    movsd xmm0, [r10 + rax*8]
    movsd xmm1, [r11 + rax*8]
    movsd [r10 + rax*8], xmm1
    movsd [r11 + rax*8], xmm0
    inc rax
    jmp .swap
.no_swap:
    mov [rdx + r8*4], r9d
    mov rax, r8
    imul rax, rcx
    shl rax, 3
    lea rbp, [rsi + rax]
    movsd xmm1, [rbp + r8*8]
    mov r11, r8
    inc r11
    lea r10, [rbp + rbx]
.elim_row:
    cmp r11, rcx
    jae .next_k
    movsd xmm0, [r10 + r8*8]
    divsd xmm0, xmm1
    movsd [r10 + r8*8], xmm0
    mov rax, r8
    inc rax
.elim_col:
    cmp rax, rcx
    jae .elim_next
    movsd xmm2, [r10 + rax*8]
    movsd xmm3, [rbp + rax*8]
    mulsd xmm3, xmm0
    subsd xmm2, xmm3
    movsd [r10 + rax*8], xmm2
    inc rax
    jmp .elim_col
.elim_next:
    add r10, rbx
    inc r11
    jmp .elim_row
.next_k:
    inc r8
    jmp .k_loop
.ok:
    xor eax, eax
    pop rbp
    pop rbx
    ret
.singular:
    mov eax, 1
    pop rbp
    pop rbx
    ret
.nonfinite:
    mov eax, 2
    pop rbp
    pop rbx
    ret

; sq_lu_solve_col(rdi=lu, rsi=piv, rdx=x, rcx=n, r8=j) -> x = A^-1 e_j.
; Applies the recorded row swaps to e_j, then forward/back substitutes.
; Preserves rbx/rbp/r12-r15.
sq_lu_solve_col:
    push rbx
    mov rbx, rcx
    shl rbx, 3
    xor r10, r10
.zero:
    cmp r10, rcx
    jae .set_j
    xor eax, eax
    mov [rdx + r10*8], rax
    inc r10
    jmp .zero
.set_j:
    movsd xmm0, [sq_one]
    movsd [rdx + r8*8], xmm0
    xor r10, r10
.swaps:
    cmp r10, rcx
    jae .fwd
    mov eax, [rsi + r10*4]
    movsd xmm0, [rdx + r10*8]
    movsd xmm1, [rdx + rax*8]
    movsd [rdx + r10*8], xmm1
    movsd [rdx + rax*8], xmm0
    inc r10
    jmp .swaps
.fwd:
    mov r9, rdi
    xor r10, r10
.fwd_loop:
    cmp r10, rcx
    jae .fwd_done
    movsd xmm0, [rdx + r10*8]
    xor r11, r11
.fwd_k:
    cmp r11, r10
    jae .fwd_store
    movsd xmm1, [r9 + r11*8]
    mulsd xmm1, [rdx + r11*8]
    subsd xmm0, xmm1
    inc r11
    jmp .fwd_k
.fwd_store:
    movsd [rdx + r10*8], xmm0
    add r9, rbx
    inc r10
    jmp .fwd_loop
.fwd_done:
    mov rax, rcx
    dec rax
    imul rax, rbx
    lea r9, [rdi + rax]
    mov r10, rcx
    dec r10
.bwd_loop:
    movsd xmm0, [rdx + r10*8]
    lea r11, [r10 + 1]
.bwd_k:
    cmp r11, rcx
    jae .bwd_div
    movsd xmm1, [r9 + r11*8]
    mulsd xmm1, [rdx + r11*8]
    subsd xmm0, xmm1
    inc r11
    jmp .bwd_k
.bwd_div:
    movsd xmm1, [r9 + r10*8]
    divsd xmm0, xmm1
    movsd [rdx + r10*8], xmm0
    sub r9, rbx
    dec r10
    jns .bwd_loop
    pop rbx
    ret

; sq_norm_inf(rdi=m, rsi=n) -> xmm0 = max_i sum_j |m[i][j]|.
sq_norm_inf:
    mov r8, rsi
    shl r8, 3
    mov r9, rdi
    xor r10, r10
    xorpd xmm0, xmm0
.n_row:
    cmp r10, rsi
    jae .n_done
    xorpd xmm1, xmm1
    xor r11, r11
.n_col:
    cmp r11, rsi
    jae .n_row_done
    movsd xmm2, [r9 + r11*8]
    andpd xmm2, [sq_abs_mask]
    addsd xmm1, xmm2
    inc r11
    jmp .n_col
.n_row_done:
    maxsd xmm0, xmm1
    add r9, r8
    inc r10
    jmp .n_row
.n_done:
    ret

; sq_finite(rdi=m, rsi=n) -> eax 1 if every entry is finite, else 0.
sq_finite:
    mov rax, rsi
    imul rax, rsi
    mov rcx, rax
    mov r8, rdi
.f_loop:
    test rcx, rcx
    jz .f_ok
    movsd xmm0, [r8]
    ucomisd xmm0, xmm0
    jp .f_bad
    andpd xmm0, [sq_abs_mask]
    ucomisd xmm0, [sq_inf]
    jae .f_bad
    add r8, 8
    dec rcx
    jmp .f_loop
.f_ok:
    mov eax, 1
    ret
.f_bad:
    xor eax, eax
    ret

; sq_resid(rdi=y, rsi=a, rcx=n) -> xmm0 = ||y*y - a||_inf.
; y and a are row-major n*n; y is not modified.
sq_resid:
    mov rdx, rcx
    shl rdx, 3
    mov r8, rdi
    xor r9d, r9d
    xorpd xmm0, xmm0
.r_row:
    cmp r9, rcx
    jae .r_done
    xorpd xmm3, xmm3
    xor r10, r10
.r_col:
    cmp r10, rcx
    jae .r_row_done
    xorpd xmm1, xmm1
    lea r11, [rdi + r10*8]
    xor rax, rax
.r_k:
    cmp rax, rcx
    jae .r_k_done
    movsd xmm2, [r8 + rax*8]
    mulsd xmm2, [r11]
    addsd xmm1, xmm2
    add r11, rdx
    inc rax
    jmp .r_k
.r_k_done:
    mov rax, r9
    imul rax, rdx
    add rax, rsi
    movsd xmm2, [rax + r10*8]
    subsd xmm1, xmm2
    andpd xmm1, [sq_abs_mask]
    addsd xmm3, xmm1
    inc r10
    jmp .r_col
.r_row_done:
    maxsd xmm0, xmm3
    add r8, rdx
    inc r9
    jmp .r_row
.r_done:
    ret

section '.rodata' align 16
sq_abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
sq_half:     dq 0.5
sq_one:      dq 1.0
sq_inf:      dq 0x7FF0000000000000
sq_tol:      dq SQRTM_F64_TOL

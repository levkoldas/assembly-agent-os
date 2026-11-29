; cqrrt_f64.asm - CQRRTO-style Q-less randomized QR with a triangular
; preconditioner for dense real f64 matrices.

format ELF64
use64

include 'cqrrt_f64.inc'

public cqrrt_f64_work_bytes
public cqrrt_f64

section '.text' executable

; cqrrt_f64_work_bytes(rdi=m, rsi=n) -> rax bytes, 0 if invalid.
cqrrt_f64_work_bytes:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    jb .bad
    mov rax, rdi
    shr rax, 32
    jnz .bad
    mov rax, rsi
    shr rax, 32
    jnz .bad
    ; 32*n*n
    mov rax, rsi
    mul rsi
    test rdx, rdx
    jnz .bad
    mov rcx, 32
    mul rcx
    test rdx, rdx
    jnz .bad
    mov r8, rax
    ; 8*m*n
    mov rax, rdi
    mul rsi
    test rdx, rdx
    jnz .bad
    shl rax, 3
    jc .bad
    add rax, r8
    jc .bad
    add rax, CQRRT_F64_HDR
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; cqrrt_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=out_T, r9=out_diag,
;           [rsp+8]=sketch_seed, [rsp+16]=work, [rsp+24]=work_bytes,
;           [rsp+32]=probe_count)
;
; Main-frame locals.
L_A        = 0
L_OUTT     = 8
L_OUTD     = 16
L_WORK     = 24
L_WORKB    = 32
L_P        = 40
L_D        = 48
L_NN       = 56
L_MN       = 64
L_Y        = 72
L_R1       = 80
L_Z        = 88
L_G        = 96
L_RC       = 104
L_C        = 112
L_ROWSTR   = 120
L_NSTR     = 128
L_SEED     = 136
L_MAXCOL   = 144
L_MINPIV   = 152
L_ANORM2   = 160
L_RESID    = 168
L_ORTH     = 176
L_COND     = 184
L_SCALE    = 192
L_INVSCALE = 200
L_ANORM    = 208
L_FRAME    = 216

cqrrt_f64:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME

    mov r12, rdi                    ; a
    mov r13, rdx                    ; m
    mov r14, rcx                    ; n
    mov r15, rsi                    ; lda (elements)
    mov rbx, r8                     ; out_T
    mov [rsp + L_OUTD], r9
    mov rax, [rbp + 16]             ; sketch_seed
    mov [rsp + L_SEED], rax
    mov rax, [rbp + 24]             ; work
    mov [rsp + L_WORK], rax
    mov rax, [rbp + 32]             ; work_bytes
    mov [rsp + L_WORKB], rax
    mov rax, [rbp + 40]             ; probe_count
    mov [rsp + L_P], rax

    ; --- validate pointers and dimensions ---
    test r12, r12
    jz .e1
    test rbx, rbx
    jz .e1
    mov rax, [rsp + L_OUTD]
    test rax, rax
    jz .e1
    mov rax, [rsp + L_WORK]
    test rax, rax
    jz .e1
    test r13, r13
    jz .e1
    test r14, r14
    jz .e1
    cmp r13, r14
    jb .e1
    cmp r15, r14
    jb .e1
    mov rax, r13
    shr rax, 32
    jnz .e1
    mov rax, r14
    shr rax, 32
    jnz .e1
    mov rax, r15
    shr rax, 61
    jnz .e1
    mov rax, [rsp + L_P]
    test rax, rax
    jz .e1
    cmp rax, r14
    ja .e1

    ; Base addresses must be pairwise distinct.
    mov rax, [rsp + L_OUTD]
    cmp r12, rbx
    je .e1
    cmp r12, rax
    je .e1
    cmp r12, [rsp + L_WORK]
    je .e1
    cmp rbx, rax
    je .e1
    cmp rbx, [rsp + L_WORK]
    je .e1
    cmp rax, [rsp + L_WORK]
    je .e1

    ; --- required work bytes = 64 + 32*n*n + 8*m*n ---
    mov rax, r14
    mul r14
    test rdx, rdx
    jnz .e2
    mov [rsp + L_NN], rax
    mov rcx, 32
    mul rcx
    test rdx, rdx
    jnz .e2
    mov r8, rax
    mov rax, r13
    mul r14
    test rdx, rdx
    jnz .e2
    mov [rsp + L_MN], rax
    shl rax, 3
    jc .e2
    add rax, r8
    jc .e2
    add rax, CQRRT_F64_HDR
    jc .e2
    cmp [rsp + L_WORKB], rax
    jb .e2

    ; --- strides and block addresses ---
    mov rax, r15
    shl rax, 3
    mov [rsp + L_ROWSTR], rax
    mov rax, r14
    shl rax, 3
    mov [rsp + L_NSTR], rax
    mov rax, r14
    add rax, [rsp + L_P]
    mov [rsp + L_D], rax

    mov rax, [rsp + L_WORK]
    add rax, CQRRT_F64_HDR
    mov [rsp + L_Y], rax
    mov rcx, [rsp + L_NN]
    shl rcx, 4                      ; 16*n*n bytes for the sketch region
    add rax, rcx
    mov [rsp + L_R1], rax
    mov rcx, [rsp + L_NN]
    shl rcx, 3
    add rax, rcx
    mov [rsp + L_Z], rax
    mov rcx, [rsp + L_MN]
    shl rcx, 3
    add rax, rcx
    mov [rsp + L_G], rax
    mov rax, [rsp + L_Y]
    mov [rsp + L_RC], rax
    mov rcx, [rsp + L_NN]
    shl rcx, 3
    add rax, rcx
    mov [rsp + L_C], rax

    ; --- reject non-finite a before writing anything ---
    mov rdi, r12
    mov rsi, [rsp + L_ROWSTR]
    mov rdx, r13
    mov rcx, r14
    call cqrrt_finite
    test eax, eax
    jz .e3
    movq rax, xmm0                  ; largest |a(i,j)|, exact bits
    test rax, rax
    jz .e4                          ; zero matrix is numerically rank deficient
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7FF
    test ecx, ecx
    jz .subnormal_scale
    sub ecx, 1023                   ; floor(log2(maxabs))
    jmp .have_exp
.subnormal_scale:
    bsr rcx, rax
    sub ecx, 1074
.have_exp:
    neg ecx                         ; t = -floor(log2(maxabs))
    cmp ecx, 1023
    jle .scale_lo
    mov ecx, 1023
.scale_lo:
    cmp ecx, -1023
    jge .scale_ok
    mov ecx, -1023
.scale_ok:
    mov edx, ecx                    ; t
    cmp ecx, -1022
    jge .scale_norm
    mov rax, 0x0008000000000000     ; 2^-1023
    jmp .scale_store
.scale_norm:
    add ecx, 1023
    mov rax, rcx
    shl rax, 52
.scale_store:
    movq xmm0, rax
    movsd [rsp + L_SCALE], xmm0
    neg edx                         ; -t
    cmp edx, -1022
    jge .inv_norm
    mov rax, 0x0008000000000000
    jmp .inv_store
.inv_norm:
    add edx, 1023
    mov rax, rdx
    shl rax, 52
.inv_store:
    movq xmm0, rax
    movsd [rsp + L_INVSCALE], xmm0

    ; --- sketch Y = S*(c*a), d x n ---
    mov rdi, r12
    mov rsi, [rsp + L_ROWSTR]
    mov rdx, r13
    mov rcx, r14
    mov r8, [rsp + L_Y]
    mov r9, [rsp + L_D]
    movsd xmm0, [rsp + L_SCALE]
    mov rax, [rsp + L_SEED]
    sub rsp, 8
    mov [rsp], rax
    call cqrrt_sketch
    add rsp, 8

    ; --- Householder QR of the sketch, R1 only ---
    mov rdi, [rsp + L_Y]
    mov rsi, [rsp + L_D]
    mov rdx, r14
    mov rcx, [rsp + L_R1]
    call cqrrt_qr
    cmp eax, CQRRT_F64_ERANK
    je .e4
    cmp eax, CQRRT_F64_ENONFIN
    je .e3
    movsd [rsp + L_MAXCOL], xmm0
    movsd [rsp + L_MINPIV], xmm1

    ; --- Z = (c*a) * R1^-1 ---
    mov rdi, r12
    mov rsi, [rsp + L_ROWSTR]
    mov rdx, r13
    mov rcx, r14
    mov r8, [rsp + L_R1]
    mov r9, [rsp + L_Z]
    movsd xmm0, [rsp + L_SCALE]
    call cqrrt_precond

    ; --- G = Z^T Z ---
    mov rdi, [rsp + L_Z]
    mov rsi, r13
    mov rdx, r14
    mov rcx, [rsp + L_G]
    call cqrrt_gram

    ; --- Rc = chol(G) upper ---
    mov rdi, [rsp + L_G]
    mov rsi, [rsp + L_RC]
    mov rdx, r14
    call cqrrt_chol
    cmp eax, CQRRT_F64_ERANK
    je .e4
    cmp eax, CQRRT_F64_ENONFIN
    je .e3

    ; --- T = Rc * R1 (scaled: T = c times the R factor of a) ---
    mov rdi, [rsp + L_RC]
    mov rsi, [rsp + L_R1]
    mov rdx, rbx
    mov rcx, r14
    call cqrrt_mul_upper

    ; --- C = (c*a)^T (c*a) and ||c*a||_F^2 ---
    mov rdi, r12
    mov rsi, [rsp + L_ROWSTR]
    mov rdx, r13
    mov rcx, r14
    mov r8, [rsp + L_C]
    movsd xmm0, [rsp + L_SCALE]
    call cqrrt_ata
    movsd [rsp + L_ANORM2], xmm0
    movsd xmm0, [rsp + L_ANORM2]
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    movsd xmm0, [rsp + L_ANORM2]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .e3

    ; --- projected residual, evaluated in the scaled variables ---
    mov rdi, [rsp + L_C]
    mov rsi, rbx
    mov rdx, r14
    call cqrrt_proj
    movsd xmm1, [rsp + L_ANORM2]
    divsd xmm0, xmm1
    movsd [rsp + L_RESID], xmm0

    ; --- orthogonality defect of Q = Z Rc^-1 ---
    mov rdi, [rsp + L_G]
    mov rsi, [rsp + L_RC]
    mov rdx, r14
    call cqrrt_orth
    movsd [rsp + L_ORTH], xmm0

    ; --- condition proxy max|Rc(i,i)| / min|Rc(i,i)| ---
    mov r9, [rsp + L_RC]
    mov rdx, [r9]
    btr rdx, 63
    movq xmm3, rdx                  ; max
    movsd xmm4, xmm3                ; min
    mov r8, 1
.cond:
    cmp r8, r14
    jae .conddone
    mov rax, r8
    imul rax, r14
    add rax, r8
    mov rdx, [r9 + rax*8]
    btr rdx, 63
    movq xmm0, rdx
    ucomisd xmm0, xmm3
    jbe .notmax
    movsd xmm3, xmm0
.notmax:
    ucomisd xmm0, xmm4
    jae .notmin
    movsd xmm4, xmm0
.notmin:
    inc r8
    jmp .cond
.conddone:
    divsd xmm3, xmm4
    movsd [rsp + L_COND], xmm3

    ; --- diagnostics must be finite ---
    movsd xmm0, [rsp + L_RESID]
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    movsd xmm0, [rsp + L_ORTH]
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    movsd xmm0, [rsp + L_COND]
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    movsd xmm0, [rsp + L_MINPIV]
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3

    ; --- undo the power-of-two normalization on T ---
    movsd xmm5, [rsp + L_INVSCALE]
    xor r8, r8
.tr_i:
    cmp r8, r14
    jae .tr_done
    xor r9, r9
.tr_j:
    cmp r9, r14
    jae .tr_next
    mov rax, r8
    imul rax, r14
    add rax, r9
    movsd xmm0, [rbx + rax*8]
    mulsd xmm0, xmm5
    movsd [rbx + rax*8], xmm0
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    inc r9
    jmp .tr_j
.tr_next:
    inc r8
    jmp .tr_i
.tr_done:

    ; --- out_diag = diag(T) ---
    mov r9, [rsp + L_OUTD]
    xor r8, r8
.diag:
    cmp r8, r14
    jae .diagdone
    mov rax, r8
    imul rax, r14
    add rax, r8
    movsd xmm0, [rbx + rax*8]
    movsd [r9 + r8*8], xmm0
    inc r8
    jmp .diag
.diagdone:

    ; --- ||a||_F from the scaled Frobenius norm ---
    movsd xmm0, [rsp + L_ANORM2]
    sqrtsd xmm0, xmm0
    mulsd xmm0, [rsp + L_INVSCALE]
    movsd [rsp + L_ANORM], xmm0
    call cqrrt_isfinite_x
    test eax, eax
    jz .e3
    movsd xmm0, [rsp + L_ANORM]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .e3

    ; --- diagnostics block ---
    mov r9, [rsp + L_WORK]
    movsd xmm0, [rsp + L_RESID]
    movsd [r9 + CQRRT_F64_RESID], xmm0
    movsd xmm0, [rsp + L_ORTH]
    movsd [r9 + CQRRT_F64_ORTH], xmm0
    movsd xmm0, [rsp + L_COND]
    movsd [r9 + CQRRT_F64_COND], xmm0
    movsd xmm0, [rsp + L_MINPIV]
    movsd [r9 + CQRRT_F64_MINPIV], xmm0
    movsd xmm0, [cqrrt_three]
    movsd [r9 + CQRRT_F64_PASSES], xmm0
    cvtsi2sd xmm0, qword [rsp + L_D]
    movsd [r9 + CQRRT_F64_ROWS], xmm0
    movsd xmm0, [rsp + L_ANORM]
    movsd [r9 + CQRRT_F64_ANORM], xmm0
    mov qword [r9 + CQRRT_F64_RESERVED], 0

    xor eax, eax
    jmp .out
.e1:
    mov eax, CQRRT_F64_EINVAL
    jmp .out
.e2:
    mov eax, CQRRT_F64_ENOSPC
    jmp .out
.e3:
    mov eax, CQRRT_F64_ENONFIN
    jmp .out
.e4:
    mov eax, CQRRT_F64_ERANK
.out:
    lea rsp, [rbp - 40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; cqrrt_finite(rdi=a, rsi=row stride bytes, rdx=m, rcx=n)
;   -> eax 1 when all entries are finite, 0 otherwise; xmm0 = max |a(i,j)| bits.
cqrrt_finite:
    push rbx
    mov r8, 0x7FF0000000000000
    mov r9, rdi
    mov r10, rdx
    xor edi, edi                    ; largest magnitude seen (bits)
.frow:
    mov r11, rcx
    mov rbx, r9
.fcol:
    mov rax, [rbx]
    mov rdx, rax
    btr rdx, 63
    cmp rdx, r8
    jae .fbad
    cmp rdx, rdi
    jbe .fnext
    mov rdi, rdx
.fnext:
    add rbx, 8
    dec r11
    jnz .fcol
    add r9, rsi
    dec r10
    jnz .frow
    movq xmm0, rdi
    mov eax, 1
    pop rbx
    ret
.fbad:
    xor eax, eax
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_isfinite_x(xmm0) -> eax 1 when finite, 0 otherwise.
cqrrt_isfinite_x:
    movq rax, xmm0
    btr rax, 63
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .nf
    mov eax, 1
    ret
.nf:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; cqrrt_uniform(rdi=state) -> xmm0 in [-1,1); advances the u64 state.
cqrrt_uniform:
    mov rax, [rdi]
    mov rcx, 0x9E3779B97F4A7C15
    add rax, rcx
    mov [rdi], rax
    mov rcx, rax
    shr rcx, 30
    xor rax, rcx
    mov rcx, 0xBF58476D1CE4E5B9
    imul rax, rcx
    mov rcx, rax
    shr rcx, 27
    xor rax, rcx
    mov rcx, 0x94D049BB133111EB
    imul rax, rcx
    mov rcx, rax
    shr rcx, 31
    xor rax, rcx
    shr rax, 11
    cvtsi2sd xmm0, rax
    mulsd xmm0, [cqrrt_two_m53]
    addsd xmm0, xmm0
    subsd xmm0, [cqrrt_one]
    ret

; ---------------------------------------------------------------------------
; cqrrt_sketch(rdi=a, rsi=row stride bytes, rdx=m, rcx=n, r8=Y, r9=d,
;              [rsp+8]=seed, xmm0=scale c); Y[j][:] = sum_i S[j][i] (c*a(i,:)).
cqrrt_sketch:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    movsd xmm7, xmm0               ; scale
    mov rax, [rsp + 64]             ; stack argument: seed
    mov [rsp], rax                  ; RNG state
    xor r10, r10                    ; sketch row j
.srow:
    mov rax, r10
    imul rax, r15
    lea r11, [rbx + rax*8]          ; y row
    mov rdi, r11
    mov rcx, r15
    xor eax, eax
    rep stosq
    mov r8, r12                     ; a row
    mov r9, r14                     ; rows remaining
.si:
    lea rdi, [rsp]
    call cqrrt_uniform
    mov rdx, r11
    mov rcx, r8
    mov rsi, r15
.sc:
    movsd xmm1, [rcx]
    mulsd xmm1, xmm7
    mulsd xmm1, xmm0
    addsd xmm1, [rdx]
    movsd [rdx], xmm1
    add rcx, 8
    add rdx, 8
    dec rsi
    jnz .sc
    add r8, r13
    dec r9
    jnz .si
    inc r10
    cmp r10, rbp
    jb .srow
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_qr(rdi=Y, rsi=d, rdx=n, rcx=R1) -> eax 0/1/2,
;   xmm0 = max initial column 2-norm, xmm1 = min |R1(k,k)| / max column norm.
; Householder QR without forming Q; R1 is the upper n*n part of Y.
Q_MAXCOL  = 8
Q_STR     = 16
Q_BETA    = 24
Q_ALPHA   = 32
Q_KPTR    = 48
Q_QFRAME  = 64

cqrrt_qr:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, Q_QFRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rax, r14
    shl rax, 3
    mov [rsp + Q_STR], rax

    ; Largest magnitude in Y.
    xor r8, r8
    mov r9, r12
    mov r10, r13
.qmr:
    mov r11, r14
    mov rbx, r9
.qmc:
    mov rax, [rbx]
    btr rax, 63
    cmp rax, r8
    jbe .qmn
    mov r8, rax
.qmn:
    add rbx, 8
    dec r11
    jnz .qmc
    add r9, [rsp + Q_STR]
    dec r10
    jnz .qmr
    test r8, r8
    jz .qrank
    mov rax, 0x7FF0000000000000
    cmp r8, rax
    jae .qnonfin
    movq xmm6, r8

    ; Largest initial column 2-norm.
    xorpd xmm7, xmm7
    xor r10, r10
.qcn:
    cmp r10, r14
    jae .qcndone
    xorpd xmm2, xmm2
    mov rax, r10
    shl rax, 3
    lea rbx, [r12 + rax]
    mov r11, r13
.qci:
    movsd xmm0, [rbx]
    divsd xmm0, xmm6
    mulsd xmm0, xmm0
    addsd xmm2, xmm0
    add rbx, [rsp + Q_STR]
    dec r11
    jnz .qci
    sqrtsd xmm2, xmm2
    mulsd xmm2, xmm6
    ucomisd xmm2, xmm7
    jbe .qcnnext
    movsd xmm7, xmm2
.qcnnext:
    inc r10
    jmp .qcn
.qcndone:
    movsd [rsp + Q_MAXCOL], xmm7

    ; Householder reduction.
    xor rbp, rbp
.qk:
    cmp rbp, r14
    jae .qcopy
    mov rax, rbp
    imul rax, [rsp + Q_STR]
    mov rcx, rbp
    shl rcx, 3
    add rax, rcx
    lea rbx, [r12 + rax]
    mov r8, 0
    mov r11, r13
    sub r11, rbp
.qkmax:
    mov rax, [rbx]
    btr rax, 63
    cmp rax, r8
    jbe .qkmaxn
    mov r8, rax
.qkmaxn:
    add rbx, [rsp + Q_STR]
    dec r11
    jnz .qkmax
    test r8, r8
    jz .qknext
    mov rax, 0x7FF0000000000000
    cmp r8, rax
    jae .qnonfin
    movq xmm6, r8

    mov rax, rbp
    imul rax, [rsp + Q_STR]
    mov rcx, rbp
    shl rcx, 3
    add rax, rcx
    lea rbx, [r12 + rax]
    xorpd xmm2, xmm2
    mov r11, r13
    sub r11, rbp
.qkssq:
    movsd xmm0, [rbx]
    divsd xmm0, xmm6
    mulsd xmm0, xmm0
    addsd xmm2, xmm0
    add rbx, [rsp + Q_STR]
    dec r11
    jnz .qkssq
    sqrtsd xmm2, xmm2
    movq rax, xmm2
    btr rax, 63
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .qnonfin

    ; Yk pointer; alpha_hat = -sign(x0)*||x_hat|| and the normalized vector
    ; v_hat = x_hat - alpha_hat e1 is kept in column k, so v_hat^T v_hat
    ; cannot underflow for tiny finite input.
    mov rcx, rbp
    imul rcx, [rsp + Q_STR]
    mov rdx, rbp
    shl rdx, 3
    add rcx, rdx
    lea r9, [r12 + rcx]
    mov rax, [r9]
    movsd xmm4, xmm2
    bt rax, 63
    jc .qalpha
    xorpd xmm4, xmm4
    subsd xmm4, xmm2
.qalpha:
    movq xmm5, rax
    divsd xmm5, xmm6
    subsd xmm5, xmm4
    movsd [r9], xmm5
    mulsd xmm5, xmm5
    movsd xmm3, xmm5
    lea rdi, [r9]
    add rdi, [rsp + Q_STR]
    mov r10, r13
    sub r10, rbp
    dec r10
    jz .qvtv
.qvt:
    movsd xmm0, [rdi]
    divsd xmm0, xmm6
    movsd [rdi], xmm0
    mulsd xmm0, xmm0
    addsd xmm3, xmm0
    add rdi, [rsp + Q_STR]
    dec r10
    jnz .qvt
.qvtv:
    ; alpha = alpha_hat * xmax, checked finite.
    mulsd xmm4, xmm6
    movq rax, xmm4
    btr rax, 63
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .qnonfin
    movsd [rsp + Q_ALPHA], xmm4
    mov [rsp + Q_KPTR], r9
    movq rax, xmm3
    btr rax, 63
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .qnonfin
    xorpd xmm0, xmm0
    ucomisd xmm3, xmm0
    jbe .qfinal
    movsd xmm0, [cqrrt_two]
    divsd xmm0, xmm3
    movsd [rsp + Q_BETA], xmm0
    lea r10, [rbp + 1]
.qj:
    cmp r10, r14
    jae .qapply
    mov rax, rbp
    imul rax, [rsp + Q_STR]
    lea rsi, [r12 + rax]
    lea rdi, [rsi + rbp*8]
    lea rdx, [rsi + r10*8]
    xorpd xmm2, xmm2
    mov r11, r13
    sub r11, rbp
.qdot:
    movsd xmm0, [rdi]
    mulsd xmm0, [rdx]
    addsd xmm2, xmm0
    add rdi, [rsp + Q_STR]
    add rdx, [rsp + Q_STR]
    dec r11
    jnz .qdot
    mulsd xmm2, [rsp + Q_BETA]
    lea rdi, [rsi + rbp*8]
    lea rdx, [rsi + r10*8]
    mov r11, r13
    sub r11, rbp
.qsub:
    movsd xmm0, [rdi]
    mulsd xmm0, xmm2
    movsd xmm1, [rdx]
    subsd xmm1, xmm0
    movsd [rdx], xmm1
    add rdi, [rsp + Q_STR]
    add rdx, [rsp + Q_STR]
    dec r11
    jnz .qsub
    inc r10
    jmp .qj
.qapply:
    mov r9, [rsp + Q_KPTR]
    movsd xmm4, [rsp + Q_ALPHA]
.qfinal:
    movsd [r9], xmm4
    lea rdi, [r9]
    add rdi, [rsp + Q_STR]
    mov r10, r13
    sub r10, rbp
    dec r10
    jz .qknext
.qzero:
    mov qword [rdi], 0
    add rdi, [rsp + Q_STR]
    dec r10
    jnz .qzero
.qknext:
    inc rbp
    jmp .qk

    ; Copy the upper n*n part into R1 and check the diagonal.
.qcopy:
    xor r8, r8
.qci2:
    cmp r8, r14
    jae .qrankchk
    xor r9, r9
.qcj2:
    cmp r9, r14
    jae .qcr
    mov rax, r8
    imul rax, [rsp + Q_STR]
    mov rcx, r9
    shl rcx, 3
    add rax, rcx
    mov rdx, [r12 + rax]
    mov rax, r8
    imul rax, r14
    add rax, r9
    cmp r8, r9
    ja .qcz
    mov [r15 + rax*8], rdx
    jmp .qcin
.qcz:
    mov qword [r15 + rax*8], 0
.qcin:
    inc r9
    jmp .qcj2
.qcr:
    inc r8
    jmp .qci2

.qrankchk:
    movsd xmm6, [rsp + Q_MAXCOL]
    movsd xmm7, [cqrrt_rank_rel]
    mulsd xmm7, xmm6
    mov rax, 0x7FEFFFFFFFFFFFFF
    movq xmm5, rax
    xor r8, r8
.qrk:
    cmp r8, r14
    jae .qok
    mov rax, r8
    imul rax, r14
    add rax, r8
    mov rdx, [r15 + rax*8]
    btr rdx, 63
    movq xmm0, rdx
    ucomisd xmm0, xmm7
    jbe .qrank
    divsd xmm0, xmm6
    ucomisd xmm0, xmm5
    jae .qrkn
    movsd xmm5, xmm0
.qrkn:
    inc r8
    jmp .qrk
.qok:
    movsd xmm0, [rsp + Q_MAXCOL]
    movsd xmm1, xmm5
    xor eax, eax
    jmp .qout
.qrank:
    mov eax, CQRRT_F64_ERANK
    jmp .qout
.qnonfin:
    mov eax, CQRRT_F64_ENONFIN
.qout:
    add rsp, Q_QFRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_precond(rdi=a, rsi=row stride, rdx=m, rcx=n, r8=R1, r9=Z, xmm0=c)
; Z = (c*a) R1^-1 by row forward substitution.
P_STR = 0
P_FRAME = 16

cqrrt_precond:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, P_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    movsd xmm7, xmm0
    mov rax, r15
    shl rax, 3
    mov [rsp + P_STR], rax
    xor r10, r10
.prow:
    cmp r10, r14
    jae .pdone
    mov rax, r10
    imul rax, r13
    lea rsi, [r12 + rax]
    mov rax, r10
    imul rax, r15
    shl rax, 3
    lea r9, [rbp + rax]             ; Z row
    mov rdi, r9
    mov rcx, r15
.pcopy:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm7
    movsd [rdi], xmm1
    add rsi, 8
    add rdi, 8
    dec rcx
    jnz .pcopy
    xor r11, r11
.pj:
    cmp r11, r15
    jae .pnext
    movsd xmm0, [r9 + r11*8]
    lea rdi, [rbx + r11*8]
    mov rsi, r9
    mov rcx, r11
    test rcx, rcx
    jz .pdiv
.pk:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    subsd xmm0, xmm1
    add rdi, [rsp + P_STR]
    add rsi, 8
    dec rcx
    jnz .pk
.pdiv:
    mov rax, r11
    imul rax, r15
    add rax, r11
    divsd xmm0, [rbx + rax*8]
    movsd [r9 + r11*8], xmm0
    inc r11
    jmp .pj
.pnext:
    inc r10
    jmp .prow
.pdone:
    add rsp, P_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_gram(rdi=Z, rsi=m, rdx=n, rcx=G): upper triangle = Z^T Z.
G_STR = 0
G_FRAME = 16

cqrrt_gram:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, G_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rax, r14
    shl rax, 3
    mov [rsp + G_STR], rax
    xor rbp, rbp
.gi:
    cmp rbp, r14
    jae .gdone
    mov rbx, rbp
.gj:
    cmp rbx, r14
    jae .gzi
    xorpd xmm0, xmm0
    lea rdi, [r12 + rbp*8]
    lea rsi, [r12 + rbx*8]
    mov rcx, r13
.gk:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdi, [rsp + G_STR]
    add rsi, [rsp + G_STR]
    dec rcx
    jnz .gk
    mov rax, rbp
    imul rax, r14
    add rax, rbx
    movsd [r15 + rax*8], xmm0
    inc rbx
    jmp .gj
.gzi:
    xor rbx, rbx
.gz:
    cmp rbx, rbp
    jae .gnext
    mov rax, rbp
    imul rax, r14
    add rax, rbx
    mov qword [r15 + rax*8], 0
    inc rbx
    jmp .gz
.gnext:
    inc rbp
    jmp .gi
.gdone:
    add rsp, G_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_chol(rdi=G, rsi=Rc, rdx=n) -> eax 0 ok / 1 rank / 2 non-finite.
; Upper Cholesky factor Rc with Rc^T Rc = G.
C_STR = 0
C_THR = 8
C_FRAME = 24

cqrrt_chol:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, C_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rax, r14
    shl rax, 3
    mov [rsp + C_STR], rax

    xorpd xmm7, xmm7
    xor r8, r8
.cmd:
    cmp r8, r14
    jae .cmddone
    mov rax, r8
    imul rax, r14
    add rax, r8
    mov rdx, [r12 + rax*8]
    mov rcx, rdx
    btr rcx, 63
    mov rax, 0x7FF0000000000000
    cmp rcx, rax
    jae .cnf
    movq xmm0, rdx
    ucomisd xmm0, xmm7
    jbe .cmdn
    movsd xmm7, xmm0
.cmdn:
    inc r8
    jmp .cmd
.cmddone:
    xorpd xmm1, xmm1
    ucomisd xmm7, xmm1
    jbe .crank
    movsd xmm1, [cqrrt_chol_rel2]
    mulsd xmm7, xmm1
    movsd [rsp + C_THR], xmm7

    xor rbp, rbp
.ccol:
    cmp rbp, r14
    jae .cok
    xor rbx, rbx
.crow:
    cmp rbx, rbp
    ja .ccz
    mov rax, rbx
    imul rax, r14
    add rax, rbp
    movsd xmm0, [r12 + rax*8]
    lea rdi, [r13 + rbx*8]
    lea rsi, [r13 + rbp*8]
    mov rcx, rbx
    test rcx, rcx
    jz .cks
.ck:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    subsd xmm0, xmm1
    add rdi, [rsp + C_STR]
    add rsi, [rsp + C_STR]
    dec rcx
    jnz .ck
.cks:
    movq rax, xmm0
    btr rax, 63
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .cnf
    cmp rbx, rbp
    jne .coff
    movsd xmm1, [rsp + C_THR]
    ucomisd xmm0, xmm1
    jbe .crank
    sqrtsd xmm0, xmm0
    mov rax, rbp
    imul rax, r14
    add rax, rbp
    movsd [r13 + rax*8], xmm0
    jmp .crin
.coff:
    mov rax, rbx
    imul rax, r14
    add rax, rbx
    divsd xmm0, [r13 + rax*8]
    mov rax, rbx
    imul rax, r14
    add rax, rbp
    movsd [r13 + rax*8], xmm0
.crin:
    inc rbx
    jmp .crow
.ccz:
    lea rbx, [rbp + 1]
.cczl:
    cmp rbx, r14
    jae .ccn
    mov rax, rbx
    imul rax, r14
    add rax, rbp
    mov qword [r13 + rax*8], 0
    inc rbx
    jmp .cczl
.ccn:
    inc rbp
    jmp .ccol
.cok:
    xor eax, eax
    jmp .cout
.crank:
    mov eax, CQRRT_F64_ERANK
    jmp .cout
.cnf:
    mov eax, CQRRT_F64_ENONFIN
.cout:
    add rsp, C_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_mul_upper(rdi=Rc, rsi=R1, rdx=T, rcx=n): T = Rc*R1, upper triangle.
M_STR = 0
M_FRAME = 16

cqrrt_mul_upper:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, M_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rax, r15
    shl rax, 3
    mov [rsp + M_STR], rax
    xor rbp, rbp
.mi:
    cmp rbp, r15
    jae .mdone
    mov rbx, rbp
.mj:
    cmp rbx, r15
    jae .mzi
    xorpd xmm0, xmm0
    mov rax, rbp
    imul rax, r15
    add rax, rbp
    lea rdi, [r12 + rax*8]
    mov rax, rbp
    imul rax, r15
    add rax, rbx
    lea rsi, [r13 + rax*8]
    mov rcx, rbx
    sub rcx, rbp
    inc rcx
.mk:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdi, 8
    add rsi, [rsp + M_STR]
    dec rcx
    jnz .mk
    mov rax, rbp
    imul rax, r15
    add rax, rbx
    movsd [r14 + rax*8], xmm0
    inc rbx
    jmp .mj
.mzi:
    xor rbx, rbx
.mz:
    cmp rbx, rbp
    jae .mnext
    mov rax, rbp
    imul rax, r15
    add rax, rbx
    mov qword [r14 + rax*8], 0
    inc rbx
    jmp .mz
.mnext:
    inc rbp
    jmp .mi
.mdone:
    add rsp, M_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_ata(rdi=a, rsi=row stride, rdx=m, rcx=n, r8=C, xmm0=c)
;   -> xmm0 = ||c*a||_F^2; C upper triangle = (c*a)^T (c*a).
A_FRAME = 16

cqrrt_ata:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, A_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    movsd xmm7, xmm0                ; scale
    xor rbp, rbp
.ai:
    cmp rbp, r15
    jae .aziend
    mov r10, rbp
.aj:
    cmp r10, r15
    jae .azi
    xorpd xmm0, xmm0
    lea rdi, [r12 + rbp*8]
    lea rsi, [r12 + r10*8]
    mov rcx, r14
.ak:
    movsd xmm1, [rdi]
    mulsd xmm1, xmm7
    movsd xmm2, [rsi]
    mulsd xmm2, xmm7
    mulsd xmm1, xmm2
    addsd xmm0, xmm1
    add rdi, r13
    add rsi, r13
    dec rcx
    jnz .ak
    mov rax, rbp
    imul rax, r15
    add rax, r10
    movsd [rbx + rax*8], xmm0
    inc r10
    jmp .aj
.azi:
    xor r10, r10
.az:
    cmp r10, rbp
    jae .anext
    mov rax, rbp
    imul rax, r15
    add rax, r10
    mov qword [rbx + rax*8], 0
    inc r10
    jmp .az
.anext:
    inc rbp
    jmp .ai
.aziend:
    xorpd xmm0, xmm0
    xor rbp, rbp
.asum:
    cmp rbp, r15
    jae .adone
    mov rax, rbp
    imul rax, r15
    add rax, rbp
    addsd xmm0, [rbx + rax*8]
    inc rbp
    jmp .asum
.adone:
    add rsp, A_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_orth(rdi=G, rsi=Rc, rdx=n) -> xmm0 = ||Rc^-T G Rc^-1 - I||_F.
; G is overwritten. Two triangular solves with the well-conditioned Rc.
O_STR = 0
O_FRAME = 16

cqrrt_orth:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, O_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rax, r14
    shl rax, 3
    mov [rsp + O_STR], rax

    ; G is stored as an upper triangle; mirror it for the row solves.
    xor rbp, rbp
.osymr:
    cmp rbp, r14
    jae .o1start
    xor r10, r10
.osymc:
    cmp r10, rbp
    jae .osymn
    mov rax, r10
    imul rax, r14
    add rax, rbp
    mov rdx, [r12 + rax*8]
    mov rax, rbp
    imul rax, r14
    add rax, r10
    mov [r12 + rax*8], rdx
    inc r10
    jmp .osymc
.osymn:
    inc rbp
    jmp .osymr

    ; X = G Rc^-1, row by row: Rc^T x_i = g_i.
.o1start:
    xor rbp, rbp
.o1r:
    cmp rbp, r14
    jae .o2
    mov rax, rbp
    imul rax, r14
    lea r9, [r12 + rax*8]
    xor r10, r10
.o1c:
    cmp r10, r14
    jae .o1n
    movsd xmm0, [r9 + r10*8]
    lea rdi, [r13 + r10*8]
    mov rsi, r9
    mov rcx, r10
    test rcx, rcx
    jz .o1d
.o1k:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    subsd xmm0, xmm1
    add rdi, [rsp + O_STR]
    add rsi, 8
    dec rcx
    jnz .o1k
.o1d:
    mov rax, r10
    imul rax, r14
    add rax, r10
    divsd xmm0, [r13 + rax*8]
    movsd [r9 + r10*8], xmm0
    inc r10
    jmp .o1c
.o1n:
    inc rbp
    jmp .o1r

    ; D = Rc^-T X, column by column: Rc^T d_j = x_j (Rc^T lower).
.o2:
    xor r10, r10
.o2c:
    cmp r10, r14
    jae .o3
    xor rbp, rbp
.o2r:
    cmp rbp, r14
    jae .o2n
    mov rax, rbp
    imul rax, r14
    add rax, r10
    movsd xmm0, [r12 + rax*8]
    lea rdi, [r13 + rbp*8]
    lea rsi, [r12 + r10*8]
    mov rcx, rbp
    test rcx, rcx
    jz .o2d
.o2k:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    subsd xmm0, xmm1
    add rdi, [rsp + O_STR]
    add rsi, [rsp + O_STR]
    dec rcx
    jnz .o2k
.o2d:
    mov rax, rbp
    imul rax, r14
    add rax, rbp
    divsd xmm0, [r13 + rax*8]
    mov rax, rbp
    imul rax, r14
    add rax, r10
    movsd [r12 + rax*8], xmm0
    inc rbp
    jmp .o2r
.o2n:
    inc r10
    jmp .o2c

    ; Frobenius norm of D - I.
.o3:
    xorpd xmm6, xmm6
    xor rbp, rbp
.o3r:
    cmp rbp, r14
    jae .o3d
    xor r10, r10
.o3c:
    cmp r10, r14
    jae .o3n
    mov rax, rbp
    imul rax, r14
    add rax, r10
    movsd xmm0, [r12 + rax*8]
    cmp rbp, r10
    jne .o3a
    subsd xmm0, [cqrrt_one]
.o3a:
    mulsd xmm0, xmm0
    addsd xmm6, xmm0
    inc r10
    jmp .o3c
.o3n:
    inc rbp
    jmp .o3r
.o3d:
    sqrtsd xmm0, xmm6
    add rsp, O_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cqrrt_proj(rdi=C, rsi=T, rdx=n) -> xmm0 = ||C - T^T T||_F.
R_STR = 0
R_FRAME = 16

cqrrt_proj:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, R_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rax, r14
    shl rax, 3
    mov [rsp + R_STR], rax
    xorpd xmm6, xmm6
    xor rbp, rbp
.ri:
    cmp rbp, r14
    jae .rdone
    mov r10, rbp
.rj:
    cmp r10, r14
    jae .rnext
    xorpd xmm0, xmm0
    mov rcx, rbp
    inc rcx
    lea rdi, [r13 + rbp*8]
    lea rsi, [r13 + r10*8]
.rk:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdi, [rsp + R_STR]
    add rsi, [rsp + R_STR]
    dec rcx
    jnz .rk
    mov rax, rbp
    imul rax, r14
    add rax, r10
    movsd xmm1, [r12 + rax*8]
    subsd xmm1, xmm0
    mulsd xmm1, xmm1
    cmp rbp, r10
    je .roff
    addsd xmm1, xmm1
.roff:
    addsd xmm6, xmm1
    inc r10
    jmp .rj
.rnext:
    inc rbp
    jmp .ri
.rdone:
    sqrtsd xmm0, xmm6
    add rsp, R_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
cqrrt_rank_rel:  dq CQRRT_F64_RANK_REL_BITS
cqrrt_chol_rel2: dq CQRRT_F64_CHOL_REL2_BITS
cqrrt_two_m53:   dq 0x3CA0000000000000
cqrrt_one:       dq 1.0
cqrrt_two:       dq 2.0
cqrrt_three:     dq 3.0
cqrrt_zero:      dq 0.0

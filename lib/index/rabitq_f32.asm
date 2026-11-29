; rabitq_f32.asm - one-bit RaBitQ encoder and L2 estimator.

format ELF64
use64

include 'rabitq_f32.inc'

public rabitq_init
public rabitq_init_bits
public rabitq_encode
public rabitq_prepare_query
public rabitq_estimate_l2
public rabitq_error

section '.text' executable

; rax = splitmix64 finalizer(rax).  Clobbers rdx.
rq_mix:
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xbf58476d1ce4e5b9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94d049bb133111eb
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; eax = 1 when rdi[0..esi) is all finite, else 0.
rq_finite:
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .ok
    movss xmm0, [rdi + rcx*4]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .bad
    inc ecx
    jmp .loop
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; xmm0 = dot(rdi, rsi) over edx f32 elements.
rq_dot:
    xorps xmm0, xmm0
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movss xmm1, [rdi + rcx*4]
    mulss xmm1, [rsi + rcx*4]
    addss xmm0, xmm1
    inc ecx
    jmp .loop
.done:
    ret

; In-place Walsh-Hadamard butterflies on rsi[0..D).  rdi=ctx.
; The result is unnormalized.
rq_hadamard:
    mov r8d, 1                      ; half-length
.outer:
    mov r11d, [rdi + RQ_PAD]
    cmp r8d, r11d
    jae .done
    xor r9d, r9d                    ; block start
.block:
    mov eax, r9d
    add eax, r8d
    cmp eax, r11d
    jae .next_outer
    xor r10d, r10d                  ; j
.inner:
    cmp r10d, r8d
    jae .next_block
    mov eax, r9d
    add eax, r10d                   ; p
    mov edx, eax
    add edx, r8d                    ; q
    movss xmm0, [rsi + rax*4]
    movss xmm1, [rsi + rdx*4]
    movaps xmm2, xmm0
    addss xmm2, xmm1
    subss xmm0, xmm1
    movss [rsi + rax*4], xmm2
    movss [rsi + rdx*4], xmm0
    inc r10d
    jmp .inner
.next_block:
    add r9d, r8d
    add r9d, r8d
    jmp .block
.next_outer:
    shl r8d, 1
    jmp .outer
.done:
    ret

; Multiply rsi[0..D) by 1/sqrt(D).
rq_scale:
    mov eax, [rdi + RQ_PAD]
    cvtsi2ss xmm1, eax
    sqrtss xmm1, xmm1
    movss xmm2, [rq_one]
    divss xmm2, xmm1
    xor ecx, ecx
.loop:
    cmp ecx, [rdi + RQ_PAD]
    jae .done
    movss xmm0, [rsi + rcx*4]
    mulss xmm0, xmm2
    movss [rsi + rcx*4], xmm0
    inc ecx
    jmp .loop
.done:
    ret

; Apply signs to rsi[0..D).
rq_signs:
    mov rax, [rdi + RQ_SIGNS]
    xor ecx, ecx
.loop:
    cmp ecx, [rdi + RQ_PAD]
    jae .done
    movss xmm0, [rsi + rcx*4]
    cmp byte [rax + rcx], 0
    jge .positive
    mulss xmm0, [rq_negone]
.positive:
    movss [rsi + rcx*4], xmm0
    inc ecx
    jmp .loop
.done:
    ret

; rsi = P(x): signs, Hadamard, scale.
rq_forward:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call rq_signs
    mov rdi, rbx
    mov rsi, r12
    call rq_hadamard
    mov rdi, rbx
    mov rsi, r12
    call rq_scale
    pop r12
    pop rbx
    ret

; rsi = P^-1(x): Hadamard, scale, signs.
rq_inverse:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call rq_hadamard
    mov rdi, rbx
    mov rsi, r12
    call rq_scale
    mov rdi, rbx
    mov rsi, r12
    call rq_signs
    pop r12
    pop rbx
    ret

; eax = 0 or RQ_*; rdi=ctx.  Defaults to one-bit.
rabitq_init:
    test rdi, rdi
    jz .init_null
    mov dword [rdi + RQ_BITS], 1
    jmp rabitq_init_common
.init_null:
    mov eax, RQ_EINVAL
    ret

; eax = 0 or RQ_*; rdi=ctx, esi=bits (1..8).
rabitq_init_bits:
    test rdi, rdi
    jz .init_null
    mov [rdi + RQ_BITS], esi
    jmp rabitq_init_common
.init_null:
    mov eax, RQ_EINVAL
    ret
rabitq_init_common:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    test rbx, rbx
    jz .invalid
    mov r12d, [rbx + RQ_D]
    cmp r12d, 2
    jb .invalid
    cmp r12d, RQ_MAX_D
    ja .invalid
    mov rax, [rbx + RQ_SIGNS]
    test rax, rax
    jz .invalid
    mov rax, [rbx + RQ_WORK]
    test rax, rax
    jz .invalid
    mov rax, [rbx + RQ_WORK2]
    test rax, rax
    jz .invalid

    ; D = next power of two >= d.
    mov eax, r12d
    dec eax
    bsr ecx, eax
    inc ecx
    mov r13d, 1
    shl r13d, cl
    mov [rbx + RQ_PAD], r13d
    mov eax, [rbx + RQ_BITS]
    test eax, eax
    jnz .bits_nonzero
    mov eax, 1
    mov [rbx + RQ_BITS], eax
.bits_nonzero:
    cmp eax, 1
    jb .invalid
    cmp eax, 8
    ja .invalid
    imul eax, r13d
    add eax, 7
    shr eax, 3
    cmp [rbx + RQ_CODE_BYTES], eax
    jb .cap

    ; Fill deterministic +/-1 signs.
    mov rdi, [rbx + RQ_SIGNS]
    xor r12d, r12d
.sign_loop:
    cmp r12d, r13d
    jae .sign_done
    mov rax, [rbx + RQ_SEED]
    add rax, r12
    call rq_mix
    test rax, 1
    jz .positive
    mov byte [rdi + r12], -1
    jmp .next_sign
.positive:
    mov byte [rdi + r12], 1
.next_sign:
    inc r12d
    jmp .sign_loop
.sign_done:
    mov dword [rbx + RQ_STATUS], RQ_OK
    xor eax, eax
    jmp .out
.cap:
    mov dword [rbx + RQ_STATUS], RQ_ECAP
    mov eax, RQ_ECAP
    jmp .out
.invalid:
    test rbx, rbx
    jz .ret
    mov dword [rbx + RQ_STATUS], RQ_EINVAL
.invalid_ret:
    mov eax, RQ_EINVAL
    jmp .out
.ret:
    mov eax, RQ_EINVAL
.out:
    pop r13
    pop r12
    pop rbx
    ret

; eax=0.  rdi=ctx, rsi=x, rdx=data, xmm0=norm2, xmm1=norm.
; work2 already holds z.  Rotates z, computes the estimator factors and stores
; them in the data record.
rq_finish_encode:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    movss [rsp + 0], xmm0
    movss [rsp + 4], xmm1
    mov rdi, rbx
    mov rsi, [rbx + RQ_WORK2]
    call rq_forward
    mov rdi, [rbx + RQ_WORK2]
    mov rsi, [rbx + RQ_WORK2]
    mov edx, [rbx + RQ_PAD]
    call rq_dot
    sqrtss xmm1, xmm0
    movss [rsp + 8], xmm1           ; ||z||
    mov rdi, [rbx + RQ_WORK2]
    mov rsi, rbp
    mov edx, [rbx + RQ_D]
    call rq_dot
    movss [rsp + 12], xmm0          ; <Pz,x>
    movss xmm1, [rsp + 8]
    mulss xmm1, [rsp + 4]
    divss xmm0, xmm1
    movss [rsp + 16], xmm0          ; cos
    movss [r12 + RQ_COS], xmm0
    movss xmm0, [rsp + 0]
    movss [r12 + RQ_FADD], xmm0
    ; frescale = -2*(||x||/||z||)/cos
    movss xmm0, [rsp + 4]
    divss xmm0, [rsp + 8]
    mulss xmm0, [rq_negone]
    mulss xmm0, [rq_two]
    divss xmm0, [rsp + 16]
    movss [r12 + RQ_FRESCALE], xmm0
    ; ferror = 2||x|| * sqrt(max(0,1-cos^2))/|cos| * eps0/sqrt(D-1)
    movss xmm0, [rsp + 16]
    mulss xmm0, xmm0
    movss xmm1, [rq_one]
    subss xmm1, xmm0
    xorps xmm2, xmm2
    comiss xmm1, xmm2
    jae .nonneg
    movaps xmm1, xmm2
.nonneg:
    sqrtss xmm1, xmm1
    movss xmm0, [rsp + 4]
    mulss xmm0, [rq_two]
    mulss xmm0, xmm1
    movss xmm1, [rsp + 16]
    andps xmm1, [rq_absmask]
    divss xmm0, xmm1
    mov eax, [rbx + RQ_PAD]
    dec eax
    cvtsi2ss xmm1, eax
    sqrtss xmm1, xmm1
    movss xmm2, [rq_eps0]
    divss xmm2, xmm1
    mulss xmm0, xmm2
    movss [r12 + RQ_FERROR], xmm0
    movss xmm0, [rsp + 4]
    movss [r12 + RQ_XNORM], xmm0
    mov dword [rbx + RQ_STATUS], RQ_OK
    xor eax, eax
    add rsp, 40
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = status; rdi=ctx, rsi=x, rdx=data.
rabitq_encode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov rbp, rsi
    mov [rsp + 24], rdx
    test rbx, rbx
    jz .bad_ret
    test rbp, rbp
    jz .bad_ctx
    test rdx, rdx
    jz .bad_ctx
    mov rax, [rdx + RQ_DATA_CODE]
    test rax, rax
    jz .bad_ctx
    mov r12d, [rbx + RQ_D]
    mov r14d, [rbx + RQ_PAD]
    cmp r12d, 2
    jb .bad_ctx
    mov rdi, [rbx + RQ_WORK]
    test rdi, rdi
    jz .bad_ctx
    mov rdi, rbp
    mov esi, r12d
    call rq_finite
    test eax, eax
    jz .nan

    ; Copy x and zero-pad to D.
    mov rdi, [rbx + RQ_WORK]
    mov rsi, rbp
    mov ecx, r12d
    rep movsd
    mov ecx, r14d
    sub ecx, r12d
    xor eax, eax
    rep stosd

    ; ||x||^2 and ||x||.
    mov rdi, rbp
    mov rsi, rbp
    mov edx, r12d
    call rq_dot
    movss [rsp + 0], xmm0           ; norm2
    sqrtss xmm1, xmm0
    movss [rsp + 4], xmm1           ; norm
    xorps xmm2, xmm2
    comiss xmm1, xmm2
    jbe .zero

    ; Quantize the inverse-rotated vector P^-1(x).
    mov rdi, rbx
    mov rsi, [rbx + RQ_WORK]
    call rq_inverse
    mov rax, [rsp + 24]
    mov r8, [rax + RQ_DATA_CODE]
    mov eax, [rbx + RQ_BITS]
    cmp eax, 1
    jne .multi

    ; One-bit code: clear ceil(D/8), pack sign bits, z = bit ? +0.5 : -0.5.
    mov rdi, r8
    mov ecx, r14d
    add ecx, 7
    shr ecx, 3
    xor eax, eax
    rep stosb
    mov r8, [rsp + 24]
    mov r8, [r8 + RQ_DATA_CODE]
    mov r9, [rbx + RQ_WORK]
    mov r10, [rbx + RQ_WORK2]
    xor r15d, r15d
.one_loop:
    cmp r15d, r14d
    jae .quant_done
    movss xmm0, [r9 + r15*4]
    xorps xmm1, xmm1
    comiss xmm0, xmm1
    jb .one_neg
    movss xmm2, [rq_half]
    mov edx, r15d
    shr edx, 3
    mov ecx, r15d
    and ecx, 7
    mov r11d, 1
    shl r11d, cl
    or byte [r8 + rdx], r11b
    movss [r10 + r15*4], xmm2
    jmp .one_next
.one_neg:
    movss xmm2, [rq_half]
    mulss xmm2, [rq_negone]
    movss [r10 + r15*4], xmm2
.one_next:
    inc r15d
    jmp .one_loop

.multi:
    ; Uniform B-bit scalar quantization of the rotated residual.
    mov eax, [rbx + RQ_BITS]
    mov [rsp + 44], eax
    mov ecx, r14d
    imul ecx, eax
    add ecx, 7
    shr ecx, 3
    mov rdi, r8
    xor eax, eax
    rep stosb
    mov r9, [rbx + RQ_WORK]
    xor ecx, ecx
    xorps xmm3, xmm3
.max_loop:
    cmp ecx, r14d
    jae .max_done
    movss xmm0, [r9 + rcx*4]
    andps xmm0, [rq_absmask]
    comiss xmm3, xmm0
    jae .max_next
    movaps xmm3, xmm0
.max_next:
    inc ecx
    jmp .max_loop
.max_done:
    mov eax, [rsp + 44]
    mov edx, 1
    mov ecx, eax
    shl edx, cl
    dec edx                         ; L-1
    mov [rsp + 48], edx
    mov eax, edx
    shr eax, 1
    cvtsi2ss xmm4, eax              ; half = (L-1)/2
    movss [rsp + 52], xmm4
    divss xmm3, xmm4
    movss [rsp + 56], xmm3          ; step = maxabs/half
    mov r8, [rsp + 24]
    mov r8, [r8 + RQ_DATA_CODE]
    mov r9, [rbx + RQ_WORK]
    mov r10, [rbx + RQ_WORK2]
    xor r15d, r15d
.m_loop:
    cmp r15d, r14d
    jae .quant_done
    movss xmm0, [r9 + r15*4]
    divss xmm0, [rsp + 56]
    addss xmm0, [rsp + 52]
    cvtss2si eax, xmm0
    test eax, eax
    jns .m_nonneg
    xor eax, eax
.m_nonneg:
    cmp eax, [rsp + 48]
    jbe .m_clamped
    mov eax, [rsp + 48]
.m_clamped:
    cvtsi2ss xmm1, eax
    subss xmm1, [rsp + 52]
    movss [r10 + r15*4], xmm1
    mov ecx, r15d
    imul ecx, [rsp + 44]
    mov r11d, ecx
    shr r11d, 3
    and ecx, 7
    mov esi, eax
    shl esi, cl
    or byte [r8 + r11], sil
    mov edi, ecx
    add edi, [rsp + 44]
    cmp edi, 8
    jbe .m_next
    shr esi, 8
    or byte [r8 + r11 + 1], sil
.m_next:
    inc r15d
    jmp .m_loop

.quant_done:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, [rsp + 24]
    movss xmm0, [rsp + 0]
    movss xmm1, [rsp + 4]
    call rq_finish_encode
    jmp .out

.zero:
    mov rdi, [rsp + 24]
    mov r15, [rdi + RQ_DATA_CODE]
    mov rdi, r15
    mov ecx, r14d
    imul ecx, [rbx + RQ_BITS]
    add ecx, 7
    shr ecx, 3
    xor eax, eax
    rep stosb
    mov r15, [rsp + 24]
    mov dword [r15 + RQ_XNORM], 0
    movss xmm0, [rq_one]
    movss [r15 + RQ_COS], xmm0
    mov dword [r15 + RQ_FRESCALE], 0
    mov dword [r15 + RQ_FADD], 0
    mov dword [r15 + RQ_FERROR], 0
    mov dword [rbx + RQ_STATUS], RQ_OK
    xor eax, eax
    jmp .out
.nan:
    mov dword [rbx + RQ_STATUS], RQ_ENAN
    mov eax, RQ_ENAN
    jmp .out
.bad_ctx:
    test rbx, rbx
    jz .bad_ret
    mov dword [rbx + RQ_STATUS], RQ_EINVAL
.bad_ret:
    mov eax, RQ_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = status; rdi=ctx, rsi=q, rdx=qctx.
rabitq_prepare_query:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    test rbx, rbx
    jz .bad_ret
    test rbp, rbp
    jz .bad
    test r12, r12
    jz .bad
    mov r13d, [rbx + RQ_D]
    cmp r13d, 2
    jb .bad
    mov rax, [r12 + RQ_QHAT]
    test rax, rax
    jz .bad
    mov rax, [r12 + RQ_QWORK]
    test rax, rax
    jz .bad
    mov rdi, rbp
    mov esi, r13d
    call rq_finite
    test eax, eax
    jz .nan

    ; Copy q and zero-pad.
    mov rdi, [r12 + RQ_QWORK]
    mov rsi, rbp
    mov ecx, r13d
    rep movsd
    ; zero pad from d to D
    mov eax, [rbx + RQ_PAD]
    sub eax, r13d
    mov ecx, eax
    xor eax, eax
    rep stosd

    ; qnorm2 and qnorm from original q.
    mov rdi, rbp
    mov rsi, rbp
    mov edx, r13d
    call rq_dot
    movss [r12 + RQ_QNORM2], xmm0
    sqrtss xmm1, xmm0
    movss [r12 + RQ_QNORM], xmm1

    ; qhat = P^-1(q).
    mov rdi, rbx
    mov rsi, [r12 + RQ_QWORK]
    call rq_inverse
    mov rdi, [r12 + RQ_QHAT]
    mov rsi, [r12 + RQ_QWORK]
    mov ecx, [rbx + RQ_PAD]
    rep movsd

    ; qsum = sum(qhat).
    mov rdi, [r12 + RQ_QHAT]
    mov ecx, [rbx + RQ_PAD]
    xorps xmm0, xmm0
    xor eax, eax
.sum_loop:
    cmp eax, ecx
    jae .sum_done
    addss xmm0, [rdi + rax*4]
    inc eax
    jmp .sum_loop
.sum_done:
    movss [r12 + RQ_QSUM], xmm0
    mov dword [r12 + RQ_QREADY], 1
    xor eax, eax
    jmp .out
.nan:
    mov eax, RQ_ENAN
    jmp .out
.bad:
    mov eax, RQ_EINVAL
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_ret:
    mov eax, RQ_EINVAL
    jmp .out

; xmm0 = estimate; eax = 0 or RQ_EINVAL.  rdi=ctx, rsi=qctx, rdx=data.
rabitq_estimate_l2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r12, r12
    jz .bad
    cmp dword [rbp + RQ_QREADY], 1
    jne .bad
    mov r9, [r12 + RQ_DATA_CODE]
    test r9, r9
    jz .bad
    mov r11d, [rbx + RQ_PAD]
    mov r8, [rbp + RQ_QHAT]
    mov r14d, [rbx + RQ_BITS]
    xorps xmm0, xmm0               ; ip
    xor r15d, r15d
    cmp r14d, 1
    jne .multi

.bit_loop:
    cmp r15d, r11d
    jae .bits_done
    mov edx, r15d
    shr edx, 3
    movzx edx, byte [r9 + rdx]
    mov ecx, r15d
    and ecx, 7
    mov r10d, 1
    shl r10d, cl
    test edx, r10d
    jz .bit_next
    movss xmm1, [r8 + r15*4]
    addss xmm0, xmm1
.bit_next:
    inc r15d
    jmp .bit_loop

.multi:
    mov r13d, 1
    mov ecx, r14d
    shl r13d, cl
    dec r13d                       ; L-1
.m_loop:
    cmp r15d, r11d
    jae .multi_done
    mov eax, r15d
    imul eax, r14d
    mov edx, eax
    shr edx, 3                     ; byte index
    and eax, 7
    mov edi, eax                   ; shift
    movzx esi, byte [r9 + rdx]
    mov ecx, edi
    shr esi, cl
    mov ecx, edi
    add ecx, r14d
    cmp ecx, 8
    jbe .m_masked
    movzx eax, byte [r9 + rdx + 1]
    mov ecx, 8
    sub ecx, edi
    shl eax, cl
    or esi, eax
.m_masked:
    and esi, r13d
    cvtsi2ss xmm1, esi
    mulss xmm1, [r8 + r15*4]
    addss xmm0, xmm1
    inc r15d
    jmp .m_loop
.multi_done:
    cvtsi2ss xmm2, r13d
    mulss xmm2, [rq_half]
    movss xmm1, [rbp + RQ_QSUM]
    mulss xmm1, xmm2
    subss xmm0, xmm1
    jmp .apply

.bits_done:
    ; c_B = -0.5 for one-bit codes.
    movss xmm1, [rbp + RQ_QSUM]
    mulss xmm1, [rq_half]
    subss xmm0, xmm1
.apply:
    mulss xmm0, [r12 + RQ_FRESCALE]
    addss xmm0, [r12 + RQ_FADD]
    addss xmm0, [rbp + RQ_QNORM2]
    xor eax, eax
    jmp .out
.bad:
    mov eax, RQ_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; xmm0 = ferror * ||q||.  rdi=ctx, rsi=qctx, rdx=data.
rabitq_error:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp dword [rsi + RQ_QREADY], 1
    jne .bad
    movss xmm0, [rdx + RQ_FERROR]
    mulss xmm0, [rsi + RQ_QNORM]
    xor eax, eax
    ret
.bad:
    xorps xmm0, xmm0
    mov eax, RQ_EINVAL
    ret

section '.rodata' align 16
rq_one:     dd 1.0
rq_half:    dd 0.5
rq_two:     dd 2.0
rq_negone:  dd -1.0
rq_eps0:    dd 1.9
align 16
rq_absmask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

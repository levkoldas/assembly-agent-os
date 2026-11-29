include 'transform2d_f32.inc'

format ELF64
use64

section '.rodata' align 16
tr_half: dd 0x3f000000
tr_one:  dd 0x3f800000

section '.text' executable

public transform2d_mul_f32
public transform2d_invert_f32
public image_warp_affine_premul_f32

; rdi=out, rsi=a, rdx=b
transform2d_mul_f32:
    movss xmm0, [rsi + TR_A]
    movss xmm1, [rsi + TR_B]
    movss xmm2, [rsi + TR_C]
    movss xmm3, [rsi + TR_D]
    movss xmm4, [rsi + TR_E]
    movss xmm5, [rsi + TR_F]
    movss xmm6, [rdx + TR_A]
    movss xmm7, [rdx + TR_B]
    movss xmm8, [rdx + TR_C]
    movss xmm9, [rdx + TR_D]
    movss xmm10, [rdx + TR_E]
    movss xmm11, [rdx + TR_F]

    movaps xmm12, xmm0
    mulss xmm12, xmm6
    movaps xmm13, xmm2
    mulss xmm13, xmm7
    addss xmm12, xmm13
    movss [rdi + TR_A], xmm12

    movaps xmm12, xmm1
    mulss xmm12, xmm6
    movaps xmm13, xmm3
    mulss xmm13, xmm7
    addss xmm12, xmm13
    movss [rdi + TR_B], xmm12

    movaps xmm12, xmm0
    mulss xmm12, xmm8
    movaps xmm13, xmm2
    mulss xmm13, xmm9
    addss xmm12, xmm13
    movss [rdi + TR_C], xmm12

    movaps xmm12, xmm1
    mulss xmm12, xmm8
    movaps xmm13, xmm3
    mulss xmm13, xmm9
    addss xmm12, xmm13
    movss [rdi + TR_D], xmm12

    movaps xmm12, xmm0
    mulss xmm12, xmm10
    movaps xmm13, xmm2
    mulss xmm13, xmm11
    addss xmm12, xmm13
    addss xmm12, xmm4
    movss [rdi + TR_E], xmm12

    movaps xmm12, xmm1
    mulss xmm12, xmm10
    movaps xmm13, xmm3
    mulss xmm13, xmm11
    addss xmm12, xmm13
    addss xmm12, xmm5
    movss [rdi + TR_F], xmm12

    xor eax, eax
    ret

; rdi=out, rsi=in
transform2d_invert_f32:
    movss xmm0, [rsi + TR_A]
    movss xmm1, [rsi + TR_B]
    movss xmm2, [rsi + TR_C]
    movss xmm3, [rsi + TR_D]
    movss xmm4, [rsi + TR_E]
    movss xmm5, [rsi + TR_F]
    movaps xmm6, xmm0
    mulss xmm6, xmm3
    movaps xmm7, xmm1
    mulss xmm7, xmm2
    subss xmm6, xmm7                   ; det
    xorps xmm7, xmm7
    ucomiss xmm6, xmm7
    je .singular
    jp .singular
    movd eax, xmm6
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    je .singular

    ; a' = d/det, b' = -b/det, c' = -c/det, d' = a/det.
    movaps xmm12, xmm3
    divss xmm12, xmm6
    movss [rdi + TR_A], xmm12
    movaps xmm12, xmm1
    xorps xmm7, xmm7
    subss xmm7, xmm12
    divss xmm7, xmm6
    movss [rdi + TR_B], xmm7
    movaps xmm12, xmm2
    xorps xmm7, xmm7
    subss xmm7, xmm12
    divss xmm7, xmm6
    movss [rdi + TR_C], xmm7
    movaps xmm12, xmm0
    divss xmm12, xmm6
    movss [rdi + TR_D], xmm12

    ; e' = (c*f - d*e)/det
    movaps xmm12, xmm2
    mulss xmm12, xmm5
    movaps xmm13, xmm3
    mulss xmm13, xmm4
    subss xmm12, xmm13
    divss xmm12, xmm6
    movss [rdi + TR_E], xmm12

    ; f' = (b*e - a*f)/det
    movaps xmm12, xmm1
    mulss xmm12, xmm4
    movaps xmm13, xmm0
    mulss xmm13, xmm5
    subss xmm12, xmm13
    divss xmm12, xmm6
    movss [rdi + TR_F], xmm12

    xor eax, eax
    ret
.singular:
    mov eax, TRANSFORM_EINVAL
    ret

; rdi=warp context
image_warp_affine_premul_f32:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + W_DST]
    test rax, rax
    jz .invalid
    mov rax, [rdi + W_SRC]
    test rax, rax
    jz .invalid
    mov rax, [rdi + W_DST_W]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + W_DST_H]
    test rcx, rcx
    jz .invalid
    mov rcx, [rdi + W_SRC_W]
    test rcx, rcx
    jz .invalid
    mov rcx, [rdi + W_SRC_H]
    test rcx, rcx
    jz .invalid
    mov rax, [rdi + W_DST_W]
    cmp [rdi + W_DST_STRIDE], rax
    jb .invalid
    mov rax, [rdi + W_SRC_W]
    cmp [rdi + W_SRC_STRIDE], rax
    jb .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi

    movss xmm8, [rbx + W_INV + TR_A]
    movss xmm9, [rbx + W_INV + TR_B]
    movss xmm10, [rbx + W_INV + TR_C]
    movss xmm11, [rbx + W_INV + TR_D]
    movss xmm12, [rbx + W_INV + TR_E]
    movss xmm13, [rbx + W_INV + TR_F]

    mov rax, [rbx + W_SRC_W]
    cvtsi2ss xmm6, rax
    movaps xmm0, xmm6
    subss xmm0, [tr_one]
    movss [rsp], xmm0                  ; source width - 1
    mov rax, [rbx + W_SRC_H]
    cvtsi2ss xmm7, rax
    movaps xmm0, xmm7
    subss xmm0, [tr_one]
    movss [rsp + 8], xmm0              ; source height - 1

    mov r10, [rbx + W_DST]
    mov r15, [rbx + W_DST_STRIDE]
    shl r15, 4                         ; destination row stride in bytes
    mov r11, [rbx + W_SRC]

    xor r8d, r8d                       ; y
.row:
    cmp r8, [rbx + W_DST_H]
    jae .ok
    mov rax, r8
    imul rax, r15
    add rax, r10
    mov [rsp + 16], rax                ; destination row base
    cvtsi2ss xmm7, r8
    addss xmm7, [tr_half]              ; y + 0.5

    xor r9d, r9d                       ; x
.col:
    cmp r9, [rbx + W_DST_W]
    jae .next_row
    cvtsi2ss xmm0, r9
    addss xmm0, [tr_half]              ; x + 0.5

    ; sx = a*x + c*y + e
    movaps xmm2, xmm8
    mulss xmm2, xmm0
    movaps xmm4, xmm10
    mulss xmm4, xmm7
    addss xmm2, xmm4
    addss xmm2, xmm12
    ; sy = b*x + d*y + f
    movaps xmm3, xmm9
    mulss xmm3, xmm0
    movaps xmm4, xmm11
    mulss xmm4, xmm7
    addss xmm3, xmm4
    addss xmm3, xmm13

    movaps xmm4, xmm2
    subss xmm4, [tr_half]              ; u = sx - 0.5
    movaps xmm5, xmm3
    subss xmm5, [tr_half]              ; v = sy - 0.5
    xorps xmm0, xmm0
    comiss xmm4, xmm0
    jb .outside
    comiss xmm5, xmm0
    jb .outside
    comiss xmm4, [rsp]
    ja .outside
    comiss xmm5, [rsp + 8]
    ja .outside

    movaps xmm14, xmm4
    movaps xmm15, xmm5
    cvttss2si rax, xmm4                ; ix
    cvttss2si rbp, xmm5                ; iy
    cvtsi2ss xmm4, rax
    subss xmm14, xmm4                  ; fx
    cvtsi2ss xmm5, rbp
    subss xmm15, xmm5                  ; fy

    mov rcx, [rbx + W_SRC_STRIDE]
    mov rdx, rbp
    imul rdx, rcx
    add rdx, rax
    shl rdx, 4
    lea rsi, [r11 + rdx]               ; p00

    movups xmm0, [rsi]
    mov rcx, [rbx + W_SRC_W]
    lea rdx, [rax + 1]
    cmp rdx, rcx
    jae .zero_p10
    movups xmm1, [rsi + 16]
    jmp .have_p10
.zero_p10:
    pxor xmm1, xmm1
.have_p10:
    lea rdx, [rbp + 1]
    cmp rdx, [rbx + W_SRC_H]
    jae .zero_bottom
    mov rcx, [rbx + W_SRC_STRIDE]
    shl rcx, 4
    lea rdi, [rsi + rcx]
    movups xmm2, [rdi]
    mov rcx, [rbx + W_SRC_W]
    lea rdx, [rax + 1]
    cmp rdx, rcx
    jae .zero_p11
    movups xmm3, [rdi + 16]
    jmp .blend
.zero_p11:
    pxor xmm3, xmm3
    jmp .blend
.zero_bottom:
    pxor xmm2, xmm2
    pxor xmm3, xmm3

.blend:
    movss xmm4, [tr_one]
    subss xmm4, xmm14
    shufps xmm4, xmm4, 0
    movaps xmm5, xmm14
    shufps xmm5, xmm5, 0
    mulps xmm0, xmm4
    mulps xmm1, xmm5
    addps xmm0, xmm1
    mulps xmm2, xmm4
    mulps xmm3, xmm5
    addps xmm2, xmm3
    movss xmm4, [tr_one]
    subss xmm4, xmm15
    shufps xmm4, xmm4, 0
    movaps xmm5, xmm15
    shufps xmm5, xmm5, 0
    mulps xmm0, xmm4
    mulps xmm2, xmm5
    addps xmm0, xmm2
    jmp .store

.outside:
    pxor xmm0, xmm0
.store:
    mov rcx, r9
    shl rcx, 4
    add rcx, [rsp + 16]
    movups [rcx], xmm0
    inc r9
    jmp .col
.next_row:
    inc r8
    jmp .row

.ok:
    xor eax, eax
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, TRANSFORM_EINVAL
    ret

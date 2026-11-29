include 'ray_triangle_f32.inc'

format ELF64
use64

section '.rodata' align 16
rt_abs:  dq 0x7fffffffffffffff, 0
rt_sign: dq 0x8000000000000000, 0
rt_one:  dq 0x3ff0000000000000

section '.text' executable

public ray_triangle_f32

macro RT_XFORM base, dst {
    movss xmm0, [rbx + base + r8 * 4]
    cvtss2sd xmm0, xmm0
    subsd xmm0, [rsp + 24 + r8 * 8]
    movss xmm1, [rbx + base + r10 * 4]
    cvtss2sd xmm1, xmm1
    subsd xmm1, [rsp + 24 + r10 * 8]
    movaps xmm2, xmm1
    mulsd xmm2, xmm10
    addsd xmm0, xmm2
    movsd [rsp + dst], xmm0

    movss xmm3, [rbx + base + r9 * 4]
    cvtss2sd xmm3, xmm3
    subsd xmm3, [rsp + 24 + r9 * 8]
    movaps xmm2, xmm1
    mulsd xmm2, xmm11
    addsd xmm3, xmm2
    movsd [rsp + dst + 8], xmm3

    mulsd xmm1, xmm12
    movsd [rsp + dst + 16], xmm1
}

; rdi=context
ray_triangle_f32:
    test rdi, rdi
    jz .invalid
    movsd xmm0, [rdi + RT_TMIN]
    movsd xmm1, [rdi + RT_TMAX]
    ucomisd xmm0, xmm1
    ja .invalid
    jp .invalid

    push rbx
    sub rsp, 120
    mov rbx, rdi

    ; Ray direction and origin as doubles.
    movss xmm0, [rbx + RT_DIR]
    cvtss2sd xmm0, xmm0
    movsd [rsp], xmm0
    movss xmm0, [rbx + RT_DIR + 4]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 8], xmm0
    movss xmm0, [rbx + RT_DIR + 8]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 16], xmm0
    movss xmm0, [rbx + RT_ORIGIN]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 24], xmm0
    movss xmm0, [rbx + RT_ORIGIN + 4]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 32], xmm0
    movss xmm0, [rbx + RT_ORIGIN + 8]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 40], xmm0

    ; kz = largest |direction| component.
    xor r10d, r10d
    movsd xmm3, [rsp]
    andpd xmm3, [rt_abs]
    movaps xmm4, xmm3
    movsd xmm3, [rsp + 8]
    andpd xmm3, [rt_abs]
    comisd xmm3, xmm4
    jbe .kz_1_done
    mov r10d, 1
    movaps xmm4, xmm3
.kz_1_done:
    movsd xmm3, [rsp + 16]
    andpd xmm3, [rt_abs]
    comisd xmm3, xmm4
    jbe .kz_2_done
    mov r10d, 2
.kz_2_done:

    movsd xmm3, [rsp + r10 * 8]
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    je .miss
    jp .miss

    lea r8d, [r10d + 1]
    cmp r8d, 3
    jb .kx_ok
    xor r8d, r8d
.kx_ok:
    lea r9d, [r8d + 1]
    cmp r9d, 3
    jb .ky_ok
    xor r9d, r9d
.ky_ok:
    ucomisd xmm3, xmm4
    jae .positive_z
    xchg r8, r9
    jmp .shear
.positive_z:
    ; Direction z is positive; permutation is already oriented.
.shear:
    ; Sx = -D[kx]/D[kz], Sy = -D[ky]/D[kz], Sz = 1/D[kz].
    movsd xmm10, [rsp + r8 * 8]
    xorpd xmm10, [rt_sign]
    divsd xmm10, xmm3
    movsd xmm11, [rsp + r9 * 8]
    xorpd xmm11, [rt_sign]
    divsd xmm11, xmm3
    movsd xmm12, [rt_one]
    divsd xmm12, xmm3

    RT_XFORM RT_A, 48
    RT_XFORM RT_B, 72
    RT_XFORM RT_C, 96

    ; Edge functions in projected 2D.
    movsd xmm0, [rsp + 72]             ; bx
    mulsd xmm0, [rsp + 104]            ; bx*cy
    movsd xmm1, [rsp + 80]             ; by
    mulsd xmm1, [rsp + 96]             ; by*cx
    subsd xmm0, xmm1                   ; e0
    movsd xmm1, [rsp + 96]             ; cx
    mulsd xmm1, [rsp + 56]             ; cx*ay
    movsd xmm2, [rsp + 104]            ; cy
    mulsd xmm2, [rsp + 48]             ; cy*ax
    subsd xmm1, xmm2                   ; e1
    movsd xmm2, [rsp + 48]             ; ax
    mulsd xmm2, [rsp + 80]             ; ax*by
    movsd xmm3, [rsp + 56]             ; ay
    mulsd xmm3, [rsp + 72]             ; ay*bx
    subsd xmm2, xmm3                   ; e2

    xor r11d, r11d
    xorpd xmm6, xmm6
    comisd xmm0, xmm6
    jb .e0_neg
    ja .e0_pos
    jmp .check_e1
.e0_neg:
    or r11d, 1
    jmp .check_e1
.e0_pos:
    or r11d, 2
.check_e1:
    comisd xmm1, xmm6
    jb .e1_neg
    ja .e1_pos
    jmp .check_e2
.e1_neg:
    or r11d, 1
    jmp .check_e2
.e1_pos:
    or r11d, 2
.check_e2:
    comisd xmm2, xmm6
    jb .e2_neg
    ja .e2_pos
    jmp .check_signs
.e2_neg:
    or r11d, 1
    jmp .check_signs
.e2_pos:
    or r11d, 2
.check_signs:
    cmp r11d, 3
    je .miss
    movsd xmm6, xmm0
    addsd xmm6, xmm1
    addsd xmm6, xmm2                   ; det
    movaps xmm10, xmm1                 ; e1
    movaps xmm11, xmm2                 ; e2
    xorpd xmm7, xmm7
    ucomisd xmm6, xmm7
    je .miss
    jp .miss

    movsd xmm3, [rsp + 64]             ; az
    mulsd xmm0, xmm3
    movsd xmm3, [rsp + 88]             ; bz
    mulsd xmm1, xmm3
    addsd xmm0, xmm1
    movsd xmm3, [rsp + 112]            ; cz
    mulsd xmm2, xmm3
    addsd xmm0, xmm2                   ; T
    divsd xmm0, xmm6                   ; t
    movsd xmm8, [rbx + RT_TMIN]
    movsd xmm9, [rbx + RT_TMAX]
    comisd xmm0, xmm8
    jb .miss
    comisd xmm0, xmm9
    ja .miss

    divsd xmm10, xmm6
    divsd xmm11, xmm6
    movsd [rbx + RT_OUT_T], xmm0
    movsd [rbx + RT_OUT_U], xmm10
    movsd [rbx + RT_OUT_V], xmm11
    mov eax, 1
    jmp .done

.miss:
    xor eax, eax
.done:
    add rsp, 120
    pop rbx
    ret
.invalid:
    mov eax, 2
    ret

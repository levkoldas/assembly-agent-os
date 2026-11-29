; f64.asm - SSE2 natural log and exponential for non-vectorized callers.
;
; f64_ln uses the atanh series on the reduced mantissa:
;   ln(x) = e*ln2 + 2*z*(1 + z^2/3 + z^4/5 + ...), z=(f-1)/(f+1).
; On [1,2) the remainder after the z^11 term is below one ulp for double.
;
; f64_exp reduces by k=round(x/ln2) and evaluates the degree-8 Taylor
; polynomial on |r|<=ln2/2, then scales by an exact power of two.

format ELF64
use64

include 'f64.inc'

public f64_ln
public f64_exp
public f64_sin
public f64_cos
public f64_atan
public f64_from_u64

section '.text' executable

f64_ln:
    ucomisd xmm0, [f64_zero]
    jbe .domain
    movq rax, xmm0
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7FF
    sub ecx, 1023
    mov rdx, 0x000FFFFFFFFFFFFF
    and rax, rdx
    mov rdx, 0x3FF0000000000000
    or rax, rdx
    movq xmm1, rax
    movsd xmm2, xmm1
    subsd xmm2, [f64_one]
    movsd xmm3, xmm1
    addsd xmm3, [f64_one]
    divsd xmm2, xmm3
    movsd xmm4, xmm2
    mulsd xmm4, xmm4
    movsd xmm5, [f64_inv21]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv19]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv17]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv15]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv13]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv11]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv9]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv7]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv5]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_inv3]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_one]
    mulsd xmm2, xmm5
    addsd xmm2, xmm2
    cvtsi2sd xmm6, ecx
    mulsd xmm6, [f64_ln2]
    addsd xmm2, xmm6
    movsd xmm0, xmm2
    ret
.domain:
    mov rax, 0x7FF8000000000000
    movq xmm0, rax
    ret

f64_exp:
    movsd xmm1, xmm0
    mulsd xmm1, [f64_log2e]
    cvtsd2si rax, xmm1              ; nearest k
    cvtsi2sd xmm2, rax
    movsd xmm3, xmm2
    mulsd xmm3, [f64_ln2_hi]
    subsd xmm0, xmm3
    movsd xmm3, xmm2
    mulsd xmm3, [f64_ln2_lo]
    subsd xmm0, xmm3                ; r in [-ln2/2, ln2/2]
    movsd xmm1, [f64_c10]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c9]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c8]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c7]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c6]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c5]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c4]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c3]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_c2]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_one]
    mulsd xmm1, xmm0
    addsd xmm1, [f64_one]
    ; 2^k
    add rax, 1023
    shl rax, 52
    movq xmm2, rax
    mulsd xmm1, xmm2
    movsd xmm0, xmm1
    ret

; f64_from_u64(rax) -> xmm0 nearest double.
f64_from_u64:
    test rax, rax
    js .high
    cvtsi2sd xmm0, rax
    ret
.high:
    mov rcx, rax
    and ecx, 1
    shr rax, 1
    cvtsi2sd xmm0, rax
    addsd xmm0, xmm0
    test ecx, ecx
    jz .done
    addsd xmm0, [f64_one]
.done:
    ret

; f64_sin(xmm0) -> xmm0
f64_sin:
    call f64_sincos_core
    ret

; f64_cos(xmm0) -> xmm0
f64_cos:
    call f64_sincos_core
    movsd xmm0, xmm1
    ret

; core: xmm0=x, returns xmm0=sin(x), xmm1=cos(x)
f64_sincos_core:
    movsd xmm8, xmm0
    movsd xmm1, xmm0
    mulsd xmm1, [f64_two_over_pi]
    cvtsd2si rax, xmm1
    cvtsi2sd xmm2, rax
    movsd xmm3, xmm2
    mulsd xmm3, [f64_pio2_hi]
    subsd xmm8, xmm3
    movsd xmm3, xmm2
    mulsd xmm3, [f64_pio2_lo]
    subsd xmm8, xmm3
    movsd xmm3, xmm2
    mulsd xmm3, [f64_pio2_lo2]
    subsd xmm8, xmm3
    movsd xmm4, xmm8
    mulsd xmm4, xmm4
    movsd xmm5, [f64_sin_c15]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c13]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c11]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c9]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c7]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c5]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_sin_c3]
    mulsd xmm5, xmm4
    addsd xmm5, [f64_one]
    mulsd xmm5, xmm8
    movsd xmm6, [f64_cos_c14]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c12]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c10]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c8]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c6]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c4]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_cos_c2]
    mulsd xmm6, xmm4
    addsd xmm6, [f64_one]
    and eax, 3
    cmp eax, 0
    je .q0
    cmp eax, 1
    je .q1
    cmp eax, 2
    je .q2
    movsd xmm0, xmm6
    xorpd xmm0, [f64_sign]
    movsd xmm1, xmm5
    ret
.q0:
    movsd xmm0, xmm5
    movsd xmm1, xmm6
    ret
.q1:
    movsd xmm0, xmm6
    movsd xmm1, xmm5
    xorpd xmm1, [f64_sign]
    ret
.q2:
    movsd xmm0, xmm5
    xorpd xmm0, [f64_sign]
    movsd xmm1, xmm6
    xorpd xmm1, [f64_sign]
    ret

; f64_atan(xmm0) -> xmm0
f64_atan:
    movsd xmm8, xmm0
    movq rax, xmm0
    mov rcx, [f64_abs_mask]
    and rax, rcx
    movq xmm1, rax
    movsd xmm2, [f64_one]
    ucomisd xmm1, xmm2
    ja .atan_big
    movsd xmm2, [f64_tan_pi8]
    ucomisd xmm1, xmm2
    ja .atan_medium
    movsd xmm0, xmm1
    call f64_atan_poly
    jmp .atan_sign
.atan_medium:
    movsd xmm0, xmm1
    subsd xmm0, [f64_one]
    movsd xmm2, xmm1
    addsd xmm2, [f64_one]
    divsd xmm0, xmm2
    call f64_atan_poly
    addsd xmm0, [f64_pi4]
    jmp .atan_sign
.atan_big:
    movsd xmm0, [f64_one]
    divsd xmm0, xmm1
    movsd xmm2, [f64_tan_pi8]
    ucomisd xmm0, xmm2
    jbe .atan_big_small
    movsd xmm2, xmm0
    subsd xmm2, [f64_one]
    movsd xmm3, xmm0
    addsd xmm3, [f64_one]
    divsd xmm2, xmm3
    movsd xmm0, xmm2
    call f64_atan_poly
    addsd xmm0, [f64_pi4]
    jmp .atan_big_result
.atan_big_small:
    call f64_atan_poly
.atan_big_result:
    movsd xmm1, [f64_pio2_hi]
    addsd xmm1, [f64_pio2_lo]
    subsd xmm1, xmm0
    movsd xmm0, xmm1
.atan_sign:
    movq rax, xmm8
    test rax, rax
    jns .atan_done
    xorpd xmm0, [f64_sign]
.atan_done:
    ret

; atan(t) for |t| <= tan(pi/8)
f64_atan_poly:
    movsd xmm1, xmm0
    mulsd xmm1, xmm0
    movsd xmm2, [f64_atan_c39]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c37]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c35]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c33]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c31]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c29]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c27]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c25]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c23]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c21]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c19]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c17]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c15]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c13]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c11]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c9]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c7]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c5]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_atan_c3]
    mulsd xmm2, xmm1
    addsd xmm2, [f64_one]
    mulsd xmm0, xmm2
    ret

section '.rodata' align 16
f64_zero:   dq 0x0000000000000000
f64_abs_mask: dq 0x7FFFFFFFFFFFFFFF
f64_tan_pi8: dq 0x3FDA827999FCEF32
f64_pi4:     dq 0x3FE921FB54442D18
f64_atan_c3:  dq 0xBFD5555555555555
f64_atan_c5:  dq 0x3FC999999999999A
f64_atan_c7:  dq 0xBFC2492492492492
f64_atan_c9:  dq 0x3FBC71C71C71C71C
f64_atan_c11: dq 0xBFB745D1745D1746
f64_atan_c13: dq 0x3FB3B13B13B13B14
f64_atan_c15: dq 0xBFB1111111111111
f64_atan_c17: dq 0x3FAE1E1E1E1E1E1E
f64_atan_c19: dq 0xBFAAF286BCA1AF28
f64_atan_c21: dq 0x3FA8618618618618
f64_atan_c23: dq 0xBFA642C8590B2164
f64_atan_c25: dq 0x3FA47AE147AE147B
f64_atan_c27: dq 0xBFA2F684BDA12F68
f64_atan_c29: dq 0x3FA1A7B9611A7B96
f64_atan_c31: dq 0xBFA0842108421084
f64_atan_c33: dq 0x3F9F07C1F07C1F08
f64_atan_c35: dq 0xBF9D41D41D41D41D
f64_atan_c37: dq 0x3F9BACF914C1BAD0
f64_atan_c39: dq 0xBF9A41A41A41A41A
f64_two_over_pi: dq 0x3FE45F306DC9C883
f64_pio2_hi: dq 0x3FF921FB54442D18
f64_pio2_lo: dq 0x3C91A62633145C07
f64_pio2_lo2: dq 0xB91F1976B7ED8FBC
f64_sin_c3:  dq 0xBFC5555555555555
f64_sin_c5:  dq 0x3F81111111111111
f64_sin_c7:  dq 0xBF2A01A01A01A01A
f64_sin_c9:  dq 0x3EC71DE3A556C734
f64_sin_c11: dq 0xBE5AE64567F544E4
f64_sin_c13: dq 0x3DE6124613A86D09
f64_sin_c15: dq 0xBD6AE7F3E733B81F
f64_cos_c2:  dq 0xBFE0000000000000
f64_cos_c4:  dq 0x3FA5555555555555
f64_cos_c6:  dq 0xBF56C16C16C16C17
f64_cos_c8:  dq 0x3EFA01A01A01A01A
f64_cos_c10: dq 0xBE927E4FB7789F5C
f64_cos_c12: dq 0x3E21EED8EFF8D898
f64_cos_c14: dq 0xBDA93974A8C07C9D
align 16
f64_sign:    dq 0x8000000000000000, 0
f64_one:    dq 0x3FF0000000000000
f64_ln2:    dq 0x3FE62E42FEFA39EF
f64_ln2_hi: dq 0x3FE62E42FEFA0000
f64_ln2_lo: dq 0x3D7CF78000000000
f64_log2e:  dq 0x3FF71547652B82FE
f64_inv3:   dq 0x3FD5555555555555
f64_inv5:   dq 0x3FC999999999999A
f64_inv7:   dq 0x3FC2492492492492
f64_inv9:   dq 0x3FBC71C71C71C71C
f64_inv11:  dq 0x3FB745D1745D1746
f64_inv13:  dq 0x3FB3B13B13B13B14
f64_inv15:  dq 0x3FB1111111111111
f64_inv17:  dq 0x3FAE1E1E1E1E1E1E
f64_inv19:  dq 0x3FAAF286BCA1AF28
f64_inv21:  dq 0x3FA8618618618618
; exp polynomial coefficients c10..c1, then multiply by r and add 1.
f64_c9:     dq 0x3EC71DE3A556C734
f64_c10:    dq 0x3E927E4FB7789F5C
; exp polynomial coefficients c8..c1, then multiply by r and add 1.
f64_c2:     dq 0x3FE0000000000000
f64_c3:     dq 0x3FC5555555555555
f64_c4:     dq 0x3FA5555555555555
f64_c5:     dq 0x3F81111111111111
f64_c6:     dq 0x3F56C16C16C16C17
f64_c7:     dq 0x3F2A01A01A01A01A
f64_c8:     dq 0x3EFA01A01A01A01A

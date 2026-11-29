; reduce_f64.asm - Neumaier-compensated sum, dot and Euclidean norm.
;
; The compensation branch preserves both large-first and small-first
; accumulation orders, unlike plain Kahan on a large cancellation sequence.

format ELF64
use64

include 'reduce_f64.inc'

public reduce_sum_f64
public reduce_dot_f64
public reduce_norm_f64

macro COMP_ADD {
    local .big, .done
    movsd xmm3, xmm0
    addsd xmm3, xmm2                 ; t = sum + term
    movsd xmm4, xmm0
    andpd xmm4, [r_abs_mask]
    movsd xmm5, xmm2
    andpd xmm5, [r_abs_mask]
    ucomisd xmm4, xmm5
    jb .big
    movsd xmm4, xmm0
    subsd xmm4, xmm3
    addsd xmm4, xmm2
    addsd xmm1, xmm4
    jmp .done
.big:
    movsd xmm4, xmm2
    subsd xmm4, xmm3
    addsd xmm4, xmm0
    addsd xmm1, xmm4
.done:
    movsd xmm0, xmm3
}

section '.text' executable

reduce_sum_f64:
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor rcx, rcx
.loop:
    cmp rcx, rsi
    jae .done
    movsd xmm2, [rdi + rcx*8]
    COMP_ADD
    inc rcx
    jmp .loop
.done:
    addsd xmm0, xmm1
    movq rax, xmm0
    ret

reduce_dot_f64:
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor rcx, rcx
.loop:
    cmp rcx, rdx
    jae .done
    movsd xmm2, [rdi + rcx*8]
    mulsd xmm2, [rsi + rcx*8]
    COMP_ADD
    inc rcx
    jmp .loop
.done:
    addsd xmm0, xmm1
    movq rax, xmm0
    ret

reduce_norm_f64:
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor rcx, rcx
.loop:
    cmp rcx, rsi
    jae .root
    movsd xmm2, [rdi + rcx*8]
    mulsd xmm2, xmm2
    COMP_ADD
    inc rcx
    jmp .loop
.root:
    addsd xmm0, xmm1
    sqrtsd xmm0, xmm0
    movq rax, xmm0
    ret

section '.rodata' align 16
r_abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

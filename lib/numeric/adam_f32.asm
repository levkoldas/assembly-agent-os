; Adam optimiser update for f32 parameter vectors.
;
;   adam_step_f32(rdi=params, rsi=grads, rdx=first_moment, rcx=second_moment,
;                 r8d=count, xmm0=learning_rate, xmm1=beta1, xmm2=beta2,
;                 xmm3=epsilon, r9d=step) -> eax 0/1
;
; All arrays hold count single-precision elements and must be non-null and
; distinct. step is the 1-based update count used for bias correction. The
; function performs the standard Adam update in place:
;
;   m <- b1*m + (1-b1)*g
;   v <- b2*v + (1-b2)*g^2
;   p <- p - lr*(m/(1-b1^t)) / (sqrt(v/(1-b2^t)) + eps)
;
; beta powers use exponentiation by squaring, so cost is O(count + log t)
; with no allocation. Returns 1 for a null array, zero count, zero step or a
; bias-correction denominator of zero.

format ELF64

section '.text' executable

public adam_step_f32

adam_step_f32:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 test r8d, r8d
 jz .bad
 test r9d, r9d
 jz .bad
 push rbx
 mov ebx, r8d

 ; b1^t and b2^t by squaring.
 movss xmm4, xmm1
 movss xmm5, xmm2
 movss xmm10, [adam_one]
 movss xmm11, [adam_one]
 mov eax, r9d
.pow:
 test eax, eax
 jz .pow_done
 test eax, 1
 jz .skip
 mulss xmm10, xmm4
 mulss xmm11, xmm5
.skip:
 mulss xmm4, xmm4
 mulss xmm5, xmm5
 shr eax, 1
 jmp .pow
.pow_done:
 movss xmm8, [adam_one]
 subss xmm8, xmm1
 movss xmm9, [adam_one]
 subss xmm9, xmm2
 movss xmm6, [adam_one]
 subss xmm6, xmm10
 movss xmm7, [adam_one]
 subss xmm7, xmm11
 xorps xmm10, xmm10
 comiss xmm6, xmm10
 jbe .bad_pop
 comiss xmm7, xmm10
 jbe .bad_pop

 xor r8d, r8d
.loop:
 cmp r8d, ebx
 jae .done
 movss xmm12, [rdx + r8*4]
 mulss xmm12, xmm1
 movss xmm14, [rsi + r8*4]
 movss xmm15, xmm14
 mulss xmm15, xmm8
 addss xmm12, xmm15
 movss [rdx + r8*4], xmm12

 movss xmm13, [rcx + r8*4]
 mulss xmm13, xmm2
 mulss xmm14, xmm14
 mulss xmm14, xmm9
 addss xmm13, xmm14
 movss [rcx + r8*4], xmm13

 divss xmm12, xmm6
 divss xmm13, xmm7
 sqrtss xmm13, xmm13
 addss xmm13, xmm3
 movss xmm14, xmm0
 mulss xmm14, xmm12
 divss xmm14, xmm13
 movss xmm12, [rdi + r8*4]
 subss xmm12, xmm14
 movss [rdi + r8*4], xmm12
 inc r8d
 jmp .loop
.done:
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

section '.rodata' align 16
adam_one: dd 1.0

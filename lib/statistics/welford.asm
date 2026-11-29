; welford.asm - streaming mean/variance moments.
;
; Pure library: caller owns the context.

format ELF64
use64

include 'welford.inc'

public welford_init
public welford_add
public welford_merge
public welford_count
public welford_mean
public welford_variance
public welford_sample_variance
public welford_min
public welford_max

section '.text' executable

welford_init:
    test rdi, rdi
    jz .bad
    mov qword [rdi + WF_COUNT], 0
    mov qword [rdi + WF_MEAN], 0
    mov qword [rdi + WF_M2], 0
    mov qword [rdi + WF_MIN], 0
    mov qword [rdi + WF_MAX], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; welford_add: rdi ctx, rsi value bits -> eax 1/0
welford_add:
    test rdi, rdi
    jz .bad
    mov rdx, rsi
    shr rdx, 52
    and edx, 0x7FF
    cmp edx, 0x7FF
    je .bad
    mov rax, [rdi + WF_COUNT]
    mov rcx, rax
    inc rax
    jz .bad
    mov [rdi + WF_COUNT], rax
    movq xmm0, rsi                   ; x
    movsd xmm1, [rdi + WF_MEAN]
    subsd xmm0, xmm1                 ; delta
    movq xmm2, rsi
    cvtsi2sd xmm3, rax
    movsd xmm4, xmm0
    divsd xmm4, xmm3
    addsd xmm1, xmm4
    movsd [rdi + WF_MEAN], xmm1
    movq xmm2, rsi
    subsd xmm2, xmm1                 ; delta2
    mulsd xmm0, xmm2
    addsd xmm0, [rdi + WF_M2]
    movsd [rdi + WF_M2], xmm0
    movq xmm4, rsi
    test rcx, rcx
    jz .first
    movsd xmm5, [rdi + WF_MIN]
    minsd xmm5, xmm4
    movsd [rdi + WF_MIN], xmm5
    movsd xmm5, [rdi + WF_MAX]
    maxsd xmm5, xmm4
    movsd [rdi + WF_MAX], xmm5
    jmp .ok
.first:
    movsd [rdi + WF_MIN], xmm4
    movsd [rdi + WF_MAX], xmm4
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; welford_merge: rdi dst, rsi src -> eax 1/0
welford_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    mov rax, [rsi + WF_COUNT]
    test rax, rax
    jz .ok
    mov rcx, [rdi + WF_COUNT]
    test rcx, rcx
    jnz .both
    ; dst empty: copy src
    mov [rdi + WF_COUNT], rax
    mov rdx, [rsi + WF_MEAN]
    mov [rdi + WF_MEAN], rdx
    mov rdx, [rsi + WF_M2]
    mov [rdi + WF_M2], rdx
    mov rdx, [rsi + WF_MIN]
    mov [rdi + WF_MIN], rdx
    mov rdx, [rsi + WF_MAX]
    mov [rdi + WF_MAX], rdx
    jmp .ok
.both:
    mov rdx, rcx
    add rdx, rax
    jc .bad
    mov [rdi + WF_COUNT], rdx
    ; delta = src.mean - dst.mean
    movsd xmm0, [rsi + WF_MEAN]
    subsd xmm0, [rdi + WF_MEAN]      ; delta
    ; mean = dst.mean + delta * src.count / total
    cvtsi2sd xmm1, rax               ; src count
    cvtsi2sd xmm2, rdx               ; total
    movsd xmm3, xmm0
    mulsd xmm3, xmm1
    divsd xmm3, xmm2
    addsd xmm3, [rdi + WF_MEAN]
    movsd [rdi + WF_MEAN], xmm3
    ; m2 = dst.m2 + src.m2 + delta^2 * dst.count * src.count / total
    mulsd xmm0, xmm0
    cvtsi2sd xmm4, rcx               ; dst count
    mulsd xmm0, xmm4
    mulsd xmm0, xmm1
    divsd xmm0, xmm2
    addsd xmm0, [rdi + WF_M2]
    addsd xmm0, [rsi + WF_M2]
    movsd [rdi + WF_M2], xmm0
    ; min/max
    movsd xmm1, [rsi + WF_MIN]
    minsd xmm1, [rdi + WF_MIN]
    movsd [rdi + WF_MIN], xmm1
    movsd xmm1, [rsi + WF_MAX]
    maxsd xmm1, [rdi + WF_MAX]
    movsd [rdi + WF_MAX], xmm1
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

welford_count:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + WF_COUNT]
    ret
.zero:
    xor eax, eax
    ret

welford_mean:
    test rdi, rdi
    jz .zero
    cmp qword [rdi + WF_COUNT], 0
    je .zero
    mov rax, [rdi + WF_MEAN]
    ret
.zero:
    xor eax, eax
    ret

welford_variance:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + WF_COUNT]
    test rax, rax
    jz .zero
    movsd xmm0, [rdi + WF_M2]
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    ret
.zero:
    xor eax, eax
    ret

welford_sample_variance:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + WF_COUNT]
    cmp rax, 2
    jb .zero
    dec rax
    movsd xmm0, [rdi + WF_M2]
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    ret
.zero:
    xor eax, eax
    ret

welford_min:
    test rdi, rdi
    jz .zero
    cmp qword [rdi + WF_COUNT], 0
    je .zero
    mov rax, [rdi + WF_MIN]
    ret
.zero:
    xor eax, eax
    ret

welford_max:
    test rdi, rdi
    jz .zero
    cmp qword [rdi + WF_COUNT], 0
    je .zero
    mov rax, [rdi + WF_MAX]
    ret
.zero:
    xor eax, eax
    ret

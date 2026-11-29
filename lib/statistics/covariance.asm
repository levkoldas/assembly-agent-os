; covariance.asm - stable streaming bivariate moments.
;
; Update uses the bivariate Welford recurrence; merge uses the Chan pairwise
; combination for count, both means, both M2 summaries and the cross-deviation
; sum. Non-finite inputs are rejected rather than poisoning the accumulators.

format ELF64
use64

include 'covariance.inc'

public cov_init
public cov_add
public cov_merge
public cov_count
public cov_covariance
public cov_sample_covariance
public cov_correlation

section '.text' executable

cov_init:
    test rdi, rdi
    jz .bad
    mov qword [rdi + CV_COUNT], 0
    mov qword [rdi + CV_MEANX], 0
    mov qword [rdi + CV_MEANY], 0
    mov qword [rdi + CV_CXY], 0
    mov qword [rdi + CV_M2X], 0
    mov qword [rdi + CV_M2Y], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; cov_add(rdi=ctx, rsi=x bits, rdx=y bits)
cov_add:
    test rdi, rdi
    jz .bad
    mov rax, rsi
    shr rax, 52
    and eax, 0x7FF
    cmp eax, 0x7FF
    je .bad
    mov rax, rdx
    shr rax, 52
    and eax, 0x7FF
    cmp eax, 0x7FF
    je .bad
    mov rax, [rdi + CV_COUNT]
    mov rcx, rax
    inc rax
    jz .bad
    mov [rdi + CV_COUNT], rax
    movq xmm0, rsi                   ; x
    movq xmm1, rdx                   ; y
    cvtsi2sd xmm2, rax               ; n
    ; x mean and M2x
    movsd xmm3, [rdi + CV_MEANX]
    movsd xmm4, xmm0
    subsd xmm4, xmm3                 ; dx
    movsd xmm5, xmm4
    divsd xmm5, xmm2
    addsd xmm3, xmm5                 ; new mean x
    movsd [rdi + CV_MEANX], xmm3
    movsd xmm5, xmm0
    subsd xmm5, xmm3                 ; x - new mean
    mulsd xmm4, xmm5
    addsd xmm4, [rdi + CV_M2X]
    movsd [rdi + CV_M2X], xmm4
    ; y mean and M2y
    movsd xmm3, [rdi + CV_MEANY]
    movsd xmm4, xmm1
    subsd xmm4, xmm3                 ; dy
    movsd xmm5, xmm4
    divsd xmm5, xmm2
    addsd xmm3, xmm5
    movsd [rdi + CV_MEANY], xmm3
    movsd xmm5, xmm1
    subsd xmm5, xmm3
    mulsd xmm4, xmm5
    addsd xmm4, [rdi + CV_M2Y]
    movsd [rdi + CV_M2Y], xmm4
    ; C += dx * (y - new mean y)
    ; Recompute dx from the original x and old mean x is no longer available,
    ; so use the stable equivalent dx = (x-new_mean_x)*n/(n-1) for n>1.
    movsd xmm3, [rdi + CV_MEANX]
    movsd xmm4, xmm0
    subsd xmm4, xmm3                 ; x - new mean x
    test rcx, rcx
    jz .first
    cvtsi2sd xmm5, rcx               ; n-1
    mulsd xmm4, xmm2
    divsd xmm4, xmm5
.first:
    movsd xmm5, xmm1
    subsd xmm5, [rdi + CV_MEANY]
    mulsd xmm4, xmm5
    addsd xmm4, [rdi + CV_CXY]
    movsd [rdi + CV_CXY], xmm4
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; cov_merge(rdi=dst, rsi=src)
cov_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    mov rax, [rsi + CV_COUNT]
    test rax, rax
    jz .ok
    mov rcx, [rdi + CV_COUNT]
    test rcx, rcx
    jnz .both
    mov [rdi + CV_COUNT], rax
    mov rdx, [rsi + CV_MEANX]
    mov [rdi + CV_MEANX], rdx
    mov rdx, [rsi + CV_MEANY]
    mov [rdi + CV_MEANY], rdx
    mov rdx, [rsi + CV_CXY]
    mov [rdi + CV_CXY], rdx
    mov rdx, [rsi + CV_M2X]
    mov [rdi + CV_M2X], rdx
    mov rdx, [rsi + CV_M2Y]
    mov [rdi + CV_M2Y], rdx
    jmp .ok
.both:
    mov rdx, rcx
    add rdx, rax
    jc .bad
    mov [rdi + CV_COUNT], rdx
    movsd xmm0, [rsi + CV_MEANX]
    subsd xmm0, [rdi + CV_MEANX]     ; dx
    movsd xmm1, [rsi + CV_MEANY]
    subsd xmm1, [rdi + CV_MEANY]     ; dy
    cvtsi2sd xmm2, rax               ; src n
    cvtsi2sd xmm3, rdx               ; total n
    cvtsi2sd xmm4, rcx               ; dst n
    ; means += delta * src_n / total
    movsd xmm5, xmm0
    mulsd xmm5, xmm2
    divsd xmm5, xmm3
    addsd xmm5, [rdi + CV_MEANX]
    movsd [rdi + CV_MEANX], xmm5
    movsd xmm5, xmm1
    mulsd xmm5, xmm2
    divsd xmm5, xmm3
    addsd xmm5, [rdi + CV_MEANY]
    movsd [rdi + CV_MEANY], xmm5
    ; C += dx*dy*dst_n*src_n/total
    movsd xmm5, xmm0
    mulsd xmm5, xmm1
    mulsd xmm5, xmm4
    mulsd xmm5, xmm2
    divsd xmm5, xmm3
    addsd xmm5, [rdi + CV_CXY]
    addsd xmm5, [rsi + CV_CXY]
    movsd [rdi + CV_CXY], xmm5
    ; M2x/M2y add deltas squared and source summaries
    mulsd xmm0, xmm0
    mulsd xmm0, xmm4
    mulsd xmm0, xmm2
    divsd xmm0, xmm3
    addsd xmm0, [rdi + CV_M2X]
    addsd xmm0, [rsi + CV_M2X]
    movsd [rdi + CV_M2X], xmm0
    mulsd xmm1, xmm1
    mulsd xmm1, xmm4
    mulsd xmm1, xmm2
    divsd xmm1, xmm3
    addsd xmm1, [rdi + CV_M2Y]
    addsd xmm1, [rsi + CV_M2Y]
    movsd [rdi + CV_M2Y], xmm1
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

cov_count:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + CV_COUNT]
    ret
.zero:
    xor eax, eax
    ret

cov_covariance:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + CV_COUNT]
    test rax, rax
    jz .zero
    movsd xmm0, [rdi + CV_CXY]
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    ret
.zero:
    xor eax, eax
    ret

cov_sample_covariance:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + CV_COUNT]
    cmp rax, 2
    jb .zero
    dec rax
    movsd xmm0, [rdi + CV_CXY]
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    ret
.zero:
    xor eax, eax
    ret

cov_correlation:
    test rdi, rdi
    jz .zero
    mov rax, [rdi + CV_COUNT]
    cmp rax, 2
    jb .zero
    movsd xmm0, [rdi + CV_M2X]
    movsd xmm1, [rdi + CV_M2Y]
    mulsd xmm0, xmm1
    ucomisd xmm0, [cov_zero]
    jbe .zero
    sqrtsd xmm0, xmm0
    movsd xmm1, [rdi + CV_CXY]
    divsd xmm1, xmm0
    movq rax, xmm1
    ret
.zero:
    xor eax, eax
    ret

section '.rodata' align 8
cov_zero: dq 0

; repro_reduce_f64.asm - reproducible binned f64 summation.
;
; Every finite binary64 is mapped exactly to a signed 128-bit integer in one
; of 512 exponent bins (see the .inc for the layout and error policy).  Bins
; add exactly, so accumulation and merging are independent of input order and
; chunk partitioning.  Value converts bins to doubles deterministically.  The
; header records the hull of touched bins, so reset, merge and value cost
; O(touched bins) instead of O(512) for short sums such as one dot product.

format ELF64
use64

include 'repro_reduce_f64.inc'

public repro_reduce_f64_init
public repro_reduce_f64_reset
public repro_reduce_f64_accumulate
public repro_reduce_f64_merge
public repro_reduce_f64_value

section '.text' executable

; ---------------------------------------------------------------------------
; repro_reduce_f64_init(rdi=acc) -> eax 0/1
repro_reduce_f64_init:
    test rdi, rdi
    jz .bad
    cld
    xor eax, eax
    mov ecx, REPRO_F64_BYTES / 8
    rep stosq
    xor eax, eax
    ret
.bad:
    mov eax, REPRO_F64_ERR
    ret

; ---------------------------------------------------------------------------
; repro_reduce_f64_reset(rdi=acc) -> eax 0/1
; Zeroes the flags, the touched range and only the bins inside that range;
; every bin outside it is already zero by the accumulator invariant.
repro_reduce_f64_reset:
    test rdi, rdi
    jz .bad
    mov ecx, [rdi + REPRO_F64_RANGE_LO]
    mov edx, [rdi + REPRO_F64_RANGE_HI]
    xor eax, eax
    mov [rdi], rax                 ; flags
    mov [rdi + REPRO_F64_RANGE_LO], rax ; lo = hi = 0: no bin touched
    cmp ecx, edx
    jae .done
    sub edx, ecx                   ; touched bins
    shl ecx, 4
    lea rcx, [rdi + rcx + REPRO_F64_HEADER_BYTES]
.zero:
    mov [rcx], rax
    mov [rcx + 8], rax
    add rcx, REPRO_F64_BIN_BYTES
    dec edx
    jnz .zero
.done:
    ret
.bad:
    mov eax, REPRO_F64_ERR
    ret

; ---------------------------------------------------------------------------
; repro_reduce_f64_accumulate(rdi=acc, rsi=values, rdx=count) -> eax 0/1
repro_reduce_f64_accumulate:
    test rdi, rdi
    jz .bad_early
    test qword [rdi], REPRO_F64_FLAG_OVERFLOW
    jnz .bad_early
    test rdx, rdx
    jz .ok_empty
    test rsi, rsi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                   ; accumulator
    mov r13, rsi                   ; values
    mov r14, rdx                   ; count
    xor r15, r15                   ; index
    ; Touched hull [esi, edi); an empty header starts at lo = 512, hi = 0 so
    ; the first bin sets both bounds.
    mov esi, [r12 + REPRO_F64_RANGE_LO]
    mov edi, [r12 + REPRO_F64_RANGE_HI]
    cmp esi, edi
    jb .loop
    mov esi, REPRO_F64_BINS
    xor edi, edi
.loop:
    mov rbx, [r13 + r15*8]         ; raw bits

    ; Exponent field 0x7FF is Inf or NaN.
    mov rcx, rbx
    shr rcx, 52
    and ecx, 0x7FF
    cmp ecx, 0x7FF
    je .special

    ; Magnitude zero (either signed zero) contributes nothing.
    mov rdx, rbx
    shl rdx, 1
    jz .next

    test ecx, ecx
    jnz .normal
    ; Subnormal: value = mantissa * 2^-1074.  Treat as exponent -1022 with
    ; mantissa as significand: mantissa * 2^(-1022-52).
    mov rdx, rbx
    mov rax, 0x000FFFFFFFFFFFFF
    and rdx, rax
    mov r9, -1022
    jmp .quantize
.normal:
    mov rdx, rbx
    mov rax, 0x000FFFFFFFFFFFFF
    and rdx, rax
    bts rdx, 52                    ; implicit leading one
    mov r9, rcx
    sub r9, 1023                   ; unbiased exponent
.quantize:
    ; Bin index = floor(e / 4) + 256; E = bin*4 - 1024.
    mov rcx, r9
    sar rcx, 2
    add rcx, REPRO_F64_BIN_BIAS
    mov rbp, rcx
    ; q = M << ((e mod 4) + 4); exact for every finite double.
    mov rcx, r9
    and rcx, 3
    add rcx, 4
    shl rdx, cl
    ; 128-bit two's-complement contribution, branch-free because product
    ; signs are random: q != 0 here, so -q has high qword -1 and low -q.
    mov r9, rbx
    sar r9, 63                     ; high qword: 0 or -1
    mov r8, rdx
    xor r8, r9
    sub r8, r9                     ; low qword: q or -q
.store:
    cmp rbp, rsi
    cmovb rsi, rbp                 ; lo = min(lo, bin)
    lea r10, [rbp + 1]
    cmp r10, rdi
    cmova rdi, r10                 ; hi = max(hi, bin + 1)
    shl rbp, 4
    lea rbp, [r12 + rbp + REPRO_F64_HEADER_BYTES]
    add [rbp], r8
    adc [rbp + 8], r9
    jo .overflow
.next:
    inc r15
    cmp r15, r14
    jb .loop
    xor eax, eax
    jmp .finish
.overflow:
    or qword [r12], REPRO_F64_FLAG_OVERFLOW
    mov eax, REPRO_F64_ERR
    jmp .finish
.special:
    mov rdx, rbx
    mov rax, 0x000FFFFFFFFFFFFF
    and rdx, rax
    test rdx, rdx
    jz .inf
    or qword [r12], REPRO_F64_FLAG_NAN
    jmp .next
.inf:
    test rbx, rbx
    js .ninf
    or qword [r12], REPRO_F64_FLAG_POS_INF
    jmp .next
.ninf:
    or qword [r12], REPRO_F64_FLAG_NEG_INF
    jmp .next
.finish:
    ; Publish the hull unless no bin was touched (an empty header stays).
    cmp esi, edi
    jae .out
    mov [r12 + REPRO_F64_RANGE_LO], esi
    mov [r12 + REPRO_F64_RANGE_HI], edi
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ok_empty:
    xor eax, eax
    ret
.bad_early:
    mov eax, REPRO_F64_ERR
    ret

; ---------------------------------------------------------------------------
; repro_reduce_f64_merge(rdi=dst, rsi=src) -> eax 0/1
repro_reduce_f64_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    test qword [rdi], REPRO_F64_FLAG_OVERFLOW
    jnz .bad
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rax, [r13]
    or [r12], rax
    test qword [r12], REPRO_F64_FLAG_OVERFLOW
    jnz .bad_pop
    ; Widen dst's hull to cover src's, then add only src's touched bins.
    mov ecx, [r13 + REPRO_F64_RANGE_LO]
    mov edx, [r13 + REPRO_F64_RANGE_HI]
    cmp ecx, edx
    jae .done                      ; src touched no bin
    mov eax, [r12 + REPRO_F64_RANGE_LO]
    mov r8d, [r12 + REPRO_F64_RANGE_HI]
    cmp eax, r8d
    jae .take_src                  ; dst touched no bin
    cmp ecx, eax
    cmovb eax, ecx
    cmp edx, r8d
    cmova r8d, edx
    jmp .set_hull
.take_src:
    mov eax, ecx
    mov r8d, edx
.set_hull:
    mov [r12 + REPRO_F64_RANGE_LO], eax
    mov [r12 + REPRO_F64_RANGE_HI], r8d
    sub edx, ecx                   ; bins to add
    shl ecx, 4
    lea r8, [r12 + rcx + REPRO_F64_HEADER_BYTES]
    lea r9, [r13 + rcx + REPRO_F64_HEADER_BYTES]
    mov ecx, edx
.loop:
    mov rax, [r9]
    mov rdx, [r9 + 8]
    add [r8], rax
    adc [r8 + 8], rdx
    jo .overflow
    add r8, REPRO_F64_BIN_BYTES
    add r9, REPRO_F64_BIN_BYTES
    dec ecx
    jnz .loop
.done:
    xor eax, eax
    pop r13
    pop r12
    ret
.overflow:
    or qword [r12], REPRO_F64_FLAG_OVERFLOW
    mov eax, REPRO_F64_ERR
    pop r13
    pop r12
    ret
.bad_pop:
    mov eax, REPRO_F64_ERR
    pop r13
    pop r12
    ret
.bad:
    mov eax, REPRO_F64_ERR
    ret

; ---------------------------------------------------------------------------
; repro_reduce_f64_value(rdi=acc) -> xmm0
repro_reduce_f64_value:
    test rdi, rdi
    jz .nan
    mov r8, [rdi]
    test r8, REPRO_F64_FLAG_OVERFLOW
    jnz .nan
    test r8, REPRO_F64_FLAG_NAN
    jnz .nan
    mov eax, 6                     ; POS_INF | NEG_INF
    mov rcx, r8
    and rcx, rax
    cmp rcx, rax
    je .nan
    test r8, REPRO_F64_FLAG_POS_INF
    jnz .pinf
    test r8, REPRO_F64_FLAG_NEG_INF
    jnz .ninf

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r15d, [r12 + REPRO_F64_RANGE_LO] ; lowest touched bin
    xor r14d, r14d                 ; nonzero once a rescaled pass starts
    xor ebp, ebp                   ; scale exponent applied to bin E
    xorpd xmm0, xmm0               ; sum
    xorpd xmm1, xmm1               ; compensation
    mov ebx, [r12 + REPRO_F64_RANGE_HI] ; bins [r15d, ebx) remain, high first
.loop:
    cmp ebx, r15d
    jbe .summed
    dec ebx
    mov ecx, ebx
    shl ecx, 4
    mov rax, [r12 + rcx + REPRO_F64_HEADER_BYTES]
    mov rdx, [r12 + rcx + REPRO_F64_HEADER_BYTES + 8]
    mov rsi, rax
    or rsi, rdx
    jz .loop
    mov ecx, ebx
    sub ecx, REPRO_F64_BIN_BIAS
    shl ecx, 2                     ; E = (bin - 256) * 4
    sub ecx, ebp                   ; E - scale
    call repro_convert_bin         ; xmm2 = double(bin value)
    ; Neumaier compensated addition, fixed high-to-low bin order.
    movsd xmm3, xmm0
    addsd xmm3, xmm2               ; t = sum + x
    movsd xmm4, xmm0
    andpd xmm4, [repro_abs_mask]
    movsd xmm5, xmm2
    andpd xmm5, [repro_abs_mask]
    ucomisd xmm4, xmm5
    jb .x_bigger
    movsd xmm4, xmm0
    subsd xmm4, xmm3
    addsd xmm4, xmm2
    addsd xmm1, xmm4
    jmp .sum_ready
.x_bigger:
    movsd xmm4, xmm2
    subsd xmm4, xmm3
    addsd xmm4, xmm0
    addsd xmm1, xmm4
.sum_ready:
    movsd xmm0, xmm3
    jmp .loop
.summed:
    addsd xmm0, xmm1
    test ebp, ebp
    jz .check
    ; Undo the defensive scale: 2^s, with 0 <= s <= 78 after the scan below.
    mov eax, ebp
    add eax, 1023
    shl rax, 52
    movq xmm3, rax
    mulsd xmm0, xmm3
.check:
    ; If the natural-order pass overflowed, an explicitly scaled pass can
    ; still recover a finite total when large bins of opposite sign cancel.
    test r14d, r14d
    jnz .done
    movq rax, xmm0
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7FF
    cmp ecx, 0x7FF
    jne .done

    ; Find the largest bin exponent so the biggest bin converts near 2^1013.
    ; At most 512 bins are then summed, keeping every partial sum finite.
    mov r13, 0x8000000000000000    ; max bin exponent sentinel
    mov ebx, [r12 + REPRO_F64_RANGE_HI]
.scan:
    cmp ebx, r15d
    jbe .scanned
    dec ebx
    mov ecx, ebx
    shl ecx, 4
    mov rax, [r12 + rcx + REPRO_F64_HEADER_BYTES]
    mov rdx, [r12 + rcx + REPRO_F64_HEADER_BYTES + 8]
    mov rsi, rax
    or rsi, rdx
    jz .scan
    test rdx, rdx
    jz .scan_low
    bsr r10, rdx
    add r10, 64
    jmp .scan_p
.scan_low:
    bsr r10, rax
.scan_p:
    mov ecx, ebx
    sub ecx, REPRO_F64_BIN_BIAS
    shl ecx, 2
    movsxd rsi, ecx
    add r10, rsi
    sub r10, REPRO_F64_FRACTION_BITS ; bin value exponent
    cmp r10, r13
    jle .scan
    mov r13, r10
    jmp .scan
.scanned:
    mov ebp, r13d
    sub ebp, 1013
    jns .scale_ready
    xor ebp, ebp
.scale_ready:
    mov r14d, 1
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    mov ebx, [r12 + REPRO_F64_RANGE_HI]
    jmp .loop

.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.nan:
    mov rax, 0x7FF8000000000000
    movq xmm0, rax
    ret
.pinf:
    mov rax, 0x7FF0000000000000
    movq xmm0, rax
    ret
.ninf:
    mov rax, 0xFFF0000000000000
    movq xmm0, rax
    ret

; ---------------------------------------------------------------------------
; repro_convert_bin - exact signed 128-bit bin integer to binary64.
;   rax = low qword, rdx = high qword (two's complement)
;   ecx = bin base exponent E
; Returns xmm2 = round-to-nearest-even(Q * 2^(E-56)).
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11; preserves all callee-saved regs.
repro_convert_bin:
    xor edi, edi                   ; sign bit
    test rdx, rdx
    jns .abs_ready
    mov rdi, 0x8000000000000000
    neg rax                        ; CF = (low != 0)
    adc rdx, 0
    neg rdx
.abs_ready:
    test rdx, rdx
    jnz .hi_nonzero
    test rax, rax
    jnz .lo_only
    xorpd xmm2, xmm2
    ret
.lo_only:
    bsr r10, rax                   ; p = highest set bit
    jmp .have_p
.hi_nonzero:
    bsr r10, rdx
    add r10, 64
.have_p:
    movsxd rsi, ecx
    add r10, rsi                   ; p + E
    sub r10, REPRO_F64_FRACTION_BITS ; ev = p + E - 56
    cmp r10, -1022
    jl .subnormal

    ; Normal range: keep 53 significant bits, round to nearest even.
    ; r10 = ev, rax:rdx = |Q|.
    ; Recompute p from ev and E for the shift amount below.
    movsxd rsi, ecx
    mov r11, r10
    sub r11, rsi
    add r11, REPRO_F64_FRACTION_BITS ; p
    cmp r11, 52
    jb .left_align
    mov esi, r11d
    sub esi, 52                    ; k = p - 52
    push r10
    call repro_shr128_round        ; rax = round(Q >> k), clobbers rdx/r8-r11
    pop r10
    jmp .have_s
.left_align:
    mov ecx, 52
    sub ecx, r11d
    shl rax, cl
.have_s:
    mov rdx, 0x0020000000000000    ; 2^53
    cmp rax, rdx
    jb .no_carry
    shr rax, 1
    inc r10
.no_carry:
    mov rdx, r10
    add rdx, 1023                  ; biased exponent
    cmp rdx, 2047
    jae .to_inf
    shl rdx, 52
    mov rcx, 0x000FFFFFFFFFFFFF
    and rax, rcx
    or rax, rdx
    or rax, rdi
    movq xmm2, rax
    ret
.to_inf:
    mov rax, 0x7FF0000000000000
    or rax, rdi
    movq xmm2, rax
    ret

.subnormal:
    ; t = E + 1018: scale so the result's unit is 2^-1074.
    movsxd rsi, ecx
    add rsi, 1018
    test rsi, rsi
    js .neg_t
    ; T = Q << t (exactly representable; T <= 2^52).
    mov ecx, esi
    shld rdx, rax, cl
    shl rax, cl
    jmp .sub_ready
.neg_t:
    ; k = -t; k can be up to 84 for a down-scaled bin.  Round Q >> k.
    mov esi, ecx
    add esi, 1018
    neg esi
    call repro_shr128_round
.sub_ready:
    mov rdx, 0x0010000000000000    ; 2^52 == minimum normal
    cmp rax, rdx
    jb .sub_small
    mov rax, rdx
.sub_small:
    or rax, rdi
    movq xmm2, rax
    ret

; ---------------------------------------------------------------------------
; repro_shr128_round - round (rdx:rax) >> k to an integer, ties to even.
;   rax = low, rdx = high, esi = k in 1..127 (0 treated as no shift)
; Returns rax = rounded result (may be 2^53).  Clobbers rdx, r8-r11, rcx.
repro_shr128_round:
    test esi, esi
    jz .done
    mov r8, rax                    ; original low
    mov r9, rdx                    ; original high
    cmp esi, 64
    jb .lt64
    je .eq64
    ; k > 64
    mov r11d, esi
    sub r11d, 64                   ; kk in 1..63
    mov ecx, r11d
    mov rax, r9
    shr rax, cl
    mov ecx, r11d
    dec ecx
    mov rdx, r9
    shr rdx, cl
    and edx, 1                     ; guard
    mov r10, 1
    shl r10, cl
    dec r10
    and r10, r9
    or r10, r8                     ; sticky (plus all discarded low bits)
    jmp .round
.eq64:
    mov rax, r9
    mov rdx, r8
    shr rdx, 63
    and edx, 1                     ; guard
    mov r10, r8
    mov rcx, 0x7FFFFFFFFFFFFFFF
    and r10, rcx                   ; sticky
    jmp .round
.lt64:
    mov ecx, esi
    mov rax, r8
    shr rax, cl
    mov r11d, 64
    sub r11d, ecx
    mov ecx, r11d
    mov rdx, r9
    shl rdx, cl
    or rax, rdx
    mov ecx, esi
    dec ecx
    mov rdx, r8
    shr rdx, cl
    and edx, 1                     ; guard
    mov r10, 1
    shl r10, cl
    dec r10
    and r10, r8                    ; sticky
.round:
    test edx, edx
    jz .done
    test r10, r10
    jnz .inc
    test rax, 1
    jz .done
.inc:
    inc rax
.done:
    ret

section '.rodata' align 16
repro_abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

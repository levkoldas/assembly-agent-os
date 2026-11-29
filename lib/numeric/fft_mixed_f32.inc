; fft_mixed_f32.inc - forward and inverse mixed-radix 2/3/5 complex FFT.
;
; Values are interleaved (real, imag) f32 pairs.  The transform is a
; decimation-in-time Cooley-Tukey recursion with concrete radix 2, 3 or 5
; kernels selected from the current length.  The caller supplies:
;   in/out     n complex values; in and out must not overlap
;   tw         tw_n complex roots exp(-2*pi*i*j/tw_n), j=0..tw_n-1
;   tw_n       a multiple of n (one table can serve every divisor, e.g. 60)
;   scratch    (inverse only) n complex values, separate from in/out
;
; fft_mixed_f32(rdi=in, rsi=n, rdx=tw, rcx=out, r8=tw_n) -> eax status
; ifft_mixed_f32(rdi=in, rsi=n, rdx=tw, rcx=out, r8=tw_n, r9=scratch)
;                                                                -> eax status
;
; The forward transform supports any n whose prime factors are all 2, 3 or 5.
; The inverse conjugates into scratch, runs the forward transform, then
; conjugates and scales the result by 1/n.  No allocation or global state is
; used; the recursion needs O(log n) stack and O(1) additional elements.

FFT_MIXED_OK       = 0
FFT_MIXED_EINVAL   = 1
FFT_MIXED_EFACTOR  = 2
FFT_MIXED_ETW      = 3

; acc += x * y for interleaved complex f32 pairs.  x and y are preserved; the
; six temporaries must be distinct SSE registers.  This is SSE2-only and avoids
; assuming SSE3 addsubps.
macro fft_cmul acc, x, y, t0, t1, t2, t3, t4, t5
{
    movaps t0, x
    movaps t1, x
    shufps t1, t1, 0x55
    movaps t2, y
    movaps t3, y
    shufps t3, t3, 0x55
    movaps t4, t0
    mulss t4, t2                 ; ac
    movaps t5, t1
    mulss t5, t3                 ; bd
    subss t4, t5                 ; real = ac - bd
    mulss t0, t3                 ; ad
    mulss t1, t2                 ; bc
    addss t0, t1                 ; imag = ad + bc
    unpcklps t4, t0
    addps acc, t4
}

; i512.inc - fixed 512-bit signed integers, two's complement, 64-bit limbs.
;
;   i512_from_i256(rdi=a[4], rsi=out[8])       sign-extends
;   i512_sub(rdi=a, rsi=b, rdx=out)
;       modular two's-complement subtract.
;   i512_cmp(rdi=a, rsi=b) -> EAX -1/0/1
;   i512_mul_i256(rdi=a[4], rsi=b[4], rdx=out[8])
;
; `out` for the product must not alias either input. Products of two signed
; 256-bit values fit in 512 bits.

I512_SIZE = 64

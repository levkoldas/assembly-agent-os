; i256.inc - signed 256-bit integer helpers over four u64 limbs.
;
; An I256 is four little-endian u64 limbs in two's-complement form:
;   +0 limb0 (least significant), +8 limb1, +16 limb2, +24 limb3 (sign).
;
;   i256_from_i128(rdi=lo, rsi=hi, rdx=out[4])
;       sign-extends the 128-bit input.
;   i256_add(rdi=a, rsi=b, rdx=out)
;   i256_sub(rdi=a, rsi=b, rdx=out)
;   i256_neg(rdi=a, rsi=out)
;       modular two's-complement add/subtract and negation.
;   i256_mul_i128(rdi=a[2], rsi=b[2], rdx=out[4]) -> EAX 0
;       signed 128x128 -> 256 product. The product always fits signed 256.
;       out may alias a or b because inputs are read before writes.
;   i256_cmp(rdi=a, rsi=b) -> EAX -1, 0, or 1
;
; No allocation or mutable global state. The multiply calls the lower-level
; u256 unsigned product on magnitudes and applies the sign afterwards.

I256_LO = 0
I256_HI = 24
I256_SIZE = 32

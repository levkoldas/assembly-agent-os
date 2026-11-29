; u256.inc - fixed 256-bit unsigned integers with 64-bit limbs.
;
; A U256 is four little-endian u64 limbs at offsets 0, 8, 16, 24. All output
; buffers are caller-owned and may alias an input where the individual
; operation states so.
;
;   u256_from_u128(rdi=lo, rsi=hi, rdx=out)
;       writes limbs 0..3, with the upper two limbs zero.
;   u256_add(rdi=a, rsi=b, rdx=out) -> EAX carry (0 or 1)
;   u256_sub(rdi=a, rsi=b, rdx=out) -> EAX borrow (0 or 1)
;   u256_cmp(rdi=a, rsi=b) -> EAX -1, 0, or 1
;   u256_mul_u128(rdi=a[2], rsi=b[2], rdx=out[4]) -> EAX 0
;       Full 128x128 -> 256-bit product. out may alias a or b.
;
; Addition and subtraction are modulo 2^256 and report carry/borrow instead of
; rejecting the result. Multiplication never overflows 256 bits. No function
; allocates or uses global mutable state. Cost is O(1): four limb operations
; for add/sub/cmp and four 64x64 multiplies for the 128x128 product.

U256_LO = 0
U256_HI = 8
U256_SIZE = 32

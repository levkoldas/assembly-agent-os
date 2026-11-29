; u512.inc - fixed 512-bit unsigned integers with 64-bit limbs.
;
; A U512 is eight little-endian u64 limbs at offsets 0,8,...,56.
;
;   u512_from_u256(rdi=a[4], rsi=out[8])      zero-extends
;   u512_add(rdi=a, rsi=b, rdx=out) -> EAX carry
;   u512_sub(rdi=a, rsi=b, rdx=out) -> EAX borrow
;   u512_cmp(rdi=a, rsi=b) -> EAX -1/0/1
;   u512_mul_u256(rdi=a[4], rsi=b[4], rdx=out[8]) -> EAX 0
;
; Outputs may alias inputs where the operation reads all inputs before writes.
; Addition/subtraction are modulo 2^512 and report carry/borrow. Cost is O(1)
; for add/sub/cmp and 16 64x64 multiplies for the 256x256 product.

U512_SIZE = 64

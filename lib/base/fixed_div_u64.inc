; fixed_div_u64.inc - exact unsigned division by an invariant divisor.
;
; Params (24 bytes, caller-owned, 8-byte aligned):
;   +0  magic     u64  low 64 bits of the 65-bit reciprocal 2^64 + magic
;   +8  divisor   u64  the invariant divisor d; the 65-bit reciprocal's high
;                      bit is implicitly 1, so this slot keeps d and the
;                      remainder is an exact multiply-subtract
;   +16 shift     u64  l = ceil(log2 d), in 0..64
;
; The 16-byte magic block is (magic, divisor): the reciprocal is
;   m = floor(2^(64+l) / d) + 1 = 2^64 + magic
; and for every 0 <= n < 2^64
;   floor(n / d) = floor(n * m / 2^(64+l))
;                = (n + mulhi(n, magic)) >> l
; where the sum is kept as 65 bits.  The identity is exact because
; 2^(l-1) < d <= 2^l makes the reciprocal error smaller than the gap
; between consecutive multiples of d.  The 65-bit magic is handled
; explicitly: its high half is always 1, so the shift consumes the carry
; out of (n + mulhi(n, magic)).
;
; fixed_div_u64_prepare(rdi=divisor, rsi=params) -> eax 0 ok, 1 invalid
; fixed_div_u64(rdi=dividend, rsi=params) -> rax quotient, rdx remainder
;
; prepare is the only place a hardware divide runs; fixed_div_u64 is a
; multiply, shift and multiply-subtract with no data-dependent branches
; other than the fixed shift width.  There is no writable global state.

FIXED_DIV_MAGIC   = 0
FIXED_DIV_DIVISOR = 8
FIXED_DIV_SHIFT   = 16
FIXED_DIV_SIZE    = 24

FIXED_DIV_OK      = 0
FIXED_DIV_EINVAL  = 1

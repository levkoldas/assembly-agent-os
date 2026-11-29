; hll.inc - dense HyperLogLog cardinality estimator.
;
; Context (16 bytes):
;   +0 registers pointer (2^p bytes, caller-owned)
;   +8 p u32 (4..16)
;   +12 m u32 (2^p)
;
;   hll_init(rdi=ctx, rsi=registers, edx=p) -> eax 0/1
;   hll_clear(rdi=ctx) -> eax 0/1
;   hll_add(rdi=ctx, rsi=key) -> eax 0/1
;   hll_merge(rdi=dst, rsi=src) -> eax 0/1
;   hll_estimate(rdi=ctx) -> rax f64 bit pattern
;
; Uses a 64-bit noncryptographic hash, dense register updates, the standard
; alpha_m correction and linear counting for small cardinalities.  The result
; is an estimate, never an exact set size.

HLL_REGS = 0
HLL_P    = 8
HLL_M    = 12
HLL_SIZE = 16

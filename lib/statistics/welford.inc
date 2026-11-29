; welford.inc - streaming count/mean/variance moments.
;
; Context (40 bytes):
;   +0 count u64
;   +8 mean f64
;   +16 M2 f64 (sum of squared deviations)
;   +24 min f64
;   +32 max f64
;
; Values and results cross the integer ABI as IEEE-754 binary64 bit patterns,
; avoiding a separate floating-point calling convention.
;
;   welford_init(rdi=ctx) -> eax 0
;   welford_add(rdi=ctx, rsi=value_bits) -> eax 1 added, 0 non-finite/overflow
;   welford_merge(rdi=dst, rsi=src) -> eax 1 merged, 0 invalid/overflow
;   welford_count(rdi=ctx) -> rax count
;   welford_mean(rdi=ctx) -> rax bits (0 when empty)
;   welford_variance(rdi=ctx) -> rax population-variance bits
;   welford_sample_variance(rdi=ctx) -> rax sample-variance bits
;   welford_min(rdi=ctx), welford_max(rdi=ctx) -> rax bits (0 when empty)
;
; Non-finite inputs are rejected rather than folded into the moments.

WF_COUNT = 0
WF_MEAN  = 8
WF_M2    = 16
WF_MIN   = 24
WF_MAX   = 32
WF_SIZE  = 40

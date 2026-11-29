; count_min.inc - Count-Min sketch with caller-owned counters.
;
; Context (24 bytes):
;   +0  counters pointer (depth*width u32)
;   +8  depth u32
;   +12 width u32 (power of two)
;   +16 width mask u32
;
;   cm_init(rdi=ctx, rsi=counters, edx=depth, ecx=width) -> eax 0/1
;   cm_clear(rdi=ctx) -> eax 0/1
;   cm_add(rdi=ctx, rsi=key, edx=amount) -> eax 0 ok, 1 saturated
;   cm_estimate(rdi=ctx, rsi=key) -> rax minimum counter value
;
; Counters saturate at UINT32_MAX rather than wrapping.  The estimate is an
; overestimate under the stated hash/collision model and is not an exact count.

CM_COUNTERS = 0
CM_DEPTH    = 8
CM_WIDTH    = 12
CM_MASK     = 16
CM_SIZE     = 24

CM_MAX_DEPTH = 16

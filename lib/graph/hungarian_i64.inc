; Hungarian assignment for a square i64 cost matrix.
;
; Context layout (HA_*):
;   cost    i64* n*n row-major costs
;   n       u64 size, > 0
;   assign  u32* n output job index for each worker
;   u       i64* n+1 potentials
;   v       i64* n+1 potentials
;   p       u32* n+1 matching
;   way     u32* n+1 predecessor path
;   minv    i64* n+1 slack
;   used    u8*  n+1 visited flags
;   (size 80)
;
; hungarian_i64(rdi=context) -> eax 0 success, 1 invalid input.
;
; The classic shortest augmenting path Hungarian algorithm with 1-based
; internal indices runs in O(n^3) time and O(n) workspace beyond the matrix.
; All arrays are caller-owned and distinct, and the result is a minimum-cost
; perfect assignment. Costs may be negative; no allocation or global state is
; used.

HA_COST = 0
HA_N = 8
HA_ASSIGN = 16
HA_U = 24
HA_V = 32
HA_P = 40
HA_WAY = 48
HA_MINV = 56
HA_USED = 64
HA_SIZE = 72

HA_INF = 0x3FFFFFFFFFFFFFFF

assert HA_SIZE = 72
assert HA_USED = 64

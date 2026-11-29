; linear_scan_u32.inc - linear-scan register assignment for live intervals.
;
; Context (LS_*), caller-owned:
;   +0  n              u64 interval count
;   +8  start          u32[n] start positions, nondecreasing
;   +16 end            u32[n] end positions, exclusive; start < end
;   +24 cost           u64[n] spill costs; larger is more expensive to spill
;   +32 assigned       i32[n] output; register index or -1 when spilled
;   +40 nregs          u64 register count
;   +48 work           caller-owned scratch
;   +56 work_bytes     u64
;   +64 spills         u64 output count
;   +72 size
;
; linear_scan_work_bytes(rdi=n, rsi=nregs) -> RAX bytes, or 0 on overflow.
;   Work holds n active-interval indices followed by nregs free-register
;   entries: exactly 4*(n + nregs) bytes.
;
; linear_scan_u32(rdi=context) -> EAX
;   0 success, 1 invalid argument or interval order, 2 work too small.
;
; Intervals must be sorted by nondecreasing start. The active set contains
; assigned intervals overlapping the current start, ordered only implicitly.
; Expired intervals return their register to a LIFO free stack. On pressure,
; the active interval with the farthest end is spilled when it ends later
; and has a lower cost than the current interval; otherwise the current
; interval is spilled. Ties spill the current interval. Each spill marks its
; interval assigned = -1 and increments the spill count. The result assigns
; no register to two overlapping intervals.
;
; This is the concrete baseline allocator. Callers may split intervals
; before admission when a live range crosses an unavoidable pressure point;
; split pieces are ordinary intervals and must not overlap each other.

LS_N           = 0
LS_START       = 8
LS_END         = 16
LS_COST        = 24
LS_ASSIGN      = 32
LS_NREGS       = 40
LS_WORK        = 48
LS_WORK_BYTES  = 56
LS_SPILLS      = 64
LS_SIZE        = 72

LS_OK          = 0
LS_EINVAL      = 1
LS_EWORK       = 2

assert LS_SIZE = 72

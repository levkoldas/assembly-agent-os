; segment_tree_u64.inc - iterative dynamic range sum/min/max.
;
; Caller supplies a power-of-two leaf capacity and three arrays of 2*capacity
; u64 nodes: sums, minima and maxima. Leaves beyond n are neutral: sum 0,
; min UINT64_MAX, max 0, so ranges must stay within n.
;
;   seg_u64_build(rdi=ctx, rsi=values) -> eax 0/1
;   seg_u64_add(rdi=ctx, rsi=index, rdx=delta) -> eax 0/1
;   seg_u64_sum(rdi=ctx, rsi=begin, rdx=end, rcx=out) -> eax 0/1
;   seg_u64_min(rdi=ctx, rsi=begin, rdx=end, rcx=out) -> eax 0/1
;   seg_u64_max(rdi=ctx, rsi=begin, rdx=end, rcx=out) -> eax 0/1
;
; Point add wraps modulo 2^64; callers needing overflow detection use checked
; arithmetic before updating. Range is half-open. Update and query are
; O(log capacity); build is O(capacity).

SEG_U64_N     = 0
SEG_U64_CAP   = 8
SEG_U64_SUM   = 16
SEG_U64_MIN   = 24
SEG_U64_MAX   = 32
SEG_U64_VALID = 40
SEG_U64_SIZE  = 48

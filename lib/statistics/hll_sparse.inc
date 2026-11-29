; hll_sparse.inc - sparse HyperLogLog register representation.
;
; Entries are sorted by register index. Each entry is 4 bytes:
;   +0 index u16, +2 rank u8, +3 padding.
; Updates are O(log n + n) due to ordered insertion; this representation is
; intended for the sparse cardinality range, with dense conversion available.
;
; Context (32 bytes):
; +0 entries u8*
; +8 capacity u32
; +12 count u32
; +16 p u32
; +20 m u32
; +24 valid u32
;
; hll_sparse_init(rdi=ctx, rsi=entries, edx=capacity, ecx=p) -> eax 0/1
; hll_sparse_add(rdi=ctx, rsi=key) -> eax 0/1
; hll_sparse_merge(rdi=dst, rsi=src) -> eax 0/1
; hll_sparse_estimate(rdi=ctx) -> rax f64 bits
; hll_sparse_count(rdi=ctx) -> rax count
; hll_sparse_to_dense(rdi=sparse, rsi=dense) -> eax 0/1

HLS_ENTRIES = 0
HLS_CAP = 8
HLS_COUNT = 12
HLS_P = 16
HLS_M = 20
HLS_VALID = 24
HLS_SIZE = 32

; rmq_u32.inc - immutable static range minimum/maximum over u32 values.
;
; Caller supplies two level-major tables, each n*(floor(log2(n))+1) u32.
; The build copies the source into level 0; later source changes do not affect
; the index. Queries use one half-open interval and an idempotent sparse-table
; overlap, O(1) after O(n log n) construction.
;
;   rmq_u32_build(rdi=ctx, rsi=src, rdx=n, rcx=min_table, r8=max_table)
;       -> eax 0 ok, 1 invalid, 2 table level overflow
;   rmq_u32_min(rdi=ctx, rsi=begin, rdx=end, rcx=out) -> eax 0/1
;   rmq_u32_max(rdi=ctx, rsi=begin, rdx=end, rcx=out) -> eax 0/1
;
; The context is 48 bytes.

RMQ_U32_N      = 0
RMQ_U32_LEVELS = 8
RMQ_U32_VALID  = 12
RMQ_U32_MIN    = 16
RMQ_U32_MAX    = 24
RMQ_U32_SIZE   = 32

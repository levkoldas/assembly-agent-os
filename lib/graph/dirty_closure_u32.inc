; dirty_closure_u32.inc - transitive dependents of changed graph vertices.
;
; Context (DC_*), caller-owned:
;   +0  n              u64 vertex count
;   +8  row            u32[n+1] reverse-dependency CSR offsets
;   +16 col            u32[E] dependent vertices
;   +24 changed        const u8 bitmap, one bit per vertex
;   +32 dirty          u8 output bitmap, one bit per vertex
;   +40 work           u32[n] queue
;   +48 work_bytes     u64
;   +56 bitmap_bytes   u64; must be at least ceil(n/8)
;   +64 size
;
; dirty_work_bytes(rdi=n) -> RAX bytes (4*n), or 0 for n == 0/overflow.
;
; dirty_closure_u32(rdi=context) -> EAX
;   0 success, 1 invalid argument or graph, 2 work too small.
;
; The graph has an edge u -> v when v depends on u, so dirtying u also
; dirties every reachable dependent. The output is cleared first, then a
; breadth-first closure is computed from every set bit in changed. Bits at or
; above n are cleared in dirty. Content-hash reuse and snapshot publication
; remain the build owner's responsibility.

DC_N            = 0
DC_ROW          = 8
DC_COL          = 16
DC_CHANGED      = 24
DC_DIRTY        = 32
DC_WORK         = 40
DC_WORK_BYTES   = 48
DC_BITMAP_BYTES = 56
DC_SIZE         = 64

DC_OK           = 0
DC_EINVAL       = 1
DC_EWORK        = 2

assert DC_SIZE = 64

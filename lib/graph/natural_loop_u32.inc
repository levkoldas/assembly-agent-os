; natural_loop_u32.inc - natural loop of one back edge.
;
; natural_loop_work_bytes(rdi=n, rsi=edges) -> RAX bytes, or 0.
;   Work holds a predecessor CSR (n+1 offsets, E vertices), an n-entry
;   cursor, and an n-entry DFS stack.
;
; Context fields (NL_*): n, root, row_ptr, col_idx, idom, bitmap, work,
; work_bytes, bitmap_bytes. The graph is the forward CSR accepted by
; dominators_u32; idom is its n-entry result (root self, 0xffffffff for
; unreachable vertices).
;
; natural_loop_u32(rdi=ctx, esi=source, edx=header) -> EAX
;   0 success, 1 invalid argument, 2 work buffer too small,
;   3 bitmap too small, 4 no such edge or header does not dominate source.
;
; A back edge is a graph edge header -> source for which header dominates
; source. The natural loop contains header, source, and every vertex that
; can reach source through predecessors without passing through header.
; The caller-owned bitmap receives one bit per vertex and is written only
; after the edge is proven to be a back edge.

NL_N            = 0
NL_ROOT         = 8
NL_ROW          = 16
NL_COL          = 24
NL_IDOM         = 32
NL_BITMAP       = 40
NL_WORK         = 48
NL_WORK_BYTES   = 56
NL_BITMAP_BYTES = 64
NL_SIZE         = 72

NL_OK           = 0
NL_EINVAL       = 1
NL_EWORK        = 2
NL_EBITMAP      = 3
NL_ENOTBACK     = 4

assert NL_SIZE = 72

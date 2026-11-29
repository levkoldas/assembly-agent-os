; dominance_frontier_u32.inc - dominance frontiers from immediate dominators.
;
; dominance_frontier_work_bytes(rdi=n, rsi=edges) -> RAX bytes, or 0.
;   Work holds a predecessor CSR (n+1 offsets, E vertices) and an n-entry
;   cursor.
;
; Context fields (DF_*): n, root, row_ptr, col_idx, idom, df_ptr, df_idx,
; df_capacity_edges, work, work_bytes. The graph is the same forward CSR used
; for dominators; idom is the n-entry result of dominators_u32 (root self,
; 0xffffffff for unreachable vertices). df_ptr receives n+1 u32 offsets and
; df_idx receives the frontier edges as vertex IDs.
;
; dominance_frontier_u32(rdi=ctx) -> EAX
;   0 success, 1 invalid argument, 2 output edge capacity too small.
;
; For each reachable join vertex b (at least two reachable predecessors),
; each predecessor runner walks the dominator chain until idom[b], adding b
; to the frontier of every visited node. Output is CSR; a short edge capacity
; leaves df_ptr valid and reports status 2 without writing a partial row.

DF_N          = 0
DF_ROOT       = 8
DF_ROW        = 16
DF_COL        = 24
DF_IDOM       = 32
DF_PTR        = 40
DF_IDX        = 48
DF_CAP        = 56
DF_WORK       = 64
DF_WORK_BYTES = 72
DF_SIZE       = 80

DF_OK         = 0
DF_EINVAL     = 1
DF_ECAP       = 2

assert DF_SIZE = 80

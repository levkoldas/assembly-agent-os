; dominators_u32.inc - immediate dominators of a directed graph.
;
; dominators_work_bytes(rdi=n, rsi=edges) -> RAX bytes, or 0 on overflow.
;
; Context fields (DOM_*): n, root, row_ptr, col_idx, idom, work, work_bytes.
; The graph is CSR: row_ptr has n+1 u32 offsets, col_idx has edges u32
; vertices. idom receives n u32 entries: the immediate dominator of each
; reachable vertex, the root itself for the root, and 0xffffffff for a vertex
; that is not reachable from the root.
;
; dominators_u32(rdi=ctx) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 internal graph error.
;
; Work layout (u32): n+1 predecessor offsets, E predecessor vertices, then
; dfnum n entries; vertex n+1 entries (DFS numbering is 1-based); parent, semi,
; label, ancestor, bucket_head, bucket_next, dfs_stack, dfs_iter, eval_stack
; each n entries. The implementation is
; Lengauer-Tarjan with iterative DFS and iterative path compression.
;
; The context, graph arrays and work are caller-owned and not internally
; synchronized.

DOM_N          = 0
DOM_ROOT       = 8
DOM_ROW        = 16
DOM_COL        = 24
DOM_IDOM       = 32
DOM_WORK       = 40
DOM_WORK_BYTES = 48
DOM_SIZE       = 56

DOM_OK         = 0
DOM_EINVAL     = 1
DOM_EWORK      = 2
DOM_EGRAPH     = 3

DOM_UNREACHABLE = 0xffffffff

assert DOM_SIZE = 56

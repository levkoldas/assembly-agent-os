; scc_u32.inc - Kosaraju strongly connected components over immutable CSR.
;
; The record carries forward and reversed CSR snapshots plus caller-owned work
; arrays: visited_u8[V], order_u32[V], stack_u32[V], edge_cursor_u64[V] and
; component_u32[V]. The reversed graph must contain exactly the inverse edges.
;
;   graph_csr_scc(rdi=record) -> rax component count, or -1 invalid
;
; Component identifiers are dense from zero. Vertices in one strongly connected
; component share an identifier. Two iterative passes are used: a forward DFS
; records finish order, then a reverse DFS assigns components in reverse order.
; O(V+E), O(V) work memory beyond the two published graphs.

SCC_OFFSETS  = 0
SCC_TARGETS  = 8
SCC_ROFFSETS = 16
SCC_RTARGETS = 24
SCC_V        = 32
SCC_VISITED  = 40
SCC_ORDER    = 48
SCC_STACK    = 56
SCC_EDGES    = 64
SCC_COMP     = 72
SCC_SIZE     = 80

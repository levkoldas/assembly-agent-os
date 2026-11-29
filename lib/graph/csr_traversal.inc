; csr_traversal.inc - traversal over published typed compressed sparse rows.
;
; A graph snapshot is offsets:u64[V+1] and targets:u32[E], with E=offsets[V].
; The arrays are immutable during a call. Work arrays are caller-owned:
;
;   graph_csr_bfs(rdi=offsets, rsi=targets, rdx=V, rcx=start,
;                 r8=visited_u8[V], r9=queue_u32[V])
;       -> rax reached vertex count, or -1 for invalid input/row.
;          Visited is cleared and each reached vertex is enqueued once.
;
;   graph_csr_toposort(rdi=offsets, rsi=targets, rdx=V,
;                      rcx=indegree_u32[V], r8=queue_u32[V],
;                      r9=order_u32[V])
;       -> rax number of vertices emitted, or -1 for invalid input/row.
;          A count below V reports a cycle; the emitted prefix is still a
;          valid topological order of the processed DAG portion.
;
; Target indices are checked against V; offsets must be nondecreasing and end
; at the published edge count. No recursion or allocation is used.

GRAPH_OK = 0

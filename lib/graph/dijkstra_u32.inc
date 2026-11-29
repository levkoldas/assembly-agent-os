; dijkstra_u32.inc - nonnegative shortest paths over immutable CSR.
;
; The caller fills one operation record. offsets is u64[V+1], targets and
; weights are u32[E], dist is u64[V], and prev is optional u32[V]. The heap
; context is an initialized indexed_heap_u64 with n >= V and capacity >= V.
;
;   graph_csr_dijkstra(rdi=record) -> rax settled vertex count, or -1 invalid
;
; dist[start] = 0 and other distances are UINT64_MAX. prev receives
; UINT32_MAX for unreached vertices when supplied. A path-sum overflow skips
; that edge rather than wrapping.

GD_OFFSETS = 0
GD_TARGETS = 8
GD_WEIGHTS = 16
GD_V       = 24
GD_START   = 32
GD_DIST    = 40
GD_PREV    = 48
GD_HEAP    = 56
GD_VALID   = 64
GD_SIZE    = 72

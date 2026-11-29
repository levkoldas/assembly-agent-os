; topo_u32.inc - Kahn topological order with a concrete cycle witness.
;
; Context (80 bytes), caller-owned:
;   +0  vertex count V        (u64)
;   +8  CSR offsets           (u64[V+1])
;   +16 CSR targets           (u32[E])
;   +24 order output          (u32[V])
;   +32 order capacity        (u64, must be >= V)
;   +40 workspace             (16-byte aligned)
;   +48 workspace capacity    (u64 bytes)
;   +56 cycle output          (u32[V])
;   +64 cycle capacity        (u64, must be >= V)
;   +72 cycle length          (u64, written)
;
; topo_u32(rdi=context) -> eax
;   TOPO_OK      acyclic; order[0..V) is a topological order
;   TOPO_ECYCLE  cyclic; cycle[0..length) lists vertices v0..v(k-1)
;                where each vi -> v(i+1) and v(k-1) -> v0
;   TOPO_EINVAL  invalid pointers, non-monotone CSR offsets, an edge target
;                outside [0,V), or output capacity below V
;   TOPO_EWORK   workspace absent or smaller than 17*V bytes
;
; Workspace layout: u32 indegree[V], u32 queue/stack[V], u32 next_edge[V],
; u32 parent[V], u8 state[V].  The residual graph contains every cycle, so an
; iterative DFS over vertices with residual indegree > 0 finds a witness.
; Time O(V+E); space O(V).

TOPO_V          = 0
TOPO_OFF         = 8
TOPO_TGT         = 16
TOPO_ORDER       = 24
TOPO_ORDER_CAP   = 32
TOPO_WORK        = 40
TOPO_WORKCAP     = 48
TOPO_CYCLE       = 56
TOPO_CYCLE_CAP   = 64
TOPO_CYCLE_LEN   = 72
TOPO_SIZE        = 80

TOPO_OK          = 0
TOPO_ECYCLE      = 1
TOPO_EINVAL      = 2
TOPO_EWORK       = 3

; 17 bytes per vertex: four u32 arrays and one u8 state array.
TOPO_WORK_PER_VERTEX = 17

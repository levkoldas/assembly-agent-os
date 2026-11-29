; push_relabel_u64.inc - FIFO push-relabel maximum flow.
;
; Context (PR_*), caller-owned:
;   +0  vertices    u64 V
;   +8  edges       u64 E
;   +16 tails       u32[E] edge sources
;   +24 heads       u32[E] edge destinations
;   +32 capacities  u64[E]
;   +40 source      u32
;   +48 sink        u32
;   +56 work        caller-owned residual/work memory
;   +64 work_bytes  u64
;   +72 flow        u64 output maximum flow
;   +80 size
;
; push_relabel_cut_u32(rdi=context, rsi=bitmap, rdx=bitmap_bytes)
;       -> EAX 0 success, 1 invalid argument; RDX = source-side count
;   After a completed flow call, walks residual arcs with positive capacity
;   from source and sets one bit per reachable vertex. The bitmap needs
;   ceil(vertices/8) bytes. The source is included and the sink excluded on a
;   valid nonempty cut. The work buffer must still belong to this context.
;
; push_relabel_work_bytes(rdi=V, rsi=E) -> RAX bytes, or 0 on overflow.
;   Work layout, in order:
;     residual capacities  u64[2E]
;     excess               u64[V]
;     residual offsets     u32[V+1]
;     residual adjacency   u32[2E]
;     heights              u32[V]
;     current arcs         u32[V]
;     FIFO queue           u32[V]
;     in-queue bytes       u8[V]
;   Total 24*E + 25*V + 4 bytes.
;
; push_relabel_u64(rdi=context) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 flow overflow.
;
; Each input edge contributes a forward residual arc and a zero reverse arc;
; reverse capacities are updated in place through arc ^ 1. Initial excess is
; created by saturating every outgoing arc of the source. Active vertices are
; discharged from a FIFO queue with current-arc relabeling. Heights start at
; zero except height[source] = V. The selected FIFO baseline is O(V^3) work
; and O(V+E) resident memory. The graph is a directed multigraph; parallel
; and antiparallel edges are distinct arcs.

PR_V           = 0
PR_E           = 8
PR_TAIL        = 16
PR_HEAD        = 24
PR_CAP         = 32
PR_SRC         = 40
PR_SINK        = 48
PR_WORK        = 56
PR_WORK_BYTES  = 64
PR_FLOW        = 72
PR_SIZE        = 80

PR_OK          = 0
PR_EINVAL      = 1
PR_EWORK       = 2
PR_EOVERFLOW   = 3

assert PR_SIZE = 80

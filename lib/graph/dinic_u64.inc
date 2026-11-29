; Dinic maximum flow on a caller-owned residual network.
;
; Context layout (MF_*):
;   n         u64 vertex count
;   head      i32* n adjacency heads
;   to        u32* edge endpoints, edge capacity entries
;   next      i32* next-edge links, edge capacity entries
;   cap       u64* residual capacities, edge capacity entries
;   edge_cap  u64 directed edge slots, including reverse edges
;   used      u64 slots used
;   level     i32* n BFS levels
;   it        i32* n current-edge cursors
;   queue     u32* n BFS queue
;   flow      u64 final flow
;   src       u32
;   sink      u32
;   (size 96)
;
; dinic_init(rdi=context) -> eax 0/1 initializes the heads and counters.
; dinic_add_edge(rdi=context, esi=u, edx=v, rcx=capacity) -> eax 0/1 appends
;   a directed edge and its zero-capacity reverse edge.
; dinic_maxflow(rdi=context, esi=source, edx=sink, rcx=out_flow) -> eax 0/1
;   runs level BFS plus blocking-flow DFS and writes the maximum flow.
;
; All arrays are caller-owned and distinct; zero-capacity edges are accepted.
; The algorithm is O(V^2 E) worst case and O(V+E) storage beyond the edge
; arrays. Recursion depth is bounded by the number of vertices.

MF_N = 0
MF_HEAD = 8
MF_TO = 16
MF_NEXT = 24
MF_CAP = 32
MF_EDGE_CAP = 40
MF_USED = 48
MF_LEVEL = 56
MF_IT = 64
MF_Q = 72
MF_FLOW = 80
MF_SRC = 88
MF_SINK = 92
MF_SIZE = 96

assert MF_SIZE = 96
assert MF_CAP = 32
assert MF_USED = 48

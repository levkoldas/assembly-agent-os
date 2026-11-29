; astar_u32.inc - A* shortest paths over immutable CSR with u32 edge weights.
;
; The graph record is read-only and caller owned:
;
;   offset  field
;   0       V        u64 vertex count, 1 <= V <= 0xFFFFFFFF
;   8       offsets  u64[V+1], offsets[0] == 0, nondecreasing, offsets[V] == E
;   16      targets  u32[E], every target < V while the search visits it
;   24      weights  u32[E]
;   32      heur     u32[V] precomputed heuristic h(v), non-null; the
;                    search only reads it
;
; The work record is caller owned scratch; all arrays must have at least V
; entries and must not be shared by concurrent calls:
;
;   offset  field
;   0       dist     u64[V]
;   8       parent   u32[V]
;   16      closed   u8[V]
;   24      keys     u64[V] heap keys (f = g + h)
;   32      nodes    u32[V] heap node IDs
;   40      pos      u32[V] heap index + 1, 0 means absent
;   48      gen      u64 incremented once per accepted call
;   56      path_len u64 written by the callee (see below)
;
;   astar_u32(rdi=graph, rsi=start, rdx=goal, rcx=work,
;             r8=out_path, r9=path_cap) -> eax status
;
; out_path is a caller-owned u32[path_cap] buffer, required non-null when
; path_cap is nonzero. The callee always writes work->path_len:
;   found            length of the optimal path, which may be larger than
;                    path_cap; the first min(path_len, path_cap) nodes are
;                    written in forward order (start first)
;   no path          0
;   invalid/overflow 0 (work is not touched at all for an invalid record)
;
; Status:
;   0  path found and fully written
;   1  invalid argument or malformed CSR (null pointer, out-of-range node,
;      nonmonotonic offsets, target >= V)
;   2  path found but path_cap is too small; work->path_len is the required
;      length and the prefix fits the buffer
;   3  goal unreachable
;   4  inconsistent heuristic or f/g overflow. The heuristic must be
;      consistent: h(u) <= w(u,v) + h(v) for every stored edge. The search
;      closes each vertex once and never reopens it (Hart, Nilsson and
;      Raphael 1968; consistency makes the first expansion of a vertex
;      optimal), so an admissible but inconsistent h is rejected too. To
;      stay safe on a violated contract every relaxed edge is checked and a
;      violation returns 4 instead of a possibly suboptimal path.
;
; Ties are broken by smaller f, then by smaller node ID, so the result is
; deterministic for a given graph and heuristic. The caller computes h
; before the call (for example a straight-line bound, or exact reverse
; distances), so the search makes no calls outside this module. Vertices
; that cannot reach the goal are still checked on every relaxed edge;
; giving them 0xFFFFFFFF keeps an otherwise consistent table consistent.
;
; The call uses no global state and performs no allocation. A single call
; owns the work record from entry to return; alternating calls with
; distinct work records are independent, and work->gen increases by one
; per accepted call.

ASG_V       = 0
ASG_OFFSETS = 8
ASG_TARGETS = 16
ASG_WEIGHTS = 24
ASG_HEUR    = 32
ASG_SIZE    = 40

ASW_DIST     = 0
ASW_PARENT   = 8
ASW_CLOSED   = 16
ASW_KEYS     = 24
ASW_NODES    = 32
ASW_POS      = 40
ASW_GEN      = 48
ASW_PATH_LEN = 56
ASW_SIZE     = 64

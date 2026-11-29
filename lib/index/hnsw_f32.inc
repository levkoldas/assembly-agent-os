; hnsw_f32.inc - hierarchical navigable small-world index for f32 squared
; L2, built and searched through the parts contract of lib/base/parts.inc.
;
; Algorithm: Malkov and Yashunin, "Efficient and robust approximate nearest
; neighbor search using Hierarchical Navigable Small World graphs", IEEE
; TPAMI 42(4), 2020 (arXiv:1603.09320).  Levels are drawn from
; splitmix64(id+seed) with P(level >= l) = m^-l (the paper's mL = 1/ln m),
; capped at HNSW_MAX_LEVEL.  A search descends greedily (beam 1) through the
; layers above the target layer, then runs the paper's SEARCH-LAYER best-first
; search with breadth ef.  Neighbours are chosen by the paper's
; SELECT-NEIGHBORS-HEURISTIC (Algorithm 4, without extendCandidates or
; keepPrunedConnections) with the occlusion test of hnswlib's
; getNeighborsByHeuristic2: candidates are taken nearest first and e is
; dropped when an already kept r has dist(e, r) < dist(e, base).  Unlike
; nearest-cap selection it keeps links between clusters: with this batch
; build on a 24-cluster corpus (n 3000, d 16, the shape of tests/hnsw_test.c)
; nearest-cap selection plateaued at 0.65 recall@10 for every ef up to 160,
; the heuristic reaches 1.0 at ef 40 (measured).  A new point keeps up to
; m links per layer; a row holds at most cap = m0 links at layer 0 and m
; above.  Results are approximate; recall is a measured property.
;
; Index record (HNSW_SIZE bytes, caller-owned, as are all arrays):
;   vecs    f32[n*dim]                  read-only
;   levels  u8[n]                       written by build
;   links   u32[n*HNSW_LAYERS*m0]       row (id*HNSW_LAYERS + layer) * m0
;   counts  u32[n*HNSW_LAYERS]          live links per row
; The caller fills VECS..SEED (except COUNT/ENTRY/TOP) before building.  An
; index that was never built has COUNT 0 and every search returns zero
; results.  Build sets COUNT = n, ENTRY = the lowest id of the highest level
; and TOP = that level.  After build the record and its arrays are immutable:
; any number of concurrent searches read them without synchronisation.
;
; Search workspace (HNSW_WS_*, one per concurrently running search, the part
; work of both operations): a u16 visited-generation array over ids, the
; generation scheme of hnswlib's VisitedList (Malkov's reference
; implementation), so marks are reset by bumping the generation and the
; array is cleared only when a part starts and when the generation wraps;
; plus the search beam u64[ef].  A beam key is (squared distance bits << 32
; | id << 1 | expanded): the distance is non-negative so its bits order as
; the float, and ids are distinct, so keys order by (distance, id) and every
; tie is broken by the smaller id.  The beam is the sorted ef-best list with
; "expanded" flags of DiskANN's GreedySearch (Subramanya et al., NeurIPS
; 2019).  It is equivalent to SEARCH-LAYER's candidate and result heaps: a
; candidate the paper would still expand is never worse than the worst
; result, so it is in the beam; one that left the beam is worse than every
; kept result and would end the paper's loop.  It needs ef keys instead of
; heaps sized by the visited set.  Workspace bytes: HNSW_WS_BEAM + 8*ef +
; align8(2*ids).
;
; Build (context HNSWB_*, PT header first; the caller sets HNSWB_INDEX):
;   hnsw_build_plan(rdi=ctx, esi=parts) -> eax 0, HNSW_EINVAL, HNSW_ECAP
;   hnsw_build_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0, HNSW_EINVAL,
;                                                         HNSW_ENAN
;   hnsw_build_merge(rdi=ctx) -> eax 0 or PARTS_MORE
; Prefix-doubling batch insertion of ParlayANN (Manohar, Shen, Blelloch,
; Dhulipala, Gu, Simhadri and Sun, "ParlayANN: Scalable and Deterministic
; Parallel Graph-Based Approximate Nearest Neighbor Search Algorithms",
; PPoPP 2024, Algorithm 3 and section 4.2): ids are inserted in batches
; [start, end) with end = min(2*start, start + theta, n), the first batch
; being point 0 alone and theta = max(1, n / HNSW_BATCH_DIV) (the paper's
; 0.02n batch-size cap).  Each batch takes up to two phases:
;   insert  parts are blocks of the batch.  A point checks its vector is
;           finite, draws its level, clears its count rows and runs the
;           sequential HNSW insertion search against the graph frozen at
;           batch start (entry, top, rows of ids < start), writing only its
;           own rows: up to m heuristic neighbours, nearest first.  Nothing in
;           the frozen graph links to a batch point yet, so no part reads a
;           row another part writes.  Points in one batch do not link to
;           each other, as in the paper.
;   link    (skipped for the first batch) parts are id ranges of the
;           existing nodes [0, start).  Every part scans the batch's rows in
;           ascending id and layer order and adds each reverse edge whose
;           target it owns: appended while the target row has room, else
;           the row is re-selected by the heuristic from its links plus the
;           new source, ordered by (distance to the target, id) - the
;           paper's shrink step, applied per edge in that fixed order.  This
;           replaces the paper's semisort of reverse edges by target: the
;           scan costs O(parts * batch edges) u32 reads, negligible next to
;           the insertion searches, and needs no shared memory.
;   merge   moves to the link phase, or makes the batch's highest-level point
;           (lowest id first) the entry when it is above the top, sets COUNT
;           = end and plans the next batch.
; Batch boundaries depend on n only and every row is written by one part in
; a fixed order, so levels, counts, ENTRY, TOP and every link slot below its
; row's count are a function of vecs, n, dim, m, m0, efconst and seed: they
; are identical for every `parts` value and every schedule.  Link slots at
; or past a row's count are never read and their contents are unspecified.
; The part work is one search workspace (ef = min(efconst, n), ids = n); no
; shared work.  Build work is that of sequential HNSW (insertion searches
; plus O(cap^2*dim) per overflowing reverse edge); the graph each point
; sees has at least half the points the sequential order would show it,
; the paper's accuracy argument.
;
; Batched search (context HNSWQ_*, PT header first; the caller sets INDEX,
; QUERIES, NQ, K, EF and the three outputs):
;   hnsw_search_batch_plan(rdi=ctx, esi=parts) -> eax 0 or HNSW_EINVAL
;   hnsw_search_batch_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0,
;                                                  HNSW_EINVAL, HNSW_ENAN
;   hnsw_search_batch_merge(rdi=ctx) -> eax 0
; Parts are query blocks [part*nq/P, (part+1)*nq/P).  Query q (f32[dim] at
; QUERIES + q*dim*4) writes out_counts[q] = r = min(k, COUNT, beam size) and
; out_ids/out_dists[q*k + j] for j < r, nearest first by (distance, id);
; slots j >= r are not written.  Distances are the squared L2 the search
; computed (no reranking).  The plan uses KEFF = min(k, COUNT) and EFF =
; min(max(ef, KEFF), COUNT).  A non-finite query fails its part with
; HNSW_ENAN.  Each query reads only the immutable index and writes only its
; own slots, so the outputs are identical for every split and schedule.
;
; Distances are lib/numeric/vector_f32's vec_f32_l2sq (four SSE lane sums,
; (0+2)+(1+3), then the scalar tail): a fixed order, so each distance is a
; deterministic function of its two vectors.  Nothing is allocated; there is
; no global state.

include '../base/parts.inc'

HNSW_MAX_LEVEL   = 6
HNSW_LAYERS      = HNSW_MAX_LEVEL + 1
HNSW_NIL         = 0xFFFFFFFF
HNSW_ID_LIMIT    = 0x0FFFFFFF       ; ids and n*HNSW_LAYERS*m0 fit 28 bits
HNSW_M0_LIMIT    = 64
HNSW_BATCH_DIV   = 50               ; theta = n / 50, ParlayANN's 0.02n

HNSW_OK          = 0
HNSW_EINVAL      = 1
HNSW_ECAP        = 2
HNSW_ENAN        = 3

; Index record.
HNSW_VECS        = 0                ; f32*
HNSW_N           = 8                ; u32 vectors
HNSW_DIM         = 12               ; u32
HNSW_LEVELS      = 16               ; u8*
HNSW_LINKS       = 24               ; u32*
HNSW_COUNTS      = 32               ; u32*
HNSW_M           = 40               ; u32 upper-layer degree
HNSW_M0          = 44               ; u32 layer-0 degree, m <= m0 <= 64
HNSW_EFCONST     = 48               ; u32 construction breadth
HNSW_COUNT       = 52               ; u32 built points (build)
HNSW_ENTRY       = 56               ; u32 entry id (build)
HNSW_TOP         = 60               ; u32 entry level (build)
HNSW_SEED        = 64               ; u64 level seed
HNSW_SIZE        = 72

; Search workspace.
HNSW_WS_GEN      = 0                ; u32 current visited generation
HNSW_WS_NVIS     = 4                ; u32 ids covered by the visited array
HNSW_WS_EF       = 8                ; u32 beam capacity
HNSW_WS_BEAM     = 16               ; u64[ef], then u16 visited[nvis]

; Build context.
HNSWB_INDEX      = PT_HDR_SIZE      ; HNSW index record*
HNSWB_START      = PT_HDR_SIZE + 8  ; u32 first id of the batch
HNSWB_END        = PT_HDR_SIZE + 12 ; u32 end of the batch
HNSWB_STEP       = PT_HDR_SIZE + 16 ; u32 HNSWB_STEP_*
HNSWB_PPLAN      = PT_HDR_SIZE + 20 ; u32 parts requested at plan
HNSWB_THETA      = PT_HDR_SIZE + 24 ; u32 batch-size cap
HNSWB_SIZE       = PT_HDR_SIZE + 32

HNSWB_STEP_INSERT = 0
HNSWB_STEP_LINK   = 1

; Batched search context.
HNSWQ_INDEX      = PT_HDR_SIZE      ; HNSW index record*
HNSWQ_QUERIES    = PT_HDR_SIZE + 8  ; f32[nq*dim]
HNSWQ_NQ         = PT_HDR_SIZE + 16 ; u32
HNSWQ_K          = PT_HDR_SIZE + 20 ; u32 output stride
HNSWQ_EF         = PT_HDR_SIZE + 24 ; u32 requested breadth
HNSWQ_KEFF       = PT_HDR_SIZE + 28 ; u32 plan
HNSWQ_EFF        = PT_HDR_SIZE + 32 ; u32 plan
HNSWQ_OUT_IDS    = PT_HDR_SIZE + 40 ; u32[nq*k]
HNSWQ_OUT_DISTS  = PT_HDR_SIZE + 48 ; f32[nq*k]
HNSWQ_OUT_COUNTS = PT_HDR_SIZE + 56 ; u32[nq]
HNSWQ_SIZE       = PT_HDR_SIZE + 64

assert HNSW_SEED mod 8 = 0
assert HNSW_ID_LIMIT * 2 < 0x100000000

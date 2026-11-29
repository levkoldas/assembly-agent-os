; vamana_f32.inc - bounded-degree Vamana/DiskANN graph for f32 squared L2:
; an immutable index, a caller-owned per-search workspace, a deterministic
; parallel build and batched or page-resumable searches.
;
; Algorithms: Subramanya et al., "DiskANN: Fast Accurate Billion-point
; Nearest Neighbor Search on a Single Node", NeurIPS 2019 (Vamana: greedy
; search, robust pruning, two passes with alpha = 1 then alpha); Manohar,
; Shen, Blelloch, Dhulipala, Gu, Simhadri and Sun, "ParlayANN: Scalable and
; Deterministic Parallel Graph-Based Approximate Nearest Neighbor Search
; Algorithms", PPoPP 2024, arXiv:2305.04359 (section 3.1, Algorithm 3:
; prefix-doubling batch insertion with reverse edges grouped by target).
;
; Graph view (VV_*, VV_SIZE bytes).  The index embeds one at VAM_VIEW; a
; page-backed search takes one directly.  All arrays are caller-owned:
;   vecs   f32[n*dim]            read-only
;   graph  u32[n*(R+1)]          row id = [count][R neighbor ids]; only the
;                                first count ids of a row are meaningful
;   loaded u8[page_count]        page presence for a paged search, or 0 when
;                                every row is resident
; Page p holds rows [p*page_rows, (p+1)*page_rows) at their natural place in
; graph, so a resident graph and a paged one have the same bytes.
;
; Search workspace (VWS_*, vamana_ws_size(n, L) bytes = align8(VWS_HDR +
; 8*L + n)), one per concurrently running search; it is the part work of
; batched search and part of the build's part work:
;   header, then the beam u64[L], then marks u8[n].
; The beam is DiskANN's GreedySearch list: the L best keys found so far,
; ascending, key = (squared distance bits << 32) | id.  Distances are
; non-negative (or +inf), so the bits order as the floats and keys order by
; (distance, id); ids in the beam are distinct.  Each step expands the
; first unexpanded entry and inserts its unseen neighbours; the search ends
; when every entry is expanded.  marks[id] is 2*gen when id was seen and
; 2*gen+1 when it was expanded in the current search (gen 1..VWS_GEN_MAX),
; so a search starts by bumping gen and the n marks are cleared only by
; vamana_ws_init and when gen wraps (the generation scheme of hnswlib's
; VisitedList).  The beam needs 8*L bytes, not a heap sized by the visited
; set: a candidate the heap formulation would still expand is never worse
; than the L-th result, so it is in the beam.
;
;   vamana_ws_size(edi=n, esi=L) -> rax bytes
;   vamana_ws_init(rdi=ws, esi=n, edx=L) -> eax 0 or VAM_EINVAL
;       Sets the workspace for n ids and beams up to L (both >= 1).
;
; Build (context VAM_*, PT header first, lib/base/parts.inc).  The caller
; sets VV_VECS, VV_GRAPH, VV_N, VV_DIM, VV_R in the view, VAM_L and
; VAM_ALPHA, then plans and runs every phase:
;   vamana_build_plan(rdi=ctx, esi=parts) -> eax 0 or VAM_EINVAL
;       Requires 2 <= n, 1 <= dim, 1 <= R < n, R <= L <= n and finite
;       alpha >= 1.  Sets the rest of the view (no pages, medoid 0), clears
;       VAM_BUILT, plans the PREP phase and the work sizes below.
;   vamana_build_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, VAM_EINVAL or VAM_ENAN
;   vamana_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or VAM_EINVAL
; Phases (VAM_STEP):
;   PREP    one part: rejects non-finite vectors (VAM_ENAN), takes as start
;           point the vector nearest the centroid (f64 sums in index order,
;           lowest id on ties; DiskANN's medoid start), draws the insertion
;           order (Fisher-Yates, Knuth TAOCP vol. 2, Algorithm 3.4.2P, with
;           splitmix64 from VAM_SEED, Steele, Lea and Flood, OOPSLA 2014,
;           reduced by Lemire's multiply-shift, ACM TOMACS 29(1), 2019;
;           bias < (i+1)/2^64), moves the start point first and empties
;           every row.
;   Then two passes over the order, alpha = 1 and then VAM_ALPHA, each in
;   batches of positions [lo, hi): hi = lo + min(lo + 1, bmax), capped at
;   n, with bmax = max(1, n / VAM_BATCH_DIV) (ParlayANN's prefix doubling
;   [2^i - 1, 2^(i+1) - 1) truncated at theta = 0.02n).  A batch runs:
;   SEARCH  parts are blocks of the batch.  Point p runs GreedySearch with
;           beam L from the start point over the graph frozen at batch
;           start, then robust-prunes the beam plus p's current neighbours
;           (empty in the first pass) into its new row in shared work.  It
;           writes only its own slot and its workspace; the graph is
;           read-only in this phase.
;   LINK    parts are id ranges [n*t/P, n*(t+1)/P) with P = min(parts, n).
;           A part copies the new rows of the batch points it owns into the
;           graph, sorts the reverse edges (target << 32 | source) that the
;           SEARCH merge bucketed to it, and for each target appends the
;           sources not already present when the row stays within R, else
;           robust-prunes the old neighbours plus those sources.  This is
;           ParlayANN's semisort of reverse edges by target with a counting
;           sort into the parts' ranges (serial in the merge, O(batch edges))
;           and a heapsort per range (lib/sequence heapsort_u64).
; Robust pruning (DiskANN Algorithm 2) walks the candidates nearest first,
; skipping p itself and repeats, and keeps a candidate c unless a kept
; neighbour s has alpha * D(s, c) <= D(p, c); it stops at R neighbours.  As
; in the DiskANN and ParlayANN codes alpha scales squared distances.  The
; candidates are the final beam (the L nearest nodes the search evaluated)
; plus the current row, not the paper's expanded set V, whose size has no
; bound; this keeps part work O(L + R).
; Determinism: batch boundaries depend on n only, each new row depends only
; on the frozen graph and the vectors, and each target row is rewritten by
; one part from its old contents, the batch's new rows and its sources in
; ascending id.  The graph (every row's count and first count ids) and the
; medoid are therefore functions of vecs, n, dim, R, L, alpha, VAM_SEED and
; VAM_BATCH_DIV alone: identical for every `parts` value and schedule.
; Slots past a row's count are unspecified.  Distances use a fixed
; summation order (8-wide SSE partial sums, fixed reduction, scalar tail),
; and D(a, b) = D(b, a) bit for bit.
; Work: 2 passes of n searches plus O((L + R) * R * dim) prune per point and
; per overfull target; the serial merges are O(batch * R) per batch plus
; O(n * dim) for PREP.  Part work: vamana_ws_size(n, L) + 8 * (R + max(L,
; bmax)) bytes (VAM_PW_KEYS gives the key area).  Shared work, 8-aligned:
;   centroid f64[dim], reverse edges u64[bmax*R], bucket ends u64[P+1],
;   new rows u32[bmax*(R+1)], order u32[n].
; After the final merge VAM_BUILT is 1 and the index is immutable: any
; number of searches read it without synchronisation.
;
; Batched search (context VAMQ_*, PT header first):
;   vamana_search_batch_plan(rdi=ctx, esi=parts) -> eax 0 or VAM_EINVAL
;       Requires a built index, nq >= 1 and 1 <= k <= ef <= n.  PT_PARTS =
;       min(parts, nq); part work vamana_ws_size(n, ef); no shared work.
;   vamana_search_batch_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, VAM_EINVAL or VAM_ENAN (a non-finite query)
;   vamana_search_batch_merge(rdi=ctx) -> eax 0
; Part t searches queries [nq*t/P, nq*(t+1)/P) (f32[dim] each at QUERIES +
; q*dim*4) with beam ef and writes out_counts[q] = r = min(k, beam size),
; out_ids/out_dists[q*k + j] nearest first for j < r and VAM_NIL / +inf for
; r <= j < k.  A query reads only the immutable index, so results are
; identical for every split and schedule.  Distances are the squared L2 the
; search computed; results are approximate (recall is measured).
;
; Page-resumable search (one query, the caller's loop):
;   vamana_paged_begin(rdi=view, rsi=ws, rdx=query, ecx=L)
;       -> eax 0, VAM_EINVAL or VAM_ENAN
;       Requires valid view fields (pages covering n when loaded != 0,
;       medoid < n), ws initialised for this n and 1 <= L <= its capacity.
;   vamana_paged_step(rdi=view, rsi=ws) -> eax VAMP_DONE, VAMP_NEED_PAGE or
;                                              -VAM_EINVAL
;       On VAMP_NEED_PAGE, VWS_REQUEST names the page whose row is needed
;       next; the caller fills that page of graph, sets loaded[page] = 1 and
;       steps again.  A row whose count exceeds R or with an id >= n fails.
;   vamana_paged_results(rdi=ws, rsi=out_ids, rdx=out_dists, ecx=k)
;       -> eax min(k, beam size), or -VAM_EINVAL before VAMP_DONE
; The paged search runs the same beam code as batched search, so it returns
; the same ids and distances.  The workspace keeps the query pointer from
; vamana_paged_begin until VAMP_DONE or a failure; the caller keeps the
; query, view and arrays unchanged until then (pages only gain rows).  No
; allocation, global state or callback is used.

include '../base/parts.inc'

VAM_OK          = 0
VAM_EINVAL      = 1
VAM_ENAN        = 3

VAM_NIL         = 0xFFFFFFFF
VAM_BATCH_DIV   = 50                ; bmax = n / 50, ParlayANN's 0.02n
VAM_SEED        = 0x56414D414E41    ; insertion-order seed ("VAMANA")

VAMP_NEED_PAGE  = 1
VAMP_DONE       = 2

; Graph view.
VV_VECS         = 0                 ; f32*
VV_GRAPH        = 8                 ; u32* rows of R+1
VV_LOADED       = 16                ; u8* page flags or 0
VV_N            = 24                ; u32
VV_DIM          = 28                ; u32
VV_R            = 32                ; u32 degree bound
VV_MEDOID       = 36                ; u32 start point
VV_PAGE_ROWS    = 40                ; u32
VV_PAGE_COUNT   = 44                ; u32
VV_SIZE         = 48

; Search workspace.
VWS_N           = 0                 ; u32 ids covered by marks
VWS_CAP         = 4                 ; u32 beam capacity
VWS_GEN         = 8                 ; u32 current generation
VWS_L           = 12                ; u32 beam width of this search
VWS_COUNT       = 16                ; u32 beam entries
VWS_CUR         = 20                ; u32 no unexpanded entry before this
VWS_REQUEST     = 24                ; u32 page needed (paged search)
VWS_STATE       = 28                ; u32 VWS_IDLE..VWS_FAILED
VWS_QUERY       = 32                ; f32*
VWS_HDR         = 40                ; u64 beam[cap], then u8 marks[n]
VWS_GEN_MAX     = 127

VWS_IDLE        = 0
VWS_RUN         = 1
VWS_DONE        = 2
VWS_FAILED      = 3

; Build context and index.
VAM_VIEW        = PT_HDR_SIZE       ; VV
VAM_L           = VAM_VIEW + VV_SIZE ; u32 build beam width
VAM_ALPHA       = VAM_L + 4         ; f32 second-pass alpha
VAM_BUILT       = VAM_L + 8         ; u32 1 after the final merge
VAM_STEP        = VAM_L + 12        ; u32 VAM_STEP_*
VAM_PASS        = VAM_L + 16        ; u32 0 or 1
VAM_PPLAN       = VAM_L + 20        ; u32 parts requested at plan
VAM_LO          = VAM_L + 24        ; u32 batch start in the order
VAM_HI          = VAM_L + 28        ; u32 batch end
VAM_BMAX        = VAM_L + 32        ; u32 batch-size cap
VAM_PW_KEYS     = VAM_L + 40        ; u64 key area offset in part work
VAM_SH_PAIRS    = VAM_L + 48        ; u64 shared offsets (centroid at 0)
VAM_SH_BUCKET   = VAM_L + 56
VAM_SH_NEWOUT   = VAM_L + 64
VAM_SH_ORDER    = VAM_L + 72
VAM_SIZE        = VAM_L + 80

VAM_STEP_PREP   = 0
VAM_STEP_SEARCH = 1
VAM_STEP_LINK   = 2
VAM_STEP_DONE   = 3

; Batched search context.
VAMQ_INDEX      = PT_HDR_SIZE       ; VAM*
VAMQ_QUERIES    = PT_HDR_SIZE + 8   ; f32[nq*dim]
VAMQ_IDS        = PT_HDR_SIZE + 16  ; u32[nq*k]
VAMQ_DISTS      = PT_HDR_SIZE + 24  ; f32[nq*k]
VAMQ_COUNTS     = PT_HDR_SIZE + 32  ; u32[nq]
VAMQ_NQ         = PT_HDR_SIZE + 40  ; u32
VAMQ_K          = PT_HDR_SIZE + 44  ; u32
VAMQ_EF         = PT_HDR_SIZE + 48  ; u32
VAMQ_SIZE       = PT_HDR_SIZE + 56

assert VAM_PW_KEYS mod 8 = 0
assert VAM_SIZE mod 8 = 0
assert VWS_HDR mod 8 = 0
assert 2 * VWS_GEN_MAX + 1 <= 255

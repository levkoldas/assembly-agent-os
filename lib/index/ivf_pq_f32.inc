; ivf_pq_f32.inc - inverted file with residual 8-bit product quantization
; (IVFADC), built and searched through the parts contract of
; lib/base/parts.inc.
;
; Algorithm: Jegou, Douze and Schmid, "Product Quantization for Nearest
; Neighbor Search", IEEE TPAMI 33(1), 2011, section IV (IVFADC): a coarse
; quantizer of nlist centroids routes each vector to one inverted list; the
; residual x - c(x) is split into m subspaces of dsub = d/m values, each
; encoded by the nearest of IVFPQ_KSUB = 256 codewords (one byte).  A query
; probes the nprobe lists whose centroids are nearest and, per probed list,
; builds the m*256 table of squared distances between the query residual
; q - c and every codeword (asymmetric distance computation); a list entry's
; approximate squared distance is the sum of its m table entries.  Coarse
; centroids and codebooks are trained by Lloyd's k-means; inverted lists
; are built by counting sort.
;
; Determinism (ParlayANN principle: Manohar, Shen, Blelloch, Dhulipala, Gu,
; Simhadri and Sun, "ParlayANN: Scalable and Deterministic Parallel Graph-
; Based Approximate Nearest Neighbor Search Algorithms", PPoPP 2024 - the
; parallel build must produce the index a fixed sequential order would):
; every byte of the index and of every search result depends only on the
; inputs, never on `parts` or on the schedule.
;   * Lloyd assignment is per point.  The centroid sums are reduced exactly:
;     each coordinate is pre-rounded to the fixed-point grid 2^-S, with S
;     chosen from the largest training magnitude so that train_count
;     summands cannot overflow 63 bits, and summed in i64.  Integer
;     addition is associative, so per-part partial sums (one slot per part
;     in the shared work, added in part order by the merge) equal the
;     sequential sum bit for bit.  This is the pre-rounding technique of
;     Demmel and Nguyen, "Parallel Reproducible Summation", IEEE Trans.
;     Computers 64(7), 2015.  The grid is max|x| * 2^-(61-L) with
;     L = bit length of train_count, finer than f32 summation's rounding.
;     A centroid is f32(f64(sum) * 2^-S / count); an empty cluster keeps
;     its previous centroid.
;   * Inverted lists: per-part list histograms of contiguous point blocks,
;     prefix sums in (list, part) order and a scatter in point order give
;     the stable counting sort: list l holds its vector ids ascending.
;   * Search results are the k smallest (distance, id) pairs, compared
;     lexicographically, of the probed candidates, so neither the probe
;     order nor ties depend on the scan.
;
; Index record (IVFPQ_SIZE bytes, caller-owned).  The caller sets every
; field and owns the arrays; ivf_pq_build fills coarse, codebook, codes,
; offsets and entries, after which the whole index is immutable and may be
; searched by any number of concurrent search operations.
;   IVFPQ_D        u32 dimensions d
;   IVFPQ_N        u32 vectors n
;   IVFPQ_NLIST    u32 coarse lists
;   IVFPQ_M        u32 subspaces m (d mod m = 0), code bytes per vector
;   IVFPQ_VECS     f32[n*d]           input vectors, retained for reranking
;   IVFPQ_COARSE   f32[nlist*d]       coarse centroids
;   IVFPQ_CODEBOOK f32[m*256*dsub]    codeword c of subspace s at (s*256+c)*dsub
;   IVFPQ_CODES    u8[n*m]            residual codes in list order: entry pos
;                                      has its m bytes at pos*m
;   IVFPQ_OFFSETS  u32[nlist+1]       list l is entries [offsets[l], offsets[l+1])
;   IVFPQ_ENTRIES  u32[n]             vector id of each list position
;
; Build (IVFPQB_SIZE context): the caller sets IVFPQB_INDEX, IVFPQB_TRAIN
; (training vectors: the first train_count of vecs, 1 <= train_count <= n,
; supplied in random order since centroids start at the first nlist and
; codewords at the first 256 training vectors, cyclically) and IVFPQB_ITERS
; (Lloyd iterations for the coarse quantizer and for the codebooks, >= 1).
;   ivf_pq_build_plan(rdi=ctx, esi=parts) -> eax 0, IVFPQ_EINVAL, IVFPQ_EWORK
;       PT_PARTS = min(parts, train_count).  PT_PART_WORK = 4*d (one
;       residual).  PT_SHARED_WORK = 4*n (coarse assignment, rounded to 8)
;       + 4*parts*nlist (list histograms, rounded to 8) + parts slots of
;       max(8*nlist*d + 4*nlist, 8*256*d + 4*256*m) bytes (k-means partial
;       sums), 8-byte aligned.  IVFPQ_EWORK means a size overflows 64 bits.
;   ivf_pq_build_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, IVFPQ_EINVAL, IVFPQ_ENAN (non-finite vector),
;          IVFPQ_ERANGE (a residual overflows f32)
;   ivf_pq_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or IVFPQ_EINVAL
; Phases (IVFPQB_STEP), part p covering point block [p*c/P, (p+1)*c/P):
;   RANGE    c = train_count: finiteness and max |x|          (1 phase)
;   COARSE   c = train_count: nearest centroid, fixed-point sums (iters)
;   ASSIGN   c = n: finiteness, coarse list, list histogram,
;            max |residual| of training vectors                (1 phase)
;   PQ       c = train_count: nearest codeword per subspace of the
;            residual, fixed-point sums                        (iters)
;   ENCODE   c = n: codes and entries scattered to list positions (1 phase)
; Merges are serial: O(parts*nlist*d) per coarse iteration, O(parts*256*d)
; per codebook iteration, O(parts*nlist) for the list prefix sums.  Part
; work is O(iters*train_count*(nlist + 256)*d + n*(nlist + 256)*d) in total.
;
; Search (IVFPQS_SIZE context), batched queries as parts:
;   IVFPQS_INDEX     built index
;   IVFPQS_QUERIES   f32[nq*d]
;   IVFPQS_NQ        u32 queries (>= 1)
;   IVFPQS_K         u32 results per query (>= 1)
;   IVFPQS_NPROBE    u32 probed lists (>= 1; values above nlist probe all)
;   IVFPQS_SHORTLIST u32 0: return approximate PQ distances; else >= k:
;                    keep that many approximate candidates and return the
;                    k nearest of them by exact squared L2 over vecs
;   IVFPQS_IDS       u32[nq*k], IVFPQS_DISTS f32[nq*k], IVFPQS_COUNTS u32[nq]
;   ivf_pq_search_batch_plan(rdi=ctx, esi=parts) -> eax 0 or IVFPQ_EINVAL
;       PT_PARTS = min(parts, nq) query blocks; no shared work; PT_PART_WORK
;       = 4*d (query residual, rounded to 8) + 4*256*m (distance table)
;       + 8*min(nprobe, nlist) (probe heap) + 8*max(k, shortlist)
;       (candidate heap) + 8*k when shortlist (rerank heap): the per-query
;       search workspace, reused for every query of the part.
;   ivf_pq_search_batch_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, IVFPQ_EINVAL or IVFPQ_ENAN (non-finite query)
;   ivf_pq_search_batch_merge(rdi=ctx) -> eax 0 (single phase)
; Query i writes counts[i] = r <= k results, ascending by (distance, id),
; to ids/dists[i*k .. i*k+r) and id 0xFFFFFFFF, distance +inf to the rest
; of its k slots.  r < k only when the probed lists (or the shortlist)
; hold fewer than k vectors.  Per query: O(nlist*d) coarse distances,
; O(nprobe*256*d) tables, O(L*(m + log c)) for the L scanned entries and
; O(shortlist*(d + log k)) rerank.  Distances use vec_f32_l2sq.

include '../base/parts.inc'

IVFPQ_D          = 0
IVFPQ_N          = 4
IVFPQ_NLIST      = 8
IVFPQ_M          = 12
IVFPQ_VECS       = 16
IVFPQ_COARSE     = 24
IVFPQ_CODEBOOK   = 32
IVFPQ_CODES      = 40
IVFPQ_OFFSETS    = 48
IVFPQ_ENTRIES    = 56
IVFPQ_SIZE       = 64

IVFPQB_INDEX     = PT_HDR_SIZE
IVFPQB_TRAIN     = PT_HDR_SIZE + 8
IVFPQB_ITERS     = PT_HDR_SIZE + 12
; Library state, set by plan and merge and read by parts.
IVFPQB_STEP      = PT_HDR_SIZE + 16  ; u32 IVFPQB_STEP_*
IVFPQB_ITER      = PT_HDR_SIZE + 20  ; u32 Lloyd iterations done this step
IVFPQB_SCALE     = PT_HDR_SIZE + 24  ; f64 2^S
IVFPQB_UNSCALE   = PT_HDR_SIZE + 32  ; f64 2^-S
IVFPQB_HIST      = PT_HDR_SIZE + 40  ; u64 shared offset of the histograms
IVFPQB_SLOTS     = PT_HDR_SIZE + 48  ; u64 shared offset of the slots
IVFPQB_SLOT      = PT_HDR_SIZE + 56  ; u64 bytes per slot
IVFPQB_SIZE      = PT_HDR_SIZE + 64

IVFPQB_STEP_RANGE  = 0
IVFPQB_STEP_COARSE = 1
IVFPQB_STEP_ASSIGN = 2
IVFPQB_STEP_PQ     = 3
IVFPQB_STEP_ENCODE = 4
IVFPQB_STEP_DONE   = 5

IVFPQS_INDEX     = PT_HDR_SIZE
IVFPQS_QUERIES   = PT_HDR_SIZE + 8
IVFPQS_NQ        = PT_HDR_SIZE + 16
IVFPQS_K         = PT_HDR_SIZE + 20
IVFPQS_NPROBE    = PT_HDR_SIZE + 24
IVFPQS_SHORTLIST = PT_HDR_SIZE + 28
IVFPQS_IDS       = PT_HDR_SIZE + 32
IVFPQS_DISTS     = PT_HDR_SIZE + 40
IVFPQS_COUNTS    = PT_HDR_SIZE + 48
IVFPQS_SIZE      = PT_HDR_SIZE + 56

IVFPQ_EINVAL     = 1
IVFPQ_EWORK      = 2
IVFPQ_ENAN       = 3
IVFPQ_ERANGE     = 4
IVFPQ_KSUB       = 256

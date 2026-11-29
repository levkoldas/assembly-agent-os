; Tall-Skinny QR (TSQR) for dense real f64 matrices, R-only with an optional
; least-squares right-hand side, split into parts per lib/base/parts.inc.
;
;   tsqr_f64_plan(rdi=ctx, esi=parts) -> eax 0 or TSQR_EINVAL
;   tsqr_f64_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0 or TSQR_EINVAL
;   tsqr_f64_merge(rdi=ctx) -> eax 0, PARTS_MORE or TSQR_ESINGULAR
;
; The caller fills TSQR_A, TSQR_M, TSQR_N, TSQR_TILE, TSQR_R and, for a
; least-squares solve, TSQR_B, TSQR_X and TSQR_RCOND in a TSQR_SIZE context,
; plans, binds PT_SHARED to PT_SHARED_WORK bytes (8-byte aligned) and runs
; phases until merge returns 0 or an error.  a is m*n row-major and
; read-only, m >= n >= 1.  r receives the n*n upper-triangular R; its strict
; lower triangle is written as +0.  When b (m elements) is set, x (n
; elements) receives the least-squares solution argmin ||a*x - b||_2; b and
; x are both null for R only.  rcond is a nonnegative relative diagonal
; cutoff: the solve is rejected with TSQR_ESINGULAR when some
; |R[i][i]| <= rcond * max_j |R[j][j]| (0 rejects exact zeros only); R is
; still written then and x is not touched.  r must not be a or b, x must not
; be a, b or r.  Part work and shared work must not overlap the inputs, the
; outputs or the context.  No global state and no allocation are used.
;
; Algorithm: TSQR of Demmel, Grigori, Hoemmen and Langou, "Communication-
; optimal parallel and sequential QR and LU factorizations", SIAM J. Sci.
; Comput. 34(1), 2012, section 2.1 (parallel TSQR on a binary tree) and
; section 2.4 (in-place primitives on stacked triangles).
;   * The rows are cut into L = ceil(m / tile) leaves of `tile` rows (the
;     last may be shorter).  Each leaf is copied into part work, padded with
;     zero rows to at least n rows, augmented with its b segment as column n,
;     and reduced by unblocked Householder QR (Golub and Van Loan, "Matrix
;     Computations", 4th ed., algorithm 5.2.1).  Its node is the n x w
;     triangle [R | c], w = n (R only) or n + 1 (with b; c is the leaf's
;     Q^T b).
;   * Tree: level 0 holds the L leaf nodes in row order; level k+1 node j is
;     the QR of the stacked pair [node 2j; node 2j+1] of level k, or node 2j
;     unchanged when it is the last, unpaired node.  The tree depends only
;     on m and tile, never on `parts`, so R, c and every Householder vector
;     (the implicit Q) are bit-identical for every parts count and schedule.
;   * A stacked pair of triangles [T; B] is reduced in place by the
;     structured Householder QR that touches only the nonzero rows of B
;     (column k's reflector spans T row k and B rows 0..k): about 2n^3/3
;     flops instead of 10n^3/3 for a dense 2n x n QR (Demmel et al. sections
;     2.1 and 2.4; LAPACK's xTPQRT computes the same structured QR).  T
;     becomes the parent node; B is left as scratch.
;   * Reflector convention (LAPACK xLARFG): for column x = [x0; t] the
;     reflector is H = I when t = 0 exactly, otherwise H = I - tau v v^T with
;     alpha = -sign(x0) ||x||_2 (sign(+-0) = +), v = [x0 - alpha; t],
;     tau = 2 / (v^T v); x0 - alpha never cancels.  Sums of squares and the
;     row-oriented products v^T A accumulate in ascending row order without
;     fused multiply-add, so a node's bits depend only on its children.
;   * Normalization: merge negates every row of the root whose diagonal is
;     negative (and that row's c entry), so R has a nonnegative diagonal.
;     For full-rank a this R is unique (the Cholesky factor of a^T a);
;     negation is exact.  A zero diagonal stays visible.  The least-squares
;     solution is x = R^-1 c by back substitution, ascending j inside each
;     row.  No column scaling is applied: a column whose squared entries
;     all underflow is treated as zero.
;
; Parts.  Phase 0 groups the leaves into G aligned subtrees of 2^s leaves
; (the last may be partial), s being the least with G <= TSQR_GRAIN * parts
; (capped to fit u32 phase sizes), and splits them into PT_PARTS = min(parts,
; G) contiguous ranges [p*G/P, (p+1)*G/P).  A part factors its subtrees'
; leaves in row order and reduces them by a binary counter: after leaf j
; (counted from the subtree's first leaf) it combines the top two stacked
; nodes ctz(j+1) times, then folds the remaining stack from the top, which
; is exactly the level-by-level tree above.  Subtree t's root goes to shared
; slot t.  Every later phase is one tree level: part j reduces the live
; nodes in slots 2j*d and (2j+1)*d (d = 2^level) into slot 2j*d, so
; PT_PARTS = floor(N/2) for N live nodes, the odd last node waiting in
; place.  Merge returns PARTS_MORE until one node is left, then writes r
; (and solves for x).  Several subtrees per part (TSQR_GRAIN) balance the
; leaf phase, which carries O(m n^2) of the work, when L is not a multiple
; of parts; it adds at most two O(n^3) tree phases.
;
; Memory (f64 elements):
;   shared  G * n * w                                  (G <= 4 * parts)
;   phase 0 part work  max(tile, n) * w + w + (s + 1) * n * w
;   later phases part work  w
; Work O(m n^2 + L n^3) flops; 1 + ceil(log2 G) phases.

include '../base/parts.inc'

TSQR_OK         = 0
TSQR_EINVAL     = 1
TSQR_ESINGULAR  = 2

TSQR_GRAIN      = 4                 ; leaf-phase subtrees per part at most

; Context.
TSQR_A          = PT_HDR_SIZE       ; const f64* m*n row-major (caller)
TSQR_M          = PT_HDR_SIZE + 8   ; rows (caller)
TSQR_N          = PT_HDR_SIZE + 16  ; columns (caller)
TSQR_TILE       = PT_HDR_SIZE + 24  ; rows per leaf (caller)
TSQR_R          = PT_HDR_SIZE + 32  ; f64* n*n R (caller)
TSQR_B          = PT_HDR_SIZE + 40  ; const f64* m right-hand side or 0
TSQR_X          = PT_HDR_SIZE + 48  ; f64* n solution or 0
TSQR_RCOND      = PT_HDR_SIZE + 56  ; f64 diagonal cutoff (caller)
TSQR_W          = PT_HDR_SIZE + 64  ; node columns, n or n + 1
TSQR_LEAVES     = PT_HDR_SIZE + 72  ; L
TSQR_SHIFT      = PT_HDR_SIZE + 80  ; s, leaves per subtree = 2^s
TSQR_NODES      = PT_HDR_SIZE + 88  ; live tree nodes
TSQR_DIST       = PT_HDR_SIZE + 96  ; slot distance between live nodes
TSQR_SLOT       = PT_HDR_SIZE + 104 ; bytes per node slot, n * w * 8
TSQR_SIZE       = PT_HDR_SIZE + 112

; Packed double-precision GEMM (split into C macro-tile parts), triangular
; solve, rank-k update and transpose.
;
; Buffers are caller-owned; the only global state is code.
;
; ---------------------------------------------------------------------------
; GEMM: C (m x n) = A (m x k) * B (k x n), all row-major f64 with leading
; dimensions in elements (lda >= k, ldb >= n, ldc >= n).  The operation
; follows the parts contract of lib/base/parts.inc on a caller-owned GEMM
; context whose inputs (a, lda, b, ldb, c, ldc, m, n, k, caps) are set
; before planning:
;
;   gemm_packed_f64_plan(rdi=ctx, esi=parts) -> eax PG_OK/PG_EINVAL
;       Splits C into GEMM_ROW_TILES x GEMM_COL_TILES = PT_PARTS <= parts
;       disjoint macro-tiles on GEMM_MR-row / GEMM_NR-column micro-tile
;       boundaries.  Among the grids with the most tiles it picks the one
;       packing the fewest elements (row tiles each repack their B panels,
;       column tiles their A blocks).  PT_PART_WORK holds one packed B panel
;       (kc x nc, nc <= GEMM_NC), one packed A block (mc x kc, mc <= GEMM_MC),
;       one micro-tile and 64 bytes of alignment slack; no shared work.
;       Rejects zero parts or dimensions, null pointers, short leading
;       dimensions and a C span overlapping the A or B span.
;   gemm_packed_f64_part(rdi=ctx, esi=part, rdx=part work) -> eax 0/PG_EINVAL
;       Computes C tile (part / GEMM_COL_TILES, part mod GEMM_COL_TILES) with
;       the Goto/BLIS loop nest (Goto and van de Geijn, "Anatomy of
;       High-Performance Matrix Multiplication", ACM TOMS 34(3), 2008; Van
;       Zee and van de Geijn, "BLIS: A Framework for Rapidly Instantiating
;       BLAS Functionality", ACM TOMS 41(3), 2015):
;         for jc in nc steps:  for pc in kc steps:  pack B[pc.., jc..]
;           for ic in mc steps:  pack A[ic.., pc..]
;             for jr in NR steps:  for ir in MR steps:  microkernel
;       A part reads A and B and writes only its own C tile.  Every part
;       packs its own B panels instead of a first phase packing all of B
;       into shared work: that would keep k*n*8 bytes live (8 MiB at
;       1024^2) against kc*nc*8 per part here, while the repacking costs
;       k*n copies per row tile, 1/(tile rows) of the tile's multiply-adds.
;   gemm_packed_f64_merge(rdi=ctx) -> eax 0 (single phase)
;
; Packed layouts (part work, 64-byte aligned, rebuilt by every part):
;   B panel: micro-panel q holds columns jc+8q .. jc+8q+7 as kc rows of 8
;     doubles, Bp[q*kc*8 + p*8 + c] = B[pc+p][jc+8q+c], columns beyond the
;     panel zero.
;   A block: micro-panel q holds rows ic+6q .. ic+6q+5 as kc groups of 6,
;     Ap[q*kc*6 + p*6 + r] = A[ic+6q+r][pc+p], rows beyond the block zero.
; Padding lanes only feed discarded accumulators.
;
; Microkernels (selected per part from caps, defs.inc CAP_*):
;   caps has CAP_AVX2 and CAP_FMA: 6x8 tile in twelve ymm accumulators,
;     two B vectors and one A broadcast per row per k step, as the BLIS
;     haswell dgemm kernel (MR=6, NR=8; KC=256 as its
;     bli_cntx_init_haswell.c).  Each step is one VFMADD231PD.
;   otherwise: SSE2, the same 6x8 tile as two 6x4 halves in twelve xmm
;     accumulators; each step is MULPD then ADDPD.
; The kernel loads its C tile into the accumulators when pc > 0 (and starts
; from +0 when pc = 0), so the kc blocking never splits the sum.
;
; Result contract: every C[i][j] is the left-to-right sum
;   s = +0;  for l = 0 .. k-1:  s = s (+) A[i][l]*B[l][j]
; where (+) is, without AVX2+FMA, round(s + round(A*B)) (the plain C loop
; `s += a*b` without contraction), and with AVX2+FMA the fused
; round(s + A*B).  The order is fixed per element, independent of parts,
; tile shapes, micro-tile position and schedule, so for one caps value every
; split and schedule writes identical bits.  The two caps classes differ in
; rounding, so their results differ in general.  Both satisfy the dot
; product bound |s - AB| <= gamma_k * sum_l |A[i][l]*B[l][j]|,
; gamma_k = k*u / (1 - k*u), u = 2^-53, k*u < 1, absent underflow and
; overflow (Higham, "Accuracy and Stability of Numerical Algorithms", 2nd
; ed., section 3.1; the fused form has at most as many roundings); NaN and
; Inf follow IEEE 754 along that order.
;
; Work: 2*m*n*k flops.  Packing copies k*n*GEMM_ROW_TILES elements of B
; and m*k*(sum over column tiles of ceil(tile columns / GEMM_NC)) of A.
; Part work is 8*(kc*(mc + nc) + 48) + 64 bytes with kc = min(GEMM_KC, k),
; mc = min(GEMM_MC, largest tile rows rounded up to GEMM_MR) and
; nc = min(GEMM_NC, largest tile columns rounded up to GEMM_NR): at most
; 1,196,480 bytes.

; ---------------------------------------------------------------------------
; trsm_lower_f64(rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=n, r9=rhs_cols)
;   -> eax 0 ok, 1 invalid/singular
;   Solves A*X = B in place: B (n x rhs_cols, row-major, ldb >= rhs_cols) is
;   replaced by X. A is n x n lower triangular, row-major, lda >= n; its
;   strict upper triangle is never read.
;   Diagonal convention: NON-UNIT. A[i][i] is read and divided by. There is
;   no separate unit-diagonal flag; to solve a unit-diagonal system store 1.0
;   in A[i][i] and call the same routine. A zero (or unordered) diagonal
;   returns 1, at which point an unspecified part of B has been updated.
;   A must not overlap B. Blocking: 32-row diagonal blocks, 32-column panels,
;   right-looking trailing update.  Single-threaded scalar SSE2.
;
; syrk_lower_f64(rdi=A, rsi=lda, rdx=C, rcx=ldc, r8=n, r9=k) -> eax 0/1
;   C = A*A^T on the lower triangle only. A is n x k (lda >= k), C is n x n
;   (ldc >= n) and only C[i][j] with j <= i is written; the strict upper
;   triangle of C is left untouched. C must not overlap A, and n/k nonzero is
;   required. Blocking: k panels of 64, 32x32 i/j tiles. At tbase == 0 a
;   C element is stored, later k-panels add into it, so C needs no clearing.
;   Single-threaded SSE2.
;
; transpose_f64(rdi=src, rsi=ld, rdx=dst, rcx=ld_out, r8=rows, r9=cols)
;   -> eax 0/1
;   dst is cols x rows row-major with ld_out >= rows; dst[j][i] = src[i][j],
;   copied exactly (no arithmetic). ld >= cols required; src and dst spans
;   may not overlap. Blocking: 16x16 tiles.
;
; Return codes: PG_OK = 0, PG_EINVAL = 1.

include '../base/parts.inc'

GEMM_MR        = 6                  ; microkernel rows
GEMM_NR        = 8                  ; microkernel columns
GEMM_KC        = 256                ; k block
GEMM_MC        = 72                 ; A block rows (multiple of GEMM_MR)
GEMM_NC        = 512                ; B panel columns (multiple of GEMM_NR)
PG_SYRK_KB     = 64
PG_SYRK_TILE   = 32
PG_TRSM_MB     = 32
PG_TRSM_NC     = 32
PG_TR_TILE     = 16

PG_OK          = 0
PG_EINVAL      = 1

; GEMM context (caller-owned; PT header first).
GEMM_A         = PT_HDR_SIZE        ; u64 A pointer
GEMM_LDA       = PT_HDR_SIZE + 8    ; u64 elements
GEMM_B         = PT_HDR_SIZE + 16   ; u64 B pointer
GEMM_LDB       = PT_HDR_SIZE + 24
GEMM_C         = PT_HDR_SIZE + 32   ; u64 C pointer
GEMM_LDC       = PT_HDR_SIZE + 40
GEMM_M         = PT_HDR_SIZE + 48
GEMM_N         = PT_HDR_SIZE + 56
GEMM_K         = PT_HDR_SIZE + 64
GEMM_CAPS      = PT_HDR_SIZE + 72   ; u32 defs.inc CAP_* bits
GEMM_ROW_TILES = PT_HDR_SIZE + 76   ; u32, set by plan
GEMM_COL_TILES = PT_HDR_SIZE + 80   ; u32, set by plan
GEMM_SIZE      = PT_HDR_SIZE + 88

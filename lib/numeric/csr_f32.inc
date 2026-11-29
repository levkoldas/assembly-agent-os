; csr_f32.inc - canonical CSR matrix view and merge-path SpMV split into parts.
;
; CSR context (48 bytes):
;   +0  rows u64        m
;   +8  cols u64        n
;   +16 nnz u64         stored coordinates
;   +24 row_offsets     u32*[m+1]
;   +32 column_ids      u32*[nnz]
;   +40 values          f32*[nnz]
;
;   csr_validate_f32(rdi=context) -> eax 0 valid, 1 invalid
;
; Validation admits an empty matrix (nnz=0) with m+1 zero row offsets. For
; nonempty matrices the offsets start at zero, end at nnz, are nondecreasing,
; and stay within nnz. Every column ID is below n and strictly increases within
; each row, so each coordinate is stored once. Pointers must be non-null when
; their span is nonempty.
;
; SpMV y = A*x follows the parts contract of lib/base/parts.inc on a
; caller-owned SPMV context whose inputs (matrix, x, y) are set before
; planning; the matrix, x and y stay unchanged and y unread until merge ends:
;
;   spmv_csr_f32_plan(rdi=ctx, esi=parts) -> eax 0/CSR_EINVAL
;       PT_PARTS = min(parts, m + nnz) (1 for an empty path); PT_PART_WORK =
;       8736 bytes (one repro_reduce_f64 accumulator, then 64 binary64
;       products); PT_SHARED_WORK = 2 * (PT_PARTS - 1) * 8224 bytes (carry
;       accumulators). Checks the context, the matrix header, off[0] = 0,
;       off[m] = nnz, m and n below 2^62, y (if m > 0) and x (if n > 0)
;       non-null and not overlapping, and that the part boundaries are
;       monotone. O(PT_PARTS * log m).
;   spmv_csr_f32_part(rdi=ctx, esi=part, rdx=part work) -> eax 0/CSR_EINVAL
;       Runs part `part` of the merge path; writes y only for rows it owns.
;   spmv_csr_f32_merge(rdi=ctx) -> eax 0 (single phase)
;       Completes, in part order, the rows split across parts.
;   spmv_csr_f32(rdi=matrix, rsi=x, rdx=y) -> eax 0/CSR_EINVAL
;       Plans one part and runs it and merge in an 8.6 KiB stack frame.
;
; Partition (Merrill and Garland, "Merge-based Parallel Sparse Matrix-Vector
; Multiplication", SC16): the row-end offsets off[1..m] are merged with the
; nonzero indices 0..nnz-1, a row end preceding nonzero j when
; off[i+1] <= j. Part p takes the m + nnz path items between diagonals
; floor(p*(m+nnz)/P) and floor((p+1)*(m+nnz)/P); a 2-D binary search over
; the diagonal finds each boundary coordinate (rows ended, nonzeros consumed)
; in O(log m), so every part has the same work up to one item regardless of
; row lengths. A part writes y[r] for each row whose end lies in its segment
; and whose products all do; the products of a row that began in an earlier
; part go to the part's head carry, those of a row that continues past its
; end to its tail carry. Merge walks the parts in order and adds each split
; row's carries, then rounds the row once. Parts own disjoint y rows and
; carry slots, so any order or concurrency writes the same bytes.
;
; Result: y[r] is the binary64 value of repro_reduce_f64 over the products
; a*x[c] of row r, rounded once to f32 (round to nearest even). Each product
; of two f32 is exact in binary64, and the accumulator sums exactly into
; data-independent exponent bins (binned reproducible summation, Demmel and
; Nguyen, "Parallel Reproducible Summation", IEEE TC 64(7), 2015; the bins
; here are exact 128-bit integers), so y[r] depends only on the multiset of
; the row's products: not on how the merge path splits the row, the part
; count or the schedule. Error: |y[r] - exact| <= half an f32 ulp plus the
; accumulator's conversion error (bounded by 2^-53 of each bin and about two
; binary64 ulps of the summed magnitude, see repro_reduce_f64.inc). Stored
; zeros and zero products contribute nothing; an empty row or zero sum gives
; +0. A NaN product, or both an +Inf and a -Inf product, gives the canonical
; quiet NaN 0x7FC00000; otherwise an infinite product gives that infinity,
; and a finite sum beyond f32 range rounds to infinity. Assumes the default
; MXCSR (round to nearest, no DAZ/FTZ).
;
; Validation is fused into the parts: a part checks the offsets of the rows
; whose ends it consumes and the column IDs of the nonzeros it consumes, so
; when every part succeeds the matrix satisfies csr_validate_f32. On failure
; y and the carry slots are unspecified. y must not alias x, and part work,
; shared work and y must not overlap each other or the matrix. Cost
; O(m + nnz) work, O(nnz / P + m / P + log m) per part; merge O(P log m).
; No global state, allocation or locking.

include '../base/parts.inc'

CSR_ROWS = 0
CSR_COLS = 8
CSR_NNZ = 16
CSR_ROW_OFFSETS = 24
CSR_COLUMN_IDS = 32
CSR_VALUES = 40
CSR_SIZE = 48

CSR_OK = 0
CSR_EINVAL = 1

SPMV_MATRIX = PT_HDR_SIZE           ; pointer to a CSR context
SPMV_X      = PT_HDR_SIZE + 8       ; f32*[cols]
SPMV_Y      = PT_HDR_SIZE + 16      ; f32*[rows]
SPMV_SIZE   = PT_HDR_SIZE + 24

; gf2_matrix.inc - exact dense GF(2) linear algebra on packed rows.
;
; A matrix is a 40-byte caller-owned context:
;   +0  rows               u64
;   +8  cols               u64
;   +16 words_per_row      u64   ceil(cols/64)
;   +24 data               u64*  row-major: rows * words_per_row words
;
; Row r occupies data[r*words_per_row .. (r+1)*words_per_row). Bit j of
; column j is bit (j & 63) of word (j >> 6). GF(2) addition is XOR and
; multiplication is AND. Unused high bits of the last word of every row
; (columns cols .. words_per_row*64-1) must be zero.
;
; Empty matrices (rows=0 or cols=0) are valid. words_per_row must always
; equal ceil(cols/64), and data may be NULL exactly when rows*words_per_row
; is zero. All pointers are caller-owned; the module has no writable state,
; performs no allocation, and keeps no references after return.
;
;   gf2_validate(rdi=ctx) -> eax 0 valid, 1 invalid
;       Checks the context pointer, exact words_per_row, rows*words_per_row
;       overflow, data presence when used, and zero unused high bits.
;
;   gf2_matmul(rdi=a, rsi=b, rdx=c) -> eax 0 ok, 1 invalid
;       a and b are validated contexts with a.cols == b.rows. c is a raw
;       caller-owned output array of a.rows * ceil(b.cols/64) u64 words,
;       row-major with ceil(b.cols/64) words per row (it is not a context).
;       c must be non-NULL when the output has any word. c must not overlap
;       either input data range; every detected overlap returns 1. The
;       module zeroes each output row including unused high bits and never
;       mutates a or b. Work is O(a.rows*a.cols*ceil(b.cols/64)) word XORs.
;
;   gf2_echelon(rdi=mut_ctx, rsi=row_order_u32, rdx=out_rank) -> eax 0 ok, 1 invalid
;       Validates mut_ctx, which must be caller-owned and mutable; rows must
;       fit the sentinel in a u32 (rows <= 0xFFFFFFFF). Reduces the matrix
;       in place to forward row-echelon form and stores the pivot row of
;       each pivot column in row_order[c]; columns without a pivot receive
;       0xFFFFFFFF. row_order is u32[cols] and is required when cols != 0.
;       out_rank is required and receives the number of pivots. This is
;       forward elimination only (rows above a pivot are not reduced).
;       row_order and out_rank must not overlap the matrix data.
;
;   gf2_rank_work(rdi=ctx, rsi=work, rdx=out_rank) -> eax 0 ok, 1 invalid
;       Read-only rank. ctx is not modified. work holds rows*words_per_row
;       caller-owned u64 words and may be NULL only when that product is
;       zero; the module copies the matrix there and reduces the copy.
;       out_rank is required. Work bytes are 8*rows*words_per_row, and work
;       must not overlap ctx->data; detected overlap returns 1. out_rank
;       must not overlap ctx->data or work. There is
;       deliberately no allocation-free gf2_rank(ctx,out_rank): exact rank
;       of an arbitrary read-only matrix cannot be obtained without at least
;       the same workspace, so gf2_rank_work is the read-only entry point.
;
;   gf2_solve(rdi=a, rsi=b, rdx=x, rcx=work) -> eax 0 solved, 1 singular/invalid
;       a is a validated n x n context and is not mutated. n must be <= 64.
;       b and x are non-NULL caller-owned u64 packed bit vectors: bit i of
;       *b is component i of the right-hand side and bit i of *x receives
;       component i of the solution. work must provide at least
;       8*n*n + 4*n bytes when n > 0 (n*n u64 words plus n u32 pivots); it
;       may be NULL only for n=0. The implementation uses one augmented
;       work row of ceil((n+1)/64) u64 words plus n u32 pivot rows, i.e.
;       12*n bytes for n < 64 and 1280 bytes for n = 64, both within the
;       stated capacity. The right-hand-side bit is appended as column n
;       and carried through the same elimination core used by rank/echelon.
;       work must not overlap a->data, b, or x; detected overlap returns 1.
;       x must not overlap a->data. b and x may be the same pointer because
;       b is read completely before x is written.
;       Returns 1 and leaves *x unchanged when rank < n or the input is
;       invalid. A 0x0 system is solved (writes *x=0) when b and x are
;       non-NULL.
;
; Elimination cost is O(cols*rows) pivot-bit tests plus
; O(rank*rows*words_per_row) word XORs; the scan and elimination never
; allocate. All functions preserve RBX, RBP, R12-R15 and require only the
; x86-64 baseline (SSE2 state is untouched).

GF2_ROWS = 0
GF2_COLS = 8
GF2_WORDS = 16
GF2_DATA = 24
GF2_SIZE = 40

assert GF2_SIZE = 40

GF2_OK = 0
GF2_EINVAL = 1
GF2_ESINGULAR = 1
GF2_NO_PIVOT = 0xFFFFFFFF

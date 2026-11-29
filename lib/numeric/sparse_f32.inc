; sparse_f32.inc - canonical sparse assembly and CSR matrix multiplication.
;
; COO entry layout (16 bytes):
;   +0  row u32, +4 column u32, +8 value f32, +12 reserved u32
; Rows and columns are 0-based and must be below the declared dimensions.
;
; coo_to_csr_f32
;   rdi=coo, rsi=count, rdx=rows, rcx=cols,
;   r8=out_offsets u32*, r9=out_columns u32*,
;   stack: [rsp+8]=out_values f32*, [rsp+16]=capacity,
;          [rsp+24]=out_nnz u64*, [rsp+32]=scratch
;   -> eax 0 success, 1 invalid input or insufficient capacity.
;
;   The entries are stably sorted by the numeric key row<<32|col with an LSD
;   radix sort of eight byte passes (low column bytes first, then row bytes),
;   then equal coordinates are merged by adding their values in stable sorted
;   order. Explicit zero values and structurally duplicate entries therefore
;   produce one canonical entry per coordinate; duplicates are summed
;   deterministically. out_offsets has rows+1 u32 entries, starts at 0, ends
;   at nnz and is nondecreasing; out_columns strictly increases inside each
;   row. capacity is the entry capacity of out_columns/out_values and must be
;   at least the merged count. out_nnz is written only on success; on any
;   failure the output arrays and *out_nnz are untouched.
;
;   scratch must provide at least 8*count bytes (the count*16 contract is
;   sufficient). It holds two u32 index permutations and is destroyed. count,
;   rows, cols and the merged nnz must fit in u32, so count, rows and cols
;   must be <= 0xFFFFFFFF. This routine reads coo but never modifies it; the
;   scratch span must not alias coo or any output span. Work is O(8*count +
;   count + rows) with 1 KiB of stack counters.
;
; sparse_csr_validate_f32
;   rdi=rows, rsi=cols, rdx=offsets u32*, rcx=columns u32*,
;   r8=values f32*, r9=nnz -> eax 0 valid, 1 invalid.
;
;   offsets has rows+1 entries, starts at 0, ends at nnz and is nondecreasing;
;   every column is below cols and strictly increases inside a row. An empty
;   matrix (nnz=0) requires all offsets to be zero and permits null
;   columns/values. rows and nnz must be <= 0xFFFFFFFF.
;
; spgemm_csr_f32
;   rdi=A CSR context, rsi=B CSR context, rdx=C CSR context, rcx=scratch
;   -> eax 0 success, 1 invalid input or insufficient capacity.
;
;   A and B use the csr_f32.inc context layout (rows, cols, nnz, offsets,
;   columns, values); A.cols must equal B.rows. C's offsets/columns/values
;   are caller-owned. C.nnz on input is the entry capacity; on success C.rows,
;   C.cols and C.nnz are written (rows=A.rows, cols=B.cols) and each output
;   row has strictly increasing columns. On failure C.nnz is unchanged and no
;   element at or beyond the capacity is written; entries below capacity may
;   hold a partial prefix. Inputs are never mutated.
;
;   scratch holds the dense accumulator over B.cols:
;     values f32[B.cols] at scratch + 0
;     stamps u32[B.cols] at scratch + 4*B.cols
;     touched u32[B.cols] at scratch + 8*B.cols
;   i.e. 12*B.cols bytes. It must be non-null when B.cols>0 and must not alias
;   the contexts or any matrix storage. Gustavson row accumulation uses a
;   monotonically increasing 32-bit generation; when it wraps to zero all
;   stamps are cleared. Each output row is insertion sorted by column. Terms
;   are accumulated in ascending A-column order, so the result is
;   deterministic, but f32 addition is not associative. B.cols and A.rows
;   must be <= 0xFFFFFFFF. Work is dominated by the matrix products plus
;   O(B.cols + sum of squared touched counts); no allocation and no global
;   state are used.

COO_ROW  = 0
COO_COL  = 4
COO_VAL  = 8
COO_RES  = 12
COO_SIZE = 16

SPARSE_OK     = 0
SPARSE_EINVAL = 1

assert COO_SIZE = 16

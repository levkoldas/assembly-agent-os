; column_scan_u32.inc - typed u32 column spans with optional validity bitmaps.
;
; column_u32 layout (caller-owned, 32 bytes):
;   +0   values      const u32 *; row i holds values[i]
;   +8   validity    const u32 *; bit i (word i/32, LSB first) set = row valid;
;                    NULL means every row in [0, rows) is valid
;   +16  rows        u64 number of rows in the column
;   +24  valid_rows  u64 number of set validity bits (informational; the scan
;                    functions never read or update it)
;
; Row identifiers are packed u32, so rows must not exceed 2^32. The validity
; bitmap supplies exactly ceil(rows/32) u32 words when non-NULL.
;
; Output state (caller-owned, 16 bytes):
;   +0   count       u64 IDs actually written to the output array
;   +8   truncated   u64 1 when the row range held more matches than out_cap
;                    (or a match was found with out_cap = 0), else 0
;
; Scan contract:
;   column_u32_scan_eq(col, value, row_start, row_end, out_ids, out_cap,
;                      out_state) -> eax
;   column_u32_scan_lt(...) and column_u32_scan_ge(...) share the signature.
;   The half-open range [row_start, row_end) must satisfy
;   row_start <= row_end <= col->rows. out_ids may be NULL only when
;   out_cap is zero. Matching rows are emitted in ascending row order as
;   u32 IDs; scanning stops at the first match that does not fit out_cap and
;   reports truncation. out_ids and out_state must not overlap the column.
;   Returns 0 on success (including truncation), 1 on an invalid argument.
;   Invalid arguments leave out_ids and out_state untouched.
;
;   The predicate is unsigned: eq is value equality, lt is value < v, ge is
;   value >= v. No null semantics exist beyond the validity bit; invalid rows
;   never match and never contribute to a sum.
;
; Sum contract:
;   column_u32_sum_valid(col, row_start, row_end, out_sum) -> eax
;   Accumulates the valid values in [row_start, row_end) into *out_sum (u64)
;   with wrapping two's-complement arithmetic, matching a C uint64_t sum.
;   Returns 0 on success, 1 on an invalid argument.
;
; No allocation, no materialized column copy, and no reads outside
; [values + row_start, values + row_end) or the bitmap words covering that
; range.

CS_VALUES      = 0
CS_VALIDITY    = 8
CS_ROWS        = 16
CS_VALID_ROWS  = 24
CS_SIZE        = 32

CSS_COUNT      = 0
CSS_TRUNCATED  = 8
CSS_SIZE       = 16

CS_PRED_EQ     = 0
CS_PRED_LT     = 1
CS_PRED_GE     = 2

CS_OK          = 0
CS_EINVAL      = 1

assert CS_SIZE = 32
assert CSS_SIZE = 16

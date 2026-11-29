; roaring_select_u32.inc - select query over a built roaring bitmap.
include 'roaring_u32.inc'
; rax = 1-based rank-th value, or -1 if out of range or invalid.

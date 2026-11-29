; roaring_rank_u32.inc - rank query over a built roaring bitmap.
include 'roaring_u32.inc'
; rax = number of values <= key, or -1 for an invalid/unbuilt context.

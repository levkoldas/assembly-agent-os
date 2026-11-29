; sort_u64.inc - stable fixed-width u64 ordering.
;
; Both routines sort n u64 values in place and require an n-element scratch
; array (n*8 bytes) distinct from the input.  Element comparisons are direct;
; there is no runtime comparator or element-size dispatch.
;
;   stable_merge_sort_u64(rdi=values, rsi=n, rdx=scratch) -> eax 0/1
;   radix_sort_u64(rdi=values, rsi=n, rdx=scratch) -> eax 0/1
;
; radix_sort_u64 performs eight stable 8-bit LSD passes.

SORT_OK   = 0
SORT_EINVAL = 1

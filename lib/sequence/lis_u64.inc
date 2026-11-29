; Longest strictly increasing subsequence length.
;
;   lis_length_u64(rdi=values, rsi=count, rdx=tails) -> rax length, or -1
;
; tails is caller-owned u32 scratch of count entries. The algorithm is patience
; sorting with binary search: O(n log n) time and O(n) caller scratch. Empty
; input returns 0; null values or scratch with nonzero count is invalid.

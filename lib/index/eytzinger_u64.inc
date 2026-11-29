; eytzinger_u64.inc - immutable Eytzinger ordered lookup.
;
; eytzinger_build(rdi=sorted, rsi=n, rdx=tree) -> eax 0/1
;   tree must hold n+1 u64 entries; index 0 is unused.
; eytzinger_search(rdi=tree, rsi=n, rdx=key) -> rax 1-based index or 0
;
; Build is O(n) iterative in-order traversal; search is O(log n) with
; cache-line-friendly root-to-leaf layout.

EZ_OK = 0
EZ_EINVAL = 1

EZ_MAX_DEPTH = 64

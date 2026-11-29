; fenwick_u64.inc - mutable nonnegative u64 prefix sums.
;
; tree[1..n] is the caller-owned Fenwick tree; tree[0] is unused.  Indices in
; the API are 0-based half-open prefixes.  find_by_order requires all stored
; weights to be nonnegative and returns the smallest index whose prefix
; exceeds the target, or n when the target is at least the total.

FW_TREE = 0
FW_N    = 8
FW_SIZE = 16

; fw_init(rdi=ctx, rsi=tree, edx=n) -> EAX 0, 1 invalid
; fw_add(rdi=ctx, esi=index, rdx=delta) -> EAX 0, 1 out of range
; fw_prefix(rdi=ctx, esi=end) -> RAX sum of [0,end)
; fw_find(rdi=ctx, rdx=target) -> RAX index in [0,n]

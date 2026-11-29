; topk_u64.inc - bounded top-k largest values with a k-element min-heap.
;
;   topk_u64(rdi=input, rsi=n, rdx=k, rcx=output, r8=scratch) -> rax count
;
; Selects the k largest u64 values. output receives them in descending order.
; scratch must hold k u64 values; it is used as heap storage and may alias a
; separate array but not input or output. Returns k, or -1 on invalid arguments
; (k > n, missing pointers for nonzero k). The input array is not modified.
;
; Time O(n log k), O(k) scratch. Equal values are retained without requiring
; stable identity.

TOPK_OK    = 0

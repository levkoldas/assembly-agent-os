; radix_heap_u64.inc - monotone integer priority queue.
;
; Caller owns entries and the context. Each entry is 16 bytes:
;   +0 key u64, +8 payload u32, +12 next u32
; Context:
;   +0 entries*, +8 capacity u64, +16 count u64,
;   +24 heads u32[65], +284 last u64, +292 valid u32 = 296 bytes.
;
;   radix_heap_u64_init(rdi=ctx, rsi=entries, rdx=capacity) -> eax 0/1
;   radix_heap_u64_push(rdi=ctx, rsi=key, edx=payload) -> eax 0/1
;   radix_heap_u64_pop(rdi=ctx, rsi=payload_out) -> eax 1 popped, 0 empty/bad
;
; Insertion requires key >= the last extracted key. Pop extracts nondecreasing
; keys. Duplicate keys and payloads are allowed. O(log key range) bucket work is
; amortized over redistributions; no allocation occurs.

RH_ENTRIES  = 0
RH_CAP      = 8
RH_COUNT    = 16
RH_HEADS    = 24
RH_LAST     = 284
RH_VALID    = 292
RH_SIZE     = 296
RH_BUCKETS  = 65
RH_ENTRY_SIZE = 16
RH_E_KEY    = 0
RH_E_PAYLOAD = 8
RH_E_NEXT   = 12

; indexed_heap_u64.inc - caller-owned indexed binary min-heap.
;
; Each entry has a u64 key and a u32 value. position[value] is zero when the
; value is absent, otherwise it is the heap index plus one. This supports
; decrease-key without a linear search. A value may occur at most once.
;
; Caller fills cap, n, keys[cap], values[cap], positions[n] before init.
;
;   indexed_heap_init(rdi=ctx) -> eax 0/1
;   indexed_heap_push(rdi=ctx, rsi=key, edx=value) -> eax 0/1
;   indexed_heap_pop(rdi=ctx, rsi=key_out, rdx=value_out) -> eax 0/1
;   indexed_heap_decrease(rdi=ctx, rsi=value, rdx=new_key) -> eax 0/1
;   indexed_heap_peek(rdi=ctx, rsi=key_out, rdx=value_out) -> eax 0/1
;   indexed_heap_count(rdi=ctx) -> rax count or -1
;
; Heap is empty when count is zero. valid values are checked against n.

IHEAP_U64_CAP       = 0
IHEAP_U64_COUNT     = 8
IHEAP_U64_KEYS      = 16
IHEAP_U64_VALUES    = 24
IHEAP_U64_POSITIONS = 32
IHEAP_U64_N         = 40
IHEAP_U64_VALID     = 48
IHEAP_U64_SIZE      = 56

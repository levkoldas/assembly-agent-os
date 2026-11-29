; heap_timer.inc - intrusive 4-ary timer min-heap.
;
; Records are embedded in their owners (wait records, connections, ...);
; the heap stores record pointers. A 4-ary heap halves the depth of a binary
; heap and keeps the four children of a node in one 32-byte span of the slot
; array (LaMarca & Ladner, "The Influence of Caches on the Performance of
; Heaps", JEA 1996). Insert/remove/change O(log4 n), min O(1), O(n) slots.
;
; Record layout (owner-embedded, 24 bytes):
;   +0  u64 deadline (absolute, monotonic units)
;   +8  u64 tie      (stable, unique within a heap)
;   +16 u32 index    (heap position, or HTIMER_NONE when not queued)
;   +20 u32 owner    (free for the embedding owner; the heap never reads it)
;
; Heap context (caller-owned):
;   +0  u64 slots pointer (u64[capacity] record pointers)
;   +8  u32 count
;   +12 u32 capacity
;
; Ordering: smaller deadline first; equal deadlines by smaller tie.

HTIMER_DEADLINE = 0
HTIMER_TIE      = 8
HTIMER_INDEX    = 16
HTIMER_OWNER    = 20
HTIMER_REC_SIZE = 24

HT_SLOTS   = 0
HT_COUNT   = 8
HT_CAP     = 12
HT_CTX_SIZE = 16

HTIMER_NONE = 0xFFFFFFFF

; htimer_init(rdi=ctx, rsi=slots, edx=capacity) -> EAX=0, 1 bad
; htimer_insert(rdi=ctx, rsi=record) -> EAX=0, 1 full/already queued
; htimer_remove(rdi=ctx, rsi=record) -> EAX=0, 1 not queued
; htimer_change(rdi=ctx, rsi=record) -> EAX=0, 1 not queued (after deadline edit)
; htimer_min(rdi=ctx) -> RAX=record or 0
; htimer_count(rdi=ctx) -> EAX=count
; All entries preserve RBX, RBP, R12-R15.

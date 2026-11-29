; sweep_event_heap.inc - rational-point min-heap for plane-sweep events.
;
; Event (64 bytes, caller-owned):
;   +0  point   HPoint (x,y,den i128 each)
;   +48 payload u64
;   +56 kind    u8, zero-padded
;
; Heap context (24 bytes, caller-owned):
;   +0  events  Event[capacity]
;   +8  capacity u64, > 0
;   +16 count    u64
;
;   event_heap_init(rdi=ctx, rsi=events, rdx=capacity) -> EAX 0/1
;   event_heap_push(rdi=ctx, rsi=event) -> EAX 0/1 (full)
;   event_heap_pop(rdi=ctx, rsi=out) -> EAX 1 popped, 0 empty
;   event_heap_peek(rdi=ctx) -> RAX event pointer, or 0 when empty
;
; Ordering is lexicographic by (x,y), then kind, then payload. At an equal point
; lower event kinds are processed first; endpoint events use kinds below cross
; events so a left endpoint can be inserted before a same-point right endpoint
; is removed. The heap is a binary min-heap;
; push/pop are O(log n) comparisons and O(1) copies. No allocation or global
; mutable state is used. Events and context are caller-owned and may not alias.

EV_POINT       = 0
EV_PAYLOAD     = 48
EV_KIND        = 56
EV_SIZE        = 64

HEAP_EVENTS    = 0
HEAP_CAP       = 8
HEAP_COUNT     = 16
HEAP_SIZE      = 24

HEAP_OK        = 0
HEAP_EINVAL    = 1

assert EV_SIZE = 64
assert HEAP_SIZE = 24

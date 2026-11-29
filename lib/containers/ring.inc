; ring.inc - bounded single-producer/single-consumer ring contexts.
;
; Two concrete specializations share the source mechanics:
;   ring_input_event      16-byte input events
;   ring_pcm_stereo_f32    8-byte stereo frames (two f32)
;
; Context (caller-owned):
;   +0  buffer pointer
;   +8  mask u32 (capacity - 1)
;   +12 reserved u32
;   +16 head u64 (consumer index)
;   +24 tail u64 (producer index)
;   = 32 bytes
;
; Only the producer writes tail; only the consumer writes head.  A slot is
; written before tail is published and read only after tail is observed.
;
; For each <name>:
;   <name>_init(rdi=ctx, rsi=buf, edx=capacity) -> EAX 0, 1 bad capacity
;   <name>_push(rdi=ctx, rsi=src) -> EAX 0, 1 full
;   <name>_pop(rdi=ctx, rsi=dst)  -> EAX 0, 1 empty
;   <name>_count(rdi=ctx) -> RAX occupied slots
;   <name>_writable_span(rdi=ctx) -> RAX pointer, RDX contiguous slots
;   <name>_readable_span(rdi=ctx) -> RAX pointer, RDX contiguous slots

RING_BUF  = 0
RING_MASK = 8
RING_HEAD = 16
RING_TAIL = 24
RING_SIZE = 32

; byte_buffer.inc - fixed-capacity caller-owned append buffer.
;
; Context (BB_*):
;   +0  base      u8 pointer, may be null only when capacity is zero
;   +8  length    u64 bytes written
;   +16 capacity  u64 bytes available
;   +24 size
;
;   asm_bb_init(rdi=context, rsi=base, rdx=capacity) -> EAX
;   asm_bb_append(rdi=context, rsi=src, rdx=len) -> EAX
;   asm_bb_fill(rdi=context, rsi=byte, rdx=count) -> EAX
;   asm_bb_align(rdi=context, rsi=alignment) -> EAX
;
; append and fill copy nothing unless the complete count fits; on failure the
; length is unchanged. src may overlap the unread suffix of the destination
; only as ordinary memmove would require; callers should treat overlap as
; unsupported. align appends zero bytes until the length is a multiple of a
; nonzero power-of-two alignment; failure leaves the length unchanged.
;
; Status:
;   BB_OK       operation completed
;   BB_EINVAL   null context, null source with nonzero length, capacity with a
;               null base, bad alignment, or impossible size arithmetic
;   BB_EFULL    the complete operation does not fit

BB_BASE         = 0
BB_LEN          = 8
BB_CAPACITY     = 16
BB_SIZE         = 24

BB_OK           = 0
BB_EINVAL       = 1
BB_EFULL        = 2

assert BB_SIZE = 24
assert BB_EFULL = 2

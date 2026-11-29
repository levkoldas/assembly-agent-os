; heap_u64.inc - caller-owned binary min-heap of u64 keys.
;
; Context (16 bytes):
; +0 buffer u64*
; +8 capacity u32
; +12 size u32
;
; heap_u64_init(rdi=ctx, rsi=buf, edx=capacity) -> eax 0/1
; heap_u64_push(rdi=ctx, rsi=value) -> eax 0 full/bad, 1 inserted
; heap_u64_pop(rdi=ctx, rsi=out) -> eax 1 removed, 0 empty/bad
; heap_u64_peek(rdi=ctx, rsi=out) -> eax 1 present, 0 empty/bad
; heap_u64_size(rdi=ctx) -> eax size

HEAP_BUF = 0
HEAP_CAP = 8
HEAP_SIZE_FIELD = 12
HEAP_CTX_SIZE = 16

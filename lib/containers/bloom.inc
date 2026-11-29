; bloom.inc - cache-line-blocked mutable Bloom admission filter.
;
; Each block is one 64-byte cache line (512 bits).  A query uses k independent
; double-hash probes, each selecting one block and one bit.  The caller owns
; the block array and may zero it for a fresh filter.
;
; Context (16 bytes):
;   +0 blocks pointer (caller-owned, N*64 bytes)
;   +8 block_mask u32 (N-1, N a power of two)
;   +12 hash_count u32 (k, 1..32)
;
;   bloom_init(rdi=ctx, rsi=blocks, edx=block_count, ecx=k) -> eax 0, 1 invalid
;   bloom_clear(rdi=ctx) -> eax 0
;   bloom_add(rdi=ctx, rsi=key) -> eax 0
;   bloom_test(rdi=ctx, rsi=key) -> eax 1 possibly present, 0 definitely absent
;
; Deletion is unsupported.  A positive test is not proof of membership and
; must never be used as an ownership or authorization decision.

BLOOM_BLOCKS = 0
BLOOM_MASK   = 8
BLOOM_K      = 12
BLOOM_SIZE   = 16

BLOOM_BLOCK_BYTES = 64
BLOOM_BLOCK_MASK  = BLOOM_BLOCK_BYTES - 1

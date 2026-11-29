; reed_solomon.inc - systematic 8-data/2-parity Reed-Solomon over GF(256).
;
; The caller owns ten shard buffers, addressed through a pointer array of ten
; qwords (data shards 0..7, parity shards 8..9).  Encoding writes the two
; parity shards.  Recovery reconstructs data from any eight present shards and
; recomputes both parity shards.  The field polynomial is x^8+x^4+x^3+x^2+1
; (0x11D); the parity matrix is Cauchy with distinct x=1,2 and y=3..10.
;
; rs8x2_encode(rdi=ptrs, rsi=shard_bytes, edx=caps) -> EAX 0, or 1 invalid
;   arguments
; rs8x2_recover(rdi=ptrs, rsi=present_mask, rdx=shard_bytes, ecx=caps)
;   -> EAX 0, 1 invalid arguments, 2 fewer than eight shards present
;
; The mask uses bit i for shard i.  All ten pointers must be non-NULL and
; distinct; shard_bytes may be zero.  caps (defs.inc CAP_*) select the
; kernel: CAP_AVX2 | CAP_GFNI affine products, CAP_AVX2 nibble shuffles,
; otherwise bytewise; all give the same bytes.

RS_DATA_SHARDS   = 8
RS_PARITY_SHARDS = 2
RS_TOTAL_SHARDS  = 10
RS_FIELD_POLY    = 0x11D

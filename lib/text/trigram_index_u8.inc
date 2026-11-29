; trigram_index_u8.inc - caller-owned trigram posting index over a byte span.
;
; Context (56 bytes, caller-owned):
;   +0  data       const u8* indexed bytes
;   +8  length     u64
;   +16 keys       u32[capacity] trigram keys, initialized to 0xffffffff
;   +24 heads      i64[capacity] posting-list head, or -1
;   +32 next       i64[length] previous posting for each source position
;   +40 capacity   u64, power of two, >= 1 and <= 2^24
;   +48 size       u64
;
;   trigram_index_build(rdi=context) -> EAX
;       0 success, 1 invalid argument or hash table full.
;   trigram_index_lookup(rdi=context, esi=trigram24) -> RAX
;       head source offset for the trigram, or -1 when absent/invalid.
;
; A trigram is the 24-bit value b[i]<<16 | b[i+1]<<8 | b[i+2]. Postings are
; chained newest-first through `next`; the source offset is the chain node
; index, so every returned candidate is an exact 3-byte match. Verification
; of longer patterns remains the caller's responsibility, for example with
; the shared KMP matcher.
;
; Build is O(length) expected; lookup is O(1) expected. No allocation or
; global mutable state is used. Arrays must not alias; capacity must be a
; power of two and the key table must be initialized by build.

TI_DATA        = 0
TI_LEN         = 8
TI_KEYS        = 16
TI_HEADS       = 24
TI_NEXT        = 32
TI_CAP         = 40
TI_SIZE_FIELD  = 48
TI_SIZE        = 56

TI_OK          = 0
TI_EINVAL      = 1
TI_EMPTY_KEY   = 0xffffffff

assert TI_SIZE = 56

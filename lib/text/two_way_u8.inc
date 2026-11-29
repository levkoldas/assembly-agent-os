; two_way_u8.inc - Crochemore-Perrin two-way exact byte search.
;
; Context (56 bytes), caller-owned:
;   +0  text pointer      (u8*)
;   +8  text length       (u64)
;   +16 pattern pointer   (u8*)
;   +24 pattern length    (u64, must be non-zero)
;   +32 offset pointer    (u64*, capacity entries)
;   +40 offset capacity   (u64)
;   +48 match count       (u64, written)
;
; two_way_u8(rdi=context) -> eax
;   TW_OK      complete
;   TW_EINVAL  null pointer for non-empty input or empty pattern
;   TW_EFULL   capacity exhausted; count equals capacity
;
; Offsets are zero-based start positions of every (possibly overlapping)
; match.  The preprocessing and search use constant extra memory: eight
; integer state words, no tables and no allocation.  Time is O(text + pattern)
; worst case for a fixed alphabet, with a critical factorization and the
; periodic "memory" rule from Crochemore & Perrin (JACM 38(3), 1991).

TW_TEXT      = 0
TW_TLEN      = 8
TW_PATTERN   = 16
TW_PLEN      = 24
TW_OFFSETS   = 32
TW_CAP       = 40
TW_COUNT     = 48
TW_SIZE      = 56

TW_OK        = 0
TW_EINVAL    = 1
TW_EFULL     = 2

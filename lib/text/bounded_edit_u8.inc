; bounded_edit_u8.inc - bounded Levenshtein distance by banded DP or bit vectors.
;
; Context (64 bytes), caller-owned:
;   +0  a pointer      (u8*)
;   +8  a length       (u64)
;   +16 b pointer      (u8*)
;   +24 b length       (u64)
;   +32 maximum distance (u64)
;   +40 result          (u64, written)
;   +48 workspace       (u64*, 16-byte aligned)
;   +56 workspace capacity (u64, bytes)
;
; bounded_edit_u8(rdi=context) -> eax
;   BEDIT_OK      exact distance computed and <= the requested maximum
;   BEDIT_EINVAL  null pointer for non-empty input or length overflow
;   BEDIT_EOVER   distance exceeds the requested maximum; result is max+1
;   BEDIT_EWORK   workspace absent or smaller than the selected algorithm
;
; Substitution, insertion and deletion each cost one.  When the shorter input
; has at most 64 bytes, a single-word Myers bit-vector kernel runs in
; O(longer) time using a 256-entry u64 character table (2048 bytes of
; workspace).  Otherwise a diagonal band of width 2k+1 computes exactly when
; the distance is <= k, in O(longer*k) time and O(k) row words.  When k is at
; least the maximum possible distance the band covers the full matrix and the
; result is exact.  The bound is never silently replaced by an exact-looking
; result: exceeding it returns BEDIT_EOVER with result = max+1.
;
; Banded workspace: 2 * (2*k + 3) * 8 bytes, where k is min(maximum,
; max(a length, b length)).  The bit-vector workspace is BITVEC_TABLE_BYTES.

BEDIT_A          = 0
BEDIT_ALEN       = 8
BEDIT_B          = 16
BEDIT_BLEN       = 24
BEDIT_MAXDIST    = 32
BEDIT_RESULT     = 40
BEDIT_WORK       = 48
BEDIT_WORKCAP    = 56
BEDIT_SIZE       = 64

BEDIT_OK         = 0
BEDIT_EINVAL     = 1
BEDIT_EOVER      = 2
BEDIT_EWORK      = 3

BEDIT_BITVEC_BYTES = 256 * 8
BEDIT_BITVEC_LIMIT = 64

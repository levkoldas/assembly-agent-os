; kmp_u8.inc - exact byte search with a caller-owned prefix table.
;
; Record fields are filled by the caller except count:
;   text:u8*, length:u64, pattern:u8*, pattern_length:u64,
;   prefix:u32[pattern_length], offsets:u64[capacity], capacity:u64.
;
;   kmp_u8_search(rdi=record) -> eax 0 complete, 1 invalid, 2 output full
;
; Offsets are zero-based start positions of every (possibly overlapping) match.
; On success count holds the number of stored offsets. If capacity is reached,
; matching stops immediately, count equals capacity and the result is 2.
;
; Search is O(text_length + pattern_length), O(pattern_length) prefix state.

KMP_TEXT     = 0
KMP_LENGTH   = 8
KMP_PATTERN  = 16
KMP_PLEN     = 24
KMP_PREFIX   = 32
KMP_OFFSETS  = 40
KMP_CAP      = 48
KMP_COUNT    = 56
KMP_SIZE     = 64

KMP_OK       = 0
KMP_EINVAL   = 1
KMP_EFULL    = 2

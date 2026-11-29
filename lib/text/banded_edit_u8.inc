; banded_edit_u8.inc - Ukkonen-band Levenshtein distance with a hard limit.
;
; Context (BE_*):
;   +0  a          first byte string
;   +8  a_len      u64, <= 0xffffffff
;   +16 b          second byte string
;   +24 b_len      u64, <= 0xffffffff
;   +32 limit      u64 maximum accepted distance, <= 0x0fffffff
;   +40 row        caller work array of u32 entries
;   +48 row_capacity entries, >= 4*limit + 6
;   +56 out        u32 distance output
;   +64 size
;
;   banded_edit_u8(rdi=context) -> EAX
;
; Computes the exact Levenshtein distance when it is at most limit. The band
; is limit cells wide, so no optimal path with cost <= limit can leave it.
; Distances above limit return BE_ELIMIT without publishing an output value.
; Common prefixes and suffixes are trimmed first. Empty strings and length
; differences above limit return immediately.
;
; Work: O(a_len * (2*limit+1)) cell updates and O(limit) u32 work memory,
; using two rows of 2*limit+3 entries. Input bytes are borrowed. The row may
; alias neither input.
;
; Status:
;   BE_OK      distance computed and <= limit
;   BE_EINVAL  null/oversized input, limit, row, capacity, or output
;   BE_ELIMIT  exact distance is above limit; out is not written
;   BE_ECAP    row_capacity is below 4*limit + 6

BE_A            = 0
BE_A_LEN        = 8
BE_B            = 16
BE_B_LEN        = 24
BE_LIMIT        = 32
BE_ROW          = 40
BE_ROW_CAP      = 48
BE_OUT          = 56
BE_SIZE         = 64

BE_OK           = 0
BE_EINVAL       = 1
BE_ELIMIT       = 2
BE_ECAP         = 3

BE_MAX_LIMIT    = 0x0fffffff
BE_MAX_LEN      = 0xffffffff

assert BE_SIZE = 64
assert BE_ELIMIT = 2

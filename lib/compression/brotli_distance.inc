; brotli_distance.inc - Brotli backward-distance decoding.
;
; Distance state (16 bytes): four u32 history values ordered last,
; second-to-last, third-to-last, fourth-to-last.
;
; Parameters/result (48 bytes):
;   +0  bit_reader
;   +8  prefix table over the distance alphabet
;   +16 state
;   +24 npostfix u32 (0..3)
;   +28 ndirect u32 (0..120)
;   +32 max_backward u32
;   +36 distance output u32
;   +40 is_dictionary u32 (1 when distance > max_backward)
;
;   brotli_distance_init(rdi=state) -> eax 0
;   brotli_distance_decode(rdi=params) -> eax 0/1
;
; The state starts as 4,11,15,16 (last..fourth). Symbols 0..15 use the
; special history forms; symbol 0 does not update history. Direct and extra-bit
; distances are computed with NPOSTFIX/NDIRECT. A distance above max_backward
; is reported as a static-dictionary reference and is not pushed into history.

BROTLI_DIST_LAST0 = 0
BROTLI_DIST_LAST1 = 4
BROTLI_DIST_LAST2 = 8
BROTLI_DIST_LAST3 = 12
BROTLI_DIST_STATE_SIZE = 16

BROTLI_DIST_BR = 0
BROTLI_DIST_TABLE = 8
BROTLI_DIST_STATE = 16
BROTLI_DIST_NPOSTFIX = 24
BROTLI_DIST_NDIRECT = 28
BROTLI_DIST_MAXBACK = 32
BROTLI_DIST_VALUE = 36
BROTLI_DIST_ISDICT = 40
BROTLI_DIST_PARAM_SIZE = 48

; brotli_context_map.inc - Brotli context-map decoding.
;
;   brotli_context_map_read(rdi=bit_reader, rsi=size, rdx=ntrees,
;                           rcx=map, r8=work) -> eax 0/1
;
; Reads RLEMAX, the prefix code over (ntrees+rlemax) symbols, zero-run
; expansions, the inverse-move-to-front flag and then validates that every
; map value is below ntrees and that all values 0..ntrees-1 occur. size is the
; number of map entries (64*NBLTYPESL or 4*NBLTYPESD). Work is caller-owned:
;
;   +0    prefix table        BPT_SIZE bytes
;   +88   prefix symbols      u32[272]
;   +1176 prefix lengths      u8[272]
;   +1448 used flags          u8[256]
;   +1704 move-to-front array u8[256]
;   total BROTLI_CM_WORK bytes

include 'brotli_prefix.inc'

BROTLI_CM_TABLE = 0
BROTLI_CM_SYMBOLS = BROTLI_CM_TABLE + BPT_SIZE
BROTLI_CM_LENGTHS = BROTLI_CM_SYMBOLS + 272*4
BROTLI_CM_USED = BROTLI_CM_LENGTHS + 272
BROTLI_CM_MTF = BROTLI_CM_USED + 256
BROTLI_CM_WORK = BROTLI_CM_MTF + 256

BROTLI_CM_OK = 0
BROTLI_CM_EINVAL = 1

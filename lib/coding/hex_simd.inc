; hex_simd.inc - 8-byte/16-character SSE2 hexadecimal block codec.
;
; hex_encode_8_simd(rdi=src8, rsi=dst16) -> eax 0
; hex_decode_16_simd(rdi=src16, rsi=dst8) -> eax 0, 1 malformed
; Output is lowercase; decoding accepts lower and upper case.

HEX_SIMD_OK = 0
HEX_SIMD_EMALFORMED = 1

; brotli_context.inc - Brotli literal context modes and context IDs.
;
;   BROTLI_CMODE_LSB6 = 0, MSB6 = 1, UTF8 = 2, SIGNED = 3
;
;   brotli_literal_context(edi=p1, esi=p2, edx=mode) -> eax 0..63 or -1
;   brotli_context_modes_read(rdi=bit_reader, rsi=nbltypes, rdx=modes)
;       -> eax 0/1
;
; p1 is the most recent output byte and p2 the second-to-last. Context modes
; occupy two bits per literal block type in the meta-block header. The tables
; below are RFC 7932 Lut0/Lut1/Lut2 (CRC-32 8e91efb7, d01a32f4, 0dd7a0d6).

BROTLI_CMODE_LSB6 = 0
BROTLI_CMODE_MSB6 = 1
BROTLI_CMODE_UTF8 = 2
BROTLI_CMODE_SIGNED = 3

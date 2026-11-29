; crc32c.inc - shared CRC-32C (Castagnoli) declarations.
;
; The polynomial is 0x1EDC6F41 (reflected 0x82F63B78), initial value
; 0xFFFFFFFF, final XOR 0xFFFFFFFF, reflected input/output.  This is the
; checksum named by RFC 3720 Appendix B [R100]; the x86 CRC32 instruction
; computes the same check value.

CRC32C_POLY_REFLECTED = 0x82F63B78

; crc32c_update(rdi = running value, rsi = buffer, rdx = length, ecx = caps)
;   -> EAX.  The running value is the raw (not yet inverted) register
;   value.  Pass 0xFFFFFFFF to begin a new checksum.  Returns the updated
;   raw value.  caps (defs.inc CAP_*, the platform's cpu_caps or 0) selects
;   the CRC32 instruction (CAP_SSE42) and its three-stream merge
;   (CAP_PCLMUL); every selection gives the same value.
; crc32c_final(edi = raw value) -> EAX = check value
; crc32c(rdi = buffer, rsi = length, edx = caps) -> EAX = complete check value

; brotli_transform.inc - Brotli static-dictionary word transformations.
;
;   BROTLI_TRANSFORM_COUNT = 121
;
;   brotli_transform_apply(rdi=word, rsi=word_len, edx=transform_id,
;                          rcx=out, r8=out_cap) -> rax out_len or -1
;
; word_len is 0..24. The output is prefix + transformed word + suffix with no
; implicit terminator.  rax is that output length whenever the arguments are
; valid; the bytes are written only when it is at most out_cap, so a caller
; tells a word that does not fit (rax > out_cap, out untouched) from an
; invalid transform (-1).  out may be null only when out_cap is zero. The transform table is RFC 7932 Appendix B; applying
; each entry in order reproduces the 648-byte transform vector whose CRC-32 is
; 0x3d965f81.

BROTLI_TRANSFORM_COUNT = 121

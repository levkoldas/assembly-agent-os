; utf8.inc - strict UTF-8 scalar validation, decoding and encoding.
;
; All routines are pure and retain no state.  The accepted language is the
; Unicode scalar range U+0000..U+10FFFF excluding surrogate code points,
; encoded in the shortest form (no overlongs).  This is the RFC 3629 byte
; grammar, which is also what JSON strings and filesystem names require.

; utf8_valid(rdi=ptr, rsi=len) -> eax 1 valid / 0 invalid
; utf8_valid_simd(rdi=ptr, rsi=len) -> eax 1/0. Whole 16-byte ASCII blocks
;   are classified with SSE2; the first non-ASCII byte switches to the strict
;   scalar validator for the remaining span.
; utf8_decode(rdi=ptr, rsi=len) -> rax code point, rdx bytes consumed;
;                                  rax=-1, rdx=0 for invalid/truncated input
; utf8_encode(rdi=cp, rsi=dst) -> rax bytes written (1..4), 0 if cp invalid
; utf8_count(rdi=ptr, rsi=len) -> rax scalar count, -1 if invalid
; utf8_decode_replace(rdi=ptr, rsi=len < 2^32, rdx=u32 code points out,
;   rcx=u32 byte offsets out; each >= len entries) -> rax scalar count.
;   Lossy decode: each maximal subpart of an ill-formed sequence becomes one
;   U+FFFD (Unicode 18.0.0 section 3.9, Table 3-8); offset = first byte.

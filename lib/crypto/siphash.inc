; siphash.inc - SipHash-2-4.
;
;   crypto_siphash24(rdi=key16, rsi=message, rdx=len) -> RAX 64-bit tag
;
; Message may be NULL only when len is zero. No allocation, retained pointers
; or mutable global state.

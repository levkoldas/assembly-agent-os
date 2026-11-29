; chacha20poly1305.inc - ChaCha20, Poly1305 and RFC 8439 AEAD.
;
; Poly1305 context (160 bytes, caller-owned):
;   +0   accumulator limbs, +40 clamped r, +80 s, +96 r*5, +128 pending block
;   +144 pending byte count, +152 caps (defs.inc CAP_*: CAP_AVX2 absorbs
;   four blocks per step in ymm lanes)
;
;   crypto_chacha20_block(rdi=key32, esi=counter, rdx=nonce12, rcx=out64)
;   crypto_chacha20_stream(rdi=key32, rsi=nonce12, edx=counter, rcx=out,
;                          r8=in or NULL, r9=len, [rsp+8]=caps u32)
;       caps (defs.inc CAP_*): CAP_AVX2 runs eight blocks per step in ymm
;       lanes (same keystream)
;   crypto_poly1305_init(rdi=key32, rsi=ctx, edx=caps)
;   crypto_poly1305_update(rdi=ctx, rsi=data, rdx=len)
;   crypto_poly1305_final(rdi=ctx, rsi=tag16)
;   crypto_poly1305(rdi=key32, rsi=data, rdx=len, rcx=tag16, r8d=caps)
;   crypto_chacha20_poly1305_seal(rdi=AEAD block)  ; SRC -> DST || tag, extra byte
;   crypto_chacha20_poly1305_open(rdi=AEAD block)  ; SRC || tag -> DST
;   (AEAD block semantics in aead.inc; AEAD_KEY is the 32-byte key)
;
; Calls return EAX 0 on success, 1 for invalid arguments or counter wrap,
; and 2 for AEAD tag authentication failure. No allocation or retained
; pointers.

POLY_H            = 0
POLY_R            = 40
POLY_S            = 80
POLY_R5           = 96
POLY_BUF          = 128
POLY_BUFLEN       = 144
POLY_CAPS         = 152
POLY_SIZE         = 160

include 'aead.inc'

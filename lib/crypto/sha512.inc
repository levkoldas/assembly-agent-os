; sha512.inc - SHA-512 streaming context and entry points.
;
; Context (208 bytes, caller-owned):
;   +0   eight u64 state words
;   +64  u64 total input bytes
;   +72  128-byte pending block
;   +200 u32 pending byte count
;
;   crypto_sha512_init(rdi=ctx) -> EAX 0, or 1 when ctx is NULL
;   crypto_sha512_update(rdi=ctx, rsi=data, rdx=len)
;   crypto_sha512_final(rdi=ctx, rsi=out64)
;   crypto_sha512(rdi=data, rsi=len, rdx=out64)
;
; No allocation, global scratch or retained pointers.

SHA512_CTX_H      = 0
SHA512_CTX_LEN    = 64
SHA512_CTX_BUF    = 72
SHA512_CTX_BUFLEN = 200
SHA512_CTX_SIZE   = 208

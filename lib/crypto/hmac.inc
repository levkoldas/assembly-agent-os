; hmac.inc - HMAC-SHA256/512 and HKDF-SHA256.
;
; HMAC-SHA256 context: 240 bytes.
; HMAC-SHA512 context: 464 bytes.
;
;   crypto_hmac_sha256_init(rdi=ctx, rsi=key, rdx=keylen) -> EAX 0/1
;   crypto_hmac_sha256_update(rdi=ctx, rsi=data, rdx=len) -> EAX 0/1
;   crypto_hmac_sha256_final(rdi=ctx, rsi=out32) -> EAX 0/1
;   crypto_hmac_sha256(rdi=key, rsi=keylen, rdx=msg, rcx=msglen, r8=out32)
;   crypto_hmac_sha512(rdi=key, rsi=keylen, rdx=msg, rcx=msglen, r8=out64)
;   crypto_hkdf_extract_sha256(rdi=salt, rsi=saltlen, rdx=ikm, rcx=ikmlen,
;                              r8=prk32)
;   crypto_hkdf_expand_sha256(rdi=prk, rsi=prklen, rdx=info, rcx=infolen,
;                             r8=out, r9=outlen)
;
; All state is caller-owned. HKDF expand rejects outlen > 255*32 before
; writing output. No allocation or retained pointers.

HMAC256_IPAD      = 0
HMAC256_OPAD      = 64
HMAC256_INNER     = 128
HMAC256_SIZE      = 240

HMAC512_IPAD      = 0
HMAC512_OPAD      = 128
HMAC512_INNER     = 256
HMAC512_SIZE      = 464

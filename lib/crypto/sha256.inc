; sha256.inc - SHA-256 streaming context and entry points.
;
; Context (112 bytes, caller-owned):
;   +0   eight u32 state words
;   +32  u64 total input bytes
;   +40  64-byte pending block
;   +104 u32 pending byte count
;   +108 u32 caps (defs.inc CAP_*): CAP_SHA selects the SHA extensions
;
;   crypto_sha256_init(rdi=ctx, esi=caps) -> EAX 0, or 1 when ctx is NULL
;   crypto_sha256_update(rdi=ctx, rsi=data, rdx=len)
;   crypto_sha256_final(rdi=ctx, rsi=out32)
;   crypto_sha256(rdi=data, rsi=len, rdx=out32, ecx=caps)
;
; No allocation, global scratch or retained pointers. A context must not be
; used concurrently by two callers.

SHA256_CTX_H      = 0
SHA256_CTX_LEN    = 32
SHA256_CTX_BUF    = 40
SHA256_CTX_BUFLEN = 104
SHA256_CTX_CAPS   = 108
SHA256_CTX_SIZE   = 112

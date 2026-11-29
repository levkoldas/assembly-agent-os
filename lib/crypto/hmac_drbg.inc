; hmac_drbg.inc - HMAC-DRBG with SHA-256 (NIST SP 800-90A).
;
; Context (80 bytes, caller-owned):
;   +0  K, 32 bytes
;   +32 V, 32 bytes
;   +64 reseed/generation counter u64
;   +72 reserved, zero
;
;   hmac_drbg_init(rdi=ctx, rsi=seed, rdx=seed_len)
;   hmac_drbg_reseed(rdi=ctx, rsi=seed, rdx=seed_len)
;   hmac_drbg_generate(rdi=ctx, rsi=additional, rdx=additional_len,
;                      rcx=out, r8=out_len)
;
; All functions return EAX 0 on success, 1 for invalid arguments or a counter
; that is exhausted, and 2 if the caller has not initialized the context.
; The seed is the already-concatenated entropy/nonce/personalization material.
; The caller owns RNG admission and must not share one context concurrently.
; No allocation or retained pointers.

DRBG_K = 0
DRBG_V = 32
DRBG_COUNTER = 64
DRBG_RESERVED = 72
DRBG_SIZE = 80

DRBG_OK = 0
DRBG_EINVAL = 1
DRBG_EUNINIT = 2

; aes_gcm.inc - AES block/CBC/CTR and AES-GCM over caller-owned expanded keys.
;
;   crypto_aes_expand_key(rdi=key, esi=bits 128/192/256, rdx=AESK) -> eax 0/1
;   crypto_aes_encrypt_block(rdi=AESK, rsi=in16, rdx=out16)
;   crypto_aes_decrypt_block(rdi=AESK, rsi=in16, rdx=out16)
;   crypto_aes_cbc_encrypt / decrypt(rdi=AESK, rsi=iv16, rdx=in, rcx=len,
;                                    r8=out)              ; len multiple of 16
;   crypto_aes_ctr(rdi=AESK, rsi=counter16, rdx=in, rcx=len, r8=out)
;   crypto_aes_gcm_init(rdi=key, esi=bits, rdx=GCMK)      -> eax 0/1
;   crypto_aes_gcm_seal / open(rdi=AEAD block, AEAD_KEY = GCMK)
;
; Key contexts are expanded once and reused by every call.  Expansion runs
; the module's only CPUID and records the selected kernels in the context:
; AESK_IMPL (1 = AES-NI with SSSE3, 0 = table AES) and AESK_CLMUL
; (1 = PCLMULQDQ GHASH with SSSE3, 0 = bit-serial GHASH).  Each operation
; branches on the record once per call.  A caller may lower either field to
; 0 after expansion (host tests do, to check the table kernels); raising a
; field the CPU did not report is invalid.  The contexts hold key material:
; the owner wipes them when the key retires.  They need no alignment.
;
; AEAD block layout is in aead.inc (shared with chacha20poly1305.inc).
;
; Calls return EAX 0 on success, 1 for invalid arguments, and 2 for GCM tag
; authentication failure.  No allocation or retained pointers.  The AES-NI
; and CLMUL kernels clobber XMM0-XMM15.

include 'aead.inc'

; Expanded AES key (AESK).
AESK_RK           = 0       ; (rounds + 1) x 16-byte round keys, FIPS-197 order
AESK_ROUNDS       = 240     ; dword: 10, 12 or 14
AESK_IMPL         = 244     ; dword: 1 AES-NI, 0 table
AESK_CLMUL        = 248     ; dword: 1 PCLMULQDQ GHASH, 0 bit-serial
AESK_SIZE         = 256

; Expanded AES-GCM key (GCMK): the AES key followed by the hash subkey.
GCMK_AES          = 0       ; AESK
GCMK_H            = 256     ; H = E_K(0^128), GCM byte order
GCMK_HTAB         = 272     ; CLMUL only: H^1..H^4 as rev(H^i * x^-1), 4 x 16
GCMK_HKAR         = 336     ; CLMUL only: hi ^ lo qword of each HTAB entry
GCMK_SIZE         = 368

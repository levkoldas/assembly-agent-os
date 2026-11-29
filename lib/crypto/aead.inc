; aead.inc - shared AEAD parameter block for ChaCha20-Poly1305 and AES-GCM.
;
; The caller fills this in; all pointers are caller-owned.  Source and
; destination may alias exactly; any other overlap is invalid.
;
; Seal: ciphertext of (SRC[0..LEN) || extra byte, when EXTRA != 0) goes to
;   DST and the 16-byte tag follows it.  EXTRA = 0x100 | b appends b; this
;   lets a record layer seal a caller's plaintext plus its trailing type byte
;   without first copying the plaintext.
; Open: SRC holds LEN ciphertext bytes followed by the tag; the plaintext is
;   written to DST only after the tag verifies.  EXTRA is not read.
;
; AEAD_KEY is the expanded GCM key (aes_gcm.inc GCMK) for AES-GCM and the
; 32-byte key for ChaCha20-Poly1305.
AEAD_KEY          = 0
AEAD_NONCE        = 8
AEAD_NONCE_LEN    = 16
AEAD_AAD          = 24
AEAD_AAD_LEN      = 32
AEAD_SRC          = 40
AEAD_LEN          = 48
AEAD_DST          = 56
AEAD_EXTRA        = 64
AEAD_CAPS         = 72      ; u32 defs.inc CAP_* (ChaCha20: CAP_AVX2)
AEAD_SIZE         = 80

AEAD_EXTRA_PRESENT = 0x100

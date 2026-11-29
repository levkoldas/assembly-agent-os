; md5.inc - MD5 message digest (RFC 1321) streaming context and entry points.
;
; Context (88 bytes, caller-owned, MD5_CTX_SIZE):
;   +0   four u32 chaining words A, B, C, D (RFC 1321 section 3.3)
;   +16  u64 total input bytes; the pending byte count is (total mod 64)
;   +24  64-byte pending block
;
;   md5_init(rdi=ctx) -> EAX 0, or 1 when ctx is NULL
;   md5_update(rdi=ctx, rsi=data, rdx=len) -> EAX 0, or 1 on NULL ctx or on
;       NULL data with len != 0 (the context is unchanged on error)
;   md5_final(rdi=ctx, rsi=out16) -> EAX 0, or 1 on NULL arguments; writes the
;       16-byte digest A..D little-endian (RFC 1321 section 3.5).  The context
;       must be re-initialised before reuse.
;   md5(rdi=data, rsi=len, rdx=out16) -> EAX 0, or 1 on invalid arguments
;
; SysV x86-64 ABI: RBX, RBP, R12-R15 preserved, XMM untouched.  No allocation,
; global scratch or retained pointers.  A context must not be used concurrently
; by two callers.  MD5 is used here as a data-integrity checksum (FLAC
; STREAMINFO, RFC 9639 section 8.2); it is not collision resistant (RFC 6151)
; and must not authenticate data.

MD5_CTX_H     = 0
MD5_CTX_LEN   = 16
MD5_CTX_BUF   = 24
MD5_CTX_SIZE  = 88
MD5_DIGEST_SIZE = 16

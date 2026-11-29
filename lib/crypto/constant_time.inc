; constant_time.inc - branch-free helpers.
;
;   crypto_ct_select64(rdi=mask 0/-1, rsi=a, rdx=b) -> RAX = mask ? a : b
;   crypto_ct_memcmp(rdi=a, rsi=b, rdx=len) -> EAX 0 equal, 1 different
;   crypto_ct_copy_if(rdi=dst, rsi=src, rdx=len, rcx=mask 0/-1)
;   crypto_ct_zero(rdi=buf, rsi=len)
;
; Timing depends only on the public length, not on compared or copied bytes.

; bits_u64.inc - boolean set operations over caller-owned u64 words.
;
; nbits is the logical universe size.  Bits at indices >= nbits are ignored
; by queries and are cleared in the last word of every operation result.
;
;   bits_u64_popcount(rdi=words, rsi=nbits) -> rax count
;   bits_u64_set(rdi=words, rsi=nbits, rdx=bit)      -> eax 0, 1 out of range
;   bits_u64_clear(rdi=words, rsi=nbits, rdx=bit)    -> eax 0, 1 out of range
;   bits_u64_toggle(rdi=words, rsi=nbits, rdx=bit)   -> eax 0, 1 out of range
;   bits_u64_test(rdi=words, rsi=nbits, rdx=bit)     -> eax 1 set, 0 clear,
;                                                        -1 out of range
;   bits_u64_and(rdi=a, rsi=b, rdx=out, rcx=nbits)     -> eax 0
;   bits_u64_or (rdi=a, rsi=b, rdx=out, rcx=nbits)     -> eax 0
;   bits_u64_xor(rdi=a, rsi=b, rdx=out, rcx=nbits)     -> eax 0
;   bits_u64_andnot(rdi=a, rsi=b, rdx=out, rcx=nbits)  -> eax 0
;       (andnot computes a AND NOT b)
;   bits_u64_first_set(rdi=words, rsi=nbits)          -> rax index or -1
;   bits_u64_next_set(rdi=words, rsi=nbits, rdx=from) -> rax index or -1
;
; Set operations return 1 for an out-of-range bit and 0 otherwise.
; Binary operations return 2 if a required pointer is NULL with nbits > 0.

BITS_U64_OK       = 0
BITS_U64_ERANGE   = 1
BITS_U64_EINVAL   = 2

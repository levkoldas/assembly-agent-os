; select_bits.inc - select the k-th set bit using a rank_bits directory.
;
;   select_bits(rdi=words, rsi=nbits, rdx=dir, rcx=k) -> rax bit index or -1
;
; k is zero-based.  The directory must have been built by rank_bits_build for
; the same words and nbits.  Query work is one binary search over 4096-bit
; block bases, then at most eight sub-block and eight word popcounts.

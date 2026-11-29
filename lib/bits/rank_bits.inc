; rank_bits.inc - immutable rank over a caller-owned u64 bit array.
;
; Directory layout (all little-endian, emitted by rank_bits_build):
;   u64 absolute[blocks64]      rank at each 4096-bit block start
;   u16 within[blocks64 * 8]    rank at each 512-bit sub-block start,
;                               relative to its 4096-bit block start
; blocks64 = ceil(nbits / 4096)
; directory bytes = blocks64 * 24
;
; Tail bits beyond nbits are ignored.  rank_bits returns the number of set
; bits in the half-open range [0, pos).
;
;   rank_bits_bytes(rdi=nbits) -> rax directory bytes, or -1 on overflow
;   rank_bits_build(rdi=words, rsi=nbits, rdx=dir, rcx=dir_cap) -> eax
;       0 ok, 1 directory capacity too small, 2 invalid arguments
;   rank_bits(rdi=words, rsi=nbits, rdx=dir, rcx=pos)
;       -> rax rank, or -1 when pos > nbits
;
; Query cost: one directory read plus at most eight u64 popcounts.

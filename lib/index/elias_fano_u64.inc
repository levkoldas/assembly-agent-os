; elias_fano_u64.inc - Elias-Fano representation of a sorted u64 sequence.
;
; The caller owns the encoded block and queries it through ef_get.  Values must
; be nondecreasing.  The representation stores low bits contiguously, a high
; unary bitvector, and a rank_bits directory for selecting element positions.
;
; Header (64 bytes):
;   +0  magic u64
;   +8  l u8 (low-bit width), +9..+15 zero
;   +16 n u64
;   +24 low_words u64
;   +32 high_words u64
;   +40 high_bits u64
;   +48 dir_bytes u64
;   +56 total_bytes u64
; Then low words, high words and the rank directory, all 8-byte aligned.
;
;   ef_bytes(rdi=values, rsi=n) -> rax bytes, -1 invalid/overflow
;   ef_build(rdi=values, rsi=n, rdx=dst, rcx=cap, r8=&out_len)
;       -> eax 0 ok, 1 invalid, 2 capacity too small, 3 arithmetic overflow
;   ef_get(rdi=ef, rsi=index) -> rax value or -1 invalid/index out of range
;
; ef_get uses select_bits on the high bitvector; work is one rank-directory
; select plus one low-bit extraction.

EF_MAGIC_OFF   = 0
EF_L_OFF       = 8
EF_N_OFF       = 16
EF_LOWWORDS    = 24
EF_HIGHWORDS   = 32
EF_HIGHBITS    = 40
EF_DIRBYTES    = 48
EF_TOTAL       = 56
EF_SIZE        = 64

EF_MAGIC_VALUE = 0xE11A5F0C0FFEE001
EF_OK          = 0
EF_EINVAL      = 1
EF_EBUDGET     = 2
EF_EOVERFLOW   = 3

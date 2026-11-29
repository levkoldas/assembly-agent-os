; brotli_prefix.inc - Brotli prefix-code construction and decoding.
;
; Table (88 bytes):
;   +0  u32 counts[16]      number of codes of each length 1..15
;   +64 u32* symbols        symbols sorted by (length, symbol)
;   +72 u32 max_length      0 for a single-symbol code
;   +76 u32 single          1 when the code has one symbol and consumes no bits
;   +80 u32 single_symbol
;
;   brotli_prefix_build(rdi=lengths, rsi=alphabet_size, rdx=table,
;                       rcx=symbols, r8d=max_bits) -> eax 0/1
;   brotli_prefix_read(rdi=bit_reader, rsi=alphabet_size, rdx=lengths,
;                      rcx=table, r8=symbols) -> eax 0/1
;   brotli_prefix_decode(rdi=bit_reader, rsi=table) -> rax symbol or -1
;
; build validates max_bits <= 15, code lengths <= max_bits and, for two or
; more non-zero lengths, a complete canonical tree (sum 2^(max_bits-len) =
; 2^max_bits). One non-zero length denotes the Brotli single-symbol code and
; consumes no bits. read parses the RFC 7932 simple and complex prefix-code
; representations, including repeat symbols 16/17 and their chained counts.
; All arrays and the bit reader are caller-owned; no allocation or global
; mutable state is used.

BPT_COUNTS = 0
BPT_SYMBOLS = 64
BPT_MAXLEN = 72
BPT_SINGLE = 76
BPT_SINGLE_SYM = 80
BPT_SIZE = 88
BPT_MAX_BITS = 15

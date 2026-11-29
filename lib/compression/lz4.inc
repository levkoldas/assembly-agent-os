; lz4.inc - shared declarations for the native LZ4 block codec.
;
; One concrete block codec owner.  Callers supply every buffer and, for
; compression, the zeroed hash table; the routines retain nothing.
;
; lz4_decompress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap)
;   -> RAX = bytes produced, or a negative LZ4_ERR_* value.
; lz4_compress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap,
;              r8=hash_table, r9d=hash_bits)
;   -> RAX = compressed bytes, or a negative LZ4_ERR_* value.
;      hash_table must hold 1<<hash_bits zeroed u32 entries and hash_bits
;      must be in 1..24.  src_len must be below 4 GiB.

LZ4_ERR_MALFORMED = -1
LZ4_ERR_DST       = -2
LZ4_ERR_SRC       = -3

LZ4_HASH_BITS_MIN = 1
LZ4_HASH_BITS_MAX = 24
LZ4_WINDOW_MAX    = 65535

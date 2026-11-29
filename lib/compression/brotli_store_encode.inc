; brotli_store_encode.inc - Brotli stored-meta-block encoder.
;
;   brotli_encode_store(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;       -> eax 0/1
;
; Emits a valid Brotli stream with WBITS 16 and uncompressed meta-blocks of at
; most 65,536 bytes, followed by a final empty meta-block. This is the stored
; path of the encoder; it performs no match search or entropy coding.

BROTLI_STORE_MAX = 65536

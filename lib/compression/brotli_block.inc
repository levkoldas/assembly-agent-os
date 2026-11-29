; brotli_block.inc - Brotli block-type and block-count helpers.
;
; Block-switch record (12 bytes):
;   +0 u32 current type
;   +4 u32 previous type
;   +8 u32 remaining count
;
;   brotli_nbltypes(rdi=bit_reader) -> rax 1..256, or -1
;   brotli_block_count(rdi=bit_reader, rsi=count_table) -> rax 1..16793841, or -1
;   brotli_block_type(rdi=bit_reader, rsi=type_table, rdx=nbltypes,
;                     rcx=record) -> eax new type, or -1
;
; count_table is a brotli_prefix table over the 26-symbol block-count alphabet.
; type_table is a brotli_prefix table over nbltypes+2 symbols. block_type
; updates the record's previous/current fields and returns the selected type.
; NBLTYPES values use the RFC 7932 variable-length code; block counts use the
; 26-entry base/extra-bit table.

BROTLI_BLK_CURRENT = 0
BROTLI_BLK_PREVIOUS = 4
BROTLI_BLK_COUNT = 8
BROTLI_BLK_SIZE = 12

BROTLI_BLK_OK = 0
BROTLI_BLK_EINVAL = 1

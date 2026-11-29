; brotli_command.inc - Brotli insert-and-copy length decoding.
;
; Command length record (12 bytes):
;   +0 u32 insert length
;   +4 u32 copy length
;   +8 u32 distance-implicit (1 when the insert/copy symbol is below 128)
;
;   brotli_command_length(rdi=bit_reader, rsi=prefix_table, rdx=record)
;       -> eax 0/1
;
; prefix_table covers the 704-symbol insert-and-copy alphabet. The routine
; decodes the symbol, maps its cell to insert and copy length codes, reads the
; required extra bits and fills the record. Distance-implicit is set for
; symbols 0..127, where the command reuses the previous distance.

BROTLI_CMD_INSERT = 0
BROTLI_CMD_COPY = 4
BROTLI_CMD_IMPLICIT = 8
BROTLI_CMD_SIZE = 12

BROTLI_CMD_OK = 0
BROTLI_CMD_EINVAL = 1

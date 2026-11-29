; bitstream_u8.inc - checked LSB-first bit reader and writer.
;
; The reader runs over a span iterator (span_iter.inc).  bitreader_init is
; the single-span case: it points the iterator at a record inside the
; context whose NEXT reports end of input, so contiguous and segmented input
; share one reader.
;
; Reader context (BR_CTX_SIZE bytes): an inline single-span DSPAN record, the
; iterator in use, bits consumed, the bit offset inside the byte at the
; iterator's DSPAN_PTR, and a valid flag.
; Writer context (32 bytes): data:u8*, capacity:u64 bytes, bit_position:u64,
; valid:u32.
;
;   bitreader_init(rdi=ctx, rsi=data, rdx=length_bytes) -> eax 0/1
;   bitreader_init_spans(rdi=ctx, rsi=iterator) -> eax 0/1
;   bitreader_read(rdi=ctx, rsi=count 0..64, rdx=out_u64) -> eax 0/1
;   bitreader_read_bytes(rdi=ctx, rsi=dst or 0 to skip, rdx=n) -> eax 0/1
;       byte-aligned only; block copies per span
;   bitreader_at_end(rdi=ctx) -> eax 1 when no input byte remains (empty
;       spans are skipped; a partially consumed byte counts as remaining)
;   bitreader_position(rdi=ctx) -> rax bits consumed, or -1 invalid
;
;   bitwriter_init(rdi=ctx, rsi=data, rdx=capacity_bytes) -> eax 0/1
;   bitwriter_write(rdi=ctx, rsi=count 0..64, rdx=value) -> eax 0/1
;   bitwriter_position(rdi=ctx) -> rax bits written, or -1 invalid
;
; Bits are numbered from the least significant bit of each byte upward. Reads
; and writes may straddle byte (and span) boundaries. A partial final byte is
; permitted; the producer decides how to pad it.  Writer bounds are checked
; before mutation.  A read that runs out of input fails having consumed the
; bits that were available (the end of a span stream is known only once
; NEXT reports it); callers treat that failure as terminal.  Running out of
; input moves the reader to the terminal BR_VALID state BR_EXHAUSTED (every
; later read fails, bitreader_at_end reports 1), so a caller whose
; sub-decoders return one failure status tells truncated input from
; malformed input by that state.

include 'span_iter.inc'

BR_SPAN  = 0                    ; inline DSPAN record for bitreader_init
BR_ITER  = DSPAN_SIZE           ; iterator in use
BR_POS   = DSPAN_SIZE + 8       ; bits consumed
BR_BIT   = DSPAN_SIZE + 16      ; u32 bit offset in [iterator.DSPAN_PTR]
BR_VALID = DSPAN_SIZE + 20      ; u32: 0 invalid, 1 readable, BR_EXHAUSTED
BR_CTX_SIZE = DSPAN_SIZE + 24

BR_EXHAUSTED = 2

BW_DATA = 0
BW_CAP  = 8
BW_POS  = 16
BW_VALID = 24
BW_CTX_SIZE = 32

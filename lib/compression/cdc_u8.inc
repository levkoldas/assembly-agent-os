; cdc_u8.inc - normalized gear-hash content-defined chunking.
;
;   cdc_init(rdi=context, rsi=min, rdx=avg, rcx=max, r8=gear table)
;       -> eax 0/1
;   cdc_chunk_u8(rdi=context, rsi=data, rdx=length) -> rax chunk length
;
; The caller owns the context, the 256-entry u64 gear table and the data. The
; table can be filled with rng_next using any fixed seed:
;
;   state = seed
;   for i in 0..255: table[i] = rng_next(&state)
;
; cdc_init derives two low-bit masks from floor(log2(avg)):
; floor(log2(avg))+2 and floor(log2(avg))-2 hash bits. Scans before avg use
; the stricter mask so most boundaries fall near avg; scans after avg use the
; looser mask. Chunks are at least min bytes,
; at most max bytes, and the final chunk may be shorter than min when the
; input ends first. A returned length of zero means an empty input; invalid
; arguments return -1.
;
; The gear recurrence is hash = (hash << 1) + table[byte], evaluated over the
; input from the start of the chunk. This is FastCDC-style normalized chunking
; with caller-selected sizes. cdc_chunk_u8 is pure: it reads only its
; arguments and the table, writes no globals and retains no pointers.

CDC_MIN = 0
CDC_AVG = 8
CDC_MAX = 16
CDC_MASK_S = 24
CDC_MASK_L = 32
CDC_TABLE = 40
CDC_SIZE = 48

CDC_MASK_BITS = 64

; deflate.inc - shared DEFLATE constants and encoder/decoder workspace sizes.
;
; deflate_encode(src, src_len, dst, dst_cap, &out_len, workspace)
; r9 points to DEFLATE_ENCODE_WORKSPACE bytes owned exclusively by the call.
; The encoder tries dynamic Huffman first and keeps it only when its byte
; count is no larger than the fixed and stored estimates. The workspace holds
; the fixed hash/chain tables followed by the dynamic frequency and tree
; scratch. deflate_encode_dynamic uses the same base layout and requires
; DEFLATE_DYNAMIC_WORKSPACE bytes.
;
; deflate_decode(src, src_len, dst, dst_cap, &out_len, workspace) and
; deflate_decode_spans(spans, dst, dst_cap, &out_len, workspace) take
; DEFLATE_DECODE_WORKSPACE bytes (any alignment; 64 keeps each table on its
; own cache lines) owned exclusively by the call: the Huffman decode tables
; and the code lengths of the current block.  Nothing in it outlives the call.
;
; Segmented input: deflate_decode_spans, zlib_decompress_spans and
; gzip_decompress_spans read their compressed bytes from the span iterator
; defined in lib/base/span_iter.inc.

include '../base/span_iter.inc'

; Shared status values used by DEFLATE and the codec containers.
CODEC_OK        = 0
CODEC_EINVAL    = 1
CODEC_ETRUNC    = 2
CODEC_EOVERFLOW = 3
CODEC_EFORMAT   = 4
CODEC_ECRC      = 5
CODEC_EHUFF     = 6
CODEC_EBUDGET   = 7

DEFLATE_MAX_BITS    = 15
DEFLATE_MAX_CHAIN   = 64
DEFLATE_WINDOW      = 32768
DEFLATE_WINDOW_MASK = DEFLATE_WINDOW - 1
DEFLATE_HASH_BITS   = 12
DEFLATE_HASH_SIZE   = 1 shl DEFLATE_HASH_BITS
DEFLATE_HASH_MASK   = DEFLATE_HASH_SIZE - 1
DEFLATE_HASH_BYTES  = DEFLATE_HASH_SIZE * 8
DEFLATE_PREV_BYTES  = DEFLATE_WINDOW * 2
DEFLATE_MAX_MATCH   = 258
DEFLATE_MIN_MATCH   = 3
DEFLATE_STORED_MAX  = 65535

DEFLATE_FIXED_WORKSPACE = DEFLATE_HASH_BYTES + DEFLATE_PREV_BYTES

; Workspace layout for deflate_encode_dynamic, all offsets from the base:
DEFLATE_DYN_LITFREQ = DEFLATE_FIXED_WORKSPACE
DEFLATE_DYN_DISTFREQ = DEFLATE_DYN_LITFREQ + 286*8
DEFLATE_DYN_LITLEN = DEFLATE_DYN_DISTFREQ + 30*8
DEFLATE_DYN_DISTLEN = DEFLATE_DYN_LITLEN + 286
DEFLATE_DYN_CLFREQ = DEFLATE_DYN_DISTLEN + 30 + 4
DEFLATE_DYN_CLLEN = DEFLATE_DYN_CLFREQ + 19*8
DEFLATE_DYN_WEIGHTS = DEFLATE_DYN_CLLEN + 19 + 5
DEFLATE_DYN_PARENTS = DEFLATE_DYN_WEIGHTS + 2*286*8
DEFLATE_DYN_LITCODES = DEFLATE_DYN_PARENTS + 2*286*4
DEFLATE_DYN_DISTCODES = DEFLATE_DYN_LITCODES + 286*4
DEFLATE_DYN_CLCODES = DEFLATE_DYN_DISTCODES + 30*4
DEFLATE_DYN_FIXEDBITS = DEFLATE_DYN_CLCODES + 19*4
DEFLATE_DYNAMIC_WORKSPACE = DEFLATE_DYN_FIXEDBITS + 8

; The public encoder may choose the dynamic representation, so its workspace
; covers both the fixed LZ77 tables and the dynamic tree scratch.
DEFLATE_ENCODE_WORKSPACE = DEFLATE_DYNAMIC_WORKSPACE

; Chunked streams (deflate_encode_part, deflate_chunk_count/_at,
; deflate_decode_segment): pigz-style 128 KiB chunks primed with the 32 KiB
; before them, each non-last chunk closed by a sync flush, so chunks encode
; independently (in parallel) and segments decode independently.
DEFLATE_CHUNK_SHIFT = 17
DEFLATE_CHUNK       = 1 shl DEFLATE_CHUNK_SHIFT
DEFLATE_DICT        = DEFLATE_WINDOW
; Encoded bytes of one chunk never exceed this: the stored form (two full
; and one short stored block, 15 header bytes) plus the 5-byte sync flush.
DEFLATE_CHUNK_BOUND = DEFLATE_CHUNK + 32
DEFLATE_LAST_BIT    = 32
DEFLATE_LAST        = 1 shl DEFLATE_LAST_BIT  ; deflate_encode_part mode bit

; Decoder workspace layout.  Main tables index the next TABLEBITS stream
; bits; longer codewords continue in subtables after the main table.  The
; ENOUGH bounds are the largest main-plus-subtable sizes over every valid
; code, from zlib's examples/enough.c as quoted by libdeflate
; (lib/deflate_decompress.c): "enough 288 11 15", "enough 32 8 15" and
; "enough 19 7 7".
DEFLATE_LITLEN_TABLEBITS  = 11
DEFLATE_OFFSET_TABLEBITS  = 8
DEFLATE_PRECODE_TABLEBITS = 7
DEFLATE_LITLEN_ENOUGH     = 2342
DEFLATE_OFFSET_ENOUGH     = 402
DEFLATE_PRECODE_ENOUGH    = 128
DDW_LITLEN  = 0                                      ; u32 entries
DDW_OFFSET  = DDW_LITLEN + DEFLATE_LITLEN_ENOUGH * 4 ; u32 entries
DDW_PRECODE = DDW_OFFSET + DEFLATE_OFFSET_ENOUGH * 4 ; u32 entries
DDW_LENS    = DDW_PRECODE + DEFLATE_PRECODE_ENOUGH * 4 ; 286 + 30 code lengths
DEFLATE_DECODE_WORKSPACE = (DDW_LENS + 320 + 63) and not 63

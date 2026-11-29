; zstd.inc - native Zstandard frame, decoder-context and prepared-dictionary
; contracts (RFC 8878 [S52], format specification [S51]).
;
; Frames are exactly one Zstandard frame each.  The decoder rejects
; concatenated or trailing frames, skippable frames and windows larger than
; the admitted bound.  zstd_decompress rejects every frame that carries a
; nonzero Dictionary_ID; zstd_decompress_dict accepts exactly the frames
; whose Dictionary_ID equals a prepared dictionary's ID.  The storage format
; uses known-size, single-segment frames without a frame checksum; the
; extent record supplies integrity.
;
; Status values:
ZSTD_OK        = 0
ZSTD_ERR_ARG   = 1   ; invalid argument, missing context or input bound
ZSTD_ERR_CAP   = 2   ; output does not fit the destination
ZSTD_ERR_FMT   = 3   ; malformed or unsupported frame or dictionary
ZSTD_ERR_CHECK = 4   ; content checksum mismatch

ZSTD_MAGIC      = 0xFD2FB528
ZSTD_DICT_MAGIC = 0xEC30A437
ZSTD_BLOCK_MAX  = 131072
ZSTD_WINDOW_MAX = 1 shl 23   ; 8 MiB admitted decoder window

; ------------------------------------------------------------ entry points
; zstd_decompress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap,
;                 r8=out_len_ptr, r9=ctx) -> EAX = ZSTD_*
;   Decodes exactly one frame without a dictionary.  On success stores the
;   produced size, which equals Frame_Content_Size when the frame declares
;   one.  r9 must be zero or a caller-owned ZSTD_CTX_SIZE context; frames
;   with compressed blocks require a context (ZSTD_ERR_ARG otherwise).
;
; zstd_decompress_dict(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap,
;                      r8=out_len_ptr, r9=ctx, [rsp+8]=dict_record)
;   -> EAX = ZSTD_*
;   System V stack argument: the seventh qword at [rsp+8] on entry.  ctx and
;   dict_record are required (ZSTD_ERR_ARG).  The frame's Dictionary_ID must
;   be present and equal ZSTD_DICT_ID (ZSTD_ERR_FMT otherwise).  Matches may
;   reach back into the dictionary content before dst; the dictionary's
;   repeat offsets and Huffman/FSE tables are the frame's initial history.
;   Same decoder as zstd_decompress; only the history source differs.
;
; zstd_dict_load(rdi=dict_record, rsi=dict_bytes, rdx=dict_len) -> EAX
;   Validates an RFC 8878 section 5 formatted dictionary (magic, nonzero
;   Dictionary_ID, Huffman literal table, OF/ML/LL FSE descriptions, three
;   repeat offsets in 1..content_len, content) and builds the decoder and
;   encoder tables inside the caller-owned ZSTD_DICT_SIZE record.  Raw-content
;   dictionaries are ZSTD_ERR_FMT.  dict_bytes is BORROWED: the content stays
;   referenced by ZSTD_DICT_CONTENT and must outlive every use of the record.
;   The loading thread owns the record until the call returns ZSTD_OK; after
;   that the record is read-only and may be shared by any number of
;   concurrent encode/decode jobs without a lock.  A failed load leaves
;   ZSTD_DICT_ID zero and the record unusable (both dictionary entry points
;   return ZSTD_ERR_ARG for it).
;
; zstd_xxh64(rdi=data, rsi=len) -> RAX = XXH64(data, len, 0)
;
; The encoder entry points (zstd_compress, zstd_compress_dict) and their
; work layout are declared in zstd_encode.inc.

; --------------------------------------------- shared entropy table block
; One layout serves the decoder context (mutable, owned by the decoding job)
; and the prepared dictionary (immutable after zstd_dict_load).  A dictionary
; frame starts by copying the dictionary's block into the context.
; FSE decoding entries are packed three bytes each:
;   symbol | nbBits << 6 | newStateBase << 10
; and every table is padded so a dword read of its last entry stays inside.
ZSTD_ENT_HUFF         = 0      ; 2048 x u16: symbol | nbBits << 8
ZSTD_ENT_HUFF_ENTRIES = 2048   ; 1 << 11 maximum table size
ZSTD_ENT_HUFF_MAXBITS = 4096   ; u32
ZSTD_ENT_HUFF_VALID   = 4100   ; u32, nonzero once a table is established
ZSTD_ENT_REP          = 4104   ; 3 x u32 repeat offsets
ZSTD_ENT_LL_TABLE     = 4120   ; 512 x 3 bytes + padding
ZSTD_ENT_ML_TABLE     = 5660   ; 512 x 3 bytes + padding
ZSTD_ENT_OF_TABLE     = 7200   ; 256 x 3 bytes + padding
ZSTD_ENT_SEQ_LOGS     = 7972   ; u8 LL, OF, ML table logs
ZSTD_ENT_SEQ_VALID    = 7976   ; u8 LL, OF, ML table validity
ZSTD_ENT_SIZE         = 7984

; -------------------------------------------------- caller-owned context
; Holds one block's decoded literals, the entropy block and the frame
; history bounds.  Owned by exactly one decoding job at a time.
ZSTD_CTX_LITERALS     = 0
ZSTD_CTX_LITSIZE      = 131072
ZSTD_CTX_ENT          = 131072
ZSTD_CTX_HUFF         = ZSTD_CTX_ENT + ZSTD_ENT_HUFF
ZSTD_CTX_HUFF_ENTRIES = ZSTD_ENT_HUFF_ENTRIES
ZSTD_CTX_HUFF_MAXBITS = ZSTD_CTX_ENT + ZSTD_ENT_HUFF_MAXBITS
ZSTD_CTX_HUFF_VALID   = ZSTD_CTX_ENT + ZSTD_ENT_HUFF_VALID
ZSTD_CTX_REP          = ZSTD_CTX_ENT + ZSTD_ENT_REP
ZSTD_CTX_LL_TABLE     = ZSTD_CTX_ENT + ZSTD_ENT_LL_TABLE
ZSTD_CTX_ML_TABLE     = ZSTD_CTX_ENT + ZSTD_ENT_ML_TABLE
ZSTD_CTX_OF_TABLE     = ZSTD_CTX_ENT + ZSTD_ENT_OF_TABLE
ZSTD_CTX_SEQ_LOGS     = ZSTD_CTX_ENT + ZSTD_ENT_SEQ_LOGS
ZSTD_CTX_SEQ_VALID    = ZSTD_CTX_ENT + ZSTD_ENT_SEQ_VALID
ZSTD_CTX_WINDOW_BASE  = ZSTD_CTX_ENT + ZSTD_ENT_SIZE   ; u64 frame dst base
ZSTD_CTX_DICT_END     = ZSTD_CTX_WINDOW_BASE + 8      ; u64 content end or 0
ZSTD_CTX_DICT_LEN     = ZSTD_CTX_WINDOW_BASE + 16     ; u64 content bytes
; Entropy table sources: the entropy block (ZSTD_ENT layout) currently
; holding each table, either this context's ZSTD_CTX_ENT or a prepared
; dictionary's ZSTD_DICT_ENT.  A dictionary frame borrows the dictionary's
; tables; a block that rebuilds a table writes it into ZSTD_CTX_ENT and
; repoints that table's source (copy-on-first-write without the copy: every
; rebuild writes the whole table).
ZSTD_CTX_HUFF_SRC     = ZSTD_CTX_WINDOW_BASE + 24     ; u64 Huffman table + max bits
ZSTD_CTX_SEQ_SRC      = ZSTD_CTX_WINDOW_BASE + 32     ; 3 x u64: LL, OF, ML
ZSTD_CTX_SIZE         = ZSTD_CTX_WINDOW_BASE + 56

; ------------------------------------------------ FSE encoding table (FCT)
; Built from a normalized distribution (zstd FSE_buildCTable layout).
; Encoding symbol s from state x emits nb = (x + deltaNbBits[s]) >> 16 low
; bits and moves to STATE[(x >> nb) + deltaFindState[s]].
ZSTD_FCT_LOG   = 0      ; u32 table log (0 for an RLE table)
ZSTD_FCT_NSYM  = 4      ; u32 described symbols (max symbol + 1)
ZSTD_FCT_NORM  = 8      ; 64 x i16 normalized counts (-1 = low probability)
ZSTD_FCT_TT    = 136    ; 64 x {i32 deltaFindState, u32 deltaNbBits}
ZSTD_FCT_STATE = 648    ; 512 x u16 next states
ZSTD_FCT_SIZE  = 1680

; --------------------------------------------- Huffman encoding table (HCT)
; Canonical codes in exactly the decoder's table order.
ZSTD_HCT_CODE    = 0     ; 256 x u16 code value
ZSTD_HCT_BITS    = 512   ; 256 x u8 code length, 0 = symbol not codable
ZSTD_HCT_MAXBITS = 768   ; u32
ZSTD_HCT_SIZE    = 784

; ---------------------------------------------- prepared dictionary record
; Caller-owned, ZSTD_DICT_SIZE bytes, 8-byte aligned.  Written only by
; zstd_dict_load; read-only afterwards (see zstd_dict_load above).
ZSTD_DICT_ID          = 0      ; u32 Dictionary_ID, nonzero once loaded
ZSTD_DICT_CONTENT     = 8      ; u64 borrowed content pointer
ZSTD_DICT_CONTENT_LEN = 16     ; u64 content bytes
ZSTD_DICT_ENT         = 32     ; decoder entropy block (incl. repeat offsets)
ZSTD_DICT_HCT         = ZSTD_DICT_ENT + ZSTD_ENT_SIZE
ZSTD_DICT_LL_FCT      = ZSTD_DICT_HCT + ZSTD_HCT_SIZE
ZSTD_DICT_OF_FCT      = ZSTD_DICT_LL_FCT + ZSTD_FCT_SIZE
ZSTD_DICT_ML_FCT      = ZSTD_DICT_OF_FCT + ZSTD_FCT_SIZE
ZSTD_DICT_SIZE        = ZSTD_DICT_ML_FCT + ZSTD_FCT_SIZE

if ZSTD_ENT_OF_TABLE + 256 * 3 + 4 > ZSTD_ENT_SEQ_LOGS
    err 'zstd entropy block overlaps'
end if
if ZSTD_ENT_SIZE mod 8 <> 0 | ZSTD_HCT_SIZE mod 8 <> 0 | ZSTD_FCT_SIZE mod 8 <> 0
    err 'zstd table layouts must stay 8-byte aligned'
end if
if ZSTD_FCT_STATE + 512 * 2 > ZSTD_FCT_SIZE
    err 'zstd FSE encoding table overlaps'
end if

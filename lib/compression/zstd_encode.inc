; zstd_encode.inc - Zstandard encoder entry points and caller-owned work.
; Layouts and status values are shared from zstd.inc.
include 'zstd.inc'

; ------------------------------------------------------------ entry points
; zstd_compress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap,
;               r8=out_len_ptr, r9=work) -> EAX = ZSTD_*
;   Emits one single-segment frame with Frame_Content_Size, no Dictionary_ID
;   and no checksum.  work is caller-owned, ZSTD_CWORK_SIZE bytes, 8-byte
;   aligned, used by one call at a time; it holds no state between calls.
;   src_len <= ZSTD_COMPRESS_SRC_MAX (ZSTD_ERR_ARG otherwise); src may be 0
;   only when src_len is 0.  The whole input is one block: an RLE block when
;   every byte is equal, else the smaller of a compressed block (LZ77
;   sequences plus entropy-coded literals) and a raw block.  The frame never
;   exceeds src_len + ZSTD_CFRAME_OVERHEAD bytes; when it does not fit
;   dst_cap the result is ZSTD_ERR_CAP and *out_len_ptr is 0.
;
; zstd_compress_dict(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap,
;                    r8=out_len_ptr, r9=work, [rsp+8]=dict_record)
;   -> EAX = ZSTD_*
;   Same contract (System V seventh argument at [rsp+8] on entry) with a
;   prepared dictionary (zstd_dict_load; ZSTD_ERR_ARG when 0 or not loaded).
;   The frame carries the 4-byte Dictionary_ID.  The match finder sees the
;   last min(content_len, ZSTD_CWINDOW - src_len) dictionary bytes followed
;   by the input; the dictionary's repeat offsets seed the repeat history and
;   its Huffman/FSE tables are offered as treeless literals / Repeat_Mode
;   sequence tables when they encode the block more cheaply.  The record is
;   only read, so concurrent calls may share it (each with its own work).
;
; Both entry points share one encoder.  Every literal and sequence-table
; mode decision compares exact encoded sizes (in bits) of the candidates.

ZSTD_COMPRESS_SRC_MAX = ZSTD_BLOCK_MAX        ; one 128 KiB block per frame
ZSTD_CFRAME_OVERHEAD  = 16                    ; 4+1+4+4 header, 3 block header
ZSTD_CMINMATCH        = 4
ZSTD_CSEQ_MAX         = ZSTD_COMPRESS_SRC_MAX / ZSTD_CMINMATCH
ZSTD_CWINDOW_LOG      = 17
ZSTD_CWINDOW          = 1 shl ZSTD_CWINDOW_LOG ; dictionary reach + input
ZSTD_CHASH_LOG        = 15                    ; upper bound; scaled to window
ZSTD_CCHAIN_DEPTH     = 24                    ; chain candidates per position

; zs_huf_lengths scratch (package-merge lists):
ZSTD_PM_SYM      = 0          ; u16[256] symbols by (count, symbol)
ZSTD_PM_LW       = 512        ; u32[256] sorted leaf weights
ZSTD_PM_WA       = 1536       ; u32[512] list weights
ZSTD_PM_WB       = 3584       ; u32[512] list weights
ZSTD_PM_FLAGS    = 5632       ; 11 x u8[512] leaf flags per level
ZSTD_HPM_SCRATCH = ZSTD_PM_FLAGS + 11 * 512
; zs_huf_desc scratch:
ZSTD_HDS_FCT       = 0        ; FCT for the weight distribution
ZSTD_HDS_STREAM    = ZSTD_FCT_SIZE          ; 256 bytes
ZSTD_HDS_NC        = ZSTD_HDS_STREAM + 256  ; 64 bytes
ZSTD_HDS_CNT       = ZSTD_HDS_NC + 64       ; u32[16]
ZSTD_HDS_NORM      = ZSTD_HDS_CNT + 64      ; i16[16]
ZSTD_HDS_BW        = ZSTD_HDS_NORM + 32     ; bit writer (24)
ZSTD_HDESC_SCRATCH = ZSTD_HDS_BW + 32


; ---------------------------------------------------------- work layout
; Parse results (read by lib/compression/zstd_dict.asm after zs_enc_parse):
ZSTD_CW_HASH   = 0                                        ; u32 heads
ZSTD_CW_CHAIN  = ZSTD_CW_HASH + 4 shl ZSTD_CHASH_LOG      ; u32 per position
ZSTD_CW_LIT    = ZSTD_CW_CHAIN + 4 shl ZSTD_CWINDOW_LOG   ; literals
ZSTD_CW_SEQ_LL = ZSTD_CW_LIT + ZSTD_COMPRESS_SRC_MAX      ; u32 literal length
ZSTD_CW_SEQ_ML = ZSTD_CW_SEQ_LL + 4 * ZSTD_CSEQ_MAX       ; u32 match length
ZSTD_CW_SEQ_OF = ZSTD_CW_SEQ_ML + 4 * ZSTD_CSEQ_MAX       ; u32 Offset_Value
ZSTD_CW_LLC    = ZSTD_CW_SEQ_OF + 4 * ZSTD_CSEQ_MAX       ; u8 LL codes
ZSTD_CW_OFC    = ZSTD_CW_LLC + ZSTD_CSEQ_MAX              ; u8 OF codes
ZSTD_CW_MLC    = ZSTD_CW_OFC + ZSTD_CSEQ_MAX              ; u8 ML codes
ZSTD_CW_NSEQ   = ZSTD_CW_MLC + ZSTD_CSEQ_MAX              ; u32
ZSTD_CW_NLIT   = ZSTD_CW_NSEQ + 4                         ; u32
; Encoder-private regions:
ZSTD_CW_FCT_PRE = ZSTD_CW_NLIT + 4                        ; 3 FCT: LL, OF, ML
ZSTD_CW_FCT_NEW = ZSTD_CW_FCT_PRE + 3 * ZSTD_FCT_SIZE     ; 3 FCT chosen
ZSTD_CW_FCT_TRY = ZSTD_CW_FCT_NEW + 3 * ZSTD_FCT_SIZE     ; 1 FCT candidate
ZSTD_CW_HCT_NEW = ZSTD_CW_FCT_TRY + ZSTD_FCT_SIZE
ZSTD_CW_LITCNT  = ZSTD_CW_HCT_NEW + ZSTD_HCT_SIZE         ; u32[256]
ZSTD_CW_SEQCNT  = ZSTD_CW_LITCNT + 1024                   ; 3 x u32[64]
ZSTD_CW_NORM    = ZSTD_CW_SEQCNT + 3 * 256                ; i16[64]
ZSTD_CW_HLEN    = ZSTD_CW_NORM + 128                      ; u8[256]
ZSTD_CW_HWEIGHT = ZSTD_CW_HLEN + 256                      ; u8[256]
ZSTD_CW_HDESC   = ZSTD_CW_HWEIGHT + 256                   ; tree description
ZSTD_CW_SDESC   = ZSTD_CW_HDESC + 256                     ; 3 x 128 table desc
ZSTD_CW_TDESC   = ZSTD_CW_SDESC + 3 * 128                 ; candidate desc
ZSTD_CW_S       = ZSTD_CW_TDESC + 128                     ; scalars (256)
ZSTD_CW_PM      = ZSTD_CW_S + 256                         ; zs_huf_lengths
ZSTD_CW_HDS     = ZSTD_CW_PM + ZSTD_HPM_SCRATCH           ; zs_huf_desc
ZSTD_CWORK_SIZE = ZSTD_CW_HDS + ZSTD_HDESC_SCRATCH

if ZSTD_CWORK_SIZE mod 8 <> 0 | ZSTD_CW_S mod 8 <> 0 | ZSTD_CW_FCT_PRE mod 8 <> 0
    err 'zstd encoder work regions must stay 8-byte aligned'
end if
if ZSTD_COMPRESS_SRC_MAX > ZSTD_CWINDOW | ZSTD_CWINDOW > 1 shl 24
    err 'zstd encoder window bound'
end if

; ------------------------------------- internal entry points (zstd_dict.asm)
; zs_enc_parse(rdi=work, rsi=src, rdx=src_len (1..SRC_MAX), rcx=hist_end,
;              r8=hist_len, r9=reps u32[3]) fills LIT/SEQ_*/codes/NSEQ/NLIT.
; zs_fse_normalize(rdi=norm i16[], rsi=counts u32[], edx=nsym, ecx=log,
;                  r8=total) -> EAX 0 / ZSTD_ERR_ARG
; zs_write_ncount(rdi=out, rsi=norm i16[], edx=nsym, ecx=log) -> RAX bytes
; zs_huf_lengths(rdi=len u8[256], rsi=counts u32[256], edx=maxBits,
;                rcx=scratch) -> EAX longest code (0 when < 2 symbols)
; zs_huf_desc(rdi=out, rsi=weights u8[], edx=explicit weights, rcx=scratch)
;   -> RAX description bytes, 0 when the weights are not representable

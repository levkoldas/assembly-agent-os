; zstd_dict.inc - FastCover Zstandard dictionary trainer contract.
include 'zstd_encode.inc'

; zstd_dict_train(rdi=request) -> EAX = ZSTD_*
;   Builds an RFC 8878 section 5 formatted dictionary from related sample
;   records: FastCover content selection followed by entropy statistics
;   gathered with the native encoder.  The result loads with
;   zstd_dict_load and with the reference zstd (-D).  Deterministic for
;   identical requests.  Caller owns the request, samples, output and work;
;   none is retained after the call.
;
;   ZSTD_ERR_ARG: a null pointer, zero ID/count, parameters outside the
;     ranges below, work below ZDT_WORK_BYTES, fewer than 8 sample bytes
;     within the cap, or samples that yield fewer than 8 content bytes or no
;     representable literal table.
;   ZSTD_ERR_CAP: header + content exceed ZDT_OUT_CAP (nothing written).
;
; Request record (caller-owned, ZDT_SIZE bytes):
ZDT_SAMPLES      = 0    ; u64 concatenated sample bytes
ZDT_SIZES        = 8    ; u64 u32[count] sample sizes, in sample order
ZDT_COUNT        = 16   ; u32 sample count (>= 1)
ZDT_DICT_ID      = 20   ; u32 Dictionary_ID (nonzero)
ZDT_OUT          = 24   ; u64 dictionary output
ZDT_OUT_CAP      = 32   ; u64 output capacity
ZDT_WORK         = 40   ; u64 work, 8-byte aligned
ZDT_WORK_CAP     = 48   ; u64 work capacity (>= ZDT_WORK_BYTES)
ZDT_D            = 56   ; u32 d-mer length: 6 or 8
ZDT_K            = 60   ; u32 segment size: d..min(65535, content cap)
ZDT_F            = 64   ; u32 frequency table log: ZDT_F_MIN..ZDT_F_MAX
ZDT_CONTENT_CAP  = 68   ; u32 content bytes: 8..ZDT_CONTENT_MAX, >= k
ZDT_OUT_LEN      = 72   ; u64 result: dictionary bytes written
ZDT_SAMPLES_USED = 80   ; u32 result: leading samples within the byte cap
ZDT_CONTENT_LEN  = 84   ; u32 result: content bytes in the dictionary
ZDT_SIZE         = 88

ZDT_D_DEFAULT       = 8
ZDT_K_DEFAULT       = 1024
ZDT_F_DEFAULT       = 17
ZDT_CONTENT_DEFAULT = 32768
ZDT_F_MIN           = 8
ZDT_F_MAX           = 17
ZDT_CONTENT_MAX     = 65536
ZDT_SAMPLE_BYTES_MAX = 8 shl 20    ; whole samples beyond this are not used
ZDT_STATS_SAMPLE_MAX = ZSTD_COMPRESS_SRC_MAX   ; statistics prefix per sample
ZDT_HEADER_MAX      = 320          ; magic, ID, tables and repeat offsets

; Work layout (ZDT_WORK_BYTES):
ZDT_W_FREQ     = 0                                   ; u32[1 << ZDT_F_MAX]
ZDT_W_SEGF     = ZDT_W_FREQ + 4 shl ZDT_F_MAX        ; u16[1 << ZDT_F_MAX]
ZDT_W_CONTENT  = ZDT_W_SEGF + 2 shl ZDT_F_MAX        ; content assembly
ZDT_W_ENC      = ZDT_W_CONTENT + ZDT_CONTENT_MAX     ; encoder work
ZDT_W_LITCNT   = ZDT_W_ENC + ZSTD_CWORK_SIZE         ; u32[256]
ZDT_W_SEQCNT   = ZDT_W_LITCNT + 1024                 ; u32[64] LL, OF, ML
ZDT_W_NORM     = ZDT_W_SEQCNT + 3 * 256              ; i16[64]
ZDT_W_HLEN     = ZDT_W_NORM + 128                    ; u8[256]
ZDT_W_HWEIGHT  = ZDT_W_HLEN + 256                    ; u8[256]
ZDT_W_HDR      = ZDT_W_HWEIGHT + 256                 ; header staging
ZDT_W_PM       = ZDT_W_HDR + 512
ZDT_W_HDS      = ZDT_W_PM + ZSTD_HPM_SCRATCH
ZDT_WORK_BYTES = ZDT_W_HDS + ZSTD_HDESC_SCRATCH

if ZDT_W_ENC mod 8 <> 0 | ZDT_WORK_BYTES mod 8 <> 0
    err 'zstd_dict work regions must stay 8-byte aligned'
end if
if ZDT_CONTENT_MAX + ZSTD_COMPRESS_SRC_MAX > 1 shl 18
    err 'zstd_dict offset codes must fit the dictionary OF table'
end if

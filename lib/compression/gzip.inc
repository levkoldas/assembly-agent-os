; gzip.inc - one-shot gzip and zlib containers over the shared DEFLATE core.
;
;   gzip_compress(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
;                 r9=workspace)
;   gzip_decompress(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
;                   r9=workspace)
;   zlib_compress(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
;                 r9=workspace)
;   zlib_decompress(...same as gzip_decompress)
;   gzip_decompress_spans(rdi=DEFLATE_SPANS*, rsi=dst, rdx=cap, rcx=&out_len,
;                         r8=workspace)
;   zlib_decompress_spans(...same as gzip_decompress_spans)
;       the same containers over segmented input (iterator contract in
;       deflate.inc); the contiguous forms are single-span iterators.
;       -> eax 0 ok, 1 invalid argument, 2 destination too small,
;          3 malformed container, 4 checksum mismatch
;
; gzip_compress emits FLG=0 with MTIME=0 and OS=255; both compressors write
; the chunked DEFLATE stream of deflate_chunk_at (one segment).  gzip_decompress accepts
; FTEXT, FHCRC, FEXTRA, FNAME and FCOMMENT, rejects reserved flag bits, and
; verifies the header CRC16 when present.  zlib uses a 32 KiB window with no
; preset dictionary (FDICT=0).
;
; The decoder consumes the complete input: trailing bytes are malformed.
; Compressors write nothing before the cap check; on error the caller must
; discard any destination bytes.  Both compress entry points take a
; DEFLATE_ENCODE_WORKSPACE-sized buffer in R9; every decompress entry point
; takes a DEFLATE_DECODE_WORKSPACE-sized buffer (R9 contiguous, R8 spans),
; and bytes of dst past the decoded length (within cap) may be overwritten.

include 'deflate.inc'
include '../base/parts.inc'

; Parallel gzip_compress (lib/base/parts.inc), output byte-identical to
; gzip_compress:
;   gzip_compress_plan(rdi=GZIP_PAR, esi=parts) -> eax 0 | WEB_EINVAL
;   gzip_compress_part(rdi=GZIP_PAR, esi=part, rdx=work) -> eax 0 | WEB_*
;   gzip_compress_merge(rdi=GZIP_PAR) -> eax 0 | WEB_EOVERFLOW
; Caller inputs GZP_SRC..GZP_CAP; the result length is GZP_OUTLEN.  Part
; work is DEFLATE_ENCODE_WORKSPACE bytes; the shared work (PT_SHARED_WORK)
; holds per-chunk metadata and DEFLATE_CHUNK_BOUND-byte chunk slots.
GZP_SRC         = PT_HDR_SIZE + 0
GZP_LEN         = PT_HDR_SIZE + 8
GZP_DST         = PT_HDR_SIZE + 16
GZP_CAP         = PT_HDR_SIZE + 24
GZP_OUTLEN      = PT_HDR_SIZE + 32  ; u64 result
GZP_NCHUNK      = PT_HDR_SIZE + 40  ; u32, set by plan
GZP_SIZE        = PT_HDR_SIZE + 48
GZP_META_LEN    = 0                 ; u64 encoded chunk bytes
GZP_META_CRC    = 8                 ; u32 CRC-32 of the chunk's data
GZP_META_SIZE   = 16

WEB_OK          = 0
WEB_EINVAL      = 1
WEB_EOVERFLOW   = 2
WEB_EFORMAT     = 3
WEB_ECRC        = 4

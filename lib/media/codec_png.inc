; codec_png.inc - PNG decode/encode over the shared zlib/DEFLATE core.
; Public entry points: png_decode, png_encode, their parallel operations
; (lib/base/parts.inc) png_decode_plan/part/merge and
; png_encode_plan/part/merge; codec_self_test with BOOT_DIAGNOSTICS only.
; Include after lib/compression/deflate.inc.

include '../base/parts.inc'
;
; png_decode(src, src_len, dst, dst_cap, info, work, work_cap) writes the
; PNG_INFO record below as soon as the chunk structure (every CRC, IHDR,
; PLTE, tRNS, the segment index, the IDAT run and IEND) has been validated,
; before it checks dst and work.  It returns CODEC_EBUDGET when dst is 0 or
; dst_cap is below PNGI_STRIDE * height, or work is 0 or work_cap is below
; PNGI_WORK, so a caller sizes both buffers from one query call
; (dst = work = 0) and then decodes.
;
; png_encode(src, width, height, stride, dst, dst_cap, &out_len, format,
; work, work_cap) needs work_cap >= PNG_ENCODE_WORK_BASE
; + (row_bytes + 1) * height + row_bytes, row_bytes = width * 3 (format 0,
; RGB888) or width * 4 (format 1, RGBA8888): the DEFLATE encoder workspace,
; the filtered scanlines and one scratch row.  Too little work is
; CODEC_EBUDGET.
PNG_ENCODE_WORK_BASE = DEFLATE_ENCODE_WORKSPACE

; Segment index.  The encoder cuts the filtered image into segments of
; about PNG_SEGMENT_BYTES filtered bytes (whole rows, each segment's first
; row filtered None or Sub) whose zlib-stream pieces decode independently
; (deflate_chunk_at, deflate_decode_segment).  An ancillary, private,
; not-safe-to-copy chunk 'piDX' (PNG spec 5.4 naming: an editor that
; rewrites IDAT must drop it) before IDAT records them: u32 segments S,
; u32 rows per segment R, then S u32 zlib-stream offsets (from the first
; IDAT data byte; the first is 2), all big-endian.  A decoder that finds the
; chunk decodes segments in parallel and rejects an index that does not
; describe the stream (CODEC_EFORMAT); without it the stream decodes as one
; part.
PNG_SEGMENT_BYTES = 524288

; PNG_INFO record
PNGI_WIDTH  = 0     ; u32 image width
PNGI_HEIGHT = 4     ; u32 image height
PNGI_STRIDE = 8     ; u32 output bytes per row (4 * width)
PNGI_FORMAT = 12    ; u32 1: RGBA8888, straight alpha
PNGI_WORK   = 16    ; u64 exact work bytes: DEFLATE_DECODE_WORKSPACE plus
                    ; the shared work of png_decode_plan
PNGI_SIZE   = 24

; PNGD record (PNGD_SIZE bytes, caller-owned): png_decode_plan(rdi=PNGD,
; esi=parts) -> eax status; png_decode_part(rdi, esi=part, rdx=work);
; png_decode_merge(rdi).  Inputs PNGD_SRC..PNGD_INFO; the plan fills the
; PNG_INFO record and the parts header (part work DEFLATE_DECODE_WORKSPACE,
; shared work = PNGI_WORK - DEFLATE_DECODE_WORKSPACE).
PNGD_SRC    = PT_HDR_SIZE + 0
PNGD_LEN    = PT_HDR_SIZE + 8
PNGD_DST    = PT_HDR_SIZE + 16
PNGD_DSTCAP = PT_HDR_SIZE + 24
PNGD_INFO   = PT_HDR_SIZE + 32      ; PNG_INFO*
PNGD_PRIV   = PT_HDR_SIZE + 40      ; decoder state
PNGD_SIZE   = PNGD_PRIV + 456

; PNGE record (PNGE_SIZE bytes, caller-owned): png_encode_plan(rdi=PNGE,
; esi=parts) -> eax status; png_encode_part(rdi, esi=part, rdx=work);
; png_encode_merge(rdi) -> 0 | PARTS_MORE | status.  Inputs PNGE_SRC..
; PNGE_FORMAT; the PNG length is PNGE_OUTLEN.  Two phases: filter row
; bands, then encode chunks; the output equals png_encode's.
PNGE_SRC      = PT_HDR_SIZE + 0
PNGE_STRIDE   = PT_HDR_SIZE + 8
PNGE_DST      = PT_HDR_SIZE + 16
PNGE_DSTCAP   = PT_HDR_SIZE + 24
PNGE_OUTLEN   = PT_HDR_SIZE + 32    ; u64 result
PNGE_WIDTH    = PT_HDR_SIZE + 40    ; u32
PNGE_HEIGHT   = PT_HDR_SIZE + 44    ; u32
PNGE_FORMAT   = PT_HDR_SIZE + 48    ; u32 0 RGB888, 1 RGBA8888
PNGE_PARTS    = PT_HDR_SIZE + 52    ; u32 from here on: set by the plan
PNGE_ROWBYTES = PT_HDR_SIZE + 56
PNGE_FILTSZ   = PT_HDR_SIZE + 64
PNGE_SEGBYTES = PT_HDR_SIZE + 72
PNGE_SEGROWS  = PT_HDR_SIZE + 80    ; u32
PNGE_NSEG     = PT_HDR_SIZE + 84    ; u32
PNGE_NCHUNK   = PT_HDR_SIZE + 88    ; u32
PNGE_CPS      = PT_HDR_SIZE + 92    ; u32 chunks per segment
PNGE_SIZE     = PT_HDR_SIZE + 96

; webp_priv.inc - contracts between the WebP decoder objects
; (lib/media/codec_webp.asm container/composition, lib/media/webp_vp8.asm
; lossy key frames, lib/media/webp_vp8l.asm lossless images).  Not part of
; the public API (codec_webp.inc).

include 'lib/media/codec_webp.inc'

; Work arena: a bump allocator over the caller's work memory, owned by the
; frame being decoded.  Every allocation is rounded up to 64 bytes and
; 64-byte aligned.  The first allocation that does not fit returns 0 and
; records in WA_NEED the bytes the sequence needs so far (offset reached +
; the request); from then on every allocation fails and only adds its
; rounded size to WA_NEED, so a caller that continues in "measure only"
; mode learns the exact size of the whole sequence.
WA_BASE         = 0             ; u64 first byte (64-aligned)
WA_CUR          = 8             ; u64 next free byte
WA_END          = 16            ; u64 one past the last byte
WA_NEED         = 24            ; u64 0, or bytes the sequence needs
WA_SIZE         = 32

; webp_arena_alloc(rdi=ARENA*, rsi=bytes) -> rax ptr (64-aligned) | 0
;   Preserves every register except rax and the flags.
; webp_arena_zero(rdi=ptr, rsi=bytes) - zero fill, preserves all but flags.

; Lossy key frame -> filtered YUV 4:2:0 planes (webp_vp8.asm), decoded as
; a macroblock-row wavefront of chunks (the order rules are in
; webp_vp8.asm's header).
;   webp_vp8_setup(rdi=payload, rsi=bytes, rdx=ARENA*, rcx=VP8_PLANES*)
;       -> eax WEBP_OK | WEBP_E_BITSTREAM | WEBP_E_TRUNCATED | WEBP_E_BUDGET
;       Parses the frame header, allocates the planes, contexts and row
;       slots and fills VP8_PLANES (VP8P_CTX, partitions and macroblock
;       grid included); no macroblock is decoded yet.
;   webp_vp8_chunk(rdi=VP8P_CTX, esi=row, edx=chunk, ecx=chunks per row)
;       -> eax WEBP_OK | WEBP_E_TRUNCATED: one chunk of WEBP_MB_CHUNK
;       macroblocks (the whole row when chunks per row = 1, which the
;       caller uses with one partition).
;   The planes cover whole macroblocks; the visible picture is the top-left
;   width x height.  The arena must hold webp_vp8_work_size(width, height).
;   webp_vp8_work_size(edi=width, esi=height) -> rax bytes
VP8P_Y          = 0             ; u64 luma plane
VP8P_U          = 8             ; u64 Cb plane
VP8P_V          = 16            ; u64 Cr plane
VP8P_YSTRIDE    = 24            ; u32 bytes per luma row
VP8P_UVSTRIDE   = 28            ; u32 bytes per chroma row
VP8P_WIDTH      = 32            ; u32 picture width
VP8P_HEIGHT     = 36            ; u32 picture height
VP8P_CTX        = 40            ; u64 decoder context for webp_vp8_chunk
VP8P_NPARTS     = 48            ; u32 token partitions N (1, 2, 4, 8)
VP8P_MBW        = 52            ; u32 macroblocks across
VP8P_MBH        = 56            ; u32 macroblock rows
VP8P_SIZE       = 64

WEBP_MB_CHUNK   = 8             ; macroblocks per wavefront chunk

; Lossless image stream (webp_vp8l.asm).
;   webp_vp8l_decode(rdi=payload, rsi=bytes, rdx=ARENA*, ecx=width,
;                    r8d=height, r9d=kind) -> eax status, rdx = pixels
;   kind VP8L_KIND_IMAGE: a 'VP8L' chunk payload (signature byte, 14-bit
;   dimensions that must equal width x height, alpha hint, version 0).
;   kind VP8L_KIND_ALPHA: an ALPH lossless payload (the image stream alone,
;   RFC 9649 section 5.2.3 / "Alpha" chunk, compression method 1).
;   pixels: width*height u32 0xAARRGGBB (bytes B, G, R, A) with every
;   inverse transform applied.  Prefix-code tables beyond the arena are
;   measured (WA_NEED) and reported as WEBP_E_BUDGET after the header pass.
;   webp_vp8l_work_size(edi=width, esi=height) -> rax bytes: everything the
;   decode allocates when each coded image uses one prefix-code group.
VP8L_KIND_IMAGE = 0
VP8L_KIND_ALPHA = 1

; codec_gif.inc - GIF87a/GIF89a decoder and animation composer
; (lib/media/codec_gif.asm).
;
; The caller owns every byte: the encoded file (read only, borrowed for the
; lifetime of the decoder), a GIF_DEC_SIZE decoder record, the composed
; canvas and the disposal-3 save buffer.
;
;   gif_info(rdi=src, rsi=len, rdx=GIF_INFO*) -> eax GIF_OK | GIF_E_*
;       Structural pass over the whole stream without LZW decoding:
;       logical screen size, number of images, NETSCAPE2.0/ANIMEXTS1.0 loop
;       count and the sum of the raw Graphic Control delays of the images.
;       Validates the block grammar, every table size, every LZW minimum
;       code size and that each image has a colour table.  O(len).
;
;   gif_begin(rdi=GIF_DEC*, rsi=src, rdx=len, rcx=canvas, r8=stride,
;             r9=saved) -> eax GIF_OK | GIF_E_*
;       Parses the header and global colour table and clears the canvas
;       (width x height pixels, stride bytes per row, stride >= 4 * width)
;       to transparent black.  saved holds 4 * width * height bytes.
;       Calling gif_begin again rewinds to the first frame (a new loop
;       iteration of an animation).
;
;   gif_frame_next(rdi=GIF_DEC*, rsi=GIF_FRAME*) -> eax
;       GIF_OK      the next image is composed on the canvas; *GIF_FRAME
;                   describes it;
;       GIF_END     the trailer was reached; the canvas keeps the last frame;
;       GIF_E_*     the stream is invalid at this frame (the canvas holds
;                   the partial composition and must not be presented).
;       GIF_END and errors are sticky until the next gif_begin.
;
;   gif_rebind(rdi=GIF_DEC*, rsi=canvas)
;       Moves the composition to another canvas of the same geometry that
;       holds the same pixels as the current one (a copy): the next
;       gif_frame_next composes there, so a caller can show one canvas
;       while the following frame is composed on a second one.
;
; Canvas pixels are 8-bit B, G, R, A in memory (u32 0xAARRGGBB), straight
; alpha: opaque palette colours have A = 255, transparent pixels are
; 0x00000000.  Indices beyond the active colour table are opaque black.
;
; Composition (GIF89a sections 20-23), before frame n is drawn the disposal
; of frame n-1 is applied to its rectangle clipped to the logical screen:
;   0 (unspecified), 1 (do not dispose), 4-7 (reserved): no change;
;   2 (restore to background): cleared to transparent black - the
;     background colour index is not used, as in every current browser
;     engine (the canvas has no backdrop of its own);
;   3 (restore to previous): the rectangle saved just before frame n-1 was
;     drawn is copied back.
; Frame pixels outside the logical screen are clipped; pixels equal to the
; Graphic Control transparent index leave the canvas unchanged.  A Graphic
; Control Extension applies to the next graphic rendering block only (a
; Plain Text Extension consumes it; plain text is not rendered).
;
; Delays are reported raw (hundredths of a second, 0 allowed); the player
; applies its minimum frame delay.  The loop count is reported raw from the
; application extension: GIF_LOOP_NONE when absent (play once), 0 = loop
; forever, n = the NETSCAPE repeat count.

GIF_OK          = 0
GIF_END         = 1
GIF_E_FORMAT    = 2             ; bad signature, block, size or table
GIF_E_TRUNCATED = 3             ; the data ends inside a block
GIF_E_LZW       = 4             ; an LZW code not yet defined

GIF_LOOP_NONE   = 0xFFFFFFFF

; GIF_INFO record
GIFI_WIDTH      = 0             ; u32 logical screen width
GIFI_HEIGHT     = 4             ; u32 logical screen height
GIFI_FRAMES     = 8             ; u32 image count (>= 1)
GIFI_LOOP       = 12            ; u32 loop count or GIF_LOOP_NONE
GIFI_DURATION   = 16            ; u64 sum of image delays, 1/100 s
GIFI_SIZE       = 24

; GIF_FRAME record
GIFF_INDEX      = 0             ; u32 image number from 0
GIFF_DELAY      = 4             ; u32 delay in 1/100 s (raw)
GIFF_DISPOSAL   = 8             ; u32 disposal method 0..7 (raw)
GIFF_X          = 12            ; u32 image left (unclipped)
GIFF_Y          = 16            ; u32 image top
GIFF_W          = 20            ; u32 image width
GIFF_H          = 24            ; u32 image height
GIFF_TRANSPARENT = 28           ; u32 transparent index or 0xFFFFFFFF
GIFF_INTERLACED = 32            ; u32 0/1
GIFF_LOOP       = 36            ; u32 loop count seen so far or GIF_LOOP_NONE
GIFF_SIZE       = 40

; GIF_DEC record (caller-owned, opaque to callers apart from its size)
GD_SRC          = 0             ; q
GD_LEN          = 8             ; q
GD_POS          = 16            ; q next unread byte
GD_CANVAS       = 24            ; q
GD_STRIDE       = 32            ; q
GD_SAVED        = 40            ; q
GD_WIDTH        = 48            ; d
GD_HEIGHT       = 52            ; d
GD_FRAME        = 56            ; d next image number
GD_LOOP         = 60            ; d
GD_STATUS       = 64            ; d sticky GIF_END / GIF_E_*, 0 while running
GD_PREV_DISP    = 68            ; d disposal of the previous image
GD_PREV_X       = 72            ; d previous image rectangle clipped to
GD_PREV_Y       = 76            ; d   the screen
GD_PREV_W       = 80            ; d
GD_PREV_H       = 84            ; d
GD_GCE          = 88            ; d 1 while a Graphic Control block is pending
GD_GCE_DELAY    = 92            ; d
GD_GCE_DISP     = 96            ; d
GD_GCE_TRANS    = 100           ; d transparent index or 256
GD_GCT_COUNT    = 104           ; d global table entries, 0 when absent
GD_DURATION     = 112           ; q (gif_info only)
GD_GCT          = 128           ; 256 x u32 0xAARRGGBB
GD_LCT          = 1152          ; 256 x u32
GD_PREFIX       = 2176          ; 4096 x u16 LZW prefix codes
GD_SUFFIX       = 10368         ; 4096 x u8 LZW last bytes
GD_STACK        = 14464         ; 4096 x u8 string expansion
GIF_DEC_SIZE    = 18560

; glyph_cache.inc - runtime-owned outline glyph coverage cache.
; Requires graphics.inc (IMG_SIZE).  Entry points live in glyph_cache.asm.
;
; Entry record (payload of one S3-FIFO slot; the key and the policy state
; live in the cache context).  The A8 coverage mask is an ordinary image
; record so tile workers blend it with image_blend_mask.  GE_X/GE_Y place the
; mask's top-left pixel relative to the glyph origin on the baseline (x
; right, y down, whole pixels).  GE_BYTES = 0 marks an inkless glyph (no
; mask).
GE_MASK        = 0                  ; image record (IMG_SIZE bytes)
GE_PIXELS      = IMG_SIZE + 0       ; qword TLSF mask storage or 0
GE_X           = IMG_SIZE + 8       ; i32 mask left - origin x
GE_Y           = IMG_SIZE + 12      ; i32 mask top - baseline y
GE_BYTES       = IMG_SIZE + 16      ; u32 mask bytes
GE_STATE       = IMG_SIZE + 20      ; u32 GS_*
GE_SIZE        = IMG_SIZE + 32

; GE_STATE: a miss returns its entry GS_PENDING; the mask's pixels exist
; once glyph_cache_raster (any participant, before the frame's tiles) or
; glyph_cache_flush (the coordinator) ran it.  A raster that fails leaves
; GS_FAILED (the frame fails: the renderer sets render_overflow); the next
; glyph_cache_retire_frame turns it into GS_UNUSABLE, a negative entry that
; glyph_cache_get reports as GLYPH_EUNUSABLE (the Cozette fallback).
GS_READY       = 0
GS_PENDING     = 1
GS_FAILED      = 2
GS_UNUSABLE    = 3

; Every glyph the current frame shows is pinned until the next frame, so
; the capacity bounds the distinct {face, glyph, size, xbin} keys on screen.
; The twelve built-in faces hold 11,818 glyphs together (Inter UI subsets
; 4 x 710, IBM Plex Serif 2 x 1,019 + 2 x 1,006, Victor Mono console
; subsets 2 x 1,215 + 2 x 1,249); a notebook screen shows a few hundred
; distinct glyphs in at most a handful of sizes and four bins, far below
; the capacity.  A 30-px glyph mask is about 0.5 KiB (about 20 x 25 px of
; ink box), so the byte budget holds the full capacity at body sizes.
GLYPH_CAPACITY     = 16384          ; live entries
GLYPH_MAX_DIM      = 256            ; mask width/height limit in pixels
GLYPH_BUDGET_BYTES = 8 * 1024 * 1024 ; retained coverage bytes
GLYPH_XBINS        = 4              ; horizontal subpixel bins (1/4 px)
GLYPH_PENDING_MAX  = 2048           ; rasters queued per frame
GLYPH_POOL_LINES   = 131072         ; their outline lines (LINE_SIZE each)

; glyph_cache_get failure reasons (edx when rax = 0)
GLYPH_EUNUSABLE    = 1              ; the face cannot outline this glyph
GLYPH_EEXHAUSTED   = 2              ; every evictable entry is pinned

assert GE_SIZE mod 16 = 0

; graphics.inc - shared native graphics layouts.
;
; Image: an owned allocation with one or more explicit planes.  A plane is a
; borrowed description of bytes inside that allocation.  Views carry a plane
; index and a half-open clip in image coordinates.
;
; All rectangles are signed, half-open [x0,x1) x [y0,y1).  Pixel addressing
; uses 64-bit arithmetic and validates the last byte of a plane.

; Image flags
IMG_FLAG_OPAQUE       = 1
IMG_FLAG_PREMULT      = 2

; Packed formats. Values match the wire formats where one exists.
IMG_FMT_BGRA          = 1
IMG_FMT_BGRX          = 2
IMG_FMT_RGBA          = 67
IMG_FMT_A8            = 100
IMG_FMT_PREMUL16      = 101  ; u16 {B,G,R,A} linear premultiplied, 8 bytes per
                             ; pixel: the composition working format (layers)

; Image record
IMG_FLAGS             = 0    ; u32
IMG_W                 = 4    ; u32
IMG_H                 = 8    ; u32
IMG_FORMAT            = 12   ; u32
IMG_PITCH             = 16   ; u32 bytes per row of plane 0
IMG_PLANE_COUNT       = 20   ; u32
IMG_PLANES            = 24   ; qword pointer to Plane[] (borrowed)
IMG_ALLOC_BASE        = 32   ; qword
IMG_ALLOC_BYTES       = 40   ; qword
IMG_REVISION          = 48   ; u32
IMG_EMBED_PLANE       = 64   ; embedded single-plane storage
IMG_SIZE              = 96

; Plane record
PLN_BASE              = 0    ; qword CPU address
PLN_BYTES             = 8    ; qword accessible bytes
PLN_PITCH             = 16   ; u32
PLN_W                 = 20   ; u32
PLN_H                 = 24   ; u32
PLN_OFFSET            = 28   ; u32 offset inside allocation
PLN_SIZE              = 32

; SurfaceView record
SV_IMAGE              = 0    ; qword
SV_PLANE              = 8    ; u32
SV_X0                 = 12   ; u32 clip, half-open
SV_Y0                 = 16   ; u32
SV_X1                 = 20   ; u32
SV_Y1                 = 24   ; u32
SV_SIZE               = 32

; Path segments (PATHREC): an array of PSEG_SIZE records, f32 device-space
; points.  MOVE/LINE use point 1; QUAD: control point 1, end point 2; CUBIC:
; control points 1 and 2, end point 3; CLOSE has no points.  The PATHREC
; header names the array.  Fills close every subpath implicitly.
PSEG_MOVE             = 0
PSEG_LINE             = 1
PSEG_QUAD             = 2
PSEG_CUBIC            = 3
PSEG_CLOSE            = 4
PSEG_VERB             = 0    ; u32 PSEG_*
PSEG_X1               = 8    ; f32
PSEG_Y1               = 12
PSEG_X2               = 16
PSEG_Y2               = 20
PSEG_X3               = 24
PSEG_Y3               = 28
PSEG_SIZE             = 32
PATHREC_SEGS          = 0    ; qword PSEG array
PATHREC_COUNT         = 8    ; u32 records
PATHREC_SIZE          = 16

; Line array consumed by strip_build: f32 x0, y0, x1, y1 per line.
LINE_X0               = 0
LINE_Y0               = 4
LINE_X1               = 8
LINE_Y1               = 12
LINE_SIZE             = 16

PATH_RULE_NONZERO     = 0
PATH_RULE_EVENODD     = 1

; Stroke style (stroke_expand, paint_stroke; lib/graphics/stroke.inc).
STK_WIDTH             = 0    ; f32 stroke width
STK_JOIN              = 4    ; u32 STROKE_JOIN_*
STK_CAP               = 8    ; u32 STROKE_CAP_*
STK_MITER             = 12   ; f32 miter limit (miter length / width)
STK_TOLERANCE         = 16   ; f32 max outline error in path units
STK_DASH_COUNT        = 20   ; u32 entries at STK_DASH, 0 = solid
STK_DASH_OFFSET       = 24   ; f32 dash phase
STK_DASH              = 32   ; qword f32 dash lengths (on, off, ...)
STK_SIZE              = 40
STROKE_JOIN_MITER     = 0
STROKE_JOIN_ROUND     = 1
STROKE_JOIN_BEVEL     = 2
STROKE_CAP_BUTT       = 0
STROKE_CAP_ROUND      = 1
STROKE_CAP_SQUARE     = 2

; Stroke output (stroke_expand): caller-owned LINE_SIZE line array.
STW_LINES             = 0    ; qword line array
STW_CAPACITY          = 8    ; u32 lines
STW_COUNT             = 12   ; u32 lines written (out)
STW_SIZE              = 16
STROKE_E_BUDGET       = 1
STROKE_E_INVALID      = 2

; path_flatten results (eax; edx = lines written)
PATH_E_BUDGET         = 1    ; output line array too small
PATH_E_MALFORMED      = 2    ; unknown verb or a segment before any MOVE

; Sparse-strip rasterizer work (lib/graphics/path.asm).  The caller owns the
; record and one byte buffer (strip_work_init); strip_build carves every
; array from it in order and returns STRIP_E_BUDGET when it is too small.
; Tiles are 4x4 pixels on the absolute grid; strips are runs of adjacent
; tiles in one 4-row band with u8 alpha stored row-major (4 rows of STRIP_W
; bytes at STRIP_ALPHA); STRIP_FILL_X1 ends the solid run after the strip.
; SW_ROWS[r] is the first strip whose band starts at or below SW_ROW_Y0 +
; r * STRIP_ROW_PX, for r = 0..SW_ROW_COUNT.
STRIP_TILE_PX         = 4
STRIP_ROW_PX          = 32
STRIP_ROW_SHIFT       = 5
STRIP_MAX_DIM         = 65535 * STRIP_TILE_PX  ; clip width/height limit
STRIP_E_BUDGET        = 1
STRIP_E_INVALID       = 2    ; fill rule, clip size or STRIP_WORK record

TILE_KEY              = 0    ; u32 band << 16 | column (clip-relative)
TILE_INFO             = 4    ; u32 line | first-in-band << 28 | winding << 29
TILE_SIZE             = 8
TILE_LINE_MASK        = 0x0FFFFFFF
TILE_FIRST            = 1 shl 28

STRIP_X               = 0    ; i32 left pixel
STRIP_Y               = 4    ; i32 band top pixel
STRIP_W               = 8    ; u32 pixels, a multiple of 4
STRIP_ALPHA           = 12   ; u32 byte offset of the 4 x W alpha block
STRIP_FILL_X1         = 16   ; i32 end of the solid run after the strip
STRIP_SIZE            = 20

SW_BUF                = 0    ; qword caller byte buffer
SW_CAP                = 8    ; qword its size
SW_USED               = 16   ; qword bytes carved by the last build
SW_LINES              = 24   ; qword clipped lines (LINE_SIZE)
SW_TILES              = 32   ; qword sorted tiles (TILE_SIZE)
SW_STRIPS             = 40   ; qword strips (STRIP_SIZE)
SW_ROWS               = 48   ; qword u32 first strip per 32-pixel row
SW_ALPHA              = 56   ; qword u8 alpha
SW_ACC                = 64   ; qword f32 area accumulator, 4 rows
SW_LINE_COUNT         = 72   ; u32
SW_TILE_COUNT         = 76   ; u32
SW_STRIP_COUNT        = 80   ; u32
SW_ROW_COUNT          = 84   ; u32
SW_RULE               = 88   ; u32 PATH_RULE_*
SW_ROW_Y0             = 92   ; i32 top of row 0
SW_CX0                = 96   ; i32 build clip, half-open
SW_CY0                = 100
SW_CX1                = 104
SW_CY1                = 108
SW_BX0                = 112  ; i32 covered bounds inside the clip, half-open
SW_BY0                = 116  ; (empty: BX0 >= BX1)
SW_BX1                = 120
SW_BY1                = 124
SW_SIZE               = 128

; Clip entry (paint_push_clip array): one path of a clip union.  The clip
; coverage is 1 - prod(1 - a_i) over the entries' u8 coverages a_i (the
; source-over union of their masks), rounded per entry.
CE_PATH               = 0    ; qword PATHREC
CE_XFORM              = 8    ; qword f32[6] transform or 0
CE_RULE               = 16   ; u32 PATH_RULE_*
CE_SIZE               = 24

; Paint item (ordered display list)
PT_KIND               = 0    ; u32
PT_FLAGS              = 4    ; u32
PT_X                  = 8    ; i32
PT_Y                  = 12   ; i32
PT_W                  = 16   ; i32
PT_H                  = 20   ; i32
PT_COLOR              = 24   ; u32 straight ARGB for blend, BGRX for fill
PT_DATA               = 32   ; qword
PT_AUX                = 40   ; qword
PT_CX0                = 48   ; i32 clip when PT_FLAG_CLIP
PT_CY0                = 52   ; i32
PT_CX1                = 56   ; i32
PT_CY1                = 60   ; i32
PT_SIZE               = 64

PT_FLAG_CLIP          = 1

PT_RECT               = 1
PT_BLEND              = 2
PT_IMAGE              = 5    ; DATA = source image, AUX = source rect
PT_FILL               = 8    ; DATA = frame-arena scene path (strips + BS paint)
PT_PUSH_CLIP          = 9    ; DATA = frame-arena scene path (clip coverage)
PT_POP_CLIP           = 10
PT_PUSH_LAYER         = 11   ; COLOR alpha = layer opacity
PT_POP_LAYER          = 12
PT_GLYPH_RUN          = 13   ; DATA = frame-arena glyph run, COLOR = straight ARGB

; Text roles (runtime/render.asm).  Each role is one built-in face at one
; size; paint_utf8_label takes the role.
TEXT_ROLE_SANS        = 0    ; Inter: UI labels
TEXT_ROLE_SERIF       = 1    ; IBM Plex Serif: document prose rows
TEXT_ROLE_MONO        = 2    ; Victor Mono: monospace labels
TEXT_ROLES            = 3
; Cozette fallback strike metrics in pixels (PARA_IN_BITMAP_* of every
; paragraph: the cell advance, ascent and descent of the 6x13 strike).
COZETTE_ADVANCE       = 6
COZETTE_ASCENT        = 10
COZETTE_DESCENT       = 3

; Transformed image draw (paint_image_ex).  ID_XFORM maps source texel space
; of plane 0 (texel i covers [i, i + 1)) to device pixels; the source rect is
; drawn as the filled quad it maps to, sampled through an IMAGE_PATTERN paint
; (pad extend: the quad's anti-aliased edges bound the image).
ID_IMAGE              = 0    ; qword Image (A8, BGRX, BGRA or RGBA)
ID_XFORM              = 8    ; f32 {a, b, c, d, e, f}
ID_SRC_X0             = 32   ; u32 source rect, half-open texels
ID_SRC_Y0             = 36
ID_SRC_X1             = 40
ID_SRC_Y1             = 44
ID_FILTER             = 48   ; u32 PAINT_FILTER_*
ID_OPACITY            = 52   ; u32 0..255
ID_SIZE               = 56

; Image blit request (packed RGB/A8 sources; half-open rectangles)
BL_DST                = 0    ; qword destination image
BL_SRC                = 8    ; qword source image
BL_DX                 = 16   ; i32 destination x
BL_DY                 = 20   ; i32 destination y
BL_DW                 = 24   ; u32 destination width
BL_DH                 = 28   ; u32 destination height
BL_SX0                = 32   ; u32 source x0
BL_SY0                = 36   ; u32 source y0
BL_SX1                = 40   ; u32 source x1
BL_SY1                = 44   ; u32 source y1
BL_CX0                = 48   ; i32 clip x0
BL_CY0                = 52   ; i32 clip y0
BL_CX1                = 56   ; i32 clip x1
BL_CY1                = 60   ; i32 clip y1
BL_SIZE               = 64

; Blend span source (image_blend_span).  Kinds SOLID, A8, PREMUL: DATA points
; at the source value for the span's first destination pixel; values advance
; one per pixel; X, Y and COVER are ignored.  Paint kinds 4..7: DATA points at a
; GRADIENT (4..6) or IMAGE_PATTERN (7) record; X, Y is the device pixel of the
; span's first pixel (sampled at its centre x + 0.5, y + 0.5); COVER is an
; optional u8 coverage row (255 = full, one byte per pixel, 0 = full
; coverage); the alpha byte of COLOR (bits 24..31) is the paint opacity.
BS_KIND               = 0    ; u32 BLEND_SRC_*
BS_COLOR              = 4    ; u32 straight ARGB (SOLID, A8); opacity << 24 (4..7)
BS_DATA               = 8    ; qword per-pixel row / paint record (unused for SOLID)
BS_X                  = 16   ; i32 device x of the first pixel (4..7)
BS_Y                  = 20   ; i32 device y (4..7)
BS_COVER              = 24   ; qword u8 coverage row or 0 (4..7)
BS_SIZE               = 32

BLEND_SRC_SOLID       = 0    ; one color for every pixel
BLEND_SRC_A8          = 1    ; u8 coverage per pixel, 255 = full
BLEND_SRC_PREMUL      = 3    ; u16 {B,G,R,A} linear premultiplied per pixel (2 unassigned)
BLEND_SRC_LINEAR      = 4    ; GRADIENT, GR_GEOM = x0, y0, x1, y1
BLEND_SRC_RADIAL      = 5    ; GRADIENT, two-point conical: GR_GEOM = x0, y0, r0, x1, y1, r1
BLEND_SRC_SWEEP       = 6    ; GRADIENT, GR_GEOM = cx, cy, start turn, end turn
BLEND_SRC_IMAGE       = 7    ; IMAGE_PATTERN

; Paint extend modes (gradient parameter t, image texel coordinates).
PAINT_EXTEND_PAD      = 0
PAINT_EXTEND_REPEAT   = 1
PAINT_EXTEND_REFLECT  = 2
PAINT_EXTEND_NONE     = 3    ; images only: outside texels are transparent

; Image pattern filters.
PAINT_FILTER_NEAREST  = 0
PAINT_FILTER_BILINEAR = 1
PAINT_FILTER_AREA     = 2

; gradient_build colour interpolation space (SVG color-interpolation).
GRADIENT_SRGB         = 0
GRADIENT_LINEAR       = 1
GRADIENT_E_INVALID    = 1    ; gradient_build: no stops, bad space or NaN offset

; Gradient record.  GR_LUT is filled by gradient_build: entry i is the colour
; at t = i / 255 as linear premultiplied UNORM16 {B,G,R,A}; entry 256
; repeats entry 255 so the span lerp may read entry i + 1 unconditionally.
; GR_INV maps device pixel space to gradient space: u = a*x + c*y + e,
; v = b*x + d*y + f with GR_INV = f32 {a, b, c, d, e, f}.  The caller fills
; GR_INV, GR_EXTEND (PAD, REPEAT or REFLECT) and GR_GEOM (f32, per kind).
GRADIENT_LUT_ENTRIES  = 257
GR_LUT                = 0
GR_INV                = GR_LUT + GRADIENT_LUT_ENTRIES * 8
GR_EXTEND             = GR_INV + 24
GR_GEOM               = GR_EXTEND + 8
GR_SIZE               = GR_GEOM + 24

; Image pattern record.  IP_INV maps device pixel space to texel space of
; IP_IMAGE plane 0 (texel i covers [i, i + 1)); same layout as GR_INV.
IP_IMAGE              = 0    ; qword Image*
IP_INV                = 8    ; f32[6]
IP_FILTER             = 32   ; u32 PAINT_FILTER_*
IP_EXTEND             = 36   ; u32 PAINT_EXTEND_*
IP_SIZE               = 40

; Damage bitmap helpers
GFX_TILE              = 32
if defined GFX_TILE_OVERRIDE
GFX_TILE              = GFX_TILE_OVERRIDE
end if
GFX_TILE_SHIFT        = 5
if defined GFX_TILE_SHIFT_OVERRIDE
GFX_TILE_SHIFT        = GFX_TILE_SHIFT_OVERRIDE
end if

; Assembly-time contract checks for every native record used across modules.
assert IMG_SIZE = 96
assert PLN_SIZE = 32
assert SV_SIZE = 32
assert PSEG_Y3 + 4 = PSEG_SIZE
assert PATHREC_COUNT + 4 <= PATHREC_SIZE
assert LINE_Y1 + 4 = LINE_SIZE
assert STRIP_FILL_X1 + 4 = STRIP_SIZE
assert SW_BY1 + 4 = SW_SIZE
assert STRIP_ROW_PX = 1 shl STRIP_ROW_SHIFT & STRIP_ROW_PX mod STRIP_TILE_PX = 0
assert IMG_PLANES + 8 <= IMG_SIZE
assert IMG_EMBED_PLANE >= IMG_REVISION + 4
assert IMG_EMBED_PLANE + PLN_SIZE <= IMG_SIZE
assert SV_Y1 + 4 <= SV_SIZE
assert PT_AUX + 8 <= PT_SIZE
assert PT_SIZE = 64
assert PT_CY1 + 4 = PT_SIZE
assert BL_SIZE = 64
assert BL_CY1 + 4 = BL_SIZE
assert BS_COVER + 8 = BS_SIZE & BS_DATA = 8
assert GR_SIZE = 2112 & GR_INV mod 8 = 0 & GR_GEOM mod 8 = 0
assert IP_EXTEND + 4 = IP_SIZE
assert ID_OPACITY + 4 = ID_SIZE

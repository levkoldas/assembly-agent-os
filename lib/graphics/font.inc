; font.inc - OpenType face record and caller-owned outline work record.
;
; The outline reader keeps no mutable module state.  A face record (font_init
; output) is written once, then read-only except for the variation instance,
; which font_set_variation rewrites; the face's owner serializes that call
; against every reader of the face.  Every packing buffer, recursion cursor,
; interpreter stack and error slot lives in a FONT_WORK record owned by the
; caller and initialised once with font_work_init(work, bytes).  Independent
; work records may outline or flatten the same face concurrently.

; ---------------------------------------------------------------- face ----
; The face borrows the font bytes, which must stay live and unmodified while
; any consumer still holds the face.  Every table reference is a full 64-bit
; address into those bytes, bounds-checked against FONT_SIZE by font_init.
FONT_DATA         = 0    ; qword font bytes
FONT_SIZE         = 8    ; qword byte count
FONT_CMAP         = 16   ; qword selected cmap subtable (format 4 or 12)
FONT_CMAP_END     = 24   ; qword end of that subtable
FONT_HEAD         = 32   ; qword
FONT_MAXP         = 40   ; qword
FONT_HHEA         = 48   ; qword
FONT_HMTX         = 56   ; qword
FONT_LOCA         = 64   ; qword (glyf faces)
FONT_LOCA_END     = 72   ; qword
FONT_GLYF         = 80   ; qword (glyf faces)
FONT_GLYF_END     = 88   ; qword
FONT_UPEM         = 96   ; u16 units per em
FONT_NGLYPHS      = 98   ; u16 maxp.numGlyphs
FONT_LONGLOCA     = 100  ; u8 head.indexToLocFormat
FONT_OUTLINE      = 101  ; u8 FONT_OUTLINE_* below
FONT_NHMETR       = 102  ; u16 hhea.numberOfHMetrics (1..numGlyphs)
FONT_NTABLES      = 104  ; u16 validated table-directory entries
FONT_CMAP_FORMAT  = 106  ; u16 4 or 12
FONT_NAXES        = 108  ; u16 fvar axisCount (0 without fvar), <= FONT_MAX_AXES
FONT_VARIED       = 110  ; u8 nonzero iff some normalized coordinate != 0
FONT_HAS_GVAR     = 111  ; u8 glyf face carries gvar (non-default instances rejected)
FONT_HMTX_END     = 112  ; qword end of hmtx
FONT_FVAR         = 120  ; qword fvar or 0
FONT_AVAR         = 128  ; qword avar or 0
FONT_AVAR_END     = 136  ; qword
FONT_HVAR         = 144  ; qword HVAR or 0
FONT_HVAR_END     = 152  ; qword
FONT_CFF          = 160  ; qword CFF or CFF2 table
FONT_CFF_END      = 168  ; qword
FONT_CFF_CHARSTRINGS = 176 ; qword CharStrings INDEX
FONT_CFF_GSUBRS   = 184  ; qword global Subrs INDEX
FONT_CFF_LSUBRS   = 192  ; qword local Subrs INDEX of the single Private DICT, or 0
FONT_CFF_FDARRAY  = 200  ; qword FDArray INDEX (CID CFF, CFF2) or 0
FONT_CFF_FDSELECT = 208  ; qword FDSelect or 0
FONT_CFF_CHARSET  = 216  ; qword charset address; 0/1/2 = predefined charset id
FONT_CFF_VSTORE   = 224  ; qword CFF2 ItemVariationStore or 0
FONT_CFF_VSTORE_END = 232 ; qword
FONT_FVAR_END     = 240  ; qword
FONT_CFF_VSINDEX  = 248  ; u16 default vsindex of the single Private DICT
FONT_COORDS       = 256  ; FONT_MAX_AXES x i16 normalized F2.14 (fvar order, after avar)
FONT_MAX_AXES     = 16
FONT_RECSIZE      = FONT_COORDS + FONT_MAX_AXES * 2

FONT_OUTLINE_GLYF = 1
FONT_OUTLINE_CFF  = 2
FONT_OUTLINE_CFF2 = 3

; Error codes returned by font_init / font_set_variation and stored in
; FONT_WORK_ERROR by the outline entry points.
FONT_ERR_MALFORMED   = 1   ; truncated or inconsistent table data
FONT_ERR_UNSUPPORTED = 2   ; valid but outside the implemented format set
FONT_ERR_GID         = 3   ; glyph id out of range
FONT_ERR_BUDGET      = 4   ; point/segment/contour/component budget exhausted
FONT_ERR_CYCLE       = 5   ; composite references an ancestor
FONT_ERR_DEPTH       = 6   ; composite or subroutine nesting too deep
FONT_ERR_STACK       = 7   ; charstring argument stack overflow/underflow
FONT_ERR_OPS         = 8   ; charstring operation budget exhausted
FONT_ERR_ARG         = 9   ; caller argument invalid (scale, count)

; ---------------------------------------------------------------- budgets --
FT_MAX_RAW        = 4096   ; TrueType points of one glyph incl. components
FT_MAX_RAW_ENDS   = 1024   ; TrueType contours of one glyph
FT_MAX_COMPONENTS = 1024   ; composite component records per glyph
FT_DEPTH          = 8      ; composite nesting
FT_SEEN_BYTES     = 8192   ; one bit per glyph id on the active composite path
FT_MAX_SEGS       = 4096   ; outline segments
FT_MAX_POINTS     = 16384  ; flattened polyline points
FT_MAX_END        = 1024   ; flattened contours
FT_CURVE_POINTS   = 1024   ; samples of one flattened curve
FT_CFF_STACK      = 513    ; CFF2 argument stack (CFF: 48)
FT_CFF_DEPTH      = 10     ; subroutine nesting
FT_CFF_MAX_OPS    = 65536  ; operators + operands per glyph
FT_MAX_REGIONS    = 64     ; CFF2 regions referenced by one vsindex

; Outline segment: kind and up to three 16.16 font-unit points, y up.
FONT_SEG_MOVE  = 1    ; P1 = contour start
FONT_SEG_LINE  = 2    ; P1 = end
FONT_SEG_QUAD  = 3    ; P1 = control, P2 = end
FONT_SEG_CUBIC = 4    ; P1, P2 = controls, P3 = end
FONT_SEG_CLOSE = 5    ; closes the contour (preceded by a line back when needed)
FONT_SEG_KIND  = 0    ; u32
FONT_SEG_X1    = 4    ; i32 16.16
FONT_SEG_Y1    = 8
FONT_SEG_X2    = 12
FONT_SEG_Y2    = 16
FONT_SEG_X3    = 20
FONT_SEG_Y3    = 24
FONT_SEG_SIZE  = 32

; ----------------------------------------------------------- work record --
FONT_WORK_SCALE         = 0    ; u32 16.16 pixels per font unit (flatten)
FONT_WORK_POINT_COUNT   = 4    ; u32 flattened points
FONT_WORK_CONTOUR_COUNT = 8    ; u32 flattened contours
FONT_WORK_ERROR         = 12   ; u32 first FONT_ERR_* of the last call
FONT_WORK_SEG_COUNT     = 16   ; u32 outline segments
FONT_WORK_DEPTH         = 20   ; u32 composite / subroutine depth
FONT_WORK_OPS           = 24   ; u32 charstring operations used
FONT_WORK_STEMS         = 28   ; u32 charstring stem hints seen
FONT_WORK_CURX          = 32   ; i32 16.16 draw-session current point
FONT_WORK_CURY          = 36
FONT_WORK_STARTX        = 40   ; i32 16.16 open contour start
FONT_WORK_STARTY        = 44
FONT_WORK_OPEN          = 48   ; u32 contour open
FONT_WORK_COMPONENTS    = 52   ; u32 composite components used
FONT_WORK_FACE          = 56   ; qword face of the current call
FONT_WORK_RAW_COUNT     = 64   ; u32 TrueType points gathered
FONT_WORK_RAW_CONTOURS  = 68   ; u32 TrueType contours gathered
FONT_WORK_SP            = 72   ; u32 charstring stack depth
FONT_WORK_WIDTH_DONE    = 76   ; u32 width argument resolved
FONT_WORK_VSINDEX       = 80   ; u32 CFF2 active vsindex
FONT_WORK_NREGIONS      = 84   ; u32 regions of that vsindex
FONT_WORK_GSUBRS        = 88   ; qword global Subrs INDEX
FONT_WORK_LSUBRS        = 96   ; qword local Subrs INDEX or 0
FONT_WORK_GBIAS         = 104  ; u32
FONT_WORK_LBIAS         = 108  ; u32
FONT_WORK_GCOUNT        = 112  ; u32
FONT_WORK_LCOUNT        = 116  ; u32
FONT_WORK_PENX          = 120  ; i64 16.16 charstring pen
FONT_WORK_PENY          = 128
FONT_WORK_OFFX          = 136  ; i32 16.16 seac accent offset
FONT_WORK_OFFY          = 140
FONT_WORK_IN_SEAC       = 144  ; u32
FONT_WORK_STACK_LIMIT   = 148  ; u32 48 or 513
FONT_WORK_PHX           = 152  ; i32 16.16 left phantom point of the last loaded glyf glyph
FONT_WORK_PHY           = 156
FONT_WORK_SCALARS       = 160  ; FT_MAX_REGIONS doubles (single-precision values)
FONT_WORK_STACK         = FONT_WORK_SCALARS + FT_MAX_REGIONS * 8   ; i64 16.16
FONT_WORK_RAW_X         = FONT_WORK_STACK + FT_CFF_STACK * 8       ; i32 16.16
FONT_WORK_RAW_Y         = FONT_WORK_RAW_X + FT_MAX_RAW * 4
FONT_WORK_RAW_ENDS      = FONT_WORK_RAW_Y + FT_MAX_RAW * 4         ; u32 inclusive
FONT_WORK_RAW_FLAGS     = FONT_WORK_RAW_ENDS + FT_MAX_RAW_ENDS * 4 ; u8, bit 0 on-curve
FONT_WORK_SEEN          = FONT_WORK_RAW_FLAGS + FT_MAX_RAW
; Outline produced by font_outline_work.
FONT_WORK_SEGS          = FONT_WORK_SEEN + FT_SEEN_BYTES
; Flattened output of font_flatten_work: signed 24.8 pixels, x right, y up,
; origin at the glyph origin; CONTOUR_ENDS holds exclusive point counts.
FONT_WORK_POINTS_X      = FONT_WORK_SEGS + FT_MAX_SEGS * FONT_SEG_SIZE
FONT_WORK_POINTS_Y      = FONT_WORK_POINTS_X + FT_MAX_POINTS * 4
FONT_WORK_CONTOUR_ENDS  = FONT_WORK_POINTS_Y + FT_MAX_POINTS * 4
FONT_WORK_CURVE_PTS     = FONT_WORK_CONTOUR_ENDS + FT_MAX_END * 4
FONT_WORK_SIZE          = FONT_WORK_CURVE_PTS + FT_CURVE_POINTS * 8

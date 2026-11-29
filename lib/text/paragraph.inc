; paragraph.inc - public contract of the paragraph layout engine
; (lib/text/paragraph.asm): styled UTF-8 -> positioned glyph lines plus a
; visual-order caret map.  Pure library; every byte of mutable state lives in
; caller-owned records.
;
; para_layout(rdi=PARA_IN, rsi=work, rdx=work bytes) -> eax PARA_OK or
;   PARA_E_BUDGET (work smaller than para_work_bytes(len), glyph growth past
;   the work's glyph capacity, or the LAYOUT buffer smaller than needed),
;   PARA_E_SHAPE (shape_item rejected a run as malformed font data or over
;   its operation budget), PARA_E_ARG (invalid PARA_IN).  work must be
;   16-byte aligned and exclusively owned for the call; it is scratch only and
;   may be reused once the call returns.  The face records and font bytes are
;   read-only borrowed.  On success the LAYOUT buffer holds a self-contained,
;   position-independent LAYOUT (all internal references are byte offsets
;   from its base, so it may be copied or moved as LAYOUT_BYTES bytes).  On
;   error the LAYOUT buffer contents are unspecified.
; para_work_bytes(rdi=len bytes) -> rax scratch bytes para_layout needs.
; para_layout_bytes(rdi=len bytes, rsi=run count) -> rax LAYOUT bytes that
;   always suffice for that input (glyph growth past 2 glyphs per scalar plus
;   256 fails with PARA_E_BUDGET in the work record first).
; para_hit(rdi=LAYOUT, esi=x 26.6, edx=y 26.6) -> eax byte offset, edx
;   affinity (PARA_DOWNSTREAM / PARA_UPSTREAM).
; para_caret(rdi=LAYOUT, esi=byte offset, edx=affinity) -> eax x 26.6,
;   edx line index.
; para_fallback(rdi=FACE_SLOTS face table, esi=FACE_ID, edx=scalar) -> eax
;   the first FACE_ID of the chain own face -> the other two families' faces
;   of the same style in SANS, SERIF, MONO order whose face is present and
;   maps the scalar, else FACE_COZETTE (also for FACE_ID >= FACE_SLOTS).
;
; Coordinates: layout space, origin at the top-left of the first line, y
; down, 26.6 fixed-point pixels.  Text sizes are 16.16 pixels per em.

; ---- face ids: FACE_ID = family * 4 + style --------------------------------
FACE_FAMILY_SANS        = 0
FACE_FAMILY_SERIF       = 1
FACE_FAMILY_MONO        = 2
FACE_STYLE_REGULAR      = 0
FACE_STYLE_BOLD         = 1
FACE_STYLE_ITALIC       = 2
FACE_STYLE_BOLD_ITALIC  = 3
FACE_SLOTS              = 12      ; PARA_IN_FACES entries (FONT record or 0)
FACE_COZETTE            = 255     ; bitmap fallback strike (glyph id = scalar)

; ---- style run (caller array, sorted by end; last end == text length) -----
PARA_RUN_END            = 0       ; u32 exclusive byte end
PARA_RUN_FACE           = 4       ; u8 FACE_ID 0..11 (3 bytes padding)
PARA_RUN_SIZE_PX        = 8       ; u32 16.16 pixels per em, > 0
PARA_RUN_ARGB           = 12      ; u32 straight sRGB ARGB
PARA_RUN_FLAGS          = 16      ; u32 PARA_STYLE_*
PARA_RUN_BYTES          = 20
PARA_MAX_RUNS           = 65535

PARA_STYLE_UNDERLINE    = 1
PARA_STYLE_STRIKE       = 2
PARA_STYLE_LINK         = 4
PARA_STYLE_CODE         = 8

; ---- input record ----------------------------------------------------------
PARA_IN_TEXT            = 0       ; qword UTF-8 (ill-formed subparts -> U+FFFD)
PARA_IN_LEN             = 8       ; u32 bytes
PARA_IN_NRUNS           = 12      ; u32 1..PARA_MAX_RUNS
PARA_IN_RUNS            = 16      ; qword PARA_RUN array
PARA_IN_FACES           = 24      ; qword FACE_SLOTS x qword FONT record or 0
PARA_IN_WIDTH           = 32      ; i32 26.6 line width, > 0
PARA_IN_ALIGN           = 36      ; u32 PARA_ALIGN_*
PARA_IN_DIR             = 40      ; u32 PARA_DIR_* (base direction, UAX #9 P2/P3)
PARA_IN_BITMAP_ADVANCE  = 44      ; u32 26.6 Cozette cell advance
PARA_IN_BITMAP_ASCENT   = 48      ; u32 26.6 Cozette ascent
PARA_IN_BITMAP_DESCENT  = 52      ; u32 26.6 Cozette descent
PARA_IN_LAYOUT          = 56      ; qword LAYOUT output buffer
PARA_IN_LAYOUT_CAP      = 64      ; u32 LAYOUT buffer bytes
PARA_IN_BYTES           = 72
PARA_MAX_LEN            = 0x1000000 ; 16 MiB of text per paragraph

PARA_ALIGN_LEFT         = 0
PARA_ALIGN_CENTER       = 1
PARA_ALIGN_RIGHT        = 2

PARA_DIR_AUTO           = 0
PARA_DIR_LTR            = 1
PARA_DIR_RTL            = 2

PARA_DOWNSTREAM         = 0       ; caret belongs to the character after it
PARA_UPSTREAM           = 1       ; caret belongs to the character before it

PARA_OK                 = 0
PARA_E_BUDGET           = 1
PARA_E_SHAPE            = 2
PARA_E_ARG              = 3

; ---- LAYOUT (output) -------------------------------------------------------
PARA_LAYOUT_BYTES       = 0       ; u32 total bytes of this LAYOUT
PARA_LAYOUT_TEXT_LEN    = 4       ; u32
PARA_LAYOUT_NLINES      = 8       ; u32 >= 1
PARA_LAYOUT_NGLYPHS     = 12      ; u32
PARA_LAYOUT_NBOXES      = 16      ; u32
PARA_LAYOUT_NRUNS       = 20      ; u32
PARA_LAYOUT_LINES       = 24      ; u32 offset of PARA_LINE array
PARA_LAYOUT_GLYPHS      = 28      ; u32 offset of PARA_GLYPH array (line order)
PARA_LAYOUT_BOXES       = 32      ; u32 offset of PARA_BOX array (line order)
PARA_LAYOUT_RUNS        = 36      ; u32 offset of the copied PARA_RUN array
PARA_LAYOUT_WIDTH       = 40      ; i32 26.6 widest line content
PARA_LAYOUT_HEIGHT      = 44      ; i32 26.6 bottom of the last line
PARA_LAYOUT_HDR         = 48

; line: [START, END) is its content, [END, NEXT) the mandatory break bytes
PARA_LINE_START         = 0       ; u32 byte
PARA_LINE_END           = 4       ; u32 byte (content end)
PARA_LINE_NEXT          = 8       ; u32 byte where the next line starts
PARA_LINE_GLYPH         = 12      ; u32 first glyph index
PARA_LINE_NGLYPHS       = 16      ; u32
PARA_LINE_BOX           = 20      ; u32 first caret box index
PARA_LINE_NBOXES        = 24      ; u32
PARA_LINE_TOP           = 28      ; i32 26.6
PARA_LINE_HEIGHT        = 32      ; i32 26.6
PARA_LINE_BASELINE      = 36      ; i32 26.6 (absolute)
PARA_LINE_X             = 40      ; i32 26.6 pen origin (visual left edge)
PARA_LINE_WIDTH         = 44      ; i32 26.6 content width without hanging space
PARA_LINE_LEVEL         = 48      ; u32 paragraph embedding level (0/1)
PARA_LINE_BYTES         = 52

; glyph: visual order within its line
PARA_GLYPH_ID           = 0       ; u32 glyph id (scalar value when BITMAP)
PARA_GLYPH_CLUSTER      = 4       ; u32 byte offset of its cluster
PARA_GLYPH_X            = 8       ; i32 26.6 pen + x offset
PARA_GLYPH_Y            = 12      ; i32 26.6 baseline - y offset
PARA_GLYPH_ADVANCE      = 16      ; i32 26.6
PARA_GLYPH_FACE         = 20      ; u8 FACE_ID or FACE_COZETTE
PARA_GLYPH_FLAGS        = 21      ; u8 PARA_GF_*
PARA_GLYPH_RUN          = 22      ; u16 style run index (LAYOUT copy)
PARA_GLYPH_BYTES        = 24

PARA_GF_BITMAP          = 1       ; Cozette strike glyph
PARA_GF_RTL             = 2       ; on an odd (right-to-left) level

; caret box: one shaped cluster of a line, visual order, x0 <= x1
PARA_BOX_START          = 0       ; u32 byte
PARA_BOX_END            = 4       ; u32 byte
PARA_BOX_X0             = 8       ; i32 26.6
PARA_BOX_X1             = 12      ; i32 26.6
PARA_BOX_LEVEL          = 16      ; u32 resolved bidi level
PARA_BOX_BYTES          = 20

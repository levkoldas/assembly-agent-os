; shape.inc - public contract of the first-party OpenType text shaper
; (lib/text/shape.asm).  Pipeline: strict UTF-8 decode (each ill-formed
; maximal subpart -> U+FFFD, cluster = source byte offset), UAX #9 levels for
; one paragraph/line, UAX #24 script runs, per-run cmap mapping with
; cmap-aware canonical (de)composition, Arabic joining, GSUB/GPOS through
; lib/graphics/font_layout, HarfBuzz-equivalent stage order, output in visual
; order.  Positions are unscaled font units.
;
; shape_text(rdi=work, rsi=face (font_init record), rdx=utf8, rcx=len bytes,
;            r8=flags, r9=out SHAPE_GLYPH array, [rsp+8]=capacity in glyphs)
;   -> eax glyph count (>= 0) or negative SHAPE_E* code.
;   The work record needs no init call: shape_text fully initialises the
;   state it reads.  work must be SHAPE_WORK_SIZE bytes, 16-byte aligned,
;   exclusively owned by the caller for the call; face and font bytes are
;   read-only borrowed (concurrent calls on distinct work records may share
;   a face).  On error the out array contents are unspecified.
; shape_work_bytes() -> rax SHAPE_WORK_SIZE.
;
; shape_item(rdi=work, rsi=face, rdx=SHAPE_ITEM, rcx=out SHAPE_GLYPH array,
;            r8=capacity in glyphs) -> eax glyph count or SHAPE_E* code.
;   Shapes exactly one pre-itemized run [start, end) of the UTF-8 window
;   with the given direction and script: no bidi or script itemization is
;   run.  The window bytes outside the run are pre/post context only (as
;   hb_buffer_add_utf8 item_offset/item_length; 5 scalars each side are
;   enough).  start and end must be scalar boundaries of the window's lossy
;   decoding.  Output is in visual order (reversed for RTL), clusters are
;   window byte offsets.  Same work/face/ownership rules as shape_text; the
;   paragraph layout engine (lib/text/paragraph.asm) is the caller.
; shape_ignorable(edi=code point) -> eax 1 iff HarfBuzz treats it as default
;   ignorable; clobbers eax, ecx only.
;
; Repertoire: Latin/Greek/Cyrillic/Common (default shaper), Hebrew, Arabic.
; Runs whose script needs a HarfBuzz complex shaper outside the repertoire
; (Indic, USE, Thai/Lao, Khmer, Myanmar, Hangul) are rejected with
; SHAPE_EUNSUPPORTED rather than shaped incorrectly.

SHAPE_DIR_AUTO      = 0       ; paragraph direction from first strong (P2/P3)
SHAPE_DIR_LTR       = 1
SHAPE_DIR_RTL       = 2
SHAPE_DIR_MASK      = 3

SHAPE_MAX_BYTES     = 4096    ; input length limit per call
SHAPE_MAX_GLYPHS    = 8192    ; internal glyph buffer limit (GSUB growth)

SHAPE_GLYPH_GID      = 0      ; u32 glyph id
SHAPE_GLYPH_CLUSTER  = 4      ; u32 source byte offset
SHAPE_GLYPH_X_ADV    = 8      ; i32
SHAPE_GLYPH_Y_ADV    = 12     ; i32
SHAPE_GLYPH_X_OFF    = 16     ; i32
SHAPE_GLYPH_Y_OFF    = 20     ; i32
SHAPE_GLYPH_SIZE     = 24

SHAPE_ITEM_TEXT     = 0       ; qword UTF-8 window (run plus context)
SHAPE_ITEM_LEN      = 8       ; u32 window bytes, <= SHAPE_MAX_BYTES
SHAPE_ITEM_START    = 12      ; u32 run start byte in the window
SHAPE_ITEM_END      = 16      ; u32 run end byte, start < end <= len
SHAPE_ITEM_DIR      = 20      ; u32 0 left-to-right / 1 right-to-left
SHAPE_ITEM_SCRIPT   = 24      ; u32 SCRIPT_* id (unicode_script_ids.inc)
SHAPE_ITEM_SIZE     = 32

SHAPE_WORK_SIZE     = 1048576 ; static reservation; shape.asm asserts fit

SHAPE_EINVAL        = -1      ; null pointer / bad flags
SHAPE_ETOOLONG      = -2      ; len > SHAPE_MAX_BYTES
SHAPE_ECAPACITY     = -3      ; output capacity too small
SHAPE_EFONT         = -4      ; malformed GSUB/GPOS/GDEF rejected
SHAPE_EBUDGET       = -5      ; glyph growth or operation budget exceeded
SHAPE_EUNSUPPORTED  = -6      ; script outside the declared repertoire

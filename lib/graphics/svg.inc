; svg.inc - public contract of the SVG 2 static-subset compiler
; (lib/graphics/svg.asm) and of its render tree, which runtime/svg_paint.asm
; replays as render scene commands.  Requires graphics.inc (GR_*, STK_*,
; CE_*, PSEG_*, PATHREC_*) and lib/text/paragraph.inc (FACE_SLOTS).
;
; svg_parse(rdi=SVG_IN, rsi=scratch, rdx=scratch bytes) -> eax SVG_OK or
;   SVG_E_*.  scratch must be 16-byte aligned and exclusively owned for the
;   call; it is scratch only.  On SVG_OK the tree buffer holds a
;   self-contained, position-independent render tree (every reference is a
;   byte offset from the tree base) of SVG_TREE_BYTES bytes; on error its
;   contents are unspecified.  The document bytes and the face records are
;   read-only borrowed for the call.
;
; Tree space: CSS pixels of the document's intrinsic size, origin top-left,
; y down: the root viewBox / preserveAspectRatio mapping is already applied,
; so a 1:1 rendering covers [0, SVG_TREE_WIDTH) x [0, SVG_TREE_HEIGHT).
;
; The tree is a flat command list in paint order.  Groups nest at most
; SVG_MAX_GROUPS deep (the renderer's clip/layer stack): PUSH_* and the
; matching POP_* bracket their content.

; ---- input record -------------------------------------------------------
SVG_IN_SRC              = 0       ; qword document bytes (UTF-8 XML)
SVG_IN_LEN              = 8       ; u32 bytes
SVG_IN_TREE_CAP         = 12      ; u32 tree buffer bytes
SVG_IN_FACES            = 16      ; qword FACE_SLOTS x qword FONT record, or
                                  ; 0: text elements are skipped and counted
                                  ; in SVG_TREE_UNSUPPORTED
SVG_IN_TREE             = 24      ; qword tree buffer, 16-byte aligned
SVG_IN_BYTES            = 32

; ---- results ------------------------------------------------------------
SVG_OK                  = 0
SVG_E_BUDGET            = 1       ; scratch or tree buffer too small
SVG_E_XML               = 2       ; not well-formed XML 1.0, or an entity
                                  ; reference other than the five predefined
                                  ; ones and character references (no DTD)
SVG_E_ROOT              = 3       ; root element is not an SVG-namespace svg
SVG_E_DEPTH             = 4       ; element nesting past SVG_MAX_NEST, or
                                  ; clip/opacity groups past SVG_MAX_GROUPS
SVG_E_ARG               = 5       ; invalid SVG_IN record
SVG_E_TEXT              = 6       ; para_layout or a glyph outline failed
                                  ; (malformed font data, budgets)

SVG_MAX_NEST            = 64      ; element nesting, use indirections included
SVG_MAX_GROUPS          = 8       ; = runtime/render.asm RENDER_GROUP_DEPTH

; ---- tree header --------------------------------------------------------
SVG_TREE_BYTES          = 0       ; u32 bytes used from the tree base
SVG_TREE_NCMDS          = 4       ; u32 commands
SVG_TREE_CMDS           = 8       ; u32 offset of the SVG_CMD array
SVG_TREE_UNSUPPORTED    = 12      ; u32 skipped unsupported elements (filter,
                                  ; mask, pattern, marker, image,
                                  ; foreignObject, script, style, animate*,
                                  ; set, text without faces)
SVG_TREE_WIDTH          = 16      ; f32 intrinsic width, CSS px
SVG_TREE_HEIGHT         = 20      ; f32 intrinsic height, CSS px
SVG_TREE_HDR            = 32

; ---- command ------------------------------------------------------------
SVG_CMD_KIND            = 0       ; u32 SVG_FILL .. SVG_POP_LAYER
SVG_CMD_ARG             = 4       ; u32 FILL: PATH_RULE_*; PUSH_CLIP: entry
                                  ; count; PUSH_LAYER: opacity 0..255
SVG_CMD_XFORM           = 8       ; f32[6] path space -> tree space
SVG_CMD_SEGS            = 32      ; u32 offset of the PSEG array (FILL,
                                  ; STROKE); PUSH_CLIP: offset of the CE array
SVG_CMD_NSEGS           = 36      ; u32 PSEG records; PUSH_CLIP: offset of the
                                  ; SVG_CLIPX array
SVG_CMD_PAINT           = 40      ; u32 BLEND_SRC_SOLID | _LINEAR | _RADIAL
SVG_CMD_COLOR           = 44      ; u32 SOLID: straight sRGB ARGB (opacities
                                  ; folded into alpha); gradients: opacity << 24
SVG_CMD_GRAD            = 48      ; u32 offset of the SVG gradient record
SVG_CMD_STROKE          = 52      ; u32 offset of the STK record (STROKE)
SVG_CMD_FLAGS           = 56      ; u32 SVG_CF_*
SVG_CMD_BYTES           = 64

SVG_FILL                = 1
SVG_STROKE              = 2
SVG_PUSH_CLIP           = 3
SVG_POP_CLIP            = 4
SVG_PUSH_LAYER          = 5
SVG_POP_LAYER           = 6

SVG_CF_TEXT             = 1       ; glyph outlines of a text element

; ---- gradient record ----------------------------------------------------
; A GRADIENT (graphics.inc: GR_LUT built, GR_EXTEND and GR_GEOM in gradient
; space) followed by the gradient-space -> path-space matrix (bounding box
; units and gradientTransform).  svg_paint writes GR_INV for the device
; transform of the command that owns the record (one record per use).
SVG_GRAD_XFORM          = GR_SIZE ; f32[6]
SVG_GRAD_BYTES          = (GR_SIZE + 24 + 15) and not 15

; ---- stroke record ------------------------------------------------------
; An STK record; STK_DASH holds the tree offset of the f32 dash array (0
; entries: solid).  svg_paint substitutes the address in its own copy.

; ---- clip entries -------------------------------------------------------
; PUSH_CLIP: SVG_CMD_ARG CE records (graphics.inc CE_*, CE_RULE set by
; svg_parse; CE_PATH and CE_XFORM written by svg_paint) and as many
; SVG_CLIPX records.  The clip coverage is the union of the entries.
SVG_CLIPX_PATH          = 0       ; PATHREC (segments address written by
                                  ; svg_paint, count set by svg_parse)
SVG_CLIPX_SEGS          = 16      ; u32 offset of the PSEG array
SVG_CLIPX_FLAGS         = 20      ; u32 SVG_CF_*
SVG_CLIPX_LOCAL         = 24      ; f32[6] path space -> tree space
SVG_CLIPX_DEV           = 48      ; f32[6] path space -> device (svg_paint)
SVG_CLIPX_BYTES         = 72

; svg_paint(rdi=tree, rsi=transform f32[6] tree space -> device, or 0) ->
;   eax 0, or 1 when the renderer refused a command (render_overflow set;
;   the frame fails explicitly).  The tree is borrowed until render_execute
;   returns (gradient, clip and path records are read by the frame), and is
;   written (GR_INV, CE and SVG_CLIPX pointers) by the call, so one frame
;   paints a tree at most once at a time.

assert SVG_CMD_SEGS = 32
assert SVG_CMD_FLAGS + 4 <= SVG_CMD_BYTES
assert SVG_CLIPX_DEV + 24 = SVG_CLIPX_BYTES
assert SVG_GRAD_XFORM mod 8 = 0

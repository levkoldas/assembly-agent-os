; svg.asm - SVG 2 static-subset compiler: document bytes -> render tree.
;
; Pure library (no mutable globals): the caller owns the scratch region and
; the tree buffer; svg_parse borrows the document and the face records for
; the call.  runtime/svg_paint.asm replays the tree as render scene commands
; (paint_fill / paint_stroke / paint_push_clip / paint_push_layer); this
; module never calls the renderer, so it stays a library (tools/
; layer_audit.c: libraries depend on libraries only).
;
; Design (usvg-style normalisation; resvg/usvg, https://github.com/linebender/
; resvg, crates/usvg): the document is compiled once into a flat render tree
; of resolved commands - every length, unit, percentage, inherited property,
; use/symbol/nested-svg indirection, gradient href chain, paint fallback and
; opacity/clip group is resolved here, so painting is a linear replay with
; one matrix product per command.  Alternatives rejected: retaining the DOM
; and resolving the cascade at paint time (repeats O(document) work every
; frame and needs the document bytes alive), and rasterizing to an image at
; parse time (resolution-dependent; the tree scales and transforms exactly).
;
; Stages (each O(n) in the document bytes unless noted):
;   1. XML tokenizer (svg_xml.inc): element tree, decoded attribute strings.
;   2. id index: open addressing over FNV-1a 64 of the id (Fowler, Noll, Vo),
;      first occurrence wins; O(1) expected lookup.
;   3. render tree build (svg_build.inc): a depth-first walk carrying the
;      computed style (CSS cascade of presentation attributes, then style=""
;      declarations; SVG 2 §6 "Styling", CSS Cascade 4 inheritance and the
;      "inherit" keyword), the current transform (f64) and viewport.
;      Implemented content (W3C SVG 2, https://www.w3.org/TR/SVG2/):
;        - structure: svg (nested viewports clip unless overflow is visible),
;          g, a, defs, symbol (through use), use (x/y, width/height for symbol
;          and svg targets; cycles and nesting past SVG_MAX_NEST are not
;          rendered), switch (first child whose conditional attributes pass:
;          requiredExtensions non-empty fails, systemLanguage must name "en"),
;          display, visibility;
;        - coordinate systems (§8): transform lists (matrix, translate, scale,
;          rotate with centre, skewX, skewY), viewBox and preserveAspectRatio
;          (§8.2 equivalent transform, meet/slice), units px, %, em (computed
;          font-size), ex (em / 2), in, cm, mm, pt, pc; percentages of the
;          viewport width, height or sqrt((w^2 + h^2) / 2);
;        - paths (§9.3 grammar with its error rule: render up to the first
;          error) and basic shapes (§10, auto rx/ry, clamping) as PSEG paths;
;          elliptical arcs become cubics per the SVG 2 implementation notes
;          (§B.2.4 endpoint -> centre conversion, §B.2.5 radii correction),
;          split into pieces of at most 45 degrees, each the standard cubic
;          with handle length 4/3 tan(theta / 4) (radial error < 4.3e-6 r per
;          piece: T. Dokken, M. Daehlen, T. Lyche, K. Morken, "Good
;          approximation of circles by curvature-continuous Bezier curves",
;          CAGD 7, 1990; M. Goldapp, CAGD 8, 1991);
;        - painting (§13): fill / stroke paints (none, CSS Color 4 colours:
;          148 named, transparent, #rgb[a], #rrggbb[aa], rgb()/rgba() in comma
;          and space syntax with numbers or percentages; currentColor;
;          url(#id) with fallback), fill-rule, fill-/stroke-opacity, opacity,
;          stroke-width, -linecap, -linejoin, -miterlimit, -dasharray (odd
;          lists repeat, a negative entry disables dashing, an all-zero list
;          is solid), -dashoffset;
;        - paint servers (§14): linearGradient, radialGradient (two-point
;          conical from the focal circle fx, fy, fr to cx, cy, r), stops with
;          stop-color / stop-opacity and offsets clamped monotonic, href
;          inheritance of attributes and stops, gradientUnits,
;          gradientTransform, spreadMethod; zero stops paint nothing, one
;          stop paints its colour, r = 0 paints the last stop, a zero-area
;          objectBoundingBox paints nothing; colour interpolation in sRGB
;          (the SVG default color-interpolation) through gradient_build;
;        - clipping (CSS Masking 1 §3 clip-path / clipPath): the union of
;          the children (shapes, text, use of those) each with its own
;          clip-rule and transform, clipPathUnits, transform and clip-path on
;          the clipPath element (an intersection: a nested clip); an invalid
;          reference is treated as if clip-path were not specified;
;        - text (§11): text and tspan with x / y / dx / dy lists, xml:space,
;          text-anchor per text chunk, font-family / -size / -weight /
;          -style; every chunk segment is shaped and positioned by
;          para_layout (lib/text/paragraph.asm: UAX #9, UAX #24, shaping) on
;          one unbreakable line and drawn as glyph outlines
;          (font_outline_work), so text is resolution independent and follows
;          every transform; families: generic serif -> SERIF (IBM Plex
;          Serif), monospace -> MONO (Victor Mono), the family names Inter /
;          IBM Plex Serif / Victor Mono, anything else -> SANS (Inter);
;          font-weight >= 600 (bold, bolder) -> bold, italic / oblique ->
;          italic.  Bitmap fallback glyphs (FACE_COZETTE) have no outline and
;          are counted unsupported.
;      Group opacity becomes a layer (folded into the paint alpha when the
;      group draws exactly one command); clip-path a PUSH_CLIP whose entries
;      are inserted in front of the group's commands once the content (and
;      for objectBoundingBox units its exact bounding box: extrema of the
;      transformed curves) is known.
;   4. the command list is copied behind the tree pools; group nesting is
;      checked against SVG_MAX_GROUPS.
;
; Compositing semantics: the tree is drawn by the system renderer, which
; composites in linear light (linear premultiplied UNORM16,
; docs/architecture.md "Drawing color and parallel work").  SVG's default
; color-interpolation (sRGB) would composite gamma-encoded values; this
; system deliberately composites SVG content in linear light like all other
; content.  Opaque content over the backdrop and gradient colours are
; unaffected; anti-aliased edges and translucent content over other content
; differ from sRGB-space renderers (tests/svg_test.c measures it).
;
; Not implemented (skipped; elements counted in SVG_TREE_UNSUPPORTED):
; filter, mask, pattern, marker, image, foreignObject, script, style
; sheets, animation (animate*, set), textPath, tref; a clip-path on a clipPath
; child is ignored and counted.  No DTD processing.
;
; Memory: scratch = state (SS_BYTES) + the decoded string buffer (n bytes) +
; elements (32 bytes each) + attributes (16 bytes each) + the id table + the
; command list (64 bytes per command) + temporaries (text layout work: two
; paragraph buffers per text segment, one FONT_WORK_SIZE outline record).
; The tree holds the commands, paths (32 bytes per segment), gradients
; (SVG_GRAD_BYTES per use), stroke records and clip entries.  Exhaustion
; returns SVG_E_BUDGET, never a partial tree.

format ELF64
use64

include 'graphics.inc'
include 'lib/text/paragraph.inc'
include 'lib/graphics/font.inc'
include 'lib/graphics/svg.inc'

public svg_parse

extrn f64_parse
extrn f64_sin
extrn f64_cos
extrn f64_atan
extrn gradient_build
extrn para_layout
extrn para_work_bytes
extrn para_layout_bytes
extrn font_work_init
extrn font_outline_work

; ---- element and attribute records (scratch) --------------------------------
XE_KIND   = 0                           ; u16 EL_*
XE_FLAGS  = 2                           ; u16 XEF_*
XE_PARENT = 4                           ; u32 index, -1 for the root
XE_FIRST  = 8                           ; u32 first child, -1
XE_LAST   = 12                          ; u32 last child, -1
XE_NEXT   = 16                          ; u32 next sibling, -1
XE_ATTR   = 20                          ; u32 first attribute (EL_CHARS: string offset)
XE_NATTR  = 24                          ; u32 attributes (EL_CHARS: bytes)
XE_PAD    = 28
XE_BYTES  = 32
XE_SHIFT  = 5
XEF_ACTIVE = 1                          ; on the current use/clip/paint path (cycles)

XA_NAME   = 0                           ; u32 attribute id
XA_VAL    = 4                           ; u32 string offset
XA_LEN    = 8                           ; u32 bytes
XA_PAD    = 12
XA_BYTES  = 16

; ---- private state at the scratch base -----------------------------------------
SS_SRC     = 0                          ; qword document
SS_END     = 8                          ; qword document end
SS_RSP     = 16                         ; qword stack pointer for the error unwind
SS_BOT     = 24                         ; qword bottom bump pointer
SS_TOP     = 32                         ; qword top of the free region
SS_STR     = 40                         ; qword string buffer
SS_STRP    = 48                         ; qword string write pointer
SS_ELEMS   = 56                         ; qword element array
SS_ATTRS   = 64                         ; qword attribute array
SS_ATTRTOP = 72                         ; qword lowest attribute record (XML phase)
SS_IDS     = 80                         ; qword id table (u32 element + 1, 0 empty)
SS_IDMASK  = 88                         ; qword slots - 1
SS_CMDS    = 96                         ; qword command array
SS_TREE    = 104                        ; qword tree base
SS_TCAP    = 112                        ; qword tree capacity
SS_TUSED   = 120                        ; qword tree bytes used
SS_FACES   = 128                        ; qword face table or 0
SS_FWORK   = 136                        ; qword FONT_WORK record or 0
SS_LEN     = 144                        ; qword document bytes
SS_NELEM   = 152                        ; u32
SS_NATTR   = 156                        ; u32
SS_NCMD    = 160                        ; u32
SS_UNSUP   = 164                        ; u32
SS_ROOT    = 168                        ; u32 root element
SS_DEPTH   = 172                        ; u32 open elements (XML) / nesting (build)
SS_NNS     = 176                        ; u32 namespace bindings
SS_VPW     = 184                        ; f64 viewport width (user units)
SS_VPH     = 192                        ; f64 viewport height
SS_FS      = 200                        ; f64 font-size of the element being cascaded
SS_PFS     = 208                        ; f64 parent font-size (font-size em / %)
SS_WIDTH   = 216                        ; f64 intrinsic width
SS_HEIGHT  = 224                        ; f64 intrinsic height
SS_TMP     = 232                        ; 64 bytes call scratch
SS_PB_START = 320                       ; qword tree offset of the path being built
SS_PB_N    = 328                        ; u32 its segments
SS_PB_CLOSED = 332                      ; u32 the last verb was CLOSE
SS_PB_CX   = 336                        ; f64 current point
SS_PB_CY   = 344
SS_PB_SX   = 352                        ; f64 subpath start
SS_PB_SY   = 360
SS_PB_QX   = 368                        ; f64 last control point (S / T reflection)
SS_PB_QY   = 376
SS_NS      = 384                        ; XML_MAX_NS namespace bindings
SS_OPEN    = SS_NS + 64 * 16            ; XML_MAX_DEPTH open elements
SS_BYTES   = SS_OPEN + 256 * 16

include 'svg_data.inc'

section '.text' executable

; svg_parse(rdi=SVG_IN, rsi=scratch, rdx=scratch bytes) -> eax SVG_OK / SVG_E_*.
svg_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r15, rsi
    test rsi, rsi
    jz .arg
    test sil, 15
    jnz .arg
    cmp rdx, SS_BYTES + 4096
    jb .budget
    mov rcx, [rbx + SVG_IN_SRC]
    test rcx, rcx
    jz .arg
    mov rax, [rbx + SVG_IN_TREE]
    test rax, rax
    jz .arg
    test al, 15
    jnz .arg
    mov eax, [rbx + SVG_IN_TREE_CAP]
    cmp eax, SVG_TREE_HDR
    jb .budget
    ; state
    mov rdi, r15
    mov rcx, SS_BYTES / 8
    xor eax, eax
    mov r8, rdx
    rep stosq
    mov rdx, r8
    mov [r15 + SS_RSP], rsp
    mov rax, [rbx + SVG_IN_SRC]
    mov [r15 + SS_SRC], rax
    mov ecx, [rbx + SVG_IN_LEN]
    mov [r15 + SS_LEN], rcx
    add rax, rcx
    mov [r15 + SS_END], rax
    lea rax, [r15 + rdx]
    and rax, -16
    mov [r15 + SS_TOP], rax
    mov [r15 + SS_ATTRTOP], rax
    lea rax, [r15 + SS_BYTES]
    mov [r15 + SS_STR], rax
    mov [r15 + SS_STRP], rax
    add rax, rcx
    add rax, 15
    and rax, -16
    cmp rax, [r15 + SS_TOP]
    ja .budget
    mov [r15 + SS_ELEMS], rax
    mov [r15 + SS_BOT], rax
    mov rax, [rbx + SVG_IN_TREE]
    mov [r15 + SS_TREE], rax
    mov eax, [rbx + SVG_IN_TREE_CAP]
    mov [r15 + SS_TCAP], rax
    mov qword [r15 + SS_TUSED], SVG_TREE_HDR
    mov rax, [rbx + SVG_IN_FACES]
    mov [r15 + SS_FACES], rax
    mov dword [r15 + SS_ROOT], -1
    call svg_xml_parse
    call svg_xml_compact
    call svg_ids_build
    call svg_build
    call svg_finish
    xor eax, eax
    jmp .out
.arg:
    mov eax, SVG_E_ARG
    jmp .out
.budget:
    mov eax, SVG_E_BUDGET
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Error unwind: eax = SVG_E_* -> returns from svg_parse with it.
svg_fail:
    mov rsp, [r15 + SS_RSP]
    jmp svg_parse.out
svg_budget:
    mov eax, SVG_E_BUDGET
    jmp svg_fail
svg_depth:
    mov eax, SVG_E_DEPTH
    jmp svg_fail
svg_bad_root:
    mov eax, SVG_E_ROOT
    jmp svg_fail
svg_text_fail:
    mov eax, SVG_E_TEXT
    jmp svg_fail

; ---- allocation ----------------------------------------------------------------
; rdi = bytes -> rax 16-byte aligned block taken from the top of the free
; region (released by restoring SS_TOP).
svg_top_alloc:
    mov rax, [r15 + SS_TOP]
    add rdi, 15
    and rdi, -16
    sub rax, rdi
    jc svg_budget
    cmp rax, [r15 + SS_BOT]
    jb svg_budget
    mov [r15 + SS_TOP], rax
    ret

; rdi = bytes, esi = alignment (power of two) -> eax tree offset, rdx its
; address.
svg_tree_alloc:
    mov rax, [r15 + SS_TUSED]
    lea ecx, [rsi - 1]
    add rax, rcx
    not rcx
    and rax, rcx
    lea rcx, [rax + rdi]
    cmp rcx, [r15 + SS_TCAP]
    ja svg_budget
    mov [r15 + SS_TUSED], rcx
    mov rdx, rax
    add rdx, [r15 + SS_TREE]
    ret

; ---- names --------------------------------------------------------------------------
; rsi = name table, rdi = name, edx = length -> eax id, 0 when absent.
svg_name_lookup:
    test edx, edx
    jz .none
.entry:
    movzx ecx, byte [rsi]
    test ecx, ecx
    jz .none
    cmp ecx, edx
    jne .skip
    xor r8d, r8d
.cmp:
    mov al, [rsi + 1 + r8]
    cmp al, [rdi + r8]
    jne .skip
    inc r8d
    cmp r8d, ecx
    jb .cmp
    movzx eax, word [rsi + 1 + rcx]
    ret
.skip:
    lea rsi, [rsi + rcx + 3]
    jmp .entry
.none:
    xor eax, eax
    ret

; rdi = attribute qualified name, edx = length -> eax attribute id, 0 for
; attributes the compiler does not read.  Prefixed names: xml:space, and
; href in the XLink namespace (A_XLINK_HREF, overridden by a plain href).
svg_attr_id:
    push rbx
    xor ecx, ecx
.colon:
    cmp ecx, edx
    jae .plain
    cmp byte [rdi + rcx], ':'
    je .prefixed
    inc ecx
    jmp .colon
.plain:
    lea rsi, [svg_attr_names]
    call svg_name_lookup
    pop rbx
    ret
.prefixed:
    ; local part
    lea rbx, [rdi + rcx + 1]
    mov r9d, edx
    sub r9d, ecx
    dec r9d
    cmp ecx, 3
    jne .ns
    cmp word [rdi], 'xm'
    jne .ns
    cmp byte [rdi + 2], 'l'
    jne .ns
    cmp r9d, 5
    jne .none
    cmp dword [rbx], 'spac'
    jne .none
    cmp byte [rbx + 4], 'e'
    jne .none
    mov eax, A_XML_SPACE
    pop rbx
    ret
.ns:
    cmp r9d, 4
    jne .none
    cmp dword [rbx], 'href'
    jne .none
    push r9
    call xml_ns_lookup
    pop r9
    cmp eax, NS_XLINK
    jne .none
    mov eax, A_XLINK_HREF
    pop rbx
    ret
.none:
    xor eax, eax
    pop rbx
    ret

include 'svg_xml.inc'
include 'svg_value.inc'
include 'svg_path.inc'
include 'svg_build.inc'
include 'svg_text.inc'

section '.rodata' align 16
svg_ns_svg: db 'http://www.w3.org/2000/svg'
svg_ns_svg_len = $ - svg_ns_svg
svg_ns_xlink: db 'http://www.w3.org/1999/xlink'
svg_ns_xlink_len = $ - svg_ns_xlink
xml_lit_comment: db '<!--', 0
xml_lit_comment_end: db '-->', 0
xml_lit_cdata: db '<![CDATA[', 0
xml_lit_doctype: db '<!DOCTYPE', 0
xml_lit_pi_end: db '?>', 0

align 16
svg_f64_abs:        dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
svg_f64_sign:       dq 0x8000000000000000, 0x8000000000000000
svg_f64_zero:       dq 0.0
svg_f64_one:        dq 1.0
svg_f64_minus1:     dq -1.0
svg_f64_half:       dq 0.5
svg_f64_half_frac:  dq 0.5
svg_f64_quarter:    dq 0.25
svg_f64_three:      dq 3.0
svg_f64_four:       dq 4.0
svg_f64_four_thirds: dq 1.3333333333333333
svg_f64_16:         dq 16.0
svg_f64_64:         dq 64.0
svg_f64_100:        dq 100.0
svg_f64_255:        dq 255.0
svg_f64_256:        dq 256.0
svg_f64_1000:       dq 1000.0
svg_f64_65536:      dq 65536.0
svg_f64_size_max:   dq 2147418112.0         ; 32767 px in 16.16
svg_f64_hundredth:  dq 0.01
svg_f64_2_55:       dq 2.55
svg_f64_tiny:       dq 1e-12
svg_f64_huge:       dq 1e300
svg_f64_inf:        dq 0x7FF0000000000000
svg_f64_pi:         dq 3.141592653589793
svg_f64_half_pi:    dq 1.5707963267948966
svg_f64_two_pi:     dq 6.283185307179586
svg_f64_quarter_pi: dq 0.7853981633974483
svg_f64_deg:        dq 0.017453292519943295
svg_f64_kappa:      dq 0.5522847498307936

; length units: dw name (lower case), dq user units per unit (em / ex are
; resolved against the font size)
svg_units:
    dw 'px'
    dq 1.0
    dw 'in'
    dq 96.0
    dw 'cm'
    dq 37.79527559055118
    dw 'mm'
    dq 3.7795275590551185
    dw 'pt'
    dq 1.3333333333333333
    dw 'pc'
    dq 16.0
    dw 'em'
    dq 1.0
    dw 'ex'
    dq 0.5
    dw 0

svg_lit_rgba:  db 'rgba('
svg_lit_rgb:   db 'rgb('
svg_lit_url:   db 'url('
svg_lit_defer: db 'defer'
svg_lit_none:  db 'none'
svg_lit_slice: db 'slice'
svg_lit_meet:  db 'meet'

; transform functions: db length, name (lower case), XF_*, maximum arguments
svg_xforms:
    db 6, 'matrix', XF_MATRIX, 6
    db 9, 'translate', XF_TRANSLATE, 2
    db 5, 'scale', XF_SCALE, 2
    db 6, 'rotate', XF_ROTATE, 3
    db 5, 'skewx', XF_SKEWX, 1
    db 5, 'skewy', XF_SKEWY, 1
    db 0

; path commands: letter, argument count
svg_path_cmds:
    db 'M', 2, 'L', 2, 'H', 1, 'V', 1, 'C', 6, 'S', 4, 'Q', 4, 'T', 2, 'A', 7, 'Z', 0, 0, 0

; quarter ellipses: start and end unit vectors {sx, sy, ex, ey}
svg_ellipse_dirs:
    db 1, 0, 0, 1
    db 0, 1, -1, 0
    db -1, 0, 0, -1
    db 0, -1, 1, 0

svg_line_attrs: db A_X1, A_Y1, A_X2, A_Y2
svg_wh_attrs:   db A_WIDTH, A_HEIGHT
svg_text_lists: db A_X, A_Y, A_DX, A_DY

align 4
svg_lin_attrs: dd A_X1, A_Y1, A_X2, A_Y2
svg_rad_attrs: dd A_CX, A_CY, A_R
svg_lin_axes:  db AX_X, AX_Y, AX_X, AX_Y
svg_rad_axes:  db AX_X, AX_Y, AX_D
align 8
svg_lin_defaults: dq 0.0, 0.0, 1.0, 0.0

; font-family names this system maps: db length, name (lower case), family
svg_family_names:
    db 5, 'serif', FACE_FAMILY_SERIF
    db 9, 'monospace', FACE_FAMILY_MONO
    db 10, 'sans-serif', FACE_FAMILY_SANS
    db 5, 'inter', FACE_FAMILY_SANS
    db 14, 'ibm plex serif', FACE_FAMILY_SERIF
    db 11, 'victor mono', FACE_FAMILY_MONO
    db 0

; font-size keywords (CSS Fonts 4 §2.5 absolute sizes, medium = 16 px):
; db length, name, dq px (negative: factor of the parent size)
svg_size_names:
    db 8, 'xx-small'
    dq 9.0
    db 7, 'x-small'
    dq 10.0
    db 5, 'small'
    dq 13.0
    db 6, 'medium'
    dq 16.0
    db 5, 'large'
    dq 18.0
    db 7, 'x-large'
    dq 24.0
    db 8, 'xx-large'
    dq 32.0
    db 9, 'xxx-large'
    dq 48.0
    db 6, 'larger'
    dq -1.2
    db 7, 'smaller'
    dq -0.8333333333333334
    db 0

; element kinds svg_render draws directly
align 8
svg_render_kinds:
    dq (1 shl EL_SVG) or (1 shl EL_G) or (1 shl EL_USE) or (1 shl EL_PATH) \
       or (1 shl EL_RECT) or (1 shl EL_CIRCLE) or (1 shl EL_ELLIPSE) \
       or (1 shl EL_LINE) or (1 shl EL_POLYLINE) or (1 shl EL_POLYGON) \
       or (1 shl EL_TEXT) or (1 shl EL_A) or (1 shl EL_SWITCH)

; property inheritance slots: dw offset, dw bytes (index = P_*)
svg_prop_slots:
    dw 0, 0
    dw ST_FILL, PS_BYTES                ; fill
    dw ST_FILL_OP, 4                    ; fill-opacity
    dw ST_FILL_RULE, 4                  ; fill-rule
    dw ST_STROKE, PS_BYTES              ; stroke
    dw ST_SW, 4                         ; stroke-width
    dw ST_STROKE_OP, 4                  ; stroke-opacity
    dw ST_CAP, 4                        ; stroke-linecap
    dw ST_JOIN, 4                       ; stroke-linejoin
    dw ST_MITER, 4                      ; stroke-miterlimit
    dw ST_DASH_OFF, 8                   ; stroke-dasharray
    dw ST_DASH_PHASE, 4                 ; stroke-dashoffset
    dw ST_OPACITY, 4                    ; opacity
    dw ST_COLOR, 4                      ; color
    dw ST_CLIP, 4                       ; clip-path
    dw ST_CLIP_RULE, 4                  ; clip-rule
    dw ST_VISIBLE, 4                    ; visibility
    dw ST_DISPLAY, 4                    ; display
    dw ST_FAMILY, 4                     ; font-family
    dw ST_FSIZE, 8                      ; font-size
    dw ST_WEIGHT, 4                     ; font-weight
    dw ST_ITALIC, 4                     ; font-style
    dw ST_ANCHOR, 4                     ; text-anchor
    dw ST_STOPC_KIND, 8                 ; stop-color
    dw ST_STOP_OP, 4                    ; stop-opacity
    dw ST_OVERFLOW, 4                   ; overflow
assert ($ - svg_prop_slots) / 4 = P_COUNT

svg_prop_jump:
    dq 0
    dq svg_prop.fill, svg_prop.fill_op, svg_prop.fill_rule, svg_prop.stroke
    dq svg_prop.sw, svg_prop.stroke_op, svg_prop.cap, svg_prop.join
    dq svg_prop.miter, svg_prop.dash, svg_prop.dash_off, svg_prop.opacity
    dq svg_prop.color, svg_prop.clip_path, svg_prop.clip_rule, svg_prop.visibility
    dq svg_prop.display, svg_prop.family, svg_prop.fsize, svg_prop.weight
    dq svg_prop.fstyle, svg_prop.anchor, svg_prop.stop_color, svg_prop.stop_op
    dq svg_prop.overflow
assert ($ - svg_prop_jump) / 8 = P_COUNT


; render.asm - ordered paint records, stable tile bins, and composition.
;
; The coordinator appends paint items (graphics.inc PT_*) in source order;
; render_prepare bins references to them per damaged tile; each tile walks
; its own stable reference range through shared image kernels, on the BSP
; or on the AP render workers.
;
; Scene commands.  Vector paths (paint_fill, paint_stroke, paint_image_ex,
; clip paths) are flattened (24/256 px, path_flatten) into a frame arena
; when painted and rasterised by the sparse-strip rasterizer (lib/graphics/path.asm,
; Stampfl 2025) only for the damaged tiles they meet: render_prepare builds
; short paths on the coordinator and publishes long ones (more than
; RENDER_PARALLEL_LINES lines) as build jobs that lead the frame's job
; cursor, so workers build them in parallel before any tile is drawn.
; Strokes are expanded by lib/graphics/stroke.asm (Levien & Uguray, HPG
; 2024) in path space.  Paints are image.asm blend sources (solid,
; gradients, image patterns).  Clip and layer groups nest up to
; RENDER_GROUP_DEPTH; each tile keeps a stack of A8 clip masks and of
; linear premultiplied UNORM16 layers (see "Tile drawing").
;
; Text uses the regular face of each built-in family (runtime/text_faces.asm
; owns all twelve faces), one per role (graphics.inc TEXT_ROLE_*): Inter for
; UI labels, IBM Plex Serif for document prose rows and Victor Mono for
; monospace labels.  Glyph coverage comes from the runtime glyph cache
; (outline flattening + strip A8 masks).
;
; Labels (paint_utf8_label) are one-line paragraphs: lib/text/paragraph
; para_layout (UAX #9 levels, UAX #24 script and style itemization with the
; face fallback chain, GSUB/GPOS shaping per item) over the role's face, in
; frame-arena work.  Labels and paragraph lines (paint_glyph_run, LAYOUT
; lines) become PT_GLYPH_RUN items whose glyphs were resolved and pinned on
; the coordinator; repeated labels reuse the glyph cache's masks.
; Monospace text (code, command output) is laid out by lib/text/paragraph
; over the Victor Mono face like any other paragraph and drawn as glyph
; runs; the renderer has no separate monospace grid.
;
; Cozette remains the fallback face: a scalar no face of the fallback chain
; maps is a FACE_COZETTE glyph of the LAYOUT, and an outline the face cannot
; render is drawn from the Cozette bitmap strike at the same pen position.
; Cozette bits are coverage 255 blended with the item colour.
;
; Ownership: the render coordinator (the task that calls render_begin,
; paint_*, render_prepare and render_execute) owns the role records, the
; glyph cache, the item array, the open-group stack and the frame arena between frames; the
; face records are text_faces' read-only records.  While a frame's nodes run
; (render_execute serially, or the task graph of render_graph on the
; executor, runtime/exec.inc) the frame is read-only except: build nodes
; write their own scene path and allocate from the arena under
; render_arena_lock; every node uses the render slot of its participant
; (render_ts_base + participant * render_ts_stride; the coordinator and the
; serial path use slot 0, never while a graph runs); render_overflow is a
; plain store of 1; render_remote_tiles is LOCK ADDed.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'lib/graphics/font.inc'
include 'lib/text/paragraph.inc'
include 'lib/graphics/transform2d_f32.inc'
include 'lib/text/shape.inc'
include 'runtime/glyph_cache.inc'
include 'lib/containers/s3fifo_cache.inc'
include 'lib/containers/dag.inc'
include 'runtime/exec.inc'
include 'runtime/wait.inc'

extrn image_init_packed
extrn image_fill_image
extrn image_blend_image
extrn image_blit
extrn image_blend_mask
extrn image_blend_span
extrn image_premul16_mul
extrn image_validate
extrn image_bpp
extrn strip_work_init
extrn strip_build
extrn strip_composite
extrn strip_coverage
extrn path_flatten
extrn stroke_expand
extrn transform2d_invert_f32
extrn arena_init
extrn arena_alloc
extrn arena_reset
extrn vmap_alloc
extrn text_faces_init
extrn text_face
extrn text_face_table
extrn para_layout
extrn para_work_bytes
extrn para_layout_bytes
extrn glyph_cache_init
extrn glyph_cache_get
extrn glyph_cache_retire_frame
extrn glyph_cache_pending
extrn glyph_cache_raster
extrn glyph_cache_flush
if defined BOOT_DIAGNOSTICS
extrn image_self_test
extrn cpu_count
end if

public render_init
public render_begin
public render_roles
public paint_rect
public paint_blend
public paint_utf8_label
public paint_image
public paint_image_ex
public paint_fill
public paint_stroke
public paint_push_clip
public paint_pop_clip
public paint_push_layer
public paint_pop_layer
public paint_glyph_run
public paint_clip_set
public paint_clip_clear
public render_frame
public render_prepare
public render_graph
public render_node
public render_finish
public render_execute
if defined BOOT_DIAGNOSTICS
public render_self_test
end if
public render_remote_tiles
public render_prepare_tsc
public render_exec_tsc
if defined RENDER_BIN_EXPORT
; Host-test variants (tests/render{16,32,64}.o) expose the bins so
; tests/render_bench.c can compare them with a brute-force binning.
public render_offsets
public render_refs
public render_tiles_list
public render_damage_count
end if
public render_overflow                  ; read by svg_paint after its paint_* calls

RENDER_MAX_ITEMS = 16384
RENDER_MAX_TILES = 65536
RENDER_LABEL_MAX = 4096             ; longest label (paint_utf8_label) in bytes
RENDER_MAX_REFS  = 131072
; Frame arena: every record a paint call creates (scene paths with their
; lines and built strips, glyph runs, image patterns) lives in one bump
; arena (runtime/mem arena_*) over vmap pages, reset by render_begin.
RENDER_ARENA_BYTES = 16 * 1024 * 1024
; Lines one path may flatten or stroke to (coordinator scratch; the arena
; receives the exact count).
RENDER_LINE_CAP = 65536
; Paths with more lines are built by the frame's build jobs (in parallel
; when published); shorter ones on the coordinator in render_prepare.
RENDER_PARALLEL_LINES = 256
RENDER_GROUP_DEPTH = 8              ; nested clip and layer groups
; Render slots: tile state and strip_build scratch, one per participant
; (render_init's count: the executor's workers, slot 0 also the
; coordinator's).
RENDER_BUILD_BYTES = 4 * 1024 * 1024
; render_graph: node kinds and bounds (builds + join + 8-tile runs)
RN_BUILD = 0
RN_JOIN = 1
RN_TILES = 2
RN_GLYPH = 3
RENDER_GRAPH_TILES = 32             ; dirty tiles worth a graph without builds
RENDER_GRAPH_NODES = RENDER_MAX_ITEMS + GLYPH_PENDING_MAX + 1 + RENDER_MAX_TILES / 8
RENDER_E_NOMEM = 0x100              ; render_init: frame memory unavailable

PT_SHIFT = 6
assert PT_SIZE = 1 shl PT_SHIFT

; Scene path (frame arena; PT_FILL and PT_PUSH_CLIP DATA).  A clip item's
; DATA is the first entry of its union chain (SP_NEXT); the head's SP_BOX
; is the union of the chain's boxes, and render_plan_builds gives every
; member the head's tile range and strip_build clip.
SP_WORK   = 0                       ; STRIP_WORK, built at most once a frame
SP_PAINT  = SP_WORK + SW_SIZE       ; BS paint (PT_FILL)
SP_LINES  = SP_PAINT + BS_SIZE      ; qword line array (frame arena)
SP_COUNT  = SP_LINES + 8            ; u32 lines
SP_RULE   = SP_COUNT + 4            ; u32 PATH_RULE_*
SP_STATE  = SP_RULE + 4             ; u32 SP_IDLE..SP_FAILED
SP_TX0    = SP_STATE + 4            ; i32 dirty tiles it meets (inclusive;
SP_TY0    = SP_TX0 + 4              ;     render_prepare pass 0)
SP_TX1    = SP_TY0 + 4
SP_TY1    = SP_TX1 + 4
SP_BOX    = SP_TY1 + 4              ; i32 x0, y0, x1, y1 line bounds
SP_BCLIP  = SP_BOX + 16             ; i32 x0, y0, x1, y1 strip_build clip
SP_NEXT   = SP_BCLIP + 16           ; qword next clip union entry, 0 = last
SP_SIZE   = (SP_NEXT + 8 + 15) and not 15
SP_IDLE    = 0                      ; meets no dirty tile: not built
SP_PENDING = 1
SP_BUILT   = 2
SP_FAILED  = 3                      ; render_overflow is set

; Glyph run (frame arena; PT_GLYPH_RUN DATA): header + GG records.
GRUN_COLOR = 0                      ; u32 straight ARGB
GRUN_COUNT = 4                      ; u32 glyphs
GRUN_FACE  = 8                      ; qword FONT record (0: Cozette only)
GRUN_PPEM  = 16                     ; u32 16.16 pixels per em
GRUN_HDR   = 24
GG_ENTRY   = 0                      ; qword pinned glyph cache entry, or
                                    ; Cozette record (GG_BITMAP)
GG_X       = 8                      ; i32 26.6 origin, whole pixels: mask at
GG_Y       = 12                     ; (x + GE_X, y + GE_Y); Cozette pen/baseline
GG_FLAGS   = 16                     ; u32 GG_BITMAP
GG_SIZE    = 24
GG_BITMAP  = 1

; Open group (render_groups; coordinator only).
RG_KIND = 0                         ; u32 PT_PUSH_CLIP / PT_PUSH_LAYER
RG_ITEM = 4                         ; u32 push marker index
RG_UX0  = 8                         ; i32 content bounds x0, y0, x1, y1
RG_UY0  = 12
RG_UX1  = 16
RG_UY1  = 20
RG_SACT = 24                        ; saved render_scene_active and rect
RG_SX0  = 28
RG_SY0  = 32
RG_SX1  = 36
RG_SY1  = 40
RG_SIZE = 48

; Render slot: tile state (owned by its participant's running node)
; followed by the strip_build scratch.  Tile buffers are GFX_TILE squares with their
; origin at the tile's top-left pixel.
TS_IMAGE  = 0                       ; qword target image
TS_BASE   = 8                       ; qword its plane 0
TS_PITCH  = 16                      ; u32
TS_BPP    = 20                      ; u32
TS_FMT    = 24                      ; u32 IMG_FMT_*
TS_X0     = 32                      ; i32 tile origin
TS_Y0     = 36
TS_RX0    = 40                      ; i32 tile ∩ image {x0, x1, y0, y1}
TS_RX1    = 44
TS_RY0    = 48
TS_RY1    = 52
TS_CLIPS  = 56                      ; u32 clip masks open in this tile
TS_LAYERS = 60                      ; u32 layers open in this tile
TS_LBASE  = 64                      ; u32 [8] TS_CLIPS when each layer opened
TS_LOPAC  = TS_LBASE + 4 * RENDER_GROUP_DEPTH   ; u32 [8] layer opacity
TS_BUILD  = TS_LOPAC + 4 * RENDER_GROUP_DEPTH   ; qword strip_build scratch
TS_TMPIMG = TS_BUILD + 16           ; IMG_SIZE PREMUL16 image over TS_TMP
TS_COV    = TS_TMPIMG + IMG_SIZE    ; u8 coverage tile
TS_CLIP   = TS_COV + GFX_TILE * GFX_TILE                    ; u8 masks
TS_LAYER  = TS_CLIP + RENDER_GROUP_DEPTH * GFX_TILE * GFX_TILE ; PREMUL16
TS_TMP    = TS_LAYER + RENDER_GROUP_DEPTH * GFX_TILE * GFX_TILE * 8
TS_SIZE   = TS_TMP + GFX_TILE * GFX_TILE * 8
TS_PAGES  = (TS_SIZE + 4095) / 4096
assert TS_COV mod 16 = 0 & TS_LAYER mod 16 = 0

; Text role record (render_roles[TEXT_ROLE_*]), written once by render_init.
ROLE_FACE     = 0                   ; qword face record (text_face)
ROLE_FACE_ID  = 8                   ; u32 FACE_ID (family regular)
ROLE_BASELINE = 12                  ; u32 baseline below the line's top edge
ROLE_PPEM     = 16                  ; u32 16.16 pixels per em (glyph cache size)
ROLE_SIZE     = 24
; Label sizes.  Inter at 13 px/em is exactly 416/65536 px per unit
; (unitsPerEm 2048); its Latin ink spans -493..2042 units = -3.1..13.0 px,
; so the baseline sits 13 px below the label top.  Plex Serif at 16 px/em
; (unitsPerEm 1000) has Latin ink -246..978 units = -3.9..15.6 px, so its
; baseline sits 16 px below the top.  Victor Mono 1.5.6 at 14 px/em
; (unitsPerEm 1100) has ink -249..1044 units = -3.2..13.3 px over its mapped
; glyphs outside box drawing/blocks/geometric shapes (U+2500..U+25FF, which
; bleed into the line gap) and the stacked-diacritic capitals U+01D5..U+01DC
; (1110 units = 14.1 px), so its baseline sits 14 px below the top.
RENDER_SANS_PX       = 13
RENDER_SANS_BASELINE = 13
RENDER_SERIF_PX      = 16
RENDER_SERIF_BASELINE = 16
RENDER_MONO_PX       = 14
RENDER_MONO_BASELINE = 14

assert RENDER_MAX_TILES <= (1 shl 16)
assert RENDER_MAX_ITEMS <= (1 shl 16)
assert GE_SIZE mod 16 = 0

section '.text' executable

; edi = participants (the executor's workers, at least 1; the first call
; sizes the render slots).  Parse the built-in faces (text_faces_init),
; derive the role records from the regular face of each family and reset
; the glyph cache -> eax 0, or the frame memory, font_init or cache-context
; error.  Called once by the composition root before any frame.
render_init:
    push rbx
    call render_memory_init
    test eax, eax
    jnz .out
    call text_faces_init
    test eax, eax
    jnz .out
    lea rbx, [render_roles + TEXT_ROLE_SANS * ROLE_SIZE]
    mov edi, FACE_FAMILY_SANS * 4 + FACE_STYLE_REGULAR
    mov [rbx + ROLE_FACE_ID], edi
    call text_face
    mov [rbx + ROLE_FACE], rax
    mov dword [rbx + ROLE_PPEM], RENDER_SANS_PX shl 16
    mov dword [rbx + ROLE_BASELINE], RENDER_SANS_BASELINE
    lea rbx, [render_roles + TEXT_ROLE_SERIF * ROLE_SIZE]
    mov edi, FACE_FAMILY_SERIF * 4 + FACE_STYLE_REGULAR
    mov [rbx + ROLE_FACE_ID], edi
    call text_face
    mov [rbx + ROLE_FACE], rax
    mov dword [rbx + ROLE_PPEM], RENDER_SERIF_PX shl 16
    mov dword [rbx + ROLE_BASELINE], RENDER_SERIF_BASELINE
    lea rbx, [render_roles + TEXT_ROLE_MONO * ROLE_SIZE]
    mov edi, FACE_FAMILY_MONO * 4 + FACE_STYLE_REGULAR
    mov [rbx + ROLE_FACE_ID], edi
    call text_face
    mov [rbx + ROLE_FACE], rax
    mov dword [rbx + ROLE_PPEM], RENDER_MONO_PX shl 16
    mov dword [rbx + ROLE_BASELINE], RENDER_MONO_BASELINE
    mov rdi, [render_ts_base]       ; the coordinator's slot (slot 0)
    mov rdi, [rdi + TS_BUILD]
    mov esi, RENDER_BUILD_BYTES
    call glyph_cache_init
.out:
    pop rbx
    ret

; edi = participants.  Frame memory, allocated by the first render_init:
; the frame arena, the coordinator's line scratch and one render slot per
; participant, contiguous at render_ts_stride -> eax 0, or RENDER_E_NOMEM.
; Peak: 16 MiB arena + 1 MiB lines + participants x (TS_PAGES pages, about
; 81 KiB at 32-pixel tiles, + 4 MiB build scratch) + the label layout work
; (para_work_bytes(RENDER_LABEL_MAX), about 1.7 MiB).
render_memory_init:
    push rbx
    push r12
    push r13
    cmp qword [render_arena], 0
    jne .ok
    test edi, edi
    jz .nomem
    mov r13d, edi                   ; participants
    mov [render_participants], edi
    mov edi, RENDER_LINE_CAP * LINE_SIZE / 4096
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [render_lines], rax
    mov qword [render_ts_stride], (TS_PAGES * 4096 + RENDER_BUILD_BYTES)
    mov edi, TS_PAGES + RENDER_BUILD_BYTES / 4096
    imul edi, r13d
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [render_ts_base], rax
    mov r12, rax
    xor ebx, ebx
.slot:
    lea rax, [r12 + TS_PAGES * 4096]
    mov [r12 + TS_BUILD], rax
    lea rdi, [r12 + TS_TMPIMG]
    lea rsi, [r12 + TS_TMP]
    mov edx, GFX_TILE
    mov ecx, GFX_TILE
    mov r8d, IMG_FMT_PREMUL16
    mov r9d, GFX_TILE * GFX_TILE * 8
    call image_init_packed
    cmp eax, 1
    jne .nomem
    add r12, [render_ts_stride]
    inc ebx
    cmp ebx, r13d
    jb .slot
    mov edi, RENDER_ARENA_BYTES / 4096
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov rdi, rax
    mov esi, RENDER_ARENA_BYTES
    call arena_init
    mov [render_arena], rax
    ; label layout work (para_layout scratch, reused by every label)
    mov edi, RENDER_LABEL_MAX
    call para_work_bytes
    add rax, 4095
    shr rax, 12
    mov [render_label_pages], eax
    mov edi, eax
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [render_label_work], rax
.ok:
    xor eax, eax
    jmp .out
.nomem:
    mov eax, RENDER_E_NOMEM
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Start a frame.  The previous frame's render_execute has returned, so no
; worker still reads its glyph masks or frame arena: release their pins and
; reset the arena first.
render_begin:
    call glyph_cache_retire_frame
    mov dword [render_count], 0
    mov dword [render_damage_count], 0
    mov dword [render_overflow], 0
    mov dword [render_clip_active], 0
    mov dword [render_scene_active], 0
    mov dword [render_group_depth], 0
    mov dword [render_build_count], 0
    mov rdi, [render_arena]
    jmp arena_reset

; edi=x0, esi=y0, edx=x1, ecx=y1 (half-open)
paint_clip_set:
    cmp edx, edi
    jle .off
    cmp ecx, esi
    jle .off
    mov [render_clip_x0], edi
    mov [render_clip_y0], esi
    mov [render_clip_x1], edx
    mov [render_clip_y1], ecx
    mov dword [render_clip_active], 1
    ret
.off:
    mov dword [render_clip_active], 0
    ret

paint_clip_clear:
    mov dword [render_clip_active], 0
    ret

; rdi=item record.  PT_FLAG_CLIP and PT_CX0..PT_CY1 become the paint_clip_set
; rect intersected with the open clip groups' bounds (render_scene_*); the
; result may be empty.  Clobbers eax only.
paint_item_clip:
    and dword [rdi + PT_FLAGS], 0
    mov eax, [render_clip_active]
    or eax, [render_scene_active]
    jz .done
    or dword [rdi + PT_FLAGS], PT_FLAG_CLIP
    mov dword [rdi + PT_CX0], 0x80000000
    mov dword [rdi + PT_CY0], 0x80000000
    mov dword [rdi + PT_CX1], 0x7FFFFFFF
    mov dword [rdi + PT_CY1], 0x7FFFFFFF
    cmp dword [render_clip_active], 0
    je .scene
    mov eax, [render_clip_x0]
    mov [rdi + PT_CX0], eax
    mov eax, [render_clip_y0]
    mov [rdi + PT_CY0], eax
    mov eax, [render_clip_x1]
    mov [rdi + PT_CX1], eax
    mov eax, [render_clip_y1]
    mov [rdi + PT_CY1], eax
.scene:
    cmp dword [render_scene_active], 0
    je .done
    mov eax, [render_scene_x0]
    cmp eax, [rdi + PT_CX0]
    jle .sx0
    mov [rdi + PT_CX0], eax
.sx0:
    mov eax, [render_scene_y0]
    cmp eax, [rdi + PT_CY0]
    jle .sy0
    mov [rdi + PT_CY0], eax
.sy0:
    mov eax, [render_scene_x1]
    cmp eax, [rdi + PT_CX1]
    jge .sx1
    mov [rdi + PT_CX1], eax
.sx1:
    mov eax, [render_scene_y1]
    cmp eax, [rdi + PT_CY1]
    jge .done
    mov [rdi + PT_CY1], eax
.done:
    ret

; edi=x, esi=y, edx=w, ecx=h, r8d=color -> eax item or 0
paint_rect:
    push rbx
    mov r9d, PT_RECT
    call paint_add
    pop rbx
    ret

paint_blend:
    push rbx
    mov r9d, PT_BLEND
    call paint_add
    pop rbx
    ret

; EDI=x, ESI=top, RDX=UTF-8 bytes, ECX=straight ARGB, R8=length,
; R9D=TEXT_ROLE_*.  The label is a one-line paragraph (lib/text/paragraph
; para_layout: UAX #9 levels, script and style itemization with the
; para_fallback face chain down to Cozette, shaping per item, no wrapping)
; in the role's regular face and size, painted by paint_glyph_run with its
; baseline ROLE_BASELINE below the top.  The input record lives on the stack,
; the LAYOUT in the frame arena and the layout scratch in render_label_work
; (the coordinator's, reused by every label: para_layout's work is scratch
; only); the frame borrows the bytes only during this call.  -> eax 0 (an
; empty label paints nothing), or 1 when the frame overflowed
; (render_overflow set) or the label was rejected (longer than
; RENDER_LABEL_MAX bytes, or PARA_E_* from malformed font data).
PUL_RUN   = PARA_IN_BYTES               ; the label's single PARA_RUN
PUL_X     = PUL_RUN + PARA_RUN_BYTES
PUL_TOP   = PUL_X + 4
PUL_FRAME = (PUL_TOP + 4 + 15) and not 15
paint_utf8_label:
    push rbx
    push r12
    sub rsp, PUL_FRAME + 8
    xor eax, eax
    test r8, r8
    jz .out
    mov eax, 1
    cmp r8, RENDER_LABEL_MAX
    ja .out
    imul r9d, r9d, ROLE_SIZE
    lea rbx, [render_roles + r9]
    mov r12, r8
    mov [rsp + PUL_X], edi
    mov [rsp + PUL_TOP], esi
    mov [rsp + PARA_IN_TEXT], rdx
    mov [rsp + PARA_IN_LEN], r8d
    mov dword [rsp + PARA_IN_NRUNS], 1
    lea rax, [rsp + PUL_RUN]
    mov [rsp + PARA_IN_RUNS], rax
    mov [rax + PARA_RUN_END], r8d
    mov edx, [rbx + ROLE_FACE_ID]
    mov [rax + PARA_RUN_FACE], edx
    mov edx, [rbx + ROLE_PPEM]
    mov [rax + PARA_RUN_SIZE_PX], edx
    mov [rax + PARA_RUN_ARGB], ecx
    mov dword [rax + PARA_RUN_FLAGS], 0
    mov dword [rsp + PARA_IN_WIDTH], 0x7FFFFFFF ; one line
    mov dword [rsp + PARA_IN_ALIGN], PARA_ALIGN_LEFT
    mov dword [rsp + PARA_IN_DIR], PARA_DIR_AUTO
    mov dword [rsp + PARA_IN_BITMAP_ADVANCE], COZETTE_ADVANCE shl 6
    mov dword [rsp + PARA_IN_BITMAP_ASCENT], COZETTE_ASCENT shl 6
    mov dword [rsp + PARA_IN_BITMAP_DESCENT], COZETTE_DESCENT shl 6
    call text_face_table
    mov [rsp + PARA_IN_FACES], rax
    mov rdi, r12
    mov esi, 1
    call para_layout_bytes
    mov [rsp + PARA_IN_LAYOUT_CAP], eax
    mov rdi, rax
    mov esi, 16
    call render_alloc
    test rax, rax
    jz .overflow
    mov [rsp + PARA_IN_LAYOUT], rax
    mov rdi, rsp
    mov rsi, [render_label_work]
    mov edx, [render_label_pages]
    shl rdx, 12
    call para_layout
    test eax, eax
    jnz .rejected
    call text_face_table
    mov r8, rax
    mov rdi, [rsp + PARA_IN_LAYOUT]
    mov eax, [rdi + PARA_LAYOUT_LINES]
    mov eax, [rdi + rax + PARA_LINE_BASELINE]
    add eax, 32
    sar eax, 6                      ; the line's baseline, whole pixels
    mov ecx, [rsp + PUL_TOP]
    add ecx, [rbx + ROLE_BASELINE]
    sub ecx, eax                    ; the layout origin
    xor esi, esi
    mov edx, [rsp + PUL_X]
    call paint_glyph_run
    jmp .out
.rejected:
.overflow:
    mov eax, 1
.out:
    add rsp, PUL_FRAME + 8
    pop r12
    pop rbx
    ret

; Glyph runs
; ----------
; A PT_GLYPH_RUN item draws one colour's glyphs of one face instance and
; size: GRUN_HDR followed by GRUN_COUNT GG_SIZE records in the frame arena.
; Every lookup happens here on the coordinator: outline glyphs resolve to
; glyph cache entries (pinned until the next render_begin, so tile workers
; read their masks without locks) and Cozette glyphs to their strike record
; (GG_BITMAP).  The item box is the union of the glyphs' ink boxes.  The
; coordinator builds one run at a time (render_grun, render_grun_box).

; edi = glyph capacity, rsi = FONT record (0 for Cozette only), edx = 16.16
; pixels per em, ecx = straight ARGB -> rax run, or 0 with render_overflow
; set.  Opens the coordinator's current run.
grun_open:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov ebx, edi
    mov r12, rsi
    mov r13d, edx
    mov r14d, ecx
    mov eax, ebx
    imul rdi, rax, GG_SIZE
    add rdi, GRUN_HDR
    mov esi, 8
    call render_alloc
    test rax, rax
    jz .out
    mov [rax + GRUN_COLOR], r14d
    mov dword [rax + GRUN_COUNT], 0
    mov [rax + GRUN_FACE], r12
    mov [rax + GRUN_PPEM], r13d
    mov [render_grun], rax
    mov dword [render_grun_box + 0], 0x7FFFFFFF
    mov dword [render_grun_box + 4], 0x7FFFFFFF
    mov dword [render_grun_box + 8], 0x80000000
    mov dword [render_grun_box + 12], 0x80000000
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = glyph cache entry with ink, esi = origin x, edx = baseline y (whole
; pixels) -> appended to the current run.  Clobbers rax, rcx, r8-r10.
grun_add_mask:
    mov r8, [render_grun]
    mov eax, [r8 + GRUN_COUNT]
    imul rcx, rax, GG_SIZE
    lea rcx, [r8 + GRUN_HDR + rcx]
    inc dword [r8 + GRUN_COUNT]
    mov [rcx + GG_ENTRY], rdi
    mov eax, esi
    shl eax, 6
    mov [rcx + GG_X], eax
    mov eax, edx
    shl eax, 6
    mov [rcx + GG_Y], eax
    mov dword [rcx + GG_FLAGS], 0
    mov eax, esi
    add eax, [rdi + GE_X]
    mov ecx, edx
    add ecx, [rdi + GE_Y]
    mov r9d, eax
    add r9d, [rdi + GE_MASK + IMG_W]
    mov r10d, ecx
    add r10d, [rdi + GE_MASK + IMG_H]
    jmp grun_box

; rdi = Cozette record, esi = pen x, edx = baseline y -> appended to the
; current run (inkless records add nothing).  Clobbers rax, rcx, r8-r10.
grun_add_bitmap:
    cmp byte [rdi + 10], 0
    je .none
    cmp byte [rdi + 11], 0
    je .none
    mov r8, [render_grun]
    mov eax, [r8 + GRUN_COUNT]
    imul rcx, rax, GG_SIZE
    lea rcx, [r8 + GRUN_HDR + rcx]
    inc dword [r8 + GRUN_COUNT]
    mov [rcx + GG_ENTRY], rdi
    mov eax, esi
    shl eax, 6
    mov [rcx + GG_X], eax
    mov eax, edx
    shl eax, 6
    mov [rcx + GG_Y], eax
    mov dword [rcx + GG_FLAGS], GG_BITMAP
    movsx eax, byte [rdi + 8]
    add eax, esi
    movsx ecx, byte [rdi + 9]
    neg ecx
    add ecx, edx
    movzx r9d, byte [rdi + 10]
    add r9d, eax
    movzx r10d, byte [rdi + 11]
    add r10d, ecx
    jmp grun_box
.none:
    ret

; eax = x0, ecx = y0, r9d = x1, r10d = y1 -> render_grun_box grows to
; include them.
grun_box:
    cmp eax, [render_grun_box + 0]
    jge .x0
    mov [render_grun_box + 0], eax
.x0:
    cmp ecx, [render_grun_box + 4]
    jge .y0
    mov [render_grun_box + 4], ecx
.y0:
    cmp r9d, [render_grun_box + 8]
    jle .x1
    mov [render_grun_box + 8], r9d
.x1:
    cmp r10d, [render_grun_box + 12]
    jle .y1
    mov [render_grun_box + 12], r10d
.y1:
    ret

; Close the current run -> rax PT_GLYPH_RUN item, or 0 (no glyphs, or
; render_overflow set).
grun_close:
    push rbx
    mov rbx, [render_grun]
    xor eax, eax
    cmp dword [rbx + GRUN_COUNT], 0
    je .out
    mov edi, [render_grun_box + 0]
    mov esi, [render_grun_box + 4]
    mov edx, [render_grun_box + 8]
    sub edx, edi
    mov ecx, [render_grun_box + 12]
    sub ecx, esi
    mov r8d, [rbx + GRUN_COLOR]
    mov r9d, PT_GLYPH_RUN
    call paint_add
    test rax, rax
    jz .out
    mov [rax + PT_DATA], rbx
.out:
    pop rbx
    ret

; paint_glyph_run(rdi = PARA LAYOUT (lib/text/paragraph.inc), esi = line
; index, edx = x, ecx = y (device pixels of the layout origin), r8 = face
; table (FACE_SLOTS FONT records, text_face_table)) -> eax 0, or 1 when the
; frame overflowed (render_overflow set; an out-of-range line or a face
; missing from the table also sets it).
; Appends one PT_GLYPH_RUN per maximal sequence of the line's glyphs (visual
; order) sharing face, size and colour (the glyph's style run).  Outline
; glyphs sit on quarter-pixel pen positions (whole pixel + glyph cache
; subpixel bin, as paint_utf8_label); Cozette glyphs (FACE_COZETTE,
; PARA_GF_BITMAP; glyph id = scalar) and outlines the face cannot render
; (GLYPH_EUNUSABLE: U+FFFD) use the bitmap strike at the rounded pen.  The
; layout is read only during the call.  Text decorations (PARA_STYLE_*) are
; the block painter's paint_rect items.
PGR_LAYOUT = 0
PGR_FACES  = 8
PGR_X      = 16                     ; i32 26.6 layout origin
PGR_Y      = 20
PGR_GLYPHS = 24                     ; qword first glyph of the line
PGR_RUNS   = 32                     ; qword copied PARA_RUN array
PGR_END    = 40                     ; u32 end of the current group
PGR_ARGB   = 44
PGR_PPEM   = 48
PGR_FACE   = 52                     ; u32 FACE_ID of the group
PGR_BASE   = 56                     ; i32 baseline y, whole pixels
PGR_Q      = 60                     ; i32 quarter-pixel pen x
PGR_FRAME  = 72
paint_glyph_run:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, PGR_FRAME
    mov [rsp + PGR_LAYOUT], rdi
    mov [rsp + PGR_FACES], r8
    shl edx, 6
    mov [rsp + PGR_X], edx
    shl ecx, 6
    mov [rsp + PGR_Y], ecx
    cmp esi, [rdi + PARA_LAYOUT_NLINES]
    jae .invalid
    mov eax, [rdi + PARA_LAYOUT_LINES]
    add rax, rdi
    mov ecx, esi
    imul rcx, rcx, PARA_LINE_BYTES
    lea rbx, [rax + rcx]            ; line
    mov eax, [rdi + PARA_LAYOUT_GLYPHS]
    add rax, rdi
    mov ecx, [rbx + PARA_LINE_GLYPH]
    imul rcx, rcx, PARA_GLYPH_BYTES
    add rax, rcx
    mov [rsp + PGR_GLYPHS], rax
    mov eax, [rdi + PARA_LAYOUT_RUNS]
    add rax, rdi
    mov [rsp + PGR_RUNS], rax
    mov r12d, [rbx + PARA_LINE_NGLYPHS]
    xor r13d, r13d                  ; glyph index
.group:
    cmp r13d, r12d
    jae .ok
    imul rbp, r13, PARA_GLYPH_BYTES
    add rbp, [rsp + PGR_GLYPHS]
    movzx eax, byte [rbp + PARA_GLYPH_FACE]
    mov [rsp + PGR_FACE], eax
    movzx ecx, word [rbp + PARA_GLYPH_RUN]
    imul rcx, rcx, PARA_RUN_BYTES
    add rcx, [rsp + PGR_RUNS]
    mov eax, [rcx + PARA_RUN_ARGB]
    mov [rsp + PGR_ARGB], eax
    mov eax, [rcx + PARA_RUN_SIZE_PX]
    mov [rsp + PGR_PPEM], eax
    lea r14d, [r13 + 1]
.extent:
    cmp r14d, r12d
    jae .extent_done
    imul rdx, r14, PARA_GLYPH_BYTES
    add rdx, [rsp + PGR_GLYPHS]
    movzx eax, byte [rdx + PARA_GLYPH_FACE]
    cmp eax, [rsp + PGR_FACE]
    jne .extent_done
    movzx ecx, word [rdx + PARA_GLYPH_RUN]
    imul rcx, rcx, PARA_RUN_BYTES
    add rcx, [rsp + PGR_RUNS]
    mov eax, [rcx + PARA_RUN_ARGB]
    cmp eax, [rsp + PGR_ARGB]
    jne .extent_done
    mov eax, [rcx + PARA_RUN_SIZE_PX]
    cmp eax, [rsp + PGR_PPEM]
    jne .extent_done
    inc r14d
    jmp .extent
.extent_done:
    mov [rsp + PGR_END], r14d
    xor esi, esi
    mov eax, [rsp + PGR_FACE]
    cmp eax, FACE_COZETTE
    je .face_ready
    cmp eax, FACE_SLOTS
    jae .invalid
    mov rcx, [rsp + PGR_FACES]
    mov rsi, [rcx + rax*8]
    test rsi, rsi
    jz .invalid
.face_ready:
    mov r15, rsi                    ; FONT record, 0 = Cozette
    mov edi, r14d
    sub edi, r13d
    mov edx, [rsp + PGR_PPEM]
    mov ecx, [rsp + PGR_ARGB]
    call grun_open
    test rax, rax
    jz .overflow
.glyph:
    cmp r13d, [rsp + PGR_END]
    jae .close
    imul rbp, r13, PARA_GLYPH_BYTES
    add rbp, [rsp + PGR_GLYPHS]
    mov ebx, [rsp + PGR_X]
    add ebx, [rbp + PARA_GLYPH_X]   ; pen x, 26.6
    mov eax, [rsp + PGR_Y]
    add eax, [rbp + PARA_GLYPH_Y]
    add eax, 32
    sar eax, 6
    mov [rsp + PGR_BASE], eax
    test r15, r15
    jz .bitmap
    test byte [rbp + PARA_GLYPH_FLAGS], PARA_GF_BITMAP
    jnz .bitmap
    lea ecx, [rbx + 8]
    sar ecx, 4                      ; q = round(4 * pen x)
    mov [rsp + PGR_Q], ecx
    and ecx, 3
    mov rdi, r15
    mov esi, [rbp + PARA_GLYPH_ID]
    mov edx, [rsp + PGR_PPEM]
    call glyph_cache_get
    test rax, rax
    jz .miss
    cmp dword [rax + GE_BYTES], 0
    je .next
    mov rdi, rax
    mov esi, [rsp + PGR_Q]
    sar esi, 2
    mov edx, [rsp + PGR_BASE]
    call grun_add_mask
    jmp .next
.miss:
    cmp edx, GLYPH_EEXHAUSTED
    je .exhausted
    mov edi, 0xFFFD
    jmp .cozette
.bitmap:
    mov edi, [rbp + PARA_GLYPH_ID]
.cozette:
    call cozette_lookup
    test rax, rax
    jnz .cozette_found
    mov edi, 0xFFFD
    call cozette_lookup
.cozette_found:
    mov rdi, rax
    lea esi, [rbx + 32]
    sar esi, 6
    mov edx, [rsp + PGR_BASE]
    call grun_add_bitmap
.next:
    inc r13d
    jmp .glyph
.close:
    call grun_close
    cmp dword [render_overflow], 0
    jne .overflow
    jmp .group
.exhausted:
.invalid:
    mov dword [render_overflow], 1
.overflow:
    mov eax, 1
    jmp .out
.ok:
    xor eax, eax
.out:
    add rsp, PGR_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

include 'runtime/cozette_lookup.inc'

; edi=x, esi=y, edx=w, ecx=h, r8=source image, r9=&source rect -> rax item
; or 0.  The frame borrows the image and the rect until render_execute.
paint_image:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, r8
    mov r12, r9
    xor r8d, r8d
    mov r9d, PT_IMAGE
    call paint_add
    test rax, rax
    jz .out
    mov [rax + PT_DATA], rbx
    mov [rax + PT_AUX], r12
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi=x, esi=y, edx=w, ecx=h, r8d=color, r9d=kind -> rax item, or 0 with
; render_overflow set.  Content items join the open group's bounds; group
; markers get their box when the group closes.  Clobbers rax, rcx, rdx,
; rdi, rsi, r8-r11.
paint_add:
    mov eax, [render_count]
    cmp eax, RENDER_MAX_ITEMS
    jae .fail
    imul rax, PT_SIZE
    lea r10, [render_items + rax]
    mov [r10 + PT_KIND], r9d
    mov dword [r10 + PT_FLAGS], 0
    mov [r10 + PT_X], edi
    mov [r10 + PT_Y], esi
    mov [r10 + PT_W], edx
    mov [r10 + PT_H], ecx
    mov [r10 + PT_COLOR], r8d
    mov qword [r10 + PT_DATA], 0
    mov qword [r10 + PT_AUX], 0
    mov rdi, r10
    call paint_item_clip
    inc dword [render_count]
    cmp dword [render_group_depth], 0
    je .done
    lea eax, [r9 - PT_PUSH_CLIP]
    cmp eax, PT_POP_LAYER - PT_PUSH_CLIP
    jbe .done                       ; group markers
    push r10
    mov rdi, r10
    call group_include
    pop r10
.done:
    mov rax, r10
    ret
.fail:
    mov dword [render_overflow], 1
    xor eax, eax
    ret

; Clip and layer groups
; ---------------------
; paint_push_clip / paint_push_layer open a group that the matching pop
; closes; groups nest (RENDER_GROUP_DEPTH levels; clips and layers share
; the stack, so a pop must match the innermost push).  The coordinator
; tracks each open group's content bounds (box ∩ item clip of every content
; item); at the pop both markers get that box, so exactly the tiles some
; content touches process the group, and the bounds join the parent group.
; Inside a clip group every item's clip rect is also intersected with the
; clip path's bounds (render_scene_*), so content outside them is never
; binned with coverage the tile mask would zero.  Misuse (a pop without its
; push, a push past the depth, an open group at render_prepare) sets
; render_overflow: the frame fails explicitly.

; rdi = item -> its box ∩ item clip joins the innermost group's bounds.
; Clobbers rax, rcx, rdx, r8-r10.
group_include:
    movsxd rax, dword [rdi + PT_X]
    movsxd rcx, dword [rdi + PT_W]
    test rcx, rcx
    jle .none
    add rcx, rax
    movsxd rdx, dword [rdi + PT_Y]
    movsxd r8, dword [rdi + PT_H]
    test r8, r8
    jle .none
    add r8, rdx
    test dword [rdi + PT_FLAGS], PT_FLAG_CLIP
    jz .clipped
    movsxd r9, dword [rdi + PT_CX0]
    cmp rax, r9
    cmovl rax, r9
    movsxd r9, dword [rdi + PT_CY0]
    cmp rdx, r9
    cmovl rdx, r9
    movsxd r9, dword [rdi + PT_CX1]
    cmp rcx, r9
    cmovg rcx, r9
    movsxd r9, dword [rdi + PT_CY1]
    cmp r8, r9
    cmovg r8, r9
.clipped:
    mov r9d, 0x7FFFFFFF
    cmp rcx, r9
    cmovg rcx, r9
    cmp r8, r9
    cmovg r8, r9
    cmp rax, rcx
    jge .none
    cmp rdx, r8
    jge .none
    jmp group_union
.none:
    ret

; eax = x0, edx = y0, ecx = x1, r8d = y1 (non-empty) -> joined into the
; innermost open group's bounds.  Clobbers r9, r10.
group_union:
    mov r9d, [render_group_depth]
    dec r9d
    imul r9, r9, RG_SIZE
    lea r9, [render_groups + r9]
    mov r10d, [r9 + RG_UX0]
    cmp r10d, [r9 + RG_UX1]
    jge .set
    cmp eax, [r9 + RG_UX0]
    jge .x0
    mov [r9 + RG_UX0], eax
.x0:
    cmp edx, [r9 + RG_UY0]
    jge .y0
    mov [r9 + RG_UY0], edx
.y0:
    cmp ecx, [r9 + RG_UX1]
    jle .x1
    mov [r9 + RG_UX1], ecx
.x1:
    cmp r8d, [r9 + RG_UY1]
    jle .y1
    mov [r9 + RG_UY1], r8d
.y1:
    ret
.set:
    mov [r9 + RG_UX0], eax
    mov [r9 + RG_UY0], edx
    mov [r9 + RG_UX1], ecx
    mov [r9 + RG_UY1], r8d
    ret

; rdi = push marker item, esi = its kind -> a new innermost group with empty
; bounds and the current scene clip saved.
group_open:
    mov eax, [render_group_depth]
    imul rax, rax, RG_SIZE
    lea rcx, [render_groups + rax]
    mov [rcx + RG_KIND], esi
    mov rax, rdi
    lea rdx, [render_items]
    sub rax, rdx
    shr rax, PT_SHIFT
    mov [rcx + RG_ITEM], eax
    xor eax, eax
    mov [rcx + RG_UX0], eax
    mov [rcx + RG_UY0], eax
    mov [rcx + RG_UX1], eax
    mov [rcx + RG_UY1], eax
    mov eax, [render_scene_active]
    mov [rcx + RG_SACT], eax
    mov eax, [render_scene_x0]
    mov [rcx + RG_SX0], eax
    mov eax, [render_scene_y0]
    mov [rcx + RG_SY0], eax
    mov eax, [render_scene_x1]
    mov [rcx + RG_SX1], eax
    mov eax, [render_scene_y1]
    mov [rcx + RG_SY1], eax
    inc dword [render_group_depth]
    ret

; edi = push kind the innermost group must have, esi = pop marker kind ->
; rax pop marker item, or 0 with render_overflow set.
group_close:
    push rbx
    push r12
    push r13
    mov r12d, esi
    mov eax, [render_group_depth]
    test eax, eax
    jz .invalid
    dec eax
    imul rbx, rax, RG_SIZE
    lea rbx, [render_groups + rbx]
    cmp [rbx + RG_KIND], edi
    jne .invalid
    mov [render_group_depth], eax
    mov eax, [rbx + RG_SACT]
    mov [render_scene_active], eax
    mov eax, [rbx + RG_SX0]
    mov [render_scene_x0], eax
    mov eax, [rbx + RG_SY0]
    mov [render_scene_y0], eax
    mov eax, [rbx + RG_SX1]
    mov [render_scene_x1], eax
    mov eax, [rbx + RG_SY1]
    mov [render_scene_y1], eax
    ; the group's bounds become both markers' box
    mov eax, [rbx + RG_ITEM]
    shl rax, PT_SHIFT
    lea r13, [render_items + rax]
    mov edi, [rbx + RG_UX0]
    mov esi, [rbx + RG_UY0]
    mov edx, [rbx + RG_UX1]
    sub edx, edi
    mov ecx, [rbx + RG_UY1]
    sub ecx, esi
    mov [r13 + PT_X], edi
    mov [r13 + PT_Y], esi
    mov [r13 + PT_W], edx
    mov [r13 + PT_H], ecx
    mov r8d, [r13 + PT_COLOR]
    mov r9d, r12d
    call paint_add
    test rax, rax
    jz .out
    mov r13, rax
    cmp dword [render_group_depth], 0
    je .done
    mov eax, [rbx + RG_UX0]
    mov ecx, [rbx + RG_UX1]
    cmp eax, ecx
    jge .done
    mov edx, [rbx + RG_UY0]
    mov r8d, [rbx + RG_UY1]
    call group_union
.done:
    mov rax, r13
    jmp .out
.invalid:
    mov dword [render_overflow], 1
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; paint_push_clip(rdi=CLIP_ENTRY array, esi=entry count >= 1) -> rax
; PT_PUSH_CLIP item, or 0 with render_overflow set (no entries, an invalid
; rule, a path past RENDER_LINE_CAP lines, exhausted frame storage or the
; group depth).  Until the matching paint_pop_clip, every item (and every
; layer composite) is multiplied by the union coverage of the entries,
; 1 - prod(1 - a_i) over the entries' u8 coverages (each entry's path under
; its own transform and rule; graphics.inc CE_*).
paint_push_clip:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi                    ; entries
    mov r13d, esi                   ; count
    test r13d, r13d
    jz .invalid
    cmp dword [render_group_depth], RENDER_GROUP_DEPTH
    jae .invalid
    xor eax, eax
.check:
    imul rcx, rax, CE_SIZE
    cmp dword [r12 + rcx + CE_RULE], PATH_RULE_EVENODD
    ja .invalid
    inc eax
    cmp eax, r13d
    jb .check
    xor r14d, r14d                  ; chain head
    xor r15d, r15d                  ; chain tail
    xor ebp, ebp                    ; head box holds a non-empty entry
.entry:
    mov rdi, [r12 + CE_PATH]
    mov rsi, [r12 + CE_XFORM]
    call render_scene_path
    test rax, rax
    jz .fail
    mov ecx, [r12 + CE_RULE]
    mov [rax + SP_RULE], ecx
    test r14, r14
    jnz .link
    mov r14, rax
    mov r15, rax
    cmp dword [rax + SP_COUNT], 0
    setne bpl
    jmp .next
.link:
    mov [r15 + SP_NEXT], rax
    mov r15, rax
    cmp dword [rax + SP_COUNT], 0
    je .next
    test ebp, ebp
    jnz .union
    movdqu xmm0, [rax + SP_BOX]
    movdqu [r14 + SP_BOX], xmm0
    mov ebp, 1
    jmp .next
.union:
    mov ecx, [rax + SP_BOX + 0]
    cmp ecx, [r14 + SP_BOX + 0]
    jge @f
    mov [r14 + SP_BOX + 0], ecx
@@:
    mov ecx, [rax + SP_BOX + 4]
    cmp ecx, [r14 + SP_BOX + 4]
    jge @f
    mov [r14 + SP_BOX + 4], ecx
@@:
    mov ecx, [rax + SP_BOX + 8]
    cmp ecx, [r14 + SP_BOX + 8]
    jle @f
    mov [r14 + SP_BOX + 8], ecx
@@:
    mov ecx, [rax + SP_BOX + 12]
    cmp ecx, [r14 + SP_BOX + 12]
    jle .next
    mov [r14 + SP_BOX + 12], ecx
.next:
    add r12, CE_SIZE
    dec r13d
    jnz .entry
    mov r12, r14
    mov rdi, r12
    xor esi, esi
    mov edx, PT_PUSH_CLIP
    call scene_item
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rdi, rax
    mov esi, PT_PUSH_CLIP
    call group_open
    ; scene clip = the clip's bounds ∩ its own item clip (which already
    ; holds the enclosing scene clip)
    mov eax, [r12 + SP_BOX + 0]
    mov ecx, [r12 + SP_BOX + 4]
    mov edx, [r12 + SP_BOX + 8]
    mov r8d, [r12 + SP_BOX + 12]
    test dword [rbx + PT_FLAGS], PT_FLAG_CLIP
    jz .scene
    cmp eax, [rbx + PT_CX0]
    cmovl eax, [rbx + PT_CX0]
    cmp ecx, [rbx + PT_CY0]
    cmovl ecx, [rbx + PT_CY0]
    cmp edx, [rbx + PT_CX1]
    cmovg edx, [rbx + PT_CX1]
    cmp r8d, [rbx + PT_CY1]
    cmovg r8d, [rbx + PT_CY1]
.scene:
    mov [render_scene_x0], eax
    mov [render_scene_y0], ecx
    mov [render_scene_x1], edx
    mov [render_scene_y1], r8d
    mov dword [render_scene_active], 1
    mov rax, rbx
    jmp .out
.invalid:
    mov dword [render_overflow], 1
.fail:
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; -> rax PT_POP_CLIP item, or 0 with render_overflow set (no open clip
; group innermost).
paint_pop_clip:
    mov edi, PT_PUSH_CLIP
    mov esi, PT_POP_CLIP
    jmp group_close

; paint_push_layer(edi=opacity 0..255) -> rax PT_PUSH_LAYER item, or 0 with
; render_overflow set.  Items up to the matching paint_pop_layer composite
; into a transparent layer, which is then composited with that opacity
; (and the clips open at the push).
paint_push_layer:
    push rbx
    cmp edi, 255
    ja .invalid
    cmp dword [render_group_depth], RENDER_GROUP_DEPTH
    jae .invalid
    mov r8d, edi
    shl r8d, 24
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r9d, PT_PUSH_LAYER
    call paint_add
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, rax
    mov esi, PT_PUSH_LAYER
    call group_open
    mov rax, rbx
    jmp .out
.invalid:
    mov dword [render_overflow], 1
    xor eax, eax
.out:
    pop rbx
    ret

; -> rax PT_POP_LAYER item, or 0 with render_overflow set.
paint_pop_layer:
    mov edi, PT_PUSH_LAYER
    mov esi, PT_POP_LAYER
    jmp group_close

; rdi = BS paint -> eax 1 when strip_composite accepts it (SOLID, or a
; gradient / image pattern kind with a record).  Clobbers eax only.
paint_valid:
    mov eax, [rdi + BS_KIND]
    cmp eax, BLEND_SRC_SOLID
    je .yes
    cmp eax, BLEND_SRC_LINEAR
    jb .no
    cmp eax, BLEND_SRC_IMAGE
    ja .no
    cmp qword [rdi + BS_DATA], 0
    je .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; paint_fill(rdi=PATHREC, rsi=transform f32[6] or 0, edx=PATH_RULE_*,
; rcx=BS paint) -> rax PT_FILL item, or 0 (empty path, or render_overflow
; set for an invalid rule or paint, a path past RENDER_LINE_CAP lines, or
; an exhausted frame arena or item array).  The path is flattened (24/256 px)
; into the frame arena now; strips are built by render_prepare / the build
; jobs for the damaged tiles it meets.  The paint record is copied; a
; gradient or image pattern it points to is borrowed until render_execute
; returns.
paint_fill:
    push rbx
    push r12
    push r13
    mov ebx, edx
    mov r12, rcx
    mov r13, rdi
    cmp ebx, PATH_RULE_EVENODD
    ja .invalid
    mov rdi, r12
    call paint_valid
    test eax, eax
    jz .invalid
    mov rdi, r13
    call render_scene_path
    test rax, rax
    jz .fail
    mov rdi, rax
    mov esi, ebx
    mov rdx, r12
    call scene_fill
    jmp .out
.invalid:
    mov dword [render_overflow], 1
.fail:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; paint_stroke(rdi=PATHREC, rsi=transform f32[6] or 0, rdx=STROKE_STYLE,
; rcx=BS paint) -> rax PT_FILL item, or 0 (nothing to draw, or
; render_overflow set as for paint_fill and for stroke_expand errors).  The
; stroke is expanded in path space (lib/graphics/stroke.asm) with tolerance
; 0.09375 px / the transform's largest singular value, so the device
; outline stays within path_flatten's 24/256 px; its outline lines are transformed and filled with
; the nonzero rule.  A singular transform draws nothing.
PSK_STYLE = 0                       ; STK_SIZE copy of the style
PSK_STW   = 48                      ; STROKE_WORK
PSK_XFORM = 64
PSK_PAINT = 72
PSK_PATH  = 80
PSK_FRAME = 104
paint_stroke:
    push rbx
    push r12
    sub rsp, PSK_FRAME
    mov [rsp + PSK_XFORM], rsi
    mov [rsp + PSK_PAINT], rcx
    mov [rsp + PSK_PATH], rdi
    mov r12, rdx
    mov rdi, rcx
    call paint_valid
    test eax, eax
    jz .invalid
    mov rsi, r12
    mov rdi, rsp
    mov ecx, STK_SIZE
    rep movsb
    movsd xmm0, [render_f64_one]
    mov rsi, [rsp + PSK_XFORM]
    test rsi, rsi
    jz .scaled
    call transform_scale
.scaled:
    ucomisd xmm0, [render_f64_zero]
    jbe .none                       ; singular (or NaN): nothing visible
    movsd xmm1, [render_f64_stroke_tol]
    divsd xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    movss [rsp + PSK_STYLE + STK_TOLERANCE], xmm1
    mov rax, [render_lines]
    mov [rsp + PSK_STW + STW_LINES], rax
    mov dword [rsp + PSK_STW + STW_CAPACITY], RENDER_LINE_CAP
    mov dword [rsp + PSK_STW + STW_COUNT], 0
    lea rdi, [rsp + PSK_STW]
    mov rsi, [rsp + PSK_PATH]
    lea rdx, [rsp + PSK_STYLE]
    call stroke_expand
    test eax, eax
    jnz .invalid
    mov ebx, [rsp + PSK_STW + STW_COUNT]
    mov rsi, [rsp + PSK_XFORM]
    test rsi, rsi
    jz .lines
    mov rdi, [render_lines]
    mov edx, ebx
    call transform_lines
.lines:
    mov edi, ebx
    call render_scene_lines
    test rax, rax
    jz .fail
    mov rdi, rax
    mov esi, PATH_RULE_NONZERO
    mov rdx, [rsp + PSK_PAINT]
    call scene_fill
    jmp .out
.invalid:
    mov dword [render_overflow], 1
.none:
.fail:
    xor eax, eax
.out:
    add rsp, PSK_FRAME
    pop r12
    pop rbx
    ret

; rsi = f32 {a, b, c, d, e, f} -> xmm0 = largest singular value of the
; linear part (f64): sqrt((s + sqrt(s^2 - 4 det^2)) / 2), s = a^2 + b^2 +
; c^2 + d^2.  Clobbers xmm0-xmm5.
transform_scale:
    cvtss2sd xmm1, [rsi + TR_A]
    cvtss2sd xmm2, [rsi + TR_B]
    cvtss2sd xmm3, [rsi + TR_C]
    cvtss2sd xmm4, [rsi + TR_D]
    movapd xmm5, xmm1
    mulsd xmm5, xmm4                ; a d
    movapd xmm0, xmm2
    mulsd xmm0, xmm3
    subsd xmm5, xmm0                ; det
    mulsd xmm1, xmm1
    mulsd xmm2, xmm2
    mulsd xmm3, xmm3
    mulsd xmm4, xmm4
    addsd xmm1, xmm2
    addsd xmm3, xmm4
    addsd xmm1, xmm3                ; s
    mulsd xmm5, xmm5
    mulsd xmm5, [render_f64_four]   ; 4 det^2
    movapd xmm0, xmm1
    mulsd xmm0, xmm1
    subsd xmm0, xmm5
    maxsd xmm0, [render_f64_zero]
    sqrtsd xmm0, xmm0
    addsd xmm0, xmm1
    mulsd xmm0, [render_f64_half]
    sqrtsd xmm0, xmm0
    ret

; rdi = lines, edx = count, rsi = f32 {a, b, c, d, e, f} -> both end points
; of every line mapped to (a x + c y + e, b x + d y + f), f32.
transform_lines:
    test edx, edx
    jz .done
    movss xmm8, [rsi + TR_A]
    movss xmm9, [rsi + TR_B]
    movss xmm10, [rsi + TR_C]
    movss xmm11, [rsi + TR_D]
    movss xmm12, [rsi + TR_E]
    movss xmm13, [rsi + TR_F]
    mov ecx, edx
    add ecx, ecx                    ; points
.point:
    movss xmm0, [rdi]
    movss xmm1, [rdi + 4]
    movaps xmm2, xmm0
    mulss xmm2, xmm8
    movaps xmm3, xmm1
    mulss xmm3, xmm10
    addss xmm2, xmm3
    addss xmm2, xmm12
    mulss xmm0, xmm9
    mulss xmm1, xmm11
    addss xmm0, xmm1
    addss xmm0, xmm13
    movss [rdi], xmm2
    movss [rdi + 4], xmm0
    add rdi, 8
    dec ecx
    jnz .point
.done:
    ret

; paint_image_ex(rdi=IMAGE_DRAW) -> rax PT_FILL item, or 0 (zero opacity, a
; singular transform, nothing on screen, or render_overflow set for an
; invalid record or exhausted frame storage).  The source rect becomes a
; sub-image record and an IMAGE_PATTERN (filter ID_FILTER, pad extend,
; inverse transform) in the frame arena, and its quad is filled with that
; paint at the opacity; the image is borrowed until render_execute returns.
PIE_SEGS  = 0                       ; 5 PSEG records
PIE_PATH  = PIE_SEGS + 5 * PSEG_SIZE
PIE_PAINT = PIE_PATH + PATHREC_SIZE
PIE_FRAME = PIE_PAINT + BS_SIZE
paint_image_ex:
    push rbx
    push r12
    push r13
    sub rsp, PIE_FRAME
    mov rbx, rdi
    mov r12, [rbx + ID_IMAGE]
    mov rdi, r12
    call image_validate
    test eax, eax
    jz .invalid
    cmp dword [r12 + IMG_FORMAT], IMG_FMT_PREMUL16
    je .invalid
    mov rax, [r12 + IMG_PLANES]
    mov ecx, [rbx + ID_SRC_X1]
    cmp ecx, [rax + PLN_W]
    ja .invalid
    cmp [rbx + ID_SRC_X0], ecx
    jae .invalid
    mov ecx, [rbx + ID_SRC_Y1]
    cmp ecx, [rax + PLN_H]
    ja .invalid
    cmp [rbx + ID_SRC_Y0], ecx
    jae .invalid
    cmp dword [rbx + ID_FILTER], PAINT_FILTER_AREA
    ja .invalid
    mov eax, [rbx + ID_OPACITY]
    cmp eax, 255
    ja .invalid
    test eax, eax
    jz .none
    mov edi, IMG_SIZE + IP_SIZE
    mov esi, 16
    call render_alloc
    test rax, rax
    jz .fail
    mov r13, rax
    ; sub-image: the source record with plane 0 narrowed to the rect
    mov rdi, r13
    mov rsi, r12
    mov ecx, IMG_SIZE
    rep movsb
    mov edi, [r12 + IMG_FORMAT]
    call image_bpp
    mov r9d, eax
    mov r8, [r12 + IMG_PLANES]
    mov edx, [r8 + PLN_PITCH]
    mov ecx, [rbx + ID_SRC_Y0]
    imul rcx, rdx
    mov eax, [rbx + ID_SRC_X0]
    imul rax, r9
    add rcx, rax
    add rcx, [r8 + PLN_BASE]        ; first texel of the rect
    lea r10, [r13 + IMG_EMBED_PLANE]
    mov [r13 + IMG_PLANES], r10
    mov dword [r13 + IMG_PLANE_COUNT], 1
    mov [r10 + PLN_BASE], rcx
    sub rcx, [r13 + IMG_ALLOC_BASE]
    mov [r10 + PLN_OFFSET], ecx
    mov [r10 + PLN_PITCH], edx
    mov [r13 + IMG_PITCH], edx
    mov eax, [rbx + ID_SRC_X1]
    sub eax, [rbx + ID_SRC_X0]
    mov [r10 + PLN_W], eax
    mov [r13 + IMG_W], eax
    imul eax, r9d                   ; row bytes
    mov ecx, [rbx + ID_SRC_Y1]
    sub ecx, [rbx + ID_SRC_Y0]
    mov [r10 + PLN_H], ecx
    mov [r13 + IMG_H], ecx
    dec ecx
    imul rcx, rdx
    add rcx, rax
    mov [r10 + PLN_BYTES], rcx
    ; pattern: device -> sub-image texels
    lea rdi, [r13 + IMG_SIZE + IP_INV]
    lea rsi, [rbx + ID_XFORM]
    call transform2d_invert_f32
    test eax, eax
    jnz .none
    mov [r13 + IMG_SIZE + IP_IMAGE], r13
    mov eax, [rbx + ID_FILTER]
    mov [r13 + IMG_SIZE + IP_FILTER], eax
    mov dword [r13 + IMG_SIZE + IP_EXTEND], PAINT_EXTEND_PAD
    cvtsi2ss xmm0, dword [rbx + ID_SRC_X0]
    movss xmm1, [r13 + IMG_SIZE + IP_INV + TR_E]
    subss xmm1, xmm0
    movss [r13 + IMG_SIZE + IP_INV + TR_E], xmm1
    cvtsi2ss xmm0, dword [rbx + ID_SRC_Y0]
    movss xmm1, [r13 + IMG_SIZE + IP_INV + TR_F]
    subss xmm1, xmm0
    movss [r13 + IMG_SIZE + IP_INV + TR_F], xmm1
    ; the rect as a texel-space path, mapped by ID_XFORM
    lea rdi, [rsp + PIE_SEGS]
    xor eax, eax
    mov ecx, 5 * PSEG_SIZE / 8
    rep stosq
    cvtsi2ss xmm0, dword [rbx + ID_SRC_X0]
    cvtsi2ss xmm1, dword [rbx + ID_SRC_Y0]
    cvtsi2ss xmm2, dword [rbx + ID_SRC_X1]
    cvtsi2ss xmm3, dword [rbx + ID_SRC_Y1]
    mov dword [rsp + PIE_SEGS + 0 * PSEG_SIZE + PSEG_VERB], PSEG_MOVE
    movss [rsp + PIE_SEGS + 0 * PSEG_SIZE + PSEG_X1], xmm0
    movss [rsp + PIE_SEGS + 0 * PSEG_SIZE + PSEG_Y1], xmm1
    mov dword [rsp + PIE_SEGS + 1 * PSEG_SIZE + PSEG_VERB], PSEG_LINE
    movss [rsp + PIE_SEGS + 1 * PSEG_SIZE + PSEG_X1], xmm2
    movss [rsp + PIE_SEGS + 1 * PSEG_SIZE + PSEG_Y1], xmm1
    mov dword [rsp + PIE_SEGS + 2 * PSEG_SIZE + PSEG_VERB], PSEG_LINE
    movss [rsp + PIE_SEGS + 2 * PSEG_SIZE + PSEG_X1], xmm2
    movss [rsp + PIE_SEGS + 2 * PSEG_SIZE + PSEG_Y1], xmm3
    mov dword [rsp + PIE_SEGS + 3 * PSEG_SIZE + PSEG_VERB], PSEG_LINE
    movss [rsp + PIE_SEGS + 3 * PSEG_SIZE + PSEG_X1], xmm0
    movss [rsp + PIE_SEGS + 3 * PSEG_SIZE + PSEG_Y1], xmm3
    mov dword [rsp + PIE_SEGS + 4 * PSEG_SIZE + PSEG_VERB], PSEG_CLOSE
    lea rax, [rsp + PIE_SEGS]
    mov [rsp + PIE_PATH + PATHREC_SEGS], rax
    mov dword [rsp + PIE_PATH + PATHREC_COUNT], 5
    mov dword [rsp + PIE_PAINT + BS_KIND], BLEND_SRC_IMAGE
    mov eax, [rbx + ID_OPACITY]
    shl eax, 24
    mov [rsp + PIE_PAINT + BS_COLOR], eax
    lea rax, [r13 + IMG_SIZE]
    mov [rsp + PIE_PAINT + BS_DATA], rax
    mov qword [rsp + PIE_PAINT + BS_X], 0
    mov qword [rsp + PIE_PAINT + BS_COVER], 0
    lea rdi, [rsp + PIE_PATH]
    lea rsi, [rbx + ID_XFORM]
    mov edx, PATH_RULE_NONZERO
    lea rcx, [rsp + PIE_PAINT]
    call paint_fill
    jmp .out
.invalid:
    mov dword [render_overflow], 1
.none:
.fail:
    xor eax, eax
.out:
    add rsp, PIE_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; Scene paths
; -----------
; rdi = PATHREC, rsi = transform or 0 -> rax SCENE_PATH holding the
; flattened lines, or 0 with render_overflow set.
render_scene_path:
    sub rsp, 8
    mov rdx, [render_lines]
    mov ecx, RENDER_LINE_CAP
    call path_flatten
    test eax, eax
    jnz .fail
    mov edi, edx
    add rsp, 8
    jmp render_scene_lines
.fail:
    mov dword [render_overflow], 1
    xor eax, eax
    add rsp, 8
    ret

; edi = lines at [render_lines] -> rax SCENE_PATH with its own copy of the
; lines and SP_BOX = their bounds rounded outwards (clamped to the strip
; coordinate range), or 0 with render_overflow set.
render_scene_lines:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    mov edi, SP_SIZE
    mov esi, 16
    call render_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, rax
    xor eax, eax
    mov ecx, SP_SIZE / 8
    rep stosq
    mov [rbx + SP_COUNT], r12d
    test r12d, r12d
    jz .done
    mov edi, r12d
    shl rdi, 4
    mov esi, 16
    call render_alloc
    test rax, rax
    jz .out
    mov [rbx + SP_LINES], rax
    mov rdi, rax
    mov rsi, [render_lines]
    mov ecx, r12d
    shl rcx, 4
    rep movsb
    mov rsi, [rbx + SP_LINES]
    movss xmm0, [rsi + LINE_X0]
    movaps xmm1, xmm0
    movss xmm2, [rsi + LINE_Y0]
    movaps xmm3, xmm2
    mov ecx, r12d
.bounds:
    movss xmm4, [rsi + LINE_X0]
    minss xmm0, xmm4
    maxss xmm1, xmm4
    movss xmm4, [rsi + LINE_X1]
    minss xmm0, xmm4
    maxss xmm1, xmm4
    movss xmm4, [rsi + LINE_Y0]
    minss xmm2, xmm4
    maxss xmm3, xmm4
    movss xmm4, [rsi + LINE_Y1]
    minss xmm2, xmm4
    maxss xmm3, xmm4
    add rsi, LINE_SIZE
    dec ecx
    jnz .bounds
    lea rdi, [rbx + SP_BOX + 0]
    movaps xmm4, xmm0
    call box_floor
    lea rdi, [rbx + SP_BOX + 4]
    movaps xmm4, xmm2
    call box_floor
    lea rdi, [rbx + SP_BOX + 8]
    movaps xmm4, xmm1
    call box_ceil
    lea rdi, [rbx + SP_BOX + 12]
    movaps xmm4, xmm3
    call box_ceil
.done:
    mov rax, rbx
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; xmm4 = f32 coordinate -> dword [rdi] = floor / ceil of it clamped to
; [-2^23, 2^23] (exact in f64; NaN clamps to -2^23).  Clobbers eax,
; xmm4, xmm5.
box_floor:
    maxss xmm4, [render_f32_mlim]
    minss xmm4, [render_f32_lim]
    cvtss2sd xmm4, xmm4
    addsd xmm4, [render_f64_bias]
    cvttsd2si eax, xmm4
    sub eax, 1 shl 23
    mov [rdi], eax
    ret
box_ceil:
    maxss xmm4, [render_f32_mlim]
    minss xmm4, [render_f32_lim]
    cvtss2sd xmm4, xmm4
    movsd xmm5, [render_f64_bias]
    subsd xmm5, xmm4
    cvttsd2si eax, xmm5
    neg eax
    add eax, 1 shl 23
    mov [rdi], eax
    ret

; rdi = SCENE_PATH, esi = colour, edx = item kind -> rax item over SP_BOX
; with DATA = the scene path, or 0 with render_overflow set.
scene_item:
    push rbx
    mov rbx, rdi
    mov r8d, esi
    mov r9d, edx
    mov edi, [rbx + SP_BOX + 0]
    mov esi, [rbx + SP_BOX + 4]
    mov edx, [rbx + SP_BOX + 8]
    sub edx, edi
    mov ecx, [rbx + SP_BOX + 12]
    sub ecx, esi
    call paint_add
    test rax, rax
    jz .out
    mov [rax + PT_DATA], rbx
.out:
    pop rbx
    ret

; rdi = SCENE_PATH, esi = PATH_RULE_*, rdx = BS paint -> rax PT_FILL item.
scene_fill:
    mov [rdi + SP_RULE], esi
    movdqu xmm0, [rdx]
    movdqu [rdi + SP_PAINT], xmm0
    movdqu xmm0, [rdx + 16]
    movdqu [rdi + SP_PAINT + 16], xmm0
    mov esi, [rdx + BS_COLOR]
    mov edx, PT_FILL
    jmp scene_item

; rdi = bytes, rsi = alignment -> rax frame-arena block, or 0 with
; render_overflow set.  render_arena_lock serialises the coordinator and the
; build jobs (arena_alloc takes no lock).
render_alloc:
    push rbx
    mov rbx, rdi
.lock:
    mov eax, 1
    xchg [render_arena_lock], eax
    test eax, eax
    jz .locked
.spin:
    pause
    cmp dword [render_arena_lock], 0
    jne .spin
    jmp .lock
.locked:
    mov rdx, rsi
    mov rsi, rbx
    mov rdi, [render_arena]
    call arena_alloc
    mov dword [render_arena_lock], 0
    test rax, rax
    jnz .out
    mov dword [render_overflow], 1
.out:
    pop rbx
    ret

; rdi=image, rsi=damage map, edx=tiles_x, ecx=tiles_y -> eax 0 ok / 1 budget
render_frame:
    call render_prepare
    test eax, eax
    jnz .done
    jmp render_execute
.done:
    ret

; The BSP owns preparation, publication and completion of each frame.
;
; Binning is a two-pass counting sort (Cormen et al., CLRS 3rd ed. 8.2) over
; the items, O(items + dirty tiles + references) plus one masked damage-word
; scan per covered row segment.  Each item's box is clipped to the tile grid
; once; the dirty tiles in that rectangle come from the damage bits.
;   1. count: offsets[d]++ for every dirty tile d the item covers, then an
;      inclusive prefix sum turns offsets[d] into the end of d's list;
;   2. place: walking the items in reverse source order, each reference is
;      written at --offsets[d], so every list ends in source order and
;      offsets[d] finishes at its start (offsets[n] = total).
; A tile covers [t*T, t*T+T); an item covers [x, x+w) with the 32-bit sum, so
; it touches tiles [x >> S, ((x+w-1) >> S) + 1) (arithmetic shifts) when
; x+w > 0, clipped to the grid.
; rdi=image, rsi=damage map, edx=tiles_x, ecx=tiles_y -> eax 0 ok / 1 budget
render_prepare:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov [rsp + 0], rdi              ; image
    mov [rsp + 8], rsi              ; map
    mov [rsp + 16], edx             ; tiles x
    mov [rsp + 20], ecx             ; tiles y
    mov eax, edx
    mul ecx
    jc .budget
    test eax, eax
    jz .budget
    cmp eax, RENDER_MAX_TILES
    ja .budget
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [rsp + 80], rax
    cmp dword [render_overflow], 0
    jne .budget
    cmp dword [render_group_depth], 0
    je .balanced
    mov dword [render_overflow], 1  ; a clip or layer group was left open
    jmp .budget
.balanced:
    mov dword [render_damage_count], 0
    mov eax, [rsp + 16]             ; tiles x (rdtsc clobbered edx)
    add eax, 63
    shr eax, 6
    shl eax, 3
    mov [rsp + 28], eax             ; damage row bytes
    ; Dense list of dirty tiles in row-major order; zero their counts and
    ; map each to its dense index.  Clean tiles never touch either array.
    xor r12d, r12d                  ; ty
.ty:
    cmp r12d, [rsp + 20]
    jae .listed
    mov eax, [rsp + 28]
    imul eax, r12d
    add rax, [rsp + 8]
    mov [rsp + 32], rax             ; current row of damage words
    mov dword [rsp + 40], 0         ; x of the current word's first bit
.word:
    mov eax, [rsp + 40]
    cmp eax, [rsp + 16]
    jae .next_ty
    mov rdi, [rsp + 32]
    shr eax, 6
    mov r14, [rdi + rax*8]
.next_bit:
    test r14, r14
    jz .next_word
    bsf r13, r14
    lea rax, [r14 - 1]
    and r14, rax
    add r13d, [rsp + 40]
    cmp r13d, [rsp + 16]
    jae .next_ty                   ; remaining bits are row padding
    mov ecx, [render_damage_count]
    mov eax, r12d
    imul eax, [rsp + 16]
    add eax, r13d                   ; tile linear
    mov dword [render_offsets + rcx*4], 0
    mov [render_tiles_list + rcx*2], ax
    mov [render_tile_dense + rax*2], cx
    inc dword [render_damage_count]
    jmp .next_bit
.next_word:
    add dword [rsp + 40], 64
    jmp .word
.next_ty:
    inc r12d
    jmp .ty
.listed:
    mov dword [rsp + 56], 0         ; pass: 0 count, 1 place
.pass:
    xor r15d, r15d                  ; items visited
.item:
    cmp r15d, [render_count]
    jae .pass_done
    mov eax, r15d
    cmp dword [rsp + 56], 0
    je .item_index
    mov eax, [render_count]
    sub eax, r15d
    dec eax                         ; place walks in reverse source order
.item_index:
    mov [rsp + 60], eax             ; item index
    imul rax, PT_SIZE
    lea rdi, [render_items + rax]
    ; pass 0 records which dirty tiles each scene path meets
    mov qword [rsp + 64], 0
    cmp dword [rsp + 56], 0
    jne .tracked
    mov eax, [rdi + PT_KIND]
    cmp eax, PT_FILL
    je .track
    cmp eax, PT_PUSH_CLIP
    jne .tracked
.track:
    mov rax, [rdi + PT_DATA]
    mov [rsp + 64], rax
    mov dword [rax + SP_TX0], 0x7FFFFFFF
    mov dword [rax + SP_TY0], 0x7FFFFFFF
    mov dword [rax + SP_TX1], -1
    mov dword [rax + SP_TY1], -1
    mov dword [rax + SP_STATE], SP_IDLE
.tracked:
    ; columns [tx0, tx1)
    mov eax, [rdi + PT_X]
    mov edx, eax
    add edx, [rdi + PT_W]
    test edx, edx
    jle .item_next
    dec edx
    sar edx, GFX_TILE_SHIFT
    inc edx
    cmp edx, [rsp + 16]
    cmova edx, [rsp + 16]
    sar eax, GFX_TILE_SHIFT
    xor ecx, ecx
    test eax, eax
    cmovs eax, ecx
    cmp eax, edx
    jge .item_next
    mov [rsp + 48], eax             ; tx0
    mov [rsp + 52], edx             ; tx1
    ; rows [ty0, ty1) -> r12d, r13d
    mov eax, [rdi + PT_Y]
    mov edx, eax
    add edx, [rdi + PT_H]
    test edx, edx
    jle .item_next
    dec edx
    sar edx, GFX_TILE_SHIFT
    inc edx
    cmp edx, [rsp + 20]
    cmova edx, [rsp + 20]
    sar eax, GFX_TILE_SHIFT
    test eax, eax
    cmovs eax, ecx
    cmp eax, edx
    jge .item_next
    mov r12d, eax
    mov r13d, edx
.row:
    mov eax, [rsp + 28]
    imul eax, r12d
    add rax, [rsp + 8]
    mov [rsp + 32], rax             ; damage row
    mov ebx, [rsp + 48]
    shr ebx, 6                      ; word
.row_word:
    mov eax, ebx
    shl eax, 6
    mov edx, [rsp + 52]
    cmp eax, edx
    jae .row_next
    mov rsi, [rsp + 32]
    mov r14, [rsi + rbx*8]
    ; keep bits [tx0, tx1) of this word
    mov ecx, [rsp + 48]
    sub ecx, eax
    jbe .low_kept
    mov rsi, -1
    shl rsi, cl
    and r14, rsi
.low_kept:
    sub edx, eax
    cmp edx, 64
    jae .high_kept
    mov ecx, edx
    mov esi, 1
    shl rsi, cl
    dec rsi
    and r14, rsi
.high_kept:
    mov r10, [rsp + 64]
    test r10, r10
    jz .untracked
    test r14, r14
    jz .untracked
    bsf rcx, r14
    add ecx, eax
    cmp ecx, [r10 + SP_TX0]
    jge .tx0
    mov [r10 + SP_TX0], ecx
.tx0:
    bsr rcx, r14
    add ecx, eax
    cmp ecx, [r10 + SP_TX1]
    jle .tx1
    mov [r10 + SP_TX1], ecx
.tx1:
    cmp r12d, [r10 + SP_TY0]
    jge .ty0
    mov [r10 + SP_TY0], r12d
.ty0:
    cmp r12d, [r10 + SP_TY1]
    jle .untracked
    mov [r10 + SP_TY1], r12d
.untracked:
    mov r9d, r12d
    imul r9d, [rsp + 16]
    add r9d, eax                    ; tile linear of bit 0
.hit:
    test r14, r14
    jz .word_next
    bsf rcx, r14
    lea rax, [r14 - 1]
    and r14, rax
    add ecx, r9d
    movzx ecx, word [render_tile_dense + rcx*2]
    cmp dword [rsp + 56], 0
    jne .place
    inc dword [render_offsets + rcx*4]
    jmp .hit
.place:
    mov eax, [render_offsets + rcx*4]
    dec eax
    mov [render_offsets + rcx*4], eax
    mov edx, [rsp + 60]
    mov [render_refs + rax*2], dx
    jmp .hit
.word_next:
    inc ebx
    jmp .row_word
.row_next:
    inc r12d
    cmp r12d, r13d
    jb .row
.item_next:
    inc r15d
    jmp .item
.pass_done:
    cmp dword [rsp + 56], 0
    jne .counted
    ; inclusive prefix sum: offsets[d] = end of d's list
    mov ecx, [render_damage_count]
    xor eax, eax
    xor edx, edx
.prefix:
    cmp edx, ecx
    jae .summed
    add eax, [render_offsets + rdx*4]
    mov [render_offsets + rdx*4], eax
    inc edx
    jmp .prefix
.summed:
    cmp eax, RENDER_MAX_REFS
    ja .budget
    mov [render_offsets + rcx*4], eax
    mov dword [rsp + 56], 1
    jmp .pass
.counted:
    mov rdi, [rsp + 0]
    call render_plan_builds
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, [rsp + 80]
    add [render_prepare_tsc], rcx
    mov [render_job_begin_tsc], rax
    mov rax, [rsp + 0]
    mov [render_job_image], rax
    mov eax, [rsp + 16]
    mov [render_job_tiles_x], eax
    xor eax, eax
    jmp .out
.budget:
    mov eax, 1
.out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; Scene builds
; ------------
; rdi = target image.  After binning: every PT_FILL / PT_PUSH_CLIP scene
; path that meets a dirty tile gets its strip_build clip (the dirty tiles it
; meets ∩ its box ∩ its item clip ∩ the image) and state SP_PENDING; paths
; of at most RENDER_PARALLEL_LINES lines are built here on the coordinator,
; longer ones join render_build_list, the leading jobs of the frame's job
; cursor.  Untouched paths stay SP_IDLE and are never built.
render_plan_builds:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r14d, [rdi + IMG_W]
    mov r15d, [rdi + IMG_H]
    mov dword [render_build_count], 0
    mov r12, [render_ts_base]       ; coordinator: slot 0 (no graph runs)
    xor ebx, ebx
.item:
    cmp ebx, [render_count]
    jae .done
    mov eax, ebx
    shl rax, PT_SHIFT
    lea r13, [render_items + rax]
    inc ebx
    mov eax, [r13 + PT_KIND]
    cmp eax, PT_FILL
    je .path
    cmp eax, PT_PUSH_CLIP
    jne .item
.path:
    mov rbp, [r13 + PT_DATA]
    mov eax, [rbp + SP_TX0]
    cmp eax, [rbp + SP_TX1]
    jg .item
    ; x range
    movsxd rax, dword [rbp + SP_TX0]
    shl rax, GFX_TILE_SHIFT
    movsxd rcx, dword [rbp + SP_TX1]
    inc rcx
    shl rcx, GFX_TILE_SHIFT
    movsxd rdx, dword [r13 + PT_X]
    cmp rax, rdx
    cmovl rax, rdx
    movsxd r8, dword [r13 + PT_W]
    add rdx, r8
    cmp rcx, rdx
    cmovg rcx, rdx
    test dword [r13 + PT_FLAGS], PT_FLAG_CLIP
    jz .x_clipped
    movsxd rdx, dword [r13 + PT_CX0]
    cmp rax, rdx
    cmovl rax, rdx
    movsxd rdx, dword [r13 + PT_CX1]
    cmp rcx, rdx
    cmovg rcx, rdx
.x_clipped:
    cmp rcx, r14
    cmovg rcx, r14
    cmp rax, rcx
    jge .item
    mov [rbp + SP_BCLIP + 0], eax
    mov [rbp + SP_BCLIP + 8], ecx
    ; y range
    movsxd rax, dword [rbp + SP_TY0]
    shl rax, GFX_TILE_SHIFT
    movsxd rcx, dword [rbp + SP_TY1]
    inc rcx
    shl rcx, GFX_TILE_SHIFT
    movsxd rdx, dword [r13 + PT_Y]
    cmp rax, rdx
    cmovl rax, rdx
    movsxd r8, dword [r13 + PT_H]
    add rdx, r8
    cmp rcx, rdx
    cmovg rcx, rdx
    test dword [r13 + PT_FLAGS], PT_FLAG_CLIP
    jz .y_clipped
    movsxd rdx, dword [r13 + PT_CY0]
    cmp rax, rdx
    cmovl rax, rdx
    movsxd rdx, dword [r13 + PT_CY1]
    cmp rcx, rdx
    cmovg rcx, rdx
.y_clipped:
    cmp rcx, r15
    cmovg rcx, r15
    cmp rax, rcx
    jge .item
    mov [rbp + SP_BCLIP + 4], eax
    mov [rbp + SP_BCLIP + 12], ecx
.member:
    mov dword [rbp + SP_STATE], SP_PENDING
    cmp dword [rbp + SP_COUNT], RENDER_PARALLEL_LINES
    jbe .now
    mov eax, [render_build_count]
    cmp eax, RENDER_MAX_ITEMS       ; clip unions can hold more paths than
    jae .now                        ; items: build the rest here
    mov [render_build_list + rax*8], rbp
    inc dword [render_build_count]
    jmp .chain
.now:
    mov rdi, rbp
    mov rsi, r12
    call render_build_path
.chain:
    ; the next clip union entry: the head's tile range and build clip
    mov rax, [rbp + SP_NEXT]
    test rax, rax
    jz .item
    movdqu xmm0, [rbp + SP_TX0]
    movdqu [rax + SP_TX0], xmm0
    movdqu xmm0, [rbp + SP_BCLIP]
    movdqu [rax + SP_BCLIP], xmm0
    mov rbp, rax
    jmp .member
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = SP_PENDING scene path, rsi = render slot.  strip_build runs in the
; slot's scratch; the arrays the tiles read (strips, row index, the
; accumulator and alpha, carved in that order after the lines and tiles)
; are then copied into the frame arena, so the scratch is free for the next
; build.  -> SP_BUILT, or SP_FAILED with render_overflow set (strip budget
; or frame arena exhausted).
render_build_path:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rbx + SP_WORK]
    mov rsi, [r12 + TS_BUILD]
    mov edx, RENDER_BUILD_BYTES
    call strip_work_init
    lea rdi, [rbx + SP_WORK]
    mov rsi, [rbx + SP_LINES]
    mov edx, [rbx + SP_COUNT]
    mov ecx, [rbx + SP_RULE]
    lea r8, [rbx + SP_BCLIP]
    call strip_build
    test eax, eax
    jnz .fail
    cmp dword [rbx + SP_WORK + SW_STRIP_COUNT], 0
    je .built
    mov r12, [rbx + SP_WORK + SW_STRIPS]
    mov r13, [rbx + SP_WORK + SW_BUF]
    add r13, [rbx + SP_WORK + SW_USED]
    sub r13, r12                    ; bytes kept
    mov rdi, r13
    mov esi, 16
    call render_alloc
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, r12
    mov rcx, r13
    rep movsb
    mov [rbx + SP_WORK + SW_BUF], rax
    mov [rbx + SP_WORK + SW_CAP], r13
    mov [rbx + SP_WORK + SW_USED], r13
    sub rax, r12                    ; relocation
    add [rbx + SP_WORK + SW_STRIPS], rax
    add [rbx + SP_WORK + SW_ROWS], rax
    add [rbx + SP_WORK + SW_ACC], rax
    add [rbx + SP_WORK + SW_ALPHA], rax
    mov qword [rbx + SP_WORK + SW_LINES], 0
    mov qword [rbx + SP_WORK + SW_TILES], 0
.built:
    mov dword [rbx + SP_STATE], SP_BUILT
    jmp .out
.fail:
    mov dword [rbx + SP_STATE], SP_FAILED
    mov dword [render_overflow], 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Frame execution
; ---------------
; Serial: every build, then every dirty tile, on slot 0.  -> eax
; render_overflow (render_finish).
render_execute:
    push rbx
    push r12
    sub rsp, 8
    call glyph_cache_flush          ; the frame's queued glyph rasters
    test eax, eax
    jz .glyphs
    mov dword [render_overflow], 1
.glyphs:
    mov r12, [render_ts_base]
    xor ebx, ebx
.build:
    cmp ebx, [render_build_count]
    jae .tiles
    mov rdi, [render_build_list + rbx*8]
    mov rsi, r12
    call render_build_path
    inc ebx
    jmp .build
.tiles:
    xor ebx, ebx
.tile:
    cmp ebx, [render_damage_count]
    jae .done
    mov edi, ebx
    mov rsi, r12
    call render_tile_one
    inc ebx
    jmp .tile
.done:
    add rsp, 8
    pop r12
    pop rbx
    jmp render_finish

; After the frame's nodes ran (render_execute or the render_graph run):
; account the execution time -> eax render_overflow.
render_finish:
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [render_job_begin_tsc]
    add [render_exec_tsc], rax
    mov eax, [render_overflow]
    ret

; The prepared frame as a task graph for the executor (runtime/exec.inc),
; when it has enough independent work: at least two build or glyph nodes,
; or RENDER_GRAPH_TILES dirty tiles.  -> rax EXGRAPH (EXO_WAIT on
; render_graph_wait; run it with exec_run, then render_finish), or 0: run
; render_execute.  Nodes, in topological index order:
;   [0, B)        RN_BUILD     arg0 = build index (one long path)
;   [B, B+G)      RN_GLYPH     arg0 = glyph cache pending raster index
;   B+G (if > 0)  RN_JOIN      after every build and glyph, before tiles
;   then          RN_TILES     arg0 = first dense tile, arg1 = count (<= 8)
; all DAG_F_FRAME_PRIO.  The submitter's CPU is recorded: tiles drawn on any
; other CPU count in render_remote_tiles.
render_graph:
    push rbx
    push r12
    push r13
    call glyph_cache_pending
    mov r12d, eax                   ; G
    mov r13d, [render_build_count]  ; B
    lea ecx, [r12 + r13]
    cmp ecx, 2
    jae .build
    cmp dword [render_damage_count], RENDER_GRAPH_TILES
    jae .build
    xor eax, eax
    jmp .out
.build:
    mov eax, [gs:CPU_ID]
    mov [render_submit_cpu], eax
    lea ecx, [r12 + r13]            ; the join's index, B + G
    xor edx, edx                    ; node
    xor r8d, r8d                    ; successor slots used
    lea r9, [render_dag]
.pre:
    cmp edx, ecx
    jae .join
    mov eax, edx
    shl rax, 5
    mov r10d, RN_BUILD or (DAG_F_FRAME_PRIO shl 16)
    mov r11, rdx                    ; build index
    cmp edx, r13d
    jb .kind
    mov r10d, RN_GLYPH or (DAG_F_FRAME_PRIO shl 16)
    sub r11, r13                    ; glyph index
.kind:
    mov [r9 + rax + DAG_NODE_KIND], r10d
    mov dword [r9 + rax + DAG_NODE_NPRED], 0
    mov [r9 + rax + DAG_NODE_SUCC_OFF], r8d
    mov dword [r9 + rax + DAG_NODE_NSUCC], 1
    mov [r9 + rax + DAG_NODE_ARG0], r11
    mov [render_dag_succ + r8*4], ecx   ; -> the join node
    inc r8d
    inc edx
    jmp .pre
.join:
    mov ebx, [render_damage_count]
    add ebx, 7
    shr ebx, 3                      ; tile runs
    test ecx, ecx
    jz .runs
    mov eax, edx
    shl rax, 5
    mov dword [r9 + rax + DAG_NODE_KIND], RN_JOIN or (DAG_F_FRAME_PRIO shl 16)
    mov [r9 + rax + DAG_NODE_NPRED], ecx
    mov [r9 + rax + DAG_NODE_SUCC_OFF], r8d
    mov [r9 + rax + DAG_NODE_NSUCC], ebx
    lea r10d, [rdx + 1]             ; first tile run node
    xor r11d, r11d
.join_succ:
    cmp r11d, ebx
    jae .join_done
    lea eax, [r10 + r11]
    mov [render_dag_succ + r8*4], eax
    inc r8d
    inc r11d
    jmp .join_succ
.join_done:
    inc edx
.runs:
    test ecx, ecx
    setnz cl
    movzx ecx, cl                   ; tile runs wait for the join when B + G > 0
    xor r10d, r10d                  ; first dense tile of the run
.run:
    cmp r10d, [render_damage_count]
    jae .graph
    mov eax, edx
    shl rax, 5
    mov dword [r9 + rax + DAG_NODE_KIND], RN_TILES or (DAG_F_FRAME_PRIO shl 16)
    mov [r9 + rax + DAG_NODE_NPRED], ecx
    mov dword [r9 + rax + DAG_NODE_SUCC_OFF], 0
    mov dword [r9 + rax + DAG_NODE_NSUCC], 0
    mov [r9 + rax + DAG_NODE_ARG0], r10
    mov r11d, [render_damage_count]
    sub r11d, r10d
    cmp r11d, 8
    jbe .count
    mov r11d, 8
.count:
    mov [r9 + rax + DAG_NODE_ARG1], r11
    add r10d, r11d
    inc edx
    jmp .run
.graph:
    lea rax, [render_exgraph]
    mov [rax + EXG_NODES], r9
    lea rcx, [render_dag_succ]
    mov [rax + EXG_SUCC], rcx
    lea rcx, [render_dag_remaining]
    mov [rax + EXG_REMAINING], rcx
    mov [rax + EXG_NNODES], edx
    mov rcx, [render_ts_base]
    mov [rax + EXG_SCRATCH], rcx
    mov rcx, [render_ts_stride]
    mov [rax + EXG_STRIDE], rcx
    lea rcx, [render_node]
    mov [rax + EXG_RUN], rcx
    mov dword [rax + EXG_OWNER_KIND], EXO_WAIT
    lea rcx, [render_graph_wait]
    mov [rax + EXG_OWNER_REF], rcx
    mov qword [rax + EXG_CONT], 0
    mov dword [rax + EXG_NCELLS], 0
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Node runner of render_graph (EXG_RUN): rdi = graph, esi = node, rdx =
; the participant's render slot -> eax 0 (failures set render_overflow).
render_node:
    push rbx
    push r12
    push r13
    mov r12, rdx
    mov eax, esi
    shl rax, 5
    lea rbx, [render_dag + rax]
    movzx eax, word [rbx + DAG_NODE_KIND]
    cmp eax, RN_TILES
    je .tiles
    cmp eax, RN_GLYPH
    je .glyph
    cmp eax, RN_BUILD
    jne .out                        ; RN_JOIN orders only
    mov rax, [rbx + DAG_NODE_ARG0]
    mov rdi, [render_build_list + rax*8]
    mov rsi, r12
    call render_build_path
    jmp .out
.glyph:
    mov edi, [rbx + DAG_NODE_ARG0]
    mov rsi, [r12 + TS_BUILD]
    mov edx, RENDER_BUILD_BYTES
    call glyph_cache_raster
    test eax, eax
    jz .out
    mov dword [render_overflow], 1  ; the glyph is GS_UNUSABLE from the next frame
    jmp .out
.tiles:
    mov r13, [rbx + DAG_NODE_ARG0]
.tile:
    mov edi, r13d
    mov rsi, r12
    call render_tile_one
    inc r13
    mov rax, r13
    sub rax, [rbx + DAG_NODE_ARG0]
    cmp rax, [rbx + DAG_NODE_ARG1]
    jb .tile
    mov eax, [gs:CPU_ID]
    cmp eax, [render_submit_cpu]
    je .out
    mov rax, [rbx + DAG_NODE_ARG1]
    lock add [render_remote_tiles], rax
.out:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; Tile state per render slot (participant-private; GFX_TILE square buffers
; with their origin at the tile's top-left pixel).
; edi = dense job index, rsi = slot tile state.  Resolve geometry from the
; immutable damaged-tile list and draw the tile's references in order.
render_tile_one:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15, rsi
    mov r14d, [render_offsets + rdi*4]
    mov ebx, [render_offsets + rdi*4 + 4]
    movzx eax, word [render_tiles_list + rdi*2]
    xor edx, edx
    div dword [render_job_tiles_x]
    shl edx, GFX_TILE_SHIFT
    shl eax, GFX_TILE_SHIFT
    mov [r15 + TS_X0], edx
    mov [r15 + TS_RX0], edx
    mov [r15 + TS_Y0], eax
    mov [r15 + TS_RY0], eax
    mov r12, [render_job_image]
    mov [r15 + TS_IMAGE], r12
    add edx, GFX_TILE
    cmp edx, [r12 + IMG_W]
    cmova edx, [r12 + IMG_W]
    mov [r15 + TS_RX1], edx
    add eax, GFX_TILE
    cmp eax, [r12 + IMG_H]
    cmova eax, [r12 + IMG_H]
    mov [r15 + TS_RY1], eax
    mov rax, [r12 + IMG_PLANES]
    mov rcx, [rax + PLN_BASE]
    mov [r15 + TS_BASE], rcx
    mov ecx, [rax + PLN_PITCH]
    mov [r15 + TS_PITCH], ecx
    mov edi, [r12 + IMG_FORMAT]
    mov [r15 + TS_FMT], edi
    call image_bpp
    mov [r15 + TS_BPP], eax
    mov dword [r15 + TS_CLIPS], 0
    mov dword [r15 + TS_LAYERS], 0
    cmp ebx, RENDER_MAX_REFS
    ja .bad_refs
.ref:
    cmp r14d, ebx
    jae .done
    movzx eax, word [render_refs + r14*2]
    cmp eax, [render_count]
    jae .bad_refs
    shl rax, PT_SHIFT
    lea rsi, [render_items + rax]
    mov rdi, r15
    call draw_item
    inc r14d
    jmp .ref
.bad_refs:
    mov dword [render_overflow], 1
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Tile drawing
; ------------
; A tile draws its references in source order into the image while no
; group is open there.  Inside groups it keeps a stack of A8 clip masks and
; a stack of PREMUL16 layers (RENDER_GROUP_DEPTH each, worker-private in the
; render slot):
;   PT_PUSH_CLIP  mask = the union coverage of the entries (the first
;                 entry's coverage c, then each further entry's coverage a
;                 joins as 255 - round((255 - c)(255 - a) / 255)), multiplied
;                 (u8, round(a b / 255)) by the enclosing clip of the same
;                 layer level;
;   PT_PUSH_LAYER a transparent layer; its clip level starts empty, so clips
;                 open at the push apply once, when the layer composites;
;   PT_POP_LAYER  layer * opacity * (the level's clip coverage), source-over
;                 onto the layer below or the image (image_premul16_mul +
;                 BLEND_SRC_PREMUL).
; With a group open, every content item is reduced to a u8 coverage tile
; (rects, strip coverage, glyph masks, Cozette bits), multiplied by the
; level's clip mask, and blended with its paint through image_blend_span
; into the top layer or the image; images blit into a PREMUL16 tile first.
; Layers composite in linear premultiplied UNORM16, so nesting rounds only
; once per pop (mul16) and once at the 8-bit image.

; rdi = tile state -> rax the clip mask of the current layer level, or 0.
; Clobbers ecx.
ts_clip_top:
    mov ecx, [rdi + TS_CLIPS]
    test ecx, ecx
    jz .none
    mov eax, [rdi + TS_LAYERS]
    test eax, eax
    jz .top
    cmp ecx, [rdi + TS_LBASE + rax*4 - 4]
    jbe .none
.top:
    dec ecx
    imul rcx, rcx, GFX_TILE * GFX_TILE
    lea rax, [rdi + TS_CLIP + rcx]
    ret
.none:
    xor eax, eax
    ret

; rdi = tile state -> rax nonzero when content must be drawn through
; coverage (a layer or a clip of the current level is open).  Clobbers ecx.
ts_masked:
    mov eax, [rdi + TS_LAYERS]
    test eax, eax
    jnz .yes
    jmp ts_clip_top
.yes:
    ret

; rdi = tile state, esi = x, edx = y (inside the tile region) -> rax tile
; byte offset (y - TS_Y0) * GFX_TILE + x - TS_X0.  Clobbers edx.
ts_offset:
    mov eax, edx
    sub eax, [rdi + TS_Y0]
    imul eax, eax, GFX_TILE
    add eax, esi
    sub eax, [rdi + TS_X0]
    ret

; rdi = tile state, esi = x, edx = y -> rax first target byte, edx its
; IMG_FMT_* (the top layer, else the image).  Clobbers rcx.
ts_target:
    mov eax, [rdi + TS_LAYERS]
    test eax, eax
    jz .image
    dec eax
    imul rcx, rax, GFX_TILE * GFX_TILE * 8
    call ts_offset
    lea rax, [rcx + rax*8]
    lea rax, [rdi + TS_LAYER + rax]
    mov edx, IMG_FMT_PREMUL16
    ret
.image:
    mov eax, edx
    mov ecx, [rdi + TS_PITCH]
    imul rax, rcx
    mov ecx, [rdi + TS_BPP]
    imul ecx, esi
    add rax, rcx
    add rax, [rdi + TS_BASE]
    mov edx, [rdi + TS_FMT]
    ret

; rdi = tile state, rsi = tile buffer base, edx = bytes per pixel,
; rcx = rect {x0, x1, y0, y1} inside the tile region, r8d = byte value ->
; every rect byte of the buffer set to it.
ts_fill:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14, rcx
    mov r15d, r8d
    mov r9d, [r14 + 8]              ; y
.row:
    cmp r9d, [r14 + 12]
    jge .done
    mov rdi, rbx
    mov esi, [r14 + 0]
    mov edx, r9d
    call ts_offset
    imul rax, r13
    lea rdi, [r12 + rax]
    mov ecx, [r14 + 4]
    sub ecx, [r14 + 0]
    jle .done
    imul ecx, r13d
    mov eax, r15d
    rep stosb
    inc r9d
    jmp .row
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = tile state, rsi = rect {x0, x1, y0, y1} inside the tile region whose
; coverage tile (TS_COV) is filled, rdx = BS paint.  Multiplies the coverage
; by the level's clip mask and blends paint x coverage into the target rows
; (SOLID paints as BLEND_SRC_A8 spans, gradients and patterns with BS_COVER).
TCB_BS   = 0
TCB_X0   = 32
TCB_X1   = 36
TCB_Y    = 40
TCB_Y1   = 44
TCB_KIND = 48
tile_cov_blend:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov eax, [rsi + 0]
    mov [rsp + TCB_X0], eax
    mov eax, [rsi + 4]
    mov [rsp + TCB_X1], eax
    mov eax, [rsi + 8]
    mov [rsp + TCB_Y], eax
    mov eax, [rsi + 12]
    mov [rsp + TCB_Y1], eax
    movdqu xmm0, [rdx]
    movdqu [rsp + TCB_BS], xmm0
    movdqu xmm0, [rdx + 16]
    movdqu [rsp + TCB_BS + 16], xmm0
    mov eax, [rdx + BS_KIND]
    mov [rsp + TCB_KIND], eax
    cmp eax, BLEND_SRC_SOLID
    jne .kind
    mov dword [rsp + TCB_BS + BS_KIND], BLEND_SRC_A8
.kind:
    mov rdi, rbx
    call ts_clip_top
    mov rbp, rax
    mov r12d, [rsp + TCB_X1]
    sub r12d, [rsp + TCB_X0]
    jle .done
.row:
    mov edx, [rsp + TCB_Y]
    cmp edx, [rsp + TCB_Y1]
    jge .done
    mov rdi, rbx
    mov esi, [rsp + TCB_X0]
    call ts_offset
    lea r13, [rbx + TS_COV + rax]
    test rbp, rbp
    jz .covered
    lea r14, [rbp + rax]
    xor ecx, ecx
.mul:
    movzx eax, byte [r13 + rcx]
    movzx edx, byte [r14 + rcx]
    imul eax, edx
    add eax, 128
    mov edx, eax
    shr edx, 8
    add eax, edx
    shr eax, 8
    mov [r13 + rcx], al
    inc ecx
    cmp ecx, r12d
    jb .mul
.covered:
    cmp dword [rsp + TCB_KIND], BLEND_SRC_SOLID
    jne .paint
    mov [rsp + TCB_BS + BS_DATA], r13
    jmp .blend
.paint:
    mov [rsp + TCB_BS + BS_COVER], r13
    mov eax, [rsp + TCB_X0]
    mov [rsp + TCB_BS + BS_X], eax
    mov eax, [rsp + TCB_Y]
    mov [rsp + TCB_BS + BS_Y], eax
.blend:
    mov rdi, rbx
    mov esi, [rsp + TCB_X0]
    mov edx, [rsp + TCB_Y]
    call ts_target
    mov rdi, rax
    mov esi, r12d
    lea rcx, [rsp + TCB_BS]
    call image_blend_span
    inc dword [rsp + TCB_Y]
    jmp .row
.done:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = tile state, rsi = rect {x0, x1, y0, y1} inside the tile region,
; rdx = PREMUL16 tile buffer (GFX_TILE pitch, tile origin), ecx = opacity ->
; the buffer rows scaled by opacity and the level's clip coverage, then
; composited source-over into the target (BLEND_SRC_PREMUL).
TPB_BS = 0
TPB_X0 = 32
TPB_X1 = 36
TPB_Y  = 40
TPB_Y1 = 44
TPB_OP = 48
tile_premul_blend:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov r15, rdx
    mov [rsp + TPB_OP], ecx
    mov eax, [rsi + 0]
    mov [rsp + TPB_X0], eax
    mov eax, [rsi + 4]
    mov [rsp + TPB_X1], eax
    mov eax, [rsi + 8]
    mov [rsp + TPB_Y], eax
    mov eax, [rsi + 12]
    mov [rsp + TPB_Y1], eax
    mov dword [rsp + TPB_BS + BS_KIND], BLEND_SRC_PREMUL
    mov rdi, rbx
    call ts_clip_top
    mov rbp, rax
    mov r12d, [rsp + TPB_X1]
    sub r12d, [rsp + TPB_X0]
    jle .done
.row:
    mov edx, [rsp + TPB_Y]
    cmp edx, [rsp + TPB_Y1]
    jge .done
    mov rdi, rbx
    mov esi, [rsp + TPB_X0]
    call ts_offset
    lea r13, [r15 + rax*8]
    xor r14d, r14d
    test rbp, rbp
    jz .scale
    lea r14, [rbp + rax]
.scale:
    mov ecx, [rsp + TPB_OP]
    test r14, r14
    jnz .mul
    cmp ecx, 255
    je .blend
.mul:
    mov rdi, r13
    mov esi, r12d
    mov rdx, r14
    call image_premul16_mul
.blend:
    mov [rsp + TPB_BS + BS_DATA], r13
    mov rdi, rbx
    mov esi, [rsp + TPB_X0]
    mov edx, [rsp + TPB_Y]
    call ts_target
    mov rdi, rax
    mov esi, r12d
    lea rcx, [rsp + TPB_BS]
    call image_blend_span
    inc dword [rsp + TPB_Y]
    jmp .row
.done:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = tile state, rsi = A8 mask image, edx = x, ecx = y (its top-left
; pixel), r8d = straight ARGB, r9 = clip {x0, x1, y0, y1} inside the tile
; region.  Direct: image_blend_mask; masked: the mask becomes the coverage.
TGM_RECT  = 0
TGM_BS    = 16
TGM_X     = 48
TGM_Y     = 52
TGM_FRAME = 64
tile_glyph_mask:
    push rbx
    push r12
    push r13
    sub rsp, TGM_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov r13, r9
    mov [rsp + TGM_X], edx
    mov [rsp + TGM_Y], ecx
    mov dword [rsp + TGM_BS + BS_KIND], BLEND_SRC_SOLID
    mov [rsp + TGM_BS + BS_COLOR], r8d
    call ts_masked
    test rax, rax
    jnz .masked
    mov rdi, [rbx + TS_IMAGE]
    mov esi, [rsp + TGM_X]
    mov edx, [rsp + TGM_Y]
    mov rcx, r12
    mov r8d, [rsp + TGM_BS + BS_COLOR]
    mov r9, r13
    call image_blend_mask
    jmp .out
.masked:
    mov eax, [rsp + TGM_X]
    mov ecx, eax
    add ecx, [r12 + IMG_W]
    cmp eax, [r13 + 0]
    cmovl eax, [r13 + 0]
    cmp ecx, [r13 + 4]
    cmovg ecx, [r13 + 4]
    cmp eax, ecx
    jge .out
    mov [rsp + TGM_RECT + 0], eax
    mov [rsp + TGM_RECT + 4], ecx
    mov eax, [rsp + TGM_Y]
    mov ecx, eax
    add ecx, [r12 + IMG_H]
    cmp eax, [r13 + 8]
    cmovl eax, [r13 + 8]
    cmp ecx, [r13 + 12]
    cmovg ecx, [r13 + 12]
    cmp eax, ecx
    jge .out
    mov [rsp + TGM_RECT + 8], eax
    mov [rsp + TGM_RECT + 12], ecx
    mov r13d, eax                   ; row
.row:
    cmp r13d, [rsp + TGM_RECT + 12]
    jge .blend
    mov rdi, rbx
    mov esi, [rsp + TGM_RECT + 0]
    mov edx, r13d
    call ts_offset
    lea rdi, [rbx + TS_COV + rax]
    mov rax, [r12 + IMG_PLANES]
    mov ecx, r13d
    sub ecx, [rsp + TGM_Y]
    mov edx, [rax + PLN_PITCH]
    imul rcx, rdx
    add rcx, [rax + PLN_BASE]
    mov eax, [rsp + TGM_RECT + 0]
    sub eax, [rsp + TGM_X]
    lea rsi, [rcx + rax]
    mov ecx, [rsp + TGM_RECT + 4]
    sub ecx, [rsp + TGM_RECT + 0]
    rep movsb
    inc r13d
    jmp .row
.blend:
    mov rdi, rbx
    lea rsi, [rsp + TGM_RECT]
    lea rdx, [rsp + TGM_BS]
    call tile_cov_blend
.out:
    add rsp, TGM_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; rdi = tile state, rsi = Cozette record, edx = pen x, ecx = baseline y,
; r8d = straight ARGB, r9 = clip {x0, x1, y0, y1} inside the tile region.
; The strike's bits become coverage 255 and blend with the colour.
TCZ_RECT  = 0
TCZ_BS    = 16
TCZ_PEN   = 48
TCZ_BASE  = 52
TCZ_FRAME = 64
tile_cozette:
    push rbx
    push r12
    push r13
    sub rsp, TCZ_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov [rsp + TCZ_PEN], edx
    mov [rsp + TCZ_BASE], ecx
    mov dword [rsp + TCZ_BS + BS_KIND], BLEND_SRC_SOLID
    mov [rsp + TCZ_BS + BS_COLOR], r8d
    movsx eax, byte [r12 + 8]
    add eax, edx
    movzx edx, byte [r12 + 10]
    add edx, eax
    cmp eax, [r9 + 0]
    cmovl eax, [r9 + 0]
    cmp edx, [r9 + 4]
    cmovg edx, [r9 + 4]
    cmp eax, edx
    jge .out
    mov [rsp + TCZ_RECT + 0], eax
    mov [rsp + TCZ_RECT + 4], edx
    movsx eax, byte [r12 + 9]
    neg eax
    add eax, ecx
    movzx edx, byte [r12 + 11]
    add edx, eax
    cmp eax, [r9 + 8]
    cmovl eax, [r9 + 8]
    cmp edx, [r9 + 12]
    cmovg edx, [r9 + 12]
    cmp eax, edx
    jge .out
    mov [rsp + TCZ_RECT + 8], eax
    mov [rsp + TCZ_RECT + 12], edx
    mov rdi, rbx
    lea rsi, [rbx + TS_COV]
    mov edx, 1
    lea rcx, [rsp + TCZ_RECT]
    xor r8d, r8d
    call ts_fill
    mov rdi, rbx
    mov esi, [rsp + TCZ_RECT + 0]
    mov edx, [rsp + TCZ_RECT + 8]
    call ts_offset
    lea rdi, [rbx + TS_COV + rax]
    mov esi, GFX_TILE
    mov rdx, r12
    mov ecx, [r12 + 4]
    lea rax, [cozette_bitmaps]
    add rcx, rax
    mov r8d, [rsp + TCZ_PEN]
    mov r9d, [rsp + TCZ_BASE]
    lea rax, [rsp + TCZ_RECT]
    push rax
    push rax                        ; argument slot, 16-byte alignment
    call cozette_coverage
    add rsp, 16
    mov rdi, rbx
    lea rsi, [rsp + TCZ_RECT]
    lea rdx, [rsp + TCZ_BS]
    call tile_cov_blend
.out:
    add rsp, TCZ_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; rdi = tile state, rsi = item.  Draws the item's part inside the tile
; region (tile ∩ image ∩ item clip); group markers update the tile's stacks.
DI_CLIP   = 8                       ; {x0, x1, y0, y1}
DI_MASKED = 100
DI_TS     = 104
draw_item:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 112
    mov [rsp + DI_TS], rdi
    mov r12, [rdi + TS_IMAGE]
    mov r13, rsi
    mov eax, [rdi + TS_RX0]
    mov [rsp + 8], eax
    mov eax, [rdi + TS_RX1]
    mov [rsp + 12], eax
    mov eax, [rdi + TS_RY0]
    mov [rsp + 16], eax
    mov eax, [rdi + TS_RY1]
    mov [rsp + 20], eax
    mov eax, [r13 + PT_KIND]
    cmp eax, PT_PUSH_CLIP
    je .push_clip
    cmp eax, PT_POP_CLIP
    je .pop_clip
    cmp eax, PT_PUSH_LAYER
    je .push_layer
    cmp eax, PT_POP_LAYER
    je .pop_layer
    test dword [r13 + PT_FLAGS], PT_FLAG_CLIP
    jz .clip_ready
    mov eax, [r13 + PT_CX0]
    cmp [rsp + 8], eax
    jge .clip_x0
    mov [rsp + 8], eax
.clip_x0:
    mov eax, [r13 + PT_CY0]
    cmp [rsp + 16], eax
    jge .clip_y0
    mov [rsp + 16], eax
.clip_y0:
    mov eax, [r13 + PT_CX1]
    cmp [rsp + 12], eax
    jle .clip_x1
    mov [rsp + 12], eax
.clip_x1:
    mov eax, [r13 + PT_CY1]
    cmp [rsp + 20], eax
    jle .clip_ready
    mov [rsp + 20], eax
.clip_ready:
    mov eax, [rsp + 8]
    cmp eax, [rsp + 12]
    jge .done
    mov eax, [rsp + 16]
    cmp eax, [rsp + 20]
    jge .done
    mov rdi, [rsp + DI_TS]
    call ts_masked
    mov [rsp + DI_MASKED], eax
    mov eax, [r13 + PT_KIND]
    cmp eax, PT_RECT
    je .rect
    cmp eax, PT_BLEND
    je .blend
    cmp eax, PT_FILL
    je .fill
    cmp eax, PT_GLYPH_RUN
    je .glyph_run
    cmp eax, PT_IMAGE
    je .image
    jmp .done
.rect:
    mov esi, [r13 + PT_X]
    mov edx, [r13 + PT_Y]
    mov ecx, [r13 + PT_W]
    mov r8d, [r13 + PT_H]
    mov r9d, [rsp + 8]
    mov r10d, [rsp + 16]
    mov r11d, [rsp + 12]
    mov ebx, [rsp + 20]
    call clip_to_tile
    test ecx, ecx
    jle .done
    test r8d, r8d
    jle .done
    mov r9d, [r13 + PT_COLOR]
    cmp dword [rsp + DI_MASKED], 0
    jne .rect_masked
    mov rdi, r12
    call image_fill_image
    jmp .done
.rect_masked:
    or r9d, 0xFF000000              ; a fill is opaque
    jmp .solid_rect
.blend:
    mov esi, [r13 + PT_X]
    mov edx, [r13 + PT_Y]
    mov ecx, [r13 + PT_W]
    mov r8d, [r13 + PT_H]
    mov r9d, [rsp + 8]
    mov r10d, [rsp + 16]
    mov r11d, [rsp + 12]
    mov ebx, [rsp + 20]
    call clip_to_tile
    test ecx, ecx
    jle .done
    test r8d, r8d
    jle .done
    mov r9d, [r13 + PT_COLOR]
    cmp dword [rsp + DI_MASKED], 0
    jne .solid_rect
    mov rdi, r12
    call image_blend_image
    jmp .done
.solid_rect:
    ; esi, edx, ecx, r8d = rect inside the region, r9d = colour
    mov [rsp + 32], esi
    add ecx, esi
    mov [rsp + 36], ecx
    mov [rsp + 40], edx
    add r8d, edx
    mov [rsp + 44], r8d
    mov dword [rsp + 48 + BS_KIND], BLEND_SRC_SOLID
    mov [rsp + 48 + BS_COLOR], r9d
    mov rdi, [rsp + DI_TS]
    lea rsi, [rdi + TS_COV]
    mov edx, 1
    lea rcx, [rsp + 32]
    mov r8d, 255
    call ts_fill
    mov rdi, [rsp + DI_TS]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 48]
    call tile_cov_blend
    jmp .done
.fill:
    mov rbx, [r13 + PT_DATA]
    cmp dword [rbx + SP_STATE], SP_BUILT
    jne .done
    ; region as strip rect {x0, y0, x1, y1} at rsp + 32
    mov eax, [rsp + 8]
    mov [rsp + 32], eax
    mov eax, [rsp + 16]
    mov [rsp + 36], eax
    mov eax, [rsp + 12]
    mov [rsp + 40], eax
    mov eax, [rsp + 20]
    mov [rsp + 44], eax
    cmp dword [rsp + DI_MASKED], 0
    jne .fill_masked
    lea rdi, [rbx + SP_WORK]
    mov rsi, r12
    lea rdx, [rbx + SP_PAINT]
    lea rcx, [rsp + 32]
    call strip_composite
    jmp .done
.fill_masked:
    mov rdi, [rsp + DI_TS]
    mov esi, [rsp + 8]
    mov edx, [rsp + 16]
    call ts_offset
    mov rsi, [rsp + DI_TS]
    lea rsi, [rsi + TS_COV + rax]
    lea rdi, [rbx + SP_WORK]
    mov edx, GFX_TILE
    lea rcx, [rsp + 32]
    call strip_coverage
    mov rdi, [rsp + DI_TS]
    lea rsi, [rsp + 8]
    lea rdx, [rbx + SP_PAINT]
    call tile_cov_blend
    jmp .done
.glyph_run:
    mov r14, [r13 + PT_DATA]
    xor r15d, r15d
.gr_glyph:
    cmp r15d, [r14 + GRUN_COUNT]
    jae .done
    imul rbx, r15, GG_SIZE
    lea rbx, [r14 + GRUN_HDR + rbx]
    inc r15d
    mov rsi, [rbx + GG_ENTRY]
    mov edx, [rbx + GG_X]
    sar edx, 6
    mov ecx, [rbx + GG_Y]
    sar ecx, 6
    mov r8d, [r14 + GRUN_COLOR]
    lea r9, [rsp + 8]
    mov rdi, [rsp + DI_TS]
    test dword [rbx + GG_FLAGS], GG_BITMAP
    jnz .gr_bitmap
    add edx, [rsi + GE_X]
    add ecx, [rsi + GE_Y]
    cmp edx, [rsp + 12]
    jge .gr_glyph
    cmp ecx, [rsp + 20]
    jge .gr_glyph
    mov eax, edx
    add eax, [rsi + GE_MASK + IMG_W]
    cmp eax, [rsp + 8]
    jle .gr_glyph
    mov eax, ecx
    add eax, [rsi + GE_MASK + IMG_H]
    cmp eax, [rsp + 16]
    jle .gr_glyph
    call tile_glyph_mask
    jmp .gr_glyph
.gr_bitmap:
    call tile_cozette
    jmp .gr_glyph
.image:
    mov rsi, [r13 + PT_DATA]
    test rsi, rsi
    jz .done
    mov rax, [r13 + PT_AUX]
    test rax, rax
    jz .done
    mov [rsp + 32], r12             ; BL_DST
    mov [rsp + 40], rsi             ; BL_SRC
    mov eax, [r13 + PT_X]
    mov [rsp + 48], eax
    mov eax, [r13 + PT_Y]
    mov [rsp + 52], eax
    mov eax, [r13 + PT_W]
    mov [rsp + 56], eax
    mov eax, [r13 + PT_H]
    mov [rsp + 60], eax
    mov rax, [r13 + PT_AUX]
    mov ecx, [rax + 0]
    mov [rsp + 64], ecx
    mov ecx, [rax + 4]
    mov [rsp + 68], ecx
    mov ecx, [rax + 8]
    mov [rsp + 72], ecx
    mov ecx, [rax + 12]
    mov [rsp + 76], ecx
    mov eax, [rsp + 8]
    mov [rsp + 80], eax
    mov eax, [rsp + 16]
    mov [rsp + 84], eax
    mov eax, [rsp + 12]
    mov [rsp + 88], eax
    mov eax, [rsp + 20]
    mov [rsp + 92], eax
    cmp dword [rsp + DI_MASKED], 0
    jne .image_masked
    lea rdi, [rsp + 32]
    call image_blit
    jmp .done
.image_masked:
    ; blit into the slot's transparent PREMUL16 tile (tile coordinates),
    ; then composite it through the level's clip
    mov rbx, [rsp + DI_TS]
    lea rax, [rbx + TS_TMPIMG]
    mov [rsp + 32], rax
    mov eax, [rbx + TS_X0]
    sub [rsp + 48], eax
    sub [rsp + 80], eax
    sub [rsp + 88], eax
    mov eax, [rbx + TS_Y0]
    sub [rsp + 52], eax
    sub [rsp + 84], eax
    sub [rsp + 92], eax
    mov rdi, rbx
    lea rsi, [rbx + TS_TMP]
    mov edx, 8
    lea rcx, [rsp + 8]
    xor r8d, r8d
    call ts_fill
    lea rdi, [rsp + 32]
    call image_blit
    test eax, eax
    jz .done
    mov rdi, rbx
    lea rsi, [rsp + 8]
    lea rdx, [rbx + TS_TMP]
    mov ecx, 255
    call tile_premul_blend
    jmp .done
.push_clip:
    mov rbx, [rsp + DI_TS]
    mov eax, [rbx + TS_CLIPS]
    cmp eax, RENDER_GROUP_DEPTH
    jae .done
    imul rax, rax, GFX_TILE * GFX_TILE
    lea r14, [rbx + TS_CLIP + rax]  ; the new mask
    mov rdi, rbx
    call ts_clip_top
    mov r15, rax                    ; the level's mask before the push
    inc dword [rbx + TS_CLIPS]
    mov eax, [rsp + 8]
    cmp eax, [rsp + 12]
    jge .done
    mov eax, [rsp + 16]
    cmp eax, [rsp + 20]
    jge .done
    mov rdx, [r13 + PT_DATA]
    cmp dword [rdx + SP_STATE], SP_BUILT
    jne .clip_empty
    mov eax, [rsp + 8]
    mov [rsp + 32], eax
    mov eax, [rsp + 16]
    mov [rsp + 36], eax
    mov eax, [rsp + 12]
    mov [rsp + 40], eax
    mov eax, [rsp + 20]
    mov [rsp + 44], eax
    mov [rsp + 48], rdx
    mov rdi, rbx
    mov esi, [rsp + 8]
    mov edx, [rsp + 16]
    call ts_offset
    lea rsi, [r14 + rax]
    mov rdi, [rsp + 48]
    add rdi, SP_WORK
    mov edx, GFX_TILE
    lea rcx, [rsp + 32]
    call strip_coverage
    jmp .clip_union
.clip_empty:
    mov rdi, rbx
    mov rsi, r14
    mov edx, 1
    lea rcx, [rsp + 8]
    xor r8d, r8d
    call ts_fill
.clip_union:
    ; further union entries: mask = 255 - mul8(255 - mask, 255 - coverage)
    mov rdx, [r13 + PT_DATA]
.union_next:
    mov rdx, [rdx + SP_NEXT]
    test rdx, rdx
    jz .clip_level
    cmp dword [rdx + SP_STATE], SP_BUILT
    jne .union_next                 ; unbuilt (empty) entry adds nothing
    mov [rsp + 48], rdx
    mov eax, [rsp + 8]
    mov [rsp + 32], eax
    mov eax, [rsp + 16]
    mov [rsp + 36], eax
    mov eax, [rsp + 12]
    mov [rsp + 40], eax
    mov eax, [rsp + 20]
    mov [rsp + 44], eax
    mov rdi, rbx
    mov esi, [rsp + 8]
    mov edx, [rsp + 16]
    call ts_offset
    lea rsi, [rbx + TS_COV + rax]
    mov rdi, [rsp + 48]
    add rdi, SP_WORK
    mov edx, GFX_TILE
    lea rcx, [rsp + 32]
    call strip_coverage
    mov r10d, [rsp + 16]            ; row
.union_row:
    cmp r10d, [rsp + 20]
    jge .union_done
    mov rdi, rbx
    mov esi, [rsp + 8]
    mov edx, r10d
    call ts_offset
    mov r8d, [rsp + 12]
    sub r8d, [rsp + 8]
    xor ecx, ecx
.union_px:
    movzx edx, byte [r14 + rax]
    xor edx, 255
    movzx r9d, byte [rbx + TS_COV + rax]
    xor r9d, 255
    imul edx, r9d
    add edx, 128
    mov r9d, edx
    shr r9d, 8
    add edx, r9d
    shr edx, 8
    xor edx, 255
    mov [r14 + rax], dl
    inc rax
    inc ecx
    cmp ecx, r8d
    jb .union_px
    inc r10d
    jmp .union_row
.union_done:
    mov rdx, [rsp + 48]
    jmp .union_next
.clip_level:
    test r15, r15
    jz .done
    mov r10d, [rsp + 16]            ; row
.clip_row:
    cmp r10d, [rsp + 20]
    jge .done
    mov rdi, rbx
    mov esi, [rsp + 8]
    mov edx, r10d
    call ts_offset
    mov r8d, [rsp + 12]
    sub r8d, [rsp + 8]
    xor ecx, ecx
.clip_mul:
    movzx edx, byte [r14 + rax]
    movzx r9d, byte [r15 + rax]
    imul edx, r9d
    add edx, 128
    mov r9d, edx
    shr r9d, 8
    add edx, r9d
    shr edx, 8
    mov [r14 + rax], dl
    inc rax
    inc ecx
    cmp ecx, r8d
    jb .clip_mul
    inc r10d
    jmp .clip_row
.pop_clip:
    mov rbx, [rsp + DI_TS]
    cmp dword [rbx + TS_CLIPS], 0
    je .done
    dec dword [rbx + TS_CLIPS]
    jmp .done
.push_layer:
    mov rbx, [rsp + DI_TS]
    mov eax, [rbx + TS_LAYERS]
    cmp eax, RENDER_GROUP_DEPTH
    jae .done
    mov ecx, [rbx + TS_CLIPS]
    mov [rbx + TS_LBASE + rax*4], ecx
    mov ecx, [r13 + PT_COLOR]
    shr ecx, 24
    mov [rbx + TS_LOPAC + rax*4], ecx
    inc dword [rbx + TS_LAYERS]
    imul rax, rax, GFX_TILE * GFX_TILE * 8
    lea rsi, [rbx + TS_LAYER + rax]
    mov rdi, rbx
    mov edx, 8
    lea rcx, [rsp + 8]
    xor r8d, r8d
    call ts_fill
    jmp .done
.pop_layer:
    mov rbx, [rsp + DI_TS]
    mov eax, [rbx + TS_LAYERS]
    test eax, eax
    jz .done
    dec eax
    mov [rbx + TS_LAYERS], eax
    mov ecx, [rbx + TS_LOPAC + rax*4]
    imul rax, rax, GFX_TILE * GFX_TILE * 8
    lea rdx, [rbx + TS_LAYER + rax]
    mov rdi, rbx
    lea rsi, [rsp + 8]
    call tile_premul_blend
.done:
    add rsp, 112
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; esi=x, edx=y, ecx=w, r8d=h; r9d=x0, r10d=y0, r11d=x1, ebx=y1
clip_to_tile:
    test ecx, ecx
    jle .empty
    test r8d, r8d
    jle .empty
    cmp esi, r9d
    jge .x0
    sub ecx, r9d
    add ecx, esi
    mov esi, r9d
.x0:
    mov eax, r11d
    mov r9d, esi
    add r9d, ecx
    cmp r9d, eax
    jle .x1
    sub eax, esi
    mov ecx, eax
.x1:
    cmp edx, r10d
    jge .y0
    sub r8d, r10d
    add r8d, edx
    mov edx, r10d
.y0:
    mov eax, ebx
    mov r9d, edx
    add r9d, r8d
    cmp r9d, eax
    jle .y1
    sub eax, edx
    mov r8d, eax
.y1:
    test ecx, ecx
    jle .empty
    test r8d, r8d
    jle .empty
    ret
.empty:
    xor ecx, ecx
    xor r8d, r8d
    ret

if defined BOOT_DIAGNOSTICS
; ---------------------------------------------------------------- test -----
render_self_test:
    push rbx
    push r12
    mov edi, [cpu_count]            ; the image's participants (kernel.asm)
    call render_init
    test eax, eax
    jnz .fail13
    lea rdi, [render_image]
    lea rsi, [render_pixels]
    mov edx, 64
    mov ecx, 64
    mov r8d, IMG_FMT_BGRX
    mov r9d, 64 * 64 * 4
    call image_init_packed
    cmp eax, 1
    jne .fail1
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    mov r9d, 0xFF112233
    call image_fill_image
    call render_begin
    xor edi, edi
    xor esi, esi
    mov edx, 16
    mov ecx, 16
    mov r8d, 0xFF0000FF
    call paint_rect
    mov edi, 8
    mov esi, 8
    mov edx, 16
    mov ecx, 16
    mov r8d, 0x80FF0000
    call paint_blend
    ; full damage map
    lea rdi, [render_map]
    mov rax, -1
    mov [rdi], rax
    mov [rdi + 8], rax
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 2
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail2
    cmp dword [render_pixels], 0xFF0000FF
    jne .fail3
    ; red over blue at half alpha must be red-dominant and not blue
    mov eax, [render_pixels + (8*64+8)*4]
    mov ecx, eax
    shr ecx, 16
    and ecx, 255
    cmp ecx, 100
    jb .fail4
    ; path item through the same paint order and tile bins
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    mov r9d, 0xFF112233
    call image_fill_image
    call render_begin
    xor edi, edi
    xor esi, esi
    mov edx, 64
    mov ecx, 64
    mov r8d, 0xFF000000
    call paint_rect
    lea rdi, [render_test_square]
    xor esi, esi
    mov edx, PATH_RULE_NONZERO
    lea rcx, [render_test_green]
    call paint_fill
    test rax, rax
    jz .fail5
    lea rdi, [render_map]
    mov rax, -1
    mov [rdi], rax
    mov [rdi + 8], rax
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 2
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail5
    cmp dword [render_pixels + (8*64+8)*4], 0xFF00FF00
    jne .fail5
    cmp dword [render_pixels + (32*64+32)*4], 0xFF000000
    jne .fail5
    ; a half-opacity layer inside a clip: red reaches only the clip square
    ; (32..48), at linear 128/255 over black
    call render_begin
    xor edi, edi
    xor esi, esi
    mov edx, 64
    mov ecx, 64
    mov r8d, 0xFF000000
    call paint_rect
    lea rdi, [render_test_clip_entry]
    mov esi, 1
    call paint_push_clip
    mov edi, 128
    call paint_push_layer
    lea rdi, [render_test_square]
    lea rsi, [render_test_scale4]
    mov edx, PATH_RULE_EVENODD
    lea rcx, [render_test_red]
    call paint_fill
    call paint_pop_layer
    call paint_pop_clip
    test rax, rax
    jz .fail5
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 2
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail5
    cmp dword [render_pixels + (20*64+20)*4], 0xFF000000
    jne .fail5
    cmp dword [render_pixels + (50*64+50)*4], 0xFF000000
    jne .fail5
    mov eax, [render_pixels + (40*64+40)*4]
    cmp eax, 0xFFB40000
    jb .fail5
    cmp eax, 0xFFC30000
    ja .fail5
    test eax, 0xFFFF
    jnz .fail5
    ; text must be binned into the next tile, not clipped to the first
    lea rdi, [render_image]
    lea rsi, [render_pixels]
    mov edx, 128
    mov ecx, 64
    mov r8d, IMG_FMT_BGRX
    mov r9d, 128 * 64 * 4
    call image_init_packed
    cmp eax, 1
    jne .fail6
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 128
    mov r8d, 64
    mov r9d, 0xFF000000
    call image_fill_image
    ; A clipped label stops at its clip rect: U+2502 in Victor Mono is
    ; designed to bleed into the line gap (pen top 4, baseline 18, ink well
    ; beyond rows 6..17), so it inks the first and last clip rows and
    ; nothing outside them.
    call render_begin
    mov edi, 0
    mov esi, 6
    mov edx, 128
    mov ecx, 18
    call paint_clip_set
    mov edi, 40
    mov esi, 4
    lea rdx, [render_test_bar]
    mov ecx, 0xFFFFFFFF
    mov r8d, render_test_bar_end - render_test_bar
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    call paint_clip_clear
    test eax, eax
    jnz .fail12
    lea rdi, [render_map]
    mov rax, -1
    mov [rdi], rax
    mov [rdi + 8], rax
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 4
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail12
    mov edi, 6
    call render_test_row_ink
    test eax, eax
    jz .fail12
    mov edi, 17
    call render_test_row_ink
    test eax, eax
    jz .fail12
    mov edi, 5
    call render_test_row_ink
    test eax, eax
    jnz .fail12
    mov edi, 18
    call render_test_row_ink
    test eax, eax
    jnz .fail12
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 128
    mov r8d, 64
    mov r9d, 0xFF000000
    call image_fill_image
    ; Leading spaces advance the pen without ink, and a label crossing a
    ; damaged tile's edge is drawn up to it: "  #" from x 12 puts '#' at pen
    ; 12 + 2 * 7.64 px (Victor Mono's 600/1100 em advance at 14 px), so only
    ; x >= 26 of the damaged tile 0 is inked.
    call render_begin
    mov edi, 12
    mov esi, 18
    lea rdx, [render_test_spaced]
    mov ecx, 0xFFFFFFFF
    mov r8d, render_test_spaced_end - render_test_spaced
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    test eax, eax
    jnz .fail12
    mov qword [render_map], 1
    mov qword [render_map + 8], 0
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 4
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail12
    xor r10d, r10d                  ; inked pixels right of x 26
    mov r8d, 18
.hash_y:
    xor r9d, r9d
.hash_x:
    imul eax, r8d, 128
    add eax, r9d
    mov ecx, [render_pixels + rax*4]
    cmp r9d, 26
    jae .hash_ink
    cmp ecx, 0xFF000000             ; the spaces stay untouched
    jne .fail12
    jmp .hash_next
.hash_ink:
    cmp ecx, 0xFF000000
    je .hash_next
    inc r10d
.hash_next:
    inc r9d
    cmp r9d, 32
    jb .hash_x
    inc r8d
    cmp r8d, 32
    jb .hash_y
    test r10d, r10d
    jz .fail12
    ; U+4E00 is outside the UI and monospace faces, so both labels fall back
    ; to Cozette, whose glyph has eleven consecutive pixels at baseline - 5
    ; (pen + 1 .. pen + 11).  The monospace one (pen 26, ink 27..37) crosses
    ; the x=32 tile edge.
    call render_begin
    mov edi, 26
    mov esi, 16
    lea rdx, [render_test_wide]
    mov ecx, 0xFF123456
    mov r8d, render_test_wide_end - render_test_wide
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    mov edi, 44
    xor esi, esi
    lea rdx, [render_test_wide]
    mov ecx, 0xFF123456
    mov r8d, render_test_wide_end - render_test_wide
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    mov qword [render_map], 7
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 4
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail12
    mov ecx, 45
.check_wide:
    cmp dword [render_pixels + (RENDER_SANS_BASELINE - 5)*128*4 + rcx*4], 0xFF123456
    jne .fail12
    inc ecx
    cmp ecx, 56
    jb .check_wide
    mov ecx, 27
.check_mono_wide:
    cmp dword [render_pixels + (16 + RENDER_MONO_BASELINE - 5)*128*4 + rcx*4], 0xFF123456
    jne .fail12
    inc ecx
    cmp ecx, 38
    jb .check_mono_wide
    cmp dword [render_pixels + ((16 + RENDER_MONO_BASELINE - 5)*128+26)*4], 0xFF000000
    jne .fail12
    cmp dword [render_pixels + ((16 + RENDER_MONO_BASELINE - 5)*128+38)*4], 0xFF000000
    jne .fail12
    cmp dword [render_pixels + ((RENDER_SANS_BASELINE - 5)*128+44)*4], 0xFF000000
    jne .fail12
    cmp dword [render_pixels + ((RENDER_SANS_BASELINE - 5)*128+56)*4], 0xFF000000
    jne .fail12
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 128
    mov r8d, 64
    mov r9d, 0xFF000000
    call image_fill_image
    ; A label is one item binned into every tile it meets (x 8..84 at
    ; baseline 48), and only damaged tiles are drawn.
    call render_begin
    mov edi, 8
    mov esi, 34
    lea rdx, [render_test_text]
    mov ecx, 0xFFFFFFFF
    mov r8d, render_test_text_end - render_test_text
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    cmp dword [render_count], 1
    jne .fail7
    lea rdi, [render_map]
    mov qword [rdi], 0
    mov qword [rdi + 8], -10        ; tiles 5–6 and row padding bits only
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 4
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail6
    cmp dword [render_damage_count], 2
    jne .fail8
    xor r10d, r10d
    xor r11d, r11d
    mov r8d, 32
.text_y:
    cmp r8d, 48
    jae .text_done
    xor r9d, r9d
.text_clean_x:
    cmp r9d, 32
    jae .text_x
    mov eax, r8d
    imul eax, 128
    add eax, r9d
    cmp dword [render_pixels + rax*4], 0xFF000000
    jne .fail9
    inc r9d
    jmp .text_clean_x
.text_x:
    cmp r9d, 80
    jae .text_next_y
    mov eax, r8d
    imul eax, 128
    add eax, r9d
    cmp dword [render_pixels + rax*4], 0xFF000000
    je .text_next_x
    cmp r9d, 64
    jae .text_count2
    inc r10d
    jmp .text_next_x
.text_count2:
    inc r11d
.text_next_x:
    inc r9d
    jmp .text_x
.text_next_y:
    inc r8d
    jmp .text_y
.text_done:
    test r10d, r10d
    jz .fail6
    test r11d, r11d
    jz .fail6
    ; image paint item uses the same bin order and sampler
    lea rdi, [render_src_image]
    lea rsi, [render_src_pixels]
    mov edx, 8
    mov ecx, 8
    mov r8d, IMG_FMT_BGRX
    mov r9d, 8 * 8 * 4
    call image_init_packed
    cmp eax, 1
    jne .fail10
    lea rdi, [render_src_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 4
    mov r8d, 8
    mov r9d, 0xFFFF0000
    call image_fill_image
    lea rdi, [render_src_image]
    mov esi, 4
    xor edx, edx
    mov ecx, 4
    mov r8d, 8
    mov r9d, 0xFF0000FF
    call image_fill_image
    lea rdi, [render_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 128
    mov r8d, 64
    mov r9d, 0xFF000000
    call image_fill_image
    call render_begin
    mov edi, 0
    mov esi, 0
    mov edx, 16
    mov ecx, 16
    lea r8, [render_src_image]
    lea r9, [render_src_rect]
    call paint_image
    test rax, rax
    jz .fail10
    lea rdi, [render_map]
    mov rax, -1
    mov [rdi], rax
    mov [rdi + 8], rax
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 4
    mov ecx, 2
    call render_frame
    test eax, eax
    jnz .fail10
    cmp dword [render_pixels], 0xFFFF0000
    jne .fail10
    cmp dword [render_pixels + 15*4], 0xFF0000FF
    jne .fail10
    ; Damage after bit 63 belongs to the next word of the same row.
    lea rdi, [render_image]
    lea rsi, [render_pixels]
    mov edx, 64 * GFX_TILE + 1
    mov ecx, 1
    mov r8d, IMG_FMT_BGRX
    mov r9d, (64 * GFX_TILE + 1) * 4
    call image_init_packed
    cmp eax, 1
    jne .fail11
    mov dword [render_pixels + (64 * GFX_TILE - 1) * 4], 0xFF000000
    mov dword [render_pixels + 64 * GFX_TILE * 4], 0xFF000000
    call render_begin
    mov edi, 64 * GFX_TILE - 1
    xor esi, esi
    mov edx, 2
    mov ecx, 1
    mov r8d, 0xFFFFFFFF
    call paint_rect
    mov qword [render_map], 0
    mov qword [render_map + 8], 1
    lea rdi, [render_image]
    lea rsi, [render_map]
    mov edx, 65
    mov ecx, 1
    call render_frame
    test eax, eax
    jnz .fail11
    cmp dword [render_pixels + (64 * GFX_TILE - 1) * 4], 0xFF000000
    jne .fail11
    cmp dword [render_pixels + 64 * GFX_TILE * 4], 0xFFFFFFFF
    jne .fail11
    xor eax, eax
    jmp .out
.fail1: mov eax, 1
    jmp .out
.fail2: mov eax, 2
    jmp .out
.fail3: mov eax, 3
    jmp .out
.fail4: mov eax, 4
    jmp .out
.fail5: mov eax, 5
    jmp .out
.fail6: mov eax, 6
    jmp .out
.fail7: mov eax, 7
    jmp .out
.fail8: mov eax, 8
    jmp .out
.fail9: mov eax, 9
    jmp .out
.fail10: mov eax, 10
    jmp .out
.fail11: mov eax, 11
    jmp .out
.fail12: mov eax, 12
    jmp .out
.fail13: mov eax, 13
.out:
    pop r12
    pop rbx
    ret

; edi = row of render_pixels (128 wide) -> eax 1 when any pixel is not black.
render_test_row_ink:
    imul edi, edi, 128 * 4
    xor ecx, ecx
.pixel:
    cmp dword [render_pixels + rdi + rcx*4], 0xFF000000
    jne .ink
    inc ecx
    cmp ecx, 128
    jb .pixel
    xor eax, eax
    ret
.ink:
    mov eax, 1
    ret
end if

section '.rodata' align 16
    include 'assets/cozette-full.inc'
if defined BOOT_DIAGNOSTICS
align 8
render_test_text: db 'WORKSPACE'
render_test_text_end:
render_test_spaced: db '  #'
render_test_spaced_end:
render_test_bar: db 0xE2, 0x94, 0x82
render_test_bar_end:
render_test_wide: db 0xE4, 0xB8, 0x80
render_test_wide_end:
render_src_rect: dd 0, 0, 8, 8

align 8
; Closed axis-aligned squares as PSEG paths.
macro render_test_rect name, x0, y0, x1, y1 {
name#_segs:
    dd PSEG_MOVE, 0, x0, y0, 0, 0, 0, 0
    dd PSEG_LINE, 0, x1, y0, 0, 0, 0, 0
    dd PSEG_LINE, 0, x1, y1, 0, 0, 0, 0
    dd PSEG_LINE, 0, x0, y1, 0, 0, 0, 0
    dd PSEG_CLOSE, 0, 0, 0, 0, 0, 0, 0
name:
    dq name#_segs
    dd 5, 0
}
render_test_rect render_test_square, 0.0, 0.0, 16.0, 16.0
render_test_rect render_test_clip_square, 32.0, 32.0, 48.0, 48.0
render_test_clip_entry:            ; CE record: the clip square, nonzero
    dq render_test_clip_square, 0
    dd PATH_RULE_NONZERO, 0
render_test_scale4: dd 4.0, 0.0, 0.0, 4.0, 0.0, 0.0
render_test_green: dd BLEND_SRC_SOLID, 0xFF00FF00, 0, 0, 0, 0, 0, 0
render_test_red: dd BLEND_SRC_SOLID, 0xFFFF0000, 0, 0, 0, 0, 0, 0
end if
render_f32_lim:     dd 8388608.0
render_f32_mlim:    dd -8388608.0
align 8
render_f64_bias:    dq 8388608.0
render_f64_stroke_tol: dq 0.09375    ; device stroke tolerance = 24/256 px
render_f64_half:    dq 0.5
render_f64_one:     dq 1.0
render_f64_four:    dq 4.0
render_f64_zero:    dq 0.0

section '.bss' writeable align 16
render_count:   rd 1
align 16
render_roles:   rb TEXT_ROLES * ROLE_SIZE
render_label_work: rq 1             ; vmap pages of label layout scratch
render_label_pages: rd 1
align 16
render_prepare_tsc: rq 1
render_exec_tsc: rq 1
render_job_begin_tsc: rq 1
render_damage_count: rd 1
render_overflow: rd 1
render_clip_active: rd 1
render_clip_x0: rd 1
render_clip_y0: rd 1
render_clip_x1: rd 1
render_clip_y1: rd 1
render_tiles_list: rw RENDER_MAX_TILES
render_job_image: rq 1
render_job_tiles_x: rd 1
align 8
render_remote_tiles: rq 1          ; tiles drawn off the submitter's CPU
render_submit_cpu: rd 1
render_items:   rb RENDER_MAX_ITEMS * PT_SIZE
; Frame memory (render_memory_init) and frame state.
render_arena:   rq 1                ; arena record (runtime/mem arena_*)
render_lines:   rq 1                ; RENDER_LINE_CAP lines of scratch
render_ts_base: rq 1              ; render slots, render_participants of them
render_ts_stride: rq 1
render_participants: rd 1
render_grun:    rq 1                ; glyph run being built
render_build_list: rq RENDER_MAX_ITEMS
render_arena_lock: rd 1
render_build_count: rd 1
render_group_depth: rd 1
render_scene_active: rd 1           ; the open clip groups' bounds apply
render_scene_x0: rd 1
render_scene_y0: rd 1
render_scene_x1: rd 1
render_scene_y1: rd 1
render_grun_box: rd 4               ; x0, y0, x1, y1
render_groups:  rb RENDER_GROUP_DEPTH * RG_SIZE
render_offsets: rd RENDER_MAX_TILES + 1
; render_graph (runtime/exec.inc EXGRAPH over lib/containers/dag.inc)
align 16
render_exgraph: rb EXG_SIZE
render_graph_wait: rb W_SIZE
render_dag:     rb RENDER_GRAPH_NODES * DAG_NODE_SIZE
render_dag_succ: rd RENDER_GRAPH_NODES
render_dag_remaining: rd RENDER_GRAPH_NODES
render_tile_dense: rw RENDER_MAX_TILES   ; tile -> dense index (dirty tiles only)
render_refs:    rw RENDER_MAX_REFS
if defined BOOT_DIAGNOSTICS
render_image:   rb IMG_SIZE
render_pixels:  rb 128 * 64 * 4
render_src_image: rb IMG_SIZE
render_src_pixels: rb 8 * 8 * 4
render_map:     rq 2
end if

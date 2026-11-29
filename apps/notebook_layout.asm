; notebook_layout.asm - block layouts for the notebook view and the
; styled-source editor, and their cache.
;
; A block layout (BL, apps/notebook.inc) is the paint-ready form of one
; top-level Markdown block at one width: positioned paragraph LAYOUTs from
; lib/text/paragraph (UAX #9 / #14 / #24 itemization, shaping, greedy line
; breaking - its header cites them), fills (code panels, quote rules,
; table grid, decorations), link spans and media embed boxes.  Layouts are
; built from the block's own parse (apps/notebook_doc.asm MBU) and cached
; in one S3-FIFO (Yang et al., SOSP 2023; lib/containers/s3fifo_cache)
; of NBL_CAPACITY entries keyed by (tag, mode, block id) : (revision,
; width), so a scroll or a repaint costs no layout work and an edit re-lays
; out only blocks whose revision changed.  Payloads are tlsf allocations
; freed on eviction; nothing outside the module keeps a BL pointer past the
; call that returned it.
;
; Rendered mode (the notebook):
;   paragraph      IBM Plex Serif 17 px, emphasis -> italic face, strong ->
;                  bold face (static instances), code spans Victor Mono,
;                  links accent + underline, strike-through line
;   heading 1..6   Inter Bold 30/24/20/17/15/14 px
;   code, html,    Victor Mono 14 px on a panel; `run` cells show a "$"
;   output         gutter and their badge; `output` blocks a darker panel
;   block quote    3 px left rule, content indented 16 px
;   list           bullet or number in a 24 px hanging indent; tight lists
;                  keep paragraphs together
;   table          GFM table: each column is its max-content width (cells
;                  laid out unbounded) up to VW_COL_LIMIT, then all columns
;                  shrink proportionally to fit; cells wrap in their
;                  column; 1 px grid lines
;   thematic break 1 px rule
;   embed          a paragraph that is exactly one image "![kind](path)":
;                  image / svg / audio / video box (apps/notebook_view.asm
;                  paints it); image size from the image cache's header
;                  probe, scaled to the column (BLF_PROVISIONAL until known)
; Source mode (the editor): segment i is the block's lines plus the blank
; lines before it (the last segment also takes the trailing ones), laid out
; as one Victor Mono paragraph whose bytes are exactly the document's; the
; parse styles it per byte (markers dimmed to half alpha, bold/italic
; faces, headings sized, links accented), so caret and hit testing map 1:1
; to source bytes.
;
; Parallel layout (nbl_prefetch, the notebook view's visible blocks): three
; phases per round on the work-stealing executor (runtime/exec.inc):
;   1. plan, ui_task: walk the visible blocks (cached heights, else the
;      document's estimate), key and s3_peek each; an embed miss is laid out
;      at once (embed resolution: fs lookup, sniff, image size probe, SVG
;      parse - ui_task-owned state); every other miss becomes graph nodes:
;      one NBK_BLOCK node, or for a top-level GFM table one NBK_MEASURE node
;      per cell (max-content width), one NBK_WIDTHS node (column widths),
;      one NBK_CELL node per cell (the cell laid out at its column width
;      into a cell layout at the origin) and one NBK_TABLE node (rows and
;      rules, the cell layouts translated into place).
;   2. exec_run: the nodes run on the executor's workers (a lone node on
;      ui_task through exec_run_serial, in builder 0), each in its
;      participant's NB_BUILDER (EXG_SCRATCH + CPU id * NBB_SIZE); a node
;      writes only its own outputs (its miss record or table-job slots)
;      and the builder it was given, and grows that builder's buffers with
;      vmap pages and finishes its layout with tlsf_alloc (both spin-locked,
;      exec.inc's node allocation rule).
;   3. merge, ui_task: s3_insert each finished layout (s3_evict + tlsf_free
;      for room).  Rounds repeat until the walk finds no miss.
; Every layout is a pure function of (block parse, width): coordinates are
; integers and a cell layout translated by (dx, dy) equals the cell laid
; out at (dx, dy), and data alignment padding is zeroed, so a parallel
; layout is byte-identical to nbl_block's serial one
; (tests/notebook_layout_par_test.c).
;
; Ownership: the S3 cache, the round state, embeds and the editor's source
; pieces belong to ui_task; builder 0 is ui_task's while no graph runs.
; Every builder routine takes its NB_BUILDER in r15 (callee-saved, never
; written below the entry points).

format ELF64
use64

include 'defs.inc'
include 'lib/text/markdown.inc'
include 'lib/text/paragraph.inc'
include 'lib/containers/s3fifo_cache.inc'
include 'lib/media/sniff.inc'
include 'runtime/image_cache.inc'
include 'graphics.inc'
include 'lib/graphics/svg.inc'
include 'apps/notebook.inc'
include 'runtime/wait.inc'
include 'runtime/exec.inc'
include 'lib/containers/dag.inc'

extrn para_layout
extrn para_work_bytes
extrn para_layout_bytes
extrn text_face_table
extrn s3_init
extrn s3_get
extrn s3_peek
extrn s3_insert
extrn s3_evict
extrn s3_remove
extrn tlsf_alloc
extrn tlsf_free
extrn vmap_alloc
extrn vmap_free
extrn mdoc_block
extrn mdoc_bytes
extrn mdoc_read
extrn fs_find
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn media_sniff
extrn imgc_request
extrn svg_parse
extrn ui_task_wait
extrn exec_run
extrn exec_run_serial
extrn cpu_count

public nbl_init
public nbl_block
public nbl_prefetch
public nbl_drop
public nbl_para
public nbl_segment
public nbl_pieces
public nbl_piece
public nbl_svg_tree
public nbl_svg_frame_begin

NBL_CAPACITY    = 1024
s3_storage_bytes NBL_S3_BYTES, NBL_CAPACITY
NBL_BATCH       = 64                ; misses laid out per prefetch round
NBL_ROUNDS      = 8                 ; prefetch rounds per call

; text styles (16.16 sizes)
PX              = 65536
BODY_PX         = 17 * PX
MONO_PX         = 14 * PX
TABLE_PX        = 15 * PX
FACE_BODY       = FACE_FAMILY_SERIF * 4
FACE_HEAD       = FACE_FAMILY_SANS * 4 + FACE_STYLE_BOLD
FACE_MONO       = FACE_FAMILY_MONO * 4
FACE_SANS       = FACE_FAMILY_SANS * 4
VW_COL_LIMIT    = 360
VW_CELL_PAD     = 8
VW_INDENT       = 24
VW_QUOTE        = 16
VW_PARA_GAP     = 10
VW_TIGHT_GAP    = 2
VW_CODE_PAD     = 10
VW_GUTTER       = 26
VW_UNBOUNDED    = 100000            ; px: max-content layout width
VW_EMBED_MEDIA_H = 96               ; audio player box
VW_EMBED_INFO_H = 64                ; svg / video / missing-file box
VW_EMBED_PROBE_H = 200              ; image box before its size is known
VW_EMBED_MAX_H  = 640
VW_VIDEO_BAR_H  = 48                ; controls under a video picture

; growable buffer descriptor (vmap pages; NBP_* of apps/notebook.inc is two)
GB_PTR          = 0
GB_PAGES        = 8
GB_SIZE         = 16
assert NBP_LAYOUT + GB_SIZE = NBP_WORK & NBP_WORK + GB_SIZE = NBP_SIZE

; pending link span (flattening)
FL_START        = 0                 ; u32 text start
FL_END          = 4                 ; u32 text end
FL_DEST         = 8                 ; qword bytes
FL_DLEN         = 16                ; u32
FL_PREFIX       = 20                ; u32 0, 1 "mailto:", 2 "http://"
FL_SIZE         = 24

NBL_DEST_MAX    = 1024

; NB_BUILDER: every piece of state one block layout writes - the item,
; link and data buffers of the layout being built (vb_*), the flattened
; paragraph (fl_*), the unit being read, paragraph and table scratch and
; the source styler's bytes (sa_*).  One per executor participant
; (nbl_builders, cpu_count of them, NBB_SIZE apart); zeroed before first
; use, buffers grow and are kept.
NBB_PARA        = 0                 ; NBP: paragraph LAYOUT + work buffers
NBB_ITEMS       = NBB_PARA + NBP_SIZE ; GB BLI records
NBB_LINKS       = NBB_ITEMS + GB_SIZE ; GB BLK records
NBB_DBUF        = NBB_LINKS + GB_SIZE ; GB data bytes
NBB_TEXT        = NBB_DBUF + GB_SIZE ; GB flattened text
NBB_RUNS        = NBB_TEXT + GB_SIZE ; GB PARA_RUN records
NBB_FLINKS      = NBB_RUNS + GB_SIZE ; GB FL records
NBB_COLS        = NBB_FLINKS + GB_SIZE ; GB u32 table column widths
NBB_ATTR        = NBB_COLS + GB_SIZE ; GB source attribute bytes
NBB_LEVEL       = NBB_ATTR + GB_SIZE ; GB source heading levels
NBB_NODES       = NBB_LEVEL + GB_SIZE ; qword MDN records of the unit
NBB_SRC         = NBB_NODES + 8     ; qword unit source
NBB_SIDE        = NBB_SRC + 8       ; qword unit side bytes
NBB_COUNT       = NBB_SIDE + 8      ; u32 unit nodes
NBB_DEPTH       = NBB_COUNT + 4     ; u32 container depth
NBB_TIGHT       = NBB_DEPTH + 4     ; u32 1 inside a tight list
NBB_NITEMS      = NBB_TIGHT + 4     ; u32
NBB_NLINKS      = NBB_NITEMS + 4    ; u32
NBB_DLEN        = NBB_NLINKS + 4    ; u32 data bytes
NBB_FLAGS       = NBB_DLEN + 4      ; u32 BLF_*
NBB_ROLE        = NBB_FLAGS + 4     ; u32 BLR_*
NBB_RUNCODE     = NBB_ROLE + 4      ; u32
NBB_FL_LEN      = NBB_RUNCODE + 4   ; u32 flattened bytes after NBB_BASE
NBB_FL_NRUNS    = NBB_FL_LEN + 4    ; u32
NBB_FL_NLINKS   = NBB_FL_NRUNS + 4  ; u32
NBB_FACE        = NBB_FL_NLINKS + 4 ; u32 current style: face, size (one
NBB_SIZE_PX     = NBB_FACE + 4      ;   qword), colour, PARA_STYLE_* (one
NBB_ARGB        = NBB_SIZE_PX + 4   ;   qword); fl_inlines saves them as
NBB_STYLE       = NBB_ARGB + 4      ;   two qwords
NBB_BASE        = NBB_STYLE + 4     ; u32 paragraph start in NBB_TEXT
NBB_SA_LEN      = NBB_BASE + 4      ; u32 source piece bytes
NBB_SA_SHIFT    = NBB_SA_LEN + 4    ; i32 unit offset -> piece offset
NBB_SA_END      = NBB_SA_SHIFT + 4  ; u32 styled bytes
NBB_DEST        = NBB_SA_END + 4    ; NBL_DEST_MAX link destination
NBB_EMBED       = NBB_DEST + NBL_DEST_MAX ; BLE record + path
NBB_SIZE        = (NBB_EMBED + BLE_HDR + NBL_DEST_MAX + 63) and not 63
assert NBB_FACE and 7 = 0 & NBB_ARGB and 7 = 0

; Prefetch miss record (ui-owned array, read by the round's nodes)
NBM_INDEX       = 0                 ; u32 block index
NBM_WIDTH       = 4                 ; u32 width px
NBM_KLO         = 8                 ; cache key
NBM_KHI         = 16
NBM_UNIT        = 24                ; qword MBU
NBM_BL          = 32                ; qword finished BL (tlsf), 0 = failed
NBM_TBJ         = 40                ; TBJ of a table miss

; Table job: one top-level table laid out by per-cell nodes.  Cells are
; numbered row-major in parse order (every cell, also those past the
; column count, which are measured and skipped as in lay_table).
TBJ_NCELLS      = 0                 ; u32 cells
TBJ_COLS        = 4                 ; u32 columns (the table's MDN_A)
TBJ_CELLS       = 8                 ; qword u32[ncells] cell node index
TBJ_MEAS        = 16                ; qword u32[ncells] max-content widths
TBJ_WIDTH       = 24                ; qword u32[cols + 1] column widths
TBJ_BLS         = 32                ; qword qword[ncells] cell layouts
TBJ_SUM         = 40                ; u32 table width
TBJ_SIZE        = 48
NBM_SIZE        = NBM_TBJ + TBJ_SIZE

; node kinds (DAG_NODE_KIND; arg0 = miss index, arg1 = cell)
NBK_BLOCK       = 1                 ; lay out one block
NBK_MEASURE     = 2                 ; max-content width of one cell
NBK_WIDTHS      = 3                 ; column widths of a table
NBK_CELL        = 4                 ; one cell at its column width
NBK_TABLE       = 5                 ; assemble a table

section '.text' executable

; ------------------------------------------------------------- buffers -----
; rdi = GB, rsi = bytes needed, rdx = bytes to keep -> rax buffer or 0
gb_reserve:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r13, rdx
    lea r12, [rsi + 4095]
    shr r12, 12
    test r12, r12
    jnz .some
    mov r12d, 1
.some:
    mov rax, [rbx + GB_PTR]
    cmp r12, [rbx + GB_PAGES]
    jbe .out
    mov rax, [rbx + GB_PAGES]
    add rax, rax
    cmp r12, rax
    jae .alloc
    mov r12, rax                    ; at least double: amortized appends
.alloc:
    mov rdi, r12
    call vmap_alloc
    test rax, rax
    jz .out
    mov r14, rax
    mov rsi, [rbx + GB_PTR]
    test rsi, rsi
    jz .fresh
    mov rdi, r14
    mov rcx, r13
    rep movsb
    mov rdi, [rbx + GB_PTR]
    mov rsi, [rbx + GB_PAGES]
    call vmap_free
.fresh:
    mov [rbx + GB_PTR], r14
    mov [rbx + GB_PAGES], r12
    mov rax, r14
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; nbl_init() -> eax 0, 1 (cache context or builder memory).  Boot context,
; after cpu_count is known.
nbl_init:
    push rbx
    lea rdi, [nbl_ctx]
    lea rsi, [nbl_s3]
    mov edx, NBL_CAPACITY
    call s3_init
    test eax, eax
    jnz .out
    mov eax, [cpu_count]
    imul rbx, rax, NBB_SIZE
    lea rdi, [rbx + 4095]
    shr rdi, 12
    call vmap_alloc
    test rax, rax
    jz .fail
    mov [nbl_builders], rax
    mov rdi, rax
    mov rcx, rbx
    shr rcx, 3
    xor eax, eax
    rep stosq
    jmp .out
.fail:
    mov eax, 1
.out:
    pop rbx
    ret

; ------------------------------------------------------------- builder -----
vb_reset:
    mov dword [r15 + NBB_NITEMS], 0
    mov dword [r15 + NBB_NLINKS], 0
    mov dword [r15 + NBB_DLEN], 0
    mov dword [r15 + NBB_FLAGS], 0
    mov dword [r15 + NBB_ROLE], BLR_PLAIN
    mov dword [r15 + NBB_RUNCODE], 0
    ret

; edi kind, esi x, edx y, ecx w, r8d h, r9d color, [rsp+8] data, [rsp+16]
; aux -> rax item or 0
vb_item:
    push rbx
    push r12
    push r13
    push r14
    push rbp
    sub rsp, 16
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    mov [rsp], r8d
    mov ebp, r9d
    mov eax, [r15 + NBB_NITEMS]
    lea esi, [rax + 1]
    shl rsi, 5
    mov edx, [r15 + NBB_NITEMS]
    shl rdx, 5
    lea rdi, [r15 + NBB_ITEMS]
    call gb_reserve
    test rax, rax
    jz .out
    mov ecx, [r15 + NBB_NITEMS]
    shl rcx, 5
    add rax, rcx
    inc dword [r15 + NBB_NITEMS]
    mov [rax + BLI_KIND], ebx
    mov [rax + BLI_X], r12d
    mov [rax + BLI_Y], r13d
    mov [rax + BLI_W], r14d
    mov ecx, [rsp]
    mov [rax + BLI_H], ecx
    mov [rax + BLI_COLOR], ebp
    mov ecx, [rsp + 64]
    mov [rax + BLI_DATA], ecx
    mov ecx, [rsp + 72]
    mov [rax + BLI_AUX], ecx
.out:
    add rsp, 16
    pop rbp
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi x, esi y, edx w, ecx h, r8d color: an opaque fill
vb_rect:
    mov r9d, r8d
    mov r8d, ecx
    mov ecx, edx
    mov edx, esi
    mov esi, edi
    mov edi, BLI_RECT
    sub rsp, 8
    push 0
    push 0
    call vb_item
    add rsp, 24
    ret

; rsi = bytes, edx = length -> eax data offset (8-aligned, from the data
; start), or -1.  vb_data appends the bytes and a NUL, vb_blob the bytes
; alone (a cell layout's data, which ends in its own NUL).  The alignment
; gap is zeroed, so a layout's bytes depend only on its content.
vb_data:
    mov ecx, 1
    jmp vb_put
vb_blob:
    xor ecx, ecx
vb_put:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rsi
    mov r13d, edx
    mov r14d, ecx
    mov ebx, [r15 + NBB_DLEN]
    add ebx, 7
    and ebx, -8
    lea esi, [rbx + r13]
    add esi, r14d
    mov edx, [r15 + NBB_DLEN]
    lea rdi, [r15 + NBB_DBUF]
    call gb_reserve
    test rax, rax
    jz .fail
    mov edi, [r15 + NBB_DLEN]
    add rdi, rax
    mov ecx, ebx
    sub ecx, [r15 + NBB_DLEN]
    xor eax, eax
    rep stosb                       ; the alignment gap
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    test r14d, r14d
    jz .end
    mov byte [rdi], 0
.end:
    lea eax, [rbx + r13]
    add eax, r14d
    mov [r15 + NBB_DLEN], eax
    mov eax, ebx
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi kind, esi x0, edx y0, ecx x1, r8d y1, r9 dest bytes, [rsp+8] dest
; length, [rsp+16] label bytes (0: dest), [rsp+24] label length
vb_link:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 24
    mov [rsp], edi
    mov [rsp + 4], esi
    mov [rsp + 8], edx
    mov [rsp + 12], ecx
    mov [rsp + 16], r8d
    mov rsi, r9
    mov edx, [rsp + 80]
    call vb_data
    cmp eax, -1
    je .out
    mov r12d, eax
    mov r13d, eax
    mov rsi, [rsp + 88]
    test rsi, rsi
    jz .labelled
    mov edx, [rsp + 96]
    call vb_data
    cmp eax, -1
    je .out
    mov r13d, eax
.labelled:
    mov eax, [r15 + NBB_NLINKS]
    lea esi, [rax + 1]
    shl rsi, 5
    mov edx, eax
    shl rdx, 5
    lea rdi, [r15 + NBB_LINKS]
    call gb_reserve
    test rax, rax
    jz .out
    mov ecx, [r15 + NBB_NLINKS]
    shl rcx, 5
    add rax, rcx
    inc dword [r15 + NBB_NLINKS]
    mov ecx, [rsp]
    mov [rax + BLK_KIND], ecx
    mov ecx, [rsp + 4]
    mov [rax + BLK_X0], ecx
    mov ecx, [rsp + 8]
    mov [rax + BLK_Y0], ecx
    mov ecx, [rsp + 12]
    mov [rax + BLK_X1], ecx
    mov ecx, [rsp + 16]
    mov [rax + BLK_Y1], ecx
    mov [rax + BLK_DEST], r12d
    mov ecx, [rsp + 80]
    mov [rax + BLK_LEN], ecx
    mov [rax + BLK_LABEL], r13d
.out:
    add rsp, 24
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = height, esi = width -> rax BL (tlsf) or 0.  Data offsets in items
; and links become BL-relative.
vb_finish:
    push rbx
    push r12
    push r13
    push r14
    push rbp
    mov r14d, edi
    mov ebp, esi
    mov eax, [r15 + NBB_NITEMS]
    shl eax, 5
    mov r12d, eax                   ; item bytes
    mov eax, [r15 + NBB_NLINKS]
    shl eax, 5
    mov r13d, eax                   ; link bytes
    mov ebx, BL_HDR + 7
    add ebx, r12d
    add ebx, r13d
    and ebx, -8                     ; data offset
    mov edi, [r15 + NBB_DLEN]
    add edi, ebx
    call tlsf_alloc
    test rax, rax
    jz .out
    mov rdx, rax
    mov ecx, [r15 + NBB_DLEN]
    add ecx, ebx
    mov [rdx + BL_BYTES], ecx
    mov [rdx + BL_HEIGHT], r14d
    mov eax, [r15 + NBB_NITEMS]
    mov [rdx + BL_NITEMS], eax
    mov eax, [r15 + NBB_NLINKS]
    mov [rdx + BL_NLINKS], eax
    mov dword [rdx + BL_ITEMS], BL_HDR
    lea eax, [r12 + BL_HDR]
    mov [rdx + BL_LINKS], eax
    mov eax, [r15 + NBB_FLAGS]
    mov [rdx + BL_FLAGS], eax
    mov eax, [r15 + NBB_ROLE]
    mov [rdx + BL_ROLE], eax
    mov eax, [r15 + NBB_RUNCODE]
    mov [rdx + BL_RUNCODE], eax
    mov [rdx + BL_WIDTH], ebp
    lea rdi, [rdx + BL_HDR]
    mov rsi, [r15 + NBB_ITEMS + GB_PTR]
    mov ecx, r12d
    rep movsb
    mov rsi, [r15 + NBB_LINKS + GB_PTR]
    mov ecx, r13d
    rep movsb
    lea rdi, [rdx + rbx]
    mov rsi, [r15 + NBB_DBUF + GB_PTR]
    mov ecx, [r15 + NBB_DLEN]
    rep movsb
    ; rebase data offsets
    lea rdi, [rdx + BL_HDR]
    mov ecx, [r15 + NBB_NITEMS]
.items:
    test ecx, ecx
    jz .links
    mov eax, [rdi + BLI_KIND]
    cmp eax, BLI_TEXT
    je .rebase_item
    cmp eax, BLI_EMBED
    jne .next_item
.rebase_item:
    add [rdi + BLI_DATA], ebx
.next_item:
    add rdi, BLI_SIZE
    dec ecx
    jmp .items
.links:
    mov ecx, [r15 + NBB_NLINKS]
.link:
    test ecx, ecx
    jz .done
    add [rdi + BLK_DEST], ebx
    add [rdi + BLK_LABEL], ebx
    add rdi, BLK_SIZE
    dec ecx
    jmp .link
.done:
    mov rax, rdx
.out:
    pop rbp
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = cell BL (laid out at the origin), esi = dx, edx = dy: append its
; items, links and data translated by (dx, dy) -> eax the cell's height.
; The result equals laying the cell out at (dx, dy) in this builder: every
; coordinate a layout emits is its origin's plus the offset, and the data
; blob lands at the next 8-aligned offset as the cell's own first vb_data
; did (its later entries are 8-aligned relative to it).  As with vb_item,
; a builder that cannot grow drops the records.
vb_append:
    push rbx
    push r12
    push r13
    push r14
    push rbp
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov ebp, [rbx + BL_NLINKS]
    shl ebp, 5
    add ebp, [rbx + BL_LINKS]       ; the cell's data start
    lea rsi, [rbx + rbp]
    mov edx, [rbx + BL_BYTES]
    sub edx, ebp
    xor r14d, r14d
    test edx, edx
    jz .records                     ; nothing laid out: no data, no gap
    call vb_blob
    cmp eax, -1
    je .out
    mov r14d, eax                   ; its offset in this builder's data
.records:
    mov eax, [rbx + BL_NITEMS]
    add eax, [r15 + NBB_NITEMS]
    shl rax, 5
    mov rsi, rax
    mov edx, [r15 + NBB_NITEMS]
    shl rdx, 5
    lea rdi, [r15 + NBB_ITEMS]
    call gb_reserve
    test rax, rax
    jz .out
    mov edi, [r15 + NBB_NITEMS]
    shl rdi, 5
    add rdi, rax
    mov edx, [rbx + BL_NITEMS]
    add [r15 + NBB_NITEMS], edx
    mov esi, [rbx + BL_ITEMS]
    add rsi, rbx
.item:
    test edx, edx
    jz .links
    call .copy
    add [rdi + BLI_X], r12d
    add [rdi + BLI_Y], r13d
    mov eax, [rdi + BLI_KIND]
    cmp eax, BLI_TEXT
    je .rebase_item
    cmp eax, BLI_EMBED
    jne .next_item
.rebase_item:
    sub [rdi + BLI_DATA], ebp
    add [rdi + BLI_DATA], r14d
.next_item:
    add rsi, BLI_SIZE
    add rdi, BLI_SIZE
    dec edx
    jmp .item
.links:
    mov eax, [rbx + BL_NLINKS]
    add eax, [r15 + NBB_NLINKS]
    shl rax, 5
    mov rsi, rax
    mov edx, [r15 + NBB_NLINKS]
    shl rdx, 5
    lea rdi, [r15 + NBB_LINKS]
    call gb_reserve
    test rax, rax
    jz .out
    mov edi, [r15 + NBB_NLINKS]
    shl rdi, 5
    add rdi, rax
    mov edx, [rbx + BL_NLINKS]
    add [r15 + NBB_NLINKS], edx
    mov esi, [rbx + BL_LINKS]
    add rsi, rbx
.link:
    test edx, edx
    jz .out
    call .copy
    add [rdi + BLK_X0], r12d
    add [rdi + BLK_X1], r12d
    add [rdi + BLK_Y0], r13d
    add [rdi + BLK_Y1], r13d
    sub [rdi + BLK_DEST], ebp
    add [rdi + BLK_DEST], r14d
    sub [rdi + BLK_LABEL], ebp
    add [rdi + BLK_LABEL], r14d
    add rsi, BLK_SIZE
    add rdi, BLK_SIZE
    dec edx
    jmp .link
.out:
    mov eax, [rbx + BL_HEIGHT]
    pop rbp
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; one 32-byte record [rsi] -> [rdi]
.copy:
    mov rax, [rsi]
    mov rcx, [rsi + 8]
    mov r8, [rsi + 16]
    mov r9, [rsi + 24]
    mov [rdi], rax
    mov [rdi + 8], rcx
    mov [rdi + 16], r8
    mov [rdi + 24], r9
    ret

; ------------------------------------------------------------- flatten -----
fl_reset:
    mov dword [r15 + NBB_BASE], 0
    mov dword [r15 + NBB_FL_LEN], 0
    mov dword [r15 + NBB_FL_NRUNS], 0
    mov dword [r15 + NBB_FL_NLINKS], 0
    ret

; Append bytes in the current style: rsi = bytes, edx = length.  NUL bytes
; (CommonMark's insecure U+0000) become U+FFFD.
fl_put:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov r13d, edx
    test r13d, r13d
    jz .out
    mov esi, [r15 + NBB_FL_LEN]
    lea esi, [rsi + r13 * 4 + 16]
    mov edx, [r15 + NBB_FL_LEN]
    lea rdi, [r15 + NBB_TEXT]
    call gb_reserve
    test rax, rax
    jz .out
    mov ebx, [r15 + NBB_FL_LEN]
    add rax, rbx
    xor ecx, ecx
.copy:
    cmp ecx, r13d
    jae .copied
    mov dl, [r12 + rcx]
    test dl, dl
    jz .replacement
    mov [rax], dl
    inc rax
    inc ebx
    inc ecx
    jmp .copy
.replacement:
    mov word [rax], 0xBFEF
    mov byte [rax + 2], 0xBD
    add rax, 3
    add ebx, 3
    inc ecx
    jmp .copy
.copied:
    mov [r15 + NBB_FL_LEN], ebx
    call fl_run_extend
.out:
    pop r13
    pop r12
    pop rbx
    ret

; The current style covers the text up to fl_len.
fl_run_extend:
    push rbx
    mov ecx, [r15 + NBB_FL_NRUNS]
    test ecx, ecx
    jz .new
    dec ecx
    imul rbx, rcx, PARA_RUN_BYTES
    add rbx, [r15 + NBB_RUNS + GB_PTR]
    movzx eax, byte [rbx + PARA_RUN_FACE]
    cmp eax, [r15 + NBB_FACE]
    jne .new
    mov eax, [rbx + PARA_RUN_SIZE_PX]
    cmp eax, [r15 + NBB_SIZE_PX]
    jne .new
    mov eax, [rbx + PARA_RUN_ARGB]
    cmp eax, [r15 + NBB_ARGB]
    jne .new
    mov eax, [rbx + PARA_RUN_FLAGS]
    cmp eax, [r15 + NBB_STYLE]
    jne .new
    mov eax, [r15 + NBB_FL_LEN]
    mov [rbx + PARA_RUN_END], eax
    jmp .out
.new:
    mov eax, [r15 + NBB_FL_NRUNS]
    inc eax
    imul esi, eax, PARA_RUN_BYTES
    mov eax, [r15 + NBB_FL_NRUNS]
    imul edx, eax, PARA_RUN_BYTES
    lea rdi, [r15 + NBB_RUNS]
    call gb_reserve
    test rax, rax
    jz .out
    mov ecx, [r15 + NBB_FL_NRUNS]
    imul rbx, rcx, PARA_RUN_BYTES
    add rbx, rax
    inc dword [r15 + NBB_FL_NRUNS]
    mov eax, [r15 + NBB_FL_LEN]
    mov [rbx + PARA_RUN_END], eax
    mov eax, [r15 + NBB_FACE]
    mov dword [rbx + PARA_RUN_FACE], eax
    mov eax, [r15 + NBB_SIZE_PX]
    mov [rbx + PARA_RUN_SIZE_PX], eax
    mov eax, [r15 + NBB_ARGB]
    mov [rbx + PARA_RUN_ARGB], eax
    mov eax, [r15 + NBB_STYLE]
    mov [rbx + PARA_RUN_FLAGS], eax
.out:
    pop rbx
    ret

; Make sure at least one run exists (an empty paragraph keeps its line).
fl_ensure_run:
    cmp dword [r15 + NBB_FL_NRUNS], 0
    jne .done
    jmp fl_run_extend
.done:
    ret

; edi = node -> rsi data bytes, edx length (MDN_A/B of the current unit)
fl_data:
    imul rax, rdi, MDN_SIZE
    add rax, [r15 + NBB_NODES]
    mov rsi, [r15 + NBB_SRC]
    test word [rax + MDN_FLAGS], MDF_A_SIDE
    jz .src
    mov rsi, [r15 + NBB_SIDE]
.src:
    mov ecx, [rax + MDN_A]
    add rsi, rcx
    mov edx, [rax + MDN_B]
    ret

; edi = node -> rax node record
node_at:
    mov eax, edi
    imul rax, rax, MDN_SIZE
    add rax, [r15 + NBB_NODES]
    ret

; Flatten the inline children of node edi in the current style.
fl_inlines:
    push rbx
    push r12
    push r13
    push r14
    push r15
    call node_at
    mov ebx, [rax + MDN_FIRST]
.child:
    cmp ebx, MD_NONE
    je .out
    mov edi, ebx
    call node_at
    mov r12, rax
    movzx eax, byte [r12 + MDN_KIND]
    cmp eax, MD_TEXT
    je .text
    cmp eax, MD_SOFTBREAK
    je .soft
    cmp eax, MD_HARDBREAK
    je .hard
    cmp eax, MD_CODE
    je .code
    cmp eax, MD_HTML
    je .code
    cmp eax, MD_EMPH
    je .emph
    cmp eax, MD_STRONG
    je .strong
    cmp eax, MD_STRIKE
    je .strike
    cmp eax, MD_LINK
    je .link
    cmp eax, MD_AUTOLINK
    je .link
    cmp eax, MD_IMAGE
    je .image
    jmp .next
.text:
    mov edi, ebx
    call fl_data
    call fl_put
    jmp .next
.soft:
    lea rsi, [s_space]
    mov edx, 1
    call fl_put
    jmp .next
.hard:
    lea rsi, [s_lf]
    mov edx, 1
    call fl_put
    jmp .next
.code:
    call .save
    mov eax, [r15 + NBB_FACE]
    and eax, 3
    or eax, FACE_MONO
    mov [r15 + NBB_FACE], eax
    mov eax, [r15 + NBB_SIZE_PX]
    imul rax, rax, 7
    shr rax, 3                      ; code spans at 7/8 of the text size
    mov [r15 + NBB_SIZE_PX], eax
    or dword [r15 + NBB_STYLE], PARA_STYLE_CODE
    mov edi, ebx
    call fl_data
    call fl_put
    call .restore
    jmp .next
.emph:
    call .save
    or dword [r15 + NBB_FACE], FACE_STYLE_ITALIC
    jmp .nested
.strong:
    call .save
    or dword [r15 + NBB_FACE], FACE_STYLE_BOLD
    jmp .nested
.strike:
    call .save
    or dword [r15 + NBB_STYLE], PARA_STYLE_STRIKE
.nested:
    mov edi, ebx
    call fl_inlines
    call .restore
    jmp .next
.image:
    call .save
    mov dword [r15 + NBB_ARGB], COL_MUTED
    jmp .nested
.link:
    call .save
    mov dword [r15 + NBB_ARGB], COL_ACCENT
    or dword [r15 + NBB_STYLE], PARA_STYLE_UNDERLINE or PARA_STYLE_LINK
    mov r13d, [r15 + NBB_FL_LEN]              ; link text start
    mov edi, ebx
    call fl_inlines
    ; record the span
    mov esi, [r15 + NBB_FL_NLINKS]
    inc esi
    imul esi, esi, FL_SIZE
    mov edx, [r15 + NBB_FL_NLINKS]
    imul edx, edx, FL_SIZE
    lea rdi, [r15 + NBB_FLINKS]
    call gb_reserve
    test rax, rax
    jz .link_done
    mov ecx, [r15 + NBB_FL_NLINKS]
    imul rcx, rcx, FL_SIZE
    lea r14, [rax + rcx]
    inc dword [r15 + NBB_FL_NLINKS]
    mov [r14 + FL_START], r13d
    mov eax, [r15 + NBB_FL_LEN]
    mov [r14 + FL_END], eax
    mov edi, ebx
    call fl_data
    mov [r14 + FL_DEST], rsi
    mov [r14 + FL_DLEN], edx
    xor eax, eax
    test word [r12 + MDN_FLAGS], MDF_MAILTO
    jz .www
    mov eax, 1
.www:
    test word [r12 + MDN_FLAGS], MDF_WWW
    jz .prefix
    mov eax, 2
.prefix:
    mov [r14 + FL_PREFIX], eax
.link_done:
    call .restore
.next:
    mov edi, ebx
    call node_at
    mov ebx, [rax + MDN_NEXT]
    jmp .child
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; style save/restore around a nested element (the slot sits below the
; return address of the caller of .save)
.save:
    pop r11
    push qword [r15 + NBB_FACE]
    push qword [r15 + NBB_ARGB]
    push r11
    ret
.restore:
    pop r11
    pop qword [r15 + NBB_ARGB]
    pop qword [r15 + NBB_FACE]
    push r11
    ret

; ------------------------------------------------------------ paragraph ----
; nbl_para(rdi = text, esi = length, rdx = PARA_RUN array, ecx = runs, r8d =
; width px, r9d = PARA_ALIGN_*, [rsp+8] = NBP) -> rax LAYOUT in the NBP's
; layout buffer (valid until the next nbl_para on that NBP) or 0.  Task
; context (the buffers grow with vmap pages).
nbl_para:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, PARA_IN_BYTES
    mov rbp, [rsp + PARA_IN_BYTES + 56]
    mov [rsp + PARA_IN_TEXT], rdi
    mov [rsp + PARA_IN_LEN], esi
    mov [rsp + PARA_IN_NRUNS], ecx
    mov [rsp + PARA_IN_RUNS], rdx
    mov ebx, esi
    mov r12d, ecx
    shl r8d, 6
    mov [rsp + PARA_IN_WIDTH], r8d
    mov [rsp + PARA_IN_ALIGN], r9d
    mov dword [rsp + PARA_IN_DIR], PARA_DIR_AUTO
    mov dword [rsp + PARA_IN_BITMAP_ADVANCE], COZETTE_ADVANCE shl 6
    mov dword [rsp + PARA_IN_BITMAP_ASCENT], COZETTE_ASCENT shl 6
    mov dword [rsp + PARA_IN_BITMAP_DESCENT], COZETTE_DESCENT shl 6
    call text_face_table
    mov [rsp + PARA_IN_FACES], rax
    mov edi, ebx
    call para_work_bytes
    mov r13, rax
    mov edi, ebx
    mov esi, r12d
    call para_layout_bytes
    mov r14, rax
    lea rdi, [rbp + NBP_LAYOUT]
    mov rsi, r14
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .fail
    mov [rsp + PARA_IN_LAYOUT], rax
    mov rax, r14
    cmp rax, 0x7FFFFFFF
    ja .fail
    mov [rsp + PARA_IN_LAYOUT_CAP], eax
    lea rdi, [rbp + NBP_WORK]
    mov rsi, r13
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .fail
    mov rdi, rsp
    mov rsi, rax
    mov rdx, [rbp + NBP_WORK + GB_PAGES]
    shl rdx, 12
    call para_layout
    test eax, eax
    jnz .fail
    mov rax, [rbp + NBP_LAYOUT + GB_PTR]
    jmp .out
.fail:
    xor eax, eax
.out:
    add rsp, PARA_IN_BYTES
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Lay out the flattened text at (edi x, esi y) in edx width with ecx
; alignment; emits the TEXT item, decorations and link spans -> eax height
; in pixels (0 when the layout failed: nothing emitted).
vb_flat_para:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 24
    mov [rsp], edi
    mov [rsp + 4], esi
    mov [rsp + 8], edx
    mov [rsp + 20], ecx
    call fl_ensure_run
    mov rdi, [r15 + NBB_TEXT + GB_PTR]
    mov eax, [r15 + NBB_BASE]
    add rdi, rax
    mov esi, [r15 + NBB_FL_LEN]
    mov rdx, [r15 + NBB_RUNS + GB_PTR]
    mov ecx, [r15 + NBB_FL_NRUNS]
    mov r8d, [rsp + 8]
    mov r9d, [rsp + 20]
    lea rax, [r15 + NBB_PARA]
    sub rsp, 8
    push rax
    call nbl_para
    add rsp, 16
    test rax, rax
    jz .fail
    mov rbx, rax                    ; LAYOUT (scratch)
    mov rsi, rbx
    mov edx, [rbx + PARA_LAYOUT_BYTES]
    call vb_data
    cmp eax, -1
    je .fail
    mov [rsp + 12], eax             ; data offset of the copy
    mov eax, [rbx + PARA_LAYOUT_HEIGHT]
    add eax, 63
    sar eax, 6
    mov [rsp + 16], eax             ; height px
    mov edi, BLI_TEXT
    mov esi, [rsp]
    mov edx, [rsp + 4]
    mov ecx, [rsp + 8]
    mov r8d, [rsp + 16]
    xor r9d, r9d
    push 0
    push qword [rsp + 8 + 12]
    call vb_item
    add rsp, 16
    ; decorations and links read the scratch LAYOUT (still valid)
    mov rdi, rbx
    mov esi, [rsp]
    mov edx, [rsp + 4]
    call vb_decorations
    mov rdi, rbx
    mov esi, [rsp]
    mov edx, [rsp + 4]
    call vb_links_of
    mov eax, [rsp + 16]
    jmp .out
.fail:
    xor eax, eax
.out:
    add rsp, 24
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = LAYOUT, esi = x, edx = y: underline and strike-through fills for
; glyphs whose style run asks for them.
vb_decorations:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 40
    mov rbx, rdi
    mov [rsp], esi
    mov [rsp + 4], edx
    xor r12d, r12d                  ; line
.line:
    cmp r12d, [rbx + PARA_LAYOUT_NLINES]
    jae .out
    mov eax, [rbx + PARA_LAYOUT_LINES]
    add rax, rbx
    imul rcx, r12, PARA_LINE_BYTES
    lea r13, [rax + rcx]            ; line
    mov eax, [rbx + PARA_LAYOUT_GLYPHS]
    add rax, rbx
    mov ecx, [r13 + PARA_LINE_GLYPH]
    imul rcx, rcx, PARA_GLYPH_BYTES
    lea r14, [rax + rcx]            ; first glyph
    mov eax, [r13 + PARA_LINE_NGLYPHS]
    mov [rsp + 32], eax             ; glyphs left on the line
    mov dword [rsp + 8], -1         ; open segment run
.glyph:
    cmp dword [rsp + 32], 0
    je .flush_line
    movzx eax, word [r14 + PARA_GLYPH_RUN]
    imul rcx, rax, PARA_RUN_BYTES
    mov edx, [rbx + PARA_LAYOUT_RUNS]
    add rdx, rbx
    test dword [rdx + rcx + PARA_RUN_FLAGS], PARA_STYLE_UNDERLINE or PARA_STYLE_STRIKE
    jz .no_deco
    cmp eax, [rsp + 8]
    je .extend
    call .flush
    mov [rsp + 8], eax
    mov eax, [r14 + PARA_GLYPH_X]
    mov [rsp + 12], eax             ; x0 26.6
.extend:
    mov eax, [r14 + PARA_GLYPH_X]
    add eax, [r14 + PARA_GLYPH_ADVANCE]
    mov [rsp + 16], eax             ; x1
    jmp .glyph_next
.no_deco:
    call .flush
.glyph_next:
    add r14, PARA_GLYPH_BYTES
    dec dword [rsp + 32]
    jmp .glyph
.flush_line:
    call .flush
    inc r12d
    jmp .line
.out:
    add rsp, 40
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; emit the open segment of run [rsp+8] (frame is 8 bytes above here)
.flush:
    cmp dword [rsp + 8 + 8], -1
    je .flushed
    push rax
    mov eax, [rsp + 16 + 8]
    imul rcx, rax, PARA_RUN_BYTES
    mov edx, [rbx + PARA_LAYOUT_RUNS]
    add rdx, rbx
    lea rbp, [rdx + rcx]            ; run
    mov eax, [rsp + 16 + 12]
    sar eax, 6
    add eax, [rsp + 16]
    mov [rsp + 16 + 20], eax        ; x px
    mov eax, [rsp + 16 + 16]
    sub eax, [rsp + 16 + 12]
    add eax, 63
    sar eax, 6
    mov [rsp + 16 + 24], eax        ; w px
    mov eax, [r13 + PARA_LINE_BASELINE]
    sar eax, 6
    add eax, [rsp + 16 + 4]
    mov [rsp + 16 + 28], eax        ; baseline px
    test dword [rbp + PARA_RUN_FLAGS], PARA_STYLE_UNDERLINE
    jz .strike_check
    mov edi, [rsp + 16 + 20]
    mov esi, [rsp + 16 + 28]
    add esi, 2
    mov edx, [rsp + 16 + 24]
    mov ecx, 1
    mov r8d, [rbp + PARA_RUN_ARGB]
    call vb_rect
.strike_check:
    test dword [rbp + PARA_RUN_FLAGS], PARA_STYLE_STRIKE
    jz .done_flush
    mov eax, [rbp + PARA_RUN_SIZE_PX]
    shr eax, 16
    imul eax, eax, 5
    shr eax, 4                      ; ~0.3 em above the baseline
    mov esi, [rsp + 16 + 28]
    sub esi, eax
    mov edi, [rsp + 16 + 20]
    mov edx, [rsp + 16 + 24]
    mov ecx, 1
    mov r8d, [rbp + PARA_RUN_ARGB]
    call vb_rect
.done_flush:
    mov dword [rsp + 16 + 8], -1
    pop rax
.flushed:
    ret

; rdi = LAYOUT, esi = x, edx = y: one BLK_LINK per flattened link span,
; bounded by the caret boxes it covers.
vb_links_of:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 40
    mov rbx, rdi
    mov [rsp + 32], esi
    mov [rsp + 36], edx
    xor r12d, r12d
.link:
    cmp r12d, [r15 + NBB_FL_NLINKS]
    jae .out
    imul r13, r12, FL_SIZE
    add r13, [r15 + NBB_FLINKS + GB_PTR]
    mov dword [rsp], 0x7FFFFFFF     ; x0
    mov dword [rsp + 4], 0x7FFFFFFF ; y0
    mov dword [rsp + 8], 0x80000000 ; x1
    mov dword [rsp + 12], 0x80000000 ; y1
    xor r14d, r14d                  ; line
.line:
    cmp r14d, [rbx + PARA_LAYOUT_NLINES]
    jae .bounded
    mov eax, [rbx + PARA_LAYOUT_LINES]
    add rax, rbx
    imul rcx, r14, PARA_LINE_BYTES
    lea rdx, [rax + rcx]            ; line
    mov eax, [rbx + PARA_LAYOUT_BOXES]
    add rax, rbx
    mov ecx, [rdx + PARA_LINE_BOX]
    imul rcx, rcx, PARA_BOX_BYTES
    lea rbp, [rax + rcx]
    mov ecx, [rdx + PARA_LINE_NBOXES]
.box:
    test ecx, ecx
    jz .line_next
    mov eax, [rbp + PARA_BOX_START]
    cmp eax, [r13 + FL_START]
    jb .box_next
    mov eax, [rbp + PARA_BOX_END]
    cmp eax, [r13 + FL_END]
    ja .box_next
    mov eax, [rbp + PARA_BOX_X0]
    cmp eax, [rsp]
    jge .x0
    mov [rsp], eax
.x0:
    mov eax, [rbp + PARA_BOX_X1]
    cmp eax, [rsp + 8]
    jle .x1
    mov [rsp + 8], eax
.x1:
    mov eax, [rdx + PARA_LINE_TOP]
    cmp eax, [rsp + 4]
    jge .y0
    mov [rsp + 4], eax
.y0:
    add eax, [rdx + PARA_LINE_HEIGHT]
    cmp eax, [rsp + 12]
    jle .box_next
    mov [rsp + 12], eax
.box_next:
    add rbp, PARA_BOX_BYTES
    dec ecx
    jmp .box
.line_next:
    inc r14d
    jmp .line
.bounded:
    mov eax, [rsp]
    cmp eax, [rsp + 8]
    jge .next                       ; no visible box
    ; destination with its implied prefix
    lea rdi, [r15 + NBB_DEST]
    mov eax, [r13 + FL_PREFIX]
    xor ecx, ecx
    lea rsi, [s_mailto]
    mov edx, 7
    cmp eax, 1
    je .prefix
    lea rsi, [s_http]
    cmp eax, 2
    je .prefix
    xor edx, edx
.prefix:
    mov ecx, edx
    rep movsb
    mov rsi, [r13 + FL_DEST]
    mov ecx, [r13 + FL_DLEN]
    cmp ecx, NBL_DEST_MAX - 8
    jbe .dest_len
    mov ecx, NBL_DEST_MAX - 8
.dest_len:
    add edx, ecx
    rep movsb
    mov [rsp + 16], edx
    ; label: the link text
    mov eax, [r13 + FL_START]
    mov rcx, [r15 + NBB_TEXT + GB_PTR]
    add rcx, rax
    mov [rsp + 24], rcx
    mov eax, [r13 + FL_END]
    sub eax, [r13 + FL_START]
    mov [rsp + 20], eax
    mov edi, BLK_LINK
    mov esi, [rsp]
    sar esi, 6
    add esi, [rsp + 32]
    mov edx, [rsp + 4]
    sar edx, 6
    add edx, [rsp + 36]
    mov ecx, [rsp + 8]
    add ecx, 63
    sar ecx, 6
    add ecx, [rsp + 32]
    mov r8d, [rsp + 12]
    add r8d, 63
    sar r8d, 6
    add r8d, [rsp + 36]
    lea r9, [r15 + NBB_DEST]
    mov eax, [rsp + 16]             ; destination length
    mov r10, [rsp + 24]             ; label bytes
    mov r11d, [rsp + 20]            ; label length
    sub rsp, 8
    push r11
    push r10
    push rax
    call vb_link
    add rsp, 32
.next:
    inc r12d
    jmp .link
.out:
    add rsp, 40
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ blocks -------
; rdi = MDN records, esi = paragraph node -> eax its only child when that is
; an image (the paragraph is an embed line), else MD_NONE
embed_image:
    mov eax, esi
    imul rax, rax, MDN_SIZE
    mov ecx, [rdi + rax + MDN_FIRST]
    cmp ecx, MD_NONE
    je .none
    cmp ecx, [rdi + rax + MDN_LAST]
    jne .none
    imul rdx, rcx, MDN_SIZE
    cmp byte [rdi + rdx + MDN_KIND], MD_IMAGE
    jne .none
    mov eax, ecx
    ret
.none:
    mov eax, MD_NONE
    ret

; Lay out block node edi at (esi x, edx y) in ecx width -> eax new y.
lay_block:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 40
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    call node_at
    mov rbp, rax
    movzx eax, byte [rbp + MDN_KIND]
    cmp eax, MD_PARAGRAPH
    je .paragraph
    cmp eax, MD_HEADING
    je .heading
    cmp eax, MD_THEMATIC
    je .thematic
    cmp eax, MD_QUOTE
    je .quote
    cmp eax, MD_LIST
    je .list
    cmp eax, MD_CODE_BLOCK
    je .code
    cmp eax, MD_HTML_BLOCK
    je .code
    cmp eax, MD_TABLE
    je .table
    mov eax, r13d
    jmp .out
.paragraph:
    cmp dword [r15 + NBB_DEPTH], 0
    jne .plain_para
    ; an embed: the paragraph is exactly one image
    mov rdi, [r15 + NBB_NODES]
    mov esi, ebx
    call embed_image
    cmp eax, MD_NONE
    je .plain_para
    mov edi, eax
    mov esi, r12d
    mov edx, r13d
    mov ecx, r14d
    call lay_embed
    jmp .out
.plain_para:
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_BODY
    mov dword [r15 + NBB_SIZE_PX], BODY_PX
    mov dword [r15 + NBB_ARGB], COL_TEXT
    mov dword [r15 + NBB_STYLE], 0
    mov edi, ebx
    call fl_inlines
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    add eax, r13d
    add eax, VW_PARA_GAP
    cmp dword [r15 + NBB_TIGHT], 0
    je .out
    sub eax, VW_PARA_GAP - VW_TIGHT_GAP
    jmp .out
.heading:
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_HEAD
    movzx eax, byte [rbp + MDN_AUX]
    dec eax
    and eax, 7
    mov eax, [heading_px + rax*4]
    shl eax, 16
    mov [r15 + NBB_SIZE_PX], eax
    mov dword [r15 + NBB_ARGB], COL_TEXT
    mov dword [r15 + NBB_STYLE], 0
    mov edi, ebx
    call fl_inlines
    add r13d, 6
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    add eax, r13d
    add eax, VW_PARA_GAP
    jmp .out
.thematic:
    mov edi, r12d
    lea esi, [r13 + 8]
    mov edx, r14d
    mov ecx, 1
    mov r8d, COL_BORDER
    call vb_rect
    lea eax, [r13 + 17]
    jmp .out
.quote:
    inc dword [r15 + NBB_DEPTH]
    mov [rsp], r13d
    lea esi, [r12 + VW_QUOTE]
    lea ecx, [r14 - VW_QUOTE]
    mov edi, ebx
    mov edx, r13d
    call lay_children
    mov [rsp + 4], eax
    dec dword [r15 + NBB_DEPTH]
    mov edi, r12d
    mov esi, [rsp]
    mov edx, 3
    mov ecx, [rsp + 4]
    sub ecx, esi
    sub ecx, VW_PARA_GAP
    jle .quote_done
    mov r8d, COL_BORDER
    call vb_rect
.quote_done:
    mov eax, [rsp + 4]
    jmp .out
.list:
    mov edi, ebx
    mov esi, r12d
    mov edx, r13d
    mov ecx, r14d
    call lay_list
    jmp .out
.code:
    mov edi, ebx
    mov esi, r12d
    mov edx, r13d
    mov ecx, r14d
    call lay_code
    jmp .out
.table:
    mov edi, ebx
    mov esi, r12d
    mov edx, r13d
    mov ecx, r14d
    xor r8d, r8d
    call lay_table
.out:
    add rsp, 40
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Lay out the block children of node edi from (esi x, edx y), ecx width
; -> eax y after them.
lay_children:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    call node_at
    mov ebx, [rax + MDN_FIRST]
.child:
    cmp ebx, MD_NONE
    je .done
    mov edi, ebx
    mov esi, r12d
    mov edx, r13d
    mov ecx, r14d
    call lay_block
    mov r13d, eax
    mov edi, ebx
    call node_at
    mov ebx, [rax + MDN_NEXT]
    jmp .child
.done:
    mov eax, r13d
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; List node edi at (esi x, edx y), ecx width -> eax y
lay_list:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 40
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    call node_at
    mov rbp, rax
    mov eax, [r15 + NBB_TIGHT]
    mov [rsp + 16], eax
    xor eax, eax
    test word [rbp + MDN_FLAGS], MDF_TIGHT
    setnz al
    mov [r15 + NBB_TIGHT], eax
    inc dword [r15 + NBB_DEPTH]
    mov eax, [rbp + MDN_A]
    mov [rsp + 20], eax             ; ordered number
    mov ebx, [rbp + MDN_FIRST]
.item:
    cmp ebx, MD_NONE
    je .done
    ; marker
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_BODY
    mov dword [r15 + NBB_SIZE_PX], BODY_PX
    mov dword [r15 + NBB_ARGB], COL_MUTED
    mov dword [r15 + NBB_STYLE], 0
    test word [rbp + MDN_FLAGS], MDF_ORDERED
    jnz .number
    lea rsi, [s_bullet]
    mov edx, 3
    call fl_put
    jmp .marker
.number:
    lea rdi, [rsp]
    mov eax, [rsp + 20]
    call nbl_decimal
    mov al, [rbp + MDN_AUX]
    mov [rdi], al
    inc rdi
    lea rsi, [rsp]
    mov rdx, rdi
    sub rdx, rsi
    call fl_put
    inc dword [rsp + 20]
.marker:
    mov edi, r12d
    mov esi, r13d
    mov edx, VW_INDENT
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    mov edi, ebx
    lea esi, [r12 + VW_INDENT]
    mov edx, r13d
    lea ecx, [r14 - VW_INDENT]
    call lay_children
    cmp eax, r13d
    jne .advanced
    add eax, 20                     ; empty item keeps its marker line
.advanced:
    mov r13d, eax
    mov edi, ebx
    call node_at
    mov ebx, [rax + MDN_NEXT]
    jmp .item
.done:
    dec dword [r15 + NBB_DEPTH]
    mov eax, [rsp + 16]
    mov [r15 + NBB_TIGHT], eax
    mov eax, r13d
    cmp dword [r15 + NBB_TIGHT], 0
    je .out
    add eax, VW_PARA_GAP - VW_TIGHT_GAP ; a tight list ends with a normal gap
.out:
    add rsp, 40
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = value, rdi = destination -> digits written, rdi advanced
nbl_decimal:
    push rbx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div ebx
    add dl, '0'
    push rdx
    inc ecx
    test eax, eax
    jnz .div
.pop:
    pop rax
    stosb
    dec ecx
    jnz .pop
    pop rbx
    ret

; Code or HTML block node edi at (esi x, edx y), ecx width -> eax y.
; `run` and `output` fenced blocks at top level take their notebook roles.
lay_code:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 40
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    call node_at
    mov rbp, rax
    mov dword [rsp + 24], BLR_PLAIN ; role
    cmp dword [r15 + NBB_DEPTH], 0
    jne .role_known
    cmp byte [rbp + MDN_KIND], MD_CODE_BLOCK
    jne .role_known
    mov edi, ebx
    call fl_data                    ; info string
    cmp edx, 3
    jb .role_known
    cmp word [rsi], 'ru'
    jne .output
    cmp byte [rsi + 2], 'n'
    jne .output
    cmp edx, 3
    je .run
    cmp byte [rsi + 3], ' '
    jne .role_known
    ; "run error=<code>"
    cmp edx, 14
    jb .run
    cmp dword [rsi + 4], 'erro'
    jne .run
    lea rdi, [rsi + 10]
    lea ecx, [rdx - 10]
    xor eax, eax
.code_digits:
    test ecx, ecx
    jz .code_done
    movzx r8d, byte [rdi]
    sub r8d, '0'
    cmp r8d, 9
    ja .code_done
    imul eax, eax, 10
    add eax, r8d
    inc rdi
    dec ecx
    jmp .code_digits
.code_done:
    test eax, eax
    jnz .code_set
    mov eax, 1
.code_set:
    mov [r15 + NBB_RUNCODE], eax
.run:
    mov dword [rsp + 24], BLR_RUN
    jmp .role_known
.output:
    cmp edx, 6
    jne .role_known
    cmp dword [rsi], 'outp'
    jne .role_known
    cmp word [rsi + 4], 'ut'
    jne .role_known
    mov dword [rsp + 24], BLR_OUTPUT
.role_known:
    cmp dword [r15 + NBB_DEPTH], 0
    jne .gathered_role
    mov eax, [rsp + 24]
    mov [r15 + NBB_ROLE], eax
.gathered_role:
    ; gather the lines
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_MONO
    mov dword [r15 + NBB_SIZE_PX], MONO_PX
    mov dword [r15 + NBB_ARGB], COL_TEXT
    cmp dword [rsp + 24], BLR_OUTPUT
    jne .color
    mov dword [r15 + NBB_ARGB], COL_MUTED
.color:
    mov dword [r15 + NBB_STYLE], 0
    mov eax, [rbp + MDN_FIRST]
    mov [rsp], eax
    xor ecx, ecx
    mov [rsp + 4], ecx              ; lines emitted
.line:
    mov eax, [rsp]
    cmp eax, MD_NONE
    je .lines_done
    mov edi, eax
    call node_at
    mov [rsp + 8], rax
    cmp dword [rsp + 4], 0
    je .first
    lea rsi, [s_lf]
    mov edx, 1
    call fl_put
.first:
    inc dword [rsp + 4]
    mov rax, [rsp + 8]
    mov ecx, [rax + MDN_A]          ; spaces from a partly consumed tab
.spaces:
    test ecx, ecx
    jz .content
    push rcx
    sub rsp, 8
    lea rsi, [s_space]
    mov edx, 1
    call fl_put
    add rsp, 8
    pop rcx
    dec ecx
    jmp .spaces
.content:
    mov rax, [rsp + 8]
    mov esi, [rax + MDN_START]
    mov edx, [rax + MDN_END]
    sub edx, esi
    add rsi, [r15 + NBB_SRC]
    call fl_put
    mov rax, [rsp + 8]
    mov eax, [rax + MDN_NEXT]
    mov [rsp], eax
    jmp .line
.lines_done:
    cmp dword [rsp + 24], BLR_RUN
    je .run_cell
    ; panel, then the text over it
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1                      ; height patched below
    mov r8d, COL_PANEL
    cmp dword [rsp + 24], BLR_OUTPUT
    jne .panel_color
    mov r8d, COL_OUTPUT
.panel_color:
    call vb_rect
    mov eax, [r15 + NBB_NITEMS]
    dec eax
    mov [rsp + 16], eax
    lea edi, [r12 + 12]
    lea esi, [r13 + VW_CODE_PAD]
    lea edx, [r14 - 24]
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    add eax, 2 * VW_CODE_PAD
    mov ecx, [rsp + 16]
    shl rcx, 5
    add rcx, [r15 + NBB_ITEMS + GB_PTR]
    mov [rcx + BLI_H], eax
    add eax, r13d
    add eax, VW_PARA_GAP
    jmp .out
.run_cell:
    ; "$" gutter, the command line, a click span that copies it
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, COL_PANEL
    call vb_rect
    mov eax, [r15 + NBB_NITEMS]
    dec eax
    mov [rsp + 16], eax
    ; keep the line text for the click span
    mov rsi, [r15 + NBB_TEXT + GB_PTR]
    mov edx, [r15 + NBB_FL_LEN]
    cmp edx, NBL_DEST_MAX
    jbe .keep
    mov edx, NBL_DEST_MAX
.keep:
    lea rdi, [r15 + NBB_DEST]
    mov ecx, edx
    mov [rsp + 20], edx
    rep movsb
    lea edi, [r12 + VW_GUTTER]
    lea esi, [r13 + 6]
    lea edx, [r14 - VW_GUTTER - 120]
    cmp edx, 64
    jge .run_w
    mov edx, 64
.run_w:
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    mov [rsp + 4], eax
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_MONO
    mov dword [r15 + NBB_SIZE_PX], MONO_PX
    mov dword [r15 + NBB_ARGB], COL_ACCENT
    lea rsi, [s_dollar]
    mov edx, 1
    call fl_put
    lea edi, [r12 + 10]
    lea esi, [r13 + 6]
    mov edx, VW_GUTTER
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    mov eax, [rsp + 4]
    add eax, 12
    mov ecx, [rsp + 16]
    shl rcx, 5
    add rcx, [r15 + NBB_ITEMS + GB_PTR]
    mov [rcx + BLI_H], eax
    mov [rsp + 4], eax
    ; click span over the command text
    mov edi, BLK_RUN
    mov esi, r12d
    mov edx, r13d
    lea ecx, [r12 + r14]
    sub ecx, 120
    lea r8d, [r13 + rax]
    lea r9, [r15 + NBB_DEST]
    sub rsp, 8
    push 0
    push 0
    mov eax, [rsp + 24 + 20]
    push rax
    call vb_link
    add rsp, 32
    mov eax, [rsp + 4]
    add eax, r13d
    add eax, 4
.out:
    add rsp, 40
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Table node edi at (esi x, edx y), ecx width, r8 = TBJ whose column widths
; and cell layouts the round's nodes made (NBK_WIDTHS, NBK_CELL), or 0 to
; measure and lay the cells out here -> eax y.  Both give the same bytes.
TB_X     = 0
TB_Y     = 4
TB_W     = 8
TB_COLS  = 12
TB_SUM   = 16
TB_K     = 20                       ; cell number (row-major)
TB_ROWY  = 24
TB_ROWH  = 28
TB_CELL  = 32
TB_CX    = 36
TB_NODE  = 40
TB_TOP   = 44
TB_COLW  = 48
TB_JOB   = 56                       ; TBJ or 0
TB_COLP  = 64                       ; u32 column widths
TB_FRAME = 72
lay_table:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, TB_FRAME
    mov [rsp + TB_NODE], edi
    mov [rsp + TB_X], esi
    mov [rsp + TB_Y], edx
    mov [rsp + TB_TOP], edx
    mov [rsp + TB_W], ecx
    mov [rsp + TB_JOB], r8
    call node_at
    mov eax, [rax + MDN_A]
    test eax, eax
    jz .empty
    mov [rsp + TB_COLS], eax
    mov rcx, [rsp + TB_JOB]
    test rcx, rcx
    jz .measure
    mov rax, [rcx + TBJ_WIDTH]
    mov [rsp + TB_COLP], rax
    mov eax, [rcx + TBJ_SUM]
    mov [rsp + TB_SUM], eax
    jmp .rows
.measure:
    ; column widths: u32 per column in the builder's column buffer
    lea esi, [rax * 4 + 4]
    lea rdi, [r15 + NBB_COLS]
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .empty
    mov [rsp + TB_COLP], rax
    mov rdi, rax
    mov ecx, [rsp + TB_COLS]
    xor eax, eax
    rep stosd
    ; pass 1: max-content width of every cell
    mov edi, [rsp + TB_NODE]
    call node_at
    mov ebx, [rax + MDN_FIRST]      ; row
.p1_row:
    cmp ebx, MD_NONE
    je .p1_done
    mov edi, ebx
    call node_at
    mov r12d, [rax + MDN_FIRST]     ; cell
    xor ebp, ebp
    test word [rax + MDN_FLAGS], MDF_HEADER
    setnz bpl
.p1_cell:
    cmp r12d, MD_NONE
    je .p1_next_row
    mov edi, r12d
    mov esi, ebp
    call tb_measure
    mov r13d, eax
    mov edi, r12d
    call node_at
    mov ecx, [rax + MDN_A]
    cmp ecx, [rsp + TB_COLS]
    jae .p1_next_cell
    mov rdx, [rsp + TB_COLP]
    cmp r13d, [rdx + rcx*4]
    jbe .p1_next_cell
    mov [rdx + rcx*4], r13d
.p1_next_cell:
    mov edi, r12d
    call node_at
    mov r12d, [rax + MDN_NEXT]
    jmp .p1_cell
.p1_next_row:
    mov edi, ebx
    call node_at
    mov ebx, [rax + MDN_NEXT]
    jmp .p1_row
.p1_done:
    mov rdi, [rsp + TB_COLP]
    mov esi, [rsp + TB_COLS]
    mov edx, [rsp + TB_W]
    call tb_widths
    mov [rsp + TB_SUM], eax
.rows:
    ; pass 2: rows
    mov dword [rsp + TB_K], 0
    mov edi, [rsp + TB_NODE]
    call node_at
    mov ebx, [rax + MDN_FIRST]
    mov eax, [rsp + TB_Y]
    mov [rsp + TB_ROWY], eax
.row:
    cmp ebx, MD_NONE
    je .rows_done
    ; horizontal rule above the row
    mov edi, [rsp + TB_X]
    mov esi, [rsp + TB_ROWY]
    mov edx, [rsp + TB_SUM]
    mov ecx, 1
    mov r8d, COL_BORDER
    call vb_rect
    mov edi, ebx
    call node_at
    xor ebp, ebp
    test word [rax + MDN_FLAGS], MDF_HEADER
    setnz bpl
    mov r12d, [rax + MDN_FIRST]
    mov dword [rsp + TB_ROWH], 0
    test ebp, ebp
    jz .cells
    ; header band (painted below the header text)
    mov edi, [rsp + TB_X]
    mov esi, [rsp + TB_ROWY]
    inc esi
    mov edx, [rsp + TB_SUM]
    mov ecx, 1
    mov r8d, COL_PANEL
    call vb_rect
    mov eax, [r15 + NBB_NITEMS]
    dec eax
    mov [rsp + TB_CELL], eax
.cells:
    cmp r12d, MD_NONE
    je .row_done
    mov edi, r12d
    call node_at
    mov r13d, [rax + MDN_A]         ; column
    cmp r13d, [rsp + TB_COLS]
    jae .cell_next
    ; x of the column
    mov rdx, [rsp + TB_COLP]
    mov eax, [rsp + TB_X]
    xor ecx, ecx
.cx:
    cmp ecx, r13d
    jae .cx_done
    add eax, [rdx + rcx*4]
    inc ecx
    jmp .cx
.cx_done:
    mov [rsp + TB_CX], eax
    mov eax, [rdx + r13*4]
    mov [rsp + TB_COLW], eax
    mov rcx, [rsp + TB_JOB]
    test rcx, rcx
    jz .lay_cell
    ; the cell's layout from its NBK_CELL node, moved into place
    mov eax, [rsp + TB_K]
    mov rcx, [rcx + TBJ_BLS]
    mov rdi, [rcx + rax*8]
    mov esi, [rsp + TB_CX]
    add esi, VW_CELL_PAD
    mov edx, [rsp + TB_ROWY]
    add edx, 5
    call vb_append
    jmp .cell_h
.lay_cell:
    mov edi, r12d
    mov esi, ebp
    mov edx, [rsp + TB_COLW]
    call tb_cell_flat
    mov edi, [rsp + TB_CX]
    add edi, VW_CELL_PAD
    mov esi, [rsp + TB_ROWY]
    add esi, 5
    call vb_flat_para
.cell_h:
    cmp eax, [rsp + TB_ROWH]
    jbe .cell_next
    mov [rsp + TB_ROWH], eax
.cell_next:
    inc dword [rsp + TB_K]
    mov edi, r12d
    call node_at
    mov r12d, [rax + MDN_NEXT]
    jmp .cells
.row_done:
    mov eax, [rsp + TB_ROWH]
    add eax, 10
    test ebp, ebp
    jz .row_h
    mov ecx, [rsp + TB_CELL]
    shl rcx, 5
    add rcx, [r15 + NBB_ITEMS + GB_PTR]
    lea edx, [rax - 1]
    mov [rcx + BLI_H], edx
.row_h:
    add [rsp + TB_ROWY], eax
    mov edi, ebx
    call node_at
    mov ebx, [rax + MDN_NEXT]
    jmp .row
.rows_done:
    ; bottom rule and the column rules
    mov edi, [rsp + TB_X]
    mov esi, [rsp + TB_ROWY]
    mov edx, [rsp + TB_SUM]
    mov ecx, 1
    mov r8d, COL_BORDER
    call vb_rect
    mov eax, [rsp + TB_X]
    mov [rsp + TB_CX], eax
    xor r13d, r13d
.vrule:
    mov edi, [rsp + TB_CX]
    mov esi, [rsp + TB_TOP]
    mov edx, 1
    mov ecx, [rsp + TB_ROWY]
    sub ecx, esi
    inc ecx
    mov r8d, COL_BORDER
    call vb_rect
    cmp r13d, [rsp + TB_COLS]
    jae .vruled
    mov rdx, [rsp + TB_COLP]
    mov eax, [rdx + r13*4]
    add [rsp + TB_CX], eax
    inc r13d
    cmp r13d, [rsp + TB_COLS]
    jb .vrule
    dec dword [rsp + TB_CX]         ; the last rule inside the table width
    jmp .vrule
.vruled:
    mov eax, [rsp + TB_ROWY]
    add eax, 1 + VW_PARA_GAP
    jmp .out
.empty:
    mov eax, [rsp + TB_Y]
.out:
    add rsp, TB_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = cell node, esi = 1 header -> eax the cell's max-content width with
; its padding, at most VW_COL_LIMIT; 0 when its layout failed
tb_measure:
    sub rsp, 8
    call tb_flatten
    call fl_ensure_run
    mov rdi, [r15 + NBB_TEXT + GB_PTR]
    mov esi, [r15 + NBB_FL_LEN]
    mov rdx, [r15 + NBB_RUNS + GB_PTR]
    mov ecx, [r15 + NBB_FL_NRUNS]
    mov r8d, VW_UNBOUNDED
    mov r9d, PARA_ALIGN_LEFT
    lea rax, [r15 + NBB_PARA]
    sub rsp, 8
    push rax
    call nbl_para
    add rsp, 16
    test rax, rax
    jz .out
    mov eax, [rax + PARA_LAYOUT_WIDTH]
    add eax, 63
    sar eax, 6
    add eax, 2 * VW_CELL_PAD
    cmp eax, VW_COL_LIMIT
    jbe .out
    mov eax, VW_COL_LIMIT
.out:
    add rsp, 8
    ret

; rdi = u32 column widths (max-content), esi = columns, edx = available
; width: empty columns get their padding, and when the sum exceeds the
; width every column shrinks in proportion -> eax the table width.
tb_widths:
    mov r8, rdi
    mov r9d, edx
    xor ecx, ecx
    xor eax, eax
.sum:
    cmp ecx, esi
    jae .summed
    cmp dword [r8 + rcx*4], 2 * VW_CELL_PAD + 8
    jae .min_ok
    mov dword [r8 + rcx*4], 2 * VW_CELL_PAD + 8
.min_ok:
    add eax, [r8 + rcx*4]
    inc ecx
    jmp .sum
.summed:
    cmp eax, r9d
    jbe .fits
    mov r10d, eax                   ; the sum
    xor ecx, ecx
.shrink:
    cmp ecx, esi
    jae .fits
    mov eax, [r8 + rcx*4]
    imul rax, r9
    xor edx, edx
    div r10
    cmp eax, 2 * VW_CELL_PAD + 4
    jae .shrunk
    mov eax, 2 * VW_CELL_PAD + 4
.shrunk:
    mov [r8 + rcx*4], eax
    inc ecx
    jmp .shrink
.fits:
    xor eax, eax
    xor ecx, ecx
.width:
    cmp ecx, esi
    jae .done
    add eax, [r8 + rcx*4]
    inc ecx
    jmp .width
.done:
    ret

; edi = cell node, esi = 1 header, edx = column width: flatten the cell ->
; ecx its PARA_ALIGN_*, edx the text width (the column less its padding,
; at least 4)
tb_cell_flat:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    mov r12d, edx
    call tb_flatten
    mov edi, ebx
    call node_at
    movzx eax, byte [rax + MDN_AUX]
    mov ecx, PARA_ALIGN_LEFT
    cmp eax, MD_ALIGN_CENTER
    jne .not_center
    mov ecx, PARA_ALIGN_CENTER
.not_center:
    cmp eax, MD_ALIGN_RIGHT
    jne .aligned
    mov ecx, PARA_ALIGN_RIGHT
.aligned:
    lea edx, [r12 - 2 * VW_CELL_PAD]
    cmp edx, 4
    jge .out
    mov edx, 4
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi = cell node, esi = 1 header: flatten the cell in the table style
tb_flatten:
    push rbx
    mov ebx, edi
    push rsi
    call fl_reset
    pop rsi
    mov eax, FACE_SANS
    test esi, esi
    jz .face
    or eax, FACE_STYLE_BOLD
.face:
    mov [r15 + NBB_FACE], eax
    mov dword [r15 + NBB_SIZE_PX], TABLE_PX
    mov dword [r15 + NBB_ARGB], COL_TEXT
    mov dword [r15 + NBB_STYLE], 0
    mov edi, ebx
    call fl_inlines
    pop rbx
    ret

; Embed: image node edi (the paragraph's only child) at (esi x, edx y), ecx
; width -> eax y
EM_X     = 0
EM_Y     = 4
EM_W     = 8
EM_KIND  = 12
EM_H     = 16
EM_DW    = 20
EM_REQ   = 24
EM_STAT  = 24 + IR_SIZE
EM_FRAME = EM_STAT + 40
lay_embed:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, EM_FRAME
    mov ebx, edi
    mov [rsp + EM_X], esi
    mov [rsp + EM_Y], edx
    mov [rsp + EM_W], ecx
    mov dword [r15 + NBB_ROLE], BLR_EMBED
    ; the record: kind, object, path
    lea rdi, [r15 + NBB_EMBED]
    xor eax, eax
    mov ecx, BLE_HDR / 8
    rep stosq
    mov edi, ebx
    call fl_data                    ; destination
    cmp edx, NBL_DEST_MAX - 1
    jbe .path_len
    mov edx, NBL_DEST_MAX - 1
.path_len:
    mov [r15 + NBB_EMBED + BLE_PATH_LEN], edx
    lea rdi, [r15 + NBB_EMBED + BLE_PATH]
    mov ecx, edx
    rep movsb
    mov byte [rdi], 0
    ; kind from the alt text
    call fl_reset
    mov dword [r15 + NBB_FACE], FACE_SANS
    mov dword [r15 + NBB_SIZE_PX], TABLE_PX
    mov dword [r15 + NBB_ARGB], COL_TEXT
    mov dword [r15 + NBB_STYLE], 0
    mov edi, ebx
    call fl_inlines
    mov rsi, [r15 + NBB_TEXT + GB_PTR]
    mov edx, [r15 + NBB_FL_LEN]
    call embed_kind_of_alt          ; eax kind or -1
    mov [rsp + EM_KIND], eax
    ; the object
    mov edi, 1
    lea rsi, [r15 + NBB_EMBED + BLE_PATH]
    mov edx, [r15 + NBB_EMBED + BLE_PATH_LEN]
    call fs_find
    mov [r15 + NBB_EMBED + BLE_OBJECT], rax
    test rax, rax
    jz .missing
    mov rdi, rax
    lea rsi, [r15 + NBB_EMBED + BLE_BYTES]
    xor edx, edx
    lea rcx, [rsp + EM_REQ + IR_REV]
    call fs_stat
    test eax, eax
    jnz .missing
    cmp dword [rsp + EM_KIND], -1
    jne .kind_known
    ; an unlabelled embed: sniff the object
    mov rdi, [r15 + NBB_EMBED + BLE_OBJECT]
    xor esi, esi
    lea rdx, [nbl_sniff]
    mov ecx, MEDIA_SNIFF_WINDOW
    lea r9, [ui_fs_op]
    call fs_read
    test eax, eax
    js .missing
    lea rdi, [nbl_sniff]
    mov esi, eax
    xor edx, edx
    call media_sniff
    call embed_kind_of_media
    mov [rsp + EM_KIND], eax
.kind_known:
    mov eax, [rsp + EM_KIND]
    mov [r15 + NBB_EMBED + BLE_KIND], eax
    cmp eax, OUT_EMBED_IMAGE
    je .image
    mov dword [rsp + EM_H], VW_EMBED_INFO_H
    cmp eax, OUT_EMBED_SVG
    je .svg
    cmp eax, OUT_EMBED_VIDEO
    je .video
    cmp eax, OUT_EMBED_AUDIO
    jne .box
    mov dword [rsp + EM_H], VW_EMBED_MEDIA_H
    jmp .box
.svg:
    ; the drawing's intrinsic size from its parsed render tree
    mov rdi, [r15 + NBB_EMBED + BLE_OBJECT]
    mov rsi, [rsp + EM_REQ + IR_REV]
    call nbl_svg_tree
    mov [r15 + NBB_EMBED + BLE_STATUS], edx
    test rax, rax
    jz .box
    cvttss2si ecx, dword [rax + SVG_TREE_WIDTH]
    cvttss2si edx, dword [rax + SVG_TREE_HEIGHT]
    test ecx, ecx
    jle .box
    test edx, edx
    jle .box
    mov [rsp + EM_REQ + IR_WIDTH], ecx
    mov [rsp + EM_REQ + IR_HEIGHT], edx
    mov dword [rsp + EM_REQ + IR_FRAMES], 1
    jmp .sized
.video:
    ; a 16:9 picture box at the column width (the frame is letterboxed
    ; into it) above the player controls
    mov eax, [rsp + EM_W]
    imul eax, eax, 9
    shr eax, 4
    cmp eax, VW_EMBED_MAX_H
    jbe .video_h
    mov eax, VW_EMBED_MAX_H
.video_h:
    add eax, VW_VIDEO_BAR_H
    mov [rsp + EM_H], eax
    jmp .box
.image:
    mov rax, [r15 + NBB_EMBED + BLE_OBJECT]
    mov [rsp + EM_REQ + IR_OBJECT], rax
    mov qword [rsp + EM_REQ + IR_DISP_W], 0
    lea rax, [ui_task_wait]
    mov [rsp + EM_REQ + IR_WAIT], rax
    mov dword [rsp + EM_REQ + IR_FLAGS], IMGC_SIZE_ONLY
    lea rdi, [rsp + EM_REQ]
    call imgc_request
    mov [r15 + NBB_EMBED + BLE_STATUS], eax
    cmp eax, IMGC_READY
    je .sized
    mov dword [rsp + EM_H], VW_EMBED_PROBE_H
    cmp eax, IMGC_PENDING
    jne .box                        ; decode error: the box reports it
    or dword [r15 + NBB_FLAGS], BLF_PROVISIONAL
    jmp .box
.sized:
    mov eax, [rsp + EM_REQ + IR_FRAMES]
    mov [r15 + NBB_EMBED + BLE_FRAMES], eax
    mov eax, [rsp + EM_REQ + IR_WIDTH]
    mov [r15 + NBB_EMBED + BLE_IW], eax
    mov ecx, [rsp + EM_REQ + IR_HEIGHT]
    mov [r15 + NBB_EMBED + BLE_IH], ecx
    test eax, eax
    jz .box
    ; scale to the column, then to the height cap
    mov edx, [rsp + EM_W]
    cmp eax, edx
    jbe .w_ok
    mov eax, edx
.w_ok:
    mov [rsp + EM_DW], eax
    imul eax, [r15 + NBB_EMBED + BLE_IH]
    xor edx, edx
    div dword [r15 + NBB_EMBED + BLE_IW]
    cmp eax, VW_EMBED_MAX_H
    jbe .h_ok
    mov eax, VW_EMBED_MAX_H
    imul eax, [r15 + NBB_EMBED + BLE_IW]
    xor edx, edx
    div dword [r15 + NBB_EMBED + BLE_IH]
    mov [rsp + EM_DW], eax
    mov eax, VW_EMBED_MAX_H
.h_ok:
    test eax, eax
    jnz .h_set
    inc eax
.h_set:
    mov [rsp + EM_H], eax
    lea rsi, [r15 + NBB_EMBED]
    mov edx, BLE_HDR
    add edx, [r15 + NBB_EMBED + BLE_PATH_LEN]
    call vb_data
    mov edi, BLI_EMBED
    mov esi, [rsp + EM_X]
    mov edx, [rsp + EM_Y]
    mov ecx, [rsp + EM_DW]
    mov r8d, [rsp + EM_H]
    xor r9d, r9d
    push 0
    push rax
    call vb_item
    add rsp, 16
    jmp .done
.missing:
    mov qword [r15 + NBB_EMBED + BLE_OBJECT], 0
    mov dword [rsp + EM_H], VW_EMBED_INFO_H
    mov eax, [rsp + EM_KIND]
    cmp eax, -1
    jne .missing_kind
    mov eax, OUT_EMBED_IMAGE
.missing_kind:
    mov [r15 + NBB_EMBED + BLE_KIND], eax
.box:
    lea rsi, [r15 + NBB_EMBED]
    mov edx, BLE_HDR
    add edx, [r15 + NBB_EMBED + BLE_PATH_LEN]
    call vb_data
    mov edi, BLI_EMBED
    mov esi, [rsp + EM_X]
    mov edx, [rsp + EM_Y]
    mov ecx, [rsp + EM_W]
    mov r8d, [rsp + EM_H]
    xor r9d, r9d
    push 0
    push rax
    call vb_item
    add rsp, 16
.done:
    mov eax, [rsp + EM_Y]
    add eax, [rsp + EM_H]
    add eax, VW_PARA_GAP
    add rsp, EM_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rsi = alt text, edx = length -> eax OUT_EMBED_* or -1
embed_kind_of_alt:
    xor ecx, ecx
.kind:
    cmp ecx, 4
    jae .none
    mov rdi, [embed_names + rcx*8]
    xor eax, eax
.cmp:
    cmp eax, edx
    je .end
    mov r8b, [rdi + rax]
    test r8b, r8b
    jz .next
    cmp r8b, [rsi + rax]
    jne .next
    inc eax
    jmp .cmp
.end:
    cmp byte [rdi + rax], 0
    jne .next
    mov eax, ecx
    ret
.next:
    inc ecx
    jmp .kind
.none:
    mov eax, -1
    ret

; eax = MEDIA_KIND_* -> eax OUT_EMBED_*
embed_kind_of_media:
    cmp eax, MEDIA_KIND_SVG
    je .svg
    cmp eax, MEDIA_KIND_OGG
    je .audio
    cmp eax, MEDIA_KIND_WAV
    je .audio
    cmp eax, MEDIA_KIND_FLAC
    je .audio
    cmp eax, MEDIA_KIND_IVF
    je .video
    cmp eax, MEDIA_KIND_WEBM
    je .video
    cmp eax, MEDIA_KIND_AV1_OBU
    je .video
    cmp eax, MEDIA_KIND_AV2_OBU
    je .video
    mov eax, OUT_EMBED_IMAGE
    ret
.svg:
    mov eax, OUT_EMBED_SVG
    ret
.audio:
    mov eax, OUT_EMBED_AUDIO
    ret
.video:
    mov eax, OUT_EMBED_VIDEO
    ret

; ------------------------------------------------------------- source ------
; attribute bits per source byte
SA_BOLD   = 1
SA_ITALIC = 2
SA_DIM    = 4
SA_LINK   = 8
SA_CODE   = 16
SA_STRIKE = 32
SA_HEAD   = 64                      ; heading: level in sa_level byte array

; Mark the byte range [esi, edx) (unit offsets) with attribute bits cl,
; clipped to the laid-out bytes [0, NBB_SA_LEN) (NBB_SA_SHIFT may be
; negative).
sa_mark:
    mov rdi, [r15 + NBB_ATTR + GB_PTR]
    add esi, [r15 + NBB_SA_SHIFT]
    add edx, [r15 + NBB_SA_SHIFT]
    test esi, esi
    jns .loop
    xor esi, esi                    ; starts before the piece
.loop:
    cmp esi, edx
    jge .done
    cmp esi, [r15 + NBB_SA_LEN]
    jae .done
    or [rdi + rsi], cl
    inc esi
    jmp .loop
.done:
    ret

; Walk the unit's nodes and fill the attribute bytes.
sa_walk:
    push rbx
    push r12
    push r13
    sub rsp, 16
    xor ebx, ebx
.node:
    cmp ebx, [r15 + NBB_COUNT]
    jae .out
    mov edi, ebx
    call node_at
    mov r12, rax
    movzx eax, byte [r12 + MDN_KIND]
    cmp eax, MD_HEADING
    je .heading
    cmp eax, MD_STRONG
    je .strong
    cmp eax, MD_EMPH
    je .emph
    cmp eax, MD_STRIKE
    je .strike
    cmp eax, MD_CODE
    je .code
    cmp eax, MD_LINK
    je .link
    cmp eax, MD_IMAGE
    je .link
    cmp eax, MD_AUTOLINK
    je .link
    cmp eax, MD_CODE_BLOCK
    je .fences
    cmp eax, MD_THEMATIC
    je .all_dim
    cmp eax, MD_ITEM
    je .markers
    jmp .next
.heading:
    mov esi, [r12 + MDN_START]
    mov edx, [r12 + MDN_END]
    mov cl, SA_HEAD or SA_BOLD
    call sa_mark
    ; level per byte
    mov esi, [r12 + MDN_START]
    mov edx, [r12 + MDN_END]
    add esi, [r15 + NBB_SA_SHIFT]
    add edx, [r15 + NBB_SA_SHIFT]
    mov rdi, [r15 + NBB_LEVEL + GB_PTR]
    mov al, [r12 + MDN_AUX]
    test esi, esi
    jns .level
    xor esi, esi
.level:
    cmp esi, edx
    jge .markers
    cmp esi, [r15 + NBB_SA_LEN]
    jae .markers
    mov [rdi + rsi], al
    inc esi
    jmp .level
.strong:
    mov cl, SA_BOLD
    jmp .span
.emph:
    mov cl, SA_ITALIC
    jmp .span
.strike:
    mov cl, SA_STRIKE
    jmp .span
.code:
    mov cl, SA_CODE
    jmp .span
.link:
    mov cl, SA_LINK
.span:
    mov [rsp], cl
    mov esi, [r12 + MDN_START]
    mov edx, [r12 + MDN_END]
    call sa_mark
.markers:
    ; bytes of the node outside its children are markup
    mov eax, [r12 + MDN_FIRST]
    cmp eax, MD_NONE
    je .next
    mov edi, eax
    call node_at
    mov edx, [rax + MDN_START]
    mov esi, [r12 + MDN_START]
    mov cl, SA_DIM
    call sa_mark
    mov edi, [r12 + MDN_LAST]
    call node_at
    mov esi, [rax + MDN_END]
    mov edx, [r12 + MDN_END]
    movzx eax, byte [r12 + MDN_KIND]
    cmp eax, MD_ITEM
    je .next                        ; an item's tail is its content
    cmp eax, MD_HEADING
    je .heading_tail
    mov cl, SA_DIM
    call sa_mark
    jmp .next
.heading_tail:
    ; setext underline / closing #s: the rest of the heading's lines
    mov cl, SA_DIM
    call sa_mark
    jmp .next
.fences:
    mov eax, [r12 + MDN_FIRST]
    cmp eax, MD_NONE
    je .all_dim
    jmp .markers
.all_dim:
    mov esi, [r12 + MDN_START]
    mov edx, [r12 + MDN_END]
    mov cl, SA_DIM
    call sa_mark
.next:
    inc ebx
    jmp .node
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; Build style runs from the attribute bytes of NBB_TEXT [NBB_BASE,
; NBB_SA_END) (the segment's bytes), relative to NBB_BASE.
sa_runs:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, [r15 + NBB_BASE]
.byte:
    cmp ebx, [r15 + NBB_SA_END]
    jae .done
    mov rdi, [r15 + NBB_ATTR + GB_PTR]
    movzx eax, byte [rdi + rbx]
    mov ecx, FACE_MONO
    test eax, SA_BOLD
    jz .italic
    or ecx, FACE_STYLE_BOLD
.italic:
    test eax, SA_ITALIC
    jz .face
    or ecx, FACE_STYLE_ITALIC
.face:
    mov [r15 + NBB_FACE], ecx
    mov dword [r15 + NBB_SIZE_PX], MONO_PX
    test eax, SA_HEAD
    jz .size
    mov rdi, [r15 + NBB_LEVEL + GB_PTR]
    movzx ecx, byte [rdi + rbx]
    dec ecx
    and ecx, 7
    mov ecx, [heading_px + rcx*4]
    shl ecx, 16
    mov [r15 + NBB_SIZE_PX], ecx
.size:
    mov ecx, COL_TEXT
    test eax, SA_LINK or SA_CODE
    jz .dim
    mov ecx, COL_ACCENT
.dim:
    test eax, SA_DIM
    jz .color
    and ecx, 0x00FFFFFF
    or ecx, 0x80000000              ; markers at half alpha
.color:
    mov [r15 + NBB_ARGB], ecx
    xor ecx, ecx
    test eax, SA_LINK
    jz .flags
    or ecx, PARA_STYLE_UNDERLINE
.flags:
    test eax, SA_STRIKE
    jz .flags_set
    or ecx, PARA_STYLE_STRIKE
.flags_set:
    mov [r15 + NBB_STYLE], ecx
    inc ebx
    mov eax, ebx
    sub eax, [r15 + NBB_BASE]
    mov [r15 + NBB_FL_LEN], eax
    call fl_run_extend
    jmp .byte
.done:
    call fl_ensure_run
    add rsp, 8
    pop r12
    pop rbx
    ret

; nbl_segment(rdi = MDOC, esi = segment index (0..blocks), rdx = out
; {u64 start, u64 end}) -> eax 0 or 1 (index out of range).  Segment i is
; [end of block i-1 or 0, end of block i); the last segment (i = block
; count) is the text after the last block (possibly empty).
nbl_segment:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    xor eax, eax
    test r12d, r12d
    jz .start
    lea esi, [r12 - 1]
    mov rdi, rbx
    call mdoc_block
    mov eax, [rax + MB_END]
.start:
    mov [r13], rax
    cmp r12d, [rbx + MDOC_NBLOCKS]
    ja .bad
    jb .block
    mov rdi, rbx
    call mdoc_bytes
    mov [r13 + 8], rax
    jmp .ok
.block:
    mov rdi, rbx
    mov esi, r12d
    call mdoc_block
    mov eax, [rax + MB_END]
    mov [r13 + 8], rax
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Pieces.  The editor lays a segment out in pieces so that only visible
; bytes are ever laid out: piece k of a segment of L bytes starts at 0 for
; k = 0, else at boundary(k): the byte after the last line feed in the
; window (k*C - C, k*C] of segment offsets (C = NBL_SRC_CHUNK), or, without
; one, the last scalar start in (k*C - 4, k*C].  Each boundary depends only
; on its own window, so a piece's range is found reading C + 1 bytes;
; windows are disjoint, so boundaries strictly increase and a piece holds
; fewer than 2C bytes.  A segment has max(1, ceil(L / C)) pieces.  A long
; line wraps at its piece boundaries.
;
; nbl_pieces(rdi = MDOC, esi = segment) -> eax piece count (0: no segment)
nbl_pieces:
    sub rsp, 24
    lea rdx, [rsp]
    call nbl_segment
    test eax, eax
    jnz .none
    mov rax, [rsp + 8]
    sub rax, [rsp]
    add rax, NBL_SRC_CHUNK - 1
    shr rax, NBL_SRC_SHIFT
    jnz .out
    mov eax, 1
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 24
    ret

; nbl_piece(rdi = MDOC, esi = segment, edx = piece, rcx = out {u64 start,
; u64 end} document offsets) -> eax 0, or 1 (no such piece / read error)
NP_OUT   = 0
NP_SEG   = 8                        ; {start, end} of the segment
NP_K     = 24
NP_FRAME = 48
nbl_piece:
    push rbx
    push r12
    push r13
    sub rsp, NP_FRAME
    mov rbx, rdi
    mov [rsp + NP_OUT], rcx
    mov [rsp + NP_K], edx
    lea rdx, [rsp + NP_SEG]
    call nbl_segment
    test eax, eax
    jnz .bad
    mov r12, [rsp + NP_SEG + 8]
    sub r12, [rsp + NP_SEG]         ; L
    lea rax, [r12 + NBL_SRC_CHUNK - 1]
    shr rax, NBL_SRC_SHIFT
    jnz .count
    mov eax, 1
.count:
    mov r13d, eax                   ; pieces
    mov esi, [rsp + NP_K]
    cmp esi, r13d
    jae .bad
    mov rdi, [rsp + NP_SEG]
    call np_boundary
    cmp rax, -1
    je .bad
    mov rcx, [rsp + NP_OUT]
    add rax, [rsp + NP_SEG]
    mov [rcx], rax
    mov esi, [rsp + NP_K]
    inc esi
    mov rax, r12
    cmp esi, r13d
    jae .end
    mov rdi, [rsp + NP_SEG]
    call np_boundary
    cmp rax, -1
    je .bad
.end:
    mov rcx, [rsp + NP_OUT]
    add rax, [rsp + NP_SEG]
    mov [rcx + 8], rax
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, NP_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; rbx = MDOC, rdi = segment start, esi = k (k*C < segment length) -> rax
; boundary(k) as a segment offset, -1 on a read error.
np_boundary:
    push r12
    xor eax, eax
    test esi, esi
    jz .out
    mov r12d, esi
    shl r12, NBL_SRC_SHIFT          ; t = k*C
    ; bytes [t - C, t] of the segment
    lea rsi, [rdi + r12 - NBL_SRC_CHUNK]
    mov rdi, rbx
    mov edx, NBL_SRC_CHUNK + 1
    lea rcx, [np_window]
    call mdoc_read
    cmp rax, NBL_SRC_CHUNK + 1
    jne .error
    lea rdx, [np_window]
    mov ecx, NBL_SRC_CHUNK          ; window index of t
.lf:
    test ecx, ecx
    jz .scalar
    cmp byte [rdx + rcx - 1], 10
    je .cut
    dec ecx
    jmp .lf
.scalar:
    mov ecx, NBL_SRC_CHUNK
.back:
    mov al, [rdx + rcx]
    and al, 0xC0
    cmp al, 0x80
    jne .cut
    cmp ecx, NBL_SRC_CHUNK - 3
    jbe .cut                        ; ill-formed: cut at t - 3
    dec ecx
    jmp .back
.cut:
    lea rax, [r12 + rcx - NBL_SRC_CHUNK]
    jmp .out
.error:
    mov rax, -1
.out:
    pop r12
    ret

; Source-mode layout of piece ecx of segment esi of MDOC rdi at width edx ->
; eax height (0 failure), one TEXT item (BLI_AUX = 0) in the builder.  The
; piece's final line feed is not laid out (it ends the line; no empty line
; follows it).
lay_source:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov rdi, rbx
    mov esi, r12d
    mov edx, ecx
    lea rcx, [rsp]
    call nbl_piece
    test eax, eax
    jnz .fail
    mov r14, [rsp + 8]
    sub r14, [rsp]                  ; piece bytes
    mov [r15 + NBB_SA_LEN], r14d
    call fl_reset
    lea rsi, [r14 + 16]
    lea rdi, [r15 + NBB_TEXT]
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .fail
    test r14, r14
    jz .read
    mov rdi, rbx
    mov rsi, [rsp]
    mov rdx, r14
    mov rcx, rax
    call mdoc_read
    cmp rax, r14
    jne .fail
.read:
    lea rsi, [r14 + 16]
    lea rdi, [r15 + NBB_ATTR]
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rcx, r14
    xor eax, eax
    rep stosb
    lea rsi, [r14 + 16]
    lea rdi, [r15 + NBB_LEVEL]
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .fail
    ; the block's unit, shifted to the piece (negative when the block
    ; starts before it; sa_mark clips to the piece)
    cmp r12d, [rbx + MDOC_NBLOCKS]
    jae .styled
    mov rdi, rbx
    mov esi, r12d
    call mdoc_block
    mov ecx, [rax + MB_START]
    sub rcx, [rsp]
    mov [r15 + NBB_SA_SHIFT], ecx
    mov rdi, [rax + MB_UNIT]
    call vw_use_unit
    call sa_walk
.styled:
    mov ecx, r14d
    test ecx, ecx
    jz .text_len
    mov rdx, [r15 + NBB_TEXT + GB_PTR]
    cmp byte [rdx + rcx - 1], 10
    jne .text_len
    dec ecx                         ; its final line feed
.text_len:
    mov [r15 + NBB_SA_END], ecx
    mov dword [r15 + NBB_BASE], 0
    mov dword [r15 + NBB_FL_NRUNS], 0
    mov dword [r15 + NBB_FL_NLINKS], 0
    mov dword [r15 + NBB_FL_LEN], 0
    call sa_runs
    mov eax, [r15 + NBB_SA_END]
    mov [r15 + NBB_FL_LEN], eax
    xor edi, edi
    xor esi, esi
    mov edx, r13d
    mov ecx, PARA_ALIGN_LEFT
    call vb_flat_para
    test eax, eax
    jnz .out
.fail:
    xor eax, eax
.out:
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = MBU: make it the unit the layout routines read
vw_use_unit:
    mov rax, [rdi + MBU_NODES]
    mov [r15 + NBB_NODES], rax
    mov rax, [rdi + MBU_SRC]
    mov [r15 + NBB_SRC], rax
    mov rax, [rdi + MBU_SIDE]
    mov [r15 + NBB_SIDE], rax
    mov eax, [rdi + MBU_COUNT]
    mov [r15 + NBB_COUNT], eax
    ret

; ------------------------------------------------------------ drawings ----
; Parsed SVG drawings (lib/graphics/svg.inc render trees), keyed by fs object
; id and revision: NBL_SVGS entries, each tree in its own vmap pages.  A
; tree painted in the current frame is borrowed by the renderer until
; render_execute returns (svg_paint contract), so an entry stamped with the
; current frame (nbl_svg_frame) is never evicted.
NBL_SVGS        = 8
SVC_OBJ         = 0
SVC_REV         = 8
SVC_TREE        = 16
SVC_PAGES       = 24
SVC_STAMP       = 32
SVC_SIZE        = 40
NBL_SVG_MAX_SCRATCH = 256 shl 20

; nbl_svg_frame_begin(): a new frame starts (called by the view's paint)
nbl_svg_frame_begin:
    inc dword [nbl_svg_frame]
    ret

; nbl_svg_tree(rdi = object id, rsi = revision) -> rax tree (stamped with
; the current frame) or 0, edx SVG_* / IMGC-like status (SVG_OK on hits).
nbl_svg_tree:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, SVG_IN_BYTES + 24
    mov r12, rdi
    mov r13, rsi
    lea rbx, [nbl_svgs]
    mov ecx, NBL_SVGS
.find:
    cmp [rbx + SVC_OBJ], r12
    jne .next
    cmp [rbx + SVC_REV], r13
    jne .next
    cmp qword [rbx + SVC_TREE], 0
    jne .hit
.next:
    add rbx, SVC_SIZE
    dec ecx
    jnz .find
    ; read the document
    mov rdi, r12
    lea rsi, [rsp + SVG_IN_BYTES]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .io
    mov r14, [rsp + SVG_IN_BYTES]   ; bytes
    cmp r14, 1 shl 24
    ja .io
    lea rsi, [r14 + 16]
    lea rdi, [svg_src]
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .nomem
    mov [rsp + SVG_IN_SRC], rax
    mov rdi, r12
    xor esi, esi
    mov rdx, rax
    mov ecx, r14d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r14d
    jne .io
    mov [rsp + SVG_IN_LEN], r14d
    call text_face_table
    mov [rsp + SVG_IN_FACES], rax
    ; scratch 40 n + 512 KiB, tree 16 n + 64 KiB; doubled on SVG_E_BUDGET
    imul r15, r14, 40
    add r15, 512 * 1024
    imul rbp, r14, 16
    add rbp, 64 * 1024
.parse:
    lea rdi, [svg_tree_buf]
    mov rsi, rbp
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .nomem
    mov [rsp + SVG_IN_TREE], rax
    mov [rsp + SVG_IN_TREE_CAP], ebp
    lea rdi, [svg_scratch]
    mov rsi, r15
    xor edx, edx
    call gb_reserve
    test rax, rax
    jz .nomem
    mov rdi, rsp
    mov rsi, rax
    mov rdx, r15
    call svg_parse
    test eax, eax
    jz .parsed
    cmp eax, SVG_E_BUDGET
    jne .failed
    add r15, r15
    add rbp, rbp
    cmp r15, NBL_SVG_MAX_SCRATCH
    ja .nomem
    jmp .parse
.parsed:
    ; a victim entry not painted in this frame
    lea rbx, [nbl_svgs]
    mov ecx, [nbl_svg_next]
    xor edx, edx
.victim:
    cmp edx, NBL_SVGS
    jae .uncached
    mov eax, ecx
    add eax, edx
    and eax, NBL_SVGS - 1
    imul rax, rax, SVC_SIZE
    lea rbx, [nbl_svgs + rax]
    cmp qword [rbx + SVC_TREE], 0
    je .slot
    mov eax, [rbx + SVC_STAMP]
    cmp eax, [nbl_svg_frame]
    jne .slot
    inc edx
    jmp .victim
.slot:
    mov eax, ecx
    add eax, edx
    inc eax
    and eax, NBL_SVGS - 1
    mov [nbl_svg_next], eax
    cmp qword [rbx + SVC_TREE], 0
    je .alloc
    mov rdi, [rbx + SVC_TREE]
    mov rsi, [rbx + SVC_PAGES]
    call vmap_free
    mov qword [rbx + SVC_TREE], 0
.alloc:
    mov rax, [rsp + SVG_IN_TREE]
    mov r14d, [rax + SVG_TREE_BYTES]
    lea rdi, [r14 + 4095]
    shr rdi, 12
    mov [rbx + SVC_PAGES], rdi
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + SVC_TREE], rax
    mov [rbx + SVC_OBJ], r12
    mov [rbx + SVC_REV], r13
    mov rdi, rax
    mov rsi, [rsp + SVG_IN_TREE]
    mov ecx, r14d
    rep movsb
.hit:
    mov eax, [nbl_svg_frame]
    mov [rbx + SVC_STAMP], eax
    mov rax, [rbx + SVC_TREE]
    xor edx, edx
    jmp .out
.uncached:
    mov edx, SVG_E_BUDGET           ; every entry is in this frame's use
    xor eax, eax
    jmp .out
.failed:
    mov edx, eax
    xor eax, eax
    jmp .out
.io:
    mov edx, SVG_E_ARG
    xor eax, eax
    jmp .out
.nomem:
    mov edx, SVG_E_BUDGET
    xor eax, eax
.out:
    add rsp, SVG_IN_BYTES + 24
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- cache -------
; nbl_block(rdi = MDOC, esi = index (source mode: segment, may equal the
; block count), edx = tag (notebook digit or NBL_TAG_EDITOR), ecx = width
; px, r8d = NBL_* mode, r9d = piece (source mode; ignored otherwise)) -> rax
; BL (valid until the next nbl_* call), 0 on failure.  A miss is laid out
; here, serially, in builder 0.
NB_DOCP  = 0
NB_IDX   = 8
NB_TAG   = 12
NB_WIDTH = 16
NB_MODE  = 20
NB_KLO   = 24
NB_KHI   = 32
NB_PIECE = 40
NB_FRAME = 48
nbl_block:
    push rbx
    push r15
    sub rsp, NB_FRAME + 8
    mov r15, [nbl_builders]         ; builder 0: ui_task's while no graph runs
    mov [rsp + NB_DOCP], rdi
    mov [rsp + NB_IDX], esi
    mov [rsp + NB_TAG], edx
    mov [rsp + NB_WIDTH], ecx
    mov [rsp + NB_MODE], r8d
    xor eax, eax
    cmp r8d, NBL_SOURCE
    cmove eax, r9d
    mov [rsp + NB_PIECE], eax
    call nbl_key
    lea rdi, [nbl_ctx]
    mov rsi, [rsp + NB_KLO]
    mov rdx, [rsp + NB_KHI]
    call s3_get
    cmp eax, S3_NONE
    je .miss
    mov rax, [nbl_slots + rax*8]
    jmp .out
.miss:
    cmp dword [rsp + NB_MODE], NBL_SOURCE
    je .source
    mov rdi, [rsp + NB_DOCP]
    mov esi, [rsp + NB_IDX]
    cmp esi, [rdi + MDOC_NBLOCKS]
    jae .fail
    call mdoc_block
    mov rdi, [rax + MB_UNIT]
    mov esi, [rsp + NB_WIDTH]
    call lay_unit
    jmp .built
.source:
    call vb_reset
    mov rdi, [rsp + NB_DOCP]
    mov esi, [rsp + NB_IDX]
    mov edx, [rsp + NB_WIDTH]
    mov ecx, [rsp + NB_PIECE]
    call lay_source
    test eax, eax
    jz .fail
    mov edi, eax
    mov esi, [rsp + NB_WIDTH]
    call vb_finish
.built:
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rdi, rbx
    mov rsi, [rsp + NB_KLO]
    mov rdx, [rsp + NB_KHI]
    call nbl_insert
    test eax, eax
    jz .cached
    ; not cached: keep it alive until the next call
    mov rdi, [nbl_loose]
    call tlsf_free
    mov [nbl_loose], rbx
.cached:
    mov rax, rbx
    jmp .out
.fail:
    xor eax, eax
.out:
    add rsp, NB_FRAME + 8
    pop r15
    pop rbx
    ret

; rdi = BL, rsi = key_lo, rdx = key_hi: cache it, evicting (and freeing)
; as needed -> eax 0 cached, 1 not (the key is resident or nothing can be
; evicted; the caller still owns the BL)
nbl_insert:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.insert:
    lea rdi, [nbl_ctx]
    mov rsi, r12
    mov rdx, r13
    call s3_insert
    cmp eax, S3_EXISTS
    je .uncached
    cmp eax, S3_NONE
    jne .store
    lea rdi, [nbl_ctx]
    xor esi, esi
    call s3_evict
    cmp eax, S3_NONE
    je .uncached
    mov rdi, [nbl_slots + rax*8]
    call tlsf_free
    jmp .insert
.store:
    mov [nbl_slots + rax*8], rbx
    xor eax, eax
    jmp .out
.uncached:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; r15 = builder, rdi = block unit (MBU), esi = width -> rax the block's
; rendered BL (tlsf) or 0
lay_unit:
    push rbx
    mov ebx, esi
    call vb_reset
    mov dword [r15 + NBB_DEPTH], 0
    mov dword [r15 + NBB_TIGHT], 0
    call vw_use_unit
    xor edi, edi
    xor esi, esi
    xor edx, edx
    mov ecx, ebx
    call lay_block
    add eax, VW_BLOCK_GAP - VW_PARA_GAP
    mov edi, eax
    mov esi, ebx
    call vb_finish
    pop rbx
    ret

; ------------------------------------------------------------ prefetch -----
; nbl_prefetch(rdi = MDOC, esi = first block, rdx = content y of its top,
; rcx = content y bottom (exclusive), r8d = tag, r9d = width px): lay out
; and cache, NBL_RENDERED, every block from `first` whose top lies above
; `bottom`, the tops summed from cached heights or, for blocks not laid out
; yet, the document's MB_HEIGHT estimate.  Each round plans on the caller
; (embed misses laid out here), runs the other misses as one graph
; (exec_run parks the caller; a lone node runs on the caller with
; exec_run_serial, which costs no cross-CPU wake) and merges the layouts
; into the cache; it repeats while a walk with the new heights finds
; misses, at most NBL_ROUNDS times, and stops after a round with any
; failed layout (those blocks stay misses for nbl_block).  ui_task only.
PF_FIRST  = NB_FRAME                ; u32
PF_ROUNDS = NB_FRAME + 4            ; u32 rounds left
PF_TOP    = NB_FRAME + 8            ; u64
PF_BOT    = NB_FRAME + 16           ; u64
PF_FRAME  = NB_FRAME + 24
nbl_prefetch:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, PF_FRAME
    mov [rsp + NB_DOCP], rdi
    mov [rsp + PF_FIRST], esi
    mov [rsp + PF_TOP], rdx
    mov [rsp + PF_BOT], rcx
    mov [rsp + NB_TAG], r8d
    mov [rsp + NB_WIDTH], r9d
    mov dword [rsp + NB_MODE], NBL_RENDERED
    mov dword [rsp + NB_PIECE], 0
    mov dword [rsp + PF_ROUNDS], NBL_ROUNDS
.round:
    ; 1. plan
    xor r14d, r14d                  ; misses queued
    mov [rq_nn], r14d
    mov [rq_ns], r14d
    mov [rq_tl], r14d
    mov r12d, [rsp + PF_FIRST]      ; block
    mov r13, [rsp + PF_TOP]         ; its top
.walk:
    mov rdi, [rsp + NB_DOCP]
    cmp r12d, [rdi + MDOC_NBLOCKS]
    jae .planned
    cmp r13, [rsp + PF_BOT]
    jae .planned
    mov [rsp + NB_IDX], r12d
    call nbl_key
    lea rdi, [nbl_ctx]
    mov rsi, [rsp + NB_KLO]
    mov rdx, [rsp + NB_KHI]
    call s3_peek
    cmp eax, S3_NONE
    je .miss
    mov rax, [nbl_slots + rax*8]
    mov eax, [rax + BL_HEIGHT]
    jmp .advance
.miss:
    mov rdi, [rsp + NB_DOCP]
    mov esi, r12d
    call mdoc_block
    mov rbx, rax                    ; MB
    mov rbp, [rbx + MB_UNIT]
    mov rdi, [rbp + MBU_NODES]
    cmp byte [rdi + MDN_KIND], MD_PARAGRAPH
    jne .queue
    xor esi, esi
    call embed_image
    cmp eax, MD_NONE
    je .queue
    ; an embed: resolved (fs, sniff, size probe, SVG parse) and laid out here
    mov rdi, [rsp + NB_DOCP]
    mov esi, r12d
    mov edx, [rsp + NB_TAG]
    mov ecx, [rsp + NB_WIDTH]
    mov r8d, NBL_RENDERED
    xor r9d, r9d
    call nbl_block
    test rax, rax
    jz .estimate
    mov eax, [rax + BL_HEIGHT]
    jmp .advance
.queue:
    cmp r14d, NBL_BATCH
    jae .planned
    mov rdi, rsp
    mov rsi, rbp
    mov edx, r14d
    call pf_queue
    test eax, eax
    jnz .planned
    inc r14d
.estimate:
    mov eax, [rbx + MB_HEIGHT]
.advance:
    add r13, rax
    inc r12d
    jmp .walk
.planned:
    test r14d, r14d
    jz .out
    ; table job offsets -> pointers (the round's arrays no longer move)
    mov rbx, [rq_miss + GB_PTR]
    xor ecx, ecx
.fix:
    cmp ecx, r14d
    jae .fixed
    imul rdx, rcx, NBM_SIZE
    add rdx, rbx
    cmp dword [rdx + NBM_TBJ + TBJ_NCELLS], 0
    je .fix_next
    mov rax, [rq_tab + GB_PTR]
    add [rdx + NBM_TBJ + TBJ_CELLS], rax
    add [rdx + NBM_TBJ + TBJ_MEAS], rax
    add [rdx + NBM_TBJ + TBJ_WIDTH], rax
    add [rdx + NBM_TBJ + TBJ_BLS], rax
.fix_next:
    inc ecx
    jmp .fix
.fixed:
    mov esi, [rq_nn]
    shl rsi, 2
    xor edx, edx
    lea rdi, [rq_remain]
    call gb_reserve
    test rax, rax
    jz .out
    ; 2. run
    lea rdi, [rq_graph]
    mov rax, [rq_nodes + GB_PTR]
    mov [rdi + EXG_NODES], rax
    mov rax, [rq_succ + GB_PTR]     ; 0 when no node has successors
    mov [rdi + EXG_SUCC], rax
    mov rax, [rq_remain + GB_PTR]
    mov [rdi + EXG_REMAINING], rax
    mov eax, [rq_nn]
    mov [rdi + EXG_NNODES], eax
    mov rax, [nbl_builders]
    mov [rdi + EXG_SCRATCH], rax
    mov qword [rdi + EXG_STRIDE], NBB_SIZE
    lea rax, [nbl_node]
    mov [rdi + EXG_RUN], rax
    mov [rdi + EXG_CTX], rbx
    mov dword [rdi + EXG_OWNER_KIND], EXO_WAIT
    lea rax, [rq_wait]
    mov [rdi + EXG_OWNER_REF], rax
    mov qword [rdi + EXG_CONT], 0
    mov qword [rdi + EXG_CELLS], 0
    mov dword [rdi + EXG_NCELLS], 0
    cmp dword [rq_nn], 2
    jb .serial
    call exec_run                   ; nodes return 0: failures are in records
    jmp .merge_round
.serial:
    call exec_run_serial            ; builder 0, on the caller
.merge_round:
    ; 3. merge
    xor r12d, r12d
    xor r13d, r13d                  ; failed layouts
.merge:
    cmp r12d, r14d
    jae .merged
    imul rbx, r12, NBM_SIZE
    add rbx, [rq_miss + GB_PTR]
    mov rdi, [rbx + NBM_BL]
    test rdi, rdi
    jz .failed
    mov rsi, [rbx + NBM_KLO]
    mov rdx, [rbx + NBM_KHI]
    call nbl_insert
    test eax, eax
    jz .merge_next
    mov rdi, [rbx + NBM_BL]
    call tlsf_free
.failed:
    inc r13d
.merge_next:
    inc r12d
    jmp .merge
.merged:
    test r13d, r13d
    jnz .out
    dec dword [rsp + PF_ROUNDS]
    jnz .round
.out:
    add rsp, PF_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = prefetch frame (index, width, key), rsi = the block's unit, edx =
; miss index: append its miss record and graph nodes -> eax 0, 1 when the
; round's arrays could not grow.  Node indices stay topological (a
; table's measure nodes, widths, cells, assembly).
TBJ_CELL_NODE   = 0x7FFFFFFF        ; TBJ_CELLS entry: node index
TBJ_CELL_HEADER = 0x80000000        ;   | its row is the header row
NBK_PRIO        = DAG_F_FRAME_PRIO shl 16
pf_queue:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    ; the miss record
    lea eax, [r13 + 1]
    imul esi, eax, NBM_SIZE
    imul edx, r13d, NBM_SIZE
    lea rdi, [rq_miss]
    call gb_reserve
    test rax, rax
    jz .nomem
    imul r14, r13, NBM_SIZE
    add r14, rax
    mov eax, [rbx + NB_IDX]
    mov [r14 + NBM_INDEX], eax
    mov eax, [rbx + NB_WIDTH]
    mov [r14 + NBM_WIDTH], eax
    mov rax, [rbx + NB_KLO]
    mov [r14 + NBM_KLO], rax
    mov rax, [rbx + NB_KHI]
    mov [r14 + NBM_KHI], rax
    mov [r14 + NBM_UNIT], r12
    lea rdi, [r14 + NBM_BL]
    xor eax, eax
    mov ecx, 1 + TBJ_SIZE / 8
    rep stosq
    ; a top-level table with cells: per-cell nodes
    mov rbp, [r12 + MBU_NODES]
    cmp byte [rbp + MDN_KIND], MD_TABLE
    jne .block
    mov eax, [rbp + MDN_A]
    test eax, eax
    jz .block
    xor r15d, r15d                  ; cells
    mov ecx, [rbp + MDN_FIRST]      ; row
.count_row:
    cmp ecx, MD_NONE
    je .counted
    imul rdx, rcx, MDN_SIZE
    mov eax, [rbp + rdx + MDN_FIRST]
.count_cell:
    cmp eax, MD_NONE
    je .count_next
    inc r15d
    imul r8, rax, MDN_SIZE
    mov eax, [rbp + r8 + MDN_NEXT]
    jmp .count_cell
.count_next:
    mov ecx, [rbp + rdx + MDN_NEXT]
    jmp .count_row
.counted:
    test r15d, r15d
    jz .block
    mov [r14 + NBM_TBJ + TBJ_NCELLS], r15d
    mov eax, [rbp + MDN_A]
    mov [r14 + NBM_TBJ + TBJ_COLS], eax
    ; arrays (offsets in rq_tab until the plan ends): layouts 8 C, cells
    ; 4 C, widths 4 C, columns 4 (cols + 1)
    mov eax, [rq_tl]
    mov [r14 + NBM_TBJ + TBJ_BLS], rax
    lea rcx, [rax + r15*8]
    mov [r14 + NBM_TBJ + TBJ_CELLS], rcx
    lea rcx, [rcx + r15*4]
    mov [r14 + NBM_TBJ + TBJ_MEAS], rcx
    lea rcx, [rcx + r15*4]
    mov [r14 + NBM_TBJ + TBJ_WIDTH], rcx
    mov edx, [r14 + NBM_TBJ + TBJ_COLS]
    lea rcx, [rcx + rdx*4 + 4 + 7]
    and rcx, -8
    mov [rsp], rcx
    mov rsi, rcx
    mov edx, [rq_tl]
    lea rdi, [rq_tab]
    call gb_reserve
    test rax, rax
    jz .nomem
    mov rcx, [rsp]
    mov [rq_tl], ecx
    ; cell node indices, row-major, with the header bit
    mov rdi, rax
    add rdi, [r14 + NBM_TBJ + TBJ_CELLS]
    mov ecx, [rbp + MDN_FIRST]
.fill_row:
    cmp ecx, MD_NONE
    je .filled
    imul rdx, rcx, MDN_SIZE
    xor r8d, r8d
    test word [rbp + rdx + MDN_FLAGS], MDF_HEADER
    jz .fill_flag
    mov r8d, TBJ_CELL_HEADER
.fill_flag:
    mov eax, [rbp + rdx + MDN_FIRST]
.fill_cell:
    cmp eax, MD_NONE
    je .fill_next
    mov r9d, eax
    or r9d, r8d
    mov [rdi], r9d
    add rdi, 4
    imul r9, rax, MDN_SIZE
    mov eax, [rbp + r9 + MDN_NEXT]
    jmp .fill_cell
.fill_next:
    mov ecx, [rbp + rdx + MDN_NEXT]
    jmp .fill_row
.filled:
    ; nodes: M_k = n + k, W = n + C, L_k = n + C + 1 + k, A = n + 2C + 1;
    ; successors: M_k -> W at s + k, W -> L_k at s + C + k, L_k -> A at
    ; s + 2C + k
    mov eax, [rq_nn]
    lea esi, [rax + r15*2 + 2]
    shl rsi, 5
    mov edx, eax
    shl rdx, 5
    lea rdi, [rq_nodes]
    call gb_reserve
    test rax, rax
    jz .nomem
    mov eax, [rq_ns]
    lea esi, [r15 + r15*2]
    add esi, eax
    shl rsi, 2
    mov edx, eax
    shl rdx, 2
    lea rdi, [rq_succ]
    call gb_reserve
    test rax, rax
    jz .nomem
    mov r8d, [rq_nn]
    mov r9d, [rq_ns]
    mov rdi, [rq_nodes + GB_PTR]
    mov rsi, [rq_succ + GB_PTR]
    lea r10d, [r8 + r15]            ; W
    lea r11d, [r8 + r15*2 + 1]      ; A
    xor ecx, ecx
.emit:
    cmp ecx, r15d
    jae .emitted
    lea eax, [r8 + rcx]             ; M_k
    shl rax, 5
    lea rdx, [rdi + rax]
    mov dword [rdx + DAG_NODE_KIND], NBK_MEASURE or NBK_PRIO
    mov dword [rdx + DAG_NODE_NPRED], 0
    lea eax, [r9 + rcx]
    mov [rdx + DAG_NODE_SUCC_OFF], eax
    mov dword [rdx + DAG_NODE_NSUCC], 1
    mov [rdx + DAG_NODE_ARG0], r13
    mov [rdx + DAG_NODE_ARG1], rcx
    mov [rsi + rax*4], r10d
    lea eax, [r9 + r15]             ; W -> L_k
    add eax, ecx
    lea edx, [r10 + 1 + rcx]
    mov [rsi + rax*4], edx
    mov eax, edx                    ; L_k
    shl rax, 5
    lea rdx, [rdi + rax]
    mov dword [rdx + DAG_NODE_KIND], NBK_CELL or NBK_PRIO
    mov dword [rdx + DAG_NODE_NPRED], 1
    lea eax, [r9 + r15*2]
    add eax, ecx
    mov [rdx + DAG_NODE_SUCC_OFF], eax
    mov dword [rdx + DAG_NODE_NSUCC], 1
    mov [rdx + DAG_NODE_ARG0], r13
    mov [rdx + DAG_NODE_ARG1], rcx
    mov [rsi + rax*4], r11d
    inc ecx
    jmp .emit
.emitted:
    mov eax, r10d                   ; W
    shl rax, 5
    lea rdx, [rdi + rax]
    mov dword [rdx + DAG_NODE_KIND], NBK_WIDTHS or NBK_PRIO
    mov [rdx + DAG_NODE_NPRED], r15d
    lea eax, [r9 + r15]
    mov [rdx + DAG_NODE_SUCC_OFF], eax
    mov [rdx + DAG_NODE_NSUCC], r15d
    mov [rdx + DAG_NODE_ARG0], r13
    mov qword [rdx + DAG_NODE_ARG1], 0
    mov eax, r11d                   ; A
    shl rax, 5
    lea rdx, [rdi + rax]
    mov dword [rdx + DAG_NODE_KIND], NBK_TABLE or NBK_PRIO
    mov [rdx + DAG_NODE_NPRED], r15d
    mov dword [rdx + DAG_NODE_SUCC_OFF], 0
    mov dword [rdx + DAG_NODE_NSUCC], 0
    mov [rdx + DAG_NODE_ARG0], r13
    mov qword [rdx + DAG_NODE_ARG1], 0
    lea eax, [r11 + 1]
    mov [rq_nn], eax
    lea eax, [r15 + r15*2]
    add eax, r9d
    mov [rq_ns], eax
    jmp .ok
.block:
    mov dword [r14 + NBM_TBJ + TBJ_NCELLS], 0
    mov eax, [rq_nn]
    lea esi, [rax + 1]
    shl rsi, 5
    mov edx, eax
    shl rdx, 5
    lea rdi, [rq_nodes]
    call gb_reserve
    test rax, rax
    jz .nomem
    mov ecx, [rq_nn]
    shl rcx, 5
    add rax, rcx
    mov dword [rax + DAG_NODE_KIND], NBK_BLOCK or NBK_PRIO
    mov dword [rax + DAG_NODE_NPRED], 0
    mov dword [rax + DAG_NODE_SUCC_OFF], 0
    mov dword [rax + DAG_NODE_NSUCC], 0
    mov [rax + DAG_NODE_ARG0], r13
    mov qword [rax + DAG_NODE_ARG1], 0
    inc dword [rq_nn]
.ok:
    xor eax, eax
    jmp .out
.nomem:
    mov eax, 1
.out:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Node runner (EXG_RUN): rdi = graph, esi = node, rdx = the participant's
; NB_BUILDER -> eax 0.  A failed layout leaves 0 in its miss record or cell
; slot; the table node and the merge turn that into a miss for nbl_block.
nbl_node:
    push rbx
    push r12
    push r13
    push r15
    sub rsp, 8
    mov r15, rdx
    mov eax, esi
    shl rax, 5
    add rax, [rdi + EXG_NODES]
    movzx ecx, word [rax + DAG_NODE_KIND]
    imul rbx, [rax + DAG_NODE_ARG0], NBM_SIZE
    add rbx, [rdi + EXG_CTX]        ; miss record
    mov r12, [rax + DAG_NODE_ARG1]  ; cell
    cmp ecx, NBK_BLOCK
    je .block
    cmp ecx, NBK_TABLE
    je .table
    mov rdi, [rbx + NBM_UNIT]
    call vw_use_unit                ; (preserves rcx)
    cmp ecx, NBK_WIDTHS
    je .widths
    mov rax, [rbx + NBM_TBJ + TBJ_CELLS]
    mov r13d, [rax + r12*4]
    cmp ecx, NBK_CELL
    je .cell
    ; NBK_MEASURE
    mov edi, r13d
    and edi, TBJ_CELL_NODE
    mov esi, r13d
    shr esi, 31
    call tb_measure
    mov rcx, [rbx + NBM_TBJ + TBJ_MEAS]
    mov [rcx + r12*4], eax
    jmp .out
.cell:
    mov rax, [rbx + NBM_TBJ + TBJ_BLS]
    mov qword [rax + r12*8], 0
    mov edi, r13d
    and edi, TBJ_CELL_NODE
    call node_at
    mov eax, [rax + MDN_A]
    cmp eax, [rbx + NBM_TBJ + TBJ_COLS]
    jae .out                        ; past the columns: never placed
    mov rcx, [rbx + NBM_TBJ + TBJ_WIDTH]
    mov edx, [rcx + rax*4]
    call vb_reset
    mov edi, r13d
    and edi, TBJ_CELL_NODE
    mov esi, r13d
    shr esi, 31
    call tb_cell_flat
    xor edi, edi
    xor esi, esi
    call vb_flat_para
    mov edi, eax
    xor esi, esi
    call vb_finish
    mov rcx, [rbx + NBM_TBJ + TBJ_BLS]
    mov [rcx + r12*8], rax
    jmp .out
.widths:
    lea rdi, [rbx + NBM_TBJ]
    mov esi, [rbx + NBM_WIDTH]
    call tb_job_widths
    jmp .out
.block:
    mov rdi, [rbx + NBM_UNIT]
    mov esi, [rbx + NBM_WIDTH]
    call lay_unit
    mov [rbx + NBM_BL], rax
    jmp .out
.table:
    mov rdi, rbx
    call lay_table_job
    mov [rbx + NBM_BL], rax
.out:
    xor eax, eax
    add rsp, 8
    pop r15
    pop r13
    pop r12
    pop rbx
    ret

; r15 = builder with the table's unit in use, rdi = TBJ whose measure
; nodes ran, esi = available width: column maxima, then tb_widths
tb_job_widths:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13d, esi
    mov rdi, [rbx + TBJ_WIDTH]
    mov ecx, [rbx + TBJ_COLS]
    xor eax, eax
    rep stosd
    xor r12d, r12d
.cell:
    cmp r12d, [rbx + TBJ_NCELLS]
    jae .widths
    mov rax, [rbx + TBJ_CELLS]
    mov edi, [rax + r12*4]
    and edi, TBJ_CELL_NODE
    call node_at
    mov ecx, [rax + MDN_A]
    cmp ecx, [rbx + TBJ_COLS]
    jae .next
    mov rax, [rbx + TBJ_MEAS]
    mov eax, [rax + r12*4]
    mov rdx, [rbx + TBJ_WIDTH]
    cmp eax, [rdx + rcx*4]
    jbe .next
    mov [rdx + rcx*4], eax
.next:
    inc r12d
    jmp .cell
.widths:
    mov rdi, [rbx + TBJ_WIDTH]
    mov esi, [rbx + TBJ_COLS]
    mov edx, r13d
    call tb_widths
    mov [rbx + TBJ_SUM], eax
    pop r13
    pop r12
    pop rbx
    ret

; r15 = builder, rdi = table miss record whose cell nodes ran -> rax the
; table's BL (tlsf) or 0 when a placed cell has no layout; frees the cell
; layouts
lay_table_job:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, [rbx + NBM_UNIT]
    call vw_use_unit
    xor r13d, r13d
    xor r12d, r12d
.check:
    cmp r12d, [rbx + NBM_TBJ + TBJ_NCELLS]
    jae .lay
    mov rax, [rbx + NBM_TBJ + TBJ_CELLS]
    mov edi, [rax + r12*4]
    and edi, TBJ_CELL_NODE
    call node_at
    mov eax, [rax + MDN_A]
    cmp eax, [rbx + NBM_TBJ + TBJ_COLS]
    jae .checked
    mov rax, [rbx + NBM_TBJ + TBJ_BLS]
    cmp qword [rax + r12*8], 0
    je .free
.checked:
    inc r12d
    jmp .check
.lay:
    call vb_reset
    mov dword [r15 + NBB_DEPTH], 0
    mov dword [r15 + NBB_TIGHT], 0
    xor edi, edi
    xor esi, esi
    xor edx, edx
    mov ecx, [rbx + NBM_WIDTH]
    lea r8, [rbx + NBM_TBJ]
    call lay_table
    add eax, VW_BLOCK_GAP - VW_PARA_GAP
    mov edi, eax
    mov esi, [rbx + NBM_WIDTH]
    call vb_finish
    mov r13, rax
.free:
    xor r12d, r12d
.free_cell:
    cmp r12d, [rbx + NBM_TBJ + TBJ_NCELLS]
    jae .out
    mov rax, [rbx + NBM_TBJ + TBJ_BLS]
    mov rdi, [rax + r12*8]
    call tlsf_free
    inc r12d
    jmp .free_cell
.out:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; Key of the request in the nbl_block frame (called with the frame 8 bytes
; above rsp).
nbl_key:
    mov rdi, [rsp + 8 + NB_DOCP]
    mov esi, [rsp + 8 + NB_IDX]
    mov eax, [rsp + 8 + NB_TAG]
    shl rax, 56
    mov ecx, [rsp + 8 + NB_MODE]
    shl rcx, 48
    or rax, rcx
    cmp esi, [rdi + MDOC_NBLOCKS]
    jae .trailing
    push rax
    call mdoc_block
    mov rdx, rax
    pop rax
    mov ecx, [rdx + MB_ID]
    or rax, rcx
    mov [rsp + 8 + NB_KLO], rax
    mov eax, [rdx + MB_REV]
    shl rax, 32
    mov ecx, [rsp + 8 + NB_PIECE]
    shl ecx, 16
    or rax, rcx
    mov ecx, [rsp + 8 + NB_WIDTH]
    or rax, rcx
    mov [rsp + 8 + NB_KHI], rax
    ret
.trailing:
    ; the editor's trailing segment: keyed by its start and the document
    ; length (it holds only blank lines)
    push rax
    xor edx, edx
    test esi, esi
    jz .trailing_start
    dec esi
    call mdoc_block
    mov edx, [rax + MB_END]
.trailing_start:
    mov rax, [rsp]
    or rax, rdx
    mov [rsp], rax
    mov rdi, [rsp + 16 + NB_DOCP]
    call mdoc_bytes
    mov rdx, rax
    pop rax
    mov [rsp + 8 + NB_KLO], rax
    ; the document instance keeps another document's trailing lines apart
    mov rdi, [rsp + 8 + NB_DOCP]
    mov ecx, [rdi + MDOC_REV]
    shl rcx, 16
    xor rdx, rcx
    shl rdx, 32
    mov ecx, [rsp + 8 + NB_PIECE]
    shl ecx, 16
    or rdx, rcx
    mov ecx, [rsp + 8 + NB_WIDTH]
    or rdx, rcx
    mov [rsp + 8 + NB_KHI], rdx
    ret

; nbl_drop(rdi = MDOC, esi = index, edx = tag, ecx = width, r8d = mode):
; forget a cached layout (a provisional embed got its size).
nbl_drop:
    sub rsp, NB_FRAME + 8
    mov [rsp + NB_DOCP], rdi
    mov [rsp + NB_IDX], esi
    mov [rsp + NB_TAG], edx
    mov [rsp + NB_WIDTH], ecx
    mov [rsp + NB_MODE], r8d
    xor eax, eax
    cmp r8d, NBL_SOURCE
    cmove eax, r9d
    mov [rsp + NB_PIECE], eax
    call nbl_key
    lea rdi, [nbl_ctx]
    mov rsi, [rsp + NB_KLO]
    mov rdx, [rsp + NB_KHI]
    call s3_remove
    cmp eax, S3_NONE
    je .out
    mov rdi, [nbl_slots + rax*8]
    call tlsf_free
.out:
    add rsp, NB_FRAME + 8
    ret

section '.rodata' align 16
heading_px:     dd 30, 24, 20, 17, 15, 14, 14, 14
s_space:        db " "
s_lf:           db 10
s_dollar:       db "$"
s_bullet:       db 0xE2, 0x80, 0xA2  ; U+2022
s_mailto:       db "mailto:"
s_http:         db "http://"
s_name_image:   db "image", 0
s_name_svg:     db "svg", 0
s_name_audio:   db "audio", 0
s_name_video:   db "video", 0
embed_names:    dq s_name_image, s_name_svg, s_name_audio, s_name_video

section '.bss' writeable align 16
nbl_ctx:        rb S3_SIZE
nbl_s3:         rb NBL_S3_BYTES
nbl_slots:      rq NBL_CAPACITY
nbl_loose:      rq 1
nbl_builders:   rq 1                ; cpu_count NB_BUILDERs (vmap)
nbl_svgs:       rb NBL_SVGS * SVC_SIZE
svg_src:        rb GB_SIZE
svg_tree_buf:   rb GB_SIZE
svg_scratch:    rb GB_SIZE
nbl_svg_frame:  rd 1
nbl_svg_next:   rd 1
nbl_sniff:      rb MEDIA_SNIFF_WINDOW
; prefetch round (ui_task; read by the round's nodes while it runs)
rq_miss:        rb GB_SIZE          ; NBM records
rq_nodes:       rb GB_SIZE          ; DAG_NODE records
rq_succ:        rb GB_SIZE          ; u32 successors
rq_remain:      rb GB_SIZE          ; u32 executor countdowns
rq_tab:         rb GB_SIZE          ; table job arrays
rq_nn:          rd 1                ; nodes
rq_ns:          rd 1                ; successor entries
rq_tl:          rd 1                ; table array bytes (8-aligned)
align 8
rq_graph:       rb EXG_SIZE
rq_wait:        rb W_SIZE
np_window:      rb NBL_SRC_CHUNK + 1

; notebook_view.asm - the notebook canvas: scroll mapping, damage, painting
; of block layouts, the live prompt, media embeds, the styled-source editor
; canvas and the per-frame semantic controls of the visible elements.
;
; Geometry.  The canvas spans the display between the 40 px top bar and the
; 28 px status bar; the content column is centred, at most VW_COLUMN_MAX
; px wide with VW_MARGIN px side margins.  A notebook's content is its
; blocks stacked in document order (heights in the document's Fenwick tree,
; apps/notebook_doc.asm) followed by the prompt.  NB_SCROLL is the content
; y at the canvas top; NB_FOLLOW keeps the bottom in view while output is
; appended (set when the view is at the bottom, cleared by scrolling up).
;
; Update (nbv_update, every ui_task pass, before presentation): flush
; buffered output, sync the document index, then lay out the visible blocks
; at the column width (block layouts are cached, and the misses are laid
; out in parallel on the executor by nbl_prefetch, apps/notebook_layout.asm);
; a block whose laid-out height differs from its Fenwick height is updated
; and everything below it is damaged.  Damage rules: a changed block
; damages from its top to the canvas bottom (later blocks move); a scroll,
; a notebook switch or a width change damages the canvas; the prompt
; damages its own rectangle; a playing player damages only its waveform /
; progress rectangle, on a 100 ms frame clock returned as the update's
; deadline.
;
; Paint (nbv_paint, inside ui_render_image): every visible block is drawn
; from its layout - paragraph lines as glyph runs (paint_glyph_run), fills,
; embeds - clipped to the canvas, then the prompt and its caret.  Each
; visible link, run cell and player control is registered as a semantic
; control (ui_ctl_add), so pointer activation and the `access` listing share
; one path.
;
; Ownership: ui_task only.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'lib/text/paragraph.inc'
include 'lib/text/markdown.inc'
include 'runtime/image_cache.inc'
include 'apps/access.inc'
include 'apps/player.inc'
include 'apps/video_player.inc'
include 'runtime/wait.inc'
include 'lib/graphics/svg.inc'
include 'apps/notebook.inc'

extrn display_width
extrn display_height
extrn display_damage_rect
extrn display_damage_all
extrn paint_rect
extrn paint_blend
extrn paint_utf8_label
extrn paint_glyph_run
extrn paint_image_ex
extrn paint_fill
extrn paint_clip_set
extrn paint_clip_clear
extrn text_face_table
extrn para_caret
extrn para_hit
extrn nbl_init
extrn nbl_block
extrn nbl_prefetch
extrn nbl_drop
extrn nbl_para
extrn nbl_segment
extrn nbl_piece
extrn nbl_pieces
extrn nbl_svg_tree
extrn nbl_svg_frame_begin
extrn svg_paint
extrn mdoc_sync
extrn mdoc_block
extrn mdoc_block_at
extrn mdoc_block_top
extrn mdoc_total_height
extrn mdoc_set_height
extrn mdoc_block_of_offset
extrn mdoc_bytes
extrn nb_current
extrn nb_record
extrn out_flush
extrn out_nb
extrn out_cell
extrn out_embed
extrn imgc_request
extrn fs_stat
extrn player_open
extrn player_status
extrn player_pause
extrn player_seek
extrn player_volume
extrn player_close
extrn player_peaks
extrn video_open
extrn video_status
extrn video_pause
extrn video_seek
extrn video_volume
extrn video_close
extrn video_frame
extrn imga_open
extrn ui_fs_op
extrn imga_next
extrn imga_rewind
extrn imga_close
extrn time_now_ns
extrn ui_task_wait
extrn ui_ctl_add
extrn ui_ctl_label

public nbv_init
public nbv_update
public nbv_paint
public nbv_scroll
public nbv_scroll_edge
public nbv_page
public nbv_set_prompt
public nbv_prompt_hit
public nbv_link
public nbv_player_action
public nbv_autoplay
public nbv_play_embed
public nbv_switch_away
public nbv_canvas
public nbv_editor_open
public nbv_editor_close
public nbv_editor_set
public nbv_editor_hit
public nbv_editor_vmove
public nbv_editor_scroll
public nbv_editor_paint

VW_PLAYERS      = 8
VW_TICK_NS      = 100000000
VW_PEAKS        = 4096              ; waveform pairs fetched per paint
VW_PROMPT_MAX   = 16384 + 16

; player table entry
VP_NB           = 0                 ; u32 notebook, -1 = free
VP_BLOCK        = 4                 ; u32 block id
VP_HANDLE       = 8                 ; u32
VP_LIVE         = 12                ; u32 1 = player_open succeeded
VP_ERROR        = 16                ; u32 PLAYER_* of a failed open
VP_GAIN         = 20                ; f32
VP_X            = 24                ; i32 last painted box (screen)
VP_Y            = 28
VP_W            = 32
VP_H            = 36
VP_KIND         = 40                ; u32 OUT_EMBED_AUDIO / OUT_EMBED_VIDEO
VP_DUE          = 48                ; u64 time_now_ns of the next progress repaint
VP_SIZE         = 56
VW_VIDEO_BAR_H  = 48


section '.text' executable

; nbv_init() -> eax 0 / 1
nbv_init:
    sub rsp, 8
    mov ecx, VW_PLAYERS
    lea rdi, [vw_players]
.free:
    mov dword [rdi + VP_NB], -1
    add rdi, VP_SIZE
    dec ecx
    jnz .free
    mov dword [vw_shown_nb], -1
    mov dword [vw_autoplay_nb], -1
    mov ecx, VW_ANIMS
    lea rdi, [vw_anims]
.anims:
    mov dword [rdi + VA_NB], -1
    add rdi, VA_SIZE
    dec ecx
    jnz .anims
    call nbl_init
    add rsp, 8
    ret

; Canvas and column from the display size.
vw_geometry:
    mov dword [vw_cx], 0
    mov dword [vw_cy], VW_TOP_H
    mov eax, [display_width]
    mov [vw_cw], eax
    mov ecx, [display_height]
    sub ecx, VW_TOP_H + VW_STATUS_H
    jg .h
    mov ecx, 1
.h:
    mov [vw_ch], ecx
    sub eax, 2 * VW_MARGIN
    cmp eax, VW_COLUMN_MAX
    jbe .w
    mov eax, VW_COLUMN_MAX
.w:
    cmp eax, 64
    jge .w_ok
    mov eax, 64
.w_ok:
    mov [vw_colw], eax
    mov ecx, [display_width]
    sub ecx, eax
    sar ecx, 1
    mov [vw_colx], ecx
    ret

; -> edi x, esi y, edx w, ecx h of the canvas
nbv_canvas:
    sub rsp, 8
    call vw_geometry
    mov edi, [vw_cx]
    mov esi, [vw_cy]
    mov edx, [vw_cw]
    mov ecx, [vw_ch]
    add rsp, 8
    ret

; Damage the canvas from screen y edi to its bottom.
vw_damage_from:
    mov esi, edi
    cmp esi, [vw_cy]
    jge .top
    mov esi, [vw_cy]
.top:
    mov ecx, [vw_cy]
    add ecx, [vw_ch]
    sub ecx, esi
    jle .none
    mov edi, [vw_cx]
    mov edx, [vw_cw]
    jmp display_damage_rect
.none:
    ret

vw_damage_canvas:
    mov edi, [vw_cy]
    jmp vw_damage_from

; rax content y -> eax screen y (clamped to i32)
vw_screen_y:
    sub rax, [vw_scroll]
    movsxd rcx, dword [vw_cy]
    add rax, rcx
    cmp rax, 0x3FFFFFFF
    jle .hi
    mov eax, 0x3FFFFFFF
    ret
.hi:
    cmp rax, -0x3FFFFFFF
    jge .ok
    mov eax, -0x3FFFFFFF
.ok:
    ret

; -> rbx NB record, r12 MDOC (callee-saved registers of the caller)
macro vw_current {
    call nb_current
    mov [vw_nb], eax
    mov edi, eax
    call nb_record
    mov rbx, rax
    lea r12, [rax + NB_DOC]
}

; Content height: blocks + prompt -> rax
vw_content_height:
    sub rsp, 8
    mov rdi, r12
    call mdoc_total_height
    add rsp, 8
    mov ecx, [vw_prompt_h]
    add rax, rcx
    add rax, VW_PROMPT_GAP + 16
    ret

; Clamp NB_SCROLL; with NB_FOLLOW put the bottom in view.  -> eax 1 when the
; scroll changed.  rbx = NB, r12 = MDOC.
vw_clamp_scroll:
    push r13
    mov r13, [rbx + NB_SCROLL]
    call vw_content_height
    mov ecx, [vw_ch]
    sub rax, rcx
    jns .max
    xor eax, eax
.max:
    cmp byte [rbx + NB_FOLLOW], 0
    jne .follow
    cmp [rbx + NB_SCROLL], rax
    jbe .set
.follow:
    mov [rbx + NB_SCROLL], rax
.set:
    mov rax, [rbx + NB_SCROLL]
    mov [vw_scroll], rax
    xor eax, eax
    cmp r13, [rbx + NB_SCROLL]
    setne al
    pop r13
    ret

; nbv_update() -> rax absolute deadline of the next frame tick, or
; WAIT_FOREVER.
nbv_update:
    push rbx
    push r12
    push r13
    push r14
    push r15
    call out_flush
    call vw_geometry
    vw_current
    mov rdi, r12
    call mdoc_sync
    mov r13d, edx                   ; first changed block or -1
    ; whole-canvas changes: notebook, width, editor leaving
    mov eax, [vw_nb]
    cmp eax, [vw_shown_nb]
    jne .all
    mov eax, [vw_colw]
    cmp eax, [vw_shown_w]
    jne .all
    mov eax, [vw_ch]
    cmp eax, [vw_shown_h]
    jne .all
    jmp .partial
.all:
    mov eax, [vw_nb]
    mov [vw_shown_nb], eax
    mov eax, [vw_colw]
    mov [vw_shown_w], eax
    mov eax, [vw_ch]
    mov [vw_shown_h], eax
    call vw_damage_canvas
    mov r13d, -1
.partial:
    cmp r13d, -1
    je .changed_done
    mov rdi, r12
    mov esi, r13d
    call mdoc_block_top
    mov rcx, [vw_scroll]
    call vw_screen_y
    mov edi, eax
    call vw_damage_from
.changed_done:
    ; lay out what is visible until the heights settle
    mov r15d, 4
.settle:
    call vw_clamp_scroll
    test eax, eax
    jz .no_scroll
    call vw_damage_canvas
.no_scroll:
    call vw_visible_heights
    test eax, eax
    jz .settled
    dec r15d
    jnz .settle
.settled:
    call vw_clamp_scroll
    test eax, eax
    jz .pending
    call vw_damage_canvas
.pending:
    ; images that were still decoding when painted: paint them again
    cmp dword [vw_pending], 0
    je .players
    mov dword [vw_pending], 0
    call vw_damage_canvas
.players:
    call vw_players_tick
    mov r15, rax
    call vw_anims_tick
    cmp rax, r15
    jbe .earliest
    mov rax, r15
.earliest:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Lay out the visible blocks; fix heights that differ.  rbx = NB, r12 =
; MDOC.  -> eax 1 when a height changed (positions below moved).  The
; misses are laid out in parallel first (nbl_prefetch), so the walk below
; reads cached layouts.
vw_visible_heights:
    push r13
    push r14
    push r15
    sub rsp, 16
    mov dword [rsp], 0
    mov rdi, r12
    mov rsi, [vw_scroll]
    call mdoc_block_at
    mov r13d, eax                   ; block index
    mov r14, rdx                    ; its top
    mov r15, [vw_scroll]
    mov eax, [vw_ch]
    add r15, rax                    ; content bottom of the canvas
    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    mov r8d, [vw_nb]
    mov r9d, [vw_colw]
    call nbl_prefetch
.block:
    cmp r13d, [r12 + MDOC_NBLOCKS]
    jae .out
    cmp r14, r15
    jae .out
    mov rdi, r12
    mov esi, r13d
    mov edx, [vw_nb]
    mov ecx, [vw_colw]
    mov r8d, NBL_RENDERED
    call nbl_block
    test rax, rax
    jz .next
    mov ecx, [rax + BL_HEIGHT]
    mov [rsp + 8], ecx
    test dword [rax + BL_FLAGS], BLF_PROVISIONAL
    jz .measured
    ; an image whose size is still unknown: ask again next pass (the drop
    ; frees the layout)
    mov rdi, r12
    mov esi, r13d
    mov edx, [vw_nb]
    mov ecx, [vw_colw]
    mov r8d, NBL_RENDERED
    call nbl_drop
.measured:
    mov rdi, r12
    mov esi, r13d
    call mdoc_block
    mov ecx, [rsp + 8]
    cmp [rax + MB_HEIGHT], ecx
    jne .fix
    mov edx, [vw_colw]
    cmp [rax + MB_HWIDTH], edx
    je .next_h
.fix:
    mov edx, ecx
    mov rdi, r12
    mov esi, r13d
    mov ecx, [vw_colw]
    call mdoc_set_height
    test eax, eax
    jz .next_h
    mov dword [rsp], 1
    mov rax, r14
    call vw_screen_y
    mov edi, eax
    call vw_damage_from
.next_h:
    mov eax, [rsp + 8]
    add r14, rax
.next:
    inc r13d
    jmp .block
.out:
    mov eax, [rsp]
    add rsp, 16
    pop r15
    pop r14
    pop r13
    ret

; ------------------------------------------------------------ scrolling ----
; nbv_scroll(rdi = signed pixels, positive = down)
nbv_scroll:
    push rbx
    push r12
    push r13
    mov r13, rdi
    vw_current
    mov rax, [rbx + NB_SCROLL]
    add rax, r13
    jns .pos
    xor eax, eax
.pos:
    mov [rbx + NB_SCROLL], rax
    mov byte [rbx + NB_FOLLOW], 0
    call vw_geometry
    call vw_content_height
    mov ecx, [vw_ch]
    sub rax, rcx
    jns .bottom
    xor eax, eax
.bottom:
    cmp [rbx + NB_SCROLL], rax
    jb .moved
    mov [rbx + NB_SCROLL], rax
    mov byte [rbx + NB_FOLLOW], 1   ; at the bottom: follow new output
.moved:
    mov rax, [rbx + NB_SCROLL]
    mov [vw_scroll], rax
    call vw_damage_canvas
    pop r13
    pop r12
    pop rbx
    ret

; nbv_page(edi = 1 down / -1 up): one canvas height less 40 px
nbv_page:
    sub rsp, 8
    push rdi
    call vw_geometry
    pop rdi
    mov eax, [vw_ch]
    sub eax, 40
    jg .h
    mov eax, 20
.h:
    movsxd rax, eax
    movsxd rdi, edi
    imul rdi, rax
    call nbv_scroll
    add rsp, 8
    ret

; nbv_scroll_edge(edi = 0 top, 1 bottom)
nbv_scroll_edge:
    push rbx
    push r12
    push r13
    mov r13d, edi
    vw_current
    mov qword [rbx + NB_SCROLL], 0
    mov byte [rbx + NB_FOLLOW], 0
    test r13d, r13d
    jz .done
    mov byte [rbx + NB_FOLLOW], 1
.done:
    call vw_geometry
    call vw_clamp_scroll
    call vw_damage_canvas
    pop r13
    pop r12
    pop rbx
    ret

; nbv_switch_away(edi = digit): pause the players of the notebook left.
nbv_switch_away:
    push rbx
    push r12
    push r13
    mov r12d, edi
    lea rbx, [vw_players]
    mov r13d, VW_PLAYERS
.p:
    cmp [rbx + VP_NB], r12d
    jne .next
    cmp dword [rbx + VP_LIVE], 0
    je .next
    mov edi, [rbx + VP_HANDLE]
    mov esi, 1
    cmp dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    je .video
    call player_pause
    jmp .next
.video:
    call video_pause
.next:
    add rbx, VP_SIZE
    dec r13d
    jnz .p
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- prompt ------
; nbv_set_prompt(rdi = line bytes, esi = length, edx = caret byte): lay out
; "$ " + line in Victor Mono 14 px at the column width and damage the old and
; new prompt rectangles.
nbv_set_prompt:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    cmp r13d, VW_PROMPT_MAX - 16
    jbe .len
    mov r13d, VW_PROMPT_MAX - 16
.len:
    mov word [vw_prompt_text], '$ '
    lea rdi, [vw_prompt_text + 2]
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    ; runs: "$ " accent, the line text
    mov dword [rsp + PARA_RUN_END], 2
    mov dword [rsp + PARA_RUN_FACE], FACE_FAMILY_MONO * 4
    mov dword [rsp + PARA_RUN_SIZE_PX], 14 shl 16
    mov dword [rsp + PARA_RUN_ARGB], COL_ACCENT
    mov dword [rsp + PARA_RUN_FLAGS], 0
    lea eax, [r13 + 2]
    mov [rsp + PARA_RUN_BYTES + PARA_RUN_END], eax
    mov dword [rsp + PARA_RUN_BYTES + PARA_RUN_FACE], FACE_FAMILY_MONO * 4
    mov dword [rsp + PARA_RUN_BYTES + PARA_RUN_SIZE_PX], 14 shl 16
    mov dword [rsp + PARA_RUN_BYTES + PARA_RUN_ARGB], COL_TEXT
    mov dword [rsp + PARA_RUN_BYTES + PARA_RUN_FLAGS], 0
    call vw_geometry
    call vw_damage_prompt           ; old rectangle
    lea rdi, [vw_prompt_text]
    lea esi, [r13 + 2]
    mov rdx, rsp
    mov ecx, 2
    mov r8d, [vw_colw]
    sub r8d, 24
    mov r9d, PARA_ALIGN_LEFT
    lea rax, [vw_prompt_para]
    sub rsp, 8
    push rax
    call nbl_para                   ; the LAYOUT lives in vw_prompt_para
    add rsp, 16
    mov [vw_prompt_lay], rax
    test rax, rax
    jz .out
    mov rbx, rax
    mov eax, [rbx + PARA_LAYOUT_HEIGHT]
    add eax, 63
    sar eax, 6
    add eax, 12
    mov [vw_prompt_h], eax
    lea esi, [r14 + 2]
    mov rdi, rbx
    mov edx, PARA_DOWNSTREAM
    call para_caret
    sar eax, 6
    mov [vw_caret_x], eax
    mov eax, [rbx + PARA_LAYOUT_LINES]
    add rax, rbx
    imul rcx, rdx, PARA_LINE_BYTES
    mov edx, [rax + rcx + PARA_LINE_TOP]
    sar edx, 6
    mov [vw_caret_y], edx
    mov edx, [rax + rcx + PARA_LINE_HEIGHT]
    add edx, 63
    sar edx, 6
    mov [vw_caret_h], edx
    call vw_damage_prompt           ; new rectangle
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Damage the prompt's rectangle at its current position.
vw_damage_prompt:
    push rbx
    push r12
    sub rsp, 8
    vw_current
    mov rdi, r12
    call mdoc_total_height
    add rax, VW_PROMPT_GAP
    call vw_screen_y
    mov esi, eax
    mov edi, [vw_cx]
    mov edx, [vw_cw]
    mov ecx, [vw_prompt_h]
    add ecx, 4
    mov eax, [vw_cy]
    cmp esi, eax
    jge .clip_bottom
    add ecx, esi
    sub ecx, eax
    mov esi, eax
.clip_bottom:
    test ecx, ecx
    jle .out
    call display_damage_rect
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; nbv_prompt_hit(edi = x, esi = y screen) -> eax byte offset in the line, or
; -1 outside the prompt.
nbv_prompt_hit:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r13d, edi
    mov r14d, esi
    call vw_geometry
    vw_current
    mov rdi, r12
    call mdoc_total_height
    add rax, VW_PROMPT_GAP
    call vw_screen_y
    sub r14d, eax
    js .miss
    cmp r14d, [vw_prompt_h]
    jae .miss
    mov rdi, [vw_prompt_lay]
    test rdi, rdi
    jz .miss
    sub r13d, [vw_colx]
    sub r13d, 12
    shl r13d, 6
    shl r14d, 6
    mov esi, r13d
    mov edx, r14d
    sub edx, 6 shl 6
    call para_hit
    sub eax, 2
    jns .out
    xor eax, eax
    jmp .out
.miss:
    mov eax, -1
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- paint -------
; nbv_paint(): the notebook canvas (blocks, prompt, caret), clipped.
nbv_paint:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 24
    call nbl_svg_frame_begin
    call vw_geometry
    vw_current
    mov rax, [rbx + NB_SCROLL]
    mov [vw_scroll], rax
    mov edi, [vw_cx]
    mov esi, [vw_cy]
    mov edx, [vw_cx]
    add edx, [vw_cw]
    mov ecx, [vw_cy]
    add ecx, [vw_ch]
    call paint_clip_set
    mov rdi, r12
    mov rsi, [vw_scroll]
    call mdoc_block_at
    mov r13d, eax
    mov r14, rdx
    mov r15, [vw_scroll]
    mov eax, [vw_ch]
    add r15, rax
.block:
    cmp r13d, [r12 + MDOC_NBLOCKS]
    jae .blocks_done
    cmp r14, r15
    jae .blocks_done
    mov rdi, r12
    mov esi, r13d
    mov edx, [vw_nb]
    mov ecx, [vw_colw]
    mov r8d, NBL_RENDERED
    call nbl_block
    test rax, rax
    jz .skip
    mov rbp, rax
    mov rdi, r12
    mov esi, r13d
    call mdoc_block
    mov [rsp], rax                  ; MB
    mov rax, r14
    call vw_screen_y
    mov [rsp + 8], eax              ; block screen top
    mov rdi, rbp
    mov esi, [vw_colx]
    mov edx, eax
    mov rcx, [rsp]
    call vw_paint_block
.skip:
    mov rdi, r12
    mov esi, r13d
    call mdoc_block
    mov eax, [rax + MB_HEIGHT]
    add r14, rax
    inc r13d
    jmp .block
.blocks_done:
    call vw_paint_prompt
    call paint_clip_clear
    add rsp, 24
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; The prompt after the last block; rbx = NB, r12 = MDOC.
vw_paint_prompt:
    push rbx
    push r13
    push r14
    mov r13, [vw_prompt_lay]
    test r13, r13
    jz .out
    mov rdi, r12
    call mdoc_total_height
    add rax, VW_PROMPT_GAP
    call vw_screen_y
    mov r14d, eax
    mov edi, [vw_colx]
    mov esi, r14d
    mov edx, [vw_colw]
    mov ecx, [vw_prompt_h]
    mov r8d, COL_PANEL
    call paint_rect
    xor ebx, ebx
.line:
    cmp ebx, [r13 + PARA_LAYOUT_NLINES]
    jae .caret
    call text_face_table
    mov r8, rax
    mov rdi, r13
    mov esi, ebx
    mov edx, [vw_colx]
    add edx, 12
    lea ecx, [r14 + 6]
    call paint_glyph_run
    inc ebx
    jmp .line
.caret:
    mov edi, [vw_colx]
    add edi, 12
    add edi, [vw_caret_x]
    lea esi, [r14 + 6]
    add esi, [vw_caret_y]
    mov edx, 2
    mov ecx, [vw_caret_h]
    mov r8d, COL_ACCENT
    call paint_rect
.out:
    pop r14
    pop r13
    pop rbx
    ret

; rdi = BL, esi = x, edx = y (screen of the block's top-left), rcx = MB
VB_BL    = 0
VB_X     = 8
VB_Y     = 12
VB_MB    = 16
VB_I     = 24
VB_FRAME = 40
vw_paint_block:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, VB_FRAME
    mov [rsp + VB_BL], rdi
    mov [rsp + VB_X], esi
    mov [rsp + VB_Y], edx
    mov [rsp + VB_MB], rcx
    mov rbx, rdi
    xor r12d, r12d
.item:
    cmp r12d, [rbx + BL_NITEMS]
    jae .items_done
    mov eax, [rbx + BL_ITEMS]
    add rax, rbx
    mov ecx, r12d
    shl rcx, 5
    lea r13, [rax + rcx]
    mov edi, [r13 + BLI_X]
    add edi, [rsp + VB_X]
    mov esi, [r13 + BLI_Y]
    add esi, [rsp + VB_Y]
    ; skip items wholly outside the canvas
    mov eax, esi
    add eax, [r13 + BLI_H]
    cmp eax, [vw_cy]
    jl .next
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp esi, eax
    jge .next
    mov eax, [r13 + BLI_KIND]
    cmp eax, BLI_TEXT
    je .text
    cmp eax, BLI_RECT
    je .rect
    cmp eax, BLI_BLEND
    je .blend
    cmp eax, BLI_EMBED
    je .embed
    jmp .next
.rect:
    mov edx, [r13 + BLI_W]
    mov ecx, [r13 + BLI_H]
    mov r8d, [r13 + BLI_COLOR]
    call paint_rect
    jmp .next
.blend:
    mov edx, [r13 + BLI_W]
    mov ecx, [r13 + BLI_H]
    mov r8d, [r13 + BLI_COLOR]
    call paint_blend
    jmp .next
.text:
    mov [rsp + VB_I], edi
    mov [rsp + VB_I + 4], esi
    mov r14d, [r13 + BLI_DATA]
    add r14, rbx                    ; LAYOUT
    xor r15d, r15d
.line:
    cmp r15d, [r14 + PARA_LAYOUT_NLINES]
    jae .next
    ; skip lines outside the canvas
    mov eax, [r14 + PARA_LAYOUT_LINES]
    add rax, r14
    imul rcx, r15, PARA_LINE_BYTES
    mov edx, [rax + rcx + PARA_LINE_TOP]
    sar edx, 6
    add edx, [rsp + VB_I + 4]
    mov ebp, [rax + rcx + PARA_LINE_HEIGHT]
    sar ebp, 6
    lea eax, [rdx + rbp + 1]
    cmp eax, [vw_cy]
    jl .line_next
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp edx, eax
    jge .next
    call text_face_table
    mov r8, rax
    mov rdi, r14
    mov esi, r15d
    mov edx, [rsp + VB_I]
    mov ecx, [rsp + VB_I + 4]
    call paint_glyph_run
.line_next:
    inc r15d
    jmp .line
.embed:
    mov rax, [rsp + VB_MB]
    mov ecx, [r13 + BLI_DATA]
    add rcx, rbx
    mov r8d, [r13 + BLI_W]
    mov r9d, [r13 + BLI_H]
    mov rdx, rax
    call vw_paint_embed
.next:
    inc r12d
    jmp .item
.items_done:
    ; run cell badge and the clickable spans
    cmp dword [rbx + BL_ROLE], BLR_RUN
    jne .links
    call vw_badge
.links:
    xor r12d, r12d
.link:
    cmp r12d, [rbx + BL_NLINKS]
    jae .out
    mov eax, [rbx + BL_LINKS]
    add rax, rbx
    mov ecx, r12d
    shl rcx, 5
    lea r13, [rax + rcx]
    mov esi, [r13 + BLK_X0]
    add esi, [rsp + VB_X]
    mov edx, [r13 + BLK_Y0]
    add edx, [rsp + VB_Y]
    mov ecx, [r13 + BLK_X1]
    sub ecx, [r13 + BLK_X0]
    mov r8d, [r13 + BLK_Y1]
    sub r8d, [r13 + BLK_Y0]
    ; visible only
    lea eax, [rdx + r8]
    cmp eax, [vw_cy]
    jle .link_next
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp edx, eax
    jge .link_next
    mov r9d, ACCESS_OP_OPEN
    mov eax, CTL_LINK
    cmp dword [r13 + BLK_KIND], BLK_RUN
    jne .payload
    mov r9d, ACCESS_OP_SELECT
    mov eax, CTL_RUN
.payload:
    shl rax, 56
    mov r10d, r12d
    shl r10, 32
    or rax, r10
    mov r10, [rsp + VB_MB]
    mov r10d, [r10 + MB_ID]
    or rax, r10
    mov edi, [r13 + BLK_LABEL]
    add rdi, rbx
    sub rsp, 8
    push rax
    call ui_ctl_add
    add rsp, 16
.link_next:
    inc r12d
    jmp .link
.out:
    add rsp, VB_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; The badge of a run cell (frame of vw_paint_block, 8 bytes above rsp).
vw_badge:
    push rbx
    push r12
    sub rsp, 8
    mov rax, [rsp + 32 + VB_MB]
    lea r12, [s_done]
    mov ebx, COL_MUTED
    mov ecx, [rax + MB_START]
    mov edx, [vw_nb]
    cmp edx, [out_nb]
    jne .finished
    cmp rcx, [out_cell]
    jne .finished
    lea r12, [s_running]
    mov ebx, COL_ACCENT
    jmp .paint
.finished:
    mov rax, [rsp + 32 + VB_BL]
    mov eax, [rax + BL_RUNCODE]
    test eax, eax
    jz .paint
    lea rdi, [vw_badge_text]
    lea rsi, [s_failed]
    mov ecx, s_failed_end - s_failed
    rep movsb
    call vw_decimal
    mov byte [rdi], 0
    lea r12, [vw_badge_text]
    mov ebx, COL_ERROR
.paint:
    mov rdi, r12
    call vw_strlen
    mov r8d, eax
    mov edi, [rsp + 32 + VB_X]
    add edi, [vw_colw]
    sub edi, 110
    mov esi, [rsp + 32 + VB_Y]
    add esi, 7
    mov rdx, r12
    mov ecx, ebx
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = NUL-terminated -> eax length
vw_strlen:
    xor eax, eax
.l:
    cmp byte [rdi + rax], 0
    je .d
    inc eax
    jmp .l
.d:
    ret

; eax = value, rdi = destination -> digits, rdi advanced
vw_decimal:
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

; eax = seconds -> "m:ss" at rdi, rdi advanced
vw_clock:
    push rbx
    mov ebx, eax
    xor edx, edx
    mov ecx, 60
    div ecx
    push rdx
    call vw_decimal
    mov byte [rdi], ':'
    inc rdi
    pop rax
    cmp eax, 10
    jae .two
    mov byte [rdi], '0'
    inc rdi
.two:
    call vw_decimal
    pop rbx
    ret

; Paint one embed: edi x, esi y, rdx MB, rcx BLE, r8d w, r9d h
VE_X     = 0
VE_Y     = 4
VE_W     = 8
VE_H     = 12
VE_MB    = 16
VE_BLE   = 24
VE_REQ   = 32
VE_DRAW  = VE_REQ + IR_SIZE
VE_FRAME = VE_DRAW + ID_SIZE + 8
vw_paint_embed:
    push rbx
    push r12
    sub rsp, VE_FRAME
    mov [rsp + VE_X], edi
    mov [rsp + VE_Y], esi
    mov [rsp + VE_W], r8d
    mov [rsp + VE_H], r9d
    mov [rsp + VE_MB], rdx
    mov [rsp + VE_BLE], rcx
    mov rbx, rcx
    cmp qword [rbx + BLE_OBJECT], 0
    je .missing
    mov eax, [rbx + BLE_KIND]
    cmp eax, OUT_EMBED_IMAGE
    je .image
    cmp eax, OUT_EMBED_AUDIO
    je .audio
    cmp eax, OUT_EMBED_SVG
    je .svg
    mov edi, [rsp + VE_X]
    mov esi, [rsp + VE_Y]
    mov rdx, [rsp + VE_MB]
    mov rcx, rbx
    mov r8d, [rsp + VE_W]
    mov r9d, [rsp + VE_H]
    call vw_paint_video
    jmp .out
.svg:
    ; the cached render tree scaled from its intrinsic size into the box
    lea r12, [s_svg_failed]
    cmp dword [rbx + BLE_IW], 0
    je .info
    mov rdi, [rbx + BLE_OBJECT]
    xor esi, esi
    xor edx, edx
    lea rcx, [rsp + VE_REQ + IR_REV]
    call fs_stat
    test eax, eax
    jnz .missing
    mov rdi, [rbx + BLE_OBJECT]
    mov rsi, [rsp + VE_REQ + IR_REV]
    call nbl_svg_tree
    test rax, rax
    jz .info
    lea rsi, [rsp + VE_DRAW]
    cvtsi2ss xmm0, dword [rsp + VE_W]
    divss xmm0, [rax + SVG_TREE_WIDTH]
    movss [rsi + 0], xmm0
    xorps xmm1, xmm1
    movss [rsi + 4], xmm1
    movss [rsi + 8], xmm1
    cvtsi2ss xmm0, dword [rsp + VE_H]
    divss xmm0, [rax + SVG_TREE_HEIGHT]
    movss [rsi + 12], xmm0
    cvtsi2ss xmm0, dword [rsp + VE_X]
    movss [rsi + 16], xmm0
    cvtsi2ss xmm0, dword [rsp + VE_Y]
    movss [rsi + 20], xmm0
    mov rdi, rax
    call svg_paint
    jmp .out
.audio:
    mov edi, [rsp + VE_X]
    mov esi, [rsp + VE_Y]
    mov rdx, [rsp + VE_MB]
    mov rcx, rbx
    mov r8d, [rsp + VE_W]
    mov r9d, [rsp + VE_H]
    call vw_paint_player
    jmp .out
.image:
    cmp dword [rbx + BLE_FRAMES], 1
    jbe .still
    ; an animation: its own iterator's canvas, advanced on the frame clock
    mov edi, [rsp + VE_X]
    mov esi, [rsp + VE_Y]
    mov rdx, [rsp + VE_MB]
    mov rcx, rbx
    mov r8d, [rsp + VE_W]
    mov r9d, [rsp + VE_H]
    call vw_paint_animation
    test eax, eax
    jz .out
.still:
    mov rax, [rbx + BLE_OBJECT]
    mov [rsp + VE_REQ + IR_OBJECT], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    lea rcx, [rsp + VE_REQ + IR_REV]
    call fs_stat
    test eax, eax
    jnz .missing
    mov eax, [rsp + VE_W]
    mov [rsp + VE_REQ + IR_DISP_W], eax
    mov eax, [rsp + VE_H]
    mov [rsp + VE_REQ + IR_DISP_H], eax
    lea rax, [ui_task_wait]
    mov [rsp + VE_REQ + IR_WAIT], rax
    mov dword [rsp + VE_REQ + IR_FLAGS], 0
    lea rdi, [rsp + VE_REQ]
    call imgc_request
    cmp eax, IMGC_READY
    je .draw
    cmp eax, IMGC_PENDING
    jne .broken
    mov dword [vw_pending], 1
    lea r12, [s_loading]
    jmp .info
.broken:
    lea r12, [s_unavailable]
    jmp .info
.draw:
    mov rax, [rsp + VE_REQ + IR_IMAGE]
    test rax, rax
    jz .broken
    lea rdi, [rsp + VE_DRAW]
    mov [rdi + ID_IMAGE], rax
    ; texel -> pixel: scale to the box, translate to its corner
    cvtsi2ss xmm0, dword [rsp + VE_W]
    mov ecx, [rax + IMG_W]
    cvtsi2ss xmm1, ecx
    divss xmm0, xmm1
    movss [rdi + ID_XFORM + 0], xmm0
    xorps xmm2, xmm2
    movss [rdi + ID_XFORM + 4], xmm2
    movss [rdi + ID_XFORM + 8], xmm2
    cvtsi2ss xmm0, dword [rsp + VE_H]
    mov ecx, [rax + IMG_H]
    cvtsi2ss xmm1, ecx
    divss xmm0, xmm1
    movss [rdi + ID_XFORM + 12], xmm0
    cvtsi2ss xmm0, dword [rsp + VE_X]
    movss [rdi + ID_XFORM + 16], xmm0
    cvtsi2ss xmm0, dword [rsp + VE_Y]
    movss [rdi + ID_XFORM + 20], xmm0
    mov dword [rdi + ID_SRC_X0], 0
    mov dword [rdi + ID_SRC_Y0], 0
    mov ecx, [rax + IMG_W]
    mov [rdi + ID_SRC_X1], ecx
    mov ecx, [rax + IMG_H]
    mov [rdi + ID_SRC_Y1], ecx
    mov dword [rdi + ID_FILTER], PAINT_FILTER_AREA
    mov ecx, [rax + IMG_W]
    cmp ecx, [rsp + VE_W]
    jae .filter
    mov dword [rdi + ID_FILTER], PAINT_FILTER_BILINEAR
.filter:
    mov dword [rdi + ID_OPACITY], 255
    call paint_image_ex
    jmp .out
.missing:
    lea r12, [s_missing]
.info:
    ; panel, title and path
    mov edi, [rsp + VE_X]
    mov esi, [rsp + VE_Y]
    mov edx, [rsp + VE_W]
    mov ecx, [rsp + VE_H]
    mov r8d, COL_PANEL
    call paint_rect
    mov rdi, r12
    call vw_strlen
    mov r8d, eax
    mov edi, [rsp + VE_X]
    add edi, 12
    mov esi, [rsp + VE_Y]
    add esi, 10
    mov rdx, r12
    mov ecx, COL_MUTED
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    ; path and size
    lea rdi, [vw_info_text]
    lea rsi, [rbx + BLE_PATH]
    mov ecx, [rbx + BLE_PATH_LEN]
    cmp ecx, 200
    jbe .path
    mov ecx, 200
.path:
    rep movsb
    cmp qword [rbx + BLE_OBJECT], 0
    je .no_size
    mov word [rdi], '  '
    add rdi, 2
    mov rax, [rbx + BLE_BYTES]
    call vw_decimal
    mov dword [rdi], ' byt'
    mov word [rdi + 4], 'es'
    add rdi, 6
.no_size:
    lea rdx, [vw_info_text]
    mov r8, rdi
    sub r8, rdx
    mov edi, [rsp + VE_X]
    add edi, 12
    mov esi, [rsp + VE_Y]
    add esi, 32
    mov ecx, COL_TEXT
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
.out:
    add rsp, VE_FRAME
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ animations --
; Animated images (GIF, WebP ANIM) play through the image cache's frame
; iterator (imga_*, runtime/image_cache.inc) owned here per block: the
; canvas holds the composed current frame; vw_players_tick advances it on
; the frame clock (each frame's delay, at least VW_ANIM_MIN_NS - the
; browsers' 20 ms floor for GIF delays) and damages only the box; the
; animation loops.
VW_ANIMS        = 4
VW_ANIM_MIN_NS  = 20000000
VA_NB           = 0                 ; u32, -1 = free
VA_BLOCK        = 4                 ; u32 block id
VA_DUE          = 8                 ; u64 time_now_ns of the next frame
VA_X            = 16                ; i32 last painted box
VA_Y            = 20
VA_W            = 24
VA_H            = 28
VA_IMGA         = 32                ; IMGA record (IA_SIZE)
VA_SIZE         = VA_IMGA + IA_SIZE

; edi x, esi y, rdx MB, rcx BLE, r8d w, r9d h -> eax 0 painted, 1 when the
; animation cannot be iterated (the caller paints the still image)
VAN_FRAME = 40
vw_paint_animation:
    push rbx
    push r12
    push r13
    sub rsp, VAN_FRAME + ID_SIZE
    mov [rsp + 0], edi
    mov [rsp + 4], esi
    mov [rsp + 8], r8d
    mov [rsp + 12], r9d
    mov [rsp + 16], rdx
    mov [rsp + 24], rcx
    ; find or open this block's iterator
    mov eax, [vw_nb]
    mov ecx, [rdx + MB_ID]
    lea rbx, [vw_anims]
    mov r12d, VW_ANIMS
.find:
    cmp [rbx + VA_NB], eax
    jne .find_next
    cmp [rbx + VA_BLOCK], ecx
    je .have
.find_next:
    add rbx, VA_SIZE
    dec r12d
    jnz .find
    lea rbx, [vw_anims]
    mov r12d, VW_ANIMS
.free:
    cmp dword [rbx + VA_NB], -1
    je .open
    add rbx, VA_SIZE
    dec r12d
    jnz .free
    jmp .unavailable
.open:
    mov rcx, [rsp + 24]
    mov rdi, [rcx + BLE_OBJECT]
    lea rsi, [rsp + 32]
    xor edx, edx
    xor ecx, ecx
    mov r13, rdi
    mov rdi, r13
    xor esi, esi
    xor edx, edx
    lea rcx, [rsp + 32]
    call fs_stat
    test eax, eax
    jnz .unavailable
    lea rdi, [rbx + VA_IMGA]
    mov rsi, r13
    mov rdx, [rsp + 32]
    lea r9, [ui_fs_op]
    call imga_open
    test eax, eax
    jnz .unavailable
    lea rdi, [rbx + VA_IMGA]
    call imga_next
    test eax, eax
    jnz .close_failed
    mov eax, [vw_nb]
    mov [rbx + VA_NB], eax
    mov rdx, [rsp + 16]
    mov eax, [rdx + MB_ID]
    mov [rbx + VA_BLOCK], eax
    call vw_anim_schedule
.have:
    mov eax, [rsp + 0]
    mov [rbx + VA_X], eax
    mov eax, [rsp + 4]
    mov [rbx + VA_Y], eax
    mov eax, [rsp + 8]
    mov [rbx + VA_W], eax
    mov eax, [rsp + 12]
    mov [rbx + VA_H], eax
    ; the canvas scaled into the box
    lea rdi, [rsp + VAN_FRAME]
    lea rax, [rbx + VA_IMGA + IA_IMAGE]
    mov [rdi + ID_IMAGE], rax
    cvtsi2ss xmm0, dword [rsp + 8]
    cvtsi2ss xmm1, dword [rbx + VA_IMGA + IA_WIDTH]
    divss xmm0, xmm1
    movss [rdi + ID_XFORM + 0], xmm0
    xorps xmm2, xmm2
    movss [rdi + ID_XFORM + 4], xmm2
    movss [rdi + ID_XFORM + 8], xmm2
    cvtsi2ss xmm0, dword [rsp + 12]
    cvtsi2ss xmm1, dword [rbx + VA_IMGA + IA_HEIGHT]
    divss xmm0, xmm1
    movss [rdi + ID_XFORM + 12], xmm0
    cvtsi2ss xmm0, dword [rsp + 0]
    movss [rdi + ID_XFORM + 16], xmm0
    cvtsi2ss xmm0, dword [rsp + 4]
    movss [rdi + ID_XFORM + 20], xmm0
    mov dword [rdi + ID_SRC_X0], 0
    mov dword [rdi + ID_SRC_Y0], 0
    mov eax, [rbx + VA_IMGA + IA_WIDTH]
    mov [rdi + ID_SRC_X1], eax
    mov eax, [rbx + VA_IMGA + IA_HEIGHT]
    mov [rdi + ID_SRC_Y1], eax
    mov dword [rdi + ID_FILTER], PAINT_FILTER_AREA
    mov eax, [rbx + VA_IMGA + IA_WIDTH]
    cmp eax, [rsp + 8]
    jae .filter
    mov dword [rdi + ID_FILTER], PAINT_FILTER_BILINEAR
.filter:
    mov dword [rdi + ID_OPACITY], 255
    call paint_image_ex
    xor eax, eax
    jmp .out
.close_failed:
    lea rdi, [rbx + VA_IMGA]
    call imga_close
.unavailable:
    mov eax, 1
.out:
    add rsp, VAN_FRAME + ID_SIZE
    pop r13
    pop r12
    pop rbx
    ret

; rbx = animation entry: the next frame is due after this frame's delay
vw_anim_schedule:
    sub rsp, 8
    call time_now_ns
    mov ecx, [rbx + VA_IMGA + IA_DELAY_MS]
    imul rcx, rcx, 1000000
    cmp rcx, VW_ANIM_MIN_NS
    jae .delay
    mov ecx, VW_ANIM_MIN_NS
.delay:
    add rax, rcx
    mov [rbx + VA_DUE], rax
    add rsp, 8
    ret

; Advance the animations of the shown notebook that are due; drop those
; whose block is gone.  -> rax earliest due time or WAIT_FOREVER
vw_anims_tick:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r13, WAIT_FOREVER
    lea rbx, [vw_anims]
    mov r12d, VW_ANIMS
.anim:
    cmp dword [rbx + VA_NB], -1
    je .next
    mov edi, [rbx + VA_NB]
    call nb_record
    lea r14, [rax + NB_DOC]
    xor ecx, ecx
.exists:
    cmp ecx, [r14 + MDOC_NBLOCKS]
    jae .gone
    mov [rsp], ecx
    mov rdi, r14
    mov esi, ecx
    call mdoc_block
    mov ecx, [rsp]
    mov edx, [rax + MB_ID]
    cmp edx, [rbx + VA_BLOCK]
    je .live
    inc ecx
    jmp .exists
.gone:
    lea rdi, [rbx + VA_IMGA]
    call imga_close
    mov dword [rbx + VA_NB], -1
    jmp .next
.live:
    mov eax, [rbx + VA_NB]
    cmp eax, [vw_nb]
    jne .next
    ; visible?
    mov eax, [rbx + VA_Y]
    add eax, [rbx + VA_H]
    cmp eax, [vw_cy]
    jle .next
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp [rbx + VA_Y], eax
    jge .next
    call time_now_ns
    cmp rax, [rbx + VA_DUE]
    jb .pending
    lea rdi, [rbx + VA_IMGA]
    call imga_next
    cmp eax, IMGC_END
    jne .advanced
    lea rdi, [rbx + VA_IMGA]
    call imga_rewind
    test eax, eax
    jnz .gone
    lea rdi, [rbx + VA_IMGA]
    call imga_next
.advanced:
    test eax, eax
    jnz .gone
    call vw_anim_schedule
    mov edi, [rbx + VA_X]
    mov esi, [rbx + VA_Y]
    mov edx, [rbx + VA_W]
    mov ecx, [rbx + VA_H]
    call display_damage_rect
.pending:
    mov rax, [rbx + VA_DUE]
    cmp rax, r13
    jae .next
    mov r13, rax
.next:
    add rbx, VA_SIZE
    dec r12d
    jnz .anim
    mov rax, r13
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- players ---
; edi = notebook, esi = block id -> rax entry or 0
vw_player_find:
    lea rax, [vw_players]
    mov ecx, VW_PLAYERS
.p:
    cmp [rax + VP_NB], edi
    jne .n
    cmp [rax + VP_BLOCK], esi
    je .found
.n:
    add rax, VP_SIZE
    dec ecx
    jnz .p
    xor eax, eax
.found:
    ret

; nbv_play_embed(rdi = path, esi = length, rdx = fs object id) -> eax
; PLAYER_* and rdx the stream's duration in frames: an audio embed for the
; path is appended to the receiving notebook and its block's player is
; opened playing at once (the block is bound to it by its id).
nbv_play_embed:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, PST_SIZE + 8
    mov r15, rdx
    mov edx, OUT_EMBED_AUDIO
    call out_embed
    mov r12, rax                    ; embed line offset
    call out_flush
    mov edi, [out_nb]
    mov r13d, edi
    call nb_record
    lea r14, [rax + NB_DOC]
    mov rdi, r14
    call mdoc_sync
    mov rdi, r14
    mov rsi, r12
    call mdoc_block_of_offset
    mov rdi, r14
    mov esi, eax
    cmp esi, [r14 + MDOC_NBLOCKS]
    jae .no_block
    call mdoc_block
    mov ecx, [rax + MB_START]
    cmp rcx, r12
    jne .no_block
    mov ebx, [rax + MB_ID]
    ; a free player slot bound to (notebook, block)
    lea rax, [vw_players]
    mov ecx, VW_PLAYERS
.slot:
    cmp dword [rax + VP_NB], -1
    je .claim
    add rax, VP_SIZE
    dec ecx
    jnz .slot
    mov eax, PLAYER_E_BUSY
    xor edx, edx
    jmp .out
.claim:
    mov [rsp + PST_SIZE], rax
    mov [rax + VP_NB], r13d
    mov [rax + VP_BLOCK], ebx
    mov dword [rax + VP_LIVE], 0
    mov dword [rax + VP_GAIN], 0x3F800000
    mov dword [rax + VP_KIND], OUT_EMBED_AUDIO
    mov rdi, r15
    mov esi, PLAYER_F_PLAY
    mov rdx, rsp
    call player_open
    mov rcx, [rsp + PST_SIZE]
    mov [rcx + VP_ERROR], eax
    test eax, eax
    jnz .failed
    mov [rcx + VP_HANDLE], edx
    mov dword [rcx + VP_LIVE], 1
    mov rdx, [rsp + PST_DURATION]
    xor eax, eax
    jmp .out
.failed:
    xor edx, edx
    jmp .out
.no_block:
    mov eax, PLAYER_E_ARGS
    xor edx, edx
.out:
    add rsp, PST_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; nbv_autoplay(edi = notebook, rsi = document offset of an audio embed
; line): its player starts playing when it opens.
nbv_autoplay:
    mov [vw_autoplay_nb], edi
    mov [vw_autoplay_off], rsi
    ret

; edi x, esi y, rdx MB, rcx BLE, r8d w, r9d h: an audio player block
VPL_X     = 0
VPL_Y     = 4
VPL_W     = 8
VPL_H     = 12
VPL_MB    = 16
VPL_BLE   = 24
VPL_ST    = 32
VPL_PATH  = VPL_ST + PST_SIZE        ; PATHREC
VPL_BS    = VPL_PATH + PATHREC_SIZE
VPL_FRAME = VPL_BS + BS_SIZE
vw_paint_player:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, VPL_FRAME
    mov [rsp + VPL_X], edi
    mov [rsp + VPL_Y], esi
    mov [rsp + VPL_W], r8d
    mov [rsp + VPL_H], r9d
    mov [rsp + VPL_MB], rdx
    mov [rsp + VPL_BLE], rcx
    ; find or open the player of this block
    mov edi, [vw_nb]
    mov esi, [rdx + MB_ID]
    call vw_player_find
    test rax, rax
    jnz .have
    lea rax, [vw_players]
    mov ecx, VW_PLAYERS
.slot:
    cmp dword [rax + VP_NB], -1
    je .claim
    add rax, VP_SIZE
    dec ecx
    jnz .slot
    jmp .no_player
.claim:
    mov rbx, rax
    mov eax, [vw_nb]
    mov [rbx + VP_NB], eax
    mov rdx, [rsp + VPL_MB]
    mov eax, [rdx + MB_ID]
    mov [rbx + VP_BLOCK], eax
    mov dword [rbx + VP_LIVE], 0
    mov dword [rbx + VP_GAIN], 0x3F800000
    mov dword [rbx + VP_KIND], OUT_EMBED_AUDIO
    mov qword [rbx + VP_DUE], 0
    xor esi, esi
    mov eax, [vw_nb]
    cmp eax, [vw_autoplay_nb]
    jne .open
    mov eax, [rdx + MB_START]
    cmp rax, [vw_autoplay_off]
    jne .open
    mov esi, PLAYER_F_PLAY
    mov dword [vw_autoplay_nb], -1
.open:
    mov rcx, [rsp + VPL_BLE]
    mov rdi, [rcx + BLE_OBJECT]
    xor edx, edx
    call player_open
    mov [rbx + VP_ERROR], eax
    test eax, eax
    jnz .opened
    mov [rbx + VP_HANDLE], edx
    mov dword [rbx + VP_LIVE], 1
.opened:
    mov rax, rbx
.have:
    mov rbx, rax
    mov eax, [rsp + VPL_X]
    mov [rbx + VP_X], eax
    mov eax, [rsp + VPL_Y]
    mov [rbx + VP_Y], eax
    mov eax, [rsp + VPL_W]
    mov [rbx + VP_W], eax
    mov eax, [rsp + VPL_H]
    mov [rbx + VP_H], eax
    ; panel
    mov edi, [rsp + VPL_X]
    mov esi, [rsp + VPL_Y]
    mov edx, [rsp + VPL_W]
    mov ecx, [rsp + VPL_H]
    mov r8d, COL_PANEL
    call paint_rect
    cmp dword [rbx + VP_LIVE], 0
    je .failed
    mov edi, [rbx + VP_HANDLE]
    lea rsi, [rsp + VPL_ST]
    call player_status
    test eax, eax
    jnz .failed
    ; play / pause button
    mov edi, [rsp + VPL_X]
    add edi, 12
    mov esi, [rsp + VPL_Y]
    add esi, 12
    mov edx, 32
    mov ecx, 32
    mov r8d, COL_ACCENT
    call paint_rect
    cmp dword [rsp + VPL_ST + PST_STATE], PLAYER_PLAYING
    jne .triangle
    mov edi, [rsp + VPL_X]
    add edi, 22
    mov esi, [rsp + VPL_Y]
    add esi, 20
    mov edx, 4
    mov ecx, 16
    mov r8d, COL_BG
    call paint_rect
    mov edi, [rsp + VPL_X]
    add edi, 30
    mov esi, [rsp + VPL_Y]
    add esi, 20
    mov edx, 4
    mov ecx, 16
    mov r8d, COL_BG
    call paint_rect
    jmp .button_done
.triangle:
    lea rdi, [vw_tri]
    mov eax, [rsp + VPL_X]
    add eax, 22
    mov ecx, [rsp + VPL_Y]
    add ecx, 19
    mov edx, PSEG_MOVE
    call vw_seg
    mov eax, [rsp + VPL_X]
    add eax, 36
    mov ecx, [rsp + VPL_Y]
    add ecx, 28
    mov edx, PSEG_LINE
    call vw_seg
    mov eax, [rsp + VPL_X]
    add eax, 22
    mov ecx, [rsp + VPL_Y]
    add ecx, 37
    mov edx, PSEG_LINE
    call vw_seg
    mov edx, PSEG_CLOSE
    call vw_seg
    lea rax, [vw_tri]
    mov [rsp + VPL_PATH + PATHREC_SEGS], rax
    mov dword [rsp + VPL_PATH + PATHREC_COUNT], 4
    mov dword [rsp + VPL_BS + BS_KIND], BLEND_SRC_SOLID
    mov dword [rsp + VPL_BS + BS_COLOR], 0xFF101721
    lea rdi, [rsp + VPL_PATH]
    xor esi, esi
    mov edx, PATH_RULE_NONZERO
    lea rcx, [rsp + VPL_BS]
    call paint_fill
.button_done:
    ; waveform
    call vw_paint_wave
    ; seek bar with progress
    mov edi, [rsp + VPL_X]
    add edi, 56
    mov esi, [rsp + VPL_Y]
    add esi, 64
    mov edx, [rsp + VPL_W]
    sub edx, 56 + 16
    mov ecx, 4
    mov r8d, COL_BORDER
    call paint_rect
    mov rax, [rsp + VPL_ST + PST_DURATION]
    test rax, rax
    jz .time
    mov ecx, [rsp + VPL_W]
    sub ecx, 56 + 16
    mov rdx, [rsp + VPL_ST + PST_POSITION]
    imul rdx, rcx
    mov r8, rax
    mov rax, rdx
    xor edx, edx
    div r8
    cmp eax, ecx
    jbe .progress
    mov eax, ecx
.progress:
    mov edx, eax
    mov edi, [rsp + VPL_X]
    add edi, 56
    mov esi, [rsp + VPL_Y]
    add esi, 64
    mov ecx, 4
    mov r8d, COL_ACCENT
    test edx, edx
    jz .time
    call paint_rect
.time:
    ; "m:ss / m:ss"
    lea rdi, [vw_info_text]
    mov rax, [rsp + VPL_ST + PST_POSITION]
    mov ecx, [rsp + VPL_ST + PST_RATE]
    test ecx, ecx
    jz .rate0
    xor edx, edx
    div rcx
.rate0:
    call vw_clock
    mov dword [rdi], ' / '
    add rdi, 3
    mov rax, [rsp + VPL_ST + PST_DURATION]
    mov ecx, [rsp + VPL_ST + PST_RATE]
    test ecx, ecx
    jz .rate1
    xor edx, edx
    div rcx
.rate1:
    call vw_clock
    lea rdx, [vw_info_text]
    mov r8, rdi
    sub r8, rdx
    mov edi, [rsp + VPL_X]
    add edi, 56
    mov esi, [rsp + VPL_Y]
    add esi, 74
    mov ecx, COL_MUTED
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    ; volume bar
    mov edi, [rsp + VPL_X]
    add edi, [rsp + VPL_W]
    sub edi, 96
    mov esi, [rsp + VPL_Y]
    add esi, 80
    mov edx, 80
    mov ecx, 4
    mov r8d, COL_BORDER
    call paint_rect
    movss xmm0, [rbx + VP_GAIN]
    mulss xmm0, [f_eighty]
    cvttss2si edx, xmm0
    cmp edx, 80
    jbe .vol
    mov edx, 80
.vol:
    test edx, edx
    jz .controls
    mov edi, [rsp + VPL_X]
    add edi, [rsp + VPL_W]
    sub edi, 96
    mov esi, [rsp + VPL_Y]
    add esi, 80
    mov ecx, 4
    mov r8d, COL_ACCENT
    call paint_rect
.controls:
    ; semantic controls: play/pause, seek, volume
    mov rax, [rsp + VPL_MB]
    mov eax, [rax + MB_ID]
    mov [rsp + VPL_ST + PST_KIND], eax
    lea rdi, [s_play_pause]
    mov esi, [rsp + VPL_X]
    add esi, 12
    mov edx, [rsp + VPL_Y]
    add edx, 12
    mov ecx, 32
    mov r8d, 32
    mov r9d, ACCESS_OP_TOGGLE
    mov eax, CTL_PLAY
    call vw_player_ctl
    lea rdi, [s_seek]
    mov esi, [rsp + VPL_X]
    add esi, 56
    mov edx, [rsp + VPL_Y]
    add edx, 58
    mov ecx, [rsp + VPL_W]
    sub ecx, 56 + 16
    mov r8d, 14
    mov r9d, ACCESS_OP_SELECT
    mov eax, CTL_SEEK
    call vw_player_ctl
    lea rdi, [s_volume]
    mov esi, [rsp + VPL_X]
    add esi, [rsp + VPL_W]
    sub esi, 96
    mov edx, [rsp + VPL_Y]
    add edx, 74
    mov ecx, 80
    mov r8d, 16
    mov r9d, ACCESS_OP_SELECT
    mov eax, CTL_VOLUME
    call vw_player_ctl
    jmp .out
.failed:
.no_player:
    lea rdx, [s_player_failed]
    mov r8d, s_player_failed_end - s_player_failed
    mov edi, [rsp + VPL_X]
    add edi, 12
    mov esi, [rsp + VPL_Y]
    add esi, 12
    mov ecx, COL_ERROR
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
.out:
    add rsp, VPL_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi x, esi y, rdx MB, rcx BLE, r8d w, r9d h: a video player block - the
; picture letterboxed in the box above a control bar (play/pause, seek bar,
; time and dropped-frame count, volume).
VV_PIC_H  = VPL_ST + VS_SIZE
VV_DRAW   = VV_PIC_H + 8
VV_FRAME  = VV_DRAW + ID_SIZE
vw_paint_video:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, VV_FRAME
    mov [rsp + VPL_X], edi
    mov [rsp + VPL_Y], esi
    mov [rsp + VPL_W], r8d
    mov [rsp + VPL_H], r9d
    mov [rsp + VPL_MB], rdx
    mov [rsp + VPL_BLE], rcx
    lea eax, [r9 - VW_VIDEO_BAR_H]
    mov [rsp + VV_PIC_H], eax
    mov edi, [vw_nb]
    mov esi, [rdx + MB_ID]
    call vw_player_find
    test rax, rax
    jnz .have
    lea rax, [vw_players]
    mov ecx, VW_PLAYERS
.slot:
    cmp dword [rax + VP_NB], -1
    je .claim
    add rax, VP_SIZE
    dec ecx
    jnz .slot
    jmp .failed_busy
.claim:
    mov rbx, rax
    mov eax, [vw_nb]
    mov [rbx + VP_NB], eax
    mov rdx, [rsp + VPL_MB]
    mov eax, [rdx + MB_ID]
    mov [rbx + VP_BLOCK], eax
    mov dword [rbx + VP_LIVE], 0
    mov dword [rbx + VP_GAIN], 0x3F800000
    mov dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    mov qword [rbx + VP_DUE], 0
    xor esi, esi
    mov eax, [vw_nb]
    cmp eax, [vw_autoplay_nb]
    jne .open
    mov eax, [rdx + MB_START]
    cmp rax, [vw_autoplay_off]
    jne .open
    mov esi, VIDEO_F_PLAY
    mov dword [vw_autoplay_nb], -1
.open:
    mov rcx, [rsp + VPL_BLE]
    mov rdi, [rcx + BLE_OBJECT]
    xor edx, edx
    call video_open
    mov [rbx + VP_ERROR], eax
    test eax, eax
    jnz .opened
    mov [rbx + VP_HANDLE], edx
    mov dword [rbx + VP_LIVE], 1
.opened:
    mov rax, rbx
.have:
    mov rbx, rax
    mov eax, [rsp + VPL_X]
    mov [rbx + VP_X], eax
    mov eax, [rsp + VPL_Y]
    mov [rbx + VP_Y], eax
    mov eax, [rsp + VPL_W]
    mov [rbx + VP_W], eax
    mov eax, [rsp + VPL_H]
    mov [rbx + VP_H], eax
    ; picture area
    mov edi, [rsp + VPL_X]
    mov esi, [rsp + VPL_Y]
    mov edx, [rsp + VPL_W]
    mov ecx, [rsp + VV_PIC_H]
    mov r8d, 0xFF000000
    call paint_rect
    cmp dword [rbx + VP_LIVE], 0
    je .failed
    mov edi, [rbx + VP_HANDLE]
    lea rsi, [rsp + VPL_ST]
    call video_status
    test eax, eax
    jnz .failed
    cmp dword [rsp + VPL_ST + VS_STATE], PLAYER_FAILED
    je .failed_state
    mov edi, [rbx + VP_HANDLE]
    call video_frame
    test rax, rax
    jz .bar
    ; letterbox: scale = min(w / iw, pic_h / ih)
    lea rdi, [rsp + VV_DRAW]
    mov [rdi + ID_IMAGE], rax
    mov ecx, [rax + IMG_W]
    mov [rdi + ID_SRC_X1], ecx
    cvtsi2ss xmm2, ecx
    mov ecx, [rax + IMG_H]
    mov [rdi + ID_SRC_Y1], ecx
    cvtsi2ss xmm3, ecx
    mov dword [rdi + ID_SRC_X0], 0
    mov dword [rdi + ID_SRC_Y0], 0
    cvtsi2ss xmm0, dword [rsp + VPL_W]
    divss xmm0, xmm2
    cvtsi2ss xmm1, dword [rsp + VV_PIC_H]
    divss xmm1, xmm3
    minss xmm0, xmm1                ; scale
    movss [rdi + ID_XFORM + 0], xmm0
    movss [rdi + ID_XFORM + 12], xmm0
    xorps xmm4, xmm4
    movss [rdi + ID_XFORM + 4], xmm4
    movss [rdi + ID_XFORM + 8], xmm4
    mulss xmm2, xmm0                ; displayed width
    mulss xmm3, xmm0                ; displayed height
    cvtsi2ss xmm1, dword [rsp + VPL_W]
    subss xmm1, xmm2
    mulss xmm1, [f_half]
    cvtsi2ss xmm4, dword [rsp + VPL_X]
    addss xmm1, xmm4
    movss [rdi + ID_XFORM + 16], xmm1
    cvtsi2ss xmm1, dword [rsp + VV_PIC_H]
    subss xmm1, xmm3
    mulss xmm1, [f_half]
    cvtsi2ss xmm4, dword [rsp + VPL_Y]
    addss xmm1, xmm4
    movss [rdi + ID_XFORM + 20], xmm1
    mov dword [rdi + ID_FILTER], PAINT_FILTER_BILINEAR
    comiss xmm0, [f_one]
    jae .filter
    mov dword [rdi + ID_FILTER], PAINT_FILTER_AREA
.filter:
    mov dword [rdi + ID_OPACITY], 255
    call paint_image_ex
.bar:
    ; control bar
    mov edi, [rsp + VPL_X]
    mov esi, [rsp + VPL_Y]
    add esi, [rsp + VV_PIC_H]
    mov edx, [rsp + VPL_W]
    mov ecx, VW_VIDEO_BAR_H
    mov r8d, COL_PANEL
    call paint_rect
    mov ebp, [rsp + VPL_Y]
    add ebp, [rsp + VV_PIC_H]       ; bar top
    mov edi, [rsp + VPL_X]
    add edi, 12
    lea esi, [rbp + 8]
    mov edx, 32
    mov ecx, 32
    mov r8d, COL_ACCENT
    call paint_rect
    mov edi, [rsp + VPL_X]
    add edi, 22
    lea esi, [rbp + 16]
    mov edx, 12
    mov ecx, 16
    mov r8d, COL_BG
    cmp dword [rsp + VPL_ST + VS_STATE], PLAYER_PLAYING
    jne .play_mark
    mov edx, 4                      ; pause: two bars
    call paint_rect
    mov edi, [rsp + VPL_X]
    add edi, 30
    lea esi, [rbp + 16]
    mov edx, 4
    mov ecx, 16
    mov r8d, COL_BG
.play_mark:
    call paint_rect
    ; seek bar and progress
    mov edi, [rsp + VPL_X]
    add edi, 56
    lea esi, [rbp + 14]
    mov edx, [rsp + VPL_W]
    sub edx, 56 + 16
    mov ecx, 4
    mov r8d, COL_BORDER
    call paint_rect
    mov rax, [rsp + VPL_ST + VS_DURATION]
    test rax, rax
    jle .time
    mov ecx, [rsp + VPL_W]
    sub ecx, 56 + 16
    mov rdx, [rsp + VPL_ST + VS_POSITION]
    test rdx, rdx
    jle .time
    imul rdx, rcx
    mov r8, rax
    mov rax, rdx
    xor edx, edx
    div r8
    cmp eax, ecx
    jbe .progress
    mov eax, ecx
.progress:
    test eax, eax
    jz .time
    mov edx, eax
    mov edi, [rsp + VPL_X]
    add edi, 56
    lea esi, [rbp + 14]
    mov ecx, 4
    mov r8d, COL_ACCENT
    call paint_rect
.time:
    lea rdi, [vw_info_text]
    mov rax, [rsp + VPL_ST + VS_POSITION]
    mov rcx, [rsp + VPL_ST + VS_DURATION]
    test rcx, rcx
    jle .clock
    cmp rax, rcx
    jle .clock
    mov rax, rcx                    ; the clock runs past the last frame
.clock:
    call vw_ns_clock
    mov dword [rdi], ' / '
    add rdi, 3
    mov rax, [rsp + VPL_ST + VS_DURATION]
    call vw_ns_clock
    lea rsi, [s_dropped]
.dropped:
    lodsb
    test al, al
    jz .dropped_n
    stosb
    jmp .dropped
.dropped_n:
    mov eax, [rsp + VPL_ST + VS_DROPPED]
    call vw_decimal
    lea rdx, [vw_info_text]
    mov r8, rdi
    sub r8, rdx
    mov edi, [rsp + VPL_X]
    add edi, 56
    lea esi, [rbp + 24]
    mov ecx, COL_MUTED
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    ; volume
    mov edi, [rsp + VPL_X]
    add edi, [rsp + VPL_W]
    sub edi, 96
    lea esi, [rbp + 30]
    mov edx, 80
    mov ecx, 4
    mov r8d, COL_BORDER
    call paint_rect
    movss xmm0, [rbx + VP_GAIN]
    mulss xmm0, [f_eighty]
    cvttss2si edx, xmm0
    cmp edx, 80
    jbe .vol
    mov edx, 80
.vol:
    test edx, edx
    jz .controls
    mov edi, [rsp + VPL_X]
    add edi, [rsp + VPL_W]
    sub edi, 96
    lea esi, [rbp + 30]
    mov ecx, 4
    mov r8d, COL_ACCENT
    call paint_rect
.controls:
    lea rdi, [s_play_pause]
    mov esi, [rsp + VPL_X]
    add esi, 12
    lea edx, [rbp + 8]
    mov ecx, 32
    mov r8d, 32
    mov r9d, ACCESS_OP_TOGGLE
    mov eax, CTL_PLAY
    call vw_player_ctl
    lea rdi, [s_seek]
    mov esi, [rsp + VPL_X]
    add esi, 56
    lea edx, [rbp + 8]
    mov ecx, [rsp + VPL_W]
    sub ecx, 56 + 16
    mov r8d, 14
    mov r9d, ACCESS_OP_SELECT
    mov eax, CTL_SEEK
    call vw_player_ctl
    lea rdi, [s_volume]
    mov esi, [rsp + VPL_X]
    add esi, [rsp + VPL_W]
    sub esi, 96
    lea edx, [rbp + 24]
    mov ecx, 80
    mov r8d, 16
    mov r9d, ACCESS_OP_SELECT
    mov eax, CTL_VOLUME
    call vw_player_ctl
    jmp .out
.failed_state:
    mov eax, [rsp + VPL_ST + VS_ERROR]
    mov [rbx + VP_ERROR], eax
.failed:
    mov eax, [rbx + VP_ERROR]
    jmp .report
.failed_busy:
    mov eax, PLAYER_E_BUSY
.report:
    lea rdi, [vw_info_text]
    lea rsi, [s_video_failed]
.copy:
    mov cl, [rsi]
    test cl, cl
    jz .copied
    mov [rdi], cl
    inc rsi
    inc rdi
    jmp .copy
.copied:
    call vw_decimal
    mov byte [rdi], ')'
    inc rdi
    lea rdx, [vw_info_text]
    mov r8, rdi
    sub r8, rdx
    mov edi, [rsp + VPL_X]
    add edi, 12
    mov esi, [rsp + VPL_Y]
    add esi, 12
    mov ecx, COL_ERROR
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
.out:
    add rsp, VV_FRAME
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rax = nanoseconds (<= 0: 0) -> "m:ss" at rdi, rdi advanced
vw_ns_clock:
    test rax, rax
    jg .positive
    xor eax, eax
.positive:
    xor edx, edx
    mov rcx, 1000000000
    div rcx
    jmp vw_clock

; Register a player control: rdi label, esi x, edx y, ecx w, r8d h, r9d op,
; eax CTL kind; block id at [frame + VPL_ST + PST_KIND] (frame 8 above rsp).
vw_player_ctl:
    shl rax, 56
    mov r10, [rsp + 8 + VPL_MB]
    mov r10d, [r10 + MB_ID]
    or rax, r10
    push rax
    call ui_ctl_add
    add rsp, 8
    ret

; rdi = segment array cursor: eax x, ecx y, edx verb -> one PSEG appended,
; rdi advanced
vw_seg:
    mov [rdi + PSEG_VERB], edx
    cvtsi2ss xmm0, eax
    movss [rdi + PSEG_X1], xmm0
    cvtsi2ss xmm0, ecx
    movss [rdi + PSEG_Y1], xmm0
    add rdi, PSEG_SIZE
    ret

; Waveform of the player (frame of vw_paint_player 8 bytes above rsp, rbx =
; player entry): min/max envelope from the peak pyramid as one filled
; outline, the played part in the accent colour.
WV_LEFT = 56
WV_TOP  = 10
WV_H    = 44
vw_paint_wave:
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 16
    ; frame offsets from here: 8 (ret) + 40 (pushes) + 16 = 64
    mov r12d, [rsp + 64 + VPL_W]
    sub r12d, WV_LEFT + 16          ; columns
    jle .out
    mov rax, [rsp + 64 + VPL_ST + PST_DURATION]
    test rax, rax
    jnz .dur
    mov rax, [rsp + 64 + VPL_ST + PST_POSITION]
.dur:
    test rax, rax
    jz .out
    ; level: frames per column / 256, rounded down to a power of two
    xor edx, edx
    mov rcx, r12
    div rcx
    shr rax, 8
    xor r13d, r13d
.level:
    cmp rax, 1
    jbe .leveled
    shr rax, 1
    inc r13d
    jmp .level
.leveled:
    mov edi, [rbx + VP_HANDLE]
    mov esi, r13d
    lea rdx, [vw_peaks]
    mov ecx, VW_PEAKS
    call player_peaks
    test eax, eax
    jz .out
    mov r14d, eax                   ; pairs
    mov r15d, edx                   ; frames per pair
    ; build the outline: top edge left to right, bottom edge back
    lea rdi, [vw_wave]
    xor ebp, ebp                    ; column
.top:
    cmp ebp, r12d
    jae .bottom_start
    call .pair_of_column            ; rcx pair index or -1
    js .top_done
    movss xmm0, [vw_peaks + rcx*8 + 4]   ; max
    call .y_of
    mov eax, [rsp + 64 + VPL_X]
    add eax, WV_LEFT
    add eax, ebp
    mov edx, PSEG_LINE
    test ebp, ebp
    jnz .top_seg
    mov edx, PSEG_MOVE
.top_seg:
    call vw_seg
    inc ebp
    jmp .top
.top_done:
.bottom_start:
    mov [rsp], ebp                  ; columns drawn
    test ebp, ebp
    jz .out
.bottom:
    dec ebp
    js .closed
    call .pair_of_column
    movss xmm0, [vw_peaks + rcx*8]       ; min
    call .y_of
    mov eax, [rsp + 64 + VPL_X]
    add eax, WV_LEFT
    add eax, ebp
    mov edx, PSEG_LINE
    call vw_seg
    jmp .bottom
.closed:
    mov edx, PSEG_CLOSE
    call vw_seg
    lea rax, [vw_wave]
    mov [vw_wave_path + PATHREC_SEGS], rax
    sub rdi, rax
    shr rdi, 5
    mov [vw_wave_path + PATHREC_COUNT], edi
    ; played part: accent, clipped; the rest muted
    mov rax, [rsp + 64 + VPL_ST + PST_POSITION]
    mov ecx, r15d
    test ecx, ecx
    jz .split
    xor edx, edx
    div rcx                         ; pairs played
    ; columns played = pairs played * columns / pairs
    imul rax, r12
    xor edx, edx
    mov ecx, r14d
    div rcx
.split:
    mov [rsp + 4], eax
    mov edi, [rsp + 64 + VPL_X]
    add edi, WV_LEFT
    mov esi, [rsp + 64 + VPL_Y]
    add esi, WV_TOP
    lea edx, [rdi + rax]
    lea ecx, [rsi + WV_H]
    call vw_clip_canvas
    test eax, eax
    jz .played_done
    mov dword [vw_wave_bs + BS_KIND], BLEND_SRC_SOLID
    mov dword [vw_wave_bs + BS_COLOR], COL_ACCENT
    lea rdi, [vw_wave_path]
    xor esi, esi
    mov edx, PATH_RULE_NONZERO
    lea rcx, [vw_wave_bs]
    call paint_fill
.played_done:
    mov edi, [rsp + 64 + VPL_X]
    add edi, WV_LEFT
    add edi, [rsp + 4]
    mov esi, [rsp + 64 + VPL_Y]
    add esi, WV_TOP
    mov edx, [rsp + 64 + VPL_X]
    add edx, WV_LEFT
    add edx, r12d
    lea ecx, [rsi + WV_H]
    call vw_clip_canvas
    test eax, eax
    jz .rest_done
    mov dword [vw_wave_bs + BS_KIND], BLEND_SRC_SOLID
    mov dword [vw_wave_bs + BS_COLOR], COL_MUTED
    lea rdi, [vw_wave_path]
    xor esi, esi
    mov edx, PATH_RULE_NONZERO
    lea rcx, [vw_wave_bs]
    call paint_fill
.rest_done:
    ; back to the canvas clip
    mov edi, [vw_cx]
    mov esi, [vw_cy]
    mov edx, [vw_cx]
    add edx, [vw_cw]
    mov ecx, [vw_cy]
    add ecx, [vw_ch]
    call paint_clip_set
.out:
    add rsp, 16
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    ret
; ebp column -> rcx pair index (sign set when past the pairs)
.pair_of_column:
    ; pair = column * pairs_needed / columns, pairs_needed = duration /
    ; frames per pair
    mov rax, [rsp + 8 + 64 + VPL_ST + PST_DURATION]
    test rax, rax
    jnz .pc_dur
    mov rax, [rsp + 8 + 64 + VPL_ST + PST_POSITION]
.pc_dur:
    xor edx, edx
    mov ecx, r15d
    div rcx                         ; pairs over the whole stream
    inc rax
    mov ecx, ebp
    imul rax, rcx
    xor edx, edx
    mov ecx, r12d
    div rcx
    mov rcx, rax
    cmp ecx, r14d
    jb .pc_ok
    mov rcx, -1
    test rcx, rcx
    ret
.pc_ok:
    test ecx, ecx
    ret
; xmm0 = sample in [-1, 1] -> ecx screen y
.y_of:
    minss xmm0, [f_one]
    maxss xmm0, [f_minus_one]
    mulss xmm0, [f_half_wave]
    cvtss2si eax, xmm0
    mov ecx, [rsp + 8 + 64 + VPL_Y]
    add ecx, WV_TOP + WV_H / 2
    sub ecx, eax
    ret

; Clip to [edi, esi, edx, ecx] intersected with the canvas -> eax 1 when
; it is not empty (an empty clip must not be painted through).
vw_clip_canvas:
    cmp edi, [vw_cx]
    jge .x0
    mov edi, [vw_cx]
.x0:
    cmp esi, [vw_cy]
    jge .y0
    mov esi, [vw_cy]
.y0:
    mov eax, [vw_cx]
    add eax, [vw_cw]
    cmp edx, eax
    jle .x1
    mov edx, eax
.x1:
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp ecx, eax
    jle .y1
    mov ecx, eax
.y1:
    cmp edx, edi
    jg .w
    mov edx, edi
.w:
    cmp ecx, esi
    jg .h
    mov ecx, esi
.h:
    push rcx
    push rsi
    call paint_clip_set
    pop rsi
    pop rcx
    xor eax, eax
    cmp ecx, esi
    setg al                         ; 1 when the clip holds pixels
    ret

; Players of the shown notebook: drop players whose block is gone, damage
; the progress of playing ones.  -> rax deadline
vw_players_tick:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, VS_SIZE + 8
    mov r13, WAIT_FOREVER
    lea rbx, [vw_players]
    mov r12d, VW_PLAYERS
.p:
    cmp dword [rbx + VP_NB], -1
    je .next
    ; the block still exists?
    mov edi, [rbx + VP_NB]
    call nb_record
    lea r14, [rax + NB_DOC]
    xor ecx, ecx
.find:
    cmp ecx, [r14 + MDOC_NBLOCKS]
    jae .gone
    mov rdi, r14
    mov esi, ecx
    push rcx
    sub rsp, 8
    call mdoc_block
    add rsp, 8
    pop rcx
    mov edx, [rax + MB_ID]
    cmp edx, [rbx + VP_BLOCK]
    je .exists
    inc ecx
    jmp .find
.gone:
    cmp dword [rbx + VP_LIVE], 0
    je .free
    mov edi, [rbx + VP_HANDLE]
    cmp dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    je .close_video
    call player_close
    jmp .free
.close_video:
    call video_close
.free:
    mov dword [rbx + VP_NB], -1
    mov dword [rbx + VP_LIVE], 0
    jmp .next
.exists:
    cmp dword [rbx + VP_LIVE], 0
    je .next
    mov eax, [rbx + VP_NB]
    cmp eax, [vw_nb]
    jne .next
    cmp dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    je .video
    mov edi, [rbx + VP_HANDLE]
    mov rsi, rsp
    call player_status
    test eax, eax
    jnz .next
    cmp dword [rsp + PST_STATE], PLAYER_PLAYING
    jne .next
    jmp .visible
.video:
    ; A new frame repaints the picture only; the control bar follows the
    ; progress tick below.  Damaging the whole box on every ui_task pass
    ; re-rendered the scaled picture for every key echo and display
    ; completion (each completion wakes ui_task, so playback rendered
    ; back to back and starved the decoder of vCPUs).
    mov edi, [rbx + VP_HANDLE]
    call video_frame
    test edx, edx
    jz .video_state
    mov edi, [rbx + VP_X]
    mov esi, [rbx + VP_Y]
    mov edx, [rbx + VP_W]
    mov ecx, [rbx + VP_H]
    sub ecx, VW_VIDEO_BAR_H
    call .damage_visible
.video_state:
    mov edi, [rbx + VP_HANDLE]
    mov rsi, rsp
    call video_status
    test eax, eax
    jnz .next
    cmp dword [rsp + VS_STATE], PLAYER_PLAYING
    je .visible
    cmp dword [rsp + VS_STATE], VS_LOADING
    jne .next
.visible:
    ; The progress (an audio box: waveform and progress; a video box: its
    ; control bar) advances once per VW_TICK_NS, whatever woke this pass.
    call time_now_ns
    cmp rax, [rbx + VP_DUE]
    jb .tick
    add rax, VW_TICK_NS
    mov [rbx + VP_DUE], rax
    mov edi, [rbx + VP_X]
    mov esi, [rbx + VP_Y]
    mov edx, [rbx + VP_W]
    mov ecx, [rbx + VP_H]
    cmp dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    jne .progress
    lea esi, [rsi + rcx - VW_VIDEO_BAR_H]
    mov ecx, VW_VIDEO_BAR_H
.progress:
    call .damage_visible
.tick:
    mov rax, [rbx + VP_DUE]
    cmp rax, r13
    jae .next
    mov r13, rax
.next:
    add rbx, VP_SIZE
    dec r12d
    jnz .p
    mov rax, r13
    add rsp, VS_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; damage [edi, esi, edx, ecx] (x, y, w, h) of player rbx when it meets the
; canvas rows (stack: one return address)
.damage_visible:
    mov eax, esi
    add eax, ecx
    cmp eax, [vw_cy]
    jle .no_box
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp esi, eax
    jge .no_box
    sub rsp, 8
    call display_damage_rect
    add rsp, 8
.no_box:
    ret

; nbv_player_action(edi = CTL kind, esi = block id, edx = pointer x)
; -> eax 0 done, 1 no such player.  Both player kinds share the control
; geometry: the seek bar spans [x + 56, x + w - 16), the volume bar
; [x + w - 96, x + w - 16) (gain 0..1 across 80 px).
nbv_player_action:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, VS_SIZE + 8
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    call nb_current
    mov edi, eax
    mov esi, r13d
    call vw_player_find
    test rax, rax
    jz .none
    mov rbx, rax
    cmp dword [rbx + VP_LIVE], 0
    je .none
    cmp dword [rbx + VP_KIND], OUT_EMBED_VIDEO
    je .video
    mov edi, [rbx + VP_HANDLE]
    mov rsi, rsp
    call player_status
    test eax, eax
    jnz .none
    cmp r12d, CTL_PLAY
    je .toggle
    cmp r12d, CTL_SEEK
    je .seek
    call .volume_gain
    mov edi, [rbx + VP_HANDLE]
    call player_volume
    jmp .damage
.toggle:
    xor esi, esi
    cmp dword [rsp + PST_STATE], PLAYER_PLAYING
    jne .pause
    mov esi, 1
.pause:
    mov edi, [rbx + VP_HANDLE]
    call player_pause
    jmp .damage
.seek:
    mov rax, [rsp + PST_DURATION]
    test rax, rax
    jz .damage
    call .seek_fraction
    mov rsi, rax
    mov edi, [rbx + VP_HANDLE]
    call player_seek
    jmp .damage
.video:
    mov edi, [rbx + VP_HANDLE]
    mov rsi, rsp
    call video_status
    test eax, eax
    jnz .none
    cmp r12d, CTL_PLAY
    je .video_toggle
    cmp r12d, CTL_SEEK
    je .video_seek
    call .volume_gain
    mov edi, [rbx + VP_HANDLE]
    call video_volume
    jmp .damage
.video_toggle:
    xor esi, esi
    cmp dword [rsp + VS_STATE], PLAYER_PLAYING
    jne .video_pause
    mov esi, 1
.video_pause:
    mov edi, [rbx + VP_HANDLE]
    call video_pause
    jmp .damage
.video_seek:
    mov rax, [rsp + VS_DURATION]
    test rax, rax
    jle .damage
    call .seek_fraction
    mov rsi, rax
    mov edi, [rbx + VP_HANDLE]
    call video_seek
.damage:
    mov edi, [rbx + VP_X]
    mov esi, [rbx + VP_Y]
    mov edx, [rbx + VP_W]
    mov ecx, [rbx + VP_H]
    call display_damage_rect
    xor eax, eax
    jmp .out
.none:
    mov eax, 1
.out:
    add rsp, VS_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; -> xmm0 gain from the pointer x on the volume bar (stored in VP_GAIN)
.volume_gain:
    mov eax, r14d
    sub eax, [rbx + VP_X]
    sub eax, [rbx + VP_W]
    add eax, 96
    jns .v_lo
    xor eax, eax
.v_lo:
    cmp eax, 80
    jbe .v_hi
    mov eax, 80
.v_hi:
    cvtsi2ss xmm0, eax
    divss xmm0, [f_eighty]
    movss [rbx + VP_GAIN], xmm0
    ret
; rax = duration -> rax duration * (pointer offset on the seek bar) / bar
.seek_fraction:
    mov ecx, r14d
    sub ecx, [rbx + VP_X]
    sub ecx, 56
    jns .s_lo
    xor ecx, ecx
.s_lo:
    mov r8d, [rbx + VP_W]
    sub r8d, 56 + 16
    jg .s_bar
    xor eax, eax
    ret
.s_bar:
    cmp ecx, r8d
    jbe .s_hi
    mov ecx, r8d
.s_hi:
    imul rax, rcx
    xor edx, edx
    div r8
    ret

; nbv_link(edi = block id, esi = span index) -> rax destination bytes
; (copied into a view buffer), edx length, ecx BLK_*; rax 0 when the block
; or span is gone.
nbv_link:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r13d, edi
    mov r14d, esi
    vw_current
    call vw_geometry
    xor ecx, ecx
.find:
    cmp ecx, [r12 + MDOC_NBLOCKS]
    jae .none
    mov [rsp], ecx
    mov rdi, r12
    mov esi, ecx
    call mdoc_block
    cmp [rax + MB_ID], r13d
    je .found
    mov ecx, [rsp]
    inc ecx
    jmp .find
.found:
    mov rdi, r12
    mov esi, [rsp]
    mov edx, [vw_nb]
    mov ecx, [vw_colw]
    mov r8d, NBL_RENDERED
    call nbl_block
    test rax, rax
    jz .none
    cmp r14d, [rax + BL_NLINKS]
    jae .none
    mov ecx, [rax + BL_LINKS]
    add rcx, rax
    mov edx, r14d
    shl rdx, 5
    add rcx, rdx
    mov esi, [rcx + BLK_DEST]
    add rsi, rax
    mov edx, [rcx + BLK_LEN]
    mov r8d, [rcx + BLK_KIND]
    cmp edx, VW_LINK_MAX
    jbe .copy
    mov edx, VW_LINK_MAX
.copy:
    lea rdi, [vw_link_text]
    mov ecx, edx
    rep movsb
    mov byte [rdi], 0
    lea rax, [vw_link_text]
    mov ecx, r8d
    jmp .out
.none:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- editor ------
; The editor canvas shows one MDOC in source mode.  The editor walks
; segments (nbl_segment) in pieces (nbl_pieces / nbl_piece, at most 2 x
; NBL_SRC_CHUNK bytes each): an editor position is a packed u64, segment
; in the high half and piece in the low half, ordered like the bytes.  Each
; piece is its own cached layout keyed by (block id, revision, piece,
; width), and every walk starts at the top piece (or at the caret when
; revealing it), so only pieces on screen are ever laid out - a 32 MiB
; single-line block costs a few 4 KiB layouts, not its whole length.  No
; height of an unlaid piece is ever needed: the scroll position is the top
; piece plus the pixels of it above the canvas.
;
; nbv_editor_open(rdi = MDOC, esi = cache tag)
nbv_editor_open:
    mov [ve_doc], rdi
    mov [ve_tag], esi
    mov qword [ve_top], 0
    mov dword [ve_top_px], 0
    mov qword [ve_caret], 0
    mov qword [ve_anchor], -1
    mov byte [ve_active], 1
    jmp display_damage_all

nbv_editor_close:
    mov byte [ve_active], 0
    mov dword [vw_shown_nb], -1     ; the notebook canvas repaints whole
    jmp display_damage_all

; nbv_editor_set(rdi = caret, rsi = anchor or -1): move the caret, keep it
; in view, repaint the canvas.
nbv_editor_set:
    push rbx
    mov [ve_caret], rdi
    mov [ve_anchor], rsi
    mov rdi, [ve_doc]
    call mdoc_sync
    call vw_geometry
    call ve_reveal
    call vw_damage_canvas
    pop rbx
    ret

; rdi = offset -> rax editor position (segment << 32 | piece)
ve_segment_of:
    push rbx
    push r12
    push r13
    sub rsp, 32
    mov rbx, rdi
    mov rdi, [ve_doc]
    mov rsi, rbx
    call mdoc_block_of_offset
    mov r12d, eax
    mov rdi, [ve_doc]
    cmp r12d, [rdi + MDOC_NBLOCKS]
    jae .piece
    mov esi, r12d
    call mdoc_block
    mov ecx, [rax + MB_END]
    cmp rbx, rcx
    jb .piece
    ; at its end: the next segment's first line - unless the block's last
    ; line has no line feed (the document's end), where the caret stays on it
    mov rdx, [rax + MB_UNIT]
    mov ecx, [rdx + MBU_LEN]
    test ecx, ecx
    jz .next
    mov rdx, [rdx + MBU_SRC]
    cmp byte [rdx + rcx - 1], 10
    jne .piece
.next:
    inc r12d
.piece:
    ; piece floor((offset - segment start) / C), or the next one when its
    ; boundary is already at or below the offset
    mov rdi, [ve_doc]
    mov esi, r12d
    lea rdx, [rsp]
    call nbl_segment
    mov rdi, [ve_doc]
    mov esi, r12d
    call nbl_pieces
    mov r13d, eax
    mov rax, rbx
    sub rax, [rsp]
    jae .floor
    xor eax, eax
.floor:
    shr rax, NBL_SRC_SHIFT
    lea ecx, [r13 - 1]
    cmp rax, rcx
    jb .check_next
    mov eax, ecx                    ; the last piece
    jmp .out
.check_next:
    mov [rsp + 16], eax
    lea edx, [rax + 1]
    mov rdi, [ve_doc]
    mov esi, r12d
    lea rcx, [rsp]
    call nbl_piece
    mov ecx, [rsp + 16]
    test eax, eax
    jnz .floor_piece
    cmp rbx, [rsp]
    jb .floor_piece
    inc ecx
.floor_piece:
    mov eax, ecx
.out:
    shl r12, 32
    or rax, r12
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

; rdi = editor position -> rax the next one, -1 after the last
ve_next:
    push rbx
    mov rbx, rdi
    mov rsi, rdi
    shr rsi, 32
    mov rdi, [ve_doc]
    call nbl_pieces
    lea ecx, [rbx + 1]
    cmp ecx, eax
    jae .segment
    lea rax, [rbx + 1]
    jmp .out
.segment:
    mov rax, rbx
    shr rax, 32
    mov rdi, [ve_doc]
    cmp eax, [rdi + MDOC_NBLOCKS]
    jae .end
    inc rax
    shl rax, 32
    jmp .out
.end:
    mov rax, -1
.out:
    pop rbx
    ret

; rdi = editor position -> rax the previous one, -1 before the first
ve_prev:
    test edi, edi
    jz .segment
    lea rax, [rdi - 1]
    ret
.segment:
    mov rax, rdi
    shr rax, 32
    jz .start
    push rbx
    lea rbx, [rax - 1]
    mov rdi, [ve_doc]
    mov esi, ebx
    call nbl_pieces
    dec eax
    shl rbx, 32
    or rax, rbx
    pop rbx
    ret
.start:
    mov rax, -1
    ret

; rsi = editor position, rdx = out {u64 start, u64 end} -> eax 0 / 1
ve_piece_range:
    mov rcx, rdx
    mov edx, esi
    shr rsi, 32
    mov rdi, [ve_doc]
    jmp nbl_piece

; rsi = editor position -> rax BL or 0
ve_layout:
    mov r9d, esi                    ; piece
    shr rsi, 32                     ; segment
    mov rdi, [ve_doc]
    mov edx, [ve_tag]
    mov ecx, [vw_colw]
    mov r8d, NBL_SOURCE
    jmp nbl_block

; rax = BL, esi = byte offset in its segment -> rax the TEXT item whose
; chunk holds it (the last one starting at or before it), 0 when none
ve_item_of_offset:
    mov ecx, [rax + BL_NITEMS]
    mov edx, [rax + BL_ITEMS]
    add rdx, rax
    xor r8d, r8d
.item:
    test ecx, ecx
    jz .done
    cmp dword [rdx + BLI_KIND], BLI_TEXT
    jne .next
    cmp [rdx + BLI_AUX], esi
    ja .done
    mov r8, rdx
.next:
    add rdx, BLI_SIZE
    dec ecx
    jmp .item
.done:
    mov rax, r8
    ret

; rax = BL, esi = y within its segment -> rax the TEXT item covering y (the
; first when above, the last when below), 0 when none
ve_item_of_y:
    mov ecx, [rax + BL_NITEMS]
    mov edx, [rax + BL_ITEMS]
    add rdx, rax
    xor r8d, r8d
.item:
    test ecx, ecx
    jz .done
    cmp dword [rdx + BLI_KIND], BLI_TEXT
    jne .next
    test r8, r8
    jz .take                        ; the first chunk answers y above it
    cmp [rdx + BLI_Y], esi
    jg .done
.take:
    mov r8, rdx
.next:
    add rdx, BLI_SIZE
    dec ecx
    jmp .item
.done:
    mov rax, r8
    ret

; rdi = offset -> rax editor position, edx caret x (px), ecx line top (px
; within the piece), r8d line height, r9 LAYOUT; rax -1 on failure
ve_caret_of:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov r12, rdi
    call ve_segment_of
    mov r13, rax
    mov rsi, r13
    lea rdx, [rsp]
    call ve_piece_range
    test eax, eax
    jnz .fail
    mov rsi, r13
    call ve_layout
    test rax, rax
    jz .fail
    mov rbx, rax
    mov esi, r12d
    sub esi, [rsp]                  ; offset in the segment
    mov [rsp + 16], esi
    call ve_item_of_offset
    test rax, rax
    jz .fail
    mov r14, rax                    ; item
    mov edi, [r14 + BLI_DATA]
    add rdi, rbx                    ; LAYOUT
    mov r9, rdi
    push r9
    sub rsp, 8
    mov esi, [rsp + 16 + 16]
    sub esi, [r14 + BLI_AUX]
    mov edx, PARA_DOWNSTREAM
    call para_caret
    add rsp, 8
    pop r9
    sar eax, 6
    add eax, [r14 + BLI_X]
    mov r8d, eax                    ; x
    mov eax, [r9 + PARA_LAYOUT_LINES]
    add rax, r9
    imul rcx, rdx, PARA_LINE_BYTES
    add rax, rcx
    mov ecx, [rax + PARA_LINE_TOP]
    sar ecx, 6
    add ecx, [r14 + BLI_Y]
    mov edx, [rax + PARA_LINE_HEIGHT]
    add edx, 63
    sar edx, 6
    mov rax, r13
    xchg edx, r8d                   ; edx = x, r8d = height
    jmp .out
.fail:
    mov rax, -1
.out:
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rsi = editor position, edx = x (column-relative px), ecx = y (piece px)
; -> rax document offset of the hit, -1 when the piece has no layout
ve_hit_segment:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov rbx, rsi
    mov r12d, edx
    mov r13d, ecx
    lea rdx, [rsp]
    call ve_piece_range
    test eax, eax
    jnz .fail
    mov rsi, rbx
    call ve_layout
    test rax, rax
    jz .fail
    mov r14, rax
    mov esi, r13d
    call ve_item_of_y
    test rax, rax
    jz .fail
    mov rbx, rax                    ; item
    mov edi, [rbx + BLI_DATA]
    add rdi, r14
    mov esi, r12d
    sub esi, [rbx + BLI_X]
    shl esi, 6
    mov edx, r13d
    sub edx, [rbx + BLI_Y]
    jns .y
    xor edx, edx
.y:
    shl edx, 6
    call para_hit
    mov eax, eax
    mov ecx, [rbx + BLI_AUX]
    add rax, rcx
    add rax, [rsp]
    jmp .out
.fail:
    mov rax, -1
.out:
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rsi = editor position -> eax height px (0 when the layout failed)
ve_height:
    sub rsp, 8
    call ve_layout
    test rax, rax
    jz .zero
    mov eax, [rax + BL_HEIGHT]
    add rsp, 8
    ret
.zero:
    xor eax, eax
    add rsp, 8
    ret

; Keep the caret line inside the canvas.  Below the canvas, the pieces
; are walked back from the caret only until they fill the canvas, so a
; distant caret never lays out the pieces between.
ve_reveal:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rdi, [ve_caret]
    call ve_caret_of
    cmp rax, -1
    je .out
    mov r12, rax                    ; caret piece
    mov r13d, ecx                   ; line top in it
    mov r14d, r8d                   ; line height
    ; above the top: the caret line becomes the top
    cmp r12, [ve_top]
    jb .to_top
    ja .below
    cmp r13d, [ve_top_px]
    jae .below
.to_top:
    mov [ve_top], r12
    mov [ve_top_px], r13d
    jmp .out
.below:
    ; ebx = pixels from the top of piece rbx... to the caret bottom
    lea ebx, [r13 + r14]
    mov [rsp], r12
.back:
    mov rax, [rsp]
    cmp rax, [ve_top]
    je .from_top
    cmp ebx, [vw_ch]
    jg .set
    mov rdi, rax
    call ve_prev
    mov [rsp], rax
    mov rsi, rax
    call ve_height
    add ebx, eax
    jmp .back
.set:
    ; the caret bottom lands on the canvas bottom
    mov rax, [rsp]
    mov [ve_top], rax
    sub ebx, [vw_ch]
    mov [ve_top_px], ebx
    jmp .out
.from_top:
    sub ebx, [ve_top_px]
    sub ebx, [vw_ch]
    jle .out
.advance:
    mov rsi, [ve_top]
    call ve_height
    sub eax, [ve_top_px]            ; rest of the top piece
    cmp ebx, eax
    jb .within
    cmp [ve_top], r12
    jae .within
    sub ebx, eax
    mov rdi, [ve_top]
    call ve_next
    mov [ve_top], rax
    mov dword [ve_top_px], 0
    jmp .advance
.within:
    add [ve_top_px], ebx
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; nbv_editor_scroll(edi = signed pixels)
nbv_editor_scroll:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    call vw_geometry
    test ebx, ebx
    js .up
.down:
    test ebx, ebx
    jz .done
    mov rsi, [ve_top]
    call ve_height
    sub eax, [ve_top_px]
    cmp ebx, eax
    jb .within
    mov r12d, eax
    mov rdi, [ve_top]
    call ve_next
    cmp rax, -1
    je .done                        ; the last piece
    sub ebx, r12d
    mov [ve_top], rax
    mov dword [ve_top_px], 0
    jmp .down
.within:
    add [ve_top_px], ebx
    jmp .done
.up:
    neg ebx
.up_loop:
    cmp ebx, [ve_top_px]
    jbe .up_within
    sub ebx, [ve_top_px]
    mov rdi, [ve_top]
    call ve_prev
    cmp rax, -1
    je .at_top
    mov [ve_top], rax
    mov rsi, rax
    call ve_height
    mov [ve_top_px], eax
    jmp .up_loop
.at_top:
    mov dword [ve_top_px], 0
    jmp .done
.up_within:
    sub [ve_top_px], ebx
.done:
    call vw_damage_canvas
    add rsp, 8
    pop r12
    pop rbx
    ret

; nbv_editor_hit(edi = x, esi = y screen) -> rax document offset
nbv_editor_hit:
    push rbx
    push r12
    push r13
    mov r13d, edi
    mov r12d, esi
    mov rdi, [ve_doc]
    call mdoc_sync
    call vw_geometry
    sub r12d, [vw_cy]
    add r12d, [ve_top_px]
    mov rbx, [ve_top]
.seg:
    mov rsi, rbx
    call ve_height
    test eax, eax
    jz .end
    cmp r12d, eax
    jl .found
    sub r12d, eax
    mov rdi, rbx
    call ve_next
    cmp rax, -1
    je .end
    mov rbx, rax
    jmp .seg
.found:
    mov rsi, rbx
    mov edx, r13d
    sub edx, [vw_colx]
    mov ecx, r12d
    call ve_hit_segment
    cmp rax, -1
    jne .out
.end:
    mov rdi, [ve_doc]
    call mdoc_bytes
.out:
    pop r13
    pop r12
    pop rbx
    ret

; nbv_editor_vmove(rdi = offset, esi = -1 up / 1 down) -> rax new offset:
; the caret's x on the line above or below (crossing segments).
nbv_editor_vmove:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov rdi, [ve_doc]
    call mdoc_sync                  ; edits queued in this batch reindex first
    call vw_geometry
    mov rdi, r12
    call ve_caret_of
    cmp rax, -1
    je .same
    mov rbx, rax                    ; piece
    mov r14d, edx                   ; x
    test r13d, r13d
    js .up
    lea r15d, [rcx + r8]            ; the next line's top
    mov rsi, rbx
    call ve_height
    cmp r15d, eax
    jl .hit
    mov rdi, rbx
    call ve_next
    cmp rax, -1
    je .same
    mov rbx, rax
    xor r15d, r15d
    jmp .hit
.up:
    lea r15d, [rcx - 1]
    test r15d, r15d
    jns .hit
    mov rdi, rbx
    call ve_prev
    cmp rax, -1
    je .same
    mov rbx, rax
    mov rsi, rbx
    call ve_height
    lea r15d, [rax - 1]             ; the last line of the previous piece
.hit:
    mov rsi, rbx
    mov edx, r14d
    mov ecx, r15d
    call ve_hit_segment
    cmp rax, -1
    jne .out
.same:
    mov rax, r12
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; nbv_editor_paint(): segments from the top, selection, caret.
nbv_editor_paint:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 56
    call vw_geometry
    mov edi, [vw_cx]
    mov esi, [vw_cy]
    mov edx, [vw_cx]
    add edx, [vw_cw]
    mov ecx, [vw_cy]
    add ecx, [vw_ch]
    call paint_clip_set
    mov rdi, [ve_doc]
    call mdoc_sync
    ; selection range
    mov rax, [ve_anchor]
    mov rcx, [ve_caret]
    cmp rax, -1
    jne .sel
    mov rax, rcx
.sel:
    cmp rax, rcx
    jbe .ordered
    xchg rax, rcx
.ordered:
    mov [rsp + 24], rax             ; selection start
    mov [rsp + 32], rcx             ; selection end
    mov rbx, [ve_top]
    mov r12d, [vw_cy]
    sub r12d, [ve_top_px]           ; screen y of the piece
.seg:
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp r12d, eax
    jge .caret
    cmp rbx, -1
    je .caret
    mov rsi, rbx
    lea rdx, [rsp]
    call ve_piece_range
    test eax, eax
    jnz .caret
    mov rsi, rbx
    call ve_layout
    test rax, rax
    jz .caret
    mov r13, rax
    mov dword [rsp + 48], 0         ; item index
.item:
    mov ecx, [rsp + 48]
    cmp ecx, [r13 + BL_NITEMS]
    jae .seg_next
    inc dword [rsp + 48]
    mov eax, [r13 + BL_ITEMS]
    add rax, r13
    shl rcx, 5
    add rax, rcx
    cmp dword [rax + BLI_KIND], BLI_TEXT
    jne .item
    mov [rsp + 40], rax             ; item
    mov r14d, [rax + BLI_DATA]
    add r14, r13                    ; LAYOUT
    ; selection boxes
    xor r15d, r15d
.sel_line:
    cmp r15d, [r14 + PARA_LAYOUT_NLINES]
    jae .text
    mov eax, [r14 + PARA_LAYOUT_LINES]
    add rax, r14
    imul rcx, r15, PARA_LINE_BYTES
    lea rbp, [rax + rcx]            ; line
    mov eax, [r14 + PARA_LAYOUT_BOXES]
    add rax, r14
    mov ecx, [rbp + PARA_LINE_BOX]
    imul rcx, rcx, PARA_BOX_BYTES
    add rax, rcx
    mov ecx, [rbp + PARA_LINE_NBOXES]
.box:
    test ecx, ecx
    jz .sel_next
    mov rdx, [rsp + 40]
    mov edx, [rdx + BLI_AUX]
    add rdx, [rsp]
    mov r8d, [rax + PARA_BOX_START]
    add r8, rdx
    cmp r8, [rsp + 24]
    jb .box_next
    mov r8d, [rax + PARA_BOX_END]
    add r8, rdx
    cmp r8, [rsp + 32]
    ja .box_next
    push rax
    push rcx
    mov rdx, [rsp + 16 + 40]
    mov edi, [rax + PARA_BOX_X0]
    sar edi, 6
    add edi, [vw_colx]
    add edi, [rdx + BLI_X]
    mov esi, [rbp + PARA_LINE_TOP]
    sar esi, 6
    add esi, r12d
    add esi, [rdx + BLI_Y]
    mov edx, [rax + PARA_BOX_X1]
    sar edx, 6
    mov r8d, [rax + PARA_BOX_X0]
    sar r8d, 6
    sub edx, r8d
    mov ecx, [rbp + PARA_LINE_HEIGHT]
    sar ecx, 6
    mov r8d, COL_SELECTION
    call paint_blend
    pop rcx
    pop rax
.box_next:
    add rax, PARA_BOX_BYTES
    dec ecx
    jmp .box
.sel_next:
    inc r15d
    jmp .sel_line
.text:
    xor r15d, r15d
.line:
    cmp r15d, [r14 + PARA_LAYOUT_NLINES]
    jae .item
    call text_face_table
    mov r8, rax
    mov rdx, [rsp + 40]
    mov ecx, r12d
    add ecx, [rdx + BLI_Y]
    mov edx, [rdx + BLI_X]
    add edx, [vw_colx]
    mov rdi, r14
    mov esi, r15d
    call paint_glyph_run
    inc r15d
    jmp .line
.seg_next:
    add r12d, [r13 + BL_HEIGHT]
    mov rdi, rbx
    call ve_next
    mov rbx, rax
    jmp .seg
.caret:
    mov rdi, [ve_caret]
    call ve_caret_of
    cmp rax, -1
    je .out
    mov [rsp + 8], edx              ; x
    mov [rsp + 12], ecx             ; line top
    mov [rsp + 16], r8d             ; height
    mov r13, rax
    cmp r13, [ve_top]
    jb .out
    ; screen y of the caret piece, walking only the visible pieces
    mov rbx, [ve_top]
    mov r12d, [vw_cy]
    sub r12d, [ve_top_px]
.caret_seg:
    cmp rbx, r13
    jae .caret_paint
    mov eax, [vw_cy]
    add eax, [vw_ch]
    cmp r12d, eax
    jge .out                        ; below the canvas
    mov rsi, rbx
    call ve_height
    add r12d, eax
    mov rdi, rbx
    call ve_next
    cmp rax, -1
    je .out
    mov rbx, rax
    jmp .caret_seg
.caret_paint:
    mov edi, [vw_colx]
    add edi, [rsp + 8]
    mov esi, r12d
    add esi, [rsp + 12]
    mov edx, 2
    mov ecx, [rsp + 16]
    mov r8d, COL_ACCENT
    call paint_rect
.out:
    call paint_clip_clear
    add rsp, 56
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 16
f_one:          dd 1.0
f_minus_one:    dd -1.0
f_half_wave:    dd 22.0             ; WV_H / 2
f_eighty:       dd 80.0
f_half:         dd 0.5
s_done:         db "done", 0
s_running:      db "running", 0
s_failed:       db "failed "
s_failed_end:
s_loading:      db "Loading image", 0
s_unavailable:  db "Image unavailable (decode failed)", 0
s_missing:      db "Missing document", 0
s_svg_failed:   db "SVG drawing unavailable (not a supported SVG document)", 0
s_video_failed: db "Video unavailable: no playable AV1 stream (status ", 0
s_dropped:      db "  dropped ", 0
s_player_failed: db "Audio unavailable: the file could not be opened for playback"
s_player_failed_end:
s_play_pause:   db "Play/Pause", 0
s_seek:         db "Seek", 0
s_volume:       db "Volume", 0

VW_LINK_MAX     = 1024

section '.bss' writeable align 16
vw_players:     rb VW_PLAYERS * VP_SIZE
align 16
vw_anims:       rb VW_ANIMS * VA_SIZE
vw_peaks:       rq VW_PEAKS
vw_wave:        rb (2 * 4096 + 4) * PSEG_SIZE
vw_wave_path:   rb PATHREC_SIZE
vw_wave_bs:     rb BS_SIZE
vw_tri:         rb 4 * PSEG_SIZE
vw_prompt_text: rb VW_PROMPT_MAX
vw_prompt_lay:  rq 1                ; LAYOUT in vw_prompt_para, 0 = none
vw_prompt_para: rb NBP_SIZE
vw_link_text:   rb VW_LINK_MAX + 1
vw_info_text:   rb 512
vw_badge_text:  rb 32
vw_scroll:      rq 1
vw_autoplay_off: rq 1
ve_doc:         rq 1
ve_caret:       rq 1
ve_anchor:      rq 1
vw_cx:          rd 1
vw_cy:          rd 1
vw_cw:          rd 1
vw_ch:          rd 1
vw_colx:        rd 1
vw_colw:        rd 1
vw_nb:          rd 1
vw_shown_nb:    rd 1
vw_shown_w:     rd 1
vw_shown_h:     rd 1
vw_prompt_h:    rd 1
vw_caret_x:     rd 1
vw_caret_y:     rd 1
vw_caret_h:     rd 1
vw_pending:     rd 1
vw_autoplay_nb: rd 1
ve_tag:         rd 1
ve_top:         rq 1                ; editor position of the top piece
ve_top_px:      rd 1
ve_active:      rb 1

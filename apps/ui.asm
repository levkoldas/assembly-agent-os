; ui.asm - workspace chrome, presentation and pointer input.
;
; The screen is a 40 px top bar (title, the notebook strip 0-9 with the
; shown notebook highlighted, and the "Commands" button - or Save, Undo and
; Close while the editor owns the canvas), the notebook canvas
; (apps/notebook_view.asm) and a 28 px status bar of key hints.  The
; command palette is an overlay panel centred at the top (painted by the
; shell, apps/command_palette.inc).
;
; This module stores no pixels and performs no device requests: every frame
; it rebuilds the ordered paint list (runtime/render.asm) for the display's
; render request and renders only the damaged tiles.  While it paints, each
; visible interactive element is collected as a semantic control
; (ui_ctl_add); after the frame the collection replaces the workspace's
; control records (access_shell_sync), so pointer hit testing, keyboard
; activation and the `access` listing always describe what is on screen.
; Labels of the controls live in two alternating pools: a record keeps
; borrowing the pool of the frame that registered it until the next sync
; moves it to the newer pool.  ui_frame_seq (u64, ui_task-owned) counts
; those syncs: a reader that saw it change knows the records describe a
; frame rendered after it looked.
;
; Pointer input: ui_poll maps the pointer, moves the hardware cursor,
; activates the control under a left press (ui_take_action) and records the
; press position for the canvas owner (ui_take_click); wheel detents
; accumulate for ui_take_wheel.
;
; Ownership: ui_task only.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'apps/access.inc'
include 'lib/input/pointer_map.inc'
include 'runtime/display.inc'
include 'apps/notebook.inc'

extrn access_shell_activate_at
extrn access_shell_sync
extrn display_width
extrn display_height
extrn display_present
extrn display_render_done
extrn display_resize_workspace
extrn display_resize_workspace_status
extrn display_resize_workspace_cancel
extrn display_damage_rect
extrn display_damage_all
extrn display_cursor_move
extrn time_now_ns
extrn render_begin
extrn paint_rect
extrn paint_blend
extrn paint_utf8_label
extrn render_prepare
extrn render_graph
extrn render_finish
extrn exec_run
extrn render_execute
extrn input_pointer_snapshot
extrn pointer_map_abs
extrn pointer_map_rel
extrn nb_current
extrn nbv_paint
extrn nbv_editor_paint
extrn palette_paint

public ui_init
public ui_present
public ui_poll
public ui_pointer_sample
public ui_pointer_position
public ui_take_action
public ui_take_click
public ui_take_wheel
public ui_resize_workspace
public ui_editor_set
public ui_palette_set
public ui_ctl_add
public ui_ctl_label
public ui_ctl_clip
public ui_active
public ui_frame_seq

UI_TITLE_X      = 12
UI_STRIP_X      = 156
UI_DIGIT_W      = 26
UI_BUTTON_Y     = 8
UI_BUTTON_H     = 24
UI_COMMAND_W    = 160
UI_EDITOR_W     = 60                ; 3 buttons end clear of the digit strip at 640 px
UI_EDITOR_STEP  = 64
UI_EDITOR_BUTTONS = 3
UI_CTL_MAX      = ACCESS_SHELL_CAP
UI_LABEL_POOL   = 16384

; control spec (frame collection) = access.inc AS_* record

section '.text' executable
ui_init:
    sub rsp, 8
    mov eax, [display_width]
    shr eax, 1
    mov [ui_ptr_x], eax
    mov eax, [display_height]
    shr eax, 1
    mov [ui_ptr_y], eax
    mov byte [ui_active], 1
    call display_damage_all
    xor eax, eax
    add rsp, 8
    ret

; ui_editor_set(edi = 1 while the editor owns the canvas, 0 after)
ui_editor_set:
    cmp dil, [ui_editor_active]
    je .done
    mov [ui_editor_active], dil
    jmp display_damage_all
.done:
    ret

; ui_palette_set(edi = 1 open / 0 closed): the overlay's area repaints.
ui_palette_set:
    mov [ui_palette_active], dil
    jmp display_damage_all

; ui_ctl_label(rsi = bytes, edx = length) -> rax NUL-terminated copy in this
; frame's label pool (truncated to fit; 0 when the pool is full)
ui_ctl_label:
    mov eax, [ui_pool_used]
    lea ecx, [rax + rdx + 1]
    cmp ecx, UI_LABEL_POOL
    jbe .fits
    mov edx, UI_LABEL_POOL - 1
    sub edx, eax
    jle .full
.fits:
    mov rdi, [ui_pool]
    add rdi, rax
    push rdi
    mov ecx, edx
    rep movsb
    mov byte [rdi], 0
    lea eax, [rdx + 1]
    add [ui_pool_used], eax
    pop rax
    ret
.full:
    xor eax, eax
    ret

; ui_ctl_add(rdi = NUL-terminated label (copied), esi = x, edx = y, ecx = w,
; r8d = h, r9d = ACCESS_OP_*, [rsp+8] = payload): one semantic control of
; this frame, in paint order (later controls win a hit).
ui_ctl_add:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov eax, [ui_ctl_count]
    cmp eax, UI_CTL_MAX
    jae .out
    mov ebx, esi
    mov r12d, edx
    mov r13d, ecx
    mov r14d, r8d
    mov r15d, r9d
    ; clip to the band controls are registered in (ui_ctl_clip): a control
    ; scrolled under the chrome must not take the chrome's clicks
    lea eax, [r12 + r14]            ; bottom
    cmp eax, [ui_ctl_y1]
    jle .bottom_ok
    mov eax, [ui_ctl_y1]
.bottom_ok:
    cmp r12d, [ui_ctl_y0]
    jge .top_ok
    mov r12d, [ui_ctl_y0]
.top_ok:
    sub eax, r12d
    jle .out
    mov r14d, eax
    mov rsi, rdi
    xor edx, edx
.len:
    cmp byte [rsi + rdx], 0
    je .copy
    inc edx
    jmp .len
.copy:
    call ui_ctl_label
    test rax, rax
    jz .out
    mov ecx, [ui_ctl_count]
    imul rcx, rcx, AS_SIZE
    lea rdx, [ui_ctls + rcx]
    mov [rdx + AS_LABEL], rax
    mov dword [rdx + AS_ROLE], 0
    mov dword [rdx + AS_STATE], 0
    mov [rdx + AS_OP], r15d
    mov [rdx + AS_X], ebx
    mov [rdx + AS_Y], r12d
    mov [rdx + AS_W], r13d
    mov [rdx + AS_H], r14d
    mov dword [rdx + AS_PAD], 0
    mov rax, [rsp + 64]
    mov [rdx + AS_PAYLOAD], rax
    mov qword [rdx + AS_VIEW], 0
    mov dword [rdx + AS_OWNER], 0
    mov dword [rdx + AS_WS], 0
    mov dword [rdx + AS_CFLAGS], ACCESS_CTL_ENABLED
    inc dword [ui_ctl_count]
.out:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ui_ctl_clip(edi = top, esi = bottom): controls added next are clipped to
; this band (the canvas while it paints); ui_render_image resets it to the
; whole screen.
ui_ctl_clip:
    mov [ui_ctl_y0], edi
    mov [ui_ctl_y1], esi
    ret

; edi=x, esi=top, rdx=NUL-terminated label, ecx=ARGB: Inter label
ui_label:
    xor r8d, r8d
.length:
    cmp byte [rdx + r8], 0
    je .paint
    inc r8d
    jmp .length
.paint:
    mov r9d, TEXT_ROLE_SANS
    jmp paint_utf8_label

; rdi=image, rsi=damage map, edx=tiles x, ecx=tiles y -> eax render result
ui_render_image:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    ; this frame's controls and label pool
    mov dword [ui_ctl_count], 0
    mov dword [ui_pool_used], 0
    mov dword [ui_ctl_y0], 0
    mov eax, [display_height]
    mov [ui_ctl_y1], eax
    xor byte [ui_pool_side], 1
    lea rax, [ui_pools]
    cmp byte [ui_pool_side], 0
    je .pool
    add rax, UI_LABEL_POOL
.pool:
    mov [ui_pool], rax
    call render_begin
    xor edi, edi
    xor esi, esi
    mov edx, [display_width]
    mov ecx, [display_height]
    mov r8d, COL_BG
    call paint_rect
    call ui_paint_top
    ; canvas
    mov edi, VW_TOP_H
    mov esi, [display_height]
    sub esi, VW_STATUS_H
    call ui_ctl_clip
    cmp byte [ui_editor_active], 0
    jne .editor
    call nbv_paint
    jmp .status
.editor:
    call nbv_editor_paint
.status:
    xor edi, edi
    mov esi, [display_height]
    call ui_ctl_clip
    xor edi, edi
    mov esi, [display_height]
    sub esi, VW_STATUS_H
    mov edx, [display_width]
    mov ecx, VW_STATUS_H
    mov r8d, COL_TOP
    call paint_rect
    mov edi, UI_TITLE_X
    mov esi, [display_height]
    sub esi, VW_STATUS_H - 7
    lea rdx, [s_status]
    cmp byte [ui_editor_active], 0
    je .status_label
    lea rdx, [s_editor_status]
.status_label:
    mov ecx, COL_MUTED
    call ui_label
    cmp byte [ui_palette_active], 0
    je .render
    call palette_paint
.render:
    mov rdi, r12
    mov rsi, r13
    mov edx, r14d
    mov ecx, r15d
    call render_prepare
    test eax, eax
    jnz .render_done
    call render_graph
    test rax, rax
    jz .execute_serial
    mov rdi, rax
    call exec_run                   ; parks ui_task until the frame's nodes ran
    call render_finish
    jmp .render_done
.execute_serial:
    call render_execute
.render_done:
    mov ebx, eax
    lea rdi, [ui_ctls]
    mov esi, [ui_ctl_count]
    call access_shell_sync
    inc qword [ui_frame_seq]        ; the records now describe this frame
    mov eax, ebx
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Top bar: title, notebook strip, Commands (or the editor's buttons).
ui_paint_top:
    push rbx
    push r12
    sub rsp, 8
    xor edi, edi
    xor esi, esi
    mov edx, [display_width]
    mov ecx, VW_TOP_H
    mov r8d, COL_TOP
    call paint_rect
    mov edi, UI_TITLE_X
    mov esi, UI_BUTTON_Y + 5
    lea rdx, [s_title]
    mov ecx, COL_ACCENT
    call ui_label
    call nb_current
    mov r12d, eax
    xor ebx, ebx
.digit:
    cmp ebx, NB_COUNT
    jae .digits_done
    imul edi, ebx, UI_DIGIT_W
    add edi, UI_STRIP_X
    mov esi, UI_BUTTON_Y
    mov edx, UI_DIGIT_W - 4
    mov ecx, UI_BUTTON_H
    mov r8d, COL_PANEL
    cmp ebx, r12d
    jne .cell
    mov r8d, COL_ACCENT
.cell:
    call paint_rect
    lea eax, [rbx + '0']
    mov [ui_digit_text], al
    mov byte [ui_digit_text + 1], 0
    imul edi, ebx, UI_DIGIT_W
    add edi, UI_STRIP_X + 7
    mov esi, UI_BUTTON_Y + 5
    lea rdx, [ui_digit_text]
    mov ecx, COL_TEXT
    cmp ebx, r12d
    jne .digit_label
    mov ecx, COL_BG
.digit_label:
    call ui_label
    ; control: "Notebook <d>"
    lea eax, [rbx + '0']
    mov [s_notebook_digit + NOTEBOOK_DIGIT_AT], al
    lea rdi, [s_notebook_digit]
    imul esi, ebx, UI_DIGIT_W
    add esi, UI_STRIP_X
    mov edx, UI_BUTTON_Y
    mov ecx, UI_DIGIT_W - 4
    mov r8d, UI_BUTTON_H
    mov r9d, ACCESS_OP_SELECT
    mov rax, CTL_NOTEBOOK shl 56
    or rax, rbx
    sub rsp, 8
    push rax
    call ui_ctl_add
    add rsp, 16
    inc ebx
    jmp .digit
.digits_done:
    cmp byte [ui_editor_active], 0
    jne .editor
    mov edi, [display_width]
    sub edi, UI_COMMAND_W + UI_TITLE_X
    mov esi, UI_BUTTON_Y
    mov edx, UI_COMMAND_W
    mov ecx, UI_BUTTON_H
    mov r8d, COL_PANEL
    call paint_rect
    mov edi, [display_width]
    sub edi, UI_COMMAND_W + UI_TITLE_X - 10
    mov esi, UI_BUTTON_Y + 5
    lea rdx, [s_commands]
    mov ecx, COL_TEXT
    call ui_label
    lea rdi, [s_commands]
    mov esi, [display_width]
    sub esi, UI_COMMAND_W + UI_TITLE_X
    mov edx, UI_BUTTON_Y
    mov ecx, UI_COMMAND_W
    mov r8d, UI_BUTTON_H
    mov r9d, ACCESS_OP_PALETTE
    sub rsp, 8
    push 0
    call ui_ctl_add
    add rsp, 16
    jmp .out
.editor:
    xor ebx, ebx
.button:
    mov edi, [display_width]
    sub edi, UI_EDITOR_BUTTONS * UI_EDITOR_STEP + UI_TITLE_X
    imul eax, ebx, UI_EDITOR_STEP
    add edi, eax
    mov esi, UI_BUTTON_Y
    mov edx, UI_EDITOR_W
    mov ecx, UI_BUTTON_H
    mov r8d, COL_PANEL
    call paint_rect
    mov edi, [display_width]
    sub edi, UI_EDITOR_BUTTONS * UI_EDITOR_STEP + UI_TITLE_X - 10
    imul eax, ebx, UI_EDITOR_STEP
    add edi, eax
    mov esi, UI_BUTTON_Y + 5
    mov rdx, [ui_editor_labels + rbx*8]
    mov ecx, COL_TEXT
    call ui_label
    mov rdi, [ui_editor_labels + rbx*8]
    mov esi, [display_width]
    sub esi, UI_EDITOR_BUTTONS * UI_EDITOR_STEP + UI_TITLE_X
    imul eax, ebx, UI_EDITOR_STEP
    add esi, eax
    mov edx, UI_BUTTON_Y
    mov ecx, UI_EDITOR_W
    mov r8d, UI_BUTTON_H
    mov r9d, [ui_editor_ops + rbx*4]
    sub rsp, 8
    push 0
    call ui_ctl_add
    add rsp, 16
    inc ebx
    cmp ebx, UI_EDITOR_BUTTONS
    jb .button
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- input -----
; Take the pointer snapshot ui_poll handles next -> eax 1 when its buttons
; differ from the ones ui_poll last handled, else 0.
ui_pointer_sample:
    lea rdi, [ui_ptr]
    call input_pointer_snapshot
    mov ecx, [ui_ptr + PS_BUTTONS]
    xor eax, eax
    cmp ecx, [ui_prev_buttons]
    setne al
    ret

; rdi = out {u32 x, u32 y}; mapped pointer position owned by the UI.
ui_pointer_position:
    mov eax, [ui_ptr_x]
    mov [rdi + 0], eax
    mov eax, [ui_ptr_y]
    mov [rdi + 4], eax
    ret

; Handle the snapshot ui_pointer_sample took: cursor, wheel, semantic
; activation and the press position.
ui_poll:
    push rbx
    push r12
    push r13
    mov eax, [ui_ptr + PS_KIND]
    cmp eax, POINTER_KIND_MOUSE
    je .map_relative
    lea rdi, [ui_ptr]
    mov esi, [display_width]
    mov edx, [display_height]
    lea rcx, [ui_mapped]
    call pointer_map_abs
    jmp .mapped
.map_relative:
    mov eax, [ui_ptr_x]
    mov [ui_mapped + 0], eax
    mov eax, [ui_ptr_y]
    mov [ui_mapped + 4], eax
    lea rdi, [ui_ptr]
    mov esi, [display_width]
    mov edx, [display_height]
    lea rcx, [ui_mapped]
    call pointer_map_rel
.mapped:
    mov eax, [ui_mapped + 0]
    mov [ui_ptr_x], eax
    mov eax, [ui_mapped + 4]
    mov [ui_ptr_y], eax
    mov r12d, [ui_ptr + PS_BUTTONS]
    mov r13d, [ui_prev_buttons]
    cmp dword [ui_ptr + PS_READY], 0
    je .no_pointer
    mov eax, [ui_ptr + PS_WHEEL]
    add [ui_wheel], eax
    mov edi, [ui_ptr_x]
    mov esi, [ui_ptr_y]
    call display_cursor_move
    test r12b, 1
    jz .done
    test r13b, 1
    jnz .done
    ; a left press: the control under it, and the position for the canvas
    mov eax, [ui_ptr_x]
    mov [ui_click_x], eax
    mov eax, [ui_ptr_y]
    mov [ui_click_y], eax
    mov edi, [ui_ptr_x]
    mov esi, [ui_ptr_y]
    lea rdx, [ui_action]
    call access_shell_activate_at
    cmp eax, ACCESS_OK
    jne .canvas_click
    mov byte [ui_action_pending], 1
    jmp .done
.canvas_click:
    mov byte [ui_click_pending], 1
    jmp .done
.no_pointer:
    xor r12d, r12d
.done:
    mov [ui_prev_buttons], r12d
    pop r13
    pop r12
    pop rbx
    ret

; rdi = AR_SIZE out -> eax 1 when an action was consumed, else 0.
ui_take_action:
    cmp byte [ui_action_pending], 0
    je .none
    mov byte [ui_action_pending], 0
    lea rsi, [ui_action]
    mov ecx, AR_SIZE
    rep movsb
    mov eax, 1
    ret
.none:
    xor eax, eax
    ret

; -> eax 1 and edx x, ecx y of a left press outside every control, else 0
ui_take_click:
    xor eax, eax
    cmp byte [ui_click_pending], 0
    je .done
    mov byte [ui_click_pending], 0
    mov edx, [ui_click_x]
    mov ecx, [ui_click_y]
    mov eax, 1
.done:
    ret

; -> eax wheel detents since the last call (positive = away from the user)
ui_take_wheel:
    xor eax, eax
    xchg eax, [ui_wheel]
    ret

; Drive presentation: render every request the display coordinator issues and
; report it, until a step leaves no render work.
ui_present:
    push rbx
.step:
    lea rdi, [ui_render_req]
    call display_present
    cmp eax, DISPLAY_NEED_RENDER
    jne .idle
    mov rdi, [ui_render_req + DRR_IMAGE]
    mov rsi, [ui_render_req + DRR_MAP]
    mov edx, [ui_render_req + DRR_TILES_X]
    mov ecx, [ui_render_req + DRR_TILES_Y]
    call ui_render_image
    mov edi, eax
    call display_render_done
    jmp .step
.idle:
    pop rbx
    ret

; edi=width, esi=height -> eax 0 applied, else the display resize result
; (1 invalid/busy, 2 allocation, 3 device).  The size is queued with the
; display and presentation is driven until the display settles it; a frame
; still in flight has 250 ms to retire before the request is withdrawn.
ui_resize_workspace:
    push rbx
    call display_resize_workspace
    test eax, eax
    jnz .out
    call time_now_ns
    mov rbx, rax
.drive:
    call ui_present
    call display_resize_workspace_status
    cmp eax, DISPLAY_RESIZE_PENDING
    jne .out
    call time_now_ns
    sub rax, rbx
    cmp rax, 250000000
    jae .late
    pause
    jmp .drive
.late:
    call display_resize_workspace_cancel
.out:
    pop rbx
    ret

section '.rodata' align 16
s_title:        db "assembly-agent", 0
s_commands:     db "Commands ", 0xC2, 0xB7, " Ctrl+P", 0
s_status:       db "Super+0-9  Notebooks   |   Ctrl+P  Commands   |   Tab  Complete   |   PgUp/PgDn  Scroll", 0
s_editor_status: db "Ctrl+S  Save   |   Ctrl+Z  Undo   |   Ctrl+Y  Redo   |   Esc  Close", 0
s_save_edit:    db "Save", 0
s_undo_edit:    db "Undo", 0
s_close_edit:   db "Close", 0
ui_editor_labels: dq s_save_edit, s_undo_edit, s_close_edit
ui_editor_ops:  dd ACCESS_OP_SAVE, ACCESS_OP_UNDO, ACCESS_OP_CLOSE

section '.data' writeable align 16
s_notebook_digit: db "Notebook 0", 0
NOTEBOOK_DIGIT_AT = 9

section '.bss' writeable align 16
ui_ctls:        rb UI_CTL_MAX * AS_SIZE
ui_pools:       rb 2 * UI_LABEL_POOL
ui_pool:        rq 1
ui_pool_used:   rd 1
ui_ctl_count:   rd 1
ui_frame_seq:   rq 1                ; frames whose controls were synced
ui_ctl_y0:      rd 1
ui_ctl_y1:      rd 1
ui_pool_side:   rb 1
ui_digit_text:  rb 2
ui_palette_active: rb 1
ui_editor_active: rb 1
ui_active:      rb 1
ui_action_pending: rb 1
ui_click_pending: rb 1
align 4
ui_prev_buttons: rd 1
ui_click_x:     rd 1
ui_click_y:     rd 1
ui_wheel:       rd 1
ui_ptr_x:       rd 1
ui_ptr_y:       rd 1
ui_mapped:      rd 2
ui_action:      rb AR_SIZE
ui_ptr:         rb POINTER_SNAPSHOT_SIZE
align 8
ui_render_req:  rb DRR_SIZE

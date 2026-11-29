; display.asm - two display images, per-image damage, async presentation.
;
; The coordinator owns only display state and device sequencing.  It never
; renders: each display_present step returns a concrete render request
; (runtime/display.inc) that the application renderer services and reports
; through display_render_done.  Frame renders, the full re-render of every
; prepared image during a resize, and the re-render after device recovery
; are explicit states of one state machine and share that request path.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'runtime/display.inc'
include 'lib/compression/deflate.inc'
include 'lib/media/codec_png.inc'
include 'runtime/wait.inc'
include 'runtime/exec.inc'
include 'lib/containers/dag.inc'
include 'runtime/parts.inc'

extrn gpu_width
extrn gpu_height
extrn gpu_pitch
extrn gpu_fb_size
extrn gpu_ready
extrn gpu_create2d
extrn gpu_create_blob
extrn gpu_blob_supported
extrn gpu_set_scanout_blob
extrn gpu_set_scanout_blob_async
extrn gpu_attach_vmap
extrn gpu_detach
extrn gpu_unref
extrn gpu_transfer
extrn gpu_transfer_async
extrn gpu_flush
extrn gpu_set_scanout
extrn gpu_set_scanout_async
extrn gpu_flush_async
extrn gpu_begin
extrn gpu_send
extrn gpu_wait_req
extrn gpu_req_release
extrn gpu_req_state
extrn gpu_drain
extrn gpu_has_completion
extrn gpu_cursor_busy
extrn gpu_config_pending_q
extrn gpu_cursor_create
extrn gpu_cursor_move
extrn gpu_cursor_drain
extrn gpu_cursor_pixels
extrn gpu_cursor_position
extrn gpu_defer_begin
extrn gpu_defer_end
extrn image_blit
extrn gpu_take_config_event
extrn gpu_query_mode
extrn gpu_query_failed
extrn gpu_reset
if defined BOOT_DIAGNOSTICS
extrn gpu_test_fail
extrn vmap_phys_at
extrn buddy_alloc_order
extrn buddy_free_order
extrn panic
extrn time_now_ns
end if
extrn vmap_alloc
extrn vmap_free
extrn image_init_packed
extrn image_fill_image
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn pmm_free_pages_count
extrn serial_print
extrn serial_hex32
extrn serial_hex64
extrn serial_putc
extrn render_prepare_tsc
extrn render_exec_tsc
extrn png_encode_plan
extrn png_encode_part
extrn png_encode_merge
extrn parts_run
extrn cpu_count

public display_init
public display_present
public display_render_done
public display_damage_rect
public display_damage_all
public display_cursor_move
public display_resize_workspace
public display_resize_workspace_status
public display_resize_workspace_cancel
public disp_stat_frames
public disp_stat_renders
public disp_stat_render_tsc
public disp_stat_transfers
public disp_stat_bytes
public disp_stat_binds
public disp_stat_flushes
public display_has_work
if defined BOOT_DIAGNOSTICS
public display_self_test
end if
public display_quiesce
public display_resume
public display_capture_png_cursor
if defined BOOT_DIAGNOSTICS
public display_capture_self_test
public display_recovery_self_test
end if
public display_width
public display_height

DISPLAY_RES_A          = 2
DISPLAY_RES_B          = 3
DISPLAY_MAX_RUNS       = 32
DISPLAY_MAX_TILES_X    = 256
DISPLAY_FULL_TILE_CUTOFF = 64

DS_IDLE                = 0
DS_UPLOAD              = 1
DS_BIND                = 2
DS_FLUSH               = 3
DS_RENDER              = 4     ; frame render request outstanding
DS_RESIZE              = 5     ; rendering prepared images of a resize
DS_REBUILD             = 6     ; rendering rebuilt images after a reset

RENDER_NONE            = 0
RENDER_ISSUED          = 1
RENDER_DONE            = 2

RESIZE_SRC_CONFIG      = 0
RESIZE_SRC_WORKSPACE   = 1

section '.text' executable
display_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp byte [gpu_ready], 0
    je .no_gpu
    call gpu_blob_supported
    mov [disp_blob], al
    movzx eax, al
    inc eax
    mov [disp_image_count], eax
    cmp byte [display_ready], 0
    jne .ok
    mov eax, [gpu_width]
    mov [display_width], eax
    mov [display_height], eax
    mov eax, [gpu_width]
    mov ebx, eax
    mov eax, [gpu_height]
    mov [display_height], eax
    mov r14d, ebx
    mov r15d, eax
    ; damage map geometry: 32x32 tiles, 64-bit row words
    lea eax, [r14d + 31]
    shr eax, 5
    mov [disp_tiles_x], eax
    lea eax, [r15d + 31]
    shr eax, 5
    mov [disp_tiles_y], eax
    mov eax, [disp_tiles_x]
    add eax, 63
    shr eax, 6
    mov [disp_row_words], eax
    mov ecx, [disp_tiles_y]
    imul ecx, eax
    mov [disp_map_words], ecx
    ; All five maps have the same size for this mode.
    mov eax, [disp_map_words]
    lea eax, [rax*8 + 4095]
    shr eax, 12
    mov [disp_map_pages], eax
    xor r12d, r12d
.map_alloc:
    cmp r12d, 4
    jae .inflight
    mov edi, [disp_map_pages]
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    mov [disp_maps + r12*8], rax
    inc r12d
    jmp .map_alloc
.inflight:
    mov edi, [disp_map_pages]
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    mov [disp_inflight], rax
    ; A host-backed 2D resource needs one guest backing; blobs need two.
    xor r12d, r12d
.image_loop:
    cmp r12d, [disp_image_count]
    jae .images_ready
    mov edi, r12d
    call display_alloc_image
    test eax, eax
    jnz .alloc_fail
    ; create and attach
    cmp byte [disp_blob], 0
    je .create_2d
    mov eax, DISPLAY_RES_A
    add eax, r12d
    mov edi, eax
    mov rsi, [disp_images + r12*8]
    mov edx, [disp_bytes + r12*4]
    mov dword [disp_fail_stage], 10
    call gpu_create_blob
    test eax, eax
    jnz .gpu_fail
    jmp .resource_ready
.create_2d:
    mov eax, DISPLAY_RES_A
    add eax, r12d
    mov edi, eax
    mov esi, IMG_FMT_BGRX
    mov edx, [display_width]
    mov ecx, [display_height]
    mov dword [disp_fail_stage], 10
    call gpu_create2d
    test eax, eax
    jnz .gpu_fail
    mov eax, DISPLAY_RES_A
    add eax, r12d
    mov edi, eax
    mov rsi, [disp_images + r12*8]
    mov edx, [disp_bytes + r12*4]
    mov dword [disp_fail_stage], 20
    call gpu_attach_vmap
    test eax, eax
    jnz .gpu_fail
.resource_ready:
    inc r12d
    jmp .image_loop
.images_ready:
    ; The first completed frame establishes the scanout binding.
    call gpu_cursor_create
    ; full render damage, no host upload damage yet
    mov rdi, [disp_maps + 0]
    mov ecx, [disp_map_words]
    call map_set_all
    mov rdi, [disp_maps + 8]
    mov ecx, [disp_map_words]
    call map_set_all
    mov rdi, [disp_maps + 16]
    mov ecx, [disp_map_words]
    call map_clear
    mov rdi, [disp_maps + 24]
    mov ecx, [disp_map_words]
    call map_clear
    mov dword [disp_front], 0
    mov dword [disp_back], 1
    mov dword [disp_rebind_pending], 1
    mov dword [disp_current], 0
    mov dword [disp_target], 1
    mov dword [disp_res_a], DISPLAY_RES_A
    mov dword [disp_res_b], DISPLAY_RES_B
    mov dword [disp_next_res], 4
    mov dword [disp_state], DS_IDLE
    mov byte [display_ready], 1
    cmp byte [disp_blob], 0
    je .log_2d
    mov rsi, msg_blob_path
    jmp .log_path
.log_2d:
    mov rsi, msg_2d_path
.log_path:
    call serial_print
    mov rsi, msg_display_ready
    call serial_print
    mov eax, [display_width]
    call serial_hex32
    mov al, 'x'
    call serial_putc
    mov eax, [display_height]
    call serial_hex32
    mov al, 10
    call serial_putc
.ok:
    xor eax, eax
    jmp .out
.no_gpu:
    mov eax, 1
    jmp .out
.oom:
    mov rsi, msg_display_oom
    call serial_print
    mov eax, 2
    jmp .out
.alloc_fail:
    mov rsi, msg_display_alloc
    call serial_print
    mov eax, 3
    jmp .out
.gpu_fail:
    mov rsi, msg_display_gpu
    call serial_print
    mov eax, [disp_fail_stage]
    call serial_hex32
    mov al, 10
    call serial_putc
    mov eax, 4
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = image index -> eax 0 ok
display_alloc_image:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov eax, [gpu_fb_size]
    mov [disp_bytes + r12*4], eax
    add eax, 4095
    shr eax, 12
    mov r13d, eax                   ; pages
    mov edi, eax
    call vmap_alloc
    test rax, rax
    jz .fail
    mov r14, rax
    mov [disp_images + r12*8], rax
    ; initialize the image record
    imul rax, r12, IMG_SIZE
    lea r15, [display_images + rax]
    mov [disp_image_recs + r12*8], r15
    mov rdi, r15
    mov rsi, r14
    mov edx, [display_width]
    mov ecx, [display_height]
    mov r8d, IMG_FMT_BGRX
    mov r9d, [disp_bytes + r12*4]
    call image_init_packed
    test eax, eax
    jz .fail
    mov rdi, r15
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    xor r9d, r9d
    call image_fill_image
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

map_clear:
    pxor xmm0, xmm0
    mov edx, ecx
    shr ecx, 1
    jz .tail
.loop:
    movdqu [rdi], xmm0
    add rdi, 16
    dec ecx
    jnz .loop
.tail:
    test edx, 1
    jz .done
    mov qword [rdi], 0
.done:
    ret

map_set_all:
    pcmpeqd xmm0, xmm0
    mov edx, ecx
    shr ecx, 1
    jz .tail
.loop:
    movdqu [rdi], xmm0
    add rdi, 16
    dec ecx
    jnz .loop
.tail:
    test edx, 1
    jz .done
    mov qword [rdi], -1
.done:
    ret

; rdi map, ecx qwords -> count set bits in eax
map_popcount:
    xor eax, eax
.loop:
    test ecx, ecx
    jz .done
    mov rdx, [rdi]
    popcnt rdx, rdx
    add rax, rdx
    add rdi, 8
    dec ecx
    jmp .loop
.done:
    ret

; rdi dst, rsi src, ecx qwords
map_or:
    mov edx, ecx
    shr ecx, 1
    jz .tail
.loop:
    movdqu xmm0, [rsi]
    movdqu xmm1, [rdi]
    por xmm0, xmm1
    movdqu [rdi], xmm0
    add rdi, 16
    add rsi, 16
    dec ecx
    jnz .loop
.tail:
    test edx, 1
    jz .done
    mov rax, [rsi]
    or [rdi], rax
.done:
    ret

; rdi dst, rsi src, ecx qwords
map_andnot:
    mov edx, ecx
    shr ecx, 1
    jz .tail
.loop:
    movdqu xmm0, [rsi]
    movdqu xmm1, [rdi]
    pandn xmm0, xmm1
    movdqu [rdi], xmm0
    add rdi, 16
    add rsi, 16
    dec ecx
    jnz .loop
.tail:
    test edx, 1
    jz .done
    mov rax, [rsi]
    not rax
    and [rdi], rax
.done:
    ret

; rdi dst, rsi src, ecx qwords
map_copy:
    mov edx, ecx
    shr ecx, 1
    jz .tail
.loop:
    movdqu xmm0, [rsi]
    movdqu [rdi], xmm0
    add rdi, 16
    add rsi, 16
    dec ecx
    jnz .loop
.tail:
    test edx, 1
    jz .done
    mov rax, [rsi]
    mov [rdi], rax
.done:
    ret

; rdi map, esi tile x, edx tile y -> eax bit
map_bit_set:
    mov eax, [disp_row_words]
    imul eax, edx
    shl eax, 6
    add eax, esi
    mov rcx, rax
    shr rax, 6
    and ecx, 63
    bts qword [rdi + rax*8], rcx
    ret

; --------------------------------------------------------------- damage ----
; rdi x, rsi y, rdx w, rcx h
display_damage_rect:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r14, r14
    jle .done
    test r15, r15
    jle .done
    test r12, r12
    jns .x0
    add r14, r12
    xor r12d, r12d
    test r14, r14
    jle .done
.x0:
    test r13, r13
    jns .y0
    add r15, r13
    xor r13d, r13d
    test r15, r15
    jle .done
.y0:
    mov eax, [display_width]
    mov ecx, eax
    sub ecx, r12d
    cmp r14d, ecx
    jle .x1
    mov r14d, ecx
    test r14d, r14d
    jle .done
.x1:
    mov eax, [display_height]
    mov ecx, eax
    sub ecx, r13d
    cmp r15d, ecx
    jle .y1
    mov r15d, ecx
    test r15d, r15d
    jle .done
.y1:
    lea eax, [r12d + r14d - 1]
    shr eax, 5
    mov ebx, eax                    ; max tx
    lea eax, [r13d + r15d - 1]
    shr eax, 5
    mov r10d, eax                   ; max ty
    mov r11d, r12d
    shr r11d, 5                     ; tx
    mov edx, r13d
    shr edx, 5                       ; ty
.tile_row:
    cmp edx, r10d
    ja .done
    mov esi, r11d
.tile:
    cmp esi, ebx
    ja .next_row
    mov rdi, [disp_maps + 0]
    call map_bit_set
    cmp byte [disp_blob], 0
    je .tile_marked
    mov rdi, [disp_maps + 8]
    call map_bit_set
.tile_marked:
    inc esi
    jmp .tile
.next_row:
    inc edx
    jmp .tile_row
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

display_damage_all:
    mov rdi, [disp_maps + 0]
    mov ecx, [disp_map_words]
    call map_set_all
    cmp byte [disp_blob], 0
    je .done
    mov rdi, [disp_maps + 8]
    mov ecx, [disp_map_words]
    call map_set_all
.done:
    ret

; Presentation is closed for the suspended interval; no device command may
; be issued from the leaf path.  Outstanding controlq completions are settled
; first so a failed drain is reported instead of silently gated.
display_quiesce:
    cmp byte [display_ready], 0
    je .gate
    call gpu_drain
    cmp eax, -1
    je .fail
    call gpu_cursor_drain
.gate:
    mov byte [disp_suspended], 1
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

; Re-open presentation and force a full repaint so host-visible output cannot
; remain from before the checkpoint.
display_resume:
    mov byte [disp_suspended], 0
    cmp byte [display_ready], 0
    je .ok
    call display_damage_all
.ok:
    xor eax, eax
    ret

display_cursor_move:
    push rbx
    cmp edi, [disp_cursor_x]
    jne .move
    cmp esi, [disp_cursor_y]
    jne .move
    jmp .done
.move:
    mov [disp_cursor_x], edi
    mov [disp_cursor_y], esi
    call gpu_cursor_move
.done:
    pop rbx
    ret


; ---------------------------------------------------------------- present --
; rdi = DRR request record -> eax DISPLAY_IDLE / DISPLAY_NEED_RENDER.
; One coordinator step.  A returned request stays outstanding until
; display_render_done reports it; stepping again before that re-issues it.
display_present:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [disp_req_out], rdi
    cmp byte [disp_suspended], 0
    jne .done
    cmp byte [display_ready], 0
    je .done
    call gpu_drain
    call gpu_cursor_drain
    mov eax, [disp_state]
    cmp eax, DS_IDLE
    jne .state_dispatch
    ; An explicit workspace request supersedes the host mode hint.
    cmp byte [disp_ws_pending], 0
    je .config_event
    mov byte [disp_ws_pending], 0
    mov byte [disp_resize_source], RESIZE_SRC_WORKSPACE
    mov edi, [disp_ws_w]
    mov esi, [disp_ws_h]
    jmp .resize_begin
.config_event:
    call gpu_take_config_event
    test eax, eax
    jz .state_dispatch
    call gpu_query_mode
    test ecx, ecx
    jz .state_dispatch
    cmp eax, [display_width]
    jne .config_resize
    cmp edx, [display_height]
    je .state_dispatch
.config_resize:
    mov byte [disp_resize_source], RESIZE_SRC_CONFIG
    mov edi, eax
    mov esi, edx
.resize_begin:
    call display_resize_begin
    cmp eax, DISPLAY_RESIZE_PENDING
    je .state_dispatch
.resize_finished:
    mov edi, eax
    call display_resize_complete
    test eax, eax
    jz .done
.state_dispatch:
    cmp byte [display_ready], 0
    je .done
    mov eax, [disp_state]
    cmp eax, DS_UPLOAD
    je .poll_upload
    cmp eax, DS_BIND
    je .poll_bind
    cmp eax, DS_FLUSH
    je .poll_flush
    cmp eax, DS_RENDER
    je .frame_render
    cmp eax, DS_RESIZE
    je .resize_render
    cmp eax, DS_REBUILD
    je .rebuild_render
    ; Host-backed scanout is not the guest DMA buffer. Render directly into
    ; its backing only from DS_IDLE, after earlier transfers have retired.
    mov ebx, [disp_front]
    cmp byte [disp_blob], 0
    cmovne ebx, [disp_back]
    mov eax, ebx
    call display_image_has_damage
    test eax, eax
    jz .done
    mov [disp_target], ebx
    mov dword [disp_state], DS_RENDER
    mov byte [disp_render_phase], RENDER_NONE
.frame_render:
    cmp byte [disp_render_phase], RENDER_DONE
    je .frame_rendered
    ; request the damaged tiles of the target image
    mov ebx, [disp_target]
    mov rdi, [disp_image_recs + rbx*8]
    mov rsi, [disp_maps + rbx*8]    ; render map 0/1
    mov edx, [disp_tiles_x]
    mov ecx, [disp_tiles_y]
    call display_issue_render
    jmp .need_render

.resize_render:
    cmp byte [disp_render_phase], RENDER_DONE
    je .resize_rendered
    ; every prepared image is rendered whole before the mode is committed
    mov r12d, [disp_render_index]
    mov rdi, [disp_new_maps + r12*8]
    mov ecx, [disp_new_map_words]
    call map_set_all
    imul rax, r12, IMG_SIZE
    lea rdi, [disp_new_recs + rax]
    mov rsi, [disp_new_maps + r12*8]
    mov edx, [disp_new_tiles_x]
    mov ecx, [disp_new_tiles_y]
    call display_issue_render
    jmp .need_render
.resize_rendered:
    mov byte [disp_render_phase], RENDER_NONE
    cmp dword [disp_render_status], 0
    jne .resize_render_failed
    inc dword [disp_render_index]
    mov eax, [disp_render_index]
    cmp eax, [disp_image_count]
    jb .resize_render
    call display_resize_commit
    jmp .resize_finished
.resize_render_failed:
    lea rsi, [msg_resize_render]
    xor edi, edi
    call display_resize_rollback
    jmp .resize_finished

.rebuild_render:
    cmp byte [disp_render_phase], RENDER_DONE
    je .rebuild_rendered
    mov r12d, [disp_render_index]
    mov rdi, [disp_maps + r12*8]
    mov ecx, [disp_map_words]
    call map_set_all
    mov rdi, [disp_image_recs + r12*8]
    mov rsi, [disp_maps + r12*8]
    mov edx, [disp_tiles_x]
    mov ecx, [disp_tiles_y]
    call display_issue_render
    jmp .need_render
.rebuild_rendered:
    mov byte [disp_render_phase], RENDER_NONE
    cmp dword [disp_render_status], 0
    jne .rebuild_failed
    inc dword [disp_render_index]
    mov eax, [disp_render_index]
    cmp eax, [disp_image_count]
    jb .rebuild_render
    call display_rebuild_finish
    test eax, eax
    jz .done
.rebuild_failed:
    call display_suspend
    jmp .done

.frame_rendered:
    mov byte [disp_render_phase], RENDER_NONE
    mov dword [disp_state], DS_IDLE
    mov ebx, [disp_target]
    cmp dword [disp_render_status], 0
    jne .render_fail
    mov r12d, ebx
    shl r12d, 3
    cmp byte [disp_blob], 0
    jne .blob_submit
    ; upload |= render, then clear render
    mov rdi, [disp_maps + 16 + r12]
    mov rsi, [disp_maps + r12]
    mov ecx, [disp_map_words]
    call map_or
    mov rdi, [disp_maps + r12]
    mov ecx, [disp_map_words]
    call map_clear
    ; copy the upload snapshot
    mov rdi, [disp_inflight]
    mov rsi, [disp_maps + 16 + r12]
    mov ecx, [disp_map_words]
    call map_copy
    ; choose full frame or merged runs by measured cost
    call display_build_runs
    test eax, eax
    jnz .full_frame
    cmp dword [disp_run_count], 0
    je .full_frame
    cmp dword [disp_cal_valid], 0
    je .submit
    ; Estimate measured cycles for runs versus a full-frame transfer.
    mov r12d, [disp_run_count]
    xor r13d, r13d                  ; run bytes
    xor r14d, r14d
.run_bytes:
    cmp r14d, r12d
    jae .cost
    mov eax, r14d
    shl eax, 4
    lea rdx, [disp_rects + rax]
    mov eax, [rdx + 8]
    imul eax, [rdx + 12]
    shl eax, 2
    add r13d, eax
    inc r14d
    jmp .run_bytes
.cost:
    mov edi, r12d
    mov esi, r13d
    call display_should_full
    test eax, eax
    jnz .full_frame
    jmp .submit
.full_frame:
    mov dword [disp_run_count], 1
    mov dword [disp_rects + 0], 0
    mov dword [disp_rects + 4], 0
    mov eax, [display_width]
    mov [disp_rects + 8], eax
    mov eax, [display_height]
    mov [disp_rects + 12], eax
.submit:
    mov dword [disp_upload_count], 0
    mov dword [disp_upload_partial], 0
    call gpu_defer_begin
    xor r12d, r12d
.submit_loop:
    cmp r12d, [disp_run_count]
    jae .upload_pending
    mov eax, r12d
    shl eax, 4
    lea r13, [disp_rects + rax]
    mov eax, [r13 + 4]
    imul eax, [gpu_pitch]
    mov ecx, [r13 + 0]
    shl ecx, 2
    add eax, ecx
    mov r9d, eax
    mov eax, [disp_res_a]
    add eax, [disp_front]
    mov edi, eax
    mov esi, [r13 + 0]
    mov edx, [r13 + 4]
    mov ecx, [r13 + 8]
    mov r8d, [r13 + 12]
    call gpu_transfer_async
    test rax, rax
    jz .submit_fail
    mov r14, rax
    inc qword [disp_stat_transfers]
    mov eax, [r13 + 8]
    imul eax, [r13 + 12]
    shl eax, 2
    add [disp_stat_bytes], rax
    mov ecx, [disp_upload_count]
    mov [disp_upload_reqs + rcx*8], r14
    inc dword [disp_upload_count]
    inc r12d
    jmp .submit_loop
.upload_pending:
    call gpu_defer_end
    mov dword [disp_state], DS_UPLOAD
    jmp .done
.submit_fail:
    call gpu_defer_end
    call gpu_query_failed
    test eax, eax
    jnz .recover
    ; Some transfers were published; keep their backing immutable and let
    ; them retire before retrying the retained damage snapshot.
    mov dword [disp_upload_partial], 1
    cmp dword [disp_upload_count], 0
    je .submit_none
    mov dword [disp_state], DS_UPLOAD
    jmp .done
.submit_none:
    mov dword [disp_state], DS_IDLE
    jmp .render_fail
.render_fail:
    mov dword [disp_state], DS_IDLE
    mov dword [disp_upload_partial], 0
    call display_damage_all
    cmp byte [disp_render_logged], 0
    jne .done
    mov byte [disp_render_logged], 1
    mov rsi, msg_display_render
    call serial_print
    jmp .done

.blob_submit:
    mov r12d, ebx
    shl r12d, 3
    mov rdi, [disp_maps + r12]
    mov ecx, [disp_map_words]
    call map_clear
    mfence
    xor edi, edi
    mov esi, [disp_res_a]
    add esi, ebx
    xor edx, edx
    xor ecx, ecx
    mov r8d, [display_width]
    mov r9d, [display_height]
    call gpu_set_scanout_blob_async
    test rax, rax
    jz .failed
    inc qword [disp_stat_binds]
    mov [disp_bind_req], rax
    mov dword [disp_state], DS_BIND
    jmp .done

.poll_upload:
    xor r12d, r12d
    xor r14d, r14d                  ; any failed request
.check_leg:
    cmp r12d, [disp_upload_count]
    jae .uploads_done
    mov rdi, [disp_upload_reqs + r12*8]
    call gpu_req_state
    cmp eax, 2
    je .next_leg
    cmp eax, 3
    je .mark_error
    jmp .done
.mark_error:
    mov r14d, 1
.next_leg:
    inc r12d
    jmp .check_leg
.uploads_done:
    xor r12d, r12d
.release_leg:
    cmp r12d, [disp_upload_count]
    jae .uploads_released
    mov rdi, [disp_upload_reqs + r12*8]
    call gpu_req_release
    inc r12d
    jmp .release_leg
.uploads_released:
    test r14d, r14d
    jnz .failed
    cmp dword [disp_upload_partial], 0
    jne .upload_partial
    ; retire uploaded damage from needs_upload
    mov ebx, [disp_target]
    shl ebx, 3
    mov rdi, [disp_maps + 16 + rbx]
    mov rsi, [disp_inflight]
    mov ecx, [disp_map_words]
    call map_andnot
    ; The front resource stays bound; only the first frame needs SET_SCANOUT.
    cmp dword [disp_rebind_pending], 0
    je .flush_front
    xor edi, edi
    mov esi, [disp_res_a]
    add esi, [disp_front]
    xor edx, edx
    xor ecx, ecx
    mov r8d, [display_width]
    mov r9d, [display_height]
    call gpu_set_scanout_async
    test rax, rax
    jz .failed
    inc qword [disp_stat_binds]
    mov [disp_bind_req], rax
    mov dword [disp_state], DS_BIND
    jmp .done
.flush_front:
    mov r10d, [disp_res_a]
    add r10d, [disp_front]
    mov eax, [disp_run_count]
    test eax, eax
    jz .flush_full
    mov r11d, [disp_rects + 0]
    mov r12d, [disp_rects + 4]
    mov r13d, [disp_rects + 8]
    add r13d, r11d
    mov r14d, [disp_rects + 12]
    add r14d, r12d
    xor r15d, r15d
.flush_rect_loop:
    inc r15d
    cmp r15d, [disp_run_count]
    jae .flush_rect_ready
    mov eax, r15d
    shl eax, 4
    lea r8, [disp_rects + rax]
    mov eax, [r8 + 0]
    cmp eax, r11d
    jae .flush_x0_ok
    mov r11d, eax
.flush_x0_ok:
    mov eax, [r8 + 4]
    cmp eax, r12d
    jae .flush_y0_ok
    mov r12d, eax
.flush_y0_ok:
    mov eax, [r8 + 8]
    add eax, [r8 + 0]
    cmp eax, r13d
    jbe .flush_x1_ok
    mov r13d, eax
.flush_x1_ok:
    mov eax, [r8 + 12]
    add eax, [r8 + 4]
    cmp eax, r14d
    jbe .flush_y1_ok
    mov r14d, eax
.flush_y1_ok:
    jmp .flush_rect_loop
.flush_rect_ready:
    mov esi, r11d
    mov edx, r12d
    mov ecx, r13d
    sub ecx, r11d
    mov r8d, r14d
    sub r8d, r12d
    mov edi, r10d
    call gpu_flush_async
    jmp .flush_submitted
.flush_full:
    mov edi, r10d
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    call gpu_flush_async
.flush_submitted:
    test rax, rax
    jz .failed
    inc qword [disp_stat_flushes]
    mov [disp_flush_req], rax
    mov dword [disp_state], DS_FLUSH
    jmp .done

.upload_partial:
    mov dword [disp_upload_partial], 0
    mov dword [disp_state], DS_IDLE
    jmp .state_dispatch             ; retry the retained damage now

.poll_bind:
    mov rdi, [disp_bind_req]
    call gpu_req_state
    cmp eax, 2
    je .bind_done
    cmp eax, 3
    je .failed
    jmp .done
.bind_done:
    mov rdi, [disp_bind_req]
    call gpu_req_release
    mov qword [disp_bind_req], 0
    cmp byte [disp_blob], 0
    je .flush_bound
    ; A completed bind makes this backing host-visible even if flush fails.
    mov eax, [disp_target]
    mov [disp_current], eax
    xor eax, 1
    mov [disp_back], eax
.flush_bound:
    mov rdi, [disp_res_a]
    add edi, [disp_target]
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    call gpu_flush_async
    test rax, rax
    jz .failed
    inc qword [disp_stat_flushes]
    mov [disp_flush_req], rax
    mov dword [disp_state], DS_FLUSH
    jmp .done

.poll_flush:
    mov rdi, [disp_flush_req]
    call gpu_req_state
    cmp eax, 2
    je .flush_done
    cmp eax, 3
    je .failed
    jmp .done
.flush_done:
    mov rdi, [disp_flush_req]
    call gpu_req_release
    mov qword [disp_flush_req], 0
    inc qword [disp_stat_frames]
    cmp qword [disp_stat_frames], 1
    jne .stats_done
    cmp byte [disp_stats_logged], 0
    jne .stats_done
    mov byte [disp_stats_logged], 1
    mov rsi, msg_stats_head
    call serial_print
    mov eax, [disp_stat_frames]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [disp_stat_transfers]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [disp_stat_bytes]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [disp_stat_binds]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [disp_stat_flushes]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov rax, [disp_stat_render_tsc]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [render_prepare_tsc]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [render_exec_tsc]
    call serial_hex64
    mov al, 10
    call serial_putc
.stats_done:
    mov byte [disp_render_logged], 0
    mov byte [disp_present_logged], 0
    mov dword [disp_rebind_pending], 0
    mov dword [disp_state], DS_IDLE
    ; The frame is retired: go straight on to the damage that accumulated
    ; while it was in flight.  No device event follows for that damage, so
    ; the presenting task (which parks until an event) would otherwise
    ; leave it unpresented.
    jmp .state_dispatch
.failed:
    cmp byte [disp_present_logged], 0
    jne .failed_quiet
    mov byte [disp_present_logged], 1
    mov rsi, msg_display_fail
    call serial_print
.failed_quiet:
    mov rdi, [disp_bind_req]
    test rdi, rdi
    jz .no_bind_release
    call gpu_req_release
    mov qword [disp_bind_req], 0
.no_bind_release:
    mov rdi, [disp_flush_req]
    test rdi, rdi
    jz .no_flush_release
    call gpu_req_release
    mov qword [disp_flush_req], 0
.no_flush_release:
    call gpu_query_failed
    test eax, eax
    jnz .recover
    cmp byte [disp_blob], 0
    jne .blob_retry
    ; If the host resource was updated but binding/flush failed, restore the
    ; uploaded snapshot into needs_upload so the next frame retries it.
    mov ebx, [disp_target]
    shl ebx, 3
    mov rdi, [disp_maps + 16 + rbx]
    mov rsi, [disp_inflight]
    mov ecx, [disp_map_words]
    call map_or
    jmp .retire_failed
.blob_retry:
    call display_damage_all
.retire_failed:
    call display_release_uploads
    mov byte [disp_upload_partial], 0
    mov dword [disp_state], DS_IDLE
    jmp .done
.recover:
    mov qword [disp_bind_req], 0
    mov qword [disp_flush_req], 0
    ; A started rebuild continues with its render requests in this step.
    call display_recover
    jmp .state_dispatch
.need_render:
    mov eax, DISPLAY_NEED_RENDER
    jmp .out
.done:
    xor eax, eax                    ; DISPLAY_IDLE
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi=image record, rsi=damage map, edx=tiles x, ecx=tiles y.
; Publish a render request into the caller's record from display_present.
display_issue_render:
    mov r8, [disp_req_out]
    mov [r8 + DRR_IMAGE], rdi
    mov [r8 + DRR_MAP], rsi
    mov [r8 + DRR_TILES_X], edx
    mov [r8 + DRR_TILES_Y], ecx
    mov byte [disp_render_phase], RENDER_ISSUED
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [disp_render_tsc], rax
    ret

; edi = render status (0 ok). Completes the request the last display_present
; step returned; the next step consumes the result.  Frame renders feed the
; render statistics.
display_render_done:
    mov [disp_render_status], edi
    mov byte [disp_render_phase], RENDER_DONE
    cmp dword [disp_state], DS_RENDER
    jne .done
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [disp_render_tsc]
    add [disp_stat_render_tsc], rax
    inc qword [disp_stat_renders]
.done:
    ret

display_release_uploads:
    push r12
    xor r12d, r12d
.loop:
    cmp r12d, [disp_upload_count]
    jae .done
    mov rdi, [disp_upload_reqs + r12*8]
    test rdi, rdi
    jz .next
    call gpu_req_release
.next:
    inc r12d
    jmp .loop
.done:
    mov dword [disp_upload_count], 0
    pop r12
    ret

; ebx = image index -> eax 1 if either render or upload damage
display_image_has_damage:
    push rbx
    mov eax, ebx
    shl eax, 3
    mov rdi, [disp_maps + rax]
    mov ecx, [disp_map_words]
    call map_popcount
    test eax, eax
    jnz .yes
    mov eax, ebx
    shl eax, 3
    mov rdi, [disp_maps + 16 + rax]
    mov ecx, [disp_map_words]
    call map_popcount
    test eax, eax
    jnz .yes
    xor eax, eax
    jmp .out
.yes:
    mov eax, 1
.out:
    pop rbx
    ret

; Build up to DISPLAY_MAX_RUNS horizontal tile runs from the inflight map.
; Returns eax=0 on success, 1 if the map needs the full-frame candidate.
; rdi=source rect, r14=dst list, r8d=dst count -> eax 1/0
display_emit_run:
    cmp r8d, DISPLAY_MAX_RUNS
    jae .full
    mov eax, r8d
    shl eax, 4
    add rax, r14
    mov ecx, [rdi + 0]
    mov [rax + 0], ecx
    mov ecx, [rdi + 4]
    mov [rax + 4], ecx
    mov ecx, [rdi + 8]
    mov [rax + 8], ecx
    mov ecx, [rdi + 12]
    mov [rax + 12], ecx
    inc r8d
    mov eax, 1
    ret
.full:
    xor eax, eax
    ret

; Build merged damage rectangles from the inflight tile map.
; Rows are generated in order, then merged against the previous row's active
; set with identical x extents and adjacency.  Returns eax=0 on success,
; eax=1 when the caller should use the full-frame candidate.
display_build_runs:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov dword [disp_run_count], 0
    cmp dword [disp_tiles_x], DISPLAY_MAX_TILES_X
    ja .full
    lea r13, [disp_rects]
    lea r14, [disp_runs_alt]
    xor r15d, r15d                  ; previous active count
    xor r12d, r12d                  ; ty
.row:
    cmp r12d, [disp_tiles_y]
    jae .finished
    ; current row horizontal runs
    xor ebx, ebx
    xor r9d, r9d                    ; tx
.scan:
    cmp r9d, [disp_tiles_x]
    jae .merge
    mov eax, [disp_row_words]
    imul eax, r12d
    shl eax, 6
    add eax, r9d
    mov rcx, rax
    shr rax, 6
    and ecx, 63
    mov rdi, [disp_inflight]
    bt qword [rdi + rax*8], rcx
    jnc .next_tile
    mov r10d, r9d
.extend:
    inc r10d
    cmp r10d, [disp_tiles_x]
    jae .run_ready
    mov eax, [disp_row_words]
    imul eax, r12d
    shl eax, 6
    add eax, r10d
    mov rcx, rax
    shr rax, 6
    and ecx, 63
    bt qword [rdi + rax*8], rcx
    jc .extend
.run_ready:
    mov eax, ebx
    shl eax, 4
    lea r11, [disp_row_rects + rax]
    mov eax, r9d
    shl eax, 5
    mov [r11 + 0], eax
    mov eax, r12d
    shl eax, 5
    mov [r11 + 4], eax
    mov eax, r10d
    sub eax, r9d
    shl eax, 5
    mov ecx, [display_width]
    sub ecx, [r11 + 0]
    cmp eax, ecx
    jle .w_ok
    mov eax, ecx
.w_ok:
    mov [r11 + 8], eax
    mov eax, 32
    mov ecx, [display_height]
    sub ecx, [r11 + 4]
    cmp eax, ecx
    jle .h_ok
    mov eax, ecx
.h_ok:
    mov [r11 + 12], eax
    inc ebx
    mov r9d, r10d
    jmp .scan
.next_tile:
    inc r9d
    jmp .scan

.merge:
    xor esi, esi                    ; previous index
    xor ebp, ebp                    ; current row index
    xor r8d, r8d                    ; output count
.merge_loop:
    cmp ebp, ebx
    jae .flush_prev
    mov eax, ebp
    shl eax, 4
    lea r10, [disp_row_rects + rax]
.prev_less:
    cmp esi, r15d
    jae .try_match
    mov eax, esi
    shl eax, 4
    lea r11, [r13 + rax]
    mov eax, [r11 + 0]
    cmp eax, [r10 + 0]
    jge .try_match
    mov rdi, r11
    call display_emit_run
    test eax, eax
    jz .full
    inc esi
    jmp .prev_less
.try_match:
    cmp esi, r15d
    jae .emit_cur
    mov eax, esi
    shl eax, 4
    lea r11, [r13 + rax]
    mov eax, [r11 + 0]
    cmp eax, [r10 + 0]
    jne .emit_cur
    mov eax, [r11 + 8]
    cmp eax, [r10 + 8]
    jne .emit_cur
    ; only vertically adjacent runs merge
    mov eax, [r11 + 4]
    add eax, [r11 + 12]
    cmp eax, [r10 + 4]
    jne .emit_cur
    mov eax, [r10 + 12]
    add [r11 + 12], eax
    mov rdi, r11
    call display_emit_run
    test eax, eax
    jz .full
    inc esi
    inc ebp
    jmp .merge_loop
.emit_cur:
    mov rdi, r10
    call display_emit_run
    test eax, eax
    jz .full
    inc ebp
    jmp .merge_loop
.flush_prev:
    cmp esi, r15d
    jae .row_done
    mov eax, esi
    shl eax, 4
    lea r11, [r13 + rax]
    mov rdi, r11
    call display_emit_run
    test eax, eax
    jz .full
    inc esi
    jmp .flush_prev
.row_done:
    xchg r13, r14
    mov r15d, r8d
    inc r12d
    jmp .row
.finished:
    lea rdi, [disp_rects]
    mov rsi, r13
    mov ecx, r15d
    shl ecx, 1                      ; *16 / 8
    rep movsq
    mov [disp_run_count], r15d
    xor eax, eax
    jmp .out
.full:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; edi=image index, esi=width, edx=height -> eax 0/1
display_alloc_prepared_image:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov eax, r13d
    imul eax, r14d
    jc .fail
    shl eax, 2
    jc .fail
    mov [disp_new_bytes + r12*4], eax
    add eax, 4095
    shr eax, 12
    mov r15d, eax                   ; pages
    mov edi, eax
    call vmap_alloc
    test rax, rax
    jz .fail
    mov [disp_new_images + r12*8], rax
    mov rbx, rax
    imul rax, r12, IMG_SIZE
    lea r13, [disp_new_recs + rax]
    mov rdi, r13
    mov rsi, rbx
    mov edx, [disp_req_w]
    mov ecx, [disp_req_h]
    mov r8d, IMG_FMT_BGRX
    mov r9d, [disp_new_bytes + r12*4]
    call image_init_packed
    test eax, eax
    jz .fail
    mov rdi, r13
    xor esi, esi
    xor edx, edx
    mov ecx, [disp_req_w]
    mov r8d, [disp_req_h]
    xor r9d, r9d
    call image_fill_image
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=width, esi=height -> eax 0/1
display_alloc_new_maps:
    push rbx
    push r12
    push r13
    push r14
    mov r12d, edi
    mov r13d, esi
    lea eax, [r12d + 31]
    shr eax, 5
    mov [disp_new_tiles_x], eax
    lea eax, [r13d + 31]
    shr eax, 5
    mov [disp_new_tiles_y], eax
    mov eax, [disp_new_tiles_x]
    add eax, 63
    shr eax, 6
    mov [disp_new_row_words], eax
    mov ecx, [disp_new_tiles_y]
    imul ecx, eax
    mov [disp_new_map_words], ecx
    mov eax, ecx
    shl eax, 3
    add eax, 4095
    shr eax, 12
    test eax, eax
    jnz .pages_ok
    mov eax, 1
.pages_ok:
    mov r14d, eax                   ; pages per map
    mov [disp_new_map_pages], eax
    mov dword [disp_new_map_count], 0
    xor r12d, r12d
.map:
    cmp r12d, 5
    jae .ok
    mov edi, r14d
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov [disp_new_maps + r12*8], rax
    inc dword [disp_new_map_count]
    inc r12d
    jmp .map
.ok:
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; EDI images, ESI device resources, EDX maps -> 0 released, -1 retained.
display_free_prepared:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    xor r15d, r15d
.res:
    cmp r15d, r13d
    jae .images
    mov edi, [disp_next_res]
    add edi, r15d
    call gpu_unref
    test eax, eax
    jnz .out                       ; still device-owned until reset
    inc r15d
    jmp .res
.images:
    xor r15d, r15d
.img:
    cmp r15d, r12d
    jae .maps
    mov rdi, [disp_new_images + r15*8]
    test rdi, rdi
    jz .img_next
    mov eax, [disp_new_bytes + r15*4]
    add eax, 4095
    shr eax, 12
    mov esi, eax
    call vmap_free
.img_next:
    inc r15d
    jmp .img
.maps:
    xor r15d, r15d
.map:
    cmp r15d, r14d
    jae .done
    mov rdi, [disp_new_maps + r15*8]
    test rdi, rdi
    jz .map_next
    mov esi, [disp_new_map_pages]
    call pmm_free_contig
.map_next:
    inc r15d
    jmp .map
.done:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = run count, esi = total bytes across all runs -> eax 1 for full frame
display_should_full:
    mov rax, rsi
    imul rax, [disp_cal_byte256]
    shr rax, 8
    mov rcx, [disp_cal_cmd]
    imul rcx, rdi
    add rax, rcx
    mov r8, rax
    mov eax, [display_width]
    imul eax, [display_height]
    shl eax, 2
    mov rcx, rax
    imul rcx, [disp_cal_byte256]
    shr rcx, 8
    add rcx, [disp_cal_cmd]
    xor eax, eax
    cmp r8, rcx
    jb .done
    mov eax, 1
.done:
    ret

; Measure the selected machine's command and per-byte transfer costs once.
display_calibrate:
    push rbx
    push r12
    push r13
    push r14
    mov dword [disp_cal_valid], 0
    cmp dword [display_width], 64
    jb .done
    cmp dword [display_height], 64
    jb .done
    ; small 32x32 transfer
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov edi, [disp_res_a]
    xor esi, esi
    xor edx, edx
    mov ecx, 32
    mov r8d, 32
    xor r9d, r9d
    call gpu_transfer
    test eax, eax
    jnz .done
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    mov r13, rax                    ; small cycles
    ; full transfer
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov edi, [disp_res_a]
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    xor r9d, r9d
    call gpu_transfer
    test eax, eax
    jnz .done
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    mov r14, rax                    ; full cycles
    cmp r14, r13
    jbe .done
    ; bytecost = (full-small)*256/(fullbytes-smallbytes)
    mov eax, [display_width]
    imul eax, [display_height]
    shl eax, 2
    sub eax, 4096
    jz .done
    mov ecx, eax
    mov rax, r14
    sub rax, r13
    shl rax, 8
    xor edx, edx
    div rcx
    mov [disp_cal_byte256], rax
    ; command cost = small - smallbytes*bytecost/256
    mov eax, 4096
    imul rax, [disp_cal_byte256]
    shr rax, 8
    cmp r13, rax
    jbe .zero_cmd
    sub r13, rax
    mov [disp_cal_cmd], r13
    jmp .valid
.zero_cmd:
    mov qword [disp_cal_cmd], 0
.valid:
    mov dword [disp_cal_valid], 1
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Recreate device resources for the existing backings after a reset and enter
; DS_REBUILD: display_present then requests a full render of every image
; before display_rebuild_finish uploads and binds them.
; -> eax 0 started, 1 failed
display_rebuild_begin:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov dword [disp_upload_count], 0
    mov dword [disp_state], DS_IDLE
    xor r12d, r12d
.create:
    cmp r12d, [disp_image_count]
    jae .render
    cmp byte [disp_blob], 0
    je .create_2d
    mov edi, [disp_next_res]
    add edi, r12d
    mov rsi, [disp_images + r12*8]
    mov edx, [disp_bytes + r12*4]
    call gpu_create_blob
    test eax, eax
    jnz .fail
    inc r12d
    jmp .create
.create_2d:
    mov edi, [disp_next_res]
    add edi, r12d
    mov esi, IMG_FMT_BGRX
    mov edx, [display_width]
    mov ecx, [display_height]
    call gpu_create2d
    test eax, eax
    jnz .fail
    mov edi, [disp_next_res]
    add edi, r12d
    mov rsi, [disp_images + r12*8]
    mov edx, [disp_bytes + r12*4]
    call gpu_attach_vmap
    test eax, eax
    jnz .fail
    inc r12d
    jmp .create
.render:
    mov dword [disp_render_index], 0
    mov byte [disp_render_phase], RENDER_NONE
    mov dword [disp_state], DS_REBUILD
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Every rebuilt image has been rendered: upload, bind, and adopt the new
; resources.  -> eax 0 ok, 1 failed
display_rebuild_finish:
    push rbx
    push r12
    push r13
    push r14
    push r15
.upload:
    cmp byte [disp_blob], 0
    jne .bind_blob
    xor r12d, r12d
.upload_loop:
    cmp r12d, [disp_image_count]
    jae .bind
    mov edi, [disp_next_res]
    add edi, r12d
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    xor r9d, r9d
    call gpu_transfer
    test eax, eax
    jnz .fail
    inc r12d
    jmp .upload_loop
.bind_blob:
    xor edi, edi
    mov esi, [disp_next_res]
    xor edx, edx
    xor ecx, ecx
    mov r8d, [display_width]
    mov r9d, [display_height]
    call gpu_set_scanout_blob
    test eax, eax
    jnz .fail
    mfence
    jmp .bind_flushed
.bind:
    xor edi, edi
    mov esi, [disp_next_res]
    xor edx, edx
    xor ecx, ecx
    mov r8d, [display_width]
    mov r9d, [display_height]
    call gpu_set_scanout
    test eax, eax
    jnz .fail
.bind_flushed:
    mov edi, [disp_next_res]
    xor esi, esi
    xor edx, edx
    mov ecx, [display_width]
    mov r8d, [display_height]
    call gpu_flush
    test eax, eax
    jnz .fail
    call gpu_cursor_create
    mov eax, [disp_next_res]
    mov [disp_res_a], eax
    inc eax
    mov [disp_res_b], eax
    add dword [disp_next_res], 2
    mov dword [disp_front], 0
    mov dword [disp_back], 1
    mov dword [disp_rebind_pending], 0
    mov dword [disp_current], 0
    mov dword [disp_target], 1
    inc dword [disp_mode_gen]
    xor r12d, r12d
.clear:
    cmp r12d, 4
    jae .ok
    mov rdi, [disp_maps + r12*8]
    mov ecx, [disp_map_words]
    call map_clear
    inc r12d
    jmp .clear
.ok:
    mov dword [disp_state], DS_IDLE
    cmp byte [disp_rebuild_report], 0
    je .reported
    mov byte [disp_rebuild_report], 0
    mov rsi, msg_recovered
    call serial_print
.reported:
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; The device could not be rebuilt: presentation stays closed.
display_suspend:
    mov dword [disp_state], DS_IDLE
    mov byte [disp_render_phase], RENDER_NONE
    mov byte [disp_rebuild_report], 0
    mov byte [display_ready], 0
    mov rsi, msg_suspended
    jmp serial_print

; Reset a failed device and start rebuilding its resources.
; -> eax 0 healthy or rebuild started, 1 suspended
display_recover:
    push rbx
    call gpu_query_failed
    test eax, eax
    jz .ok
    mov rsi, msg_recover
    call serial_print
    call gpu_reset
    test eax, eax
    jnz .suspend
    mov byte [disp_rebuild_report], 1
    call display_rebuild_begin
    test eax, eax
    jnz .suspend
.ok:
    xor eax, eax
    jmp .out
.suspend:
    call display_suspend
    mov eax, 1
.out:
    pop rbx
    ret

; Explicit workspace sizing supersedes the startup display hint.  The size is
; queued; display_present applies it from DS_IDLE once the frame in flight has
; retired, and the renderer driving display_present observes the outcome via
; display_resize_workspace_status.
; edi=width, esi=height -> eax 0 queued, 1 busy
display_resize_workspace:
    cmp byte [disp_suspended], 0
    jne .busy
    cmp byte [display_ready], 0
    je .busy
    mov [disp_ws_w], edi
    mov [disp_ws_h], esi
    mov dword [disp_ws_result], DISPLAY_RESIZE_PENDING
    mov byte [disp_ws_pending], 1
    xor eax, eax
    ret
.busy:
    mov eax, 1
    ret

; -> eax DISPLAY_RESIZE_PENDING, or the workspace resize result:
; 0 ok, 1 invalid/busy, 2 allocation, 3 device
display_resize_workspace_status:
    mov eax, [disp_ws_result]
    ret

; Withdraw a queued workspace resize that has not started.
; -> eax final result; 1 (busy) when the request was withdrawn
display_resize_workspace_cancel:
    cmp byte [disp_ws_pending], 0
    je .settled
    mov byte [disp_ws_pending], 0
    mov dword [disp_ws_result], 1
.settled:
    mov eax, [disp_ws_result]
    ret

; edi = resize result -> eax same.  A failed host hint keeps the old mode; a
; workspace request records its result.
display_resize_complete:
    push rbx
    mov ebx, edi
    test ebx, ebx
    jz .report
    cmp byte [disp_resize_source], RESIZE_SRC_CONFIG
    jne .report
    mov rsi, msg_resize_keep
    call serial_print
.report:
    cmp byte [disp_resize_source], RESIZE_SRC_WORKSPACE
    jne .out
    mov [disp_ws_result], ebx
.out:
    mov eax, ebx
    pop rbx
    ret

; Prepare a new mode without touching the bound one.  The prepared images are
; rendered through display_present's DS_RESIZE requests before
; display_resize_commit binds them, so a render failure keeps the old mode.
; edi=width, esi=height -> eax DISPLAY_RESIZE_PENDING when rendering is due,
; else the final result: 0 ok (same mode), 1 invalid/busy, 2 allocation,
; 3 device
display_resize_begin:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp byte [display_ready], 0
    je .busy
    cmp dword [disp_state], DS_IDLE
    jne .busy
    cmp edi, 16
    jb .invalid
    cmp edi, 8192
    ja .invalid
    cmp esi, 16
    jb .invalid
    cmp esi, 8192
    ja .invalid
    cmp edi, [display_width]
    jne .different
    cmp esi, [display_height]
    je .ok
.different:
    cmp dword [disp_next_res], 0xFFFFFF00
    jae .no_mem
    mov eax, [display_width]
    mov [disp_old_w], eax
    mov eax, [display_height]
    mov [disp_old_h], eax
    mov [disp_req_w], edi
    mov [disp_req_h], esi
    mov eax, edi
    imul eax, esi
    shl eax, 2
    add eax, 4095
    shr eax, 12
    imul eax, [disp_image_count]
    mov ebx, eax
    call pmm_free_pages_count
    cmp eax, ebx
    jbe .no_mem
    sub eax, ebx
    cmp eax, 256
    jb .no_mem
    ; maps first
    mov edi, [disp_req_w]
    mov esi, [disp_req_h]
    call display_alloc_new_maps
    test eax, eax
    jnz .alloc_fail
    ; backing images
    xor r12d, r12d
.img_loop:
    cmp r12d, [disp_image_count]
    jae .images_ready
    mov edi, r12d
    mov esi, [disp_req_w]
    mov edx, [disp_req_h]
    call display_alloc_prepared_image
    test eax, eax
    jnz .image_fail
    inc r12d
    jmp .img_loop
.images_ready:
    ; create/attach new resources
    xor r12d, r12d
.res_loop:
    cmp r12d, [disp_image_count]
    jae .resources_ready
    cmp byte [disp_blob], 0
    je .res_create2d
    mov edi, [disp_next_res]
    add edi, r12d
    mov rsi, [disp_new_images + r12*8]
    mov edx, [disp_new_bytes + r12*4]
    call gpu_create_blob
    test eax, eax
    jnz .gpu_fail
    inc r12d
    jmp .res_loop
.res_create2d:
    mov edi, [disp_next_res]
    add edi, r12d
    mov esi, IMG_FMT_BGRX
    mov edx, [disp_req_w]
    mov ecx, [disp_req_h]
    call gpu_create2d
    test eax, eax
    jnz .gpu_fail
    mov edi, [disp_next_res]
    add edi, r12d
    mov rsi, [disp_new_images + r12*8]
    mov edx, [disp_new_bytes + r12*4]
    call gpu_attach_vmap
    test eax, eax
    jnz .gpu_fail
    inc r12d
    jmp .res_loop
.resources_ready:
    ; Switch UI geometry for the prepared backings' render requests.
    mov eax, [disp_req_w]
    mov [display_width], eax
    mov eax, [disp_req_h]
    mov [display_height], eax
    inc dword [disp_mode_gen]
    mov dword [disp_render_index], 0
    mov byte [disp_render_phase], RENDER_NONE
    mov dword [disp_state], DS_RESIZE
    mov eax, DISPLAY_RESIZE_PENDING
    jmp .out
.ok:
    xor eax, eax
    jmp .out
.no_mem:
    mov rsi, msg_resize_nomem
    call serial_print
    mov eax, 2
    jmp .out
.alloc_fail:
    xor edi, edi
    xor esi, esi
    mov edx, [disp_new_map_count]
    call display_free_prepared
    mov rsi, msg_resize_map
    call serial_print
    mov eax, 2
    jmp .out
.image_fail:
    mov edi, r12d
    xor esi, esi
    mov edx, [disp_new_map_count]
    call display_free_prepared
    mov rsi, msg_resize_image
    call serial_print
    mov eax, 2
    jmp .out
.gpu_fail:
    lea rsi, [msg_resize_gpu]
    mov edi, 1
    call display_resize_rollback
    jmp .out
.invalid:
    mov eax, 1
    jmp .out
.busy:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Every prepared image has been rendered: upload, bind, retire the old mode,
; and adopt the new one.  -> eax 0 ok, 3 device
display_resize_commit:
    push rbx
    push r12
    push r13
    push r14
    push r15
.upload:
    cmp byte [disp_blob], 0
    jne .bind_blob
    xor r12d, r12d
.upload_loop:
    cmp r12d, [disp_image_count]
    jae .bind
    mov edi, [disp_next_res]
    add edi, r12d
    xor esi, esi
    xor edx, edx
    mov ecx, [disp_req_w]
    mov r8d, [disp_req_h]
    xor r9d, r9d
    call gpu_transfer
    test eax, eax
    jnz .gpu_fail
    inc r12d
    jmp .upload_loop
.bind_blob:
    xor edi, edi
    mov esi, [disp_next_res]
    xor edx, edx
    xor ecx, ecx
    mov r8d, [disp_req_w]
    mov r9d, [disp_req_h]
    call gpu_set_scanout_blob
    test eax, eax
    jnz .gpu_fail
    mfence
    jmp .bind_flushed
.bind:
    xor edi, edi
    mov esi, [disp_next_res]
    xor edx, edx
    xor ecx, ecx
    mov r8d, [disp_req_w]
    mov r9d, [disp_req_h]
    call gpu_set_scanout
    test eax, eax
    jnz .gpu_fail
.bind_flushed:
    mov edi, [disp_next_res]
    xor esi, esi
    xor edx, edx
    mov ecx, [disp_req_w]
    mov r8d, [disp_req_h]
    call gpu_flush
    test eax, eax
    jnz .gpu_fail
    ; old resources are no longer bound
    mov edi, [disp_res_a]
if defined BOOT_DIAGNOSTICS
    call display_test_unref
else
    call gpu_unref
end if
    test eax, eax
    jnz .gpu_fail
    cmp byte [disp_blob], 0
    je .old_resources_done
    mov edi, [disp_res_b]
    call gpu_unref
    test eax, eax
    jnz .gpu_fail
.old_resources_done:
    xor r12d, r12d
.free_old_images:
    cmp r12d, [disp_image_count]
    jae .free_old_maps
    mov rdi, [disp_images + r12*8]
    test rdi, rdi
    jz .old_img_next
    mov eax, [disp_bytes + r12*4]
    add eax, 4095
    shr eax, 12
    mov esi, eax
    call vmap_free
.old_img_next:
    inc r12d
    jmp .free_old_images
.free_old_maps:
    xor r12d, r12d
.free_map_loop:
    cmp r12d, 4
    jae .free_inflight
    mov rdi, [disp_maps + r12*8]
    test rdi, rdi
    jz .free_map_next
    mov esi, [disp_map_pages]
    call pmm_free_contig
.free_map_next:
    inc r12d
    jmp .free_map_loop
.free_inflight:
    mov rdi, [disp_inflight]
    test rdi, rdi
    jz .adopt
    mov esi, [disp_map_pages]
    call pmm_free_contig
.adopt:
    ; Copy the prepared image records and replace their embedded-plane links.
    xor r12d, r12d
.adopt_image:
    cmp r12d, [disp_image_count]
    jae .adopt_maps
    mov rax, [disp_new_images + r12*8]
    mov [disp_images + r12*8], rax
    imul rax, r12, IMG_SIZE
    lea rdi, [display_images + rax]
    lea rsi, [disp_new_recs + rax]
    mov ecx, IMG_SIZE / 8
    rep movsq
    ; image record pointer should point at the copied record
    sub rdi, IMG_SIZE
    mov [disp_image_recs + r12*8], rdi
    lea rax, [rdi + IMG_EMBED_PLANE]
    mov [rdi + IMG_PLANES], rax
    mov eax, [disp_new_bytes + r12*4]
    mov [disp_bytes + r12*4], eax
    inc r12d
    jmp .adopt_image
.adopt_maps:
    xor r12d, r12d
.adopt_map_loop:
    cmp r12d, 4
    jae .adopt_inflight
    mov rax, [disp_new_maps + r12*8]
    mov [disp_maps + r12*8], rax
    inc r12d
    jmp .adopt_map_loop
.adopt_inflight:
    mov rax, [disp_new_maps + 32]
    mov [disp_inflight], rax
    mov eax, [disp_new_map_pages]
    mov [disp_map_pages], eax
    mov eax, [disp_new_tiles_x]
    mov [disp_tiles_x], eax
    mov eax, [disp_new_tiles_y]
    mov [disp_tiles_y], eax
    mov eax, [disp_new_row_words]
    mov [disp_row_words], eax
    mov eax, [disp_new_map_words]
    mov [disp_map_words], eax
    mov eax, [disp_next_res]
    mov [disp_res_a], eax
    inc eax
    mov [disp_res_b], eax
    add dword [disp_next_res], 2
    ; both resources were rendered and uploaded
    xor r12d, r12d
.clear_live_maps:
    cmp r12d, 4
    jae .publish
    mov rdi, [disp_maps + r12*8]
    mov ecx, [disp_map_words]
    call map_clear
    inc r12d
    jmp .clear_live_maps
.publish:
    mov eax, [disp_req_w]
    mov [gpu_width], eax
    mov [display_width], eax
    shl eax, 2
    mov [gpu_pitch], eax
    mov eax, [disp_req_h]
    mov [gpu_height], eax
    mov [display_height], eax
    mov eax, [disp_req_w]
    imul eax, [disp_req_h]
    shl eax, 2
    mov [gpu_fb_size], eax
    mov dword [disp_state], DS_IDLE
    mov dword [disp_front], 0
    mov dword [disp_back], 1
    mov dword [disp_rebind_pending], 0
    mov dword [disp_current], 0
    mov dword [disp_target], 1
    mov eax, [disp_req_w]
    cmp [disp_cursor_x], eax
    jb .cx_ok
    dec eax
    mov [disp_cursor_x], eax
.cx_ok:
    mov eax, [disp_req_h]
    cmp [disp_cursor_y], eax
    jb .cy_ok
    dec eax
    mov [disp_cursor_y], eax
.cy_ok:
    mov edi, [disp_cursor_x]
    mov esi, [disp_cursor_y]
    call gpu_cursor_move
    xor eax, eax
    jmp .out
.gpu_fail:
    lea rsi, [msg_resize_gpu]
    mov edi, 1
    call display_resize_rollback
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = 1 when the device may hold prepared or bound state, rsi = failure
; message.  Restore the old geometry and release the prepared mode -> eax 3
display_resize_rollback:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r14, rsi
    mov r15d, edi
    mov dword [disp_state], DS_IDLE
    mov byte [disp_render_phase], RENDER_NONE
    mov eax, [disp_old_w]
    mov [display_width], eax
    mov eax, [disp_old_h]
    mov [display_height], eax
    test r15d, r15d
    jnz .reset_before_release
    ; A render failure before binding can keep the old device resources,
    ; but only if the device acknowledges release of all prepared ones.
    mov edi, [disp_image_count]
    mov esi, edi
    mov edx, [disp_new_map_count]
    call display_free_prepared
    test eax, eax
    jz .rollback_done
.reset_before_release:
    ; A device error can leave either scanout bound or any resource alive.
    ; gpu_reset returns only after transport acknowledgement has stopped DMA.
    ; The rebuilt old mode is re-rendered through DS_REBUILD requests.
    call gpu_reset
    mov r15d, eax
    mov edi, [disp_image_count]
    xor esi, esi
    mov edx, [disp_new_map_count]
    call display_free_prepared
    test r15d, r15d
    jnz .rollback_unavailable
    call display_rebuild_begin
    test eax, eax
    jz .rollback_done
.rollback_unavailable:
    call display_suspend
.rollback_done:
    mov rsi, r14
    call serial_print
    mov eax, 3
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
; Boot-check renderer: services the coordinator's render requests without
; the application.  It validates that each request names a concrete image
; whose tile grid matches the active geometry, logs the call, and fails on
; demand.  rdi = DRR record -> eax render status
display_test_fake_render:
    inc dword [disp_test_render_calls]
    mov rax, [rdi + DRR_IMAGE]
    test rax, rax
    jz .bad
    cmp qword [rdi + DRR_MAP], 0
    je .bad
    mov ecx, [rax + IMG_W]
    cmp ecx, [display_width]
    jne .bad
    add ecx, 31
    shr ecx, 5
    cmp ecx, [rdi + DRR_TILES_X]
    jne .bad
    mov ecx, [rax + IMG_H]
    cmp ecx, [display_height]
    jne .bad
    add ecx, 31
    shr ecx, 5
    cmp ecx, [rdi + DRR_TILES_Y]
    jne .bad
    cmp byte [disp_test_render_fail], 0
    jne .fail
    xor eax, eax
    ret
.bad:
    mov byte [disp_test_render_bad], 1
.fail:
    mov eax, 1
    ret

; Step the production present protocol with the boot-check renderer until no
; workspace request is queued and the coordinator is idle.
; -> eax 0 settled, 1 deadline exceeded
display_test_drive:
    push rbx
    call time_now_ns
    mov rbx, rax
.step:
    lea rdi, [disp_test_req]
    call display_present
    cmp eax, DISPLAY_NEED_RENDER
    jne .idle
    lea rdi, [disp_test_req]
    call display_test_fake_render
    mov edi, eax
    call display_render_done
    jmp .step
.idle:
    cmp byte [display_ready], 0
    je .settled
    cmp byte [disp_ws_pending], 0
    jne .wait
    cmp dword [disp_state], DS_IDLE
    je .settled
.wait:
    call time_now_ns
    sub rax, rbx
    cmp rax, 1000000000
    jae .late
    pause
    jmp .step
.settled:
    xor eax, eax
    pop rbx
    ret
.late:
    mov eax, 1
    pop rbx
    ret

; edi=width, esi=height -> eax workspace resize result, 0x100 when the
; protocol did not settle, or a request with a bad geometry was issued
display_test_resize:
    push rbx
    call display_resize_workspace
    test eax, eax
    jnz .out
    call display_test_drive
    test eax, eax
    jnz .stuck
    cmp byte [disp_test_render_bad], 0
    jne .stuck
    call display_resize_workspace_status
    jmp .out
.stuck:
    call display_resize_workspace_cancel
    mov eax, 0x100
.out:
    pop rbx
    ret

display_test_unref:
    cmp byte [disp_test_unref_fail], 0
    je gpu_unref
    mov byte [disp_test_unref_fail], 0
    mov eax, -1
    ret

; Run transactional resizes through the production present protocol, with
; the boot-check renderer servicing every render request.
display_self_test:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, [display_width]
    mov r12d, [display_height]
    mov dword [disp_test_render_calls], 0
    mov edi, 960
    mov esi, 600
    call display_test_resize
    test eax, eax
    jnz .fail1
    ; a resize renders each prepared image exactly once before commit
    mov eax, [disp_test_render_calls]
    cmp eax, [disp_image_count]
    jne .fail
    mov edi, ebx
    mov esi, r12d
    call display_test_resize
    test eax, eax
    jnz .fail2
    ; A prepared backing must not leak or replace the active scanout
    ; if the renderer fails.
    xor r13d, r13d
    mov r14d, [disp_res_a]
    mov byte [disp_test_render_fail], 1
    lea edi, [ebx - 16]
    mov esi, r12d
    call display_test_resize
    mov byte [disp_test_render_fail], 0
    cmp eax, 3
    jne .fail
    cmp [display_width], ebx
    jne .fail
    cmp [display_height], r12d
    jne .fail
    cmp [disp_res_a], r14d
    jne .fail
    ; Page tables may remain allocated for future mappings. Check the
    ; backing pages themselves rather than the aggregate free-page count.
.check_image:
    cmp r13d, [disp_image_count]
    jae .prepared_released
    mov r14, [disp_new_images + r13 * 8]
    test r14, r14
    jz .fail
    mov eax, [disp_new_bytes + r13 * 4]
    add eax, 4095
    and eax, -4096
    lea r15, [r14 + rax]
.check_backing:
    mov rdi, r14
    call vmap_phys_at
    test rax, rax
    jnz .fail
    add r14, 4096
    cmp r14, r15
    jb .check_backing
    inc r13d
    jmp .check_image
.prepared_released:
    ; Fail a retirement after the new scanout has been bound. Recovery
    ; must rebind the previous geometry and retain its original backing.
    mov r13, [disp_images]
    mov r14d, [disp_res_a]
    mov byte [disp_test_unref_fail], 1
    lea edi, [ebx - 16]
    mov esi, r12d
    call display_test_resize
    cmp eax, 3
    jne .fail
    cmp byte [disp_test_unref_fail], 0
    jne .fail
    cmp byte [display_ready], 0
    je .fail
    cmp [display_width], ebx
    jne .fail
    cmp [display_height], r12d
    jne .fail
    cmp [disp_images], r13
    jne .fail
    cmp [disp_res_a], r14d
    je .fail
    mov rdi, [disp_new_images]
    call vmap_phys_at
    test rax, rax
    jnz .fail
    ; An over-budget mode must be rejected without changing geometry.  Hold
    ; 4 MiB buddy blocks until free memory cannot back 8192x8192 images, so
    ; the admission check is exercised independently of guest RAM size.
    call disp_test_hold_memory
    mov edi, 8192
    mov esi, 8192
    call display_test_resize
    mov r15d, eax
    call disp_test_release_memory
    test r15d, r15d
    jz .fail3
    cmp [display_width], ebx
    jne .fail4
    cmp [display_height], r12d
    jne .fail4
    call display_calibrate
    ; Test the comparator with deterministic coefficients.  Hardware timing
    ; calibration remains available for production decisions, but timing noise
    ; must not make this semantic self-test flaky.
    mov r13, [disp_cal_byte256]
    mov r14, [disp_cal_cmd]
    mov qword [disp_cal_byte256], 256
    mov qword [disp_cal_cmd], 1000
    mov edi, 16
    mov esi, ebx
    imul esi, r12d
    shl esi, 1                       ; half-frame aggregate, not bytes per run
    call display_should_full
    test eax, eax
    jnz .fail5
    mov edi, 16
    mov esi, ebx
    imul esi, r12d
    shl esi, 2
    sub esi, 8000                    ; 15 additional requests cost more
    call display_should_full
    test eax, eax
    jz .fail6
    xor eax, eax
    jmp .restore_cost
.fail1:
    mov eax, 1
    jmp .out
.fail2:
    mov eax, 2
    jmp .out
.fail3:
    mov eax, 3
    jmp .out
.fail4:
    mov eax, 4
    jmp .out
.fail5:
    mov eax, 5
    jmp .restore_cost
.fail6:
    mov eax, 6
.restore_cost:
    mov [disp_cal_byte256], r13
    mov [disp_cal_cmd], r14
    jmp .out
.fail:
    mov eax, 7
.out:
    ; The boot-check renderer painted nothing; repaint through the real
    ; renderer on the next present.
    mov r15d, eax
    call display_damage_all
    mov eax, r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

if defined BOOT_DIAGNOSTICS
DISP_TEST_HELD_MAX = 512

; Allocate order-10 blocks into disp_test_held until fewer free pages remain
; than one 8192x8192 BGRX image set needs.
disp_test_hold_memory:
    push rbx
    mov dword [disp_test_held_count], 0
.more:
    call pmm_free_pages_count
    mov ecx, [disp_image_count]
    shl ecx, 16                      ; 8192 * 8192 * 4 / 4096 pages per image
    cmp eax, ecx
    jb .done
    mov ebx, [disp_test_held_count]
    cmp ebx, DISP_TEST_HELD_MAX
    jae .done
    mov edi, 10
    call buddy_alloc_order
    test rax, rax
    jz .done
    mov [disp_test_held + rbx * 8], rax
    inc dword [disp_test_held_count]
    jmp .more
.done:
    pop rbx
    ret

disp_test_release_memory:
    push rbx
.next:
    mov ebx, [disp_test_held_count]
    test ebx, ebx
    jz .done
    dec ebx
    mov [disp_test_held_count], ebx
    mov rdi, [disp_test_held + rbx * 8]
    shr rdi, 12
    mov esi, 10
    call buddy_free_order
    test eax, eax
    jnz .bad
    jmp .next
.bad:
    lea rsi, [msg_test_release]
    call panic
.done:
    pop rbx
    ret
end if

CURSOR_BLIT_FRAME = 2 * IMG_SIZE + BL_SIZE

; rdi=png dst, rsi=png cap, rdx=RGBA scratch, rcx=RGBA cap,
; r8=&out_len (u64) -> eax 0 ok / 1 error / 0x100 + CODEC_* encode error.
; The PNG is encoded on the executor (png_encode_plan/part/merge through
; parts_run, up to CAPTURE_PARTS parts); its work memory is one vmap run
; held only for the encode.  Task context.
CAPTURE_PARTS = 16
CAP_PNGE   = 0
CAP_RUN    = (CAP_PNGE + PNGE_SIZE + 15) and not 15
CAP_NODES  = CAP_RUN + ((PR_SIZE + 15) and not 15)
CAP_REMAIN = CAP_NODES + CAPTURE_PARTS * DAG_NODE_SIZE
CAP_BASE   = CAP_REMAIN + CAPTURE_PARTS * 4
CAP_PAGES  = CAP_BASE + 8
CAP_STRIDE = CAP_PAGES + 8
CAP_FRAME  = ((CAP_STRIDE + 8 + 15) and not 15) + 8   ; keeps calls aligned
display_capture_png_cursor:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    cmp byte [display_ready], 0
    je .fail
    mov r12, rdi                    ; png dst
    mov r13, rsi                    ; png cap
    mov r14, rdx                    ; RGBA scratch
    mov r15, rcx                    ; RGBA cap
    mov [rsp + 0], r8               ; out len
    mov eax, [display_width]
    mov ecx, [display_height]
    mov [rsp + 16], eax
    mov [rsp + 20], ecx
    imul eax, ecx
    shl eax, 2
    cmp rax, r15
    ja .fail
    cmp dword [disp_current], -1
    je .fail
    ; Scanout backings are tightly packed BGRX. Keep the live image
    ; immutable while compositing the cursor into the private copy.
    mov ecx, eax
    mov eax, [disp_current]
    mov rsi, [disp_images + rax*8]
    mov rdi, r14
    rep movsb

    mov rdi, [gpu_cursor_pixels]
    test rdi, rdi
    jz .convert
    ; Source-over the straight-RGBA 64x64 cursor onto the private BGRX copy
    ; through the shared 1:1 blit (clipped to the frame).
    sub rsp, CURSOR_BLIT_FRAME
    mov rdi, rsp                    ; destination image record
    mov rsi, r14
    mov edx, [display_width]
    mov ecx, [display_height]
    mov r8d, IMG_FMT_BGRX
    mov r9d, edx
    imul r9d, ecx
    shl r9, 2
    call image_init_packed
    test eax, eax
    jz .cursor_fail
    lea rdi, [rsp + IMG_SIZE]       ; cursor image record
    mov rsi, [gpu_cursor_pixels]
    mov edx, 64
    mov ecx, 64
    mov r8d, IMG_FMT_RGBA           ; memory bytes R,G,B,A, straight alpha
    mov r9d, 64 * 64 * 4
    call image_init_packed
    test eax, eax
    jz .cursor_fail
    call gpu_cursor_position
    sub eax, ecx
    sub edx, r8d
    lea rdi, [rsp + 2 * IMG_SIZE]
    mov [rdi + BL_DX], eax
    mov [rdi + BL_DY], edx
    mov [rdi + BL_DST], rsp
    lea rax, [rsp + IMG_SIZE]
    mov [rdi + BL_SRC], rax
    mov dword [rdi + BL_DW], 64
    mov dword [rdi + BL_DH], 64
    mov dword [rdi + BL_SX0], 0
    mov dword [rdi + BL_SY0], 0
    mov dword [rdi + BL_SX1], 64
    mov dword [rdi + BL_SY1], 64
    mov dword [rdi + BL_CX0], 0
    mov dword [rdi + BL_CY0], 0
    mov eax, [display_width]
    mov [rdi + BL_CX1], eax
    mov eax, [display_height]
    mov [rdi + BL_CY1], eax
    call image_blit
    add rsp, CURSOR_BLIT_FRAME
    test eax, eax
    jz .fail
    jmp .convert
.cursor_fail:
    add rsp, CURSOR_BLIT_FRAME
    jmp .fail
.convert:
    mov ecx, [display_width]
    imul ecx, [display_height]
    xor ebx, ebx
.convert_loop:
    cmp ebx, ecx
    jae .encode
    mov eax, [r14 + rbx*4]
    bswap eax                      ; BGRX -> XRGB in memory byte order
    shr eax, 8
    or eax, 0xFF000000             ; RGBA with opaque alpha
    mov [r14 + rbx*4], eax
    inc ebx
    jmp .convert_loop
.encode:
    sub rsp, CAP_FRAME
    lea rdi, [rsp + CAP_PNGE]
    xor eax, eax
    mov ecx, PNGE_SIZE / 8
    rep stosq
    mov [rsp + CAP_PNGE + PNGE_SRC], r14
    mov [rsp + CAP_PNGE + PNGE_DST], r12
    mov [rsp + CAP_PNGE + PNGE_DSTCAP], r13
    mov eax, [display_width]
    mov [rsp + CAP_PNGE + PNGE_WIDTH], eax
    shl eax, 2
    mov [rsp + CAP_PNGE + PNGE_STRIDE], rax
    mov eax, [display_height]
    mov [rsp + CAP_PNGE + PNGE_HEIGHT], eax
    mov dword [rsp + CAP_PNGE + PNGE_FORMAT], 1     ; RGBA8888
    mov ebx, [cpu_count]
    mov eax, CAPTURE_PARTS
    cmp ebx, eax
    cmova ebx, eax                  ; parts asked of the plan
    lea rdi, [rsp + CAP_PNGE]
    mov esi, ebx
    call png_encode_plan
    test eax, eax
    jnz .cap_done
    ; work: the shared work, then one part work per part
    mov rax, [rsp + CAP_PNGE + PT_PART_WORK]
    add rax, 63
    and rax, -64
    mov [rsp + CAP_STRIDE], rax
    imul rax, rbx
    mov rcx, [rsp + CAP_PNGE + PT_SHARED_WORK]
    add rcx, 63
    and rcx, -64
    add rax, rcx
    add rax, 4095
    shr rax, 12
    mov [rsp + CAP_PAGES], rax
    mov rdi, rax
    call vmap_alloc
    test rax, rax
    jz .cap_oom
    mov [rsp + CAP_BASE], rax
    mov [rsp + CAP_PNGE + PT_SHARED], rax
    lea rdi, [rsp + CAP_RUN]
    lea rcx, [rsp + CAP_PNGE]
    mov [rdi + PR_CTX], rcx
    mov qword [rdi + PR_PART], png_encode_part
    mov qword [rdi + PR_MERGE], png_encode_merge
    mov rcx, [rsp + CAP_PNGE + PT_SHARED_WORK]
    add rcx, 63
    and rcx, -64
    add rcx, rax
    mov [rdi + PR_WORK], rcx
    mov rcx, [rsp + CAP_STRIDE]
    mov [rdi + PR_STRIDE], rcx
    lea rcx, [rsp + CAP_NODES]
    mov [rdi + PR_NODES], rcx
    lea rcx, [rsp + CAP_REMAIN]
    mov [rdi + PR_REMAIN], rcx
    mov [rdi + PR_MAX], ebx
    call parts_run
    mov ebx, eax
    mov rdi, [rsp + CAP_BASE]
    mov rsi, [rsp + CAP_PAGES]
    call vmap_free
    mov eax, ebx
    test eax, eax
    jnz .cap_done
    mov rax, [rsp + CAP_PNGE + PNGE_OUTLEN]
    mov rcx, [rsp + CAP_FRAME]      ; &out_len
    mov [rcx], rax
    xor eax, eax
.cap_done:
    add rsp, CAP_FRAME
    test eax, eax
    jz .out
    jmp .png_fail
.cap_oom:
    add rsp, CAP_FRAME
    jmp .fail
.png_fail:
    add eax, 0x100
    jmp .out
.fail:
    mov eax, 1
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

if defined BOOT_DIAGNOSTICS
; Capture validation owns its workspace only until the boot check returns.
CAPTURE_TEST_W = 1920              ; default QEMU_GPU mode
CAPTURE_TEST_H = 1080
CAPTURE_TEST_RGBA = CAPTURE_TEST_W * CAPTURE_TEST_H * 4
CAPTURE_TEST_PAGES = (CAPTURE_TEST_RGBA * 2 + 4095) / 4096
display_capture_self_test:
    push rbx
    push r12
    sub rsp, 24
    mov edi, CAPTURE_TEST_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    mov rbx, rax
    mov rdi, rax
    mov esi, CAPTURE_TEST_RGBA
    lea rdx, [rbx + CAPTURE_TEST_RGBA]
    mov ecx, CAPTURE_TEST_RGBA
    lea r8, [rsp + 16]
    call display_capture_png_cursor
    mov r12d, eax
    test eax, eax
    jnz .release
    cmp dword [rsp + 16], 8
    jbe .fail
    cmp dword [rbx], 0x474E5089
    jne .fail
    ; The white cursor arrow starts at (0,0) in the boot capture.
    cmp dword [rbx + CAPTURE_TEST_RGBA], 0xFFFFFFFF
    jne .fail
    ; The last pixel is outside the boot cursor. Verify that the capture
    ; copied through the end of the packed backing and swapped R/B.
    mov edx, [display_width]
    imul edx, [display_height]
    mov ecx, [disp_current]
    mov rax, [disp_images + rcx*8]
    lea rsi, [rax + rdx*4 - 4]
    lea rdi, [rbx + CAPTURE_TEST_RGBA + rdx*4 - 4]
    mov al, [rsi + 2]
    cmp [rdi], al
    jne .fail
    mov al, [rsi + 1]
    cmp [rdi + 1], al
    jne .fail
    mov al, [rsi]
    cmp [rdi + 2], al
    jne .fail
    cmp byte [rdi + 3], 0xFF
    je .release
.fail:
    mov r12d, 2
.release:
    mov rdi, rbx
    mov esi, CAPTURE_TEST_PAGES
    call pmm_free_contig
    mov eax, r12d
    jmp .out
.oom:
    mov eax, 3
.out:
    add rsp, 24
    pop r12
    pop rbx
    ret

; Force the failed-device path and verify the coordinator rebuilds resources,
; re-rendering every image through the present protocol before rebinding.
display_recovery_self_test:
    push rbx
    mov ebx, [disp_res_a]
    mov dword [disp_test_render_calls], 0
    call gpu_test_fail
    call display_recover
    test eax, eax
    jnz .fail
    cmp dword [disp_state], DS_REBUILD
    jne .fail
    call display_test_drive
    test eax, eax
    jnz .fail
    cmp byte [display_ready], 0
    je .fail
    cmp byte [disp_test_render_bad], 0
    jne .fail
    mov eax, [disp_test_render_calls]
    cmp eax, [disp_image_count]
    jne .fail
    cmp [disp_res_a], ebx
    je .fail
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    ; The boot-check renderer painted nothing; repaint through the real
    ; renderer on the next present.
    mov ebx, eax
    call display_damage_all
    mov eax, ebx
    pop rbx
    ret
end if

; -> eax 1 when presentation or queue servicing has a concrete cause.
display_has_work:
    push rbx
    cmp byte [disp_suspended], 0
    jne .no
    cmp byte [display_ready], 0
    je .no
    cmp dword [disp_state], DS_IDLE
    jne .yes
    cmp byte [disp_ws_pending], 0
    jne .yes
    call gpu_config_pending_q
    test eax, eax
    jnz .yes
    call gpu_cursor_busy
    test eax, eax
    jnz .yes
    call gpu_has_completion
    test eax, eax
    jnz .yes
    xor ebx, ebx
.image:
    mov eax, ebx
    call display_image_has_damage
    test eax, eax
    jnz .yes
    inc ebx
    cmp ebx, 2
    jb .image
.no:
    xor eax, eax
    pop rbx
    ret
.yes:
    mov eax, 1
    pop rbx
    ret

section '.rodata'
msg_display_ready: db "display ready ", 0
msg_blob_path:     db "display path blob", 10, 0
msg_2d_path:       db "display path 2d", 10, 0
msg_stats_head:    db "display stats frames transfers bytes binds flushes render_tsc prep_tsc exec_tsc ", 0
msg_display_oom:   db "display: damage map allocation failed", 10, 0
msg_display_alloc: db "display: backing allocation failed", 10, 0
msg_display_gpu:   db "display: device setup failed", 10, 0
msg_display_render:db "display: render/upload failed", 10, 0
msg_display_fail:  db "display: presentation failed", 10, 0
msg_resize_nomem:  db "display: resize no memory", 10, 0
msg_resize_map:    db "display: resize map allocation failed", 10, 0
msg_resize_image:  db "display: resize image allocation failed", 10, 0
msg_resize_oom:    db "display: resize allocation failed", 10, 0
msg_resize_gpu:    db "display: resize device failure", 10, 0
if defined BOOT_DIAGNOSTICS
msg_test_release: db "display: test memory release failed", 10, 0
end if
msg_resize_render: db "display: resize render failed", 10, 0
msg_resize_keep:   db "display: resize not applied", 10, 0
msg_recover:       db "display: device reset", 10, 0
msg_recovered:     db "display: resources rebuilt", 10, 0
msg_suspended:     db "display: suspended after reset failure", 10, 0

section '.bss' writeable align 16
display_width:   rd 1
display_height:  rd 1
display_ready:   rb 1
disp_suspended:  rb 1
disp_blob:       rb 1
disp_stats_logged: rb 1
disp_render_logged: rb 1
disp_present_logged: rb 1
align 4
disp_tiles_x:    rd 1
disp_tiles_y:    rd 1
disp_row_words:  rd 1
disp_map_words:  rd 1
disp_state:      rd 1
disp_fail_stage: rd 1
disp_target:     rd 1
disp_current:    rd 1
disp_front:     rd 1
disp_back:      rd 1
disp_image_count: rd 1
disp_rebind_pending: rd 1
disp_upload_count: rd 1
disp_upload_partial: rd 1
disp_run_count:  rd 1
disp_cursor_x:   rd 1
disp_cursor_y:   rd 1
disp_bytes:      rd 2
disp_maps:       rq 4
disp_map_pages:  rd 1
disp_res_a:      rd 1
disp_res_b:      rd 1
disp_next_res:   rd 1
disp_mode_gen:   rd 1
disp_req_w:      rd 1
disp_req_h:      rd 1
disp_new_images: rq 2
disp_new_bytes:  rd 2
disp_new_maps:   rq 5
disp_new_map_pages: rd 1
disp_new_map_count: rd 1
disp_new_tiles_x: rd 1
disp_new_tiles_y: rd 1
disp_new_row_words: rd 1
disp_new_map_words: rd 1
disp_inflight:   rq 1
disp_images:     rq 2
disp_image_recs: rq 2
disp_upload_reqs: rq DISPLAY_MAX_RUNS
disp_bind_req:   rq 1
disp_flush_req:  rq 1
disp_req_out:    rq 1               ; caller's DRR record for this step
disp_render_tsc: rq 1               ; TSC when the outstanding request issued
disp_render_index: rd 1             ; image of a DS_RESIZE/DS_REBUILD render
disp_render_status: rd 1
disp_old_w:      rd 1               ; geometry restored by resize rollback
disp_old_h:      rd 1
disp_ws_w:       rd 1               ; queued workspace size
disp_ws_h:       rd 1
disp_ws_result:  rd 1
disp_render_phase: rb 1             ; RENDER_NONE/ISSUED/DONE
disp_resize_source: rb 1            ; RESIZE_SRC_*
disp_ws_pending: rb 1
disp_rebuild_report: rb 1           ; log completion of a device recovery
align 16
disp_rects:      rd DISPLAY_MAX_RUNS * 4
disp_runs_alt:   rd DISPLAY_MAX_RUNS * 4
disp_row_rects:  rd DISPLAY_MAX_TILES_X * 4
display_images:  rb 2 * IMG_SIZE
disp_new_recs:   rb 2 * IMG_SIZE
align 16
disp_stat_frames: rq 1
disp_stat_renders: rq 1
disp_stat_render_tsc: rq 1
disp_stat_transfers: rq 1
disp_stat_bytes: rq 1
disp_stat_binds: rq 1
disp_stat_flushes: rq 1
disp_cal_valid: rd 1
align 8
disp_cal_cmd: rq 1
disp_cal_byte256: rq 1
if defined BOOT_DIAGNOSTICS
disp_test_render_fail: rb 1
disp_test_unref_fail: rb 1
disp_test_render_bad: rb 1
align 4
disp_test_render_calls: rd 1
disp_test_held_count: rd 1
align 8
disp_test_held: rq DISP_TEST_HELD_MAX
align 8
disp_test_req:   rb DRR_SIZE
end if

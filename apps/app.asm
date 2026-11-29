; app.asm - native workspace shell and document operations.
;
; The shell is a direct caller of filesystem, clock, allocator and device
; routines.  It is not a process and does not use file descriptors, pipes or
; a serialized command protocol.

format ELF64
use64

include 'defs.inc'
include 'apps/build_cmds.inc'
include 'graphics.inc'
include 'system/lifecycle_coord.inc'
include 'runtime/lifecycle.inc'
include 'apps/app.inc'
include 'apps/access.inc'
include 'apps/command_table.inc'
include 'apps/media_cmds.inc'
include 'lib/compression/deflate.inc'
include 'lib/media/codec_png.inc'
include 'apps/player.inc'
include 'apps/backup_cmds.inc'
include 'lib/text/composition_u32.inc'
include 'apps/ime_cmds.inc'
include 'apps/net_cmds.inc'
include 'runtime/net/tcp.inc'
include 'runtime/net/dns.inc'
include 'runtime/net/net_req.inc'
include 'runtime/wait.inc'
include 'runtime/image_cache.inc'
include 'apps/catalog_cmds.inc'
include 'lib/input/mt_contact.inc'
include 'lib/input/pointer_map.inc'
include 'system/web_client.inc'
include 'lib/crypto/sha256.inc'
include 'lib/compression/brotli_decode.inc'
include 'lib/compression/zstd_encode.inc'
include 'lib/text/myers_diff_u8.inc'
include 'lib/text/kmp_u8.inc'
include 'lib/text/unicode_grapheme.inc'
include 'lib/text/piece_tree.inc'
include 'system/toolchain/toolchain.inc'
include 'apps/notebook.inc'
include 'lib/media/sniff.inc'

extrn serial_print
extrn serial_print_len
extrn serial_putc
extrn serial_hex32
extrn input_has_char
extrn input_get_char
extrn input_pointer_snapshot
extrn input_pointer_peek
extrn ui_pointer_position
extrn fs_create
extrn fs_write
extrn fs_replace
extrn display_capture_png_cursor
extrn disp_stat_frames
extrn disp_stat_renders
extrn disp_stat_render_tsc
extrn disp_stat_transfers
extrn disp_stat_bytes
extrn disp_stat_binds
extrn disp_stat_flushes
extrn render_prepare_tsc
extrn render_exec_tsc
extrn render_remote_tiles
extrn ui_palette_set
extrn ui_editor_set
extrn ui_take_action
extrn ui_take_click
extrn ui_take_wheel
extrn nb_init
extrn nb_ensure
extrn nb_current
extrn nb_record
extrn nb_switch
extrn nb_clear
extrn nb_poll
extrn nb_save
extrn nb_changed
extrn nb_index_of_name
extrn nb_open
extrn out_begin
extrn out_write
extrn out_embed
extrn out_md
extrn out_error
extrn out_end
extrn out_flush
extrn out_abandon
extrn nbv_init
extrn nbv_update
extrn nbv_scroll
extrn nbv_scroll_edge
extrn nbv_page
extrn nbv_set_prompt
extrn nbv_prompt_hit
extrn nbv_link
extrn nbv_player_action
extrn nbv_play_embed
extrn nbv_switch_away
extrn nbv_editor_open
extrn nbv_editor_close
extrn nbv_editor_set
extrn nbv_editor_hit
extrn nbv_editor_vmove
extrn nbv_editor_scroll
extrn mdoc_init
extrn mdoc_free
extrn mdoc_root
extrn mdoc_bytes
extrn mdoc_edit
extrn mdoc_read
extrn mdoc_load
extrn mdoc_undo
extrn mdoc_redo
extrn mdoc_scratch
extrn media_sniff
extrn paint_rect
extrn paint_blend
extrn paint_utf8_label
extrn ui_ctl_add
extrn display_width
extrn display_height
extrn ui_resize_workspace
extrn buddy_alloc_order
extrn pmm_free_contig
extrn vmap_alloc
extrn vmap_free
extrn png_encode
extrn display_damage_rect
extrn display_damage_all
extrn display_has_work
extrn ui_frame_seq
extrn fs_read
extrn ui_fs_op
extrn fs_find
extrn fs_delete_name
extrn fs_stat
extrn fs_list
extrn fs_scan_names
extrn fs_snapshot
extrn fs_snapshot_delete
extrn fs_restore
extrn fs_gc
extrn fs_check
extrn fs_sync
extrn fs_truncate
extrn fs_managed_sectors
extrn pci_found_blk
extrn pci_found_gpu
extrn pci_found_net
extrn pci_found_snd
extrn pci_found_rng
extrn pci_found_rtc
extrn pci_found_kbd
extrn pci_found_ptr
extrn fwcfg_count
extrn fwcfg_names
extrn fwcfg_sizes
extrn pvpanic_capability
extrn pci_found_pvpanic
extrn vmgenid_found
extrn vmgenid_guid
extrn blk_write_zeroes
extrn blk_discard
extrn blk_sectors
extrn snd_capture_ready
extrn snd_capture_read
extrn audio_capture_open
extrn audio_capture_stop
extrn player_start_tone
extrn net_tcp_state
extrn net_tcp_send
extrn smp_online
extrn net_tcp_read
extrn web_resp
extrn web_get_start
extrn web_get_step
extrn web_get_cancel
extrn net_request
extrn net_tcp_lock
extrn net_tcp_unlock
extrn app_net_transfer_start
extrn app_net_transfer_step
extrn app_net_transfer_cancel
extrn net_tcp_peek
extrn net_tcp_consume
extrn zstd_compress
extrn zstd_decompress
extrn myers_diff_u8
extrn kmp_u8_search
extrn app_tc_assemble
extrn app_tc_compose
extrn app_tc_build
extrn toolchain_disasm
extrn access_reset
extrn app_command_prefix
extrn app_media_analyze
extrn app_media_record_flac
extrn app_media_videoinfo
extrn app_media_video_sample
extrn app_media_video_sample_av2
extrn app_media_video_export
extrn app_media_trim_flac
extrn app_media_write_file
extrn app_backup_create
extrn app_backup_stats
extrn app_backup_restore
extrn app_backup_scrub
extrn app_snaps_list
extrn app_snaps
extrn composition_init
extrn app_ime_key
extrn app_ime_commit
extrn app_catalog_build
extrn app_catalog_lookup
extrn app_catalog_prefix
extrn app_catalog_work_bytes
extrn input_mt_snapshot
extrn input_gesture_snapshot
extrn access_shell_activate
extrn access_shell_add_spec
extrn access_bounds
extrn access_count
extrn access_next
extrn access_handle
extrn access_label
extrn access_role
extrn access_state
extrn access_set_state
extrn fs_space
extrn pmm_free_pages_count
extrn tlsf_bytes_used
extrn time_now_ns
extrn lifecycle_request_shutdown
extrn lifecycle_request_reboot
extrn lifecycle_request_suspend
extrn lifecycle_request_clone
extrn lifecycle_request_resume
extrn lifecycle_cancel
extrn lifecycle_recover
extrn lifecycle_status
extrn crypto_sha256
extrn rtc_wall_ns
extrn rng_bytes
extrn crypto_sha256_init
extrn cpu_caps
extrn crypto_sha256_update
extrn crypto_sha256_final
extrn pt_bytes
extrn pt_lines
extrn pt_read
extrn pt_line_start
extrn pt_line_of
extrn grapheme_state_init
extrn str_len
extrn str_eq
extrn hex_encode
extrn hex_decode
extrn grapheme_next
extrn grapheme_prev

public app_init
public app_poll

public palette_paint
LINE_MAX      = 16384
ARG_MAX       = 16
IO_BUF_SIZE   = 65536
ED_HISTORY    = 256
ED_HISTORY_BUDGET = 64 * 1024 * 1024
ED_WINDOW     = 512
MEDIA_SPAN_BYTES = 8 * 1024 * 1024
; beep and audio-mix-demo tones (apps/player.asm, played in the background)
BEEP_HZ          = 440
BEEP_MS          = 250
MIX_DEMO_HZ_LOW  = 440
MIX_DEMO_HZ_HIGH = 660
MIX_DEMO_MS      = 500
MEDIA_WORK_ORDER = 12
VID_RGBA_CAP  = 64 * 64 * 4    ; video-frame-export: up to 64x64 (the samples)
; image-sample: png_encode work for the 64x64 RGBA canvas (codec_png.inc)
IMG_WORK_SIZE = PNG_ENCODE_WORK_BASE + 64 * (64 * 4 + 1) + 64 * 4
; audio-stream-play phases and bounds.
SP_CONNECT    = 1
SP_HANDSHAKE  = 2
SP_READ       = 3
SP_CLOSING    = 4
SP_ABORTING   = 5
SP_CONNECT_NS = 3000000000
SP_IDLE_NS    = 20000000000
assert (4096 shl MEDIA_WORK_ORDER) = MEDIA_SPAN_BYTES * 2
HIST_MAX      = 8
ACTION_LINE_MAX = 512
DOCS_MAX      = 262144
HIST_LINE_MAX  = 512
SHELL_COMP_MAX = 64
APP_MODE_COMMANDS = 3
PALETTE_QUERY_MAX = 24
PALETTE_PAGE_MAX  = 8
PALETTE_PROMPT_LEN = palette_empty - palette_prefix - 1
PALETTE_ROW_CAP = 160
PALETTE_W     = 640
PALETTE_ROW_H = 24

; filesystem value offsets (mirror fs.asm)
OV_LEN        = 0
OV_TYPE       = 8
OV_COLL       = 12
OV_REV        = 16
OV_FLAGS      = 24
NV_ID         = 0
NV_LEN        = 8
NV_NAME       = 16

section '.text' executable
; app_init() -> eax 0, nonzero when the notebook view could not initialise
app_init:
    sub rsp, 8
    mov dword [shell_hist_sel], -1
    mov byte [shell_action_text], 0
    ; the banner is the serial log's; the canvas opens on notebook 1
    mov rsi, msg_banner
    call serial_print
    call nbv_init
    test eax, eax
    jnz .out
    call nb_init
    call shell_after_execute
    xor eax, eax
.out:
    add rsp, 8
    ret

; UI task, once per wake.  -> rax the absolute time_now_ns deadline at
; which app_poll must run again without an event, WAIT_FOREVER when none:
; the earliest of a pending command's step, the notebook view's frame
; clock (playing players) and a notebook's debounced save.
app_poll:
    push rbx
    push r12
    sub rsp, 8
    call nb_ensure                  ; the shown notebook is open
    cmp byte [app_frame_owed], 0
    je .owed
    mov byte [app_frame_armed], 1   ; a view update and present ran since
.owed:
    cmp qword [app_pending_step], 0
    jne .pending
    cmp byte [app_mode], 1
    jne .not_editor
    call editor_poll
    jmp .done
.not_editor:
    cmp byte [app_mode], APP_MODE_COMMANDS
    jne .loop
    call palette_poll
    jmp .done
.loop:
    call app_action_poll
    cmp qword [app_pending_step], 0
    jne .pending
    cmp byte [app_mode], 0
    jne .done
    call shell_click_poll
    call shell_wheel_poll
    call app_input_held             ; typed input after a finished command
    test eax, eax                   ;   waits for the frame showing it
    jnz .done
    call input_has_char
    test eax, eax
    jz .done
    call input_get_char
    cmp eax, -1
    je .done
    and eax, not INPUT_KEY_SHIFT
    mov edi, eax
    call shell_key
    cmp qword [app_pending_step], 0
    jne .pending
    cmp byte [app_mode], 0
    jne .done
    jmp .loop
.done:
    xor eax, eax                    ; next pass at once: a palette or editor
    cmp qword [app_pending_step], 0 ;   action started a command, or input
    jne .deadlines                  ;   waits for the frame of one that just
    cmp byte [app_frame_owed], 0    ;   finished (app_input_held)
    je .forever
    cmp byte [app_frame_armed], 0
    je .deadlines
.forever:
    mov rax, WAIT_FOREVER
    jmp .deadlines
.pending:
    call app_pending_poll
.deadlines:
    mov rbx, rax
    cmp byte [app_mode], 1
    je .saves                       ; the editor owns the canvas
    call nbv_update
    cmp rax, rbx
    jae .saves
    mov rbx, rax
.saves:
    call nb_poll
    cmp rax, rbx
    jae .out
    mov rbx, rax
.out:
    mov rax, rbx
    add rsp, 8
    pop r12
    pop rbx
    ret


include 'apps/command_palette.inc'

; rsi = NUL-terminated label of an activation, or 0: keep a copy (cut at
; SHELL_ACTION_MAX - 1 bytes) for `shell state`.  Control labels are
; borrowed from ui_task's label pools, which the frames after their sync
; reuse.
SHELL_ACTION_MAX = 256
app_keep_action_label:
    lea rdi, [shell_action_text]
    test rsi, rsi
    jz .end
    mov ecx, SHELL_ACTION_MAX - 1
.copy:
    lodsb
    test al, al
    jz .end
    stosb
    dec ecx
    jnz .copy
.end:
    mov byte [rdi], 0
    ret

; Consume one semantic activation: the palette button, a notebook digit, a
; link, a run cell, a player control, a command control.
app_action_poll:
    push rbx
    sub rsp, 16
    cmp byte [app_action_deferred], 0
    je .take
    mov byte [app_action_deferred], 0 ; an `access do` activation
    jmp .have
.take:
    lea rdi, [app_action]
    call ui_take_action
    test eax, eax
    jz .done
.have:
    mov rsi, [app_action + AR_LABEL]
    call app_keep_action_label
    cmp byte [app_mode], 0
    jne .done
    mov eax, [app_action + AR_OP]
    cmp eax, ACCESS_OP_PALETTE
    je .palette
    cmp eax, ACCESS_OP_RUN
    je .run
    mov rax, [app_action + AR_PAYLOAD]
    mov rcx, rax
    shr rcx, CTL_KIND_SHIFT
    cmp ecx, CTL_NOTEBOOK
    je .notebook
    cmp ecx, CTL_LINK
    je .link
    cmp ecx, CTL_RUN
    je .link
    cmp ecx, CTL_PLAY
    jb .done
    cmp ecx, CTL_VOLUME
    ja .done
    ; player control at the pointer's x
    lea rdi, [rsp]
    call ui_pointer_position
    mov rax, [app_action + AR_PAYLOAD]
    mov rdi, rax
    shr rdi, CTL_KIND_SHIFT
    mov esi, eax
    mov edx, [rsp]
    call nbv_player_action
    jmp .done
.palette:
    call palette_open
    jmp .done
.notebook:
    mov edi, eax
    and edi, 0xFF
    call app_notebook_switch
    jmp .done
.link:
    mov edi, eax                    ; block id
    shr rax, 32
    mov esi, eax
    and esi, 0xFFFFFF
    call nbv_link
    test rax, rax
    jz .done
    cmp ecx, BLK_RUN
    je .copy_line
    ; a link: http(s) targets are fetched, document paths opened
    mov rdi, rax
    mov esi, edx
    call app_open_target
    jmp .done
.copy_line:
    cmp edx, LINE_MAX - 1
    jbe .line_len
    mov edx, LINE_MAX - 1
.line_len:
    mov rsi, rax
    lea rdi, [line_buf]
    mov ecx, edx
    rep movsb
    mov byte [rdi], 0
    mov [line_len], edx
    mov [shell_pos], edx
    mov dword [shell_hist_sel], -1
    call shell_render
    jmp .done
.run:
    mov rsi, [app_action + AR_PAYLOAD]
    test rsi, rsi
    jz .done
    call app_run_action
    cmp eax, APP_PENDING
    je .done                        ; the prompt waits for the command
    call app_command_finished       ; typed input then waits for its frame
.done:
    add rsp, 16
    pop rbx
    ret

; edi = digit: show notebook d (its state is kept; the left one is saved
; and its players paused).
app_notebook_switch:
    push rbx
    mov ebx, edi
    call nb_current
    cmp eax, ebx
    je .same
    mov edi, eax
    call nbv_switch_away
    mov edi, ebx
    call nb_switch
    test eax, eax
    jz .switched
    mov rsi, msg_notebook_fail
    call serial_print
    jmp .out
.switched:
    call display_damage_all         ; the strip and the canvas change
    mov rsi, msg_notebook_shown
    call serial_print
    lea eax, [rbx + '0']
    call serial_putc
    mov al, 10
    call serial_putc
.same:
    call shell_render
.out:
    pop rbx
    ret

; rdi = target bytes (NUL-terminated copy), esi = length: open a clicked
; link.  A document path runs `open <path>` as a command cell (its embed or
; Markdown preview is appended to the notebook).  A web URL cannot be run
; directly: `fetch-https` takes a resolved address and a CA document, which
; a URL does not name, so the URL is reported as output for the user.
app_open_target:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    cmp r12d, 7
    jb .path
    cmp dword [rbx], 'http'
    jne .path
    mov rsi, msg_web_link
    call app_print
    mov rdi, rbx
    mov esi, r12d
    call out_write
    mov al, 10
    call app_putc
    call out_end
    jmp .out
.path:
    lea rdi, [line_buf]
    mov rsi, msg_open_prefix
.prefix:
    lodsb
    test al, al
    jz .prefixed
    stosb
    jmp .prefix
.prefixed:
    mov rsi, rbx
    mov ecx, r12d
    lea rax, [line_buf + LINE_MAX - 1]
    sub rax, rdi
    cmp rcx, rax
    jbe .copy
    mov rcx, rax
.copy:
    rep movsb
    mov byte [rdi], 0
    lea rax, [line_buf]
    sub rdi, rax
    mov [line_len], edi
    mov [shell_pos], edi
    call shell_accept_line
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; RSI borrows a static {descriptor, optional first argument} record.
app_run_action:
    mov rdx, [rsi + 8]
    mov rsi, [rsi]
    jmp app_execute.enter

; ----------------------------------------------------------- line editor ---
; The live prompt is the notebook's last block: "$ " and the line, laid out
; by the notebook view in Victor Mono 14 px through the paragraph engine,
; caret from para_caret (apps/notebook_view.asm nbv_set_prompt).
shell_render:
    mov rdi, line_buf
    mov esi, [line_len]
    mov edx, [shell_pos]
    jmp nbv_set_prompt

; The command finished (or none ran): close its output, report a failure
; status on its cell, and draw a fresh prompt.
shell_after_execute:
    sub rsp, 8
    call app_command_end
    mov dword [line_len], 0
    mov dword [shell_pos], 0
    mov dword [shell_hist_sel], -1
    cmp byte [app_mode], 1
    je .done
    cmp byte [app_mode], APP_MODE_COMMANDS
    je .render
    mov rsi, msg_prompt
    call serial_print
.render:
    call shell_render
.done:
    add rsp, 8
    ret

; Close the running command's output; a failed status marks its cell.
app_command_end:
    cmp byte [app_cmd_running], 0
    je .done
    mov byte [app_cmd_running], 0
    sub rsp, 8
    mov edi, [shell_result + SR_STATUS]
    test edi, edi
    jz .end
    xor esi, esi
    call out_error
.end:
    call out_end
    add rsp, 8
.done:
    ret

shell_accept_line:
    sub rsp, 8
    mov eax, [line_len]
    mov byte [line_buf + rax], 0
    test eax, eax
    jz .no_hist
    call shell_hist_push
.no_hist:
    ; The echo and its newline are one serial write, so the line is whole on
    ; the wire whatever its length (platform/console.asm).
    mov ecx, [line_len]
    mov byte [line_buf + rcx], 10
    inc ecx
    mov rsi, line_buf
    call serial_print_len
    mov ecx, [line_len]
    mov byte [line_buf + rcx], 0
    test ecx, ecx
    jz .execute
    ; the command cell and its (empty) output block
    mov rdi, line_buf
    mov esi, ecx
    call out_begin
    mov byte [app_cmd_running], 1
    ; keep following the bottom while the command writes
    call nb_current
    mov edi, eax
    call nb_record
    mov byte [rax + NB_FOLLOW], 1
.execute:
    call app_execute
    cmp eax, APP_PENDING
    je .pending                     ; the prompt waits for the command
    call app_command_finished       ; typed input then waits for its frame
.pending:
    add rsp, 8
    ret

shell_hist_push:
    mov eax, [shell_hist_count]
    test eax, eax
    jz .store
    mov ecx, [shell_hist_head]
    test ecx, ecx
    jz .newest
    dec ecx
.newest:
    imul ecx, HIST_LINE_MAX + 1
    lea rsi, [shell_hist + rcx]
    lea rdi, [line_buf]
    call str_eq
    test eax, eax
    jnz .done
.store:
    mov eax, [shell_hist_head]
    imul eax, HIST_LINE_MAX + 1
    lea rdi, [shell_hist + rax]
    lea rsi, [line_buf]
    mov ecx, [line_len]
    cmp ecx, HIST_LINE_MAX
    jbe .copy_ready
    mov ecx, HIST_LINE_MAX
.copy_ready:
    rep movsb
    mov byte [rdi], 0
    mov eax, [shell_hist_head]
    inc eax
    cmp eax, HIST_MAX
    jb .head_ok
    xor eax, eax
.head_ok:
    mov [shell_hist_head], eax
    mov eax, [shell_hist_count]
    cmp eax, HIST_MAX
    jae .done
    inc eax
    mov [shell_hist_count], eax
.done:
    ret

; edi = index, 0 = newest
shell_hist_load:
    push rbx
    mov ebx, edi
    mov eax, [shell_hist_head]
    sub eax, ebx
    sub eax, 1
    add eax, HIST_MAX
    xor edx, edx
    mov ecx, HIST_MAX
    div ecx
    imul edx, HIST_LINE_MAX + 1
    lea rdi, [shell_hist + rdx]
    call str_len
    cmp eax, LINE_MAX - 1
    jbe .len_ok
    mov eax, LINE_MAX - 1
.len_ok:
    mov [line_len], eax
    mov [shell_pos], eax
    lea rsi, [shell_hist + rdx]
    lea rdi, [line_buf]
    mov ecx, eax
    inc ecx
    rep movsb
    pop rbx
    ret

shell_insert:                       ; ebx = byte to insert at the caret
    push r12
    mov r12d, ebx
    mov eax, [line_len]
    cmp eax, LINE_MAX - 1
    jae .out
    mov ecx, [shell_pos]
    cmp ecx, eax
    ja .out
    sub eax, ecx
    test eax, eax
    jz .store
    lea rdi, [line_buf + rcx + 1]
    lea rsi, [line_buf + rcx]
    add rdi, rax
    add rsi, rax
    dec rdi
    dec rsi
    mov rcx, rax
    std
    rep movsb
    cld
.store:
    mov eax, [shell_pos]
    mov [line_buf + rax], r12b
    inc eax
    mov [shell_pos], eax
    inc dword [line_len]
.out:
    pop r12
    ret

shell_delete_before:
    mov eax, [shell_pos]
    test eax, eax
    jz .done
    dec eax
    mov [shell_pos], eax
    lea rdi, [line_buf + rax]
    lea rsi, [line_buf + rax + 1]
    mov ecx, [line_len]
    sub ecx, [shell_pos]
    test ecx, ecx
    jz .shorten
    rep movsb
.shorten:
    dec dword [line_len]
.done:
    ret

shell_delete_at:
    mov eax, [shell_pos]
    cmp eax, [line_len]
    jae .done
    lea rdi, [line_buf + rax]
    lea rsi, [line_buf + rax + 1]
    mov ecx, [line_len]
    sub ecx, eax
    dec ecx
    test ecx, ecx
    jz .shorten
    rep movsb
.shorten:
    dec dword [line_len]
.done:
    ret

; A press on the prompt moves the caret to the cluster under it.
shell_click_poll:
    sub rsp, 8
    call ui_take_click
    test eax, eax
    jz .done
    mov edi, edx
    mov esi, ecx
    call nbv_prompt_hit
    test eax, eax
    js .done
    cmp eax, [line_len]
    jbe .set
    mov eax, [line_len]
.set:
    mov [shell_pos], eax
    call shell_render
.done:
    add rsp, 8
    ret

; Wheel detents scroll the notebook 3 lines (20 px each) per detent.
shell_wheel_poll:
    sub rsp, 8
    call ui_take_wheel
    test eax, eax
    jz .done
    neg eax                         ; away from the user = towards the top
    imul eax, VW_WHEEL_STEP
    movsxd rdi, eax
    call nbv_scroll
.done:
    add rsp, 8
    ret

shell_key:                          ; edi = input key
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    ; Super+digit shows notebook d
    mov eax, ebx
    and eax, not 0xFF
    cmp eax, INPUT_KEY_SUPER
    jne .not_super
    mov eax, ebx
    and eax, 0xFF
    sub eax, '0'
    cmp eax, 9
    ja .out
    mov edi, eax
    call app_notebook_switch
    jmp .out
.not_super:
    cmp ebx, INPUT_KEY_PAGE_UP
    je .page_up
    cmp ebx, INPUT_KEY_PAGE_DOWN
    je .page_down
    cmp ebx, INPUT_KEY_CTRL or 0x105
    je .top_key
    cmp ebx, INPUT_KEY_CTRL or 0x106
    je .bottom_key
    cmp ebx, 0x101
    je .up
    cmp ebx, 0x102
    je .down
    cmp ebx, 0x103
    je .left
    cmp ebx, 0x104
    je .right
    cmp ebx, 0x105
    je .home
    cmp ebx, 0x106
    je .end
    cmp ebx, 0x107
    je .delete
    cmp ebx, 13
    je .enter
    cmp ebx, 10
    je .enter
    cmp ebx, 8
    je .backspace
    cmp ebx, 127
    je .backspace
    cmp ebx, 9
    je .tab
    cmp ebx, 27
    je .cancel
    cmp ebx, 3
    je .cancel
    cmp ebx, 16
    je .commands
    cmp ebx, INPUT_KEY_CTRL or 'p'
    je .commands
    cmp ebx, INPUT_KEY_CTRL or 'a'
    je .ctrl_a
    cmp ebx, INPUT_KEY_CTRL or 'e'
    je .ctrl_e
    cmp ebx, INPUT_KEY_CTRL or 'k'
    je .ctrl_k
    cmp ebx, INPUT_KEY_CTRL or 'u'
    je .ctrl_u
    cmp ebx, INPUT_KEY_CTRL or 'c'
    je .cancel
    cmp ebx, 32
    jb .out
    cmp ebx, 126
    ja .out
    call shell_insert
    call shell_render
    jmp .out
.left:
    cmp dword [shell_pos], 0
    je .out
    dec dword [shell_pos]
    call shell_render
    jmp .out
.right:
    mov eax, [shell_pos]
    cmp eax, [line_len]
    jae .out
    inc eax
    mov [shell_pos], eax
    call shell_render
    jmp .out
.home:
    mov dword [shell_pos], 0
    call shell_render
    jmp .out
.end:
    mov eax, [line_len]
    mov [shell_pos], eax
    call shell_render
    jmp .out
.backspace:
    call shell_delete_before
    call shell_render
    jmp .out
.delete:
    call shell_delete_at
    call shell_render
    jmp .out
.commands:
    call palette_open
    jmp .out
.ctrl_a:
    mov dword [shell_pos], 0
    call shell_render
    jmp .out
.ctrl_e:
    mov eax, [line_len]
    mov [shell_pos], eax
    call shell_render
    jmp .out
.ctrl_k:
    mov eax, [shell_pos]
    mov [line_len], eax
    call shell_render
    jmp .out
.ctrl_u:
    mov dword [line_len], 0
    mov dword [shell_pos], 0
    call shell_render
    jmp .out
.cancel:
    mov dword [line_len], 0
    mov dword [shell_pos], 0
    mov dword [shell_hist_sel], -1
    call shell_render
    jmp .out
.page_up:
    mov edi, -1
    call nbv_page
    jmp .out
.page_down:
    mov edi, 1
    call nbv_page
    jmp .out
.top_key:
    xor edi, edi                    ; Ctrl+Home: the notebook's top
    call nbv_scroll_edge
    jmp .out
.bottom_key:
    mov edi, 1                      ; Ctrl+End: the bottom
    call nbv_scroll_edge
    jmp .out
.enter:
    call shell_accept_line
    jmp .out
.up:
    mov eax, [shell_hist_count]
    test eax, eax
    jz .out
    cmp dword [shell_hist_sel], -1
    jne .up_next
    lea rdi, [shell_saved]
    lea rsi, [line_buf]
    mov ecx, [line_len]
    cmp ecx, HIST_LINE_MAX
    jbe .saved_ready
    mov ecx, HIST_LINE_MAX
.saved_ready:
    rep movsb
    mov byte [rdi], 0
    mov dword [shell_hist_sel], 0
    jmp .up_load
.up_next:
    mov eax, [shell_hist_sel]
    inc eax
    cmp eax, [shell_hist_count]
    jae .out
    mov [shell_hist_sel], eax
.up_load:
    mov edi, [shell_hist_sel]
    call shell_hist_load
    call shell_render
    jmp .out
.down:
    cmp dword [shell_hist_sel], -1
    je .out
    mov eax, [shell_hist_sel]
    test eax, eax
    jz .restore_saved
    dec eax
    jmp .down_load
.restore_saved:
    mov dword [shell_hist_sel], -1
    lea rdi, [shell_saved]
    call str_len
    mov [line_len], eax
    mov [shell_pos], eax
    lea rsi, [shell_saved]
    lea rdi, [line_buf]
    inc eax
    mov ecx, eax
    rep movsb
    call shell_render
    jmp .out
.down_load:
    mov [shell_hist_sel], eax
    mov edi, eax
    call shell_hist_load
    call shell_render
    jmp .out
.tab:
    mov eax, [shell_pos]
    test eax, eax
    jz .out
    mov edx, eax
    dec edx
.token_scan:
    test edx, edx
    jz .token_start
    mov al, [line_buf + rdx]
    cmp al, ' '
    je .token_found
    cmp al, 9
    je .token_found
    dec edx
    jmp .token_scan
.token_found:
    inc edx
.token_start:
    test edx, edx
    jnz .out
    mov ecx, [shell_pos]
    test ecx, ecx
    jz .out
    cmp ecx, 255
    jbe .token_ready
    mov ecx, 255
.token_ready:
    lea rdi, [shell_token]
    lea rsi, [line_buf + rdx]
    rep movsb
    mov byte [rdi], 0
    lea rdi, [shell_cmd_table]
    mov esi, SHELL_CMD_COUNT
    lea rdx, [shell_token]
    lea rcx, [shell_comp]
    mov r8d, SHELL_COMP_MAX
    call app_command_prefix
    test eax, eax
    jnz .out
    mov [shell_comp_count], edx
    test edx, edx
    jz .out
    cmp edx, 1
    je .complete_one
    mov r12d, [shell_comp_count]
    mov r13, [shell_comp + CMDR_NAME]
    mov rdi, r13
    call str_len
    mov r14d, eax
    xor r15d, r15d
.lcp_loop:
    cmp r15d, r12d
    jae .lcp_done
    mov eax, r15d
    imul eax, CMDR_SIZE
    mov rbx, [shell_comp + rax + CMDR_NAME]
    xor ecx, ecx
.lcp_cmp:
    cmp ecx, r14d
    jae .lcp_next
    mov al, [r13 + rcx]
    cmp al, [rbx + rcx]
    jne .lcp_trunc
    inc ecx
    jmp .lcp_cmp
.lcp_trunc:
    mov r14d, ecx
.lcp_next:
    inc r15d
    jmp .lcp_loop
.lcp_done:
    mov eax, [shell_pos]
    cmp r14d, eax
    jbe .print_matches
    mov rsi, r13
    mov ecx, r14d
    call shell_complete_token
.print_matches:
    ; the candidates are output of no command: their own output block
    mov al, 10
    call app_putc
    xor r15d, r15d
.print_loop:
    cmp r15d, [shell_comp_count]
    jae .print_done
    mov eax, r15d
    shl eax, 4
    mov rsi, [shell_comp + rax + CMDR_NAME]
    call app_print
    mov rsi, msg_tab_sep
    call app_print
    inc r15d
    jmp .print_loop
.print_done:
    mov al, 10
    call app_putc
    call out_end
    mov rsi, msg_prompt
    call serial_print
    call shell_render
    jmp .out
.complete_one:
    mov rdi, [shell_comp + CMDR_NAME]
    call str_len
    mov ecx, eax
    mov rsi, [shell_comp + CMDR_NAME]
    call shell_complete_token
    call shell_render
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rsi = canonical name or common prefix, ecx = its length. Replace only
; argv[0], shifting any existing arguments once in the appropriate direction.
shell_complete_token:
    mov r8d, ecx
    mov r9, rsi
    mov r10d, [line_len]
    xor edx, edx
.scan:
    cmp edx, r10d
    jae .suffix
    mov al, [line_buf + rdx]
    cmp al, ' '
    je .suffix
    cmp al, 9
    je .suffix
    inc edx
    jmp .scan
.suffix:
    mov ecx, r10d
    sub ecx, edx
    lea r11d, [r8d + ecx]
    cmp r11d, LINE_MAX - 1
    ja .done
    cmp r8d, edx
    je .name
    jb .left
    test ecx, ecx
    jz .name
.right:
    dec r10d
    mov al, [line_buf + r10]
    mov [line_buf + r8 + rcx - 1], al
    dec ecx
    jnz .right
    jmp .name
.left:
    lea rsi, [line_buf + rdx]
    lea rdi, [line_buf + r8]
    rep movsb
.name:
    mov ecx, r8d
    mov rsi, r9
    lea rdi, [line_buf]
    rep movsb
    mov byte [line_buf + r11], 0
    mov [line_len], r11d
    mov [shell_pos], r8d
.done:
    ret

; Split the current invocation in place. EAX is the token count, or -1
; when the invocation exceeds the argument record's capacity.
app_tokenize:
    lea rsi, [line_buf]
    lea rdi, [argv]
    xor ecx, ecx                       ; argc
    mov r8, rdi
.skip:
    mov al, [rsi]
    cmp al, ' '
    je .sep
    cmp al, 9
    je .sep
    test al, al
    jz .done
    cmp ecx, ARG_MAX
    jae .overflow
    mov [r8 + rcx*8], rsi
    inc ecx
.token:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, ' '
    je .endtok
    cmp al, 9
    je .endtok
    inc rsi
    jmp .token
.endtok:
    mov byte [rsi], 0
    inc rsi
    jmp .skip
.sep:
    inc rsi
    jmp .skip
.done:
    mov eax, ecx
    ret
.overflow:
    mov eax, -1
    ret

app_execute:
    xor esi, esi
.enter:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rsi
    mov eax, [shell_result + SR_STATUS]
    mov [shell_prev_status], eax
    mov eax, [shell_result + SR_ID]
    mov [shell_prev_id], eax
    mov dword [shell_result + SR_STATUS], 0
    mov dword [shell_result + SR_ID], 0
    mov eax, [line_len]
    mov [shell_result + SR_LEN], eax
    lea rax, [argv]
    mov [shell_result + SR_PAYLOAD], rax
    test r13, r13
    jnz .native_action
    call app_tokenize
    test eax, eax
    jz .done
    js .usage
    mov r12d, eax
    lea rax, [argv]
    mov rbx, [rax]
    mov rdi, rbx
    call shell_lookup
    test rax, rax
    jz .unknown
    jmp .dispatch

.native_action:
    ; a control runs its operation as a command cell: "name[ argument]"
    mov rbx, r13
    mov rsi, [rbx + CMD_NAME]
    mov [argv], rsi
    mov [argv + 8], rdx
    mov r12d, 1
    lea rdi, [action_line]
    call .action_copy
    cmp qword [argv + 8], 0
    je .action_end
    inc r12d
    mov al, ' '
    stosb
    mov rsi, [argv + 8]
    call .action_copy
.action_end:
    mov byte [rdi], 10
    lea rsi, [action_line]
    mov rcx, rdi
    sub rcx, rsi
    push rcx
    inc ecx
    call serial_print_len
    pop rsi
    lea rdi, [action_line]
    call out_begin
    mov byte [app_cmd_running], 1
    mov dword [shell_result + SR_LEN], 0
    mov dword [shell_pos], 0
    mov rax, rbx
    mov rbx, [argv]
.dispatch:
    mov rdx, rax
    mov eax, [rdx + CMD_ID]
    mov [shell_result + SR_ID], eax
    movsxd rax, dword [rdx + CMD_HANDLER]
    lea rdx, [app_execute]
    add rax, rdx
    jmp rax

; rsi = NUL string copied to rdi (bounded by action_line)
.action_copy:
    lodsb
    test al, al
    jz .action_copied
    lea rcx, [action_line + ACTION_LINE_MAX - 2]
    cmp rdi, rcx
    jae .action_copy
    stosb
    jmp .action_copy
.action_copied:
    ret

.unknown:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_unknown
    call app_print
    jmp .done

.help:
    cmp r12d, 1
    je .help_all
    cmp r12d, 2
    jne .usage
    mov rdi, [argv + 8]
    call shell_lookup
    test rax, rax
    jz .unknown
    mov r13, rax
    mov rsi, [r13 + CMD_NAME]
    call app_print
    mov rsi, [r13 + CMD_SYNTAX]
    call app_print
    mov al, 10
    call app_putc
    jmp .done
.help_all:
    lea r13, [empty_str]
    jmp .cmds_prefix
.commands:
    call palette_open
    jmp .done
.ver:
    mov rsi, msg_version
    call app_print
    jmp .done
.shell_state:
    mov rsi, msg_shell_state
    call app_print
    mov edi, [shell_result + SR_LEN]
    call app_put_dec
    mov rsi, msg_shell_pos
    call app_print
    mov edi, [shell_pos]
    call app_put_dec
    mov rsi, msg_shell_hist
    call app_print
    mov edi, [shell_hist_count]
    call app_put_dec
    mov rsi, msg_shell_status
    call app_print
    mov edi, [shell_prev_status]
    call app_put_dec
    mov rsi, msg_shell_id
    call app_print
    mov edi, [shell_prev_id]
    call app_put_dec
    mov rsi, msg_shell_action
    call app_print
    lea rsi, [shell_action_text]
    cmp byte [rsi], 0
    jne .shell_action_label
    lea rsi, [shell_none]
.shell_action_label:
    call app_print
    mov al, 10
    call app_putc
    jmp .done
.documents:
    ; a Markdown table: linked name, size, sniffed type
    lea rdi, [docs_md]
    mov rsi, msg_docs_header
.docs_header:
    lodsb
    test al, al
    jz .docs_scan
    stosb
    jmp .docs_header
.docs_scan:
    lea rax, [docs_md]
    sub rdi, rax
    mov [docs_len], rdi
    mov byte [docs_truncated], 0
    mov rdi, docs_list_cb
    xor esi, esi
    call fs_list
    test eax, eax
    js .ioerr
    lea rdi, [docs_md]
    mov rsi, [docs_len]
    call out_md
    cmp byte [docs_truncated], 0
    je .done
    mov rsi, msg_docs_truncated
    call app_print
    jmp .done
.read_document:
    cmp r12d, 2
    jb .usage
    cmp r12d, 4
    ja .usage
    xor r13d, r13d
    mov r14d, IO_BUF_SIZE
    cmp r12d, 2
    je .read_lookup
    mov rdi, [argv + 16]
    call app_parse_token_u64
    jc .usage
    mov r13, rax
    cmp r12d, 3
    je .read_lookup
    mov rdi, [argv + 24]
    call app_parse_token_u64
    jc .usage
    test rax, rax
    jz .usage
    cmp rax, IO_BUF_SIZE
    ja .usage
    mov r14d, eax
.read_lookup:
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    ; rsi still name
    call fs_find
    test rax, rax
    jz .notfound
    mov rdi, rax
    mov rsi, r13
    lea rdx, [io_buf]
    mov ecx, r14d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, 0
    jl .ioerr
    ; a Markdown document (".md") is rendered; other text is plain output
    mov rbx, rax
    mov rdi, [argv + 8]
    call app_is_markdown_name
    lea rdi, [io_buf]
    mov rsi, rbx
    test eax, eax
    jz .read_plain
    call out_md
    jmp .done
.read_plain:
    call out_write
    jmp .done
.create_document:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov ebx, eax
    cmp ebx, 24
    ja .name_too_long
    mov edi, 1
    mov rsi, r13
    mov edx, ebx
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jz .create_data
    mov rsi, msg_exists
    call app_print
    jmp .done
.name_too_long:
    mov rsi, msg_name_long
    call app_print
    jmp .done
.create_data:
    cmp r12d, 3
    jb .created
    mov edi, r12d
    call join_document_text
    mov r13d, eax
    test r13d, r13d
    jz .created
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, r13d
    lea r9, [ui_fs_op]
    call fs_write
    cmp eax, r13d
    jne .ioerr
.created:
    mov rsi, msg_created
    call app_print
    jmp .done
.append_document:
    cmp r12d, 3
    jb .usage
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov edx, eax
    mov rdi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    ; current length
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov edi, r12d
    call join_document_text
    mov r13d, eax
    test r13d, r13d
    jz .done
    mov rdi, [file_id]
    mov rsi, [file_len]
    lea rdx, [io_buf]
    mov ecx, r13d
    lea r9, [ui_fs_op]
    call fs_write
    cmp eax, r13d
    jne .ioerr
    mov rsi, msg_written
    call app_print
    jmp .done
.resize_document:
    cmp r12d, 3
    jb .usage
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, [argv + 16]
    call app_parse_token_u64
    jc .usage
    mov rsi, rax
    mov rdi, [file_id]
    lea r9, [ui_fs_op]
    call fs_truncate
    test eax, eax
    jnz .ioerr
    mov rsi, msg_document_resized
    call app_print
    jmp .done
.zstd_encode_document:
    cmp r12d, 3
    jb .usage
    xor r14d, r14d
    jmp .zstd_read
.zstd_decode_document:
    cmp r12d, 3
    jb .usage
    mov r14d, 1
.zstd_read:
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov r13, [file_len]
    cmp r13, IO_BUF_SIZE
    ja .ioerr
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, r13d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r13d
    jne .ioerr
    test r14d, r14d
    jne .zstd_decode
    lea rdi, [io_buf]
    mov rsi, r13
    lea rdx, [command_work]
    mov rcx, IO_BUF_SIZE
    lea r8, [zstd_len]
    lea r9, [command_work + IO_BUF_SIZE]   ; encoder work, disjoint from the output span
    call zstd_compress
    jmp .zstd_check
.zstd_decode:
    lea rdi, [io_buf]
    mov rsi, r13
    lea rdx, [command_work]
    mov rcx, IO_BUF_SIZE
    lea r8, [zstd_len]
    lea r9, [command_work + IO_BUF_SIZE]
    call zstd_decompress
.zstd_check:
    test eax, eax
    jnz .ioerr
    ; replace or create the output name
    lea rax, [argv]
    mov rsi, [rax + 16]
    mov r13, rsi
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .zstd_create
    mov [file_id], rax
    jmp .zstd_write
.zstd_create:
    mov rdi, r13
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .ioerr
.zstd_write:
    mov rdi, [file_id]
    lea rsi, [command_work]
    mov edx, [zstd_len]
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, [zstd_len]
    jne .ioerr
    lea rsi, [msg_zstd_encoded]
    lea rax, [msg_zstd_decoded]
    test r14d, r14d
    cmovne rsi, rax
    call app_print
    jmp .done
.compose:
    cmp r12d, 2
    jb .usage
    lea rdi, [ime_comp]
    xor esi, esi
    call composition_init
    test eax, eax
    jnz .compose_fail
    lea rax, [argv]
    mov r13, [rax + 8]
.compose_loop:
    movzx esi, byte [r13]
    test esi, esi
    jz .compose_commit
    lea rdi, [ime_comp]
    call app_ime_key
    test eax, eax
    js .compose_fail
    inc r13
    jmp .compose_loop
.compose_commit:
    lea rax, [ime_buf]
    mov [ime_doc + ID_BUF], rax
    mov dword [ime_doc + ID_CAP], 256
    mov dword [ime_doc + ID_LEN], 0
    mov dword [ime_doc + ID_CURSOR], 0
    lea rdi, [ime_comp]
    lea rsi, [ime_doc]
    call app_ime_commit
    test eax, eax
    jnz .compose_fail
    mov r13d, edx
    mov rsi, msg_compose_ok
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, ' '
    call app_putc
    lea rdi, [ime_buf]
    mov esi, r13d
    call app_put_bytes
    mov al, 10
    call app_putc
    jmp .done
.compose_fail:
    mov rsi, msg_compose_fail
    call app_print
    jmp .done
.abackup:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    xor esi, esi
    cmp r12d, 3
    jb .abackup_call
    lea rax, [argv]
    mov rsi, [rax + 16]
.abackup_call:
    call app_backup_create
    mov ebx, eax
    mov rsi, msg_backup_status
    call app_print
    mov edi, ebx
    call app_put_dec
    mov al, 10
    call app_putc
    test ebx, ebx
    jnz .done
    mov rsi, msg_backup_source
    call app_print
    mov rdi, [app_backup_stats + APP_BS_SOURCE_SIZE]
    call app_put_dec
    mov rsi, msg_backup_stored
    call app_print
    mov rdi, [app_backup_stats + APP_BS_STORED_BYTES]
    call app_put_dec
    mov rsi, msg_backup_reused
    call app_print
    mov edi, [app_backup_stats + APP_BS_REUSED]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.arestore:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_backup_restore
    push rax
    mov rsi, msg_backup_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.ascrub:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_backup_scrub
    push rax
    mov rsi, msg_backup_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.snaps:
    call app_snaps_list
    mov ebx, eax
    push rax
    mov rsi, msg_snaps_count
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    ; print up to the returned count's generation values
    mov r13d, ebx
    xor r14d, r14d
.snaps_loop:
    cmp r14d, r13d
    jae .done
    mov eax, r14d
    imul rax, APP_SNAP_SIZE
    mov rdi, [app_snaps + rax + 0]
    call app_put_dec
    mov al, ' '
    call app_putc
    inc r14d
    jmp .snaps_loop
.play:
    cmp r12d, 2
    jb .usage
    mov rdi, [argv + 8]
    call app_play_audio
    cmp eax, -1
    je .done                        ; not found / not audio: reported
    push rdx
    push rax
    mov rsi, msg_media_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, ' '
    call app_putc
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.analyze:
    cmp r12d, 2
    jb .usage
    call media_workspace_acquire
    jz .media_oom
    lea rax, [argv]
    mov rdi, [rax + 8]
    mov rsi, rbx
    mov edx, MEDIA_SPAN_BYTES
    lea rcx, [rbx + MEDIA_SPAN_BYTES]
    mov r8d, MEDIA_SPAN_BYTES / 4
    lea r9, [media_scratch]
    lea rax, [media_result]
    push rax
    push MEDIA_ANALYZE_SCRATCH_BYTES
    call app_media_analyze
    add rsp, 16
    call media_workspace_release
    push rax
    mov rsi, msg_media_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, ' '
    call app_putc
    mov rdi, [media_result + MAN_DURATION_MS]
    call app_put_dec
    mov rsi, msg_media_ms
    call app_print
    mov edi, [media_result + MAN_CHANNELS]
    call app_put_dec
    mov al, 'x'
    call app_putc
    mov edi, [media_result + MAN_RATE]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.audiotrim:
    cmp r12d, 5
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 24]
    call app_parse_token_u64
    jc .usage
    mov r13, rax
    lea rax, [argv]
    mov rdi, [rax + 32]
    call app_parse_token_u64
    jc .usage
    mov r14, rax
    test r14, r14
    jz .usage
    call media_workspace_acquire
    jz .media_oom
    lea rax, [argv]
    mov rdi, [rax + 8]
    mov rsi, [rax + 16]
    mov rdx, r13
    mov rcx, r14
    mov r8, rbx
    mov r9d, MEDIA_SPAN_BYTES
    push qword MEDIA_SPAN_BYTES / 4
    lea rax, [rbx + MEDIA_SPAN_BYTES]
    push rax
    call app_media_trim_flac
    add rsp, 16
    call media_workspace_release
    push rax
    mov rsi, msg_audiotrim
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.record:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    mov r13d, 4800
    cmp r12d, 3
    jb .record_go
    lea rax, [argv]
    mov rdi, [rax + 16]
    call app_parse_token_u64
    jc .usage
    cmp rax, 48000
    ja .usage
    test eax, eax
    jz .usage
    mov r13d, eax
.record_go:
    call media_workspace_acquire
    jz .media_oom
    lea rax, [argv]
    mov rdi, [rax + 8]
    mov esi, r13d
    lea rdx, [rbx + MEDIA_SPAN_BYTES]
    mov ecx, r13d
    shl ecx, 1
    mov r8, rbx
    mov r9d, MEDIA_SPAN_BYTES
    push 500
    lea rax, [media_result]
    push rax
    call app_media_record_flac
    add rsp, 16
    call media_workspace_release
    push rax
    mov rsi, msg_record_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, ' '
    call app_putc
    mov rdi, [media_result + MAR_BYTES]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.videomake_av2:
    cmp r12d, 2
    jb .usage
    mov rdi, [argv + 8]
    lea rsi, [vid_len]
    call app_media_video_sample_av2
    jmp .videomade
.videomake:
    cmp r12d, 2
    jb .usage
    mov rdi, [argv + 8]
    lea rsi, [vid_len]
    call app_media_video_sample
.videomade:
    test eax, eax
    jnz .video_fail
    mov rsi, msg_video_made
    call app_print
    mov rdi, [vid_len]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.videoexport:
    cmp r12d, 3
    jb .usage
    ; read input
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov r14d, eax
    mov rdi, 1
    mov rsi, r13
    mov edx, r14d
    call fs_find
    test rax, rax
    jz .video_fail
    mov r15, rax
    mov rdi, rax
    lea rsi, [vid_in_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .video_fail
    cmp qword [vid_in_len], 65536
    ja .video_fail
    mov rdi, r15
    xor esi, esi
    lea rdx, [vid_stream]
    mov ecx, [vid_in_len]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [vid_in_len]
    jne .video_fail
    lea rax, [vid_stream]
    mov [vid_io + MVIO_IN_BUF], rax
    mov eax, [vid_in_len]
    mov [vid_io + MVIO_IN_CAP], rax
    lea rax, [vid_rgba]
    mov [vid_io + MVIO_RGBA_BUF], rax
    mov qword [vid_io + MVIO_RGBA_CAP], VID_RGBA_CAP
    lea rax, [vid_out]
    mov [vid_io + MVIO_OUT_BUF], rax
    mov qword [vid_io + MVIO_OUT_CAP], 65536
    lea rax, [vid_work]
    mov [vid_io + MVIO_WORK_BUF], rax
    mov qword [vid_io + MVIO_WORK_CAP], 262144
    lea rax, [argv]
    mov rdi, [rax + 8]
    mov rsi, [rax + 16]
    lea rdx, [vid_io]
    lea rcx, [vid_result]
    call app_media_video_export
    push rax
    mov rsi, msg_video_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, ' '
    call app_putc
    mov rdi, [vid_result + MVR_OUT_BYTES]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.video_fail:
    mov ebx, eax
    mov rsi, msg_video_fail
    call app_print
    mov edi, ebx
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.streamplay:
    cmp r12d, 6
    jne .usage
    call app_parse_endpoint
    test eax, eax
    jnz .usage
    mov r14d, edi
    mov r13d, esi
    call media_workspace_acquire
    jz .media_oom
    mov [app_sp_ws], rbx
    mov dword [app_sp_phase], SP_CONNECT
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_CONNECT
    mov eax, r14d
    mov [app_nrq + NRQ_ARG0], rax
    mov eax, r13d
    mov [app_nrq + NRQ_ARG1], rax
    lea rdi, [app_nrq]
    call net_request
    lea rax, [app_sp_step]
    mov [app_pending_step], rax
    jmp .done
.media_oom:
    mov rsi, msg_media_oom
    call app_print
    jmp .done
.input_touch:
    lea rdi, [mt_snap]
    call input_mt_snapshot
    mov rsi, msg_touch
    call app_print
    mov edi, [mt_snap + 0]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [mt_snap + 12]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [mt_snap + 20]
    call app_put_dec
    mov al, ' '
    call app_putc
    lea rdi, [gesture_ev]
    call input_gesture_snapshot
    mov edi, eax
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [gesture_ev + MT_EV_RATIO]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.input_pointer:
    lea rdi, [ptr_snap]
    call input_pointer_peek
    lea rdi, [ui_pos]
    call ui_pointer_position
    mov rsi, msg_pointer
    call app_print
    mov edi, [ptr_snap + PS_KIND]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [ui_pos + 0]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [ui_pos + 4]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [ptr_snap + PS_BUTTONS]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [ptr_snap + PS_WHEEL]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.catalog:
    cmp r12d, 3
    jb .usage
    ; fill caller-owned catalog environment
    lea rax, [cat_ctx]
    mov [cat_env + CEV_CTX], rax
    lea rax, [cat_cache]
    mov [cat_env + CEV_CACHE], rax
    mov dword [cat_env + CEV_CACHE_CAP], 8
    lea rax, [command_work]
    mov [cat_env + CEV_SCRATCH], rax
    mov qword [cat_env + CEV_SCRATCH_CAP], COMMAND_WORK_BYTES
    lea rax, [argv]
    mov rsi, [rax + 8]
    lea rdi, [cat_build]
    call str_eq
    test eax, eax
    jnz .catalog_build
    lea rax, [argv]
    mov rsi, [rax + 8]
    lea rdi, [cat_prefix]
    call str_eq
    test eax, eax
    jnz .catalog_prefix
    mov rdi, [argv + 8]
    lea rsi, [cat_lookup]
    call str_eq
    test eax, eax
    jnz .catalog_lookup
    jmp .usage
.catalog_build:
    lea rax, [argv]
    mov rdi, [rax + 16]             ; path
    mov r13, rdi
    call str_len
    mov r14d, eax                   ; path len
    xor r15d, r15d                  ; record count
    mov ebx, 3
.catalog_build_loop:
    lea eax, [rbx + 1]
    cmp eax, r12d
    jae .catalog_build_call
    lea rax, [argv]
    mov rsi, [rax + rbx*8]          ; name
    mov rdi, rsi
    call str_len
    mov ecx, r15d
    imul rcx, CR_SIZE
    lea rdx, [cat_recs + rcx]
    mov [rdx + CR_NAME], rsi
    mov [rdx + CR_LEN], eax
    mov dword [rdx + CR_FLAGS], 0
    lea rax, [argv]
    mov rdi, [rax + rbx*8 + 8]      ; id
    call app_parse_token_u64
    jc .usage
    mov ecx, r15d
    imul rcx, CR_SIZE
    mov [cat_recs + rcx + CR_ID], rax
    inc r15d
    add ebx, 2
    cmp r15d, 8
    jb .catalog_build_loop
.catalog_build_call:
    mov rdi, r13
    mov rsi, r14
    lea rdx, [cat_recs]
    mov ecx, r15d
    lea r8, [cat_env]
    call app_catalog_build
    push rax
    mov rsi, msg_catalog_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.catalog_lookup:
    cmp r12d, 4
    jne .usage
    mov rdi, [argv + 16]
    call str_len
    mov r14d, eax
    mov rdi, [argv + 24]
    call str_len
    mov ecx, eax
    mov rdx, rdi
    mov rdi, [argv + 16]
    mov esi, r14d
    sub rsp, 16
    lea r8, [rsp]
    lea r9, [cat_env]
    call app_catalog_lookup
    mov ebx, eax
    mov rsi, msg_catalog_status
    call app_print
    mov edi, ebx
    call app_put_dec
    test ebx, ebx
    jnz .catalog_lookup_done
    mov al, ' '
    call app_putc
    mov rdi, [rsp]
    call app_put_dec
.catalog_lookup_done:
    add rsp, 16
    mov al, 10
    call app_putc
    jmp .done
.catalog_prefix:
    cmp r12d, 4
    jne .usage
    lea rax, [argv]
    mov rdi, [rax + 16]             ; path
    mov r13, rdi
    call str_len
    mov r14d, eax
    lea rax, [argv]
    mov rdi, [rax + 24]             ; prefix
    mov r15, rdi
    call str_len
    mov rbx, rax                    ; prefix len
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, rbx
    lea r8, [cat_names]
    mov r9d, 8
    lea rax, [cat_env]
    push rax
    lea rax, [cat_count]
    push rax
    mov qword [cat_count], 0
    call app_catalog_prefix
    add rsp, 16
    mov r13d, eax
    mov rsi, msg_catalog_status
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, ' '
    call app_putc
    mov rdi, [cat_count]
    call app_put_dec
    mov al, 10
    call app_putc
    test r13d, r13d
    jz .catalog_print_matches
    cmp r13d, CAT_EFULL
    jne .done
.catalog_print_matches:
    xor ebx, ebx
.catalog_print_match:
    cmp rbx, [cat_count]
    jae .done
    imul r14, rbx, CN_SIZE
    lea rdi, [cat_names + r14 + CN_NAME]
    mov esi, [cat_names + r14 + CN_LEN]
    call app_put_bytes
    mov rsi, msg_id
    call app_print
    mov rdi, [cat_names + r14 + CN_ID]
    call app_put_dec
    mov al, 10
    call app_putc
    inc ebx
    jmp .catalog_print_match
.cmds:
    lea rax, [argv]
    lea r13, [empty_str]
    cmp r12d, 1
    jbe .cmds_prefix
    mov r13, [rax + 8]
.cmds_prefix:
    lea rdi, [shell_cmd_table]
    mov esi, SHELL_CMD_COUNT
    mov rdx, r13
    lea rcx, [cmds_out]
    mov r8d, SHELL_CMD_COUNT
    call app_command_prefix
    cmp eax, CMDT_OK
    jne .cmds_fail
    mov r13, rdx
    xor r12d, r12d
.cmds_loop:
    cmp r12, r13
    jae .cmds_finish
    mov rax, r12
    shl rax, 4
    mov rsi, [cmds_out + rax + CMDR_NAME]
    call app_print
    mov al, ' '
    call app_putc
    inc r12d
    jmp .cmds_loop
.cmds_finish:
    mov al, 10
    call app_putc
    jmp .done
.cmds_fail:
    mov rsi, msg_cmds_fail
    call app_print
    jmp .done
.videoinfo:
    cmp r12d, 2
    jb .usage
    mov rdi, [argv + 8]
    lea rsi, [io_buf]
    mov edx, IO_BUF_SIZE
    lea rcx, [video_info]
    call app_media_videoinfo
    cmp eax, MEDIA_E_NOTFOUND
    je .notfound
    test eax, eax
    jnz .videoinfo_fail
    mov rsi, msg_videoinfo
    call app_print
    mov edi, [video_info + MVI_WIDTH]
    call app_put_dec
    mov al, 'x'
    call app_putc
    mov edi, [video_info + MVI_HEIGHT]
    call app_put_dec
    mov rsi, msg_video_bits
    call app_print
    mov edi, [video_info + MVI_BITDEPTH]
    call app_put_dec
    mov rsi, msg_video_av1
    cmp dword [video_info + MVI_KIND], MVI_KIND_AV2
    jne .videoinfo_codec
    mov rsi, msg_video_av2
.videoinfo_codec:
    call app_print
    mov al, 10
    call app_putc
    jmp .done
.videoinfo_fail:
    mov rsi, msg_videoinfo_fail
    call app_print
    jmp .done
.link:
    cmp r12d, 3
    jb .usage
    cmp r12d, TC_MAX_OBJECTS + 2
    ja .usage
    mov rdi, [argv + 8]
    lea rsi, [argv + 16]
    lea edx, [r12 - 2]
    call app_tc_compose
    mov rsi, msg_link_ok
    mov rbx, msg_link_fail
    jmp .tc_report
.build:
    cmp r12d, 3
    jb .usage
    cmp r12d, TC_MAX_OBJECTS + 2
    ja .usage
    mov rdi, [argv + 8]
    lea rsi, [argv + 16]
    lea edx, [r12 - 2]
    call app_tc_build
    mov rsi, msg_build_ok
    mov rbx, msg_build_fail
    jmp .tc_report
; eax status, edx bytes, ecx diagnostics, rsi ok text, rbx failure text
.tc_report:
    cmp eax, TB_ENOENT
    je .notfound
    cmp eax, TB_EIO
    je .ioerr
    test eax, eax
    jnz .tc_fail
    push rdx
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.tc_fail:
    push rcx
    push rax
    mov rsi, rbx
    call app_print
    pop rdi
    call app_put_dec
    mov rsi, msg_tc_diags
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.disasm:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov r13, [file_len]
    cmp r13, IO_BUF_SIZE
    ja .ioerr
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, r13d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r13d
    jne .ioerr
    lea rdi, [tc_dis_req]
    xor eax, eax
    mov ecx, TC_DIS_REQ_SIZE / 8
    rep stosq
    lea rdi, [tc_dis_req]
    lea rax, [io_buf]
    mov [rdi + TC_DIS_REQ_BYTES], rax
    mov [rdi + TC_DIS_REQ_LEN], r13
    lea rax, [tc_dis_out]
    mov [rdi + TC_DIS_REQ_OUT], rax
    mov qword [rdi + TC_DIS_REQ_OUT_CAP], 4096
    lea rax, [dis_len]
    mov [rdi + TC_DIS_REQ_OUT_LEN], rax
    lea rax, [dis_consumed]
    mov [rdi + TC_DIS_REQ_CONSUMED], rax
    lea rax, [command_work]
    mov [rdi + TC_DIS_REQ_WS], rax
    mov qword [rdi + TC_DIS_REQ_WS_CAP], TOOLCHAIN_WORKSPACE_BYTES
    call toolchain_disasm
    test eax, eax
    jnz .disasm_fail
    mov r13, [dis_len]
    lea rax, [tc_dis_out]
    mov byte [rax + r13], 0
    lea rsi, [tc_dis_out]
    call app_print
    jmp .done
.disasm_fail:
    mov rsi, msg_disasm_fail
    call app_print
    jmp .done
.asm:
    cmp r12d, 3
    jb .usage
    mov rdi, [argv + 8]
    mov rsi, [argv + 16]
    call app_tc_assemble
    mov rsi, msg_asm_ok
    mov rbx, msg_asm_fail
    jmp .tc_report
.grep:
    cmp r12d, 3
    jb .usage
    lea rax, [argv]
    mov r13, [rax + 8]              ; pattern
    mov rdi, r13
    call str_len
    mov r14d, eax
    test r14d, r14d
    jz .usage
    cmp r14d, 255
    ja .usage
    lea rax, [argv]
    mov r15, [rax + 16]             ; file
    mov rdi, r15
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r15
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov r15, [file_len]
    cmp r15, IO_BUF_SIZE
    ja .ioerr
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, r15d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r15d
    jne .ioerr
    lea rdi, [kmp_ctx]
    lea rax, [io_buf]
    mov [rdi + KMP_TEXT], rax
    mov [rdi + KMP_LENGTH], r15
    mov [rdi + KMP_PATTERN], r13
    mov [rdi + KMP_PLEN], r14
    lea rax, [kmp_prefix]
    mov [rdi + KMP_PREFIX], rax
    lea rax, [kmp_offsets]
    mov [rdi + KMP_OFFSETS], rax
    mov qword [rdi + KMP_CAP], 1024
    mov qword [rdi + KMP_COUNT], 0
    call kmp_u8_search
    cmp eax, 2
    ja .grep_fail
    mov rsi, msg_grep_matches
    call app_print
    mov rdi, [kmp_ctx + KMP_COUNT]
    call app_put_dec
    mov al, 10
    call app_putc
    xor r13d, r13d
.grep_loop:
    cmp r13, [kmp_ctx + KMP_COUNT]
    jae .done
    mov rdi, [kmp_offsets + r13*8]
    call app_put_dec
    mov al, ' '
    call app_putc
    inc r13d
    jmp .grep_loop
.grep_fail:
    mov rsi, msg_grep_fail
    call app_print
    jmp .done
.diff:
    cmp r12d, 3
    jb .usage
    ; load A
    lea rax, [argv]
    mov r13, [rax + 8]
    mov rdi, r13
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov r13, [file_len]
    cmp r13, 4096
    ja .ioerr
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [diff_a]
    mov ecx, r13d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r13d
    jne .ioerr
    ; load B
    lea rax, [argv]
    mov r14, [rax + 16]
    mov rdi, r14
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r14
    call fs_find
    test rax, rax
    jz .notfound
    mov [file_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov r14, [file_len]
    cmp r14, 4096
    ja .ioerr
    mov rdi, [file_id]
    xor esi, esi
    lea rdx, [diff_b]
    mov ecx, r14d
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, r14d
    jne .ioerr
    ; run Myers diff
    lea rdi, [diff_ctx]
    lea rax, [diff_a]
    mov [rdi + DIFF_A], rax
    mov [rdi + DIFF_ALEN], r13
    lea rax, [diff_b]
    mov [rdi + DIFF_B], rax
    mov [rdi + DIFF_BLEN], r14
    lea rax, [diff_recs]
    mov [rdi + DIFF_OUT], rax
    mov qword [rdi + DIFF_CAP], 4096
    mov qword [rdi + DIFF_COUNT], 0
    lea rax, [command_work]
    mov [rdi + DIFF_WORK], rax
    mov qword [rdi + DIFF_WORKCAP], COMMAND_WORK_BYTES
    call myers_diff_u8
    test eax, eax
    jnz .diff_fail
    mov rsi, msg_diff_edits
    call app_print
    mov rdi, [diff_ctx + DIFF_COUNT]
    call app_put_dec
    mov al, 10
    call app_putc
    xor r13d, r13d
.diff_loop:
    cmp r13, [diff_ctx + DIFF_COUNT]
    jae .done
    mov rax, r13
    shl rax, 5
    lea r12, [diff_recs + rax]
    mov eax, [r12 + DIFF_OP]
    cmp eax, DIFF_EQUAL
    je .diff_equal
    cmp eax, DIFF_DELETE
    je .diff_del
    mov al, '+'
    jmp .diff_put
.diff_del:
    mov al, '-'
    jmp .diff_put
.diff_equal:
    mov al, '='
.diff_put:
    call app_putc
    mov edi, [r12 + DIFF_ASTART]
    call app_put_dec
    mov al, ':'
    call app_putc
    mov edi, [r12 + DIFF_BSTART]
    call app_put_dec
    mov al, ':'
    call app_putc
    mov edi, [r12 + DIFF_LEN]
    call app_put_dec
    mov al, ' '
    call app_putc
    inc r13d
    jmp .diff_loop
.diff_fail:
    mov rsi, msg_diff_fail
    call app_print
    jmp .done
.delete_document:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov edi, 1
    lea r9, [ui_fs_op]
    call fs_delete_name
    test eax, eax
    jz .removed
    mov rsi, msg_notfound
    call app_print
    jmp .done
.removed:
    mov rsi, msg_removed
    call app_print
    jmp .done
.inspect_document:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    call fs_find
    test rax, rax
    jz .notfound
    mov rdi, rax
    lea rsi, [file_len]
    lea rdx, [file_type]
    lea rcx, [file_rev]
    call fs_stat
    test eax, eax
    jnz .ioerr
    mov rsi, msg_len
    call app_print
    mov rdi, [file_len]
    call app_put_dec
    mov rsi, msg_rev
    call app_print
    mov rdi, [file_rev]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.snap:
    lea r9, [ui_fs_op]
    call fs_snapshot
    test eax, eax
    jz .snap_ok
    mov rsi, msg_snapfail
    call app_print
    jmp .done
.snap_ok:
    mov rsi, msg_snapok
    call app_print
    jmp .done
.snapdel:
    cmp r12d, 2
    jne .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov edi, eax
    lea r9, [ui_fs_op]
    call fs_snapshot_delete
    test eax, eax
    jz .snapdel_ok
    mov rsi, msg_snapdel_fail
    call app_print
    jmp .done
.snapdel_ok:
    mov rsi, msg_snapdel_ok
    call app_print
    jmp .done
.restore:
    cmp r12d, 2
    jne .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov edi, eax
    lea r9, [ui_fs_op]
    call fs_restore
    test eax, eax
    jz .rest_ok
    mov rsi, msg_restfail
    call app_print
    jmp .done
.rest_ok:
    mov rsi, msg_restok
    call app_print
    jmp .done
.storage_check:
    lea r9, [ui_fs_op]
    call fs_check
    test eax, eax
    jnz .storage_corrupt
    mov rsi, msg_storage_clean
    call app_print
    jmp .done
.storage_corrupt:
    mov rsi, msg_storage_corrupt
    jmp .storage_failed
.storage_reclaim:
    lea r9, [ui_fs_op]
    call fs_gc
    test eax, eax
    jz .reclaimed
    mov rsi, msg_storage_reclaim_failed
    jmp .storage_failed
.reclaimed:
    mov rsi, msg_storage_reclaimed
    call app_print
    jmp .done
.storage_flush:
    call fs_sync
    test eax, eax
    jz .flush_ok
    mov rsi, msg_flush_failed
    jmp .storage_failed
.flush_ok:
    mov rsi, msg_storage_flushed
    call app_print
    jmp .done
.storage_failed:
    mov dword [shell_result + SR_STATUS], 1
    call app_print
    jmp .done
.lifecycle:
    cmp r12d, 2
    jb .lc_status
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [arg_status]
    call str_eq
    test eax, eax
    jnz .lc_status
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [arg_request]
    call str_eq
    test eax, eax
    jnz .lc_request
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [arg_cancel]
    call str_eq
    test eax, eax
    jnz .lc_cancel
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [arg_resume]
    call str_eq
    test eax, eax
    jnz .lc_resume
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [arg_recover]
    call str_eq
    test eax, eax
    jnz .lc_recover
    jmp .lc_usage
.lc_status:
    lea rdi, [lc_status_buf]
    call lifecycle_status
    test eax, eax
    jnz .lc_status_fail
    mov rsi, msg_lc_state
    call app_print
    mov eax, [lc_status_buf + LCS_STATE]
    call app_lc_state_name
    call app_print
    mov rsi, msg_lc_gen
    call app_print
    mov rdi, [lc_status_buf + LCS_GENERATION]
    call app_put_dec
    mov rsi, msg_lc_clock
    call app_print
    mov edi, [lc_status_buf + LCS_CLOCK_GEN]
    call app_put_dec
    mov rsi, msg_lc_gate
    call app_print
    cmp dword [lc_status_buf + LCS_GATED], 0
    jne .lc_status_blocked
    mov rsi, msg_lc_open
    call app_print
    jmp .lc_status_ckpt
.lc_status_blocked:
    mov rsi, msg_lc_blocked
    call app_print
.lc_status_ckpt:
    mov rsi, msg_lc_ckpt
    call app_print
    mov eax, [lc_status_buf + LCS_CKPT]
    call app_lc_ckpt_name
    call app_print
    mov rsi, msg_lc_parts
    call app_print
    mov edi, [lc_status_buf + LCS_PARTS]
    call app_put_dec
    mov rsi, msg_lc_entered
    call app_print
    mov edi, [lc_status_buf + LCS_ENTERED]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.lc_status_fail:
    mov rsi, msg_lc_unavailable
    call app_print
    jmp .done
.lc_request:
    cmp r12d, 3
    jb .lc_usage
    lea rax, [argv]
    mov rdi, [rax + 16]
    lea rsi, [arg_suspend]
    call str_eq
    test eax, eax
    jnz .lc_req_suspend
    lea rax, [argv]
    mov rdi, [rax + 16]
    lea rsi, [arg_clone]
    call str_eq
    test eax, eax
    jnz .lc_req_clone
    lea rax, [argv]
    mov rdi, [rax + 16]
    lea rsi, [arg_shutdown]
    call str_eq
    test eax, eax
    jnz .lc_req_shutdown
    lea rax, [argv]
    mov rdi, [rax + 16]
    lea rsi, [arg_reboot]
    call str_eq
    test eax, eax
    jnz .lc_req_reboot
    jmp .lc_usage
.lc_req_suspend:
    call lifecycle_request_suspend
    jmp .lc_result
.lc_req_clone:
    call lifecycle_request_clone
    jmp .lc_result
.lc_req_shutdown:
    call lifecycle_request_shutdown
    jmp .lc_result
.lc_req_reboot:
    call lifecycle_request_reboot
    jmp .lc_result
.lc_cancel:
    call lifecycle_cancel
    jmp .lc_result
.lc_resume:
    call lifecycle_request_resume
    jmp .lc_result
.lc_recover:
    call lifecycle_recover
.lc_result:
    test eax, eax
    jnz .lc_refused
    mov rsi, msg_lc_accepted
    call app_print
    jmp .done
.lc_refused:
    mov rsi, msg_lc_refused
    call app_print
    jmp .done
.lc_usage:
    mov rsi, msg_lc_usage
    call app_print
    jmp .done
.mem:
    call fs_space
    test rax, rax
    js .ioerr
    mov r13, rax
    mov r14, rdx
    mov rsi, msg_free
    call app_print
    call pmm_free_pages_count
    mov rdi, rax
    call app_put_dec
    mov rsi, msg_heap
    call app_print
    call tlsf_bytes_used
    mov rdi, rax
    call app_put_dec
    mov rsi, msg_fsblocks
    call app_print
    mov rdi, r13
    call app_put_dec
    mov al, '/'
    call app_putc
    mov rdi, r14
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.time:
    call time_now_ns
    mov rdi, rax
    call app_put_dec
    mov rsi, msg_ns
    call app_print
    jmp .done
.smp:
    mov rsi, msg_smp
    call app_print
    mov edi, [smp_online]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.notebook_clear:
    ; the running cell goes with the notebook: its output is abandoned
    call out_abandon
    call nb_current
    mov edi, eax
    call nb_clear
    test eax, eax
    jnz .ioerr
    jmp .done
.notebook:
    cmp r12d, 2
    jne .usage
    mov rax, [argv + 8]
    movzx edi, byte [rax]
    sub edi, '0'
    cmp edi, 9
    ja .usage
    cmp byte [rax + 1], 0
    jne .usage
    call app_notebook_switch
    jmp .done
.open:
    xor esi, esi
    jmp .open_path
.play_path:
    mov esi, 1
.open_path:
    cmp r12d, 2
    jne .usage
    mov rdi, [argv + 8]
    call app_open_media
    jmp .done
.console_print:
    mov ecx, 1
.print_arg:
    cmp ecx, r12d
    jae .print_done
    lea rax, [argv]
    mov rsi, [rax + rcx*8]
    push rcx
    call app_print
    pop rcx
    push rcx
    mov al, ' '
    call app_putc
    pop rcx
    inc ecx
    jmp .print_arg
.print_done:
    mov al, 10
    call app_putc
    jmp .done
.beep:
    mov edi, BEEP_HZ
    mov esi, BEEP_MS
    movsd xmm0, [beep_level]
    call player_start_tone
    test eax, eax
    jnz .beep_fail
    mov rsi, msg_beep
    call app_print
    jmp .done
.beep_fail:
    push rax
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_beep_fail
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.clock_wall:
    lea rdi, [file_len]
    call rtc_wall_ns
    test eax, eax
    jnz .date_fail
    mov rsi, msg_date
    call app_print
    mov rdi, [file_len]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.date_fail:
    mov rsi, msg_notime
    call app_print
    jmp .done
.entropy_sample:
    lea rdi, [io_buf]
    mov esi, 16
    call rng_bytes
    test eax, eax
    jnz .date_fail
    mov rsi, msg_rand
    call app_print
    lea rdi, [io_buf]
    mov esi, 16
    call app_put_hex
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .done
.document_digest:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    call fs_find
    test rax, rax
    jz .notfound
    mov [backup_src], rax
    mov rdi, rax
    lea rsi, [backup_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    lea rdi, [backup_sha]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    mov rdi, [backup_src]
    xor esi, esi
    mov rdx, [backup_len]
    xor ecx, ecx
    call backup_stream
    test eax, eax
    jnz .ioerr
    lea rdi, [backup_sha]
    lea rsi, [hash_out]
    call crypto_sha256_final
    mov rsi, msg_sha
    call app_print
    lea rdi, [hash_out]
    mov esi, 32
    call app_put_hex
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .done
.edit:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call editor_open_path
    test eax, eax
    jnz .ioerr
    jmp .done
.set:
    cmp r12d, 3
    jb .usage
    ; join the value words
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    call fs_find
    test rax, rax
    jz .set_create
    mov [file_id], rax
    jmp .set_write
.set_create:
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov edi, 1
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .ioerr
.set_write:
    mov edi, r12d
    call join_document_text
    mov r13d, eax
    mov rdi, [file_id]
    mov edx, r13d
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, r13d
    jne .ioerr
    mov rsi, msg_saved
    call app_print
    jmp .done
.dev:
    mov rsi, msg_dev_blk
    call app_print
    movzx edi, byte [pci_found_blk]
    call app_put_dec
    mov rsi, msg_dev_gpu
    call app_print
    movzx edi, byte [pci_found_gpu]
    call app_put_dec
    mov rsi, msg_dev_net
    call app_print
    movzx edi, byte [pci_found_net]
    call app_put_dec
    mov rsi, msg_dev_snd
    call app_print
    movzx edi, byte [pci_found_snd]
    call app_put_dec
    mov rsi, msg_dev_rng
    call app_print
    movzx edi, byte [pci_found_rng]
    call app_put_dec
    mov rsi, msg_dev_rtc
    call app_print
    movzx edi, byte [pci_found_rtc]
    call app_put_dec
    mov rsi, msg_dev_kbd
    call app_print
    movzx edi, byte [pci_found_kbd]
    call app_put_dec
    mov rsi, msg_dev_ptr
    call app_print
    movzx edi, byte [pci_found_ptr]
    call app_put_dec
    mov al, 10
    call app_putc
    mov rsi, msg_unmanaged_sectors
    call app_print
    call fs_managed_sectors
    mov rdi, rax
    call app_put_dec
    mov al, ','
    call app_putc
    mov rdi, [blk_sectors]
    call app_put_dec
    mov al, ')'
    call app_putc
    mov al, 10
    call app_putc
    jmp .done
.fwcfg:
    mov rsi, msg_fwcfg_hdr
    call app_print
    mov edi, [fwcfg_count]
    call app_put_dec
    mov al, 10
    call app_putc
    xor r12d, r12d
.fwcfg_loop:
    cmp r12d, [fwcfg_count]
    jae .done
    mov rsi, msg_two_spaces
    call app_print
    mov eax, r12d
    imul eax, 56
    lea rdi, [fwcfg_names + rax]
    push rdi
    call str_len
    pop rdi
    mov esi, eax
    call app_put_bytes
    mov rsi, msg_space
    call app_print
    mov eax, r12d
    mov edi, [fwcfg_sizes + rax*4]
    call app_put_dec
    mov al, 10
    call app_putc
    inc r12d
    jmp .fwcfg_loop
.export:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    mov rsi, [argv + 8]
    call fs_find
    test rax, rax
    jz .notfound
    mov rdi, rax
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, IO_BUF_SIZE
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, 0
    jl .ioerr
    mov r13d, eax
    xor ebx, ebx
.export_loop:
    cmp ebx, r13d
    jae .export_done
    mov esi, r13d
    sub esi, ebx
    cmp esi, 32
    jb .export_row
    mov esi, 32
    lea rdi, [io_buf + rbx]
    add ebx, esi
    call app_put_hex
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .export_loop
.export_row:
    lea rdi, [io_buf + rbx]
    add ebx, esi
    call app_put_hex
    test eax, eax
    jnz .ioerr
.export_done:
    mov al, 10
    call app_putc
    jmp .done
.import:
    cmp r12d, 3
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 16]
    call str_len
    lea rcx, [argv]
    mov rdi, [rcx + 16]
    mov esi, eax
    lea rdx, [io_buf]
    mov ecx, IO_BUF_SIZE
    lea r8, [file_len]
    call hex_decode
    test eax, eax
    jnz .usage
    mov r13, [file_len]
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    mov rsi, [argv + 8]
    call fs_find
    test rax, rax
    jz .import_create
    mov [file_id], rax
    jmp .import_write
.import_create:
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, [argv + 8]
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .ioerr
.import_write:
    mov rdi, [file_id]
    lea rsi, [io_buf]
    mov edx, r13d
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, r13d
    jne .ioerr
    mov rsi, msg_imported
    call app_print
    jmp .done
.pvpanic:
    mov rsi, msg_pvpanic_found
    call app_print
    movzx edi, byte [pci_found_pvpanic]
    call app_put_dec
    mov rsi, msg_pvpanic_cap
    call app_print
    call pvpanic_capability
    mov edi, eax
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.backup:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    cmp eax, 48
    ja .usage
    mov edx, eax
    mov rdi, 1
    mov rsi, [argv + 8]
    call fs_find
    test rax, rax
    jz .notfound
    mov [backup_src], rax
    mov rdi, rax
    lea rsi, [backup_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .ioerr
    ; backup name = source + ".bak"
    lea rsi, [argv]
    mov rsi, [rsi + 8]
    lea rdi, [backup_name]
.copy_name:
    lodsb
    stosb
    test al, al
    jnz .copy_name
    sub rdi, 1
    lea rsi, [ext_bak]
.copy_ext:
    lodsb
    stosb
    test al, al
    jnz .copy_ext
    lea rdi, [backup_name]
    call str_len
    mov edx, eax
    mov rdi, 1
    lea rsi, [backup_name]
    call fs_find
    test rax, rax
    jz .backup_create
    mov [file_id], rax
    mov rdi, rax
    xor esi, esi
    lea r9, [ui_fs_op]
    call fs_truncate
    test eax, eax
    jnz .ioerr
    jmp .backup_copy
.backup_create:
    lea rdi, [backup_name]
    call str_len
    mov edx, eax
    mov edi, 1
    lea rsi, [backup_name]
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .ioerr
.backup_copy:
    lea rdi, [backup_sha]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    mov rdi, [backup_src]
    mov rsi, [file_id]
    mov rdx, [backup_len]
    mov ecx, 1
    call backup_stream
    test eax, eax
    jnz .backup_fail
    lea rdi, [backup_sha]
    lea rsi, [backup_digest]
    call crypto_sha256_final
    ; read the written object back through the same storage path
    lea rdi, [backup_sha]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    mov rdi, [file_id]
    xor esi, esi
    mov rdx, [backup_len]
    xor ecx, ecx
    call backup_stream
    test eax, eax
    jnz .backup_fail
    lea rdi, [backup_sha]
    lea rsi, [backup_digest2]
    call crypto_sha256_final
    lea rdi, [backup_digest]
    lea rsi, [backup_digest2]
    mov ecx, 32
    repe cmpsb
    jne .backup_fail
    mov rsi, msg_backed
    call app_print
    jmp .done
.backup_fail:
    mov rsi, msg_backup_fail
    call app_print
    jmp .done
.vmgenid:
    ; Platform lifecycle code owns refresh and handles change side effects.
    cmp dword [vmgenid_found], 0
    je .vmgenid_none
    mov rsi, msg_vmgenid_guid
    call app_print
    lea rdi, [vmgenid_guid]
    mov esi, 16
    call app_put_hex
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .done
.vmgenid_none:
    mov rsi, msg_vmgenid_absent
    call app_print
    jmp .done

.imgmake:
    cmp r12d, 2
    jb .usage
    ; 64x64 RGBA canvas: x gradient / y gradient / constant blue.
    lea rdi, [img_canvas]
    xor ecx, ecx
.img_y:
    xor edx, edx
.img_x:
    mov eax, edx
    shl eax, 2
    mov r8b, al
    mov eax, ecx
    shl eax, 2
    mov r9b, al
    mov eax, edx
    shl eax, 4
    add eax, ecx
    and eax, 0x7F
    mov r10b, al
    mov eax, edx
    shl eax, 2
    mov [rdi + 0], r8b
    mov [rdi + 1], r9b
    mov [rdi + 2], r10b
    mov byte [rdi + 3], 255
    add rdi, 4
    inc edx
    cmp edx, 64
    jb .img_x
    inc ecx
    cmp ecx, 64
    jb .img_y
    lea rdi, [img_canvas]
    mov esi, 64
    mov edx, 64
    mov ecx, 256
    lea r8, [img_png]
    mov r9d, 65536
    push qword IMG_WORK_SIZE
    lea rax, [img_work]
    push rax
    push 1                          ; RGBA8888
    lea rax, [img_png_len]
    push rax
    call png_encode
    add rsp, 32
    test eax, eax
    jnz .img_fail
    mov rdi, [argv + 8]
    lea rsi, [img_png]
    mov rdx, [img_png_len]
    call app_media_write_file
    test eax, eax
    jnz .img_fail
    mov rsi, msg_img_ok
    call app_print
    mov edi, [img_png_len]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.img_fail:
    mov ebx, eax
    mov rsi, msg_img_fail
    call app_print
    mov edi, ebx
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.show:
    cmp r12d, 2
    jb .usage
    mov rdi, [argv + 8]
    mov esi, OPEN_IMAGE
    call app_open_media
    jmp .done

.copy:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    mov rsi, [argv + 8]
    call fs_find
    test rax, rax
    jz .notfound
    mov rdi, rax
    xor esi, esi
    lea rdx, [clip_buf]
    mov ecx, CLIP_SIZE
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, 0
    jl .ioerr
    mov [clip_len], eax
    mov rsi, msg_copied
    call app_print
    mov edi, [clip_len]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.paste:
    cmp r12d, 2
    jb .usage
    mov eax, [clip_len]
    test eax, eax
    jz .clipempty
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov rdi, 1
    mov rsi, [argv + 8]
    call fs_find
    test rax, rax
    jz .paste_create
    mov [file_id], rax
    jmp .paste_write
.paste_create:
    lea rax, [argv]
    mov rsi, [rax + 8]
    mov rdi, rsi
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, [argv + 8]
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .ioerr
.paste_write:
    mov rdi, [file_id]
    lea rsi, [clip_buf]
    mov edx, [clip_len]
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, [clip_len]
    jne .ioerr
    mov rsi, msg_pasted
    call app_print
    mov edi, [clip_len]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.clipempty:
    mov rsi, msg_clipempty
    call app_print
    jmp .done
.blkzero:
    mov r15d, 1
    jmp .blk_unmap
.blkdiscard:
    xor r15d, r15d
.blk_unmap:
    cmp r12d, 3
    jne .usage
    mov rdi, [argv + 8]
    call app_parse_token_u64
    jc .usage
    mov r13, rax
    mov rdi, [argv + 16]
    call app_parse_token_u32
    test rax, rax
    jle .usage
    mov r14d, eax
    call fs_managed_sectors
    cmp r13, rax
    jb .blk_owned
    mov rdi, r13
    mov esi, r14d
    test r15d, r15d
    je .blk_do_discard
    call blk_write_zeroes
    jmp .blk_report
.blk_do_discard:
    call blk_discard
.blk_report:
    mov r13d, eax
    test eax, eax
    jz .blk_print
    mov dword [shell_result + SR_STATUS], 1
.blk_print:
    mov rsi, msg_blk_status
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.blk_owned:
    mov rsi, msg_blk_owned
    jmp .storage_failed
.access:
    cmp r12d, 1
    je .access_list
    cmp r12d, 3
    jne .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    lea rsi, [access_do]
    call str_eq
    test eax, eax
    jz .usage
    mov rdi, [argv + 16]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov r13d, eax
    mov rdi, rax
    lea rsi, [ar_result]
    call access_shell_activate
    mov r12d, eax
    test eax, eax
    jnz .no_label
    mov rsi, [ar_result + AR_LABEL]
    call app_keep_action_label
.no_label:
    mov rsi, msg_access_action
    call app_print
    mov edi, r12d
    call app_put_dec
    mov al, ' '
    call app_putc
    xor edi, edi
    test r12d, r12d
    cmovz edi, [ar_result + AR_OP]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, r13d
    call app_put_dec
    mov al, 10
    call app_putc
    test r12d, r12d
    jnz .done
    cmp dword [ar_result + AR_OP], ACCESS_OP_RUN
    je .access_run
    ; any other control acts exactly as when pressed, once this command
    ; has finished (app_action_poll takes it next)
    lea rsi, [ar_result]
    lea rdi, [app_action]
    mov ecx, AR_SIZE
    rep movsb
    mov byte [app_action_deferred], 1
    jmp .done
.access_run:
    mov rsi, [ar_result + AR_PAYLOAD]
    test rsi, rsi
    jz .done
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    jmp app_run_action
.access_list:
    call app_access_list
    jmp .done
.audio_input_probe:
    cmp r12d, 1
    jne .usage
    call snd_capture_ready
    test eax, eax
    jz .capture_absent
    call audio_capture_open
    test eax, eax
    jnz .capture_absent
    mov rdi, 100000000
    call delay_ns
    lea rdi, [io_buf]
    mov esi, 1024
    call snd_capture_read
    mov r13d, eax
    call audio_capture_stop
    mov rsi, msg_capture_bytes
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.capture_absent:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_capture_absent
    call app_print
    jmp .done

.graphics_capture_png:
    cmp r12d, 2
    jne .usage
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, [argv + 8]
    mov rdi, rbx
    call str_len
    mov [rsp + 4], eax
    mov edx, eax
    mov edi, 1
    mov rsi, rbx
    call fs_find
    test rax, rax
    jnz .shot_fail
    mov eax, [display_width]
    mov ebx, [display_height]
    imul eax, ebx
    shl eax, 2
    jc .shot_fail
    mov r12d, eax                   ; rgba bytes
    test eax, eax
    jz .shot_fail
    ; The filesystem borrows ordinary CPU addresses. Reserve only the
    ; exact pages covering the two adjacent buffer capacities; the encoder
    ; owns its work memory (display_capture_png_cursor).
    lea edi, [eax + eax + 65536 + 4095]
    shr edi, 12
    mov [rsp + 0], edi
    call vmap_alloc
    test rax, rax
    jz .shot_fail
    mov r13, rax                    ; packed pixels
    lea r14, [r13 + r12]            ; PNG destination
    ; capture through the explicit-cursor entry
    mov rdi, r14
    mov esi, r12d
    add esi, 65536
    mov rdx, r13
    mov ecx, r12d
    lea r8, [rsp + 16]             ; qword PNG size
    call display_capture_png_cursor
    test eax, eax
    jnz .shot_free_all
    mov edx, [rsp + 4]
    mov edi, 1
    mov rsi, [argv + 8]
    mov ecx, 1
    lea r8, [file_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .shot_free_all
    mov rdi, [file_id]
    xor esi, esi
    mov rdx, r14
    mov ecx, [rsp + 16]
    lea r9, [ui_fs_op]
    call fs_write
    cmp eax, [rsp + 16]
    jne .shot_free_all
    mov rsi, msg_screenshot_ok
    call app_print
    xor ebx, ebx
    jmp .shot_release
.shot_free_all:
    mov ebx, 1
.shot_release:
    mov rdi, r13
    mov esi, [rsp + 0]
    call vmap_free
    jmp .shot_out
.shot_fail:
    mov ebx, 1
.shot_out:
    mov eax, ebx
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    test eax, eax
    jnz .screenshot_fail
    jmp .done
.screenshot_fail:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_screenshot_fail
    call app_print
    jmp .done

.graphics_resize:
    cmp r12d, 3
    jne .usage
    mov rdi, [argv + 8]
    call app_parse_token_u64
    jc .usage
    cmp rax, 640
    jb .usage
    cmp rax, 8192
    ja .usage
    mov r13d, eax
    mov rdi, [argv + 16]
    call app_parse_token_u64
    jc .usage
    cmp rax, 400
    jb .usage
    cmp rax, 8192
    ja .usage
    mov edi, r13d
    mov esi, eax
    call ui_resize_workspace
    lea rsi, [msg_graphics_resized]
    test eax, eax
    jz .graphics_resize_result
    mov dword [shell_result + SR_STATUS], 1
    lea rsi, [msg_graphics_resize_failed]
.graphics_resize_result:
    call app_print
    jmp .done

.graphics_report:
    lea rsi, [msg_gfx_frames]
    call app_print
    mov rdi, [disp_stat_frames]
    call app_put_dec
    lea rsi, [msg_gfx_renders]
    call app_print
    mov rdi, [disp_stat_renders]
    call app_put_dec
    lea rsi, [msg_gfx_cycles]
    call app_print
    mov rdi, [disp_stat_render_tsc]
    call app_put_dec
    lea rsi, [msg_gfx_transfers]
    call app_print
    mov rdi, [disp_stat_transfers]
    call app_put_dec
    lea rsi, [msg_gfx_bytes]
    call app_print
    mov rdi, [disp_stat_bytes]
    call app_put_dec
    lea rsi, [msg_gfx_binds]
    call app_print
    mov rdi, [disp_stat_binds]
    call app_put_dec
    lea rsi, [msg_gfx_flushes]
    call app_print
    mov rdi, [disp_stat_flushes]
    call app_put_dec
    lea rsi, [msg_gfx_prep]
    call app_print
    mov rdi, [render_prepare_tsc]
    call app_put_dec
    lea rsi, [msg_gfx_exec]
    call app_print
    mov rdi, [render_exec_tsc]
    call app_put_dec
    lea rsi, [msg_gfx_remote_tiles]
    call app_print
    mov rdi, [render_remote_tiles]
    call app_put_dec
    mov al, 10
    call app_putc
    lea rsi, [msg_gfx_mode]
    call app_print
    mov edi, [display_width]
    call app_put_dec
    mov al, 'x'
    call app_putc
    mov edi, [display_height]
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.mixplay:
    ; two simultaneous tones: two sources mixed by the audio engine
    mov edi, MIX_DEMO_HZ_LOW
    mov esi, MIX_DEMO_MS
    movsd xmm0, [mix_demo_level]
    call player_start_tone
    test eax, eax
    jnz .mixplay_status
    mov edi, MIX_DEMO_HZ_HIGH
    mov esi, MIX_DEMO_MS
    movsd xmm0, [mix_demo_level]
    call player_start_tone
.mixplay_status:
    push rax
    test eax, eax
    jz .mixplay_print
    mov dword [shell_result + SR_STATUS], 1
.mixplay_print:
    mov rsi, msg_mixplay
    call app_print
    pop rdi
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.tcplist:
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_LIST
    lea rax, [tcp_list]
    mov [app_nrq + NRQ_ARG0], rax
    mov qword [app_nrq + NRQ_ARG1], 64
    lea rsi, [app_tcplist_done]
    call app_request_begin
    jmp .done
.tcpclose:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_CLOSE
    mov [app_nrq + NRQ_ARG0], rax
    mov qword [app_nrq + NRQ_ARG1], NET_TCP_CLOSE_GRACEFUL
    lea rsi, [app_tcpclose_done]
    call app_request_begin
    jmp .done
.tcpstats:
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_STATS
    lea rax, [tcp_stats]
    mov [app_nrq + NRQ_ARG0], rax
    lea rsi, [app_tcpstats_done]
    call app_request_begin
    jmp .done
.tcpconnect:
    cmp r12d, 6
    jne .usage
    call app_parse_endpoint
    test eax, eax
    jnz .usage
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_CONNECT
    mov eax, edi
    mov [app_nrq + NRQ_ARG0], rax
    mov eax, esi
    mov [app_nrq + NRQ_ARG1], rax
    lea rsi, [app_tcpconnect_done]
    call app_request_begin
    jmp .done
.tcpstate:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov edi, eax
    call net_tcp_state
    mov rsi, msg_tcp_state
    call app_print
    mov edi, eax
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.tcpsend:
    cmp r12d, 3
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    mov r13d, eax
    lea rdi, [io_buf]
    mov ecx, 2
.tcpsend_join:
    cmp ecx, r12d
    jae .tcpsend_go
    lea rax, [argv]
    mov rsi, [rax + rcx*8]
    push rcx
    call append_token
    pop rcx
    inc ecx
    jmp .tcpsend_join
.tcpsend_go:
    mov byte [rdi], 0
    lea rsi, [io_buf]
    mov rdi, rsi
    call str_len
    mov edx, eax
    lea rsi, [io_buf]
    mov edi, r13d
    call net_tcp_send               ; self-locking; the owner task transmits
    mov rsi, msg_tcp_sent
    call app_print
    mov edi, eax
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.tcpread:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_parse_token_u32
    test rax, rax
    js .usage
    ; Print the count, then hex dump the first 256 bytes straight from the
    ; borrowed receive spans (under the connection lock) and release up to
    ; IO_BUF_SIZE bytes.
    mov r14d, eax                   ; connection id
    sub rsp, 16
    mov edi, eax
    call net_tcp_lock
    mov [rsp + 8], rax              ; lock token
    mov edi, r14d
    call net_tcp_peek
    mov r13d, ecx                   ; all readable bytes
    cmp r13d, IO_BUF_SIZE
    jbe .tcpread_count
    mov r13d, IO_BUF_SIZE
.tcpread_count:
    mov rsi, msg_tcp_read
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, 10
    call app_putc
    mov r15d, r13d                  ; bytes left to release
    mov r12d, 256                   ; bytes left to dump
    mov dword [rsp], 0              ; first dump failure
.tcpread_span:
    test r15d, r15d
    jz .tcpread_end
    mov edi, r14d
    call net_tcp_peek
    test rax, rax
    jz .tcpread_end
    cmp edx, r15d
    jbe .tcpread_n
    mov edx, r15d
.tcpread_n:
    mov [rsp + 4], edx
    mov esi, edx
    cmp esi, r12d
    jbe .tcpread_dump
    mov esi, r12d
.tcpread_dump:
    test esi, esi
    jz .tcpread_consume
    sub r12d, esi
    mov rdi, rax
    call app_put_hex
    test eax, eax
    jz .tcpread_consume
    mov [rsp], eax
.tcpread_consume:
    mov edi, r14d
    mov esi, [rsp + 4]
    sub r15d, esi
    call net_tcp_consume
    jmp .tcpread_span
.tcpread_end:
    mov edi, r14d
    mov rsi, [rsp + 8]
    call net_tcp_unlock
    mov eax, [rsp]
    add rsp, 16
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .done
.transfer_receive:
    mov r15d, APP_XFER_RECEIVE
    jmp .transfer
.transfer_send:
    mov r15d, APP_XFER_SEND
.transfer:
    cmp r12d, 4
    jne .usage
    lea rax, [argv]
    mov rdi, [rax + 16]
    call app_parse_port
    test eax, eax
    jz .usage
    mov [app_xfer_port], eax
    lea rax, [argv]
    mov rdi, [rax + 24]
    call app_parse_token_u64
    jc .usage
    test rax, rax
    jz .usage
    mov [app_xfer_bytes], rax
    mov [app_xfer_dir], r15d
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_resolve_begin
    test eax, eax
    jnz .transfer_go
    test edx, edx
    jz .usage
    lea rax, [app_xfer_resolve_step]
    mov [app_pending_step], rax
    jmp .done
.transfer_go:
    mov edi, eax
    call app_xfer_go
    jmp .done
.resolve:
    cmp r12d, 2
    jb .usage
    lea rax, [argv]
    mov rdi, [rax + 8]
    call str_len
    test eax, eax
    jz .usage
    cmp eax, NRQ_NAME_MAX
    jae .resolve_long
    mov ecx, eax
    lea rax, [argv]
    mov rsi, [rax + 8]
    call app_resolve_submit
    lea rsi, [app_resolve_done]
    mov [app_nrq_done], rsi
    lea rax, [app_request_step]
    mov [app_pending_step], rax
    jmp .done
.resolve_long:
    mov rsi, msg_resolve_fail       ; longer than any DNS name (dns.inc)
    call app_print
    jmp .done
.httpget:
    cmp r12d, 5
    jb .usage
    mov qword [app_web_ca], 0       ; plain HTTP
    lea rax, [argv]
    mov rbx, [rax + 32]             ; target path
    jmp .web_dest
.httpsget:
    cmp r12d, 6
    jb .usage
    lea rax, [argv]
    mov rcx, [rax + 32]             ; trust-anchor file
    mov [app_web_ca], rcx
    mov rbx, [rax + 40]             ; target path
.web_dest:
    mov [app_web_path], rbx
    lea rax, [argv]
    mov rcx, [rax + 24]
    mov [app_web_host], rcx
    mov rdi, [rax + 16]
    call app_parse_port
    test eax, eax
    jz .usage
    mov [app_web_port], eax
    lea rax, [argv]
    mov rdi, [rax + 8]
    call app_resolve_begin
    test eax, eax
    jnz .web_go
    test edx, edx
    jz .usage
    lea rax, [app_web_resolve_step]
    mov [app_pending_step], rax
    jmp .done
.web_go:
    mov edi, eax
    call app_web_go
    jmp .done
.usage:
    mov dword [shell_result + SR_STATUS], 2
    mov rsi, msg_usage
    call app_print
    jmp .done
.notfound:
    mov rsi, msg_notfound
    call app_print
    jmp .done
.ioerr:
    mov rsi, msg_ioerr
    call app_print
.done:
    xor eax, eax                    ; APP_DONE, or APP_PENDING while a
    cmp qword [app_pending_step], 0 ; command waits (app_poll steps it)
    setne al
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; The shell media operation owns both spans until its synchronous handler
; returns. They are populated before use; no pre-clear is required.
; Returns RBX = workspace base and ZF = allocation failed.
media_workspace_acquire:
    mov edi, MEDIA_WORK_ORDER
    call buddy_alloc_order
    mov rbx, rax
    test rax, rax
    ret

; RBX = workspace base; preserve the handler's EAX result.
media_workspace_release:
    push rax
    mov rdi, rbx
    mov esi, 1 shl MEDIA_WORK_ORDER
    call pmm_free_contig
    pop rax
    ret

; rdi = destination cursor, rsi = token; appends token and one space,
; returns the advanced destination cursor in RDI.
append_token:
    mov rax, rdi
    mov rdi, rsi
.loop:
    mov dl, [rdi]
    test dl, dl
    jz .space
    mov [rax], dl
    inc rax
    inc rdi
    jmp .loop
.space:
    mov byte [rax], ' '
    inc rax
    mov rdi, rax
    ret

; rdi destination cursor, rsi NUL-terminated string; rdi advanced, no space
append_str:
.loop:
    mov al, [rsi]
    test al, al
    jz .done
    mov [rdi], al
    inc rdi
    inc rsi
    jmp .loop
.done:
    ret

; EDI = argc (at least 3). Return the counted document text in RSI:EAX.
; Join argv[2..argc) with single spaces, without a trailing separator.
join_document_text:
    mov r8d, edi
    lea rdi, [io_buf]
    mov r9d, 2
.token:
    mov rsi, [argv + r9 * 8]
    call append_str
    inc r9d
    cmp r9d, r8d
    jae .joined
    mov byte [rdi], ' '
    inc rdi
    jmp .token
.joined:
    lea rsi, [io_buf]
    mov rax, rdi
    sub rax, rsi
    ret


; rdi=source object, rsi=destination object, rdx=length, ecx=copy flag
; eax=0 ok, -1 read/write failure. Hashes the source bytes into backup_sha.
backup_stream:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    xor ebx, ebx
.loop:
    cmp rbx, r14
    jae .ok
    mov rax, r14
    sub rax, rbx
    cmp rax, IO_BUF_SIZE
    jbe .chunk
    mov rax, IO_BUF_SIZE
.chunk:
    mov [rsp], rax
    mov rdi, r12
    mov rsi, rbx
    lea rdx, [io_buf]
    mov ecx, eax
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [rsp]
    jne .bad
    lea rdi, [backup_sha]
    lea rsi, [io_buf]
    mov rdx, [rsp]
    call crypto_sha256_update
    test r15d, r15d
    jz .next
    mov rdi, r13
    mov rsi, rbx
    lea rdx, [io_buf]
    mov ecx, [rsp]
    lea r9, [ui_fs_op]
    call fs_write
    cmp eax, [rsp]
    jne .bad
.next:
    add rbx, [rsp]
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi NUL-terminated token -> zero-extended u32 value or -1
app_parse_token_u32:
    call app_parse_token_u64
    jc .bad
    mov ecx, -1
    cmp rax, rcx
    jbe .done
.bad:
    mov rax, -1
.done:
    ret

; A token uses an unbounded sentinel and stops at its guaranteed NUL.
app_parse_token_u64:
    mov rsi, -1
; A byte span must contain exactly its declared length of decimal digits.
; Both entries return the value in RAX with CF clear, or set CF on error.
app_parse_u64:
    test rsi, rsi
    jz .bad
    xor eax, eax
    xor ecx, ecx
    mov r8, 1844674407370955161      ; UINT64_MAX / 10
.loop:
    cmp rcx, rsi
    jae .done
    movzx edx, byte [rdi + rcx]
    sub edx, '0'
    cmp edx, 9
    ja .nondigit
    cmp rax, r8
    ja .bad
    lea rax, [rax + rax*4]
    add rax, rax
    add rax, rdx
    jc .bad
    inc rcx
    jmp .loop
.done:
    clc
    ret
.nondigit:
    cmp edx, -'0'
    jne .bad
    cmp rsi, -1
    jne .bad
    test rcx, rcx
    jnz .done
.bad:
    stc
    ret

; ------------------------------------------------------ pending commands ---
; A shell command that needs the network does not wait: its handler starts
; the work (a net request, runtime/net/net_req.inc, or a resumable client)
; and sets app_pending_step.  app_execute then returns APP_PENDING and the
; shell keeps its prompt pending.  On every wake of the UI task app_poll
; first takes the typed keys as type-ahead, then calls the step, which
; returns APP_PENDING with rdx = the deadline to be stepped again without an
; event (WAIT_FOREVER when only an event can advance it), or APP_DONE after
; printing its result; the shell then draws its prompt and replays the
; type-ahead through the line editor.
;
; Type-ahead (a cooked-terminal discipline): printable keys and Enter are
; buffered and echoed at once to console and serial; Backspace drops the
; last buffered key of the current line and echoes the erase; Ctrl-C asks
; the pending command to cancel (app_pending_cancel), which the step turns
; into an abort of its connection.  Other keys are ignored while a command
; is pending.  Owner of all of this: the UI task.

; -> rax the deadline for the next app_poll without an event.
app_pending_poll:
    push rbx
.keys:
    call input_has_char
    test eax, eax
    jz .step
    call input_get_char
    cmp eax, -1
    je .step
    and eax, not INPUT_KEY_SHIFT
    mov edi, eax
    call app_typeahead_key
    jmp .keys
.step:
    call qword [app_pending_step]
    cmp eax, APP_PENDING
    jne .finished
    mov rax, rdx
    pop rbx
    ret
.finished:
    mov qword [app_pending_step], 0
    mov byte [app_pending_cancel], 0
    call app_command_finished
    call app_typeahead_replay
    mov rax, WAIT_FOREVER
    cmp qword [app_pending_step], 0
    je .out
    xor eax, eax                    ; a replayed line started a command: step it now
.out:
    pop rbx
    ret

; edi = key typed while a command is pending.
app_typeahead_key:
    cmp edi, 3
    je .cancel
    cmp edi, INPUT_KEY_CTRL or 'c'
    je .cancel
    cmp edi, 8
    je .erase
    cmp edi, 127
    je .erase
    cmp edi, 13
    je .enter
    cmp edi, 10
    je .enter
    cmp edi, ' '
    jb .ignore
    cmp edi, '~'
    ja .ignore
.store:
    mov eax, [app_ta_len]
    cmp eax, APP_TYPEAHEAD_MAX
    jae .ignore
    mov [app_ta + rax*4], edi
    inc dword [app_ta_len]
    mov eax, edi
    jmp serial_putc                 ; the echo of type-ahead is the log's

.enter:
    mov edi, 10
    jmp .store
.erase:
    mov eax, [app_ta_len]
    test eax, eax
    jz .ignore
    cmp dword [app_ta + rax*4 - 4], 10
    je .ignore                      ; a finished line is not edited
    dec dword [app_ta_len]
    sub rsp, 8
    mov al, 8
    call serial_putc
    mov al, ' '
    call serial_putc
    mov al, 8
    call serial_putc
    add rsp, 8
    ret
.cancel:
    mov byte [app_pending_cancel], 1
.ignore:
    ret

; Feed the type-ahead to the line editor.  A replayed Enter may start
; another pending command: the keys after it stay buffered for it.
app_typeahead_replay:
    push rbx
    push r12
    sub rsp, 8
    xor ebx, ebx
.loop:
    cmp ebx, [app_ta_len]
    jae .all
    cmp byte [app_mode], 0
    jne .all                        ; the editor or palette took over
    mov edi, [app_ta + rbx*4]
    inc ebx
    call shell_key
    cmp qword [app_pending_step], 0
    je .loop
    mov ecx, [app_ta_len]
    sub ecx, ebx
    mov [app_ta_len], ecx
    lea rsi, [app_ta + rbx*4]
    lea rdi, [app_ta]
    rep movsd
    jmp .out
.all:
    mov dword [app_ta_len], 0
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Command result helpers for steps (outside app_execute's frame).
app_usage:
    mov dword [shell_result + SR_STATUS], 2
    mov rsi, msg_usage
    jmp app_print

; rsi = continuation run once app_nrq completes (fields set by the caller).
app_request_begin:
    mov [app_nrq_done], rsi
    sub rsp, 8
    lea rdi, [app_nrq]
    call net_request
    add rsp, 8
    lea rax, [app_request_step]
    mov [app_pending_step], rax
    ret

; A request cannot be withdrawn: every op completes (net_req.inc), so the
; command ends with it even after Ctrl-C.
app_request_step:
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait
    sub rsp, 8
    call qword [app_nrq_done]
    add rsp, 8
    mov eax, APP_DONE
    ret
.wait:
    mov rdx, WAIT_FOREVER
    mov eax, APP_PENDING
    ret

app_tcplist_done:
    push rbx
    push r12
    push r13
    mov r13, [app_nrq + NRQ_RESULT]
    mov rsi, msg_tcp_list
    call app_print
    mov edi, r13d
    call app_put_dec
    mov al, 10
    call app_putc
    xor r12d, r12d
.loop:
    cmp r12d, r13d
    jae .out
    mov eax, r12d
    imul rax, NET_TCP_LIST_SIZE
    lea rbx, [tcp_list + rax]
    mov edi, [rbx + NTLS_ID]
    call app_put_dec
    mov al, ':'
    call app_putc
    mov edi, [rbx + NTLS_STATE]
    call app_put_dec
    mov al, ' '
    call app_putc
    inc r12d
    jmp .loop
.out:
    pop r13
    pop r12
    pop rbx
    ret

app_tcpclose_done:
    mov rsi, msg_tcp_close
    jmp app_result_line

app_tcpconnect_done:
    mov rsi, msg_tcp_id
; rsi = label: print "<label><NRQ_RESULT>\n".
app_result_line:
    sub rsp, 8
    call app_print
    mov edi, [app_nrq + NRQ_RESULT]
    call app_put_dec
    mov al, 10
    call app_putc
    add rsp, 8
    ret

app_tcpstats_done:
    sub rsp, 8
    mov rsi, msg_tcp_stats
    call app_print
    mov edi, [tcp_stats + NTST_LIVE]
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, [tcp_stats + NTST_TIMEWAIT]
    call app_put_dec
    mov al, 10
    call app_putc
    add rsp, 8
    ret

; rsi = name, ecx = length (< NRQ_NAME_MAX): submit an A query.
app_resolve_submit:
    lea rdi, [app_nrq + NRQ_NAME]
    mov eax, ecx
    mov [app_nrq + NRQ_ARG1], rax
    rep movsb
    mov qword [app_nrq + NRQ_ARG0], DNS_QTYPE_A
    mov dword [app_nrq + NRQ_OP], NRQ_RESOLVE
    lea rdi, [app_nrq]
    jmp net_request

app_resolve_done:
    push rbx
    mov rax, [app_nrq + NRQ_RESULT]
    cmp eax, DNS_ENORESOLVER
    je .none
    test eax, eax
    jnz .fail
    mov ebx, [app_nrq + NRQ_ADDR]
    mov edi, ebx
    shr edi, 24
    call app_put_dec
    mov al, '.'
    call app_putc
    mov edi, ebx
    shr edi, 16
    and edi, 0xFF
    call app_put_dec
    mov al, '.'
    call app_putc
    mov edi, ebx
    shr edi, 8
    and edi, 0xFF
    call app_put_dec
    mov al, '.'
    call app_putc
    mov edi, ebx
    and edi, 0xFF
    call app_put_dec
    mov al, 10
    call app_putc
    pop rbx
    ret
.none:
    mov rsi, msg_resolve_none
    call app_print
    pop rbx
    ret
.fail:
    mov rsi, msg_resolve_fail
    call app_print
    pop rbx
    ret

; rdi = host text -> eax IPv4 host order for a dotted literal (no lookup);
; eax 0 with edx 1 when a resolve request for the name was submitted
; (app_resolve_result reads it once app_nrq completes); eax 0 with edx 0
; when the text can name nothing.
app_resolve_begin:
    push rbx
    mov rbx, rdi
    call app_parse_ipv4
    test eax, eax
    jnz .out
    mov rdi, rbx
    call str_len
    xor edx, edx
    test eax, eax
    jz .out
    cmp eax, NRQ_NAME_MAX
    jae .none
    mov ecx, eax
    mov rsi, rbx
    call app_resolve_submit
    xor eax, eax
    mov edx, 1
    jmp .out
.none:
    xor eax, eax
    xor edx, edx
.out:
    pop rbx
    ret

; -> eax IPv4 host order from the completed resolve request, 0 when it
; failed.
app_resolve_result:
    xor eax, eax
    cmp qword [app_nrq + NRQ_RESULT], DNS_DONE
    jne .out
    mov eax, [app_nrq + NRQ_ADDR]
.out:
    ret

; Typed input that follows a command waits for the frame showing the
; command's output: app_command_finished closes the command and draws the
; prompt, and from then app_input_held keeps app_poll from taking typed
; input (keys and serial lines share one intake queue) until a frame
; rendered after that has had its controls synced (ui_frame_seq moved past
; the value at the finish), so whatever the next command reads of the
; screen - `access` records, a person's eyes - shows the previous command's
; output.  The hold starts in the finishing pass (its view update has not
; run yet) and ends in a later pass once the sequence moved or no frame is
; owed or can be presented (display_has_work clear: no display, suspended,
; every damage presented).  The keys stay in the input ring meanwhile;
; render and display completions wake ui_task.  Pointer activations are
; not held: ui_poll hit-tests them against the controls on screen.
app_command_finished:
    sub rsp, 8
    mov rax, [ui_frame_seq]
    mov [app_frame_seq0], rax
    mov byte [app_frame_owed], 1
    mov byte [app_frame_armed], 0
    call shell_after_execute
    add rsp, 8
    ret

; -> eax 1 while typed input waits for a finished command's frame
app_input_held:
    cmp byte [app_frame_owed], 0
    je .free
    cmp byte [app_frame_armed], 0
    je .hold
    mov rax, [ui_frame_seq]
    cmp rax, [app_frame_seq0]
    jne .release
    sub rsp, 8
    call display_has_work
    add rsp, 8
    test eax, eax
    jz .release
.hold:
    mov eax, 1
    ret
.release:
    mov byte [app_frame_owed], 0
.free:
    xor eax, eax
    ret

; Print the control records: "access records N", then one line per record.
app_access_list:
    push r12
    mov rsi, msg_access_hdr
    call app_print
    call access_count
    mov edi, eax
    call app_put_dec
    mov al, 10
    call app_putc
    mov r12d, -1
.next:
    mov edi, r12d
    call access_next
    test eax, eax
    js .out
    mov r12d, eax
    mov edi, r12d
    call access_label
    mov rdi, rax
    push rdi
    call str_len
    pop rdi
    mov esi, eax
    call app_put_bytes
    mov rsi, msg_access_role
    call app_print
    mov edi, r12d
    call access_role
    mov edi, eax
    call app_put_dec
    mov rsi, msg_access_state
    call app_print
    mov edi, r12d
    call access_state
    mov edi, eax
    call app_put_dec
    mov rsi, msg_access_bounds
    call app_print
    sub rsp, 32
    lea rsi, [rsp]
    mov edi, r12d
    call access_bounds
    mov edi, [rsp + 0]
    call app_put_dec
    mov al, ','
    call app_putc
    mov edi, [rsp + 4]
    call app_put_dec
    mov al, ','
    call app_putc
    mov edi, [rsp + 8]
    call app_put_dec
    mov al, ','
    call app_putc
    mov edi, [rsp + 12]
    call app_put_dec
    add rsp, 32
    lea rsi, [msg_access_handle]
    call app_print
    mov edi, r12d
    call access_handle
    mov edi, eax
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .next
.out:
    pop r12
    ret

; transfer-receive / transfer-send: the address resolves first.
app_xfer_resolve_step:
    sub rsp, 8
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait
    call app_resolve_result
    test eax, eax
    jz .unresolved
    mov edi, eax
    call app_xfer_go
    add rsp, 8
    jmp app_xfer_step
.unresolved:
    call app_usage
    mov eax, APP_DONE
    add rsp, 8
    ret
.wait:
    mov rdx, WAIT_FOREVER
    mov eax, APP_PENDING
    add rsp, 8
    ret

; edi = IPv4: start the transfer and make it the pending step.
app_xfer_go:
    sub rsp, 8
    mov esi, [app_xfer_port]
    mov rdx, [app_xfer_bytes]
    mov ecx, [app_xfer_dir]
    lea r8, [hash_out]
    call app_net_transfer_start
    lea rax, [app_xfer_step]
    mov [app_pending_step], rax
    add rsp, 8
    ret

app_xfer_step:
    push rbx
    push r12
    sub rsp, 8
    cmp byte [app_pending_cancel], 0
    je .step
    call app_net_transfer_cancel
.step:
    call app_net_transfer_step
    cmp eax, APP_XFER_PENDING
    je .pending
    test eax, eax
    jnz .fail
    mov rsi, msg_transfer_sha
    call app_print
    lea rdi, [hash_out]
    mov esi, 32
    call app_put_hex
    test eax, eax
    jnz .ioerr
    mov al, 10
    call app_putc
    jmp .done
.ioerr:
    mov rsi, msg_ioerr
    call app_print
    jmp .done
.fail:
    mov rbx, rdx
    mov r12d, eax
    mov rsi, msg_transfer_failed
    call app_print
    lea rax, [transfer_reasons]
    mov rsi, [rax + r12*8 - 8]
    call app_print
    mov rsi, msg_transfer_at
    call app_print
    mov rdi, rbx
    call app_put_dec
    mov al, 10
    call app_putc
.done:
    mov eax, APP_DONE
    jmp .out
.pending:
    mov eax, APP_PENDING
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; fetch-http / fetch-https: the address resolves first.
app_web_resolve_step:
    sub rsp, 8
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait
    call app_resolve_result
    test eax, eax
    jz .unresolved
    mov edi, eax
    call app_web_go
    add rsp, 8
    cmp qword [app_pending_step], 0
    je .finished
    jmp app_web_step
.unresolved:
    call app_usage
.finished:
    mov eax, APP_DONE
    add rsp, 8
    ret
.wait:
    mov rdx, WAIT_FOREVER
    mov eax, APP_PENDING
    add rsp, 8
    ret

; edi = IPv4: start the exchange; pending unless it fails at once, which
; is reported here (app_pending_step 0).
app_web_go:
    sub rsp, 8
    mov esi, [app_web_port]
    mov rdx, [app_web_host]
    mov rcx, [app_web_path]
    mov r8, [app_web_ca]
    call web_get_start
    cmp eax, WEB_PENDING
    jne .failed
    lea rax, [app_web_step]
    mov [app_pending_step], rax
    add rsp, 8
    ret
.failed:
    mov qword [app_pending_step], 0
    call app_web_report
    add rsp, 8
    ret

app_web_step:
    sub rsp, 8
    cmp byte [app_pending_cancel], 0
    je .step
    call web_get_cancel
.step:
    call web_get_step
    cmp eax, WEB_PENDING
    je .pending
    call app_web_report
    mov eax, APP_DONE
    add rsp, 8
    ret
.pending:
    mov eax, APP_PENDING
    add rsp, 8
    ret

; eax = web_get result: print "HTTP <status> body bytes <received>[
; <transfer coding>][ <content coding>]" (the body is reported as received,
; never decoded), or the failure line.
app_web_report:
    sub rsp, 8
    test eax, eax
    jz .report
    mov rsi, msg_http_fail
    cmp eax, WEB_E_RESPONSE
    je .fail
    mov rsi, msg_http_get_fail
.fail:
    call app_print
    add rsp, 8
    ret
.report:
    mov rsi, msg_http_status
    call app_print
    mov edi, [web_resp + WR_STATUS]
    call app_put_dec
    mov rsi, msg_http_body
    call app_print
    mov rdi, [web_resp + WR_BODY_LEN]
    call app_put_dec
    mov rdi, [web_resp + WR_FRAMING]
    mov rsi, [web_resp + WR_FRAMING_LEN]
    call .token
    mov rdi, [web_resp + WR_CODING]
    mov rsi, [web_resp + WR_CODING_LEN]
    call .token
    mov al, 10
    call app_putc
    add rsp, 8
    ret
; rdi/rsi = coding span: print " <span>" when nonempty.
.token:
    test rsi, rsi
    jz .token_out
    push rdi
    push rsi
    mov al, ' '
    call app_putc
    pop rsi
    pop rdi
    sub rsp, 8
    call app_put_bytes
    add rsp, 8
.token_out:
    ret

; audio-stream-play: connect, read the stream into the media workspace
; until the peer ends it, the span fills or SP_IDLE_NS pass without a byte,
; close, store the bytes as /stream.audio and start streaming playback of
; that file (app_media_play).
app_sp_step:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, [app_sp_ws]
    mov eax, [app_sp_phase]
    cmp eax, SP_CONNECT
    je .connect
    cmp eax, SP_CLOSING
    je .closing
    cmp eax, SP_ABORTING
    je .aborting
    cmp byte [app_pending_cancel], 0
    jne .abort
    cmp eax, SP_HANDSHAKE
    je .handshake
    jmp .read

.connect:
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov rax, [app_nrq + NRQ_RESULT]
    test eax, eax
    js .fail
    mov [app_sp_conn], eax
    cmp byte [app_pending_cancel], 0
    jne .abort
    call time_now_ns
    mov rcx, SP_CONNECT_NS
    add rax, rcx
    mov [app_sp_deadline], rax
    mov dword [app_sp_phase], SP_HANDSHAKE
.handshake:
    mov edi, [app_sp_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .established
    test eax, eax
    jz .fail                        ; the connection is gone
    call time_now_ns
    cmp rax, [app_sp_deadline]
    jae .abort
    jmp .wait_deadline
.established:
    mov dword [app_sp_total], 0
    mov byte [app_sp_eof], 0
    call .progress
    mov dword [app_sp_phase], SP_READ
.read:
    mov edi, [app_sp_conn]
    mov eax, [app_sp_total]
    lea rsi, [rbx + rax]
    mov edx, MEDIA_SPAN_BYTES
    sub edx, eax
    call net_tcp_read               ; self-locking copy into the workspace
    test eax, eax
    jz .read_idle
    add [app_sp_total], eax
    call .progress
    cmp dword [app_sp_total], MEDIA_SPAN_BYTES - 8192
    jae .write
    jmp .read
.read_idle:
    cmp byte [app_sp_eof], 0
    jne .write                      ; the stream ended and every byte is in
    mov edi, [app_sp_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .read_wait
    cmp eax, NET_TCP_SYN_SENT
    je .read_wait
    ; The FIN is in: one more read takes every byte before it.
    mov byte [app_sp_eof], 1
    jmp .read
.read_wait:
    call time_now_ns
    cmp rax, [app_sp_deadline]
    jae .write
    jmp .wait_deadline
.write:
    mov r12d, NET_TCP_CLOSE_GRACEFUL ; the stream was read
    mov dword [app_sp_phase], SP_CLOSING
    jmp .close
.abort:
    mov r12d, NET_TCP_CLOSE_ABORT
    mov dword [app_sp_phase], SP_ABORTING
.close:
    mov dword [app_nrq + NRQ_OP], NRQ_TCP_CLOSE
    mov eax, [app_sp_conn]
    mov [app_nrq + NRQ_ARG0], rax
    mov eax, r12d
    mov [app_nrq + NRQ_ARG1], rax
    lea rdi, [app_nrq]
    call net_request
    jmp .wait_event
.aborting:
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    jmp .fail
.closing:
    cmp dword [app_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov r12d, [app_sp_total]
    test r12d, r12d
    jz .fail
    ; replace /stream.audio
    lea rdi, [stream_name]
    mov rsi, rbx
    mov edx, r12d
    call app_media_write_file
    test eax, eax
    jnz .fail
    ; the workspace held the received bytes only: play streams the file
    call media_workspace_release
    lea rdi, [stream_name]
    call app_play_audio
    push rax
    mov rsi, msg_stream_status
    call app_print
    pop rdi
    call app_put_dec
    mov al, ' '
    call app_putc
    mov edi, r12d
    call app_put_dec
    mov al, 10
    call app_putc
    jmp .done
.fail:
    call media_workspace_release
    mov rsi, msg_stream_fail
    call app_print
.done:
    mov eax, APP_DONE
    jmp .out
.wait_deadline:
    mov rdx, [app_sp_deadline]
    mov eax, APP_PENDING
    jmp .out
.wait_event:
    mov rdx, WAIT_FOREVER
    mov eax, APP_PENDING
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret
; app_sp_deadline = now + SP_IDLE_NS.
.progress:
    sub rsp, 8
    call time_now_ns
    mov rcx, SP_IDLE_NS
    add rax, rcx
    mov [app_sp_deadline], rax
    add rsp, 8
    ret

; rdi dotted IPv4 text -> eax host-order address, or 0 if invalid
app_parse_ipv4:
    xor eax, eax
    xor ecx, ecx
.octet:
    xor edx, edx
    xor r8d, r8d
.digit:
    movzx r9d, byte [rdi]
    sub r9d, '0'
    cmp r9d, 9
    ja .digit_done
    imul edx, edx, 10
    add edx, r9d
    cmp edx, 255
    ja .bad
    inc r8d
    inc rdi
    jmp .digit
.digit_done:
    test r8d, r8d
    jz .bad
    shl eax, 8
    or eax, edx
    inc ecx
    movzx r9d, byte [rdi]
    test r9d, r9d
    jz .end
    cmp r9d, '.'
    jne .bad
    cmp ecx, 4
    jae .bad
    inc rdi
    jmp .octet
.end:
    cmp ecx, 4
    jne .bad
    ret
.bad:
    xor eax, eax
    ret

; rdi = exact name -> rax immutable command record or zero.
shell_lookup:
    push rbx
    push r12
    mov rbx, rdi
    lea r12, [shell_cmd_table]
.next:
    mov rdi, rbx
    mov rsi, [r12 + CMD_NAME]
    call str_eq
    test eax, eax
    jnz .hit
    add r12, CMD_SIZE
    cmp r12, shell_cmd_table_end
    jb .next
    xor r12d, r12d
.hit:
    mov rax, r12
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- documents, media --
OPEN_ANY   = 0                      ; open: embed or render by type
OPEN_PLAY  = 1                      ; play: audio starts at once
OPEN_IMAGE = 2                      ; image-view: images only

; rdi = NUL-terminated name -> eax 1 when it ends in ".md"
app_is_markdown_name:
    xor esi, esi
.len:
    cmp byte [rdi + rsi], 0
    je app_md_suffix
    inc esi
    jmp .len
; rdi = name bytes, esi = length -> eax 1 when they end in ".md"
app_md_suffix:
    xor eax, eax
    cmp esi, 3
    jb .no
    cmp byte [rdi + rsi - 3], '.'
    jne .no
    cmp word [rdi + rsi - 2], 'md'
    jne .no
    mov eax, 1
.no:
    ret

; rdi = NUL-terminated path -> eax object id (0 when missing: reported),
; edx path length, sniffed kind in [open_kind], size in [file_len]
app_find_media:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    call str_len
    mov r12d, eax
    mov edi, 1
    mov rsi, rbx
    mov edx, r12d
    call fs_find
    test rax, rax
    jz .missing
    mov [open_id], rax
    mov rdi, rax
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .io
    mov rdi, [open_id]
    xor esi, esi
    lea rdx, [io_buf]
    mov ecx, MEDIA_SNIFF_WINDOW
    lea r9, [ui_fs_op]
    call fs_read
    test eax, eax
    js .io
    mov [open_sniffed], eax
    mov rdi, rbx
    mov esi, r12d
    call app_md_suffix
    mov edx, eax                    ; MEDIA_SNIFF_MD
    lea rdi, [io_buf]
    mov esi, [open_sniffed]
    call media_sniff
    mov [open_kind], eax
    mov rax, [open_id]
    mov edx, r12d
    jmp .out
.missing:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_notfound
    call app_print
    xor eax, eax
    jmp .out
.io:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_ioerr
    call app_print
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; app_open_media(rdi = NUL-terminated path, esi = OPEN_*): show a document
; in the notebook by its sniffed type - images, SVG drawings, audio and
; video as embed blocks (`play` starts audio and video at once), Markdown
; rendered, text as output.
app_open_media:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    call app_find_media
    test rax, rax
    jz .out
    mov r13d, edx
    mov eax, [open_kind]
    cmp eax, MEDIA_KIND_PNG
    jb .not_image
    cmp eax, MEDIA_KIND_WEBP
    ja .not_image
    mov rdi, rbx
    mov esi, r13d
    mov edx, OUT_EMBED_IMAGE
    call out_embed
    jmp .out
.not_image:
    cmp r12d, OPEN_IMAGE
    jne .other
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_not_image
    call app_print
    jmp .out
.other:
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
    cmp eax, MEDIA_KIND_MARKDOWN
    je .text
    cmp eax, MEDIA_KIND_TEXT
    je .text
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_unknown_media
    call app_print
    jmp .out
.svg:
    mov rdi, rbx
    mov esi, r13d
    mov edx, OUT_EMBED_SVG
    call out_embed
    jmp .out
.audio:
    cmp r12d, OPEN_PLAY
    je .play
    mov rdi, rbx
    mov esi, r13d
    mov edx, OUT_EMBED_AUDIO
    call out_embed
    jmp .out
.play:
    mov rdi, rbx
    mov esi, r13d
    mov rdx, [open_id]
    call nbv_play_embed
    jmp .out
.video:
    mov rdi, rbx
    mov esi, r13d
    mov edx, OUT_EMBED_VIDEO
    call out_embed
    cmp r12d, OPEN_PLAY
    jne .out
    mov rbx, rax                    ; the embed line's offset
    call out_flush
    extrn out_nb
    mov edi, [out_nb]
    mov rsi, rbx
    extrn nbv_autoplay
    call nbv_autoplay
    jmp .out
.text:
    ; the whole document: rendered when it is Markdown
    mov rsi, [file_len]
    cmp rsi, 0x7FFFFFFF
    ja .too_big
    inc rsi
    call mdoc_scratch
    test rax, rax
    jz .too_big
    mov r12, rax
    mov rdi, [open_id]
    xor esi, esi
    mov rdx, r12
    mov ecx, [file_len]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [file_len]
    jne .io
    mov rdi, r12
    mov esi, eax
    cmp dword [open_kind], MEDIA_KIND_MARKDOWN
    jne .plain
    call out_md
    jmp .out
.plain:
    call out_write
    jmp .out
.io:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_ioerr
    call app_print
    jmp .out
.too_big:
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_media_oom
    call app_print
.out:
    pop r13
    pop r12
    pop rbx
    ret

; app_play_audio(rdi = NUL-terminated path) -> eax PLAYER_* of the player
; opened for the new audio embed and rdx its duration frames, or eax -1
; when the path is missing or not audio (reported).
app_play_audio:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    call app_find_media
    test rax, rax
    jz .reported
    mov r12d, edx
    mov eax, [open_kind]
    cmp eax, MEDIA_KIND_OGG
    je .audio
    cmp eax, MEDIA_KIND_WAV
    je .audio
    cmp eax, MEDIA_KIND_FLAC
    je .audio
    mov dword [shell_result + SR_STATUS], 1
    mov rsi, msg_not_audio
    call app_print
.reported:
    mov eax, -1
    jmp .out
.audio:
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [open_id]
    call nbv_play_embed
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; fs_list callback: one Markdown table row per collection-1 document.
docs_list_cb:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    cmp qword [rdi], 1
    jne .next
    mov rbx, rsi
    cmp qword [docs_len], DOCS_MAX - 512
    jb .room
    mov byte [docs_truncated], 1
    jmp .next
.room:
    mov r12d, [rbx + NV_LEN]
    cmp r12d, 24
    jbe .name_len
    mov r12d, 24
.name_len:
    lea rdi, [docs_md]
    add rdi, [docs_len]
    mov word [rdi], '| '
    mov byte [rdi + 2], '['
    add rdi, 3
    lea rsi, [rbx + NV_NAME]
    mov ecx, r12d
    call .escape
    mov dword [rdi], '](<'
    add rdi, 3
    lea rsi, [rbx + NV_NAME]
    mov ecx, r12d
    call .escape
    mov dword [rdi], '>) |'
    mov byte [rdi + 4], ' '
    add rdi, 5
    mov r13, rdi
    mov rdi, [rbx + NV_ID]
    lea rsi, [file_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    mov rdi, r13
    test eax, eax
    jnz .no_size
    mov rax, [file_len]
    call .decimal
.no_size:
    mov dword [rdi], ' | '
    add rdi, 3
    mov r13, rdi
    mov rdi, [rbx + NV_ID]
    xor esi, esi
    lea rdx, [docs_sniff]
    mov ecx, MEDIA_SNIFF_WINDOW
    lea r9, [ui_fs_op]
    call fs_read
    xor r14d, r14d                  ; MEDIA_KIND_UNKNOWN
    test eax, eax
    js .kind
    mov [rsp], eax
    lea rdi, [rbx + NV_NAME]
    mov esi, r12d
    call app_md_suffix
    mov edx, eax
    lea rdi, [docs_sniff]
    mov esi, [rsp]
    call media_sniff
    mov r14d, eax
    cmp r14d, MEDIA_KIND_TEXT
    jbe .kind
    xor r14d, r14d
.kind:
    mov rdi, r13
    mov rsi, [media_kind_names + r14*8]
.kind_copy:
    lodsb
    test al, al
    jz .kind_done
    stosb
    jmp .kind_copy
.kind_done:
    mov dword [rdi], ' |' + 10 shl 16
    add rdi, 3
    lea rax, [docs_md]
    sub rdi, rax
    mov [docs_len], rdi
.next:
    xor eax, eax
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; rsi bytes, ecx count -> copied to rdi with Markdown/table punctuation
; backslash-escaped
.escape:
    test ecx, ecx
    jz .escaped
    lodsb
    dec ecx
    push rcx
    lea rdx, [docs_escapes]
    mov ecx, docs_escapes_end - docs_escapes
.esc_scan:
    cmp al, [rdx]
    je .esc
    inc rdx
    dec ecx
    jnz .esc_scan
    jmp .esc_store
.esc:
    mov byte [rdi], '\'
    inc rdi
.esc_store:
    stosb
    pop rcx
    jmp .escape
.escaped:
    ret
; rax value -> decimal at rdi
.decimal:
    push rbx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div rbx
    add dl, '0'
    push rdx
    inc ecx
    test rax, rax
    jnz .div
.pop:
    pop rax
    stosb
    dec ecx
    jnz .pop
    pop rbx
    ret

app_print:                          ; rsi = NUL-terminated string
    mov rdi, rsi
    xor esi, esi
.length:
    cmp byte [rdi + rsi], 0
    je .write
    inc rsi
    jmp .length
.write:
    jmp out_write                   ; the notebook and, mirrored, serial

; al = character, written like app_print
app_putc:
    sub rsp, 8
    mov [rsp], al
    mov rdi, rsp
    mov esi, 1
    call out_write
    add rsp, 8
    ret

; rdi buffer, rsi length
; rdi bytes, rsi count -> eax 0, lower-case hex on console and serial; or
; the hex_encode status (nothing further printed) when it rejects a chunk.
app_put_hex:
    push rbx
    push r12
    push r13
    sub rsp, 144                    ; 128 text bytes, out length
    mov r12, rdi
    mov r13, rsi
.chunk:
    xor eax, eax
    test r13, r13
    jz .out
    mov rbx, r13
    cmp rbx, 64
    jbe .encode
    mov ebx, 64
.encode:
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rsp
    mov ecx, 128
    lea r8, [rsp + 128]
    call hex_encode
    test eax, eax
    jnz .out
    mov rdi, rsp
    mov rsi, [rsp + 128]
    call app_put_bytes
    add r12, rbx
    sub r13, rbx
    jmp .chunk
.out:
    add rsp, 144
    pop r13
    pop r12
    pop rbx
    ret

; rdi buffer, rsi length
app_put_bytes:
    jmp out_write

; rdi value -> decimal text
app_put_dec:
    push rbx
    push r12
    push r13
    mov rax, rdi
    lea rbx, [dec_buf + 31]
    mov byte [rbx], 0
    mov r12, 10
    test rax, rax
    jnz .loop
    dec rbx
    mov byte [rbx], '0'
    jmp .out
.loop:
    xor edx, edx
    div r12
    add dl, '0'
    dec rbx
    mov [rbx], dl
    test rax, rax
    jnz .loop
.out:
    mov rsi, rbx
    call app_print
    pop r13
    pop r12
    pop rbx
    ret

; eax lifecycle state -> rsi name
app_lc_state_name:
    cmp eax, LC_RUNNING
    je .running
    cmp eax, LC_QUIESCING
    je .quiescing
    cmp eax, LC_CHECKPOINTABLE
    je .checkpointable
    cmp eax, LC_SUSPENDED
    je .suspended
    cmp eax, LC_RESUMED
    je .resumed
    cmp eax, LC_STOPPED
    je .stopped
    cmp eax, LC_FAILED
    je .failed
    cmp eax, LC_CANCELLED
    je .cancelled
    cmp eax, LC_UNCERTAIN
    je .uncertain
    lea rsi, [s_lc_unknown]
    ret
.running:
    lea rsi, [s_state_running]
    ret
.quiescing:
    lea rsi, [s_state_quiescing]
    ret
.checkpointable:
    lea rsi, [s_state_checkpointable]
    ret
.suspended:
    lea rsi, [s_state_suspended]
    ret
.resumed:
    lea rsi, [s_state_resumed]
    ret
.stopped:
    lea rsi, [s_state_stopped]
    ret
.failed:
    lea rsi, [s_state_failed]
    ret
.cancelled:
    lea rsi, [s_state_cancelled]
    ret
.uncertain:
    lea rsi, [s_state_uncertain]
    ret

; eax checkpoint result -> rsi name
app_lc_ckpt_name:
    cmp eax, LC_CKPT_NONE
    je .none
    cmp eax, LC_CKPT_ACK
    je .ack
    cmp eax, LC_CKPT_REFUSED
    je .refused
    cmp eax, LC_CKPT_TIMEOUT
    je .timeout
    cmp eax, LC_CKPT_UNSUPPORTED
    je .unsupported
    lea rsi, [s_lc_unknown]
    ret
.none:
    lea rsi, [s_ckpt_none]
    ret
.ack:
    lea rsi, [s_ckpt_ack]
    ret
.refused:
    lea rsi, [s_ckpt_refused]
    ret
.timeout:
    lea rsi, [s_ckpt_timeout]
    ret
.unsupported:
    lea rsi, [s_ckpt_unsupported]
    ret

; rdi = nanoseconds
delay_ns:
    push r12
    mov r12, rdi
    call time_now_ns
    add r12, rax
.loop:
    call time_now_ns
    cmp rax, r12
    jb .loop
    pop r12
    ret

; rdi is a decimal token. Return zero for an invalid TCP destination port.
app_parse_port:
    call app_parse_token_u64
    jc .bad
    cmp rax, 65535
    jbe .done
.bad:
    xor eax, eax
.done:
    ret

; Parse argv[1..5] into host-order IPv4 (edi) and TCP port (esi).
; eax = 0 success, 1 invalid. No network or media work begins here.
app_parse_endpoint:
    push rbx
    push r12
    xor ebx, ebx
    mov r12d, 1
.octet:
    mov rdi, [argv + r12*8]
    call app_parse_token_u64
    jc .invalid
    cmp rax, 255
    ja .invalid
    shl ebx, 8
    or ebx, eax
    inc r12d
    cmp r12d, 5
    jb .octet
    mov rdi, [argv + 40]
    call app_parse_port
    test eax, eax
    jz .invalid
    mov edi, ebx
    mov esi, eax
    xor eax, eax
    jmp .done
.invalid:
    mov eax, 1
.done:
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- editor -----
; The document editor: a full-canvas styled-source Markdown editor
; (apps/notebook_view.asm draws it; apps/notebook_layout.asm lays out each
; block's source with styles from its parse).  The document is an MDOC
; (apps/notebook_doc.asm): a notebook's own when the path names one (edits
; then reach the notebook view and its debounced save), else a document
; loaded for the session.  Caret and selection are source byte offsets;
; undo and redo walk the piece tree's retained roots.

; rdi = name -> eax 0 opened, 1 storage or memory failure.
editor_open_path:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov r12, rdi
    call str_len
    mov r13d, eax
    mov rdi, r12
    mov esi, r13d
    call nb_index_of_name
    cmp eax, -1
    je .document
    mov ebx, eax
    mov edi, ebx
    call nb_open
    test eax, eax
    jnz .fail
    mov edi, ebx
    call nb_record
    mov rcx, [rax + NB_ID]
    mov [ed_id], rcx
    lea rax, [rax + NB_DOC]
    mov [ed_docp], rax
    mov [ed_nb], ebx
    mov esi, ebx
    jmp .opened
.document:
    mov dword [ed_nb], -1
    mov edi, 1
    mov rsi, r12
    mov edx, r13d
    call fs_find
    test rax, rax
    jz .create
    mov [ed_id], rax
    mov rdi, rax
    mov rsi, rsp
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .fail
    mov rbx, [rsp]
    jmp .load
.create:
    mov edi, 1
    mov rsi, r12
    mov edx, r13d
    mov ecx, 1
    lea r8, [ed_id]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .fail
    xor ebx, ebx
.load:
    lea rdi, [ed_doc]
    mov esi, ED_HISTORY
    mov edx, ED_HISTORY_BUDGET
    call mdoc_init
    test eax, eax
    jnz .fail
    test rbx, rbx
    jz .loaded
    lea rdi, [ed_doc]
    lea rsi, [editor_reader]
    mov rdx, rbx
    call mdoc_load
    test eax, eax
    jnz .fail_doc
.loaded:
    lea rax, [ed_doc]
    mov [ed_docp], rax
    mov esi, NBL_TAG_EDITOR
.opened:
    mov rdi, [ed_docp]
    call nbv_editor_open
    mov qword [ed_cursor], 0
    mov qword [ed_sel_anchor], -1
    mov dword [ed_dirty], 1
    mov byte [app_mode], 1
    mov edi, 1
    call ui_editor_set
    xor eax, eax
    jmp .out
.fail_doc:
    lea rdi, [ed_doc]
    call mdoc_free
.fail:
    mov eax, 1
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; mdoc_load reader: rdi dst, rsi offset, rdx length -> rax bytes read
editor_reader:
    mov ecx, edx
    mov rdx, rdi
    mov rdi, [ed_id]
    sub rsp, 8
    lea r9, [ui_fs_op]
    call fs_read
    add rsp, 8
    movsxd rax, eax
    ret

; Leave the editor; a session document is released (unsaved edits are
; dropped: closing does not save implicitly).
editor_free:
    sub rsp, 8
    cmp dword [ed_nb], -1
    jne .out
    lea rdi, [ed_doc]
    call mdoc_free
.out:
    add rsp, 8
    ret

; rdi offset, rsi bytes (0 = delete), rdx length -> eax 1 committed, 0 refused
editor_edit:
    sub rsp, 8
    mov r8, rdx
    mov rcx, rsi
    mov rsi, rdi
    xor edx, edx
    test rcx, rcx
    jnz .edit
    mov rdx, r8                     ; delete: the length is removed
    xor r8d, r8d
.edit:
    mov rdi, [ed_docp]
    call mdoc_edit
    test eax, eax
    jnz .refused
    mov dword [ed_dirty], 1
    cmp dword [ed_nb], -1
    je .ok
    mov edi, [ed_nb]
    call nb_changed
.ok:
    mov eax, 1
    add rsp, 8
    ret
.refused:
    xor eax, eax
    add rsp, 8
    ret

; rdi line -> rax first byte, rdx end (its line feed or the document end)
editor_line_range:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov rdi, [ed_docp]
    call mdoc_root
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call pt_line_start
    mov r13, rax
    mov rdi, rbx
    lea rsi, [r12 + 1]
    call pt_line_start
    lea rdx, [rax - 1]
    cmp rax, -1
    jne .done
    mov rdi, rbx
    call pt_bytes
    mov rdx, rax
.done:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; rdi offset -> rax line, rdx line start
editor_line_of:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    mov rdi, [ed_docp]
    call mdoc_root
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call pt_line_of
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call pt_line_start
    mov rdx, rax
    mov rax, r12
    add rsp, 8
    pop r12
    pop rbx
    ret

; EBX is the queued movement; its Shift bit is stable through releases.
editor_selection_prepare:
    mov dword [ed_dirty], 1
    test ebx, INPUT_KEY_SHIFT
    jz .clear
    cmp qword [ed_sel_anchor], -1
    jne .done
    mov rax, [ed_cursor]
    mov [ed_sel_anchor], rax
    jmp .done
.clear:
    mov qword [ed_sel_anchor], -1
.done:
    ret

; Delete the active selection. -> eax 1 removed, 0 empty, -1 refused.
editor_delete_selection:
    push rbx
    push r12
    sub rsp, 8
    mov rax, [ed_sel_anchor]
    cmp rax, -1
    je .none
    mov rcx, [ed_cursor]
    cmp rax, rcx
    jb .ordered
    xchg rax, rcx
.ordered:
    mov rbx, rax                    ; start
    mov r12, rcx
    sub r12, rbx                    ; length
    jz .clear
    mov rdi, rbx
    xor esi, esi
    mov rdx, r12
    call editor_edit
    test eax, eax
    jz .refused
    mov [ed_cursor], rbx
    mov qword [ed_sel_anchor], -1
    mov eax, 1
    jmp .out
.clear:
    mov qword [ed_sel_anchor], -1
.none:
    xor eax, eax
    jmp .out
.refused:
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

editor_poll:
    push rbx
    push r12
    push r13
    cmp byte [app_mode], 1
    jne .done
    lea rdi, [app_action]
    call ui_take_action
    test eax, eax
    jz .pointer
    mov eax, [app_action + AR_OP]
    cmp eax, ACCESS_OP_SAVE
    je .save
    cmp eax, ACCESS_OP_UNDO
    je .undo
    cmp eax, ACCESS_OP_CLOSE
    je .quit
.pointer:
    call ui_take_click
    test eax, eax
    jz .wheel
    mov edi, edx
    mov esi, ecx
    call nbv_editor_hit
    mov [ed_cursor], rax
    mov qword [ed_sel_anchor], -1
    mov dword [ed_dirty], 1
.wheel:
    call ui_take_wheel
    test eax, eax
    jz .loop
    neg eax
    imul edi, eax, VW_WHEEL_STEP
    call nbv_editor_scroll
.loop:
    call input_has_char
    test eax, eax
    jz .render
    call input_get_char
    cmp eax, -1
    je .render
    mov ebx, eax
    cmp ebx, INPUT_KEY_CTRL or 's'
    je .save
    cmp ebx, INPUT_KEY_CTRL or 'q'
    je .quit
    cmp ebx, INPUT_KEY_CTRL or 'z'
    je .undo
    cmp ebx, INPUT_KEY_CTRL or 'y'
    je .redo
    test ebx, INPUT_KEY_CTRL or INPUT_KEY_SUPER
    jnz .loop
    cmp ebx, INPUT_KEY_PAGE_UP
    je .page_up
    cmp ebx, INPUT_KEY_PAGE_DOWN
    je .page_down
    cmp ebx, 0x101
    jae .extended
    cmp ebx, 27
    je .quit
    cmp ebx, 8
    je .backspace
    cmp ebx, 127
    je .backspace
    cmp ebx, 13
    je .newline
    cmp ebx, 10
    je .newline
    cmp ebx, 9
    je .insert
    cmp ebx, 19
    je .save
    cmp ebx, 17
    je .quit
    cmp ebx, 26
    je .undo
    cmp ebx, 25
    je .redo
    cmp ebx, 32
    jb .loop
.insert:
    mov [ed_char], bl
    jmp .do_insert
.newline:
    mov byte [ed_char], 10
.do_insert:
    call editor_delete_selection
    test eax, eax
    js .edit_failed
    mov rdi, [ed_cursor]
    lea rsi, [ed_char]
    mov edx, 1
    call editor_edit
    test eax, eax
    jz .edit_failed
    inc qword [ed_cursor]
    jmp .loop
.backspace:
    call editor_delete_selection
    test eax, eax
    js .edit_failed
    jnz .loop
    mov rdi, [ed_cursor]
    test rdi, rdi
    jz .loop
    call editor_prev_boundary
    mov r12, rax
    mov rdi, rax
    xor esi, esi
    mov rdx, [ed_cursor]
    sub rdx, r12
    call editor_edit
    test eax, eax
    jz .edit_failed
    mov [ed_cursor], r12
    jmp .loop
.undo:
    mov rdi, [ed_docp]
    call mdoc_undo
    jmp .switched
.redo:
    mov rdi, [ed_docp]
    call mdoc_redo
.switched:
    test eax, eax
    jz .loop
    cmp dword [ed_nb], -1
    je .history_moved
    mov edi, [ed_nb]
    call nb_changed
.history_moved:
    mov qword [ed_sel_anchor], -1
    mov rdi, [ed_docp]
    call mdoc_bytes
    cmp [ed_cursor], rax
    jbe .switch_ok
    mov [ed_cursor], rax
.switch_ok:
    mov rax, [ed_cursor]
    mov rdi, rax
    call editor_line_of
    mov rax, [ed_cursor]
    mov rsi, rdx
    call editor_snap_boundary
    mov [ed_cursor], rax
    mov dword [ed_dirty], 1
    jmp .loop
.save:
    call editor_save
    jmp .loop
.quit:
    mov byte [app_mode], 0
    call editor_free
    xor edi, edi
    call ui_editor_set
    call nbv_editor_close
    call shell_after_execute
    jmp .done
.page_up:
    mov r13d, -1
    jmp .page
.page_down:
    mov r13d, 1
.page:
    call editor_selection_prepare
    mov r12d, 20                    ; lines per page step
.page_line:
    mov rdi, [ed_cursor]
    mov esi, r13d
    call nbv_editor_vmove
    mov [ed_cursor], rax
    dec r12d
    jnz .page_line
    jmp .loop
.extended:
    mov eax, ebx
    and eax, not INPUT_KEY_SHIFT
    cmp eax, 0x101
    je .up
    cmp eax, 0x102
    je .down
    cmp eax, 0x103
    je .left
    cmp eax, 0x104
    je .right
    cmp eax, 0x105
    je .home
    cmp eax, 0x106
    je .end
    cmp eax, 0x107
    je .delete
    jmp .loop
.delete:
    call editor_delete_selection
    test eax, eax
    js .edit_failed
    jnz .loop
    mov rdi, [ed_docp]
    call mdoc_bytes
    mov rdi, [ed_cursor]
    cmp rdi, rax
    jae .loop
    call editor_next_boundary
    mov rdx, rax
    sub rdx, [ed_cursor]
    mov rdi, [ed_cursor]
    xor esi, esi
    call editor_edit
    test eax, eax
    jz .edit_failed
    jmp .loop
.left:
    call editor_selection_prepare
    mov rdi, [ed_cursor]
    test rdi, rdi
    jz .loop
    call editor_prev_boundary
    mov [ed_cursor], rax
    jmp .loop
.right:
    call editor_selection_prepare
    mov rdi, [ed_docp]
    call mdoc_bytes
    mov rdi, [ed_cursor]
    cmp rdi, rax
    jae .loop
    call editor_next_boundary
    mov [ed_cursor], rax
    jmp .loop
.home:
    call editor_selection_prepare
    mov rdi, [ed_cursor]
    call editor_line_of
    mov [ed_cursor], rdx
    jmp .loop
.end:
    call editor_selection_prepare
    mov rdi, [ed_cursor]
    call editor_line_of
    mov rdi, rax
    call editor_line_range
    mov [ed_cursor], rdx
    jmp .loop
.up:
    call editor_selection_prepare
    mov rdi, [ed_cursor]
    mov esi, -1
    call nbv_editor_vmove
    mov [ed_cursor], rax
    jmp .loop
.down:
    call editor_selection_prepare
    mov rdi, [ed_cursor]
    mov esi, 1
    call nbv_editor_vmove
    mov [ed_cursor], rax
    jmp .loop
.edit_failed:
    mov rsi, msg_ioerr
    call serial_print
    jmp .loop
.render:
    cmp dword [ed_dirty], 0
    je .done
    mov dword [ed_dirty], 0
    mov rdi, [ed_cursor]
    mov rsi, [ed_sel_anchor]
    call nbv_editor_set
.done:
    pop r13
    pop r12
    pop rbx
    ret

; Save: a notebook through its owner; another document is published with
; fs_replace (all bytes and the exact length in one transaction).
editor_save:
    push rbx
    push r12
    sub rsp, 8
    cmp dword [ed_nb], -1
    je .document
    mov edi, [ed_nb]
    call nb_save
    test eax, eax
    jnz .fail
    jmp .saved
.document:
    mov rdi, [ed_docp]
    call mdoc_bytes
    mov rbx, rax
    cmp rbx, 0x7FFFFFFF
    ja .fail
    lea rsi, [rbx + 1]
    call mdoc_scratch
    test rax, rax
    jz .fail
    mov r12, rax
    test rbx, rbx
    jz .write
    mov rdi, [ed_docp]
    xor esi, esi
    mov rdx, rbx
    mov rcx, r12
    call mdoc_read
    cmp rax, rbx
    jne .fail
.write:
    mov rdi, [ed_id]
    mov rsi, r12
    mov edx, ebx
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, ebx
    jne .fail
.saved:
    mov rsi, msg_edit_saved
    jmp .report
.fail:
    mov rsi, msg_ioerr
.report:
    call serial_print
    add rsp, 8
    pop r12
    pop rbx
    ret

; RAX candidate byte offset, RSI line floor (a cluster boundary at or below
; the candidate) -> RAX greatest grapheme boundary at or below the candidate.
editor_snap_boundary:
    cmp rax, rsi
    jbe .done
    push rax
    mov rdi, [ed_docp]
    call mdoc_root
    mov rdi, rax
    call pt_bytes
    mov rdi, rax
    pop rax
    cmp rax, rdi
    jae .done
    lea rdi, [rax + 1]
    jmp editor_prev_boundary
.done:
    ret

; Cluster stepping (UAX #29, unicode_grapheme) over a window of at most
; ED_WINDOW bytes read through the piece tree.  A cluster longer than the
; window is stepped at the window edge; ill-formed UTF-8 has no cluster
; structure and is stepped one byte at a time, so every byte stays reachable
; and deletable.
;
; RDI byte offset (>= 1) -> RAX greatest boundary below it.
editor_prev_boundary:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    xor r12d, r12d
    cmp rbx, ED_WINDOW
    jbe .window
    lea r12, [rbx - ED_WINDOW]
.window:
    mov rdi, [ed_docp]
    call mdoc_root
    mov rdi, rax
    mov rsi, r12
    mov rdx, rbx
    sub rdx, r12
    lea rcx, [ed_window]
    call pt_read
    cmp rax, -1
    je .byte
    ; a window that starts inside the document starts at a scalar
    xor ecx, ecx
    test r12, r12
    jz .lead
.skip:
    cmp ecx, 3
    jae .lead
    mov al, [ed_window + rcx]
    and al, 0xC0
    cmp al, 0x80
    jne .lead
    inc ecx
    jmp .skip
.lead:
    mov rdx, rbx
    sub rdx, r12
    sub rdx, rcx
    jz .byte
    add r12, rcx
    lea rdi, [ed_window + rcx]
    mov rsi, rdx
    call grapheme_prev
    cmp rax, -1
    je .byte
    add rax, r12
    jmp .out
.byte:
    lea rax, [rbx - 1]
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; RDI cursor at a cluster boundary (< document bytes) -> RAX end of its cluster.
editor_next_boundary:
    push rbx
    push r12
    sub rsp, GCS_SIZE + 8
    mov rbx, rdi
    mov rdi, [ed_docp]
    call mdoc_root
    mov r12, rax
    mov rdi, rax
    call pt_bytes
    sub rax, rbx
    cmp rax, ED_WINDOW
    jbe .len
    mov eax, ED_WINDOW
.len:
    mov rdx, rax
    mov rdi, r12
    mov r12, rax
    mov rsi, rbx
    lea rcx, [ed_window]
    call pt_read
    cmp rax, -1
    je .byte
    mov rdi, rsp
    call grapheme_state_init
    lea rdi, [ed_window]
    mov rsi, r12
    xor edx, edx
    mov rcx, rsp
    call grapheme_next
    cmp rax, -1
    je .byte
    add rax, rbx
    jmp .out
.byte:
    lea rax, [rbx + 1]
.out:
    add rsp, GCS_SIZE + 8
    pop r12
    pop rbx
    ret

msg_prompt: db "$ ", 0
msg_docs_header: db "| Name | Size | Type |", 10, "|---|---:|---|", 10, 0
msg_docs_truncated: db "documents: listing truncated", 10, 0
msg_not_image: db "not an image (PNG, JPEG, GIF or WebP)", 10, 0
msg_not_audio: db "not an audio file (WAV, FLAC or Ogg)", 10, 0
msg_unknown_media: db "unknown document type", 10, 0
msg_notebook_fail: db "notebook unavailable", 10, 0
msg_notebook_shown: db "notebook ", 0
msg_web_link: db "web link (fetch it with fetch-https <address> <port> <host> <ca-file> <path>): ", 0
msg_open_prefix: db "open ", 0
docs_escapes: db "\\[]|*_`<>!#"
docs_escapes_end:
s_kind_unknown: db "unknown", 0
s_kind_png: db "png", 0
s_kind_jpeg: db "jpeg", 0
s_kind_gif: db "gif", 0
s_kind_webp: db "webp", 0
s_kind_svg: db "svg", 0
s_kind_ivf: db "ivf", 0
s_kind_webm: db "webm", 0
s_kind_ogg: db "ogg", 0
s_kind_wav: db "wav", 0
s_kind_flac: db "flac", 0
s_kind_av1: db "av1", 0
s_kind_av2: db "av2", 0
s_kind_markdown: db "markdown", 0
s_kind_text: db "text", 0
align 8
media_kind_names: dq s_kind_unknown, s_kind_png, s_kind_jpeg, s_kind_gif, s_kind_webp
    dq s_kind_svg, s_kind_ivf, s_kind_webm, s_kind_ogg, s_kind_wav, s_kind_flac
    dq s_kind_av1, s_kind_av2, s_kind_markdown, s_kind_text
msg_tab_sep: db " ", 0
cmd_shell:       db "shell", 0
msg_shell_state: db "shell state len=", 0
msg_shell_pos:   db " pos=", 0
msg_shell_hist:  db " hist=", 0
msg_shell_status: db " status=", 0
msg_shell_id:    db " id=", 0
msg_shell_action: db " action=", 0
shell_none:      db "none", 0
msg_banner: db "assembly-agent native workspace", 10
            db "Open Commands (Ctrl+P) to find an operation.", 10
            db "In the shell, help <operation> shows its syntax.", 10, 0
msg_audiotrim: db "audio trim status ", 0
msg_record_status: db "media record status ", 0
msg_video_made: db "video written ", 0
msg_video_status: db "video export status ", 0
msg_stream_status: db "stream status ", 0
msg_stream_fail: db "stream failed", 10, 0
stream_name: db "/stream.audio", 0
msg_video_fail: db "video operation failed", 10, 0
msg_img_ok: db "image written ", 0
msg_img_fail: db "image operation failed", 10, 0
msg_unknown: db "unknown command; try help", 10, 0
cmd_help: db "help", 0
cmd_documents: db "documents", 0
cmd_read_document: db "read-document", 0
cmd_create_document: db "create-document", 0
cmd_append_document: db "append-document", 0
cmd_compose: db "compose", 0
cmd_abackup: db "backup-archive", 0
cmd_arestore: db "backup-restore", 0
cmd_ascrub: db "backup-verify", 0
cmd_snaps: db "snapshot-list", 0
cmd_play: db "audio-play", 0
cmd_analyze: db "audio-analyze", 0
cmd_cmds: db "find-operations", 0
cmd_videoinfo: db "video-inspect", 0
cmd_link: db "compose-image", 0
cmd_disasm: db "inspect-code", 0
cmd_asm: db "assemble-object", 0
cmd_build: db "build-image", 0
cmd_grep: db "search-document", 0
cmd_diff: db "compare-documents", 0
cmd_zstd_encode_document: db "zstd-encode-document", 0
cmd_zstd_decode_document: db "zstd-decode-document", 0
cmd_resize_document: db "resize-document", 0
cmd_delete_document: db "delete-document", 0
cmd_inspect_document: db "inspect-document", 0
cmd_snap: db "snapshot-create", 0
cmd_snapdel: db "snapshot-delete", 0
cmd_restore: db "snapshot-restore", 0
cmd_storage_check: db "storage-check", 0
cmd_storage_reclaim: db "storage-reclaim", 0
cmd_storage_flush: db "storage-flush", 0
cmd_lifecycle: db "lifecycle", 0
arg_status: db "status", 0
arg_request: db "request", 0
arg_cancel: db "cancel", 0
arg_resume: db "resume", 0
arg_recover: db "recover", 0
arg_suspend: db "suspend", 0
arg_clone: db "clone", 0
arg_shutdown: db "shutdown", 0
arg_reboot: db "reboot", 0
cmd_mem: db "system-memory", 0
cmd_time: db "clock-elapsed", 0
cmd_smp: db "system-processors", 0
cmd_notebook_clear: db "notebook-clear", 0
cmd_notebook: db "notebook", 0
cmd_open: db "open", 0
cmd_play_path: db "play", 0
cmd_console_print: db "console-print", 0
cmd_ver: db "system-overview", 0
cmd_beep: db "beep", 0
cmd_clock_wall: db "clock-wall", 0
cmd_entropy_sample: db "entropy-sample", 0
cmd_document_digest: db "document-digest", 0
cmd_edit: db "edit", 0
cmd_save_document: db "save-document", 0
cmd_dev: db "system-devices", 0
cmd_fwcfg: db "fwcfg", 0
cmd_export: db "export", 0
cmd_audiotrim: db "audio-trim", 0
cmd_record: db "audio-record", 0
cmd_videomake: db "video-sample", 0
cmd_videomake_av2: db "video-sample-av2", 0
cmd_streamplay: db "audio-stream-play", 0
cmd_videoexport: db "video-frame-export", 0
cmd_imgmake: db "image-sample", 0
cmd_show:   db "image-view", 0
cmd_import: db "import", 0
cmd_pvpanic: db "pvpanic", 0
cmd_backup: db "backup-copy", 0
cmd_vmgenid: db "vmgenid", 0
cmd_copy: db "copy", 0
cmd_paste: db "paste", 0
cmd_blkzero: db "device-zero-sectors", 0
cmd_blkdiscard: db "device-discard-sectors", 0
cmd_access: db "access", 0
cmd_audio_input_probe: db "audio-input-probe", 0
cmd_graphics_capture_png: db "graphics-capture-png", 0
cmd_graphics_report: db "graphics-report", 0
cmd_graphics_resize: db "graphics-resize", 0
msg_graphics_resized: db "graphics resized", 10, 0
msg_graphics_resize_failed: db "graphics resize not applied", 10, 0
cmd_mixplay: db "audio-mix-demo", 0
cmd_input_touch: db "input-touch", 0
cmd_input_pointer: db "input-pointer", 0
cmd_catalog: db "catalog", 0
cmd_tcplist: db "connection-list", 0
cmd_tcpclose: db "connection-close", 0
cmd_tcpstats: db "connection-summary", 0
cmd_tcpconnect: db "connection-open", 0
cmd_tcpstate: db "connection-inspect", 0
cmd_tcpsend: db "connection-send", 0
cmd_tcpread: db "connection-receive", 0
cmd_resolve: db "resolve", 0
cmd_httpget: db "fetch-http", 0
cmd_httpsget: db "fetch-https", 0
cmd_transfer_receive: db "transfer-receive", 0
cmd_transfer_send: db "transfer-send", 0
empty_str: db 0
; The same records drive execution, help and prefix search.
macro operation name, id, handler, syntax:empty_str {
op_#name:
    dq name
    dd id, handler - app_execute
    dq syntax
}
shell_cmd_table:
    operation cmd_help, 1, app_execute.help, args_help
 
    operation cmd_documents, 2, app_execute.documents
    operation cmd_read_document, 3, app_execute.read_document, args_read_document
    operation cmd_create_document, 4, app_execute.create_document, args_create_document
    operation cmd_append_document, 5, app_execute.append_document, args_append_document
    operation cmd_resize_document, 6, app_execute.resize_document, args_resize_document
    operation cmd_delete_document, 7, app_execute.delete_document, args_path
    operation cmd_inspect_document, 8, app_execute.inspect_document, args_path
 
    operation cmd_snap, 9, app_execute.snap
    operation cmd_snapdel, 10, app_execute.snapdel, args_index
    operation cmd_restore, 11, app_execute.restore, args_index
 
    operation cmd_storage_check, 12, app_execute.storage_check
    operation cmd_storage_reclaim, 13, app_execute.storage_reclaim
    operation cmd_storage_flush, 14, app_execute.storage_flush
    operation cmd_mem, 15, app_execute.mem
    operation cmd_time, 16, app_execute.time
    operation cmd_notebook_clear, 19, app_execute.notebook_clear
    operation cmd_console_print, 22, app_execute.console_print, args_text_optional
 
    operation cmd_ver, 23, app_execute.ver
    operation cmd_beep, 24, app_execute.beep
    operation cmd_clock_wall, 25, app_execute.clock_wall
    operation cmd_entropy_sample, 26, app_execute.entropy_sample
    operation cmd_document_digest, 27, app_execute.document_digest, args_path
 
    operation cmd_edit, 30, app_execute.edit, args_path
    operation cmd_save_document, 31, app_execute.set, args_save_document
 
    operation cmd_dev, 33, app_execute.dev
    operation cmd_fwcfg, 34, app_execute.fwcfg
    operation cmd_export, 35, app_execute.export, args_path
    operation cmd_import, 36, app_execute.import, args_import
    operation cmd_show, 37, app_execute.show, args_path
    operation cmd_copy, 38, app_execute.copy, args_path
    operation cmd_paste, 39, app_execute.paste, args_path
    operation cmd_blkzero, 40, app_execute.blkzero, args_blocks
    operation cmd_blkdiscard, 41, app_execute.blkdiscard, args_blocks
 
    operation cmd_open, 42, app_execute.open, args_path
    operation cmd_access, 43, app_execute.access, args_access
 
    operation cmd_audio_input_probe, 44, app_execute.audio_input_probe
    operation cmd_graphics_capture_png, 45, app_execute.graphics_capture_png, args_path
    operation cmd_graphics_report, 46, app_execute.graphics_report
    operation cmd_mixplay, 47, app_execute.mixplay
    operation cmd_tcpconnect, 48, app_execute.tcpconnect, args_ipv4_port
    operation cmd_tcpstate, 49, app_execute.tcpstate, args_connection
    operation cmd_tcpsend, 50, app_execute.tcpsend, args_send
    operation cmd_tcpread, 51, app_execute.tcpread, args_connection
    operation cmd_resolve, 52, app_execute.resolve, args_host
    operation cmd_httpget, 53, app_execute.httpget, args_http
    operation cmd_httpsget, 54, app_execute.httpsget, args_https
    operation cmd_asm, 55, app_execute.asm, args_in_out
    operation cmd_link, 56, app_execute.link, args_compose_image
    operation cmd_build, 84, app_execute.build, args_build_image
    operation cmd_disasm, 57, app_execute.disasm, args_path
    operation cmd_grep, 58, app_execute.grep, args_grep
    operation cmd_diff, 59, app_execute.diff, args_diff
    operation cmd_zstd_encode_document, 60, app_execute.zstd_encode_document, args_in_out
    operation cmd_zstd_decode_document, 61, app_execute.zstd_decode_document, args_in_out
    operation cmd_videoinfo, 62, app_execute.videoinfo, args_path
    operation cmd_cmds, 63, app_execute.cmds, args_prefix_optional
    operation cmd_play, 64, app_execute.play, args_path
    operation cmd_analyze, 65, app_execute.analyze, args_path
    operation cmd_abackup, 66, app_execute.abackup, args_abackup
    operation cmd_arestore, 67, app_execute.arestore, args_path
    operation cmd_ascrub, 68, app_execute.ascrub, args_path
 
    operation cmd_snaps, 69, app_execute.snaps
    operation cmd_compose, 70, app_execute.compose, args_token
    operation cmd_lifecycle, 71, app_execute.lifecycle, args_lifecycle
 
    operation cmd_tcplist, 73, app_execute.tcplist
    operation cmd_tcpclose, 74, app_execute.tcpclose, args_connection
 
    operation cmd_tcpstats, 75, app_execute.tcpstats
    operation cmd_catalog, 76, app_execute.catalog, args_catalog
 
    operation cmd_input_touch, 77, app_execute.input_touch
    operation cmd_imgmake, 78, app_execute.imgmake, args_path
 
    operation cmd_play_path, 79, app_execute.play_path, args_path
    operation cmd_notebook, 83, app_execute.notebook, args_notebook
    operation cmd_record, 80, app_execute.record, args_record
    operation cmd_videomake, 81, app_execute.videomake, args_path
    operation cmd_videoexport, 82, app_execute.videoexport, args_in_out
 
    operation cmd_audiotrim, 85, app_execute.audiotrim, args_trim
    operation cmd_streamplay, 86, app_execute.streamplay, args_ipv4_port
 
    operation cmd_smp, 87, app_execute.smp
    operation cmd_input_pointer, 89, app_execute.input_pointer
    operation cmd_shell, 90, app_execute.shell_state, args_shell
 
    operation cmd_pvpanic, 91, app_execute.pvpanic
    operation cmd_backup, 92, app_execute.backup, args_path
 
    operation cmd_vmgenid, 93, app_execute.vmgenid
    operation cmd_commands, 94, app_execute.commands
    operation cmd_graphics_resize, 95, app_execute.graphics_resize, args_graphics_resize
    operation cmd_transfer_receive, 96, app_execute.transfer_receive, args_transfer
    operation cmd_transfer_send, 97, app_execute.transfer_send, args_transfer
    operation cmd_videomake_av2, 98, app_execute.videomake_av2, args_path
shell_cmd_table_end:
SHELL_CMD_COUNT = (shell_cmd_table_end - shell_cmd_table) / CMD_SIZE
args_help: db " [command]", 0
args_path: db " <path>", 0
args_read_document: db " <path> [byte-offset [1..65536 bytes]]", 0
args_create_document: db " <path> [text...]", 0
args_append_document: db " <path> <text...>", 0
args_resize_document: db " <path> <bytes>", 0
args_graphics_resize: db " <width 640..8192> <height 400..8192>", 0
args_index: db " <snapshot-index>", 0
args_text_optional: db " [text...]", 0
args_save_document: db " <path> <text...>", 0
args_import: db " <path> <hex-bytes>", 0
args_blocks: db " <first-sector> <sector-count>", 0
args_access: db " [do <handle>]", 0
args_ipv4_port: db " <octet1> <octet2> <octet3> <octet4> <port>", 0
args_connection: db " <connection-id>", 0
args_send: db " <connection-id> <text...>", 0
args_host: db " <hostname>", 0
args_http: db " <address> <port> <host> <request-path>", 0
args_https: db " <address> <port> <host> <ca-file> <request-path>", 0
args_transfer: db " <address> <port> <bytes>", 0
args_in_out: db " <input> <output>", 0
args_compose_image: db " <output> <object> [object...]", 0
args_build_image: db " <output> <source> [source...]", 0
args_grep: db " <pattern> <path>", 0
args_diff: db " <first-path> <second-path>", 0
args_prefix_optional: db " [prefix]", 0
args_abackup: db " <path> [base-archive]", 0
args_token: db " <token>", 0
args_lifecycle: db " [status|cancel|resume|recover|request <suspend|clone|shutdown|reboot>]", 0
args_catalog: db " build <path> [<name> <id>...] | lookup <path> <name> | prefix <path> <prefix>", 0
cat_lookup: db "lookup", 0
args_record: db " <output> [frames]", 0
args_trim: db " <input> <output> <start-frame> <frame-count>", 0
args_shell: db " [state]", 0
args_notebook: db " <0-9>", 0


cmd_commands: db "commands", 0
palette_title: db "COMMAND PALETTE", 0
palette_keys: db "Type to filter | PgUp/PgDn to page | Enter to select | Esc to close", 0
palette_prefix: db "Search: ", 0
palette_empty: db "No matching commands", 0
palette_open_notice: db "COMMAND PALETTE", 10, 0
msg_resolve_fail: db "resolve failed", 10, 0
msg_resolve_none: db "resolve failed: no resolver configured", 10, 0
msg_http_status: db "HTTP ", 0
msg_http_body: db " body bytes ", 0
msg_http_fail: db "HTTP parse/decode failed", 10, 0
msg_http_get_fail: db "HTTP transfer failed", 10, 0
msg_version: db "assembly-agent: ring 0, copy-on-write storage, SMP rendering, modern Virtio", 10, 0
msg_usage: db "usage error", 10, 0
msg_notfound: db "not found", 10, 0
msg_exists: db "name exists", 10, 0
msg_name_long: db "name too long", 10, 0
msg_created: db "created", 10, 0
msg_written: db "written", 10, 0
msg_document_resized: db "document resized", 10, 0
msg_zstd_encoded: db "document encoded", 10, 0
msg_zstd_decoded: db "document decoded", 10, 0
msg_touch: db "touch ready/contacts/overflow ", 0
msg_pointer: db "pointer kind/x/y/buttons/wheel ", 0
cat_build: db "build", 0
cat_prefix: db "prefix", 0
msg_catalog_status: db "catalog status ", 0
msg_tcp_list: db "connections ", 0
msg_tcp_close: db "tcp close ", 0
msg_tcp_stats: db "tcp live/timewait ", 0
msg_compose_ok: db "composed ", 0
msg_compose_fail: db "composition failed", 10, 0
msg_backup_status: db "backup status ", 0
msg_backup_source: db "source bytes ", 0
msg_backup_stored: db ", stored payload bytes ", 0
msg_backup_reused: db ", reused chunks ", 0
msg_snaps_count: db "snapshots ", 0
msg_media_status: db "media status ", 0
msg_media_oom: db "media workspace unavailable", 10, 0
msg_media_ms: db " ms ", 0
msg_cmds_fail: db "command search failed", 10, 0
msg_videoinfo: db "video ", 0
msg_video_bits: db " bits ", 0
msg_video_av1: db " AV1", 0
msg_video_av2: db " AV2", 0
msg_videoinfo_fail: db "video probe failed", 10, 0
msg_link_ok: db "linked ", 0
msg_link_fail: db "link failed, status ", 0
msg_asm_ok: db "assembled ", 0
msg_build_ok: db "built ", 0
msg_tc_diags: db ", diagnostics ", 0
msg_build_fail: db "build failed, status ", 0
msg_disasm_fail: db "disassemble failed", 10, 0
msg_asm_fail: db "assemble failed, status ", 0
msg_grep_matches: db "matches ", 0
msg_grep_fail: db "grep failed", 10, 0
msg_diff_edits: db "diff edits ", 0
msg_diff_fail: db "diff failed", 10, 0
msg_removed: db "removed", 10, 0
msg_ioerr: db "I/O error", 10, 0
msg_snapok: db "snapshot created", 10, 0
msg_snapdel_ok: db "snapshot removed", 10, 0
msg_snapdel_fail: db "snapshot removal failed", 10, 0
msg_snapfail: db "snapshot failed", 10, 0
msg_restok: db "snapshot restored", 10, 0
msg_restfail: db "restore failed", 10, 0
msg_storage_clean: db "checker: clean", 10, 0
msg_storage_corrupt: db "checker: corruption", 10, 0
msg_storage_reclaimed: db "storage reclaimed", 10, 0
msg_storage_reclaim_failed: db "storage reclaim failed", 10, 0
msg_storage_flushed: db "storage flushed", 10, 0
msg_flush_failed: db "storage flush failed", 10, 0
msg_lc_state: db "lifecycle state ", 0
msg_lc_gen: db " generation ", 0
msg_lc_clock: db " clock ", 0
msg_lc_gate: db " gate ", 0
msg_lc_open: db "open", 0
msg_lc_blocked: db "blocked", 0
msg_lc_ckpt: db " checkpoint ", 0
msg_lc_parts: db " participants ", 0
msg_lc_entered: db " attempted ", 0
msg_lc_unavailable: db "lifecycle status unavailable", 10, 0
msg_lc_accepted: db "accepted", 10, 0
msg_lc_refused: db "refused", 10, 0
msg_lc_usage: db "lifecycle status|request suspend|clone|shutdown|reboot|cancel|resume|recover", 10, 0
s_lc_unknown: db "unknown", 0
s_state_running: db "running", 0
s_state_quiescing: db "quiescing", 0
s_state_checkpointable: db "checkpointable", 0
s_state_suspended: db "suspended", 0
s_state_resumed: db "resumed", 0
s_state_stopped: db "stopped", 0
s_state_failed: db "failed", 0
s_state_cancelled: db "cancelled", 0
s_state_uncertain: db "uncertain", 0
s_ckpt_none: db "none", 0
s_ckpt_ack: db "ack", 0
s_ckpt_refused: db "refused", 0
s_ckpt_timeout: db "timeout", 0
s_ckpt_unsupported: db "unsupported", 0
msg_free: db "free pages ", 0
msg_heap: db " heap bytes ", 0
msg_fsblocks: db " fs blocks ", 0
msg_ns: db " ns", 10, 0
msg_smp: db "cpus online ", 0
msg_beep: db "tone playing", 10, 0
msg_beep_fail: db "tone failed ", 0
msg_date: db "wall ns ", 0
msg_notime: db "wall time unavailable", 10, 0
msg_rand: db "entropy ", 0
msg_sha: db "sha256 ", 0
msg_edit_saved: db "saved", 10, 0
msg_saved: db "saved", 10, 0
msg_dev_blk: db "blk ", 0
msg_dev_gpu: db " gpu ", 0
msg_dev_net: db " net ", 0
msg_dev_snd: db " snd ", 0
msg_dev_rng: db " rng ", 0
msg_dev_rtc: db " rtc ", 0
msg_dev_kbd: db " kbd ", 0
msg_dev_ptr: db " ptr ", 0
msg_unmanaged_sectors: db "unmanaged 512-byte sectors [", 0
msg_fwcfg_hdr: db "fw_cfg files ", 0
msg_two_spaces: db "  ", 0
msg_space: db " ", 0
msg_imported: db "imported", 10, 0
msg_pvpanic_found: db "pvpanic found ", 0
msg_pvpanic_cap: db " cap ", 0
ext_bak: db ".bak", 0
msg_backed: db "backed up and verified", 10, 0
msg_backup_fail: db "backup verification failed", 10, 0
msg_vmgenid_guid: db "vmgenid ", 0
msg_vmgenid_absent: db "vmgenid absent", 10, 0
msg_copied: db "copied ", 0
msg_pasted: db "pasted ", 0
msg_clipempty: db "clipboard empty", 10, 0
msg_blk_status: db "block status ", 0
msg_blk_owned: db "block range overlaps mounted storage", 10, 0
access_do: db "do", 0
msg_access_action: db "access action ", 0
msg_access_hdr: db "access records ", 0
msg_access_role: db " role ", 0
msg_access_state: db " state ", 0
msg_access_bounds: db " bounds ", 0
msg_access_handle: db " handle ", 0
msg_capture_bytes: db "capture bytes ", 0
msg_capture_absent: db "capture unavailable", 10, 0
msg_screenshot_ok: db "screenshot written", 10, 0
msg_screenshot_fail: db "screenshot failed", 10, 0
msg_gfx_frames: db "gfx frames ", 0
msg_gfx_mode: db "graphics mode ", 0
msg_gfx_renders: db " renders ", 0
msg_gfx_cycles: db " render_tsc ", 0
msg_gfx_transfers: db " transfers ", 0
msg_gfx_bytes: db " bytes ", 0
msg_gfx_binds: db " binds ", 0
msg_gfx_flushes: db " flushes ", 0
msg_gfx_prep: db " prep ", 0
msg_gfx_exec: db " exec ", 0
msg_gfx_remote_tiles: db " remote tiles ", 0
msg_mixplay: db "audio mix status ", 0
align 8
beep_level:     dq 0.25
mix_demo_level: dq 0.2
msg_tcp_id: db "tcp id ", 0
msg_tcp_state: db "tcp state ", 0
msg_tcp_sent: db "tcp sent ", 0
msg_tcp_read: db "tcp read ", 0
msg_transfer_sha: db "transfer sha256 ", 0
msg_transfer_failed: db "transfer failed ", 0
msg_transfer_at: db " at ", 0
msg_xfer_connect: db "connect", 0
msg_xfer_closed: db "closed", 0
msg_xfer_stalled: db "stalled", 0
msg_xfer_canceled: db "canceled", 0
align 8
transfer_reasons: dq msg_xfer_connect, msg_xfer_closed, msg_xfer_stalled, msg_xfer_canceled
msg_id: db " id=", 0
msg_len: db " len=", 0
msg_rev: db " rev=", 0

section '.bss' writeable align 64
line_buf:   rb LINE_MAX
line_len:   rd 1
app_action:     rb AR_SIZE
shell_pos:       rd 1
shell_hist:      rb HIST_MAX * (HIST_LINE_MAX + 1)
shell_hist_count: rd 1
shell_hist_head: rd 1
shell_hist_sel:  rd 1
shell_saved:     rb HIST_LINE_MAX + 1
shell_comp:      rb SHELL_COMP_MAX * CMDR_SIZE
shell_comp_count: rd 1
shell_token:     rb 256
shell_action_text: rb SHELL_ACTION_MAX ; label of the last activation, "" none
shell_result:    rb SHELL_RESULT_SIZE
shell_prev_status: rd 1
shell_prev_id:    rd 1
lc_status_buf: rb LCS_SIZE
argv:       rq ARG_MAX
file_id: rq 1
file_len:   rq 1
file_type:  rd 1
file_rev:   rq 1
hash_out:   rb 64
zstd_len:   rq 1
diff_ctx:   rb DIFF_CONTEXT_SIZE
diff_a:     rb 4096
diff_b:     rb 4096
diff_recs:  rb 4096 * DIFF_RECSIZE
; Command execution is serial. These borrowers use scratch synchronously;
; Zstandard also holds its output here until the synchronous document write.
COMMAND_WORK_BYTES = 1048576
align TOOLCHAIN_WORKSPACE_ALIGN
command_work: rb BROTLI_DECODE_WORKSPACE
assert COMMAND_WORK_BYTES <= BROTLI_DECODE_WORKSPACE
assert TOOLCHAIN_WORKSPACE_BYTES <= BROTLI_DECODE_WORKSPACE
assert IO_BUF_SIZE + ZSTD_CTX_SIZE <= BROTLI_DECODE_WORKSPACE
assert IO_BUF_SIZE + ZSTD_CWORK_SIZE <= BROTLI_DECODE_WORKSPACE
kmp_ctx:    rb KMP_SIZE
kmp_prefix: rd 256
kmp_offsets: rq 1024
tc_dis_req: rb TC_DIS_REQ_SIZE
tc_dis_out: rb 4096
dis_len:    rq 1
dis_consumed: rq 1
video_info: rb MVI_SIZE
cmds_out:   rb SHELL_CMD_COUNT * CMDR_SIZE
media_scratch: rb MEDIA_ANALYZE_SCRATCH_BYTES
media_result: rb 64
ime_comp:   rb C_SIZE
ime_doc:    rb ID_SIZE
ime_buf:    rb 256
tcp_list:   rb 64 * NET_TCP_LIST_SIZE
tcp_stats: rb NET_TCP_STATS_SIZE
cat_ctx: rb CTX_SIZE
cat_cache: rb 8 * CAT_CACHE_ENTRY_SIZE
cat_env: rb CEV_SIZE
cat_recs: rb 8 * CR_SIZE
cat_names: rb 8 * CN_SIZE
cat_count: rq 1
ar_result: rb AR_SIZE
mt_snap: rb 36
ptr_snap: rb POINTER_SNAPSHOT_SIZE
ui_pos:     rd 2
gesture_ev: rb MT_EVENT_SIZE
; Editor: one open document (ed_docp: ed_doc for a session document, or a
; notebook's own MDOC); only editor_poll and its callees (ui_task) touch it.
align 16
ed_doc:     rb MDOC_SIZE
ed_docp:    rq 1
ed_cursor:  rq 1
ed_sel_anchor: rq 1
ed_dirty:   rd 1
ed_nb:      rd 1
ed_window:  rb ED_WINDOW
ed_char:    rb 1
align 4
backup_name: rb 64
backup_src:  rq 1
backup_len:  rq 1
backup_sha:  rb SHA256_CTX_SIZE
backup_digest:  rb 32
backup_digest2: rb 32
align 16
align 16
CLIP_SIZE = 4096
clip_len:   rd 1
clip_buf:   rb CLIP_SIZE
ed_id:      rq 1
img_canvas: rb 64 * 64 * 4
img_png:    rb 65536
img_work:   rb IMG_WORK_SIZE
img_png_len: rq 1
vid_rgba:   rb VID_RGBA_CAP
vid_stream: rb 65536
vid_out:    rb 65536
vid_work:   rb 262144
vid_len:    rq 1
vid_in_len: rq 1
vid_io:     rb MVIO_SIZE
vid_result: rb MVR_SIZE
app_pending_step: rq 1              ; step of the pending command, 0 none
app_frame_seq0: rq 1                ; ui_frame_seq when the command finished
app_nrq_done: rq 1                  ; app_request_step continuation
app_sp_ws:  rq 1                    ; audio-stream-play workspace
app_sp_deadline: rq 1
app_xfer_bytes: rq 1
app_web_host: rq 1                  ; borrow line_buf: untouched while pending
app_web_path: rq 1
app_web_ca: rq 1
app_sp_phase: rd 1                  ; SP_*
app_sp_conn: rd 1
app_sp_total: rd 1
app_xfer_port: rd 1
app_xfer_dir: rd 1
app_web_port: rd 1
app_ta_len: rd 1                    ; buffered type-ahead keys
app_ta:     rd APP_TYPEAHEAD_MAX
app_pending_cancel: rb 1            ; Ctrl-C while a command was pending
app_frame_owed: rb 1                ; a finished command's frame is not synced yet
app_frame_armed: rb 1               ; a view update ran since it finished
app_sp_eof: rb 1
            align 8
app_nrq:    rb NRQ_SIZE             ; the shell's net request (net_req.inc)
app_mode:   rb 1
app_cmd_running: rb 1               ; a command cell's output is open
app_action_deferred: rb 1           ; app_action holds an `access do` activation
palette_resume_mode: rb 1
align 4
palette_len:   rd 1
palette_count: rd 1
palette_sel:   rd 1
palette_first: rd 1
palette_query: rb PALETTE_QUERY_MAX + 1
palette_row:   rb PALETTE_ROW_CAP
dec_buf:    rb 32
docs_len:   rq 1
open_id:    rq 1
open_kind:  rd 1
open_sniffed: rd 1
docs_truncated: rb 1
align 16
docs_sniff: rb MEDIA_SNIFF_WINDOW
docs_md:    rb DOCS_MAX
action_line: rb ACTION_LINE_MAX
align 16
io_buf:     rb IO_BUF_SIZE

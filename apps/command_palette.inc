; Command palette: a modal overlay panel, PALETTE_W pixels wide, centred at
; the top of the canvas.  It filters the operation table by name prefix
; (app_command_prefix).  Commands without arguments dispatch directly;
; commands with syntax prepare the prompt line for argument entry.  The
; panel is painted from this state every frame (palette_paint, called by
; ui_render_image); each visible result row is a semantic control.
palette_open:
    sub rsp, 8
    mov al, [app_mode]
    mov [palette_resume_mode], al
    mov byte [app_mode], APP_MODE_COMMANDS
    mov dword [palette_len], 0
    mov byte [palette_query], 0
    mov edi, 1
    call ui_palette_set
    lea rsi, [palette_open_notice]
    call serial_print
    call palette_search
    add rsp, 8
    ret

palette_search:
    lea rdi, [shell_cmd_table]
    mov esi, SHELL_CMD_COUNT
    lea rdx, [palette_query]
    lea rcx, [cmds_out]
    mov r8d, SHELL_CMD_COUNT
    call app_command_prefix
    ; The immutable table has one output slot per entry; prefix search's
    ; invalid/full results are impossible for these concrete arguments.
    mov [palette_count], edx
    mov dword [palette_sel], 0
    ret

; -> edi x, esi y, edx w, ecx h of the panel
palette_rect:
    mov edi, [display_width]
    sub edi, PALETTE_W
    sar edi, 1
    jns .x
    xor edi, edi
.x:
    mov esi, VW_TOP_H + 8
    mov edx, PALETTE_W
    mov ecx, (3 + PALETTE_PAGE_MAX) * PALETTE_ROW_H + 16
    ret

palette_damage:
    sub rsp, 8
    call palette_rect
    call display_damage_rect
    add rsp, 8
    ret

; The overlay (inside the render coordinator's frame).
palette_paint:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    call palette_rect
    mov [rsp], edi
    mov [rsp + 4], esi
    ; shadow, border, panel
    add edi, 6
    add esi, 6
    call paint_blend_shadow
    call palette_rect
    dec edi
    dec esi
    add edx, 2
    add ecx, 2
    mov r8d, COL_BORDER
    call paint_rect
    call palette_rect
    mov r8d, COL_PANEL
    call paint_rect
    ; page of the selection
    mov eax, [palette_sel]
    xor edx, edx
    mov ecx, PALETTE_PAGE_MAX
    div ecx
    mov r12d, [palette_sel]
    sub r12d, edx
    mov [palette_first], r12d
    ; title, keys, query
    mov edi, [rsp]
    add edi, 12
    mov esi, [rsp + 4]
    add esi, 10
    lea rdx, [palette_title]
    mov r8d, palette_keys - palette_title - 1
    mov ecx, COL_ACCENT
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    mov edi, [rsp]
    add edi, 12
    mov esi, [rsp + 4]
    add esi, 10 + PALETTE_ROW_H
    lea rdx, [palette_keys]
    mov r8d, palette_prefix - palette_keys - 1
    mov ecx, COL_MUTED
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    lea rdi, [palette_row]
    lea rsi, [palette_prefix]
    mov ecx, PALETTE_PROMPT_LEN
    rep movsb
    lea rsi, [palette_query]
    mov ecx, [palette_len]
    rep movsb
    mov edi, [rsp]
    add edi, 12
    mov esi, [rsp + 4]
    add esi, 10 + 2 * PALETTE_ROW_H
    lea rdx, [palette_row]
    mov r8d, [palette_len]
    add r8d, PALETTE_PROMPT_LEN
    mov ecx, COL_TEXT
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    ; result rows
    xor ebx, ebx
.row:
    cmp ebx, PALETTE_PAGE_MAX
    jae .done
    lea r13d, [r12d + ebx]
    imul r15d, ebx, PALETTE_ROW_H
    add r15d, [rsp + 4]
    add r15d, 8 + 3 * PALETTE_ROW_H ; row top
    cmp r13d, [palette_count]
    jb .matched
    test r13d, r13d
    jnz .done
    mov edi, [rsp]
    add edi, 12
    lea esi, [r15 + 2]
    lea rdx, [palette_empty]
    mov r8d, palette_open_notice - palette_empty - 1
    mov ecx, COL_MUTED
    mov r9d, TEXT_ROLE_SANS
    call paint_utf8_label
    jmp .done
.matched:
    cmp r13d, [palette_sel]
    jne .text
    mov edi, [rsp]
    add edi, 4
    mov esi, r15d
    mov edx, PALETTE_W - 8
    mov ecx, PALETTE_ROW_H
    mov r8d, COL_SELECTION
    call paint_blend
.text:
    mov eax, r13d
    shl eax, 4
    mov r14, [cmds_out + rax + CMDR_NAME]
    mov ecx, [cmds_out + rax + CMDR_INDEX]
    imul ecx, CMD_SIZE
    mov [rsp + 8], rcx
    lea rdi, [palette_row]
    mov rsi, r14
.name:
    lodsb
    test al, al
    jz .syntax
    stosb
    jmp .name
.syntax:
    mov rcx, [rsp + 8]
    mov rsi, [shell_cmd_table + rcx + CMD_SYNTAX]
    lea r8, [palette_row + PALETTE_ROW_CAP - 1]
.syntax_copy:
    cmp rdi, r8
    jae .row_ready
    lodsb
    test al, al
    jz .row_ready
    stosb
    jmp .syntax_copy
.row_ready:
    mov byte [rdi], 0
    lea rdx, [palette_row]
    mov r8, rdi
    sub r8, rdx
    mov edi, [rsp]
    add edi, 12
    lea esi, [r15 + 3]
    mov ecx, COL_TEXT
    mov r9d, TEXT_ROLE_MONO
    call paint_utf8_label
    ; the row is a control: selecting it runs or prepares the operation
    lea rdi, [palette_row]
    mov esi, [rsp]
    mov edx, r15d
    mov ecx, PALETTE_W
    mov r8d, PALETTE_ROW_H
    mov r9d, ACCESS_OP_SELECT
    mov eax, r13d
    mov rcx, CTL_PALETTE shl CTL_KIND_SHIFT
    or rax, rcx
    mov ecx, PALETTE_W
    sub rsp, 8
    push rax
    call ui_ctl_add
    add rsp, 16
    inc ebx
    jmp .row
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi x, esi y: the panel's drop shadow
paint_blend_shadow:
    mov edx, PALETTE_W
    mov ecx, (3 + PALETTE_PAGE_MAX) * PALETTE_ROW_H + 16
    mov r8d, COL_SHADOW
    jmp paint_blend

palette_poll:
    push rbx
    ; ebx tracks pending query (bit 1) and repaint (bit 0) for this poll.
    xor ebx, ebx
    call ui_take_click              ; outside the panel's rows: no meaning
    lea rdi, [app_action]
    call ui_take_action
    test eax, eax
    jz .keys
    cmp dword [app_action + AR_OP], ACCESS_OP_PALETTE
    je .close
    mov rax, [app_action + AR_PAYLOAD]
    mov rcx, rax
    shr rcx, CTL_KIND_SHIFT
    cmp ecx, CTL_PALETTE
    jne .keys
    cmp eax, [palette_count]
    jae .keys
    mov [palette_sel], eax
    jmp .prepare
.keys:
    call input_has_char
    test eax, eax
    jz .finish
    call input_get_char
    and eax, not INPUT_KEY_SHIFT
    cmp eax, ACCESS_KEY_ESCAPE
    je .close
    cmp eax, 16
    je .close
    cmp eax, INPUT_KEY_CTRL or 'p'
    je .close
    cmp eax, ACCESS_KEY_ENTER
    je .prepare
    cmp eax, 10
    je .prepare
    cmp eax, ACCESS_KEY_UP
    je .up
    cmp eax, ACCESS_KEY_DOWN
    je .down
    cmp eax, INPUT_KEY_PAGE_UP
    je .page_up
    cmp eax, INPUT_KEY_PAGE_DOWN
    je .page_down
    cmp eax, 8
    je .erase
    cmp eax, 127
    je .erase
    cmp eax, 33
    jb .keys
    cmp eax, 126
    ja .keys
    mov ecx, [palette_len]
    cmp ecx, PALETTE_QUERY_MAX
    jae .keys
    mov [palette_query + rcx], al
    inc ecx
    jmp .filter
.erase:
    mov ecx, [palette_len]
    test ecx, ecx
    jz .keys
    dec ecx
.filter:
    mov [palette_len], ecx
    mov byte [palette_query + rcx], 0
    mov ebx, 3
    jmp .keys
.page_up:
    call .match_pending
    mov eax, [palette_sel]
    xor edx, edx
    sub eax, PALETTE_PAGE_MAX
    cmovb eax, edx
    jmp .select
.page_down:
    call .match_pending
    mov edx, [palette_count]
    test edx, edx
    jz .keys
    dec edx
    mov eax, [palette_sel]
    add eax, PALETTE_PAGE_MAX
    cmp eax, edx
    cmova eax, edx
.select:
    cmp eax, [palette_sel]
    je .keys
    mov [palette_sel], eax
    jmp .redraw
.up:
    call .match_pending
    cmp dword [palette_sel], 0
    je .keys
    dec dword [palette_sel]
    jmp .redraw
.down:
    call .match_pending
    mov eax, [palette_sel]
    inc eax
    cmp eax, [palette_count]
    jae .keys
    mov [palette_sel], eax
.redraw:
    or ebx, 1
    jmp .keys
.prepare:
    call .match_pending
    cmp dword [palette_count], 0
    je .keys
    mov eax, [palette_sel]
    shl eax, 4
    mov ecx, [cmds_out + rax + CMDR_INDEX]
    imul ecx, CMD_SIZE
    lea rbx, [shell_cmd_table + rcx]
    mov rcx, [rbx + CMD_SYNTAX]
    cmp byte [rcx], 0
    je .invoke
    ; Save the selected name across the view transition.
    mov rbx, [cmds_out + rax + CMDR_NAME]
    call .leave_for_action
    mov rdi, rbx
    call str_len
    mov ecx, eax
    mov rsi, rbx
    lea rdi, [line_buf]
    rep movsb
    mov word [rdi], ' '
    inc eax
    mov [line_len], eax
    mov [shell_pos], eax
    mov dword [shell_hist_sel], -1
    jmp .prompt
.close:
    mov al, [palette_resume_mode]
    mov [app_mode], al
    xor edi, edi
    call ui_palette_set
.prompt:
    lea rsi, [msg_prompt]
    call serial_print
    call shell_render
    jmp .done
.invoke:
    mov rsi, [rbx + CMD_NAME]
    call app_keep_action_label
    call .leave_for_action
    mov rsi, rbx
    xor edx, edx
    call app_execute.enter
    cmp eax, APP_PENDING
    je .done                        ; the prompt waits for the command
    call app_command_finished       ; typed input then waits for its frame
    jmp .done
.finish:
    call .match_pending
    test ebx, ebx
    jz .done
    call palette_damage
.done:
    pop rbx
    ret

; Activation closes the overlay before the operation runs.
.leave_for_action:
    mov byte [app_mode], 0
    xor edi, edi
    jmp ui_palette_set

.match_pending:
    test ebx, 2
    jz .matched
    and ebx, not 2
    jmp palette_search
.matched:
    ret

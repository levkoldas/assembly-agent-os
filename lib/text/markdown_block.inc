; markdown_block.inc - phase 1 (block structure) of lib/text/markdown.asm.
;
; A port of cmark 0.31.2 blocks.c S_process_line: check_open_blocks,
; open_new_blocks, add_text_to_container and finalize, over absolute source
; offsets of the current line [MS_LSTART, MS_LEND).  The line ending itself is
; not part of the line; PEEK yields LF at and after MS_LEND, standing for it.
; GFM tables follow cmark-gfm extensions/table.c: a delimiter row opens a table
; when the open paragraph's last line has as many cells; rows are created
; closed, so the table itself is the open container that later lines match.

; PEEK r32, pos: byte at absolute pos of the current line, LF at its end.
macro PEEK r32, pos {
    local ..eol
    mov r32, 10
    cmp pos, [rbp + MS_LEND]
    jae ..eol
    movzx r32, byte [r15 + pos]
..eol:
}

; ffn: cmark S_find_first_nonspace from MS_OFF/MS_COL; sets MS_FNS,
; MS_FNS_COL, MS_INDENT and MS_BLANK.
ffn:
    mov rcx, [rbp + MS_OFF]
    mov rdx, [rbp + MS_COL]
    mov r10, [rbp + MS_LEND]
    mov r9d, edx
    and r9d, TAB_STOP - 1
    neg r9d
    add r9d, TAB_STOP
.loop:
    cmp rcx, r10
    jae .end
    movzx eax, byte [r15 + rcx]
    cmp eax, ' '
    jne .tab
    inc rcx
    inc rdx
    dec r9d
    jnz .loop
    mov r9d, TAB_STOP
    jmp .loop
.tab:
    cmp eax, 9
    jne .end
    inc rcx
    add rdx, r9
    mov r9d, TAB_STOP
    jmp .loop
.end:
    mov [rbp + MS_FNS], rcx
    mov [rbp + MS_FNS_COL], rdx
    sub rdx, [rbp + MS_COL]
    mov [rbp + MS_INDENT], rdx
    xor eax, eax
    cmp rcx, r10
    setae al
    mov [rbp + MS_BLANK], rax
    ret

; adv(rdi=count, esi=1 columns / 0 bytes): cmark S_advance_offset.
adv:
    mov rcx, [rbp + MS_OFF]
    mov rdx, [rbp + MS_COL]
    mov r10, [rbp + MS_LEND]
.loop:
    test rdi, rdi
    jle .done
    cmp rcx, r10
    jae .done
    cmp byte [r15 + rcx], 9
    jne .other
    mov r8d, edx
    and r8d, TAB_STOP - 1
    neg r8
    add r8, TAB_STOP                ; chars_to_tab
    test esi, esi
    jz .tab_bytes
    xor r11d, r11d
    cmp r8, rdi
    seta r11b
    mov [rbp + MS_PTAB], r11
    mov r9, rdi
    cmp r9, r8
    cmova r9, r8
    add rdx, r9
    sub rdi, r9
    test r11d, r11d
    jnz .loop
    inc rcx
    jmp .loop
.tab_bytes:
    mov qword [rbp + MS_PTAB], 0
    add rdx, r8
    inc rcx
    dec rdi
    jmp .loop
.other:
    mov qword [rbp + MS_PTAB], 0
    inc rcx
    inc rdx
    dec rdi
    jmp .loop
.done:
    mov [rbp + MS_OFF], rcx
    mov [rbp + MS_COL], rdx
    ret

; adv_to_fns: advance by bytes to MS_FNS.
adv_to_fns:
    mov rdi, [rbp + MS_FNS]
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    jmp adv

; adv_to_eol: advance by bytes to the end of the line.
adv_to_eol:
    mov rdi, [rbp + MS_LEND]
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    jmp adv

; skip_one_space: advance one column if the next byte is SP or HT.
skip_one_space:
    mov rcx, [rbp + MS_OFF]
    PEEK eax, rcx
    cmp eax, ' '
    je .yes
    cmp eax, 9
    jne .no
.yes:
    mov edi, 1
    mov esi, 1
    jmp adv
.no:
    ret

; ------------------------------------------------------------ one line ----

process_line:
    push rbx
    push r12
    push r13
    mov rax, [rbp + MS_LSTART]
    mov [rbp + MS_OFF], rax
    mov [rbp + MS_FNS], rax
    mov [rbp + MS_TBKILL], rax
    xor eax, eax
    mov [rbp + MS_COL], rax
    mov [rbp + MS_FNS_COL], rax
    mov [rbp + MS_INDENT], rax
    mov [rbp + MS_BLANK], rax
    mov [rbp + MS_PTAB], rax
    mov [rbp + MS_CONSUMED], rax
    inc qword [rbp + MS_LINE_NO]
    call check_open_blocks
    cmp eax, MD_NONE
    je .done
    mov ebx, eax
    mov edi, eax
    call open_new_blocks
    mov edi, eax
    mov esi, ebx
    call add_text_to_container
.done:
    pop r13
    pop r12
    pop rbx
    ret

; check_open_blocks -> eax last matched container, or MD_NONE when the line
; is finished (closing code fence, repeated blank line in a list).
check_open_blocks:
    push rbx
    push r12
    push r13
    xor ebx, ebx
    mov qword [rbp + MS_ALLM], 0
.loop:
    NPTR rax, rbx
    mov ecx, [rax + MDN_LAST]
    cmp ecx, MD_NONE
    je .all
    NPTR r12, rcx
    test word [r12 + MDN_FLAGS], F_OPEN
    jz .all
    mov ebx, ecx
    call ffn
    movzx eax, byte [r12 + MDN_KIND]
    cmp eax, MD_QUOTE
    je .quote
    cmp eax, MD_LIST
    je .list
    cmp eax, MD_ITEM
    je .item
    cmp eax, MD_CODE_BLOCK
    je .code
    cmp eax, MD_HEADING
    je .miss
    cmp eax, MD_HTML_BLOCK
    je .html
    cmp eax, MD_PARAGRAPH
    je .para
    cmp eax, MD_TABLE
    je .table
    jmp .loop
.quote:
    cmp qword [rbp + MS_INDENT], 3
    ja .miss
    mov rcx, [rbp + MS_FNS]
    PEEK eax, rcx
    cmp eax, '>'
    jne .miss
    mov rdi, [rbp + MS_INDENT]
    inc rdi
    mov esi, 1
    call adv
    call skip_one_space
    jmp .loop
.list:
    cmp qword [rbp + MS_BLANK], 0
    je .list_nb
    test word [r12 + MDN_FLAGS], F_LIST_LLB
    jz .list_mark
    cmp qword [rbp + MS_INDENT], 0
    jne .list_mark
    mov edi, [rbp + MS_CUR]
    NPTR rax, rdi
    movzx eax, byte [rax + MDN_KIND]
    cmp eax, MD_CODE_BLOCK
    je .list_add
    cmp eax, MD_HTML_BLOCK
    jne .stop
.list_add:
    mov rsi, [rbp + MS_LEND]
    call add_line
    jmp .stop
.list_mark:
    or word [r12 + MDN_FLAGS], F_LIST_LLB
    jmp .loop
.list_nb:
    and word [r12 + MDN_FLAGS], not F_LIST_LLB
    jmp .loop
.item:
    mov rax, [rbp + MS_INDENT]
    mov edi, [r12 + MDN_A]
    cmp rax, rdi
    jb .item_blank
    mov esi, 1
    call adv
    jmp .loop
.item_blank:
    cmp qword [rbp + MS_BLANK], 0
    je .miss
    cmp dword [r12 + MDN_FIRST], MD_NONE
    je .miss
    call adv_to_fns
    jmp .loop
.code:
    mov edi, ebx
    call code_prefix
    cmp eax, 1
    je .loop
    jb .miss
    jmp .stop
.html:
    cmp byte [r12 + MDN_AUX], 6
    jb .loop
    cmp qword [rbp + MS_BLANK], 0
    jne .miss
    jmp .loop
.para:
    cmp qword [rbp + MS_BLANK], 0
    jne .miss
    jmp .loop
.table:
    cmp qword [rbp + MS_BLANK], 0
    jne .miss
    mov rdi, [rbp + MS_FNS]
    mov rsi, [rbp + MS_LEND]
    xor edx, edx
    call row_scan
    test eax, eax
    jz .miss
    jmp .loop
.all:
    mov qword [rbp + MS_ALLM], 1
    mov eax, ebx
    jmp .ret
.miss:
    NPTR rax, rbx
    mov eax, [rax + MDN_PARENT]
    jmp .ret
.stop:
    mov eax, MD_NONE
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; code_prefix(edi=code block) -> eax 0 not matched, 1 matched, 2 closed by
; this line's closing fence.
code_prefix:
    push rbx
    push r12
    mov ebx, edi
    NPTR r12, rbx
    test word [r12 + MDN_FLAGS], MDF_FENCED
    jnz .fenced
    cmp qword [rbp + MS_INDENT], CODE_INDENT
    jb .ind_blank
    mov edi, CODE_INDENT
    mov esi, 1
    call adv
    mov eax, 1
    jmp .ret
.ind_blank:
    xor eax, eax
    cmp qword [rbp + MS_BLANK], 0
    je .ret
    call adv_to_fns
    mov eax, 1
    jmp .ret
.fenced:
    xor eax, eax
    cmp qword [rbp + MS_INDENT], 3
    ja .check
    mov rdi, [rbp + MS_FNS]
    PEEK ecx, rdi
    cmp cl, [r12 + MDN_AUX]
    jne .check
    call scan_close_fence
.check:
    test eax, eax
    jz .skip_sp
    cmp eax, [r12 + MDN_C]
    jb .skip_sp
    mov edi, eax
    xor esi, esi
    call adv
    mov edi, ebx
    mov rsi, [rbp + MS_LEND]
    call finalize
    mov [rbp + MS_CUR], rax
    mov eax, 2
    jmp .ret
.skip_sp:
    mov ebx, [r12 + MDN_D]          ; fence indentation
.sp_loop:
    test ebx, ebx
    jz .sp_done
    mov rcx, [rbp + MS_OFF]
    PEEK eax, rcx
    cmp eax, ' '
    je .sp
    cmp eax, 9
    jne .sp_done
.sp:
    mov edi, 1
    mov esi, 1
    call adv
    dec ebx
    jmp .sp_loop
.sp_done:
    mov eax, 1
.ret:
    pop r12
    pop rbx
    ret

; open_new_blocks(edi=container) -> eax container
open_new_blocks:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov eax, [rbp + MS_CUR]
    NPTR rax, rax
    xor r12d, r12d                  ; maybe_lazy
    cmp byte [rax + MDN_KIND], MD_PARAGRAPH
    sete r12b
.loop:
    NPTR rax, rbx
    movzx r13d, byte [rax + MDN_KIND]
    cmp r13d, MD_CODE_BLOCK
    je .done
    cmp r13d, MD_HTML_BLOCK
    je .done
    call ffn
    cmp qword [rbp + MS_INDENT], CODE_INDENT
    jae .indented
    mov rdi, [rbp + MS_FNS]
    PEEK eax, rdi
    cmp eax, '>'
    je .quote
    call scan_atx
    test eax, eax
    jnz .atx
    mov rdi, [rbp + MS_FNS]
    call scan_open_fence
    test eax, eax
    jnz .fence
    mov rdi, [rbp + MS_FNS]
    call html_block_start
    test eax, eax
    jnz .html
    cmp r13d, MD_PARAGRAPH
    je .not7
    test r12d, r12d
    jnz .not7
    mov rdi, [rbp + MS_FNS]
    call html_block_start7
    test eax, eax
    jnz .html
.not7:
    cmp r13d, MD_PARAGRAPH
    jne .thematic_try
    mov rdi, [rbp + MS_FNS]
    call scan_setext
    test eax, eax
    jnz .setext
    cmp qword [rbp + MS_ALLM], 0
    je .list_try
.thematic_try:
    mov rax, [rbp + MS_TBKILL]
    cmp rax, [rbp + MS_FNS]
    ja .list_try
    mov rdi, [rbp + MS_FNS]
    call scan_thematic
    test eax, eax
    jnz .thematic
.list_try:
    xor esi, esi
    cmp r13d, MD_PARAGRAPH
    sete sil
    mov rdi, [rbp + MS_FNS]
    call parse_list_marker
    test eax, eax
    jnz .list
    cmp r13d, MD_PARAGRAPH
    je .table_header
    cmp r13d, MD_TABLE
    jne .done
    cmp qword [rbp + MS_BLANK], 0
    jne .done
    mov edi, ebx
    call add_table_row
    jmp .done
.table_header:
    mov edi, ebx
    call try_table_header
    cmp eax, MD_NONE
    je .done
    mov ebx, eax
    jmp .done

.indented:
    test r12d, r12d
    jnz .done
    cmp qword [rbp + MS_BLANK], 0
    jne .done
    mov edi, CODE_INDENT
    mov esi, 1
    call adv
    mov edi, ebx
    mov esi, MD_CODE_BLOCK
    mov rdx, [rbp + MS_OFF]
    call add_child
    mov ebx, eax
    jmp .next

.quote:
    mov rax, [rbp + MS_FNS]
    mov [rbp + MS_T0], rax
    lea rdi, [rax + 1]
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    call adv
    call skip_one_space
    mov edi, ebx
    mov esi, MD_QUOTE
    mov rdx, [rbp + MS_T0]
    call add_child
    mov ebx, eax
    jmp .next

.atx:
    mov [rbp + MS_T1], rdx          ; level
    mov rdi, [rbp + MS_FNS]
    mov [rbp + MS_T0], rdi
    add rdi, rax
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    call adv
    mov edi, ebx
    mov esi, MD_HEADING
    mov rdx, [rbp + MS_T0]
    call add_child
    mov ebx, eax
    mov rax, [rbp + MS_T1]
    mov [rdx + MDN_AUX], al
    jmp .next

.fence:
    mov [rbp + MS_T1], rax          ; fence length
    mov edi, ebx
    mov esi, MD_CODE_BLOCK
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    or word [rdx + MDN_FLAGS], MDF_FENCED
    mov rcx, [rbp + MS_FNS]
    movzx eax, byte [r15 + rcx]
    mov [rdx + MDN_AUX], al
    mov rax, [rbp + MS_T1]
    mov [rdx + MDN_C], eax
    sub rcx, [rbp + MS_OFF]
    mov [rdx + MDN_D], ecx
    mov rdi, [rbp + MS_FNS]
    add rdi, [rbp + MS_T1]
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    call adv
    jmp .next

.html:
    mov [rbp + MS_T1], rax
    mov edi, ebx
    mov esi, MD_HTML_BLOCK
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    mov rax, [rbp + MS_T1]
    mov [rdx + MDN_AUX], al
    jmp .next

.setext:
    mov [rbp + MS_T1], rax
    mov edi, ebx
    call resolve_defs
    test eax, eax
    jz .next
    NPTR rdx, rbx
    mov byte [rdx + MDN_KIND], MD_HEADING
    mov rax, [rbp + MS_T1]
    mov [rdx + MDN_AUX], al
    or word [rdx + MDN_FLAGS], MDF_SETEXT
    call adv_to_eol
    jmp .next

.thematic:
    mov edi, ebx
    mov esi, MD_THEMATIC
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    call adv_to_eol
    jmp .next

.list:
    mov [rbp + MS_T5], rax          ; marker width
    mov rdi, [rbp + MS_FNS]
    add rdi, rax
    sub rdi, [rbp + MS_OFF]
    xor esi, esi
    call adv
    push qword [rbp + MS_PTAB]
    push qword [rbp + MS_OFF]
    push qword [rbp + MS_COL]
.pad:
    mov rax, [rbp + MS_COL]
    sub rax, [rsp]
    cmp rax, 5
    jg .pad_done
    mov rcx, [rbp + MS_OFF]
    PEEK eax, rcx
    cmp eax, ' '
    je .pad_one_col
    cmp eax, 9
    jne .pad_done
.pad_one_col:
    mov edi, 1
    mov esi, 1
    call adv
    jmp .pad
.pad_done:
    mov rax, [rbp + MS_COL]
    sub rax, [rsp]                  ; spaces after the marker
    cmp rax, 5
    jge .pad_min
    cmp rax, 1
    jl .pad_min
    mov rcx, [rbp + MS_OFF]
    cmp rcx, [rbp + MS_LEND]
    jae .pad_min
    add rax, [rbp + MS_T5]
    mov [rbp + MS_T1], rax          ; padding
    add rsp, 24
    jmp .pad_set
.pad_min:
    mov rdx, [rbp + MS_T5]
    inc rdx
    mov [rbp + MS_T1], rdx
    pop qword [rbp + MS_COL]
    pop qword [rbp + MS_OFF]
    pop qword [rbp + MS_PTAB]
    test rax, rax
    jle .pad_set
    mov edi, 1
    mov esi, 1
    call adv
.pad_set:
    mov rax, [rbp + MS_INDENT]
    add [rbp + MS_T1], rax          ; content column
    cmp r13d, MD_LIST
    jne .new_list
    NPTR rdx, rbx
    movzx eax, byte [rdx + MDN_AUX]
    cmp rax, [rbp + MS_T2]
    jne .new_list
    movzx eax, word [rdx + MDN_FLAGS]
    and eax, MDF_ORDERED
    shr eax, 4
    cmp rax, [rbp + MS_T3]
    je .add_item
.new_list:
    mov edi, ebx
    mov esi, MD_LIST
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    mov rax, [rbp + MS_T2]
    mov [rdx + MDN_AUX], al
    mov rax, [rbp + MS_T4]
    mov [rdx + MDN_A], eax
    cmp qword [rbp + MS_T3], 0
    je .add_item
    or word [rdx + MDN_FLAGS], MDF_ORDERED
.add_item:
    mov edi, ebx
    mov esi, MD_ITEM
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    mov rax, [rbp + MS_T1]
    mov [rdx + MDN_A], eax
    mov rax, [rbp + MS_LINE_NO]
    mov [rdx + MDN_B], eax
.next:
    NPTR rax, rbx
    movzx eax, byte [rax + MDN_KIND]
    cmp eax, MD_PARAGRAPH
    je .done
    cmp eax, MD_HEADING
    je .done
    cmp eax, MD_CODE_BLOCK
    je .done
    xor r12d, r12d
    jmp .loop
.done:
    mov eax, ebx
    pop r13
    pop r12
    pop rbx
    ret

; add_text_to_container(edi=container, esi=last matched container)
add_text_to_container:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    call ffn
    NPTR r13, rbx
    movzx eax, byte [r13 + MDN_KIND]
    cmp qword [rbp + MS_BLANK], 0
    je .llb
    call container_kind
    test ecx, ecx
    jz .llb
    mov ecx, [r13 + MDN_LAST]
    cmp ecx, MD_NONE
    je .llb
    NPTR r8, rcx
    or word [r8 + MDN_FLAGS], F_LLB
.llb:
    xor edx, edx
    cmp qword [rbp + MS_BLANK], 0
    je .set
    cmp qword [rbp + MS_CONSUMED], 0
    jne .set
    cmp eax, MD_QUOTE
    je .set
    cmp eax, MD_HEADING
    je .set
    cmp eax, MD_THEMATIC
    je .set
    cmp eax, MD_TABLE
    je .set
    cmp eax, MD_CODE_BLOCK
    jne .not_fenced
    test word [r13 + MDN_FLAGS], MDF_FENCED
    jnz .set
.not_fenced:
    cmp eax, MD_ITEM
    jne .yes
    cmp dword [r13 + MDN_FIRST], MD_NONE
    jne .yes
    mov ecx, [r13 + MDN_B]
    cmp rcx, [rbp + MS_LINE_NO]
    je .set
.yes:
    mov edx, 1
.set:
    and word [r13 + MDN_FLAGS], not F_LLB
    test edx, edx
    jz .parents
    or word [r13 + MDN_FLAGS], F_LLB
.parents:
    mov ecx, [r13 + MDN_PARENT]
.p_loop:
    cmp ecx, MD_NONE
    je .lazy
    NPTR r8, rcx
    and word [r8 + MDN_FLAGS], not F_LLB
    mov ecx, [r8 + MDN_PARENT]
    jmp .p_loop
.lazy:
    mov eax, [rbp + MS_CUR]
    cmp eax, r12d
    je .fin_loop
    cmp ebx, r12d
    jne .fin_loop
    cmp qword [rbp + MS_BLANK], 0
    jne .fin_loop
    NPTR rcx, rax
    cmp byte [rcx + MDN_KIND], MD_PARAGRAPH
    jne .fin_loop
    mov edi, eax
    mov rsi, [rbp + MS_LEND]
    call add_line
    jmp .ret
.fin_loop:
    mov edi, [rbp + MS_CUR]
    cmp edi, r12d
    je .fin_done
    mov rsi, [rbp + MS_PREV_END]
    call finalize
    mov [rbp + MS_CUR], rax
    jmp .fin_loop
.fin_done:
    movzx eax, byte [r13 + MDN_KIND]
    cmp eax, MD_CODE_BLOCK
    jne .not_code
    mov edi, ebx
    mov rsi, [rbp + MS_LEND]
    call add_line
    jmp .set_cur
.not_code:
    cmp eax, MD_HTML_BLOCK
    jne .not_html
    mov edi, ebx
    mov rsi, [rbp + MS_LEND]
    call add_line
    movzx edi, byte [r13 + MDN_AUX]
    mov rsi, [rbp + MS_FNS]
    call html_block_end
    test eax, eax
    jz .set_cur
    mov edi, ebx
    mov rsi, [rbp + MS_LEND]
    call finalize
    mov ebx, eax
    jmp .set_cur
.not_html:
    cmp qword [rbp + MS_BLANK], 0
    jne .set_cur
    cmp eax, MD_PARAGRAPH
    je .accept
    cmp eax, MD_HEADING
    jne .new_para
    mov r12, [rbp + MS_LEND]
    test word [r13 + MDN_FLAGS], MDF_SETEXT
    jnz .accept_end
    call chop_hashes
    mov r12, rax
    jmp .accept_end
.accept:
    mov r12, [rbp + MS_LEND]
.accept_end:
    call adv_to_fns
    mov edi, ebx
    mov rsi, r12
    call add_line
    jmp .set_cur
.new_para:
    mov edi, ebx
    mov esi, MD_PARAGRAPH
    mov rdx, [rbp + MS_FNS]
    call add_child
    mov ebx, eax
    call adv_to_fns
    mov edi, ebx
    mov rsi, [rbp + MS_LEND]
    call add_line
.set_cur:
    mov eax, ebx
    mov [rbp + MS_CUR], rax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; container_kind(eax=kind) -> ecx 1 for block containers (children are
; blocks), 0 for leaves.  Preserves eax.
container_kind:
    xor ecx, ecx
    cmp eax, MD_DOCUMENT
    je .yes
    cmp eax, MD_QUOTE
    je .yes
    cmp eax, MD_LIST
    je .yes
    cmp eax, MD_ITEM
    je .yes
    cmp eax, MD_TABLE
    jne .no
.yes:
    mov ecx, 1
.no:
    ret

; chop_hashes -> rax end of an ATX heading's content (cmark
; chop_trailing_hashtags over the whole line).
chop_hashes:
    mov rsi, [rbp + MS_LEND]
    mov r8, [rbp + MS_LSTART]
    call .rtrim
    mov rdx, rsi                    ; n + 1
.hash:
    cmp rdx, r8
    jbe .check
    cmp byte [r15 + rdx - 1], '#'
    jne .check
    dec rdx
    jmp .hash
.check:
    cmp rdx, rsi
    je .ret
    cmp rdx, r8
    jbe .ret
    movzx ecx, byte [r15 + rdx - 1]
    cmp ecx, ' '
    je .chop
    cmp ecx, 9
    jne .ret
.chop:
    lea rsi, [rdx - 1]
    call .rtrim
.ret:
    mov rax, rsi
    ret
.rtrim:
    cmp rsi, r8
    jbe .rt_done
    movzx edi, byte [r15 + rsi - 1]
    call is_space
    test eax, eax
    jz .rt_done
    dec rsi
    jmp .rtrim
.rt_done:
    ret

; add_line(edi=leaf, rsi=content end): append the rest of the line from
; MS_OFF as an MD_LINE child, expanding a partially consumed tab.
add_line:
    push rbx
    push r12
    mov ebx, edi
    mov r12, rsi
    xor ecx, ecx
    cmp qword [rbp + MS_PTAB], 0
    je .np
    inc qword [rbp + MS_OFF]
    mov rax, [rbp + MS_COL]
    and eax, TAB_STOP - 1
    mov ecx, TAB_STOP
    sub ecx, eax
.np:
    push rcx
    mov edi, MD_LINE
    call node_new
    pop rcx
    mov [rdx + MDN_A], ecx
    mov r8, [rbp + MS_OFF]
    cmp r8, r12
    cmova r8, r12
    mov [rdx + MDN_START], r8d
    mov [rdx + MDN_END], r12d
    mov edi, ebx
    mov esi, eax
    call append_child
    pop r12
    pop rbx
    ret

; add_child(edi=parent, esi=kind, rdx=start offset) -> eax child, rdx address.
; Closes parents that cannot contain the kind (cmark add_child).
add_child:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    mov r13, rdx
.up:
    NPTR rax, rbx
    movzx eax, byte [rax + MDN_KIND]
    cmp eax, MD_DOCUMENT
    je .ok
    cmp eax, MD_QUOTE
    je .ok
    cmp eax, MD_ITEM
    je .ok
    cmp eax, MD_LIST
    jne .close
    cmp r12d, MD_ITEM
    je .ok
.close:
    mov edi, ebx
    mov rsi, [rbp + MS_PREV_END]
    call finalize
    mov ebx, eax
    jmp .up
.ok:
    mov edi, r12d
    call node_new
    or word [rdx + MDN_FLAGS], F_OPEN
    mov [rdx + MDN_START], r13d
    mov [rdx + MDN_END], r13d
    mov r13d, eax
    mov edi, ebx
    mov esi, eax
    call append_child
    mov eax, r13d
    NPTR rdx, rax
    pop r13
    pop r12
    pop rbx
    ret

; finalize(edi=block, rsi=end offset) -> eax parent (cmark finalize).
finalize:
    push rbx
    push r12
    push r13
    mov ebx, edi
    NPTR r12, rbx
    mov r13d, [r12 + MDN_PARENT]
    and word [r12 + MDN_FLAGS], not F_OPEN
    mov eax, [r12 + MDN_START]
    cmp esi, eax
    cmovb esi, eax
    mov [r12 + MDN_END], esi
    movzx eax, byte [r12 + MDN_KIND]
    cmp eax, MD_PARAGRAPH
    je .para
    cmp eax, MD_CODE_BLOCK
    je .code
    cmp eax, MD_LIST
    je .list
    jmp .ret
.para:
    mov edi, ebx
    call resolve_defs
    test eax, eax
    jnz .ret
    mov edi, ebx
    call free_node
    jmp .ret
.code:
    test word [r12 + MDN_FLAGS], MDF_FENCED
    jz .indented
    mov edi, ebx
    call code_info
    jmp .ret
.indented:
    mov edi, [r12 + MDN_LAST]
    cmp edi, MD_NONE
    je .ret
    call line_blank
    test eax, eax
    jz .ret
    mov edi, [r12 + MDN_LAST]
    call free_node
    jmp .indented
.list:
    mov edi, ebx
    call list_tight
.ret:
    mov eax, r13d
    pop r13
    pop r12
    pop rbx
    ret

; line_blank(edi=MD_LINE) -> eax 1 if it holds only SP/HT.
line_blank:
    NPTR r8, rdi
    mov ecx, [r8 + MDN_START]
    mov edx, [r8 + MDN_END]
.loop:
    cmp ecx, edx
    jae .yes
    movzx eax, byte [r15 + rcx]
    cmp eax, ' '
    je .next
    cmp eax, 9
    jne .no
.next:
    inc ecx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; code_info(edi=fenced code block): its first line is the info string.
code_info:
    push rbx
    push r12
    push r13
    NPTR rbx, rdi
    mov edi, [rbx + MDN_FIRST]
    cmp edi, MD_NONE
    je .ret
    NPTR rax, rdi
    mov r12d, [rax + MDN_START]
    mov r13d, [rax + MDN_END]
    call free_node
.lead:
    cmp r12d, r13d
    jae .empty
    movzx edi, byte [r15 + r12]
    call is_space
    test eax, eax
    jz .trail
    inc r12d
    jmp .lead
.trail:
    movzx edi, byte [r15 + r13 - 1]
    call is_space
    test eax, eax
    jz .value
    dec r13d
    jmp .trail
.value:
    lea rdi, [r15 + r12]
    mov rsi, r13
    sub rsi, r12
    call needs_decode
    test eax, eax
    jnz .decode
    mov [rbx + MDN_A], r12d
    sub r13d, r12d
    mov [rbx + MDN_B], r13d
    jmp .ret
.decode:
    lea rdi, [r15 + r12]
    mov rsi, r13
    sub rsi, r12
    call decode_to_side
    mov [rbx + MDN_A], eax
    mov [rbx + MDN_B], edx
    or word [rbx + MDN_FLAGS], MDF_A_SIDE
    jmp .ret
.empty:
    mov qword [rbx + MDN_A], 0
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; list_tight(edi=list): cmark's tight/loose decision.
list_tight:
    push rbx
    push r12
    push r13
    NPTR r13, rdi
    or word [r13 + MDN_FLAGS], MDF_TIGHT
    mov ebx, [r13 + MDN_FIRST]
.item:
    cmp ebx, MD_NONE
    je .ret
    NPTR rax, rbx
    test word [rax + MDN_FLAGS], F_LLB
    jz .subs
    cmp dword [rax + MDN_NEXT], MD_NONE
    jne .loose
.subs:
    mov r12d, [rax + MDN_FIRST]
.sub:
    cmp r12d, MD_NONE
    je .next_item
    NPTR rax, rbx
    NPTR rcx, r12
    cmp dword [rax + MDN_NEXT], MD_NONE
    jne .check
    cmp dword [rcx + MDN_NEXT], MD_NONE
    je .next_sub
.check:
    mov edi, r12d
    call ends_with_blank
    test eax, eax
    jnz .loose
.next_sub:
    NPTR rcx, r12
    mov r12d, [rcx + MDN_NEXT]
    jmp .sub
.next_item:
    NPTR rax, rbx
    mov ebx, [rax + MDN_NEXT]
    jmp .item
.loose:
    and word [r13 + MDN_FLAGS], not MDF_TIGHT
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; ends_with_blank(edi=node) -> eax (cmark S_ends_with_blank_line, including
; its memo of each node's own flag).
ends_with_blank:
    NPTR rax, rdi
    movzx ecx, word [rax + MDN_FLAGS]
    test ecx, F_LLC
    jnz .own
    or word [rax + MDN_FLAGS], F_LLC
    movzx edx, byte [rax + MDN_KIND]
    cmp edx, MD_LIST
    je .down
    cmp edx, MD_ITEM
    jne .own
.down:
    mov edi, [rax + MDN_LAST]
    cmp edi, MD_NONE
    jne ends_with_blank
.own:
    xor eax, eax
    test ecx, F_LLB
    setnz al
    ret

; ------------------------------------------------------ block starts ----

; scan_close_fence(rdi=pos) -> eax fence length (>= 3) or 0.
scan_close_fence:
    mov r10, [rbp + MS_LEND]
    xor eax, eax
    cmp rdi, r10
    jae .no
    movzx edx, byte [r15 + rdi]
    cmp edx, '`'
    je .ok
    cmp edx, '~'
    jne .no
.ok:
    mov rcx, rdi
.run:
    cmp rcx, r10
    jae .end
    cmp [r15 + rcx], dl
    jne .end
    inc rcx
    jmp .run
.end:
    mov rax, rcx
    sub rax, rdi
    cmp rax, 3
    jb .no
.ws:
    cmp rcx, r10
    jae .yes
    movzx r8d, byte [r15 + rcx]
    cmp r8d, ' '
    je .w
    cmp r8d, 9
    jne .no
.w:
    inc rcx
    jmp .ws
.yes:
    ret
.no:
    xor eax, eax
    ret

; scan_atx(rdi=pos) -> eax bytes matched (0 = none), edx level.
scan_atx:
    mov r10, [rbp + MS_LEND]
    mov rcx, rdi
.hash:
    cmp rcx, r10
    jae .count
    cmp byte [r15 + rcx], '#'
    jne .count
    inc rcx
    jmp .hash
.count:
    mov rdx, rcx
    sub rdx, rdi
    jz .no
    cmp rdx, 6
    ja .no
    cmp rcx, r10
    jae .yes
    movzx eax, byte [r15 + rcx]
    cmp eax, ' '
    je .ws
    cmp eax, 9
    jne .no
.ws:
    cmp rcx, r10
    jae .yes
    movzx eax, byte [r15 + rcx]
    cmp eax, ' '
    je .w
    cmp eax, 9
    jne .yes
.w:
    inc rcx
    jmp .ws
.yes:
    mov rax, rcx
    sub rax, rdi
    ret
.no:
    xor eax, eax
    ret

; scan_open_fence(rdi=pos) -> eax fence length or 0.
scan_open_fence:
    mov r10, [rbp + MS_LEND]
    cmp rdi, r10
    jae .no
    movzx edx, byte [r15 + rdi]
    cmp edx, '`'
    je .ok
    cmp edx, '~'
    jne .no
.ok:
    mov rcx, rdi
.run:
    cmp rcx, r10
    jae .end
    cmp [r15 + rcx], dl
    jne .end
    inc rcx
    jmp .run
.end:
    mov rax, rcx
    sub rax, rdi
    cmp rax, 3
    jb .no
    cmp edx, '`'
    jne .yes
.info:
    cmp rcx, r10
    jae .yes
    cmp byte [r15 + rcx], '`'
    je .no
    inc rcx
    jmp .info
.yes:
    ret
.no:
    xor eax, eax
    ret

; scan_setext(rdi=pos) -> eax 1 '=' underline, 2 '-' underline, 0 none.
scan_setext:
    mov r10, [rbp + MS_LEND]
    cmp rdi, r10
    jae .no
    movzx edx, byte [r15 + rdi]
    mov eax, 1
    cmp edx, '='
    je .run
    mov eax, 2
    cmp edx, '-'
    jne .no
.run:
    cmp rdi, r10
    jae .yes
    cmp [r15 + rdi], dl
    jne .ws
    inc rdi
    jmp .run
.ws:
    cmp rdi, r10
    jae .yes
    movzx ecx, byte [r15 + rdi]
    cmp ecx, ' '
    je .w
    cmp ecx, 9
    jne .no
.w:
    inc rdi
    jmp .ws
.yes:
    ret
.no:
    xor eax, eax
    ret

; scan_thematic(rdi=pos) -> eax 1/0; on failure MS_TBKILL = failing offset.
scan_thematic:
    mov r10, [rbp + MS_LEND]
    PEEK edx, rdi
    cmp edx, '*'
    je .ok
    cmp edx, '_'
    je .ok
    cmp edx, '-'
    je .ok
    mov [rbp + MS_TBKILL], rdi
    xor eax, eax
    ret
.ok:
    mov ecx, 1
.loop:
    inc rdi
    cmp rdi, r10
    jae .end
    movzx eax, byte [r15 + rdi]
    cmp eax, edx
    jne .other
    inc ecx
    jmp .loop
.other:
    cmp eax, ' '
    je .loop
    cmp eax, 9
    je .loop
    jmp .fail
.end:
    cmp ecx, 3
    jb .fail
    mov eax, 1
    ret
.fail:
    mov [rbp + MS_TBKILL], rdi
    xor eax, eax
    ret

; parse_list_marker(rdi=pos, esi=interrupts paragraph) -> eax marker bytes or
; 0; MS_T2 = bullet or delimiter byte, MS_T3 = 1 ordered, MS_T4 = start.
parse_list_marker:
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    PEEK eax, rdi
    cmp eax, '*'
    je .bullet
    cmp eax, '-'
    je .bullet
    cmp eax, '+'
    je .bullet
    lea ecx, [rax - '0']
    cmp ecx, 9
    ja .no
    xor r8d, r8d                    ; start
    xor r9d, r9d                    ; digits
    mov r10, rbx
.digit:
    PEEK eax, r10
    sub eax, '0'
    imul r8d, r8d, 10
    add r8d, eax
    inc r10
    inc r9d
    cmp r9d, 9
    jae .digits_done
    PEEK eax, r10
    sub eax, '0'
    cmp eax, 9
    jbe .digit
.digits_done:
    test r12d, r12d
    jz .delim
    cmp r8d, 1
    jne .no
.delim:
    PEEK eax, r10
    cmp eax, '.'
    je .ordered
    cmp eax, ')'
    jne .no
.ordered:
    mov [rbp + MS_T2], rax
    mov qword [rbp + MS_T3], 1
    mov [rbp + MS_T4], r8
    inc r10
    PEEK edi, r10
    call is_space
    test eax, eax
    jz .no
    test r12d, r12d
    jz .ord_ok
    mov rdi, r10
    call .content
    test eax, eax
    jz .no
.ord_ok:
    mov rax, r10
    sub rax, rbx
    jmp .ret
.bullet:
    mov [rbp + MS_T2], rax
    mov qword [rbp + MS_T3], 0
    mov qword [rbp + MS_T4], 0
    lea rcx, [rbx + 1]
    PEEK edi, rcx
    call is_space
    test eax, eax
    jz .no
    test r12d, r12d
    jz .bul_ok
    lea rdi, [rbx + 1]
    call .content
    test eax, eax
    jz .no
.bul_ok:
    mov eax, 1
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r12
    pop rbx
    ret
; .content(rdi=pos) -> eax 1 if non-blank content follows SP/HT.
.content:
    PEEK eax, rdi
    cmp eax, ' '
    je .c_next
    cmp eax, 9
    jne .c_end
.c_next:
    inc rdi
    jmp .content
.c_end:
    xor ecx, ecx
    cmp rdi, [rbp + MS_LEND]
    setb cl
    mov eax, ecx
    ret

; ----------------------------------------------------------- HTML blocks ----

; html_lookup(rdi=start, rsi=end, rdx=table) -> eax 1 if [start,end) is a
; name of the length-prefixed, 0-terminated table (ASCII case-insensitive).
html_lookup:
    mov rcx, rsi
    sub rcx, rdi
    jz .no
    add rdi, r15
.entry:
    movzx r8d, byte [rdx]
    test r8d, r8d
    jz .no
    cmp r8, rcx
    jne .skip
    xor r9d, r9d
.cmp:
    cmp r9, rcx
    jae .yes
    movzx eax, byte [rdi + r9]
    or eax, 0x20
    cmp al, [rdx + 1 + r9]
    jne .skip
    inc r9
    jmp .cmp
.skip:
    lea rdx, [rdx + 1 + r8]
    jmp .entry
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; html_tag_end_ok(rdi=pos, esi=allow "/>") -> eax 1 if pos is end of line,
; a spacechar or '>' (or "/>" when allowed).
html_tag_end_ok:
    mov r10, [rbp + MS_LEND]
    cmp rdi, r10
    jae .yes
    movzx eax, byte [r15 + rdi]
    cmp eax, '>'
    je .yes
    cmp eax, ' '
    je .yes
    lea ecx, [rax - 9]
    cmp ecx, 4
    jbe .yes
    test esi, esi
    jz .no
    cmp eax, '/'
    jne .no
    lea rcx, [rdi + 1]
    cmp rcx, r10
    jae .no
    cmp byte [r15 + rcx], '>'
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; alnum_end(rdi=pos) -> rax end of the [A-Za-z0-9]* run at pos.
alnum_end:
    push rbx
    mov rbx, rdi
.loop:
    cmp rbx, [rbp + MS_LEND]
    jae .done
    movzx edi, byte [r15 + rbx]
    call is_alnum
    test eax, eax
    jz .done
    inc rbx
    jmp .loop
.done:
    mov rax, rbx
    pop rbx
    ret

; html_block_start(rdi=pos) -> eax start condition 1..6, or 0.
html_block_start:
    push rbx
    push r12
    mov rbx, rdi
    PEEK eax, rdi
    cmp eax, '<'
    jne .no
    lea rcx, [rbx + 1]
    PEEK eax, rcx
    cmp eax, '?'
    je .t3
    cmp eax, '!'
    jne .names
    lea rcx, [rbx + 2]
    PEEK eax, rcx
    cmp eax, '-'
    jne .not2
    lea rcx, [rbx + 3]
    PEEK eax, rcx
    cmp eax, '-'
    je .t2
.not2:
    lea rdi, [rbx + 2]
    lea rsi, [cdata_open]
    mov edx, 7
    call match_line
    test eax, eax
    jnz .t5
    lea rcx, [rbx + 2]
    PEEK edi, rcx
    call is_alpha
    test eax, eax
    jnz .t4
    jmp .no
.names:
    lea rdi, [rbx + 1]
    call alnum_end
    mov r12, rax
    lea rdi, [rbx + 1]
    mov rsi, r12
    lea rdx, [html_type1_names]
    call html_lookup
    test eax, eax
    jz .t6
    mov rdi, r12
    xor esi, esi
    call html_tag_end_ok
    test eax, eax
    jnz .t1
.t6:
    lea rdi, [rbx + 1]
    lea rcx, [rbx + 1]
    PEEK eax, rcx
    cmp eax, '/'
    jne .t6_name
    inc rdi
.t6_name:
    mov r12, rdi
    call alnum_end
    mov rdi, r12
    mov r12, rax
    mov rsi, rax
    lea rdx, [html_block_names]
    call html_lookup
    test eax, eax
    jz .no
    mov rdi, r12
    mov esi, 1
    call html_tag_end_ok
    test eax, eax
    jz .no
    mov eax, 6
    jmp .ret
.t1:
    mov eax, 1
    jmp .ret
.t2:
    mov eax, 2
    jmp .ret
.t3:
    mov eax, 3
    jmp .ret
.t4:
    mov eax, 4
    jmp .ret
.t5:
    mov eax, 5
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r12
    pop rbx
    ret

; match_line(rdi=pos, rsi=literal, edx=length) -> eax 1 if the line holds
; the literal at pos (exact bytes).
match_line:
    mov r10, [rbp + MS_LEND]
    lea rcx, [rdi + rdx]
    cmp rcx, r10
    ja .no
    xor ecx, ecx
    add rdi, r15
.loop:
    cmp ecx, edx
    jae .yes
    movzx eax, byte [rdi + rcx]
    cmp al, [rsi + rcx]
    jne .no
    inc ecx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; html_block_start7(rdi=pos) -> eax 7 if the line is one complete open or
; closing tag followed only by whitespace, else 0.
html_block_start7:
    push rbx
    mov rbx, rdi
    PEEK eax, rdi
    cmp eax, '<'
    jne .no
    mov rdi, r15
    lea rsi, [rbx + 1]
    mov rdx, [rbp + MS_LEND]
    call scan_html_tag
    test eax, eax
    jz .no
    lea rcx, [rbx + 1 + rax]
    mov r10, [rbp + MS_LEND]
.ws:
    cmp rcx, r10
    jae .yes
    movzx eax, byte [r15 + rcx]
    cmp eax, ' '
    je .w
    cmp eax, 9
    je .w
    cmp eax, 12
    jne .no
.w:
    inc rcx
    jmp .ws
.yes:
    mov eax, 7
    pop rbx
    ret
.no:
    xor eax, eax
    pop rbx
    ret

; html_block_end(edi=condition, rsi=pos) -> eax 1 if this line, from pos,
; satisfies the end condition of an HTML block of that kind.
html_block_end:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov r13, [rbp + MS_LEND]
    cmp ebx, 1
    je .t1
    cmp ebx, 5
    ja .no
    lea rax, [html_end_literals]
    movzx ecx, byte [rax + rbx - 2]         ; offset of the literal
    movzx edx, byte [rax + rbx + 2]         ; its length
    lea rsi, [html_end_text + rcx]
.find:
    lea rax, [r12 + rdx]
    cmp rax, r13
    ja .no
    mov rdi, r12
    push rsi
    push rdx
    call match_line
    pop rdx
    pop rsi
    test eax, eax
    jnz .yes
    inc r12
    jmp .find
.t1:
    lea rax, [r12 + 2]
    cmp rax, r13
    ja .no
    cmp byte [r15 + r12], '<'
    jne .t1_next
    cmp byte [r15 + r12 + 1], '/'
    jne .t1_next
    lea rdi, [r12 + 2]
    call alnum_end
    mov rbx, rax
    lea rdi, [r12 + 2]
    mov rsi, rax
    lea rdx, [html_type1_names]
    call html_lookup
    test eax, eax
    jz .t1_next
    cmp rbx, r13
    jae .t1_next
    cmp byte [r15 + rbx], '>'
    je .yes
.t1_next:
    inc r12
    jmp .t1
.yes:
    mov eax, 1
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- tables ----

; row_scan(rdi=start, rsi=end, rdx=cell array or 0) -> eax cell count, 0 if
; [start, end) is not a table row (cmark-gfm row_from_string on one line).
; A '|' ends a cell unless a backslash precedes it (the longest match of
; cmark-gfm's (escaped_char|[^|])+ cell expression).
; Cells are stored as (u32 start, u32 end) pairs, whitespace-trimmed.
row_scan:
    push rbx
    push r12
    push r13
    mov r8, rdi
    mov r9, rsi
    mov r12, rdx
    xor ebx, ebx
    call .pipe                      ; optional leading pipe
.cell:
    cmp r8, r9
    jae .done
    mov r11, r8
.content:
    cmp r11, r9
    jae .content_end
    cmp byte [r15 + r11], '|'
    jne .one
    cmp r11, r8
    jbe .content_end
    cmp byte [r15 + r11 - 1], '\'
    jne .content_end
.one:
    inc r11
    jmp .content
.content_end:
    mov r13, r11                    ; cell end
    xor r10d, r10d                  ; pipe matched
    cmp r11, r9
    jae .no_pipe
    cmp byte [r15 + r11], '|'
    jne .no_pipe
    mov r10d, 1
.no_pipe:
    cmp r13, r8
    ja .record
    test r10d, r10d
    jz .after
.record:
    inc ebx
    test r12, r12
    jz .after
    mov rax, r8
    mov rcx, r13
.trim_l:
    cmp rax, rcx
    jae .store
    movzx edi, byte [r15 + rax]
    lea edx, [rdi - 9]
    cmp edi, ' '
    je .tl
    cmp edx, 4
    ja .trim_r
.tl:
    inc rax
    jmp .trim_l
.trim_r:
    cmp rcx, rax
    jbe .store
    movzx edi, byte [r15 + rcx - 1]
    lea edx, [rdi - 9]
    cmp edi, ' '
    je .tr
    cmp edx, 4
    ja .store
.tr:
    dec rcx
    jmp .trim_r
.store:
    mov [r12], eax
    mov [r12 + 4], ecx
    add r12, 8
.after:
    mov r8, r13
    test r10d, r10d
    jz .row_end
    call .pipe
    jmp .cell
.row_end:
    cmp r8, r9
    jae .done
    movzx eax, byte [r15 + r8]
    cmp eax, ' '
    je .re
    cmp eax, 9
    je .re
    cmp eax, 11
    je .re
    cmp eax, 12
    jne .invalid
.re:
    inc r8
    jmp .row_end
.done:
    mov eax, ebx
    jmp .ret
.invalid:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret
; .pipe: if r8 is at '|', skip it and following SP HT VT FF.
.pipe:
    cmp r8, r9
    jae .p_ret
    cmp byte [r15 + r8], '|'
    jne .p_ret
.p_skip:
    inc r8
    cmp r8, r9
    jae .p_ret
    movzx eax, byte [r15 + r8]
    cmp eax, ' '
    je .p_skip
    cmp eax, 9
    je .p_skip
    cmp eax, 11
    je .p_skip
    cmp eax, 12
    je .p_skip
.p_ret:
    ret

; table_marker(rdi=pos) -> rax end of "spacechar* :? -+ :? spacechar*" or 0.
table_marker:
    mov r10, [rbp + MS_LEND]
    call .sp
    cmp rdi, r10
    jae .no
    cmp byte [r15 + rdi], ':'
    jne .dash
    inc rdi
.dash:
    cmp rdi, r10
    jae .no
    cmp byte [r15 + rdi], '-'
    jne .no
.dashes:
    inc rdi
    cmp rdi, r10
    jae .end
    cmp byte [r15 + rdi], '-'
    je .dashes
    cmp byte [r15 + rdi], ':'
    jne .end
    inc rdi
.end:
    call .sp
    mov rax, rdi
    ret
.no:
    xor eax, eax
    ret
.sp:
    cmp rdi, r10
    jae .sp_ret
    movzx eax, byte [r15 + rdi]
    cmp eax, ' '
    je .sp_next
    cmp eax, 9
    je .sp_next
    cmp eax, 11
    je .sp_next
    cmp eax, 12
    jne .sp_ret
.sp_next:
    inc rdi
    jmp .sp
.sp_ret:
    ret

; scan_table_start(rdi=pos) -> eax 1 if the rest of the line is a delimiter
; row: [|]? marker ([|] marker)* [|]? spacechar* EOL.
scan_table_start:
    mov r10, [rbp + MS_LEND]
    cmp rdi, r10
    jae .no
    cmp byte [r15 + rdi], '|'
    jne .first
    inc rdi
.first:
    call table_marker
    test rax, rax
    jz .no
    mov rdi, rax
.more:
    mov r10, [rbp + MS_LEND]
    cmp rdi, r10
    jae .yes
    cmp byte [r15 + rdi], '|'
    jne .tail
    inc rdi
    push rdi
    call table_marker
    pop rdi
    test rax, rax
    jz .tail
    mov rdi, rax
    jmp .more
.tail:
    mov r10, [rbp + MS_LEND]
    call table_marker.sp
    cmp rdi, r10
    jb .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; cell_segments(edi=cell, rsi=start, rdx=end): content lines of a cell, split
; where "\|" drops its backslash (cmark-gfm unescape_pipes).
cell_segments:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov r13, rdx
    mov qword [rbp + MS_X0], 0      ; F_JOIN for later segments
    mov rcx, r12
.scan:
    cmp rcx, r13
    jae .last
    cmp byte [r15 + rcx], '\'
    jne .next
    lea rax, [rcx + 1]
    cmp rax, r13
    jae .next
    cmp byte [r15 + rax], '|'
    jne .next
    mov rsi, r12
    mov rdx, rcx
    push rcx
    call .seg
    pop rcx
    lea r12, [rcx + 1]
    mov qword [rbp + MS_X0], F_JOIN
    lea rcx, [rcx + 2]
    jmp .scan
.next:
    inc rcx
    jmp .scan
.last:
    mov rsi, r12
    mov rdx, r13
    call .seg
    pop r13
    pop r12
    pop rbx
    ret
; .seg(rsi=start, rdx=end): one MD_LINE child (skipped if empty).
.seg:
    cmp rsi, rdx
    jae .seg_ret
    push rsi
    push rdx
    mov edi, MD_LINE
    call node_new
    pop rcx
    pop rsi
    mov [rdx + MDN_START], esi
    mov [rdx + MDN_END], ecx
    mov rax, [rbp + MS_X0]
    or [rdx + MDN_FLAGS], ax
    mov eax, [rbp + MD_NODE_COUNT]
    dec eax
    mov edi, ebx
    mov esi, eax
    call append_child
.seg_ret:
    ret

; make_cells(edi=row, rsi=cell pairs, edx=count, ecx=align source row or
; MD_NONE (header: alignments from MS_T3 pairs)): append MD_CELL children.
make_cells:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov r13d, edx
    mov [rbp + MS_X1], rcx
    xor ecx, ecx
.loop:
    cmp ecx, r13d
    jae .ret
    push rcx
    mov edi, MD_CELL
    call node_new
    pop rcx
    mov [rdx + MDN_A], ecx
    mov r8d, [r12 + rcx * 8]
    mov r9d, [r12 + rcx * 8 + 4]
    mov [rdx + MDN_START], r8d
    mov [rdx + MDN_END], r9d
    mov r10, [rbp + MS_X1]
    cmp r10d, MD_NONE
    je .delim_align
    NPTR r10, r10
    movzx r11d, byte [r10 + MDN_AUX]
    mov [rdx + MDN_AUX], r11b
    mov r11d, [r10 + MDN_NEXT]
    mov [rbp + MS_X1], r11
    jmp .link
.delim_align:
    mov r10, [rbp + MS_T3]
    mov r8d, [r10 + rcx * 8]
    mov r9d, [r10 + rcx * 8 + 4]
    xor r11d, r11d
    cmp r8d, r9d
    jae .al_set
    cmp byte [r15 + r8], ':'
    jne .al_right
    mov r11d, MD_ALIGN_LEFT
.al_right:
    cmp byte [r15 + r9 - 1], ':'
    jne .al_set
    add r11d, MD_ALIGN_RIGHT
    cmp r11d, MD_ALIGN_LEFT + MD_ALIGN_RIGHT
    jne .al_set
    mov r11d, MD_ALIGN_CENTER
.al_set:
    mov [rdx + MDN_AUX], r11b
.link:
    push rcx
    push rax
    mov edi, ebx
    mov esi, eax
    call append_child
    pop rax
    pop rcx
    push rcx
    mov edi, eax
    NPTR rdx, rax
    mov esi, [rdx + MDN_START]
    mov edx, [rdx + MDN_END]
    call cell_segments
    pop rcx
    inc ecx
    jmp .loop
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; try_table_header(edi=open paragraph) -> eax new table, or MD_NONE.
; A paragraph whose header and delimiter cell counts once differed is not
; tried again (cmark-gfm CMARK_NODE__TABLE_VISITED).  Cell counts are
; compared first; the paragraph's remaining lines are
; closed (which may record link definitions in the top region) before the
; temporary cell arrays are taken from the top region.
try_table_header:
    push rbx
    push r12
    push r13
    mov ebx, edi
    NPTR rax, rbx
    test word [rax + MDN_FLAGS], F_TABLE_SEEN
    jnz .none
    mov rdi, [rbp + MS_FNS]
    call scan_table_start
    test eax, eax
    jz .none
    NPTR rax, rbx
    mov r12d, [rax + MDN_LAST]      ; header line
    cmp r12d, MD_NONE
    je .none
    mov rdi, [rbp + MS_FNS]
    mov rsi, [rbp + MS_LEND]
    xor edx, edx
    call row_scan
    test eax, eax
    jz .none
    mov r13d, eax
    NPTR rcx, r12
    mov edi, [rcx + MDN_START]
    mov esi, [rcx + MDN_END]
    mov [rbp + MS_T0], rdi
    mov [rbp + MS_T1], rsi
    xor edx, edx
    call row_scan
    cmp eax, r13d
    je .header
    NPTR rax, rbx
    or word [rax + MDN_FLAGS], F_TABLE_SEEN
    jmp .none
.header:
    ; The header line leaves the paragraph; what remains closes normally.
    mov edi, r12d
    call free_node
    NPTR rax, rbx
    cmp dword [rax + MDN_FIRST], MD_NONE
    jne .split
    mov byte [rax + MDN_KIND], MD_TABLE
    jmp .table
.split:
    mov ecx, [rax + MDN_LAST]
    NPTR rcx, rcx
    mov esi, [rcx + MDN_END]
    mov r12d, [rax + MDN_PARENT]
    mov edi, ebx
    call finalize
    mov edi, r12d
    mov esi, MD_TABLE
    mov rdx, [rbp + MS_T0]
    call add_child
    mov ebx, eax
.table:
    mov rax, [rbp + MS_TOP]         ; temporary cell arrays live below it
    mov [rbp + MS_X2], rax
    NPTR rax, rbx
    mov [rax + MDN_A], r13d
    mov rcx, [rbp + MS_T0]
    mov [rax + MDN_START], ecx
    mov rdi, [rbp + MS_LEND]
    sub rdi, [rbp + MS_FNS]
    lea rdi, [rdi * 8 + 8]
    call top_alloc
    mov [rbp + MS_T3], rax          ; delimiter cells
    mov rdi, [rbp + MS_FNS]
    mov rsi, [rbp + MS_LEND]
    mov rdx, rax
    call row_scan
    mov rdi, [rbp + MS_T1]
    sub rdi, [rbp + MS_T0]
    lea rdi, [rdi * 8 + 8]
    call top_alloc
    mov [rbp + MS_T4], rax          ; header cells
    mov rdi, [rbp + MS_T0]
    mov rsi, [rbp + MS_T1]
    mov rdx, rax
    call row_scan
    mov edi, MD_ROW
    call node_new
    or word [rdx + MDN_FLAGS], MDF_HEADER
    mov rcx, [rbp + MS_T0]
    mov [rdx + MDN_START], ecx
    mov rcx, [rbp + MS_T1]
    mov [rdx + MDN_END], ecx
    mov r12d, eax
    mov edi, ebx
    mov esi, eax
    call append_child
    mov edi, r12d
    mov rsi, [rbp + MS_T4]
    mov edx, r13d
    mov ecx, MD_NONE
    call make_cells
    call adv_to_eol
    mov qword [rbp + MS_CONSUMED], 1
    mov rax, [rbp + MS_X2]
    mov [rbp + MS_TOP], rax
    mov eax, ebx
    jmp .ret
.none:
    mov eax, MD_NONE
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; add_table_row(edi=table): the current line is a body row.
add_table_row:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov rax, [rbp + MS_TOP]
    mov [rbp + MS_X2], rax
    mov rdi, [rbp + MS_LEND]
    sub rdi, [rbp + MS_FNS]
    lea rdi, [rdi * 8 + 8]
    call top_alloc
    mov r12, rax
    mov rdi, [rbp + MS_FNS]
    mov rsi, [rbp + MS_LEND]
    mov rdx, rax
    call row_scan
    mov r13d, eax
    NPTR rax, rbx
    cmp r13d, [rax + MDN_A]
    jbe .count
    mov r13d, [rax + MDN_A]
.count:
    mov edi, MD_ROW
    call node_new
    mov rcx, [rbp + MS_FNS]
    mov [rdx + MDN_START], ecx
    mov rcx, [rbp + MS_LEND]
    mov [rdx + MDN_END], ecx
    push rax
    mov edi, ebx
    mov esi, eax
    call append_child
    pop rdi
    NPTR rax, rbx
    mov eax, [rax + MDN_FIRST]      ; header row
    NPTR rax, rax
    mov ecx, [rax + MDN_FIRST]      ; its first cell supplies alignments
    mov rsi, r12
    mov edx, r13d
    call make_cells
    call adv_to_eol
    mov qword [rbp + MS_CONSUMED], 1
    mov rax, [rbp + MS_X2]
    mov [rbp + MS_TOP], rax
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------- reference definitions ----

; resolve_defs(edi=paragraph) -> eax 1 if content remains, 0 if every line
; was consumed by link reference definitions (cmark
; resolve_reference_link_definitions).
resolve_defs:
    push rbx
    push r12
    push r13
    mov ebx, edi
    NPTR r12, rbx
    mov edi, [r12 + MDN_FIRST]
    cmp edi, MD_NONE
    je .empty
    NPTR rax, rdi
    cmp dword [rax + MDN_A], 0
    jne .has
    mov ecx, [rax + MDN_START]
    cmp ecx, [rax + MDN_END]
    jae .has
    cmp byte [r15 + rcx], '['
    jne .has
    call subject_scratch
    mov qword [rbp + MS_POS], 0
.loop:
    mov rax, [rbp + MS_POS]
    cmp rax, [rbp + MS_BLEN]
    jae .consumed
    mov rcx, [rbp + MS_BUF]
    cmp byte [rcx + rax], '['
    jne .consumed
    call parse_reference
    test eax, eax
    jnz .loop
.consumed:
    mov qword [rbp + MS_SCR_END], 0
    mov r13, [rbp + MS_POS]
.drop:
    mov edi, [r12 + MDN_FIRST]
    cmp edi, MD_NONE
    je .empty
    NPTR rax, rdi
    mov ecx, [rax + MDN_B]
    cmp rcx, r13
    jae .rest
    call free_node
    jmp .drop
.rest:
    mov ecx, [rax + MDN_START]
    mov [r12 + MDN_START], ecx
.has:
    mov eax, 1
    jmp .ret
.empty:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; subject_scratch(edi=first line): copy the leaf's lines, each followed by
; LF, into bottom scratch and make them the subject (MS_BUF, MS_BLEN, MS_L0,
; MS_LN); MS_SCR_END marks the scratch live.
subject_scratch:
    push rbx
    push r12
    mov ebx, edi
    call subject_size
    mov r12, rax
    call scratch_base
    lea rdi, [rax + r12 + 1]
    push rax
    call scratch_check
    pop rsi
    mov edi, ebx
    call subject_fill
    mov rsi, [rbp + MS_BUF]
    mov byte [rsi + rax], 10
    inc rax
    mov [rbp + MS_BLEN], rax
    add rax, rsi
    mov [rbp + MS_SCR_END], rax
    pop r12
    pop rbx
    ret

; subject_size(edi=first line) -> rax bytes of its lines joined by LF (one
; more per line than needed), ecx line count.
subject_size:
    xor eax, eax
    xor ecx, ecx
.loop:
    cmp edi, MD_NONE
    je .ret
    NPTR r8, rdi
    mov edx, [r8 + MDN_END]
    sub edx, [r8 + MDN_START]
    add rax, rdx
    mov edx, [r8 + MDN_A]
    lea rax, [rax + rdx + 1]
    inc ecx
    mov edi, [r8 + MDN_NEXT]
    jmp .loop
.ret:
    ret

; subject_fill(edi=first line, rsi=destination) -> rax bytes written.
; Lines are joined by LF unless the later one carries F_JOIN; each line's
; MDN_B receives its subject offset.  Sets MS_BUF, MS_L0, MS_LN.
subject_fill:
    push rbx
    push r12
    push r13
    mov [rbp + MS_BUF], rsi
    mov [rbp + MS_L0], rdi
    mov qword [rbp + MS_LN], 0
    mov r12, rsi
    xor r13d, r13d                  ; write offset
    mov ebx, edi
.line:
    cmp ebx, MD_NONE
    je .ret
    NPTR r8, rbx
    cmp qword [rbp + MS_LN], 0
    je .first
    test word [r8 + MDN_FLAGS], F_JOIN
    jnz .first
    mov byte [r12 + r13], 10
    inc r13
.first:
    inc qword [rbp + MS_LN]
    mov [r8 + MDN_B], r13d
    mov ecx, [r8 + MDN_A]
    lea rdi, [r12 + r13]
    add r13, rcx
    mov al, ' '
    rep stosb
    mov esi, [r8 + MDN_START]
    add rsi, r15
    mov ecx, [r8 + MDN_END]
    sub ecx, [r8 + MDN_START]
    add r13, rcx
    rep movsb
    mov ebx, [r8 + MDN_NEXT]
    jmp .line
.ret:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

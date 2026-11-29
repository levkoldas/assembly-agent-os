; markdown_inline.inc - phase 2 (inlines) of lib/text/markdown.asm.
;
; A port of cmark 0.31.2 inlines.c (parse_inline, handle_*, process_emphasis,
; S_insert_emph) plus the GFM strikethrough insert and literal autolinks of
; cmark-gfm.  Delimiter and bracket lists live in the text nodes themselves:
; MDN_C = previous, MDN_D = next delimiter (brackets: MDN_C = previous bracket,
; MDN_D = subject offset after the bracket), MDN_AUX = delimiter byte, flags
; F_CAN_OPEN/F_CAN_CLOSE/F_MOD3 or F_IMAGE/F_AFTER.  Node indices grow with
; subject position, so cmark's "position >= bottom" tests become index tests.

HF_BT_SCANNED   = 0x10000           ; MS_HFLAGS: backtick closers all recorded

; inline_phase: parse the inlines of every paragraph, heading and table cell,
; then strip parser-internal fields.
inline_phase:
    push rbx
    push r12
    push r13
    mov eax, [rbp + MD_NODE_COUNT]
    mov [rbp + MS_BLOCKS], rax
    mov edi, (MAX_BACKTICKS + 1) * 8
    call top_alloc
    mov [rbp + MS_BT], rax
    mov rdi, rax
    mov ecx, MAX_BACKTICKS + 1
    xor eax, eax
    rep stosq
    mov r12, [rbp + MS_TOP]         ; leaf temporaries are released to here
    xor ebx, ebx
.leaf:
    cmp rbx, [rbp + MS_BLOCKS]
    jae .clean
    NPTR rax, rbx
    movzx eax, byte [rax + MDN_KIND]
    cmp eax, MD_PARAGRAPH
    je .parse
    cmp eax, MD_HEADING
    je .parse
    cmp eax, MD_CELL
    jne .next
.parse:
    mov edi, ebx
    call parse_leaf
    mov [rbp + MS_TOP], r12
.next:
    inc ebx
    jmp .leaf
.clean:
    xor ebx, ebx
    mov r13d, [rbp + MD_NODE_COUNT]
.c_loop:
    cmp ebx, r13d
    jae .ret
    NPTR rax, rbx
    cmp byte [rax + MDN_KIND], MD_TEXT
    jne .c_block
    and word [rax + MDN_FLAGS], MDF_A_SIDE
    mov byte [rax + MDN_AUX], 0
    mov qword [rax + MDN_C], 0
    jmp .c_next
.c_block:
    and word [rax + MDN_FLAGS], MDF_PUBLIC
.c_next:
    inc ebx
    jmp .c_loop
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; parse_leaf(edi=paragraph, heading or cell)
parse_leaf:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov [rbp + MS_LEAF], rbx
    NPTR r12, rbx
    mov r13d, [r12 + MDN_FIRST]
    cmp r13d, MD_NONE
    je .ret
    mov edi, r13d
    call subject_size
    lea rdi, [rax + 16]
    call top_alloc
    mov rsi, rax
    mov edi, r13d
    call subject_fill
    mov rsi, [rbp + MS_BUF]
    lea r8, [ascii_class]
.rtrim:
    test rax, rax
    jz .trimmed
    movzx ecx, byte [rsi + rax - 1]
    cmp ecx, 128
    jae .trimmed
    test byte [r8 + rcx], 1
    jz .trimmed
    dec rax
    jmp .rtrim
.trimmed:
    mov [rbp + MS_BLEN], rax
    mov dword [r12 + MDN_FIRST], MD_NONE
    mov dword [r12 + MDN_LAST], MD_NONE
    xor eax, eax
    mov [rbp + MS_POS], rax
    mov [rbp + MS_HFLAGS], rax
    mov qword [rbp + MS_NOLINK], 1
    mov eax, MD_NONE
    mov [rbp + MS_DELIM], rax
    mov [rbp + MS_BRK], rax
.parse:
    mov rax, [rbp + MS_POS]
    cmp rax, [rbp + MS_BLEN]
    jae .end
    call parse_inline
    jmp .parse
.end:
    xor edi, edi
    call process_emphasis
    mov edi, ebx
    call postprocess
    mov rcx, [rbp + MS_LN]
    mov eax, r13d
.free:
    NPTR rdx, rax
    mov byte [rdx + MDN_KIND], MD_FREE
    inc eax
    dec rcx
    jnz .free
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; new_inline(edi=kind, rsi=b0, rdx=b1) -> eax index, rdx address: a node
; with the source range of subject [b0, b1), appended to the leaf.
new_inline:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov r13, rdx
    call node_new
    mov ebx, eax
    mov rdi, r12
    call map_pos
    NPTR rdx, rbx
    mov [rdx + MDN_START], eax
    mov rdi, r13
    call map_pos
    NPTR rdx, rbx
    mov [rdx + MDN_END], eax
    mov edi, [rbp + MS_LEAF]
    mov esi, ebx
    call append_child
    mov eax, ebx
    NPTR rdx, rbx
    pop r13
    pop r12
    pop rbx
    ret

; emit_text(rdi=b0, rsi=b1) -> eax last text node (MD_NONE if empty).  One
; node per subject line piece, so source-backed whenever possible.
emit_text:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, MD_NONE
.loop:
    cmp rbx, r12
    jae .ret
    mov rdi, rbx
    call seg_find
    mov ecx, [rax + MDN_B]
    add ecx, [rax + MDN_A]          ; first source byte
    mov edx, [rax + MDN_END]
    sub edx, [rax + MDN_START]
    add edx, ecx                    ; end of source bytes
    lea r8, [rbx + 1]               ; a lone LF
    cmp rbx, rcx
    jae .in_src
    mov r8, rcx                     ; virtual spaces up to the source bytes
    jmp .clip
.in_src:
    cmp rbx, rdx
    jae .clip
    mov r8, rdx
.clip:
    cmp r8, r12
    cmova r8, r12
    push r8
    mov edi, MD_TEXT
    mov rsi, rbx
    mov rdx, r8
    call new_inline
    mov r13d, eax
    pop rsi
    push rsi
    mov rdi, rbx
    call emit_range
    NPTR r8, r13
    mov [r8 + MDN_A], eax
    mov [r8 + MDN_B], edx
    or [r8 + MDN_FLAGS], cx
    pop rbx
    jmp .loop
.ret:
    mov eax, r13d
    pop r13
    pop r12
    pop rbx
    ret

; parse_inline: one inline element at MS_POS (cmark parse_inline).
parse_inline:
    mov rsi, [rbp + MS_BUF]
    mov rcx, [rbp + MS_POS]
    movzx eax, byte [rsi + rcx]
    cmp eax, 10
    je handle_newline
    cmp eax, '`'
    je handle_backticks
    cmp eax, '\'
    je handle_backslash
    cmp eax, '&'
    je handle_entity
    cmp eax, '<'
    je handle_pointy
    cmp eax, '*'
    je handle_delim
    cmp eax, '_'
    je handle_delim
    cmp eax, '~'
    je handle_delim
    cmp eax, '['
    je handle_open_bracket
    cmp eax, ']'
    je handle_close_bracket
    cmp eax, '!'
    je handle_bang
    jmp handle_text

handle_newline:
    push rbx
    mov rbx, rcx
    inc rcx
    mov [rbp + MS_POS], rcx
    call skip_spaces
    mov edi, MD_SOFTBREAK
    cmp rbx, 2
    jb .make
    mov rsi, [rbp + MS_BUF]
    cmp word [rsi + rbx - 2], '  '
    jne .make
    mov edi, MD_HARDBREAK
.make:
    mov rsi, rbx
    mov rdx, rbx
    call new_inline
    pop rbx
    ret

; handle_backticks: code span or literal backticks.
handle_backticks:
    push rbx
    push r12
    push r13
    mov rbx, rcx                    ; start
    mov rdx, [rbp + MS_BLEN]
.run:
    inc rcx
    cmp rcx, rdx
    jae .counted
    cmp byte [rsi + rcx], '`'
    je .run
.counted:
    mov r12, rcx
    sub r12, rbx                    ; opener length
    mov [rbp + MS_POS], rcx
    mov rdi, r12
    call scan_closing_backticks
    test rax, rax
    jz .literal
    mov r13, rax                    ; end of the closer
    lea rdi, [rbx + r12]            ; content
    mov rsi, r13
    sub rsi, r12
    mov r8, [rbp + MS_BUF]
    ; strip one space each side unless the content is all spaces
    mov rcx, rdi
    xor r9d, r9d                    ; non-space seen
    xor r10d, r10d                  ; line ending seen
.ns:
    cmp rcx, rsi
    jae .ns_done
    movzx eax, byte [r8 + rcx]
    inc rcx
    cmp eax, ' '
    je .ns
    cmp eax, 10
    jne .ns_mark
    mov r10d, 1
    jmp .ns
.ns_mark:
    mov r9d, 1
    jmp .ns
.ns_done:
    test r9d, r9d
    jz .data
    movzx eax, byte [r8 + rdi]
    cmp eax, ' '
    je .lead_ok
    cmp eax, 10
    jne .data
.lead_ok:
    movzx eax, byte [r8 + rsi - 1]
    cmp eax, ' '
    je .strip
    cmp eax, 10
    jne .data
.strip:
    inc rdi
    dec rsi
.data:
    push rdi
    push rsi
    push r10
    mov edi, MD_CODE
    mov rsi, rbx
    mov rdx, r13
    call new_inline
    mov ebx, eax
    pop r10
    pop rsi
    pop rdi
    test r10d, r10d
    jnz .copy
    call emit_range
    jmp .store
.copy:
    mov r12, rdi
    mov r13, rsi
    sub rsi, rdi
    mov rdi, rsi
    call side_reserve
    mov rdi, rax
    mov rsi, [rbp + MS_BUF]
.cp:
    cmp r12, r13
    jae .cp_done
    movzx eax, byte [rsi + r12]
    cmp eax, 10
    jne .cp_put
    mov eax, ' '
.cp_put:
    mov [rdi], al
    inc rdi
    inc r12
    jmp .cp
.cp_done:
    mov rax, [rbp + MD_SIDE_LEN]
    mov rdx, rdi
    sub rdx, [rbp + MD_SIDE]
    mov [rbp + MD_SIDE_LEN], rdx
    sub rdx, rax
    mov ecx, MDF_A_SIDE
.store:
    NPTR r8, rbx
    mov [r8 + MDN_A], eax
    mov [r8 + MDN_B], edx
    or [r8 + MDN_FLAGS], cx
    jmp .ret
.literal:
    mov rdi, rbx
    lea rsi, [rbx + r12]
    call emit_text
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; scan_closing_backticks(rdi=opener length) -> rax subject offset after a
; closer of that length (MS_POS set there), or 0.  Closer positions by
; length are kept per leaf in MS_BT (entries stamped with the leaf), and once
; the subject has been scanned to its end a missing length answers at once
; (cmark scan_to_closing_backticks).
scan_closing_backticks:
    cmp rdi, MAX_BACKTICKS
    ja .none
    mov r8, [rbp + MS_BT]
    mov r9, [rbp + MS_LEAF]
    inc r9
    shl r9, 32                      ; stamp
    mov r10, [rbp + MS_POS]
    test qword [rbp + MS_HFLAGS], HF_BT_SCANNED
    jz .scan
    mov rax, [r8 + rdi * 8]
    mov rcx, rax
    shr rcx, 32
    shl rcx, 32
    cmp rcx, r9
    jne .none                       ; no closer of this length
    mov eax, eax
    cmp rax, r10
    jbe .none
.scan:
    mov rsi, [rbp + MS_BUF]
    mov rdx, [rbp + MS_BLEN]
    mov rcx, r10
.find:
    cmp rcx, rdx
    jae .end
    cmp byte [rsi + rcx], '`'
    je .ticks
    inc rcx
    jmp .find
.ticks:
    mov r11, rcx
.t:
    inc rcx
    cmp rcx, rdx
    jae .t_end
    cmp byte [rsi + rcx], '`'
    je .t
.t_end:
    mov rax, rcx
    sub rax, r11                    ; closer length
    cmp rax, MAX_BACKTICKS
    ja .t_check
    mov r10, r9
    or r10, r11
    mov [r8 + rax * 8], r10
.t_check:
    cmp rax, rdi
    jne .find
    mov [rbp + MS_POS], rcx
    mov rax, rcx
    ret
.end:
    or qword [rbp + MS_HFLAGS], HF_BT_SCANNED
.none:
    xor eax, eax
    ret

; handle_backslash: escaped punctuation, hard line break or literal '\'.
handle_backslash:
    push rbx
    lea rbx, [rcx + 1]
    cmp rbx, [rbp + MS_BLEN]
    jae .literal
    movzx edi, byte [rsi + rbx]
    cmp edi, 10
    je .hard
    call is_punct
    test eax, eax
    jz .literal
    mov rdi, rbx
    lea rsi, [rbx + 1]
    call emit_text
    NPTR rdx, rax
    lea rdi, [rbx - 1]
    push rdx
    call map_pos
    pop rdx
    mov [rdx + MDN_START], eax
    inc rbx
    mov [rbp + MS_POS], rbx
    pop rbx
    ret
.hard:
    mov edi, MD_HARDBREAK
    lea rsi, [rbx - 1]
    mov rdx, rbx
    call new_inline
    inc rbx
    mov [rbp + MS_POS], rbx
    pop rbx
    ret
.literal:
    mov [rbp + MS_POS], rbx
    lea rdi, [rbx - 1]
    mov rsi, rbx
    call emit_text
    pop rbx
    ret

; handle_entity: a character reference (decoded into the side buffer) or '&'.
handle_entity:
    push rbx
    push r12
    mov rbx, rcx
    mov edi, 8
    call side_reserve
    mov rdx, rax
    mov rsi, [rbp + MS_BUF]
    lea rdi, [rsi + rbx + 1]
    mov rsi, [rbp + MS_BLEN]
    sub rsi, rbx
    dec rsi
    call decode_entity
    test eax, eax
    jz .literal
    mov r12, [rbp + MD_SIDE_LEN]
    add [rbp + MD_SIDE_LEN], rcx
    push rcx
    lea rdx, [rbx + rax + 1]
    mov [rbp + MS_POS], rdx
    mov edi, MD_TEXT
    mov rsi, rbx
    call new_inline
    pop rcx
    mov [rdx + MDN_A], r12d
    mov [rdx + MDN_B], ecx
    or word [rdx + MDN_FLAGS], MDF_A_SIDE
    jmp .ret
.literal:
    lea rsi, [rbx + 1]
    mov [rbp + MS_POS], rsi
    mov rdi, rbx
    call emit_text
.ret:
    pop r12
    pop rbx
    ret

; handle_pointy: autolink, raw inline HTML or literal '<'.
handle_pointy:
    push rbx
    push r12
    mov rbx, rcx                    ; '<'
    lea rdi, [rbx + 1]
    call scan_autolink_uri
    xor r12d, r12d
    test eax, eax
    jnz .autolink
    lea rdi, [rbx + 1]
    call scan_autolink_email
    mov r12d, MDF_MAILTO
    test eax, eax
    jnz .autolink
    lea rdi, [rbx + 1]
    call html_inline
    test eax, eax
    jz .literal
    lea r12, [rbx + rax + 1]        ; end
    mov [rbp + MS_POS], r12
    mov edi, MD_HTML
    mov rsi, rbx
    mov rdx, r12
    call new_inline
    push rax
    mov rdi, rbx
    mov rsi, r12
    call emit_range
    pop r8
    NPTR r8, r8
    mov [r8 + MDN_A], eax
    mov [r8 + MDN_B], edx
    or [r8 + MDN_FLAGS], cx
    jmp .ret
.autolink:
    lea rdx, [rbx + rax + 1]        ; past '>'
    mov [rbp + MS_POS], rdx
    lea rdi, [rbx + 1]
    lea rsi, [rdx - 1]
    mov ecx, r12d
    xor r8d, r8d                    ; references decoded, escapes kept
    mov r9, rbx
    call make_autolink
    jmp .ret
.literal:
    lea rsi, [rbx + 1]
    mov [rbp + MS_POS], rsi
    mov rdi, rbx
    call emit_text
.ret:
    pop r12
    pop rbx
    ret

; make_autolink(rdi=b0, rsi=b1 destination, rdx=node end, ecx=flags, r8d=1
; destination is literal (GFM) / 0 decode references, r9=node start): an
; MD_AUTOLINK with one text child sharing its data.
make_autolink:
    push rbx
    push r12
    push r13
    push rdi
    push rsi
    push rcx
    push r8
    mov edi, MD_AUTOLINK
    mov rsi, r9
    call new_inline
    mov ebx, eax
    pop r8
    pop rcx
    or [rdx + MDN_FLAGS], cx
    pop rsi
    pop rdi
    test r8d, r8d
    jnz .literal
    xor edx, edx
    call clean_range
    jmp .data
.literal:
    call emit_range
.data:
    NPTR r8, rbx
    mov [r8 + MDN_A], eax
    mov [r8 + MDN_B], edx
    or [r8 + MDN_FLAGS], cx
    mov r12d, eax
    mov r13d, edx
    push rcx
    mov edi, MD_TEXT
    call node_new
    pop rcx
    NPTR r8, rbx
    mov [rdx + MDN_A], r12d
    mov [rdx + MDN_B], r13d
    or [rdx + MDN_FLAGS], cx
    mov ecx, [r8 + MDN_START]
    mov [rdx + MDN_START], ecx
    mov ecx, [r8 + MDN_END]
    mov [rdx + MDN_END], ecx
    mov edi, ebx
    mov esi, eax
    call append_child
    mov eax, ebx
    pop r13
    pop r12
    pop rbx
    ret

; handle_delim: a run of '*', '_' or '~' (cmark scan_delims / handle_delim,
; cmark-gfm strikethrough match).
handle_delim:
    push rbx
    push r12
    push r13
    mov rbx, rcx                    ; start
    movzx r13d, byte [rsi + rcx]    ; delimiter byte
    mov rdx, [rbp + MS_BLEN]
.run:
    inc rcx
    cmp rcx, rdx
    jae .counted
    cmp [rsi + rcx], r13b
    je .run
.counted:
    mov r12, rcx                    ; end of run
    mov [rbp + MS_POS], rcx
    ; class of the character before the run
    mov edi, 10
    test rbx, rbx
    jz .before
    lea rdi, [rbx - 1]
.back:
    test rdi, rdi
    jz .decode_before
    movzx eax, byte [rsi + rdi]
    and eax, 0xC0
    cmp eax, 0x80
    jne .decode_before
    dec rdi
    jmp .back
.decode_before:
    mov rax, rbx
    sub rax, rdi
    add rdi, rsi
    mov rsi, rax
    call decode_cp
    mov edi, eax
.before:
    call cp_class
    mov [rbp + MS_S0], rax          ; before class
    mov edi, 10
    cmp r12, [rbp + MS_BLEN]
    jae .after
    mov rdi, [rbp + MS_BUF]
    add rdi, r12
    mov rsi, [rbp + MS_BLEN]
    sub rsi, r12
    call decode_cp
    mov edi, eax
.after:
    call cp_class
    mov rcx, [rbp + MS_S0]          ; before
    ; left = after not space && (after not punct || before space || before punct)
    xor r8d, r8d
    cmp eax, 2
    je .left_done
    test eax, eax
    jz .left_yes
    test ecx, ecx
    jz .left_done
.left_yes:
    mov r8d, 1
.left_done:
    ; right = before not space && (before not punct || after space || after punct)
    xor r9d, r9d
    cmp ecx, 2
    je .right_done
    test ecx, ecx
    jz .right_yes
    test eax, eax
    jz .right_done
.right_yes:
    mov r9d, 1
.right_done:
    mov r10d, r8d                   ; can_open
    mov r11d, r9d                   ; can_close
    cmp r13d, '_'
    jne .flags
    ; '_': open needs !right || before punct; close needs !left || after punct
    test r9d, r9d
    jz .us_close
    cmp ecx, 1
    je .us_close
    xor r10d, r10d
.us_close:
    test r8d, r8d
    jz .flags
    cmp eax, 1
    je .flags
    xor r11d, r11d
.flags:
    push r10
    push r11
    mov rdi, rbx
    mov rsi, r12
    call emit_text
    pop r11
    pop r10
    mov ecx, r10d
    or ecx, r11d
    jz .ret
    cmp r13d, '~'
    jne .push
    mov rcx, r12
    sub rcx, rbx
    cmp rcx, 2
    ja .ret
.push:
    NPTR rdx, rax
    mov [rdx + MDN_AUX], r13b
    xor ecx, ecx
    test r10d, r10d
    jz .no_open
    or ecx, F_CAN_OPEN
.no_open:
    test r11d, r11d
    jz .no_close
    or ecx, F_CAN_CLOSE
.no_close:
    push rax
    push rdx
    push rcx
    mov rax, r12
    sub rax, rbx
    xor edx, edx
    mov ecx, 3
    div rcx
    pop rcx
    shl edx, 8
    or ecx, edx
    pop rdx
    pop rax
    or [rdx + MDN_FLAGS], cx
    mov ecx, [rbp + MS_DELIM]
    mov [rdx + MDN_C], ecx
    mov dword [rdx + MDN_D], MD_NONE
    cmp ecx, MD_NONE
    je .head
    NPTR r8, rcx
    mov [r8 + MDN_D], eax
.head:
    mov [rbp + MS_DELIM], rax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; decode_cp(rdi=bytes, rsi=available) -> eax code point; invalid UTF-8 and
; an empty span read as LF (cmark: treated as whitespace).
decode_cp:
    test rsi, rsi
    jz .lf
    call utf8_decode
    cmp rax, -1
    je .lf
    ret
.lf:
    mov eax, 10
    ret

; cp_class(edi=code point) -> eax 0 other, 1 punctuation, 2 whitespace.
cp_class:
    cmp edi, 128
    jae uclass
    lea rcx, [ascii_class]
    movzx eax, byte [rcx + rdi]
    test eax, 2
    jnz .punct
    cmp edi, 11                     ; VT is not Unicode whitespace
    je .other
    test eax, 1
    jnz .space
.other:
    xor eax, eax
    ret
.punct:
    mov eax, 1
    ret
.space:
    mov eax, 2
    ret

; handle_open_bracket: '[' text node pushed on the bracket list.
handle_open_bracket:
    push rbx
    mov rbx, rcx
    mov rdi, rcx
    lea rsi, [rcx + 1]
    mov [rbp + MS_POS], rsi
    call emit_text
    mov edi, eax
    xor esi, esi
    lea rdx, [rbx + 1]
    call push_bracket
    pop rbx
    ret

; handle_bang: "![" image opener or literal '!'.
handle_bang:
    push rbx
    mov rbx, rcx
    lea rax, [rcx + 1]
    cmp rax, [rbp + MS_BLEN]
    jae .literal
    cmp byte [rsi + rax], '['
    jne .literal
    lea rsi, [rbx + 2]
    mov [rbp + MS_POS], rsi
    mov rdi, rbx
    call emit_text
    mov edi, eax
    mov esi, 1
    lea rdx, [rbx + 2]
    call push_bracket
    pop rbx
    ret
.literal:
    lea rsi, [rbx + 1]
    mov [rbp + MS_POS], rsi
    mov rdi, rbx
    call emit_text
    pop rbx
    ret

; push_bracket(edi=text node, esi=1 image, rdx=subject offset after it)
push_bracket:
    mov eax, [rbp + MS_BRK]
    cmp eax, MD_NONE
    je .first
    NPTR r8, rax
    or word [r8 + MDN_FLAGS], F_AFTER
.first:
    NPTR r8, rdi
    mov [r8 + MDN_C], eax
    mov [r8 + MDN_D], edx
    mov [rbp + MS_BRK], rdi
    test esi, esi
    jz .link
    or word [r8 + MDN_FLAGS], F_IMAGE
    ret
.link:
    mov qword [rbp + MS_NOLINK], 0
    ret

; pop_bracket
pop_bracket:
    mov eax, [rbp + MS_BRK]
    NPTR r8, rax
    mov eax, [r8 + MDN_C]
    mov [rbp + MS_BRK], rax
    ret

; handle_close_bracket: link, image or literal ']' (cmark
; handle_close_bracket).  MS_S0..S5 hold label and destination ranges.
handle_close_bracket:
    push rbx
    push r12
    push r13
    lea rbx, [rcx + 1]              ; initial_pos
    mov r12d, [rbp + MS_BRK]        ; opener
    cmp r12d, MD_NONE
    je .literal
    NPTR rax, r12
    test word [rax + MDN_FLAGS], F_IMAGE
    jnz .try
    cmp qword [rbp + MS_NOLINK], 0
    je .try
    call pop_bracket
    jmp .literal
.try:
    mov rsi, [rbp + MS_BUF]
    cmp rbx, [rbp + MS_BLEN]
    jae .reference
    cmp byte [rsi + rbx], '('
    jne .reference
    lea rdi, [rbx + 1]
    call scan_spacechars
    lea r13, [rbx + 1 + rax]
    mov rdi, r13
    call scan_url
    cmp rax, -1
    je .reference
    add r13, rax                    ; endurl
    mov rdi, r13
    call scan_spacechars
    lea rdi, [r13 + rax]            ; starttitle
    mov [rbp + MS_S4], rdi
    mov [rbp + MS_S5], rdi          ; endtitle
    cmp rdi, r13
    je .after_title
    call scan_title
    add [rbp + MS_S5], rax
.after_title:
    mov rdi, [rbp + MS_S5]
    call scan_spacechars
    add rax, [rbp + MS_S5]          ; endall
    cmp rax, [rbp + MS_BLEN]
    jae .reference
    mov rsi, [rbp + MS_BUF]
    cmp byte [rsi + rax], ')'
    jne .reference
    lea r13, [rax + 1]              ; new position
    mov rdi, [rbp + MS_S2]
    mov rsi, [rbp + MS_S3]
    call trim_range
    mov edx, 1
    call clean_range
    mov [rbp + MS_S0], rax          ; destination
    mov [rbp + MS_S1], rdx
    mov [rbp + MS_S2], rcx          ; flags
    mov qword [rbp + MS_S3], 0      ; no title
    mov rdi, [rbp + MS_S4]
    mov rsi, [rbp + MS_S5]
    mov qword [rbp + MS_S4], 0
    cmp rsi, rdi
    jbe .match
    inc rdi
    dec rsi
    mov edx, 1
    call clean_range
    shl ecx, 1
    or ecx, MDF_TITLE
    or [rbp + MS_S2], rcx
    mov [rbp + MS_S3], rax
    mov [rbp + MS_S4], rdx
    jmp .match
.reference:
    mov [rbp + MS_POS], rbx
    call link_label
    test eax, eax
    jz .no_label
    mov r13, [rbp + MS_POS]
    mov rax, [rbp + MS_S0]
    cmp rax, [rbp + MS_S1]
    jne .lookup
    jmp .shortcut
.no_label:
    mov r13, rbx
.shortcut:
    NPTR rax, r12
    test word [rax + MDN_FLAGS], F_AFTER
    jnz .label_check
    mov ecx, [rax + MDN_D]
    mov [rbp + MS_S0], rcx
    lea rcx, [rbx - 1]
    mov [rbp + MS_S1], rcx
    jmp .lookup
.label_check:                       ; no usable label: no match
    jmp .no_match
.lookup:
    mov rdi, [rbp + MS_S0]
    mov rsi, [rbp + MS_S1]
    call def_lookup
    test rax, rax
    jz .no_match
    mov ecx, [rax + DEF_DOFF]
    mov [rbp + MS_S0], rcx
    mov ecx, [rax + DEF_DLEN]
    mov [rbp + MS_S1], rcx
    mov ecx, [rax + DEF_FLAGS]
    mov [rbp + MS_S2], rcx
    mov ecx, [rax + DEF_TOFF]
    mov [rbp + MS_S3], rcx
    mov ecx, [rax + DEF_TLEN]
    mov [rbp + MS_S4], rcx
.match:
    NPTR rax, r12
    mov edi, MD_LINK
    test word [rax + MDN_FLAGS], F_IMAGE
    jz .kind
    mov edi, MD_IMAGE
.kind:
    mov rsi, rbx
    mov rdx, r13
    call new_inline
    mov ecx, [rbp + MS_S0]
    mov [rdx + MDN_A], ecx
    mov ecx, [rbp + MS_S1]
    mov [rdx + MDN_B], ecx
    mov ecx, [rbp + MS_S3]
    mov [rdx + MDN_C], ecx
    mov ecx, [rbp + MS_S4]
    mov [rdx + MDN_D], ecx
    mov rcx, [rbp + MS_S2]
    or [rdx + MDN_FLAGS], cx
    NPTR r8, r12
    mov ecx, [r8 + MDN_START]
    mov [rdx + MDN_START], ecx
    mov [rbp + MS_POS], r13
    mov ebx, eax                    ; link node
    mov edi, eax
    call unlink                     ; new_inline appended it; move it
    mov edi, r12d
    mov esi, ebx
    call insert_before
    ; everything after the opener becomes the link text
    NPTR r8, r12
    mov ecx, [r8 + MDN_NEXT]
    cmp ecx, MD_NONE
    je .moved
    NPTR r9, rbx
    mov [r9 + MDN_FIRST], ecx
    mov eax, [rbp + MS_LEAF]
    NPTR r10, rax
    mov eax, [r10 + MDN_LAST]
    mov [r9 + MDN_LAST], eax
    mov [r10 + MDN_LAST], r12d
    mov dword [r8 + MDN_NEXT], MD_NONE
    NPTR r11, rcx
    mov dword [r11 + MDN_PREV], MD_NONE
.reparent:
    cmp ecx, MD_NONE
    je .moved
    NPTR r11, rcx
    mov [r11 + MDN_PARENT], ebx
    mov ecx, [r11 + MDN_NEXT]
    jmp .reparent
.moved:
    NPTR r8, r12
    movzx r13d, word [r8 + MDN_FLAGS]
    and r13d, F_IMAGE
    mov edi, r12d
    call free_node
    lea edi, [r12 + 1]
    call process_emphasis
    NPTR r8, r12
    mov eax, [r8 + MDN_C]
    mov [rbp + MS_BRK], rax
    test r13d, r13d
    jnz .ret
    mov qword [rbp + MS_NOLINK], 1
    jmp .ret
.no_match:
    call pop_bracket
.literal:
    mov [rbp + MS_POS], rbx
    lea rdi, [rbx - 1]
    mov rsi, rbx
    call emit_text
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; handle_text: a run of ordinary bytes, with GFM www./scheme:// literal
; autolinks recognized outside brackets.
handle_text:
    push rbx
    push r12
    push r13
    mov rbx, rcx                    ; run start
    mov r12, rcx
    lea r13, [ascii_class]
.loop:
    mov rsi, [rbp + MS_BUF]
    cmp r12, [rbp + MS_BLEN]
    jae .end
    movzx eax, byte [rsi + r12]
    cmp eax, 128
    jae .next
    cmp r12, rbx
    je .gfm
    test byte [r13 + rax], 16
    jnz .end
.gfm:
    cmp eax, 'w'
    je .www
    cmp eax, ':'
    je .url
.next:
    inc r12
    jmp .loop
.www:
    cmp dword [rbp + MS_BRK], MD_NONE
    jne .next
    test r12, r12
    jz .www_try
    movzx ecx, byte [rsi + r12 - 1]
    cmp ecx, '*'
    je .www_try
    cmp ecx, '_'
    je .www_try
    cmp ecx, '~'
    je .www_try
    cmp ecx, '('
    je .www_try
    cmp ecx, 128
    jae .next
    test byte [r13 + rcx], 1
    jz .next
.www_try:
    mov rdi, r12
    call www_match
    test rax, rax
    jz .next
    lea r8, [r12 + rax]
    mov ecx, MDF_EXTENDED or MDF_WWW
    mov r9, r12
    jmp .link
.url:
    cmp dword [rbp + MS_BRK], MD_NONE
    jne .next
    mov rdi, r12
    mov rsi, rbx
    call url_match
    test rax, rax
    jz .next
    mov r9, r12
    sub r9, rdx                     ; link start
    lea r8, [r9 + rax]
    mov ecx, MDF_EXTENDED
.link:
    push r8
    push r9
    push rcx
    mov rdi, rbx
    mov rsi, r9
    call emit_text
    pop rcx
    pop r9
    pop r8
    mov [rbp + MS_POS], r8
    mov rdi, r9
    mov rsi, r8
    mov rdx, r8
    mov r8d, 1
    call make_autolink
    jmp .ret
.end:
    mov [rbp + MS_POS], r12
    mov rsi, [rbp + MS_BUF]
    cmp r12, [rbp + MS_BLEN]
    jae .emit
    cmp byte [rsi + r12], 10
    jne .emit
.rtrim:
    cmp r12, rbx
    jbe .emit
    movzx eax, byte [rsi + r12 - 1]
    cmp eax, 128
    jae .emit
    test byte [r13 + rax], 1
    jz .emit
    dec r12
    jmp .rtrim
.emit:
    mov rdi, rbx
    mov rsi, r12
    call emit_text
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; host_char(rdi=subject offset) -> eax 1 if the UTF-8 character there is
; neither whitespace nor punctuation (cmark-gfm is_valid_hostchar).
host_char:
    mov rsi, [rbp + MS_BLEN]
    sub rsi, rdi
    jbe .no
    add rdi, [rbp + MS_BUF]
    call utf8_decode
    cmp rax, -1
    je .no
    mov edi, eax
    call cp_class
    test eax, eax
    setz al
    movzx eax, al
    ret
.no:
    xor eax, eax
    ret

; check_domain(rdi=subject offset of the data, rsi=size, edx=allow short)
; -> rax domain length or 0 (cmark-gfm check_domain).
check_domain:
    push rbx
    push r12
    push r13
    push rdi
    push rdx
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  ; periods
    xor r8d, r8d                    ; underscores in the last segment
    xor r9d, r9d                    ; ... in the one before
    mov ecx, 1                      ; i
.loop:
    lea rax, [r12 - 1]
    cmp rcx, rax
    jge .done
    mov rsi, [rbp + MS_BUF]
    add rsi, rbx
    movzx eax, byte [rsi + rcx]
    cmp eax, '\'
    jne .char
    lea rdx, [r12 - 2]
    cmp rcx, rdx
    jge .char
    inc rcx
    movzx eax, byte [rsi + rcx]
.char:
    cmp eax, '_'
    jne .dot
    inc r8d
    jmp .next
.dot:
    cmp eax, '.'
    jne .host
    mov r9d, r8d
    xor r8d, r8d
    inc r13d
    jmp .next
.host:
    cmp eax, '-'
    je .next
    push rcx
    push r8
    push r9
    lea rdi, [rbx + rcx]
    call host_char
    pop r9
    pop r8
    pop rcx
    test eax, eax
    jz .done
.next:
    inc rcx
    jmp .loop
.done:
    pop rdx
    pop rdi
    mov eax, r8d
    or eax, r9d
    jz .ok
    cmp r13d, 10
    jbe .zero
.ok:
    mov rax, rcx
    test edx, edx
    jnz .ret
    test r13d, r13d
    jnz .ret
.zero:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; autolink_delim(rdi=data, rsi=link end) -> rax link end after trailing
; punctuation rules (cmark-gfm autolink_delim).
autolink_delim:
    mov r8, rdi
    xor r9d, r9d                    ; '(' count
    xor r10d, r10d                  ; ')' count
    xor ecx, ecx
.count:
    cmp rcx, rsi
    jae .trim
    movzx eax, byte [r8 + rcx]
    cmp eax, '<'
    jne .c_open
    mov rsi, rcx
    jmp .trim
.c_open:
    cmp eax, '('
    jne .c_close
    inc r9
.c_close:
    cmp eax, ')'
    jne .c_next
    inc r10
.c_next:
    inc rcx
    jmp .count
.trim:
    test rsi, rsi
    jz .ret
    movzx eax, byte [r8 + rsi - 1]
    cmp eax, ')'
    je .paren
    cmp eax, ';'
    je .semi
    lea rcx, [autolink_trail]
.t:
    movzx edx, byte [rcx]
    test edx, edx
    jz .ret
    cmp eax, edx
    je .drop
    inc rcx
    jmp .t
.drop:
    dec rsi
    jmp .trim
.paren:
    cmp r10, r9
    jbe .ret
    dec r10
    dec rsi
    jmp .trim
.semi:
    lea rcx, [rsi - 2]              ; new_end (signed)
.s_alpha:
    test rcx, rcx
    jle .s_check
    movzx eax, byte [r8 + rcx]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .s_check
    dec rcx
    jmp .s_alpha
.s_check:
    lea rdx, [rsi - 2]
    cmp rcx, rdx
    jge .drop
    cmp byte [r8 + rcx], '&'
    jne .drop
    mov rsi, rcx
    jmp .trim
.ret:
    mov rax, rsi
    ret

; www_match(rdi=subject offset of 'w') -> rax link length or 0.
www_match:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbp + MS_BLEN]
    sub r12, rdi                    ; size
    xor eax, eax
    cmp r12, 4
    jb .ret
    mov rsi, [rbp + MS_BUF]
    cmp dword [rsi + rbx], 'www.'
    jne .ret
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call check_domain
    test rax, rax
    jz .ret
    mov rdi, rbx
    mov rsi, r12
    call link_tail
    mov rsi, rax
    mov rdi, [rbp + MS_BUF]
    add rdi, rbx
    call autolink_delim
.ret:
    pop r12
    pop rbx
    ret

; link_tail(rdi=data, rsi=size, rax=link end) -> rax end extended over
; bytes that are neither cmark whitespace nor '<'.
link_tail:
    mov r8, [rbp + MS_BUF]
    add r8, rdi
    lea r9, [ascii_class]
.loop:
    cmp rax, rsi
    jae .ret
    movzx ecx, byte [r8 + rax]
    cmp ecx, '<'
    je .ret
    cmp ecx, 128
    jae .next
    test byte [r9 + rcx], 1
    jnz .ret
.next:
    inc rax
    jmp .loop
.ret:
    ret

; url_match(rdi=subject offset of ':', rsi=run start) -> rax link length
; from the scheme (0 none), rdx scheme length (cmark-gfm url_match: the
; letters before ':' must be exactly http, https or ftp).
url_match:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbp + MS_BLEN]
    sub r12, rdi                    ; size
    xor eax, eax
    cmp r12, 4
    jb .ret
    mov r8, [rbp + MS_BUF]
    cmp word [r8 + rbx + 1], '//'
    jne .ret
    xor r13d, r13d                  ; rewind
.rewind:
    mov rcx, rbx
    sub rcx, r13
    cmp rcx, rsi
    jbe .scheme
    movzx edi, byte [r8 + rcx - 1]
    call is_alpha
    test eax, eax
    jz .scheme
    inc r13
    mov r8, [rbp + MS_BUF]
    jmp .rewind
.scheme:
    xor eax, eax
    lea rcx, [r13 + 3]              ; scheme + "://"
    lea rdx, [r12 + r13]            ; size from the scheme
    cmp rdx, rcx
    jbe .ret
    mov rdi, rbx
    sub rdi, r13
    call scheme_ok
    test eax, eax
    jz .ret
    lea rdi, [rbx + 3]
    lea rsi, [r12 - 3]
    mov edx, 1
    call check_domain
    test rax, rax
    jz .ret
    add rax, 3
    mov rdi, rbx
    mov rsi, r12
    call link_tail
    mov rsi, rax
    mov rdi, [rbp + MS_BUF]
    add rdi, rbx
    call autolink_delim
    test rax, rax
    jz .ret
    add rax, r13
    mov rdx, r13
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; scheme_ok(rdi=subject offset of the scheme letters) -> eax 1 if they are
; http, https or ftp (ASCII case-insensitive) followed by "://" and a host
; character.
scheme_ok:
    push rbx
    mov rbx, rdi
    lea rsi, [scheme_names]
.entry:
    movzx ecx, byte [rsi]
    test ecx, ecx
    jz .no
    mov r8, [rbp + MS_BUF]
    xor edx, edx
.cmp:
    cmp edx, ecx
    jae .matched
    lea r9, [rbx + rdx]
    cmp r9, [rbp + MS_BLEN]
    jae .skip
    movzx eax, byte [r8 + r9]
    or eax, 0x20
    cmp al, [rsi + rdx + 1]
    jne .skip
    inc edx
    jmp .cmp
.matched:
    lea r9, [r8 + rbx]
    cmp byte [r9 + rcx], ':'
    jne .skip
    push rsi
    push rcx
    lea rdi, [rbx + rcx + 3]
    call host_char
    pop rcx
    pop rsi
    test eax, eax
    jnz .yes
.skip:
    lea rsi, [rsi + rcx + 1]
    jmp .entry
.yes:
    mov eax, 1
    pop rbx
    ret
.no:
    xor eax, eax
    pop rbx
    ret

; ---------------------------------------------------- process emphasis ----

; remove_delim(edi=delimiter node): unlink from the delimiter list.
remove_delim:
    NPTR r8, rdi
    mov eax, [r8 + MDN_C]           ; previous
    mov ecx, [r8 + MDN_D]           ; next
    cmp ecx, MD_NONE
    jne .mid
    mov [rbp + MS_DELIM], rax
    jmp .prev
.mid:
    NPTR r9, rcx
    mov [r9 + MDN_C], eax
.prev:
    cmp eax, MD_NONE
    je .done
    NPTR r9, rax
    mov [r9 + MDN_D], ecx
.done:
    and word [r8 + MDN_FLAGS], not (F_CAN_OPEN or F_CAN_CLOSE)
    ret

; process_emphasis(edi=bottom node index): pair delimiters at or above
; bottom (spec 6.2 "process emphasis"; openers_bottom indexed by delimiter,
; closer can_open and closer length mod 3).
process_emphasis:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov r12d, edi
    lea rdi, [rbp + MS_OB]
    mov eax, r12d
    mov ecx, 18
    rep stosd
    mov ebx, MD_NONE
    mov eax, [rbp + MS_DELIM]
.first:
    cmp eax, MD_NONE
    je .scan
    cmp eax, r12d
    jb .scan
    mov ebx, eax
    NPTR rcx, rax
    mov eax, [rcx + MDN_C]
    jmp .first
.scan:
    cmp ebx, MD_NONE
    je .cleanup
    NPTR r13, rbx
    movzx ecx, word [r13 + MDN_FLAGS]
    test ecx, F_CAN_CLOSE
    jz .advance
    movzx eax, byte [r13 + MDN_AUX]
    xor edx, edx
    cmp eax, '_'
    je .base
    mov edx, 6
    cmp eax, '*'
    je .base
    mov edx, 12
.base:
    test ecx, F_CAN_OPEN
    jz .no_open
    add edx, 3
.no_open:
    mov r8d, ecx
    shr r8d, 8
    and r8d, 3                      ; closer length mod 3
    add edx, r8d
    mov [rsp], rdx                  ; openers_bottom index
    mov r9d, [r13 + MDN_C]          ; opener candidate
.search:
    cmp r9d, MD_NONE
    je .not_found
    mov rdx, [rsp]
    cmp r9d, [rbp + MS_OB + rdx * 4]
    jb .not_found
    NPTR r10, r9
    movzx r11d, word [r10 + MDN_FLAGS]
    test r11d, F_CAN_OPEN
    jz .s_next
    cmp [r10 + MDN_AUX], al
    jne .s_next
    test ecx, F_CAN_OPEN
    jnz .rule3
    test r11d, F_CAN_CLOSE
    jz .found
.rule3:
    test r8d, r8d
    jz .found
    mov edx, r11d
    shr edx, 8
    and edx, 3
    add edx, r8d
    cmp edx, 3
    jne .found
.s_next:
    mov r9d, [r10 + MDN_C]
    jmp .search
.found:
    mov edi, r9d
    mov esi, ebx
    cmp eax, '~'
    je .strike
    call insert_emph
    mov ebx, eax
    jmp .scan
.strike:
    call insert_strike
    mov ebx, eax
    jmp .scan
.not_found:
    mov rdx, [rsp]
    mov [rbp + MS_OB + rdx * 4], ebx
    mov eax, [r13 + MDN_D]
    mov [rsp + 8], rax
    test word [r13 + MDN_FLAGS], F_CAN_OPEN
    jnz .nf_next
    mov edi, ebx
    call remove_delim
.nf_next:
    mov rbx, [rsp + 8]
    jmp .scan
.advance:
    mov ebx, [r13 + MDN_D]
    jmp .scan
.cleanup:
    mov edi, [rbp + MS_DELIM]
    cmp edi, MD_NONE
    je .ret
    cmp edi, r12d
    jb .ret
    call remove_delim
    jmp .cleanup
.ret:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; adopt_between(edi=container, esi=first, edx=stop): make the siblings from
; first up to (not including) stop the children of container.
adopt_between:
    cmp esi, edx
    je .ret
    NPTR r8, rdi
    mov [r8 + MDN_FIRST], esi
    NPTR r9, rsi
    mov dword [r9 + MDN_PREV], MD_NONE
.loop:
    NPTR r9, rsi
    mov [r9 + MDN_PARENT], edi
    mov ecx, [r9 + MDN_NEXT]
    cmp ecx, edx
    je .last
    mov esi, ecx
    jmp .loop
.last:
    mov [r8 + MDN_LAST], esi
    mov dword [r9 + MDN_NEXT], MD_NONE
.ret:
    ret

; insert_emph(edi=opener, esi=closer) -> eax next closer (cmark S_insert_emph)
insert_emph:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    NPTR r8, rbx
    NPTR r9, r12
    mov eax, 1
    cmp dword [r8 + MDN_B], 2
    jb .use
    cmp dword [r9 + MDN_B], 2
    jb .use
    mov eax, 2
.use:
    sub [r8 + MDN_B], eax
    sub [r8 + MDN_END], eax
    sub [r9 + MDN_B], eax
    add [r9 + MDN_A], eax
    add [r9 + MDN_START], eax
    push rax
    mov edi, [r9 + MDN_C]
.between:
    cmp edi, MD_NONE
    je .made
    cmp edi, ebx
    je .made
    NPTR r8, rdi
    mov eax, [r8 + MDN_C]
    push rax
    call remove_delim
    pop rdi
    jmp .between
.made:
    pop rax
    mov edi, MD_EMPH
    cmp eax, 1
    je .kind
    mov edi, MD_STRONG
.kind:
    call node_new
    mov r13d, eax
    NPTR r8, rbx
    NPTR r9, r12
    mov ecx, [r8 + MDN_A]
    add ecx, [r8 + MDN_B]
    mov [rdx + MDN_START], ecx
    mov ecx, [r9 + MDN_A]
    mov [rdx + MDN_END], ecx
    mov edi, r13d
    mov esi, [r8 + MDN_NEXT]
    mov edx, r12d
    call adopt_between
    NPTR r8, rbx
    NPTR r9, r12
    NPTR r10, r13
    mov [r8 + MDN_NEXT], r13d
    mov [r9 + MDN_PREV], r13d
    mov [r10 + MDN_PREV], ebx
    mov [r10 + MDN_NEXT], r12d
    mov eax, [r8 + MDN_PARENT]
    mov [r10 + MDN_PARENT], eax
    cmp dword [r8 + MDN_B], 0
    jne .closer
    mov edi, ebx
    call remove_delim
    mov edi, ebx
    call free_node
.closer:
    NPTR r9, r12
    mov eax, r12d
    cmp dword [r9 + MDN_B], 0
    jne .ret
    mov r13d, [r9 + MDN_D]
    mov edi, r12d
    call remove_delim
    mov edi, r12d
    call free_node
    mov eax, r13d
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; insert_strike(edi=opener, esi=closer) -> eax next closer (cmark-gfm
; strikethrough insert: equal runs make the opener a strikethrough node).
insert_strike:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    NPTR r8, rbx
    NPTR r9, r12
    mov r13d, [r9 + MDN_D]
    mov eax, [r8 + MDN_B]
    cmp eax, [r9 + MDN_B]
    jne .delims
    mov edi, r12d
.drop:                              ; delimiters from the closer down
    cmp edi, MD_NONE
    je .convert
    cmp edi, ebx
    je .convert
    NPTR r8, rdi
    mov eax, [r8 + MDN_C]
    push rax
    call remove_delim
    pop rdi
    jmp .drop
.convert:
    mov edi, ebx
    call remove_delim
    NPTR r8, rbx
    NPTR r9, r12
    mov byte [r8 + MDN_KIND], MD_STRIKE
    mov byte [r8 + MDN_AUX], 0
    mov word [r8 + MDN_FLAGS], 0
    mov qword [r8 + MDN_A], 0
    mov qword [r8 + MDN_C], 0
    mov eax, [r9 + MDN_END]
    mov [r8 + MDN_END], eax
    mov edi, ebx
    mov esi, [r8 + MDN_NEXT]
    mov edx, r12d
    call adopt_between
    NPTR r8, rbx
    NPTR r9, r12
    mov [r8 + MDN_NEXT], r12d
    mov [r9 + MDN_PREV], ebx
    mov edi, r12d
    call free_node
    jmp .ret
.delims:
    mov edi, r12d
.d_loop:
    cmp edi, MD_NONE
    je .d_open
    cmp edi, ebx
    je .d_open
    NPTR r8, rdi
    mov eax, [r8 + MDN_C]
    push rax
    call remove_delim
    pop rdi
    jmp .d_loop
.d_open:
    mov edi, ebx
    call remove_delim
.ret:
    mov eax, r13d
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- post-processing ----

; postprocess(edi=leaf): merge adjacent text nodes whose source bytes are
; adjacent, then find GFM email literals in each run of sibling text nodes
; outside links.
postprocess:
    push rbx
    push r12
    push r13
    push rdi                        ; [rsp] leaf
    xor r13d, r13d                  ; link depth
    NPTR rax, rdi
    mov ebx, [rax + MDN_FIRST]
    cmp ebx, MD_NONE
    je .ret
.visit:
    NPTR rax, rbx
    movzx ecx, byte [rax + MDN_KIND]
    cmp ecx, MD_TEXT
    je .text
    cmp ecx, MD_EMPH
    jb .up
    cmp ecx, MD_IMAGE
    ja .up
    cmp dword [rax + MDN_FIRST], MD_NONE
    je .up
    cmp ecx, MD_LINK
    jne .down
    inc r13d
.down:
    mov ebx, [rax + MDN_FIRST]
    jmp .visit
.text:
    mov r12d, ebx                   ; run cursor
.run:
    NPTR rax, r12
    test word [rax + MDN_FLAGS], MDF_A_SIDE
    jnz .run_next
.merge:
    mov ecx, [rax + MDN_NEXT]
    cmp ecx, MD_NONE
    je .run_next
    NPTR rdx, rcx
    cmp byte [rdx + MDN_KIND], MD_TEXT
    jne .run_next
    test word [rdx + MDN_FLAGS], MDF_A_SIDE
    jnz .run_next
    mov r8d, [rax + MDN_A]
    add r8d, [rax + MDN_B]
    cmp r8d, [rdx + MDN_A]
    jne .run_next
    mov r8d, [rdx + MDN_B]
    add [rax + MDN_B], r8d
    mov r8d, [rdx + MDN_END]
    mov [rax + MDN_END], r8d
    mov edi, ecx
    call free_node
    NPTR rax, r12
    jmp .merge
.run_next:
    mov ecx, [rax + MDN_NEXT]
    cmp ecx, MD_NONE
    je .run_end
    NPTR rdx, rcx
    cmp byte [rdx + MDN_KIND], MD_TEXT
    jne .run_end
    mov r12d, ecx
    jmp .run
.run_end:
    test r13d, r13d
    jnz .skip_run
    mov edi, ebx
    call email_run
    mov ebx, eax
    jmp .up
.skip_run:
    mov ebx, r12d
.up:
    NPTR rax, rbx
    mov ecx, [rax + MDN_NEXT]
    cmp ecx, MD_NONE
    je .climb
    mov ebx, ecx
    jmp .visit
.climb:
    mov ebx, [rax + MDN_PARENT]
    cmp ebx, [rsp]
    je .ret
    NPTR rax, rbx
    cmp byte [rax + MDN_KIND], MD_LINK
    jne .up
    dec r13d
    jmp .up
.ret:
    pop rdi
    pop r13
    pop r12
    pop rbx
    ret

; email_run(edi=first text node of a sibling run) -> eax last sibling of the
; run afterwards.  The run's text is joined in a top temporary and scanned
; for GFM extended email autolinks exactly as cmark-gfm postprocess_text does
; (local part [A-Za-z0-9.+_-], optional mailto:/xmpp: prefix, domain of
; alphanumerics, '-', '_' with at least one '.' followed by an alphanumeric,
; last character a letter or '.', then autolink_delim); each match is
; wrapped, right to left, in an MD_AUTOLINK whose children are the (split)
; text nodes it covers.  Matches without a mailto:/xmpp: prefix get
; MDF_MAILTO.
ER_TABLE        = 0                 ; frame: (u32 node, u32 offset) per node
ER_TEXT         = 8                 ; joined text
ER_MATCH        = 16                ; (u32 start, u32 end) per match
ER_COUNT        = 24                ; nodes in the run
ER_AFTER        = 32                ; first sibling after the run
ER_PARENT       = 40
ER_TOP          = 48                ; MS_TOP to restore
ER_AM           = 56                ; auto_mailto
ER_XM           = 64                ; is_xmpp
ER_RW           = 72                ; rewind
ER_LIM          = 80                ; link_end limit
ER_FRAME        = 88
email_run:
    push rbx
    push r12
    push r13
    sub rsp, ER_FRAME
    mov ebx, edi
    NPTR rax, rbx
    mov eax, [rax + MDN_PARENT]
    mov [rsp + ER_PARENT], rax
    ; size the run and look for '@'
    xor r12d, r12d                  ; nodes
    xor r13d, r13d                  ; bytes
    xor r9d, r9d                    ; '@' seen
    mov ecx, ebx
.size:
    NPTR r8, rcx
    mov rsi, r15
    test word [r8 + MDN_FLAGS], MDF_A_SIDE
    jz .size_src
    mov rsi, [rbp + MD_SIDE]
.size_src:
    mov eax, [r8 + MDN_A]
    add rsi, rax
    mov edx, [r8 + MDN_B]
    add r13, rdx
    inc r12
    xor eax, eax
.at:
    cmp eax, edx
    jae .size_next
    cmp byte [rsi + rax], '@'
    je .at_yes
    inc eax
    jmp .at
.at_yes:
    mov r9d, 1
.size_next:
    mov ecx, [r8 + MDN_NEXT]
    cmp ecx, MD_NONE
    je .sized
    NPTR rdx, rcx
    cmp byte [rdx + MDN_KIND], MD_TEXT
    je .size
.sized:
    mov [rsp + ER_AFTER], rcx
    mov [rsp + ER_COUNT], r12
    test r9d, r9d
    jz .done
    mov rax, [rbp + MS_TOP]
    mov [rsp + ER_TOP], rax
    lea rdi, [r12 * 8 + 8]
    call top_alloc
    mov [rsp + ER_TABLE], rax
    lea rdi, [r13 + 8]
    call top_alloc
    mov [rsp + ER_TEXT], rax
    mov rdi, r13
    shr rdi, 2
    lea rdi, [rdi * 8 + 16]
    call top_alloc
    mov [rsp + ER_MATCH], rax
    ; join
    mov r10, [rsp + ER_TABLE]
    mov rdi, [rsp + ER_TEXT]
    xor edx, edx                    ; offset
    mov ecx, ebx
.join:
    cmp rcx, [rsp + ER_AFTER]
    je .joined
    mov [r10], ecx
    mov [r10 + 4], edx
    add r10, 8
    NPTR r8, rcx
    mov rsi, r15
    test word [r8 + MDN_FLAGS], MDF_A_SIDE
    jz .join_src
    mov rsi, [rbp + MD_SIDE]
.join_src:
    mov eax, [r8 + MDN_A]
    add rsi, rax
    mov eax, [r8 + MDN_B]
    add edx, eax
    mov r9d, [r8 + MDN_NEXT]
    mov ecx, eax
    rep movsb
    mov ecx, r9d
    jmp .join
.joined:
    mov dword [r10], MD_NONE
    mov [r10 + 4], edx
    ; cmark-gfm postprocess_text over the joined run: r8 start, r9 offset,
    ; r10 remaining, r11 max_rewind, rbx scan base, edi periods.
    mov rsi, [rsp + ER_TEXT]
    mov r10d, edx
    xor r8d, r8d
    xor r9d, r9d
    mov r12, [rsp + ER_MATCH]
    xor r13d, r13d
.outer:
    cmp r9, r10
    jae .apply
    mov qword [rsp + ER_AM], 1      ; auto_mailto
    mov qword [rsp + ER_XM], 0      ; is_xmpp
    xor edi, edi
    lea rbx, [rsi + r8]
    add rbx, r9
    mov rcx, r10
    sub rcx, r9
    xor eax, eax
.memchr:
    cmp rax, rcx
    jae .apply
    cmp byte [rbx + rax], '@'
    je .at_found
    inc rax
    jmp .memchr
.at_found:
    mov r11, rax
.found_at:
    xor edx, edx                    ; rewind
.rw:
    cmp rdx, r11
    jae .rw_done
    lea rax, [rbx + r11]
    sub rax, rdx
    movzx eax, byte [rax - 1]
    cmp eax, ':'
    je .rw_colon
    cmp eax, '.'
    je .rw_next
    cmp eax, '+'
    je .rw_next
    cmp eax, '-'
    je .rw_next
    cmp eax, '_'
    je .rw_next
    cmp eax, 128
    jae .rw_done
    lea rcx, [ascii_class]
    test byte [rcx + rax], 4
    jz .rw_done
.rw_next:
    inc rdx
    jmp .rw
.rw_colon:
    lea rax, [proto_mailto]
    mov ecx, 7
    call .proto
    jnz .rw_xmpp
    mov qword [rsp + ER_AM], 0
    jmp .rw_next
.rw_xmpp:
    lea rax, [proto_xmpp]
    mov ecx, 5
    call .proto
    jnz .rw_done
    mov qword [rsp + ER_AM], 0
    mov qword [rsp + ER_XM], 1
    jmp .rw_next
.rw_done:
    test rdx, rdx
    jnz .local
    lea r9, [r9 + r11 + 1]
    jmp .outer
.local:
    mov [rsp + ER_RW], rdx
    mov rcx, r10
    sub rcx, r9
    sub rcx, r11
    mov [rsp + ER_LIM], rcx         ; link_end limit
    mov edx, 1
.le:
    cmp rdx, [rsp + ER_LIM]
    jae .le_done
    lea rax, [rbx + r11]
    movzx eax, byte [rax + rdx]
    cmp eax, '@'
    je .again
    cmp eax, '.'
    je .le_dot
    cmp eax, '/'
    je .le_slash
    cmp eax, '-'
    je .le_next
    cmp eax, '_'
    je .le_next
    cmp eax, 128
    jae .le_done
    lea rcx, [ascii_class]
    test byte [rcx + rax], 4
    jz .le_done
.le_next:
    inc rdx
    jmp .le
.again:                             ; another '@': retry with it
    lea r9, [r9 + r11 + 1]
    lea r11, [rdx - 1]
    lea rbx, [rsi + r8]
    add rbx, r9
    jmp .found_at
.le_dot:
    mov rax, [rsp + ER_LIM]
    dec rax
    cmp rdx, rax
    jae .le_done
    lea rax, [rbx + r11]
    movzx eax, byte [rax + rdx + 1]
    cmp eax, 128
    jae .le_done
    lea rcx, [ascii_class]
    test byte [rcx + rax], 4
    jz .le_done
    inc edi
    jmp .le_next
.le_slash:
    cmp qword [rsp + ER_XM], 0
    jne .le_next
.le_done:
    cmp rdx, 2
    jb .reject
    test edi, edi
    jz .reject
    lea rax, [rbx + r11]
    movzx eax, byte [rax + rdx - 1]
    cmp eax, '.'
    je .delim
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .reject
.delim:
    push rdx
    push rdi
    lea rdi, [rbx + r11]
    mov rsi, rdx
    push r8
    push r9
    push r10
    push r11
    call autolink_delim
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rdx
    mov rsi, [rsp + ER_TEXT]
    test rax, rax
    jz .reject_one
    mov rdx, rax
    lea rcx, [r8 + r9]
    add rcx, r11                    ; '@' in the joined text
    mov rax, rcx
    sub rax, [rsp + ER_RW]
    cmp qword [rsp + ER_AM], 0
    jne .store
    bts eax, 31                     ; no "mailto:" prefix
.store:
    mov [r12], eax
    add rcx, rdx
    mov [r12 + 4], ecx
    add r12, 8
    inc r13d
    lea rax, [r9 + r11]
    add rax, rdx
    add r8, rax
    sub r10, rax
    xor r9d, r9d
    jmp .outer
.reject_one:
    lea r9, [r9 + r11 + 1]
    jmp .outer
.reject:
    add r9, r11
    add r9, rdx
    jmp .outer
; .proto(rax=protocol, ecx=length): ZF set when the protocol ends at the ':'
; seen at rewind rdx before the '@' at rbx + r11 (cmark-gfm validate_protocol).
.proto:
    push rdx
    push rdi
    push r8
    mov rdi, r11
    sub rdi, rdx                    ; max_rewind - rewind
    cmp rcx, rdi
    ja .p_no
    lea r8, [rbx + r11]
    sub r8, rdx
    sub r8, rcx                     ; candidate start
    mov edx, ecx
.p_cmp:
    dec edx
    js .p_eq
    push rax
    movzx eax, byte [rax + rdx]
    cmp al, [r8 + rdx]
    pop rax
    je .p_cmp
    jmp .p_no
.p_eq:
    cmp rcx, rdi
    je .p_yes
    movzx eax, byte [r8 - 1]
    cmp eax, 128
    jae .p_yes
    lea rcx, [ascii_class]
    test byte [rcx + rax], 4
    jnz .p_no
.p_yes:
    xor eax, eax                    ; ZF
    jmp .p_ret
.p_no:
    or eax, 1                       ; clear ZF
.p_ret:
    pop r8
    pop rdi
    pop rdx
    ret
.apply:
    test r13d, r13d
    jz .restore
    sub r12, 8
    mov edi, [r12]
    mov esi, [r12 + 4]
    lea rdx, [rsp]
    call email_wrap
    dec r13d
    jmp .apply
.restore:
    mov rax, [rsp + ER_TOP]
    mov [rbp + MS_TOP], rax
.done:
    mov eax, [rsp + ER_AFTER]
    cmp eax, MD_NONE
    je .last_child
    NPTR rax, rax
    mov eax, [rax + MDN_PREV]
    jmp .ret
.last_child:
    mov eax, [rsp + ER_PARENT]
    NPTR rax, rax
    mov eax, [rax + MDN_LAST]
.ret:
    add rsp, ER_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; run_locate(rdi=frame, esi=position, edx=1 strict) -> rax address of the
; last table entry whose offset is <= position (< when strict).
run_locate:
    mov r8, [rdi + ER_TABLE]
    xor r9d, r9d                    ; lo (always qualifies)
    mov r10, [rdi + ER_COUNT]       ; hi (exclusive)
.loop:
    mov r11, r10
    sub r11, r9
    cmp r11, 1
    jbe .done
    shr r11, 1
    add r11, r9
    mov eax, [r8 + r11 * 8 + 4]
    cmp eax, esi
    jb .lo
    ja .hi
    test edx, edx
    jz .lo
.hi:
    mov r10, r11
    jmp .loop
.lo:
    mov r9, r11
    jmp .loop
.done:
    lea rax, [r8 + r9 * 8]
    ret

; text_split(edi=text node, esi=bytes kept) -> eax new node holding the rest
text_split:
    push rbx
    push r12
    mov ebx, edi
    mov r12d, esi
    mov edi, MD_TEXT
    call node_new
    NPTR r8, rbx
    movzx ecx, word [r8 + MDN_FLAGS]
    and ecx, MDF_A_SIDE
    mov [rdx + MDN_FLAGS], cx
    mov ecx, [r8 + MDN_A]
    add ecx, r12d
    mov [rdx + MDN_A], ecx
    mov ecx, [r8 + MDN_B]
    sub ecx, r12d
    mov [rdx + MDN_B], ecx
    mov r9d, [r8 + MDN_END]
    mov [rdx + MDN_END], r9d
    mov [rdx + MDN_START], r9d
    test word [r8 + MDN_FLAGS], MDF_A_SIDE
    jnz .keep
    mov ecx, r9d
    sub ecx, [r8 + MDN_START]
    cmp ecx, [r8 + MDN_B]
    jne .keep
    mov ecx, [r8 + MDN_START]
    add ecx, r12d
    mov [rdx + MDN_START], ecx
    mov [r8 + MDN_END], ecx
.keep:
    mov [r8 + MDN_B], r12d
    push rax
    mov edi, ebx
    mov esi, eax
    call insert_after
    pop rax
    pop r12
    pop rbx
    ret

; email_wrap(edi=start, esi=end in the joined text, rdx=email_run frame):
; split the covering text nodes at both ends and move them under a new
; MD_AUTOLINK placed where they were.
email_wrap:
    push rbx
    push r12
    push r13
    mov eax, edi
    shr eax, 31
    push rax                        ; [rsp + 24] 1: no "mailto:" prefix
    and edi, 0x7FFFFFFF
    push rdi
    push rsi
    push rdx
    ; split at the end
    mov rdi, rdx
    mov edx, 1
    call run_locate                 ; entry with offset < end
    mov ebx, [rax]                  ; last covered node
    mov r12d, [rax + 4]
    mov ecx, [rax + 12]             ; next entry's offset
    mov esi, [rsp + 8]
    cmp esi, ecx
    jae .start
    sub esi, r12d
    mov edi, ebx
    call text_split
.start:
    mov rdi, [rsp]
    mov esi, [rsp + 16]
    xor edx, edx
    call run_locate                 ; entry with offset <= start
    mov r13d, [rax]                 ; first covered node
    mov esi, [rsp + 16]
    sub esi, [rax + 4]
    jz .wrap
    mov edi, r13d
    call text_split
    cmp r13d, ebx
    jne .first
    mov ebx, eax                    ; the split-off part is the whole link
.first:
    mov r13d, eax
.wrap:
    mov edi, MD_AUTOLINK
    call node_new
    mov r12d, eax
    or word [rdx + MDN_FLAGS], MDF_EXTENDED
    cmp qword [rsp + 24], 0
    jne .no_mailto
    or word [rdx + MDN_FLAGS], MDF_MAILTO
.no_mailto:
    NPTR r8, r13
    mov ecx, [r8 + MDN_START]
    mov [rdx + MDN_START], ecx
    NPTR r9, rbx
    mov ecx, [r9 + MDN_END]
    mov [rdx + MDN_END], ecx
    cmp r13d, ebx
    jne .copy
    test word [r8 + MDN_FLAGS], MDF_A_SIDE
    jnz .copy
    mov rcx, [r8 + MDN_A]
    mov [rdx + MDN_A], rcx          ; A and B
    jmp .link
.copy:
    mov rdi, [rsp + 8]
    sub edi, [rsp + 16]
    call side_reserve
    mov rdi, rax
    mov rcx, [rsp]
    mov rsi, [rcx + ER_TEXT]
    mov eax, [rsp + 16]
    add rsi, rax
    mov ecx, [rsp + 8]
    sub ecx, eax
    mov rax, [rbp + MD_SIDE_LEN]
    add [rbp + MD_SIDE_LEN], rcx
    NPTR rdx, r12
    mov [rdx + MDN_A], eax
    mov [rdx + MDN_B], ecx
    or word [rdx + MDN_FLAGS], MDF_A_SIDE
    rep movsb
.link:
    mov edi, r13d
    mov esi, r12d
    call insert_before
    NPTR r9, rbx
    mov eax, [r9 + MDN_NEXT]        ; first sibling after the link
    push rax
    mov edi, r12d
    mov esi, r13d
    mov edx, eax
    call adopt_between
    pop rax
    NPTR r8, r12
    mov [r8 + MDN_NEXT], eax
    cmp eax, MD_NONE
    je .tail
    NPTR r9, rax
    mov [r9 + MDN_PREV], r12d
    jmp .ret
.tail:
    mov eax, [r8 + MDN_PARENT]
    NPTR r9, rax
    mov [r9 + MDN_LAST], r12d
.ret:
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

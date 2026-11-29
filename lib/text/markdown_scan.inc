; markdown_scan.inc - subject scanners, character references, link
; reference definitions and the data mapping shared by both phases of
; lib/text/markdown.asm.
;
; The subject is MS_BUF[0, MS_BLEN): a leaf's content lines joined by LF.
; Its lines are the MD_LINE nodes MS_L0 .. MS_L0 + MS_LN - 1, each with its
; subject offset in MDN_B, so every subject offset maps back to the source.
; Routines here use only the MS_S* temporaries; MS_T* belong to
; open_new_blocks, which can reach parse_reference through finalize.

; ---------------------------------------------------- subject movement ----

; skip_spaces: MS_POS past SP and HT.
skip_spaces:
    mov rsi, [rbp + MS_BUF]
    mov rcx, [rbp + MS_POS]
    mov rdx, [rbp + MS_BLEN]
.loop:
    cmp rcx, rdx
    jae .done
    movzx eax, byte [rsi + rcx]
    cmp eax, ' '
    je .next
    cmp eax, 9
    jne .done
.next:
    inc rcx
    jmp .loop
.done:
    mov [rbp + MS_POS], rcx
    ret

; skip_line_end -> eax 1 if a line ending was skipped or the subject ended.
skip_line_end:
    mov rsi, [rbp + MS_BUF]
    mov rcx, [rbp + MS_POS]
    mov rdx, [rbp + MS_BLEN]
    mov eax, 1
    cmp rcx, rdx
    jae .ret
    cmp byte [rsi + rcx], 10
    jne .no
    inc rcx
    mov [rbp + MS_POS], rcx
    ret
.no:
    xor eax, eax
.ret:
    ret

; spnl: spaces, at most one line ending, spaces.
spnl:
    call skip_spaces
    call skip_line_end
    test eax, eax
    jz .ret
    call skip_spaces
.ret:
    ret

; scan_spacechars(rdi=pos) -> rax count of [ \t\v\f\r\n] at pos.
scan_spacechars:
    mov rsi, [rbp + MS_BUF]
    mov rdx, [rbp + MS_BLEN]
    mov rax, rdi
.loop:
    cmp rax, rdx
    jae .done
    movzx ecx, byte [rsi + rax]
    cmp ecx, ' '
    je .next
    sub ecx, 9
    cmp ecx, 4
    ja .done
.next:
    inc rax
    jmp .loop
.done:
    sub rax, rdi
    ret

; buf_find(rdi=from, rsi=literal, edx=length) -> rax subject offset of the
; first occurrence at or after from, or -1.
buf_find:
    mov r8, [rbp + MS_BUF]
    mov r9, [rbp + MS_BLEN]
    sub r9, rdx
.loop:
    cmp rdi, r9
    jg .no
    xor ecx, ecx
.cmp:
    cmp ecx, edx
    jae .yes
    lea rax, [r8 + rdi]
    movzx eax, byte [rax + rcx]
    cmp al, [rsi + rcx]
    jne .next
    inc ecx
    jmp .cmp
.next:
    inc rdi
    jmp .loop
.yes:
    mov rax, rdi
    ret
.no:
    mov rax, -1
    ret

; ------------------------------------------------------- source mapping ----

; seg_find(rdi=subject offset) -> rax address of the subject line holding it
; (the last line whose MDN_B <= offset).
seg_find:
    mov r8, [rbp + MS_L0]
    mov r9, [rbp + MS_LN]
    xor r10d, r10d                  ; lo
.loop:
    mov r11, r9
    sub r11, r10
    cmp r11, 1
    jbe .done
    shr r11, 1
    add r11, r10                    ; mid
    lea rax, [r8 + r11]
    NPTR rax, rax
    cmp [rax + MDN_B], edi
    ja .hi
    mov r10, r11
    jmp .loop
.hi:
    mov r9, r11
    jmp .loop
.done:
    lea rax, [r8 + r10]
    NPTR rax, rax
    ret

; map_pos(rdi=subject offset) -> eax source offset.
map_pos:
    call seg_find
    mov ecx, [rax + MDN_B]
    add ecx, [rax + MDN_A]          ; first source byte's subject offset
    mov edx, [rax + MDN_START]
    cmp edi, ecx
    jb .first
    sub edi, ecx
    add edx, edi
    cmp edx, [rax + MDN_END]
    jbe .first
    mov edx, [rax + MDN_END]
.first:
    mov eax, edx
    ret

; emit_range(rdi=b0, rsi=b1) -> eax data offset, edx length, ecx MDF_A_SIDE
; or 0.  Source bytes when [b0, b1) lies inside one line's source bytes,
; otherwise a side copy of the subject bytes.
emit_range:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    cmp rbx, r12
    jae .empty
    call seg_find
    mov ecx, [rax + MDN_B]
    add ecx, [rax + MDN_A]
    cmp rbx, rcx
    jb .copy
    mov edx, [rax + MDN_END]
    sub edx, [rax + MDN_START]
    add edx, ecx                    ; subject end of the line's source bytes
    cmp r12, rdx
    ja .copy
    mov edx, r12d
    sub edx, ebx
    mov r8d, ebx
    sub r8d, ecx
    mov eax, [rax + MDN_START]
    add eax, r8d
    xor ecx, ecx
    jmp .ret
.copy:
    mov rdi, r12
    sub rdi, rbx
    call side_reserve
    mov rdi, rax
    mov rsi, [rbp + MS_BUF]
    add rsi, rbx
    mov rcx, r12
    sub rcx, rbx
    rep movsb
    mov rax, [rbp + MD_SIDE_LEN]
    mov rdx, r12
    sub rdx, rbx
    add [rbp + MD_SIDE_LEN], rdx
    mov ecx, MDF_A_SIDE
    jmp .ret
.empty:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
.ret:
    pop r12
    pop rbx
    ret

; needs_decode(rdi=ptr, rsi=length, edx=1 backslash escapes too) -> eax 1 if
; the bytes contain '&' (or '\' when escapes apply).
needs_decode:
    xor eax, eax
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .ret
    movzx r8d, byte [rdi + rcx]
    inc rcx
    cmp r8d, '&'
    je .yes
    test edx, edx
    jz .loop
    cmp r8d, '\'
    jne .loop
.yes:
    mov eax, 1
.ret:
    ret

; decode_to_side(rdi=ptr, rsi=length, edx=1 backslash escapes too) -> eax
; side offset, edx length.  Decodes entity and numeric character references
; (and backslash escapes of ASCII punctuation) left to right.
decode_to_side:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    lea r12, [rdi + rsi]            ; end
    push rdx                        ; [rsp + 8] escapes
    mov rax, rsi
    shr rax, 2
    lea rdi, [rsi + rax + 8]        ; references grow at most 6/5
    call side_reserve
    mov r13, rax                    ; write pointer
    push rax                        ; [rsp] output start
.loop:
    cmp rbx, r12
    jae .done
    movzx eax, byte [rbx]
    cmp eax, '\'
    jne .amp
    cmp qword [rsp + 8], 0
    je .plain
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae .plain
    movzx edi, byte [rcx]
    call is_punct
    test eax, eax
    jz .plain_bs
    movzx eax, byte [rbx + 1]
    mov [r13], al
    inc r13
    add rbx, 2
    jmp .loop
.plain_bs:
    mov eax, '\'
    jmp .plain
.amp:
    cmp eax, '&'
    jne .plain
    lea rdi, [rbx + 1]
    mov rsi, r12
    sub rsi, rdi
    mov rdx, r13
    call decode_entity
    test eax, eax
    jz .plain_amp
    lea rbx, [rbx + rax + 1]
    add r13, rcx
    jmp .loop
.plain_amp:
    mov eax, '&'
.plain:
    mov [r13], al
    inc r13
    inc rbx
    jmp .loop
.done:
    pop rax
    add rsp, 8
    mov rdx, r13
    sub rdx, rax
    sub rax, [rbp + MD_SIDE]
    add [rbp + MD_SIDE_LEN], rdx
    pop r13
    pop r12
    pop rbx
    ret

; clean_range(rdi=b0, rsi=b1, edx=1 escapes too) -> like emit_range, with
; references (and escapes) decoded.
clean_range:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, [rbp + MS_BUF]
    add rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    call needs_decode
    test eax, eax
    jnz .decode
    mov rdi, rbx
    mov rsi, r12
    call emit_range
    jmp .ret
.decode:
    mov rdi, [rbp + MS_BUF]
    add rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    mov edx, r13d
    call decode_to_side
    mov ecx, MDF_A_SIDE
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------- character references ----

; decode_entity(rdi=bytes after '&', rsi=available, rdx=output) -> eax bytes
; consumed including ';' (0: not a reference), ecx bytes written (<= 6).
; cmark houdini_unescape_ent: decimal <= 7 digits, hex <= 6 digits, invalid
; code points become U+FFFD; names are the HTML named references.
decode_entity:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp r12, 3
    jb .named
    cmp byte [rbx], '#'
    jne .named
    xor r8d, r8d                    ; code point
    movzx eax, byte [rbx + 1]
    sub eax, '0'
    cmp eax, 9
    jbe .dec
    movzx eax, byte [rbx + 1]
    or eax, 0x20
    cmp eax, 'x'
    jne .no
    mov ecx, 2
.hex:
    cmp rcx, r12
    jae .hex_end
    movzx eax, byte [rbx + rcx]
    lea edx, [rax - '0']
    cmp edx, 9
    jbe .hex_digit
    or eax, 0x20
    lea edx, [rax - 'a']
    cmp edx, 5
    ja .hex_end
    add edx, 10
.hex_digit:
    shl r8d, 4
    add r8d, edx
    cmp r8d, 0x110000
    jb .hex_next
    mov r8d, 0x110000
.hex_next:
    inc rcx
    jmp .hex
.hex_end:
    lea rdx, [rcx - 2]
    cmp rdx, 1
    jb .no
    cmp rdx, 6
    ja .no
    jmp .semi
.dec:
    mov ecx, 1
.dec_loop:
    cmp rcx, r12
    jae .dec_end
    movzx eax, byte [rbx + rcx]
    sub eax, '0'
    cmp eax, 9
    ja .dec_end
    imul r8d, r8d, 10
    add r8d, eax
    cmp r8d, 0x110000
    jb .dec_next
    mov r8d, 0x110000
.dec_next:
    inc rcx
    jmp .dec_loop
.dec_end:
    lea rdx, [rcx - 1]
    cmp rdx, 1
    jb .no
    cmp rdx, 7
    ja .no
.semi:
    cmp rcx, r12
    jae .no
    cmp byte [rbx + rcx], ';'
    jne .no
    lea r12, [rcx + 1]              ; consumed
    test r8d, r8d
    jz .repl
    cmp r8d, 0x110000
    jae .repl
    lea eax, [r8 - 0xD800]
    cmp eax, 0x800
    jae .encode
.repl:
    mov r8d, 0xFFFD
.encode:
    mov edi, r8d
    mov rsi, r13
    call utf8_encode
    mov ecx, eax
    mov rax, r12
    jmp .ret
.named:
    mov r8, r12
    cmp r8, 32
    jbe .scan
    mov r8d, 32
.scan:
    mov ecx, 2
.scan_loop:
    cmp rcx, r8
    jae .no
    movzx eax, byte [rbx + rcx]
    cmp eax, ' '
    je .no
    cmp eax, ';'
    je .lookup
    inc rcx
    jmp .scan_loop
.lookup:
    lea r12, [rcx + 1]
    mov rdi, rbx
    mov rsi, rcx
    call entity_lookup
    test rax, rax
    jz .no
    mov ecx, edx
    mov rsi, rax
    mov rdi, r13
    rep movsb
    mov ecx, edx
    mov rax, r12
    jmp .ret
.no:
    xor eax, eax
    xor ecx, ecx
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; entity_lookup(rdi=name, rsi=length) -> rax UTF-8 value address (0 if not a
; named reference), edx value length.  Binary search of md_entity_index.
entity_lookup:
    push rbx
    push r12
    push r13
    xor r8d, r8d
    mov r9d, MD_ENTITY_COUNT
.loop:
    cmp r8d, r9d
    jae .no
    lea r10d, [r8 + r9]
    shr r10d, 1
    lea r11, [md_entity_index]
    lea r11, [r11 + r10 * 8]
    movzx ebx, word [r11]
    lea rax, [md_entity_names]
    add rbx, rax                    ; candidate name
    movzx r12d, byte [r11 + 2]      ; its length
    mov r13, rsi
    cmp r13, r12
    cmova r13, r12                  ; common length
    xor ecx, ecx
.cmp:
    cmp rcx, r13
    jae .tie
    movzx eax, byte [rdi + rcx]
    movzx edx, byte [rbx + rcx]
    cmp eax, edx
    jb .lower
    ja .higher
    inc rcx
    jmp .cmp
.tie:
    cmp rsi, r12
    jb .lower
    ja .higher
    movzx edx, byte [r11 + 3]
    movzx eax, word [r11 + 4]
    lea rcx, [md_entity_values]
    add rax, rcx
    jmp .ret
.lower:
    mov r9d, r10d
    jmp .loop
.higher:
    lea r8d, [r10 + 1]
    jmp .loop
.no:
    xor eax, eax
    xor edx, edx
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------- link components ----

; link_label -> eax 1 if MS_POS is at a link label; then MS_S0/MS_S1 hold
; its trimmed content and MS_POS is past ']'.  At most 999 code points;
; unescaped brackets end it (cmark link_label).
link_label:
    mov rsi, [rbp + MS_BUF]
    mov r8, [rbp + MS_BLEN]
    mov rcx, [rbp + MS_POS]
    cmp rcx, r8
    jae .no
    cmp byte [rsi + rcx], '['
    jne .no
    lea rdx, [rcx + 1]
    xor r9d, r9d                    ; code points
    lea r10, [ascii_class]
.loop:
    cmp rdx, r8
    jae .no
    movzx eax, byte [rsi + rdx]
    cmp eax, '['
    je .no
    cmp eax, ']'
    je .found
    inc rdx
    cmp eax, '\'
    jne .plain
    inc r9d
    cmp rdx, r8
    jae .check
    movzx eax, byte [rsi + rdx]
    cmp eax, 128
    jae .check
    test byte [r10 + rax], 2
    jz .check
    inc rdx
    inc r9d
    jmp .check
.plain:
    and eax, 0xC0
    cmp eax, 0x80
    je .check
    inc r9d
.check:
    cmp r9d, MAX_LABEL_CP
    ja .no
    jmp .loop
.found:
    lea rax, [rdx + 1]
    mov [rbp + MS_POS], rax
    inc rcx                         ; content start
.trim_l:
    cmp rcx, rdx
    jae .store
    movzx eax, byte [rsi + rcx]
    cmp eax, 128
    jae .trim_r
    test byte [r10 + rax], 1
    jz .trim_r
    inc rcx
    jmp .trim_l
.trim_r:
    cmp rdx, rcx
    jbe .store
    movzx eax, byte [rsi + rdx - 1]
    cmp eax, 128
    jae .store
    test byte [r10 + rax], 1
    jz .store
    dec rdx
    jmp .trim_r
.store:
    mov [rbp + MS_S0], rcx
    mov [rbp + MS_S1], rdx
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; scan_url(rdi=pos) -> rax bytes of a link destination at pos, or -1;
; MS_S2/MS_S3 = destination bytes (cmark manual_scan_link_url).
scan_url:
    mov rsi, [rbp + MS_BUF]
    mov r8, [rbp + MS_BLEN]
    mov rcx, rdi
    cmp rcx, r8
    jae .bare
    cmp byte [rsi + rcx], '<'
    jne .bare
    inc rcx
.angle:
    cmp rcx, r8
    jae .no
    movzx eax, byte [rsi + rcx]
    cmp eax, '>'
    je .angle_end
    cmp eax, '\'
    je .angle_esc
    cmp eax, 10
    je .no
    cmp eax, '<'
    je .no
    inc rcx
    jmp .angle
.angle_esc:
    add rcx, 2
    jmp .angle
.angle_end:
    inc rcx
    cmp rcx, r8
    jae .no
    lea rax, [rdi + 1]
    mov [rbp + MS_S2], rax
    lea rax, [rcx - 1]
    mov [rbp + MS_S3], rax
    mov rax, rcx
    sub rax, rdi
    ret
.bare:
    xor r9d, r9d                    ; open parentheses
    lea r10, [ascii_class]
.b_loop:
    cmp rcx, r8
    jae .b_end
    movzx eax, byte [rsi + rcx]
    cmp eax, '\'
    jne .b_paren
    lea rdx, [rcx + 1]
    cmp rdx, r8
    jae .b_other
    movzx edx, byte [rsi + rdx]
    cmp edx, 128
    jae .b_other
    test byte [r10 + rdx], 2
    jz .b_other
    add rcx, 2
    jmp .b_loop
.b_paren:
    cmp eax, '('
    jne .b_close
    inc r9d
    inc rcx
    cmp r9d, 32
    ja .no
    jmp .b_loop
.b_close:
    cmp eax, ')'
    jne .b_space
    test r9d, r9d
    jz .b_end
    dec r9d
    inc rcx
    jmp .b_loop
.b_space:
    cmp eax, 128
    jae .b_other
    test byte [r10 + rax], 1
    jz .b_other
    cmp rcx, rdi
    je .no
    jmp .b_end
.b_other:
    inc rcx
    jmp .b_loop
.b_end:
    cmp rcx, r8
    jae .no
    test r9d, r9d
    jnz .no
    mov [rbp + MS_S2], rdi
    mov [rbp + MS_S3], rcx
    mov rax, rcx
    sub rax, rdi
    ret
.no:
    mov rax, -1
    ret

; scan_title(rdi=pos) -> rax bytes of a link title at pos, or 0.  The
; longest prefix "..."/'...'/(...) whose excluded characters (the closer;
; also '(' in parentheses) are all preceded by a backslash: cmark's
; scan_link_title regular expression.
scan_title:
    mov rsi, [rbp + MS_BUF]
    mov r8, [rbp + MS_BLEN]
    xor eax, eax
    cmp rdi, r8
    jae .ret
    movzx ecx, byte [rsi + rdi]
    mov edx, ecx                    ; closer
    cmp ecx, '"'
    je .scan
    cmp ecx, "'"
    je .scan
    cmp ecx, '('
    jne .ret
    mov edx, ')'
.scan:
    lea r9, [rdi + 1]
.loop:
    cmp r9, r8
    jae .ret
    movzx r10d, byte [rsi + r9]
    cmp r10d, edx
    je .closer
    cmp ecx, '('
    jne .next
    cmp r10d, '('
    jne .next
    call .escaped
    jz .ret
.next:
    inc r9
    jmp .loop
.closer:
    lea rax, [r9 + 1]
    sub rax, rdi
    call .escaped
    jz .ret
    jmp .next
.ret:
    ret
; .escaped: ZF clear when the byte at r9 follows a backslash inside the title.
.escaped:
    lea r11, [r9 - 1]
    cmp r11, rdi
    je .esc_no
    cmp byte [rsi + r11], '\'
    jne .esc_no
    or r11d, 1                      ; non-zero: clears ZF
    ret
.esc_no:
    xor r11d, r11d                  ; sets ZF
    ret

; ------------------------------------------------- reference definitions ----

; parse_reference -> eax 1 if a link reference definition starts at MS_POS
; (then MS_POS is past it and the definition is recorded), else 0 with
; MS_POS and the side buffer unchanged (cmark_parse_reference_inline).
parse_reference:
    push rbx
    push r12
    push r13
    mov rbx, [rbp + MS_POS]
    push qword [rbp + MD_SIDE_LEN]
    call link_label
    test eax, eax
    jz .fail
    mov rax, [rbp + MS_S1]
    cmp rax, [rbp + MS_S0]
    je .fail
    mov rcx, [rbp + MS_POS]
    cmp rcx, [rbp + MS_BLEN]
    jae .fail
    mov rsi, [rbp + MS_BUF]
    cmp byte [rsi + rcx], ':'
    jne .fail
    inc rcx
    mov [rbp + MS_POS], rcx
    call spnl
    mov rdi, [rbp + MS_POS]
    call scan_url
    cmp rax, -1
    je .fail
    add [rbp + MS_POS], rax
    mov r12, [rbp + MS_POS]         ; before title
    call spnl
    xor r13d, r13d                  ; title length
    mov rdi, [rbp + MS_POS]
    cmp rdi, r12
    je .no_title
    call scan_title
    mov r13, rax
.no_title:
    test r13, r13
    jz .title_none
    mov rax, [rbp + MS_POS]
    mov [rbp + MS_S4], rax
    add [rbp + MS_POS], r13
    jmp .line_end
.title_none:
    mov [rbp + MS_POS], r12
.line_end:
    call skip_spaces
    call skip_line_end
    test eax, eax
    jnz .ok
    test r13, r13
    jz .fail
    mov [rbp + MS_POS], r12         ; retry without the title
    xor r13d, r13d
    call skip_spaces
    call skip_line_end
    test eax, eax
    jz .fail
.ok:
    ; destination
    mov rdi, [rbp + MS_S2]
    mov rsi, [rbp + MS_S3]
    call trim_range
    mov edx, 1
    call clean_range
    mov [rbp + MS_S2], rax
    mov [rbp + MS_S3], rdx
    mov [rbp + MS_S5], rcx          ; flags
    test r13, r13
    jz .label
    mov rdi, [rbp + MS_S4]
    lea rsi, [rdi + r13 - 1]
    inc rdi
    mov edx, 1
    call clean_range
    mov [rbp + MS_S4], rax
    mov r13, rdx                    ; title data length
    shl ecx, 1                      ; MDF_A_SIDE -> MDF_C_SIDE
    or ecx, MDF_TITLE
    or [rbp + MS_S5], rcx
    jmp .record
.label:
    mov qword [rbp + MS_S4], 0
.record:
    mov rdi, [rbp + MS_BUF]
    add rdi, [rbp + MS_S0]
    mov rsi, [rbp + MS_S1]
    sub rsi, [rbp + MS_S0]
    call normalize_label
    test rdx, rdx
    jz .fail
    mov r12, rax                    ; folded label
    mov [rbp + MS_S0], rdx
    mov rdi, rax
    mov rsi, rdx
    call fnv1a
    mov [rbp + MS_S1], rax
    push qword [rbp + MS_SCR_END]
    mov rax, r12
    add rax, [rbp + MS_S0]
    mov [rbp + MS_SCR_END], rax     ; keep the folded label below the record
    mov rdi, [rbp + MS_S0]
    add rdi, DEF_LABEL
    call top_alloc
    pop qword [rbp + MS_SCR_END]
    mov rcx, [rbp + MS_DEFS]
    mov [rax + DEF_NEXT], rcx
    mov [rbp + MS_DEFS], rax
    inc qword [rbp + MS_NDEFS]
    mov rcx, [rbp + MS_S1]
    mov [rax + DEF_HASH], rcx
    mov rcx, [rbp + MS_S0]
    mov [rax + DEF_LLEN], ecx
    mov rcx, [rbp + MS_S5]
    mov [rax + DEF_FLAGS], ecx
    mov rcx, [rbp + MS_S2]
    mov [rax + DEF_DOFF], ecx
    mov rcx, [rbp + MS_S3]
    mov [rax + DEF_DLEN], ecx
    mov rcx, [rbp + MS_S4]
    mov [rax + DEF_TOFF], ecx
    mov [rax + DEF_TLEN], r13d
    lea rdi, [rax + DEF_LABEL]
    mov rsi, r12
    mov rcx, [rbp + MS_S0]
    rep movsb
    add rsp, 8
    mov eax, 1
    jmp .ret
.fail:
    pop qword [rbp + MD_SIDE_LEN]
    mov [rbp + MS_POS], rbx
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; trim_range(rdi=b0, rsi=b1) -> rdi, rsi without leading/trailing cmark
; whitespace in the subject.
trim_range:
    mov r8, [rbp + MS_BUF]
    lea r9, [ascii_class]
.lead:
    cmp rdi, rsi
    jae .ret
    movzx eax, byte [r8 + rdi]
    cmp eax, 128
    jae .trail
    test byte [r9 + rax], 1
    jz .trail
    inc rdi
    jmp .lead
.trail:
    cmp rsi, rdi
    jbe .ret
    movzx eax, byte [r8 + rsi - 1]
    cmp eax, 128
    jae .ret
    test byte [r9 + rax], 1
    jz .ret
    dec rsi
    jmp .trail
.ret:
    ret

; normalize_label(rdi=bytes, rsi=length) -> rax, rdx: the label with cmark
; whitespace trimmed and collapsed to one space, then Unicode full case
; folded (unicode_case_map_utf8 UNICASE_FOLD), in bottom scratch.  rdx = 0
; for an all-whitespace label.  A label that is not valid UTF-8 is compared
; by its collapsed bytes.
normalize_label:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call scratch_base
    mov r13, rax                    ; collapsed label
    lea rdi, [rax + r12]
    call scratch_check
    xor ecx, ecx                    ; read
    xor edx, edx                    ; written
    xor r8d, r8d                    ; pending space
    lea r9, [ascii_class]
.loop:
    cmp rcx, r12
    jae .collapsed
    movzx eax, byte [rbx + rcx]
    inc rcx
    cmp eax, 128
    jae .char
    test byte [r9 + rax], 1
    jz .char
    mov r8d, 1
    jmp .loop
.char:
    test r8d, r8d
    jz .put
    xor r8d, r8d
    test rdx, rdx
    jz .put
    mov byte [r13 + rdx], ' '
    inc rdx
.put:
    mov [r13 + rdx], al
    inc rdx
    jmp .loop
.collapsed:
    test rdx, rdx
    jz .empty
    mov r12, rdx                    ; collapsed length
    lea rbx, [r13 + r12 + 7]
    and rbx, -8                     ; folded output
    lea rcx, [r12 * 2 + r12 + 8]    ; full folding grows <= 3x
    lea rdi, [rbx + rcx + 7]
    and rdi, -8                     ; u32 work
    lea rax, [rdi + r12 * 4]
    push rdi
    push rcx
    mov rdi, rax
    call scratch_check
    pop rcx
    pop rax
    lea rdi, [rbp + MS_CASE]
    mov [rdi + UNICASE_OUT], rbx
    mov [rdi + UNICASE_OUTCAP], rcx
    mov dword [rdi + UNICASE_MODE], UNICASE_FOLD
    mov [rdi + UNICASE_WORK], rax
    mov [rdi + UNICASE_WORKCAP], r12d
    mov rsi, r13
    mov rdx, r12
    call unicode_case_map_utf8
    cmp rax, -1
    je .unfolded
    mov rdx, rax
    mov rax, rbx
    jmp .ret
.unfolded:
    cmp dword [rbp + MS_CASE + UNICASE_STATUS], UNICASE_EUTF8
    jne budget_fail
    mov rax, r13
    mov rdx, r12
    jmp .ret
.empty:
    mov rax, r13
    xor edx, edx
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; fnv1a(rdi=bytes, rsi=length) -> rax FNV-1a 64.
fnv1a:
    mov rax, 0xCBF29CE484222325
    mov r8, 0x100000001B3
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .ret
    movzx edx, byte [rdi + rcx]
    xor rax, rdx
    imul rax, r8
    inc rcx
    jmp .loop
.ret:
    ret

; build_def_hash: index every definition by label; the first definition of a
; label wins (records are walked newest first, later inserts replace).
build_def_hash:
    push rbx
    push r12
    mov rax, [rbp + MS_NDEFS]
    test rax, rax
    jz .ret
    mov ecx, 2
.size:
    cmp rcx, rax
    ja .sized
    shl rcx, 1
    jmp .size
.sized:
    shl rcx, 1                      ; load <= 1/2
    lea rdx, [rcx - 1]
    mov [rbp + MS_HMASK], rdx
    lea rdi, [rcx * 8]
    push rdi
    call top_alloc
    pop rcx
    mov [rbp + MS_HASH], rax
    mov rdi, rax
    shr rcx, 3
    xor eax, eax
    rep stosq
    mov rbx, [rbp + MS_DEFS]
.insert:
    test rbx, rbx
    jz .ret
    mov rax, [rbx + DEF_HASH]
    mov r12, [rbp + MS_HASH]
.probe:
    and rax, [rbp + MS_HMASK]
    mov rcx, [r12 + rax * 8]
    test rcx, rcx
    jz .put
    mov rdi, rbx
    mov rsi, rcx
    push rax
    call def_equal
    mov ecx, eax
    pop rax
    test ecx, ecx
    jnz .put
    inc rax
    jmp .probe
.put:
    mov [r12 + rax * 8], rbx
    mov rbx, [rbx + DEF_NEXT]
    jmp .insert
.ret:
    pop r12
    pop rbx
    ret

; def_equal(rdi=record, rsi=record) -> eax 1 if the labels are equal.
def_equal:
    xor eax, eax
    mov rcx, [rdi + DEF_HASH]
    cmp rcx, [rsi + DEF_HASH]
    jne .ret
    mov ecx, [rdi + DEF_LLEN]
    cmp ecx, [rsi + DEF_LLEN]
    jne .ret
    add rdi, DEF_LABEL
    add rsi, DEF_LABEL
    repe cmpsb
    jne .ret
    mov eax, 1
.ret:
    ret

; def_lookup(rdi=b0, rsi=b1) -> rax definition record for the subject label
; [b0, b1), or 0.  Labels over 999 code points never match.
def_lookup:
    push rbx
    push r12
    push r13
    xor eax, eax
    cmp qword [rbp + MS_NDEFS], 0
    je .ret
    mov rcx, rsi
    sub rcx, rdi
    cmp rcx, MAX_LABEL_BYTES
    ja .none
    mov rbx, [rbp + MS_BUF]
    add rbx, rdi
    mov r12, rcx
    xor ecx, ecx
    xor edx, edx
.count:
    cmp rcx, r12
    jae .counted
    movzx eax, byte [rbx + rcx]
    inc rcx
    and eax, 0xC0
    cmp eax, 0x80
    je .count
    inc edx
    jmp .count
.counted:
    cmp edx, MAX_LABEL_CP
    ja .none
    mov rdi, rbx
    mov rsi, r12
    call normalize_label
    test rdx, rdx
    jz .none
    mov rbx, rax
    mov r12, rdx
    mov rdi, rax
    mov rsi, rdx
    call fnv1a
    mov r13, rax
    mov r8, [rbp + MS_HASH]
.probe:
    and rax, [rbp + MS_HMASK]
    mov rcx, [r8 + rax * 8]
    test rcx, rcx
    jz .none
    cmp [rcx + DEF_HASH], r13
    jne .next
    cmp [rcx + DEF_LLEN], r12d
    jne .next
    push rcx
    push rax
    lea rdi, [rcx + DEF_LABEL]
    mov rsi, rbx
    mov rcx, r12
    repe cmpsb
    pop rax
    pop rcx
    je .found
.next:
    inc rax
    jmp .probe
.found:
    mov rax, rcx
    jmp .ret
.none:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- HTML ----

; is_tag_space(eax=byte) -> ZF set for [ \t\n\v\f\r].  Clobbers ecx.
macro TAG_SPACE reg, yes {
    cmp reg, ' '
    je yes
    lea ecx, [reg - 9]
    cmp ecx, 4
    jbe yes
}

; scan_html_tag(rdi=base, rsi=pos after '<', rdx=limit) -> eax length of an
; open tag or closing tag (spec 6.6 grammar as in cmark's scanners.re), else 0.
scan_html_tag:
    push rbx
    mov rbx, rsi
    mov r8, rsi
    cmp r8, rdx
    jae .no
    cmp byte [rdi + r8], '/'
    jne .open
    inc r8
    call .tagname
    jz .no
    call .spaces
    jmp .gt
.open:
    call .tagname
    jz .no
.attr:
    mov r9, r8                      ; before the attribute's whitespace
    call .spaces
    cmp r8, r9
    je .attrs_done
    cmp r8, rdx
    jae .restore
    movzx eax, byte [rdi + r8]
    call .name_start
    jnz .restore
    inc r8
.name:
    cmp r8, rdx
    jae .value_spec
    movzx eax, byte [rdi + r8]
    call .name_char
    jnz .value_spec
    inc r8
    jmp .name
.value_spec:
    mov r10, r8                     ; after the name
    call .spaces
    cmp r8, rdx
    jae .no_value
    cmp byte [rdi + r8], '='
    jne .no_value
    inc r8
    call .spaces
    cmp r8, rdx
    jae .no_value
    movzx eax, byte [rdi + r8]
    cmp eax, '"'
    je .quoted
    cmp eax, "'"
    je .quoted
    mov r11, r8
.unquoted:
    cmp r8, rdx
    jae .unq_end
    movzx eax, byte [rdi + r8]
    TAG_SPACE eax, .unq_end
    cmp eax, '"'
    je .unq_end
    cmp eax, "'"
    je .unq_end
    cmp eax, '='
    je .unq_end
    cmp eax, '<'
    je .unq_end
    cmp eax, '>'
    je .unq_end
    cmp eax, '`'
    je .unq_end
    inc r8
    jmp .unquoted
.unq_end:
    cmp r8, r11
    je .no_value
    jmp .attr
.quoted:
    mov r11d, eax
    inc r8
.q_loop:
    cmp r8, rdx
    jae .no_value
    movzx eax, byte [rdi + r8]
    inc r8
    cmp eax, r11d
    jne .q_loop
    jmp .attr
.no_value:
    mov r8, r10
    jmp .attr
.restore:
    mov r8, r9
.attrs_done:
    call .spaces
    cmp r8, rdx
    jae .no
    cmp byte [rdi + r8], '/'
    jne .gt
    inc r8
.gt:
    cmp r8, rdx
    jae .no
    cmp byte [rdi + r8], '>'
    jne .no
    lea rax, [r8 + 1]
    sub rax, rbx
    pop rbx
    ret
.no:
    xor eax, eax
    pop rbx
    ret
; .tagname: [A-Za-z][A-Za-z0-9-]* at r8; ZF set when absent.
.tagname:
    cmp r8, rdx
    jae .tn_no
    movzx eax, byte [rdi + r8]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .tn_no
.tn_loop:
    inc r8
    cmp r8, rdx
    jae .tn_yes
    movzx eax, byte [rdi + r8]
    cmp eax, '-'
    je .tn_loop
    lea ecx, [rax - '0']
    cmp ecx, 9
    jbe .tn_loop
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    jbe .tn_loop
.tn_yes:
    or eax, 1                       ; clear ZF
    ret
.tn_no:
    xor eax, eax
    ret
; .spaces: r8 past [ \t\n\v\f\r]*.
.spaces:
    cmp r8, rdx
    jae .sp_ret
    movzx eax, byte [rdi + r8]
    TAG_SPACE eax, .sp_next
    ret
.sp_next:
    inc r8
    jmp .spaces
.sp_ret:
    ret
; .name_start: ZF set for [A-Za-z_:] in eax.
.name_start:
    cmp eax, '_'
    je .ok
    cmp eax, ':'
    je .ok
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    jbe .ok
    or eax, 1
    ret
.ok:
    xor ecx, ecx                    ; sets ZF
    ret
; .name_char: ZF set for [A-Za-z0-9:._-] in eax.
.name_char:
    cmp eax, '.'
    je .ok
    cmp eax, '-'
    je .ok
    lea ecx, [rax - '0']
    cmp ecx, 9
    jbe .ok
    jmp .name_start

; html_inline(rdi=pos after '<') -> eax length after '<' of raw inline HTML
; (open/closing tag, comment, processing instruction, declaration, CDATA).
; Comments, PIs and CDATA end at the first "-->", "?>", "]]>" (spec 6.6);
; a failed search sets a skip flag so later attempts cost O(1).
html_inline:
    push rbx
    mov rbx, rdi
    mov rsi, [rbp + MS_BUF]
    mov rdx, [rbp + MS_BLEN]
    lea rax, [rbx + 2]
    cmp rax, rdx
    ja .no
    movzx eax, byte [rsi + rbx]
    cmp eax, '!'
    je .bang
    cmp eax, '?'
    je .pi
    mov rdi, rsi
    mov rsi, rbx
    call scan_html_tag
    jmp .ret
.bang:
    movzx eax, byte [rsi + rbx + 1]
    cmp eax, '-'
    jne .cdata
    lea rcx, [rbx + 2]
    cmp rcx, rdx
    jae .decl
    cmp byte [rsi + rcx], '-'
    jne .decl
    test qword [rbp + MS_HFLAGS], HSKIP_COMMENT
    jnz .no
    lea rdi, [rbx + 1]
    lea rsi, [html_end_text]        ; "-->"
    mov edx, 3
    call buf_find
    cmp rax, -1
    je .no_comment
    lea rax, [rax + 3]
    sub rax, rbx
    jmp .ret
.no_comment:
    or qword [rbp + MS_HFLAGS], HSKIP_COMMENT
    jmp .no
.cdata:
    cmp eax, '['
    jne .decl
    test qword [rbp + MS_HFLAGS], HSKIP_CDATA
    jnz .no
    lea rcx, [rbx + 8]
    cmp rcx, rdx
    ja .no
    xor ecx, ecx
    lea r9, [rsi + rbx + 1]
.cd_cmp:
    cmp ecx, 7
    jae .cd_find
    movzx eax, byte [r9 + rcx]
    lea r8, [cdata_open]
    cmp al, [r8 + rcx]
    jne .no
    inc ecx
    jmp .cd_cmp
.cd_find:
    lea rdi, [rbx + 8]
    lea rsi, [html_end_text + 6]    ; "]]>"
    mov edx, 3
    call buf_find
    cmp rax, -1
    je .no_cdata
    lea rax, [rax + 3]
    sub rax, rbx
    jmp .ret
.no_cdata:
    or qword [rbp + MS_HFLAGS], HSKIP_CDATA
    jmp .no
.decl:
    movzx edi, byte [rsi + rbx + 1]
    call is_alpha
    test eax, eax
    jz .no
    test qword [rbp + MS_HFLAGS], HSKIP_DECL
    jnz .no
    lea rdi, [rbx + 2]
    lea rsi, [html_end_text + 5]    ; ">"
    mov edx, 1
    call buf_find
    cmp rax, -1
    je .no_decl
    inc rax
    sub rax, rbx
    jmp .ret
.no_decl:
    or qword [rbp + MS_HFLAGS], HSKIP_DECL
    jmp .no
.pi:
    test qword [rbp + MS_HFLAGS], HSKIP_PI
    jnz .no
    lea rdi, [rbx + 1]
    lea rsi, [html_end_text + 3]    ; "?>"
    mov edx, 2
    call buf_find
    cmp rax, -1
    je .no_pi
    lea rax, [rax + 2]
    sub rax, rbx
    jmp .ret
.no_pi:
    or qword [rbp + MS_HFLAGS], HSKIP_PI
.no:
    xor eax, eax
.ret:
    pop rbx
    ret

; ----------------------------------------------------------- autolinks ----

; scan_autolink_uri(rdi=pos after '<') -> eax length through '>' or 0:
; scheme (2..32 of [A-Za-z][A-Za-z0-9.+-]*) ':' then no space, control,
; '<' or '>' up to '>'.
scan_autolink_uri:
    mov rsi, [rbp + MS_BUF]
    mov rdx, [rbp + MS_BLEN]
    mov rcx, rdi
    cmp rcx, rdx
    jae .no
    movzx eax, byte [rsi + rcx]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .no
.scheme:
    inc rcx
    cmp rcx, rdx
    jae .no
    movzx eax, byte [rsi + rcx]
    cmp eax, ':'
    je .colon
    cmp eax, '.'
    je .scheme
    cmp eax, '+'
    je .scheme
    cmp eax, '-'
    je .scheme
    lea r8d, [rax - '0']
    cmp r8d, 9
    jbe .scheme
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    jbe .scheme
    jmp .no
.colon:
    mov rax, rcx
    sub rax, rdi
    cmp rax, 2
    jb .no
    cmp rax, 32
    ja .no
.rest:
    inc rcx
    cmp rcx, rdx
    jae .no
    movzx eax, byte [rsi + rcx]
    cmp eax, '>'
    je .yes
    cmp eax, '<'
    je .no
    test eax, eax
    jz .rest                        ; NUL stands for U+FFFD
    cmp eax, ' '
    jbe .no
    jmp .rest
.yes:
    lea rax, [rcx + 1]
    sub rax, rdi
    ret
.no:
    xor eax, eax
    ret

; scan_autolink_email(rdi=pos after '<') -> eax length through '>' or 0.
scan_autolink_email:
    mov rsi, [rbp + MS_BUF]
    mov rdx, [rbp + MS_BLEN]
    mov rcx, rdi
.local:
    cmp rcx, rdx
    jae .no
    movzx eax, byte [rsi + rcx]
    cmp eax, '@'
    je .at
    cmp eax, 128
    jae .no
    lea r8, [email_local_chars]
    bt [r8], eax
    jnc .no
    inc rcx
    jmp .local
.at:
    cmp rcx, rdi
    je .no
.label:
    inc rcx                         ; past '@' or '.'
    mov r9, rcx                     ; label start
.lchar:
    cmp rcx, rdx
    jae .no
    movzx eax, byte [rsi + rcx]
    cmp eax, '-'
    je .lnext
    cmp eax, 128
    jae .lend
    lea r8, [ascii_class]
    test byte [r8 + rax], 4
    jz .lend
.lnext:
    inc rcx
    jmp .lchar
.lend:
    mov r10, rcx
    sub r10, r9
    jz .no
    cmp r10, 63
    ja .no
    cmp byte [rsi + r9], '-'
    je .no
    cmp byte [rsi + rcx - 1], '-'
    je .no
    cmp eax, '.'
    je .label
    cmp eax, '>'
    jne .no
    lea rax, [rcx + 1]
    sub rax, rdi
    ret
.no:
    xor eax, eax
    ret

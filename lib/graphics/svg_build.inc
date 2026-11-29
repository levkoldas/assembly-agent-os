; svg_build.inc - id index, cascade and render-tree construction of
; lib/graphics/svg.asm (private).  See svg.asm for the design and citations.

; ---- computed style ----------------------------------------------------------------
ST_FILL       = 0                       ; paint slot (PS_*)
ST_STROKE     = 20                      ; paint slot
ST_FILL_OP    = 40                      ; f32
ST_STROKE_OP  = 44                      ; f32
ST_FILL_RULE  = 48                      ; u32 PATH_RULE_*
ST_CLIP_RULE  = 52                      ; u32 PATH_RULE_*
ST_SW         = 56                      ; f32 stroke width, user units
ST_CAP        = 60                      ; u32 STROKE_CAP_*
ST_JOIN       = 64                      ; u32 STROKE_JOIN_*
ST_MITER      = 68                      ; f32
ST_DASH_OFF   = 72                      ; u32 tree offset of the f32 dash array
ST_DASH_N     = 76                      ; u32 entries, 0 = solid
ST_DASH_PHASE = 80                      ; f32
ST_COLOR      = 84                      ; u32 ARGB (currentColor)
ST_VISIBLE    = 88                      ; u32 1 visible
ST_FAMILY     = 92                      ; u32 FACE_FAMILY_*
ST_FSIZE      = 96                      ; f64 font-size, user units
ST_WEIGHT     = 104                     ; u32 100..1000
ST_ITALIC     = 108                     ; u32
ST_ANCHOR     = 112                     ; u32 0 start, 1 middle, 2 end
ST_SPACE      = 116                     ; u32 xml:space preserve
ST_NONINH     = 120                     ; first non-inherited property
ST_OPACITY    = 120                     ; f32
ST_CLIP       = 124                     ; u32 clipPath element, -1 none
ST_DISPLAY    = 128                     ; u32 1 = none
ST_STOPC_KIND = 132                     ; u32 PK_COLOR / PK_CURRENT
ST_STOPC      = 136                     ; u32 ARGB
ST_STOP_OP    = 140                     ; f32
ST_OVERFLOW   = 144                     ; u32 1 visible
ST_BYTES      = 160

; ---- id index -------------------------------------------------------------------------
; FNV-1a 64 of [rdi, rdi + rsi) -> rax
svg_fnv:
    mov rax, 0xCBF29CE484222325
    mov r8, 0x100000001B3
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .done
    movzx edx, byte [rdi + rcx]
    xor rax, rdx
    imul rax, r8
    inc rcx
    jmp .loop
.done:
    ret

svg_ids_build:
    push rbx
    push r12
    push r13
    ; slots: the next power of two >= 2 * elements, at least 16
    mov eax, [r15 + SS_NELEM]
    add eax, eax
    mov ecx, 16
.size:
    cmp ecx, eax
    jae .sized
    add ecx, ecx
    jmp .size
.sized:
    lea rax, [rcx - 1]
    mov [r15 + SS_IDMASK], rax
    mov rdi, [r15 + SS_BOT]
    mov [r15 + SS_IDS], rdi
    lea rax, [rdi + rcx * 4]
    add rax, 15
    and rax, -16
    cmp rax, [r15 + SS_TOP]
    ja svg_budget
    mov [r15 + SS_BOT], rax
    xor eax, eax
    rep stosd
    xor ebx, ebx
.elem:
    cmp ebx, [r15 + SS_NELEM]
    jae .done
    mov edi, ebx
    mov esi, A_ID
    call attr_get
    jc .next
    mov r12, rsi
    mov r13, rdi
    sub r13, rsi
    jz .next
    mov rdi, r12
    mov rsi, r13
    call svg_fnv
.probe:
    and rax, [r15 + SS_IDMASK]
    mov rdx, [r15 + SS_IDS]
    mov ecx, [rdx + rax * 4]
    test ecx, ecx
    jz .insert
    ; same id already present: first occurrence wins
    push rax
    lea edi, [rcx - 1]
    mov esi, A_ID
    call attr_get
    mov rcx, rdi
    sub rcx, rsi
    pop rax
    cmp rcx, r13
    jne .again
    xor edx, edx
.cmp:
    cmp rdx, r13
    jae .next
    mov r8b, [rsi + rdx]
    cmp r8b, [r12 + rdx]
    jne .again
    inc rdx
    jmp .cmp
.again:
    inc rax
    jmp .probe
.insert:
    lea ecx, [rbx + 1]
    mov [rdx + rax * 4], ecx
.next:
    inc ebx
    jmp .elem
.done:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = id bytes, rsi = length -> eax element, -1 when absent.
svg_id_find:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    test rsi, rsi
    jz .none
    call svg_fnv
.probe:
    and rax, [r15 + SS_IDMASK]
    mov rdx, [r15 + SS_IDS]
    mov ecx, [rdx + rax * 4]
    test ecx, ecx
    jz .none
    mov rbx, rax
    lea edi, [rcx - 1]
    push rdi
    mov esi, A_ID
    call attr_get
    pop r9
    mov rcx, rdi
    sub rcx, rsi
    cmp rcx, r13
    jne .again
    xor edx, edx
.cmp:
    cmp rdx, r13
    jae .hit
    mov r8b, [rsi + rdx]
    cmp r8b, [r12 + rdx]
    jne .again
    inc rdx
    jmp .cmp
.hit:
    mov eax, r9d
    jmp .out
.again:
    lea rax, [rbx + 1]
    jmp .probe
.none:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; edi = element -> rax its record
svg_elem:
    mov eax, edi
    shl rax, XE_SHIFT
    add rax, [r15 + SS_ELEMS]
    ret

; ---- styles ------------------------------------------------------------------------------
; rdi = style -> the initial values (root of the cascade).
svg_style_init:
    mov rsi, rdi
    xor eax, eax
    mov ecx, ST_BYTES / 8
    rep stosq
    mov rdi, rsi
    mov dword [rdi + ST_FILL + PS_KIND], PK_COLOR
    mov dword [rdi + ST_FILL + PS_COLOR], 0xFF000000
    mov dword [rdi + ST_STROKE + PS_KIND], PK_NONE
    mov eax, 0x3F800000              ; 1.0f
    mov [rdi + ST_FILL_OP], eax
    mov [rdi + ST_STROKE_OP], eax
    mov [rdi + ST_SW], eax
    mov dword [rdi + ST_MITER], 0x40800000   ; 4.0f
    mov dword [rdi + ST_COLOR], 0xFF000000
    mov dword [rdi + ST_VISIBLE], 1
    mov rax, [svg_f64_16]
    mov [rdi + ST_FSIZE], rax
    mov dword [rdi + ST_WEIGHT], 400
    jmp svg_style_reset

; rdi = style -> non-inherited properties at their initial values.
svg_style_reset:
    mov dword [rdi + ST_OPACITY], 0x3F800000
    mov dword [rdi + ST_CLIP], -1
    mov dword [rdi + ST_DISPLAY], 0
    mov dword [rdi + ST_STOPC_KIND], PK_COLOR
    mov dword [rdi + ST_STOPC], 0xFF000000
    mov dword [rdi + ST_STOP_OP], 0x3F800000
    mov dword [rdi + ST_OVERFLOW], 0
    ret

; edi = element, rsi = out style, rdx = parent style -> out = the computed
; style (CSS cascade: inherited copy, presentation attributes, then style=""
; declarations; font-size first so em lengths use it).  Sets SS_FS / SS_PFS.
CS_ELEM  = 0
CS_FRAME = 24
svg_cascade:
    push rbx
    push r12
    push r13
    sub rsp, CS_FRAME
    mov [rsp + CS_ELEM], edi
    mov rbx, rsi
    mov r12, rdx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, ST_BYTES / 8
    rep movsq
    mov rdi, rbx
    call svg_style_reset
    mov rax, [r12 + ST_FSIZE]
    mov [r15 + SS_PFS], rax
    mov [r15 + SS_FS], rax
    ; pass 0: font-size, pass 1: everything else
    xor r13d, r13d
.pass:
    mov edi, [rsp + CS_ELEM]
    call svg_elem
    mov ecx, [rax + XE_NATTR]
    mov r8d, [rax + XE_ATTR]
.attr:
    test ecx, ecx
    jz .style
    push rcx
    push r8
    mov rax, r8
    shl rax, 4
    add rax, [r15 + SS_ATTRS]
    mov edi, [rax + XA_NAME]
    cmp edi, A_XML_SPACE
    je .xml_space
    cmp edi, P_COUNT
    jae .attr_next
    call .gate
    jc .attr_next
    mov esi, [rax + XA_VAL]
    add rsi, [r15 + SS_STR]
    mov edx, [rax + XA_LEN]
    call svg_prop
    jmp .attr_next
.xml_space:
    test r13d, r13d
    jz .attr_next
    mov esi, [rax + XA_VAL]
    add rsi, [r15 + SS_STR]
    mov edx, [rax + XA_LEN]
    call v_trim
    V_IS 'preserve'
    jc .xs_default
    mov dword [rbx + ST_SPACE], 1
    jmp .attr_next
.xs_default:
    V_IS 'default'
    jc .attr_next
    mov dword [rbx + ST_SPACE], 0
.attr_next:
    pop r8
    pop rcx
    inc r8d
    dec ecx
    jmp .attr
.style:
    mov edi, [rsp + CS_ELEM]
    mov esi, A_STYLE
    call attr_get
    jc .pass_done
    call svg_style_decls
.pass_done:
    test r13d, r13d
    jnz .done
    inc r13d
    mov rax, [rbx + ST_FSIZE]
    mov [r15 + SS_FS], rax
    jmp .pass
.done:
    add rsp, CS_FRAME
    pop r13
    pop r12
    pop rbx
    ret
; edi = property -> CF clear when it belongs to this pass (r13d)
.gate:
    cmp edi, P_FONT_SIZE
    je .gate_fs
    test r13d, r13d
    jz .gate_no
    clc
    ret
.gate_fs:
    test r13d, r13d
    jnz .gate_no
    clc
    ret
.gate_no:
    stc
    ret

; rsi / rdi = style="" value, rbx / r12 / r13d of svg_cascade -> each
; "name: value" declaration of this pass applied ("!important" ignored).
svg_style_decls:
    push r14
    push rbp
    sub rsp, 24
.decl:
    call v_ws
    cmp rsi, rdi
    jae .done
    mov r14, rsi                    ; name start
.name:
    cmp rsi, rdi
    jae .done
    cmp byte [rsi], ':'
    je .colon
    cmp byte [rsi], ';'
    je .skip_decl
    inc rsi
    jmp .name
.colon:
    mov rbp, rsi                    ; name end
.trim_name:
    cmp rbp, r14
    jbe .skip_decl
    mov al, [rbp - 1]
    cmp al, ' '
    je .tn
    cmp al, 9
    jb .named
    cmp al, 13
    ja .named
.tn:
    dec rbp
    jmp .trim_name
.named:
    inc rsi                         ; past ':'
    mov [rsp], rsi                  ; value start
.value:
    cmp rsi, rdi
    jae .value_end
    cmp byte [rsi], ';'
    je .value_end
    inc rsi
    jmp .value
.value_end:
    mov [rsp + 8], rsi
    mov [rsp + 16], rdi
    ; drop "!important"
    mov rcx, rsi
.bang:
    cmp rcx, [rsp]
    jbe .lookup
    dec rcx
    cmp byte [rcx], '!'
    jne .bang
    mov [rsp + 8], rcx
.lookup:
    mov rdi, r14
    mov rdx, rbp
    sub rdx, r14
    lea rsi, [svg_attr_names]
    call svg_name_lookup
    test eax, eax
    jz .next
    cmp eax, P_COUNT
    jae .next
    mov edi, eax
    call svg_cascade.gate
    jc .next
    mov rsi, [rsp]
    mov rdx, [rsp + 8]
    sub rdx, rsi
    call svg_prop
.next:
    mov rsi, [rsp + 8]
    mov rdi, [rsp + 16]
.to_semi:
    cmp rsi, rdi
    jae .done
    cmp byte [rsi], ';'
    je .semi
    inc rsi
    jmp .to_semi
.semi:
    inc rsi
    jmp .decl
.skip_decl:
    cmp rsi, rdi
    jae .done
    cmp byte [rsi], ';'
    je .semi
    inc rsi
    jmp .skip_decl
.done:
    add rsp, 24
    pop rbp
    pop r14
    ret

; Inheritance slots: dw offset, dw bytes per property id (1 .. P_COUNT - 1).
; edi = property, rsi = value, edx = length, rbx = style, r12 = parent
; style -> the property set; an invalid value leaves it unchanged (CSS).
PR_VAL   = 0
PR_LEN   = 8
PR_ID    = 16
PR_FRAME = 24
svg_prop:
    push r14
    sub rsp, PR_FRAME
    mov [rsp + PR_ID], edi
    call v_trim
    mov [rsp + PR_VAL], rsi
    mov [rsp + PR_LEN], rdi
    V_IS 'inherit'
    jc .value
    ; copy the slot from the parent
    mov eax, [rsp + PR_ID]
    movzx ecx, word [svg_prop_slots + rax * 4]
    movzx edx, word [svg_prop_slots + rax * 4 + 2]
    lea rsi, [r12 + rcx]
    lea rdi, [rbx + rcx]
    mov ecx, edx
    rep movsb
    jmp .out
.value:
    mov eax, [rsp + PR_ID]
    mov rsi, [rsp + PR_VAL]
    mov rdi, [rsp + PR_LEN]
    jmp qword [svg_prop_jump + rax * 8]
.fill:
    lea r14, [rbx + ST_FILL]
    jmp .paint
.stroke:
    lea r14, [rbx + ST_STROKE]
.paint:
    mov rdx, rdi
    sub rdx, rsi
    push rbx
    mov rbx, r14
    call v_paint
    pop rbx
    jmp .out
.fill_op:
    lea r14, [rbx + ST_FILL_OP]
    jmp .op
.stroke_op:
    lea r14, [rbx + ST_STROKE_OP]
    jmp .op
.opacity:
    lea r14, [rbx + ST_OPACITY]
    jmp .op
.stop_op:
    lea r14, [rbx + ST_STOP_OP]
.op:
    mov rdx, rdi
    sub rdx, rsi
    call v_opacity
    jc .out
    cvtsd2ss xmm0, xmm0
    movss [r14], xmm0
    jmp .out
.fill_rule:
    lea r14, [rbx + ST_FILL_RULE]
    jmp .rule
.clip_rule:
    lea r14, [rbx + ST_CLIP_RULE]
.rule:
    V_IS 'nonzero'
    jc .rule_eo
    mov dword [r14], PATH_RULE_NONZERO
    jmp .out
.rule_eo:
    V_IS 'evenodd'
    jc .out
    mov dword [r14], PATH_RULE_EVENODD
    jmp .out
.sw:
    mov ecx, AX_D
    call v_length
    jc .out
    cmp rsi, rdi
    jne .out
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .out
    cvtsd2ss xmm0, xmm0
    movss [rbx + ST_SW], xmm0
    jmp .out
.cap:
    V_IS 'butt'
    jc .cap_r
    mov dword [rbx + ST_CAP], STROKE_CAP_BUTT
    jmp .out
.cap_r:
    V_IS 'round'
    jc .cap_s
    mov dword [rbx + ST_CAP], STROKE_CAP_ROUND
    jmp .out
.cap_s:
    V_IS 'square'
    jc .out
    mov dword [rbx + ST_CAP], STROKE_CAP_SQUARE
    jmp .out
.join:
    V_IS 'miter'
    jc .join_r
    mov dword [rbx + ST_JOIN], STROKE_JOIN_MITER
    jmp .out
.join_r:
    V_IS 'round'
    jc .join_b
    mov dword [rbx + ST_JOIN], STROKE_JOIN_ROUND
    jmp .out
.join_b:
    V_IS 'bevel'
    jc .out
    mov dword [rbx + ST_JOIN], STROKE_JOIN_BEVEL
    jmp .out
.miter:
    call v_number
    jc .out
    cmp rsi, rdi
    jne .out
    ucomisd xmm0, [svg_f64_one]
    jb .out
    cvtsd2ss xmm0, xmm0
    movss [rbx + ST_MITER], xmm0
    jmp .out
.dash:
    call svg_dasharray
    jmp .out
.dash_off:
    mov ecx, AX_D
    call v_length
    jc .out
    cmp rsi, rdi
    jne .out
    cvtsd2ss xmm0, xmm0
    movss [rbx + ST_DASH_PHASE], xmm0
    jmp .out
.color:
    V_IS 'currentcolor'
    jc .color_value
    mov eax, [r12 + ST_COLOR]
    mov [rbx + ST_COLOR], eax
    jmp .out
.color_value:
    call v_color
    jc .out
    cmp rsi, rdi
    jne .out
    mov [rbx + ST_COLOR], eax
    jmp .out
.clip_path:
    V_IS 'none'
    jc .clip_url
    mov dword [rbx + ST_CLIP], -1
    jmp .out
.clip_url:
    lea rdx, [svg_lit_url]
    mov ecx, 4
    call v_lit
    jc .out
    call v_url_id
    jc .out
    call v_ws
    cmp rsi, rdi
    jne .out
    ; a reference to anything but a clipPath is treated as none (CSS
    ; Masking 1 §3.1)
    cmp eax, -1
    je .clip_none
    mov r14d, eax
    mov edi, eax
    call svg_elem
    cmp word [rax + XE_KIND], EL_CLIPPATH
    jne .clip_none
    mov [rbx + ST_CLIP], r14d
    jmp .out
.clip_none:
    mov dword [rbx + ST_CLIP], -1
    jmp .out
.visibility:
    V_IS 'visible'
    jc .vis_hidden
    mov dword [rbx + ST_VISIBLE], 1
    jmp .out
.vis_hidden:
    V_IS 'hidden'
    jnc .vis_off
    V_IS 'collapse'
    jc .out
.vis_off:
    mov dword [rbx + ST_VISIBLE], 0
    jmp .out
.display:
    xor eax, eax
    push rax
    V_IS 'none'
    pop rax
    jc .display_set
    mov eax, 1
.display_set:
    mov [rbx + ST_DISPLAY], eax
    jmp .out
.family:
    call svg_font_family
    mov [rbx + ST_FAMILY], eax
    jmp .out
.fsize:
    call svg_font_size
    jc .out
    movsd [rbx + ST_FSIZE], xmm0
    jmp .out
.weight:
    call svg_font_weight
    jc .out
    mov [rbx + ST_WEIGHT], eax
    jmp .out
.fstyle:
    V_IS 'normal'
    jc .fs_italic
    mov dword [rbx + ST_ITALIC], 0
    jmp .out
.fs_italic:
    V_IS 'italic'
    jnc .fs_set
    V_IS 'oblique'
    jc .out
.fs_set:
    mov dword [rbx + ST_ITALIC], 1
    jmp .out
.anchor:
    V_IS 'start'
    jc .an_mid
    mov dword [rbx + ST_ANCHOR], 0
    jmp .out
.an_mid:
    V_IS 'middle'
    jc .an_end
    mov dword [rbx + ST_ANCHOR], 1
    jmp .out
.an_end:
    V_IS 'end'
    jc .out
    mov dword [rbx + ST_ANCHOR], 2
    jmp .out
.stop_color:
    V_IS 'currentcolor'
    jc .stop_value
    mov dword [rbx + ST_STOPC_KIND], PK_CURRENT
    jmp .out
.stop_value:
    call v_color
    jc .out
    cmp rsi, rdi
    jne .out
    mov dword [rbx + ST_STOPC_KIND], PK_COLOR
    mov [rbx + ST_STOPC], eax
    jmp .out
.overflow:
    V_IS 'visible'
    jnc .ov_visible
    V_IS 'auto'
    jnc .ov_visible
    V_IS 'hidden'
    jnc .ov_hidden
    V_IS 'scroll'
    jc .out
.ov_hidden:
    mov dword [rbx + ST_OVERFLOW], 0
    jmp .out
.ov_visible:
    mov dword [rbx + ST_OVERFLOW], 1
.out:
    add rsp, PR_FRAME
    pop r14
    ret

; rsi / rdi = stroke-dasharray value, rbx = style -> ST_DASH_* set: none, an
; all-zero list or a negative entry -> solid; otherwise the lengths (AX_D)
; copied into the tree as f32.  An unparsable list leaves the property.
DA_MAX = 64
svg_dasharray:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rsi                    ; value
    mov rbp, rdi                    ; end
    V_IS 'none'
    jc .list
    mov rbx, [rsp + 40]             ; style (pushed rbx)
    mov dword [rbx + ST_DASH_N], 0
    jmp .out
.list:
    ; count first, then store (two passes over the value)
    xor r13d, r13d                  ; entries
.count:
    call v_comma_ws
    cmp rsi, rdi
    jae .counted
    mov ecx, AX_D
    call v_length
    jc .out
    inc r13d
    cmp r13d, DA_MAX
    ja .out
    jmp .count
.counted:
    test r13d, r13d
    jz .out
    lea edi, [r13 * 4]
    mov esi, 4
    call svg_tree_alloc
    mov r14d, eax                   ; tree offset
    mov rsi, r12
    mov rdi, rbp
    mov r12, rdx                    ; f32 array
    xor ebx, ebx
    xorpd xmm2, xmm2                ; sum
.store:
    movsd [rsp], xmm2
    call v_comma_ws
    mov ecx, AX_D
    call v_length
    movsd xmm2, [rsp]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .solid                       ; a negative entry: dashing off
    addsd xmm2, xmm0
    cvtsd2ss xmm0, xmm0
    movss [r12 + rbx * 4], xmm0
    inc ebx
    cmp ebx, r13d
    jb .store
    mov rbx, [rsp + 40]
    xorpd xmm1, xmm1
    ucomisd xmm2, xmm1
    jbe .solid_style                ; all zero: solid
    mov [rbx + ST_DASH_OFF], r14d
    mov [rbx + ST_DASH_N], r13d
    jmp .out
.solid:
    mov rbx, [rsp + 40]
.solid_style:
    mov dword [rbx + ST_DASH_N], 0
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rsi / rdi = font-family list -> eax FACE_FAMILY_* of the first entry this
; system maps (generic serif / monospace / sans-serif, or a bundled family
; name), SANS when none does.
svg_font_family:
    push rbx
.entry:
    call v_ws
    cmp rsi, rdi
    jae .default
    ; one entry up to ',' (quotes stripped)
    mov rbx, rsi
    xor ecx, ecx
    movzx eax, byte [rsi]
    cmp al, '"'
    je .quoted
    cmp al, "'"
    jne .bare
.quoted:
    mov ecx, eax
    inc rsi
    mov rbx, rsi
.q:
    cmp rsi, rdi
    jae .default
    cmp [rsi], cl
    je .qend
    inc rsi
    jmp .q
.qend:
    mov rdx, rsi
    inc rsi
    jmp .match
.bare:
    cmp rsi, rdi
    jae .bare_end
    cmp byte [rsi], ','
    je .bare_end
    inc rsi
    jmp .bare
.bare_end:
    mov rdx, rsi
.trim:
    cmp rdx, rbx
    jbe .match
    cmp byte [rdx - 1], ' '
    jne .match
    dec rdx
    jmp .trim
.match:
    push rsi
    push rdi
    mov rsi, rbx
    mov rdi, rdx
    lea r8, [svg_family_names]
.fam:
    movzx ecx, byte [r8]
    test ecx, ecx
    jz .nomatch
    lea rdx, [r8 + 1]
    push r8
    call v_exact
    pop r8
    jnc .hit
    movzx ecx, byte [r8]
    lea r8, [r8 + rcx + 2]
    jmp .fam
.hit:
    movzx ecx, byte [r8]
    movzx eax, byte [r8 + rcx + 1]
    pop rdi
    pop rsi
    pop rbx
    ret
.nomatch:
    pop rdi
    pop rsi
    call v_ws
    cmp rsi, rdi
    jae .default
    cmp byte [rsi], ','
    jne .default
    inc rsi
    jmp .entry
.default:
    mov eax, FACE_FAMILY_SANS
    pop rbx
    ret

; rsi / rdi = font-size -> CF clear, xmm0 (user units): a length (em and %
; of the parent font-size) or a CSS absolute / relative size keyword.
svg_font_size:
    lea r8, [svg_size_names]
.kw:
    movzx ecx, byte [r8]
    test ecx, ecx
    jz .length
    lea rdx, [r8 + 1]
    push r8
    call v_exact
    pop r8
    jnc .kw_hit
    movzx ecx, byte [r8]
    lea r8, [r8 + rcx + 9]
    jmp .kw
.kw_hit:
    movzx ecx, byte [r8]
    movsd xmm0, [r8 + rcx + 1]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jae .ok
    ; negative factor: relative to the parent size
    xorpd xmm0, [svg_f64_sign]
    mulsd xmm0, [r15 + SS_PFS]
.ok:
    clc
    ret
.length:
    mov ecx, AX_FONT
    call v_length
    jc .bad
    cmp rsi, rdi
    jne .bad
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .bad
    clc
    ret
.bad:
    stc
    ret

; rsi / rdi = font-weight -> CF clear, eax 1..1000 (bolder -> 700, lighter
; -> 400: the bundled faces have two weights)
svg_font_weight:
    V_IS 'normal'
    jc .bold
    mov eax, 400
    clc
    ret
.bold:
    V_IS 'bold'
    jnc .w700
    V_IS 'bolder'
    jnc .w700
    V_IS 'lighter'
    jc .num
    mov eax, 400
    clc
    ret
.w700:
    mov eax, 700
    clc
    ret
.num:
    call v_number
    jc .bad
    cmp rsi, rdi
    jne .bad
    ucomisd xmm0, [svg_f64_one]
    jb .bad
    ucomisd xmm0, [svg_f64_1000]
    ja .bad
    cvtsd2si eax, xmm0
    clc
    ret
.bad:
    stc
    ret

; edi = element, rsi = out style -> the computed style of the element from
; the document root down its ancestor chain (paint servers, clipPath
; children and stops take their style from their own position).
CC_STYLES = 0                           ; two ST_BYTES styles
CC_CHAIN  = 2 * ST_BYTES                ; u32 ancestors, root first
CC_OUT    = CC_CHAIN + 4 * 256
CC_FRAME  = CC_OUT + 16
svg_cascade_chain:
    push rbx
    push r12
    push r13
    sub rsp, CC_FRAME
    mov [rsp + CC_OUT], rsi
    ; ancestors, element last
    xor ebx, ebx
.up:
    cmp edi, -1
    je .collected
    cmp ebx, 256
    jae svg_depth
    mov [rsp + CC_CHAIN + rbx * 4], edi
    inc ebx
    call svg_elem
    mov edi, [rax + XE_PARENT]
    jmp .up
.collected:
    lea rdi, [rsp + CC_STYLES]
    call svg_style_init
    xor r12d, r12d                  ; current style index
.down:
    test ebx, ebx
    jz .done
    dec ebx
    mov edi, [rsp + CC_CHAIN + rbx * 4]
    mov eax, r12d
    imul eax, eax, ST_BYTES
    lea rdx, [rsp + CC_STYLES + rax]
    xor r12d, 1
    mov eax, r12d
    imul eax, eax, ST_BYTES
    lea rsi, [rsp + CC_STYLES + rax]
    test ebx, ebx
    jnz .cascade
    mov rsi, [rsp + CC_OUT]
.cascade:
    call svg_cascade
    jmp .down
.done:
    add rsp, CC_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; ---- commands ------------------------------------------------------------------------------
; edi = SVG_* kind -> rax zeroed command appended.
svg_cmd_new:
    mov eax, [r15 + SS_NCMD]
    shl rax, 6
    add rax, [r15 + SS_CMDS]
    lea rcx, [rax + SVG_CMD_BYTES]
    cmp rcx, [r15 + SS_TOP]
    ja svg_budget
    inc dword [r15 + SS_NCMD]
    pxor xmm0, xmm0
    movdqu [rax + 0], xmm0
    movdqu [rax + 16], xmm0
    movdqu [rax + 32], xmm0
    movdqu [rax + 48], xmm0
    mov [rax + SVG_CMD_KIND], edi
    ret

; edi = index -> rax a zeroed command inserted there (later ones move up).
svg_cmd_insert:
    push rdi
    xor edi, edi
    call svg_cmd_new                ; grow by one
    pop rdi
    mov ecx, [r15 + SS_NCMD]
    dec ecx                         ; last index
    mov rdx, [r15 + SS_CMDS]
.move:
    cmp ecx, edi
    jbe .placed
    mov eax, ecx
    shl rax, 6
    lea r8, [rdx + rax]
    movdqu xmm0, [r8 - 64]
    movdqu [r8], xmm0
    movdqu xmm0, [r8 - 48]
    movdqu [r8 + 16], xmm0
    movdqu xmm0, [r8 - 32]
    movdqu [r8 + 32], xmm0
    movdqu xmm0, [r8 - 16]
    movdqu [r8 + 48], xmm0
    dec ecx
    jmp .move
.placed:
    mov eax, edi
    shl rax, 6
    add rax, rdx
    pxor xmm0, xmm0
    movdqu [rax + 0], xmm0
    movdqu [rax + 16], xmm0
    movdqu [rax + 32], xmm0
    movdqu [rax + 48], xmm0
    ret

; edi = index -> rax its command
svg_cmd_at:
    mov eax, edi
    shl rax, 6
    add rax, [r15 + SS_CMDS]
    ret

; ---- group finish: opacity layer and clip-path --------------------------------------------------
; edi = first command of the group, rsi = style, rdx = f64[6] user space of
; the element (its transform included) -> the group's commands wrapped:
; [PUSH_CLIP, [PUSH_LAYER,] content, [POP_LAYER,] POP_CLIP]; opacity folded
; into a lone draw command; opacity 0 or an empty clip removes the content.
GE_START = 0
GE_STYLE = 8
GE_CTM   = 16
GE_FRAME = 24
svg_group_end:
    push rbx
    push r12
    sub rsp, GE_FRAME
    mov [rsp + GE_START], edi
    mov [rsp + GE_STYLE], rsi
    mov [rsp + GE_CTM], rdx
    mov ebx, [r15 + SS_NCMD]
    sub ebx, edi                    ; commands in the group
    jz .out
    mov rsi, [rsp + GE_STYLE]
    movss xmm0, [rsi + ST_OPACITY]
    cvtss2sd xmm0, xmm0
    mulsd xmm0, [svg_f64_255]
    cvtsd2si r12d, xmm0             ; opacity byte
    test r12d, r12d
    jz .drop
    cmp r12d, 255
    jae .clip
    cmp ebx, 1
    jne .layer
    mov edi, [rsp + GE_START]
    call svg_cmd_at
    mov ecx, [rax + SVG_CMD_KIND]
    cmp ecx, SVG_FILL
    je .fold
    cmp ecx, SVG_STROKE
    jne .layer
.fold:
    ; alpha byte * opacity byte / 255, rounded
    movzx ecx, byte [rax + SVG_CMD_COLOR + 3]
    imul ecx, r12d
    add ecx, 128                    ; round(a b / 255)
    mov edx, ecx
    shr edx, 8
    add ecx, edx
    shr ecx, 8
    mov [rax + SVG_CMD_COLOR + 3], cl
    jmp .clip
.layer:
    mov edi, [rsp + GE_START]
    call svg_cmd_insert
    mov dword [rax + SVG_CMD_KIND], SVG_PUSH_LAYER
    mov [rax + SVG_CMD_ARG], r12d
    mov edi, SVG_POP_LAYER
    call svg_cmd_new
.clip:
    mov rsi, [rsp + GE_STYLE]
    mov eax, [rsi + ST_CLIP]
    cmp eax, -1
    je .out
    mov edi, [rsp + GE_START]
    mov esi, eax
    mov rdx, [rsp + GE_CTM]
    call svg_clip_wrap
    jmp .out
.drop:
    mov eax, [rsp + GE_START]
    mov [r15 + SS_NCMD], eax
.out:
    add rsp, GE_FRAME
    pop r12
    pop rbx
    ret

; edi = first command, esi = clipPath element, rdx = f64[6] user space of
; the clipped element -> [first, end) wrapped in the clip (and the clip of
; the clipPath itself, an intersection); an empty clip removes the content.
CW_START = 0
CW_CLIP  = 4
CW_CTM   = 8
CW_BOX   = 16                           ; f64[4] bounding box (user space)
CW_INV   = 48                           ; f64[6]
CW_M     = 96                           ; f64[6]
CW_ENTRIES = 144                        ; u32 tree offset of CE
CW_XS    = 148                          ; u32 tree offset of SVG_CLIPX
CW_N     = 152                          ; u32 entries
CW_TOP   = 160                          ; saved SS_TOP
CW_CSTYLE = 168                         ; ST_BYTES clipPath style
CW_FRAME = CW_CSTYLE + ST_BYTES
svg_clip_wrap:
    push rbx
    push r12
    push r13
    sub rsp, CW_FRAME
    mov [rsp + CW_START], edi
    mov [rsp + CW_CLIP], esi
    mov [rsp + CW_CTM], rdx
    mov rax, [r15 + SS_TOP]
    mov [rsp + CW_TOP], rax
    ; cycle: a clipPath used inside its own clip chain clips everything
    mov edi, esi
    call svg_elem
    test word [rax + XE_FLAGS], XEF_ACTIVE
    jnz .empty
    or word [rax + XE_FLAGS], XEF_ACTIVE
    ; clip space = user space * clipPath transform (* bbox for
    ; objectBoundingBox units)
    mov edi, [rsp + CW_CLIP]
    lea rsi, [rsp + CW_CSTYLE]
    call svg_cascade_chain
    mov rsi, [rsp + CW_CTM]
    lea rdi, [rsp + CW_M]
    mov ecx, 6
.cp:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cp
    mov edi, [rsp + CW_CLIP]
    lea rsi, [rsp + CW_M]
    call svg_apply_transform_attr
    mov edi, [rsp + CW_CLIP]
    mov esi, A_CLIPPATHUNITS
    call svg_units_obb
    test eax, eax
    jz .units_done
    ; bounding box of the content in the clipped element's user space
    mov edi, [rsp + CW_START]
    mov rsi, [rsp + CW_CTM]
    lea rdx, [rsp + CW_BOX]
    call svg_cmds_bbox
    jc .empty_unmark
    lea rdi, [rsp + CW_M]
    movsd xmm0, [rsp + CW_BOX + 0]
    movsd xmm1, [rsp + CW_BOX + 8]
    call m_translate
    movsd xmm0, [rsp + CW_BOX + 16]
    subsd xmm0, [rsp + CW_BOX + 0]
    movsd xmm1, [rsp + CW_BOX + 24]
    subsd xmm1, [rsp + CW_BOX + 8]
    lea rdi, [rsp + CW_M]
    call m_scale
.units_done:
    ; entries: one per renderable child
    mov edi, [rsp + CW_CLIP]
    call svg_elem
    xor ecx, ecx
    mov edx, [rax + XE_FIRST]
.count:
    cmp edx, -1
    je .counted
    inc ecx
    mov edi, edx
    call svg_elem
    mov edx, [rax + XE_NEXT]
    jmp .count
.counted:
    test ecx, ecx
    jz .empty_unmark
    mov r12d, ecx                   ; capacity
    imul edi, ecx, CE_SIZE
    mov esi, 16
    call svg_tree_alloc
    mov [rsp + CW_ENTRIES], eax
    imul edi, r12d, SVG_CLIPX_BYTES
    mov esi, 16
    call svg_tree_alloc
    mov [rsp + CW_XS], eax
    mov dword [rsp + CW_N], 0
    mov edi, [rsp + CW_CLIP]
    call svg_elem
    mov ebx, [rax + XE_FIRST]
.child:
    cmp ebx, -1
    je .children_done
    mov edi, ebx
    lea rsi, [rsp + CW_CSTYLE]
    lea rdx, [rsp + CW_M]
    lea rcx, [rsp + CW_ENTRIES]
    call svg_clip_child
    mov edi, ebx
    call svg_elem
    mov ebx, [rax + XE_NEXT]
    jmp .child
.children_done:
    cmp dword [rsp + CW_N], 0
    je .empty_unmark
    ; nested clip of the clipPath element itself (in the same user space)
    mov eax, [rsp + CW_CSTYLE + ST_CLIP]
    mov r13d, eax
    ; the PUSH_CLIP of these entries goes in front of the content
    mov edi, [rsp + CW_START]
    call svg_cmd_insert
    mov dword [rax + SVG_CMD_KIND], SVG_PUSH_CLIP
    mov ecx, [rsp + CW_N]
    mov [rax + SVG_CMD_ARG], ecx
    mov ecx, [rsp + CW_ENTRIES]
    mov [rax + SVG_CMD_SEGS], ecx
    mov ecx, [rsp + CW_XS]
    mov [rax + SVG_CMD_NSEGS], ecx
    mov edi, SVG_POP_CLIP
    call svg_cmd_new
    cmp r13d, -1
    je .unmark
    mov edi, [rsp + CW_START]
    mov esi, r13d
    mov rdx, [rsp + CW_CTM]
    call svg_clip_wrap
    jmp .unmark
.empty_unmark:
    mov edi, [rsp + CW_CLIP]
    call svg_elem
    and word [rax + XE_FLAGS], not XEF_ACTIVE
.empty:
    mov eax, [rsp + CW_START]
    mov [r15 + SS_NCMD], eax
    jmp .out
.unmark:
    mov edi, [rsp + CW_CLIP]
    call svg_elem
    and word [rax + XE_FLAGS], not XEF_ACTIVE
.out:
    mov rax, [rsp + CW_TOP]
    mov [r15 + SS_TOP], rax
    add rsp, CW_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; edi = clipPath child, rsi = clipPath style, rdx = f64[6] clip space, rcx =
; {u32 CE offset, u32 CLIPX offset, u32 count} -> one entry appended when the
; child is a visible shape or text (directly or through use).
CC2_STYLE = 0
CC2_M     = ST_BYTES
CC2_OUT   = CC2_M + 48
CC2_ELEM  = CC2_OUT + 8
CC2_PST   = CC2_ELEM + 8
CC2_FRAME = CC2_PST + 8
svg_clip_child:
    push rbx
    push r12
    push r13
    sub rsp, CC2_FRAME
    mov [rsp + CC2_OUT], rcx
    mov [rsp + CC2_PST], rsi
    mov ebx, edi
    mov r12, rdx
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_CHARS
    je .out
    cmp eax, EL_USE
    jne .direct
    ; use: its target must be a shape or text
    mov edi, ebx
    lea rsi, [rsp + CC2_STYLE]
    mov rdx, [rsp + CC2_PST]
    call svg_cascade
    cmp dword [rsp + CC2_STYLE + ST_DISPLAY], 0
    jne .out
    lea rdi, [rsp + CC2_M]
    mov rsi, r12
    mov ecx, 6
.cpu:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cpu
    mov edi, ebx
    lea rsi, [rsp + CC2_M]
    call svg_apply_transform_attr
    mov edi, ebx
    lea rsi, [rsp + CC2_M]
    call svg_use_offset
    mov edi, ebx
    mov esi, A_HREF
    call attr_href
    cmp eax, -1
    je .out
    mov ebx, eax
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    lea r12, [rsp + CC2_M]
    lea rcx, [rsp + CC2_STYLE]
    mov [rsp + CC2_PST], rcx
    ; a style copy is needed: the target cascades from the use
    sub rsp, ST_BYTES
    mov edi, ebx
    lea rsi, [rsp]
    mov rdx, [rsp + ST_BYTES + CC2_PST]
    push rax
    call svg_cascade
    pop rax
    lea rdi, [rsp + ST_BYTES + CC2_STYLE]
    lea rsi, [rsp]
    mov ecx, ST_BYTES / 8
    rep movsq
    add rsp, ST_BYTES
    jmp .shape_kind
.direct:
    push rax
    mov edi, ebx
    lea rsi, [rsp + 8 + CC2_STYLE]
    mov rdx, [rsp + 8 + CC2_PST]
    call svg_cascade
    pop rax
.shape_kind:
    cmp dword [rsp + CC2_STYLE + ST_DISPLAY], 0
    jne .out
    cmp dword [rsp + CC2_STYLE + ST_VISIBLE], 0
    je .out
    cmp dword [rsp + CC2_STYLE + ST_CLIP], -1
    je .no_child_clip
    inc dword [r15 + SS_UNSUP]      ; clip-path on a clipPath child: ignored
.no_child_clip:
    mov r13d, eax
    ; entry transform = clip space * child transform
    lea rdi, [rsp + CC2_M]
    cmp rdi, r12
    je .m_ready
    mov rsi, r12
    mov ecx, 6
.cpm:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cpm
.m_ready:
    mov edi, ebx
    lea rsi, [rsp + CC2_M]
    call svg_apply_transform_attr
    cmp r13d, EL_TEXT
    je .text
    call pb_begin
    mov edi, ebx
    mov esi, r13d
    call svg_shape_build
    jc .out
    call pb_end
    test edx, edx
    jz .out
    xor ecx, ecx
    mov r8d, [rsp + CC2_STYLE + ST_CLIP_RULE]
    jmp .entry
.text:
    cmp qword [r15 + SS_FACES], 0
    je .text_unsup
    mov edi, ebx
    lea rsi, [rsp + CC2_STYLE]
    lea rdx, [rsp + CC2_M]
    mov ecx, 1                      ; clip mode: one path
    call svg_text
    test edx, edx
    jz .out
    mov ecx, SVG_CF_TEXT
    mov r8d, PATH_RULE_NONZERO
    jmp .entry
.text_unsup:
    inc dword [r15 + SS_UNSUP]
    jmp .out
.entry:
    ; eax = segments offset, edx = count, ecx = flags, r8d = rule
    mov r9, [rsp + CC2_OUT]
    mov r10d, [r9 + 8]              ; index
    inc dword [r9 + 8]
    imul r11d, r10d, CE_SIZE
    add r11d, [r9 + 0]
    add r11, [r15 + SS_TREE]
    mov qword [r11 + CE_PATH], 0
    mov qword [r11 + CE_XFORM], 0
    mov [r11 + CE_RULE], r8d
    mov dword [r11 + CE_RULE + 4], 0
    imul r11d, r10d, SVG_CLIPX_BYTES
    add r11d, [r9 + 4]
    add r11, [r15 + SS_TREE]
    mov qword [r11 + SVG_CLIPX_PATH + PATHREC_SEGS], 0
    mov [r11 + SVG_CLIPX_PATH + PATHREC_COUNT], edx
    mov dword [r11 + SVG_CLIPX_PATH + PATHREC_COUNT + 4], 0
    mov [r11 + SVG_CLIPX_SEGS], eax
    mov [r11 + SVG_CLIPX_FLAGS], ecx
    lea rdi, [r11 + SVG_CLIPX_LOCAL]
    lea rsi, [rsp + CC2_M]
    call m_to_f32
.out:
    add rsp, CC2_FRAME
    pop r13
    pop r12
    pop rbx
    ret

; edi = element, rsi = f64[6] M -> M = M * transform attribute (a malformed
; list is ignored).
svg_apply_transform_attr:
    push rbx
    sub rsp, 48
    mov rbx, rsi
    mov esi, A_TRANSFORM
    call attr_get
    jc .out
    mov rdx, rdi
    sub rdx, rsi
    lea rdi, [rsp]
    call v_transform
    jc .out
    mov rdi, rbx
    mov rsi, rbx
    lea rdx, [rsp]
    call m_mul
.out:
    add rsp, 48
    pop rbx
    ret

; edi = use element, rsi = f64[6] M -> M = M * translate(x, y).
svg_use_offset:
    push rbx
    push r12
    sub rsp, 24
    mov ebx, edi
    mov r12, rsi
    mov esi, A_X
    mov ecx, AX_X
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp], xmm0
    mov edi, ebx
    mov esi, A_Y
    mov ecx, AX_Y
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movapd xmm1, xmm0
    movsd xmm0, [rsp]
    mov rdi, r12
    call m_translate
    add rsp, 24
    pop r12
    pop rbx
    ret

; edi = element, esi = units attribute -> eax 1 for objectBoundingBox,
; 0 for userSpaceOnUse; the attribute's default (objectBoundingBox for
; gradientUnits, userSpaceOnUse for clipPathUnits) otherwise.
svg_units_obb:
    push rbx
    xor ebx, ebx
    cmp esi, A_GRADIENTUNITS
    jne @f
    mov ebx, 1
@@:
    call attr_get
    jc .default
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    V_IS 'objectboundingbox'
    jc .user
    mov eax, 1
    pop rbx
    ret
.user:
    V_IS 'userspaceonuse'
    jc .default
    xor eax, eax
    pop rbx
    ret
.default:
    mov eax, ebx
    pop rbx
    ret

; edi = first command, rsi = f64[6] user space, rdx = f64[4] out -> CF clear
; and the exact bounding box of the draw commands' paths from edi to the end
; in that user space (geometry only); CF set when there is none or it has
; no width or no height.
CB_INV   = 0
CB_M     = 48
CB_OUT   = 96
CB_X     = 104                          ; f64[6] command transform
CB_FRAME = 152
svg_cmds_bbox:
    push rbx
    push r12
    sub rsp, CB_FRAME
    mov ebx, edi
    mov [rsp + CB_OUT], rdx
    lea rdi, [rsp + CB_INV]
    call m_invert
    jc .none
    mov rdi, [rsp + CB_OUT]
    call svg_bbox_empty
.cmd:
    cmp ebx, [r15 + SS_NCMD]
    jae .check
    mov edi, ebx
    call svg_cmd_at
    mov r12, rax
    mov ecx, [r12 + SVG_CMD_KIND]
    cmp ecx, SVG_FILL
    je .draw
    cmp ecx, SVG_STROKE
    jne .next
.draw:
    lea rdi, [rsp + CB_X]
    lea rsi, [r12 + SVG_CMD_XFORM]
    call m_from_f32
    lea rdi, [rsp + CB_M]
    lea rsi, [rsp + CB_INV]
    lea rdx, [rsp + CB_X]
    call m_mul
    mov edi, [r12 + SVG_CMD_SEGS]
    add rdi, [r15 + SS_TREE]
    mov ecx, [r12 + SVG_CMD_NSEGS]
    lea rsi, [rsp + CB_M]
    mov rdx, [rsp + CB_OUT]
    call svg_segs_bbox
.next:
    inc ebx
    jmp .cmd
.check:
    mov rdx, [rsp + CB_OUT]
    movsd xmm0, [rdx + 16]
    subsd xmm0, [rdx + 0]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .none
    movsd xmm0, [rdx + 24]
    subsd xmm0, [rdx + 8]
    ucomisd xmm0, xmm1
    jbe .none
    add rsp, CB_FRAME
    pop r12
    pop rbx
    clc
    ret
.none:
    add rsp, CB_FRAME
    pop r12
    pop rbx
    stc
    ret

; edi = first command, rdx = f64[6] user space, xmm0 .. xmm3 = viewport
; rect x, y, w, h in that space -> the commands from edi wrapped in a
; rectangular clip.
VC_RECT  = 0                            ; SH frame
VC_CTM   = SH_FRAME
VC_START = SH_FRAME + 8
VC_FRAME2 = SH_FRAME + 16
svg_viewport_clip:
    push rbx
    sub rsp, VC_FRAME2
    mov [rsp + VC_START], edi
    mov [rsp + VC_CTM], rdx
    cmp edi, [r15 + SS_NCMD]
    jae .out
    movsd [rsp + SH_X], xmm0
    movsd [rsp + SH_Y], xmm1
    movsd [rsp + SH_W], xmm2
    movsd [rsp + SH_H], xmm3
    xorpd xmm0, xmm0
    movsd [rsp + SH_RX], xmm0
    movsd [rsp + SH_RY], xmm0
    call pb_begin
    lea rsi, [rsp]
    call svg_rect_path
    call pb_end
    mov ebx, eax                    ; segments
    mov edi, CE_SIZE
    mov esi, 16
    call svg_tree_alloc
    mov qword [rdx + CE_PATH], 0
    mov qword [rdx + CE_XFORM], 0
    mov qword [rdx + CE_RULE], PATH_RULE_NONZERO
    push rax
    mov edi, SVG_CLIPX_BYTES
    mov esi, 16
    call svg_tree_alloc
    mov qword [rdx + SVG_CLIPX_PATH + PATHREC_SEGS], 0
    mov qword [rdx + SVG_CLIPX_PATH + PATHREC_COUNT], 5
    mov [rdx + SVG_CLIPX_SEGS], ebx
    mov dword [rdx + SVG_CLIPX_FLAGS], 0
    mov rbx, rax                    ; CLIPX offset
    lea rdi, [rdx + SVG_CLIPX_LOCAL]
    mov rsi, [rsp + 8 + VC_CTM]
    call m_to_f32
    mov edi, [rsp + 8 + VC_START]
    call svg_cmd_insert
    pop rcx
    mov dword [rax + SVG_CMD_KIND], SVG_PUSH_CLIP
    mov dword [rax + SVG_CMD_ARG], 1
    mov [rax + SVG_CMD_SEGS], ecx
    mov [rax + SVG_CMD_NSEGS], ebx
    mov edi, SVG_POP_CLIP
    call svg_cmd_new
.out:
    add rsp, VC_FRAME2
    pop rbx
    ret

; ---- paint resolution -------------------------------------------------------------------------
; rdi = command (kind and segments set), rsi = paint slot, rdx = style,
; xmm0 = f64 opacity, rcx = f64[4] path-space bounding box (empty allowed)
; -> CF clear and SVG_CMD_PAINT / COLOR / GRAD set; CF set: paints nothing.
PT2_CMD   = 0
PT2_SLOT  = 8
PT2_STYLE = 16
PT2_OP    = 24
PT2_BOX   = 32
PT2_FRAME = 40
svg_paint_resolve:
    push rbx
    push r12
    sub rsp, PT2_FRAME
    mov [rsp + PT2_CMD], rdi
    mov [rsp + PT2_SLOT], rsi
    mov [rsp + PT2_STYLE], rdx
    movsd [rsp + PT2_OP], xmm0
    mov [rsp + PT2_BOX], rcx
    mov eax, [rsi + PS_KIND]
    mov ecx, [rsi + PS_COLOR]
.kind:
    cmp eax, PK_NONE
    je .none
    cmp eax, PK_COLOR
    je .color
    cmp eax, PK_CURRENT
    je .current
    cmp eax, PK_URL
    jne .none
    ; url: a gradient, else the fallback
    mov edi, [rsi + PS_REF]
    cmp edi, -1
    je .fallback
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_LINEARGRADIENT
    je .gradient
    cmp eax, EL_RADIALGRADIENT
    je .gradient
    cmp eax, EL_U_PATTERN
    jne .fallback
    inc dword [r15 + SS_UNSUP]
.fallback:
    mov rsi, [rsp + PT2_SLOT]
    mov eax, [rsi + PS_FB]
    mov ecx, [rsi + PS_FBC]
    cmp eax, PK_URL
    je .none
    jmp .kind
.current:
    mov rdx, [rsp + PT2_STYLE]
    mov ecx, [rdx + ST_COLOR]
.color:
    ; alpha = colour alpha * opacity
    mov eax, ecx
    shr eax, 24
    cvtsi2sd xmm0, eax
    mulsd xmm0, [rsp + PT2_OP]
    call v_clamp255
    test eax, eax
    jz .none
    shl eax, 24
    and ecx, 0x00FFFFFF
    or ecx, eax
    mov rdi, [rsp + PT2_CMD]
    mov dword [rdi + SVG_CMD_PAINT], BLEND_SRC_SOLID
    mov [rdi + SVG_CMD_COLOR], ecx
    jmp .ok
.gradient:
    mov rsi, [rsp + PT2_SLOT]
    mov edi, [rsi + PS_REF]
    mov rsi, [rsp + PT2_CMD]
    movsd xmm0, [rsp + PT2_OP]
    mov rdx, [rsp + PT2_BOX]
    mov rcx, [rsp + PT2_STYLE]
    call svg_gradient
    jc .none
.ok:
    add rsp, PT2_FRAME
    pop r12
    pop rbx
    clc
    ret
.none:
    add rsp, PT2_FRAME
    pop r12
    pop rbx
    stc
    ret

; ---- gradients ----------------------------------------------------------------------------------
GD_CHAIN  = 0                           ; u32[16] href chain, first = referenced
GD_N      = 64
GD_ELEM   = 68
GD_CMD    = 72
GD_OP     = 80
GD_BOX    = 88
GD_STYLE  = 96
GD_GEOM   = 104                         ; f64[6]
GD_M      = 152                         ; f64[6] gradient -> path space
GD_T      = 200                         ; f64[6]
GD_STOPS  = 248                         ; qword stop array (top scratch)
GD_NSTOP  = 256
GD_TOP    = 264
GD_OBB    = 272
GD_SG     = 276                         ; u32 tree offset
GD_VP     = 280                         ; f64 x2 saved viewport
GD_SSTYLE = 296                         ; ST_BYTES stop style
GD_FRAME  = GD_SSTYLE + ST_BYTES
GD_CHAIN_MAX = 16

; edi = gradient element, rsi = command, xmm0 = opacity, rdx = bounding box,
; rcx = style -> CF clear and the command's paint set (a gradient record, or
; SOLID for one stop / r = 0); CF set: paints nothing.
svg_gradient:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, GD_FRAME + 8
    mov rbp, rsp
    mov [rbp + GD_ELEM], edi
    mov [rbp + GD_CMD], rsi
    movsd [rbp + GD_OP], xmm0
    mov [rbp + GD_BOX], rdx
    mov [rbp + GD_STYLE], rcx
    mov rax, [r15 + SS_TOP]
    mov [rbp + GD_TOP], rax
    ; href chain (cycles end it)
    xor ebx, ebx
.chain:
    cmp edi, -1
    je .chained
    cmp ebx, GD_CHAIN_MAX
    jae .chained
    xor ecx, ecx
.seen:
    cmp ecx, ebx
    jae .add
    cmp [rbp + GD_CHAIN + rcx * 4], edi
    je .chained
    inc ecx
    jmp .seen
.add:
    push rdi
    call svg_elem
    pop rdi
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_LINEARGRADIENT
    je .grad_kind
    cmp eax, EL_RADIALGRADIENT
    jne .chained
.grad_kind:
    mov [rbp + GD_CHAIN + rbx * 4], edi
    inc ebx
    mov esi, A_HREF
    call attr_href
    mov edi, eax
    jmp .chain
.chained:
    mov [rbp + GD_N], ebx
    ; units
    mov esi, A_GRADIENTUNITS
    call .attr
    mov dword [rbp + GD_OBB], 1
    jc .units_default
    mov edi, r12d
    mov esi, A_GRADIENTUNITS
    call svg_units_obb
    mov [rbp + GD_OBB], eax
.units_default:
    cmp dword [rbp + GD_OBB], 0
    je .stops
    ; objectBoundingBox: a box without width or height paints nothing
    mov rdx, [rbp + GD_BOX]
    movsd xmm0, [rdx + 16]
    subsd xmm0, [rdx + 0]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .none
    movsd xmm0, [rdx + 24]
    subsd xmm0, [rdx + 8]
    ucomisd xmm0, xmm1
    jbe .none
.stops:
    ; the first chain element with stop children supplies the stops
    xor ebx, ebx
.stop_src:
    cmp ebx, [rbp + GD_N]
    jae .none                       ; no stops: paints nothing
    mov edi, [rbp + GD_CHAIN + rbx * 4]
    call svg_elem
    mov r12d, [rax + XE_FIRST]
    xor r13d, r13d
.stop_count:
    cmp r12d, -1
    je .stop_counted
    mov edi, r12d
    call svg_elem
    cmp word [rax + XE_KIND], EL_STOP
    jne .sc_next
    inc r13d
.sc_next:
    mov r12d, [rax + XE_NEXT]
    jmp .stop_count
.stop_counted:
    test r13d, r13d
    jnz .have_stops
    inc ebx
    jmp .stop_src
.have_stops:
    mov [rbp + GD_NSTOP], r13d
    mov edi, r13d
    shl edi, 3
    call svg_top_alloc
    mov [rbp + GD_STOPS], rax
    mov edi, [rbp + GD_CHAIN + rbx * 4]
    call svg_elem
    mov r12d, [rax + XE_FIRST]
    xor r13d, r13d
.stop:
    cmp r12d, -1
    je .stops_done
    mov edi, r12d
    call svg_elem
    mov ecx, [rax + XE_NEXT]
    push rcx
    cmp word [rax + XE_KIND], EL_STOP
    jne .stop_next
    call .one_stop
    inc r13d
.stop_next:
    pop r12
    jmp .stop
.stops_done:
    ; one stop, or a zero radius: the (last) stop colour
    cmp r13d, 1
    je .solid_last
    mov edi, [rbp + GD_CHAIN]
    call svg_elem
    cmp word [rax + XE_KIND], EL_RADIALGRADIENT
    je .radial
    ; linear: x1, y1, x2, y2 (0%, 0%, 100%, 0%)
    xor ebx, ebx
.lin:
    mov esi, [svg_lin_attrs + rbx * 4]
    movzx eax, byte [svg_lin_axes + rbx]
    movsd xmm0, [svg_lin_defaults + rbx * 8]
    cmp dword [rbp + GD_OBB], 0
    jne .lin_def
    ; userSpaceOnUse: the default fraction of the viewport axis
    lea rcx, [r15 + SS_VPW]
    lea rdx, [r15 + SS_VPH]
    cmp eax, AX_Y
    cmove rcx, rdx
    mulsd xmm0, [rcx]
.lin_def:
    call .length
    movsd [rbp + GD_GEOM + rbx * 8], xmm0
    inc ebx
    cmp ebx, 4
    jb .lin
    mov r13d, BLEND_SRC_LINEAR
    jmp .matrix
.radial:
    ; cx, cy, r (50%), fx = cx, fy = cy, fr (0%)
    xor ebx, ebx
.rad:
    cmp ebx, 3
    je .rad_f
    mov esi, [svg_rad_attrs + rbx * 4]
    movzx eax, byte [svg_rad_axes + rbx]
    movsd xmm0, [svg_f64_half_frac]
    cmp dword [rbp + GD_OBB], 0
    jne .rad_def
    ; userSpaceOnUse: 50% of the viewport axis
    push rax
    mov ecx, eax
    call .percent50
    pop rax
.rad_def:
    call .length
    movsd [rbp + GD_GEOM + 24 + rbx * 8], xmm0    ; cx, cy, r -> slots 3..5
    inc ebx
    jmp .rad
.rad_f:
    mov esi, A_FX
    mov eax, AX_X
    movsd xmm0, [rbp + GD_GEOM + 24]
    call .length
    movsd [rbp + GD_GEOM + 0], xmm0
    mov esi, A_FY
    mov eax, AX_Y
    movsd xmm0, [rbp + GD_GEOM + 32]
    call .length
    movsd [rbp + GD_GEOM + 8], xmm0
    mov esi, A_FR
    mov eax, AX_D
    xorpd xmm0, xmm0
    call .length
    movsd [rbp + GD_GEOM + 16], xmm0
    xorpd xmm1, xmm1
    movsd xmm0, [rbp + GD_GEOM + 40]
    ucomisd xmm0, xmm1
    jb .none                        ; negative r: error, nothing painted
    je .solid_last                  ; r = 0: the last stop colour
    ucomisd xmm1, [rbp + GD_GEOM + 16]
    ja .none                        ; negative fr
    mov r13d, BLEND_SRC_RADIAL
.matrix:
    ; gradient -> path space: bbox matrix (objectBoundingBox) * gradientTransform
    lea rdi, [rbp + GD_M]
    call m_identity
    cmp dword [rbp + GD_OBB], 0
    je .gt
    mov rdx, [rbp + GD_BOX]
    lea rdi, [rbp + GD_M]
    movsd xmm0, [rdx + 0]
    movsd xmm1, [rdx + 8]
    call m_translate
    mov rdx, [rbp + GD_BOX]
    movsd xmm0, [rdx + 16]
    subsd xmm0, [rdx + 0]
    movsd xmm1, [rdx + 24]
    subsd xmm1, [rdx + 8]
    lea rdi, [rbp + GD_M]
    call m_scale
.gt:
    mov esi, A_GRADIENTTRANSFORM
    call .attr
    jc .record
    mov rdx, rdi
    sub rdx, rsi
    lea rdi, [rbp + GD_T]
    call v_transform
    jc .record
    lea rdi, [rbp + GD_M]
    mov rsi, rdi
    lea rdx, [rbp + GD_T]
    call m_mul
.record:
    mov edi, SVG_GRAD_BYTES
    mov esi, 16
    call svg_tree_alloc
    mov [rbp + GD_SG], eax
    mov rbx, rdx
    mov rdi, rbx
    mov rsi, [rbp + GD_STOPS]
    mov edx, [rbp + GD_NSTOP]
    mov ecx, GRADIENT_SRGB
    call gradient_build
    test eax, eax
    jnz .none
    ; extend
    mov esi, A_SPREADMETHOD
    call .attr
    mov dword [rbx + GR_EXTEND], PAINT_EXTEND_PAD
    mov dword [rbx + GR_EXTEND + 4], 0
    jc .extended
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    V_IS 'reflect'
    jc .sp_repeat
    mov dword [rbx + GR_EXTEND], PAINT_EXTEND_REFLECT
    jmp .extended
.sp_repeat:
    V_IS 'repeat'
    jc .extended
    mov dword [rbx + GR_EXTEND], PAINT_EXTEND_REPEAT
.extended:
    xor ecx, ecx
.geom:
    cvtsd2ss xmm0, [rbp + GD_GEOM + rcx * 8]
    movss [rbx + GR_GEOM + rcx * 4], xmm0
    inc ecx
    cmp ecx, 6
    jb .geom
    cmp r13d, BLEND_SRC_LINEAR
    jne .inv
    mov qword [rbx + GR_GEOM + 16], 0
.inv:
    ; GR_INV is written by svg_paint
    lea rdi, [rbx + SVG_GRAD_XFORM]
    lea rsi, [rbp + GD_M]
    call m_to_f32
    movsd xmm0, [rbp + GD_OP]
    mulsd xmm0, [svg_f64_255]
    call v_clamp255
    test eax, eax
    jz .none
    shl eax, 24
    mov rdi, [rbp + GD_CMD]
    mov [rdi + SVG_CMD_PAINT], r13d
    mov [rdi + SVG_CMD_COLOR], eax
    mov eax, [rbp + GD_SG]
    mov [rdi + SVG_CMD_GRAD], eax
    jmp .ok
.solid_last:
    ; colour of the last stop (straight ARGB), alpha * opacity
    mov rsi, [rbp + GD_STOPS]
    mov ecx, [rbp + GD_NSTOP]
    dec ecx
    mov ecx, [rsi + rcx * 8 + 4]
    mov eax, ecx
    shr eax, 24
    cvtsi2sd xmm0, eax
    mulsd xmm0, [rbp + GD_OP]
    call v_clamp255
    test eax, eax
    jz .none
    shl eax, 24
    and ecx, 0x00FFFFFF
    or ecx, eax
    mov rdi, [rbp + GD_CMD]
    mov dword [rdi + SVG_CMD_PAINT], BLEND_SRC_SOLID
    mov [rdi + SVG_CMD_COLOR], ecx
.ok:
    mov rax, [rbp + GD_TOP]
    mov [r15 + SS_TOP], rax
    add rsp, GD_FRAME + 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    clc
    ret
.none:
    mov rax, [rbp + GD_TOP]
    mov [r15 + SS_TOP], rax
    add rsp, GD_FRAME + 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    stc
    ret
; esi = attribute -> CF clear, rsi / rdi = its value on the first chain
; element that has it, r12d = that element
.attr:
    xor ecx, ecx
.attr_loop:
    cmp ecx, [rbp + GD_N]
    jae .attr_none
    mov edi, [rbp + GD_CHAIN + rcx * 4]
    push rcx
    push rsi
    mov r12d, edi
    call attr_get
    pop rcx                         ; attribute id
    pop rdx                         ; chain index
    jnc .attr_hit
    mov esi, ecx
    lea ecx, [rdx + 1]
    jmp .attr_loop
.attr_hit:
    ret
.attr_none:
    stc
    ret
; esi = attribute, eax = AX_* (AX_FRAC under objectBoundingBox), xmm0 =
; default -> xmm0 = the chain's value
.length:
    push rbx
    sub rsp, 16
    movsd [rsp], xmm0
    mov ebx, eax
    cmp dword [rbp + GD_OBB], 0
    je .len_axis
    mov ebx, AX_FRAC
.len_axis:
    call .attr
    jc .len_default
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    mov ecx, ebx
    call v_length
    jc .len_default
    cmp rsi, rdi
    jne .len_default
    add rsp, 16
    pop rbx
    ret
.len_default:
    movsd xmm0, [rsp]
    add rsp, 16
    pop rbx
    ret
; ecx = AX_X / AX_Y / AX_D -> xmm0 = 50% of that viewport measure
.percent50:
    movsd xmm0, [svg_f64_half]
    cmp ecx, AX_X
    jne .p_y
    mulsd xmm0, [r15 + SS_VPW]
    ret
.p_y:
    cmp ecx, AX_Y
    jne .p_d
    mulsd xmm0, [r15 + SS_VPH]
    ret
.p_d:
    movsd xmm1, [r15 + SS_VPW]
    mulsd xmm1, xmm1
    movsd xmm2, [r15 + SS_VPH]
    mulsd xmm2, xmm2
    addsd xmm1, xmm2
    mulsd xmm1, [svg_f64_half]
    sqrtsd xmm1, xmm1
    mulsd xmm0, xmm1
    ret
; r12d = stop element, r13d = its index -> stop r13d written (offset
; clamped to [0, 1]; colour from stop-color / stop-opacity)
.one_stop:
    push rbx
    sub rsp, 16
    mov edi, r12d
    lea rsi, [rbp + GD_SSTYLE]
    call svg_cascade_chain
    xorpd xmm0, xmm0
    movsd [rsp], xmm0
    mov edi, r12d
    mov esi, A_OFFSET
    call attr_get
    jc .os_offset
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    call v_number
    jc .os_offset
    cmp rsi, rdi
    je .os_num
    cmp byte [rsi], '%'
    jne .os_offset
    mulsd xmm0, [svg_f64_hundredth]
.os_num:
    maxsd xmm0, [svg_f64_zero]
    minsd xmm0, [svg_f64_one]
    movsd [rsp], xmm0
.os_offset:
    mov rdx, [rbp + GD_STOPS]
    cvtsd2ss xmm0, [rsp]
    movss [rdx + r13 * 8], xmm0
    lea rbx, [rbp + GD_SSTYLE]
    mov ecx, [rbx + ST_STOPC]
    cmp dword [rbx + ST_STOPC_KIND], PK_CURRENT
    jne .os_color
    mov ecx, [rbx + ST_COLOR]
.os_color:
    mov eax, ecx
    shr eax, 24
    cvtsi2sd xmm0, eax
    cvtss2sd xmm1, [rbx + ST_STOP_OP]
    mulsd xmm0, xmm1
    call v_clamp255
    shl eax, 24
    and ecx, 0x00FFFFFF
    or ecx, eax
    mov rdx, [rbp + GD_STOPS]
    mov [rdx + r13 * 8 + 4], ecx
    add rsp, 16
    pop rbx
    ret

; ---- element walk ------------------------------------------------------------------------------
RE_STYLE = 0                            ; ST_BYTES computed style
RE_CTM   = ST_BYTES                     ; f64[6] user space (transform applied)
RE_ELEM  = RE_CTM + 48
RE_KIND  = RE_ELEM + 4
RE_PST   = RE_ELEM + 8
RE_PCTM  = RE_PST + 8
RE_START = RE_PCTM + 8
RE_FRAME = RE_START + 8

; edi = element, rsi = parent style, rdx = parent f64[6] user space -> its
; commands appended (unrendered elements append nothing).
svg_render:
    push rbx
    push r12
    sub rsp, RE_FRAME
    mov [rsp + RE_ELEM], edi
    mov [rsp + RE_PST], rsi
    mov [rsp + RE_PCTM], rdx
    inc dword [r15 + SS_DEPTH]
    cmp dword [r15 + SS_DEPTH], SVG_MAX_NEST
    ja svg_depth
    call svg_elem
    mov rbx, rax
    movzx eax, word [rbx + XE_KIND]
    mov [rsp + RE_KIND], eax
    cmp eax, EL_CHARS
    je .out
    cmp eax, EL_FOREIGN
    je .out
    cmp eax, EL_UNSUPPORTED
    jb .known
    inc dword [r15 + SS_UNSUP]
    jmp .out
.known:
    bt [svg_render_kinds], eax      ; rendered directly (not defs, paint
    jnc .out                        ; servers, clipPath, symbol, metadata)
    test word [rbx + XE_FLAGS], XEF_ACTIVE
    jnz .out                        ; use cycle
    or word [rbx + XE_FLAGS], XEF_ACTIVE
    mov edi, [rsp + RE_ELEM]
    lea rsi, [rsp + RE_STYLE]
    mov rdx, [rsp + RE_PST]
    call svg_cascade
    cmp dword [rsp + RE_STYLE + ST_DISPLAY], 0
    jne .done
    ; user space = parent * transform
    mov rsi, [rsp + RE_PCTM]
    lea rdi, [rsp + RE_CTM]
    mov ecx, 6
.cp:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cp
    mov edi, [rsp + RE_ELEM]
    lea rsi, [rsp + RE_CTM]
    call svg_apply_transform_attr
    mov eax, [r15 + SS_NCMD]
    mov [rsp + RE_START], eax
    mov eax, [rsp + RE_KIND]
    mov edi, [rsp + RE_ELEM]
    lea rsi, [rsp + RE_STYLE]
    lea rdx, [rsp + RE_CTM]
    cmp eax, EL_G
    je .group
    cmp eax, EL_A
    je .group
    cmp eax, EL_SWITCH
    je .switch
    cmp eax, EL_SVG
    je .svg
    cmp eax, EL_USE
    je .use
    cmp eax, EL_TEXT
    je .text
    mov ecx, eax
    xchg rdx, rcx                   ; svg_shape_draw(edi, esi=kind, rdx=style, rcx=ctm)
    mov rdx, rsi
    mov esi, eax
    call svg_shape_draw
    jmp .finish
.group:
    call svg_children
    jmp .finish
.switch:
    call svg_switch
    jmp .finish
.svg:
    mov ecx, -1
    call svg_nested
    jmp .finish
.use:
    call svg_use
    jmp .finish
.text:
    cmp qword [r15 + SS_FACES], 0
    je .text_unsup
    xor ecx, ecx
    call svg_text
    jmp .finish
.text_unsup:
    inc dword [r15 + SS_UNSUP]
.finish:
    mov edi, [rsp + RE_START]
    lea rsi, [rsp + RE_STYLE]
    lea rdx, [rsp + RE_CTM]
    call svg_group_end
.done:
    mov edi, [rsp + RE_ELEM]
    call svg_elem
    and word [rax + XE_FLAGS], not XEF_ACTIVE
.out:
    dec dword [r15 + SS_DEPTH]
    add rsp, RE_FRAME
    pop r12
    pop rbx
    ret

; edi = element, rsi = its style, rdx = its user space -> every child
; rendered in order.
svg_children:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov r13, rdx
    call svg_elem
    mov ebx, [rax + XE_FIRST]
.child:
    cmp ebx, -1
    je .done
    mov edi, ebx
    mov rsi, r12
    mov rdx, r13
    call svg_render
    mov edi, ebx
    call svg_elem
    mov ebx, [rax + XE_NEXT]
    jmp .child
.done:
    pop r13
    pop r12
    pop rbx
    ret

; switch: the first direct child element whose conditional processing
; attributes evaluate true (SVG 2 §5.7: requiredExtensions lists no
; supported extension, so any value fails; systemLanguage must name
; English) is rendered.
svg_switch:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov r13, rdx
    call svg_elem
    mov ebx, [rax + XE_FIRST]
.child:
    cmp ebx, -1
    je .done
    mov edi, ebx
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_CHARS
    je .next
    cmp eax, EL_FOREIGN
    je .next
    mov edi, ebx
    mov esi, A_REQUIREDEXTENSIONS
    call attr_get
    jnc .next
    mov edi, ebx
    mov esi, A_SYSTEMLANGUAGE
    call attr_get
    jc .take
    call svg_lang_en
    jc .next
.take:
    mov edi, ebx
    mov rsi, r12
    mov rdx, r13
    call svg_render
    jmp .done
.next:
    mov edi, ebx
    call svg_elem
    mov ebx, [rax + XE_NEXT]
    jmp .child
.done:
    pop r13
    pop r12
    pop rbx
    ret

; rsi / rdi = systemLanguage list -> CF clear when an entry is "en" or
; starts with "en-" (case-insensitive).
svg_lang_en:
.entry:
    call v_comma_ws
    cmp rsi, rdi
    jae .no
    mov rax, rdi
    sub rax, rsi
    cmp rax, 2
    jb .skip
    mov al, [rsi]
    or al, 0x20
    cmp al, 'e'
    jne .skip
    mov al, [rsi + 1]
    or al, 0x20
    cmp al, 'n'
    jne .skip
    lea rcx, [rsi + 2]
    cmp rcx, rdi
    je .yes
    mov al, [rcx]
    cmp al, '-'
    je .yes
    cmp al, ','
    je .yes
    cmp al, ' '
    je .yes
.skip:
    cmp rsi, rdi
    jae .no
    cmp byte [rsi], ','
    je .entry
    inc rsi
    jmp .skip
.yes:
    clc
    ret
.no:
    stc
    ret

; edi = element, esi = EL_* -> CF clear and its path built into the open
; path (pb_begin by the caller); CF set for elements that are not basic
; shapes or paths, or shapes that render nothing.
svg_shape_build:
    cmp esi, EL_PATH
    je .path
    cmp esi, EL_RECT
    je svg_shape_rect
    cmp esi, EL_CIRCLE
    je .ellipse
    cmp esi, EL_ELLIPSE
    je .ellipse
    cmp esi, EL_LINE
    je .line
    cmp esi, EL_POLYLINE
    je .polyline
    cmp esi, EL_POLYGON
    je .polygon
    stc
    ret
.ellipse:
    jmp svg_shape_ellipse
.line:
    call svg_shape_line
    clc
    ret
.polyline:
    xor esi, esi
    call svg_shape_poly
    clc
    ret
.polygon:
    mov esi, 1
    call svg_shape_poly
    clc
    ret
.path:
    mov esi, A_D
    call attr_get
    jc .no
    call svg_path_data
    clc
    ret
.no:
    stc
    ret

; edi = element, esi = kind, rdx = style, rcx = f64[6] user space -> the
; fill and stroke commands of a basic shape or path.
SD_STYLE = 0
SD_CTM   = 8
SD_KIND  = 16
SD_SEGS  = 20
SD_N     = 24
SD_BOX   = 32                           ; f64[4]
SD_FRAME = 64
svg_shape_draw:
    push rbx
    push r12
    sub rsp, SD_FRAME
    mov [rsp + SD_STYLE], rdx
    mov [rsp + SD_CTM], rcx
    mov [rsp + SD_KIND], esi
    push rdi
    push rsi
    call pb_begin
    pop rsi
    pop rdi
    call svg_shape_build
    jc .out
    call pb_end
    test edx, edx
    jz .out
    mov [rsp + SD_SEGS], eax
    mov [rsp + SD_N], edx
    mov rbx, [rsp + SD_STYLE]
    cmp dword [rbx + ST_VISIBLE], 0
    je .out
    lea rdi, [rsp + SD_BOX]
    call svg_bbox_empty
    mov edi, [rsp + SD_SEGS]
    add rdi, [r15 + SS_TREE]
    mov ecx, [rsp + SD_N]
    xor esi, esi
    lea rdx, [rsp + SD_BOX]
    call svg_segs_bbox
    cmp dword [rsp + SD_KIND], EL_LINE
    je .stroke
    ; fill
    mov edi, SVG_FILL
    call .new
    mov ecx, [rbx + ST_FILL_RULE]
    mov [r12 + SVG_CMD_ARG], ecx
    mov rdi, r12
    lea rsi, [rbx + ST_FILL]
    mov rdx, rbx
    cvtss2sd xmm0, [rbx + ST_FILL_OP]
    lea rcx, [rsp + SD_BOX]
    call svg_paint_resolve
    jnc .stroke
    dec dword [r15 + SS_NCMD]
.stroke:
    movss xmm0, [rbx + ST_SW]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .out
    mov edi, SVG_STROKE
    call .new
    mov rdi, r12
    lea rsi, [rbx + ST_STROKE]
    mov rdx, rbx
    cvtss2sd xmm0, [rbx + ST_STROKE_OP]
    lea rcx, [rsp + SD_BOX]
    call svg_paint_resolve
    jc .no_stroke
    call svg_stroke_record
    mov [r12 + SVG_CMD_STROKE], eax
    jmp .out
.no_stroke:
    dec dword [r15 + SS_NCMD]
.out:
    add rsp, SD_FRAME
    pop r12
    pop rbx
    ret
; edi = kind -> r12 = a command over the shape's path in its user space
.new:
    call svg_cmd_new
    mov r12, rax
    lea rdi, [r12 + SVG_CMD_XFORM]
    mov rsi, [rsp + 8 + SD_CTM]
    call m_to_f32
    mov eax, [rsp + 8 + SD_SEGS]
    mov [r12 + SVG_CMD_SEGS], eax
    mov eax, [rsp + 8 + SD_N]
    mov [r12 + SVG_CMD_NSEGS], eax
    ret

; rbx = style -> eax tree offset of its STK record (tolerance 0.25: the
; renderer sets its own per transform).
svg_stroke_record:
    mov edi, STK_SIZE
    mov esi, 16
    call svg_tree_alloc
    mov ecx, [rbx + ST_SW]
    mov [rdx + STK_WIDTH], ecx
    mov ecx, [rbx + ST_JOIN]
    mov [rdx + STK_JOIN], ecx
    mov ecx, [rbx + ST_CAP]
    mov [rdx + STK_CAP], ecx
    mov ecx, [rbx + ST_MITER]
    mov [rdx + STK_MITER], ecx
    mov dword [rdx + STK_TOLERANCE], 0x3E800000      ; 0.25f
    mov ecx, [rbx + ST_DASH_N]
    mov [rdx + STK_DASH_COUNT], ecx
    mov ecx, [rbx + ST_DASH_PHASE]
    mov [rdx + STK_DASH_OFFSET], ecx
    mov dword [rdx + STK_DASH_OFFSET + 4], 0
    mov ecx, [rbx + ST_DASH_OFF]
    cmp dword [rbx + ST_DASH_N], 0
    jne @f
    xor ecx, ecx
@@:
    mov [rdx + STK_DASH], rcx
    ret

; ---- use, symbol and nested viewports -----------------------------------------------------------
US_STYLE = 0                            ; ST_BYTES target / symbol style
US_M     = ST_BYTES                     ; f64[6]
US_USE   = US_M + 48
US_TGT   = US_USE + 4
US_PST   = US_TGT + 4
US_FRAME = US_PST + 8
; edi = use element, rsi = its style, rdx = its user space -> the referenced
; element rendered at translate(x, y).
svg_use:
    push rbx
    sub rsp, US_FRAME
    mov [rsp + US_USE], edi
    mov [rsp + US_PST], rsi
    mov rsi, rdx
    lea rdi, [rsp + US_M]
    mov ecx, 6
.cp:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cp
    mov edi, [rsp + US_USE]
    lea rsi, [rsp + US_M]
    call svg_use_offset
    mov edi, [rsp + US_USE]
    mov esi, A_HREF
    call attr_href
    cmp eax, -1
    je .out
    mov [rsp + US_TGT], eax
    mov edi, eax
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_SYMBOL
    je .symbol
    cmp eax, EL_SVG
    je .svg
    mov edi, [rsp + US_TGT]
    mov rsi, [rsp + US_PST]
    lea rdx, [rsp + US_M]
    call svg_render
    jmp .out
.svg:
    ; a referenced svg: rendered as a nested viewport sized by the use
    mov edi, [rsp + US_TGT]
    call svg_elem
    test word [rax + XE_FLAGS], XEF_ACTIVE
    jnz .out
    or word [rax + XE_FLAGS], XEF_ACTIVE
    mov edi, [rsp + US_TGT]
    lea rsi, [rsp + US_STYLE]
    mov rdx, [rsp + US_PST]
    call svg_cascade
    cmp dword [rsp + US_STYLE + ST_DISPLAY], 0
    jne .unmark
    mov edi, [rsp + US_TGT]
    lea rsi, [rsp + US_M]
    call svg_apply_transform_attr
    mov eax, [r15 + SS_NCMD]
    push rax
    push rax
    mov edi, [rsp + 16 + US_TGT]
    lea rsi, [rsp + 16 + US_STYLE]
    lea rdx, [rsp + 16 + US_M]
    mov ecx, [rsp + 16 + US_USE]
    call svg_nested
    pop rdi
    pop rax
    lea rsi, [rsp + US_STYLE]
    lea rdx, [rsp + US_M]
    call svg_group_end
    jmp .unmark
.symbol:
    mov edi, [rsp + US_TGT]
    call svg_elem
    test word [rax + XE_FLAGS], XEF_ACTIVE
    jnz .out
    or word [rax + XE_FLAGS], XEF_ACTIVE
    mov edi, [rsp + US_TGT]
    lea rsi, [rsp + US_STYLE]
    mov rdx, [rsp + US_PST]
    call svg_cascade
    cmp dword [rsp + US_STYLE + ST_DISPLAY], 0
    jne .unmark
    mov eax, [r15 + SS_NCMD]
    push rax
    push rax
    mov edi, [rsp + 16 + US_TGT]
    lea rsi, [rsp + 16 + US_STYLE]
    lea rdx, [rsp + 16 + US_M]
    mov ecx, [rsp + 16 + US_USE]
    call svg_nested
    pop rdi
    pop rax
    lea rsi, [rsp + US_STYLE]
    lea rdx, [rsp + US_M]
    call svg_group_end
.unmark:
    mov edi, [rsp + US_TGT]
    call svg_elem
    and word [rax + XE_FLAGS], not XEF_ACTIVE
.out:
    add rsp, US_FRAME
    pop rbx
    ret

; edi = svg or symbol element, rsi = its style, rdx = f64[6] user space of
; its parent (svg: transform included), ecx = referencing use or -1 -> a
; new viewport (x, y, width, height; use width / height win; default 100%)
; with its viewBox / preserveAspectRatio, children rendered inside, clipped
; to the viewport unless overflow is visible (SVG 2 §5.6, §8.2).
NV_RECT  = 0                            ; f64 x, y, w, h
NV_VB    = 32                           ; f64[4]
NV_M     = 64                           ; f64[6] content space
NV_VPW   = 112                          ; saved viewport
NV_VPH   = 120
NV_ELEM  = 128
NV_USE   = 132
NV_STYLE = 136
NV_CTM   = 144
NV_START = 152
NV_PAR   = 156
NV_FRAME = 160
svg_nested:
    push rbx
    sub rsp, NV_FRAME
    mov [rsp + NV_ELEM], edi
    mov [rsp + NV_USE], ecx
    mov [rsp + NV_STYLE], rsi
    mov [rsp + NV_CTM], rdx
    mov ebx, edi
    ; x, y (symbol: 0, 0)
    xorpd xmm0, xmm0
    movsd [rsp + NV_RECT + 0], xmm0
    movsd [rsp + NV_RECT + 8], xmm0
    call svg_elem
    cmp word [rax + XE_KIND], EL_SYMBOL
    je .size
    mov edi, ebx
    mov esi, A_X
    mov ecx, AX_X
    call attr_length
    jc @f
    movsd [rsp + NV_RECT + 0], xmm0
@@:
    mov edi, ebx
    mov esi, A_Y
    mov ecx, AX_Y
    call attr_length
    jc .size
    movsd [rsp + NV_RECT + 8], xmm0
.size:
    xor ecx, ecx
.dim:
    push rcx
    movsd xmm0, [r15 + SS_VPW + rcx * 8]     ; 100%
    movsd [rsp + 8 + NV_RECT + 16 + rcx * 8], xmm0
    lea rax, [svg_wh_attrs]
    movzx esi, byte [rax + rcx]
    mov edi, [rsp + 8 + NV_USE]
    cmp edi, -1
    je .own
    push rsi
    call attr_length
    pop rsi
    mov rcx, [rsp]
    jnc .dim_set
.own:
    mov edi, ebx
    call attr_length
    mov rcx, [rsp]
    jc .dim_next
.dim_set:
    movsd [rsp + 8 + NV_RECT + 16 + rcx * 8], xmm0
.dim_next:
    pop rcx
    inc ecx
    cmp ecx, 2
    jb .dim
    ; attr_length's axis for height
    xorpd xmm1, xmm1
    movsd xmm0, [rsp + NV_RECT + 16]
    ucomisd xmm0, xmm1
    jbe .out
    movsd xmm0, [rsp + NV_RECT + 24]
    ucomisd xmm0, xmm1
    jbe .out
    ; content space
    mov rsi, [rsp + NV_CTM]
    lea rdi, [rsp + NV_M]
    mov ecx, 6
.cp:
    movsd xmm0, [rsi + rcx * 8 - 8]
    movsd [rdi + rcx * 8 - 8], xmm0
    loop .cp
    mov rax, [r15 + SS_VPW]
    mov [rsp + NV_VPW], rax
    mov rax, [r15 + SS_VPH]
    mov [rsp + NV_VPH], rax
    mov edi, ebx
    lea rsi, [rsp + NV_VB]
    call v_viewbox
    cmp eax, 2
    je .out                         ; zero-sized viewBox: nothing rendered
    test eax, eax
    jz .no_vb
    mov edi, ebx
    call v_par
    mov ecx, eax
    sub rsp, 48
    lea rdi, [rsp]
    lea rsi, [rsp + 48 + NV_VB]
    lea rdx, [rsp + 48 + NV_RECT]
    call v_viewport_xform
    lea rdi, [rsp + 48 + NV_M]
    mov rsi, rdi
    lea rdx, [rsp]
    call m_mul
    add rsp, 48
    mov rax, [rsp + NV_VB + 16]
    mov [r15 + SS_VPW], rax
    mov rax, [rsp + NV_VB + 24]
    mov [r15 + SS_VPH], rax
    jmp .content
.no_vb:
    lea rdi, [rsp + NV_M]
    movsd xmm0, [rsp + NV_RECT + 0]
    movsd xmm1, [rsp + NV_RECT + 8]
    call m_translate
    mov rax, [rsp + NV_RECT + 16]
    mov [r15 + SS_VPW], rax
    mov rax, [rsp + NV_RECT + 24]
    mov [r15 + SS_VPH], rax
.content:
    mov eax, [r15 + SS_NCMD]
    mov [rsp + NV_START], eax
    mov edi, ebx
    mov rsi, [rsp + NV_STYLE]
    lea rdx, [rsp + NV_M]
    call svg_children
    mov rax, [rsp + NV_VPW]
    mov [r15 + SS_VPW], rax
    mov rax, [rsp + NV_VPH]
    mov [r15 + SS_VPH], rax
    mov rsi, [rsp + NV_STYLE]
    cmp dword [rsi + ST_OVERFLOW], 0
    jne .out
    mov edi, [rsp + NV_START]
    mov rdx, [rsp + NV_CTM]
    movsd xmm0, [rsp + NV_RECT + 0]
    movsd xmm1, [rsp + NV_RECT + 8]
    movsd xmm2, [rsp + NV_RECT + 16]
    movsd xmm3, [rsp + NV_RECT + 24]
    call svg_viewport_clip
.out:
    add rsp, NV_FRAME
    pop rbx
    ret

; ---- document ---------------------------------------------------------------------------------
BD_PST   = 0                            ; ST_BYTES initial style
BD_STYLE = ST_BYTES                     ; ST_BYTES root style
BD_CTM   = 2 * ST_BYTES                 ; f64[6]
BD_VB    = BD_CTM + 48                  ; f64[4]
BD_RECT  = BD_VB + 32                   ; f64 0, 0, w, h
BD_FRAME = BD_RECT + 32 + 8
svg_build:
    push rbx
    sub rsp, BD_FRAME
    mov rax, [r15 + SS_BOT]
    mov [r15 + SS_CMDS], rax
    mov dword [r15 + SS_NCMD], 0
    mov dword [r15 + SS_DEPTH], 0
    ; the outline record for text
    cmp qword [r15 + SS_FACES], 0
    je .no_text
    mov edi, FONT_WORK_SIZE
    call svg_top_alloc
    mov [r15 + SS_FWORK], rax
    mov rdi, rax
    mov esi, FONT_WORK_SIZE
    call font_work_init
    test eax, eax
    jnz svg_budget
.no_text:
    lea rdi, [rsp + BD_PST]
    call svg_style_init
    mov rax, [svg_f64_100]
    mov [r15 + SS_VPW], rax
    mov [r15 + SS_VPH], rax
    mov ebx, [r15 + SS_ROOT]
    mov edi, ebx
    lea rsi, [rsp + BD_STYLE]
    lea rdx, [rsp + BD_PST]
    call svg_cascade
    ; intrinsic size: width / height (percentages of the viewBox size, or
    ; of 100 without one), else the viewBox size, else 100 x 100
    mov edi, ebx
    lea rsi, [rsp + BD_VB]
    call v_viewbox
    mov [rsp + BD_FRAME - 8], eax
    test eax, eax
    jz .sized_vp
    mov rax, [rsp + BD_VB + 16]
    mov [r15 + SS_VPW], rax
    mov rax, [rsp + BD_VB + 24]
    mov [r15 + SS_VPH], rax
.sized_vp:
    mov rax, [r15 + SS_VPW]
    mov [rsp + BD_RECT + 16], rax
    mov rax, [r15 + SS_VPH]
    mov [rsp + BD_RECT + 24], rax
    mov edi, ebx
    mov esi, A_WIDTH
    mov ecx, AX_X
    call attr_length
    jc @f
    movsd [rsp + BD_RECT + 16], xmm0
@@:
    mov edi, ebx
    mov esi, A_HEIGHT
    mov ecx, AX_Y
    call attr_length
    jc @f
    movsd [rsp + BD_RECT + 24], xmm0
@@:
    xorpd xmm0, xmm0
    movsd [rsp + BD_RECT + 0], xmm0
    movsd [rsp + BD_RECT + 8], xmm0
    movsd xmm0, [rsp + BD_RECT + 16]
    movsd [r15 + SS_WIDTH], xmm0
    movsd xmm1, [rsp + BD_RECT + 24]
    movsd [r15 + SS_HEIGHT], xmm1
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .empty
    ucomisd xmm1, xmm2
    jbe .empty
    cmp dword [rsp + BD_STYLE + ST_DISPLAY], 0
    jne .out
    cmp dword [rsp + BD_FRAME - 8], 2
    je .out
    lea rdi, [rsp + BD_CTM]
    call m_identity
    cmp dword [rsp + BD_FRAME - 8], 0
    je .ctm
    mov edi, ebx
    call v_par
    mov ecx, eax
    lea rdi, [rsp + BD_CTM]
    lea rsi, [rsp + BD_VB]
    lea rdx, [rsp + BD_RECT]
    call v_viewport_xform
    jmp .content
.ctm:
    mov rax, [rsp + BD_RECT + 16]
    mov [r15 + SS_VPW], rax
    mov rax, [rsp + BD_RECT + 24]
    mov [r15 + SS_VPH], rax
.content:
    mov edi, ebx
    lea rsi, [rsp + BD_CTM]
    call svg_apply_transform_attr
    mov edi, ebx
    lea rsi, [rsp + BD_STYLE]
    lea rdx, [rsp + BD_CTM]
    call svg_children
    xor edi, edi
    lea rsi, [rsp + BD_STYLE]
    lea rdx, [rsp + BD_CTM]
    call svg_group_end
    jmp .out
.empty:
    xorpd xmm0, xmm0
    movsd [r15 + SS_WIDTH], xmm0
    movsd [r15 + SS_HEIGHT], xmm0
.out:
    add rsp, BD_FRAME
    pop rbx
    ret

; Commands copied behind the pools, group nesting checked, header written.
svg_finish:
    ; nesting
    xor ecx, ecx
    xor edx, edx                    ; depth
    mov rsi, [r15 + SS_CMDS]
.depth:
    cmp ecx, [r15 + SS_NCMD]
    jae .depth_ok
    mov eax, ecx
    shl rax, 6
    mov eax, [rsi + rax + SVG_CMD_KIND]
    cmp eax, SVG_PUSH_CLIP
    je .push
    cmp eax, SVG_PUSH_LAYER
    je .push
    cmp eax, SVG_POP_CLIP
    je .pop
    cmp eax, SVG_POP_LAYER
    jne .next
.pop:
    dec edx
    jmp .next
.push:
    inc edx
    cmp edx, SVG_MAX_GROUPS
    ja svg_depth
.next:
    inc ecx
    jmp .depth
.depth_ok:
    mov edi, [r15 + SS_NCMD]
    shl edi, 6
    mov esi, 16
    call svg_tree_alloc
    mov rbx, rax
    mov rdi, rdx
    mov rsi, [r15 + SS_CMDS]
    mov ecx, [r15 + SS_NCMD]
    shl ecx, 6
    rep movsb
    mov rdi, [r15 + SS_TREE]
    mov rax, [r15 + SS_TUSED]
    mov [rdi + SVG_TREE_BYTES], eax
    mov eax, [r15 + SS_NCMD]
    mov [rdi + SVG_TREE_NCMDS], eax
    mov [rdi + SVG_TREE_CMDS], ebx
    mov eax, [r15 + SS_UNSUP]
    mov [rdi + SVG_TREE_UNSUPPORTED], eax
    cvtsd2ss xmm0, [r15 + SS_WIDTH]
    movss [rdi + SVG_TREE_WIDTH], xmm0
    cvtsd2ss xmm0, [r15 + SS_HEIGHT]
    movss [rdi + SVG_TREE_HEIGHT], xmm0
    xor eax, eax
    mov [rdi + 24], rax
    ret

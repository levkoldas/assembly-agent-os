; svg_value.inc - attribute and property value grammars of lib/graphics/svg.asm
; (private): numbers, lengths, colours, paints, transform lists, viewBox,
; preserveAspectRatio, plus f64 2x3 matrix helpers.
;
; Value parsers take rsi = cursor and rdi = end of the value and return rsi
; past what they consumed (rdi preserved) with CF clear, or CF set and rsi
; unchanged when the value does not match.  Numbers follow the SVG 2 / CSS
; number grammar (sign, digits with at most one '.', optional exponent whose
; 'e' must be followed by a digit, so "1em" is 1 + "em") and are converted
; exactly (round to nearest even) by f64_parse (lib/numeric/decimal_f64).
; Keywords are ASCII case-insensitive (CSS).  Every routine may clobber the
; SysV caller-saved registers besides the documented rsi / rdi.

AX_X     = 0                            ; percentages of the viewport width
AX_Y     = 1                            ; ... height
AX_D     = 2                            ; ... sqrt((w^2 + h^2) / 2)
AX_FONT  = 3                            ; ... parent font-size; em = parent font-size
AX_FRAC  = 4                            ; objectBoundingBox: n% = n / 100

; Paint slot (5 dwords in the style record)
PS_KIND  = 0                            ; u32 PK_*
PS_COLOR = 4                            ; u32 ARGB
PS_REF   = 8                            ; u32 referenced element, -1 = missing
PS_FB    = 12                           ; u32 fallback PK_NONE / _COLOR / _CURRENT, PK_ABSENT
PS_FBC   = 16                           ; u32 fallback ARGB
PS_BYTES = 20
PK_NONE    = 0
PK_COLOR   = 1
PK_URL     = 2
PK_CURRENT = 3
PK_ABSENT  = 4                          ; url() without fallback

; ---- scanning --------------------------------------------------------------------
v_ws:
    cmp rsi, rdi
    jae .done
    mov al, [rsi]
    cmp al, ' '
    je .skip
    cmp al, 9
    jb .done
    cmp al, 13
    ja .done
    cmp al, 11
    je .done
.skip:
    inc rsi
    jmp v_ws
.done:
    ret

; whitespace, an optional comma, whitespace
v_comma_ws:
    call v_ws
    cmp rsi, rdi
    jae .done
    cmp byte [rsi], ','
    jne .done
    inc rsi
    call v_ws
.done:
    ret

; rsi = value, edx = length -> rsi / rdi = trimmed start / end.
v_trim:
    lea rdi, [rsi + rdx]
    call v_ws
.back:
    cmp rdi, rsi
    jbe .done
    mov al, [rdi - 1]
    cmp al, ' '
    je .cut
    cmp al, 9
    jb .done
    cmp al, 13
    ja .done
.cut:
    dec rdi
    jmp .back
.done:
    ret

; rsi / rdi, rdx = lower-case ASCII literal, ecx = its length -> CF clear and
; rsi past it when the input continues with it (case-insensitively).
v_lit:
    mov rax, rdi
    sub rax, rsi
    cmp rax, rcx
    jb .no
    xor r8d, r8d
.cmp:
    cmp r8d, ecx
    jae .yes
    mov al, [rsi + r8]
    cmp al, 'A'
    jb .c
    cmp al, 'Z'
    ja .c
    or al, 0x20
.c:
    cmp al, [rdx + r8]
    jne .no
    inc r8d
    jmp .cmp
.yes:
    add rsi, rcx
    clc
    ret
.no:
    stc
    ret

; v_is lit, len: CF clear when [rsi, rdi) is exactly the literal.
macro V_IS lit {
local .l, .e
    lea rdx, [.l]
    mov ecx, .e - .l
    call v_exact
    jmp .e + 0
.l: db lit
.e:
}

; rsi / rdi, rdx literal, ecx length -> CF clear when [rsi, rdi) equals it
; (case-insensitive); rsi unchanged.
v_exact:
    mov rax, rdi
    sub rax, rsi
    cmp rax, rcx
    jne .no
    push rsi
    call v_lit
    pop rsi
    ret
.no:
    stc
    ret

; rsi / rdi -> CF clear, xmm0 = the number, rsi past it.
VN_OUT  = 0
VN_END  = 8
VN_FRAME = 24
v_number:
    push rbx
    push r12
    sub rsp, VN_FRAME
    mov rbx, rsi
    mov r12, rdi
    mov rcx, rsi
    cmp rcx, rdi
    jae .fail
    mov al, [rcx]
    cmp al, '+'
    je .sign
    cmp al, '-'
    jne .int
.sign:
    inc rcx
.int:
    xor edx, edx                    ; mantissa digits
.int_loop:
    cmp rcx, rdi
    jae .exp
    movzx eax, byte [rcx]
    sub eax, '0'
    cmp eax, 9
    ja .dot
    inc rcx
    inc edx
    jmp .int_loop
.dot:
    cmp byte [rcx], '.'
    jne .exp
    lea r8, [rcx + 1]
    xor r9d, r9d
.frac:
    cmp r8, rdi
    jae .frac_end
    movzx eax, byte [r8]
    sub eax, '0'
    cmp eax, 9
    ja .frac_end
    inc r8
    inc r9d
    jmp .frac
.frac_end:
    test r9d, r9d
    jz .exp                         ; "5." : the '.' starts the next token
    mov rcx, r8
    add edx, r9d
.exp:
    test edx, edx
    jz .fail
    cmp rcx, rdi
    jae .parse
    mov al, [rcx]
    or al, 0x20
    cmp al, 'e'
    jne .parse
    lea r8, [rcx + 1]
    cmp r8, rdi
    jae .parse
    mov al, [r8]
    cmp al, '+'
    je .esign
    cmp al, '-'
    jne .edig
.esign:
    inc r8
.edig:
    cmp r8, rdi
    jae .parse
    movzx eax, byte [r8]
    sub eax, '0'
    cmp eax, 9
    ja .parse
.eloop:
    inc r8
    cmp r8, rdi
    jae .eend
    movzx eax, byte [r8]
    sub eax, '0'
    cmp eax, 9
    jbe .eloop
.eend:
    mov rcx, r8
.parse:
    mov [rsp + VN_END], rcx
    mov rdi, rbx
    mov rsi, rcx
    sub rsi, rbx
    lea rdx, [rsp + VN_OUT]
    call f64_parse
    test eax, eax
    jnz .fail
    movsd xmm0, [rsp + VN_OUT]
    mov rsi, [rsp + VN_END]
    mov rdi, r12
    add rsp, VN_FRAME
    pop r12
    pop rbx
    clc
    ret
.fail:
    mov rsi, rbx
    mov rdi, r12
    add rsp, VN_FRAME
    pop r12
    pop rbx
    stc
    ret

; arc flag: '0' or '1' -> CF clear, eax 0 / 1
v_flag:
    cmp rsi, rdi
    jae .no
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 1
    ja .no
    inc rsi
    clc
    ret
.no:
    stc
    ret

; ---- lengths -----------------------------------------------------------------------
; rsi / rdi, ecx = AX_* -> CF clear, xmm0 = length in user units.
VL_AXIS  = 0
VL_FRAME = 8
v_length:
    push rbx
    mov ebx, ecx
    call v_number
    jc .out
    cmp rsi, rdi
    jae .plain
    movzx eax, byte [rsi]
    cmp al, '%'
    je .percent
    or al, 0x20
    cmp al, 'a'
    jb .plain
    cmp al, 'z'
    ja .plain
    ; two-letter unit
    lea rcx, [rsi + 2]
    cmp rcx, rdi
    ja .bad
    movzx ecx, byte [rsi + 1]
    or cl, 0x20
    shl ecx, 8
    or ecx, eax
    lea r8, [svg_units]
.unit:
    movzx eax, word [r8]
    test eax, eax
    jz .bad
    cmp eax, ecx
    je .unit_hit
    add r8, 10
    jmp .unit
.unit_hit:
    add rsi, 2
    movzx eax, word [r8]
    cmp eax, 'em'
    je .em
    cmp eax, 'ex'
    je .ex
    mulsd xmm0, [r8 + 2]
    jmp .ok
.em:
    cmp ebx, AX_FONT
    je .em_parent
    mulsd xmm0, [r15 + SS_FS]
    jmp .ok
.em_parent:
    mulsd xmm0, [r15 + SS_PFS]
    jmp .ok
.ex:
    mulsd xmm0, [svg_f64_half]
    jmp .em
.percent:
    inc rsi
    mulsd xmm0, [svg_f64_hundredth]
    cmp ebx, AX_FRAC
    je .ok
    cmp ebx, AX_X
    je .px
    cmp ebx, AX_Y
    je .py
    cmp ebx, AX_FONT
    je .pf
    ; diagonal
    movsd xmm1, [r15 + SS_VPW]
    mulsd xmm1, xmm1
    movsd xmm2, [r15 + SS_VPH]
    mulsd xmm2, xmm2
    addsd xmm1, xmm2
    mulsd xmm1, [svg_f64_half]
    sqrtsd xmm1, xmm1
    mulsd xmm0, xmm1
    jmp .ok
.px:
    mulsd xmm0, [r15 + SS_VPW]
    jmp .ok
.py:
    mulsd xmm0, [r15 + SS_VPH]
    jmp .ok
.pf:
    mulsd xmm0, [r15 + SS_PFS]
.ok:
.plain:
    clc
.out:
    pop rbx
    ret
.bad:
    stc
    pop rbx
    ret

; ---- attributes -----------------------------------------------------------------------
; edi = element, esi = attribute id -> CF clear, rsi / rdi = the value bounds;
; CF set when absent.  A_HREF falls back to A_XLINK_HREF (SVG 2: href wins).
attr_get:
    call attr_find
    jnc .out
    cmp esi, A_HREF
    jne .absent
    mov esi, A_XLINK_HREF
    call attr_find
.out:
    ret
.absent:
    stc
    ret

attr_find:
    mov eax, edi
    shl rax, XE_SHIFT
    add rax, [r15 + SS_ELEMS]
    mov ecx, [rax + XE_NATTR]
    mov r8d, [rax + XE_ATTR]
    shl r8, 4
    add r8, [r15 + SS_ATTRS]
    cmp word [rax + XE_KIND], EL_CHARS
    je .absent
.loop:
    test ecx, ecx
    jz .absent
    cmp [r8 + XA_NAME], esi
    je .hit
    add r8, XA_BYTES
    dec ecx
    jmp .loop
.hit:
    mov eax, [r8 + XA_VAL]
    add rax, [r15 + SS_STR]
    mov edx, [r8 + XA_LEN]
    mov rsi, rax
    lea rdi, [rax + rdx]
    clc
    ret
.absent:
    stc
    ret

; edi = element, esi = attribute, ecx = AX_* -> CF clear, xmm0 = the length
; (CF set when absent or not exactly one length).
attr_length:
    push rbx
    mov ebx, ecx
    call attr_get
    jc .out
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    mov ecx, ebx
    call v_length
    jc .out
    cmp rsi, rdi
    jne .bad
    clc
.out:
    pop rbx
    ret
.bad:
    stc
    pop rbx
    ret

; edi = element, esi = attribute -> CF clear, xmm0 = a lone number.
attr_number:
    call attr_get
    jc .out
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    call v_number
    jc .out
    cmp rsi, rdi
    jne .bad
    clc
.out:
    ret
.bad:
    stc
    ret

; ---- colours ---------------------------------------------------------------------------
; rsi / rdi -> CF clear, eax = straight ARGB, rsi past the colour.
v_color:
    cmp rsi, rdi
    jae .no
    cmp byte [rsi], '#'
    je v_color_hex
    push rsi
    lea rdx, [svg_lit_rgba]
    mov ecx, 5
    call v_lit
    jnc .func
    lea rdx, [svg_lit_rgb]
    mov ecx, 4
    call v_lit
    jnc .func
    pop rsi
    jmp v_color_name
.func:
    add rsp, 8
    jmp v_color_rgb
.no:
    stc
    ret

; '#' then 3, 4, 6 or 8 hex digits
v_color_hex:
    mov r9, rsi
    inc rsi
    xor edx, edx                    ; value
    xor ecx, ecx                    ; digits
.dig:
    cmp rsi, rdi
    jae .end
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    jbe .val
    movzx eax, byte [rsi]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 5
    ja .end
    add eax, 10
.val:
    cmp ecx, 8
    jae .bad
    shl edx, 4
    or edx, eax
    inc ecx
    inc rsi
    jmp .dig
.end:
    cmp ecx, 3
    je .short
    cmp ecx, 4
    je .short4
    cmp ecx, 6
    je .long
    cmp ecx, 8
    je .long8
.bad:
    mov rsi, r9
    stc
    ret
.short4:
    mov r8d, edx
    and r8d, 15
    imul r8d, r8d, 17               ; alpha
    shr edx, 4
    jmp .expand
.short:
    mov r8d, 255
.expand:
    ; 0xRGB -> 0xRRGGBB
    mov eax, edx
    and eax, 15
    imul eax, eax, 17
    mov ecx, edx
    shr ecx, 4
    and ecx, 15
    imul ecx, ecx, 17
    shl ecx, 8
    or eax, ecx
    mov ecx, edx
    shr ecx, 8
    and ecx, 15
    imul ecx, ecx, 17
    shl ecx, 16
    or eax, ecx
    shl r8d, 24
    or eax, r8d
    clc
    ret
.long8:
    mov eax, edx
    shr eax, 8
    shl edx, 24
    or eax, edx
    clc
    ret
.long:
    mov eax, edx
    or eax, 0xFF000000
    clc
    ret

; after "rgb(" / "rgba(": three channels (all numbers or all percentages,
; clamped), an optional alpha after ',' or '/', then ')'.
VC_CH    = 0                            ; 3 x u32 channels
VC_START = 16
VC_FRAME = 24
v_color_rgb:
    push rbx
    push r12
    sub rsp, VC_FRAME
    lea rax, [rsi - 4]
    mov [rsp + VC_START], rax
    xor ebx, ebx
.chan:
    call v_ws
    call v_number
    jc .bad
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], '%'
    jne .num
    inc rsi
    mulsd xmm0, [svg_f64_2_55]
.num:
    call v_clamp255
    mov [rsp + VC_CH + rbx * 4], eax
    inc ebx
    cmp ebx, 3
    je .alpha
    call v_comma_ws
    jmp .chan
.alpha:
    mov r12d, 255
    call v_ws
    cmp rsi, rdi
    jae .bad
    mov al, [rsi]
    cmp al, ')'
    je .close
    cmp al, ','
    je .asep
    cmp al, '/'
    jne .bad
.asep:
    inc rsi
    call v_ws
    call v_number
    jc .bad
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], '%'
    jne .afrac
    inc rsi
    mulsd xmm0, [svg_f64_hundredth]
.afrac:
    mulsd xmm0, [svg_f64_255]
    call v_clamp255
    mov r12d, eax
    call v_ws
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], ')'
    jne .bad
.close:
    inc rsi
    mov eax, r12d
    shl eax, 24
    mov ecx, [rsp + VC_CH + 0]
    shl ecx, 16
    or eax, ecx
    mov ecx, [rsp + VC_CH + 4]
    shl ecx, 8
    or eax, ecx
    or eax, [rsp + VC_CH + 8]
    add rsp, VC_FRAME
    pop r12
    pop rbx
    clc
    ret
.bad:
    mov rsi, [rsp + VC_START]
    add rsp, VC_FRAME
    pop r12
    pop rbx
    stc
    ret

; xmm0 -> eax = round(clamp(x, 0, 255)) (NaN -> 0)
v_clamp255:
    maxsd xmm0, [svg_f64_zero]
    minsd xmm0, [svg_f64_255]
    cvtsd2si eax, xmm0
    ret

; named colour or "transparent"
v_color_name:
    mov r9, rsi
    mov rcx, rsi
.ident:
    cmp rcx, rdi
    jae .got
    movzx eax, byte [rcx]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .got
    inc rcx
    jmp .ident
.got:
    mov rdx, rcx
    sub rdx, rsi                    ; length
    jz .no
    cmp edx, 32
    ja .no
    ; lower-case copy
    lea r10, [r15 + SS_TMP]
    xor eax, eax
.low:
    mov r8b, [rsi + rax]
    or r8b, 0x20
    mov [r10 + rax], r8b
    inc eax
    cmp eax, edx
    jb .low
    cmp edx, 11
    jne .table
    cmp dword [r10], 'tran'
    jne .table
    cmp dword [r10 + 4], 'spar'
    jne .table
    cmp word [r10 + 8], 'en'
    jne .table
    cmp byte [r10 + 10], 't'
    jne .table
    lea rsi, [r9 + 11]
    xor eax, eax
    clc
    ret
.table:
    lea r8, [svg_color_names]
.entry:
    movzx ecx, byte [r8]
    test ecx, ecx
    jz .no
    cmp ecx, edx
    jne .skip
    xor eax, eax
.cmp:
    mov r11b, [r8 + 1 + rax]
    cmp r11b, [r10 + rax]
    jne .skip
    inc eax
    cmp eax, ecx
    jb .cmp
    mov eax, [r8 + 1 + rcx]
    or eax, 0xFF000000
    lea rsi, [r9 + rdx]
    clc
    ret
.skip:
    lea r8, [r8 + rcx + 5]
    jmp .entry
.no:
    mov rsi, r9
    stc
    ret

; ---- paints -------------------------------------------------------------------------------
; rsi = value, edx = length, rbx = paint slot -> CF clear and the slot set
; (none | currentColor | <color> | url(#id) [none | currentColor | <color>]);
; CF set and the slot unchanged for an invalid value.
v_paint:
    push r12
    push r13
    sub rsp, 8
    call v_trim
    mov r12, rsi
    V_IS 'none'
    jc .not_none
    mov dword [rbx + PS_KIND], PK_NONE
    jmp .ok
.not_none:
    V_IS 'currentcolor'
    jc .not_current
    mov dword [rbx + PS_KIND], PK_CURRENT
    jmp .ok
.not_current:
    lea rdx, [svg_lit_url]
    mov ecx, 4
    call v_lit
    jnc .url
    call v_color
    jc .bad
    call v_ws
    cmp rsi, rdi
    jne .bad
    mov dword [rbx + PS_KIND], PK_COLOR
    mov [rbx + PS_COLOR], eax
    jmp .ok
.url:
    call v_url_id
    jc .bad
    mov r13d, eax                   ; element or -1
    call v_ws
    mov dword [rsp], PK_ABSENT
    cmp rsi, rdi
    je .url_set
    push rsi
    V_IS 'none'
    pop rsi
    jc .fb_current
    mov dword [rsp], PK_NONE
    jmp .url_set
.fb_current:
    push rsi
    V_IS 'currentcolor'
    pop rsi
    jc .fb_color
    mov dword [rsp], PK_CURRENT
    jmp .url_set
.fb_color:
    call v_color
    jc .bad
    mov [rbx + PS_FBC], eax
    call v_ws
    cmp rsi, rdi
    jne .bad
    mov dword [rsp], PK_COLOR
.url_set:
    mov eax, [rsp]
    mov [rbx + PS_FB], eax
    mov dword [rbx + PS_KIND], PK_URL
    mov [rbx + PS_REF], r13d
.ok:
    add rsp, 8
    pop r13
    pop r12
    clc
    ret
.bad:
    add rsp, 8
    pop r13
    pop r12
    stc
    ret

; rsi after "url(" -> CF clear, eax = element of the same-document fragment
; reference (-1 when no element has that id or the reference is not a
; fragment), rsi past ')'.
v_url_id:
    call v_ws
    xor r9d, r9d                    ; quote
    cmp rsi, rdi
    jae .bad
    movzx eax, byte [rsi]
    cmp al, '"'
    je .quote
    cmp al, "'"
    jne .body
.quote:
    mov r9d, eax
    inc rsi
.body:
    mov r10, rsi                    ; reference start
.scan:
    cmp rsi, rdi
    jae .bad
    movzx eax, byte [rsi]
    test r9d, r9d
    jz .unquoted
    cmp eax, r9d
    je .end_ref
    inc rsi
    jmp .scan
.unquoted:
    cmp al, ')'
    je .end_ref
    cmp al, ' '
    je .end_ref
    inc rsi
    jmp .scan
.end_ref:
    mov r11, rsi
    test r9d, r9d
    jz .close
    inc rsi
.close:
    call v_ws
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], ')'
    jne .bad
    inc rsi
    mov eax, -1
    cmp r11, r10
    jbe .done
    cmp byte [r10], '#'
    jne .done
    push rsi
    push rdi
    lea rdi, [r10 + 1]
    mov rsi, r11
    sub rsi, rdi
    call svg_id_find
    pop rdi
    pop rsi
.done:
    clc
    ret
.bad:
    stc
    ret

; edi = element, esi = attribute (href) -> eax element referenced by a
; same-document fragment ("#id"), -1 otherwise.
attr_href:
    call attr_get
    jc .none
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    cmp rsi, rdi
    jae .none
    cmp byte [rsi], '#'
    jne .none
    inc rsi
    xchg rsi, rdi
    sub rsi, rdi
    jmp svg_id_find
.none:
    mov eax, -1
    ret

; ---- opacity ----------------------------------------------------------------------------------
; rsi = value, edx = length -> CF clear, xmm0 = clamp(number or n%, 0, 1).
v_opacity:
    call v_trim
    call v_number
    jc .out
    cmp rsi, rdi
    jae .clamp
    cmp byte [rsi], '%'
    jne .bad
    inc rsi
    mulsd xmm0, [svg_f64_hundredth]
.clamp:
    cmp rsi, rdi
    jne .bad
    maxsd xmm0, [svg_f64_zero]
    minsd xmm0, [svg_f64_one]
    clc
.out:
    ret
.bad:
    stc
    ret

; ---- matrices (f64 a, b, c, d, e, f: x' = a x + c y + e, y' = b x + d y + f)
m_identity:
    movsd xmm0, [svg_f64_one]
    xorpd xmm1, xmm1
    movsd [rdi + 0], xmm0
    movsd [rdi + 8], xmm1
    movsd [rdi + 16], xmm1
    movsd [rdi + 24], xmm0
    movsd [rdi + 32], xmm1
    movsd [rdi + 40], xmm1
    ret

; rdi = out, rsi = A, rdx = B -> out = A B (B applied first); aliasing allowed.
m_mul:
    movsd xmm0, [rsi + 0]           ; A.a
    movsd xmm1, [rsi + 8]           ; A.b
    movsd xmm2, [rsi + 16]          ; A.c
    movsd xmm3, [rsi + 24]          ; A.d
    movsd xmm4, [rdx + 0]
    movsd xmm5, [rdx + 8]
    movapd xmm6, xmm0
    mulsd xmm6, xmm4
    movapd xmm7, xmm2
    mulsd xmm7, xmm5
    addsd xmm6, xmm7                ; a
    movapd xmm8, xmm1
    mulsd xmm8, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm8, xmm7                ; b
    movsd xmm4, [rdx + 16]
    movsd xmm5, [rdx + 24]
    movapd xmm9, xmm0
    mulsd xmm9, xmm4
    movapd xmm7, xmm2
    mulsd xmm7, xmm5
    addsd xmm9, xmm7                ; c
    movapd xmm10, xmm1
    mulsd xmm10, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm10, xmm7               ; d
    movsd xmm4, [rdx + 32]
    movsd xmm5, [rdx + 40]
    movapd xmm11, xmm0
    mulsd xmm11, xmm4
    movapd xmm7, xmm2
    mulsd xmm7, xmm5
    addsd xmm11, xmm7
    addsd xmm11, [rsi + 32]         ; e
    movapd xmm12, xmm1
    mulsd xmm12, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm12, xmm7
    addsd xmm12, [rsi + 40]         ; f
    movsd [rdi + 0], xmm6
    movsd [rdi + 8], xmm8
    movsd [rdi + 16], xmm9
    movsd [rdi + 24], xmm10
    movsd [rdi + 32], xmm11
    movsd [rdi + 40], xmm12
    ret

; rdi = M, xmm0 = tx, xmm1 = ty -> M = M T(tx, ty).
m_translate:
    movsd xmm2, [rdi + 0]
    mulsd xmm2, xmm0
    movsd xmm3, [rdi + 16]
    mulsd xmm3, xmm1
    addsd xmm2, xmm3
    addsd xmm2, [rdi + 32]
    movsd [rdi + 32], xmm2
    movsd xmm2, [rdi + 8]
    mulsd xmm2, xmm0
    movsd xmm3, [rdi + 24]
    mulsd xmm3, xmm1
    addsd xmm2, xmm3
    addsd xmm2, [rdi + 40]
    movsd [rdi + 40], xmm2
    ret

; rdi = M, xmm0 = sx, xmm1 = sy -> M = M S(sx, sy).
m_scale:
    movsd xmm2, [rdi + 0]
    mulsd xmm2, xmm0
    movsd [rdi + 0], xmm2
    movsd xmm2, [rdi + 8]
    mulsd xmm2, xmm0
    movsd [rdi + 8], xmm2
    movsd xmm2, [rdi + 16]
    mulsd xmm2, xmm1
    movsd [rdi + 16], xmm2
    movsd xmm2, [rdi + 24]
    mulsd xmm2, xmm1
    movsd [rdi + 24], xmm2
    ret

; rdi = out, rsi = M -> out = M^-1, CF set (out untouched) when singular or
; not finite.
m_invert:
    movsd xmm0, [rsi + 0]
    mulsd xmm0, [rsi + 24]
    movsd xmm1, [rsi + 8]
    mulsd xmm1, [rsi + 16]
    subsd xmm0, xmm1                ; det
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .bad
    je .bad
    movsd xmm1, [svg_f64_one]
    divsd xmm1, xmm0                ; 1 / det
    movsd xmm2, xmm1
    andpd xmm2, [svg_f64_abs]
    ucomisd xmm2, [svg_f64_huge]
    jae .bad
    movsd xmm2, [rsi + 24]
    mulsd xmm2, xmm1                ; a' = d / det
    movsd xmm3, [rsi + 8]
    mulsd xmm3, xmm1
    xorpd xmm3, [svg_f64_sign]      ; b' = -b / det
    movsd xmm4, [rsi + 16]
    mulsd xmm4, xmm1
    xorpd xmm4, [svg_f64_sign]      ; c' = -c / det
    movsd xmm5, [rsi + 0]
    mulsd xmm5, xmm1                ; d' = a / det
    ; e' = -(a' e + c' f), f' = -(b' e + d' f)
    movsd xmm6, [rsi + 32]
    movsd xmm7, [rsi + 40]
    movapd xmm8, xmm2
    mulsd xmm8, xmm6
    movapd xmm9, xmm4
    mulsd xmm9, xmm7
    addsd xmm8, xmm9
    xorpd xmm8, [svg_f64_sign]
    movapd xmm9, xmm3
    mulsd xmm9, xmm6
    movapd xmm10, xmm5
    mulsd xmm10, xmm7
    addsd xmm9, xmm10
    xorpd xmm9, [svg_f64_sign]
    movsd [rdi + 0], xmm2
    movsd [rdi + 8], xmm3
    movsd [rdi + 16], xmm4
    movsd [rdi + 24], xmm5
    movsd [rdi + 32], xmm8
    movsd [rdi + 40], xmm9
    clc
    ret
.bad:
    stc
    ret

; rsi = M, xmm0 = x, xmm1 = y -> xmm0, xmm1 = M (x, y).  Clobbers xmm2, xmm3.
m_apply:
    movapd xmm2, xmm0
    mulsd xmm2, [rsi + 0]
    movapd xmm3, xmm1
    mulsd xmm3, [rsi + 16]
    addsd xmm2, xmm3
    addsd xmm2, [rsi + 32]
    mulsd xmm0, [rsi + 8]
    mulsd xmm1, [rsi + 24]
    addsd xmm1, xmm0
    addsd xmm1, [rsi + 40]
    movapd xmm0, xmm2
    ret

; rdi = f32[6] out, rsi = f64[6] in
m_to_f32:
    xor ecx, ecx
.loop:
    cvtsd2ss xmm0, [rsi + rcx * 8]
    movss [rdi + rcx * 4], xmm0
    inc ecx
    cmp ecx, 6
    jb .loop
    ret

; rdi = f64[6] out, rsi = f32[6] in
m_from_f32:
    xor ecx, ecx
.loop:
    cvtss2sd xmm0, [rsi + rcx * 4]
    movsd [rdi + rcx * 8], xmm0
    inc ecx
    cmp ecx, 6
    jb .loop
    ret

; xmm0 = degrees -> xmm0 = sin, xmm1 = cos (f64_sin / f64_cos, radians).
VT_A     = 0
VT_S     = 8
VT_FRAME = 24
v_sincos_deg:
    sub rsp, VT_FRAME
    mulsd xmm0, [svg_f64_deg]
    movsd [rsp + VT_A], xmm0
    call f64_sin
    movsd [rsp + VT_S], xmm0
    movsd xmm0, [rsp + VT_A]
    call f64_cos
    movapd xmm1, xmm0
    movsd xmm0, [rsp + VT_S]
    add rsp, VT_FRAME
    ret

; xmm0 = y, xmm1 = x -> xmm0 = atan2(y, x) in (-pi, pi] (f64_atan of the
; smaller ratio so the argument stays in [-1, 1]).
v_atan2:
    sub rsp, 24
    movsd [rsp], xmm0
    movsd [rsp + 8], xmm1
    movapd xmm2, xmm0
    andpd xmm2, [svg_f64_abs]
    movapd xmm3, xmm1
    andpd xmm3, [svg_f64_abs]
    xorpd xmm4, xmm4
    ucomisd xmm2, xmm4
    jne .nonzero
    ucomisd xmm3, xmm4
    je .zero
.nonzero:
    ucomisd xmm2, xmm3
    ja .steep
    ; |y| <= |x|: atan(y / x), then quadrant by the sign of x
    divsd xmm0, xmm1
    call f64_atan
    movsd xmm1, [rsp + 8]
    xorpd xmm4, xmm4
    ucomisd xmm1, xmm4
    jae .out
    movsd xmm2, [rsp]
    ucomisd xmm2, xmm4
    jb .minus_pi
    addsd xmm0, [svg_f64_pi]
    jmp .out
.minus_pi:
    subsd xmm0, [svg_f64_pi]
    jmp .out
.steep:
    ; pi/2 sign(y) - atan(x / y)
    movapd xmm0, xmm1
    divsd xmm0, [rsp]
    call f64_atan
    movsd xmm1, [svg_f64_half_pi]
    movsd xmm2, [rsp]
    xorpd xmm4, xmm4
    ucomisd xmm2, xmm4
    jae .pos
    xorpd xmm1, [svg_f64_sign]
.pos:
    subsd xmm1, xmm0
    movapd xmm0, xmm1
    jmp .out
.zero:
    xorpd xmm0, xmm0
.out:
    add rsp, 24
    ret

; ---- transform lists (SVG 2 §8.5; CSS Transforms 1 §15 for SVG syntax) ----
; rsi = value, edx = length, rdi = f64[6] out -> CF clear and out = the
; product of the list (identity when empty); CF set when malformed.
VX_OUT   = 0
VX_ARGS  = 8                            ; 6 x f64
VX_T     = 56                           ; f64[6] one transform
VX_END   = 104
VX_N     = 112
VX_FRAME = 120
v_transform:
    push rbx
    push r12
    push r13
    sub rsp, VX_FRAME
    mov [rsp + VX_OUT], rdi
    call v_trim
    mov [rsp + VX_END], rdi
    mov rdi, [rsp + VX_OUT]
    call m_identity
    mov rdi, [rsp + VX_END]
.next:
    call v_comma_ws
    cmp rsi, rdi
    jae .done
    ; function name
    lea r12, [svg_xforms]
.name:
    movzx ecx, byte [r12]
    test ecx, ecx
    jz .bad
    lea rdx, [r12 + 1]
    push rsi
    call v_lit
    pop rax
    jnc .named
    mov rsi, rax
    lea r12, [r12 + rcx + 3]
    jmp .name
.named:
    movzx r13d, byte [r12 + 1 + rcx]    ; kind
    movzx ebx, byte [r12 + 2 + rcx]     ; max args
    call v_ws
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], '('
    jne .bad
    inc rsi
    xor ecx, ecx
    mov [rsp + VX_N], rcx
.arg:
    call v_ws
    cmp rsi, rdi
    jae .bad
    cmp byte [rsi], ')'
    je .close
    mov rcx, [rsp + VX_N]
    cmp ecx, ebx
    jae .bad
    test ecx, ecx
    jz .first
    call v_comma_ws
.first:
    call v_number
    jc .bad
    mov rcx, [rsp + VX_N]
    movsd [rsp + VX_ARGS + rcx * 8], xmm0
    inc qword [rsp + VX_N]
    jmp .arg
.close:
    inc rsi
    push rsi
    push rdi
    mov ecx, [rsp + 16 + VX_N]
    lea rdi, [rsp + 16 + VX_T]
    lea rsi, [rsp + 16 + VX_ARGS]
    mov edx, r13d
    call v_xform_one
    pop rdi
    pop rsi
    jc .bad
    push rsi
    push rdi
    mov rdi, [rsp + 16 + VX_OUT]
    mov rsi, rdi
    lea rdx, [rsp + 16 + VX_T]
    call m_mul
    pop rdi
    pop rsi
    jmp .next
.done:
    add rsp, VX_FRAME
    pop r13
    pop r12
    pop rbx
    clc
    ret
.bad:
    add rsp, VX_FRAME
    pop r13
    pop r12
    pop rbx
    stc
    ret

XF_MATRIX = 0
XF_TRANSLATE = 1
XF_SCALE = 2
XF_ROTATE = 3
XF_SKEWX = 4
XF_SKEWY = 5

; rdi = f64[6] out, rsi = args, ecx = arg count, edx = XF_* -> CF set for a
; wrong argument count.
VO_OUT   = 0
VO_ARGS  = 8
VO_S     = 16
VO_C     = 24
VO_FRAME = 40
v_xform_one:
    push rbx
    sub rsp, VO_FRAME
    mov [rsp + VO_OUT], rdi
    mov [rsp + VO_ARGS], rsi
    mov ebx, ecx
    call m_identity
    mov rdi, [rsp + VO_OUT]
    mov rsi, [rsp + VO_ARGS]
    cmp edx, XF_MATRIX
    je .matrix
    cmp edx, XF_TRANSLATE
    je .translate
    cmp edx, XF_SCALE
    je .scale
    cmp edx, XF_ROTATE
    je .rotate
    cmp edx, XF_SKEWX
    je .skewx
    ; skewY(a): b = tan a
    cmp ebx, 1
    jne .bad
    movsd xmm0, [rsi]
    call v_sincos_deg
    divsd xmm0, xmm1
    mov rdi, [rsp + VO_OUT]
    movsd [rdi + 8], xmm0
    jmp .ok
.skewx:
    cmp ebx, 1
    jne .bad
    movsd xmm0, [rsi]
    call v_sincos_deg
    divsd xmm0, xmm1
    mov rdi, [rsp + VO_OUT]
    movsd [rdi + 16], xmm0
    jmp .ok
.matrix:
    cmp ebx, 6
    jne .bad
    xor ecx, ecx
.mcopy:
    movsd xmm0, [rsi + rcx * 8]
    movsd [rdi + rcx * 8], xmm0
    inc ecx
    cmp ecx, 6
    jb .mcopy
    jmp .ok
.translate:
    cmp ebx, 1
    jb .bad
    cmp ebx, 2
    ja .bad
    movsd xmm0, [rsi]
    xorpd xmm1, xmm1
    cmp ebx, 2
    jne .t1
    movsd xmm1, [rsi + 8]
.t1:
    movsd [rdi + 32], xmm0
    movsd [rdi + 40], xmm1
    jmp .ok
.scale:
    cmp ebx, 1
    jb .bad
    cmp ebx, 2
    ja .bad
    movsd xmm0, [rsi]
    movapd xmm1, xmm0
    cmp ebx, 2
    jne .s1
    movsd xmm1, [rsi + 8]
.s1:
    movsd [rdi + 0], xmm0
    movsd [rdi + 24], xmm1
    jmp .ok
.rotate:
    cmp ebx, 1
    je .r1
    cmp ebx, 3
    jne .bad
.r1:
    movsd xmm0, [rsi]
    call v_sincos_deg
    movsd [rsp + VO_S], xmm0
    movsd [rsp + VO_C], xmm1
    mov rdi, [rsp + VO_OUT]
    mov rsi, [rsp + VO_ARGS]
    cmp ebx, 3
    jne .r_plain
    ; translate(cx, cy) rotate(a) translate(-cx, -cy)
    movsd xmm0, [rsi + 8]
    movsd xmm1, [rsi + 16]
    movsd [rdi + 32], xmm0
    movsd [rdi + 40], xmm1
.r_plain:
    movsd xmm0, [rsp + VO_C]
    movsd xmm1, [rsp + VO_S]
    movsd [rdi + 0], xmm0
    movsd [rdi + 8], xmm1
    xorpd xmm1, [svg_f64_sign]
    movsd [rdi + 16], xmm1
    movsd [rdi + 24], xmm0
    cmp ebx, 3
    jne .ok
    movsd xmm0, [rsi + 8]
    xorpd xmm0, [svg_f64_sign]
    movsd xmm1, [rsi + 16]
    xorpd xmm1, [svg_f64_sign]
    call m_translate
.ok:
    add rsp, VO_FRAME
    pop rbx
    clc
    ret
.bad:
    add rsp, VO_FRAME
    pop rbx
    stc
    ret

; ---- viewBox and preserveAspectRatio (SVG 2 §8.6 - §8.7) ----------------------------
; edi = element, rsi = f64[4] out -> eax 0 absent or invalid (negative size,
; malformed), 1 valid, 2 valid but zero width or height (disables rendering).
VB_OUT   = 0
VB_FRAME = 8
v_viewbox:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rsi
    mov esi, A_VIEWBOX
    call attr_get
    jc .absent
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    xor ebx, ebx
.num:
    test ebx, ebx
    jz .first
    call v_comma_ws
.first:
    call v_number
    jc .absent
    movsd [r12 + rbx * 8], xmm0
    inc ebx
    cmp ebx, 4
    jb .num
    call v_ws
    cmp rsi, rdi
    jne .absent
    xorpd xmm1, xmm1
    movsd xmm0, [r12 + 16]
    ucomisd xmm0, xmm1
    jb .absent
    jp .absent
    je .zero
    movsd xmm0, [r12 + 24]
    ucomisd xmm0, xmm1
    jb .absent
    jp .absent
    je .zero
    mov eax, 1
    jmp .out
.zero:
    mov eax, 2
    jmp .out
.absent:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; preserveAspectRatio: eax = align x (0 min, 1 mid, 2 max) | align y << 4 |
; PAR_NONE | PAR_SLICE.  Default xMidYMid meet; an invalid value is the
; default.
PAR_NONE  = 0x100
PAR_SLICE = 0x200
PAR_DEFAULT = 0x11
v_par:
    push rbx
    mov esi, A_PRESERVEASPECTRATIO
    call attr_get
    jc .default
    mov rdx, rdi
    sub rdx, rsi
    call v_trim
    lea rdx, [svg_lit_defer]
    mov ecx, 5
    call v_lit
    call v_ws
    lea rdx, [svg_lit_none]
    mov ecx, 4
    call v_lit
    jc .align
    mov ebx, PAR_NONE or PAR_DEFAULT
    jmp .mode
.align:
    ; xMinYMin .. xMaxYMax
    mov rax, rdi
    sub rax, rsi
    cmp rax, 8
    jb .default
    mov al, [rsi]
    or al, 0x20
    cmp al, 'x'
    jne .default
    mov al, [rsi + 4]
    or al, 0x20
    cmp al, 'y'
    jne .default
    lea rdx, [rsi + 1]
    call .which
    jc .default
    mov ebx, eax
    lea rdx, [rsi + 5]
    call .which
    jc .default
    shl eax, 4
    or ebx, eax
    add rsi, 8
.mode:
    call v_ws
    cmp rsi, rdi
    je .done
    lea rdx, [svg_lit_slice]
    mov ecx, 5
    push rsi
    call v_lit
    pop rax
    jnc .slice
    mov rsi, rax
    lea rdx, [svg_lit_meet]
    mov ecx, 4
    call v_lit
    jc .default
    jmp .tail
.slice:
    or ebx, PAR_SLICE
.tail:
    call v_ws
    cmp rsi, rdi
    jne .default
.done:
    mov eax, ebx
    pop rbx
    ret
.default:
    mov eax, PAR_DEFAULT
    pop rbx
    ret
; rdx = "Min" / "Mid" / "Max" (case-insensitive) -> CF clear, eax 0 / 1 / 2
.which:
    mov al, [rdx]
    or al, 0x20
    cmp al, 'm'
    jne .wbad
    mov al, [rdx + 1]
    or al, 0x20
    mov cl, [rdx + 2]
    or cl, 0x20
    cmp al, 'i'
    je .wi
    cmp al, 'a'
    jne .wbad
    cmp cl, 'x'
    jne .wbad
    mov eax, 2
    clc
    ret
.wi:
    cmp cl, 'n'
    je .wmin
    cmp cl, 'd'
    jne .wbad
    mov eax, 1
    clc
    ret
.wmin:
    xor eax, eax
    clc
    ret
.wbad:
    stc
    ret

; rdi = f64[6] out, rsi = viewBox f64[4], rdx = viewport f64 {x, y, w, h},
; ecx = preserveAspectRatio -> out = the viewBox -> viewport transform
; (SVG 2 §8.2 "equivalent transform of an SVG viewport").
v_viewport_xform:
    movsd xmm0, [rdx + 16]
    divsd xmm0, [rsi + 16]          ; sx
    movsd xmm1, [rdx + 24]
    divsd xmm1, [rsi + 24]          ; sy
    test ecx, PAR_NONE
    jnz .scaled
    test ecx, PAR_SLICE
    jnz .slice
    minsd xmm0, xmm1
    movapd xmm1, xmm0
    jmp .scaled
.slice:
    maxsd xmm0, xmm1
    movapd xmm1, xmm0
.scaled:
    xorpd xmm2, xmm2
    movsd [rdi + 0], xmm0
    movsd [rdi + 8], xmm2
    movsd [rdi + 16], xmm2
    movsd [rdi + 24], xmm1
    ; tx = vx - vbx sx (+ alignment), ty likewise
    movsd xmm2, [rsi + 0]
    mulsd xmm2, xmm0
    movsd xmm3, [rdx + 0]
    subsd xmm3, xmm2
    movsd xmm4, [rsi + 8]
    mulsd xmm4, xmm1
    movsd xmm5, [rdx + 8]
    subsd xmm5, xmm4
    test ecx, PAR_NONE
    jnz .store
    ; free space
    movsd xmm6, [rsi + 16]
    mulsd xmm6, xmm0
    movsd xmm7, [rdx + 16]
    subsd xmm7, xmm6                ; w - vbw s
    movsd xmm6, [rsi + 24]
    mulsd xmm6, xmm1
    movsd xmm8, [rdx + 24]
    subsd xmm8, xmm6
    mov eax, ecx
    and eax, 15
    cmp eax, 1
    jb .ydir
    ja .xmax
    mulsd xmm7, [svg_f64_half]
.xmax:
    addsd xmm3, xmm7
.ydir:
    mov eax, ecx
    shr eax, 4
    and eax, 15
    cmp eax, 1
    jb .store
    ja .ymax
    mulsd xmm8, [svg_f64_half]
.ymax:
    addsd xmm5, xmm8
.store:
    movsd [rdi + 32], xmm3
    movsd [rdi + 40], xmm5
    ret

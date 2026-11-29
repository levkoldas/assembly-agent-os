; svg_xml.inc - XML 1.0 tokenizer of lib/graphics/svg.asm (private).
;
; One left-to-right pass over the document (W3C XML 1.0 Fifth Edition,
; https://www.w3.org/TR/xml/; Namespaces in XML 1.0, https://www.w3.org/TR/
; xml-names/) building the element tree in scratch:
;   - prolog: optional UTF-8 BOM, XML declaration and processing
;     instructions, comments, a DOCTYPE whose internal subset is skipped
;     (bracket and quote aware); its declarations are not processed, so an
;     entity reference other than the five predefined ones fails (no DTD);
;   - elements with attributes ('"' or "'" quoted), self-closing tags and end
;     tags matched against the open-element stack by qualified name;
;   - character data and CDATA sections are kept (EL_CHARS nodes) only
;     inside text and tspan elements, the only elements whose content the
;     compiler reads; elsewhere they are scanned for well-formedness only;
;   - comments and processing instructions are skipped anywhere.
; Attribute values are entity-decoded and whitespace-normalised (XML 1.0
; 3.3.3: TAB, LF, CR -> space) into the string buffer; character data is
; entity-decoded with CR LF / CR -> LF (2.11).  Namespace declarations are
; bound per element (an element's own xmlns attributes are scanned before
; its name is resolved); elements outside the SVG namespace become
; EL_FOREIGN, attributes are kept only on SVG elements: unprefixed known
; names, xlink:href (XLink namespace) and xml:space.
; Costs: O(n) time for n document bytes; the string buffer needs at most n
; bytes (decoding never expands: a character reference of k bytes encodes
; at most k - 2 UTF-8 bytes).  Elements grow up from the scratch bottom and
; attributes down from the top; svg_xml_compact moves the attributes down
; next to the elements afterwards.

XML_MAX_DEPTH = 256                     ; open elements (any namespace)
XML_MAX_NS    = 64                      ; in-scope namespace bindings

NS_OTHER = 0
NS_SVG   = 1
NS_XLINK = 2

; Open-element stack entry (SS_OPEN): qualified name and namespace count.
OE_NAME  = 0                            ; u32 source offset
OE_LEN   = 4                            ; u32
OE_ELEM  = 8                            ; u32 element index
OE_NS    = 12                           ; u32 SS_NNS before the element
OE_BYTES = 16
; Namespace binding (SS_NS)
NB_PFX   = 0                            ; u32 source offset of the prefix
NB_PLEN  = 4                            ; u32 (0 = default namespace)
NB_KIND  = 8                            ; u32 NS_*
NB_BYTES = 16

; ---- character classes ----------------------------------------------------
; al = byte -> ZF set when it is XML whitespace (space, TAB, LF, CR).
macro XML_IS_WS {
local .done
    cmp al, ' '
    je .done
    cmp al, 9
    je .done
    cmp al, 10
    je .done
    cmp al, 13
.done:
}

; al = byte -> CF clear when it may continue an XML name (ASCII letters,
; digits, '_', ':', '-', '.', every byte >= 0x80: non-ASCII name characters
; are accepted without classification).
xml_name_char:
    cmp al, 0x80
    jae .yes
    cmp al, 'a'
    jb .upper
    cmp al, 'z'
    jbe .yes
    jmp .no
.upper:
    cmp al, 'A'
    jb .digit
    cmp al, 'Z'
    jbe .yes
    cmp al, '_'
    je .yes
    jmp .no
.digit:
    cmp al, '0'
    jb .punct
    cmp al, '9'
    jbe .yes
    cmp al, ':'
    je .yes
    jmp .no
.punct:
    cmp al, '-'
    je .yes
    cmp al, '.'
    je .yes
.no:
    stc
    ret
.yes:
    clc
    ret

; rsi = cursor -> rsi past XML whitespace (bounded by SS_END).
xml_skip_ws:
    mov rdx, [r15 + SS_END]
.loop:
    cmp rsi, rdx
    jae .done
    mov al, [rsi]
    XML_IS_WS
    jne .done
    inc rsi
    jmp .loop
.done:
    ret

; rsi = cursor at a name -> rsi past it, eax = length; SVG_E_XML when the
; first byte cannot start a name.
xml_name:
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae xml_bad
    mov al, [rsi]
    cmp al, '-'
    je xml_bad
    cmp al, '.'
    je xml_bad
    cmp al, '0'
    jb .first
    cmp al, '9'
    jbe xml_bad
.first:
    call xml_name_char
    jc xml_bad
    mov rcx, rsi
.loop:
    inc rsi
    cmp rsi, rdx
    jae .done
    mov al, [rsi]
    call xml_name_char
    jnc .loop
.done:
    mov rax, rsi
    sub rax, rcx
    ret

xml_bad:
    mov eax, SVG_E_XML
    jmp svg_fail

; rsi = cursor, rdi = terminator bytes (NUL-terminated ASCII) -> rsi past
; the terminator; SVG_E_XML when the document ends first.
xml_skip_to:
    push rbx
    mov rbx, rdi
.scan:
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae xml_bad
    xor ecx, ecx
.cmp:
    mov al, [rbx + rcx]
    test al, al
    jz .found
    lea r8, [rsi + rcx]
    cmp r8, rdx
    jae xml_bad
    cmp al, [r8]
    jne .next
    inc ecx
    jmp .cmp
.next:
    inc rsi
    jmp .scan
.found:
    add rsi, rcx
    pop rbx
    ret

; rsi = cursor, rdi = ASCII literal, ecx = its length -> ZF set when the
; document continues with it (bounded).
xml_starts:
    mov rax, [r15 + SS_END]
    sub rax, rsi
    cmp rax, rcx
    jb .no
    push rsi
    push rdi
    repe cmpsb
    pop rdi
    pop rsi
    ret
.no:
    or eax, 1                       ; ZF clear
    ret

; ---- strings ---------------------------------------------------------------
; Decoding writes at SS_STRP; the buffer has SS_LEN bytes, which every
; decoded value fits in (see the header).

; edi = code point -> its UTF-8 bytes appended at SS_STRP.
xml_put_utf8:
    mov rdx, [r15 + SS_STRP]
    cmp edi, 0x80
    jb .one
    cmp edi, 0x800
    jb .two
    cmp edi, 0x10000
    jb .three
    mov eax, edi
    shr eax, 18
    or al, 0xF0
    mov [rdx], al
    mov eax, edi
    shr eax, 12
    and al, 0x3F
    or al, 0x80
    mov [rdx + 1], al
    mov eax, edi
    shr eax, 6
    and al, 0x3F
    or al, 0x80
    mov [rdx + 2], al
    mov eax, edi
    and al, 0x3F
    or al, 0x80
    mov [rdx + 3], al
    add rdx, 4
    jmp .out
.three:
    mov eax, edi
    shr eax, 12
    or al, 0xE0
    mov [rdx], al
    mov eax, edi
    shr eax, 6
    and al, 0x3F
    or al, 0x80
    mov [rdx + 1], al
    mov eax, edi
    and al, 0x3F
    or al, 0x80
    mov [rdx + 2], al
    add rdx, 3
    jmp .out
.two:
    mov eax, edi
    shr eax, 6
    or al, 0xC0
    mov [rdx], al
    mov eax, edi
    and al, 0x3F
    or al, 0x80
    mov [rdx + 1], al
    add rdx, 2
    jmp .out
.one:
    mov [rdx], dil
    inc rdx
.out:
    mov [r15 + SS_STRP], rdx
    ret

; rsi = cursor just past '&' -> rsi past ';', the decoded character appended.
; Predefined entities and decimal / hexadecimal character references
; (XML 1.0 4.1, Char production: no NUL, surrogates or > 10FFFF).
xml_entity:
    push rbx
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae xml_bad
    cmp byte [rsi], '#'
    je .charref
    ; named: lt gt amp apos quot
    mov rbx, rsi
.name_end:
    cmp rsi, rdx
    jae xml_bad
    cmp byte [rsi], ';'
    je .named
    inc rsi
    mov rax, rsi
    sub rax, rbx
    cmp rax, 5
    ja xml_bad
    jmp .name_end
.named:
    mov rcx, rsi
    sub rcx, rbx
    inc rsi                         ; past ';'
    mov edi, '<'
    cmp ecx, 2
    jne .n3
    cmp word [rbx], 'lt'
    je .emit
    mov edi, '>'
    cmp word [rbx], 'gt'
    je .emit
    jmp xml_bad
.n3:
    cmp ecx, 3
    jne .n4
    mov edi, '&'
    cmp word [rbx], 'am'
    jne xml_bad
    cmp byte [rbx + 2], 'p'
    je .emit
    jmp xml_bad
.n4:
    cmp ecx, 4
    jne xml_bad
    mov edi, "'"
    cmp dword [rbx], 'apos'
    je .emit
    mov edi, '"'
    cmp dword [rbx], 'quot'
    je .emit
    jmp xml_bad
.charref:
    inc rsi
    xor edi, edi
    xor ecx, ecx                    ; digits
    cmp rsi, rdx
    jae xml_bad
    cmp byte [rsi], 'x'
    je .hex
.dec:
    cmp rsi, rdx
    jae xml_bad
    movzx eax, byte [rsi]
    cmp al, ';'
    je .ref_end
    sub eax, '0'
    cmp eax, 9
    ja xml_bad
    imul edi, edi, 10
    add edi, eax
    inc rsi
    inc ecx
    cmp edi, 0x110000
    jae xml_bad
    jmp .dec
.hex:
    inc rsi
.hexd:
    cmp rsi, rdx
    jae xml_bad
    movzx eax, byte [rsi]
    cmp al, ';'
    je .ref_end
    or eax, 0x20                    ; letters to lower case
    sub eax, '0'
    cmp eax, 9
    jbe .hexv
    sub eax, 'a' - '0'
    cmp eax, 5
    ja xml_bad
    add eax, 10
.hexv:
    shl edi, 4
    add edi, eax
    inc rsi
    inc ecx
    cmp edi, 0x110000
    jae xml_bad
    jmp .hexd
.ref_end:
    test ecx, ecx
    jz xml_bad
    inc rsi
    test edi, edi
    jz xml_bad
    mov eax, edi
    and eax, 0xFFFFF800
    cmp eax, 0xD800
    je xml_bad
.emit:
    call xml_put_utf8
    pop rbx
    ret

; rsi = cursor after the opening quote, ecx = quote byte -> rsi past the
; closing quote; the normalised, decoded value appended at SS_STRP.
xml_attr_value:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, ecx
.loop:
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae xml_bad
    movzx eax, byte [rsi]
    cmp eax, ebx
    je .done
    cmp al, '<'
    je xml_bad
    cmp al, '&'
    je .ent
    cmp al, 9
    je .space
    cmp al, 10
    je .space
    cmp al, 13
    je .space
.store:
    mov rdx, [r15 + SS_STRP]
    mov [rdx], al
    inc qword [r15 + SS_STRP]
    inc rsi
    jmp .loop
.space:
    mov al, ' '
    jmp .store
.ent:
    inc rsi
    call xml_entity
    jmp .loop
.done:
    inc rsi
    add rsp, 8
    pop r12
    pop rbx
    ret

; ---- namespaces ------------------------------------------------------------
; rdi = value start, ecx = raw value length -> eax NS_* by the namespace name.
xml_ns_kind:
    push rsi
    push rdi
    mov rsi, rdi
    cmp ecx, svg_ns_svg_len
    jne .xlink
    lea rdi, [svg_ns_svg]
    push rcx
    repe cmpsb
    pop rcx
    jne .other
    mov eax, NS_SVG
    jmp .out
.xlink:
    cmp ecx, svg_ns_xlink_len
    jne .other
    lea rdi, [svg_ns_xlink]
    repe cmpsb
    jne .other
    mov eax, NS_XLINK
    jmp .out
.other:
    mov eax, NS_OTHER
.out:
    pop rdi
    pop rsi
    ret

; rdi = prefix source address, ecx = prefix length (0 = default) -> eax
; NS_* of the innermost binding, NS_OTHER when unbound.
xml_ns_lookup:
    push rbx
    mov ebx, [r15 + SS_NNS]
.loop:
    test ebx, ebx
    jz .none
    dec ebx
    mov eax, ebx
    shl eax, 4
    lea r8, [r15 + SS_NS + rax]
    cmp [r8 + NB_PLEN], ecx
    jne .loop
    test ecx, ecx
    jz .hit
    mov r9d, [r8 + NB_PFX]
    add r9, [r15 + SS_SRC]
    xor edx, edx
.cmp:
    mov al, [r9 + rdx]
    cmp al, [rdi + rdx]
    jne .loop
    inc edx
    cmp edx, ecx
    jb .cmp
.hit:
    mov eax, [r8 + NB_KIND]
    pop rbx
    ret
.none:
    xor eax, eax
    pop rbx
    ret

; ---- elements ---------------------------------------------------------------
; esi = kind, edi = parent index (-1 for the root) -> eax new element index
; (appended as the parent's last child), rdx its record.
xml_new_element:
    mov eax, [r15 + SS_NELEM]
    mov rdx, [r15 + SS_BOT]
    lea rcx, [rdx + XE_BYTES]
    cmp rcx, [r15 + SS_ATTRTOP]
    ja svg_budget
    mov [r15 + SS_BOT], rcx
    inc dword [r15 + SS_NELEM]
    mov [rdx + XE_KIND], si
    mov word [rdx + XE_FLAGS], 0
    mov [rdx + XE_PARENT], edi
    mov dword [rdx + XE_FIRST], -1
    mov dword [rdx + XE_LAST], -1
    mov dword [rdx + XE_NEXT], -1
    mov ecx, [r15 + SS_NATTR]
    mov [rdx + XE_ATTR], ecx
    mov dword [rdx + XE_NATTR], 0
    cmp edi, -1
    je .out
    ; link under the parent
    mov r8d, edi
    shl r8, XE_SHIFT
    add r8, [r15 + SS_ELEMS]
    mov ecx, [r8 + XE_LAST]
    mov [r8 + XE_LAST], eax
    cmp ecx, -1
    jne .sibling
    mov [r8 + XE_FIRST], eax
    ret
.sibling:
    shl rcx, XE_SHIFT
    add rcx, [r15 + SS_ELEMS]
    mov [rcx + XE_NEXT], eax
.out:
    ret

; edi = attribute id, esi = string offset, edx = length -> one attribute
; record below SS_ATTRTOP.
xml_new_attr:
    mov rax, [r15 + SS_ATTRTOP]
    sub rax, XA_BYTES
    cmp rax, [r15 + SS_BOT]
    jb svg_budget
    mov [r15 + SS_ATTRTOP], rax
    mov [rax + XA_NAME], edi
    mov [rax + XA_VAL], esi
    mov [rax + XA_LEN], edx
    mov dword [rax + XA_PAD], 0
    inc dword [r15 + SS_NATTR]
    ret

; -> eax index of the innermost open element, -1 at top level.
xml_parent:
    mov eax, [r15 + SS_DEPTH]
    test eax, eax
    jz .none
    dec eax
    shl eax, 4
    mov eax, [r15 + SS_OPEN + rax + OE_ELEM]
    ret
.none:
    mov eax, -1
    ret

; -> eax nonzero when character data at this point is kept (the innermost
; open element is text or tspan).
xml_keep_chars:
    call xml_parent
    cmp eax, -1
    je .no
    shl rax, XE_SHIFT
    add rax, [r15 + SS_ELEMS]
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_TEXT
    je .yes
    cmp eax, EL_TSPAN
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rsi = character data start -> rsi at the next '<' (or the end); decoded
; content kept as an EL_CHARS node when xml_keep_chars, else only checked.
xml_chars:
    push rbx
    push r12
    push r13
    mov r12, [r15 + SS_STRP]        ; decoded start
    call xml_keep_chars
    mov r13d, eax
    mov ebx, [r15 + SS_DEPTH]
.loop:
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae .end
    movzx eax, byte [rsi]
    cmp al, '<'
    je .end
    cmp al, '&'
    je .ent
    test ebx, ebx
    jnz .content
    XML_IS_WS                       ; outside the root: whitespace only
    jne xml_bad
    inc rsi
    jmp .loop
.content:
    cmp al, 13
    jne .store
    ; CR LF and lone CR become LF
    lea rcx, [rsi + 1]
    cmp rcx, rdx
    jae .cr
    cmp byte [rcx], 10
    jne .cr
    inc rsi
.cr:
    mov al, 10
.store:
    mov rdx, [r15 + SS_STRP]
    mov [rdx], al
    inc qword [r15 + SS_STRP]
    inc rsi
    jmp .loop
.ent:
    test ebx, ebx
    jz xml_bad
    inc rsi
    call xml_entity
    jmp .loop
.end:
    mov rdx, [r15 + SS_STRP]
    test r13d, r13d
    jz .drop
    cmp rdx, r12
    je .out
    call xml_chars_node
    jmp .out
.drop:
    mov [r15 + SS_STRP], r12
.out:
    pop r13
    pop r12
    pop rbx
    ret

; r12 = decoded start, [SS_STRP] = its end -> an EL_CHARS node under the
; innermost open element (string offset in XE_ATTR, length in XE_NATTR).
xml_chars_node:
    push rsi
    call xml_parent
    mov edi, eax
    mov esi, EL_CHARS
    call xml_new_element
    mov rax, r12
    sub rax, [r15 + SS_STR]
    mov [rdx + XE_ATTR], eax
    mov rax, [r15 + SS_STRP]
    sub rax, r12
    mov [rdx + XE_NATTR], eax
    pop rsi
    ret

; rsi = cursor after "<![CDATA[" -> rsi past "]]>"; kept like character data.
xml_cdata:
    push rbx
    push r12
    sub rsp, 8
    cmp dword [r15 + SS_DEPTH], 0
    je xml_bad
    mov r12, [r15 + SS_STRP]
    call xml_keep_chars
    mov ebx, eax
.loop:
    mov rdx, [r15 + SS_END]
    lea rcx, [rsi + 3]
    cmp rcx, rdx
    ja xml_bad
    cmp byte [rsi], ']'
    jne .byte
    cmp word [rsi + 1], ']>'
    je .end
.byte:
    test ebx, ebx
    jz .skip
    movzx eax, byte [rsi]
    cmp al, 13
    jne .store
    lea rcx, [rsi + 1]
    cmp rcx, rdx
    jae .cr
    cmp byte [rcx], 10
    jne .cr
    inc rsi
.cr:
    mov al, 10
.store:
    mov rdx, [r15 + SS_STRP]
    mov [rdx], al
    inc qword [r15 + SS_STRP]
.skip:
    inc rsi
    jmp .loop
.end:
    add rsi, 3
    test ebx, ebx
    jz .out
    cmp [r15 + SS_STRP], r12
    je .out
    call xml_chars_node
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rsi = cursor after "<!DOCTYPE" -> rsi past its closing '>' (internal
; subset in brackets and quoted literals skipped).
xml_doctype:
    xor ecx, ecx                    ; bracket depth
.loop:
    mov rdx, [r15 + SS_END]
    cmp rsi, rdx
    jae xml_bad
    movzx eax, byte [rsi]
    inc rsi
    cmp al, '"'
    je .quote
    cmp al, "'"
    je .quote
    cmp al, '['
    je .open
    cmp al, ']'
    je .close
    cmp al, '>'
    jne .loop
    test ecx, ecx
    jnz .loop
    ret
.open:
    inc ecx
    jmp .loop
.close:
    dec ecx
    jmp .loop
.quote:
    cmp rsi, rdx
    jae xml_bad
    cmp [rsi], al
    je .qend
    inc rsi
    jmp .quote
.qend:
    inc rsi
    jmp .loop

; rsi = cursor at a start tag's name -> rsi past the tag; the element, its
; namespace bindings and attributes recorded and pushed (unless empty).
XST_NAME  = 0                       ; qualified name address
XST_NLEN  = 8
XST_ATTRS = 16                      ; first attribute byte
XST_NS0   = 24                      ; SS_NNS before the element
XST_ELEM  = 28
XST_KIND  = 32
XST_FRAME = 40
xml_start_tag:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, XST_FRAME
    mov [rsp + XST_NAME], rsi
    call xml_name
    mov [rsp + XST_NLEN], rax
    mov [rsp + XST_ATTRS], rsi
    mov eax, [r15 + SS_NNS]
    mov [rsp + XST_NS0], eax
    ; pass 1: namespace declarations
.ns_attr:
    call xml_skip_ws
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    mov al, [rsi]
    cmp al, '>'
    je .ns_done
    cmp al, '/'
    je .ns_done
    mov rbx, rsi                    ; name
    call xml_name
    mov r12d, eax
    call xml_skip_ws
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    cmp byte [rsi], '='
    jne xml_bad
    inc rsi
    call xml_skip_ws
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    movzx ecx, byte [rsi]
    cmp cl, '"'
    je .ns_q
    cmp cl, "'"
    jne xml_bad
.ns_q:
    inc rsi
    mov r13, rsi                    ; raw value
.ns_v:
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    cmp [rsi], cl
    je .ns_vend
    inc rsi
    jmp .ns_v
.ns_vend:
    mov r14, rsi
    inc rsi
    ; xmlns or xmlns:prefix?
    cmp r12d, 5
    jb .ns_attr
    cmp dword [rbx], 'xmln'
    jne .ns_attr
    cmp byte [rbx + 4], 's'
    jne .ns_attr
    xor ebp, ebp                    ; prefix length
    lea rdx, [rbx + 5]
    cmp r12d, 5
    je .ns_bind
    cmp byte [rbx + 5], ':'
    jne .ns_attr
    lea rdx, [rbx + 6]
    lea ebp, [r12 - 6]
    test ebp, ebp
    jz xml_bad
.ns_bind:
    mov eax, [r15 + SS_NNS]
    cmp eax, XML_MAX_NS
    jae svg_depth
    shl eax, 4
    lea r8, [r15 + SS_NS + rax]
    sub rdx, [r15 + SS_SRC]
    mov [r8 + NB_PFX], edx
    mov [r8 + NB_PLEN], ebp
    mov rdi, r13
    mov rcx, r14
    sub rcx, r13
    call xml_ns_kind
    mov [r8 + NB_KIND], eax
    inc dword [r15 + SS_NNS]
    jmp .ns_attr
.ns_done:
    ; element namespace and kind
    mov rdi, [rsp + XST_NAME]
    mov rcx, [rsp + XST_NLEN]
    xor ebx, ebx                    ; prefix length
.colon:
    cmp ebx, ecx
    jae .no_prefix
    cmp byte [rdi + rbx], ':'
    je .prefixed
    inc ebx
    jmp .colon
.no_prefix:
    xor ecx, ecx
    call xml_ns_lookup
    mov rsi, [rsp + XST_NAME]
    mov rdx, [rsp + XST_NLEN]
    jmp .kind
.prefixed:
    mov ecx, ebx
    call xml_ns_lookup
    mov rsi, [rsp + XST_NAME]
    lea rsi, [rsi + rbx + 1]
    mov rdx, [rsp + XST_NLEN]
    sub rdx, rbx
    dec rdx
.kind:
    cmp eax, NS_SVG
    jne .foreign
    mov rdi, rsi
    lea rsi, [svg_element_names]
    call svg_name_lookup
    jmp .kinded
.foreign:
    mov eax, EL_FOREIGN
.kinded:
    mov [rsp + XST_KIND], eax
    call xml_parent
    mov edi, eax
    mov esi, [rsp + XST_KIND]
    cmp edi, -1
    jne .make
    ; the root element
    cmp dword [r15 + SS_ROOT], -1
    jne xml_bad
    cmp esi, EL_SVG
    jne svg_bad_root
.make:
    call xml_new_element
    mov [rsp + XST_ELEM], eax
    cmp dword [r15 + SS_ROOT], -1
    jne .attrs
    mov [r15 + SS_ROOT], eax
.attrs:
    ; pass 2: attributes of SVG elements
    mov rsi, [rsp + XST_ATTRS]
.attr:
    call xml_skip_ws
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    mov al, [rsi]
    cmp al, '>'
    je .open
    cmp al, '/'
    je .empty
    mov rbx, rsi
    call xml_name
    mov r12d, eax
    call xml_skip_ws
    inc rsi                         ; '=' (checked in pass 1)
    call xml_skip_ws
    movzx ecx, byte [rsi]
    inc rsi
    cmp dword [rsp + XST_KIND], EL_FOREIGN
    je .skip_value
    ; attribute id
    mov rdi, rbx
    mov edx, r12d
    push rsi
    push rcx
    call svg_attr_id
    pop rcx
    pop rsi
    test eax, eax
    jz .skip_value
    mov r13d, eax
    mov r14, [r15 + SS_STRP]
    call xml_attr_value
    push rsi                        ; cursor
    mov edi, r13d
    mov rax, r14
    sub rax, [r15 + SS_STR]
    mov esi, eax
    mov rdx, [r15 + SS_STRP]
    sub rdx, r14
    call xml_new_attr
    pop rsi
    jmp .attr
.skip_value:
    ; still decode for well-formedness, then drop the bytes
    mov r14, [r15 + SS_STRP]
    call xml_attr_value
    mov [r15 + SS_STRP], r14
    jmp .attr
.empty:
    inc rsi
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    cmp byte [rsi], '>'
    jne xml_bad
    inc rsi
    call .finish
    ; an empty element closes at once: drop its bindings
    mov eax, [rsp + XST_NS0]
    mov [r15 + SS_NNS], eax
    jmp .out
.open:
    inc rsi
    call .finish
    mov eax, [r15 + SS_DEPTH]
    cmp eax, XML_MAX_DEPTH
    jae svg_depth
    shl eax, 4
    lea r8, [r15 + SS_OPEN + rax]
    mov rax, [rsp + XST_NAME]
    sub rax, [r15 + SS_SRC]
    mov [r8 + OE_NAME], eax
    mov rax, [rsp + XST_NLEN]
    mov [r8 + OE_LEN], eax
    mov eax, [rsp + XST_ELEM]
    mov [r8 + OE_ELEM], eax
    mov eax, [rsp + XST_NS0]
    mov [r8 + OE_NS], eax
    inc dword [r15 + SS_DEPTH]
.out:
    add rsp, XST_FRAME
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.finish:
    ; attribute count of the element
    mov eax, [rsp + 8 + XST_ELEM]
    shl rax, XE_SHIFT
    add rax, [r15 + SS_ELEMS]
    mov ecx, [r15 + SS_NATTR]
    sub ecx, [rax + XE_ATTR]
    mov [rax + XE_NATTR], ecx
    ret

; rsi = cursor after "</" -> rsi past '>', the matching element popped.
xml_end_tag:
    push rbx
    mov rbx, rsi
    call xml_name
    mov ecx, eax
    call xml_skip_ws
    cmp rsi, [r15 + SS_END]
    jae xml_bad
    cmp byte [rsi], '>'
    jne xml_bad
    inc rsi
    mov eax, [r15 + SS_DEPTH]
    test eax, eax
    jz xml_bad
    dec eax
    mov [r15 + SS_DEPTH], eax
    shl eax, 4
    lea r8, [r15 + SS_OPEN + rax]
    cmp [r8 + OE_LEN], ecx
    jne xml_bad
    mov edi, [r8 + OE_NAME]
    add rdi, [r15 + SS_SRC]
    xor edx, edx
.cmp:
    cmp edx, ecx
    jae .match
    mov al, [rdi + rdx]
    cmp al, [rbx + rdx]
    jne xml_bad
    inc edx
    jmp .cmp
.match:
    mov eax, [r8 + OE_NS]
    mov [r15 + SS_NNS], eax
    pop rbx
    ret

; Whole document -> element tree (SS_ELEMS, SS_NELEM, attributes below
; SS_ATTRTOP), SS_ROOT.
svg_xml_parse:
    push rbx
    mov rsi, [r15 + SS_SRC]
    mov rax, [r15 + SS_END]
    sub rax, rsi
    cmp rax, 3
    jb .loop
    cmp word [rsi], 0xBBEF
    jne .loop
    cmp byte [rsi + 2], 0xBF
    jne .loop
    add rsi, 3
.loop:
    cmp rsi, [r15 + SS_END]
    jae .end
    cmp byte [rsi], '<'
    je .markup
    call xml_chars
    jmp .loop
.markup:
    lea rdi, [xml_lit_comment]
    mov ecx, 4
    call xml_starts
    jne .not_comment
    add rsi, 4
    lea rdi, [xml_lit_comment_end]
    call xml_skip_to
    jmp .loop
.not_comment:
    lea rdi, [xml_lit_cdata]
    mov ecx, 9
    call xml_starts
    jne .not_cdata
    add rsi, 9
    call xml_cdata
    jmp .loop
.not_cdata:
    lea rdi, [xml_lit_doctype]
    mov ecx, 9
    call xml_starts
    jne .not_doctype
    cmp dword [r15 + SS_ROOT], -1
    jne xml_bad
    add rsi, 9
    call xml_doctype
    jmp .loop
.not_doctype:
    lea rcx, [rsi + 1]
    cmp rcx, [r15 + SS_END]
    jae xml_bad
    mov al, [rsi + 1]
    cmp al, '?'
    je .pi
    cmp al, '/'
    je .end_tag
    cmp al, '!'
    je xml_bad
    ; a start tag; nothing may follow the root element but misc
    cmp dword [r15 + SS_DEPTH], 0
    jne .start
    cmp dword [r15 + SS_ROOT], -1
    jne xml_bad
.start:
    inc rsi
    call xml_start_tag
    jmp .loop
.pi:
    add rsi, 2
    lea rdi, [xml_lit_pi_end]
    call xml_skip_to
    jmp .loop
.end_tag:
    add rsi, 2
    call xml_end_tag
    jmp .loop
.end:
    cmp dword [r15 + SS_DEPTH], 0
    jne xml_bad
    cmp dword [r15 + SS_ROOT], -1
    je svg_bad_root
    pop rbx
    ret

; Move the attribute records (stored downward from SS_TOP) to ascending
; order right after the elements; SS_ATTRS, SS_BOT updated.
svg_xml_compact:
    mov rdi, [r15 + SS_BOT]
    add rdi, 15
    and rdi, -16
    mov [r15 + SS_ATTRS], rdi
    mov ecx, [r15 + SS_NATTR]
    mov rsi, [r15 + SS_TOP]
.copy:
    test ecx, ecx
    jz .done
    sub rsi, XA_BYTES
    movdqu xmm0, [rsi]
    movdqu [rdi], xmm0
    add rdi, XA_BYTES
    dec ecx
    jmp .copy
.done:
    mov [r15 + SS_BOT], rdi
    mov rax, [r15 + SS_TOP]
    mov [r15 + SS_ATTRTOP], rax
    ret

; svg_text.inc - text and tspan of lib/graphics/svg.asm (private).
;
; SVG 2 §11 text layout reduced to what static horizontal text needs:
;   1. collection: the text element's character data in document order
;      (tspan descendants included, display:none skipped), whitespace per
;      xml:space (default: newlines removed, tabs to spaces, runs of spaces
;      collapsed, leading and trailing spaces dropped; preserve: newlines
;      and tabs to spaces), each addressable character (code point) tagged
;      with its style run and with the x / y / dx / dy list entries that
;      address it (the innermost element whose list has an entry for it
;      wins, §11.8.2);
;   2. text chunks start at characters with an absolute x or y; inside a
;      chunk a character with dx / dy starts a new segment at the shifted
;      pen.  Each segment is shaped and positioned by para_layout on one
;      unbreakable line (bidi, script itemization, shaping and font fallback
;      are the paragraph engine's), with the run faces (family, weight,
;      italic) and sizes; the pen advances by the sum of glyph advances;
;   3. text-anchor (of the chunk's first character) shifts the chunk by
;      -advance (end) or -advance / 2 (middle);
;   4. glyph outlines (font_outline_work, font units scaled by size / upem,
;      y flipped) are appended as paths: one path per run piece (render
;      mode: fill / stroke commands with the run's paints and the whole
;      text's bounding box for objectBoundingBox paint servers) or all
;      glyphs in one path (clip mode).
; Precision: layout runs at the text size times K = 2^k (the smallest k
; with min size * K >= 256, k <= 16) so the 26.6 positions keep at least
; 1/16384 em, and are divided by K afterwards (outlines are unhinted and
; scale linearly).  Bitmap fallback glyphs (FACE_COZETTE) have no outline:
; they are counted in SVG_TREE_UNSUPPORTED.
; Memory: top scratch for the characters (32 bytes each), styles of the
; runs, pieces and the two paragraph buffers of a chunk's segments,
; released when the text is done.

; character record
TC_OFF   = 0                            ; u32 byte offset in the text buffer
TC_LEN   = 4                            ; u32 bytes
TC_RUN   = 8                            ; u32 style run
TC_FLAGS = 12                           ; u32 TCF_*
TC_X     = 16                           ; f32
TC_Y     = 20
TC_DX    = 24
TC_DY    = 28
TC_BYTES = 32
TCF_X  = 1
TCF_Y  = 2
TCF_DX = 4
TCF_DY = 8

; position list frame (one per text / tspan on the collection path)
TF_START = 0                            ; u32 first character index
TF_N     = 4                            ; u32 x4: entries of x, y, dx, dy
TF_LIST  = 24                           ; qword x4: f32 arrays
TF_BYTES = 56

; piece record (render mode)
TP_SEGS  = 0                            ; u32 tree offset
TP_N     = 4                            ; u32 segments
TP_RUN   = 8                            ; u32
TP_BYTES = 12

; segment record (one chunk at a time)
TS_LAYOUT = 0                           ; qword LAYOUT
TS_PX     = 8                           ; f64 pen x
TS_PY     = 16                          ; f64 pen y
TS_MAP    = 24                          ; qword u32 para run -> style run
TS_BYTES2 = 32

; frame of svg_text (rbp based)
TX_STYLE  = 0                           ; qword text style
TX_CTM    = 8                           ; qword f64[6]
TX_ELEM   = 16
TX_MODE   = 20
TX_TOP    = 24                          ; saved SS_TOP
TX_BUF    = 32                          ; qword text bytes
TX_NBYTES = 40                          ; u32
TX_CHARS  = 48                          ; qword TC array
TX_NCH    = 56                          ; u32
TX_RUNS   = 64                          ; qword ST_BYTES styles
TX_NRUNS  = 72                          ; u32
TX_FRAMES = 80                          ; qword TF stack
TX_NFR    = 88                          ; u32
TX_PIECES = 96                          ; qword TP array
TX_NPC    = 104                         ; u32
TX_SPACE  = 108                         ; u32 last emitted char was a collapsible space
TX_K      = 112                         ; f64 layout scale
TX_PX     = 120                         ; f64 pen
TX_PY     = 128
TX_X0     = 136                         ; f64 chunk start x
TX_SEGS   = 144                         ; qword TS array of the chunk
TX_NSEG   = 152                         ; u32
TX_I      = 156                         ; u32 character cursor
TX_ANCHOR = 160                         ; u32
TX_CURRUN = 164                         ; u32 run of the open piece, -1
TX_BOX    = 168                         ; f64[4]
TX_CHMARK = 200                         ; qword SS_TOP at the chunk start
TX_SHIFT  = 208                         ; f64 anchor shift
TX_MAXC   = 216                         ; u32 character capacity
TX_MAXR   = 220                         ; u32 run capacity
TX_PIN    = 224                         ; PARA_IN_BYTES
TX_FRAME  = TX_PIN + PARA_IN_BYTES + 8

; edi = text element, rsi = its computed style, rdx = f64[6] user space,
; ecx = 0 render / 1 clip -> render: commands appended; clip: eax tree
; offset of one path of every glyph, edx its segments (0: no glyphs).
svg_text:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, TX_FRAME
    mov rbp, rsp
    mov [rbp + TX_ELEM], edi
    mov [rbp + TX_STYLE], rsi
    mov [rbp + TX_CTM], rdx
    mov [rbp + TX_MODE], ecx
    mov rax, [r15 + SS_TOP]
    mov [rbp + TX_TOP], rax
    ; capacities from the subtree: bytes of character data, elements
    mov edi, [rbp + TX_ELEM]
    xor ebx, ebx                    ; bytes
    xor r12d, r12d                  ; elements
    call .measure
    mov [rbp + TX_MAXC], ebx
    lea eax, [r12 + 1]
    mov [rbp + TX_MAXR], eax
    lea edi, [rbx + 16]
    call svg_top_alloc
    mov [rbp + TX_BUF], rax
    mov edi, ebx
    inc edi
    shl edi, 5
    call svg_top_alloc
    mov [rbp + TX_CHARS], rax
    mov edi, [rbp + TX_MAXR]
    imul edi, edi, ST_BYTES
    call svg_top_alloc
    mov [rbp + TX_RUNS], rax
    mov edi, SVG_MAX_NEST * TF_BYTES
    call svg_top_alloc
    mov [rbp + TX_FRAMES], rax
    lea edi, [rbx * 2 + 4]
    imul edi, edi, TP_BYTES
    call svg_top_alloc
    mov [rbp + TX_PIECES], rax
    xor eax, eax
    mov [rbp + TX_NBYTES], eax
    mov [rbp + TX_NCH], eax
    mov [rbp + TX_NRUNS], eax
    mov [rbp + TX_NFR], eax
    mov [rbp + TX_NPC], eax
    mov dword [rbp + TX_SPACE], 1   ; leading spaces collapse
    ; collection
    mov edi, [rbp + TX_ELEM]
    mov rsi, [rbp + TX_STYLE]
    call .collect
    ; trailing collapsible space
    mov ecx, [rbp + TX_NCH]
    test ecx, ecx
    jz .empty
    dec ecx
    imul rax, rcx, TC_BYTES
    add rax, [rbp + TX_CHARS]
    mov edx, [rax + TC_OFF]
    add rdx, [rbp + TX_BUF]
    cmp byte [rdx], ' '
    jne .collected
    mov edx, [rax + TC_RUN]
    imul rdx, rdx, ST_BYTES
    add rdx, [rbp + TX_RUNS]
    cmp dword [rdx + ST_SPACE], 0
    jne .collected
    mov [rbp + TX_NCH], ecx
    mov eax, [rax + TC_OFF]
    mov [rbp + TX_NBYTES], eax
    test ecx, ecx
    jz .empty
.collected:
    ; layout scale K
    call .scale
    ; clip mode: one path
    cmp dword [rbp + TX_MODE], 0
    je .render_mode
    call pb_begin
.render_mode:
    mov dword [rbp + TX_CURRUN], -1
    xorpd xmm0, xmm0
    movsd [rbp + TX_PX], xmm0
    movsd [rbp + TX_PY], xmm0
    mov dword [rbp + TX_I], 0
.chunk:
    mov eax, [rbp + TX_I]
    cmp eax, [rbp + TX_NCH]
    jae .chunks_done
    mov rax, [r15 + SS_TOP]
    mov [rbp + TX_CHMARK], rax
    ; segment records: at most one per character
    mov edi, [rbp + TX_NCH]
    shl edi, 5
    call svg_top_alloc
    mov [rbp + TX_SEGS], rax
    mov dword [rbp + TX_NSEG], 0
    mov ecx, [rbp + TX_I]
    call .apply_pos
    movsd xmm0, [rbp + TX_PX]
    movsd [rbp + TX_X0], xmm0
    mov ecx, [rbp + TX_I]
    call .char
    mov edx, [rax + TC_RUN]
    imul rdx, rdx, ST_BYTES
    add rdx, [rbp + TX_RUNS]
    mov eax, [rdx + ST_ANCHOR]
    mov [rbp + TX_ANCHOR], eax
.segment:
    ; [i, j): up to the next character with a position attribute
    mov r12d, [rbp + TX_I]
    lea r13d, [r12 + 1]
.seg_end:
    cmp r13d, [rbp + TX_NCH]
    jae .seg_found
    mov ecx, r13d
    call .char
    test dword [rax + TC_FLAGS], TCF_X or TCF_Y or TCF_DX or TCF_DY
    jnz .seg_found
    inc r13d
    jmp .seg_end
.seg_found:
    mov edi, r12d
    mov esi, r13d
    call .layout
    mov [rbp + TX_I], r13d
    cmp r13d, [rbp + TX_NCH]
    jae .chunk_end
    mov ecx, r13d
    call .char
    test dword [rax + TC_FLAGS], TCF_X or TCF_Y
    jnz .chunk_end
    mov ecx, r13d
    call .apply_pos
    jmp .segment
.chunk_end:
    ; anchor shift
    xorpd xmm0, xmm0
    mov eax, [rbp + TX_ANCHOR]
    test eax, eax
    jz .shifted
    movsd xmm0, [rbp + TX_X0]
    subsd xmm0, [rbp + TX_PX]       ; -advance
    cmp eax, 1
    jne .shifted
    mulsd xmm0, [svg_f64_half]
.shifted:
    movsd [rbp + TX_SHIFT], xmm0
    call .emit_chunk
    mov rax, [rbp + TX_CHMARK]
    mov [r15 + SS_TOP], rax
    jmp .chunk
.chunks_done:
    cmp dword [rbp + TX_MODE], 0
    je .commands
    call pb_end
    jmp .out
.commands:
    call .end_piece
    call .draw
.empty:
    xor eax, eax
    xor edx, edx
.out:
    mov rcx, [rbp + TX_TOP]
    mov [r15 + SS_TOP], rcx
    add rsp, TX_FRAME
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ecx = character index -> rax its record
.char:
    imul rax, rcx, TC_BYTES
    add rax, [rbp + TX_CHARS]
    ret

; ecx = character -> pen moved by its x / y (absolute) and dx / dy
.apply_pos:
    call .char
    mov edx, [rax + TC_FLAGS]
    test edx, TCF_X
    jz .ap_y
    cvtss2sd xmm0, [rax + TC_X]
    movsd [rbp + TX_PX], xmm0
.ap_y:
    test edx, TCF_Y
    jz .ap_dx
    cvtss2sd xmm0, [rax + TC_Y]
    movsd [rbp + TX_PY], xmm0
.ap_dx:
    test edx, TCF_DX
    jz .ap_dy
    cvtss2sd xmm0, [rax + TC_DX]
    addsd xmm0, [rbp + TX_PX]
    movsd [rbp + TX_PX], xmm0
.ap_dy:
    test edx, TCF_DY
    jz .ap_out
    cvtss2sd xmm0, [rax + TC_DY]
    addsd xmm0, [rbp + TX_PY]
    movsd [rbp + TX_PY], xmm0
.ap_out:
    ret

; edi = element -> ebx += bytes of character data below it, r12d +=
; elements below it (recursive over the tree; bounded by the nesting).
.measure:
    push r13
    call svg_elem
    mov r13d, [rax + XE_FIRST]
.m_child:
    cmp r13d, -1
    je .m_done
    mov edi, r13d
    call svg_elem
    cmp word [rax + XE_KIND], EL_CHARS
    jne .m_elem
    add ebx, [rax + XE_NATTR]
    jmp .m_next
.m_elem:
    inc r12d
    mov edi, r13d
    call .measure
.m_next:
    mov edi, r13d
    call svg_elem
    mov r13d, [rax + XE_NEXT]
    jmp .m_child
.m_done:
    pop r13
    ret

; layout scale: K = 2^k, the smallest k <= 16 with min run size * K >= 256
.scale:
    movsd xmm1, [svg_f64_inf]
    xor ecx, ecx
.sc_run:
    cmp ecx, [rbp + TX_NRUNS]
    jae .sc_min
    imul rax, rcx, ST_BYTES
    add rax, [rbp + TX_RUNS]
    minsd xmm1, [rax + ST_FSIZE]
    inc ecx
    jmp .sc_run
.sc_min:
    movsd xmm0, [svg_f64_one]
    xor ecx, ecx
.sc_k:
    movapd xmm2, xmm1
    mulsd xmm2, xmm0
    ucomisd xmm2, [svg_f64_256]
    jae .sc_done
    cmp ecx, 16
    jae .sc_done
    addsd xmm0, xmm0
    inc ecx
    jmp .sc_k
.sc_done:
    movsd [rbp + TX_K], xmm0
    ret

; edi = element, rsi = its computed style -> its characters collected (run,
; position lists frame), recursively through tspan.
.collect:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, ST_BYTES + 8
    mov ebx, edi
    mov r14, rsi
    ; new run
    mov eax, [rbp + TX_NRUNS]
    cmp eax, [rbp + TX_MAXR]
    jae .c_out
    mov r13d, eax                   ; this element's run
    inc dword [rbp + TX_NRUNS]
    imul rdi, rax, ST_BYTES
    add rdi, [rbp + TX_RUNS]
    mov rsi, r14
    mov ecx, ST_BYTES / 8
    rep movsq
    ; position lists frame
    mov eax, [rbp + TX_NFR]
    cmp eax, SVG_MAX_NEST
    jae svg_depth
    inc dword [rbp + TX_NFR]
    imul r12, rax, TF_BYTES
    add r12, [rbp + TX_FRAMES]
    mov eax, [rbp + TX_NCH]
    mov [r12 + TF_START], eax
    xor ecx, ecx
.c_list:
    push rcx
    lea rax, [svg_text_lists]
    movzx esi, byte [rax + rcx]
    mov edi, ebx
    mov edx, ecx
    and edx, 1                      ; x / dx: AX_X, y / dy: AX_Y
    call .parse_list
    pop rcx
    mov [r12 + TF_N + rcx * 4], eax
    mov [r12 + TF_LIST + rcx * 8], rdx
    inc ecx
    cmp ecx, 4
    jb .c_list
    ; children
    mov edi, ebx
    call svg_elem
    mov ebx, [rax + XE_FIRST]
.c_child:
    cmp ebx, -1
    je .c_children_done
    mov edi, ebx
    call svg_elem
    movzx eax, word [rax + XE_KIND]
    cmp eax, EL_CHARS
    je .c_chars
    cmp eax, EL_TSPAN
    je .c_tspan
    cmp eax, EL_UNSUPPORTED
    jb .c_next
    cmp eax, EL_FOREIGN
    jae .c_next
    inc dword [r15 + SS_UNSUP]
    jmp .c_next
.c_tspan:
    mov edi, ebx
    lea rsi, [rsp]
    mov rdx, r14
    call svg_cascade
    cmp dword [rsp + ST_DISPLAY], 0
    jne .c_next
    mov edi, ebx
    lea rsi, [rsp]
    call .collect
    jmp .c_next
.c_chars:
    mov edi, ebx
    mov esi, r13d
    call .chars
.c_next:
    mov edi, ebx
    call svg_elem
    mov ebx, [rax + XE_NEXT]
    jmp .c_child
.c_children_done:
    dec dword [rbp + TX_NFR]
.c_out:
    add rsp, ST_BYTES + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = element, esi = list attribute, edx = AX_* -> eax entries, rdx f32
; array (top scratch); 0 entries when absent.  Parsing stops at the first
; invalid entry.
.parse_list:
    push rbx
    push r12
    push r13
    mov r12d, edx
    call attr_get
    jc .pl_none
    ; at most (length + 1) / 2 entries
    mov rax, rdi
    sub rax, rsi
    push rsi
    push rdi
    lea rdi, [rax * 2 + 16]
    call svg_top_alloc
    pop rdi
    pop rsi
    mov r13, rax
    xor ebx, ebx
.pl_next:
    call v_comma_ws
    cmp rsi, rdi
    jae .pl_done
    mov ecx, r12d
    call v_length
    jc .pl_done
    cvtsd2ss xmm0, xmm0
    movss [r13 + rbx * 4], xmm0
    inc ebx
    jmp .pl_next
.pl_done:
    mov eax, ebx
    mov rdx, r13
    pop r13
    pop r12
    pop rbx
    ret
.pl_none:
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    ret

; edi = EL_CHARS node, esi = run -> its characters appended after
; whitespace processing (the run's xml:space).
.chars:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r13d, esi
    call svg_elem
    mov r12d, [rax + XE_NATTR]      ; bytes
    mov ebx, [rax + XE_ATTR]
    add rbx, [r15 + SS_STR]         ; source
    add r12, rbx                    ; end
    imul rax, r13, ST_BYTES
    add rax, [rbp + TX_RUNS]
    mov r14d, [rax + ST_SPACE]      ; preserve
.ch_loop:
    cmp rbx, r12
    jae .ch_done
    movzx eax, byte [rbx]
    ; code point length from the lead byte (ill-formed bytes stay single)
    mov ecx, 1
    cmp al, 0xC0
    jb .ch_len
    mov ecx, 2
    cmp al, 0xE0
    jb .ch_len
    mov ecx, 3
    cmp al, 0xF0
    jb .ch_len
    mov ecx, 4
.ch_len:
    lea rdx, [rbx + rcx]
    cmp rdx, r12
    jbe .ch_fits
    mov ecx, 1
.ch_fits:
    cmp ecx, 1
    jne .ch_emit
    cmp al, 10
    je .ch_newline
    cmp al, 13
    je .ch_newline
    cmp al, 9
    je .ch_space
    cmp al, ' '
    je .ch_space_plain
    jmp .ch_emit
.ch_newline:
    test r14d, r14d
    jz .ch_skip                     ; default: newlines are removed
.ch_space:
    mov al, ' '
.ch_space_plain:
    test r14d, r14d
    jnz .ch_emit_space
    cmp dword [rbp + TX_SPACE], 0
    jne .ch_skip                    ; collapsed
    mov dword [rbp + TX_SPACE], 1
    jmp .ch_emit_space
.ch_emit:
    mov dword [rbp + TX_SPACE], 0
    jmp .ch_store
.ch_emit_space:
    ; the stored byte is a space (tabs and newlines become one)
    mov edx, [rbp + TX_NCH]
    cmp edx, [rbp + TX_MAXC]
    jae .ch_skip
    mov rdx, [rbp + TX_BUF]
    mov eax, [rbp + TX_NBYTES]
    mov byte [rdx + rax], ' '
    mov ecx, 1
    call .ch_record
    jmp .ch_skip
.ch_store:
    mov edx, [rbp + TX_NCH]
    cmp edx, [rbp + TX_MAXC]
    jae .ch_skip
    mov rdx, [rbp + TX_BUF]
    mov eax, [rbp + TX_NBYTES]
    xor r8d, r8d
.ch_copy:
    mov r9b, [rbx + r8]
    mov [rdx + rax], r9b
    inc eax
    inc r8d
    cmp r8d, ecx
    jb .ch_copy
    call .ch_record
.ch_skip:
    add rbx, rcx
    jmp .ch_loop
.ch_done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; ecx = bytes just stored at TX_NBYTES -> a character record (run r13d,
; positions from the innermost frame with an entry for it)
.ch_record:
    push rcx
    mov eax, [rbp + TX_NCH]
    imul r9, rax, TC_BYTES
    add r9, [rbp + TX_CHARS]
    mov edx, [rbp + TX_NBYTES]
    mov [r9 + TC_OFF], edx
    mov [r9 + TC_LEN], ecx
    add [rbp + TX_NBYTES], ecx
    mov [r9 + TC_RUN], r13d
    mov dword [r9 + TC_FLAGS], 0
    ; list k = x, y, dx, dy
    xor r10d, r10d
.cr_list:
    mov r11d, [rbp + TX_NFR]
.cr_frame:
    test r11d, r11d
    jz .cr_list_next
    dec r11d
    imul r8, r11, TF_BYTES
    add r8, [rbp + TX_FRAMES]
    mov edx, eax
    sub edx, [r8 + TF_START]        ; index inside the element
    cmp edx, [r8 + TF_N + r10 * 4]
    jae .cr_frame
    mov r8, [r8 + TF_LIST + r10 * 8]
    movss xmm0, [r8 + rdx * 4]
    movss [r9 + TC_X + r10 * 4], xmm0
    bts dword [r9 + TC_FLAGS], r10d
.cr_list_next:
    inc r10d
    cmp r10d, 4
    jb .cr_list
    inc dword [rbp + TX_NCH]
    pop rcx
    ret

; edi = first character, esi = end -> one segment laid out at the pen
; (record in TX_SEGS), the pen advanced by its advance.
.layout:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12d, edi
    mov r13d, esi
    ; run array: one PARA_RUN per change of style run
    mov edi, r13d
    sub edi, r12d
    mov r14d, edi                   ; characters (>= runs)
    imul edi, edi, PARA_RUN_BYTES
    call svg_top_alloc
    mov rbx, rax                    ; PARA_RUN array
    mov edi, r14d
    shl edi, 2
    call svg_top_alloc
    mov [rsp], rax                  ; map: para run -> style run
    mov ecx, r12d
    call .char
    mov r8d, [rax + TC_OFF]         ; segment start byte
    xor r9d, r9d                    ; runs
    mov r10d, -1                    ; current style run
    mov ecx, r12d
.l_run:
    cmp ecx, r13d
    jae .l_runs_done
    push rcx
    call .char
    pop rcx
    mov edx, [rax + TC_RUN]
    cmp edx, r10d
    je .l_extend
    ; a new run
    mov r10d, edx
    imul r11, r9, PARA_RUN_BYTES
    add r11, rbx
    mov rdi, [rsp]
    mov [rdi + r9 * 4], edx
    inc r9d
    push rax
    imul rax, rdx, ST_BYTES
    add rax, [rbp + TX_RUNS]
    call .face_id
    mov [r11 + PARA_RUN_FACE], dl
    mov byte [r11 + PARA_RUN_FACE + 1], 0
    mov word [r11 + PARA_RUN_FACE + 2], 0
    movsd xmm0, [rax + ST_FSIZE]
    mulsd xmm0, [rbp + TX_K]
    mulsd xmm0, [svg_f64_65536]
    minsd xmm0, [svg_f64_size_max]
    cvtsd2si edx, xmm0
    cmp edx, 1
    jge @f
    mov edx, 1
@@:
    mov [r11 + PARA_RUN_SIZE_PX], edx
    mov dword [r11 + PARA_RUN_ARGB], 0xFF000000
    mov dword [r11 + PARA_RUN_FLAGS], 0
    pop rax
.l_extend:
    mov edx, [rax + TC_OFF]
    add edx, [rax + TC_LEN]
    sub edx, r8d
    lea r11d, [r9 - 1]
    imul r11, r11, PARA_RUN_BYTES
    mov [rbx + r11 + PARA_RUN_END], edx
    inc ecx
    jmp .l_run
.l_runs_done:
    ; PARA_IN
    lea rdi, [rbp + TX_PIN]
    mov rax, [rbp + TX_BUF]
    add rax, r8
    mov [rdi + PARA_IN_TEXT], rax
    mov eax, [rbx + r11 + PARA_RUN_END]
    mov [rdi + PARA_IN_LEN], eax
    mov [rdi + PARA_IN_NRUNS], r9d
    mov [rdi + PARA_IN_RUNS], rbx
    mov rax, [r15 + SS_FACES]
    mov [rdi + PARA_IN_FACES], rax
    mov dword [rdi + PARA_IN_WIDTH], 0x40000000
    mov dword [rdi + PARA_IN_ALIGN], PARA_ALIGN_LEFT
    mov dword [rdi + PARA_IN_DIR], PARA_DIR_LTR
    ; bitmap fallback metrics (its glyphs are not drawn): 0.5 / 0.8 / 0.2 em
    mov eax, [rbx + PARA_RUN_SIZE_PX]
    shr eax, 10                     ; 16.16 px -> 26.6
    mov ecx, eax
    shr ecx, 1
    mov [rdi + PARA_IN_BITMAP_ADVANCE], ecx
    imul ecx, eax, 4
    xor edx, edx
    push rax
    mov eax, ecx
    mov ecx, 5
    div ecx
    mov [rdi + PARA_IN_BITMAP_ASCENT], eax
    pop rax
    xor edx, edx
    mov ecx, 5
    div ecx
    mov [rdi + PARA_IN_BITMAP_DESCENT], eax
    mov r14d, [rdi + PARA_IN_LEN]
    mov edi, r14d
    mov esi, r9d
    call para_layout_bytes
    mov rdi, rax
    push rax
    call svg_top_alloc
    pop rcx
    lea rdi, [rbp + TX_PIN]
    mov [rdi + PARA_IN_LAYOUT], rax
    mov [rdi + PARA_IN_LAYOUT_CAP], ecx
    mov edi, r14d
    call para_work_bytes
    push rax
    mov rdi, rax
    call svg_top_alloc
    pop rdx
    mov rsi, rax
    lea rdi, [rbp + TX_PIN]
    call para_layout
    test eax, eax
    jnz svg_text_fail
    ; segment record
    mov eax, [rbp + TX_NSEG]
    inc dword [rbp + TX_NSEG]
    shl rax, 5
    add rax, [rbp + TX_SEGS]
    mov rdx, [rbp + TX_PIN + PARA_IN_LAYOUT]
    mov [rax + TS_LAYOUT], rdx
    movsd xmm0, [rbp + TX_PX]
    movsd [rax + TS_PX], xmm0
    movsd xmm0, [rbp + TX_PY]
    movsd [rax + TS_PY], xmm0
    mov rcx, [rsp]
    mov [rax + TS_MAP], rcx
    ; pen += sum of advances / (64 K)
    mov ecx, [rdx + PARA_LAYOUT_NGLYPHS]
    mov r8d, [rdx + PARA_LAYOUT_GLYPHS]
    add r8, rdx
    xor r9, r9
.l_adv:
    test ecx, ecx
    jz .l_adv_done
    movsxd r10, dword [r8 + PARA_GLYPH_ADVANCE]
    add r9, r10
    add r8, PARA_GLYPH_BYTES
    dec ecx
    jmp .l_adv
.l_adv_done:
    cvtsi2sd xmm0, r9
    divsd xmm0, [svg_f64_64]
    divsd xmm0, [rbp + TX_K]
    addsd xmm0, [rbp + TX_PX]
    movsd [rbp + TX_PX], xmm0
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rax = style -> edx FACE_ID (family * 4 + bold + 2 italic)
.face_id:
    mov edx, [rax + ST_FAMILY]
    shl edx, 2
    cmp dword [rax + ST_WEIGHT], 600
    jb @f
    or edx, FACE_STYLE_BOLD
@@:
    cmp dword [rax + ST_ITALIC], 0
    je @f
    or edx, FACE_STYLE_ITALIC
@@:
    ret

; The chunk's segments -> glyph outlines (pieces / clip path) at pen +
; anchor shift.
.emit_chunk:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    xor r12d, r12d                  ; segment
.e_seg:
    cmp r12d, [rbp + TX_NSEG]
    jae .e_done
    mov eax, r12d
    shl rax, 5
    add rax, [rbp + TX_SEGS]
    mov rbx, rax                    ; segment record
    mov r14, [rbx + TS_LAYOUT]
    mov r13d, [r14 + PARA_LAYOUT_GLYPHS]
    add r13, r14                    ; glyph
    mov ecx, [r14 + PARA_LAYOUT_NGLYPHS]
    mov [rsp], ecx
.e_glyph:
    cmp dword [rsp], 0
    je .e_seg_next
    dec dword [rsp]
    movzx eax, word [r13 + PARA_GLYPH_RUN]
    mov rdx, [rbx + TS_MAP]
    mov eax, [rdx + rax * 4]        ; style run
    push rax
    imul rcx, rax, ST_BYTES
    add rcx, [rbp + TX_RUNS]
    cmp dword [rcx + ST_VISIBLE], 0
    pop rax
    je .e_glyph_next
    cmp dword [rbp + TX_MODE], 0
    jne .e_outline
    cmp eax, [rbp + TX_CURRUN]
    je .e_outline
    push rax
    call .end_piece
    pop rax
    mov [rbp + TX_CURRUN], eax
    call pb_begin
.e_outline:
    mov rdi, rbx
    mov rsi, r13
    call .glyph
.e_glyph_next:
    add r13, PARA_GLYPH_BYTES
    jmp .e_glyph
.e_seg_next:
    inc r12d
    jmp .e_seg
.e_done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Closes the open piece (render mode) into TX_PIECES.
.end_piece:
    cmp dword [rbp + TX_CURRUN], -1
    je .ep_out
    call pb_end
    mov ecx, [rbp + TX_NPC]
    inc dword [rbp + TX_NPC]
    imul rcx, rcx, TP_BYTES
    add rcx, [rbp + TX_PIECES]
    mov [rcx + TP_SEGS], eax
    mov [rcx + TP_N], edx
    mov eax, [rbp + TX_CURRUN]
    mov [rcx + TP_RUN], eax
    mov dword [rbp + TX_CURRUN], -1
.ep_out:
    ret

; rdi = segment record, rsi = PARA_GLYPH -> its outline appended at
; (pen x + shift + x / 64K, pen y + (y - baseline) / 64K).
GL_OX    = 0
GL_OY    = 8
GL_S     = 16                           ; f64 user units per font unit 16.16
GL_N     = 24
GL_SEG   = 32
GL_FRAME = 40
.glyph:
    push rbx
    push r12
    push r13
    sub rsp, GL_FRAME
    mov rbx, rdi
    mov r12, rsi
    movzx eax, byte [r12 + PARA_GLYPH_FACE]
    cmp eax, FACE_SLOTS
    jae .g_bitmap
    test byte [r12 + PARA_GLYPH_FLAGS], PARA_GF_BITMAP
    jnz .g_bitmap
    mov rcx, [r15 + SS_FACES]
    mov r13, [rcx + rax * 8]        ; FONT
    test r13, r13
    jz .g_bitmap
    ; origin
    mov rdx, [rbx + TS_LAYOUT]
    mov ecx, [rdx + PARA_LAYOUT_LINES]
    add rcx, rdx
    movsxd rax, dword [r12 + PARA_GLYPH_X]
    cvtsi2sd xmm0, rax
    divsd xmm0, [svg_f64_64]
    divsd xmm0, [rbp + TX_K]
    addsd xmm0, [rbx + TS_PX]
    addsd xmm0, [rbp + TX_SHIFT]
    movsd [rsp + GL_OX], xmm0
    movsxd rax, dword [r12 + PARA_GLYPH_Y]
    movsxd rdx, dword [rcx + PARA_LINE_BASELINE]
    sub rax, rdx
    cvtsi2sd xmm0, rax
    divsd xmm0, [svg_f64_64]
    divsd xmm0, [rbp + TX_K]
    addsd xmm0, [rbx + TS_PY]
    movsd [rsp + GL_OY], xmm0
    ; scale: size / upem / 65536 (outline points are 16.16 font units)
    movzx eax, word [r12 + PARA_GLYPH_RUN]
    mov rdx, [rbx + TS_MAP]
    mov eax, [rdx + rax * 4]
    imul rax, rax, ST_BYTES
    add rax, [rbp + TX_RUNS]
    movsd xmm0, [rax + ST_FSIZE]
    movzx ecx, word [r13 + FONT_UPEM]
    cvtsi2sd xmm1, ecx
    divsd xmm0, xmm1
    divsd xmm0, [svg_f64_65536]
    movsd [rsp + GL_S], xmm0
    mov rdi, [r15 + SS_FWORK]
    mov rsi, r13
    mov edx, [r12 + PARA_GLYPH_ID]
    call font_outline_work
    cmp eax, -1
    je svg_text_fail
    mov [rsp + GL_N], eax
    mov rax, [r15 + SS_FWORK]
    add rax, FONT_WORK_SEGS
    mov [rsp + GL_SEG], rax
    movsd xmm13, [rsp + GL_OX]
    movsd xmm14, [rsp + GL_OY]
    movsd xmm15, [rsp + GL_S]
.g_seg:
    cmp dword [rsp + GL_N], 0
    je .g_out
    dec dword [rsp + GL_N]
    mov r13, [rsp + GL_SEG]
    add qword [rsp + GL_SEG], FONT_SEG_SIZE
    mov eax, [r13 + FONT_SEG_KIND]
    cmp eax, FONT_SEG_CLOSE
    je .g_close
    lea rdi, [r13 + FONT_SEG_X1]
    call .pt
    movapd xmm6, xmm0
    movapd xmm7, xmm1
    mov eax, [r13 + FONT_SEG_KIND]
    cmp eax, FONT_SEG_MOVE
    je .g_move
    cmp eax, FONT_SEG_LINE
    je .g_line
    lea rdi, [r13 + FONT_SEG_X2]
    call .pt
    cmp dword [r13 + FONT_SEG_KIND], FONT_SEG_QUAD
    je .g_quad
    movapd xmm2, xmm0
    movapd xmm3, xmm1
    sub rsp, 32
    movsd [rsp], xmm2
    movsd [rsp + 8], xmm3
    lea rdi, [r13 + FONT_SEG_X3]
    call .pt
    movapd xmm4, xmm0
    movapd xmm5, xmm1
    movsd xmm2, [rsp]
    movsd xmm3, [rsp + 8]
    add rsp, 32
    movapd xmm0, xmm6
    movapd xmm1, xmm7
    call pb_cubic
    jmp .g_seg
.g_quad:
    movapd xmm2, xmm0
    movapd xmm3, xmm1
    movapd xmm0, xmm6
    movapd xmm1, xmm7
    call pb_quad
    jmp .g_seg
.g_move:
    movapd xmm0, xmm6
    movapd xmm1, xmm7
    call pb_move
    jmp .g_seg
.g_line:
    movapd xmm0, xmm6
    movapd xmm1, xmm7
    call pb_line
    jmp .g_seg
.g_close:
    call pb_close
    jmp .g_seg
.g_bitmap:
    inc dword [r15 + SS_UNSUP]
.g_out:
    add rsp, GL_FRAME
    pop r13
    pop r12
    pop rbx
    ret
; rdi = i32 16.16 font point (y up) -> xmm0, xmm1 user space: (ox + x s,
; oy - y s) with xmm13 = ox, xmm14 = oy, xmm15 = s (kept by pb_*).
.pt:
    mov ecx, [rdi]
    cvtsi2sd xmm0, ecx
    mulsd xmm0, xmm15
    addsd xmm0, xmm13
    mov ecx, [rdi + 4]
    cvtsi2sd xmm1, ecx
    mulsd xmm1, xmm15
    movapd xmm2, xmm14
    subsd xmm2, xmm1
    movapd xmm1, xmm2
    ret

; Render mode: fill / stroke commands for every piece with its run's
; paints; objectBoundingBox paint servers use the whole text's box.
.draw:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    lea rdi, [rbp + TX_BOX]
    call svg_bbox_empty
    xor r12d, r12d
.d_box:
    cmp r12d, [rbp + TX_NPC]
    jae .d_boxed
    imul rax, r12, TP_BYTES
    add rax, [rbp + TX_PIECES]
    mov edi, [rax + TP_SEGS]
    add rdi, [r15 + SS_TREE]
    mov ecx, [rax + TP_N]
    xor esi, esi
    lea rdx, [rbp + TX_BOX]
    call svg_segs_bbox
    inc r12d
    jmp .d_box
.d_boxed:
    xor r12d, r12d
.d_piece:
    cmp r12d, [rbp + TX_NPC]
    jae .d_done
    imul r13, r12, TP_BYTES
    add r13, [rbp + TX_PIECES]
    cmp dword [r13 + TP_N], 0
    je .d_next
    mov eax, [r13 + TP_RUN]
    imul rbx, rax, ST_BYTES
    add rbx, [rbp + TX_RUNS]
    mov edi, SVG_FILL
    call .d_cmd
    mov ecx, [rbx + ST_FILL_RULE]
    mov [r14 + SVG_CMD_ARG], ecx
    mov rdi, r14
    lea rsi, [rbx + ST_FILL]
    mov rdx, rbx
    cvtss2sd xmm0, [rbx + ST_FILL_OP]
    lea rcx, [rbp + TX_BOX]
    call svg_paint_resolve
    jnc .d_stroke
    dec dword [r15 + SS_NCMD]
.d_stroke:
    movss xmm0, [rbx + ST_SW]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .d_next
    mov edi, SVG_STROKE
    call .d_cmd
    mov rdi, r14
    lea rsi, [rbx + ST_STROKE]
    mov rdx, rbx
    cvtss2sd xmm0, [rbx + ST_STROKE_OP]
    lea rcx, [rbp + TX_BOX]
    call svg_paint_resolve
    jc .d_no_stroke
    call svg_stroke_record
    mov [r14 + SVG_CMD_STROKE], eax
    jmp .d_next
.d_no_stroke:
    dec dword [r15 + SS_NCMD]
.d_next:
    inc r12d
    jmp .d_piece
.d_done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; edi = kind, r13 = piece -> r14 = its command (text user space)
.d_cmd:
    call svg_cmd_new
    mov r14, rax
    lea rdi, [r14 + SVG_CMD_XFORM]
    mov rsi, [rbp + TX_CTM]
    call m_to_f32
    mov eax, [r13 + TP_SEGS]
    mov [r14 + SVG_CMD_SEGS], eax
    mov eax, [r13 + TP_N]
    mov [r14 + SVG_CMD_NSEGS], eax
    mov dword [r14 + SVG_CMD_FLAGS], SVG_CF_TEXT
    ret

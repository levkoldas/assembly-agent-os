; svg_path.inc - path data, basic shapes and exact bounds of
; lib/graphics/svg.asm (private).
;
; Paths are built straight into the tree pool as PSEG records (graphics.inc)
; in path space (f64 arithmetic, stored f32).  A drawing command after a
; closepath starts with an explicit MOVE to the closed subpath's start
; (SVG 2 §9.3.4), so every subpath of the record begins with a MOVE.
;
; Path data: SVG 2 §9.3.9 grammar with implicit command repetition (moveto
; repeats as lineto), relative forms, single-character arc flags and the
; §9.5.4 error rule (everything before the first error is rendered).
; Elliptical arcs: §B.2.4 / §B.2.5 conversion (see svg.asm), pieces of at
; most 45 degrees.  Basic shapes (§10.2 - §10.6): rect with auto / clamped
; rx, ry; circle and ellipse as four quarter cubics (handle 0.55228474983:
; radial error < 2.8e-4 r) starting at (cx + rx, cy) in the positive angle
; direction; line; polyline / polygon (an odd coordinate is dropped).
;
; Bounds: svg_segs_bbox maps the points of a PSEG array through an optional
; f64 matrix and includes the curve extrema (roots of the derivative of the
; transformed quadratic / cubic per axis), so it is the exact bounding box of
; the transformed geometry (objectBoundingBox units, clip bounds).

PSEG_KAPPA equ 0.5522847498307936       ; 4/3 (sqrt 2 - 1)

; ---- path builder (SS_PB_*) ------------------------------------------------------
; Starts a path at the next 16-byte aligned tree offset.
pb_begin:
    mov rax, [r15 + SS_TUSED]
    add rax, 15
    and rax, -16
    cmp rax, [r15 + SS_TCAP]
    ja svg_budget
    mov [r15 + SS_TUSED], rax
    mov [r15 + SS_PB_START], rax
    xor eax, eax
    mov [r15 + SS_PB_N], eax
    mov [r15 + SS_PB_CLOSED], eax
    xorpd xmm7, xmm7
    movsd [r15 + SS_PB_CX], xmm7
    movsd [r15 + SS_PB_CY], xmm7
    movsd [r15 + SS_PB_SX], xmm7
    movsd [r15 + SS_PB_SY], xmm7
    movsd [r15 + SS_PB_QX], xmm7
    movsd [r15 + SS_PB_QY], xmm7
    ret

; -> eax tree offset of the path, edx segments.
pb_end:
    mov rax, [r15 + SS_PB_START]
    mov edx, [r15 + SS_PB_N]
    ret

; edi = verb -> r8 = zeroed record appended.  Preserves rsi, rdi, xmm0-xmm7.
pb_rec:
    push rsi
    push rdi
    mov r8, [r15 + SS_TUSED]
    lea rax, [r8 + PSEG_SIZE]
    cmp rax, [r15 + SS_TCAP]
    ja svg_budget
    mov [r15 + SS_TUSED], rax
    add r8, [r15 + SS_TREE]
    xor eax, eax
    mov [r8 + 0], rax
    mov [r8 + 8], rax
    mov [r8 + 16], rax
    mov [r8 + 24], rax
    mov [r8 + PSEG_VERB], edi
    inc dword [r15 + SS_PB_N]
    pop rdi
    pop rsi
    ret

; A drawing verb after CLOSE first moves to the subpath start.
pb_reopen:
    cmp dword [r15 + SS_PB_CLOSED], 0
    je .out
    mov dword [r15 + SS_PB_CLOSED], 0
    push rdi
    mov edi, PSEG_MOVE
    call pb_rec
    pop rdi
    cvtsd2ss xmm8, [r15 + SS_PB_SX]
    movss [r8 + PSEG_X1], xmm8
    cvtsd2ss xmm8, [r15 + SS_PB_SY]
    movss [r8 + PSEG_Y1], xmm8
.out:
    ret

; xmm0, xmm1 = point
pb_move:
    push rdi
    mov dword [r15 + SS_PB_CLOSED], 0
    mov edi, PSEG_MOVE
    call pb_rec
    pop rdi
    jmp pb_store_end1

pb_line:
    call pb_reopen
    push rdi
    mov edi, PSEG_LINE
    call pb_rec
    pop rdi
pb_store_end1:
    cvtsd2ss xmm8, xmm0
    movss [r8 + PSEG_X1], xmm8
    cvtsd2ss xmm8, xmm1
    movss [r8 + PSEG_Y1], xmm8
    movsd [r15 + SS_PB_CX], xmm0
    movsd [r15 + SS_PB_CY], xmm1
    cmp dword [r8 + PSEG_VERB], PSEG_MOVE
    jne .out
    movsd [r15 + SS_PB_SX], xmm0
    movsd [r15 + SS_PB_SY], xmm1
.out:
    ret

; xmm0, xmm1 = control, xmm2, xmm3 = end
pb_quad:
    call pb_reopen
    push rdi
    mov edi, PSEG_QUAD
    call pb_rec
    pop rdi
    cvtsd2ss xmm8, xmm0
    movss [r8 + PSEG_X1], xmm8
    cvtsd2ss xmm8, xmm1
    movss [r8 + PSEG_Y1], xmm8
    cvtsd2ss xmm8, xmm2
    movss [r8 + PSEG_X2], xmm8
    cvtsd2ss xmm8, xmm3
    movss [r8 + PSEG_Y2], xmm8
    movsd [r15 + SS_PB_CX], xmm2
    movsd [r15 + SS_PB_CY], xmm3
    ret

; xmm0 .. xmm5 = control 1, control 2, end
pb_cubic:
    call pb_reopen
    push rdi
    mov edi, PSEG_CUBIC
    call pb_rec
    pop rdi
    cvtsd2ss xmm8, xmm0
    movss [r8 + PSEG_X1], xmm8
    cvtsd2ss xmm8, xmm1
    movss [r8 + PSEG_Y1], xmm8
    cvtsd2ss xmm8, xmm2
    movss [r8 + PSEG_X2], xmm8
    cvtsd2ss xmm8, xmm3
    movss [r8 + PSEG_Y2], xmm8
    cvtsd2ss xmm8, xmm4
    movss [r8 + PSEG_X3], xmm8
    cvtsd2ss xmm8, xmm5
    movss [r8 + PSEG_Y3], xmm8
    movsd [r15 + SS_PB_CX], xmm4
    movsd [r15 + SS_PB_CY], xmm5
    ret

pb_close:
    cmp dword [r15 + SS_PB_CLOSED], 0
    jne .out                        ; "Z Z" closes once
    push rdi
    mov edi, PSEG_CLOSE
    call pb_rec
    pop rdi
    mov dword [r15 + SS_PB_CLOSED], 1
    movsd xmm8, [r15 + SS_PB_SX]
    movsd [r15 + SS_PB_CX], xmm8
    movsd xmm8, [r15 + SS_PB_SY]
    movsd [r15 + SS_PB_CY], xmm8
.out:
    ret

; ---- elliptical arc (SVG 2 §B.2.4, §B.2.5) ----------------------------------------------
; Frame of pb_arc (f64 slots).
AR_X1   = 0
AR_Y1   = 8
AR_RX   = 16
AR_RY   = 24
AR_PHI  = 32                            ; degrees on entry
AR_X2   = 40
AR_Y2   = 48
AR_FA   = 56                            ; u32 large-arc flag
AR_FS   = 60                            ; u32 sweep flag
AR_SIN  = 64
AR_COS  = 72
AR_XP   = 80                            ; x1'
AR_YP   = 88                            ; y1'
AR_CX   = 96
AR_CY   = 104
AR_T1   = 112                           ; theta1
AR_DT   = 120                           ; piece angle
AR_K    = 128                           ; 4/3 tan(piece / 4)
AR_N    = 136                           ; u32 pieces
AR_I    = 140                           ; u32 piece index
AR_CXP  = 144                           ; cx'
AR_CYP  = 152                           ; cy'
AR_A    = 160                           ; piece start angle
AR_SA   = 168                           ; sin / cos of the piece start
AR_CA   = 176
AR_SB   = 184                           ; ... and end
AR_CB   = 192
AR_FRAME = 200

; rsi = frame with AR_X1 .. AR_FS filled (x1, y1 = the current point) ->
; cubic pieces appended (a line when a radius is zero; nothing when the
; end points coincide).  Preserves rsi, rdi.
pb_arc:
    push rbx
    push r12
    push rsi
    push rdi
    sub rsp, 8
    mov rbx, rsi
    movsd xmm0, [rbx + AR_X1]
    ucomisd xmm0, [rbx + AR_X2]
    jne .not_same
    movsd xmm0, [rbx + AR_Y1]
    ucomisd xmm0, [rbx + AR_Y2]
    je .out
.not_same:
    movsd xmm0, [rbx + AR_RX]
    andpd xmm0, [svg_f64_abs]
    movsd [rbx + AR_RX], xmm0
    movsd xmm1, [rbx + AR_RY]
    andpd xmm1, [svg_f64_abs]
    movsd [rbx + AR_RY], xmm1
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    je .line
    ucomisd xmm1, xmm2
    je .line
    movsd xmm0, [rbx + AR_PHI]
    call v_sincos_deg
    movsd [rbx + AR_SIN], xmm0
    movsd [rbx + AR_COS], xmm1
    ; (x1', y1') = R(-phi) ((x1 - x2) / 2, (y1 - y2) / 2)
    movsd xmm2, [rbx + AR_X1]
    subsd xmm2, [rbx + AR_X2]
    mulsd xmm2, [svg_f64_half]      ; dx
    movsd xmm3, [rbx + AR_Y1]
    subsd xmm3, [rbx + AR_Y2]
    mulsd xmm3, [svg_f64_half]      ; dy
    movapd xmm4, xmm1
    mulsd xmm4, xmm2
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    movsd [rbx + AR_XP], xmm4       ; cos dx + sin dy
    movapd xmm4, xmm1
    mulsd xmm4, xmm3
    movapd xmm5, xmm0
    mulsd xmm5, xmm2
    subsd xmm4, xmm5
    movsd [rbx + AR_YP], xmm4       ; cos dy - sin dx
    ; lambda = x1'^2 / rx^2 + y1'^2 / ry^2; radii scaled up by sqrt(lambda)
    movsd xmm2, [rbx + AR_XP]
    divsd xmm2, [rbx + AR_RX]
    mulsd xmm2, xmm2
    movsd xmm3, [rbx + AR_YP]
    divsd xmm3, [rbx + AR_RY]
    mulsd xmm3, xmm3
    addsd xmm2, xmm3
    ucomisd xmm2, [svg_f64_one]
    jbe .radii
    sqrtsd xmm2, xmm2
    movsd xmm3, [rbx + AR_RX]
    mulsd xmm3, xmm2
    movsd [rbx + AR_RX], xmm3
    movsd xmm3, [rbx + AR_RY]
    mulsd xmm3, xmm2
    movsd [rbx + AR_RY], xmm3
.radii:
    ; coef = +-sqrt(max(0, (rx^2 ry^2 - rx^2 y1'^2 - ry^2 x1'^2) /
    ;                      (rx^2 y1'^2 + ry^2 x1'^2)))
    movsd xmm0, [rbx + AR_RX]
    mulsd xmm0, xmm0                ; rx^2
    movsd xmm1, [rbx + AR_RY]
    mulsd xmm1, xmm1                ; ry^2
    movsd xmm2, [rbx + AR_YP]
    mulsd xmm2, xmm2
    mulsd xmm2, xmm0                ; rx^2 y1'^2
    movsd xmm3, [rbx + AR_XP]
    mulsd xmm3, xmm3
    mulsd xmm3, xmm1                ; ry^2 x1'^2
    movapd xmm4, xmm0
    mulsd xmm4, xmm1
    subsd xmm4, xmm2
    subsd xmm4, xmm3
    addsd xmm2, xmm3
    divsd xmm4, xmm2
    maxsd xmm4, [svg_f64_zero]
    sqrtsd xmm4, xmm4
    mov eax, [rbx + AR_FA]
    cmp eax, [rbx + AR_FS]
    jne .sign
    xorpd xmm4, [svg_f64_sign]
.sign:
    ; cx' = coef rx y1' / ry, cy' = -coef ry x1' / rx
    movsd xmm0, [rbx + AR_RX]
    mulsd xmm0, [rbx + AR_YP]
    divsd xmm0, [rbx + AR_RY]
    mulsd xmm0, xmm4
    movsd [rbx + AR_CXP], xmm0
    movsd xmm1, [rbx + AR_RY]
    mulsd xmm1, [rbx + AR_XP]
    divsd xmm1, [rbx + AR_RX]
    mulsd xmm1, xmm4
    xorpd xmm1, [svg_f64_sign]
    movsd [rbx + AR_CYP], xmm1
    ; centre = R(phi) (cx', cy') + midpoint
    movsd xmm2, [rbx + AR_COS]
    mulsd xmm2, xmm0
    movsd xmm3, [rbx + AR_SIN]
    mulsd xmm3, xmm1
    subsd xmm2, xmm3
    movsd xmm3, [rbx + AR_X1]
    addsd xmm3, [rbx + AR_X2]
    mulsd xmm3, [svg_f64_half]
    addsd xmm2, xmm3
    movsd [rbx + AR_CX], xmm2
    movsd xmm2, [rbx + AR_SIN]
    mulsd xmm2, xmm0
    movsd xmm3, [rbx + AR_COS]
    mulsd xmm3, xmm1
    addsd xmm2, xmm3
    movsd xmm3, [rbx + AR_Y1]
    addsd xmm3, [rbx + AR_Y2]
    mulsd xmm3, [svg_f64_half]
    addsd xmm2, xmm3
    movsd [rbx + AR_CY], xmm2
    ; theta1 = angle((x1' - cx') / rx, (y1' - cy') / ry)
    movsd xmm0, [rbx + AR_YP]
    subsd xmm0, [rbx + AR_CYP]
    divsd xmm0, [rbx + AR_RY]
    movsd xmm1, [rbx + AR_XP]
    subsd xmm1, [rbx + AR_CXP]
    divsd xmm1, [rbx + AR_RX]
    call v_atan2
    movsd [rbx + AR_T1], xmm0
    ; theta2 = angle((-x1' - cx') / rx, (-y1' - cy') / ry)
    movsd xmm0, [rbx + AR_YP]
    xorpd xmm0, [svg_f64_sign]
    subsd xmm0, [rbx + AR_CYP]
    divsd xmm0, [rbx + AR_RY]
    movsd xmm1, [rbx + AR_XP]
    xorpd xmm1, [svg_f64_sign]
    subsd xmm1, [rbx + AR_CXP]
    divsd xmm1, [rbx + AR_RX]
    call v_atan2
    subsd xmm0, [rbx + AR_T1]       ; dtheta
    xorpd xmm1, xmm1
    cmp dword [rbx + AR_FS], 0
    jne .positive
    ucomisd xmm0, xmm1
    jbe .swept
    subsd xmm0, [svg_f64_two_pi]
    jmp .swept
.positive:
    ucomisd xmm0, xmm1
    jae .swept
    addsd xmm0, [svg_f64_two_pi]
.swept:
    ; pieces of at most 45 degrees
    movapd xmm1, xmm0
    andpd xmm1, [svg_f64_abs]
    divsd xmm1, [svg_f64_quarter_pi]
    cvttsd2si eax, xmm1
    cvtsi2sd xmm2, eax
    ucomisd xmm1, xmm2
    jbe .count
    inc eax
.count:
    cmp eax, 1
    jge .count_ok
    mov eax, 1
.count_ok:
    mov [rbx + AR_N], eax
    cvtsi2sd xmm2, eax
    divsd xmm0, xmm2
    movsd [rbx + AR_DT], xmm0
    ; k = 4/3 tan(dt / 4)
    mulsd xmm0, [svg_f64_quarter]
    movsd [rbx + AR_A], xmm0
    call f64_sin
    movsd [rbx + AR_SA], xmm0
    movsd xmm0, [rbx + AR_A]
    call f64_cos
    movsd xmm1, [rbx + AR_SA]
    divsd xmm1, xmm0
    mulsd xmm1, [svg_f64_four_thirds]
    movsd [rbx + AR_K], xmm1
    ; first piece start
    movsd xmm0, [rbx + AR_T1]
    movsd [rbx + AR_A], xmm0
    call f64_sin
    movsd [rbx + AR_SA], xmm0
    movsd xmm0, [rbx + AR_A]
    call f64_cos
    movsd [rbx + AR_CA], xmm0
    mov dword [rbx + AR_I], 0
.piece:
    movsd xmm0, [rbx + AR_A]
    addsd xmm0, [rbx + AR_DT]
    movsd [rbx + AR_A], xmm0
    call f64_sin
    movsd [rbx + AR_SB], xmm0
    movsd xmm0, [rbx + AR_A]
    call f64_cos
    movsd [rbx + AR_CB], xmm0
    ; unit control points: P1 = (ca - k sa, sa + k ca), P2 = (cb + k sb,
    ; sb - k cb), P3 = (cb, sb)
    sub rsp, 48
    movsd xmm0, [rbx + AR_SA]
    mulsd xmm0, [rbx + AR_K]
    movsd xmm1, [rbx + AR_CA]
    subsd xmm1, xmm0
    movsd xmm0, [rbx + AR_CA]
    mulsd xmm0, [rbx + AR_K]
    addsd xmm0, [rbx + AR_SA]
    movapd xmm2, xmm1               ; x
    movapd xmm3, xmm0               ; y
    call .map
    movsd [rsp + 0], xmm0
    movsd [rsp + 8], xmm1
    movsd xmm0, [rbx + AR_SB]
    mulsd xmm0, [rbx + AR_K]
    addsd xmm0, [rbx + AR_CB]
    movsd xmm1, [rbx + AR_CB]
    mulsd xmm1, [rbx + AR_K]
    movsd xmm3, [rbx + AR_SB]
    subsd xmm3, xmm1
    movapd xmm2, xmm0
    call .map
    movsd [rsp + 16], xmm0
    movsd [rsp + 24], xmm1
    mov eax, [rbx + AR_I]
    inc eax
    cmp eax, [rbx + AR_N]
    jne .mid_end
    movsd xmm0, [rbx + AR_X2]       ; the exact end point
    movsd xmm1, [rbx + AR_Y2]
    jmp .end_pt
.mid_end:
    movsd xmm2, [rbx + AR_CB]
    movsd xmm3, [rbx + AR_SB]
    call .map
.end_pt:
    movapd xmm4, xmm0
    movapd xmm5, xmm1
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    movsd xmm2, [rsp + 16]
    movsd xmm3, [rsp + 24]
    add rsp, 48
    call pb_cubic
    movsd xmm0, [rbx + AR_SB]
    movsd [rbx + AR_SA], xmm0
    movsd xmm0, [rbx + AR_CB]
    movsd [rbx + AR_CA], xmm0
    inc dword [rbx + AR_I]
    mov eax, [rbx + AR_I]
    cmp eax, [rbx + AR_N]
    jb .piece
    jmp .out
.line:
    movsd xmm0, [rbx + AR_X2]
    movsd xmm1, [rbx + AR_Y2]
    call pb_line
.out:
    add rsp, 8
    pop rdi
    pop rsi
    pop r12
    pop rbx
    ret
; xmm2, xmm3 = unit-circle point -> xmm0, xmm1 = centre + R(phi) diag(rx,
; ry) point
.map:
    mulsd xmm2, [rbx + AR_RX]
    mulsd xmm3, [rbx + AR_RY]
    movsd xmm0, [rbx + AR_COS]
    mulsd xmm0, xmm2
    movsd xmm1, [rbx + AR_SIN]
    mulsd xmm1, xmm3
    subsd xmm0, xmm1
    addsd xmm0, [rbx + AR_CX]
    movsd xmm1, [rbx + AR_SIN]
    mulsd xmm1, xmm2
    mulsd xmm3, [rbx + AR_COS]
    addsd xmm1, xmm3
    addsd xmm1, [rbx + AR_CY]
    ret

; ---- path data --------------------------------------------------------------------------------
PD_ARGS  = 0                            ; 7 x f64
PD_ARC   = 64                           ; AR_FRAME
PD_FRAME = PD_ARC + AR_FRAME + 8
; rsi / rdi = path data -> segments appended to the open path.
svg_path_data:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, PD_FRAME
    xor ebx, ebx                    ; command (upper case), 0 before the first
    xor r13d, r13d                  ; relative
    xor r14d, r14d                  ; previous command
.loop:
    call v_ws
    cmp rsi, rdi
    jae .done
    movzx eax, byte [rsi]
    mov ecx, eax
    or ecx, 0x20
    sub ecx, 'a'
    cmp ecx, 25
    ja .number
    ; a command letter
    mov edx, eax
    and edx, not 0x20
    xor ecx, ecx
    cmp al, 'a'
    setae cl
    lea r8, [svg_path_cmds]
.known:
    movzx r9d, byte [r8]
    test r9d, r9d
    jz .done                        ; unknown command: error
    cmp r9d, edx
    je .is_cmd
    add r8, 2
    jmp .known
.is_cmd:
    test ebx, ebx
    jnz .accept
    cmp edx, 'M'
    jne .done                       ; must start with moveto
.accept:
    inc rsi
    mov ebx, edx
    mov r13d, ecx
    cmp ebx, 'Z'
    jne .args
    call pb_close
    mov r14d, 'Z'
    jmp .loop
.number:
    test ebx, ebx
    jz .done
    cmp ebx, 'Z'
    je .done                        ; closepath takes no arguments
.args:
    ; argument count
    lea r8, [svg_path_cmds]
.argc:
    movzx r9d, byte [r8]
    cmp r9d, ebx
    je .argc_hit
    add r8, 2
    jmp .argc
.argc_hit:
    movzx r12d, byte [r8 + 1]
    xor edx, edx
.arg:
    cmp edx, r12d
    jae .exec
    push rdx
    test edx, edx
    jz .first
    call v_comma_ws
    jmp .sep
.first:
    call v_ws
.sep:
    pop rdx
    cmp ebx, 'A'
    jne .num
    cmp edx, 3
    je .flag
    cmp edx, 4
    je .flag
.num:
    push rdx
    call v_number
    pop rdx
    jc .done
    movsd [rsp + PD_ARGS + rdx * 8], xmm0
    inc edx
    jmp .arg
.flag:
    call v_flag
    jc .done
    cvtsi2sd xmm0, eax
    movsd [rsp + PD_ARGS + rdx * 8], xmm0
    inc edx
    jmp .arg
.exec:
    ; relative coordinates: add the current point to the x / y arguments
    test r13d, r13d
    jz .absolute
    movsd xmm6, [r15 + SS_PB_CX]
    movsd xmm7, [r15 + SS_PB_CY]
    cmp ebx, 'H'
    je .rel_h
    cmp ebx, 'V'
    je .rel_v
    cmp ebx, 'A'
    je .rel_a
    xor edx, edx
.rel_pair:
    cmp edx, r12d
    jae .absolute
    movsd xmm0, [rsp + PD_ARGS + rdx * 8]
    addsd xmm0, xmm6
    movsd [rsp + PD_ARGS + rdx * 8], xmm0
    movsd xmm0, [rsp + PD_ARGS + rdx * 8 + 8]
    addsd xmm0, xmm7
    movsd [rsp + PD_ARGS + rdx * 8 + 8], xmm0
    add edx, 2
    jmp .rel_pair
.rel_h:
    movsd xmm0, [rsp + PD_ARGS]
    addsd xmm0, xmm6
    movsd [rsp + PD_ARGS], xmm0
    jmp .absolute
.rel_v:
    movsd xmm0, [rsp + PD_ARGS]
    addsd xmm0, xmm7
    movsd [rsp + PD_ARGS], xmm0
    jmp .absolute
.rel_a:
    movsd xmm0, [rsp + PD_ARGS + 40]
    addsd xmm0, xmm6
    movsd [rsp + PD_ARGS + 40], xmm0
    movsd xmm0, [rsp + PD_ARGS + 48]
    addsd xmm0, xmm7
    movsd [rsp + PD_ARGS + 48], xmm0
.absolute:
    cmp ebx, 'M'
    je .m
    cmp ebx, 'L'
    je .l
    cmp ebx, 'H'
    je .h
    cmp ebx, 'V'
    je .v
    cmp ebx, 'C'
    je .c
    cmp ebx, 'S'
    je .s
    cmp ebx, 'Q'
    je .q
    cmp ebx, 'T'
    je .t
    ; A
    movsd xmm0, [r15 + SS_PB_CX]
    movsd [rsp + PD_ARC + AR_X1], xmm0
    movsd xmm0, [r15 + SS_PB_CY]
    movsd [rsp + PD_ARC + AR_Y1], xmm0
    movsd xmm0, [rsp + PD_ARGS + 0]
    movsd [rsp + PD_ARC + AR_RX], xmm0
    movsd xmm0, [rsp + PD_ARGS + 8]
    movsd [rsp + PD_ARC + AR_RY], xmm0
    movsd xmm0, [rsp + PD_ARGS + 16]
    movsd [rsp + PD_ARC + AR_PHI], xmm0
    cvttsd2si eax, [rsp + PD_ARGS + 24]
    mov [rsp + PD_ARC + AR_FA], eax
    cvttsd2si eax, [rsp + PD_ARGS + 32]
    mov [rsp + PD_ARC + AR_FS], eax
    movsd xmm0, [rsp + PD_ARGS + 40]
    movsd [rsp + PD_ARC + AR_X2], xmm0
    movsd xmm0, [rsp + PD_ARGS + 48]
    movsd [rsp + PD_ARC + AR_Y2], xmm0
    push rsi
    lea rsi, [rsp + 8 + PD_ARC]
    call pb_arc
    pop rsi
    ; pb_arc ends at the end point (a coincident arc draws nothing)
    movsd xmm0, [rsp + PD_ARGS + 40]
    movsd [r15 + SS_PB_CX], xmm0
    movsd xmm0, [rsp + PD_ARGS + 48]
    movsd [r15 + SS_PB_CY], xmm0
    jmp .plain_done
.m:
    movsd xmm0, [rsp + PD_ARGS]
    movsd xmm1, [rsp + PD_ARGS + 8]
    call pb_move
    mov ebx, 'L'                    ; further pairs are lineto
    mov r14d, 'M'
    jmp .after
.l:
    movsd xmm0, [rsp + PD_ARGS]
    movsd xmm1, [rsp + PD_ARGS + 8]
    call pb_line
    jmp .plain_done
.h:
    movsd xmm0, [rsp + PD_ARGS]
    movsd xmm1, [r15 + SS_PB_CY]
    call pb_line
    jmp .plain_done
.v:
    movsd xmm0, [r15 + SS_PB_CX]
    movsd xmm1, [rsp + PD_ARGS]
    call pb_line
    jmp .plain_done
.c:
    movsd xmm0, [rsp + PD_ARGS + 0]
    movsd xmm1, [rsp + PD_ARGS + 8]
    movsd xmm2, [rsp + PD_ARGS + 16]
    movsd xmm3, [rsp + PD_ARGS + 24]
    movsd xmm4, [rsp + PD_ARGS + 32]
    movsd xmm5, [rsp + PD_ARGS + 40]
    jmp .cubic
.s:
    call .reflect_c
    movsd xmm2, [rsp + PD_ARGS + 0]
    movsd xmm3, [rsp + PD_ARGS + 8]
    movsd xmm4, [rsp + PD_ARGS + 16]
    movsd xmm5, [rsp + PD_ARGS + 24]
.cubic:
    movsd [r15 + SS_PB_QX], xmm2
    movsd [r15 + SS_PB_QY], xmm3
    call pb_cubic
    jmp .curve_done
.q:
    movsd xmm0, [rsp + PD_ARGS + 0]
    movsd xmm1, [rsp + PD_ARGS + 8]
    movsd xmm2, [rsp + PD_ARGS + 16]
    movsd xmm3, [rsp + PD_ARGS + 24]
    jmp .quad
.t:
    call .reflect_q
    movsd xmm2, [rsp + PD_ARGS + 0]
    movsd xmm3, [rsp + PD_ARGS + 8]
.quad:
    movsd [r15 + SS_PB_QX], xmm0
    movsd [r15 + SS_PB_QY], xmm1
    call pb_quad
.curve_done:
    mov r14d, ebx
    jmp .after
.plain_done:
    mov r14d, ebx
.after:
    call v_comma_ws
    jmp .loop
.done:
    add rsp, PD_FRAME
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; xmm0, xmm1 = reflected last cubic control (previous C or S), else the
; current point
.reflect_c:
    cmp r14d, 'C'
    je .reflect
    cmp r14d, 'S'
    je .reflect
    jmp .current
.reflect_q:
    cmp r14d, 'Q'
    je .reflect
    cmp r14d, 'T'
    je .reflect
.current:
    movsd xmm0, [r15 + SS_PB_CX]
    movsd xmm1, [r15 + SS_PB_CY]
    ret
.reflect:
    movsd xmm0, [r15 + SS_PB_CX]
    addsd xmm0, xmm0
    subsd xmm0, [r15 + SS_PB_QX]
    movsd xmm1, [r15 + SS_PB_CY]
    addsd xmm1, xmm1
    subsd xmm1, [r15 + SS_PB_QY]
    ret

; ---- basic shapes ----------------------------------------------------------------------------
; Frame of the shape builders (f64)
SH_X   = 0
SH_Y   = 8
SH_W   = 16
SH_H   = 24
SH_RX  = 32
SH_RY  = 40
SH_FRAME = 56

; edi = element (rect) -> CF clear and the path built (pb_begin done by the
; caller); CF set when it renders nothing (width or height <= 0 / invalid).
svg_shape_rect:
    push rbx
    sub rsp, SH_FRAME
    mov ebx, edi
    xorpd xmm0, xmm0
    mov esi, A_X
    mov ecx, AX_X
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp + SH_X], xmm0
    mov edi, ebx
    mov esi, A_Y
    mov ecx, AX_Y
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp + SH_Y], xmm0
    mov edi, ebx
    mov esi, A_WIDTH
    mov ecx, AX_X
    call attr_length
    jc .none
    movsd [rsp + SH_W], xmm0
    mov edi, ebx
    mov esi, A_HEIGHT
    mov ecx, AX_Y
    call attr_length
    jc .none
    movsd [rsp + SH_H], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm1, [rsp + SH_W]
    jae .none
    ucomisd xmm1, [rsp + SH_H]
    jae .none
    ; rx / ry: auto takes the other; negative is invalid (auto); clamp to
    ; half the side (SVG 2 §10.2 + CSS geometry properties)
    mov edi, ebx
    mov esi, A_RX
    mov ecx, AX_X
    call attr_length
    jc .rx_auto
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .rx_auto
    movsd [rsp + SH_RX], xmm0
    jmp .ry
.rx_auto:
    movsd xmm0, [svg_f64_minus1]
    movsd [rsp + SH_RX], xmm0
.ry:
    mov edi, ebx
    mov esi, A_RY
    mov ecx, AX_Y
    call attr_length
    jc .ry_auto
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .ry_auto
    movsd [rsp + SH_RY], xmm0
    jmp .radii
.ry_auto:
    movsd xmm0, [svg_f64_minus1]
    movsd [rsp + SH_RY], xmm0
.radii:
    movsd xmm0, [rsp + SH_RX]
    movsd xmm1, [rsp + SH_RY]
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jae .rx_set
    ucomisd xmm1, xmm2
    jae .rx_from_ry
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    jmp .clamp
.rx_from_ry:
    movapd xmm0, xmm1
    jmp .clamp
.rx_set:
    ucomisd xmm1, xmm2
    jae .clamp
    movapd xmm1, xmm0
.clamp:
    movsd xmm2, [rsp + SH_W]
    mulsd xmm2, [svg_f64_half]
    minsd xmm0, xmm2
    movsd xmm2, [rsp + SH_H]
    mulsd xmm2, [svg_f64_half]
    minsd xmm1, xmm2
    movsd [rsp + SH_RX], xmm0
    movsd [rsp + SH_RY], xmm1
    lea rsi, [rsp]
    call svg_rect_path
    add rsp, SH_FRAME
    pop rbx
    clc
    ret
.none:
    add rsp, SH_FRAME
    pop rbx
    stc
    ret

; rsi = SH frame (x, y, w, h, rx, ry; radii both zero or both positive) ->
; the outline starting at (x + rx, y), clockwise on screen.
svg_rect_path:
    push rbx
    mov rbx, rsi
    xorpd xmm7, xmm7
    movsd xmm0, [rbx + SH_RX]
    ucomisd xmm0, xmm7
    jbe .sharp
    movsd xmm0, [rbx + SH_RY]
    ucomisd xmm0, xmm7
    jbe .sharp
    ; rounded: line / quarter cubic per side
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_RX]
    movsd xmm1, [rbx + SH_Y]
    call pb_move
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]
    subsd xmm0, [rbx + SH_RX]
    movsd xmm1, [rbx + SH_Y]
    call pb_line
    ; corner (x + w, y) -> (x + w, y + ry)
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]        ; corner x
    movsd xmm1, [rbx + SH_Y]        ; corner y
    mov eax, 0
    call .corner
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    subsd xmm1, [rbx + SH_RY]
    call pb_line
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    mov eax, 1
    call .corner
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_RX]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    call pb_line
    movsd xmm0, [rbx + SH_X]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    mov eax, 2
    call .corner
    movsd xmm0, [rbx + SH_X]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_RY]
    call pb_line
    movsd xmm0, [rbx + SH_X]
    movsd xmm1, [rbx + SH_Y]
    mov eax, 3
    call .corner
    call pb_close
    pop rbx
    ret
.sharp:
    movsd xmm0, [rbx + SH_X]
    movsd xmm1, [rbx + SH_Y]
    call pb_move
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]
    movsd xmm1, [rbx + SH_Y]
    call pb_line
    movsd xmm0, [rbx + SH_X]
    addsd xmm0, [rbx + SH_W]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    call pb_line
    movsd xmm0, [rbx + SH_X]
    movsd xmm1, [rbx + SH_Y]
    addsd xmm1, [rbx + SH_H]
    call pb_line
    call pb_close
    pop rbx
    ret
; xmm0, xmm1 = corner, eax = 0 top-right, 1 bottom-right, 2 bottom-left,
; 3 top-left -> the quarter cubic from the current point around the corner.
.corner:
    movsd xmm6, [rbx + SH_RX]
    movsd xmm7, [rbx + SH_RY]
    movsd xmm8, [svg_f64_one]
    subsd xmm8, [svg_f64_kappa]     ; 1 - k
    movapd xmm9, xmm6
    mulsd xmm9, xmm8                ; rx (1 - k)
    movapd xmm10, xmm7
    mulsd xmm10, xmm8               ; ry (1 - k)
    movapd xmm11, xmm0
    movapd xmm12, xmm1
    cmp eax, 1
    je .br
    cmp eax, 2
    je .bl
    cmp eax, 3
    je .tl
    ; top-right: from (cx - rx, cy) to (cx, cy + ry)
    movapd xmm0, xmm11
    subsd xmm0, xmm9
    movapd xmm1, xmm12
    movapd xmm2, xmm11
    movapd xmm3, xmm12
    addsd xmm3, xmm10
    movapd xmm4, xmm11
    movapd xmm5, xmm12
    addsd xmm5, xmm7
    jmp pb_cubic
.br:
    ; from (cx, cy - ry) to (cx - rx, cy)
    movapd xmm0, xmm11
    movapd xmm1, xmm12
    subsd xmm1, xmm10
    movapd xmm2, xmm11
    subsd xmm2, xmm9
    movapd xmm3, xmm12
    movapd xmm4, xmm11
    subsd xmm4, xmm6
    movapd xmm5, xmm12
    jmp pb_cubic
.bl:
    ; from (cx + rx, cy) to (cx, cy - ry)
    movapd xmm0, xmm11
    addsd xmm0, xmm9
    movapd xmm1, xmm12
    movapd xmm2, xmm11
    movapd xmm3, xmm12
    subsd xmm3, xmm10
    movapd xmm4, xmm11
    movapd xmm5, xmm12
    subsd xmm5, xmm7
    jmp pb_cubic
.tl:
    ; from (cx, cy + ry) to (cx + rx, cy)
    movapd xmm0, xmm11
    movapd xmm1, xmm12
    addsd xmm1, xmm10
    movapd xmm2, xmm11
    addsd xmm2, xmm9
    movapd xmm3, xmm12
    movapd xmm4, xmm11
    addsd xmm4, xmm6
    movapd xmm5, xmm12
    jmp pb_cubic

; xmm0, xmm1 = centre, xmm2, xmm3 = radii (> 0) -> the ellipse outline.
EL_CX = 0
EL_CY = 8
EL_RX = 16
EL_RY = 24
EL_FRAME = 40
svg_ellipse_path:
    sub rsp, EL_FRAME
    movsd [rsp + EL_CX], xmm0
    movsd [rsp + EL_CY], xmm1
    movsd [rsp + EL_RX], xmm2
    movsd [rsp + EL_RY], xmm3
    addsd xmm0, xmm2
    call pb_move
    xor eax, eax
.quarter:
    ; quarter q from angle q * 90 deg: start S, end E, handles along tangents
    push rax
    lea rcx, [svg_ellipse_dirs + rax * 4]   ; {sx, sy, ex, ey} as signed bytes
    movsx edx, byte [rcx + 0]
    cvtsi2sd xmm8, edx              ; start unit x
    movsx edx, byte [rcx + 1]
    cvtsi2sd xmm9, edx              ; start unit y
    movsx edx, byte [rcx + 2]
    cvtsi2sd xmm10, edx             ; end unit x
    movsx edx, byte [rcx + 3]
    cvtsi2sd xmm11, edx             ; end unit y
    movsd xmm12, [svg_f64_kappa]
    ; P1 = S + k E (unit), P2 = E + k S, P3 = E
    movapd xmm0, xmm10
    mulsd xmm0, xmm12
    addsd xmm0, xmm8
    movapd xmm1, xmm11
    mulsd xmm1, xmm12
    addsd xmm1, xmm9
    movapd xmm2, xmm8
    mulsd xmm2, xmm12
    addsd xmm2, xmm10
    movapd xmm3, xmm9
    mulsd xmm3, xmm12
    addsd xmm3, xmm11
    movapd xmm4, xmm10
    movapd xmm5, xmm11
    ; scale and offset all six coordinates
    mulsd xmm0, [rsp + 8 + EL_RX]
    addsd xmm0, [rsp + 8 + EL_CX]
    mulsd xmm2, [rsp + 8 + EL_RX]
    addsd xmm2, [rsp + 8 + EL_CX]
    mulsd xmm4, [rsp + 8 + EL_RX]
    addsd xmm4, [rsp + 8 + EL_CX]
    mulsd xmm1, [rsp + 8 + EL_RY]
    addsd xmm1, [rsp + 8 + EL_CY]
    mulsd xmm3, [rsp + 8 + EL_RY]
    addsd xmm3, [rsp + 8 + EL_CY]
    mulsd xmm5, [rsp + 8 + EL_RY]
    addsd xmm5, [rsp + 8 + EL_CY]
    call pb_cubic
    pop rax
    inc eax
    cmp eax, 4
    jb .quarter
    call pb_close
    add rsp, EL_FRAME
    ret

; edi = element, esi = EL_CIRCLE / EL_ELLIPSE -> CF clear and the outline
; built; CF set when a radius is <= 0 or missing (nothing rendered).
SE_C  = 0
SE_R  = 16
SE_FRAME = 40
svg_shape_ellipse:
    push rbx
    push r12
    sub rsp, SE_FRAME
    mov ebx, edi
    mov r12d, esi
    mov esi, A_CX
    mov ecx, AX_X
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp + SE_C], xmm0
    mov edi, ebx
    mov esi, A_CY
    mov ecx, AX_Y
    call attr_length
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp + SE_C + 8], xmm0
    cmp r12d, EL_CIRCLE
    jne .ellipse
    mov edi, ebx
    mov esi, A_R
    mov ecx, AX_D
    call attr_length
    jc .none
    movsd [rsp + SE_R], xmm0
    movsd [rsp + SE_R + 8], xmm0
    jmp .check
.ellipse:
    ; rx / ry: auto (missing or negative) takes the other (SVG 2 §10.4)
    mov edi, ebx
    mov esi, A_RX
    mov ecx, AX_X
    call attr_length
    jc .rx_auto
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .rx_auto
    movsd [rsp + SE_R], xmm0
    jmp .ry
.rx_auto:
    movsd xmm0, [svg_f64_minus1]
    movsd [rsp + SE_R], xmm0
.ry:
    mov edi, ebx
    mov esi, A_RY
    mov ecx, AX_Y
    call attr_length
    jc .ry_auto
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .ry_auto
    movsd [rsp + SE_R + 8], xmm0
    jmp .resolve
.ry_auto:
    movsd xmm0, [svg_f64_minus1]
    movsd [rsp + SE_R + 8], xmm0
.resolve:
    movsd xmm0, [rsp + SE_R]
    movsd xmm1, [rsp + SE_R + 8]
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jae .rx_ok
    movapd xmm0, xmm1
.rx_ok:
    ucomisd xmm1, xmm2
    jae .ry_ok
    movapd xmm1, xmm0
.ry_ok:
    movsd [rsp + SE_R], xmm0
    movsd [rsp + SE_R + 8], xmm1
.check:
    xorpd xmm2, xmm2
    movsd xmm0, [rsp + SE_R]
    ucomisd xmm0, xmm2
    jbe .none
    movsd xmm0, [rsp + SE_R + 8]
    ucomisd xmm0, xmm2
    jbe .none
    movsd xmm0, [rsp + SE_C]
    movsd xmm1, [rsp + SE_C + 8]
    movsd xmm2, [rsp + SE_R]
    movsd xmm3, [rsp + SE_R + 8]
    call svg_ellipse_path
    add rsp, SE_FRAME
    pop r12
    pop rbx
    clc
    ret
.none:
    add rsp, SE_FRAME
    pop r12
    pop rbx
    stc
    ret

; edi = element (line) -> the segment (always built; a line has no fill).
svg_shape_line:
    push rbx
    sub rsp, 32
    mov ebx, edi
    xor ecx, ecx
.coord:
    push rcx
    mov edi, ebx
    lea rax, [svg_line_attrs]
    movzx esi, byte [rax + rcx]
    mov ecx, ecx
    and ecx, 1                      ; x1 AX_X, y1 AX_Y, ...
    call attr_length
    pop rcx
    jnc @f
    xorpd xmm0, xmm0
@@:
    movsd [rsp + rcx * 8], xmm0
    inc ecx
    cmp ecx, 4
    jb .coord
    movsd xmm0, [rsp + 0]
    movsd xmm1, [rsp + 8]
    call pb_move
    movsd xmm0, [rsp + 16]
    movsd xmm1, [rsp + 24]
    call pb_line
    add rsp, 32
    pop rbx
    ret

; edi = element, esi = 1 for polygon (closed) -> the polyline built from
; "points" (pairs up to the first error; an odd trailing number dropped).
svg_shape_poly:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov r12d, esi
    mov esi, A_POINTS
    call attr_get
    jc .out
    xor ebx, ebx                    ; points emitted
.pair:
    call v_comma_ws
    call v_number
    jc .end
    movsd [rsp], xmm0
    call v_comma_ws
    call v_number
    jc .end
    movapd xmm1, xmm0
    movsd xmm0, [rsp]
    test ebx, ebx
    jnz .line
    call pb_move
    jmp .next
.line:
    call pb_line
.next:
    inc ebx
    jmp .pair
.end:
    test r12d, r12d
    jz .out
    test ebx, ebx
    jz .out
    call pb_close
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; ---- exact bounds -------------------------------------------------------------------------
; rdi = PSEG array, ecx = count, rsi = f64[6] matrix or 0, rdx = f64 {x0, y0,
; x1, y1} accumulated (initialise with svg_bbox_empty).
BB_M     = 0
BB_OUT   = 8
BB_P     = 16                           ; 4 transformed points x, y (f64)
BB_CUR   = 80                           ; f64 current point (path space)
BB_START = 96                           ; f64 subpath start
BB_FRAME = 120
svg_segs_bbox:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, BB_FRAME + 8
    mov r14, rsp
    mov rbx, rdi
    mov r12d, ecx
    mov [r14 + BB_M], rsi
    mov [r14 + BB_OUT], rdx
    xorpd xmm0, xmm0
    movsd [r14 + BB_CUR], xmm0
    movsd [r14 + BB_CUR + 8], xmm0
    movsd [r14 + BB_START], xmm0
    movsd [r14 + BB_START + 8], xmm0
.seg:
    test r12d, r12d
    jz .done
    mov eax, [rbx + PSEG_VERB]
    cmp eax, PSEG_CLOSE
    je .close
    ; P0 = current point, P1.. from the record
    movsd xmm0, [r14 + BB_CUR]
    movsd xmm1, [r14 + BB_CUR + 8]
    lea rdi, [r14 + BB_P]
    call .xform
    mov r13d, 1                     ; points
    cvtss2sd xmm0, [rbx + PSEG_X1]
    cvtss2sd xmm1, [rbx + PSEG_Y1]
    lea rdi, [r14 + BB_P + 16]
    call .xform
    mov eax, [rbx + PSEG_VERB]
    cmp eax, PSEG_QUAD
    jb .endpoint
    cvtss2sd xmm0, [rbx + PSEG_X2]
    cvtss2sd xmm1, [rbx + PSEG_Y2]
    lea rdi, [r14 + BB_P + 32]
    call .xform
    inc r13d
    cmp dword [rbx + PSEG_VERB], PSEG_CUBIC
    jne .endpoint
    cvtss2sd xmm0, [rbx + PSEG_X3]
    cvtss2sd xmm1, [rbx + PSEG_Y3]
    lea rdi, [r14 + BB_P + 48]
    call .xform
    inc r13d
.endpoint:
    ; the end point is always included; MOVE includes only it
    mov eax, r13d
    shl eax, 4
    movsd xmm0, [r14 + BB_P + rax]
    movsd xmm1, [r14 + BB_P + rax + 8]
    call .include
    cmp dword [rbx + PSEG_VERB], PSEG_MOVE
    je .moved
    movsd xmm0, [r14 + BB_P]
    movsd xmm1, [r14 + BB_P + 8]
    call .include
    cmp r13d, 2
    je .quad
    cmp r13d, 3
    je .cubic
    jmp .advance
.quad:
    xor ecx, ecx
    call .quad_axis
    mov ecx, 8
    call .quad_axis
    jmp .advance
.cubic:
    xor ecx, ecx
    call .cubic_axis
    mov ecx, 8
    call .cubic_axis
    jmp .advance
.moved:
    ; a new subpath starts here
    mov eax, [rbx + PSEG_VERB]
    cvtss2sd xmm0, [rbx + PSEG_X1]
    cvtss2sd xmm1, [rbx + PSEG_Y1]
    movsd [r14 + BB_START], xmm0
    movsd [r14 + BB_START + 8], xmm1
.advance:
    ; current point = the record's end point (path space)
    mov eax, [rbx + PSEG_VERB]
    lea rcx, [rbx + PSEG_X1]
    cmp eax, PSEG_QUAD
    jne .adv_c
    lea rcx, [rbx + PSEG_X2]
.adv_c:
    cmp eax, PSEG_CUBIC
    jne .adv
    lea rcx, [rbx + PSEG_X3]
.adv:
    cvtss2sd xmm0, [rcx]
    cvtss2sd xmm1, [rcx + 4]
    movsd [r14 + BB_CUR], xmm0
    movsd [r14 + BB_CUR + 8], xmm1
    jmp .next
.close:
    movsd xmm0, [r14 + BB_START]
    movsd [r14 + BB_CUR], xmm0
    movsd xmm0, [r14 + BB_START + 8]
    movsd [r14 + BB_CUR + 8], xmm0
.next:
    add rbx, PSEG_SIZE
    dec r12d
    jmp .seg
.done:
    add rsp, BB_FRAME + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; xmm0, xmm1 = point -> [rdi] = M point
.xform:
    mov rsi, [r14 + BB_M]
    test rsi, rsi
    jz .store
    call m_apply
.store:
    movsd [rdi], xmm0
    movsd [rdi + 8], xmm1
    ret
; xmm0, xmm1 -> joined into the output box
.include:
    mov rdx, [r14 + BB_OUT]
    movsd xmm2, [rdx + 0]
    minsd xmm2, xmm0
    movsd [rdx + 0], xmm2
    movsd xmm2, [rdx + 16]
    maxsd xmm2, xmm0
    movsd [rdx + 16], xmm2
    movsd xmm2, [rdx + 8]
    minsd xmm2, xmm1
    movsd [rdx + 8], xmm2
    movsd xmm2, [rdx + 24]
    maxsd xmm2, xmm1
    movsd [rdx + 24], xmm2
    ret
; ecx = 0 (x) / 8 (y): quadratic extremum t = (p0 - p1) / (p0 - 2 p1 + p2)
.quad_axis:
    movsd xmm0, [r14 + BB_P + rcx]
    movsd xmm1, [r14 + BB_P + 16 + rcx]
    movsd xmm2, [r14 + BB_P + 32 + rcx]
    movapd xmm3, xmm0
    subsd xmm3, xmm1
    subsd xmm3, xmm1
    addsd xmm3, xmm2                ; p0 - 2 p1 + p2
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    je .qa_out
    movapd xmm5, xmm0
    subsd xmm5, xmm1
    divsd xmm5, xmm3                ; t
    call .t_inside
    jc .qa_out
    movapd xmm0, xmm5
    call .eval_quad
    call .include
.qa_out:
    ret
; ecx = axis: roots of a t^2 + b t + c with a = -p0 + 3 p1 - 3 p2 + p3,
; b = 2 (p0 - 2 p1 + p2), c = p1 - p0
.cubic_axis:
    movsd xmm0, [r14 + BB_P + rcx]
    movsd xmm1, [r14 + BB_P + 16 + rcx]
    movsd xmm2, [r14 + BB_P + 32 + rcx]
    movsd xmm3, [r14 + BB_P + 48 + rcx]
    movapd xmm6, xmm1
    subsd xmm6, xmm2
    mulsd xmm6, [svg_f64_three]
    addsd xmm6, xmm3
    subsd xmm6, xmm0                ; a
    movapd xmm7, xmm0
    subsd xmm7, xmm1
    subsd xmm7, xmm1
    addsd xmm7, xmm2
    addsd xmm7, xmm7                ; b
    movapd xmm8, xmm1
    subsd xmm8, xmm0                ; c
    movapd xmm9, xmm6
    andpd xmm9, [svg_f64_abs]
    movapd xmm10, xmm7
    andpd xmm10, [svg_f64_abs]
    mulsd xmm10, [svg_f64_tiny]
    ucomisd xmm9, xmm10
    ja .ca_quadratic
    ; linear: t = -c / b
    xorpd xmm4, xmm4
    ucomisd xmm7, xmm4
    je .ca_out
    movapd xmm5, xmm8
    xorpd xmm5, [svg_f64_sign]
    divsd xmm5, xmm7
    jmp .ca_root
.ca_quadratic:
    movapd xmm4, xmm7
    mulsd xmm4, xmm4
    movapd xmm5, xmm6
    mulsd xmm5, xmm8
    mulsd xmm5, [svg_f64_four]
    subsd xmm4, xmm5                ; disc
    xorpd xmm5, xmm5
    ucomisd xmm4, xmm5
    jb .ca_out
    sqrtsd xmm4, xmm4
    movsd [r14 + BB_START + 16], xmm4   ; spare slot: sqrt(disc)
    ; t1 = (-b + s) / 2a
    movapd xmm5, xmm4
    subsd xmm5, xmm7
    movapd xmm9, xmm6
    addsd xmm9, xmm9
    divsd xmm5, xmm9
    call .ca_try
    movsd xmm4, [r14 + BB_START + 16]
    xorpd xmm4, [svg_f64_sign]
    subsd xmm4, xmm7
    movapd xmm5, xmm4
    movapd xmm9, xmm6
    addsd xmm9, xmm9
    divsd xmm5, xmm9
.ca_root:
    call .ca_try
.ca_out:
    ret
; xmm5 = t -> the cubic point at t joined when 0 < t < 1 (keeps xmm6-xmm8)
.ca_try:
    call .t_inside
    jc .ct_out
    call .eval_cubic
    call .include
.ct_out:
    ret
; xmm5 = t -> CF clear when 0 < t < 1
.t_inside:
    xorpd xmm4, xmm4
    ucomisd xmm5, xmm4
    jbe .ti_no
    ucomisd xmm5, [svg_f64_one]
    jae .ti_no
    clc
    ret
.ti_no:
    stc
    ret
; xmm5 = t -> xmm0, xmm1 = the transformed quadratic at t
.eval_quad:
    movsd xmm4, [svg_f64_one]
    subsd xmm4, xmm5                ; u
    movapd xmm9, xmm4
    mulsd xmm9, xmm4                ; u^2
    movapd xmm10, xmm4
    mulsd xmm10, xmm5
    addsd xmm10, xmm10              ; 2 u t
    movapd xmm11, xmm5
    mulsd xmm11, xmm5               ; t^2
    lea rax, [r14 + BB_P]
    movsd xmm0, [rax]
    mulsd xmm0, xmm9
    movsd xmm2, [rax + 16]
    mulsd xmm2, xmm10
    addsd xmm0, xmm2
    movsd xmm2, [rax + 32]
    mulsd xmm2, xmm11
    addsd xmm0, xmm2
    movsd xmm1, [rax + 8]
    mulsd xmm1, xmm9
    movsd xmm2, [rax + 24]
    mulsd xmm2, xmm10
    addsd xmm1, xmm2
    movsd xmm2, [rax + 40]
    mulsd xmm2, xmm11
    addsd xmm1, xmm2
    ret
; xmm5 = t -> xmm0, xmm1 = the transformed cubic at t (keeps xmm5-xmm8)
.eval_cubic:
    movsd xmm4, [svg_f64_one]
    subsd xmm4, xmm5                ; u
    movapd xmm9, xmm4
    mulsd xmm9, xmm4
    mulsd xmm9, xmm4                ; u^3
    movapd xmm10, xmm4
    mulsd xmm10, xmm4
    mulsd xmm10, xmm5
    mulsd xmm10, [svg_f64_three]    ; 3 u^2 t
    movapd xmm11, xmm5
    mulsd xmm11, xmm5
    mulsd xmm11, xmm4
    mulsd xmm11, [svg_f64_three]    ; 3 u t^2
    movapd xmm12, xmm5
    mulsd xmm12, xmm5
    mulsd xmm12, xmm5               ; t^3
    lea rax, [r14 + BB_P]
    movsd xmm0, [rax]
    mulsd xmm0, xmm9
    movsd xmm2, [rax + 16]
    mulsd xmm2, xmm10
    addsd xmm0, xmm2
    movsd xmm2, [rax + 32]
    mulsd xmm2, xmm11
    addsd xmm0, xmm2
    movsd xmm2, [rax + 48]
    mulsd xmm2, xmm12
    addsd xmm0, xmm2
    movsd xmm1, [rax + 8]
    mulsd xmm1, xmm9
    movsd xmm2, [rax + 24]
    mulsd xmm2, xmm10
    addsd xmm1, xmm2
    movsd xmm2, [rax + 40]
    mulsd xmm2, xmm11
    addsd xmm1, xmm2
    movsd xmm2, [rax + 56]
    mulsd xmm2, xmm12
    addsd xmm1, xmm2
    ret

; rdi = f64[4] -> the empty box (+inf, +inf, -inf, -inf).
svg_bbox_empty:
    movsd xmm0, [svg_f64_inf]
    movsd [rdi + 0], xmm0
    movsd [rdi + 8], xmm0
    xorpd xmm0, [svg_f64_sign]
    movsd [rdi + 16], xmm0
    movsd [rdi + 24], xmm0
    ret

; stroke.asm - stroke expansion: a path's stroke as a closed line outline
; whose nonzero fill is the stroke (strip_build input).
;
; Method (Levien & Uguray, "GPU-friendly Stroke Expansion", HPG 2024,
; arXiv:2405.00127, as implemented in vello's flatten stage):
;   1. Every quadratic is raised to a cubic; lines stay lines.  A cubic is
;      split dyadically (iterative, no stack) until each piece is close to an
;      Euler spiral segment fitted by geometric Hermite interpolation of its
;      end points and tangents (paper Sec. 5; error estimate of the fit as in
;      vello's CubicParams).  A piece is accepted when the spine error err
;      plus half-width d times the tangent-angle error stays within half the
;      tolerance; the angle error is taken as 3 err / chord (the slope of a
;      deviation bump with matched end tangents), never more than the piece's
;      turn.  The vello acceptance tests err alone, which lets the parallel
;      curve of a thick stroke miss the tolerance by d times the angle error.
;   2. Each side of an accepted piece is the Euler spiral's parallel curve
;      at +-d, flattened with the subdivision count and parameter spacing
;      from the ESPC integral (paper Sec. 6: the closed-form approximation of
;      the integral of sqrt|k (1 + k d)|, and its inverse) for the other half
;      of the tolerance, so the outline is within the tolerance overall.
;   3. Strong correctness (Nehab, "Converting stroked primitives to filled
;      primitives", SIGGRAPH 2020): where |k| d > 1 the inner parallel curve
;      folds back past the evolute and plain offset loops cancel under the
;      nonzero rule.  Such a piece is emitted instead as the sweep of its
;      normal segment between shared samples: a quad per step, or the two
;      triangles about the normals' crossing (the evolute point), each with
;      the outline's orientation.  A piece too short for a spiral (chord
;      below 1e-6) turns its normal about its point: two sectors (cusps).
;   4. The outline is a sum of closed loops with one orientation (shoelace
;      negative for a left normal n = (-ty, tx)): segment bodies, outer join
;      wedges, caps and dots.  Loops share edges that cancel, so the lines
;      need not be emitted in contour order.  The inner side of a join
;      between two lines runs through the intersection I of their inner
;      offset lines when I lies on both inner offset segments: the edges
;      p + na -> I -> p + nb cancel the bodies' overshoot past I, so the
;      outline has winding 0 or 1 near the corner and the rasterizer's
;      analytic coverage (min(|integral of winding|, 1), lib/graphics/
;      path.asm) is the exact covered area there.  Otherwise (a curve on
;      either side, or a segment shorter than the overshoot) the inner side
;      runs through the pivot point, which is correct for any lengths but
;      leaves a winding-2 overlap whose pixels shared with uncovered area
;      are over-covered by the analytic model.
;   Joins: miter (SVG/Cairo limit test 2 <= limit^2 (1 + cos turn), falls
;   back to bevel), round (arc), bevel.  Caps: butt, round, square.  Arcs are
;   chords at the tolerance (2 acos(1 - tol / r) per step).
;   Dashing runs before expansion: arc length by 8-point Gauss-Legendre on a
;   dyadic partition refined until halves agree to tol / 1000, dash ends by
;   safeguarded Newton, each dash a sub-cubic (blossoming) with its own caps.
;
; Complexity: O(segments + output lines); every piece is O(1) work per line
; it emits.  Work memory: the caller's line array and a fixed stack frame
; (no heap, no tables).  Numerics in f64 (SSE2 scalar and packed); sin, cos
; and atan from lib/numeric/f64.asm.  Output lines are f32 rounded to
; nearest.  Failure: STROKE_E_INVALID before any output for an invalid style
; or path; STROKE_E_BUDGET when the line array fills (a prefix is written).
;
; Verification: `make stroke-test` (tests/stroke_test.c) - Cairo 1.18
; comparison, definition-reference adjudication and the tolerance contract.

format ELF64
use64

include 'graphics.inc'
include 'stroke.inc'

extrn f64_sin
extrn f64_cos
extrn f64_atan

public stroke_expand

; Expansion state (rbx in every routine below).
ST_LINES        = 0     ; qword line array
ST_CAPACITY     = 8     ; u32
ST_COUNT        = 12    ; u32 lines written
ST_UNWIND       = 16    ; qword rsp of stroke_expand's frame (budget exit)
ST_D            = 24    ; f64 half width
ST_TOL          = 32    ; f64 tolerance
ST_HTOL         = 40    ; f64 tolerance / 2 (spiral fit, flattening)
ST_MITER        = 48    ; f64 miter limit
ST_JOIN         = 56    ; u32 STROKE_JOIN_*
ST_CAPSTYLE     = 60    ; u32 STROKE_CAP_*
ST_RUN_ACTIVE   = 64    ; u32 a dash (or the solid subpath) is open
ST_RUN_HAS      = 68    ; u32 the open run has a non-degenerate segment
ST_RUN_DEFER    = 72    ; u32 the run's start cap waits for subpath end
ST_HINT_SET     = 76    ; u32 ST_RUN_HINT is a path tangent
ST_DEF_VALID    = 80    ; u32 a deferred first-run start cap is pending
ST_DN           = 84    ; u32 dash entries (0 = solid)
ST_DIDX         = 88    ; u32 current dash entry
ST_DON          = 92    ; u32 current entry is "on"
ST_DASH         = 96    ; qword f32 dash entries
ST_DPERIOD      = 104   ; f64 pattern length (doubled for odd counts)
ST_DREM         = 112   ; f64 length left in the current entry
ST_DOFF         = 120   ; f64 phase at every subpath start
ST_DREW         = 128   ; u32 the subpath has a drawing verb
ST_WORK         = 136   ; qword STROKE_WORK
ST_RUN_START    = 144   ; V point the run starts at
ST_RUN_HINT     = 160   ; V unit tangent for a zero-length run
ST_FIRST_TAN    = 176   ; V start tangent of the run's first segment
ST_PREV_PT      = 192   ; V end of the run's last segment
ST_PREV_TAN     = 208   ; V its end tangent
ST_DEF_PT       = 224   ; V deferred start cap point
ST_DEF_TAN      = 240   ; V deferred start cap tangent
ST_CUR          = 256   ; V current point
ST_START        = 272   ; V subpath start
ST_JA_P         = 288   ; V start of the join's incoming segment
ST_JB_P         = 304   ; V end of the join's outgoing segment
ST_JA_LINE      = 320   ; u32 the incoming segment is a line (ST_JA_P valid)
ST_JB_LINE      = 324   ; u32 the outgoing segment is a line (ST_JB_P valid)
ST_PREV_P0      = 336   ; V start of the run's last segment
ST_PREV_LINE    = 352   ; u32 that segment is a line
ST_FIRST_LINE   = 356   ; u32 the run's first segment is a line
ST_FIRST_P3     = 368   ; V end of the run's first segment
ST_DEF_P3       = 384   ; V end of the deferred run's first segment
ST_DEF_LINE     = 400   ; u32 that segment is a line
ST_SIZE         = 416

; Cubic fit parameters (st_cubic_params)
CP_TH0          = 0
CP_TH1          = 8
CP_CHORD        = 16
CP_ERR          = 24
CP_DEGEN        = 32    ; u32 chord below 1e-6
CP_SIZE         = 40

; Euler spiral segment: parameters in chord-normalised form, end points.
ES_TH0          = 0
ES_K0           = 8
ES_K1           = 16
ES_CH           = 24
ES_P0           = 32
ES_P1           = 48
ES_CHORD        = 64
ES_SIZE         = 80

; Points are packed f64 pairs (x low, y high) in xmm registers.
; dst.low = a . b                       (dst, tmp distinct from a, b)
macro vdot dst, a, b, tmp {
    movapd dst, a
    mulpd dst, b
    movapd tmp, dst
    unpckhpd tmp, tmp
    addsd dst, tmp
}
; dst.low = a.x * b.y - a.y * b.x       (dst, tmp distinct from a, b)
macro vcross dst, a, b, tmp {
    movapd tmp, b
    shufpd tmp, tmp, 1
    movapd dst, a
    mulpd dst, tmp
    movapd tmp, dst
    unpckhpd tmp, tmp
    subsd dst, tmp
}
; dst = (-a.y, a.x)
macro vperp dst, a {
    movapd dst, a
    shufpd dst, dst, 1
    xorpd dst, [c_neg_lo]
}
; budget exit from any depth: back to stroke_expand's frame
macro budget_exit {
    mov rsp, [rbx + ST_UNWIND]
    mov eax, STROKE_E_BUDGET
    jmp stroke_expand.finish
}

section '.rodata' align 16

c_neg_lo:       dq 0x8000000000000000, 0
c_neg_both:     dq 0x8000000000000000, 0x8000000000000000
c_abs:          dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
c_unit_x:       dq 1.0, 0.0
c_third_2:      dq 0.3333333333333333, 0.3333333333333333
c_two_thirds_2: dq 0.6666666666666666, 0.6666666666666666
c_zero:         dq 0.0
c_one:          dq 1.0
c_half:         dq 0.5
c_two:          dq 2.0
c_three:        dq 3.0
c_four:         dq 4.0
c_six:          dq 6.0
c_pi:           dq 3.141592653589793
c_half_pi:      dq 1.5707963267948966
c_quarter_pi:   dq 0.7853981633974483
c_third:        dq 0.3333333333333333
c_two_thirds:   dq 0.6666666666666666
c_sqrt_half:    dq 0.7071067811865476
c_two32:        dq 4294967296.0
c_min_dt:       dq 1.52587890625e-05            ; 2^-16 subdivision limit
c_1e3:          dq 1.0e-3
c_1e4:          dq 1.0e-4
c_1e6:          dq 1.0e-6
c_1e9:          dq 1.0e-9
c_1e12:         dq 1.0e-12
c_1e15:         dq 1.0e-15
c_0_1:          dq 0.1
c_0_15:         dq 0.15
c_1_55:         dq 1.55
c_5e3:          dq 5.0e-3
c_7e2:          dq 7.0e-2
c_7_5e3:        dq 7.5e-3
c_4_625e6:      dq 4.625e-6
c_nine_32:      dq 0.28125
; Euler spiral from tangent angles (vello EulerParams::from_angles)
c_inv70:        dq 0.014285714285714285
c_inv10780:     dq 9.276437847866419e-05
c_ep_a3:        dq 2.769178184818219e-07
c_inv4200:      dq 0.0002380952380952381
c_ep_b2:        dq 1.6959677820260655e-05
c_inv1400:      dq 0.0007142857142857143
c_ep_c1:        dq 6.84915970574303e-05
c_ep_c2:        dq 7.936475029053326e-06
c_inv40:        dq 0.025
c_ep_ch2:       dq 0.00034226190482569864
c_ep_ch3:       dq 1.9349474568904524e-06
c_inv24:        dq 0.041666666666666664
c_ep_hb1:       dq 0.0024702380951963226
c_ep_hb2:       dq 3.7297408997537985e-05
c_inv1920:      dq 0.0005208333333333333
c_ep_hc1:       dq 4.87350869747975e-05
c_ep_hc2:       dq 3.1001936068463107e-06
; 10th-order Euler spiral integral (Levien thesis Sec. 8.1.2)
c_inv160:       dq 0.00625
c_inv10752:     dq 9.300595238095238e-05
c_inv55296:     dq 1.808449074074074e-05
c_inv322560:    dq 3.1001984126984127e-06
c_inv1658880:   dq 6.028163580246913e-07
c_inv92897280:  dq 1.076457782186949e-08
c_inv12:        dq 0.08333333333333333
c_inv480:       dq 0.0020833333333333333
c_inv2688:      dq 0.0003720238095238095
c_inv53760:     dq 1.8601190476190478e-05
c_inv276480:    dq 3.6168981481481483e-06
c_inv11612160:  dq 8.611662257495591e-08
; ESPC integral approximation and its inverse (vello espc_int_approx)
c_break1:       dq 0.8
c_break2:       dq 1.25
c_break3:       dq 2.1
c_sin_scale:    dq 1.0976991822760038
c_inv_sin_scale: dq 0.9109963969605669
c_sqrt8_3:      dq 0.9428090415820635
c_qa1:          dq 0.6406
c_qb1:          dq -0.81
c_qc1:          dq 0.9148117935952064
c_qa2:          dq 0.5
c_qb2:          dq -0.156
c_qc2:          dq 0.16145779359520596
c_ibreak1:      dq 0.7010707591262915
c_ibreak2:      dq 0.903249293595206
c_ibreak3:      dq 2.038857793595206
c_cbrt_9_8:     dq 1.040041911525952
c_q1_base:      dq -1.0283527584268173          ; B1^2 - QC1/QA1
c_q1_inv:       dq 1.5610365282547614           ; 1/QA1
c_q1_b:         dq -0.6322197939431784          ; B1 = QB1 / (2 QA1)
c_q2_base:      dq -0.2985795871904119
c_q2_inv:       dq 2.0
c_q2_b:         dq -0.156
; 8-point Gauss-Legendre nodes and weights on [-1, 1]
gl8_x:          dq -0.9602898564975363, -0.7966664774136267, -0.5255324099163290, -0.1834346424956498
                dq 0.1834346424956498, 0.5255324099163290, 0.7966664774136267, 0.9602898564975363
gl8_w:          dq 0.1012285362903763, 0.2223810344533745, 0.3137066458778873, 0.3626837833783620
                dq 0.3626837833783620, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763
; f32 values per verb (MOVE, LINE, QUAD, CUBIC, CLOSE)
verb_floats:    dd 2, 2, 4, 6, 0

section '.text' executable

; ================================================================ entry ==
; stroke_expand(rdi=STROKE_WORK*, rsi=PATHREC*, rdx=STROKE_STYLE*) -> eax
stroke_expand:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, ST_SIZE + 64 + 8
    mov rbx, rsp
    mov [rbx + ST_UNWIND], rsp
    mov [rbx + ST_WORK], rdi
    mov r13, rsi                    ; PATHREC
    mov r15, rdx                    ; STROKE_STYLE
    mov dword [rdi + STW_COUNT], 0
    mov rax, [rdi + STW_LINES]
    mov [rbx + ST_LINES], rax
    mov eax, [rdi + STW_CAPACITY]
    mov [rbx + ST_CAPACITY], eax
    mov dword [rbx + ST_COUNT], 0

    ; ---- style
    mov eax, [r15 + STK_WIDTH]
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .invalid
    movss xmm0, [r15 + STK_WIDTH]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .invalid
    cvtss2sd xmm0, xmm0
    mulsd xmm0, [c_half]
    movsd [rbx + ST_D], xmm0
    mov eax, [r15 + STK_TOLERANCE]
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .invalid
    movss xmm0, [r15 + STK_TOLERANCE]
    ucomiss xmm0, xmm1
    jbe .invalid
    cvtss2sd xmm0, xmm0
    movsd [rbx + ST_TOL], xmm0
    mulsd xmm0, [c_half]
    movsd [rbx + ST_HTOL], xmm0
    mov eax, [r15 + STK_JOIN]
    cmp eax, STROKE_JOIN_BEVEL
    ja .invalid
    mov [rbx + ST_JOIN], eax
    mov eax, [r15 + STK_CAP]
    cmp eax, STROKE_CAP_SQUARE
    ja .invalid
    mov [rbx + ST_CAPSTYLE], eax
    movss xmm0, [r15 + STK_MITER]
    cmp dword [rbx + ST_JOIN], STROKE_JOIN_MITER
    jne .miter_ok
    mov eax, 0x3F800000             ; 1.0f
    movd xmm2, eax
    ucomiss xmm0, xmm2
    jb .invalid
.miter_ok:
    cvtss2sd xmm0, xmm0
    movsd [rbx + ST_MITER], xmm0

    ; ---- dash pattern: entries >= 0 and finite, a positive sum dashes
    mov dword [rbx + ST_DN], 0
    mov ecx, [r15 + STK_DASH_COUNT]
    test ecx, ecx
    jz .dash_done
    mov eax, [r15 + STK_DASH_OFFSET]
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .invalid
    mov rsi, [r15 + STK_DASH]
    mov [rbx + ST_DASH], rsi
    xorpd xmm3, xmm3                ; sum
    xorps xmm1, xmm1
    xor edx, edx
.dash_check:
    mov eax, [rsi + rdx*4]
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .invalid
    movss xmm0, [rsi + rdx*4]
    ucomiss xmm0, xmm1
    jb .invalid
    cvtss2sd xmm0, xmm0
    addsd xmm3, xmm0
    inc edx
    cmp edx, ecx
    jb .dash_check
    xorpd xmm0, xmm0
    ucomisd xmm3, xmm0
    jbe .dash_done                  ; all zero: solid
    mov [rbx + ST_DN], ecx
    test ecx, 1
    jz .dash_even
    addsd xmm3, xmm3
.dash_even:
    movsd [rbx + ST_DPERIOD], xmm3
    movss xmm0, [r15 + STK_DASH_OFFSET]
    cvtss2sd xmm0, xmm0
    movapd xmm1, xmm3
    call st_fmod
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jae .dash_phase
    addsd xmm0, [rbx + ST_DPERIOD]
.dash_phase:
    movsd [rbx + ST_DOFF], xmm0
.dash_done:

    ; ---- path validation: verbs, finite points, a MOVE before drawing
    mov rsi, [r13 + PATHREC_SEGS]
    mov ecx, [r13 + PATHREC_COUNT]
    xor r8d, r8d
.check_seg:
    test ecx, ecx
    jz .checked
    mov eax, [rsi + PSEG_VERB]
    cmp eax, PSEG_CLOSE
    ja .invalid
    test eax, eax
    jz .check_move
    test r8d, r8d
    jz .invalid
    jmp .check_points
.check_move:
    mov r8d, 1
.check_points:
    mov edx, [verb_floats + rax*4]
    xor r9d, r9d
.check_float:
    cmp r9d, edx
    jae .check_next
    mov eax, [rsi + PSEG_X1 + r9*4]
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .invalid
    inc r9d
    jmp .check_float
.check_next:
    add rsi, PSEG_SIZE
    dec ecx
    jmp .check_seg
.checked:
    xorpd xmm0, xmm0
    ucomisd xmm0, [rbx + ST_D]
    je .ok                          ; zero width strokes nothing

    ; ---- expansion
    mov r12, [r13 + PATHREC_SEGS]
    mov r14d, [r13 + PATHREC_COUNT]
    xor ebp, ebp                    ; a subpath is open
.seg:
    test r14d, r14d
    jz .path_end
    mov eax, [r12 + PSEG_VERB]
    cmp eax, PSEG_MOVE
    je .move
    cmp eax, PSEG_CLOSE
    je .close
    ; LINE / QUAD / CUBIC -> cubic at [rbx + ST_SIZE]
    lea rdi, [rbx + ST_SIZE]
    movupd xmm0, [rbx + ST_CUR]
    movupd [rdi], xmm0
    cmp eax, PSEG_LINE
    jne .not_line
    cvtps2pd xmm1, [r12 + PSEG_X1]  ; e
    movapd xmm2, xmm0
    mulpd xmm2, [c_two_thirds_2]
    movapd xmm3, xmm1
    mulpd xmm3, [c_third_2]
    addpd xmm2, xmm3
    movupd [rdi + 16], xmm2         ; cur*2/3 + e/3
    movapd xmm2, xmm0
    mulpd xmm2, [c_third_2]
    movapd xmm3, xmm1
    mulpd xmm3, [c_two_thirds_2]
    addpd xmm2, xmm3
    movupd [rdi + 32], xmm2         ; cur/3 + e*2/3
    movupd [rdi + 48], xmm1
    mov edx, 1
    jmp .feed
.not_line:
    cmp eax, PSEG_QUAD
    jne .cubic
    cvtps2pd xmm1, [r12 + PSEG_X1]  ; q
    cvtps2pd xmm2, [r12 + PSEG_X2]  ; e
    movapd xmm3, xmm1
    subpd xmm3, xmm0
    mulpd xmm3, [c_two_thirds_2]
    addpd xmm3, xmm0
    movupd [rdi + 16], xmm3         ; cur + (q - cur) 2/3
    movapd xmm3, xmm1
    subpd xmm3, xmm2
    mulpd xmm3, [c_two_thirds_2]
    addpd xmm3, xmm2
    movupd [rdi + 32], xmm3         ; e + (q - e) 2/3
    movupd [rdi + 48], xmm2
    xor edx, edx
    jmp .feed
.cubic:
    cvtps2pd xmm1, [r12 + PSEG_X1]
    movupd [rdi + 16], xmm1
    cvtps2pd xmm1, [r12 + PSEG_X2]
    movupd [rdi + 32], xmm1
    cvtps2pd xmm1, [r12 + PSEG_X3]
    movupd [rdi + 48], xmm1
    xor edx, edx
.feed:
    lea rsi, [rbx + ST_SIZE]
    call st_feed
    movupd xmm0, [rbx + ST_SIZE + 48]
    movupd [rbx + ST_CUR], xmm0
    mov dword [rbx + ST_DREW], 1
    jmp .next
.move:
    test ebp, ebp
    jz .move_open
    xor edx, edx
    call st_finish_sub
.move_open:
    cvtps2pd xmm0, [r12 + PSEG_X1]
    movupd [rbx + ST_CUR], xmm0
    movupd [rbx + ST_START], xmm0
    mov ebp, 1
    mov dword [rbx + ST_DREW], 0
    call st_begin_sub
    jmp .next
.close:
    mov dword [rbx + ST_DREW], 1
    mov edx, 1
    call st_finish_sub
    movupd xmm0, [rbx + ST_START]
    movupd [rbx + ST_CUR], xmm0
    mov dword [rbx + ST_DREW], 0
    call st_begin_sub
.next:
    add r12, PSEG_SIZE
    dec r14d
    jmp .seg
.path_end:
    test ebp, ebp
    jz .ok
    xor edx, edx
    call st_finish_sub
.ok:
    xor eax, eax
.finish:
    mov rcx, [rbx + ST_WORK]
    mov edx, [rbx + ST_COUNT]
    mov [rcx + STW_COUNT], edx
    add rsp, ST_SIZE + 64 + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov dword [rbx + ST_COUNT], 0
    mov eax, STROKE_E_INVALID
    jmp .finish

; ============================================================= helpers ==
; st_emit: xmm0 = a, xmm1 = b -> line a->b (f32, round to nearest); lines
; whose f32 ends coincide add no area and are dropped.
; Clobbers rax, rcx, rdx, xmm0, xmm1 only.
st_emit:
    cvtpd2ps xmm0, xmm0
    cvtpd2ps xmm1, xmm1
    movq rax, xmm0
    movq rdx, xmm1
    cmp rax, rdx
    je .skip
    mov ecx, [rbx + ST_COUNT]
    cmp ecx, [rbx + ST_CAPACITY]
    jae .budget
    shl rcx, 4
    add rcx, [rbx + ST_LINES]
    mov [rcx + LINE_X0], rax
    mov [rcx + LINE_X1], rdx
    inc dword [rbx + ST_COUNT]
.skip:
    ret
.budget:
    budget_exit

; st_count: xmm0 = x -> rax = max(1, ceil(x)); NaN counts 1.  Counts of
; 2^32 or more cannot fit any line array: budget exit.  Clobbers xmm1.
st_count:
    ucomisd xmm0, [c_one]
    ja .above
    mov eax, 1
    ret
.above:
    ucomisd xmm0, [c_two32]
    jae .budget
    cvttsd2si rax, xmm0
    cvtsi2sd xmm1, rax
    ucomisd xmm1, xmm0
    jae .done
    inc rax
.done:
    ret
.budget:
    budget_exit

; st_atan2: xmm0 = y, xmm1 = x -> xmm0 in (-pi, pi]; (0, 0) -> 0.  The
; f64_atan argument stays in [0, 1].  Clobbers rax, rcx, xmm0-xmm8.
st_atan2:
    sub rsp, 24
    movsd [rsp], xmm0
    movsd [rsp + 8], xmm1
    movapd xmm2, xmm0
    andpd xmm2, [c_abs]
    movapd xmm3, xmm1
    andpd xmm3, [c_abs]
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    jne .nonzero
    ucomisd xmm2, xmm4
    jne .nonzero
    xorpd xmm0, xmm0
    add rsp, 24
    ret
.nonzero:
    ucomisd xmm2, xmm3
    ja .steep
    movapd xmm0, xmm2
    divsd xmm0, xmm3
    call f64_atan
    jmp .quadrant
.steep:
    movapd xmm0, xmm3
    divsd xmm0, xmm2
    call f64_atan
    movsd xmm1, [c_half_pi]
    subsd xmm1, xmm0
    movapd xmm0, xmm1
.quadrant:
    xorpd xmm2, xmm2
    ucomisd xmm2, [rsp + 8]
    jbe .x_nonneg
    movsd xmm1, [c_pi]
    subsd xmm1, xmm0
    movapd xmm0, xmm1
.x_nonneg:
    mov rax, [rsp]
    test rax, rax
    jns .done
    xorpd xmm0, [c_neg_lo]
.done:
    add rsp, 24
    ret

; st_sincos: xmm0 = a -> xmm0 = sin a, xmm1 = cos a (scalars).
; Clobbers rax, rcx, xmm0-xmm8.
st_sincos:
    sub rsp, 24
    movsd [rsp], xmm0
    call f64_sin
    movsd [rsp + 8], xmm0
    movsd xmm0, [rsp]
    call f64_cos
    movapd xmm1, xmm0
    movsd xmm0, [rsp + 8]
    add rsp, 24
    ret

; st_cbrt: xmm0 = x -> real cube root.  Exponent-third initial guess, then
; Newton y = (2y + a / y^2) / 3 (quadratic; 6 steps reach double precision
; from the guess, subnormals included).  Clobbers rax, rcx, rdx, xmm1-xmm3.
st_cbrt:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jne .nonzero
    ret
.nonzero:
    movq rcx, xmm0
    andpd xmm0, [c_abs]
    movq rax, xmm0
    xor edx, edx
    push rcx
    mov ecx, 3
    div rcx
    pop rcx
    mov rdx, 0x2A9F7893782DA1CE
    add rax, rdx
    movq xmm1, rax                  ; y
    mov edx, 6
.newton:
    movapd xmm2, xmm1
    mulsd xmm2, xmm1
    movapd xmm3, xmm0
    divsd xmm3, xmm2                ; a / y^2
    addsd xmm1, xmm1
    addsd xmm1, xmm3
    mulsd xmm1, [c_third]
    dec edx
    jnz .newton
    movapd xmm0, xmm1
    test rcx, rcx
    jns .done
    xorpd xmm0, [c_neg_lo]
.done:
    ret

; st_fmod: xmm0 = x, xmm1 = T > 0 -> x - trunc(x / T) T exactly (C fmod):
; subtract the largest T 2^k not above the remainder; each subtraction is
; exact (Sterbenz).  Clobbers rax, xmm2, xmm3.
st_fmod:
    movq rax, xmm0
    andpd xmm0, [c_abs]
.outer:
    ucomisd xmm0, xmm1
    jb .out
    movapd xmm2, xmm1
.inner:
    movapd xmm3, xmm2
    addsd xmm3, xmm3
    ucomisd xmm3, xmm0
    ja .sub
    movapd xmm2, xmm3
    jmp .inner
.sub:
    subsd xmm0, xmm2
    jmp .outer
.out:
    test rax, rax
    jns .done
    xorpd xmm0, [c_neg_lo]
.done:
    ret

; st_unit: xmm0 = v -> v / |v|.  Clobbers xmm1, xmm2.
st_unit:
    vdot xmm1, xmm0, xmm0, xmm2
    sqrtsd xmm1, xmm1
    unpcklpd xmm1, xmm1
    divpd xmm0, xmm1
    ret

; st_eval_cubic: rsi = cubic (4 points), xmm0 = t -> xmm0 = B(t),
; xmm1 = B'(t) / 3.  Clobbers xmm2-xmm8.
st_eval_cubic:
    movsd xmm2, [c_one]
    subsd xmm2, xmm0                ; m
    movapd xmm3, xmm2
    mulsd xmm3, xmm2                ; mm
    movapd xmm4, xmm2
    mulsd xmm4, xmm0                ; mt
    movapd xmm5, xmm0
    mulsd xmm5, xmm0                ; tt
    movapd xmm6, xmm3
    mulsd xmm6, [c_three]
    unpcklpd xmm6, xmm6
    movupd xmm7, [rsi + 16]
    mulpd xmm6, xmm7                ; P1 3mm
    movapd xmm7, xmm4
    mulsd xmm7, [c_three]
    unpcklpd xmm7, xmm7
    movupd xmm8, [rsi + 32]
    mulpd xmm7, xmm8
    addpd xmm6, xmm7                ; + P2 3mt
    movapd xmm7, xmm5
    unpcklpd xmm7, xmm7
    movupd xmm8, [rsi + 48]
    mulpd xmm7, xmm8
    addpd xmm6, xmm7                ; + P3 tt
    movapd xmm7, xmm0
    unpcklpd xmm7, xmm7
    mulpd xmm6, xmm7                ; * t
    movapd xmm7, xmm3
    mulsd xmm7, xmm2
    unpcklpd xmm7, xmm7
    movupd xmm8, [rsi]
    mulpd xmm7, xmm8                ; P0 mmm
    addpd xmm7, xmm6
    movupd xmm1, [rsi + 16]
    subpd xmm1, xmm8
    unpcklpd xmm3, xmm3
    mulpd xmm1, xmm3                ; (P1 - P0) mm
    movupd xmm6, [rsi + 32]
    movupd xmm8, [rsi + 16]
    subpd xmm6, xmm8
    addsd xmm4, xmm4
    unpcklpd xmm4, xmm4
    mulpd xmm6, xmm4
    addpd xmm1, xmm6                ; + (P2 - P1) 2mt
    movupd xmm6, [rsi + 48]
    movupd xmm8, [rsi + 32]
    subpd xmm6, xmm8
    unpcklpd xmm5, xmm5
    mulpd xmm6, xmm5
    addpd xmm1, xmm6                ; + (P3 - P2) tt
    movapd xmm0, xmm7
    ret

; st_start_tan: rsi = cubic -> xmm0 = first of P1-P0, P2-P0, P3-P0 that is
; not zero (or P3-P0).  st_end_tan: P3-P2, P3-P1, P3-P0.  Clobbers xmm1,
; xmm2, eax.
st_start_tan:
    movupd xmm1, [rsi]
    movupd xmm0, [rsi + 16]
    movapd xmm2, xmm0
    cmpneqpd xmm2, xmm1
    movmskpd eax, xmm2
    test eax, eax
    jnz .got
    movupd xmm0, [rsi + 32]
    movapd xmm2, xmm0
    cmpneqpd xmm2, xmm1
    movmskpd eax, xmm2
    test eax, eax
    jnz .got
    movupd xmm0, [rsi + 48]
.got:
    subpd xmm0, xmm1
    ret

st_end_tan:
    movupd xmm0, [rsi + 48]
    movupd xmm1, [rsi + 32]
    movapd xmm2, xmm0
    cmpneqpd xmm2, xmm1
    movmskpd eax, xmm2
    test eax, eax
    jnz .got
    movupd xmm1, [rsi + 16]
    movapd xmm2, xmm0
    cmpneqpd xmm2, xmm1
    movmskpd eax, xmm2
    test eax, eax
    jnz .got
    movupd xmm1, [rsi]
.got:
    subpd xmm0, xmm1
    ret

; ================================================================= caps ==
; st_start_cap: xmm0 = p, xmm1 = unit tangent (into the stroke): from
; p - n to p + n around the back.  st_end_cap: tangent out of the stroke.
; st_dot_cap: both caps of a zero-length run (nothing for butt).
st_start_cap:
    vperp xmm2, xmm1
    movsd xmm3, [rbx + ST_D]
    unpcklpd xmm3, xmm3
    mulpd xmm2, xmm3                ; n
    movapd xmm4, xmm0
    subpd xmm4, xmm2                ; a = p - n
    movapd xmm5, xmm0
    addpd xmm5, xmm2                ; b = p + n
    mov eax, [rbx + ST_CAPSTYLE]
    cmp eax, STROKE_CAP_ROUND
    je .round
    cmp eax, STROKE_CAP_SQUARE
    je .square
    movapd xmm0, xmm4
    movapd xmm1, xmm5
    jmp st_emit
.round:
    movapd xmm1, xmm4
    movapd xmm2, xmm5
    movsd xmm3, [c_pi]
    jmp st_arc
.square:
    mulpd xmm1, xmm3                ; t d
    movapd xmm6, xmm4
    subpd xmm6, xmm1
    movapd xmm7, xmm5
    subpd xmm7, xmm1
    movapd xmm0, xmm4
    movapd xmm1, xmm6
    call st_emit
    movapd xmm0, xmm6
    movapd xmm1, xmm7
    call st_emit
    movapd xmm0, xmm7
    movapd xmm1, xmm5
    jmp st_emit

st_end_cap:
    xorpd xmm1, [c_neg_both]
    jmp st_start_cap

st_dot_cap:
    cmp dword [rbx + ST_CAPSTYLE], STROKE_CAP_BUTT
    je .none
    sub rsp, 40
    movupd [rsp], xmm0
    movupd [rsp + 16], xmm1
    call st_start_cap
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 16]
    add rsp, 40
    jmp st_end_cap
.none:
    ret

; st_arc: xmm0 = centre, xmm1 = from, xmm2 = to, xmm3 = angle > 0: chords
; from `from` rotating by -angle, ending exactly at `to`; the step keeps the
; sagitta within the tolerance.
st_arc:
    push r12
    push r13
    sub rsp, 104
    movupd [rsp], xmm0              ; centre
    movupd [rsp + 16], xmm2         ; to
    movupd [rsp + 32], xmm1         ; running point
    subpd xmm1, xmm0
    movupd [rsp + 48], xmm1         ; radius vector
    movsd [rsp + 64], xmm3          ; angle
    vdot xmm4, xmm1, xmm1, xmm5
    sqrtsd xmm4, xmm4
    maxsd xmm4, [rbx + ST_TOL]      ; radius, at least the tolerance
    movsd xmm1, [rbx + ST_TOL]
    divsd xmm1, xmm4
    movsd xmm0, [c_one]
    subsd xmm0, xmm1                ; c = 1 - tol / r
    movapd xmm1, xmm0
    mulsd xmm0, xmm0
    movsd xmm2, [c_one]
    subsd xmm2, xmm0
    sqrtsd xmm0, xmm2
    call st_atan2                   ; acos c
    addsd xmm0, xmm0
    maxsd xmm0, [c_1e4]
    movsd xmm1, [rsp + 64]
    divsd xmm1, xmm0
    movapd xmm0, xmm1
    call st_count
    mov r12, rax
    cvtsi2sd xmm1, rax
    movsd xmm0, [rsp + 64]
    divsd xmm0, xmm1
    xorpd xmm0, [c_neg_lo]          ; -step
    call st_sincos
    unpcklpd xmm1, xmm1
    movupd [rsp + 72], xmm1         ; (c, c)
    unpcklpd xmm0, xmm0
    xorpd xmm0, [c_neg_lo]
    movupd [rsp + 88], xmm0         ; (-s, s)
    mov r13d, 1
.step:
    cmp r13, r12
    jae .last
    movupd xmm2, [rsp + 48]
    movapd xmm3, xmm2
    shufpd xmm3, xmm3, 1
    movupd xmm4, [rsp + 72]
    mulpd xmm2, xmm4
    movupd xmm4, [rsp + 88]
    mulpd xmm3, xmm4
    addpd xmm2, xmm3
    movupd [rsp + 48], xmm2
    movupd xmm1, [rsp]
    addpd xmm1, xmm2
    movupd xmm0, [rsp + 32]
    movupd [rsp + 32], xmm1
    call st_emit
    inc r13
    jmp .step
.last:
    movupd xmm0, [rsp + 32]
    movupd xmm1, [rsp + 16]
    call st_emit
    add rsp, 104
    pop r13
    pop r12
    ret

; ================================================================ joins ==
; st_join: xmm0 = pivot, xmm1 = unit end tangent of the incoming segment,
; xmm2 = unit start tangent of the outgoing one; ST_JA_* / ST_JB_* describe
; the adjacent segments.  The inner side passes through the inner offset
; intersection when both segments are lines long enough to hold it, else
; through the pivot (header step 4); the outer side gets the join shape.
st_join:
    sub rsp, 136
    movupd [rsp], xmm0              ; p
    movupd [rsp + 16], xmm1         ; ta
    movupd [rsp + 96], xmm2         ; tb
    movsd xmm3, [rbx + ST_D]
    unpcklpd xmm3, xmm3
    vperp xmm4, xmm1
    mulpd xmm4, xmm3                ; na
    vperp xmm5, xmm2
    mulpd xmm5, xmm3                ; nb
    vcross xmm6, xmm1, xmm2, xmm7
    movsd [rsp + 80], xmm6          ; cross
    vdot xmm8, xmm1, xmm2, xmm7
    movsd [rsp + 88], xmm8          ; dot
    movapd xmm9, xmm0
    xorpd xmm7, xmm7
    ucomisd xmm6, xmm7
    jbe .right_inner
    ; left turn: left side inner, right side outer from p - nb to p - na
    xor eax, eax
    call .inner_point
    movapd xmm10, xmm9
    subpd xmm10, xmm5               ; o0
    movapd xmm11, xmm9
    subpd xmm11, xmm4               ; o1
    movapd xmm12, xmm4
    xorpd xmm12, [c_neg_both]       ; outer normal at o0's segment
    movapd xmm13, xmm9
    addpd xmm13, xmm5
    movapd xmm0, xmm9
    addpd xmm0, xmm4
    movupd xmm1, [rsp + 112]
    call st_emit                    ; p + na -> inner point
    movupd xmm0, [rsp + 112]
    movapd xmm1, xmm13
    call st_emit                    ; inner point -> p + nb
    jmp .outer
.right_inner:
    mov eax, 1
    call .inner_point
    movapd xmm10, xmm9
    addpd xmm10, xmm4               ; o0 = p + na
    movapd xmm11, xmm9
    addpd xmm11, xmm5               ; o1 = p + nb
    movapd xmm12, xmm4
    movapd xmm13, xmm9
    subpd xmm13, xmm4
    movapd xmm0, xmm9
    subpd xmm0, xmm5
    movupd xmm1, [rsp + 112]
    call st_emit                    ; p - nb -> inner point
    movupd xmm0, [rsp + 112]
    movapd xmm1, xmm13
    call st_emit                    ; inner point -> p - na
.outer:
    movupd [rsp + 32], xmm10
    movupd [rsp + 48], xmm11
    movupd [rsp + 64], xmm12
    mov eax, [rbx + ST_JOIN]
    cmp eax, STROKE_JOIN_ROUND
    je .round
    cmp eax, STROKE_JOIN_MITER
    jne .bevel
    ; miter when 2 <= limit^2 (1 + cos) and the turn is not straight
    movsd xmm0, [rsp + 88]
    addsd xmm0, [c_one]
    movsd xmm1, [rbx + ST_MITER]
    mulsd xmm1, xmm1
    mulsd xmm1, xmm0
    movsd xmm2, [c_two]
    ucomisd xmm2, xmm1
    ja .bevel
    xorpd xmm2, xmm2
    ucomisd xmm2, [rsp + 80]
    je .bevel
    movsd xmm1, [rsp + 80]
    andpd xmm1, [c_abs]
    mulsd xmm1, [rbx + ST_D]
    divsd xmm1, xmm0                ; h = d |cross| / (1 + dot)
    unpcklpd xmm1, xmm1
    movupd xmm2, [rsp + 16]
    mulpd xmm2, xmm1
    movupd xmm3, [rsp]
    addpd xmm3, xmm12
    addpd xmm3, xmm2                ; miter point
    movapd xmm0, xmm10
    movapd xmm1, xmm3
    movapd xmm14, xmm3
    call st_emit
    movapd xmm0, xmm14
    movapd xmm1, xmm11
    add rsp, 136
    jmp st_emit
.bevel:
    movapd xmm0, xmm10
    movapd xmm1, xmm11
    add rsp, 136
    jmp st_emit
.round:
    movsd xmm0, [rsp + 80]
    andpd xmm0, [c_abs]
    movsd xmm1, [rsp + 88]
    call st_atan2                   ; turn angle
    movapd xmm3, xmm0
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 32]
    movupd xmm2, [rsp + 48]
    add rsp, 136
    jmp st_arc
; eax = 0 left turn (inner side +n), 1 right turn (inner side -n); xmm4 =
; na, xmm5 = nb, xmm9 = p -> [frame + 112] = the inner offset lines'
; intersection p +- na + s ta = p +- nb + u tb when both adjacent segments
; are lines and -len_a <= s <= 0 <= u <= len_b, else p.  With c = cross(ta,
; tb) and dn = +-(nb - na): s = cross(dn, tb) / c, u = cross(dn, ta) / c.
; Clobbers xmm0-xmm3, xmm6-xmm8, xmm10, xmm11.
.inner_point:
    movupd [rsp + 8 + 112], xmm9
    cmp dword [rbx + ST_JA_LINE], 0
    je .ip_out
    cmp dword [rbx + ST_JB_LINE], 0
    je .ip_out
    movsd xmm11, [rsp + 8 + 80]     ; c
    movapd xmm10, xmm11
    andpd xmm10, [c_abs]
    ucomisd xmm10, [c_1e9]          ; |sin turn| below: pivot
    jb .ip_out
    movapd xmm6, xmm5
    subpd xmm6, xmm4                ; nb - na
    test eax, eax
    jz .ip_sign
    xorpd xmm6, [c_neg_both]
.ip_sign:
    movupd xmm0, [rsp + 8 + 96]     ; tb
    vcross xmm7, xmm6, xmm0, xmm8
    divsd xmm7, xmm11               ; s
    movupd xmm0, [rsp + 8 + 16]     ; ta
    vcross xmm3, xmm6, xmm0, xmm8
    divsd xmm3, xmm11               ; u
    xorpd xmm8, xmm8
    ucomisd xmm7, xmm8
    jp .ip_out
    ja .ip_out                      ; s > 0
    ucomisd xmm3, xmm8
    jp .ip_out
    jb .ip_out                      ; u < 0
    ; -s <= |p - start_a|, u <= |end_b - p|
    movupd xmm0, [rbx + ST_JA_P]
    subpd xmm0, xmm9
    vdot xmm1, xmm0, xmm0, xmm2
    sqrtsd xmm1, xmm1
    movapd xmm2, xmm7
    xorpd xmm2, [c_neg_lo]
    ucomisd xmm2, xmm1
    ja .ip_out
    movupd xmm0, [rbx + ST_JB_P]
    subpd xmm0, xmm9
    vdot xmm1, xmm0, xmm0, xmm2
    sqrtsd xmm1, xmm1
    ucomisd xmm3, xmm1
    ja .ip_out
    ; I = p +- na + s ta
    movupd xmm0, [rsp + 8 + 16]
    unpcklpd xmm7, xmm7
    mulpd xmm0, xmm7
    addpd xmm0, xmm9
    test eax, eax
    jnz .ip_right
    addpd xmm0, xmm4
    jmp .ip_store
.ip_right:
    subpd xmm0, xmm4
.ip_store:
    movupd [rsp + 8 + 112], xmm0
.ip_out:
    ret

; ======================================================= Euler spirals ==
; st_cubic_params: rdi = CP out, xmm0 = p0, xmm1 = p1, xmm2 = q0, xmm3 = q1
; (end derivatives / 3), xmm4 = parameter span.  Tangent angles against
; the chord and the estimated Frechet distance of the geometric Hermite
; Euler spiral (vello CubicParams::from_points_derivs).
st_cubic_params:
    push r12
    sub rsp, 144
    mov r12, rdi
    subpd xmm1, xmm0
    movupd [rsp], xmm1              ; chord
    movupd [rsp + 16], xmm2         ; q0
    movupd [rsp + 32], xmm3         ; q1
    movsd [rsp + 48], xmm4          ; dt
    vdot xmm5, xmm1, xmm1, xmm6
    ucomisd xmm5, [c_1e12]
    jae .regular
    ; chord below 1e-6: a straight piece; conservative error from the
    ; derivatives (empirical vello bound)
    vdot xmm6, xmm2, xmm2, xmm7
    vdot xmm8, xmm3, xmm3, xmm7
    addsd xmm6, xmm8
    mulsd xmm6, [c_nine_32]
    sqrtsd xmm6, xmm6
    mulsd xmm6, xmm4
    xorpd xmm0, xmm0
    movsd [r12 + CP_TH0], xmm0
    movsd [r12 + CP_TH1], xmm0
    movsd xmm0, [c_1e6]
    movsd [r12 + CP_CHORD], xmm0
    movsd [r12 + CP_ERR], xmm6
    mov dword [r12 + CP_DEGEN], 1
    jmp .out
.regular:
    mov dword [r12 + CP_DEGEN], 0
    sqrtsd xmm6, xmm5
    movsd [rsp + 56], xmm6          ; chord length
    movsd xmm7, xmm4
    divsd xmm7, xmm5
    movsd [rsp + 64], xmm7          ; scale = dt / chord^2
    ; h0 = (q0 . c, c x q0)
    vdot xmm8, xmm2, xmm1, xmm9
    vcross xmm10, xmm1, xmm2, xmm9
    movapd xmm11, xmm8
    mulsd xmm11, xmm8
    movapd xmm12, xmm10
    mulsd xmm12, xmm10
    addsd xmm11, xmm12
    sqrtsd xmm11, xmm11
    mulsd xmm11, xmm7
    movsd [rsp + 80], xmm11         ; d0
    ; h1 = (q1 . c, q1 x c)
    vdot xmm12, xmm3, xmm1, xmm9
    vcross xmm13, xmm3, xmm1, xmm9
    movapd xmm14, xmm12
    mulsd xmm14, xmm12
    movapd xmm15, xmm13
    mulsd xmm15, xmm13
    addsd xmm14, xmm15
    sqrtsd xmm14, xmm14
    mulsd xmm14, xmm7
    movsd [rsp + 96], xmm14         ; d1
    movsd [rsp + 104], xmm12        ; h1.x
    movsd [rsp + 112], xmm13        ; h1.y
    movapd xmm0, xmm10
    movapd xmm1, xmm8
    call st_atan2
    movsd [rsp + 72], xmm0          ; th0
    movsd xmm0, [rsp + 112]
    movsd xmm1, [rsp + 104]
    call st_atan2
    movsd [rsp + 88], xmm0          ; th1
    movsd xmm0, [rsp + 72]
    call st_sincos
    movsd [rsp + 120], xmm0         ; s0
    movsd [rsp + 104], xmm1         ; c0
    movsd xmm0, [rsp + 88]
    call st_sincos
    movsd [rsp + 128], xmm0         ; s1
    movsd [rsp + 112], xmm1         ; c1
    movsd xmm0, [rsp + 104]
    mulsd xmm0, xmm1
    xorpd xmm2, xmm2
    ucomisd xmm2, xmm0
    jbe .estimate
    movsd xmm15, [c_two]            ; tangents on both sides of the chord
    jmp .scaled
.estimate:
    movsd xmm0, [rsp + 104]
    addsd xmm0, [c_one]
    maxsd xmm0, [c_1e9]
    movsd xmm2, [c_two_thirds]
    divsd xmm2, xmm0                ; e0
    movsd xmm0, [rsp + 112]
    addsd xmm0, [c_one]
    maxsd xmm0, [c_1e9]
    movsd xmm3, [c_two_thirds]
    divsd xmm3, xmm0                ; e1
    movsd xmm4, [rsp + 104]
    mulsd xmm4, [rsp + 128]
    movsd xmm5, [rsp + 112]
    mulsd xmm5, [rsp + 120]
    addsd xmm4, xmm5                ; s01 = c0 s1 + c1 s0
    ; amin = 0.15 (2 e0 s0 + 2 e1 s1 - e0 e1 s01)
    movapd xmm5, xmm2
    addsd xmm5, xmm5
    mulsd xmm5, [rsp + 120]
    movapd xmm6, xmm3
    addsd xmm6, xmm6
    mulsd xmm6, [rsp + 128]
    addsd xmm5, xmm6
    movapd xmm6, xmm2
    mulsd xmm6, xmm3
    mulsd xmm6, xmm4
    subsd xmm5, xmm6
    mulsd xmm5, [c_0_15]
    ; a = 0.15 (2 d0 s0 + 2 d1 s1 - d0 d1 s01)
    movsd xmm6, [rsp + 80]
    addsd xmm6, xmm6
    mulsd xmm6, [rsp + 120]
    movsd xmm7, [rsp + 96]
    addsd xmm7, xmm7
    mulsd xmm7, [rsp + 128]
    addsd xmm6, xmm7
    movsd xmm7, [rsp + 80]
    mulsd xmm7, [rsp + 96]
    mulsd xmm7, xmm4
    subsd xmm6, xmm7
    mulsd xmm6, [c_0_15]
    subsd xmm6, xmm5
    andpd xmm6, [c_abs]             ; aerr
    movsd xmm7, [rsp + 72]
    addsd xmm7, [rsp + 88]
    andpd xmm7, [c_abs]             ; symm
    movsd xmm8, [rsp + 72]
    subsd xmm8, [rsp + 88]
    andpd xmm8, [c_abs]             ; asymm
    movsd xmm9, [rsp + 80]
    subsd xmm9, xmm2
    mulsd xmm9, xmm9
    movsd xmm10, [rsp + 96]
    subsd xmm10, xmm3
    mulsd xmm10, xmm10
    addsd xmm9, xmm10
    sqrtsd xmm9, xmm9               ; dist
    movapd xmm10, xmm7
    mulsd xmm10, xmm7               ; symm^2
    movapd xmm11, xmm10
    mulsd xmm11, xmm10
    mulsd xmm11, xmm7
    mulsd xmm11, [c_4_625e6]        ; 4.625e-6 symm^5
    movsd xmm12, [c_7_5e3]
    mulsd xmm12, xmm8
    mulsd xmm12, xmm10
    addsd xmm11, xmm12              ; ctr
    movsd xmm15, [c_1_55]
    mulsd xmm15, xmm6
    addsd xmm15, xmm11
    movsd xmm12, [c_5e3]
    mulsd xmm12, xmm7
    mulsd xmm12, xmm9
    addsd xmm15, xmm12
    movsd xmm12, [c_7e2]
    mulsd xmm12, xmm8
    mulsd xmm12, xmm9
    addsd xmm15, xmm12
.scaled:
    mulsd xmm15, [rsp + 56]
    movsd [r12 + CP_ERR], xmm15
    movsd xmm0, [rsp + 72]
    movsd [r12 + CP_TH0], xmm0
    movsd xmm0, [rsp + 88]
    movsd [r12 + CP_TH1], xmm0
    movsd xmm0, [rsp + 56]
    movsd [r12 + CP_CHORD], xmm0
.out:
    add rsp, 144
    pop r12
    ret

; st_es_from_angles: rdi = ES, xmm0 = th0, xmm1 = th1 -> TH0, K0, K1, CH
; (vello EulerParams::from_angles polynomial fits).  Clobbers xmm0-xmm7.
st_es_from_angles:
    movsd [rdi + ES_TH0], xmm0
    movapd xmm2, xmm0
    addsd xmm2, xmm1                ; k0
    movsd [rdi + ES_K0], xmm2
    subsd xmm1, xmm0                ; dth
    movapd xmm3, xmm1
    mulsd xmm3, xmm1                ; d2
    movapd xmm4, xmm2
    mulsd xmm4, xmm2                ; k2
    movapd xmm5, xmm3
    mulsd xmm5, xmm3                ; d2^2
    ; a = 6 - d2/70 - d2^2/10780 + d2^3 2.769e-7 + (b + c k2) k2
    movsd xmm0, [c_six]
    movapd xmm6, xmm3
    mulsd xmm6, [c_inv70]
    subsd xmm0, xmm6
    movapd xmm6, xmm5
    mulsd xmm6, [c_inv10780]
    subsd xmm0, xmm6
    movapd xmm6, xmm5
    mulsd xmm6, xmm3
    mulsd xmm6, [c_ep_a3]
    addsd xmm0, xmm6
    movapd xmm6, xmm3
    mulsd xmm6, [c_inv4200]
    subsd xmm6, [c_0_1]
    movapd xmm7, xmm5
    mulsd xmm7, [c_ep_b2]
    addsd xmm6, xmm7                ; b
    movapd xmm7, xmm3
    mulsd xmm7, [c_ep_c1]
    subsd xmm7, [c_inv1400]
    movapd xmm2, xmm4
    mulsd xmm2, [c_ep_c2]
    subsd xmm7, xmm2                ; c
    mulsd xmm7, xmm4
    addsd xmm7, xmm6
    mulsd xmm7, xmm4
    addsd xmm0, xmm7
    mulsd xmm0, xmm1
    movsd [rdi + ES_K1], xmm0
    ; ch = 1 - d2/40 + d2^2 3.42e-4 - d2^3 1.93e-6 + (b + c k2) k2
    movsd xmm0, [c_one]
    movapd xmm6, xmm3
    mulsd xmm6, [c_inv40]
    subsd xmm0, xmm6
    movapd xmm6, xmm5
    mulsd xmm6, [c_ep_ch2]
    addsd xmm0, xmm6
    movapd xmm6, xmm5
    mulsd xmm6, xmm3
    mulsd xmm6, [c_ep_ch3]
    subsd xmm0, xmm6
    movapd xmm6, xmm3
    mulsd xmm6, [c_ep_hb1]
    subsd xmm6, [c_inv24]
    movapd xmm7, xmm5
    mulsd xmm7, [c_ep_hb2]
    subsd xmm6, xmm7                ; b
    movsd xmm7, [c_inv1920]
    movapd xmm2, xmm3
    mulsd xmm2, [c_ep_hc1]
    subsd xmm7, xmm2
    movapd xmm2, xmm4
    mulsd xmm2, [c_ep_hc2]
    subsd xmm7, xmm2                ; c
    mulsd xmm7, xmm4
    addsd xmm7, xmm6
    mulsd xmm7, xmm4
    addsd xmm0, xmm7
    movsd [rdi + ES_CH], xmm0
    ret

; st_integ10: xmm0 = k0, xmm1 = k1 -> xmm0 = u, xmm1 = v: the 10th-order
; polynomial integral of the Euler spiral (vello integ_euler_10).
; Clobbers xmm0-xmm15.
st_integ10:
    mulsd xmm1, [c_half]            ; t1_2
    movapd xmm2, xmm0
    mulsd xmm2, xmm0                ; t2_2
    movapd xmm3, xmm0
    mulsd xmm3, xmm1
    addsd xmm3, xmm3                ; t2_3
    movapd xmm4, xmm1
    mulsd xmm4, xmm1                ; t2_4
    movapd xmm5, xmm2
    mulsd xmm5, xmm2                ; t4_4
    movapd xmm6, xmm2
    mulsd xmm6, xmm3
    addsd xmm6, xmm6                ; t4_5
    movapd xmm7, xmm2
    mulsd xmm7, xmm4
    addsd xmm7, xmm7
    movapd xmm8, xmm3
    mulsd xmm8, xmm3
    addsd xmm7, xmm8                ; t4_6
    movapd xmm8, xmm3
    mulsd xmm8, xmm4
    addsd xmm8, xmm8                ; t4_7
    movapd xmm9, xmm4
    mulsd xmm9, xmm4                ; t4_8
    movapd xmm10, xmm5
    mulsd xmm10, xmm2               ; t6_6
    ; u
    movapd xmm11, xmm2
    mulsd xmm11, [c_inv24]
    movapd xmm12, xmm4
    mulsd xmm12, [c_inv160]
    addsd xmm11, xmm12
    movsd xmm12, [c_one]
    subsd xmm12, xmm11
    movapd xmm11, xmm5
    mulsd xmm11, [c_inv1920]
    movapd xmm13, xmm7
    mulsd xmm13, [c_inv10752]
    addsd xmm11, xmm13
    movapd xmm13, xmm9
    mulsd xmm13, [c_inv55296]
    addsd xmm11, xmm13
    addsd xmm12, xmm11
    movapd xmm13, xmm5
    mulsd xmm13, xmm4
    movapd xmm14, xmm6
    mulsd xmm14, xmm3
    addsd xmm13, xmm14
    movapd xmm14, xmm7
    mulsd xmm14, xmm2
    addsd xmm13, xmm14              ; t6_8
    movapd xmm11, xmm10
    mulsd xmm11, [c_inv322560]
    mulsd xmm13, [c_inv1658880]
    addsd xmm11, xmm13
    subsd xmm12, xmm11
    movapd xmm11, xmm10
    mulsd xmm11, xmm2               ; t8_8
    mulsd xmm11, [c_inv92897280]
    addsd xmm12, xmm11              ; u
    ; v
    movapd xmm13, xmm2
    mulsd xmm13, xmm1
    movapd xmm14, xmm3
    mulsd xmm14, xmm0
    addsd xmm13, xmm14              ; t3_4
    movapd xmm14, xmm4
    mulsd xmm14, xmm1               ; t3_6
    mulsd xmm13, [c_inv480]
    mulsd xmm14, [c_inv2688]
    addsd xmm13, xmm14
    movapd xmm15, xmm1
    mulsd xmm15, [c_inv12]
    subsd xmm15, xmm13
    movapd xmm13, xmm5
    mulsd xmm13, xmm1
    movapd xmm14, xmm6
    mulsd xmm14, xmm0
    addsd xmm13, xmm14              ; t5_6
    mulsd xmm13, [c_inv53760]
    movapd xmm14, xmm7
    mulsd xmm14, xmm1
    mulsd xmm8, xmm0
    addsd xmm14, xmm8               ; t5_8
    mulsd xmm14, [c_inv276480]
    addsd xmm13, xmm14
    addsd xmm15, xmm13
    movapd xmm13, xmm5
    mulsd xmm13, xmm3
    mulsd xmm6, xmm2
    addsd xmm13, xmm6               ; t6_7
    mulsd xmm10, xmm1
    mulsd xmm13, xmm0
    addsd xmm10, xmm13              ; t7_8
    mulsd xmm10, [c_inv11612160]
    subsd xmm15, xmm10              ; v
    movapd xmm0, xmm12
    movapd xmm1, xmm15
    ret

; es_th: xmm0 = t -> xmm0 = tangent angle (k0 + k1 (t - 1) / 2) t - th0 of
; the spiral at r12.  Clobbers xmm1.
macro es_th {
    movapd xmm1, xmm0
    subsd xmm1, [c_one]
    mulsd xmm1, [r12 + ES_K1]
    mulsd xmm1, [c_half]
    addsd xmm1, [r12 + ES_K0]
    mulsd xmm1, xmm0
    subsd xmm1, [r12 + ES_TH0]
    movapd xmm0, xmm1
}

; st_es_eval: rsi = ES, xmm0 = t, xmm1 = offset / chord -> xmm0 = point of
; the parallel curve at spiral parameter t.  Clobbers xmm0-xmm15, rax, rcx.
st_es_eval:
    push r12
    sub rsp, 96
    mov r12, rsi
    movsd [rsp], xmm0               ; t
    movsd [rsp + 8], xmm1           ; offset
    movsd xmm2, [c_half]
    mulsd xmm2, xmm0
    subsd xmm2, [c_half]
    mulsd xmm2, [r12 + ES_K1]
    addsd xmm2, [r12 + ES_K0]
    mulsd xmm2, xmm0
    movsd xmm3, [r12 + ES_K1]
    mulsd xmm3, xmm0
    mulsd xmm3, xmm0
    movapd xmm0, xmm2
    movapd xmm1, xmm3
    call st_integ10
    movsd [rsp + 16], xmm0          ; u
    movsd [rsp + 24], xmm1          ; v
    movsd xmm0, [rsp]
    mulsd xmm0, [c_half]
    es_th
    call st_sincos
    movsd xmm2, [rsp]
    divsd xmm2, [r12 + ES_CH]
    mulsd xmm0, xmm2                ; sn
    mulsd xmm1, xmm2                ; cs
    movsd xmm3, [rsp + 16]
    mulsd xmm3, xmm1
    movsd xmm4, [rsp + 24]
    mulsd xmm4, xmm0
    subsd xmm3, xmm4                ; x = u cs - v sn
    movsd xmm4, [rsp + 24]
    xorpd xmm4, [c_neg_lo]
    mulsd xmm4, xmm1
    movsd xmm5, [rsp + 16]
    mulsd xmm5, xmm0
    subsd xmm4, xmm5                ; y = -v cs - u sn
    movsd [rsp + 32], xmm3
    movsd [rsp + 40], xmm4
    movsd xmm0, [rsp]
    es_th
    call st_sincos
    movsd xmm2, [rsp + 8]
    mulsd xmm0, xmm2
    addsd xmm0, [rsp + 32]          ; x + off sin th
    mulsd xmm1, xmm2
    addsd xmm1, [rsp + 40]          ; y + off cos th
    unpcklpd xmm0, xmm0
    unpcklpd xmm1, xmm1
    movupd xmm2, [r12 + ES_P1]
    movupd xmm3, [r12 + ES_P0]
    subpd xmm2, xmm3                ; chord vector
    vperp xmm4, xmm2
    mulpd xmm2, xmm0
    mulpd xmm4, xmm1
    addpd xmm2, xmm4
    addpd xmm2, xmm3
    movapd xmm0, xmm2
    add rsp, 96
    pop r12
    ret

; st_espc_int: xmm0 = x -> approximate integral of the ESPC integrand
; (odd).  Clobbers rax, rcx, xmm0-xmm8.
st_espc_int:
    sub rsp, 24
    movsd [rsp], xmm0
    andpd xmm0, [c_abs]             ; y
    ucomisd xmm0, [c_break1]
    jae .b2
    mulsd xmm0, [c_sin_scale]
    call f64_sin
    mulsd xmm0, [c_inv_sin_scale]
    jmp .sign
.b2:
    ucomisd xmm0, [c_break2]
    jae .b3
    subsd xmm0, [c_one]
    movapd xmm1, xmm0
    andpd xmm1, [c_abs]
    sqrtsd xmm1, xmm1
    mulsd xmm0, [c_sqrt8_3]
    mulsd xmm0, xmm1
    addsd xmm0, [c_quarter_pi]
    jmp .sign
.b3:
    ucomisd xmm0, [c_break3]
    jae .b4
    movsd xmm1, [c_qa1]
    mulsd xmm1, xmm0
    mulsd xmm1, xmm0
    movsd xmm2, [c_qb1]
    mulsd xmm2, xmm0
    addsd xmm1, xmm2
    addsd xmm1, [c_qc1]
    movapd xmm0, xmm1
    jmp .sign
.b4:
    movsd xmm1, [c_qa2]
    mulsd xmm1, xmm0
    mulsd xmm1, xmm0
    movsd xmm2, [c_qb2]
    mulsd xmm2, xmm0
    addsd xmm1, xmm2
    addsd xmm1, [c_qc2]
    movapd xmm0, xmm1
.sign:
    andpd xmm0, [c_abs]
    mov rax, [rsp]
    test rax, rax
    jns .done
    xorpd xmm0, [c_neg_lo]
.done:
    add rsp, 24
    ret

; st_espc_inv: xmm0 = x -> inverse of st_espc_int.  Clobbers rax, rcx,
; rdx, xmm0-xmm8.
st_espc_inv:
    sub rsp, 24
    movsd [rsp], xmm0
    andpd xmm0, [c_abs]             ; y
    ucomisd xmm0, [c_ibreak1]
    jae .b2
    mulsd xmm0, [c_sin_scale]       ; asin z = atan2(z, sqrt(1 - z^2))
    movapd xmm1, xmm0
    mulsd xmm1, xmm0
    movsd xmm2, [c_one]
    subsd xmm2, xmm1
    sqrtsd xmm1, xmm2
    call st_atan2
    mulsd xmm0, [c_inv_sin_scale]
    jmp .sign
.b2:
    ucomisd xmm0, [c_ibreak2]
    jae .b3
    subsd xmm0, [c_quarter_pi]      ; b
    movsd [rsp + 8], xmm0
    andpd xmm0, [c_abs]
    call st_cbrt
    mulsd xmm0, xmm0                ; |b|^(2/3)
    mov rax, [rsp + 8]
    test rax, rax
    jns .b2_pos
    xorpd xmm0, [c_neg_lo]
.b2_pos:
    mulsd xmm0, [c_cbrt_9_8]
    addsd xmm0, [c_one]
    jmp .sign
.b3:
    ucomisd xmm0, [c_ibreak3]
    jae .b4
    mulsd xmm0, [c_q1_inv]
    addsd xmm0, [c_q1_base]
    sqrtsd xmm0, xmm0
    subsd xmm0, [c_q1_b]
    jmp .sign
.b4:
    mulsd xmm0, [c_q2_inv]
    addsd xmm0, [c_q2_base]
    sqrtsd xmm0, xmm0
    subsd xmm0, [c_q2_b]
.sign:
    andpd xmm0, [c_abs]
    mov rax, [rsp]
    test rax, rax
    jns .done
    xorpd xmm0, [c_neg_lo]
.done:
    add rsp, 24
    ret

; st_es_side: rsi = ES, rdi = running point (in/out), xmm0 = signed offset
; (+d left, -d right), xmm1 = exact end point, edx = 1 when the spiral ends
; the cubic.  Flattens the parallel curve with the ESPC spacing; the left
; side runs forward, the right side backward.
st_es_side:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov r14, rsi
    mov r15, rdi
    movsd [rsp], xmm0               ; offset
    movupd [rsp + 8], xmm1          ; end point
    mov [rsp + 24], edx             ; last
    movsd xmm2, [r14 + ES_K1]
    movsd [rsp + 40], xmm2          ; k1
    movsd xmm3, [r14 + ES_K0]
    movapd xmm4, xmm2
    mulsd xmm4, [c_half]
    subsd xmm3, xmm4
    movsd [rsp + 32], xmm3          ; k0 = K0 - K1 / 2
    divsd xmm0, [r14 + ES_CHORD]
    movsd [rsp + 48], xmm0          ; normalised offset
    mulsd xmm0, [r14 + ES_CH]
    movsd [rsp + 56], xmm0          ; ds
    ; scale = sqrt(1/8) sqrt(chord / (ch htol))
    movsd xmm1, [r14 + ES_CH]
    mulsd xmm1, [rbx + ST_HTOL]
    movsd xmm4, [r14 + ES_CHORD]
    divsd xmm4, xmm1
    sqrtsd xmm4, xmm4
    mulsd xmm4, [c_sqrt_half]
    mulsd xmm4, [c_half]
    movsd [rsp + 64], xmm4
    movapd xmm5, xmm2
    andpd xmm5, [c_abs]
    ucomisd xmm5, [c_1e3]
    jae .k1_large
    ; low k1: a circular arc, uniform spacing
    mov dword [rsp + 104], 1
    movsd xmm5, xmm2
    mulsd xmm5, [c_half]
    addsd xmm5, xmm3                ; k
    movapd xmm6, xmm5
    mulsd xmm6, xmm0
    addsd xmm6, [c_one]
    mulsd xmm6, xmm5
    andpd xmm6, [c_abs]
    sqrtsd xmm6, xmm6
    jmp .count
.k1_large:
    movapd xmm5, xmm0
    andpd xmm5, [c_abs]
    ucomisd xmm5, [c_1e3]
    jae .general
    ; low offset: the spiral's own integral of sqrt|k|
    mov dword [rsp + 104], 2
    movsd [rsp + 72], xmm2          ; a = k1
    movsd [rsp + 80], xmm3          ; b = k0
    movapd xmm6, xmm3
    andpd xmm6, [c_abs]
    sqrtsd xmm6, xmm6
    mulsd xmm6, xmm3                ; int0 = b sqrt|b|
    movsd [rsp + 96], xmm6
    movapd xmm7, xmm2
    addsd xmm7, xmm3
    movapd xmm8, xmm7
    andpd xmm8, [c_abs]
    sqrtsd xmm8, xmm8
    mulsd xmm7, xmm8                ; int1
    subsd xmm7, xmm6
    movsd [rsp + 88], xmm7          ; integral
    movsd xmm6, [c_two_thirds]
    mulsd xmm6, xmm7
    divsd xmm6, xmm2
    jmp .count
.general:
    mov dword [rsp + 104], 0
    movapd xmm6, xmm0
    mulsd xmm6, [c_two]
    xorpd xmm6, [c_neg_lo]
    movapd xmm7, xmm6
    mulsd xmm6, xmm2                ; a = -2 ds k1
    movsd [rsp + 72], xmm6
    mulsd xmm7, xmm3
    subsd xmm7, [c_one]             ; b = -1 - 2 ds k0
    movsd [rsp + 80], xmm7
    movapd xmm0, xmm7
    call st_espc_int
    movsd [rsp + 96], xmm0          ; int0
    movsd xmm0, [rsp + 72]
    addsd xmm0, [rsp + 80]
    call st_espc_int
    subsd xmm0, [rsp + 96]
    movsd [rsp + 88], xmm0          ; integral
    ; integrand at the peak curvature k0 - k1 b / a
    movsd xmm1, [rsp + 40]
    mulsd xmm1, [rsp + 80]
    divsd xmm1, [rsp + 72]
    movsd xmm2, [rsp + 32]
    subsd xmm2, xmm1                ; kp
    movapd xmm3, xmm2
    mulsd xmm3, [rsp + 56]
    addsd xmm3, [c_one]
    mulsd xmm3, xmm2
    andpd xmm3, [c_abs]
    sqrtsd xmm3, xmm3
    movapd xmm6, xmm0
    mulsd xmm6, xmm3
    divsd xmm6, [rsp + 72]
.count:
    movapd xmm0, xmm6
    mulsd xmm0, [rsp + 64]
    call st_count
    mov r13, rax                    ; n
    cvtsi2sd xmm0, rax
    movsd [rsp + 112], xmm0
    xor r12d, r12d
.line:
    cmp r12, r13
    jae .done
    lea rax, [r12 + 1]
    cmp rax, r13
    jne .interior
    cmp dword [rsp + 24], 0
    je .interior
    movupd xmm0, [rsp + 8]          ; the exact end point
    jmp .emit
.interior:
    cvtsi2sd xmm0, rax
    divsd xmm0, [rsp + 112]         ; t
    mov eax, [rsp + 104]
    cmp eax, 1
    je .eval
    movsd [rsp + 120], xmm0
    cmp eax, 2
    je .low_dist
    mulsd xmm0, [rsp + 88]
    addsd xmm0, [rsp + 96]
    call st_espc_inv
    jmp .param
.low_dist:
    mulsd xmm0, [rsp + 88]
    addsd xmm0, [rsp + 96]
    call st_cbrt
    movapd xmm1, xmm0
    andpd xmm1, [c_abs]
    mulsd xmm0, xmm1                ; c |c|
.param:
    subsd xmm0, [rsp + 80]
    divsd xmm0, [rsp + 72]
.eval:
    mov rsi, r14
    movsd xmm1, [rsp + 48]
    call st_es_eval
.emit:
    movupd [rsp + 128], xmm0        ; q
    movupd xmm1, [r15]
    movupd [r15], xmm0
    xorpd xmm2, xmm2
    ucomisd xmm2, [rsp]
    jbe .forward
    movapd xmm2, xmm0               ; right side: q -> previous
    movapd xmm0, xmm2
    jmp .put
.forward:
    movapd xmm2, xmm0               ; left side: previous -> q
    movapd xmm0, xmm1
    movapd xmm1, xmm2
.put:
    call st_emit
    inc r12
    jmp .line
.done:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; st_tri: xmm0, xmm1, xmm2 -> the triangle with the outline's orientation.
; Clobbers xmm0-xmm10.
st_tri:
    movapd xmm4, xmm0
    movapd xmm5, xmm1
    movapd xmm6, xmm2
    movapd xmm7, xmm5
    subpd xmm7, xmm4
    movapd xmm8, xmm6
    subpd xmm8, xmm4
    vcross xmm9, xmm7, xmm8, xmm10
    xorpd xmm10, xmm10
    ucomisd xmm9, xmm10
    jbe .keep
    movapd xmm7, xmm5
    movapd xmm5, xmm6
    movapd xmm6, xmm7
.keep:
    movapd xmm0, xmm4
    movapd xmm1, xmm5
    call st_emit
    movapd xmm0, xmm5
    movapd xmm1, xmm6
    call st_emit
    movapd xmm0, xmm6
    movapd xmm1, xmm4
    jmp st_emit

; st_es_fold: rsi = ES, rdi = left running point, rdx = right running point,
; ecx = last, xmm0 = exact left end, xmm1 = exact right end.  The spiral's
; sweep where the inner parallel curve folds: both sides at shared samples,
; each step a quad or the two triangles about the normals' crossing, plus
; the two normal edges that cancel the neighbouring loops' shared edges.
st_es_fold:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 152
    mov r14, rsi
    mov r15, rdi
    mov [rsp], rdx                  ; right point pointer
    mov [rsp + 8], ecx              ; last
    movupd [rsp + 16], xmm0         ; exact left end
    movupd [rsp + 32], xmm1         ; exact right end
    movsd xmm0, [rbx + ST_D]
    divsd xmm0, [r14 + ES_CHORD]
    movsd [rsp + 48], xmm0          ; normalised offset
    ; n = (chord / ch) sqrt(km (1 + km d) / (8 htol)),
    ; km = max |curvature| = max(|K0 - K1/2|, |K0 + K1/2|) ch / chord
    movsd xmm1, [r14 + ES_K1]
    mulsd xmm1, [c_half]
    movsd xmm2, [r14 + ES_K0]
    movapd xmm3, xmm2
    subsd xmm2, xmm1
    addsd xmm3, xmm1
    andpd xmm2, [c_abs]
    andpd xmm3, [c_abs]
    maxsd xmm2, xmm3
    mulsd xmm2, [r14 + ES_CH]
    divsd xmm2, [r14 + ES_CHORD]    ; km
    movapd xmm3, xmm2
    mulsd xmm3, [rbx + ST_D]
    addsd xmm3, [c_one]
    mulsd xmm3, xmm2
    movsd xmm4, [rbx + ST_HTOL]
    mulsd xmm4, [c_four]
    addsd xmm4, xmm4
    divsd xmm3, xmm4
    sqrtsd xmm3, xmm3
    mulsd xmm3, [r14 + ES_CHORD]
    divsd xmm3, [r14 + ES_CH]
    movapd xmm0, xmm3
    call st_count
    mov r13, rax
    cvtsi2sd xmm0, rax
    movsd [rsp + 56], xmm0
    movupd xmm0, [r15]              ; L0
    mov rax, [rsp]
    movupd xmm1, [rax]              ; R0
    movupd [rsp + 64], xmm0
    movupd [rsp + 80], xmm1
    call st_emit                    ; L0 -> R0
    mov r12d, 1
.step:
    cmp r12, r13
    jne .sample
    cmp dword [rsp + 8], 0
    je .sample
    movupd xmm0, [rsp + 16]
    movupd [rsp + 96], xmm0
    movupd xmm0, [rsp + 32]
    movupd [rsp + 112], xmm0
    jmp .piece
.sample:
    cvtsi2sd xmm0, r12
    divsd xmm0, [rsp + 56]
    movsd [rsp + 128], xmm0
    mov rsi, r14
    movsd xmm1, [rsp + 48]
    call st_es_eval
    movupd [rsp + 96], xmm0         ; L1
    movsd xmm0, [rsp + 128]
    mov rsi, r14
    movsd xmm1, [rsp + 48]
    xorpd xmm1, [c_neg_lo]
    call st_es_eval
    movupd [rsp + 112], xmm0        ; R1
.piece:
    movupd xmm0, [rsp + 64]         ; L0
    movupd xmm1, [rsp + 80]         ; R0
    movupd xmm2, [rsp + 96]         ; L1
    movupd xmm3, [rsp + 112]        ; R1
    movapd xmm4, xmm0
    subpd xmm4, xmm1                ; n0 = L0 - R0
    movapd xmm5, xmm2
    subpd xmm5, xmm3                ; n1 = L1 - R1
    vcross xmm6, xmm4, xmm5, xmm7
    xorpd xmm7, xmm7
    ucomisd xmm6, xmm7
    jne .crossing
    jp .crossing
    jmp .quad
.crossing:
    movapd xmm8, xmm3
    subpd xmm8, xmm1                ; R1 - R0
    vcross xmm9, xmm8, xmm5, xmm7
    divsd xmm9, xmm6                ; u: crossing at R0 + u n0
    xorpd xmm7, xmm7
    ucomisd xmm9, xmm7
    jbe .quad
    ucomisd xmm9, [c_one]
    jae .quad
    unpcklpd xmm9, xmm9
    mulpd xmm4, xmm9
    addpd xmm4, xmm1                ; X
    movupd [rsp + 136], xmm4
    movapd xmm0, xmm4
    movupd xmm1, [rsp + 64]
    movupd xmm2, [rsp + 96]
    call st_tri                     ; X, L0, L1
    movupd xmm0, [rsp + 136]
    movupd xmm1, [rsp + 80]
    movupd xmm2, [rsp + 112]
    call st_tri                     ; X, R0, R1
    jmp .advance
.quad:
    movupd xmm0, [rsp + 64]
    movupd xmm1, [rsp + 96]
    call st_emit                    ; L0 -> L1
    movupd xmm0, [rsp + 96]
    movupd xmm1, [rsp + 112]
    call st_emit                    ; L1 -> R1
    movupd xmm0, [rsp + 112]
    movupd xmm1, [rsp + 80]
    call st_emit                    ; R1 -> R0
    movupd xmm0, [rsp + 80]
    movupd xmm1, [rsp + 64]
    call st_emit                    ; R0 -> L0
.advance:
    movupd xmm0, [rsp + 96]
    movupd [rsp + 64], xmm0
    movupd xmm0, [rsp + 112]
    movupd [rsp + 80], xmm0
    inc r12
    cmp r12, r13
    jbe .step
    movupd xmm0, [rsp + 80]
    movupd xmm1, [rsp + 64]
    call st_emit                    ; R -> L
    movupd xmm0, [rsp + 64]
    movupd [r15], xmm0
    mov rax, [rsp]
    movupd xmm0, [rsp + 80]
    movupd [rax], xmm0
    add rsp, 152
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; st_sector: xmm0 = centre, xmm1 = from, xmm2 = to, xmm3 = signed turn from
; `from` to `to`: the swept sector with the outline's orientation.
st_sector:
    sub rsp, 72
    movupd [rsp], xmm0
    movupd [rsp + 16], xmm1
    movupd [rsp + 32], xmm2
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    jae .positive
    xorpd xmm3, [c_neg_lo]
    movsd [rsp + 48], xmm3
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 16]
    call st_emit                    ; c -> from
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 16]
    movupd xmm2, [rsp + 32]
    movsd xmm3, [rsp + 48]
    call st_arc                     ; from -> to
    movupd xmm0, [rsp + 32]
    movupd xmm1, [rsp]
    add rsp, 72
    jmp st_emit                     ; to -> c
.positive:
    movsd [rsp + 48], xmm3
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 32]
    call st_emit                    ; c -> to
    movupd xmm0, [rsp]
    movupd xmm1, [rsp + 32]
    movupd xmm2, [rsp + 16]
    movsd xmm3, [rsp + 48]
    call st_arc                     ; to -> from
    movupd xmm0, [rsp + 16]
    movupd xmm1, [rsp]
    add rsp, 72
    jmp st_emit                     ; from -> c

; st_turn: rsi = body frame (BC_* fields), xmm0 = p, xmm1 = q0, xmm2 = q1:
; a piece shorter than a spiral can describe; its normal turns about p from
; q0's to q1's direction (both halves sweep a sector).
BC_CUBIC        = 0     ; qword cubic
BC_ENDL         = 8     ; V
BC_ENDR         = 24    ; V
BC_LPL          = 40    ; V running left point
BC_LPR          = 56    ; V running right point
BC_LAST         = 72    ; u32 the piece ends the cubic
st_turn:
    push r12
    sub rsp, 96
    mov r12, rsi
    movupd [rsp], xmm0              ; p
    movupd [rsp + 16], xmm1         ; q0
    movupd [rsp + 32], xmm2         ; q1
    vcross xmm3, xmm1, xmm2, xmm4
    vdot xmm5, xmm1, xmm2, xmm4
    movapd xmm0, xmm3
    movapd xmm1, xmm5
    call st_atan2
    movsd [rsp + 48], xmm0          ; phi
    cmp dword [r12 + BC_LAST], 0
    je .interior
    movupd xmm0, [r12 + BC_ENDL]
    movupd xmm1, [r12 + BC_ENDR]
    jmp .ends
.interior:
    movupd xmm0, [rsp + 32]
    call st_unit
    vperp xmm1, xmm0
    movsd xmm2, [rbx + ST_D]
    unpcklpd xmm2, xmm2
    mulpd xmm1, xmm2                ; n1
    movupd xmm0, [rsp]
    addpd xmm0, xmm1
    movupd xmm2, [rsp]
    subpd xmm2, xmm1
    movapd xmm1, xmm2
.ends:
    movupd [rsp + 56], xmm0         ; L1
    movupd [rsp + 72], xmm1         ; R1
    movupd xmm0, [r12 + BC_LPL]
    movupd xmm1, [r12 + BC_LPR]
    call st_emit                    ; L0 -> R0
    xorpd xmm0, xmm0
    ucomisd xmm0, [rsp + 48]
    jne .turning
    jp .turning
    movupd xmm0, [r12 + BC_LPL]
    movupd xmm1, [rsp + 56]
    call st_emit
    movupd xmm0, [rsp + 56]
    movupd xmm1, [rsp + 72]
    call st_emit
    movupd xmm0, [rsp + 72]
    movupd xmm1, [r12 + BC_LPR]
    call st_emit
    movupd xmm0, [r12 + BC_LPR]
    movupd xmm1, [r12 + BC_LPL]
    call st_emit
    jmp .close
.turning:
    movupd xmm0, [rsp]
    movupd xmm1, [r12 + BC_LPL]
    movupd xmm2, [rsp + 56]
    movsd xmm3, [rsp + 48]
    call st_sector
    movupd xmm0, [rsp]
    movupd xmm1, [r12 + BC_LPR]
    movupd xmm2, [rsp + 72]
    movsd xmm3, [rsp + 48]
    call st_sector
.close:
    movupd xmm0, [rsp + 72]
    movupd xmm1, [rsp + 56]
    call st_emit                    ; R1 -> L1
    movupd xmm0, [rsp + 56]
    movupd [r12 + BC_LPL], xmm0
    movupd xmm0, [rsp + 72]
    movupd [r12 + BC_LPR], xmm0
    add rsp, 96
    pop r12
    ret

; st_body_curve: rsi = cubic, xmm0 = start normal (d long), xmm1 = end
; normal.  Both sides of the cubic from p0 +- n0 to p3 +- n1.
BC_HTOL         = 80    ; f64
BC_DT           = 88    ; f64 dyadic span
BC_LAST_T       = 96    ; f64
BC_T1           = 104   ; f64
BC_LAST_P       = 112   ; V
BC_LAST_Q       = 128   ; V
BC_P1           = 144   ; V
BC_Q1           = 160   ; V
BC_CP           = 176   ; CP record
BC_ES           = 216   ; ES record
BC_SIZE         = 296
st_body_curve:
    push r12
    push r13
    sub rsp, BC_SIZE
    mov r12, rsp
    mov [r12 + BC_CUBIC], rsi
    movupd xmm2, [rsi]              ; p0
    movupd xmm3, [rsi + 48]         ; p3
    movapd xmm4, xmm3
    addpd xmm4, xmm1
    movupd [r12 + BC_ENDL], xmm4
    subpd xmm3, xmm1
    movupd [r12 + BC_ENDR], xmm3
    movapd xmm4, xmm2
    addpd xmm4, xmm0
    movupd [r12 + BC_LPL], xmm4
    movapd xmm4, xmm2
    subpd xmm4, xmm0
    movupd [r12 + BC_LPR], xmm4
    movupd [r12 + BC_LAST_P], xmm2
    movupd xmm1, [rsi + 16]
    subpd xmm1, xmm2
    vdot xmm4, xmm1, xmm1, xmm5
    ucomisd xmm4, [c_1e12]
    jae .q0_ok
    movsd xmm0, [c_1e6]             ; vanishing start derivative: look ahead
    call st_eval_cubic
.q0_ok:
    movupd [r12 + BC_LAST_Q], xmm1
    xor r13d, r13d                  ; dyadic numerator t0u
    movsd xmm0, [c_one]
    movsd [r12 + BC_DT], xmm0
    xorpd xmm0, xmm0
    movsd [r12 + BC_LAST_T], xmm0
.piece:
    cvtsi2sd xmm0, r13
    mulsd xmm0, [r12 + BC_DT]       ; t0
    ucomisd xmm0, [c_one]
    je .done
    addsd xmm0, [r12 + BC_DT]
    movsd [r12 + BC_T1], xmm0
    mov rsi, [r12 + BC_CUBIC]
    call st_eval_cubic
    movupd [r12 + BC_P1], xmm0
    movupd [r12 + BC_Q1], xmm1
    vdot xmm2, xmm1, xmm1, xmm3
    ucomisd xmm2, [c_1e12]
    jae .q1_ok
    ; vanishing derivative (cusp at the piece end): sample just before
    movsd xmm0, [r12 + BC_T1]
    subsd xmm0, [c_1e6]
    mov rsi, [r12 + BC_CUBIC]
    call st_eval_cubic
    movupd [r12 + BC_Q1], xmm1
    movsd xmm2, [r12 + BC_T1]
    ucomisd xmm2, [c_one]
    jae .q1_ok
    movupd [r12 + BC_P1], xmm0
    subsd xmm2, [c_1e6]
    movsd [r12 + BC_T1], xmm2
.q1_ok:
    lea rdi, [r12 + BC_CP]
    movupd xmm0, [r12 + BC_LAST_P]
    movupd xmm1, [r12 + BC_P1]
    movupd xmm2, [r12 + BC_LAST_Q]
    movupd xmm3, [r12 + BC_Q1]
    movsd xmm4, [r12 + BC_T1]
    subsd xmm4, [r12 + BC_LAST_T]
    call st_cubic_params
    movsd xmm0, [r12 + BC_DT]
    ucomisd xmm0, [c_min_dt]
    jbe .accept                     ; subdivision limit
    movsd xmm0, [r12 + BC_CP + CP_ERR]
    cmp dword [r12 + BC_CP + CP_DEGEN], 0
    jne .test
    ; err + d min(3 err / chord, |th0| + |th1|)
    movapd xmm1, xmm0
    mulsd xmm1, [c_three]
    divsd xmm1, [r12 + BC_CP + CP_CHORD]
    movsd xmm2, [r12 + BC_CP + CP_TH0]
    andpd xmm2, [c_abs]
    movsd xmm3, [r12 + BC_CP + CP_TH1]
    andpd xmm3, [c_abs]
    addsd xmm2, xmm3
    minsd xmm1, xmm2
    mulsd xmm1, [rbx + ST_D]
    addsd xmm0, xmm1
.test:
    ucomisd xmm0, [rbx + ST_HTOL]
    jbe .accept
    shl r13d, 1                     ; split: halve the span
    movsd xmm0, [r12 + BC_DT]
    mulsd xmm0, [c_half]
    movsd [r12 + BC_DT], xmm0
    jmp .piece
.accept:
    xor eax, eax
    movsd xmm0, [r12 + BC_T1]
    ucomisd xmm0, [c_one]
    jne .last_set
    mov eax, 1
.last_set:
    mov [r12 + BC_LAST], eax
    cmp dword [r12 + BC_CP + CP_DEGEN], 0
    je .spiral
    mov rsi, r12
    movupd xmm0, [r12 + BC_P1]
    movupd xmm1, [r12 + BC_LAST_Q]
    movupd xmm2, [r12 + BC_Q1]
    call st_turn
    jmp .advance
.spiral:
    lea rdi, [r12 + BC_ES]
    movsd xmm0, [r12 + BC_CP + CP_TH0]
    movsd xmm1, [r12 + BC_CP + CP_TH1]
    call st_es_from_angles
    movupd xmm0, [r12 + BC_LAST_P]
    movupd [r12 + BC_ES + ES_P0], xmm0
    movupd xmm0, [r12 + BC_P1]
    movupd [r12 + BC_ES + ES_P1], xmm0
    movsd xmm0, [r12 + BC_CP + CP_CHORD]
    movsd [r12 + BC_ES + ES_CHORD], xmm0
    ; fold: |k| d > 1 at either end, k = K0 -+ K1 / 2 scaled by ch / chord
    movsd xmm1, [r12 + BC_ES + ES_K1]
    mulsd xmm1, [c_half]
    movsd xmm2, [r12 + BC_ES + ES_K0]
    movapd xmm3, xmm2
    subsd xmm2, xmm1
    addsd xmm3, xmm1
    andpd xmm2, [c_abs]
    andpd xmm3, [c_abs]
    maxsd xmm2, xmm3
    movsd xmm4, [rbx + ST_D]
    divsd xmm4, xmm0
    mulsd xmm4, [r12 + BC_ES + ES_CH]
    mulsd xmm2, xmm4
    ucomisd xmm2, [c_one]
    ja .fold
    lea rsi, [r12 + BC_ES]
    lea rdi, [r12 + BC_LPL]
    movsd xmm0, [rbx + ST_D]
    movupd xmm1, [r12 + BC_ENDL]
    mov edx, [r12 + BC_LAST]
    call st_es_side
    lea rsi, [r12 + BC_ES]
    lea rdi, [r12 + BC_LPR]
    movsd xmm0, [rbx + ST_D]
    xorpd xmm0, [c_neg_lo]
    movupd xmm1, [r12 + BC_ENDR]
    mov edx, [r12 + BC_LAST]
    call st_es_side
    jmp .advance
.fold:
    lea rsi, [r12 + BC_ES]
    lea rdi, [r12 + BC_LPL]
    lea rdx, [r12 + BC_LPR]
    mov ecx, [r12 + BC_LAST]
    movupd xmm0, [r12 + BC_ENDL]
    movupd xmm1, [r12 + BC_ENDR]
    call st_es_fold
.advance:
    movupd xmm0, [r12 + BC_P1]
    movupd [r12 + BC_LAST_P], xmm0
    movupd xmm0, [r12 + BC_Q1]
    movupd [r12 + BC_LAST_Q], xmm0
    movsd xmm0, [r12 + BC_T1]
    movsd [r12 + BC_LAST_T], xmm0
    ; next piece: pop one dyadic level per trailing zero of t0u + 1
    inc r13d
    bsf ecx, r13d
    shr r13d, cl
    mov eax, 1
    shl rax, cl
    cvtsi2sd xmm0, rax
    mulsd xmm0, [r12 + BC_DT]
    movsd [r12 + BC_DT], xmm0
    jmp .piece
.done:
    add rsp, BC_SIZE
    pop r13
    pop r12
    ret

; ================================================================= runs ==
; st_add_seg: rsi = cubic, edx = 1 for a line.  Appends a non-degenerate
; segment to the open run: start cap (or deferral) or join, then its body.
st_add_seg:
    push r12
    push r13
    sub rsp, 72
    mov r12, rsi
    mov r13d, edx
    movupd xmm0, [rsi]
    xor ecx, ecx
.same:
    add ecx, 16
    cmp ecx, 64
    je .degenerate
    movupd xmm1, [rsi + rcx]
    cmpneqpd xmm1, xmm0
    movmskpd eax, xmm1
    test eax, eax
    jz .same
    call st_start_tan
    call st_unit
    movupd [rsp], xmm0              ; t0
    mov rsi, r12
    call st_end_tan
    call st_unit
    movupd [rsp + 16], xmm0         ; t1
    cmp dword [rbx + ST_RUN_HAS], 0
    jne .join
    movupd xmm1, [rsp]
    movupd [rbx + ST_FIRST_TAN], xmm1
    movupd xmm2, [r12 + 48]
    movupd [rbx + ST_FIRST_P3], xmm2
    mov [rbx + ST_FIRST_LINE], r13d
    cmp dword [rbx + ST_RUN_DEFER], 0
    jne .body
    movupd xmm0, [r12]
    call st_start_cap
    jmp .body
.join:
    movupd xmm0, [rbx + ST_PREV_P0]
    movupd [rbx + ST_JA_P], xmm0
    mov eax, [rbx + ST_PREV_LINE]
    mov [rbx + ST_JA_LINE], eax
    movupd xmm0, [r12 + 48]
    movupd [rbx + ST_JB_P], xmm0
    mov [rbx + ST_JB_LINE], r13d
    movupd xmm0, [r12]
    movupd xmm1, [rbx + ST_PREV_TAN]
    movupd xmm2, [rsp]
    call st_join
.body:
    movsd xmm2, [rbx + ST_D]
    unpcklpd xmm2, xmm2
    movupd xmm0, [rsp]
    vperp xmm3, xmm0
    mulpd xmm3, xmm2
    movupd [rsp + 32], xmm3         ; n0
    movupd xmm0, [rsp + 16]
    vperp xmm4, xmm0
    mulpd xmm4, xmm2
    movupd [rsp + 48], xmm4         ; n1
    test r13d, r13d
    jz .curve
    movupd xmm0, [r12]
    addpd xmm0, xmm3
    movupd xmm1, [r12 + 48]
    addpd xmm1, xmm3
    call st_emit                    ; p0 + n -> p3 + n
    movupd xmm3, [rsp + 32]
    movupd xmm0, [r12 + 48]
    subpd xmm0, xmm3
    movupd xmm1, [r12]
    subpd xmm1, xmm3
    call st_emit                    ; p3 - n -> p0 - n
    jmp .tail
.curve:
    mov rsi, r12
    movupd xmm0, [rsp + 32]
    movupd xmm1, [rsp + 48]
    call st_body_curve
.tail:
    movupd xmm0, [r12]
    movupd [rbx + ST_PREV_P0], xmm0
    mov [rbx + ST_PREV_LINE], r13d
    movupd xmm0, [r12 + 48]
    movupd [rbx + ST_PREV_PT], xmm0
    movupd xmm0, [rsp + 16]
    movupd [rbx + ST_PREV_TAN], xmm0
    mov dword [rbx + ST_RUN_HAS], 1
.degenerate:
    add rsp, 72
    pop r13
    pop r12
    ret

; st_start_run: xmm0 = point, xmm1 = tangent hint, edx = deferred start
; cap, ecx = the hint is a path tangent.
st_start_run:
    mov dword [rbx + ST_RUN_ACTIVE], 1
    mov dword [rbx + ST_RUN_HAS], 0
    movupd [rbx + ST_RUN_START], xmm0
    movupd [rbx + ST_RUN_HINT], xmm1
    mov [rbx + ST_RUN_DEFER], edx
    mov [rbx + ST_HINT_SET], ecx
    ret

; st_end_run: end cap of the open run, or its dot when it has no segment.
; A deferred run's start cap is kept for the subpath end.
st_end_run:
    mov dword [rbx + ST_RUN_ACTIVE], 0
    cmp dword [rbx + ST_RUN_HAS], 0
    je .dot
    cmp dword [rbx + ST_RUN_DEFER], 0
    je .cap
    mov dword [rbx + ST_DEF_VALID], 1
    movupd xmm0, [rbx + ST_RUN_START]
    movupd [rbx + ST_DEF_PT], xmm0
    movupd xmm0, [rbx + ST_FIRST_TAN]
    movupd [rbx + ST_DEF_TAN], xmm0
    movupd xmm0, [rbx + ST_FIRST_P3]
    movupd [rbx + ST_DEF_P3], xmm0
    mov eax, [rbx + ST_FIRST_LINE]
    mov [rbx + ST_DEF_LINE], eax
.cap:
    movupd xmm0, [rbx + ST_PREV_PT]
    movupd xmm1, [rbx + ST_PREV_TAN]
    jmp st_end_cap
.dot:
    movupd xmm0, [rbx + ST_RUN_START]
    movupd xmm1, [rbx + ST_RUN_HINT]
    jmp st_dot_cap

; ============================================================== dashing ==
; st_split_cubic: rsi = cubic, rdi = out, xmm0 = ta, xmm1 = tb: the
; sub-curve on [ta, tb] by blossoming, B(ta,ta,ta) .. B(tb,tb,tb).
st_split_cubic:
    sub rsp, 24
    movsd [rsp], xmm0
    movsd [rsp + 8], xmm1
    movsd xmm2, xmm0
    movsd xmm1, xmm0
    call st_blossom
    movupd [rdi], xmm0
    movsd xmm0, [rsp]
    movsd xmm1, [rsp]
    movsd xmm2, [rsp + 8]
    call st_blossom
    movupd [rdi + 16], xmm0
    movsd xmm0, [rsp]
    movsd xmm1, [rsp + 8]
    movsd xmm2, [rsp + 8]
    call st_blossom
    movupd [rdi + 32], xmm0
    movsd xmm0, [rsp + 8]
    movsd xmm1, [rsp + 8]
    movsd xmm2, [rsp + 8]
    call st_blossom
    movupd [rdi + 48], xmm0
    add rsp, 24
    ret

; st_blossom: rsi = cubic, xmm0 = u, xmm1 = v, xmm2 = w -> xmm0.
; Three de Casteljau levels a (1 - s) + b s.  Clobbers xmm0-xmm9.
macro lerp_pd dst, a, b, s1, s {
    movapd dst, a
    mulpd dst, s1
    movapd xmm9, b
    mulpd xmm9, s
    addpd dst, xmm9
}
st_blossom:
    movsd xmm3, [c_one]
    subsd xmm3, xmm0
    unpcklpd xmm3, xmm3             ; 1 - u
    unpcklpd xmm0, xmm0
    movupd xmm4, [rsi]
    movupd xmm5, [rsi + 16]
    movupd xmm6, [rsi + 32]
    movupd xmm7, [rsi + 48]
    lerp_pd xmm8, xmm4, xmm5, xmm3, xmm0    ; ab
    lerp_pd xmm4, xmm5, xmm6, xmm3, xmm0    ; bc
    lerp_pd xmm5, xmm6, xmm7, xmm3, xmm0    ; cd
    movsd xmm3, [c_one]
    subsd xmm3, xmm1
    unpcklpd xmm3, xmm3
    unpcklpd xmm1, xmm1
    lerp_pd xmm6, xmm8, xmm4, xmm3, xmm1    ; abc
    lerp_pd xmm7, xmm4, xmm5, xmm3, xmm1    ; bcd
    movsd xmm3, [c_one]
    subsd xmm3, xmm2
    unpcklpd xmm3, xmm3
    unpcklpd xmm2, xmm2
    lerp_pd xmm0, xmm6, xmm7, xmm3, xmm2
    ret

; st_gl8: rsi = cubic, xmm0 = a, xmm1 = b -> arc length on [a, b] by
; 8-point Gauss-Legendre.  Clobbers xmm0-xmm9, rax.
st_gl8:
    sub rsp, 40
    movapd xmm2, xmm1
    subsd xmm2, xmm0
    mulsd xmm2, [c_half]
    movsd [rsp], xmm2               ; h
    addsd xmm0, xmm1
    mulsd xmm0, [c_half]
    movsd [rsp + 8], xmm0           ; midpoint
    xorpd xmm0, xmm0
    movsd [rsp + 16], xmm0          ; sum
    xor eax, eax
.node:
    mov [rsp + 24], rax
    movsd xmm0, [gl8_x + rax*8]
    mulsd xmm0, [rsp]
    addsd xmm0, [rsp + 8]
    call st_eval_cubic
    vdot xmm2, xmm1, xmm1, xmm3
    sqrtsd xmm2, xmm2
    mov rax, [rsp + 24]
    mulsd xmm2, [gl8_w + rax*8]
    addsd xmm2, [rsp + 16]
    movsd [rsp + 16], xmm2
    inc eax
    cmp eax, 8
    jb .node
    movsd xmm0, [rsp + 16]
    mulsd xmm0, [rsp]
    mulsd xmm0, [c_three]
    add rsp, 40
    ret

; st_dash_advance: next pattern entry.  Clobbers rax, rdx, rcx, xmm0.
st_dash_advance:
    mov eax, [rbx + ST_DIDX]
    inc eax
    xor edx, edx
    div dword [rbx + ST_DN]
    mov [rbx + ST_DIDX], edx
    mov rcx, [rbx + ST_DASH]
    cvtss2sd xmm0, [rcx + rdx*4]
    movsd [rbx + ST_DREM], xmm0
    xor dword [rbx + ST_DON], 1
    ret

; st_zero_gap: eax = 1 when the run is on and the next entry (its gap) is
; zero long, so the dash continues through it.  Clobbers rcx, rdx.
st_zero_gap:
    xor eax, eax
    cmp dword [rbx + ST_DON], 0
    je .no
    mov eax, [rbx + ST_DIDX]
    inc eax
    xor edx, edx
    div dword [rbx + ST_DN]
    mov rcx, [rbx + ST_DASH]
    xor eax, eax
    cmp dword [rcx + rdx*4], 0
    je .yes
    cmp dword [rcx + rdx*4], 0x80000000
    jne .no
.yes:
    mov eax, 1
.no:
    ret

; st_dash_line: rsi = line as a cubic.
DL_CUBIC        = 0
DL_SUB          = 8     ; 64-byte sub-cubic
DL_LEN          = 72
DL_POS          = 80
DL_CUR          = 88
DL_TN           = 96    ; V unit direction
DL_TB           = 112   ; f64 cut parameter
DL_SIZE         = 128
st_dash_line:
    push r12
    sub rsp, DL_SIZE
    mov r12, rsp
    mov [r12 + DL_CUBIC], rsi
    movupd xmm0, [rsi + 48]
    movupd xmm1, [rsi]
    subpd xmm0, xmm1
    vdot xmm1, xmm0, xmm0, xmm2
    sqrtsd xmm1, xmm1
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    je .done
    movsd [r12 + DL_LEN], xmm1
    unpcklpd xmm1, xmm1
    divpd xmm0, xmm1
    movupd [r12 + DL_TN], xmm0
    cmp dword [rbx + ST_RUN_ACTIVE], 0
    je .hinted
    cmp dword [rbx + ST_HINT_SET], 0
    jne .hinted
    movupd [rbx + ST_RUN_HINT], xmm0
    mov dword [rbx + ST_HINT_SET], 1
.hinted:
    xorpd xmm0, xmm0
    movsd [r12 + DL_POS], xmm0
    movsd [r12 + DL_CUR], xmm0
.boundary:
    movsd xmm0, [r12 + DL_LEN]
    subsd xmm0, [r12 + DL_POS]
    ucomisd xmm0, [rbx + ST_DREM]
    jbe .tail
    call st_zero_gap
    test eax, eax
    jz .cut
    movsd xmm0, [r12 + DL_POS]
    addsd xmm0, [rbx + ST_DREM]
    movsd [r12 + DL_POS], xmm0
    call st_dash_advance
    call st_dash_advance
    jmp .boundary
.cut:
    movsd xmm0, [r12 + DL_POS]
    addsd xmm0, [rbx + ST_DREM]
    movsd [r12 + DL_POS], xmm0
    divsd xmm0, [r12 + DL_LEN]      ; tb
    movsd [r12 + DL_TB], xmm0
    mov rsi, [r12 + DL_CUBIC]
    lea rdi, [r12 + DL_SUB]
    movapd xmm1, xmm0
    movsd xmm0, [r12 + DL_CUR]
    call st_split_cubic
    cmp dword [rbx + ST_DON], 0
    je .open
    lea rsi, [r12 + DL_SUB]
    mov edx, 1
    call st_add_seg
    call st_end_run
    jmp .advance
.open:
    mov rsi, [r12 + DL_CUBIC]
    movupd xmm0, [rsi + 48]
    movupd xmm1, [rsi]
    subpd xmm0, xmm1
    movsd xmm2, [r12 + DL_TB]
    unpcklpd xmm2, xmm2
    mulpd xmm0, xmm2
    addpd xmm0, xmm1
    movupd xmm1, [r12 + DL_TN]
    xor edx, edx
    mov ecx, 1
    call st_start_run
.advance:
    movsd xmm0, [r12 + DL_TB]
    movsd [r12 + DL_CUR], xmm0
    call st_dash_advance
    jmp .boundary
.tail:
    movsd xmm0, [r12 + DL_LEN]
    subsd xmm0, [r12 + DL_POS]
    movsd xmm1, [rbx + ST_DREM]
    subsd xmm1, xmm0
    movsd [rbx + ST_DREM], xmm1
    cmp dword [rbx + ST_DON], 0
    je .done
    movsd xmm0, [r12 + DL_CUR]
    ucomisd xmm0, [c_one]
    jae .done
    mov rsi, [r12 + DL_CUBIC]
    lea rdi, [r12 + DL_SUB]
    movsd xmm1, [c_one]
    call st_split_cubic
    lea rsi, [r12 + DL_SUB]
    mov edx, 1
    call st_add_seg
.done:
    add rsp, DL_SIZE
    pop r12
    ret

; st_dash_curve: rsi = cubic.  Dyadic Gauss-Legendre arc length; dash ends
; by safeguarded Newton on the piece's arc length.
DC_CUBIC        = 0
DC_SUB          = 8     ; 64-byte sub-cubic
DC_DT           = 72
DC_CUR          = 80
DC_T0           = 88
DC_T1           = 96
DC_PLEN         = 104
DC_POS          = 112
DC_TARGET       = 120
DC_LO           = 128
DC_HI           = 136
DC_T            = 144
DC_F            = 152
DC_ANY          = 160   ; u32
DC_SIZE         = 176
st_dash_curve:
    push r12
    push r13
    push r14
    sub rsp, DC_SIZE
    mov r12, rsp
    mov [r12 + DC_CUBIC], rsi
    xor r13d, r13d                  ; t0u
    movsd xmm0, [c_one]
    movsd [r12 + DC_DT], xmm0
    xorpd xmm0, xmm0
    movsd [r12 + DC_CUR], xmm0
    mov dword [r12 + DC_ANY], 0
.piece:
    cvtsi2sd xmm0, r13
    mulsd xmm0, [r12 + DC_DT]
    ucomisd xmm0, [c_one]
    je .pieces_done
    movsd [r12 + DC_T0], xmm0
    addsd xmm0, [r12 + DC_DT]
    movsd [r12 + DC_T1], xmm0
    movsd xmm1, xmm0
    movsd xmm0, [r12 + DC_T0]
    mov rsi, [r12 + DC_CUBIC]
    call st_gl8
    movsd [r12 + DC_F], xmm0        ; whole
    movsd xmm0, [r12 + DC_DT]
    mulsd xmm0, [c_half]
    addsd xmm0, [r12 + DC_T0]
    movsd [r12 + DC_T], xmm0        ; midpoint
    movapd xmm1, xmm0
    movsd xmm0, [r12 + DC_T0]
    mov rsi, [r12 + DC_CUBIC]
    call st_gl8
    movsd [r12 + DC_PLEN], xmm0
    movsd xmm0, [r12 + DC_T]
    movsd xmm1, [r12 + DC_T1]
    mov rsi, [r12 + DC_CUBIC]
    call st_gl8
    addsd xmm0, [r12 + DC_PLEN]
    movsd [r12 + DC_PLEN], xmm0     ; halves
    movsd xmm1, [r12 + DC_DT]
    ucomisd xmm1, [c_min_dt]
    jbe .accept
    subsd xmm0, [r12 + DC_F]
    andpd xmm0, [c_abs]
    movsd xmm1, [rbx + ST_TOL]
    mulsd xmm1, [c_1e3]
    ucomisd xmm0, xmm1
    jbe .accept
    shl r13d, 1
    movsd xmm0, [r12 + DC_DT]
    mulsd xmm0, [c_half]
    movsd [r12 + DC_DT], xmm0
    jmp .piece
.accept:
    xorpd xmm0, xmm0
    movsd [r12 + DC_POS], xmm0
    ucomisd xmm0, [r12 + DC_PLEN]
    jae .next_piece                 ; zero-length piece
    cmp dword [rbx + ST_RUN_ACTIVE], 0
    je .hinted
    cmp dword [rbx + ST_HINT_SET], 0
    jne .hinted
    movsd xmm0, [r12 + DC_T0]
    mov rsi, [r12 + DC_CUBIC]
    call st_eval_cubic
    vdot xmm2, xmm1, xmm1, xmm3
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    jbe .hinted
    movapd xmm0, xmm1
    call st_unit
    movupd [rbx + ST_RUN_HINT], xmm0
    mov dword [rbx + ST_HINT_SET], 1
.hinted:
    mov dword [r12 + DC_ANY], 1
.boundary:
    movsd xmm0, [r12 + DC_PLEN]
    subsd xmm0, [r12 + DC_POS]
    ucomisd xmm0, [rbx + ST_DREM]
    jbe .piece_tail
    call st_zero_gap
    test eax, eax
    jz .cut
    movsd xmm0, [r12 + DC_POS]
    addsd xmm0, [rbx + ST_DREM]
    movsd [r12 + DC_POS], xmm0
    call st_dash_advance
    call st_dash_advance
    jmp .boundary
.cut:
    movsd xmm0, [r12 + DC_POS]
    addsd xmm0, [rbx + ST_DREM]
    movsd [r12 + DC_TARGET], xmm0
    movsd xmm1, [r12 + DC_T0]
    movsd [r12 + DC_LO], xmm1
    movsd xmm2, [r12 + DC_T1]
    movsd [r12 + DC_HI], xmm2
    mulsd xmm0, [r12 + DC_DT]
    divsd xmm0, [r12 + DC_PLEN]
    addsd xmm0, xmm1
    movsd [r12 + DC_T], xmm0
    mov r14d, 60
.newton:
    movsd xmm1, [r12 + DC_T]
    movsd xmm0, [r12 + DC_T0]
    mov rsi, [r12 + DC_CUBIC]
    call st_gl8
    subsd xmm0, [r12 + DC_TARGET]
    movsd [r12 + DC_F], xmm0
    movsd xmm0, [r12 + DC_T]
    mov rsi, [r12 + DC_CUBIC]
    call st_eval_cubic
    movsd xmm0, [r12 + DC_T]
    xorpd xmm2, xmm2
    ucomisd xmm2, [r12 + DC_F]
    jae .below
    movsd [r12 + DC_HI], xmm0
    jmp .bracketed
.below:
    movsd [r12 + DC_LO], xmm0
.bracketed:
    vdot xmm2, xmm1, xmm1, xmm3
    sqrtsd xmm2, xmm2
    mulsd xmm2, [c_three]           ; speed
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    jbe .bisect
    movsd xmm4, [r12 + DC_F]
    divsd xmm4, xmm2
    movsd xmm5, [r12 + DC_T]
    subsd xmm5, xmm4                ; Newton step
    ucomisd xmm5, [r12 + DC_LO]
    jbe .bisect
    movsd xmm6, [r12 + DC_HI]
    ucomisd xmm6, xmm5
    jbe .bisect
    jmp .stepped
.bisect:
    movsd xmm5, [r12 + DC_LO]
    addsd xmm5, [r12 + DC_HI]
    mulsd xmm5, [c_half]
.stepped:
    movapd xmm6, xmm5
    subsd xmm6, [r12 + DC_T]
    andpd xmm6, [c_abs]
    movsd [r12 + DC_T], xmm5
    ucomisd xmm6, [c_1e15]
    jbe .found
    dec r14d
    jnz .newton
.found:
    mov rsi, [r12 + DC_CUBIC]
    lea rdi, [r12 + DC_SUB]
    movsd xmm0, [r12 + DC_CUR]
    movsd xmm1, [r12 + DC_T]
    call st_split_cubic
    cmp dword [rbx + ST_DON], 0
    je .open
    lea rsi, [r12 + DC_SUB]
    xor edx, edx
    call st_add_seg
    call st_end_run
    jmp .cut_done
.open:
    movsd xmm0, [r12 + DC_T]
    mov rsi, [r12 + DC_CUBIC]
    call st_eval_cubic
    movupd [r12 + DC_SUB], xmm0     ; dash start point (sub-cubic is free)
    vdot xmm2, xmm1, xmm1, xmm3
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    ja .tangent
    mov rsi, [r12 + DC_CUBIC]
    call st_start_tan
    movapd xmm1, xmm0
.tangent:
    movapd xmm0, xmm1
    call st_unit
    movapd xmm1, xmm0
    movupd xmm0, [r12 + DC_SUB]
    xor edx, edx
    mov ecx, 1
    call st_start_run
.cut_done:
    movsd xmm0, [r12 + DC_T]
    movsd [r12 + DC_CUR], xmm0
    movsd xmm0, [r12 + DC_TARGET]
    movsd [r12 + DC_POS], xmm0
    call st_dash_advance
    jmp .boundary
.piece_tail:
    movsd xmm0, [r12 + DC_PLEN]
    subsd xmm0, [r12 + DC_POS]
    movsd xmm1, [rbx + ST_DREM]
    subsd xmm1, xmm0
    movsd [rbx + ST_DREM], xmm1
.next_piece:
    inc r13d
    bsf ecx, r13d
    shr r13d, cl
    mov eax, 1
    shl rax, cl
    cvtsi2sd xmm0, rax
    mulsd xmm0, [r12 + DC_DT]
    movsd [r12 + DC_DT], xmm0
    jmp .piece
.pieces_done:
    cmp dword [r12 + DC_ANY], 0
    je .done
    cmp dword [rbx + ST_DON], 0
    je .done
    movsd xmm0, [r12 + DC_CUR]
    ucomisd xmm0, [c_one]
    jae .done
    mov rsi, [r12 + DC_CUBIC]
    lea rdi, [r12 + DC_SUB]
    movsd xmm1, [c_one]
    call st_split_cubic
    lea rsi, [r12 + DC_SUB]
    xor edx, edx
    call st_add_seg
.done:
    add rsp, DC_SIZE
    pop r14
    pop r13
    pop r12
    ret

; st_feed: rsi = cubic, edx = 1 for a line -> through the dasher when the
; style dashes.
st_feed:
    cmp dword [rbx + ST_DN], 0
    je st_add_seg
    test edx, edx
    jnz st_dash_line
    jmp st_dash_curve

; ============================================================ subpaths ==
; st_begin_sub: a subpath starts at ST_CUR: restart the dash phase; open
; the first run (start cap deferred) when the pattern is on there.
st_begin_sub:
    sub rsp, 24
    mov dword [rbx + ST_DEF_VALID], 0
    mov dword [rbx + ST_RUN_ACTIVE], 0
    cmp dword [rbx + ST_DN], 0
    je .open
    mov dword [rbx + ST_DIDX], 0
    mov dword [rbx + ST_DON], 1
    mov rcx, [rbx + ST_DASH]
    cvtss2sd xmm0, [rcx]
    movsd [rbx + ST_DREM], xmm0
    movsd xmm1, [rbx + ST_DOFF]
.phase:
    ucomisd xmm1, [rbx + ST_DREM]
    jb .phased
    subsd xmm1, [rbx + ST_DREM]
    movsd [rsp], xmm1
    call st_dash_advance
    movsd xmm1, [rsp]
    jmp .phase
.phased:
    movsd xmm0, [rbx + ST_DREM]
    subsd xmm0, xmm1
    movsd [rbx + ST_DREM], xmm0
    cmp dword [rbx + ST_DON], 0
    je .done
.open:
    movupd xmm0, [rbx + ST_CUR]
    movapd xmm1, [c_unit_x]
    mov edx, 1
    xor ecx, ecx
    call st_start_run
.done:
    add rsp, 24
    ret

; st_finish_sub: edx = 1 when the subpath closes.  Closing line, then the
; closing join (closed, on at both ends) or the remaining caps.
st_finish_sub:
    push r12
    sub rsp, 64
    mov r12d, edx
    test r12d, r12d
    jz .runs
    movupd xmm0, [rbx + ST_CUR]
    movupd xmm1, [rbx + ST_START]
    movapd xmm2, xmm0
    cmpneqpd xmm2, xmm1
    movmskpd eax, xmm2
    test eax, eax
    jz .runs
    movupd [rsp], xmm0              ; closing line as a cubic
    movapd xmm2, xmm0
    mulpd xmm2, [c_two_thirds_2]
    movapd xmm3, xmm1
    mulpd xmm3, [c_third_2]
    addpd xmm2, xmm3
    movupd [rsp + 16], xmm2
    movapd xmm2, xmm0
    mulpd xmm2, [c_third_2]
    movapd xmm3, xmm1
    mulpd xmm3, [c_two_thirds_2]
    addpd xmm2, xmm3
    movupd [rsp + 32], xmm2
    movupd [rsp + 48], xmm1
    mov rsi, rsp
    mov edx, 1
    call st_feed
.runs:
    cmp dword [rbx + ST_RUN_ACTIVE], 0
    je .deferred
    test r12d, r12d
    jz .end_run
    cmp dword [rbx + ST_RUN_HAS], 0
    je .end_run
    cmp dword [rbx + ST_RUN_DEFER], 0
    jne .join_self
    cmp dword [rbx + ST_DEF_VALID], 0
    je .end_run
    movupd xmm2, [rbx + ST_DEF_TAN]
    movupd xmm0, [rbx + ST_DEF_P3]
    mov eax, [rbx + ST_DEF_LINE]
    jmp .join
.join_self:
    movupd xmm2, [rbx + ST_FIRST_TAN]
    movupd xmm0, [rbx + ST_FIRST_P3]
    mov eax, [rbx + ST_FIRST_LINE]
.join:
    movupd [rbx + ST_JB_P], xmm0
    mov [rbx + ST_JB_LINE], eax
    movupd xmm0, [rbx + ST_PREV_P0]
    movupd [rbx + ST_JA_P], xmm0
    mov eax, [rbx + ST_PREV_LINE]
    mov [rbx + ST_JA_LINE], eax
    movupd xmm0, [rbx + ST_PREV_PT]
    movupd xmm1, [rbx + ST_PREV_TAN]
    call st_join
    mov dword [rbx + ST_DEF_VALID], 0
    mov dword [rbx + ST_RUN_ACTIVE], 0
    jmp .deferred
.end_run:
    cmp dword [rbx + ST_RUN_HAS], 0
    jne .end_it
    cmp dword [rbx + ST_DREW], 0
    jne .end_it
    mov dword [rbx + ST_RUN_ACTIVE], 0
    jmp .deferred
.end_it:
    call st_end_run
.deferred:
    cmp dword [rbx + ST_DEF_VALID], 0
    je .done
    mov dword [rbx + ST_DEF_VALID], 0
    movupd xmm0, [rbx + ST_DEF_PT]
    movupd xmm1, [rbx + ST_DEF_TAN]
    call st_start_cap
.done:
    add rsp, 64
    pop r12
    ret

; path.asm - sparse-strip vector rasterizer and path flattening.
;
; Algorithm: sparse strips (R. Stampfl, "High-performance 2D graphics
; rendering on the CPU using sparse strips", MSc thesis, ETH Zurich 2025;
; linebender vello_cpu / vello_common strip.rs, tile.rs).
;
;   1. Lines (f32 x0, y0, x1, y1) are clipped to the build clip.  Horizontal
;      lines carry no winding and are dropped; pieces right of the clip are
;      dropped (they cannot change the winding of a pixel left of them);
;      pieces left of the clip are projected onto the vertical x = clip x0,
;      which keeps every clip pixel's winding number and signed area.
;   2. Tiling: the absolute pixel grid is cut into 4x4 tiles.  Every line
;      emits one tile per (4-row band, column) it touches; a line is monotone
;      inside a band, so its tiles there are one contiguous column range.  A
;      tile also records the line's crossing of its band's top edge
;      (half-open [ymin, ymax) rule, signed by direction): summed left to
;      right this is the winding number at the band's top edge.
;   3. The tiles are sorted by packed u32 key band << 16 | column with an
;      LSD radix sort (8-bit digits, constant digits skipped), O(t).
;   4. Runs of adjacent tiles in one band merge into strips.  The winding to
;      the left of a strip is the sum of the earlier tiles' top crossings:
;      the gap left of a strip is a tile-sized region no line touches, so the
;      winding there is constant and equals the value at the strip's top-left
;      corner.  After a strip the same sum gives the winding of the solid gap
;      up to the next strip, which is filled when the fill rule says so.
;   5. Fine rasterization: each line is accumulated once per band into a
;      4-row f32 area buffer with exact trapezoid areas per pixel (the
;      signed-area accumulation of R. Levien, font-rs, 2016, as used by
;      vello_cpu); a prefix sum starting at the strip's winding gives the
;      exact integral of the winding number over every pixel square.  The
;      fill rule maps it to coverage: nonzero min(|a|, 1), even-odd the
;      triangle wave |a| mod 2 folded at 1; alpha = round(255 * coverage).
;      Pixels whose square holds regions of different nonzero winding (edge
;      crossings, coincident contours) get the rule applied to the integral,
;      the analytic model of vello_cpu, font-rs and stb_truetype.
;      Consequence (the renderer's coverage approximation): a pixel holding
;      winding >= 2 area next to uncovered area - a path overlapping itself
;      on its antialiased boundary (overlapping round caps, self-crossing
;      stars, even-odd crossings) - is over-covered (nonzero) or misfolded
;      (even-odd) relative to the exact covered area; stroke_expand avoids
;      producing such overlaps at line joins.  tests/svg_test.c measures it
;      as the 'coverage-model' pixel class against librsvg.
;
; Complexity: O(lines + tiles) to tile and sort, O(strip pixels) to
; rasterize; memory proportional to the boundary, not the area.  Work memory
; is one caller buffer carved in order: clipped lines (<= 2 per input line),
; tiles twice (radix ping-pong), strips, the 32-pixel row index, one f32
; accumulator of 4 x (widest strip + 2) and the strip alpha (16 bytes per
; strip tile).  strip_build returns STRIP_E_BUDGET when it does not fit.
;
; Curves: path_quadratic / path_cubic flatten with Wang's bound (Wang 1984;
; Sederberg, "Computer Aided Geometric Design" §10.6); path_flatten turns a
; PATHREC into lines at 24/256 px (0.09375 px, below Cairo's default 0.1) -
; the area between a chord and its curve inside one pixel is at most about
; the sagitta, so flattening moves no pixel's coverage by more than 24/256
; (23.9/255).  At 0.25 px the SVG comparison against librsvg measured
; coverage errors of 0.11 at small radii.  Wang's segment count grows with
; 1/sqrt(tolerance): 1.6x the 0.25 px lines.
;
; Entry points (graphics.inc records):
;   strip_work_init(rdi=STRIP_WORK*, rsi=buffer, rdx=bytes)
;   strip_build(rdi=STRIP_WORK*, rsi=lines, rdx=count, ecx=PATH_RULE_*,
;       r8=clip i32 {x0, y0, x1, y1} half-open) -> eax 0 | STRIP_E_BUDGET |
;       STRIP_E_INVALID (rule > 1, clip wider/taller than STRIP_MAX_DIM or
;       outside +-2^23, more than TILE_LINE_MASK lines).
;   strip_fill_a8(rdi=STRIP_WORK*, rsi=A8 image) -> eax 0 | 1 (not a valid
;       A8 image).  Stores the coverage of every pixel of clip ∩ image.
;   strip_coverage(rdi=STRIP_WORK*, rsi=u8 destination of pixel (x0, y0),
;       edx=pitch, rcx=rect i32 {x0, y0, x1, y1}).  Stores the coverage of
;       every rect pixel (0 outside the work clip); render tile masks.
;   strip_composite(rdi=STRIP_WORK*, rsi=image, rdx=paint BS record,
;       rcx=clip i32 {x0, y0, x1, y1} or 0) -> eax 0 | 1 (invalid image, or a
;       paint kind image_blend_span rejects; the per-pixel row kinds A8, COV
;       and PREMUL are not paints).  Source-over of paint x coverage through
;       image_blend_span inside work clip ∩ image ∩ clip; only those pixels
;       are written, so tile workers may composite one built work record into
;       disjoint tiles concurrently.  SOLID paints use BLEND_SRC_A8 spans on
;       strips; other paints get BS_X / BS_Y / BS_COVER set per span.
;   path_flatten(rdi=PATHREC*, rsi=transform f32[6] or 0, rdx=out lines,
;       rcx=capacity) -> eax 0 | PATH_E_BUDGET | PATH_E_MALFORMED, edx lines.
;   path_quadratic / path_cubic: see below.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'lib/graphics/transform2d_f32.inc'

extrn image_validate
extrn image_bpp
extrn image_blend_span
if defined BOOT_DIAGNOSTICS
extrn image_init_packed
end if

public strip_work_init
public strip_build
public strip_fill_a8
public strip_coverage
public strip_composite
public path_flatten
public path_quadratic
public path_cubic
if defined BOOT_DIAGNOSTICS
public path_self_test
end if

STRIP_COORD_LIMIT = 1 shl 23        ; clip coordinates exact in f32 tile math
FLATTEN_TOL_24_8  = 24              ; 24/256 px (0.09375 px) in 24.8
FLATTEN_COORD_MAX = 1 shl 22        ; |coordinate| for 24.8 curve flattening

section '.rodata' align 16
strip_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
strip_f_quarter: dd 0.25
strip_f_half:    dd 0.5
strip_f_one:     dd 1.0
strip_f_two:     dd 2.0
strip_f_three_half: dd 1.5
strip_f_255:     dd 255.0
strip_f_4:       dd 4.0
strip_f_m1:      dd -1.0
strip_f_256:     dd 256.0
strip_f_inv256:  dd 0.00390625
strip_f_coord_max: dd 4194304.0   ; FLATTEN_COORD_MAX
strip_zero:      dd 0.0

section '.text' executable

; floor of f32 xmm into r32 (values inside the i32 range; NaN gives INT_MIN)
macro FLOOR_SS r32, src, tmp {
    local .done
    cvttss2si r32, src
    cvtsi2ss tmp, r32
    ucomiss tmp, src
    jbe .done
    dec r32
.done:
}

; ceil of f32 xmm into r32
macro CEIL_SS r32, src, tmp {
    local .done
    cvttss2si r32, src
    cvtsi2ss tmp, r32
    ucomiss tmp, src
    jae .done
    inc r32
.done:
}

; clamp r32 into [lo, hi] (registers or immediates via eax-free compare)
macro CLAMP_I r32, lo, hi {
    local .a, .b
    cmp r32, lo
    jge .a
    mov r32, lo
.a:
    cmp r32, hi
    jle .b
    mov r32, hi
.b:
}

; rdi=STRIP_WORK*, rsi=buffer, rdx=bytes.  Zeroes the record (an empty
; result) and attaches the buffer.
strip_work_init:
    mov r8, rdi
    mov r9, rsi
    xor eax, eax
    mov ecx, SW_SIZE / 8
    rep stosq
    mov [r8 + SW_BUF], r9
    mov [r8 + SW_CAP], rdx
    ret

; ------------------------------------------------------------ strip_build --
; Frame (rbp-relative; rbx, r12-r15 pushed at -8..-40).
SB_WORK    = -48
SB_IN      = -56
SB_NIN     = -64
SB_CLIP    = -72
SB_CX0F    = -76
SB_CY0F    = -80
SB_CX1F    = -84
SB_CY1F    = -88
SB_TCX0    = -92                    ; absolute column of tile column 0
SB_TCY0    = -96                    ; absolute band of band 0
SB_NCOLS   = -100
SB_NBANDS  = -104
SB_MODE    = -108                   ; tile pass: 0 count, 1 emit
SB_KMAX    = -112
SB_TILES   = -120
SB_TEMP    = -128
SB_NTILES  = -136
SB_NSTRIPS = -140
SB_MAXW    = -144
SB_ALPHAB  = -152
SB_BAND    = -156                   ; strip pass: current band key
SB_WIND    = -160                   ; strip pass: running winding
SB_PEND    = -168                   ; strip pass: strip awaiting its fill end
SB_TI      = -172                   ; strip pass: tile index
SB_SX      = -176                   ; strip pass: strip x (pixels)
SB_SY      = -180
SB_SW      = -184
SB_AOFF    = -188
SB_W0      = -192
SB_SIDX    = -196
SB_TEND    = -200
SB_COUNTS  = 1024                   ; radix counts at [rsp]
SB_FRAME   = SB_COUNTS + 168

strip_build:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, SB_FRAME
    mov r15, rdi
    mov [rbp + SB_WORK], rdi
    mov [rbp + SB_IN], rsi
    mov [rbp + SB_NIN], rdx
    mov [rbp + SB_CLIP], r8
    cmp ecx, PATH_RULE_EVENODD
    ja .invalid
    test r8, r8
    jz .invalid
    cmp qword [r15 + SW_BUF], 0
    je .invalid
    cmp rdx, TILE_LINE_MASK / 2
    ja .invalid
    mov [r15 + SW_RULE], ecx
    ; reset the result
    xor eax, eax
    mov [r15 + SW_USED], rax
    mov [r15 + SW_LINE_COUNT], eax
    mov [r15 + SW_TILE_COUNT], eax
    mov [r15 + SW_STRIP_COUNT], eax
    mov [r15 + SW_ROW_COUNT], eax
    mov [r15 + SW_BX0], eax
    mov [r15 + SW_BX1], eax
    mov [r15 + SW_BY0], eax
    mov [r15 + SW_BY1], eax
    mov rax, [r15 + SW_BUF]
    mov [r15 + SW_LINES], rax
    mov [r15 + SW_TILES], rax
    mov [r15 + SW_STRIPS], rax
    mov [r15 + SW_ROWS], rax
    mov [r15 + SW_ALPHA], rax
    mov [r15 + SW_ACC], rax
    ; clip: coordinates within +-2^23, size within STRIP_MAX_DIM
    mov ecx, 4
    xor edx, edx
.clip_check:
    mov eax, [r8 + rdx*4]
    cmp eax, -STRIP_COORD_LIMIT
    jl .invalid
    cmp eax, STRIP_COORD_LIMIT
    jg .invalid
    mov [r15 + SW_CX0 + rdx*4], eax
    inc edx
    dec ecx
    jnz .clip_check
    ; graphics.inc stores the clip as x0, y0, x1, y1
    mov eax, [r15 + SW_CX1]
    sub eax, [r15 + SW_CX0]
    jle .empty
    cmp eax, STRIP_MAX_DIM
    ja .invalid
    mov eax, [r15 + SW_CY1]
    sub eax, [r15 + SW_CY0]
    jle .empty
    cmp eax, STRIP_MAX_DIM
    ja .invalid
    cvtsi2ss xmm0, dword [r15 + SW_CX0]
    movss [rbp + SB_CX0F], xmm0
    cvtsi2ss xmm0, dword [r15 + SW_CY0]
    movss [rbp + SB_CY0F], xmm0
    cvtsi2ss xmm0, dword [r15 + SW_CX1]
    movss [rbp + SB_CX1F], xmm0
    cvtsi2ss xmm0, dword [r15 + SW_CY1]
    movss [rbp + SB_CY1F], xmm0
    mov eax, [r15 + SW_CX0]
    sar eax, 2
    mov [rbp + SB_TCX0], eax
    mov ecx, [r15 + SW_CX1]
    add ecx, 3
    sar ecx, 2
    sub ecx, eax
    mov [rbp + SB_NCOLS], ecx
    mov eax, [r15 + SW_CY0]
    sar eax, 2
    mov [rbp + SB_TCY0], eax
    mov ecx, [r15 + SW_CY1]
    add ecx, 3
    sar ecx, 2
    sub ecx, eax
    mov [rbp + SB_NBANDS], ecx
    mov eax, [r15 + SW_CY0]
    sar eax, STRIP_ROW_SHIFT
    mov ecx, [r15 + SW_CY1]
    dec ecx
    sar ecx, STRIP_ROW_SHIFT
    sub ecx, eax
    inc ecx
    mov [r15 + SW_ROW_COUNT], ecx
    shl eax, STRIP_ROW_SHIFT
    mov [r15 + SW_ROW_Y0], eax

    ; ---- 1. clip lines into the buffer
    xor r12d, r12d
.clip_loop:
    cmp r12, [rbp + SB_NIN]
    jae .clip_done
    mov rax, r12
    shl rax, 4
    add rax, [rbp + SB_IN]
    inc r12
    movss xmm0, [rax + LINE_X0]
    movss xmm1, [rax + LINE_Y0]
    movss xmm2, [rax + LINE_X1]
    movss xmm3, [rax + LINE_Y1]
    xor r13d, r13d                  ; 0: stored top to bottom
    ucomiss xmm1, xmm3
    jp .clip_loop
    je .clip_horizontal
    jb .clip_oriented
    movaps xmm4, xmm0
    movaps xmm0, xmm2
    movaps xmm2, xmm4
    movaps xmm4, xmm1
    movaps xmm1, xmm3
    movaps xmm3, xmm4
    mov r13d, 1
.clip_oriented:
    ; (xmm0, xmm1) top, (xmm2, xmm3) bottom
    ucomiss xmm3, [rbp + SB_CY0F]
    jbe .clip_loop
    ucomiss xmm1, [rbp + SB_CY1F]
    jae .clip_loop
    movaps xmm4, xmm2
    subss xmm4, xmm0
    movaps xmm5, xmm3
    subss xmm5, xmm1
    divss xmm4, xmm5                ; dx/dy
    movaps xmm6, xmm0               ; original top
    movaps xmm7, xmm1
    movss xmm5, [rbp + SB_CY0F]
    ucomiss xmm1, xmm5
    jae .clip_top_ok
    movaps xmm1, xmm5
    movaps xmm0, xmm5
    subss xmm0, xmm7
    mulss xmm0, xmm4
    addss xmm0, xmm6
.clip_top_ok:
    movss xmm5, [rbp + SB_CY1F]
    ucomiss xmm3, xmm5
    jbe .clip_bottom_ok
    movaps xmm3, xmm5
    movaps xmm2, xmm5
    subss xmm2, xmm7
    mulss xmm2, xmm4
    addss xmm2, xmm6
.clip_bottom_ok:
    ; right edge: drop what lies at or beyond x1
    movss xmm5, [rbp + SB_CX1F]
    ucomiss xmm0, xmm5
    jb .clip_r_top
    ucomiss xmm2, xmm5
    jae .clip_loop
.clip_r_top:
    ucomiss xmm0, xmm5
    jbe .clip_r_bottom
    call .y_at_x                    ; xmm8 = y on the line at x = xmm5
    movaps xmm1, xmm8
    movaps xmm0, xmm5
.clip_r_bottom:
    ucomiss xmm2, xmm5
    jbe .clip_left
    call .y_at_x
    movaps xmm3, xmm8
    movaps xmm2, xmm5
.clip_left:
    movss xmm5, [rbp + SB_CX0F]
    ucomiss xmm0, xmm5
    ja .clip_l_top_in
    ucomiss xmm2, xmm5
    ja .clip_l_split_top
    ; entirely left: the vertical x = x0
    movaps xmm0, xmm5
    movaps xmm2, xmm5
    jmp .clip_emit_main
.clip_l_split_top:
    ; top left of x0, bottom right: vertical (x0, yt)-(x0, ys), then the rest
    call .y_at_x
    movaps xmm9, xmm2
    movaps xmm10, xmm3
    movaps xmm0, xmm5
    movaps xmm2, xmm5
    movaps xmm3, xmm8
    call .emit
    jc .budget
    movaps xmm0, xmm5
    movaps xmm1, xmm8
    movaps xmm2, xmm9
    movaps xmm3, xmm10
    jmp .clip_emit_main
.clip_l_top_in:
    ucomiss xmm2, xmm5
    jae .clip_emit_main
    ; bottom left of x0: the rest, then vertical (x0, ys)-(x0, yb)
    call .y_at_x
    movaps xmm9, xmm3
    movaps xmm2, xmm5
    movaps xmm3, xmm8
    call .emit
    jc .budget
    movaps xmm0, xmm5
    movaps xmm1, xmm8
    movaps xmm2, xmm5
    movaps xmm3, xmm9
.clip_emit_main:
    call .emit
    jc .budget
    jmp .clip_loop

; Horizontal lines carry no winding and no area, but they separate regions
; of different winding inside a tile, so they still mark tiles (no gap may
; be assumed constant across them).  Kept when on a clip row, x clipped.
.clip_horizontal:
    ucomiss xmm1, [rbp + SB_CY0F]
    jb .clip_loop
    ucomiss xmm1, [rbp + SB_CY1F]
    jae .clip_loop
    movaps xmm4, xmm0
    minss xmm0, xmm2
    maxss xmm2, xmm4
    ucomiss xmm2, [rbp + SB_CX0F]
    jbe .clip_loop
    ucomiss xmm0, [rbp + SB_CX1F]
    jae .clip_loop
    xor r13d, r13d
    call .emit
    jc .budget
    jmp .clip_loop

; y on the segment (xmm0, xmm1)-(xmm2, xmm3) at x = xmm5, clamped to the
; segment's y range -> xmm8.  The caller guarantees x0 != x1.
.y_at_x:
    movaps xmm8, xmm3
    subss xmm8, xmm1
    movaps xmm11, xmm2
    subss xmm11, xmm0
    divss xmm8, xmm11
    movaps xmm11, xmm5
    subss xmm11, xmm0
    mulss xmm8, xmm11
    addss xmm8, xmm1
    maxss xmm8, xmm1
    minss xmm8, xmm3
    ret

; Append top (xmm0, xmm1) .. bottom (xmm2, xmm3), clamped into the clip, in
; the input orientation (r13d = 1: bottom first).  CF = budget exhausted.
; Preserves xmm0-xmm10.
.emit:
    movaps xmm11, xmm1
    maxss xmm11, [rbp + SB_CY0F]
    minss xmm11, [rbp + SB_CY1F]
    movaps xmm12, xmm3
    maxss xmm12, [rbp + SB_CY0F]
    minss xmm12, [rbp + SB_CY1F]
    ucomiss xmm11, xmm12
    ja .emit_skip
    movaps xmm13, xmm0
    maxss xmm13, [rbp + SB_CX0F]
    minss xmm13, [rbp + SB_CX1F]
    movaps xmm14, xmm2
    maxss xmm14, [rbp + SB_CX0F]
    minss xmm14, [rbp + SB_CX1F]
    ucomiss xmm11, xmm12            ; a point carries nothing
    jne .emit_store
    ucomiss xmm13, xmm14
    je .emit_skip
.emit_store:
    mov rax, [r15 + SW_USED]
    lea rcx, [rax + LINE_SIZE]
    cmp rcx, [r15 + SW_CAP]
    ja .emit_full
    mov [r15 + SW_USED], rcx
    add rax, [r15 + SW_BUF]
    test r13d, r13d
    jnz .emit_up
    movss [rax + LINE_X0], xmm13
    movss [rax + LINE_Y0], xmm11
    movss [rax + LINE_X1], xmm14
    movss [rax + LINE_Y1], xmm12
    jmp .emit_counted
.emit_up:
    movss [rax + LINE_X0], xmm14
    movss [rax + LINE_Y0], xmm12
    movss [rax + LINE_X1], xmm13
    movss [rax + LINE_Y1], xmm11
.emit_counted:
    inc dword [r15 + SW_LINE_COUNT]
.emit_skip:
    clc
    ret
.emit_full:
    stc
    ret

.clip_done:
    ; ---- 2. count tiles, carve tiles + ping-pong buffer, 3. emit tiles
    mov dword [rbp + SB_MODE], 0
.tile_pass:
    xor r12d, r12d                  ; line index
    xor r14d, r14d                  ; mode 0: count; mode 1: tile cursor
    cmp dword [rbp + SB_MODE], 0
    je .tile_line
    mov r14, [rbp + SB_TILES]
.tile_line:
    cmp r12d, [r15 + SW_LINE_COUNT]
    jae .tile_pass_done
    mov rax, r12
    shl rax, 4
    add rax, [r15 + SW_LINES]
    movss xmm0, [rax + LINE_X0]
    movss xmm1, [rax + LINE_Y0]
    movss xmm2, [rax + LINE_X1]
    movss xmm3, [rax + LINE_Y1]
    mov r11d, TILE_FIRST            ; the line is accumulated at its first tile
    ucomiss xmm1, xmm3
    je .tile_horizontal
    mov r13d, 1                     ; direction: +1 downwards
    jb .tile_oriented
    movaps xmm4, xmm0
    movaps xmm0, xmm2
    movaps xmm2, xmm4
    movaps xmm4, xmm1
    movaps xmm1, xmm3
    movaps xmm3, xmm4
    mov r13d, -1
.tile_oriented:
    movaps xmm4, xmm2
    subss xmm4, xmm0
    movaps xmm5, xmm3
    subss xmm5, xmm1
    divss xmm4, xmm5                ; dx/dy
    movaps xmm6, xmm0
    minss xmm6, xmm2                ; x range of the line
    movaps xmm7, xmm0
    maxss xmm7, xmm2
    movaps xmm8, xmm1
    mulss xmm8, [strip_f_quarter]
    FLOOR_SS ebx, xmm8, xmm9        ; first band
    movaps xmm8, xmm3
    mulss xmm8, [strip_f_quarter]
    CEIL_SS eax, xmm8, xmm9
    dec eax                         ; last band
    mov ecx, [rbp + SB_TCY0]
    mov edx, ecx
    add edx, [rbp + SB_NBANDS]
    dec edx
    CLAMP_I ebx, ecx, edx
    CLAMP_I eax, ecx, edx
    mov [rbp + SB_KMAX], eax
.tile_band:
    cmp ebx, [rbp + SB_KMAX]
    jg .tile_next_line
    lea eax, [rbx*4]
    cvtsi2ss xmm8, eax
    movaps xmm9, xmm8
    addss xmm9, [strip_f_4]         ; band bottom
    ; band top inside the clip: lines start no higher than clip y0, so the
    ; top-crossing winding is taken on y = max(4k, clip y0)
    maxss xmm8, [rbp + SB_CY0F]
    ; entry x at max(yt, top)
    movaps xmm10, xmm0
    ucomiss xmm1, xmm8
    jae .tile_xa
    movaps xmm10, xmm8
    subss xmm10, xmm1
    mulss xmm10, xmm4
    addss xmm10, xmm0
.tile_xa:
    movaps xmm11, xmm2
    ucomiss xmm3, xmm9
    jbe .tile_xb
    movaps xmm11, xmm9
    subss xmm11, xmm1
    mulss xmm11, xmm4
    addss xmm11, xmm0
.tile_xb:
    maxss xmm10, xmm6
    minss xmm10, xmm7
    maxss xmm11, xmm6
    minss xmm11, xmm7
    mov r8d, [rbp + SB_NCOLS]
    dec r8d                         ; last column
    mov r10d, -1                    ; column of the top crossing, or -1
    ucomiss xmm1, xmm8
    ja .tile_cols
    movaps xmm12, xmm10
    mulss xmm12, [strip_f_quarter]
    FLOOR_SS r10d, xmm12, xmm13
    sub r10d, [rbp + SB_TCX0]
    CLAMP_I r10d, 0, r8d
.tile_cols:
    movaps xmm12, xmm10
    minss xmm12, xmm11
    mulss xmm12, [strip_f_quarter]
    FLOOR_SS esi, xmm12, xmm13
    sub esi, [rbp + SB_TCX0]
    CLAMP_I esi, 0, r8d
    movaps xmm12, xmm10
    maxss xmm12, xmm11
    mulss xmm12, [strip_f_quarter]
    FLOOR_SS edi, xmm12, xmm13
    sub edi, [rbp + SB_TCX0]
    CLAMP_I edi, 0, r8d
    cmp dword [rbp + SB_MODE], 0
    jne .tile_emit
    mov eax, edi
    sub eax, esi
    inc eax
    add r14, rax
    jmp .tile_band_next
.tile_emit:
    mov r9d, ebx
    sub r9d, [rbp + SB_TCY0]
    shl r9d, 16                     ; band key
    mov ecx, esi
.tile_col:
    cmp ecx, edi
    jg .tile_band_next
    mov eax, r9d
    or eax, ecx
    mov [r14 + TILE_KEY], eax
    mov eax, r12d
    cmp ecx, esi
    jne .tile_not_first
    or eax, r11d
.tile_not_first:
    cmp ecx, r10d
    jne .tile_store
    mov edx, r13d
    and edx, 3
    shl edx, 29
    or eax, edx
.tile_store:
    mov [r14 + TILE_INFO], eax
    add r14, TILE_SIZE
    inc ecx
    jmp .tile_col
.tile_band_next:
    inc ebx
    jmp .tile_band
.tile_next_line:
    inc r12d
    jmp .tile_line
.tile_horizontal:
    ; strictly inside one band (on a band edge it bounds no tile interior);
    ; tiles without the first flag (nothing to accumulate) and no crossing
    movaps xmm8, xmm1
    mulss xmm8, [strip_f_quarter]
    FLOOR_SS ebx, xmm8, xmm9
    lea eax, [rbx*4]
    cvtsi2ss xmm9, eax
    ucomiss xmm9, xmm1
    je .tile_next_line
    mov eax, ebx
    sub eax, [rbp + SB_TCY0]
    jl .tile_next_line
    cmp eax, [rbp + SB_NBANDS]
    jge .tile_next_line
    mov [rbp + SB_KMAX], ebx
    xor r11d, r11d
    movaps xmm10, xmm0
    movaps xmm11, xmm2
    mov r8d, [rbp + SB_NCOLS]
    dec r8d
    mov r10d, -1
    jmp .tile_cols
.tile_pass_done:
    cmp dword [rbp + SB_MODE], 0
    jne .sort
    mov [rbp + SB_NTILES], r14
    mov [r15 + SW_TILE_COUNT], r14d
    lea rdi, [r14*TILE_SIZE]
    call .carve
    jc .budget
    mov [rbp + SB_TILES], rax
    lea rdi, [r14*TILE_SIZE]
    call .carve
    jc .budget
    mov [rbp + SB_TEMP], rax
    mov dword [rbp + SB_MODE], 1
    jmp .tile_pass

; rdi = bytes -> rax 16-aligned block from the buffer, CF = budget.
.carve:
    mov rax, [r15 + SW_USED]
    add rax, 15
    and rax, -16
    lea rcx, [rax + rdi]
    cmp rcx, [r15 + SW_CAP]
    ja .carve_full
    mov [r15 + SW_USED], rcx
    add rax, [r15 + SW_BUF]
    clc
    ret
.carve_full:
    stc
    ret

.sort:
    ; ---- 4. LSD radix sort on TILE_KEY, 8-bit digits
    xor ebx, ebx                    ; shift
.sort_pass:
    cmp ebx, 32
    jae .sorted
    mov rdi, rsp
    xor eax, eax
    mov ecx, 256
    rep stosd
    mov rsi, [rbp + SB_TILES]
    mov r8, [rbp + SB_NTILES]
    xor edx, edx
.sort_count:
    cmp rdx, r8
    jae .sort_counted
    mov eax, [rsi + rdx*8 + TILE_KEY]
    mov ecx, ebx
    shr eax, cl
    movzx eax, al
    inc dword [rsp + rax*4]
    inc rdx
    jmp .sort_count
.sort_counted:
    ; skip a pass whose digit is the same for every key; else prefix sums
    xor ecx, ecx
    xor edx, edx                    ; running offset
.sort_prefix:
    mov eax, [rsp + rcx*4]
    cmp rax, r8
    je .sort_skip
    mov [rsp + rcx*4], edx
    add edx, eax
    inc ecx
    cmp ecx, 256
    jb .sort_prefix
    mov rdi, [rbp + SB_TEMP]
    xor edx, edx
.sort_scatter:
    cmp rdx, r8
    jae .sort_swap
    mov r9, [rsi + rdx*8]
    mov eax, r9d
    mov ecx, ebx
    shr eax, cl
    movzx eax, al
    mov ecx, [rsp + rax*4]
    inc dword [rsp + rax*4]
    mov [rdi + rcx*8], r9
    inc rdx
    jmp .sort_scatter
.sort_swap:
    mov [rbp + SB_TILES], rdi
    mov [rbp + SB_TEMP], rsi
.sort_skip:
    add ebx, 8
    jmp .sort_pass
.sorted:
    mov rax, [rbp + SB_TILES]
    mov [r15 + SW_TILES], rax

    ; ---- 5. strip count, widest strip, alpha bytes
    xor r12d, r12d                  ; tile
    xor r13d, r13d                  ; strips
    xor r14d, r14d                  ; widest (tiles)
    xor ebx, ebx                    ; alpha bytes
    mov rsi, [rbp + SB_TILES]
    mov r8, [rbp + SB_NTILES]
.count_strip:
    cmp r12, r8
    jae .counted
    mov ecx, [rsi + r12*8 + TILE_KEY]   ; strip start key
    mov edx, ecx                    ; last key
.count_extend:
    inc r12
    cmp r12, r8
    jae .count_close
    mov eax, [rsi + r12*8 + TILE_KEY]
    cmp eax, edx
    je .count_extend
    lea r9d, [rdx + 1]
    cmp eax, r9d
    jne .count_close
    test ax, ax                     ; column 0 of a new band never adjoins
    jz .count_close
    mov edx, eax
    jmp .count_extend
.count_close:
    inc r13d
    sub edx, ecx
    inc edx                         ; tiles
    cmp edx, r14d
    cmovg r14d, edx
    shl edx, 4
    add rbx, rdx
    jmp .count_strip
.counted:
    mov [rbp + SB_NSTRIPS], r13d
    mov [r15 + SW_STRIP_COUNT], r13d
    mov [rbp + SB_MAXW], r14d
    mov [rbp + SB_ALPHAB], rbx
    mov eax, r13d
    imul rdi, rax, STRIP_SIZE
    call .carve
    jc .budget
    mov [r15 + SW_STRIPS], rax
    mov edi, [r15 + SW_ROW_COUNT]
    inc edi
    shl rdi, 2
    call .carve
    jc .budget
    mov [r15 + SW_ROWS], rax
    mov edi, [rbp + SB_MAXW]
    shl edi, 2
    add edi, 2
    shl rdi, 4                      ; 4 rows x (w + 2) f32
    call .carve
    jc .budget
    mov [r15 + SW_ACC], rax
    mov rdi, [rbp + SB_ALPHAB]
    call .carve
    jc .budget
    mov [r15 + SW_ALPHA], rax

    ; ---- 6. strips: winding, fill runs, fine rasterization
    mov dword [rbp + SB_TI], 0
    mov dword [rbp + SB_SIDX], 0
    mov dword [rbp + SB_BAND], -1
    mov qword [rbp + SB_PEND], 0
    mov dword [rbp + SB_AOFF], 0
.strip:
    mov eax, [rbp + SB_TI]
    cmp rax, [rbp + SB_NTILES]
    jae .strips_done
    mov rsi, [rbp + SB_TILES]
    mov ecx, [rsi + rax*8 + TILE_KEY]
    mov edx, ecx
    shr edx, 16                     ; band
    cmp edx, [rbp + SB_BAND]
    je .strip_same_band
    call .close_pending_clip        ; previous band's last strip
    mov [rbp + SB_BAND], edx
    mov dword [rbp + SB_WIND], 0
.strip_same_band:
    ; geometry
    movzx eax, cx
    add eax, [rbp + SB_TCX0]
    shl eax, 2
    mov [rbp + SB_SX], eax
    mov eax, edx
    add eax, [rbp + SB_TCY0]
    shl eax, 2
    mov [rbp + SB_SY], eax
    ; a pending fill run ends at this strip
    mov rdi, [rbp + SB_PEND]
    test rdi, rdi
    jz .strip_no_pend
    mov eax, [rbp + SB_SX]
    mov [rdi + STRIP_FILL_X1], eax
    mov qword [rbp + SB_PEND], 0
.strip_no_pend:
    ; extent and winding of the tile run
    mov eax, [rbp + SB_WIND]
    mov [rbp + SB_W0], eax
    mov r12d, [rbp + SB_TI]
    mov r8, [rbp + SB_NTILES]
    mov edx, ecx                    ; last key
.strip_extend:
    mov eax, [rsi + r12*8 + TILE_INFO]
    shl eax, 1
    sar eax, 30                     ; top-crossing winding -1, 0, +1
    add [rbp + SB_WIND], eax
    inc r12
    cmp r12, r8
    jae .strip_end
    mov eax, [rsi + r12*8 + TILE_KEY]
    cmp eax, edx
    je .strip_extend
    lea r9d, [rdx + 1]
    cmp eax, r9d
    jne .strip_end
    test ax, ax
    jz .strip_end
    mov edx, eax
    jmp .strip_extend
.strip_end:
    mov [rbp + SB_TEND], r12d
    sub edx, ecx
    inc edx
    shl edx, 2
    mov [rbp + SB_SW], edx
    ; zero the accumulator: 4 rows of (w + 2) f32
    mov rdi, [r15 + SW_ACC]
    lea ecx, [rdx + 2]
    shl ecx, 2
    xor eax, eax
    rep stosd
    ; accumulate every line once, at its first tile in this band
    mov r12d, [rbp + SB_TI]
.strip_lines:
    cmp r12d, [rbp + SB_TEND]
    jae .strip_resolve
    mov rsi, [rbp + SB_TILES]
    mov eax, [rsi + r12*8 + TILE_INFO]
    inc r12d
    test eax, TILE_FIRST
    jz .strip_lines
    and eax, TILE_LINE_MASK
    shl rax, 4
    mov rdi, [r15 + SW_LINES]
    add rdi, rax
    mov rsi, [r15 + SW_ACC]
    mov edx, [rbp + SB_SW]
    add edx, 2
    cvtsi2ss xmm0, dword [rbp + SB_SY]
    cvtsi2ss xmm1, dword [rbp + SB_SX]
    cvtsi2ss xmm2, dword [rbp + SB_SW]
    call strip_raster_line
    jmp .strip_lines
.strip_resolve:
    xor ebx, ebx
.strip_row:
    mov eax, [rbp + SB_SW]
    lea ecx, [rax + 2]
    imul ecx, ebx
    mov rdi, [r15 + SW_ACC]
    lea rdi, [rdi + rcx*4]
    mov ecx, [rbp + SB_AOFF]
    mov edx, eax
    imul edx, ebx
    add ecx, edx
    mov rsi, [r15 + SW_ALPHA]
    add rsi, rcx
    mov edx, eax
    mov ecx, [rbp + SB_W0]
    mov r8d, [r15 + SW_RULE]
    call strip_resolve
    inc ebx
    cmp ebx, 4
    jb .strip_row
    ; strip record
    mov eax, [rbp + SB_SIDX]
    imul rdi, rax, STRIP_SIZE
    add rdi, [r15 + SW_STRIPS]
    mov eax, [rbp + SB_SX]
    mov [rdi + STRIP_X], eax
    mov eax, [rbp + SB_SY]
    mov [rdi + STRIP_Y], eax
    mov eax, [rbp + SB_SW]
    mov [rdi + STRIP_W], eax
    mov ecx, [rbp + SB_AOFF]
    mov [rdi + STRIP_ALPHA], ecx
    lea ecx, [rcx + rax*4]
    mov [rbp + SB_AOFF], ecx
    add eax, [rbp + SB_SX]
    mov [rdi + STRIP_FILL_X1], eax  ; no run unless the rule fills the gap
    mov eax, [rbp + SB_WIND]
    test eax, eax
    jz .strip_done_one
    cmp dword [r15 + SW_RULE], PATH_RULE_EVENODD
    jne .strip_fills
    test eax, 1
    jz .strip_done_one
.strip_fills:
    mov [rbp + SB_PEND], rdi
.strip_done_one:
    inc dword [rbp + SB_SIDX]
    mov eax, [rbp + SB_TEND]
    mov [rbp + SB_TI], eax
    jmp .strip

; The pending strip (last of its band) fills to the clip's right edge.
.close_pending_clip:
    mov rdi, [rbp + SB_PEND]
    test rdi, rdi
    jz .close_none
    mov eax, [r15 + SW_CX1]
    cmp eax, [rdi + STRIP_FILL_X1]
    jle .close_clear
    mov [rdi + STRIP_FILL_X1], eax
.close_clear:
    mov qword [rbp + SB_PEND], 0
.close_none:
    ret

.strips_done:
    call .close_pending_clip
    ; row index: first strip at or below each 32-pixel row top
    mov rdi, [r15 + SW_ROWS]
    mov rsi, [r15 + SW_STRIPS]
    xor ecx, ecx                    ; row
    xor edx, edx                    ; strip
    mov r8d, [r15 + SW_ROW_Y0]
.row_index:
    cmp ecx, [r15 + SW_ROW_COUNT]
    ja .rows_done
.row_seek:
    cmp edx, [r15 + SW_STRIP_COUNT]
    jae .row_store
    imul eax, edx, STRIP_SIZE
    cmp [rsi + rax + STRIP_Y], r8d
    jge .row_store
    inc edx
    jmp .row_seek
.row_store:
    mov [rdi + rcx*4], edx
    add r8d, STRIP_ROW_PX
    inc ecx
    jmp .row_index
.rows_done:
    ; covered bounds: strips plus fill runs, inside the clip
    mov ecx, [r15 + SW_STRIP_COUNT]
    test ecx, ecx
    jz .ok
    mov eax, 0x7FFFFFFF             ; min x
    mov edx, 0x80000000             ; max x
    xor r8d, r8d
.bounds:
    imul r9d, r8d, STRIP_SIZE
    mov r10d, [rsi + r9 + STRIP_X]
    cmp r10d, eax
    cmovl eax, r10d
    mov r10d, [rsi + r9 + STRIP_FILL_X1]
    cmp r10d, edx
    cmovg edx, r10d
    inc r8d
    cmp r8d, ecx
    jb .bounds
    mov r10d, [r15 + SW_CX0]
    cmp eax, r10d
    cmovl eax, r10d
    mov r10d, [r15 + SW_CX1]
    cmp edx, r10d
    cmovg edx, r10d
    mov [r15 + SW_BX0], eax
    mov [r15 + SW_BX1], edx
    mov eax, [rsi + STRIP_Y]
    mov r10d, [r15 + SW_CY0]
    cmp eax, r10d
    cmovl eax, r10d
    mov [r15 + SW_BY0], eax
    dec ecx
    imul ecx, ecx, STRIP_SIZE
    mov eax, [rsi + rcx + STRIP_Y]
    add eax, STRIP_TILE_PX
    mov r10d, [r15 + SW_CY1]
    cmp eax, r10d
    cmovg eax, r10d
    mov [r15 + SW_BY1], eax
    jmp .ok
.empty:
    ; an empty clip is a valid, empty result
    mov dword [r15 + SW_ROW_COUNT], 0
.ok:
    xor eax, eax
    jmp .out
.budget:
    xor eax, eax
    mov [r15 + SW_LINE_COUNT], eax
    mov [r15 + SW_TILE_COUNT], eax
    mov [r15 + SW_STRIP_COUNT], eax
    mov [r15 + SW_ROW_COUNT], eax
    mov [r15 + SW_BX0], eax
    mov [r15 + SW_BX1], eax
    mov eax, STRIP_E_BUDGET
    jmp .out
.invalid:
    mov eax, STRIP_E_INVALID
.out:
    add rsp, SB_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ----------------------------------------------------- fine rasterization --
; Accumulate one line's signed area into a strip's 4-row accumulator.
; rdi = line, rsi = row 0 of the accumulator, edx = row stride in f32
; (strip width + 2), xmm0 = band top y, xmm1 = strip left x, xmm2 = strip
; width.  Each row slice of the line, (xa, ya)-(xb, yb) with dy = yb - ya
; and d = +-dy, adds the area right of it to a[] so that the prefix sum of
; a[] is the coverage (font-rs accumulation; exact for straight lines).
strip_raster_line:
    movss xmm3, [rdi + LINE_X0]
    movss xmm4, [rdi + LINE_Y0]
    movss xmm5, [rdi + LINE_X1]
    movss xmm6, [rdi + LINE_Y1]
    movss xmm15, [strip_f_one]
    ucomiss xmm4, xmm6
    jb .oriented
    movaps xmm7, xmm3
    movaps xmm3, xmm5
    movaps xmm5, xmm7
    movaps xmm7, xmm4
    movaps xmm4, xmm6
    movaps xmm6, xmm7
    movss xmm15, [strip_f_m1]
.oriented:
    subss xmm3, xmm1                ; strip-relative x
    subss xmm5, xmm1
    movaps xmm7, xmm5
    subss xmm7, xmm3
    movaps xmm8, xmm6
    subss xmm8, xmm4
    divss xmm7, xmm8                ; dx/dy
    ; rows [max(0, floor(yt - top)), min(4, ceil(yb - top)))
    movaps xmm8, xmm4
    subss xmm8, xmm0
    FLOOR_SS r8d, xmm8, xmm9
    xor eax, eax
    cmp r8d, eax
    cmovl r8d, eax
    movaps xmm8, xmm6
    subss xmm8, xmm0
    CEIL_SS r9d, xmm8, xmm9
    mov eax, 4
    cmp r9d, eax
    cmovg r9d, eax
.row:
    cmp r8d, r9d
    jge .done
    cvtsi2ss xmm8, r8d
    addss xmm8, xmm0                ; row top
    movaps xmm9, xmm8
    addss xmm9, [strip_f_one]       ; row bottom
    maxss xmm8, xmm4                ; ya
    minss xmm9, xmm6                ; yb
    ucomiss xmm9, xmm8
    jbe .next_row
    movaps xmm10, xmm3              ; xa
    ucomiss xmm8, xmm4
    jbe .xa_done
    movaps xmm10, xmm8
    subss xmm10, xmm4
    mulss xmm10, xmm7
    addss xmm10, xmm3
.xa_done:
    movaps xmm11, xmm5              ; xb
    ucomiss xmm9, xmm6
    jae .xb_done
    movaps xmm11, xmm9
    subss xmm11, xmm4
    mulss xmm11, xmm7
    addss xmm11, xmm3
.xb_done:
    xorps xmm12, xmm12
    maxss xmm10, xmm12
    minss xmm10, xmm2
    maxss xmm11, xmm12
    minss xmm11, xmm2
    movaps xmm12, xmm9
    subss xmm12, xmm8
    mulss xmm12, xmm15              ; d
    movaps xmm13, xmm10
    minss xmm13, xmm11              ; x0
    maxss xmm11, xmm10              ; x1
    ; row pointer
    mov eax, r8d
    imul eax, edx
    lea r10, [rsi + rax*4]
    cvttss2si ecx, xmm13            ; x0i = floor(x0), x0 >= 0
    CEIL_SS r11d, xmm11, xmm14      ; x1i
    cvtsi2ss xmm14, ecx             ; x0floor
    lea eax, [rcx + 1]
    cmp r11d, eax
    jg .multi
    ; one pixel column: split d by the midpoint
    movaps xmm10, xmm13
    addss xmm10, xmm11
    mulss xmm10, [strip_f_half]
    subss xmm10, xmm14              ; xmf
    mulss xmm10, xmm12              ; d * xmf
    movss xmm8, [r10 + rcx*4]
    addss xmm8, xmm12
    subss xmm8, xmm10
    movss [r10 + rcx*4], xmm8
    movss xmm8, [r10 + rcx*4 + 4]
    addss xmm8, xmm10
    movss [r10 + rcx*4 + 4], xmm8
    jmp .next_row
.multi:
    movaps xmm8, xmm11
    subss xmm8, xmm13
    movss xmm9, [strip_f_one]
    divss xmm9, xmm8                ; s = 1 / (x1 - x0)
    movaps xmm10, xmm13
    subss xmm10, xmm14              ; x0f
    movss xmm8, [strip_f_one]
    subss xmm8, xmm10
    mulss xmm8, xmm8
    mulss xmm8, xmm9
    mulss xmm8, [strip_f_half]      ; a0 = s (1 - x0f)^2 / 2
    cvtsi2ss xmm14, r11d
    subss xmm11, xmm14
    addss xmm11, [strip_f_one]      ; x1f = x1 - x1ceil + 1
    mulss xmm11, xmm11
    mulss xmm11, xmm9
    mulss xmm11, [strip_f_half]     ; am = s x1f^2 / 2
    movaps xmm13, xmm8
    mulss xmm13, xmm12
    addss xmm13, [r10 + rcx*4]
    movss [r10 + rcx*4], xmm13      ; a[x0i] += d a0
    lea eax, [rcx + 2]
    cmp r11d, eax
    jne .wide
    movss xmm13, [strip_f_one]
    subss xmm13, xmm8
    subss xmm13, xmm11
    mulss xmm13, xmm12
    addss xmm13, [r10 + rcx*4 + 4]
    movss [r10 + rcx*4 + 4], xmm13  ; a[x0i + 1] += d (1 - a0 - am)
    jmp .last
.wide:
    movss xmm13, [strip_f_three_half]
    subss xmm13, xmm10
    mulss xmm13, xmm9               ; a1 = s (1.5 - x0f)
    movaps xmm14, xmm13
    subss xmm14, xmm8
    mulss xmm14, xmm12
    addss xmm14, [r10 + rcx*4 + 4]
    movss [r10 + rcx*4 + 4], xmm14  ; a[x0i + 1] += d (a1 - a0)
    movaps xmm14, xmm9
    mulss xmm14, xmm12              ; d s
    lea eax, [rcx + 2]
    lea edi, [r11 - 1]
.mid:
    cmp eax, edi
    jge .mid_done
    movss xmm8, [r10 + rax*4]
    addss xmm8, xmm14
    movss [r10 + rax*4], xmm8
    inc eax
    jmp .mid
.mid_done:
    mov eax, r11d
    sub eax, ecx
    sub eax, 3
    cvtsi2ss xmm8, eax
    mulss xmm8, xmm9
    addss xmm8, xmm13               ; a2 = a1 + (x1i - x0i - 3) s
    movss xmm14, [strip_f_one]
    subss xmm14, xmm8
    subss xmm14, xmm11
    mulss xmm14, xmm12
    addss xmm14, [r10 + rdi*4]
    movss [r10 + rdi*4], xmm14      ; a[x1i - 1] += d (1 - a2 - am)
.last:
    mulss xmm11, xmm12
    addss xmm11, [r10 + r11*4]
    movss [r10 + r11*4], xmm11      ; a[x1i] += d am
.next_row:
    inc r8d
    jmp .row
.done:
    ret

; Prefix-sum one accumulator row into alpha.  rdi = f32 row, rsi = u8 out,
; edx = pixels, ecx = winding left of the strip, r8d = PATH_RULE_*.
strip_resolve:
    cvtsi2ss xmm0, ecx
    movss xmm3, [strip_abs_mask]
    movss xmm4, [strip_f_one]
    movss xmm5, [strip_f_255]
    movss xmm6, [strip_f_half]
    movss xmm7, [strip_f_two]
    xor ecx, ecx
    cmp r8d, PATH_RULE_EVENODD
    je .evenodd
.nonzero:
    cmp ecx, edx
    jae .done
    addss xmm0, [rdi + rcx*4]
    movaps xmm1, xmm0
    andps xmm1, xmm3
    minss xmm1, xmm4
    mulss xmm1, xmm5
    addss xmm1, xmm6
    cvttss2si eax, xmm1
    mov [rsi + rcx], al
    inc ecx
    jmp .nonzero
.evenodd:
    cmp ecx, edx
    jae .done
    addss xmm0, [rdi + rcx*4]
    movaps xmm1, xmm0
    andps xmm1, xmm3                ; t = |a|
    movaps xmm2, xmm1
    mulss xmm2, xmm6
    cvttss2si eax, xmm2
    cvtsi2ss xmm2, eax
    addss xmm2, xmm2
    subss xmm1, xmm2                ; t mod 2
    movaps xmm2, xmm7
    subss xmm2, xmm1
    minss xmm1, xmm2                ; min(t, 2 - t)
    maxss xmm1, [strip_zero]
    mulss xmm1, xmm5
    addss xmm1, xmm6
    cvttss2si eax, xmm1
    mov [rsi + rcx], al
    inc ecx
    jmp .evenodd
.done:
    ret

; Region of a built work record intersected with an image (and an optional
; clip {x0, y0, x1, y1}) into [rdx] = {x0, y0, x1, y1}.  rdi = work,
; rsi = image, rcx = clip or 0 -> ZF set when empty.
strip_region:
    mov eax, [rdi + SW_CX0]
    xor r8d, r8d
    cmp eax, r8d
    cmovl eax, r8d
    mov [rdx + 0], eax
    mov eax, [rdi + SW_CY0]
    cmp eax, r8d
    cmovl eax, r8d
    mov [rdx + 4], eax
    mov eax, [rdi + SW_CX1]
    mov r8d, [rsi + IMG_W]
    cmp eax, r8d
    cmovg eax, r8d
    mov [rdx + 8], eax
    mov eax, [rdi + SW_CY1]
    mov r8d, [rsi + IMG_H]
    cmp eax, r8d
    cmovg eax, r8d
    mov [rdx + 12], eax
    test rcx, rcx
    jz .check
    mov eax, [rcx + 0]
    cmp eax, [rdx + 0]
    jle .c1
    mov [rdx + 0], eax
.c1:
    mov eax, [rcx + 4]
    cmp eax, [rdx + 4]
    jle .c2
    mov [rdx + 4], eax
.c2:
    mov eax, [rcx + 8]
    cmp eax, [rdx + 8]
    jge .c3
    mov [rdx + 8], eax
.c3:
    mov eax, [rcx + 12]
    cmp eax, [rdx + 12]
    jge .check
    mov [rdx + 12], eax
.check:
    mov eax, [rdx + 0]
    cmp eax, [rdx + 8]
    jge .empty
    mov eax, [rdx + 4]
    cmp eax, [rdx + 12]
    jge .empty
    or eax, 1                       ; clear ZF
    ret
.empty:
    xor eax, eax
    ret

; ----------------------------------------------------------- strip_fill_a8 --
; rdi = work, rsi = A8 image -> eax 0 | 1.  Every pixel of clip ∩ image is
; stored: 0 outside the shape, alpha on strips, 255 on fill runs.
strip_fill_a8:
    push rbx
    push r12
    sub rsp, 24
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call image_validate
    test eax, eax
    jz .bad
    cmp dword [r12 + IMG_FORMAT], IMG_FMT_A8
    jne .bad
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rsp
    xor ecx, ecx
    call strip_region
    jz .ok
    mov rax, [r12 + IMG_PLANES]
    mov edx, [rax + PLN_PITCH]
    movsxd rsi, dword [rsp + 4]
    imul rsi, rdx
    add rsi, [rax + PLN_BASE]
    movsxd rcx, dword [rsp + 0]
    add rsi, rcx
    mov rdi, rbx
    mov rcx, rsp
    call strip_coverage
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 24
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------- strip_coverage --
; rdi = work, rsi = destination byte of pixel (x0, y0), edx = destination
; pitch in bytes, rcx = rect i32 {x0, y0, x1, y1} (half-open, device pixels).
; Stores the coverage of every rect pixel: 0 outside the shape and the work
; clip, the strip alpha on strips, 255 on fill runs.  Strips come from the
; 32-pixel row index and a binary search per 4-row band (as in
; strip_composite), so the cost is O(rect pixels + log strips + strips
; meeting the rect).  Writes only the rect, so tile workers may extract one
; built work record into private tile masks concurrently.
SCV_RECT   = 0                      ; i32 x0, y0, x1, y1 (caller rect)
SCV_REGION = 16                     ; rect ∩ work clip
SCV_BAND   = 32
SCV_HI     = 36
SCV_ROW    = 40
SCV_FRAME  = 56
strip_coverage:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SCV_FRAME
    mov r15, rdi
    mov r12, rsi
    mov r13d, edx                   ; pitch (zero-extended)
    mov eax, [rcx + 0]
    mov [rsp + SCV_RECT + 0], eax
    mov eax, [rcx + 4]
    mov [rsp + SCV_RECT + 4], eax
    mov eax, [rcx + 8]
    mov [rsp + SCV_RECT + 8], eax
    mov eax, [rcx + 12]
    mov [rsp + SCV_RECT + 12], eax
    mov ecx, [rsp + SCV_RECT + 8]
    sub ecx, [rsp + SCV_RECT + 0]
    jle .done
    mov ebx, [rsp + SCV_RECT + 12]
    sub ebx, [rsp + SCV_RECT + 4]
    jle .done
    mov rdx, r12
.clear:
    mov rdi, rdx
    mov r8d, ecx
    xor eax, eax
    rep stosb
    mov ecx, r8d
    add rdx, r13
    dec ebx
    jnz .clear
    cmp dword [r15 + SW_STRIP_COUNT], 0
    je .done
    ; region = rect ∩ work clip
    xor edx, edx
.region:
    mov eax, [rsp + SCV_RECT + rdx*4]
    mov ecx, [r15 + SW_CX0 + rdx*4]
    cmp edx, 2
    jae .region_hi
    cmp eax, ecx
    cmovl eax, ecx
    jmp .region_store
.region_hi:
    cmp eax, ecx
    cmovg eax, ecx
.region_store:
    mov [rsp + SCV_REGION + rdx*4], eax
    inc edx
    cmp edx, 4
    jb .region
    mov eax, [rsp + SCV_REGION + 0]
    cmp eax, [rsp + SCV_REGION + 8]
    jge .done
    mov eax, [rsp + SCV_REGION + 4]
    cmp eax, [rsp + SCV_REGION + 12]
    jge .done
    and eax, not (STRIP_TILE_PX - 1)
    mov [rsp + SCV_BAND], eax
.band:
    mov eax, [rsp + SCV_BAND]
    cmp eax, [rsp + SCV_REGION + 12]
    jge .done
    sub eax, [r15 + SW_ROW_Y0]
    sar eax, STRIP_ROW_SHIFT
    mov rcx, [r15 + SW_ROWS]
    mov ebx, [rcx + rax*4]          ; lo
    mov edx, [rcx + rax*4 + 4]      ; hi
    mov [rsp + SCV_HI], edx
    ; first strip below this band, or in it with a fill end right of x0
    mov r8, [r15 + SW_STRIPS]
    mov r9d, [rsp + SCV_BAND]
    mov r10d, [rsp + SCV_REGION + 0]
.search:
    cmp ebx, edx
    jae .strip
    lea eax, [rbx + rdx]
    shr eax, 1
    imul ecx, eax, STRIP_SIZE
    cmp [r8 + rcx + STRIP_Y], r9d
    jg .search_left
    jl .search_right
    cmp [r8 + rcx + STRIP_FILL_X1], r10d
    jg .search_left
.search_right:
    lea ebx, [rax + 1]
    jmp .search
.search_left:
    mov edx, eax
    jmp .search
.strip:
    cmp ebx, [rsp + SCV_HI]
    jae .band_next
    imul ebp, ebx, STRIP_SIZE
    add rbp, [r15 + SW_STRIPS]
    mov eax, [rsp + SCV_BAND]
    cmp [rbp + STRIP_Y], eax
    jne .band_next
    mov eax, [rbp + STRIP_X]
    cmp eax, [rsp + SCV_REGION + 8]
    jge .band_next
    mov eax, [rsp + SCV_BAND]
    cmp eax, [rsp + SCV_REGION + 4]
    jge .row_first
    mov eax, [rsp + SCV_REGION + 4]
.row_first:
    mov [rsp + SCV_ROW], eax
.row:
    mov eax, [rsp + SCV_ROW]
    cmp eax, [rsp + SCV_REGION + 12]
    jge .strip_next
    mov ecx, [rsp + SCV_BAND]
    add ecx, STRIP_TILE_PX
    cmp eax, ecx
    jge .strip_next
    ; r14 = destination address of device pixel (0, row)
    sub eax, [rsp + SCV_RECT + 4]
    imul rax, r13
    lea r14, [r12 + rax]
    movsxd rax, dword [rsp + SCV_RECT + 0]
    sub r14, rax
    ; alpha span [max(x, rx0), min(x + w, rx1))
    mov eax, [rbp + STRIP_X]
    cmp eax, [rsp + SCV_REGION + 0]
    cmovl eax, [rsp + SCV_REGION + 0]
    mov ecx, [rbp + STRIP_X]
    add ecx, [rbp + STRIP_W]
    cmp ecx, [rsp + SCV_REGION + 8]
    cmovg ecx, [rsp + SCV_REGION + 8]
    sub ecx, eax
    jle .fill
    movsxd rdi, eax
    add rdi, r14
    mov edx, [rsp + SCV_ROW]
    sub edx, [rsp + SCV_BAND]
    imul edx, [rbp + STRIP_W]
    add edx, [rbp + STRIP_ALPHA]
    add edx, eax
    sub edx, [rbp + STRIP_X]
    mov rsi, [r15 + SW_ALPHA]
    add rsi, rdx
    rep movsb
.fill:
    mov eax, [rbp + STRIP_X]
    add eax, [rbp + STRIP_W]
    cmp eax, [rsp + SCV_REGION + 0]
    cmovl eax, [rsp + SCV_REGION + 0]
    mov ecx, [rbp + STRIP_FILL_X1]
    cmp ecx, [rsp + SCV_REGION + 8]
    cmovg ecx, [rsp + SCV_REGION + 8]
    sub ecx, eax
    jle .row_next
    movsxd rdi, eax
    add rdi, r14
    mov al, 255
    rep stosb
.row_next:
    inc dword [rsp + SCV_ROW]
    jmp .row
.strip_next:
    inc ebx
    jmp .strip
.band_next:
    add dword [rsp + SCV_BAND], STRIP_TILE_PX
    jmp .band
.done:
    add rsp, SCV_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------- strip_composite --
; Frame offsets from rsp.
SC_REGION = 0                       ; i32 x0, y0, x1, y1
SC_BS     = 16                      ; BS_SIZE span source
SC_BASE   = SC_BS + BS_SIZE         ; qword pixel base
SC_PITCH  = SC_BASE + 8             ; u32
SC_BPP    = SC_PITCH + 4            ; u32
SC_FMT    = SC_BPP + 4              ; u32
SC_SOLID  = SC_FMT + 4              ; u32 paint is BLEND_SRC_SOLID
SC_BAND   = SC_SOLID + 4            ; i32
SC_HI     = SC_BAND + 4             ; u32 strip range end of the row
SC_ROW    = SC_HI + 4               ; i32 pixel row
SC_FRAME  = (SC_ROW + 4 + 15) and not 15

strip_composite:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SC_FRAME + 8
    mov r15, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, rsi
    call image_validate
    test eax, eax
    jz .bad
    mov eax, [r13 + BS_KIND]
    cmp eax, BLEND_SRC_SOLID
    je .paint_ok
    cmp eax, BLEND_SRC_PREMUL
    jbe .bad                        ; per-pixel row kinds are not paints
.paint_ok:
    xor ecx, ecx
    cmp eax, BLEND_SRC_SOLID
    sete cl
    mov [rsp + SC_SOLID], ecx
    ; local copy of the paint
    lea rdi, [rsp + SC_BS]
    mov rsi, r13
    mov ecx, BS_SIZE
    rep movsb
    mov edi, [r12 + IMG_FORMAT]
    mov [rsp + SC_FMT], edi
    call image_bpp
    test eax, eax
    jz .bad
    mov [rsp + SC_BPP], eax
    mov rax, [r12 + IMG_PLANES]
    mov rcx, [rax + PLN_BASE]
    mov [rsp + SC_BASE], rcx
    mov ecx, [rax + PLN_PITCH]
    mov [rsp + SC_PITCH], ecx
    cmp dword [r15 + SW_STRIP_COUNT], 0
    je .ok
    mov rdi, r15
    mov rsi, r12
    lea rdx, [rsp + SC_REGION]
    mov rcx, r14
    call strip_region
    jz .ok
    mov eax, [rsp + SC_REGION + 4]
    and eax, not (STRIP_TILE_PX - 1)
    mov [rsp + SC_BAND], eax
.band:
    mov eax, [rsp + SC_BAND]
    cmp eax, [rsp + SC_REGION + 12]
    jge .ok
    ; strips of this band lie in rows[r] .. rows[r + 1]
    sub eax, [r15 + SW_ROW_Y0]
    sar eax, STRIP_ROW_SHIFT
    mov rcx, [r15 + SW_ROWS]
    mov ebx, [rcx + rax*4]          ; lo
    mov edx, [rcx + rax*4 + 4]      ; hi
    mov [rsp + SC_HI], edx
    ; lower bound: first strip below this band, or in it with a fill end
    ; right of the region's x0
    mov r8, [r15 + SW_STRIPS]
    mov r9d, [rsp + SC_BAND]
    mov r10d, [rsp + SC_REGION + 0]
.search:
    cmp ebx, edx
    jae .found
    lea eax, [rbx + rdx]
    shr eax, 1
    imul ecx, eax, STRIP_SIZE
    cmp [r8 + rcx + STRIP_Y], r9d
    jg .search_left
    jl .search_right
    cmp [r8 + rcx + STRIP_FILL_X1], r10d
    jg .search_left
.search_right:
    lea ebx, [rax + 1]
    jmp .search
.search_left:
    mov edx, eax
    jmp .search
.found:
.strip:
    cmp ebx, [rsp + SC_HI]
    jae .band_next
    imul ebp, ebx, STRIP_SIZE
    add rbp, [r15 + SW_STRIPS]
    mov eax, [rsp + SC_BAND]
    cmp [rbp + STRIP_Y], eax
    jne .band_next
    mov eax, [rbp + STRIP_X]
    cmp eax, [rsp + SC_REGION + 8]
    jge .band_next
    ; rows of the band inside the region
    mov eax, [rsp + SC_BAND]
    cmp eax, [rsp + SC_REGION + 4]
    jge .row_first
    mov eax, [rsp + SC_REGION + 4]
.row_first:
    mov [rsp + SC_ROW], eax
.row:
    mov eax, [rsp + SC_ROW]
    cmp eax, [rsp + SC_REGION + 12]
    jge .strip_next
    mov ecx, [rsp + SC_BAND]
    add ecx, STRIP_TILE_PX
    cmp eax, ecx
    jge .strip_next
    ; alpha span [max(x, rx0), min(x + w, rx1))
    mov r14d, [rbp + STRIP_X]
    cmp r14d, [rsp + SC_REGION + 0]
    jge .a0
    mov r14d, [rsp + SC_REGION + 0]
.a0:
    mov ecx, [rbp + STRIP_X]
    add ecx, [rbp + STRIP_W]
    cmp ecx, [rsp + SC_REGION + 8]
    jle .a1
    mov ecx, [rsp + SC_REGION + 8]
.a1:
    sub ecx, r14d
    jle .fill
    mov eax, [rsp + SC_ROW]
    sub eax, [rsp + SC_BAND]
    imul eax, [rbp + STRIP_W]
    add eax, [rbp + STRIP_ALPHA]
    add eax, r14d
    sub eax, [rbp + STRIP_X]
    add rax, [r15 + SW_ALPHA]       ; coverage of the span's first pixel
    cmp dword [rsp + SC_SOLID], 0
    je .a_paint
    mov dword [rsp + SC_BS + BS_KIND], BLEND_SRC_A8
    mov [rsp + SC_BS + BS_DATA], rax
    jmp .a_blend
.a_paint:
    mov [rsp + SC_BS + BS_COVER], rax
.a_blend:
    call .blend
    jz .bad
.fill:
    mov r14d, [rbp + STRIP_X]
    add r14d, [rbp + STRIP_W]
    cmp r14d, [rsp + SC_REGION + 0]
    jge .f0
    mov r14d, [rsp + SC_REGION + 0]
.f0:
    mov ecx, [rbp + STRIP_FILL_X1]
    cmp ecx, [rsp + SC_REGION + 8]
    jle .f1
    mov ecx, [rsp + SC_REGION + 8]
.f1:
    sub ecx, r14d
    jle .row_next
    cmp dword [rsp + SC_SOLID], 0
    je .f_paint
    mov dword [rsp + SC_BS + BS_KIND], BLEND_SRC_SOLID
    jmp .f_blend
.f_paint:
    mov qword [rsp + SC_BS + BS_COVER], 0
.f_blend:
    call .blend
    jz .bad
.row_next:
    inc dword [rsp + SC_ROW]
    jmp .row
.strip_next:
    inc ebx
    jmp .strip
.band_next:
    add dword [rsp + SC_BAND], STRIP_TILE_PX
    jmp .band

; Blend ecx pixels from x = r14d on row SC_ROW -> ZF set on failure.
; (Called with one extra return address on the stack: locals at rsp + 8.)
.blend:
    mov eax, [rsp + 8 + SC_ROW]
    mov [rsp + 8 + SC_BS + BS_X], r14d
    mov [rsp + 8 + SC_BS + BS_Y], eax
    mov edx, [rsp + 8 + SC_PITCH]
    imul rax, rdx
    add rax, [rsp + 8 + SC_BASE]
    mov edx, [rsp + 8 + SC_BPP]
    imul edx, r14d
    lea rdi, [rax + rdx]
    mov esi, ecx
    mov edx, [rsp + 8 + SC_FMT]
    lea rcx, [rsp + 8 + SC_BS]
    call image_blend_span
    test eax, eax
    ret

.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, SC_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------- path_flatten --
; rdi = PATHREC, rsi = affine transform f32[6] (TR_*) or 0, rdx = output
; lines, rcx = capacity in lines -> eax 0 | PATH_E_BUDGET |
; PATH_E_MALFORMED, edx = lines written.  Every subpath is closed (fill
; semantics).  Quadratics and cubics are transformed (affine maps commute
; with Bezier evaluation), flattened by path_quadratic / path_cubic in 24.8
; at FLATTEN_TOL_24_8 (24/256 px), and emitted with their exact f32 end points so contours stay
; watertight.  The flattener's samples are staged inside the unused tail of
; the output: with k lines written and m = capacity - k, samples go to byte
; 16k + 8m, and writing line j (bytes 16(k + j)..+16) never overtakes the
; unread sample j + 1 at 16k + 8m + 8(j + 1).  Coordinates of curve points
; must lie within +-FLATTEN_COORD_MAX pixels (PATH_E_MALFORMED otherwise).
PF_ARGS   = 0                       ; 9 outgoing stack qwords
PF_CURX   = 72                      ; f32 current point
PF_CURY   = 76
PF_STARTX = 80                      ; f32 subpath start
PF_STARTY = 84
PF_OPEN   = 88                      ; u32 a subpath is open
PF_K      = 92                      ; u32 lines written
PF_SEG    = 96                      ; u32 next segment
PF_N      = 100                     ; u32 flattened samples
PF_PTS    = 104                     ; f32 transformed points 1..3
PF_ENDOFF = 128                     ; u32 offset of the curve end in PF_PTS
PF_X0     = 132                     ; i32 24.8 current point
PF_BASE   = 136                     ; qword staged samples
PF_Y0     = 144
PF_FRAME  = 152

path_flatten:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, PF_FRAME
    mov rbp, rsp
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    xor eax, eax
    mov [rbp + PF_OPEN], eax
    mov [rbp + PF_K], eax
    mov [rbp + PF_SEG], eax
.seg:
    mov eax, [rbp + PF_SEG]
    cmp eax, [r12 + PATHREC_COUNT]
    jae .end
    inc dword [rbp + PF_SEG]
    shl rax, 5
    mov rbx, [r12 + PATHREC_SEGS]
    add rbx, rax
    xor ecx, ecx
.xform:
    movss xmm0, [rbx + PSEG_X1 + rcx*8]
    movss xmm1, [rbx + PSEG_Y1 + rcx*8]
    test r13, r13
    jz .xform_store
    movss xmm2, [r13 + TR_A]
    mulss xmm2, xmm0
    movss xmm3, [r13 + TR_C]
    mulss xmm3, xmm1
    addss xmm2, xmm3
    addss xmm2, [r13 + TR_E]
    movss xmm3, [r13 + TR_B]
    mulss xmm3, xmm0
    movss xmm4, [r13 + TR_D]
    mulss xmm4, xmm1
    addss xmm3, xmm4
    addss xmm3, [r13 + TR_F]
    movaps xmm0, xmm2
    movaps xmm1, xmm3
.xform_store:
    movss [rbp + PF_PTS + rcx*8], xmm0
    movss [rbp + PF_PTS + rcx*8 + 4], xmm1
    inc ecx
    cmp ecx, 3
    jb .xform
    mov eax, [rbx + PSEG_VERB]
    cmp eax, PSEG_MOVE
    je .move
    cmp eax, PSEG_CLOSE
    ja .malformed
    cmp dword [rbp + PF_OPEN], 0
    je .malformed
    cmp eax, PSEG_LINE
    je .line
    cmp eax, PSEG_QUAD
    je .quad
    cmp eax, PSEG_CUBIC
    je .cubic
    call .close_sub
    jc .budget
    jmp .seg
.move:
    call .close_sub
    jc .budget
    mov eax, [rbp + PF_PTS + 0]
    mov [rbp + PF_CURX], eax
    mov [rbp + PF_STARTX], eax
    mov eax, [rbp + PF_PTS + 4]
    mov [rbp + PF_CURY], eax
    mov [rbp + PF_STARTY], eax
    mov dword [rbp + PF_OPEN], 1
    jmp .seg
.line:
    movss xmm0, [rbp + PF_PTS + 0]
    movss xmm1, [rbp + PF_PTS + 4]
    call .emit_to
    jc .budget
    jmp .seg
.quad:
    call .fix_current
    jc .malformed
    movss xmm0, [rbp + PF_PTS + 8]
    call .fix
    jc .malformed
    mov [rbp + PF_ARGS + 0], eax    ; x2
    movss xmm0, [rbp + PF_PTS + 12]
    call .fix
    jc .malformed
    mov [rbp + PF_ARGS + 8], eax    ; y2
    mov dword [rbp + PF_ARGS + 16], FLATTEN_TOL_24_8
    movss xmm0, [rbp + PF_PTS + 0]
    call .fix
    jc .malformed
    mov r8d, eax                    ; x1
    movss xmm0, [rbp + PF_PTS + 4]
    call .fix
    jc .malformed
    mov r9d, eax                    ; y1
    call .stage
    jc .budget
    mov edx, [rbp + PF_X0]
    mov ecx, [rbp + PF_Y0]
    call path_quadratic
    mov dword [rbp + PF_ENDOFF], 8
    jmp .curve_lines
.cubic:
    call .fix_current
    jc .malformed
    mov eax, [rbp + PF_X0]
    mov [rbp + PF_ARGS + 0], eax
    mov eax, [rbp + PF_Y0]
    mov [rbp + PF_ARGS + 8], eax
    xor ebx, ebx
.cubic_pts:
    movss xmm0, [rbp + PF_PTS + rbx*4]
    call .fix
    jc .malformed
    mov [rbp + PF_ARGS + 16 + rbx*8], eax
    inc ebx
    cmp ebx, 6
    jb .cubic_pts
    mov dword [rbp + PF_ARGS + 64], FLATTEN_TOL_24_8
    call .stage
    jc .budget
    call path_cubic
    mov dword [rbp + PF_ENDOFF], 16
.curve_lines:
    ; eax = samples including P0, or -1 when they do not fit
    cmp eax, 2
    jl .budget
    mov [rbp + PF_N], eax
    mov rbx, [rbp + PF_BASE]
    mov r8d, 1
.curve_sample:
    cmp r8d, [rbp + PF_N]
    jae .seg
    lea eax, [r8 + 1]
    cmp eax, [rbp + PF_N]
    jne .curve_mid
    mov ecx, [rbp + PF_ENDOFF]
    movss xmm0, [rbp + PF_PTS + rcx]
    movss xmm1, [rbp + PF_PTS + rcx + 4]
    jmp .curve_emit
.curve_mid:
    cvtsi2ss xmm0, dword [rbx + r8*8]
    mulss xmm0, [strip_f_inv256]
    cvtsi2ss xmm1, dword [rbx + r8*8 + 4]
    mulss xmm1, [strip_f_inv256]
.curve_emit:
    call .emit_to
    jc .budget
    inc r8d
    jmp .curve_sample

; Stage the flattener output -> rdi = sample base, esi = room, CF = full.
.stage:
    mov eax, [rbp + PF_K]
    mov rcx, r15
    sub rcx, rax                    ; m = capacity - k
    cmp rcx, 2
    jb .stage_full
    mov esi, 0x7FFFFFFF
    cmp rcx, rsi
    cmovb esi, ecx
    mov rdi, rax
    shl rdi, 4
    add rdi, r14
    lea rdi, [rdi + rcx*8]          ; 16k + 8m
    mov [rbp + PF_BASE], rdi
    clc
    ret
.stage_full:
    stc
    ret

; current point -> PF_X0 / PF_Y0 in 24.8; CF when out of range
.fix_current:
    movss xmm0, [rbp + PF_CURX]
    call .fix
    jc .fix_out
    mov [rbp + PF_X0], eax
    movss xmm0, [rbp + PF_CURY]
    call .fix
    jc .fix_out
    mov [rbp + PF_Y0], eax
.fix_out:
    ret

; xmm0 f32 -> eax 24.8 rounded to nearest; CF when |x| >= FLATTEN_COORD_MAX
; (NaN included).
.fix:
    movaps xmm1, xmm0
    andps xmm1, [strip_abs_mask]
    ucomiss xmm1, [strip_f_coord_max]
    jae .fix_bad
    mulss xmm0, [strip_f_256]
    cvtss2si eax, xmm0
    clc
    ret
.fix_bad:
    stc
    ret

; Close the open subpath back to its start (no line when already there).
.close_sub:
    cmp dword [rbp + PF_OPEN], 0
    je .close_done
    movss xmm0, [rbp + PF_STARTX]
    movss xmm1, [rbp + PF_STARTY]
    ucomiss xmm0, [rbp + PF_CURX]
    jne .emit_to
    jp .emit_to
    ucomiss xmm1, [rbp + PF_CURY]
    jne .emit_to
    jp .emit_to
.close_done:
    clc
    ret

; Line from the current point to (xmm0, xmm1), which becomes current;
; CF = budget.  Clobbers rax and xmm2.
.emit_to:
    mov eax, [rbp + PF_K]
    cmp rax, r15
    jae .emit_full
    shl rax, 4
    add rax, r14
    movss xmm2, [rbp + PF_CURX]
    movss [rax + LINE_X0], xmm2
    movss xmm2, [rbp + PF_CURY]
    movss [rax + LINE_Y0], xmm2
    movss [rax + LINE_X1], xmm0
    movss [rax + LINE_Y1], xmm1
    movss [rbp + PF_CURX], xmm0
    movss [rbp + PF_CURY], xmm1
    inc dword [rbp + PF_K]
    clc
    ret
.emit_full:
    stc
    ret

.end:
    call .close_sub
    jc .budget
    xor eax, eax
    jmp .out
.budget:
    mov eax, PATH_E_BUDGET
    jmp .out
.malformed:
    mov eax, PATH_E_MALFORMED
.out:
    mov edx, [rbp + PF_K]
    add rsp, PF_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------------ curves --
; Quadratic flattening with Wang's degree-2 bound (Wang 1984; Sederberg,
; "Computer Aided Geometric Design" §10.6): n uniform parameter steps keep
; the chord polyline within epsilon of the curve when
;     n >= sqrt(d(d-1)/8 * M / epsilon) = sqrt(M / (4 epsilon)),  d = 2,
;     M = |P0 - 2P1 + P2|.
; The curve is evaluated in double precision at t = i/n in Bernstein form
; and rounded to the nearest 24.8 unit; the final sample is exactly P2.
; Inputs are signed 24.8 coordinates; the output includes P0.  O(n) time.
; rdi=out, esi=max points, edx=x0, ecx=y0, r8d=x1, r9d=y1,
; stack: x2, y2, epsilon fixed (one per qword slot) -> eax count or -1
path_quadratic:
    push rbp
    mov rbp, rsp
    mov eax, [rbp + 32]
    test eax, eax
    jle .fail
    movsxd r10, edx
    movsxd r11, r8d
    movsxd rax, dword [rbp + 16]
    add rax, r10
    sub rax, r11
    sub rax, r11
    cvtsi2sd xmm0, rax
    movsxd r10, ecx
    movsxd r11, r9d
    movsxd rax, dword [rbp + 24]
    add rax, r10
    sub rax, r11
    sub rax, r11
    cvtsi2sd xmm1, rax
    mulsd xmm0, xmm0
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    sqrtsd xmm0, xmm0               ; M
    cvtsi2sd xmm1, dword [rbp + 32]
    mulsd xmm1, [path_quad_four]
    divsd xmm0, xmm1
    sqrtsd xmm0, xmm0
    cvtsi2sd xmm1, esi
    comisd xmm0, xmm1
    jae .fail                       ; more samples than the output holds
    cvttsd2si eax, xmm0
    inc eax                         ; n >= 1, conservative ceiling
    lea r10d, [rax + 1]             ; samples including P0
    cmp r10d, esi
    ja .fail
    mov [rdi + 0], edx
    mov [rdi + 4], ecx
    cvtsi2sd xmm2, edx
    cvtsi2sd xmm3, ecx
    cvtsi2sd xmm4, r8d
    cvtsi2sd xmm5, r9d
    cvtsi2sd xmm6, dword [rbp + 16]
    cvtsi2sd xmm7, dword [rbp + 24]
    cvtsi2sd xmm8, eax              ; n
    mov r11d, 1
.sample:
    cmp r11d, eax
    jae .last
    cvtsi2sd xmm0, r11d
    divsd xmm0, xmm8                ; t
    movsd xmm1, [path_cubic_one]
    subsd xmm1, xmm0                ; u = 1 - t
    movapd xmm9, xmm1
    mulsd xmm9, xmm1                ; b0 = u^2
    movapd xmm10, xmm1
    mulsd xmm10, xmm0
    addsd xmm10, xmm10              ; b1 = 2 u t
    movapd xmm11, xmm0
    mulsd xmm11, xmm0               ; b2 = t^2
    movapd xmm12, xmm2
    mulsd xmm12, xmm9
    movapd xmm13, xmm4
    mulsd xmm13, xmm10
    addsd xmm12, xmm13
    movapd xmm13, xmm6
    mulsd xmm13, xmm11
    addsd xmm12, xmm13
    cvtsd2si edx, xmm12             ; round to nearest (MXCSR default)
    mov [rdi + r11*8 + 0], edx
    movapd xmm12, xmm3
    mulsd xmm12, xmm9
    movapd xmm13, xmm5
    mulsd xmm13, xmm10
    addsd xmm12, xmm13
    movapd xmm13, xmm7
    mulsd xmm13, xmm11
    addsd xmm12, xmm13
    cvtsd2si edx, xmm12
    mov [rdi + r11*8 + 4], edx
    inc r11d
    jmp .sample
.last:
    mov edx, [rbp + 16]
    mov [rdi + r11*8 + 0], edx
    mov edx, [rbp + 24]
    mov [rdi + r11*8 + 4], edx
    mov eax, r10d
    pop rbp
    ret
.fail:
    mov eax, -1
    pop rbp
    ret

; Cubic flattening with Wang's degree-3 bound (Wang 1984; Sederberg,
; "Computer Aided Geometric Design" §10.6): n uniform parameter steps keep the
; chord polyline within epsilon of the curve when
;     n >= sqrt(d(d-1)/8 * M / epsilon),  d = 3,
;     M = max(|P0 - 2P1 + P2|, |P1 - 2P2 + P3|).
; The curve is evaluated in double precision at t = i/n in Bernstein form and
; rounded to the nearest 24.8 unit; the final sample is exactly P3.  Inputs
; are signed 24.8 coordinates; the output includes P0.  O(n) time, no scratch
; beyond the caller's output array.
; rdi=out, esi=max points, stack: x0,y0,x1,y1,x2,y2,x3,y3,epsilon (one per
; qword slot, low dword used) -> eax count or -1
path_cubic:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 80
    mov r12, rdi
    mov ebx, esi
    mov eax, [rbp + 80]
    test eax, eax
    jle .fail
    ; second differences in 64-bit integers, norms in double precision
    movsxd rax, dword [rbp + 16]
    movsxd rcx, dword [rbp + 32]
    movsxd rdx, dword [rbp + 48]
    lea rax, [rax + rdx]
    sub rax, rcx
    sub rax, rcx
    cvtsi2sd xmm0, rax
    movsxd rax, dword [rbp + 24]
    movsxd rcx, dword [rbp + 40]
    movsxd rdx, dword [rbp + 56]
    lea rax, [rax + rdx]
    sub rax, rcx
    sub rax, rcx
    cvtsi2sd xmm1, rax
    mulsd xmm0, xmm0
    mulsd xmm1, xmm1
    addsd xmm0, xmm1                ; |P0 - 2P1 + P2|^2
    movsxd rax, dword [rbp + 32]
    movsxd rcx, dword [rbp + 48]
    movsxd rdx, dword [rbp + 64]
    lea rax, [rax + rdx]
    sub rax, rcx
    sub rax, rcx
    cvtsi2sd xmm1, rax
    movsxd rax, dword [rbp + 40]
    movsxd rcx, dword [rbp + 56]
    movsxd rdx, dword [rbp + 72]
    lea rax, [rax + rdx]
    sub rax, rcx
    sub rax, rcx
    cvtsi2sd xmm2, rax
    mulsd xmm1, xmm1
    mulsd xmm2, xmm2
    addsd xmm1, xmm2                ; |P1 - 2P2 + P3|^2
    maxsd xmm0, xmm1
    sqrtsd xmm0, xmm0               ; M
    ; n = ceil(sqrt(0.75 * M / epsilon)), conservatively floor + 1
    mulsd xmm0, [path_cubic_wang]
    cvtsi2sd xmm1, dword [rbp + 80]
    divsd xmm0, xmm1
    sqrtsd xmm0, xmm0
    cvtsi2sd xmm1, ebx
    comisd xmm0, xmm1
    jae .fail                       ; more samples than the output holds
    cvttsd2si eax, xmm0
    inc eax                         ; n >= 1
    lea ecx, [eax + 1]              ; samples including P0
    cmp ecx, ebx
    ja .fail
    mov [rsp + 0], eax              ; n
    mov [rsp + 4], ecx              ; count
    cvtsi2sd xmm7, eax              ; n as double
    mov eax, [rbp + 16]
    mov [r12 + 0], eax
    mov eax, [rbp + 24]
    mov [r12 + 4], eax
    mov ecx, 1
.sample:
    cmp ecx, [rsp + 0]
    jae .last
    cvtsi2sd xmm0, ecx
    divsd xmm0, xmm7                ; t
    movsd xmm1, [path_cubic_one]
    subsd xmm1, xmm0                ; u = 1 - t
    movapd xmm2, xmm1
    mulsd xmm2, xmm1                ; u^2
    movapd xmm3, xmm0
    mulsd xmm3, xmm0                ; t^2
    movapd xmm4, xmm2
    mulsd xmm4, xmm1                ; b0 = u^3
    movapd xmm5, xmm2
    mulsd xmm5, xmm0
    mulsd xmm5, [path_cubic_three]  ; b1 = 3 u^2 t
    movapd xmm6, xmm3
    mulsd xmm6, xmm1
    mulsd xmm6, [path_cubic_three]  ; b2 = 3 u t^2
    mulsd xmm3, xmm0                ; b3 = t^3
    ; x
    cvtsi2sd xmm8, dword [rbp + 16]
    mulsd xmm8, xmm4
    cvtsi2sd xmm9, dword [rbp + 32]
    mulsd xmm9, xmm5
    addsd xmm8, xmm9
    cvtsi2sd xmm9, dword [rbp + 48]
    mulsd xmm9, xmm6
    addsd xmm8, xmm9
    cvtsi2sd xmm9, dword [rbp + 64]
    mulsd xmm9, xmm3
    addsd xmm8, xmm9
    cvtsd2si eax, xmm8              ; round to nearest (MXCSR default)
    mov [r12 + rcx*8 + 0], eax
    ; y
    cvtsi2sd xmm8, dword [rbp + 24]
    mulsd xmm8, xmm4
    cvtsi2sd xmm9, dword [rbp + 40]
    mulsd xmm9, xmm5
    addsd xmm8, xmm9
    cvtsi2sd xmm9, dword [rbp + 56]
    mulsd xmm9, xmm6
    addsd xmm8, xmm9
    cvtsi2sd xmm9, dword [rbp + 72]
    mulsd xmm9, xmm3
    addsd xmm8, xmm9
    cvtsd2si eax, xmm8
    mov [r12 + rcx*8 + 4], eax
    inc ecx
    jmp .sample
.last:
    mov eax, [rbp + 64]
    mov [r12 + rcx*8 + 0], eax
    mov eax, [rbp + 72]
    mov [r12 + rcx*8 + 4], eax
    mov eax, [rsp + 4]
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 80
    pop r12
    pop rbx
    pop rbp
    ret

section '.rodata' align 8
path_cubic_wang:  dq 0.75          ; d(d-1)/8 for d = 3
path_cubic_one:   dq 1.0
path_cubic_three: dq 3.0
path_quad_four:   dq 4.0           ; 1 / (d(d-1)/8) for d = 2

section '.text' executable

if defined BOOT_DIAGNOSTICS
; -------------------------------------------------------------------- test --
; Boot self-test of the strip rasterizer, path_flatten and the flatteners.
; -> eax 0, or the number of the first failing check.

; rdi = lines, esi = count, edx = rule, rcx = clip -> eax build | fill status
path_test_fill:
    push rbx
    mov r8, rcx
    mov ecx, edx
    mov edx, esi
    mov rsi, rdi
    lea rdi, [path_test_sw]
    call strip_build
    test eax, eax
    jnz .out
    lea rdi, [path_test_sw]
    lea rsi, [path_test_img]
    call strip_fill_a8
.out:
    pop rbx
    ret

path_test_clear:
    lea rdi, [path_test_pixels]
    mov ecx, 32 * 32
    rep stosb
    ret

path_self_test:
    push rbx
    push r12
    sub rsp, 8
    lea rdi, [path_test_sw]
    lea rsi, [path_test_buf]
    mov edx, PATH_TEST_BUF
    call strip_work_init
    lea rdi, [path_test_img]
    lea rsi, [path_test_pixels]
    mov edx, 32
    mov ecx, 32
    mov r8d, IMG_FMT_A8
    mov r9d, 32 * 32
    call image_init_packed
    cmp eax, 1
    jne .fail1
    ; square: full inside, empty outside
    xor eax, eax
    call path_test_clear
    lea rdi, [path_square]
    mov esi, 4
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail2
    cmp byte [path_test_pixels + (8*32 + 8)], 255
    jne .fail2
    cmp byte [path_test_pixels + (20*32 + 20)], 0
    jne .fail2
    ; hole: outer square plus reversed inner square
    lea rdi, [path_hole]
    mov esi, 8
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail3
    cmp byte [path_test_pixels + (8*32 + 2)], 255
    jne .fail3
    cmp byte [path_test_pixels + (8*32 + 8)], 0
    jne .fail3
    ; overlapping equal-direction squares: even-odd cancels, nonzero fills
    lea rdi, [path_overlap]
    mov esi, 8
    mov edx, PATH_RULE_EVENODD
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail4
    cmp byte [path_test_pixels + (8*32 + 8)], 0
    jne .fail4
    cmp byte [path_test_pixels + (2*32 + 2)], 255
    jne .fail4
    lea rdi, [path_overlap]
    mov esi, 8
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail5
    cmp byte [path_test_pixels + (8*32 + 8)], 255
    jne .fail5
    ; analytic coverage: a unit square at (0.5, 0.5) covers four pixels by 1/4
    lea rdi, [path_quarter]
    mov esi, 4
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail6
    cmp byte [path_test_pixels + 0], 64
    jne .fail6
    cmp byte [path_test_pixels + (1*32 + 1)], 64
    jne .fail6
    cmp byte [path_test_pixels + 2], 0
    jne .fail6
    ; the clip bounds every write and keeps the full-path winding
    mov eax, 0x55
    call path_test_clear
    lea rdi, [path_square]
    mov esi, 4
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_clip]
    call path_test_fill
    test eax, eax
    jnz .fail7
    cmp byte [path_test_pixels + (8*32 + 4)], 0x55
    jne .fail7
    cmp byte [path_test_pixels + (10*32 + 10)], 255
    jne .fail7
    cmp byte [path_test_pixels + (20*32 + 20)], 0
    jne .fail7
    ; a diagonal edge has intermediate coverage
    lea rdi, [path_edge]
    mov esi, 3
    mov edx, PATH_RULE_NONZERO
    lea rcx, [path_test_full]
    call path_test_fill
    test eax, eax
    jnz .fail8
    movzx eax, byte [path_test_pixels + (2*32 + 7)]
    test eax, eax
    jz .fail8
    cmp eax, 255
    jae .fail8
    cmp byte [path_test_pixels + (2*32 + 2)], 255
    jne .fail8
    ; a budget too small for the tiles fails cleanly
    lea rdi, [path_test_sw]
    lea rsi, [path_test_buf]
    mov edx, 64
    call strip_work_init
    lea rdi, [path_test_sw]
    lea rsi, [path_square]
    mov edx, 4
    mov ecx, PATH_RULE_NONZERO
    lea r8, [path_test_full]
    call strip_build
    cmp eax, STRIP_E_BUDGET
    jne .fail9
    lea rdi, [path_test_sw]
    lea rsi, [path_test_buf]
    mov edx, PATH_TEST_BUF
    call strip_work_init
    ; composite through image_blend_span: white over black
    lea rdi, [path_test_bgrx]
    lea rsi, [path_test_bgrx_pixels]
    mov edx, 32
    mov ecx, 32
    mov r8d, IMG_FMT_BGRX
    mov r9d, 32 * 32 * 4
    call image_init_packed
    cmp eax, 1
    jne .fail10
    lea rdi, [path_test_bgrx_pixels]
    mov eax, 0xFF000000
    mov ecx, 32 * 32
    rep stosd
    lea rdi, [path_test_sw]
    lea rsi, [path_square]
    mov edx, 4
    mov ecx, PATH_RULE_NONZERO
    lea r8, [path_test_full]
    call strip_build
    test eax, eax
    jnz .fail10
    lea rdi, [path_test_sw]
    lea rsi, [path_test_bgrx]
    lea rdx, [path_test_paint]
    xor ecx, ecx
    call strip_composite
    test eax, eax
    jnz .fail10
    cmp dword [path_test_bgrx_pixels + (8*32 + 8)*4], 0xFFFFFFFF
    jne .fail10
    cmp dword [path_test_bgrx_pixels + (20*32 + 20)*4], 0xFF000000
    jne .fail10
    ; Wang-bounded quadratic
    lea rdi, [path_curve_pts]
    mov esi, 64
    xor edx, edx
    xor ecx, ecx
    mov r8d, 16*256
    xor r9d, r9d
    sub rsp, 32
    mov dword [rsp + 0], 16*256
    mov dword [rsp + 8], 16*256
    mov dword [rsp + 16], 32
    call path_quadratic
    add rsp, 32
    cmp eax, 2
    jl .fail11
    cmp eax, 64
    ja .fail11
    mov ecx, eax
    dec ecx
    cmp dword [path_curve_pts + rcx*8 + 0], 16*256
    jne .fail11
    cmp dword [path_curve_pts + rcx*8 + 4], 16*256
    jne .fail11
    ; Wang-bounded cubic
    lea rdi, [path_curve_pts]
    mov esi, 64
    sub rsp, 80
    mov dword [rsp + 0], 0
    mov dword [rsp + 8], 0
    mov dword [rsp + 16], 5*256
    mov dword [rsp + 24], 0
    mov dword [rsp + 32], 11*256
    mov dword [rsp + 40], 16*256
    mov dword [rsp + 48], 16*256
    mov dword [rsp + 56], 16*256
    mov dword [rsp + 64], 32
    call path_cubic
    add rsp, 80
    cmp eax, 2
    jl .fail12
    cmp eax, 64
    ja .fail12
    mov ecx, eax
    dec ecx
    cmp dword [path_curve_pts + rcx*8 + 0], 16*256
    jne .fail12
    cmp dword [path_curve_pts + rcx*8 + 4], 16*256
    jne .fail12
    ; path_flatten: move, quad, implicit close; ends exact and closed
    lea rdi, [path_test_rec]
    xor esi, esi
    lea rdx, [path_test_lines]
    mov ecx, 64
    call path_flatten
    test eax, eax
    jnz .fail13
    cmp edx, 3
    jb .fail13
    dec edx
    shl edx, 4
    cmp dword [path_test_lines + rdx + LINE_X1], 0
    jne .fail13
    cmp dword [path_test_lines + rdx + LINE_Y1], 0
    jne .fail13
    cmp dword [path_test_lines + rdx + LINE_X0], 16.0
    jne .fail13
    cmp dword [path_test_lines + rdx + LINE_Y0], 16.0
    jne .fail13
    xor eax, eax
    jmp .out
.fail1: mov eax, 1
    jmp .out
.fail2: mov eax, 2
    jmp .out
.fail3: mov eax, 3
    jmp .out
.fail4: mov eax, 4
    jmp .out
.fail5: mov eax, 5
    jmp .out
.fail6: mov eax, 6
    jmp .out
.fail7: mov eax, 7
    jmp .out
.fail8: mov eax, 8
    jmp .out
.fail9: mov eax, 9
    jmp .out
.fail10: mov eax, 10
    jmp .out
.fail11: mov eax, 11
    jmp .out
.fail12: mov eax, 12
    jmp .out
.fail13: mov eax, 13
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

PATH_TEST_BUF = 65536

section '.data' align 16
path_test_full: dd 0, 0, 32, 32
path_test_clip: dd 8, 8, 24, 24
path_test_paint: dd BLEND_SRC_SOLID, 0xFFFFFFFF
    rb BS_SIZE - 8
path_square:
    dd 0.0, 0.0, 16.0, 0.0
    dd 16.0, 0.0, 16.0, 16.0
    dd 16.0, 16.0, 0.0, 16.0
    dd 0.0, 16.0, 0.0, 0.0
path_hole:
    dd 0.0, 0.0, 16.0, 0.0
    dd 16.0, 0.0, 16.0, 16.0
    dd 16.0, 16.0, 0.0, 16.0
    dd 0.0, 16.0, 0.0, 0.0
    dd 4.0, 4.0, 4.0, 12.0
    dd 4.0, 12.0, 12.0, 12.0
    dd 12.0, 12.0, 12.0, 4.0
    dd 12.0, 4.0, 4.0, 4.0
path_overlap:
    dd 0.0, 0.0, 16.0, 0.0
    dd 16.0, 0.0, 16.0, 16.0
    dd 16.0, 16.0, 0.0, 16.0
    dd 0.0, 16.0, 0.0, 0.0
    dd 4.0, 4.0, 20.0, 4.0
    dd 20.0, 4.0, 20.0, 20.0
    dd 20.0, 20.0, 4.0, 20.0
    dd 4.0, 20.0, 4.0, 4.0
path_quarter:
    dd 0.5, 0.5, 1.5, 0.5
    dd 1.5, 0.5, 1.5, 1.5
    dd 1.5, 1.5, 0.5, 1.5
    dd 0.5, 1.5, 0.5, 0.5
path_edge:
    dd 0.0, 0.0, 8.5, 0.0
    dd 8.5, 0.0, 0.0, 16.0
    dd 0.0, 16.0, 0.0, 0.0
path_test_rec:
    dq path_test_segs
    dd 2, 0
path_test_segs:
    dd PSEG_MOVE, 0, 0.0, 0.0, 0, 0, 0, 0
    dd PSEG_QUAD, 0, 16.0, 0.0, 16.0, 16.0, 0, 0

section '.bss' writeable align 16
path_test_sw:   rb SW_SIZE
path_test_img:  rb IMG_SIZE
path_test_bgrx: rb IMG_SIZE
path_curve_pts: rd 64 * 2
path_test_pixels: rb 32 * 32
align 16
path_test_bgrx_pixels: rd 32 * 32
path_test_lines: rb 64 * LINE_SIZE
path_test_buf:  rb PATH_TEST_BUF
end if

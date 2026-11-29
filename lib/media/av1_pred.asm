; av1_pred.asm - AV1 prediction processes (spec 7.11).
;
; Owner (lib/media/av1_dec.inc): intra prediction driver (7.11.2) over the
; av1_intra.asm kernels, inter prediction (7.11.3: rounding variables,
; motion vector scaling, block inter prediction, block warp, setup shear,
; resolve divisor, warp estimation, overlapped motion compensation, wedge /
; difference weight / intra mode variant masks, mask blend, distance
; weights), palette prediction (7.11.4) and chroma from luma (7.11.5).
; With AV1D.pass = AV1_PASS_ENTROPY (av1_dec.inc "frame threading") inter
; prediction reads and writes no samples: every block inter prediction it
; would run records the reference rows it reads in AV1D.lp_need (dry_rows,
; dry_full for block warp).
;
; Every routine runs with r15 = AV1D context (preserved) and operates on the
; u16 planes of AV1D.cur (CurrFrame) and the reference frame records
; AV1D.slot[ref_frame_idx[]] (FrameStore).  Per-call spec variables and the
; preds / Mask / intermediate arrays live in AV1D.priv_pred (layout in
; av1_pred_priv.inc); there is no module state outside the caller's context.
;
; Integer semantics follow the spec exactly: Round2(x, n) is
; (x + 2^(n-1)) >> n with an arithmetic shift (Round2(x, 0) = x),
; Round2Signed(x, n) = x >= 0 ? Round2(x, n) : -Round2(-x, n).  Products that
; can exceed 32 bits (motion vector scaling, block warp projection, setup
; shear, warp estimation) are evaluated in 64 bits; the remaining quantities
; are bounded by the spec's conformance limits to 32 bits.
;
; The WedgeMasks table of 7.11.3.11 is not materialised: each mask entry is
; computed directly from the three 1-D master tables with the same index
; mapping initialise_wedge_mask_table() applies (MasterMask[dir][a][b] is a
; pure function of dir, a, b), which yields identical values without a
; 100 KB table or an initialisation pass.

format ELF64

include 'lib/media/av1_dec.inc'
include 'lib/media/av1_mc.inc'
include 'lib/media/av1_pred_priv.inc'
virtual at 0
include 'lib/media/av1_intra.inc'
end virtual

extrn av_subpel_filters
public av1_predict_intra
public av1_predict_inter
public av1_predict_palette
public av1_predict_cfl
public av1_cfl_luma_ac

extrn av1_get_relative_dist
extrn av1_num_4x4_w
extrn av1_num_4x4_h
extrn av1_mi_width_log2
extrn av1_mi_height_log2
extrn av1_tx_width
extrn av1_tx_height
extrn av1_subsampled_size

PRED_BASE = AV1D.priv_pred
PR equ r15 + PRED_BASE

WEDGE_HORIZONTAL = 0
WEDGE_VERTICAL   = 1
WEDGE_OBLIQUE27  = 2
WEDGE_OBLIQUE63  = 3
WEDGE_OBLIQUE117 = 4
WEDGE_OBLIQUE153 = 5

; Round2(reg, imm) for a signed 32/64-bit register, imm >= 1.
macro ROUND2 reg, n {
        add     reg, 1 shl ((n) - 1)
        sar     reg, n
}

; Round2(reg, cl) with a variable shift in cl (cl = 0 leaves reg unchanged).
; tmp is a scratch register of the same width as reg.
macro ROUND2_CL reg, tmp {
        mov     tmp, 1
        shl     tmp, cl
        shr     tmp, 1
        add     reg, tmp
        sar     reg, cl
}

; Round2Signed(reg, cl) (64-bit reg, scratch tmp64).
macro ROUND2SIGNED_CL reg, tmp {
        local   .neg, .done
        test    reg, reg
        js      .neg
        ROUND2_CL reg, tmp
        jmp     .done
.neg:
        neg     reg
        ROUND2_CL reg, tmp
        neg     reg
.done:
}

; reg = Clip3(lo, hi, reg) (signed, immediates or registers).
macro CLIP3 reg, lo, hi {
        local   .a, .b
        cmp     reg, lo
        jge     .a
        mov     reg, lo
.a:
        cmp     reg, hi
        jle     .b
        mov     reg, hi
.b:
}

section '.rodata' align 16


; Warped_Filters[WARPEDPIXEL_PREC_SHIFTS * 3 + 1][8] (7.11.3.5), i8 taps.
Warped_Filters:
    db 0, 0, 127, 1, 0, 0, 0, 0
    db 0, -1, 127, 2, 0, 0, 0, 0
    db 1, -3, 127, 4, -1, 0, 0, 0
    db 1, -4, 126, 6, -2, 1, 0, 0
    db 1, -5, 126, 8, -3, 1, 0, 0
    db 1, -6, 125, 11, -4, 1, 0, 0
    db 1, -7, 124, 13, -4, 1, 0, 0
    db 2, -8, 123, 15, -5, 1, 0, 0
    db 2, -9, 122, 18, -6, 1, 0, 0
    db 2, -10, 121, 20, -6, 1, 0, 0
    db 2, -11, 120, 22, -7, 2, 0, 0
    db 2, -12, 119, 25, -8, 2, 0, 0
    db 3, -13, 117, 27, -8, 2, 0, 0
    db 3, -13, 116, 29, -9, 2, 0, 0
    db 3, -14, 114, 32, -10, 3, 0, 0
    db 3, -15, 113, 35, -10, 2, 0, 0
    db 3, -15, 111, 37, -11, 3, 0, 0
    db 3, -16, 109, 40, -11, 3, 0, 0
    db 3, -16, 108, 42, -12, 3, 0, 0
    db 4, -17, 106, 45, -13, 3, 0, 0
    db 4, -17, 104, 47, -13, 3, 0, 0
    db 4, -17, 102, 50, -14, 3, 0, 0
    db 4, -17, 100, 52, -14, 3, 0, 0
    db 4, -18, 98, 55, -15, 4, 0, 0
    db 4, -18, 96, 58, -15, 3, 0, 0
    db 4, -18, 94, 60, -16, 4, 0, 0
    db 4, -18, 91, 63, -16, 4, 0, 0
    db 4, -18, 89, 65, -16, 4, 0, 0
    db 4, -18, 87, 68, -17, 4, 0, 0
    db 4, -18, 85, 70, -17, 4, 0, 0
    db 4, -18, 82, 73, -17, 4, 0, 0
    db 4, -18, 80, 75, -17, 4, 0, 0
    db 4, -18, 78, 78, -18, 4, 0, 0
    db 4, -17, 75, 80, -18, 4, 0, 0
    db 4, -17, 73, 82, -18, 4, 0, 0
    db 4, -17, 70, 85, -18, 4, 0, 0
    db 4, -17, 68, 87, -18, 4, 0, 0
    db 4, -16, 65, 89, -18, 4, 0, 0
    db 4, -16, 63, 91, -18, 4, 0, 0
    db 4, -16, 60, 94, -18, 4, 0, 0
    db 3, -15, 58, 96, -18, 4, 0, 0
    db 4, -15, 55, 98, -18, 4, 0, 0
    db 3, -14, 52, 100, -17, 4, 0, 0
    db 3, -14, 50, 102, -17, 4, 0, 0
    db 3, -13, 47, 104, -17, 4, 0, 0
    db 3, -13, 45, 106, -17, 4, 0, 0
    db 3, -12, 42, 108, -16, 3, 0, 0
    db 3, -11, 40, 109, -16, 3, 0, 0
    db 3, -11, 37, 111, -15, 3, 0, 0
    db 2, -10, 35, 113, -15, 3, 0, 0
    db 3, -10, 32, 114, -14, 3, 0, 0
    db 2, -9, 29, 116, -13, 3, 0, 0
    db 2, -8, 27, 117, -13, 3, 0, 0
    db 2, -8, 25, 119, -12, 2, 0, 0
    db 2, -7, 22, 120, -11, 2, 0, 0
    db 1, -6, 20, 121, -10, 2, 0, 0
    db 1, -6, 18, 122, -9, 2, 0, 0
    db 1, -5, 15, 123, -8, 2, 0, 0
    db 1, -4, 13, 124, -7, 1, 0, 0
    db 1, -4, 11, 125, -6, 1, 0, 0
    db 1, -3, 8, 126, -5, 1, 0, 0
    db 1, -2, 6, 126, -4, 1, 0, 0
    db 0, -1, 4, 127, -3, 1, 0, 0
    db 0, 0, 2, 127, -1, 0, 0, 0
    db 0, 0, 0, 127, 1, 0, 0, 0
    db 0, 0, -1, 127, 2, 0, 0, 0
    db 0, 1, -3, 127, 4, -2, 1, 0
    db 0, 1, -5, 127, 6, -2, 1, 0
    db 0, 2, -6, 126, 8, -3, 1, 0
    db -1, 2, -7, 126, 11, -4, 2, -1
    db -1, 3, -8, 125, 13, -5, 2, -1
    db -1, 3, -10, 124, 16, -6, 3, -1
    db -1, 4, -11, 123, 18, -7, 3, -1
    db -1, 4, -12, 122, 20, -7, 3, -1
    db -1, 4, -13, 121, 23, -8, 3, -1
    db -2, 5, -14, 120, 25, -9, 4, -1
    db -1, 5, -15, 119, 27, -10, 4, -1
    db -1, 5, -16, 118, 30, -11, 4, -1
    db -2, 6, -17, 116, 33, -12, 5, -1
    db -2, 6, -17, 114, 35, -12, 5, -1
    db -2, 6, -18, 113, 38, -13, 5, -1
    db -2, 7, -19, 111, 41, -14, 6, -2
    db -2, 7, -19, 110, 43, -15, 6, -2
    db -2, 7, -20, 108, 46, -15, 6, -2
    db -2, 7, -20, 106, 49, -16, 6, -2
    db -2, 7, -21, 104, 51, -16, 7, -2
    db -2, 7, -21, 102, 54, -17, 7, -2
    db -2, 8, -21, 100, 56, -18, 7, -2
    db -2, 8, -22, 98, 59, -18, 7, -2
    db -2, 8, -22, 96, 62, -19, 7, -2
    db -2, 8, -22, 94, 64, -19, 7, -2
    db -2, 8, -22, 91, 67, -20, 8, -2
    db -2, 8, -22, 89, 69, -20, 8, -2
    db -2, 8, -22, 87, 72, -21, 8, -2
    db -2, 8, -21, 84, 74, -21, 8, -2
    db -2, 8, -22, 82, 77, -21, 8, -2
    db -2, 8, -21, 79, 79, -21, 8, -2
    db -2, 8, -21, 77, 82, -22, 8, -2
    db -2, 8, -21, 74, 84, -21, 8, -2
    db -2, 8, -21, 72, 87, -22, 8, -2
    db -2, 8, -20, 69, 89, -22, 8, -2
    db -2, 8, -20, 67, 91, -22, 8, -2
    db -2, 7, -19, 64, 94, -22, 8, -2
    db -2, 7, -19, 62, 96, -22, 8, -2
    db -2, 7, -18, 59, 98, -22, 8, -2
    db -2, 7, -18, 56, 100, -21, 8, -2
    db -2, 7, -17, 54, 102, -21, 7, -2
    db -2, 7, -16, 51, 104, -21, 7, -2
    db -2, 6, -16, 49, 106, -20, 7, -2
    db -2, 6, -15, 46, 108, -20, 7, -2
    db -2, 6, -15, 43, 110, -19, 7, -2
    db -2, 6, -14, 41, 111, -19, 7, -2
    db -1, 5, -13, 38, 113, -18, 6, -2
    db -1, 5, -12, 35, 114, -17, 6, -2
    db -1, 5, -12, 33, 116, -17, 6, -2
    db -1, 4, -11, 30, 118, -16, 5, -1
    db -1, 4, -10, 27, 119, -15, 5, -1
    db -1, 4, -9, 25, 120, -14, 5, -2
    db -1, 3, -8, 23, 121, -13, 4, -1
    db -1, 3, -7, 20, 122, -12, 4, -1
    db -1, 3, -7, 18, 123, -11, 4, -1
    db -1, 3, -6, 16, 124, -10, 3, -1
    db -1, 2, -5, 13, 125, -8, 3, -1
    db -1, 2, -4, 11, 126, -7, 2, -1
    db 0, 1, -3, 8, 126, -6, 2, 0
    db 0, 1, -2, 6, 127, -5, 1, 0
    db 0, 1, -2, 4, 127, -3, 1, 0
    db 0, 0, 0, 2, 127, -1, 0, 0
    db 0, 0, 0, 1, 127, 0, 0, 0
    db 0, 0, 0, -1, 127, 2, 0, 0
    db 0, 0, 1, -3, 127, 4, -1, 0
    db 0, 0, 1, -4, 126, 6, -2, 1
    db 0, 0, 1, -5, 126, 8, -3, 1
    db 0, 0, 1, -6, 125, 11, -4, 1
    db 0, 0, 1, -7, 124, 13, -4, 1
    db 0, 0, 2, -8, 123, 15, -5, 1
    db 0, 0, 2, -9, 122, 18, -6, 1
    db 0, 0, 2, -10, 121, 20, -6, 1
    db 0, 0, 2, -11, 120, 22, -7, 2
    db 0, 0, 2, -12, 119, 25, -8, 2
    db 0, 0, 3, -13, 117, 27, -8, 2
    db 0, 0, 3, -13, 116, 29, -9, 2
    db 0, 0, 3, -14, 114, 32, -10, 3
    db 0, 0, 3, -15, 113, 35, -10, 2
    db 0, 0, 3, -15, 111, 37, -11, 3
    db 0, 0, 3, -16, 109, 40, -11, 3
    db 0, 0, 3, -16, 108, 42, -12, 3
    db 0, 0, 4, -17, 106, 45, -13, 3
    db 0, 0, 4, -17, 104, 47, -13, 3
    db 0, 0, 4, -17, 102, 50, -14, 3
    db 0, 0, 4, -17, 100, 52, -14, 3
    db 0, 0, 4, -18, 98, 55, -15, 4
    db 0, 0, 4, -18, 96, 58, -15, 3
    db 0, 0, 4, -18, 94, 60, -16, 4
    db 0, 0, 4, -18, 91, 63, -16, 4
    db 0, 0, 4, -18, 89, 65, -16, 4
    db 0, 0, 4, -18, 87, 68, -17, 4
    db 0, 0, 4, -18, 85, 70, -17, 4
    db 0, 0, 4, -18, 82, 73, -17, 4
    db 0, 0, 4, -18, 80, 75, -17, 4
    db 0, 0, 4, -18, 78, 78, -18, 4
    db 0, 0, 4, -17, 75, 80, -18, 4
    db 0, 0, 4, -17, 73, 82, -18, 4
    db 0, 0, 4, -17, 70, 85, -18, 4
    db 0, 0, 4, -17, 68, 87, -18, 4
    db 0, 0, 4, -16, 65, 89, -18, 4
    db 0, 0, 4, -16, 63, 91, -18, 4
    db 0, 0, 4, -16, 60, 94, -18, 4
    db 0, 0, 3, -15, 58, 96, -18, 4
    db 0, 0, 4, -15, 55, 98, -18, 4
    db 0, 0, 3, -14, 52, 100, -17, 4
    db 0, 0, 3, -14, 50, 102, -17, 4
    db 0, 0, 3, -13, 47, 104, -17, 4
    db 0, 0, 3, -13, 45, 106, -17, 4
    db 0, 0, 3, -12, 42, 108, -16, 3
    db 0, 0, 3, -11, 40, 109, -16, 3
    db 0, 0, 3, -11, 37, 111, -15, 3
    db 0, 0, 2, -10, 35, 113, -15, 3
    db 0, 0, 3, -10, 32, 114, -14, 3
    db 0, 0, 2, -9, 29, 116, -13, 3
    db 0, 0, 2, -8, 27, 117, -13, 3
    db 0, 0, 2, -8, 25, 119, -12, 2
    db 0, 0, 2, -7, 22, 120, -11, 2
    db 0, 0, 1, -6, 20, 121, -10, 2
    db 0, 0, 1, -6, 18, 122, -9, 2
    db 0, 0, 1, -5, 15, 123, -8, 2
    db 0, 0, 1, -4, 13, 124, -7, 1
    db 0, 0, 1, -4, 11, 125, -6, 1
    db 0, 0, 1, -3, 8, 126, -5, 1
    db 0, 0, 1, -2, 6, 126, -4, 1
    db 0, 0, 0, -1, 4, 127, -3, 1
    db 0, 0, 0, 0, 2, 127, -1, 0
    db 0, 0, 0, 0, 2, 127, -1, 0

; Div_Lut[DIV_LUT_NUM] (7.11.3.7).
Div_Lut:
    dw 16384, 16320, 16257, 16194, 16132, 16070, 16009, 15948, 15888, 15828, 15768
    dw 15709, 15650, 15592, 15534, 15477, 15420, 15364, 15308, 15252, 15197, 15142
    dw 15087, 15033, 14980, 14926, 14873, 14821, 14769, 14717, 14665, 14614, 14564
    dw 14513, 14463, 14413, 14364, 14315, 14266, 14218, 14170, 14122, 14075, 14028
    dw 13981, 13935, 13888, 13843, 13797, 13752, 13707, 13662, 13618, 13574, 13530
    dw 13487, 13443, 13400, 13358, 13315, 13273, 13231, 13190, 13148, 13107, 13066
    dw 13026, 12985, 12945, 12906, 12866, 12827, 12788, 12749, 12710, 12672, 12633
    dw 12596, 12558, 12520, 12483, 12446, 12409, 12373, 12336, 12300, 12264, 12228
    dw 12193, 12157, 12122, 12087, 12053, 12018, 11984, 11950, 11916, 11882, 11848
    dw 11815, 11782, 11749, 11716, 11683, 11651, 11619, 11586, 11555, 11523, 11491
    dw 11460, 11429, 11398, 11367, 11336, 11305, 11275, 11245, 11215, 11185, 11155
    dw 11125, 11096, 11067, 11038, 11009, 10980, 10951, 10923, 10894, 10866, 10838
    dw 10810, 10782, 10755, 10727, 10700, 10673, 10645, 10618, 10592, 10565, 10538
    dw 10512, 10486, 10460, 10434, 10408, 10382, 10356, 10331, 10305, 10280, 10255
    dw 10230, 10205, 10180, 10156, 10131, 10107, 10082, 10058, 10034, 10010, 9986
    dw 9963, 9939, 9916, 9892, 9869, 9846, 9823, 9800, 9777, 9754, 9732
    dw 9709, 9687, 9664, 9642, 9620, 9598, 9576, 9554, 9533, 9511, 9489
    dw 9468, 9447, 9425, 9404, 9383, 9362, 9341, 9321, 9300, 9279, 9259
    dw 9239, 9218, 9198, 9178, 9158, 9138, 9118, 9098, 9079, 9059, 9039
    dw 9020, 9001, 8981, 8962, 8943, 8924, 8905, 8886, 8867, 8849, 8830
    dw 8812, 8793, 8775, 8756, 8738, 8720, 8702, 8684, 8666, 8648, 8630
    dw 8613, 8595, 8577, 8560, 8542, 8525, 8508, 8490, 8473, 8456, 8439
    dw 8422, 8405, 8389, 8372, 8355, 8339, 8322, 8306, 8289, 8273, 8257
    dw 8240, 8224, 8208, 8192

; Wedge_Master_Oblique_Odd / _Even / Wedge_Master_Vertical[MASK_MASTER_SIZE]
; (7.11.3.11).
Wedge_Master_Oblique_Odd:
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 6, 18
    db 37, 53, 60, 63, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64
    db 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64
Wedge_Master_Oblique_Even:
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 4, 11, 27
    db 46, 58, 62, 63, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64
    db 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64
Wedge_Master_Vertical:
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 7, 21
    db 43, 57, 62, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64
    db 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64

; Wedge_Codebook[3][16][3] (7.11.3.11): direction, xoff, yoff.
Wedge_Codebook:
    db 2, 4, 4, 3, 4, 4, 4, 4, 4, 5, 4, 4
    db 0, 4, 2, 0, 4, 4, 0, 4, 6, 1, 4, 4
    db 2, 4, 2, 2, 4, 6, 5, 4, 2, 5, 4, 6
    db 3, 2, 4, 3, 6, 4, 4, 2, 4, 4, 6, 4
    db 2, 4, 4, 3, 4, 4, 4, 4, 4, 5, 4, 4
    db 1, 2, 4, 1, 4, 4, 1, 6, 4, 0, 4, 4
    db 2, 4, 2, 2, 4, 6, 5, 4, 2, 5, 4, 6
    db 3, 2, 4, 3, 6, 4, 4, 2, 4, 4, 6, 4
    db 2, 4, 4, 3, 4, 4, 4, 4, 4, 5, 4, 4
    db 0, 4, 2, 0, 4, 6, 1, 2, 4, 1, 6, 4
    db 2, 4, 2, 2, 4, 6, 5, 4, 2, 5, 4, 6
    db 3, 2, 4, 3, 6, 4, 4, 2, 4, 4, 6, 4

; Ii_Weights_1d[MAX_SB_SIZE] (7.11.3.13).
Ii_Weights_1d:
    db 60, 58, 56, 54, 52, 50, 48, 47, 45, 44, 42, 41, 39, 38, 37, 35
    db 34, 33, 32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 22, 21, 20
    db 19, 19, 18, 18, 17, 16, 16, 15, 15, 14, 14, 13, 13, 12, 12, 12
    db 11, 11, 10, 10, 10, 9, 9, 9, 8, 8, 8, 8, 7, 7, 7, 7
    db 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 4, 4, 4, 4, 4, 4
    db 4, 4, 3, 3, 3, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2
    db 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1
    db 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1

; Obmc_Mask_2/4/8/16/32 (7.11.3.9), concatenated; get_obmc_mask(length)
; selects the row starting at offset length - 2.
Obmc_Masks:
    db 45, 64
    db 39, 50, 59, 64
    db 36, 42, 48, 53, 57, 61, 64, 64
    db 34, 37, 40, 43, 46, 49, 52, 54, 56, 58, 60, 61, 64, 64, 64, 64
    db 33, 35, 36, 38, 40, 41, 43, 44, 45, 47, 48, 50, 51, 52, 53, 55
    db 56, 57, 58, 59, 60, 60, 61, 62, 64, 64, 64, 64, 64, 64, 64, 64

; Quant_Dist_Weight[4][2] and Quant_Dist_Lookup[4][2] (7.11.3.15).
Quant_Dist_Weight:
    db 2, 3,  2, 5,  2, 7,  1, MAX_FRAME_DISTANCE
Quant_Dist_Lookup:
    db 9, 7,  11, 5,  12, 4,  13, 3

section '.text' executable

; ---------------------------------------------------------------------------
; plane_of: rdi = FR*, esi = plane -> rax = u16 plane base, edx = stride
; (bytes).  Clobbers nothing else.
plane_of:
        test    esi, esi
        jnz     .chroma
        mov     rax, [rdi + FR.y]
        mov     edx, [rdi + FR.stride_y]
        ret
.chroma:
        mov     edx, [rdi + FR.stride_uv]
        mov     rax, [rdi + FR.u]
        cmp     esi, 1
        je      .done
        mov     rax, [rdi + FR.v]
.done:
        ret

; ---------------------------------------------------------------------------
; is_smooth(row, col, plane) (7.11.2.8): esi = row, edx = col, ebx = plane
; -> eax 0/1.  Clobbers rcx.
is_smooth:
        AV1_MI_ADDR rcx, ecx, esi, edx
        test    ebx, ebx
        jnz     .uv
        movzx   eax, byte [rcx + MI.y_mode]
        jmp     .check
.uv:
        movsx   eax, byte [rcx + MI.ref0]
        cmp     eax, INTRA_FRAME
        jg      .no
        movzx   eax, byte [rcx + MI.uv_mode]
.check:
        sub     eax, SMOOTH_PRED
        cmp     eax, SMOOTH_H_PRED - SMOOTH_PRED
        ja      .no
        mov     eax, 1
        ret
.no:
        xor     eax, eax
        ret

; get_filter_type(plane) (7.11.2.8): edi = plane -> eax filterType.
; Clobbers rcx, rdx, rsi, r11.
get_filter_type:
        push    rbx
        mov     ebx, edi
        xor     r11d, r11d
        mov     eax, [r15 + AV1D.AvailU]
        test    ebx, ebx
        jz      .above_avail
        mov     eax, [r15 + AV1D.AvailUChroma]
.above_avail:
        test    eax, eax
        jz      .left
        mov     esi, [r15 + AV1D.MiRow]
        dec     esi
        mov     edx, [r15 + AV1D.MiCol]
        test    ebx, ebx
        jz      .above_rc
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .above_y
        test    dword [r15 + AV1D.MiCol], 1
        jnz     .above_y
        inc     edx
.above_y:
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .above_rc
        test    dword [r15 + AV1D.MiRow], 1
        jz      .above_rc
        dec     esi
.above_rc:
        call    is_smooth
        or      r11d, eax
.left:
        mov     eax, [r15 + AV1D.AvailL]
        test    ebx, ebx
        jz      .left_avail
        mov     eax, [r15 + AV1D.AvailLChroma]
.left_avail:
        test    eax, eax
        jz      .done
        mov     esi, [r15 + AV1D.MiRow]
        mov     edx, [r15 + AV1D.MiCol]
        dec     edx
        test    ebx, ebx
        jz      .left_rc
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .left_y
        test    dword [r15 + AV1D.MiCol], 1
        jz      .left_y
        dec     edx
.left_y:
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .left_rc
        test    dword [r15 + AV1D.MiRow], 1
        jnz     .left_rc
        inc     esi
.left_rc:
        call    is_smooth
        or      r11d, eax
.done:
        mov     eax, r11d
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_predict_intra (7.11.2.1) -> eax AV1_OK, or AV1_EINVAL if the inputs
; violate the ranges the spec guarantees (w/h 4..64, block start inside the
; plane, availability only where neighbouring samples exist).
;   edi = plane, esi = x, edx = y, ecx = haveLeft, r8d = haveAbove,
;   r9d = haveAboveRt, [rsp+8] = haveBelowLft, [rsp+16] = mode,
;   [rsp+24] = log2W, [rsp+32] = log2H
; The AboveRow/LeftCol derivation, edge filter/upsample and every mode are
; carried out by the KT.intra_pred kernel (av1_intra.asm av1_intra_pred or
; av1_intra_pred_avx2) from the record built here:
; maxX/maxY per 7.11.2.1, angleDelta and filterType (7.11.2.8) per plane,
; use_filter_intra only for plane 0.  haveAboveRt / haveBelowLft are only
; consulted by the spec when haveAbove / haveLeft is 1, so they are passed
; ANDed with them (the kernel rejects the unreachable combinations).
PI_FRAME = ((AV1P_SIZE + 15) and not 15) + 8   ; keeps rsp 16-byte aligned
IPA = PI_FRAME + 16 + 8                 ; first stack argument
av1_predict_intra:
        push    rbx
        push    r12
        sub     rsp, PI_FRAME
        mov     r12d, edi
        mov     [rsp + AV1P_X], esi
        mov     [rsp + AV1P_Y], edx
        xor     eax, eax
        test    ecx, ecx
        setnz   al
        mov     [rsp + AV1P_HAVE_LEFT], eax
        mov     r10d, eax
        xor     eax, eax
        test    r8d, r8d
        setnz   al
        mov     [rsp + AV1P_HAVE_ABOVE], eax
        mov     r11d, eax
        xor     eax, eax
        test    r9d, r9d
        setnz   al
        and     eax, r11d
        mov     [rsp + AV1P_HAVE_ABOVE_RIGHT], eax
        xor     eax, eax
        cmp     dword [rsp + IPA], 0
        setne   al
        and     eax, r10d
        mov     [rsp + AV1P_HAVE_BELOW_LEFT], eax
        mov     eax, [rsp + IPA + 8]
        mov     [rsp + AV1P_MODE], eax
        mov     ecx, [rsp + IPA + 16]
        mov     eax, 1
        shl     eax, cl
        mov     [rsp + AV1P_W], eax
        mov     ecx, [rsp + IPA + 24]
        mov     eax, 1
        shl     eax, cl
        mov     [rsp + AV1P_H], eax
        mov     eax, [r15 + AV1D.BitDepth]
        mov     [rsp + AV1P_BITDEPTH], eax
        mov     [rsp + AV1P_PLANE], r12d
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, r12d
        call    plane_of
        mov     [rsp + AV1P_BASE], rax
        shr     edx, 1
        mov     [rsp + AV1P_STRIDE], edx
        mov     eax, [r15 + AV1D.MiCols]
        shl     eax, MI_SIZE_LOG2
        mov     edx, [r15 + AV1D.MiRows]
        shl     edx, MI_SIZE_LOG2
        mov     ebx, [r15 + AV1D.AngleDeltaY]
        test    r12d, r12d
        jz      .luma_limits
        mov     ecx, [r15 + AV1D.subsampling_x]
        shr     eax, cl
        mov     ecx, [r15 + AV1D.subsampling_y]
        shr     edx, cl
        mov     ebx, [r15 + AV1D.AngleDeltaUV]
.luma_limits:
        dec     eax
        dec     edx
        mov     [rsp + AV1P_MAX_X], eax
        mov     [rsp + AV1P_MAX_Y], edx
        mov     [rsp + AV1P_ANGLE_DELTA], ebx
        mov     eax, [r15 + AV1D.enable_intra_edge_filter]
        mov     [rsp + AV1P_ENABLE_EDGE], eax
        xor     eax, eax
        xor     edx, edx
        test    r12d, r12d
        jnz     .no_filter_intra
        mov     eax, [r15 + AV1D.use_filter_intra]
        mov     edx, [r15 + AV1D.filter_intra_mode]
.no_filter_intra:
        mov     [rsp + AV1P_USE_FILTER_INTRA], eax
        mov     [rsp + AV1P_FILTER_INTRA_MODE], edx
        mov     edi, r12d
        call    get_filter_type
        mov     [rsp + AV1P_FILTER_TYPE], eax
        mov     rdi, rsp
        call    qword [r15 + AV1D.kt + KT.intra_pred]
        test    eax, eax
        mov     eax, AV1_OK
        jz      .out
        mov     eax, AV1_EINVAL
.out:
        add     rsp, PI_FRAME
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_predict_palette (7.11.4): edi = plane, esi = startX, edx = startY,
; ecx = x, r8d = y (4x4 units inside the block), r9d = txSz.
av1_predict_palette:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     r14d, edx                       ; startY
        mov     r13d, esi                       ; startX
        lea     rax, [av1_tx_width]
        movzx   r10d, byte [rax + r9]           ; w
        lea     rax, [av1_tx_height]
        movzx   r11d, byte [rax + r9]           ; h
        lea     r12, [r15 + AV1D.palette_colors_y]
        lea     rbx, [r15 + AV1D.ColorMapY]
        test    edi, edi
        jz      .sel
        lea     r12, [r15 + AV1D.palette_colors_u]
        lea     rbx, [r15 + AV1D.ColorMapUV]
        cmp     edi, 1
        je      .sel
        lea     r12, [r15 + AV1D.palette_colors_v]
.sel:
        shl     r8d, 2 + 6                      ; (y * 4) * 64
        add     rbx, r8
        shl     ecx, 2
        add     rbx, rcx                        ; &map[y * 4][x * 4]
        mov     esi, edi
        mov     rdi, [r15 + AV1D.cur]
        call    plane_of
        mov     r8d, edx                        ; stride (bytes)
        imul    r14, r8
        add     rax, r14
        lea     rdi, [rax + r13 * 2]            ; &CurrFrame[plane][startY][startX]
.row:
        xor     ecx, ecx
.col:
        movzx   edx, byte [rbx + rcx]
        movzx   eax, word [r12 + rdx * 2]
        mov     [rdi + rcx * 2], ax
        inc     ecx
        cmp     ecx, r10d
        jb      .col
        add     rbx, 64
        add     rdi, r8
        dec     r11d
        jnz     .row
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_cfl_luma_ac (7.11.5, luma part): rdi = out (i32, row stride 32),
; esi = startX, edx = startY (chroma sample position of the transform block),
; ecx = txSz (CFL sizes: at most 32x32).  The KT.intra_cfl_ac kernel
; (av1_intra.asm) builds L[i][j] from CurrFrame[0] with the MaxLumaW /
; MaxLumaH clamps and lumaAvg exactly as the spec, and writes
; out[i * 32 + j] = L[i][j] - lumaAvg for i < Tx_Height[txSz],
; j < Tx_Width[txSz]: the factor av1_predict_cfl multiplies by alpha.  Shared
; with the encoder's CflAlpha search.  Leaves startX / startY / w / h in
; PP.x / PP.y / PP.cfl_w / PP.cfl_h of AV1D.priv_pred for av1_predict_cfl.
LA_FRAME = ((AV1L_SIZE + 15) and not 15) + 8   ; keeps rsp 16-byte aligned
av1_cfl_luma_ac:
        sub     rsp, LA_FRAME
        mov     [rsp + AV1L_OUT], rdi
        mov     [PR + PP.x], esi
        mov     [rsp + AV1L_X], esi
        mov     [PR + PP.y], edx
        mov     [rsp + AV1L_Y], edx
        lea     rax, [av1_tx_width]
        movzx   eax, byte [rax + rcx]
        mov     [PR + PP.cfl_w], eax
        mov     [rsp + AV1L_W], eax
        lea     rax, [av1_tx_height]
        movzx   eax, byte [rax + rcx]
        mov     [PR + PP.cfl_h], eax
        mov     [rsp + AV1L_H], eax
        mov     rdi, [r15 + AV1D.cur]
        xor     esi, esi
        call    plane_of
        mov     [rsp + AV1L_LUMA], rax
        shr     edx, 1
        mov     [rsp + AV1L_STRIDE], edx
        mov     ecx, [r15 + AV1D.subsampling_x]
        mov     [rsp + AV1L_SUBX], ecx
        mov     eax, 1
        shl     eax, cl
        neg     eax
        add     eax, [r15 + AV1D.MaxLumaW]      ; MaxLumaW - (1 << subX)
        mov     [rsp + AV1L_MAX_X], eax
        mov     ecx, [r15 + AV1D.subsampling_y]
        mov     [rsp + AV1L_SUBY], ecx
        mov     eax, 1
        shl     eax, cl
        neg     eax
        add     eax, [r15 + AV1D.MaxLumaH]      ; MaxLumaH - (1 << subY)
        mov     [rsp + AV1L_MAX_Y], eax
        mov     rdi, rsp
        call    qword [r15 + AV1D.kt + KT.intra_cfl_ac]
        add     rsp, LA_FRAME
        ret

; ---------------------------------------------------------------------------
; av1_predict_cfl (7.11.5): edi = plane (1 or 2), esi = startX, edx = startY,
; ecx = txSz.  L - lumaAvg comes from av1_cfl_luma_ac into PP.cflL (stride
; 32; CFL is only allowed for blocks up to 32x32); the KT.intra_cfl kernel
; (av1_intra.asm) adds Round2Signed(alpha * (L - lumaAvg), 6) to the DC
; prediction in place.
PC_FRAME = ((AV1C_SIZE + 15) and not 15) + 8   ; keeps rsp 16-byte aligned
av1_predict_cfl:
        push    rbx
        push    r12
        sub     rsp, PC_FRAME
        mov     r12d, edi
        lea     rdi, [PR + PP.cflL]
        call    av1_cfl_luma_ac
        lea     rax, [PR + PP.cflL]
        mov     [rsp + AV1C_AC], rax
        mov     eax, [r15 + AV1D.BitDepth]
        mov     [rsp + AV1C_BITDEPTH], eax
        mov     eax, [PR + PP.cfl_w]
        mov     [rsp + AV1C_W], eax
        mov     eax, [PR + PP.cfl_h]
        mov     [rsp + AV1C_H], eax
        mov     eax, [r15 + AV1D.CflAlphaU]
        cmp     r12d, 1
        je      .alpha
        mov     eax, [r15 + AV1D.CflAlphaV]
.alpha:
        mov     [rsp + AV1C_ALPHA], eax
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, r12d
        call    plane_of
        mov     ebx, edx                        ; stride (bytes)
        shr     edx, 1
        mov     [rsp + AV1C_STRIDE], edx
        mov     ecx, [PR + PP.y]
        imul    rcx, rbx
        add     rax, rcx
        mov     ecx, [PR + PP.x]
        lea     rax, [rax + rcx * 2]            ; &CurrFrame[plane][startY][startX]
        mov     [rsp + AV1C_DST], rax
        mov     rdi, rsp
        call    qword [r15 + AV1D.kt + KT.intra_cfl]
        add     rsp, PC_FRAME
        pop     r12
        pop     rbx
        ret

; |reg| (32-bit) with scratch tmp.
macro ABS32 reg, tmp {
        mov     tmp, reg
        sar     tmp, 31
        xor     reg, tmp
        sub     reg, tmp
}

; reg = Round2Signed(reg, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS
; (7.11.3.6), 32-bit reg.
macro WARP_REDUCE reg {
        local   .neg, .done
        test    reg, reg
        js      .neg
        add     reg, 1 shl (WARP_PARAM_REDUCE_BITS - 1)
        sar     reg, WARP_PARAM_REDUCE_BITS
        jmp     .done
.neg:
        neg     reg
        add     reg, 1 shl (WARP_PARAM_REDUCE_BITS - 1)
        sar     reg, WARP_PARAM_REDUCE_BITS
        neg     reg
.done:
        shl     reg, WARP_PARAM_REDUCE_BITS
}

; ---------------------------------------------------------------------------
; Motion vector scaling process (7.11.3.3).
;   edi = RefUpscaledWidth[refIdx], esi = RefFrameHeight[refIdx],
;   edx = x, ecx = y, r8d = mv (row in the low word, col in the high word)
;   PP.subX / PP.subY select the plane.
; -> PP.startX, PP.startY, PP.stepX, PP.stepY; eax = AV1_OK or AV1_EFORMAT
; when a bitstream conformance requirement on the reference size fails.
; Clobbers rcx, rdx, rsi, rdi, r8-r11.
mv_scale:
        push    rbx
        mov     ebx, ecx                        ; y
        mov     r11d, edx                       ; x
        mov     r9d, [r15 + AV1D.FrameWidth]
        mov     r10d, [r15 + AV1D.FrameHeight]
        lea     eax, [r9 + r9]
        cmp     eax, edi
        jb      .bad                            ; 2 * FrameWidth >= RefUpscaledWidth
        lea     eax, [r10 + r10]
        cmp     eax, esi
        jb      .bad                            ; 2 * FrameHeight >= RefFrameHeight
        mov     eax, edi
        shl     eax, 4
        cmp     r9d, eax
        ja      .bad                            ; FrameWidth <= 16 * RefUpscaledWidth
        mov     eax, esi
        shl     eax, 4
        cmp     r10d, eax
        ja      .bad                            ; FrameHeight <= 16 * RefFrameHeight
        ; xScale / yScale
        mov     eax, edi
        shl     rax, REF_SCALE_SHIFT
        mov     edx, r9d
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     r9
        mov     rdi, rax                        ; xScale
        mov     eax, esi
        shl     rax, REF_SCALE_SHIFT
        mov     edx, r10d
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     r10
        mov     rsi, rax                        ; yScale
        ; stepX / stepY = Round2Signed(scale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS)
        lea     eax, [rdi + 8]
        shr     eax, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        mov     [PR + PP.stepX], eax
        lea     eax, [rsi + 8]
        shr     eax, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        mov     [PR + PP.stepY], eax
        ; origX = (x << SUBPEL_BITS) + ((2 * mv[1]) >> subX) + halfSample
        mov     eax, r8d
        sar     eax, 16
        add     eax, eax
        mov     ecx, [PR + PP.subX]
        sar     eax, cl
        shl     r11d, SUBPEL_BITS
        add     eax, r11d
        add     eax, 1 shl (SUBPEL_BITS - 1)
        movsxd  rax, eax
        imul    rax, rdi
        sub     rax, (1 shl (SUBPEL_BITS - 1)) shl REF_SCALE_SHIFT  ; baseX
        mov     ecx, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS
        ROUND2SIGNED_CL rax, rdx
        add     eax, (1 shl (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2
        mov     [PR + PP.startX], eax
        ; origY
        movsx   eax, r8w
        add     eax, eax
        mov     ecx, [PR + PP.subY]
        sar     eax, cl
        shl     ebx, SUBPEL_BITS
        add     eax, ebx
        add     eax, 1 shl (SUBPEL_BITS - 1)
        movsxd  rax, eax
        imul    rax, rsi
        sub     rax, (1 shl (SUBPEL_BITS - 1)) shl REF_SCALE_SHIFT  ; baseY
        mov     ecx, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS
        ROUND2SIGNED_CL rax, rdx
        add     eax, (1 shl (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2
        mov     [PR + PP.startY], eax
        xor     eax, eax
        pop     rbx
        ret
.bad:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; Reference plane setup for 7.11.3.4 / 7.11.3.5: rdi = FR* (ref), esi =
; RefUpscaledWidth, edx = RefFrameHeight -> PP.refBase, PP.refStride,
; PP.lastX = ((RefUpscaledWidth + subX) >> subX) - 1, PP.lastY likewise.
; Clobbers rax, rcx, rdx, rsi, r8.
setup_ref:
        push    rbx
        mov     ebx, edx
        mov     r8d, esi
        mov     esi, [PR + PP.plane]
        call    plane_of
        mov     [PR + PP.refBase], rax
        mov     [PR + PP.refStride], edx
        mov     ecx, [PR + PP.subX]
        mov     eax, r8d
        add     eax, ecx
        shr     eax, cl
        dec     eax
        mov     [PR + PP.lastX], eax
        mov     ecx, [PR + PP.subY]
        mov     eax, ebx
        add     eax, ecx
        shr     eax, cl
        dec     eax
        mov     [PR + PP.lastY], eax
        pop     rbx
        ret

; eax = InterpFilters value -> eax = av_subpel_filters index after the
; w <= 4 / h <= 4 substitution of 7.11.3.4 (size in edx).  Clobbers ecx.
macro SMALL_FILTER {
        local   .done
        cmp     edx, 4
        ja      .done
        cmp     eax, BILINEAR
        je      .done
        cmp     eax, EIGHTTAP_SMOOTH
        mov     eax, 4
        mov     ecx, 5
        cmove   eax, ecx
.done:
}

; ---------------------------------------------------------------------------
; dry_rows (AV1_PASS_ENTROPY): the reference rows a block inter prediction
; of PP.bh rows from PP.startY / PP.stepY reads (7.11.3.4: rows
; Clip3(0, lastY, (startY >> SCALE_SUBPEL_BITS) + r - 3) for r below
; intermediateHeight = (((bh - 1) * yStep + (1 << SCALE_SUBPEL_BITS) - 1)
; >> SCALE_SUBPEL_BITS) + 8) raise AV1D.lp_need[k], an exclusive luma row
; bound, for every k with AV1D.fc_ref[k] = PP.refFr (none for intrabc).
; dry_full: every row of the plane (block warp).  After setup_ref.
; Clobbers rax, rcx, rdx.
dry_rows:
        mov     eax, [PR + PP.bh]
        dec     eax
        imul    eax, [PR + PP.stepY]
        add     eax, (1 shl SCALE_SUBPEL_BITS) - 1
        sar     eax, SCALE_SUBPEL_BITS
        mov     ecx, [PR + PP.startY]
        sar     ecx, SCALE_SUBPEL_BITS
        lea     eax, [rax + rcx + 4]            ; the last row (unclamped)
        cmp     eax, [PR + PP.lastY]
        jle     dry_bound
dry_full:
        mov     eax, [PR + PP.lastY]
dry_bound:
        test    eax, eax
        jns     .in
        xor     eax, eax
.in:    inc     eax
        mov     ecx, [PR + PP.subY]
        shl     eax, cl                         ; luma rows
        mov     rdx, [PR + PP.refFr]
        xor     ecx, ecx
.k:     cmp     [r15 + AV1D.fc_ref + rcx * 8], rdx
        jne     .next
        cmp     [r15 + AV1D.lp_need + rcx * 4], eax
        jae     .next
        mov     [r15 + AV1D.lp_need + rcx * 4], eax
.next:  inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .k
        ret

; ---------------------------------------------------------------------------
; Block inter prediction process (7.11.3.4) through the context's kernel
; table (av1_mc.inc).  mck_fill builds PP.mck from PP: refBase/refStride/
; lastX/lastY (setup_ref), startX, startY, stepX, stepY, bw, bh, filtX =
; InterpFilters[candRow][candCol][1], filtY = InterpFilters[..][0] (each
; after the 4-tap rule), InterRound0, InterRound1, pixMax.  -> rdi = &PP.mck.
; Clobbers rax, rcx, rdx.
mck_fill:
        lea     rdi, [PR + PP.mck]
        mov     rax, [PR + PP.refBase]
        mov     [rdi + MCK.ref], rax
        mov     eax, [PR + PP.refStride]
        mov     [rdi + MCK.ref_stride], eax
        mov     eax, [PR + PP.lastX]
        mov     [rdi + MCK.lastX], eax
        mov     eax, [PR + PP.lastY]
        mov     [rdi + MCK.lastY], eax
        mov     eax, [PR + PP.startX]
        mov     [rdi + MCK.startX], eax
        mov     eax, [PR + PP.startY]
        mov     [rdi + MCK.startY], eax
        mov     eax, [PR + PP.stepX]
        mov     [rdi + MCK.stepX], eax
        mov     eax, [PR + PP.stepY]
        mov     [rdi + MCK.stepY], eax
        mov     eax, [PR + PP.bw]
        mov     [rdi + MCK.w], eax
        mov     eax, [PR + PP.bh]
        mov     [rdi + MCK.h], eax
        mov     eax, [PR + PP.InterRound0]
        mov     [rdi + MCK.round0], eax
        mov     eax, [PR + PP.InterRound1]
        mov     [rdi + MCK.round1], eax
        mov     eax, [PR + PP.pixMax]
        mov     [rdi + MCK.pixMax], eax
        mov     eax, [PR + PP.filtX]
        mov     edx, [PR + PP.bw]
        SMALL_FILTER
        shl     eax, 8                          ; 16 phases * 16 bytes
        lea     rdx, [av_subpel_filters]
        add     rax, rdx
        mov     [rdi + MCK.filtX], rax
        mov     eax, [PR + PP.filtY]
        mov     edx, [PR + PP.bh]
        SMALL_FILTER
        shl     eax, 8
        lea     rdx, [av_subpel_filters]
        add     rax, rdx
        mov     [rdi + MCK.filtY], rax
        lea     rax, [PR + PP.mctmp]
        mov     [rdi + MCK.tmp], rax
        ret

; block_inter_pred: i32 prediction into PP.dst (PRED_STRIDE elements per
; row) through KT.mc_prep, or KT.mc_scaled when xStep or yStep differs from
; 1 << SCALE_SUBPEL_BITS.  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
block_inter_pred:
        call    mck_fill
        mov     rax, [PR + PP.dst]
        mov     [rdi + MCK.dst], rax
        mov     dword [rdi + MCK.dst_stride], PRED_STRIDE * 4
        mov     eax, [PR + PP.stepX]
        xor     eax, 1 shl SCALE_SUBPEL_BITS
        mov     ecx, [PR + PP.stepY]
        xor     ecx, 1 shl SCALE_SUBPEL_BITS
        or      eax, ecx
        jnz     .scaled
        jmp     qword [r15 + AV1D.kt + KT.mc_prep]
.scaled:
        jmp     qword [r15 + AV1D.kt + KT.mc_scaled]

; block_inter_put(rsi = &CurrFrame[plane][y][x], edx = stride bytes):
; Clip1 of the non-compound prediction (InterPostRound = 0) straight into
; the frame through KT.mc_put (unscaled references only).  Clobbers rax,
; rcx, rdx, rsi, rdi, r8-r11.
block_inter_put:
        push    rsi
        push    rdx
        call    mck_fill
        pop     rdx
        pop     rsi
        mov     [rdi + MCK.dst], rsi
        mov     [rdi + MCK.dst_stride], edx
        jmp     qword [r15 + AV1D.kt + KT.mc_put]

; ---------------------------------------------------------------------------
; Resolve divisor process (7.11.3.7): rdi = d (i64, nonzero: callers pass
; warpParams[2], which the global motion syntax / diag() clamp keep near
; 1 << 16, or det != 0) -> rax = divFactor (i64), edx = divShift.
; Clobbers rcx, rsi, r9.
resolve_divisor:
        mov     rsi, rdi
        sar     rsi, 63                         ; 0 or -1
        mov     rax, rdi
        xor     rax, rsi
        sub     rax, rsi                        ; Abs(d)
        bsr     rcx, rax                        ; n = FloorLog2(Abs(d))
        mov     r9d, ecx
        mov     rdx, 1
        shl     rdx, cl
        sub     rax, rdx                        ; e
        cmp     r9d, DIV_LUT_BITS
        jle     .small
        sub     ecx, DIV_LUT_BITS
        ROUND2_CL rax, rdx                      ; f = Round2(e, n - DIV_LUT_BITS)
        jmp     .lookup
.small:
        mov     ecx, DIV_LUT_BITS
        sub     ecx, r9d
        shl     rax, cl                         ; f = e << (DIV_LUT_BITS - n)
.lookup:
        lea     rdx, [Div_Lut]
        movzx   eax, word [rdx + rax * 2]
        xor     rax, rsi
        sub     rax, rsi                        ; -Div_Lut[f] when d < 0
        lea     edx, [r9 + DIV_LUT_PREC_BITS]
        ret

; ---------------------------------------------------------------------------
; Setup shear process (7.11.3.6): rdi = warpParams (i32[6]) -> eax =
; warpValid, PP.alpha/beta/gamma/delta.  Clobbers rcx, rdx, rsi, rdi, r8, r9.
setup_shear:
        push    rbx
        push    r12
        mov     r12, rdi
        mov     eax, [r12 + 8]
        sub     eax, 1 shl WARPEDMODEL_PREC_BITS
        CLIP3   eax, -32768, 32767
        WARP_REDUCE eax
        mov     [PR + PP.alpha], eax
        mov     eax, [r12 + 12]
        CLIP3   eax, -32768, 32767
        WARP_REDUCE eax
        mov     [PR + PP.beta], eax
        movsxd  rdi, dword [r12 + 8]
        call    resolve_divisor
        mov     rbx, rax                        ; divFactor
        mov     r8d, edx                        ; divShift
        ; gamma0 = Clip3(-32768, 32767,
        ;   Round2Signed((warpParams[4] << WARPEDMODEL_PREC_BITS) * divFactor, divShift))
        movsxd  rax, dword [r12 + 16]
        shl     rax, WARPEDMODEL_PREC_BITS
        imul    rax, rbx
        mov     ecx, r8d
        ROUND2SIGNED_CL rax, rdx
        CLIP3   rax, -32768, 32767
        WARP_REDUCE eax
        mov     [PR + PP.gamma], eax
        ; delta0 = Clip3(-32768, 32767, warpParams[5] -
        ;   Round2Signed(warpParams[3] * warpParams[4] * divFactor, divShift) - (1 << 16))
        movsxd  rax, dword [r12 + 12]
        movsxd  rdx, dword [r12 + 16]
        imul    rax, rdx
        imul    rax, rbx
        mov     ecx, r8d
        ROUND2SIGNED_CL rax, rdx
        movsxd  rdx, dword [r12 + 20]
        sub     rdx, rax
        sub     rdx, 1 shl WARPEDMODEL_PREC_BITS
        CLIP3   rdx, -32768, 32767
        WARP_REDUCE edx
        mov     [PR + PP.delta], edx
        ; warpValid
        mov     eax, [PR + PP.alpha]
        ABS32   eax, ecx
        shl     eax, 2
        mov     edx, [PR + PP.beta]
        ABS32   edx, ecx
        imul    edx, 7
        add     eax, edx
        cmp     eax, 1 shl WARPEDMODEL_PREC_BITS
        jge     .invalid
        mov     eax, [PR + PP.gamma]
        ABS32   eax, ecx
        mov     edx, [PR + PP.delta]
        ABS32   edx, ecx
        add     eax, edx
        shl     eax, 2
        cmp     eax, 1 shl WARPEDMODEL_PREC_BITS
        jge     .invalid
        mov     eax, 1
        pop     r12
        pop     rbx
        ret
.invalid:
        xor     eax, eax
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; Block warp process (7.11.3.5) for the 8x8 section PP.i8 / PP.j8.
; Inputs in PP: warpParams, x, y, w, h, subX, subY, refBase/refStride/
; lastX/lastY, alpha..delta (setup_shear of warpParams), dst,
; InterRound0/1.  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
block_warp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12, [PR + PP.warpParams]
        mov     eax, [PR + PP.j8]
        shl     eax, 3
        add     eax, [PR + PP.x]
        add     eax, 4
        mov     ecx, [PR + PP.subX]
        shl     eax, cl
        movsxd  r8, eax                         ; srcX
        mov     eax, [PR + PP.i8]
        shl     eax, 3
        add     eax, [PR + PP.y]
        add     eax, 4
        mov     ecx, [PR + PP.subY]
        shl     eax, cl
        movsxd  r9, eax                         ; srcY
        movsxd  rax, dword [r12 + 8]
        imul    rax, r8
        movsxd  rdx, dword [r12 + 12]
        imul    rdx, r9
        add     rax, rdx
        movsxd  rdx, dword [r12]
        add     rax, rdx                        ; dstX
        mov     ecx, [PR + PP.subX]
        sar     rax, cl                         ; x4
        mov     rdx, rax
        sar     rdx, WARPEDMODEL_PREC_BITS
        mov     [PR + PP.ix4], edx
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        mov     [PR + PP.sx4], eax
        movsxd  rax, dword [r12 + 16]
        imul    rax, r8
        movsxd  rdx, dword [r12 + 20]
        imul    rdx, r9
        add     rax, rdx
        movsxd  rdx, dword [r12 + 4]
        add     rax, rdx                        ; dstY
        mov     ecx, [PR + PP.subY]
        sar     rax, cl                         ; y4
        mov     rdx, rax
        sar     rdx, WARPEDMODEL_PREC_BITS
        mov     [PR + PP.iy4], edx
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        mov     [PR + PP.sy4], eax
        ; horizontal filter: intermediate[i1 + 7][i2 + 4], i1 = -7..7, i2 = -4..3
        lea     rdi, [PR + PP.winter]
        mov     r13d, -7
.h_row:
        mov     eax, [PR + PP.iy4]
        add     eax, r13d
        CLIP3   eax, 0, [PR + PP.lastY]
        mov     edx, [PR + PP.refStride]
        imul    rax, rdx
        mov     rsi, [PR + PP.refBase]
        add     rsi, rax
        mov     r14d, -4
.h_col:
        mov     eax, [PR + PP.alpha]
        imul    eax, r14d
        mov     edx, [PR + PP.beta]
        imul    edx, r13d
        add     eax, edx
        add     eax, [PR + PP.sx4]
        ROUND2  eax, WARPEDDIFF_PREC_BITS
        add     eax, WARPEDPIXEL_PREC_SHIFTS    ; offs
        lea     rbp, [Warped_Filters]
        lea     rbp, [rbp + rax * 8]
        mov     r8d, [PR + PP.ix4]
        add     r8d, r14d
        sub     r8d, 3
        xor     ebx, ebx
        xor     ecx, ecx
.h_tap:
        lea     eax, [r8 + rcx]
        CLIP3   eax, 0, [PR + PP.lastX]
        movzx   eax, word [rsi + rax * 2]
        movsx   edx, byte [rbp + rcx]
        imul    eax, edx
        add     ebx, eax
        inc     ecx
        cmp     ecx, 8
        jb      .h_tap
        mov     ecx, [PR + PP.InterRound0]
        ROUND2_CL ebx, eax
        lea     eax, [r13 + 7]
        shl     eax, 3
        add     eax, r14d
        add     eax, 4
        mov     [rdi + rax * 4], ebx
        inc     r14d
        cmp     r14d, 4
        jl      .h_col
        inc     r13d
        cmp     r13d, 8
        jl      .h_row
        ; vertical filter, i1 < Min(4, h - i8 * 8 - 4), i2 < Min(4, w - j8 * 8 - 4)
        mov     r9d, [PR + PP.h]
        mov     eax, [PR + PP.i8]
        shl     eax, 3
        sub     r9d, eax
        sub     r9d, 4
        CLIP3   r9d, -4, 4
        mov     r10d, [PR + PP.w]
        mov     eax, [PR + PP.j8]
        shl     eax, 3
        sub     r10d, eax
        sub     r10d, 4
        CLIP3   r10d, -4, 4
        mov     r13d, -4
.v_row:
        cmp     r13d, r9d
        jge     .done
        mov     r14d, -4
.v_col:
        cmp     r14d, r10d
        jge     .v_next
        mov     eax, [PR + PP.gamma]
        imul    eax, r14d
        mov     edx, [PR + PP.delta]
        imul    edx, r13d
        add     eax, edx
        add     eax, [PR + PP.sy4]
        ROUND2  eax, WARPEDDIFF_PREC_BITS
        add     eax, WARPEDPIXEL_PREC_SHIFTS
        lea     rbp, [Warped_Filters]
        lea     rbp, [rbp + rax * 8]
        lea     eax, [r13 + 4]
        shl     eax, 3
        add     eax, r14d
        add     eax, 4
        lea     rsi, [rdi + rax * 4]            ; &intermediate[i1 + 4][i2 + 4]
        xor     ebx, ebx
        xor     ecx, ecx
.v_tap:
        mov     eax, [rsi]
        movsx   edx, byte [rbp + rcx]
        imul    eax, edx
        add     ebx, eax
        add     rsi, 8 * 4
        inc     ecx
        cmp     ecx, 8
        jb      .v_tap
        mov     ecx, [PR + PP.InterRound1]
        ROUND2_CL ebx, eax
        mov     eax, [PR + PP.i8]
        shl     eax, 3
        add     eax, r13d
        add     eax, 4
        imul    eax, PRED_STRIDE
        mov     edx, [PR + PP.j8]
        shl     edx, 3
        add     edx, r14d
        add     edx, 4
        add     eax, edx
        mov     rdx, [PR + PP.dst]
        mov     [rdx + rax * 4], ebx
        inc     r14d
        jmp     .v_col
.v_next:
        inc     r13d
        jmp     .v_row
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; Warp estimation process (7.11.3.8): NumSamples / CandList / Mv[0] / MiSize
; -> AV1D.LocalValid, AV1D.LocalWarpParams.  Clobbers rax, rcx, rdx, rsi,
; rdi, r8-r11.

; dst64 = ls_product(a64, b64) = ((a * b) >> 2) + (a + b)
macro LS_PRODUCT dst, a, b {
        mov     dst, a
        imul    dst, b
        sar     dst, 2
        add     dst, a
        add     dst, b
}

; rax = Round2Signed(rax * rbx, r12d) clipped to [lo, hi]; clobbers rcx, rdx.
macro LS_DIVIDE lo, hi {
        imul    rax, rbx
        mov     ecx, r12d
        ROUND2SIGNED_CL rax, rdx
        CLIP3   rax, lo, hi
}

warp_estimation:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        xor     eax, eax
        mov     ecx, 7
.zero:
        mov     [PR + PP.ls + rcx * 8 - 8], rax
        dec     ecx
        jnz     .zero
        mov     ecx, [r15 + AV1D.MiSize]
        lea     rax, [av1_num_4x4_h]
        movzx   eax, byte [rax + rcx]
        mov     edx, [r15 + AV1D.MiRow]
        shl     edx, 2
        lea     eax, [rdx + rax * 2 - 1]
        mov     [PR + PP.midY], eax             ; MiRow * 4 + h4 * 2 - 1
        lea     r12d, [rax * 8]                 ; suy
        lea     rax, [av1_num_4x4_w]
        movzx   eax, byte [rax + rcx]
        mov     edx, [r15 + AV1D.MiCol]
        shl     edx, 2
        lea     eax, [rdx + rax * 2 - 1]
        mov     [PR + PP.midX], eax
        lea     r13d, [rax * 8]                 ; sux
        movsx   eax, word [r15 + AV1D.Mv]
        lea     r14d, [r12 + rax]               ; duy = suy + Mv[0][0]
        movsx   eax, word [r15 + AV1D.Mv + 2]
        lea     ebp, [r13 + rax]                ; dux = sux + Mv[0][1]
        xor     ebx, ebx
.sample:
        cmp     ebx, [r15 + AV1D.NumSamples]
        jge     .solve
        mov     eax, ebx
        shl     eax, 4
        lea     rsi, [r15 + AV1D.CandList + rax]
        mov     eax, [rsi]
        sub     eax, r12d
        movsxd  r9, eax                         ; sy
        mov     eax, [rsi + 4]
        sub     eax, r13d
        movsxd  r8, eax                         ; sx
        mov     eax, [rsi + 8]
        sub     eax, r14d
        movsxd  r11, eax                        ; dy
        mov     eax, [rsi + 12]
        sub     eax, ebp
        movsxd  r10, eax                        ; dx
        mov     rax, r8
        sub     rax, r10
        mov     rdx, rax
        sar     rdx, 63
        xor     rax, rdx
        sub     rax, rdx
        cmp     rax, LS_MV_MAX
        jge     .next
        mov     rax, r9
        sub     rax, r11
        mov     rdx, rax
        sar     rdx, 63
        xor     rax, rdx
        sub     rax, rdx
        cmp     rax, LS_MV_MAX
        jge     .next
        LS_PRODUCT rax, r8, r8
        add     rax, 8
        add     [PR + PP.ls + 0 * 8], rax       ; A[0][0]
        LS_PRODUCT rax, r8, r9
        add     rax, 4
        add     [PR + PP.ls + 1 * 8], rax       ; A[0][1]
        LS_PRODUCT rax, r9, r9
        add     rax, 8
        add     [PR + PP.ls + 2 * 8], rax       ; A[1][1]
        LS_PRODUCT rax, r8, r10
        add     rax, 8
        add     [PR + PP.ls + 3 * 8], rax       ; Bx[0]
        LS_PRODUCT rax, r9, r10
        add     rax, 4
        add     [PR + PP.ls + 4 * 8], rax       ; Bx[1]
        LS_PRODUCT rax, r8, r11
        add     rax, 4
        add     [PR + PP.ls + 5 * 8], rax       ; By[0]
        LS_PRODUCT rax, r9, r11
        add     rax, 8
        add     [PR + PP.ls + 6 * 8], rax       ; By[1]
.next:
        inc     ebx
        jmp     .sample
.solve:
        mov     rax, [PR + PP.ls + 0 * 8]
        imul    rax, [PR + PP.ls + 2 * 8]
        mov     rdx, [PR + PP.ls + 1 * 8]
        imul    rdx, rdx
        sub     rax, rdx                        ; det
        jnz     .valid
        mov     dword [r15 + AV1D.LocalValid], 0
        jmp     .done
.valid:
        mov     dword [r15 + AV1D.LocalValid], 1
        mov     rdi, rax
        call    resolve_divisor
        mov     rbx, rax                        ; divFactor
        sub     edx, WARPEDMODEL_PREC_BITS
        jge     .shift_ok
        mov     ecx, edx
        neg     ecx
        shl     rbx, cl
        xor     edx, edx
.shift_ok:
        mov     r12d, edx                       ; divShift
DIAG_LO = (1 shl WARPEDMODEL_PREC_BITS) - WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1
DIAG_HI = (1 shl WARPEDMODEL_PREC_BITS) + WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1
NDIAG_LO = -WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1
NDIAG_HI = WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1
        ; [2] = diag(A[1][1] * Bx[0] - A[0][1] * Bx[1])
        mov     rax, [PR + PP.ls + 2 * 8]
        imul    rax, [PR + PP.ls + 3 * 8]
        mov     rsi, [PR + PP.ls + 1 * 8]
        imul    rsi, [PR + PP.ls + 4 * 8]
        sub     rax, rsi
        LS_DIVIDE DIAG_LO, DIAG_HI
        mov     [r15 + AV1D.LocalWarpParams + 2 * 4], eax
        ; [3] = nondiag(-A[0][1] * Bx[0] + A[0][0] * Bx[1])
        mov     rax, [PR + PP.ls + 0 * 8]
        imul    rax, [PR + PP.ls + 4 * 8]
        mov     rsi, [PR + PP.ls + 1 * 8]
        imul    rsi, [PR + PP.ls + 3 * 8]
        sub     rax, rsi
        LS_DIVIDE NDIAG_LO, NDIAG_HI
        mov     [r15 + AV1D.LocalWarpParams + 3 * 4], eax
        ; [4] = nondiag(A[1][1] * By[0] - A[0][1] * By[1])
        mov     rax, [PR + PP.ls + 2 * 8]
        imul    rax, [PR + PP.ls + 5 * 8]
        mov     rsi, [PR + PP.ls + 1 * 8]
        imul    rsi, [PR + PP.ls + 6 * 8]
        sub     rax, rsi
        LS_DIVIDE NDIAG_LO, NDIAG_HI
        mov     [r15 + AV1D.LocalWarpParams + 4 * 4], eax
        ; [5] = diag(-A[0][1] * By[0] + A[0][0] * By[1])
        mov     rax, [PR + PP.ls + 0 * 8]
        imul    rax, [PR + PP.ls + 6 * 8]
        mov     rsi, [PR + PP.ls + 1 * 8]
        imul    rsi, [PR + PP.ls + 5 * 8]
        sub     rax, rsi
        LS_DIVIDE DIAG_LO, DIAG_HI
        mov     [r15 + AV1D.LocalWarpParams + 5 * 4], eax
        ; vx = mvx * (1 << (WARPEDMODEL_PREC_BITS - 3)) -
        ;      (midX * (LWP[2] - (1 << 16)) + midY * LWP[3])
        movsxd  r8, dword [PR + PP.midX]
        movsxd  r9, dword [PR + PP.midY]
        movsxd  rax, dword [r15 + AV1D.LocalWarpParams + 2 * 4]
        sub     rax, 1 shl WARPEDMODEL_PREC_BITS
        imul    rax, r8
        movsxd  rdx, dword [r15 + AV1D.LocalWarpParams + 3 * 4]
        imul    rdx, r9
        add     rax, rdx
        movsx   rdx, word [r15 + AV1D.Mv + 2]
        shl     rdx, WARPEDMODEL_PREC_BITS - 3
        sub     rdx, rax
        CLIP3   rdx, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - 1
        mov     [r15 + AV1D.LocalWarpParams + 0 * 4], edx
        ; vy = mvy * (1 << 13) - (midX * LWP[4] + midY * (LWP[5] - (1 << 16)))
        movsxd  rax, dword [r15 + AV1D.LocalWarpParams + 4 * 4]
        imul    rax, r8
        movsxd  rdx, dword [r15 + AV1D.LocalWarpParams + 5 * 4]
        sub     rdx, 1 shl WARPEDMODEL_PREC_BITS
        imul    rdx, r9
        add     rax, rdx
        movsx   rdx, word [r15 + AV1D.Mv]
        shl     rdx, WARPEDMODEL_PREC_BITS - 3
        sub     rdx, rax
        CLIP3   rdx, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - 1
        mov     [r15 + AV1D.LocalWarpParams + 1 * 4], edx
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; Distance weights process (7.11.3.15) for the MI record PP.candMI
; -> PP.FwdWeight, PP.BckWeight.  Calls av1_get_relative_dist (5.9.3).
; Entered with rsp = 8 mod 16 (three pushes realign it).
distance_weights:
        push    rbx
        push    r12
        push    r13
        xor     ebx, ebx
.dist:
        mov     rax, [PR + PP.candMI]
        movsx   eax, byte [rax + MI.ref0 + rbx]
        mov     edi, [r15 + AV1D.OrderHints + rax * 4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        ABS32   eax, ecx
        CLIP3   eax, 0, MAX_FRAME_DISTANCE
        mov     r13d, r12d
        mov     r12d, eax
        inc     ebx
        cmp     ebx, 2
        jb      .dist
        ; r12d = dist[1] = d0, r13d = dist[0] = d1
        xor     ebx, ebx
        cmp     r12d, r13d
        setle   bl                              ; order = d0 <= d1
        lea     r8, [Quant_Dist_Weight]
        mov     r9d, 3
        test    r12d, r12d
        jz      .lookup
        test    r13d, r13d
        jz      .lookup
        xor     r9d, r9d
.search:
        lea     rax, [rbx + r9 * 2]
        movzx   eax, byte [r8 + rax]            ; c0 = Quant_Dist_Weight[i][order]
        imul    eax, r12d                       ; d0 * c0
        mov     edx, 1
        sub     edx, ebx
        lea     rdx, [r9 * 2 + rdx]
        movzx   edx, byte [r8 + rdx]            ; c1 = Quant_Dist_Weight[i][1 - order]
        imul    edx, r13d                       ; d1 * c1
        test    ebx, ebx
        jz      .order0
        cmp     eax, edx
        jg      .lookup
        jmp     .cont
.order0:
        cmp     eax, edx
        jl      .lookup
.cont:
        inc     r9d
        cmp     r9d, 3
        jb      .search
.lookup:
        lea     r8, [Quant_Dist_Lookup]
        lea     rax, [rbx + r9 * 2]
        movzx   eax, byte [r8 + rax]
        mov     [PR + PP.FwdWeight], eax
        mov     edx, 1
        sub     edx, ebx
        lea     rdx, [r9 * 2 + rdx]
        movzx   eax, byte [r8 + rdx]
        mov     [PR + PP.BckWeight], eax
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; MasterMask[dir][a][b] of initialise_wedge_mask_table() (7.11.3.11):
; edi = dir, esi = a, edx = b (0..63) -> eax.  The table construction maps
;   OBLIQUE63[i][j]  = (i even ? Even : Odd)[Clip3(0, 63, j - (16 - ((i + 1) >> 1)))]
;   VERTICAL[i][j]   = Wedge_Master_Vertical[j]
;   OBLIQUE27[a][b]  = OBLIQUE63[b][a]
;   OBLIQUE117[a][b] = 64 - OBLIQUE63[a][63 - b]
;   OBLIQUE153[a][b] = 64 - OBLIQUE63[b][63 - a]
;   HORIZONTAL[a][b] = VERTICAL[b][a]
; Clobbers rcx, rdx, rsi, r8.
master_mask:
        cmp     edi, WEDGE_VERTICAL
        ja      .oblique
        je      .vertical
        mov     edx, esi
.vertical:
        lea     r8, [Wedge_Master_Vertical]
        movzx   eax, byte [r8 + rdx]
        ret
.oblique:
        cmp     edi, WEDGE_OBLIQUE63
        je      .o63
        jb      .o27
        cmp     edi, WEDGE_OBLIQUE117
        je      .o117
        ; OBLIQUE153: 64 - O63[b][63 - a]
        mov     ecx, MASK_MASTER_SIZE - 1
        sub     ecx, esi
        mov     esi, edx
        mov     edx, ecx
        call    .o63
        neg     eax
        add     eax, 64
        ret
.o117:
        mov     ecx, MASK_MASTER_SIZE - 1
        sub     ecx, edx
        mov     edx, ecx
        call    .o63
        neg     eax
        add     eax, 64
        ret
.o27:
        xchg    esi, edx
.o63:
        lea     ecx, [rsi + 1]
        shr     ecx, 1
        neg     ecx
        add     ecx, MASK_MASTER_SIZE / 4       ; shift
        sub     edx, ecx
        CLIP3   edx, 0, MASK_MASTER_SIZE - 1
        lea     r8, [Wedge_Master_Oblique_Even]
        test    esi, 1
        jz      .o63_load
        lea     r8, [Wedge_Master_Oblique_Odd]
.o63_load:
        movzx   eax, byte [r8 + rdx]
        ret

; Wedge mask process (7.11.3.11): Mask[i][j] = WedgeMasks[MiSize][wedge_sign]
; [wedge_index][i][j] for i < PP.h, j < PP.w.  Clobbers rax, rcx, rdx, rsi,
; rdi, r8-r11.
wedge_mask:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ecx, [r15 + AV1D.MiSize]
        lea     rax, [av1_num_4x4_w]
        movzx   r9d, byte [rax + rcx]           ; w4
        lea     rax, [av1_num_4x4_h]
        movzx   r10d, byte [rax + rcx]          ; h4
        mov     eax, 2                          ; block_shape
        cmp     r10d, r9d
        je      .shape
        mov     eax, 0
        ja      .shape
        mov     eax, 1
.shape:
        shl     eax, 4
        add     eax, [r15 + AV1D.wedge_index]
        imul    eax, 3
        lea     r11, [Wedge_Codebook]
        add     r11, rax
        movzx   r12d, byte [r11]                ; dir
        shl     r9d, 2                          ; Block_Width
        shl     r10d, 2                         ; Block_Height
        movzx   eax, byte [r11 + 1]
        imul    eax, r9d
        shr     eax, 3
        mov     r13d, MASK_MASTER_SIZE / 2
        sub     r13d, eax                       ; xoff
        movzx   eax, byte [r11 + 2]
        imul    eax, r10d
        shr     eax, 3
        mov     r14d, MASK_MASTER_SIZE / 2
        sub     r14d, eax                       ; yoff
        ; avg over the first row and first column
        xor     ebp, ebp                        ; sum
        xor     ebx, ebx
.sum_row:
        mov     edi, r12d
        mov     esi, r14d
        lea     edx, [r13 + rbx]
        call    master_mask
        add     ebp, eax
        inc     ebx
        cmp     ebx, r9d
        jb      .sum_row
        mov     ebx, 1
.sum_col:
        cmp     ebx, r10d
        jae     .avg
        mov     edi, r12d
        lea     esi, [r14 + rbx]
        mov     edx, r13d
        call    master_mask
        add     ebp, eax
        inc     ebx
        jmp     .sum_col
.avg:
        lea     ecx, [r9 + r10 - 1]             ; w + h - 1
        mov     eax, ecx
        shr     eax, 1
        add     eax, ebp
        xor     edx, edx
        div     ecx
        xor     ebp, ebp
        cmp     eax, 32
        setl    bpl                             ; flipSign = avg < 32
        xor     ebp, [r15 + AV1D.wedge_sign]    ; 1: Mask = 64 - MasterMask
        lea     r11, [PR + PP.Mask]
        xor     r9d, r9d                        ; i
.m_row:
        xor     ebx, ebx                        ; j
.m_col:
        mov     edi, r12d
        lea     esi, [r14 + r9]
        lea     edx, [r13 + rbx]
        call    master_mask
        test    ebp, ebp
        jz      .m_store
        neg     eax
        add     eax, 64
.m_store:
        mov     [r11 + rbx], al
        inc     ebx
        cmp     ebx, [PR + PP.w]
        jb      .m_col
        add     r11, MASK_STRIDE
        inc     r9d
        cmp     r9d, [PR + PP.h]
        jb      .m_row
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Intra mode variant mask process (7.11.3.13) for PP.w x PP.h.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r10.
intra_variant_mask:
        mov     r8d, [PR + PP.w]
        mov     r9d, [PR + PP.h]
        mov     ecx, r8d
        cmp     ecx, r9d
        jae     .max
        mov     ecx, r9d
.max:
        mov     eax, MAX_SB_SIZE
        xor     edx, edx
        div     ecx
        mov     r10d, eax                       ; sizeScale
        mov     edi, [r15 + AV1D.interintra_mode]
        lea     rsi, [Ii_Weights_1d]
        lea     r11, [PR + PP.Mask]
        xor     ecx, ecx                        ; i
.row:
        xor     edx, edx                        ; j
.col:
        mov     eax, 32
        cmp     edi, II_V_PRED
        jne     .h
        mov     eax, ecx
        jmp     .weight
.h:
        cmp     edi, II_H_PRED
        jne     .smooth
        mov     eax, edx
        jmp     .weight
.smooth:
        cmp     edi, II_SMOOTH_PRED
        jne     .store
        mov     eax, ecx
        cmp     eax, edx
        jbe     .weight
        mov     eax, edx
.weight:
        imul    eax, r10d
        movzx   eax, byte [rsi + rax]
.store:
        mov     [r11 + rdx], al
        inc     edx
        cmp     edx, r8d
        jb      .col
        add     r11, MASK_STRIDE
        inc     ecx
        cmp     ecx, r9d
        jb      .row
        ret

; Difference weight mask process (7.11.3.12) for PP.w x PP.h from preds.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
diffwtd_mask:
        mov     ecx, [r15 + AV1D.BitDepth]
        sub     ecx, 8
        add     ecx, [PR + PP.InterPostRound]
        mov     r10d, [r15 + AV1D.mask_type]
        lea     rsi, [PR + PP.preds]
        lea     rdi, [PR + PP.Mask]
        xor     r8d, r8d
.row:
        xor     r9d, r9d
.col:
        mov     eax, [rsi + r9 * 4]
        sub     eax, [rsi + r9 * 4 + PRED_STRIDE * 128 * 4]
        ABS32   eax, edx
        ROUND2_CL eax, edx
        shr     eax, 4
        add     eax, 38
        CLIP3   eax, 0, 64
        test    r10d, r10d
        jz      .store
        neg     eax
        add     eax, 64
.store:
        mov     [rdi + r9], al
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .col
        add     rsi, PRED_STRIDE * 4
        add     rdi, MASK_STRIDE
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .row
        ret

; Mask blend process (7.11.3.14) for PP.plane at (PP.x, PP.y), PP.w x PP.h.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
mask_blend:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        ; mask sampling: 0 direct, 1 horizontal pair, 2 2x2
        xor     ebp, ebp
        mov     eax, [PR + PP.subX]
        or      eax, [PR + PP.subY]
        jz      .mode
        cmp     dword [r15 + AV1D.interintra], 0
        je      .sub
        cmp     dword [r15 + AV1D.wedge_interintra], 0
        je      .mode
.sub:
        mov     ebp, 2
        cmp     dword [PR + PP.subX], 0
        je      .mode
        cmp     dword [PR + PP.subY], 0
        jne     .mode
        mov     ebp, 1
.mode:
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, [PR + PP.plane]
        call    plane_of
        mov     r14d, edx                       ; stride (bytes)
        mov     ecx, [PR + PP.y]
        imul    rcx, r14
        add     rax, rcx
        mov     ecx, [PR + PP.x]
        lea     r13, [rax + rcx * 2]            ; &CurrFrame[plane][dstY][dstX]
        lea     r12, [PR + PP.preds]
        mov     r11d, [PR + PP.pixMax]
        xor     r8d, r8d                        ; y
.row:
        xor     r9d, r9d                        ; x
.col:
        lea     rsi, [PR + PP.Mask]
        cmp     ebp, 1
        je      .m_pair
        ja      .m_quad
        mov     eax, r8d
        imul    eax, MASK_STRIDE
        add     eax, r9d
        movzx   ebx, byte [rsi + rax]
        jmp     .have_m
.m_pair:
        mov     eax, r8d
        imul    eax, MASK_STRIDE
        lea     eax, [rax + r9 * 2]
        movzx   ebx, byte [rsi + rax]
        movzx   edx, byte [rsi + rax + 1]
        add     ebx, edx
        add     ebx, 1
        shr     ebx, 1
        jmp     .have_m
.m_quad:
        mov     eax, r8d
        imul    eax, 2 * MASK_STRIDE
        lea     eax, [rax + r9 * 2]
        movzx   ebx, byte [rsi + rax]
        movzx   edx, byte [rsi + rax + 1]
        add     ebx, edx
        movzx   edx, byte [rsi + rax + MASK_STRIDE]
        add     ebx, edx
        movzx   edx, byte [rsi + rax + MASK_STRIDE + 1]
        add     ebx, edx
        add     ebx, 2
        shr     ebx, 2
.have_m:
        mov     eax, [r12 + r9 * 4]             ; preds[0][y][x]
        cmp     dword [r15 + AV1D.interintra], 0
        je      .compound
        ; pred0 = Clip1(Round2(preds[0], InterPostRound)), pred1 = CurrFrame
        mov     ecx, [PR + PP.InterPostRound]
        ROUND2_CL eax, edx
        CLIP3   eax, 0, r11d
        mov     ecx, 64
        sub     ecx, ebx
        imul    eax, ecx                        ; (64 - m) * pred0
        movzx   edx, word [r13 + r9 * 2]
        imul    edx, ebx                        ; m * pred1
        add     eax, edx
        ROUND2  eax, 6
        jmp     .store
.compound:
        imul    eax, ebx                        ; m * pred0
        mov     edx, [r12 + r9 * 4 + PRED_STRIDE * 128 * 4]
        mov     ecx, 64
        sub     ecx, ebx
        imul    edx, ecx                        ; (64 - m) * pred1
        add     eax, edx
        mov     ecx, [PR + PP.InterPostRound]
        add     ecx, 6
        ROUND2_CL eax, edx
        CLIP3   eax, 0, r11d
.store:
        mov     [r13 + r9 * 2], ax
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .col
        add     r12, PRED_STRIDE * 4
        add     r13, r14
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .row
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; predict_overlap (7.11.3.9) for the candidate PP.ob_mi: block inter
; prediction of PP.ob_predW x PP.ob_predH at (PP.ob_predX, PP.ob_predY) with
; the candidate's Mvs[0] / RefFrames[0] / InterpFilters, Clip1, then the
; overlap blending process (7.11.3.10) with PP.ob_pass / PP.ob_mask.
; -> eax status.  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
predict_overlap:
        push    rbx
        push    r12
        push    r13
        mov     rbx, [PR + PP.ob_mi]
        movsx   eax, byte [rbx + MI.ref0]
        mov     ecx, [r15 + AV1D.ref_frame_idx + rax * 4 - 4]
        mov     rdi, [r15 + AV1D.slot + rcx * 8]
        test    rdi, rdi
        jz      .estate
        mov     [PR + PP.refFr], rdi
        mov     r12d, [rdi + FR.upscaled_width]
        mov     r13d, [rdi + FR.frame_height]
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, [PR + PP.ob_predX]
        mov     ecx, [PR + PP.ob_predY]
        mov     r8d, dword [rbx + MI.mv0]
        call    mv_scale
        test    eax, eax
        jnz     .out
        mov     rdi, [PR + PP.refFr]
        mov     esi, r12d
        mov     edx, r13d
        call    setup_ref
        mov     eax, [PR + PP.ob_predW]
        mov     [PR + PP.bw], eax
        mov     eax, [PR + PP.ob_predH]
        mov     [PR + PP.bh], eax
        movzx   eax, byte [rbx + MI.filt1]
        mov     [PR + PP.filtX], eax
        movzx   eax, byte [rbx + MI.filt0]
        mov     [PR + PP.filtY], eax
        lea     rax, [PR + PP.preds]
        mov     [PR + PP.dst], rax
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        jne     .predict
        call    dry_rows
        xor     eax, eax
        jmp     .out
.predict:
        call    block_inter_pred
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, [PR + PP.plane]
        call    plane_of
        mov     r12d, edx
        mov     ecx, [PR + PP.ob_predY]
        imul    rcx, r12
        add     rax, rcx
        mov     ecx, [PR + PP.ob_predX]
        lea     r13, [rax + rcx * 2]            ; &CurrFrame[plane][predY][predX]
        lea     rsi, [PR + PP.preds]
        mov     rdi, [PR + PP.ob_mask]
        mov     r11d, [PR + PP.pixMax]
        xor     r8d, r8d
.row:
        xor     r9d, r9d
.col:
        mov     eax, [rsi + r9 * 4]
        CLIP3   eax, 0, r11d                    ; obmcPred = Clip1(obmcPred)
        movzx   ecx, byte [rdi + r8]            ; pass 0: m = mask[i]
        cmp     dword [PR + PP.ob_pass], 0
        je      .m
        movzx   ecx, byte [rdi + r9]            ; pass 1: m = mask[j]
.m:
        mov     edx, 64
        sub     edx, ecx
        imul    eax, edx
        movzx   edx, word [r13 + r9 * 2]
        imul    edx, ecx
        add     eax, edx
        ROUND2  eax, 6
        mov     [r13 + r9 * 2], ax
        inc     r9d
        cmp     r9d, [PR + PP.ob_predW]
        jb      .col
        add     rsi, PRED_STRIDE * 4
        add     r13, r12
        inc     r8d
        cmp     r8d, [PR + PP.ob_predH]
        jb      .row
        xor     eax, eax
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret
.estate:
        mov     eax, AV1_ESTATE
        jmp     .out

; ---------------------------------------------------------------------------
; Overlapped motion compensation process (7.11.3.9) for PP.plane, PP.w x
; PP.h -> eax status.  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
obmc:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .left
        ; get_plane_residual_size(MiSize, plane) >= BLOCK_8X8
        mov     eax, [r15 + AV1D.MiSize]
        shl     eax, 2
        mov     ecx, [PR + PP.subX]
        lea     eax, [rax + rcx * 2]
        add     eax, [PR + PP.subY]
        lea     rdx, [av1_subsampled_size]
        movzx   eax, byte [rdx + rax]
        cmp     eax, BLOCK_8X8
        jb      .left
        mov     dword [PR + PP.ob_pass], 0
        mov     ecx, [r15 + AV1D.MiSize]
        lea     rax, [av1_num_4x4_w]
        movzx   r14d, byte [rax + rcx]
        add     r14d, [r15 + AV1D.MiCol]
        cmp     r14d, [r15 + AV1D.MiCols]
        jbe     .a_end
        mov     r14d, [r15 + AV1D.MiCols]       ; Min(MiCols, MiCol + w4)
.a_end:
        lea     rax, [av1_mi_width_log2]
        movzx   r13d, byte [rax + rcx]
        cmp     r13d, 4
        jbe     .a_limit
        mov     r13d, 4                         ; nLimit
.a_limit:
        xor     r12d, r12d                      ; nCount
        mov     ebp, [r15 + AV1D.MiCol]         ; x4
.a_loop:
        cmp     r12d, r13d
        jge     .left
        cmp     ebp, r14d
        jge     .left
        mov     esi, [r15 + AV1D.MiRow]
        dec     esi                             ; candRow
        mov     edx, ebp
        or      edx, 1                          ; candCol
        AV1_MI_ADDR rbx, ebx, esi, edx
        movzx   eax, byte [rbx + MI.size]
        lea     rcx, [av1_num_4x4_w]
        movzx   eax, byte [rcx + rax]
        CLIP3   eax, 2, 16
        mov     [PR + PP.ob_step], eax
        movsx   eax, byte [rbx + MI.ref0]
        cmp     eax, INTRA_FRAME
        jle     .a_next
        inc     r12d
        mov     [PR + PP.ob_mi], rbx
        mov     eax, [PR + PP.ob_step]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [PR + PP.subX]
        shr     eax, cl
        cmp     eax, [PR + PP.w]
        jbe     .a_pw
        mov     eax, [PR + PP.w]
.a_pw:
        mov     [PR + PP.ob_predW], eax         ; Min(w, (step4 * MI_SIZE) >> subX)
        mov     eax, [PR + PP.h]
        shr     eax, 1
        mov     edx, 32
        mov     ecx, [PR + PP.subY]
        shr     edx, cl
        cmp     eax, edx
        jbe     .a_ph
        mov     eax, edx
.a_ph:
        mov     [PR + PP.ob_predH], eax         ; Min(h >> 1, 32 >> subY)
        lea     rdx, [Obmc_Masks]
        lea     rdx, [rdx + rax - 2]            ; get_obmc_mask(predH)
        mov     [PR + PP.ob_mask], rdx
        mov     eax, ebp
        shl     eax, 2
        mov     ecx, [PR + PP.subX]
        shr     eax, cl
        mov     [PR + PP.ob_predX], eax
        mov     eax, [r15 + AV1D.MiRow]
        shl     eax, 2
        mov     ecx, [PR + PP.subY]
        shr     eax, cl
        mov     [PR + PP.ob_predY], eax
        call    predict_overlap
        test    eax, eax
        jnz     .out
.a_next:
        add     ebp, [PR + PP.ob_step]
        jmp     .a_loop
.left:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .ok
        mov     dword [PR + PP.ob_pass], 1
        mov     ecx, [r15 + AV1D.MiSize]
        lea     rax, [av1_num_4x4_h]
        movzx   r14d, byte [rax + rcx]
        add     r14d, [r15 + AV1D.MiRow]
        cmp     r14d, [r15 + AV1D.MiRows]
        jbe     .l_end
        mov     r14d, [r15 + AV1D.MiRows]       ; Min(MiRows, MiRow + h4)
.l_end:
        lea     rax, [av1_mi_height_log2]
        movzx   r13d, byte [rax + rcx]
        cmp     r13d, 4
        jbe     .l_limit
        mov     r13d, 4
.l_limit:
        xor     r12d, r12d
        mov     ebp, [r15 + AV1D.MiRow]         ; y4
.l_loop:
        cmp     r12d, r13d
        jge     .ok
        cmp     ebp, r14d
        jge     .ok
        mov     esi, ebp
        or      esi, 1                          ; candRow
        mov     edx, [r15 + AV1D.MiCol]
        dec     edx                             ; candCol
        AV1_MI_ADDR rbx, ebx, esi, edx
        movzx   eax, byte [rbx + MI.size]
        lea     rcx, [av1_num_4x4_h]
        movzx   eax, byte [rcx + rax]
        CLIP3   eax, 2, 16
        mov     [PR + PP.ob_step], eax
        movsx   eax, byte [rbx + MI.ref0]
        cmp     eax, INTRA_FRAME
        jle     .l_next
        inc     r12d
        mov     [PR + PP.ob_mi], rbx
        mov     eax, [PR + PP.w]
        shr     eax, 1
        mov     edx, 32
        mov     ecx, [PR + PP.subX]
        shr     edx, cl
        cmp     eax, edx
        jbe     .l_pw
        mov     eax, edx
.l_pw:
        mov     [PR + PP.ob_predW], eax         ; Min(w >> 1, 32 >> subX)
        lea     rdx, [Obmc_Masks]
        lea     rdx, [rdx + rax - 2]            ; get_obmc_mask(predW)
        mov     [PR + PP.ob_mask], rdx
        mov     eax, [PR + PP.ob_step]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [PR + PP.subY]
        shr     eax, cl
        cmp     eax, [PR + PP.h]
        jbe     .l_ph
        mov     eax, [PR + PP.h]
.l_ph:
        mov     [PR + PP.ob_predH], eax         ; Min(h, (step4 * MI_SIZE) >> subY)
        mov     eax, [r15 + AV1D.MiCol]
        shl     eax, 2
        mov     ecx, [PR + PP.subX]
        shr     eax, cl
        mov     [PR + PP.ob_predX], eax
        mov     eax, ebp
        shl     eax, 2
        mov     ecx, [PR + PP.subY]
        shr     eax, cl
        mov     [PR + PP.ob_predY], eax
        call    predict_overlap
        test    eax, eax
        jnz     .out
.l_next:
        add     ebp, [PR + PP.ob_step]
        jmp     .l_loop
.ok:
        xor     eax, eax
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_predict_inter (7.11.3.1) -> eax AV1_OK, AV1_ESTATE (reference slot
; empty) or AV1_EFORMAT (reference size outside the 7.11.3.3 limits).
;   edi = plane, esi = x, edx = y, ecx = w, r8d = h, r9d = candRow,
;   [rsp+8] = candCol
av1_predict_inter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [PR + PP.plane], edi
        mov     [PR + PP.x], esi
        mov     [PR + PP.y], edx
        mov     [PR + PP.w], ecx
        mov     [PR + PP.h], r8d
        mov     [PR + PP.candRow], r9d
        mov     eax, [rsp + 48]
        mov     [PR + PP.candCol], eax
        xor     ecx, ecx
        xor     edx, edx
        test    edi, edi
        jz      .sub
        mov     ecx, [r15 + AV1D.subsampling_x]
        mov     edx, [r15 + AV1D.subsampling_y]
.sub:
        mov     [PR + PP.subX], ecx
        mov     [PR + PP.subY], edx
        AV1_MI_ADDR rbx, ebx, r9d, eax
        mov     [PR + PP.candMI], rbx
        ; isCompound = RefFrames[candRow][candCol][1] > INTRA_FRAME
        movsx   eax, byte [rbx + MI.ref1]
        xor     ecx, ecx
        cmp     eax, INTRA_FRAME
        setg    cl
        mov     [PR + PP.isCompound], ecx
        ; rounding variables derivation process (7.11.3.2)
        mov     eax, 3                          ; InterRound0
        mov     edx, 11                         ; InterRound1
        test    ecx, ecx
        jz      .r1
        mov     edx, 7
.r1:
        cmp     dword [r15 + AV1D.BitDepth], 12
        jne     .r12
        add     eax, 2
        test    ecx, ecx
        jnz     .r12
        sub     edx, 2
.r12:
        mov     [PR + PP.InterRound0], eax
        mov     [PR + PP.InterRound1], edx
        neg     eax
        sub     eax, edx
        add     eax, 2 * FILTER_BITS
        mov     [PR + PP.InterPostRound], eax
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     eax, 1
        shl     eax, cl
        dec     eax
        mov     [PR + PP.pixMax], eax
        ; steps 2-3: local warp parameters (luma only; the RECON pass has
        ; the ENTROPY pass's LocalValid / LocalWarpParams)
        cmp     dword [PR + PP.plane], 0
        jne     .refs
        cmp     dword [r15 + AV1D.pass], AV1_PASS_RECON
        je      .refs
        cmp     dword [r15 + AV1D.motion_mode], LOCALWARP
        jne     .refs
        call    warp_estimation
        cmp     dword [r15 + AV1D.LocalValid], 0
        je      .refs
        lea     rdi, [r15 + AV1D.LocalWarpParams]
        call    setup_shear
        mov     [r15 + AV1D.LocalValid], eax
.refs:
        xor     r12d, r12d                      ; refList
.ref_loop:
        mov     [PR + PP.refList], r12d
        movsx   eax, byte [rbx + MI.ref0 + r12]
        mov     [PR + PP.refFrame], eax
        ; step 9: reference frame and its dimensions
        cmp     dword [r15 + AV1D.use_intrabc], 0
        jne     .intrabc
        mov     ecx, [r15 + AV1D.ref_frame_idx + rax * 4 - 4]
        mov     rdi, [r15 + AV1D.slot + rcx * 8]
        test    rdi, rdi
        jz      .estate
        mov     r13d, [rdi + FR.upscaled_width] ; RefUpscaledWidth[refIdx]
        mov     r14d, [rdi + FR.frame_height]   ; RefFrameHeight[refIdx]
        jmp     .have_ref
.intrabc:
        mov     rdi, [r15 + AV1D.cur]
        mov     r13d, [r15 + AV1D.UpscaledWidth]
        mov     r14d, [r15 + AV1D.FrameHeight]
.have_ref:
        mov     [PR + PP.refFr], rdi
        ; steps 6-7: globalValid, useWarp
        mov     dword [PR + PP.useWarp], 0
        mov     dword [PR + PP.globalValid], 0
        xor     ebp, ebp                        ; global motion condition
        mov     eax, [r15 + AV1D.YMode]
        cmp     eax, GLOBALMV
        je      .gm
        cmp     eax, GLOBAL_GLOBALMV
        jne     .use_warp
.gm:
        mov     eax, [PR + PP.refFrame]
        cmp     dword [r15 + AV1D.GmType + rax * 4], TRANSLATION
        jle     .use_warp
        imul    eax, 6 * 4
        lea     rdi, [r15 + AV1D.gm_params + rax]
        call    setup_shear
        mov     [PR + PP.globalValid], eax
        mov     ebp, 1
.use_warp:
        cmp     dword [PR + PP.w], 8
        jl      .warp_set
        cmp     dword [PR + PP.h], 8
        jl      .warp_set
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .warp_set
        cmp     dword [r15 + AV1D.motion_mode], LOCALWARP
        jne     .try_global
        cmp     dword [r15 + AV1D.LocalValid], 0
        je      .try_global
        mov     dword [PR + PP.useWarp], 1
        jmp     .warp_set
.try_global:
        test    ebp, ebp
        jz      .warp_set
        cmp     dword [PR + PP.globalValid], 0
        je      .warp_set
        ; is_scaled(refFrame)
        mov     eax, r13d
        shl     rax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV1D.FrameWidth]
        mov     edx, ecx
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     rcx
        cmp     rax, 1 shl REF_SCALE_SHIFT
        jne     .warp_set
        mov     eax, r14d
        shl     rax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV1D.FrameHeight]
        mov     edx, ecx
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     rcx
        cmp     rax, 1 shl REF_SCALE_SHIFT
        jne     .warp_set
        mov     dword [PR + PP.useWarp], 2
.warp_set:
        ; steps 8-10: motion vector scaling
        mov     edi, r13d
        mov     esi, r14d
        mov     edx, [PR + PP.x]
        mov     ecx, [PR + PP.y]
        mov     r8d, dword [rbx + MI.mv0 + r12 * 4]
        call    mv_scale
        test    eax, eax
        jnz     .out
        ; step 11: intrabc prediction is not cropped to the frame
        cmp     dword [r15 + AV1D.use_intrabc], 0
        je      .dims
        mov     r13d, [r15 + AV1D.MiCols]
        shl     r13d, MI_SIZE_LOG2
        mov     r14d, [r15 + AV1D.MiRows]
        shl     r14d, MI_SIZE_LOG2
.dims:
        mov     rdi, [PR + PP.refFr]
        mov     esi, r13d
        mov     edx, r14d
        call    setup_ref
        mov     eax, r12d
        imul    eax, PRED_STRIDE * 128 * 4
        lea     rax, [PR + PP.preds + rax]
        mov     [PR + PP.dst], rax
        cmp     dword [PR + PP.useWarp], 0
        je      .block
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        jne     .warp
        call    dry_full
        jmp     .next_ref
.warp:
        ; step 12: block warp per 8x8 section
        lea     rax, [r15 + AV1D.LocalWarpParams]
        cmp     dword [PR + PP.useWarp], 1
        je      .wp
        mov     eax, [PR + PP.refFrame]
        imul    eax, 6 * 4
        lea     rax, [r15 + AV1D.gm_params + rax]
.wp:
        mov     [PR + PP.warpParams], rax
        mov     rdi, rax
        call    setup_shear
        mov     dword [PR + PP.i8], 0
.w_row:
        mov     dword [PR + PP.j8], 0
.w_col:
        call    block_warp
        inc     dword [PR + PP.j8]
        mov     eax, [PR + PP.w]
        dec     eax
        shr     eax, 3
        cmp     [PR + PP.j8], eax
        jle     .w_col
        inc     dword [PR + PP.i8]
        mov     eax, [PR + PP.h]
        dec     eax
        shr     eax, 3
        cmp     [PR + PP.i8], eax
        jle     .w_row
        jmp     .next_ref
.block:
        ; step 13: block inter prediction
        mov     eax, [PR + PP.w]
        mov     [PR + PP.bw], eax
        mov     eax, [PR + PP.h]
        mov     [PR + PP.bh], eax
        movzx   eax, byte [rbx + MI.filt1]
        mov     [PR + PP.filtX], eax
        movzx   eax, byte [rbx + MI.filt0]
        mov     [PR + PP.filtY], eax
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        jne     .samples
        call    dry_rows
        jmp     .next_ref
.samples:
        ; a single unscaled prediction without interintra is Clip1(preds[0])
        ; (InterPostRound = 0): the put kernel writes CurrFrame directly
        mov     eax, [PR + PP.isCompound]
        or      eax, [r15 + AV1D.IsInterIntra]
        jnz     .prep
        mov     eax, [PR + PP.stepX]
        xor     eax, 1 shl SCALE_SUBPEL_BITS
        mov     ecx, [PR + PP.stepY]
        xor     ecx, 1 shl SCALE_SUBPEL_BITS
        or      eax, ecx
        jnz     .prep
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, [PR + PP.plane]
        call    plane_of
        mov     ecx, [PR + PP.y]
        imul    rcx, rdx
        add     rax, rcx
        mov     ecx, [PR + PP.x]
        lea     rsi, [rax + rcx * 2]            ; &CurrFrame[plane][y][x]
        call    block_inter_put
        jmp     .obmc
.prep:
        call    block_inter_pred
.next_ref:
        inc     r12d
        cmp     r12d, [PR + PP.isCompound]
        jbe     .ref_loop
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        je      .obmc                           ; no samples
        ; Mask preparation
        mov     eax, [r15 + AV1D.compound_type]
        cmp     eax, COMPOUND_WEDGE
        jne     .mask_intra
        cmp     dword [PR + PP.plane], 0
        jne     .masks_done
        call    wedge_mask
        jmp     .masks_done
.mask_intra:
        cmp     eax, COMPOUND_INTRA
        jne     .mask_diff
        call    intra_variant_mask
        jmp     .masks_done
.mask_diff:
        cmp     eax, COMPOUND_DIFFWTD
        jne     .masks_done
        cmp     dword [PR + PP.plane], 0
        jne     .masks_done
        call    diffwtd_mask
.masks_done:
        cmp     dword [r15 + AV1D.compound_type], COMPOUND_DISTANCE
        jne     .predict
        call    distance_weights
.predict:
        ; ebp = 0: Clip1(preds[0]), 1: COMPOUND_AVERAGE, 2: COMPOUND_DISTANCE
        xor     ebp, ebp
        mov     eax, [PR + PP.isCompound]
        or      eax, [r15 + AV1D.IsInterIntra]
        jz      .write
        mov     ebp, 1
        mov     eax, [r15 + AV1D.compound_type]
        cmp     eax, COMPOUND_AVERAGE
        je      .write
        mov     ebp, 2
        cmp     eax, COMPOUND_DISTANCE
        je      .write
        call    mask_blend
        jmp     .obmc
.write:
        mov     rdi, [r15 + AV1D.cur]
        mov     esi, [PR + PP.plane]
        call    plane_of
        mov     r14d, edx
        mov     ecx, [PR + PP.y]
        imul    rcx, r14
        add     rax, rcx
        mov     ecx, [PR + PP.x]
        lea     r13, [rax + rcx * 2]            ; &CurrFrame[plane][y][x]
        test    ebp, ebp
        jz      .write_clip
        ; average / distance weights through the compound write kernel
        lea     rdi, [PR + PP.mca]
        mov     [rdi + MCA.dst], r13
        lea     rax, [PR + PP.preds]
        mov     [rdi + MCA.p0], rax
        add     rax, PRED_STRIDE * 128 * 4
        mov     [rdi + MCA.p1], rax
        mov     [rdi + MCA.dst_stride], r14d
        mov     eax, [PR + PP.w]
        mov     [rdi + MCA.w], eax
        mov     eax, [PR + PP.h]
        mov     [rdi + MCA.h], eax
        mov     eax, [PR + PP.pixMax]
        mov     [rdi + MCA.pixMax], eax
        mov     eax, 1
        mov     ecx, 1
        mov     edx, [PR + PP.InterPostRound]
        inc     edx
        cmp     ebp, 1
        je      .mca_set
        mov     eax, [PR + PP.FwdWeight]
        mov     ecx, [PR + PP.BckWeight]
        add     edx, 3
.mca_set:
        mov     [rdi + MCA.w0], eax
        mov     [rdi + MCA.w1], ecx
        mov     [rdi + MCA.shift], edx
        call    qword [r15 + AV1D.kt + KT.mc_avg]
        jmp     .obmc
.write_clip:
        ; Clip1(preds[0]) (non-compound prediction from a scaled reference)
        lea     rsi, [PR + PP.preds]
        mov     r11d, [PR + PP.pixMax]
        xor     r8d, r8d
.o_row:
        xor     r9d, r9d
.o_col:
        mov     eax, [rsi + r9 * 4]
        CLIP3   eax, 0, r11d
        mov     [r13 + r9 * 2], ax
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .o_col
        add     rsi, PRED_STRIDE * 4
        add     r13, r14
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .o_row
.obmc:
        cmp     dword [r15 + AV1D.motion_mode], OBMC
        jne     .ok
        call    obmc
        jmp     .out
.ok:
        xor     eax, eax
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.estate:
        mov     eax, AV1_ESTATE
        jmp     .out

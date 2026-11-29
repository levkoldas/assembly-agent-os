/* av1_pred_test.c - independent reference check for lib/media/av1_pred.asm.
 *
 * The reference below is a direct C transcription of AV1 spec 7.11.3
 * (inter prediction: rounding variables, motion vector scaling, block inter
 * prediction, block warp, setup shear, resolve divisor, warp estimation,
 * overlapped motion compensation, overlap blending, wedge masks built with
 * initialise_wedge_mask_table(), difference weight mask, intra mode variant
 * mask, mask blend, distance weights), 7.11.4 (palette) and 7.11.5 (CFL),
 * plus the 7.11.2.1 / 7.11.2.8 record derivation of the intra driver (the
 * 7.11.2 kernels themselves are covered by av1_intra_test against their own
 * reference).  It shares no code with the assembly.  Spec variables are kept
 * as C globals and copied into the AV1D context through offsets generated
 * from lib/media/av1_dec.inc (tests/av1_pred_offsets.gen.h).
 *
 * Blocks are driven through a transcription of compute_prediction()
 * (5.11.33), so the luma -> chroma Mask reuse, the sub-8x8 chroma candidate
 * loop and interintra (predict_intra followed by predict_inter) run exactly
 * as in the decoder.  Every call compares the whole current frame (all three
 * planes), so writes outside the predicted block are also caught.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av1_pred_offsets.gen.h"

/* av1_kernels.asm: fills a context's kernel table (AV1_SIMD_* flags). */
extern void av1_select_kernels(void *kt, uint32_t simd);

/* ------------------------------------------------------------------ */
/* Spec constants.                                                    */
/* ------------------------------------------------------------------ */
enum { INTRA_FRAME = 0, LAST_FRAME = 1, NONE = -1 };
enum { DC_PRED = 0, V_PRED = 1, H_PRED = 2, D45_PRED = 3, SMOOTH_PRED = 9,
       SMOOTH_V_PRED = 10, SMOOTH_H_PRED = 11, PAETH_PRED = 12 };
enum { NEARESTMV = 14, NEARMV = 15, GLOBALMV = 16, NEWMV = 17,
       NEAREST_NEARESTMV = 18, GLOBAL_GLOBALMV = 24, NEW_NEWMV = 25 };
enum { II_DC_PRED, II_V_PRED, II_H_PRED, II_SMOOTH_PRED };
enum { COMPOUND_WEDGE, COMPOUND_DIFFWTD, COMPOUND_AVERAGE, COMPOUND_INTRA,
       COMPOUND_DISTANCE };
enum { SIMPLE, OBMC, LOCALWARP };
enum { IDENTITY, TRANSLATION, ROTZOOM, AFFINE };
enum { EIGHTTAP, EIGHTTAP_SMOOTH, EIGHTTAP_SHARP, BILINEAR };
enum { BLOCK_4X4, BLOCK_4X8, BLOCK_8X4, BLOCK_8X8, BLOCK_8X16, BLOCK_16X8,
       BLOCK_16X16, BLOCK_16X32, BLOCK_32X16, BLOCK_32X32, BLOCK_32X64,
       BLOCK_64X32, BLOCK_64X64, BLOCK_64X128, BLOCK_128X64, BLOCK_128X128,
       BLOCK_4X16, BLOCK_16X4, BLOCK_8X32, BLOCK_32X8, BLOCK_16X64,
       BLOCK_64X16, BLOCK_SIZES, BLOCK_INVALID = 22 };
enum { WEDGE_HORIZONTAL, WEDGE_VERTICAL, WEDGE_OBLIQUE27, WEDGE_OBLIQUE63,
       WEDGE_OBLIQUE117, WEDGE_OBLIQUE153 };
#define MI_SIZE 4
#define MAX_SB_SIZE 128
#define REF_SCALE_SHIFT 14
#define SUBPEL_BITS 4
#define SUBPEL_MASK 15
#define SCALE_SUBPEL_BITS 10
#define FILTER_BITS 7
#define WARPEDMODEL_PREC_BITS 16
#define WARPEDMODEL_TRANS_CLAMP (1 << 23)
#define WARPEDMODEL_NONDIAGAFFINE_CLAMP (1 << 13)
#define WARPEDPIXEL_PREC_SHIFTS (1 << 6)
#define WARPEDDIFF_PREC_BITS 10
#define WARP_PARAM_REDUCE_BITS 6
#define DIV_LUT_BITS 8
#define DIV_LUT_PREC_BITS 14
#define LS_MV_MAX 256
#define MASK_MASTER_SIZE 64
#define WEDGE_TYPES 16
#define MAX_FRAME_DISTANCE 31
#define AV1_OK 0
#define AV1_EINVAL 1
#define AV1_EFORMAT 3
#define AV1_ESTATE 6

/* Spec tables (section 9.3 / 7.11.3), transcribed from the spec text. */
static const int Mi_Width_Log2[BLOCK_SIZES] = {0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3,
                                               4, 4, 4, 5, 5, 0, 2, 1, 3, 2, 4};
static const int Mi_Height_Log2[BLOCK_SIZES] = {0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4,
                                                3, 4, 5, 4, 5, 2, 0, 3, 1, 4, 2};
static const int Num_4x4_Blocks_Wide[BLOCK_SIZES] = {
    1, 1, 2, 2, 2, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 1, 4, 2, 8, 4, 16};
static const int Num_4x4_Blocks_High[BLOCK_SIZES] = {
    1, 2, 1, 2, 4, 2, 4, 8, 4, 8, 16, 8, 16, 32, 16, 32, 4, 1, 8, 2, 16, 4};
static const int Wedge_Bits[BLOCK_SIZES] = {0, 0, 0, 4, 4, 4, 4, 4, 4, 4, 0,
                                            0, 0, 0, 0, 0, 0, 0, 4, 4, 0, 0};
static const int Tx_Width[19] = {4, 8, 16, 32, 64, 4, 8, 8, 16, 16,
                                 32, 32, 64, 4, 16, 8, 32, 16, 64};
static const int Tx_Height[19] = {4, 8, 16, 32, 64, 8, 4, 16, 8, 32,
                                  16, 64, 32, 16, 4, 32, 8, 64, 16};
static const int Tx_Width_Log2[19] = {2, 3, 4, 5, 6, 2, 3, 3, 4, 4,
                                      5, 5, 6, 2, 4, 3, 5, 4, 6};
static const int Tx_Height_Log2[19] = {2, 3, 4, 5, 6, 3, 2, 4, 3, 5,
                                       4, 6, 5, 4, 2, 5, 3, 6, 4};
static const int Subsampled_Size[BLOCK_SIZES][2][2] = {
    {{BLOCK_4X4, BLOCK_4X4}, {BLOCK_4X4, BLOCK_4X4}},
    {{BLOCK_4X8, BLOCK_4X4}, {BLOCK_INVALID, BLOCK_4X4}},
    {{BLOCK_8X4, BLOCK_INVALID}, {BLOCK_4X4, BLOCK_4X4}},
    {{BLOCK_8X8, BLOCK_8X4}, {BLOCK_4X8, BLOCK_4X4}},
    {{BLOCK_8X16, BLOCK_8X8}, {BLOCK_INVALID, BLOCK_4X8}},
    {{BLOCK_16X8, BLOCK_INVALID}, {BLOCK_8X8, BLOCK_8X4}},
    {{BLOCK_16X16, BLOCK_16X8}, {BLOCK_8X16, BLOCK_8X8}},
    {{BLOCK_16X32, BLOCK_16X16}, {BLOCK_INVALID, BLOCK_8X16}},
    {{BLOCK_32X16, BLOCK_INVALID}, {BLOCK_16X16, BLOCK_16X8}},
    {{BLOCK_32X32, BLOCK_32X16}, {BLOCK_16X32, BLOCK_16X16}},
    {{BLOCK_32X64, BLOCK_32X32}, {BLOCK_INVALID, BLOCK_16X32}},
    {{BLOCK_64X32, BLOCK_INVALID}, {BLOCK_32X32, BLOCK_32X16}},
    {{BLOCK_64X64, BLOCK_64X32}, {BLOCK_32X64, BLOCK_32X32}},
    {{BLOCK_64X128, BLOCK_64X64}, {BLOCK_INVALID, BLOCK_32X64}},
    {{BLOCK_128X64, BLOCK_INVALID}, {BLOCK_64X64, BLOCK_64X32}},
    {{BLOCK_128X128, BLOCK_128X64}, {BLOCK_64X128, BLOCK_64X64}},
    {{BLOCK_4X16, BLOCK_4X8}, {BLOCK_INVALID, BLOCK_4X8}},
    {{BLOCK_16X4, BLOCK_INVALID}, {BLOCK_8X4, BLOCK_8X4}},
    {{BLOCK_8X32, BLOCK_8X16}, {BLOCK_INVALID, BLOCK_4X16}},
    {{BLOCK_32X8, BLOCK_INVALID}, {BLOCK_16X8, BLOCK_16X4}},
    {{BLOCK_16X64, BLOCK_16X32}, {BLOCK_INVALID, BLOCK_8X32}},
    {{BLOCK_64X16, BLOCK_INVALID}, {BLOCK_32X16, BLOCK_32X8}},
};
static const int Quant_Dist_Weight[4][2] = {{2, 3}, {2, 5}, {2, 7},
                                            {1, MAX_FRAME_DISTANCE}};
static const int Quant_Dist_Lookup[4][2] = {{9, 7}, {11, 5}, {12, 4}, {13, 3}};
static const int Obmc_Mask_2[2] = {45, 64};
static const int Obmc_Mask_4[4] = {39, 50, 59, 64};
static const int Obmc_Mask_8[8] = {36, 42, 48, 53, 57, 61, 64, 64};
static const int Obmc_Mask_16[16] = {34, 37, 40, 43, 46, 49, 52, 54,
                                     56, 58, 60, 61, 64, 64, 64, 64};
static const int Obmc_Mask_32[32] = {33, 35, 36, 38, 40, 41, 43, 44,
                                     45, 47, 48, 50, 51, 52, 53, 55,
                                     56, 57, 58, 59, 60, 60, 61, 62,
                                     64, 64, 64, 64, 64, 64, 64, 64};
static const int16_t Subpel_Filters[6][16][8] = {{{0, 0, 0, 128, 0, 0, 0, 0}, {0, 2, -6, 126, 8, -2, 0, 0}, {0, 2, -10, 122, 18, -4, 0, 0}, {0, 2, -12, 116, 28, -8, 2, 0}, {0, 2, -14, 110, 38, -10, 2, 0}, {0, 2, -14, 102, 48, -12, 2, 0}, {0, 2, -16, 94, 58, -12, 2, 0}, {0, 2, -14, 84, 66, -12, 2, 0}, {0, 2, -14, 76, 76, -14, 2, 0}, {0, 2, -12, 66, 84, -14, 2, 0}, {0, 2, -12, 58, 94, -16, 2, 0}, {0, 2, -12, 48, 102, -14, 2, 0}, {0, 2, -10, 38, 110, -14, 2, 0}, {0, 2, -8, 28, 116, -12, 2, 0}, {0, 0, -4, 18, 122, -10, 2, 0}, {0, 0, -2, 8, 126, -6, 2, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 2, 28, 62, 34, 2, 0, 0}, {0, 0, 26, 62, 36, 4, 0, 0}, {0, 0, 22, 62, 40, 4, 0, 0}, {0, 0, 20, 60, 42, 6, 0, 0}, {0, 0, 18, 58, 44, 8, 0, 0}, {0, 0, 16, 56, 46, 10, 0, 0}, {0, -2, 16, 54, 48, 12, 0, 0}, {0, -2, 14, 52, 52, 14, -2, 0}, {0, 0, 12, 48, 54, 16, -2, 0}, {0, 0, 10, 46, 56, 16, 0, 0}, {0, 0, 8, 44, 58, 18, 0, 0}, {0, 0, 6, 42, 60, 20, 0, 0}, {0, 0, 4, 40, 62, 22, 0, 0}, {0, 0, 4, 36, 62, 26, 0, 0}, {0, 0, 2, 34, 62, 28, 2, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {-2, 2, -6, 126, 8, -2, 2, 0}, {-2, 6, -12, 124, 16, -6, 4, -2}, {-2, 8, -18, 120, 26, -10, 6, -2}, {-4, 10, -22, 116, 38, -14, 6, -2}, {-4, 10, -22, 108, 48, -18, 8, -2}, {-4, 10, -24, 100, 60, -20, 8, -2}, {-4, 10, -24, 90, 70, -22, 10, -2}, {-4, 12, -24, 80, 80, -24, 12, -4}, {-2, 10, -22, 70, 90, -24, 10, -4}, {-2, 8, -20, 60, 100, -24, 10, -4}, {-2, 8, -18, 48, 108, -22, 10, -4}, {-2, 6, -14, 38, 116, -22, 10, -4}, {-2, 6, -10, 26, 120, -18, 8, -2}, {-2, 4, -6, 16, 124, -12, 6, -2}, {0, 2, -2, 8, 126, -6, 2, -2}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, 0, 120, 8, 0, 0, 0}, {0, 0, 0, 112, 16, 0, 0, 0}, {0, 0, 0, 104, 24, 0, 0, 0}, {0, 0, 0, 96, 32, 0, 0, 0}, {0, 0, 0, 88, 40, 0, 0, 0}, {0, 0, 0, 80, 48, 0, 0, 0}, {0, 0, 0, 72, 56, 0, 0, 0}, {0, 0, 0, 64, 64, 0, 0, 0}, {0, 0, 0, 56, 72, 0, 0, 0}, {0, 0, 0, 48, 80, 0, 0, 0}, {0, 0, 0, 40, 88, 0, 0, 0}, {0, 0, 0, 32, 96, 0, 0, 0}, {0, 0, 0, 24, 104, 0, 0, 0}, {0, 0, 0, 16, 112, 0, 0, 0}, {0, 0, 0, 8, 120, 0, 0, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, -4, 126, 8, -2, 0, 0}, {0, 0, -8, 122, 18, -4, 0, 0}, {0, 0, -10, 116, 28, -6, 0, 0}, {0, 0, -12, 110, 38, -8, 0, 0}, {0, 0, -12, 102, 48, -10, 0, 0}, {0, 0, -14, 94, 58, -10, 0, 0}, {0, 0, -12, 84, 66, -10, 0, 0}, {0, 0, -12, 76, 76, -12, 0, 0}, {0, 0, -10, 66, 84, -12, 0, 0}, {0, 0, -10, 58, 94, -14, 0, 0}, {0, 0, -10, 48, 102, -12, 0, 0}, {0, 0, -8, 38, 110, -12, 0, 0}, {0, 0, -6, 28, 116, -10, 0, 0}, {0, 0, -4, 18, 122, -8, 0, 0}, {0, 0, -2, 8, 126, -4, 0, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, 30, 62, 34, 2, 0, 0}, {0, 0, 26, 62, 36, 4, 0, 0}, {0, 0, 22, 62, 40, 4, 0, 0}, {0, 0, 20, 60, 42, 6, 0, 0}, {0, 0, 18, 58, 44, 8, 0, 0}, {0, 0, 16, 56, 46, 10, 0, 0}, {0, 0, 14, 54, 48, 12, 0, 0}, {0, 0, 12, 52, 52, 12, 0, 0}, {0, 0, 12, 48, 54, 14, 0, 0}, {0, 0, 10, 46, 56, 16, 0, 0}, {0, 0, 8, 44, 58, 18, 0, 0}, {0, 0, 6, 42, 60, 20, 0, 0}, {0, 0, 4, 40, 62, 22, 0, 0}, {0, 0, 4, 36, 62, 26, 0, 0}, {0, 0, 2, 34, 62, 30, 0, 0}}};
static const int8_t Warped_Filters[193][8] = {{0, 0, 127, 1, 0, 0, 0, 0}, {0, -1, 127, 2, 0, 0, 0, 0}, {1, -3, 127, 4, -1, 0, 0, 0}, {1, -4, 126, 6, -2, 1, 0, 0}, {1, -5, 126, 8, -3, 1, 0, 0}, {1, -6, 125, 11, -4, 1, 0, 0}, {1, -7, 124, 13, -4, 1, 0, 0}, {2, -8, 123, 15, -5, 1, 0, 0}, {2, -9, 122, 18, -6, 1, 0, 0}, {2, -10, 121, 20, -6, 1, 0, 0}, {2, -11, 120, 22, -7, 2, 0, 0}, {2, -12, 119, 25, -8, 2, 0, 0}, {3, -13, 117, 27, -8, 2, 0, 0}, {3, -13, 116, 29, -9, 2, 0, 0}, {3, -14, 114, 32, -10, 3, 0, 0}, {3, -15, 113, 35, -10, 2, 0, 0}, {3, -15, 111, 37, -11, 3, 0, 0}, {3, -16, 109, 40, -11, 3, 0, 0}, {3, -16, 108, 42, -12, 3, 0, 0}, {4, -17, 106, 45, -13, 3, 0, 0}, {4, -17, 104, 47, -13, 3, 0, 0}, {4, -17, 102, 50, -14, 3, 0, 0}, {4, -17, 100, 52, -14, 3, 0, 0}, {4, -18, 98, 55, -15, 4, 0, 0}, {4, -18, 96, 58, -15, 3, 0, 0}, {4, -18, 94, 60, -16, 4, 0, 0}, {4, -18, 91, 63, -16, 4, 0, 0}, {4, -18, 89, 65, -16, 4, 0, 0}, {4, -18, 87, 68, -17, 4, 0, 0}, {4, -18, 85, 70, -17, 4, 0, 0}, {4, -18, 82, 73, -17, 4, 0, 0}, {4, -18, 80, 75, -17, 4, 0, 0}, {4, -18, 78, 78, -18, 4, 0, 0}, {4, -17, 75, 80, -18, 4, 0, 0}, {4, -17, 73, 82, -18, 4, 0, 0}, {4, -17, 70, 85, -18, 4, 0, 0}, {4, -17, 68, 87, -18, 4, 0, 0}, {4, -16, 65, 89, -18, 4, 0, 0}, {4, -16, 63, 91, -18, 4, 0, 0}, {4, -16, 60, 94, -18, 4, 0, 0}, {3, -15, 58, 96, -18, 4, 0, 0}, {4, -15, 55, 98, -18, 4, 0, 0}, {3, -14, 52, 100, -17, 4, 0, 0}, {3, -14, 50, 102, -17, 4, 0, 0}, {3, -13, 47, 104, -17, 4, 0, 0}, {3, -13, 45, 106, -17, 4, 0, 0}, {3, -12, 42, 108, -16, 3, 0, 0}, {3, -11, 40, 109, -16, 3, 0, 0}, {3, -11, 37, 111, -15, 3, 0, 0}, {2, -10, 35, 113, -15, 3, 0, 0}, {3, -10, 32, 114, -14, 3, 0, 0}, {2, -9, 29, 116, -13, 3, 0, 0}, {2, -8, 27, 117, -13, 3, 0, 0}, {2, -8, 25, 119, -12, 2, 0, 0}, {2, -7, 22, 120, -11, 2, 0, 0}, {1, -6, 20, 121, -10, 2, 0, 0}, {1, -6, 18, 122, -9, 2, 0, 0}, {1, -5, 15, 123, -8, 2, 0, 0}, {1, -4, 13, 124, -7, 1, 0, 0}, {1, -4, 11, 125, -6, 1, 0, 0}, {1, -3, 8, 126, -5, 1, 0, 0}, {1, -2, 6, 126, -4, 1, 0, 0}, {0, -1, 4, 127, -3, 1, 0, 0}, {0, 0, 2, 127, -1, 0, 0, 0}, {0, 0, 0, 127, 1, 0, 0, 0}, {0, 0, -1, 127, 2, 0, 0, 0}, {0, 1, -3, 127, 4, -2, 1, 0}, {0, 1, -5, 127, 6, -2, 1, 0}, {0, 2, -6, 126, 8, -3, 1, 0}, {-1, 2, -7, 126, 11, -4, 2, -1}, {-1, 3, -8, 125, 13, -5, 2, -1}, {-1, 3, -10, 124, 16, -6, 3, -1}, {-1, 4, -11, 123, 18, -7, 3, -1}, {-1, 4, -12, 122, 20, -7, 3, -1}, {-1, 4, -13, 121, 23, -8, 3, -1}, {-2, 5, -14, 120, 25, -9, 4, -1}, {-1, 5, -15, 119, 27, -10, 4, -1}, {-1, 5, -16, 118, 30, -11, 4, -1}, {-2, 6, -17, 116, 33, -12, 5, -1}, {-2, 6, -17, 114, 35, -12, 5, -1}, {-2, 6, -18, 113, 38, -13, 5, -1}, {-2, 7, -19, 111, 41, -14, 6, -2}, {-2, 7, -19, 110, 43, -15, 6, -2}, {-2, 7, -20, 108, 46, -15, 6, -2}, {-2, 7, -20, 106, 49, -16, 6, -2}, {-2, 7, -21, 104, 51, -16, 7, -2}, {-2, 7, -21, 102, 54, -17, 7, -2}, {-2, 8, -21, 100, 56, -18, 7, -2}, {-2, 8, -22, 98, 59, -18, 7, -2}, {-2, 8, -22, 96, 62, -19, 7, -2}, {-2, 8, -22, 94, 64, -19, 7, -2}, {-2, 8, -22, 91, 67, -20, 8, -2}, {-2, 8, -22, 89, 69, -20, 8, -2}, {-2, 8, -22, 87, 72, -21, 8, -2}, {-2, 8, -21, 84, 74, -21, 8, -2}, {-2, 8, -22, 82, 77, -21, 8, -2}, {-2, 8, -21, 79, 79, -21, 8, -2}, {-2, 8, -21, 77, 82, -22, 8, -2}, {-2, 8, -21, 74, 84, -21, 8, -2}, {-2, 8, -21, 72, 87, -22, 8, -2}, {-2, 8, -20, 69, 89, -22, 8, -2}, {-2, 8, -20, 67, 91, -22, 8, -2}, {-2, 7, -19, 64, 94, -22, 8, -2}, {-2, 7, -19, 62, 96, -22, 8, -2}, {-2, 7, -18, 59, 98, -22, 8, -2}, {-2, 7, -18, 56, 100, -21, 8, -2}, {-2, 7, -17, 54, 102, -21, 7, -2}, {-2, 7, -16, 51, 104, -21, 7, -2}, {-2, 6, -16, 49, 106, -20, 7, -2}, {-2, 6, -15, 46, 108, -20, 7, -2}, {-2, 6, -15, 43, 110, -19, 7, -2}, {-2, 6, -14, 41, 111, -19, 7, -2}, {-1, 5, -13, 38, 113, -18, 6, -2}, {-1, 5, -12, 35, 114, -17, 6, -2}, {-1, 5, -12, 33, 116, -17, 6, -2}, {-1, 4, -11, 30, 118, -16, 5, -1}, {-1, 4, -10, 27, 119, -15, 5, -1}, {-1, 4, -9, 25, 120, -14, 5, -2}, {-1, 3, -8, 23, 121, -13, 4, -1}, {-1, 3, -7, 20, 122, -12, 4, -1}, {-1, 3, -7, 18, 123, -11, 4, -1}, {-1, 3, -6, 16, 124, -10, 3, -1}, {-1, 2, -5, 13, 125, -8, 3, -1}, {-1, 2, -4, 11, 126, -7, 2, -1}, {0, 1, -3, 8, 126, -6, 2, 0}, {0, 1, -2, 6, 127, -5, 1, 0}, {0, 1, -2, 4, 127, -3, 1, 0}, {0, 0, 0, 2, 127, -1, 0, 0}, {0, 0, 0, 1, 127, 0, 0, 0}, {0, 0, 0, -1, 127, 2, 0, 0}, {0, 0, 1, -3, 127, 4, -1, 0}, {0, 0, 1, -4, 126, 6, -2, 1}, {0, 0, 1, -5, 126, 8, -3, 1}, {0, 0, 1, -6, 125, 11, -4, 1}, {0, 0, 1, -7, 124, 13, -4, 1}, {0, 0, 2, -8, 123, 15, -5, 1}, {0, 0, 2, -9, 122, 18, -6, 1}, {0, 0, 2, -10, 121, 20, -6, 1}, {0, 0, 2, -11, 120, 22, -7, 2}, {0, 0, 2, -12, 119, 25, -8, 2}, {0, 0, 3, -13, 117, 27, -8, 2}, {0, 0, 3, -13, 116, 29, -9, 2}, {0, 0, 3, -14, 114, 32, -10, 3}, {0, 0, 3, -15, 113, 35, -10, 2}, {0, 0, 3, -15, 111, 37, -11, 3}, {0, 0, 3, -16, 109, 40, -11, 3}, {0, 0, 3, -16, 108, 42, -12, 3}, {0, 0, 4, -17, 106, 45, -13, 3}, {0, 0, 4, -17, 104, 47, -13, 3}, {0, 0, 4, -17, 102, 50, -14, 3}, {0, 0, 4, -17, 100, 52, -14, 3}, {0, 0, 4, -18, 98, 55, -15, 4}, {0, 0, 4, -18, 96, 58, -15, 3}, {0, 0, 4, -18, 94, 60, -16, 4}, {0, 0, 4, -18, 91, 63, -16, 4}, {0, 0, 4, -18, 89, 65, -16, 4}, {0, 0, 4, -18, 87, 68, -17, 4}, {0, 0, 4, -18, 85, 70, -17, 4}, {0, 0, 4, -18, 82, 73, -17, 4}, {0, 0, 4, -18, 80, 75, -17, 4}, {0, 0, 4, -18, 78, 78, -18, 4}, {0, 0, 4, -17, 75, 80, -18, 4}, {0, 0, 4, -17, 73, 82, -18, 4}, {0, 0, 4, -17, 70, 85, -18, 4}, {0, 0, 4, -17, 68, 87, -18, 4}, {0, 0, 4, -16, 65, 89, -18, 4}, {0, 0, 4, -16, 63, 91, -18, 4}, {0, 0, 4, -16, 60, 94, -18, 4}, {0, 0, 3, -15, 58, 96, -18, 4}, {0, 0, 4, -15, 55, 98, -18, 4}, {0, 0, 3, -14, 52, 100, -17, 4}, {0, 0, 3, -14, 50, 102, -17, 4}, {0, 0, 3, -13, 47, 104, -17, 4}, {0, 0, 3, -13, 45, 106, -17, 4}, {0, 0, 3, -12, 42, 108, -16, 3}, {0, 0, 3, -11, 40, 109, -16, 3}, {0, 0, 3, -11, 37, 111, -15, 3}, {0, 0, 2, -10, 35, 113, -15, 3}, {0, 0, 3, -10, 32, 114, -14, 3}, {0, 0, 2, -9, 29, 116, -13, 3}, {0, 0, 2, -8, 27, 117, -13, 3}, {0, 0, 2, -8, 25, 119, -12, 2}, {0, 0, 2, -7, 22, 120, -11, 2}, {0, 0, 1, -6, 20, 121, -10, 2}, {0, 0, 1, -6, 18, 122, -9, 2}, {0, 0, 1, -5, 15, 123, -8, 2}, {0, 0, 1, -4, 13, 124, -7, 1}, {0, 0, 1, -4, 11, 125, -6, 1}, {0, 0, 1, -3, 8, 126, -5, 1}, {0, 0, 1, -2, 6, 126, -4, 1}, {0, 0, 0, -1, 4, 127, -3, 1}, {0, 0, 0, 0, 2, 127, -1, 0}, {0, 0, 0, 0, 2, 127, -1, 0}};
static const int Div_Lut[257] = {16384, 16320, 16257, 16194, 16132, 16070, 16009, 15948, 15888, 15828, 15768, 15709, 15650, 15592, 15534, 15477, 15420, 15364, 15308, 15252, 15197, 15142, 15087, 15033, 14980, 14926, 14873, 14821, 14769, 14717, 14665, 14614, 14564, 14513, 14463, 14413, 14364, 14315, 14266, 14218, 14170, 14122, 14075, 14028, 13981, 13935, 13888, 13843, 13797, 13752, 13707, 13662, 13618, 13574, 13530, 13487, 13443, 13400, 13358, 13315, 13273, 13231, 13190, 13148, 13107, 13066, 13026, 12985, 12945, 12906, 12866, 12827, 12788, 12749, 12710, 12672, 12633, 12596, 12558, 12520, 12483, 12446, 12409, 12373, 12336, 12300, 12264, 12228, 12193, 12157, 12122, 12087, 12053, 12018, 11984, 11950, 11916, 11882, 11848, 11815, 11782, 11749, 11716, 11683, 11651, 11619, 11586, 11555, 11523, 11491, 11460, 11429, 11398, 11367, 11336, 11305, 11275, 11245, 11215, 11185, 11155, 11125, 11096, 11067, 11038, 11009, 10980, 10951, 10923, 10894, 10866, 10838, 10810, 10782, 10755, 10727, 10700, 10673, 10645, 10618, 10592, 10565, 10538, 10512, 10486, 10460, 10434, 10408, 10382, 10356, 10331, 10305, 10280, 10255, 10230, 10205, 10180, 10156, 10131, 10107, 10082, 10058, 10034, 10010, 9986, 9963, 9939, 9916, 9892, 9869, 9846, 9823, 9800, 9777, 9754, 9732, 9709, 9687, 9664, 9642, 9620, 9598, 9576, 9554, 9533, 9511, 9489, 9468, 9447, 9425, 9404, 9383, 9362, 9341, 9321, 9300, 9279, 9259, 9239, 9218, 9198, 9178, 9158, 9138, 9118, 9098, 9079, 9059, 9039, 9020, 9001, 8981, 8962, 8943, 8924, 8905, 8886, 8867, 8849, 8830, 8812, 8793, 8775, 8756, 8738, 8720, 8702, 8684, 8666, 8648, 8630, 8613, 8595, 8577, 8560, 8542, 8525, 8508, 8490, 8473, 8456, 8439, 8422, 8405, 8389, 8372, 8355, 8339, 8322, 8306, 8289, 8273, 8257, 8240, 8224, 8208, 8192};
static const int Wedge_Master_Oblique_Odd[64] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 6, 18, 37, 53, 60, 63, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64};
static const int Wedge_Master_Oblique_Even[64] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 4, 11, 27, 46, 58, 62, 63, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64};
static const int Wedge_Master_Vertical[64] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 7, 21, 43, 57, 62, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64};
static const int Wedge_Codebook[3][16][3] = {{{2, 4, 4}, {3, 4, 4}, {4, 4, 4}, {5, 4, 4}, {0, 4, 2}, {0, 4, 4}, {0, 4, 6}, {1, 4, 4}, {2, 4, 2}, {2, 4, 6}, {5, 4, 2}, {5, 4, 6}, {3, 2, 4}, {3, 6, 4}, {4, 2, 4}, {4, 6, 4}}, {{2, 4, 4}, {3, 4, 4}, {4, 4, 4}, {5, 4, 4}, {1, 2, 4}, {1, 4, 4}, {1, 6, 4}, {0, 4, 4}, {2, 4, 2}, {2, 4, 6}, {5, 4, 2}, {5, 4, 6}, {3, 2, 4}, {3, 6, 4}, {4, 2, 4}, {4, 6, 4}}, {{2, 4, 4}, {3, 4, 4}, {4, 4, 4}, {5, 4, 4}, {0, 4, 2}, {0, 4, 6}, {1, 2, 4}, {1, 6, 4}, {2, 4, 2}, {2, 4, 6}, {5, 4, 2}, {5, 4, 6}, {3, 2, 4}, {3, 6, 4}, {4, 2, 4}, {4, 6, 4}}};
static const int Ii_Weights_1d[128] = {60, 58, 56, 54, 52, 50, 48, 47, 45, 44, 42, 41, 39, 38, 37, 35, 34, 33, 32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 22, 21, 20, 19, 19, 18, 18, 17, 16, 16, 15, 15, 14, 14, 13, 13, 12, 12, 12, 11, 11, 10, 10, 10, 9, 9, 9, 8, 8, 8, 8, 7, 7, 7, 7, 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 4, 4, 4, 4, 4, 4, 4, 4, 3, 3, 3, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1};

/* ------------------------------------------------------------------ */
/* Harness: spec state, frames, AV1D context.                         */
/* ------------------------------------------------------------------ */
static int failures;
#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            printf("FAIL: ");                                                  \
            printf(__VA_ARGS__);                                               \
            printf("\n");                                                      \
            failures++;                                                        \
            if (failures > 40)                                                 \
                exit(1);                                                       \
        }                                                                      \
    } while (0)

static unsigned long long rng_state = 0x2545f4914f6cdd1dULL;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 32);
}
static int rr(int lo, int hi) /* inclusive */
{
    return lo + (int)(rnd() % (uint32_t)(hi - lo + 1));
}

#define GRID_ROWS 96
#define GRID_COLS 96 /* mi_stride */
#define CUR_STRIDE 448 /* luma samples; chroma uses CUR_STRIDE / 2 */
#define CUR_ROWS 448

/* Frame: three u16 planes with their sample strides and the dimensions
 * the reference frame update process saves (RefUpscaledWidth, ...). */
typedef struct {
    uint16_t *pl[3];
    int stride[3];
    int rows[3];
    int UpscaledWidth, FrameWidth, FrameHeight;
} Frame;

/* spec variables */
static int BitDepth, subsampling_x, subsampling_y, enable_intra_edge_filter;
static int enable_order_hint, OrderHintBits;
static int MiCols, MiRows, FrameWidth, FrameHeight, UpscaledWidth;
static int ref_frame_idx[7], OrderHints[8], OrderHint, force_integer_mv;
static int GmType[8], gm_params[8][6];
static int MiRow, MiCol, MiSize, AvailU, AvailL, AvailUChroma, AvailLChroma;
static int HasChroma, is_inter, RefFrame[2];
static int use_intrabc, YMode, AngleDeltaY, AngleDeltaUV, use_filter_intra;
static int filter_intra_mode, CflAlphaU, CflAlphaV;
static int palette_colors_y[8], palette_colors_u[8], palette_colors_v[8];
static uint8_t ColorMapY[64][64], ColorMapUV[64][64];
static int Mv[2][2], motion_mode, interintra, interintra_mode;
static int wedge_interintra, wedge_index, wedge_sign, mask_type, compound_type;
static int IsInterIntra, MaxLumaW, MaxLumaH, NumSamples, CandList[8][4];
static int LocalValid, LocalWarpParams[6];
/* per-MI arrays */
static int MiSizes[GRID_ROWS][GRID_COLS], YModes[GRID_ROWS][GRID_COLS];
static int UVModes[GRID_ROWS][GRID_COLS], RefFrames[GRID_ROWS][GRID_COLS][2];
static int Mvs[GRID_ROWS][GRID_COLS][2][2];
static int InterpFilters[GRID_ROWS][GRID_COLS][2];

static Frame FrameStore[8];
static int slot_present[8];
static Frame cur_asm, cur_ref; /* CurrFrame seen by the assembly / reference */
static uint8_t *ctx;
static uint8_t fr_rec[9][FR_SIZE] __attribute__((aligned(64)));
static uint8_t mi_rec[GRID_ROWS * GRID_COLS * MI_SIZE_BYTES];

static void frame_alloc(Frame *f, int w, int h)
{
    int p;
    for (p = 0; p < 3; p++) {
        int pw = p ? (w + 1) >> 1 : w, ph = p ? (h + 1) >> 1 : h;
        f->stride[p] = pw;
        f->rows[p] = ph;
        f->pl[p] = calloc((size_t)pw * ph, 2);
        if (!f->pl[p]) {
            printf("out of memory\n");
            exit(1);
        }
    }
}

static void frame_fill(Frame *f)
{
    int p, i, n, hi = (1 << BitDepth) - 1;
    for (p = 0; p < 3; p++) {
        n = f->stride[p] * f->rows[p];
        for (i = 0; i < n; i++)
            f->pl[p][i] = (uint16_t)(rnd() & hi);
    }
}

static void frame_copy(Frame *d, const Frame *s)
{
    int p;
    for (p = 0; p < 3; p++)
        memcpy(d->pl[p], s->pl[p], (size_t)s->stride[p] * s->rows[p] * 2);
}

#define W32(off, v) (*(int32_t *)(ctx + (off)) = (int32_t)(v))
#define R32(off) (*(int32_t *)(ctx + (off)))

static void put_fr(uint8_t *rec, const Frame *f)
{
    memset(rec, 0, FR_SIZE);
    *(uint64_t *)(rec + FR_y) = (uint64_t)(uintptr_t)f->pl[0];
    *(uint64_t *)(rec + FR_u) = (uint64_t)(uintptr_t)f->pl[1];
    *(uint64_t *)(rec + FR_v) = (uint64_t)(uintptr_t)f->pl[2];
    *(uint32_t *)(rec + FR_stride_y) = (uint32_t)f->stride[0] * 2;
    *(uint32_t *)(rec + FR_stride_uv) = (uint32_t)f->stride[1] * 2;
    *(uint32_t *)(rec + FR_upscaled_width) = (uint32_t)f->UpscaledWidth;
    *(uint32_t *)(rec + FR_frame_width) = (uint32_t)f->FrameWidth;
    *(uint32_t *)(rec + FR_frame_height) = (uint32_t)f->FrameHeight;
}

/* Copy every spec variable into the AV1D context (offsets generated). */
static void sync_ctx(void)
{
    int i, j, r, c;

    cur_asm.UpscaledWidth = UpscaledWidth;
    cur_asm.FrameWidth = FrameWidth;
    cur_asm.FrameHeight = FrameHeight;
    put_fr(fr_rec[8], &cur_asm);
    *(uint64_t *)(ctx + AV1D_cur) = (uint64_t)(uintptr_t)fr_rec[8];
    for (i = 0; i < 8; i++) {
        put_fr(fr_rec[i], &FrameStore[i]);
        *(uint64_t *)(ctx + AV1D_slot + 8 * i) =
            slot_present[i] ? (uint64_t)(uintptr_t)fr_rec[i] : 0;
    }
    *(uint64_t *)(ctx + AV1D_mi) = (uint64_t)(uintptr_t)mi_rec;
    W32(AV1D_mi_stride, GRID_COLS);
    W32(AV1D_BitDepth, BitDepth);
    W32(AV1D_subsampling_x, subsampling_x);
    W32(AV1D_subsampling_y, subsampling_y);
    W32(AV1D_enable_intra_edge_filter, enable_intra_edge_filter);
    W32(AV1D_enable_order_hint, enable_order_hint);
    W32(AV1D_OrderHintBits, OrderHintBits);
    W32(AV1D_MiCols, MiCols);
    W32(AV1D_MiRows, MiRows);
    W32(AV1D_FrameWidth, FrameWidth);
    W32(AV1D_FrameHeight, FrameHeight);
    W32(AV1D_UpscaledWidth, UpscaledWidth);
    for (i = 0; i < 7; i++)
        W32(AV1D_ref_frame_idx + 4 * i, ref_frame_idx[i]);
    for (i = 0; i < 8; i++) {
        W32(AV1D_OrderHints + 4 * i, OrderHints[i]);
        W32(AV1D_GmType + 4 * i, GmType[i]);
        for (j = 0; j < 6; j++)
            W32(AV1D_gm_params + 4 * (i * 6 + j), gm_params[i][j]);
    }
    W32(AV1D_OrderHint, OrderHint);
    W32(AV1D_force_integer_mv, force_integer_mv);
    W32(AV1D_MiRow, MiRow);
    W32(AV1D_MiCol, MiCol);
    W32(AV1D_MiSize, MiSize);
    W32(AV1D_AvailU, AvailU);
    W32(AV1D_AvailL, AvailL);
    W32(AV1D_AvailUChroma, AvailUChroma);
    W32(AV1D_AvailLChroma, AvailLChroma);
    W32(AV1D_use_intrabc, use_intrabc);
    W32(AV1D_YMode, YMode);
    W32(AV1D_AngleDeltaY, AngleDeltaY);
    W32(AV1D_AngleDeltaUV, AngleDeltaUV);
    W32(AV1D_use_filter_intra, use_filter_intra);
    W32(AV1D_filter_intra_mode, filter_intra_mode);
    W32(AV1D_CflAlphaU, CflAlphaU);
    W32(AV1D_CflAlphaV, CflAlphaV);
    for (i = 0; i < 8; i++) {
        *(uint16_t *)(ctx + AV1D_palette_colors_y + 2 * i) = (uint16_t)palette_colors_y[i];
        *(uint16_t *)(ctx + AV1D_palette_colors_u + 2 * i) = (uint16_t)palette_colors_u[i];
        *(uint16_t *)(ctx + AV1D_palette_colors_v + 2 * i) = (uint16_t)palette_colors_v[i];
    }
    memcpy(ctx + AV1D_ColorMapY, ColorMapY, sizeof(ColorMapY));
    memcpy(ctx + AV1D_ColorMapUV, ColorMapUV, sizeof(ColorMapUV));
    for (i = 0; i < 2; i++) {
        *(int16_t *)(ctx + AV1D_Mv + 4 * i) = (int16_t)Mv[i][0];
        *(int16_t *)(ctx + AV1D_Mv + 4 * i + 2) = (int16_t)Mv[i][1];
    }
    W32(AV1D_motion_mode, motion_mode);
    W32(AV1D_interintra, interintra);
    W32(AV1D_interintra_mode, interintra_mode);
    W32(AV1D_wedge_interintra, wedge_interintra);
    W32(AV1D_wedge_index, wedge_index);
    W32(AV1D_wedge_sign, wedge_sign);
    W32(AV1D_mask_type, mask_type);
    W32(AV1D_compound_type, compound_type);
    W32(AV1D_IsInterIntra, IsInterIntra);
    W32(AV1D_MaxLumaW, MaxLumaW);
    W32(AV1D_MaxLumaH, MaxLumaH);
    W32(AV1D_NumSamples, NumSamples);
    for (i = 0; i < 8; i++)
        for (j = 0; j < 4; j++)
            W32(AV1D_CandList + 4 * (i * 4 + j), CandList[i][j]);
    W32(AV1D_LocalValid, LocalValid);
    for (i = 0; i < 6; i++)
        W32(AV1D_LocalWarpParams + 4 * i, LocalWarpParams[i]);
    for (r = 0; r < GRID_ROWS; r++) {
        for (c = 0; c < GRID_COLS; c++) {
            uint8_t *m = mi_rec + (size_t)(r * GRID_COLS + c) * MI_SIZE_BYTES;
            memset(m, 0xA5, MI_SIZE_BYTES);
            m[MI_size] = (uint8_t)MiSizes[r][c];
            m[MI_y_mode] = (uint8_t)YModes[r][c];
            m[MI_uv_mode] = (uint8_t)UVModes[r][c];
            m[MI_ref0] = (uint8_t)(int8_t)RefFrames[r][c][0];
            m[MI_ref1] = (uint8_t)(int8_t)RefFrames[r][c][1];
            m[MI_filt0] = (uint8_t)InterpFilters[r][c][0];
            m[MI_filt1] = (uint8_t)InterpFilters[r][c][1];
            *(int16_t *)(m + MI_mv0) = (int16_t)Mvs[r][c][0][0];
            *(int16_t *)(m + MI_mv0 + 2) = (int16_t)Mvs[r][c][0][1];
            *(int16_t *)(m + MI_mv1) = (int16_t)Mvs[r][c][1][0];
            *(int16_t *)(m + MI_mv1 + 2) = (int16_t)Mvs[r][c][1][1];
        }
    }
}

/* get_relative_dist (5.9.3); the assembly calls it as av1_get_relative_dist
 * (owner codec_video.asm in the decoder). */
static int get_relative_dist(int a, int b)
{
    int diff, m;
    if (!enable_order_hint)
        return 0;
    diff = a - b;
    m = 1 << (OrderHintBits - 1);
    diff = (diff & (m - 1)) - (diff & m);
    return diff;
}
int av1_get_relative_dist(int a, int b);
int av1_get_relative_dist(int a, int b) { return get_relative_dist(a, b); }

/* Decoder-internal routines take r15 = AV1D context; pred_call sets it,
 * passes six register and four stack arguments and returns eax. */
long pred_call(void *context, void *fn, const long *args);
__asm__(".text\n"
        ".globl pred_call\n"
        "pred_call:\n"
        "    push %rbp\n"
        "    mov %rsp, %rbp\n"
        "    push %r15\n"
        "    push %rbx\n"
        "    mov %rdi, %r15\n"
        "    mov %rsi, %r11\n"
        "    mov %rdx, %rbx\n"
        "    sub $32, %rsp\n"
        "    mov 48(%rbx), %rax\n"
        "    mov %rax, 0(%rsp)\n"
        "    mov 56(%rbx), %rax\n"
        "    mov %rax, 8(%rsp)\n"
        "    mov 64(%rbx), %rax\n"
        "    mov %rax, 16(%rsp)\n"
        "    mov 72(%rbx), %rax\n"
        "    mov %rax, 24(%rsp)\n"
        "    mov 0(%rbx), %rdi\n"
        "    mov 8(%rbx), %rsi\n"
        "    mov 16(%rbx), %rdx\n"
        "    mov 24(%rbx), %rcx\n"
        "    mov 32(%rbx), %r8\n"
        "    mov 40(%rbx), %r9\n"
        "    call *%r11\n"
        "    lea -16(%rbp), %rsp\n"
        "    pop %rbx\n"
        "    pop %r15\n"
        "    pop %rbp\n"
        "    ret\n");

extern char av1_predict_intra[], av1_predict_inter[], av1_predict_palette[],
    av1_predict_cfl[], av1_cfl_luma_ac[];

static int asm_predict_intra(int plane, int x, int y, int haveLeft,
                             int haveAbove, int haveAboveRt, int haveBelowLft,
                             int mode, int log2W, int log2H)
{
    long a[10] = {plane, x, y, haveLeft, haveAbove, haveAboveRt,
                  haveBelowLft, mode, log2W, log2H};
    return (int)pred_call(ctx, av1_predict_intra, a);
}
static int asm_predict_inter(int plane, int x, int y, int w, int h,
                             int candRow, int candCol)
{
    long a[10] = {plane, x, y, w, h, candRow, candCol, 0, 0, 0};
    return (int)pred_call(ctx, av1_predict_inter, a);
}

/* ------------------------------------------------------------------ */
/* Reference: spec 7.11.3 transcription.                              */
/* ------------------------------------------------------------------ */
static int64_t Round2(int64_t x, int n)
{
    if (n == 0)
        return x;
    return (x + ((int64_t)1 << (n - 1))) >> n;
}
static int64_t Round2Signed(int64_t x, int n)
{
    return x >= 0 ? Round2(x, n) : -Round2(-x, n);
}
static int64_t Clip3(int64_t lo, int64_t hi, int64_t x)
{
    return x < lo ? lo : (x > hi ? hi : x);
}
static int Clip1(int64_t x) { return (int)Clip3(0, (1 << BitDepth) - 1, x); }
static int Min(int a, int b) { return a < b ? a : b; }
static int Max(int a, int b) { return a > b ? a : b; }
static int64_t Abs(int64_t a) { return a < 0 ? -a : a; }
static int FloorLog2(uint64_t x)
{
    int s = 0;
    while (x > 1) {
        x >>= 1;
        s++;
    }
    return s;
}

#define CUR(plane, yy, xx) cur_ref.pl[plane][(yy) * cur_ref.stride[plane] + (xx)]

static int InterRound0, InterRound1, InterPostRound;
static long cov_usewarp[3], cov_global_invalid, cov_scaled, cov_local[3];
static long cov_filter[6], cov_obmc_pred, cov_compound[5], cov_small_chroma;
static int32_t preds[2][128][128];
static int Mask[128][128];
static int FwdWeight, BckWeight;
/* RefUpscaledWidth / RefFrameWidth / RefFrameHeight indexed refIdx + 1 so
 * that index -1 (intra block copy) exists, as in the spec. */
static int RUW[9], RFW[9], RFH[9];
#define RefUpscaledWidth(i) RUW[(i) + 1]
#define RefFrameWidth(i) RFW[(i) + 1]
#define RefFrameHeight(i) RFH[(i) + 1]

static void rounding_variables(int isCompound)
{
    InterRound0 = 3;
    InterRound1 = isCompound ? 7 : 11;
    if (BitDepth == 12)
        InterRound0 = InterRound0 + 2;
    if (BitDepth == 12 && isCompound == 0)
        InterRound1 = InterRound1 - 2;
    InterPostRound = 2 * FILTER_BITS - (InterRound0 + InterRound1);
}

static int is_scaled(int refFrame)
{
    int refIdx = ref_frame_idx[refFrame - LAST_FRAME];
    int xScale = ((RefUpscaledWidth(refIdx) << REF_SCALE_SHIFT) + (FrameWidth / 2)) / FrameWidth;
    int yScale = ((RefFrameHeight(refIdx) << REF_SCALE_SHIFT) + (FrameHeight / 2)) / FrameHeight;
    int noScale = 1 << REF_SCALE_SHIFT;
    return xScale != noScale || yScale != noScale;
}

/* 7.11.3.3; returns 0 or AV1_EFORMAT when a conformance limit fails. */
static int motion_vector_scaling(int plane, int refIdx, int x, int y,
                                 const int mv[2], int *startX, int *startY,
                                 int *stepX, int *stepY)
{
    int64_t xScale, yScale, origX, origY, baseX, baseY;
    int subX, subY, halfSample, off;
    if (!(2 * FrameWidth >= RefUpscaledWidth(refIdx) &&
          2 * FrameHeight >= RefFrameHeight(refIdx) &&
          FrameWidth <= 16 * RefUpscaledWidth(refIdx) &&
          FrameHeight <= 16 * RefFrameHeight(refIdx)))
        return AV1_EFORMAT;
    xScale = (((int64_t)RefUpscaledWidth(refIdx) << REF_SCALE_SHIFT) + (FrameWidth / 2)) / FrameWidth;
    yScale = (((int64_t)RefFrameHeight(refIdx) << REF_SCALE_SHIFT) + (FrameHeight / 2)) / FrameHeight;
    subX = plane == 0 ? 0 : subsampling_x;
    subY = plane == 0 ? 0 : subsampling_y;
    halfSample = 1 << (SUBPEL_BITS - 1);
    origX = ((x << SUBPEL_BITS) + ((2 * mv[1]) >> subX) + halfSample);
    origY = ((y << SUBPEL_BITS) + ((2 * mv[0]) >> subY) + halfSample);
    baseX = (origX * xScale - ((int64_t)halfSample << REF_SCALE_SHIFT));
    baseY = (origY * yScale - ((int64_t)halfSample << REF_SCALE_SHIFT));
    off = ((1 << (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2);
    *startX = (int)(Round2Signed(baseX, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS) + off);
    *startY = (int)(Round2Signed(baseY, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS) + off);
    *stepX = (int)Round2Signed(xScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS);
    *stepY = (int)Round2Signed(yScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS);
    if (*stepX != 1 << SCALE_SUBPEL_BITS || *stepY != 1 << SCALE_SUBPEL_BITS)
        cov_scaled++;
    return 0;
}

static int32_t intermediate[300][128];

/* 7.11.3.4 */
static void block_inter_prediction(int plane, int refIdx, int x, int y,
                                   int xStep, int yStep, int w, int h,
                                   int candRow, int candCol,
                                   int32_t pred[128][128])
{
    const Frame *ref = refIdx == -1 ? &cur_ref : &FrameStore[refIdx];
    int subX = plane == 0 ? 0 : subsampling_x;
    int subY = plane == 0 ? 0 : subsampling_y;
    int lastX = ((RefUpscaledWidth(refIdx) + subX) >> subX) - 1;
    int lastY = ((RefFrameHeight(refIdx) + subY) >> subY) - 1;
    int intermediateHeight = (((h - 1) * yStep + (1 << SCALE_SUBPEL_BITS) - 1) >> SCALE_SUBPEL_BITS) + 8;
    int interpFilter, r, c, t, s, p;

    interpFilter = InterpFilters[candRow][candCol][1];
    if (w <= 4) {
        if (interpFilter == EIGHTTAP || interpFilter == EIGHTTAP_SHARP)
            interpFilter = 4;
        else if (interpFilter == EIGHTTAP_SMOOTH)
            interpFilter = 5;
    }
    cov_filter[interpFilter]++;
    for (r = 0; r < intermediateHeight; r++) {
        for (c = 0; c < w; c++) {
            s = 0;
            p = x + xStep * c;
            for (t = 0; t < 8; t++)
                s += Subpel_Filters[interpFilter][(p >> 6) & SUBPEL_MASK][t] *
                     ref->pl[plane][Clip3(0, lastY, (y >> 10) + r - 3) * ref->stride[plane] +
                                    Clip3(0, lastX, (p >> 10) + t - 3)];
            intermediate[r][c] = (int32_t)Round2(s, InterRound0);
        }
    }
    interpFilter = InterpFilters[candRow][candCol][0];
    if (h <= 4) {
        if (interpFilter == EIGHTTAP || interpFilter == EIGHTTAP_SHARP)
            interpFilter = 4;
        else if (interpFilter == EIGHTTAP_SMOOTH)
            interpFilter = 5;
    }
    for (r = 0; r < h; r++) {
        for (c = 0; c < w; c++) {
            s = 0;
            p = (y & 1023) + yStep * r;
            for (t = 0; t < 8; t++)
                s += Subpel_Filters[interpFilter][(p >> 6) & SUBPEL_MASK][t] *
                     intermediate[(p >> 10) + t][c];
            pred[r][c] = (int32_t)Round2(s, InterRound1);
        }
    }
}

/* 7.11.3.7 */
static void resolve_divisor(int64_t d, int *divShift, int64_t *divFactor)
{
    int n = FloorLog2((uint64_t)Abs(d));
    int64_t e = Abs(d) - ((int64_t)1 << n);
    int64_t f;
    if (n > DIV_LUT_BITS)
        f = Round2(e, n - DIV_LUT_BITS);
    else
        f = e << (DIV_LUT_BITS - n);
    *divShift = n + DIV_LUT_PREC_BITS;
    if (d < 0)
        *divFactor = -Div_Lut[f];
    else
        *divFactor = Div_Lut[f];
}

/* 7.11.3.6 */
static int setup_shear(const int *warpParams, int *alpha, int *beta,
                       int *gamma, int *delta)
{
    int64_t alpha0, beta0, gamma0, delta0, v, w, divFactor;
    int divShift;
    alpha0 = Clip3(-32768, 32767, warpParams[2] - (1 << WARPEDMODEL_PREC_BITS));
    beta0 = Clip3(-32768, 32767, warpParams[3]);
    resolve_divisor(warpParams[2], &divShift, &divFactor);
    v = ((int64_t)warpParams[4] << WARPEDMODEL_PREC_BITS);
    gamma0 = Clip3(-32768, 32767, Round2Signed(v * divFactor, divShift));
    w = ((int64_t)warpParams[3] * warpParams[4]);
    delta0 = Clip3(-32768, 32767, warpParams[5] - Round2Signed(w * divFactor, divShift) -
                                      (1 << WARPEDMODEL_PREC_BITS));
    *alpha = (int)(Round2Signed(alpha0, WARP_PARAM_REDUCE_BITS) * (1 << WARP_PARAM_REDUCE_BITS));
    *beta = (int)(Round2Signed(beta0, WARP_PARAM_REDUCE_BITS) * (1 << WARP_PARAM_REDUCE_BITS));
    *gamma = (int)(Round2Signed(gamma0, WARP_PARAM_REDUCE_BITS) * (1 << WARP_PARAM_REDUCE_BITS));
    *delta = (int)(Round2Signed(delta0, WARP_PARAM_REDUCE_BITS) * (1 << WARP_PARAM_REDUCE_BITS));
    if (4 * Abs(*alpha) + 7 * Abs(*beta) >= (1 << WARPEDMODEL_PREC_BITS))
        return 0;
    if (4 * Abs(*gamma) + 4 * Abs(*delta) >= (1 << WARPEDMODEL_PREC_BITS))
        return 0;
    return 1;
}

/* 7.11.3.5 */
static void block_warp(int useWarp, int plane, int refList, int x, int y,
                       int i8, int j8, int w, int h, int32_t pred[128][128])
{
    int refIdx = ref_frame_idx[RefFrame[refList] - LAST_FRAME];
    const Frame *ref = &FrameStore[refIdx];
    int subX = plane == 0 ? 0 : subsampling_x;
    int subY = plane == 0 ? 0 : subsampling_y;
    int lastX = ((RefUpscaledWidth(refIdx) + subX) >> subX) - 1;
    int lastY = ((RefFrameHeight(refIdx) + subY) >> subY) - 1;
    int srcX = (x + j8 * 8 + 4) << subX;
    int srcY = (y + i8 * 8 + 4) << subY;
    const int *warpParams = useWarp == 1 ? LocalWarpParams : gm_params[RefFrame[refList]];
    int64_t dstX = (int64_t)warpParams[2] * srcX + (int64_t)warpParams[3] * srcY + warpParams[0];
    int64_t dstY = (int64_t)warpParams[4] * srcX + (int64_t)warpParams[5] * srcY + warpParams[1];
    int alpha, beta, gamma, delta, warpValid;
    int64_t x4, y4;
    int ix4, sx4, iy4, sy4, i1, i2, i3, sx, sy, offs;
    int64_t s;
    static int32_t inter[15][8];

    warpValid = setup_shear(warpParams, &alpha, &beta, &gamma, &delta);
    (void)warpValid;
    x4 = dstX >> subX;
    y4 = dstY >> subY;
    ix4 = (int)(x4 >> WARPEDMODEL_PREC_BITS);
    sx4 = (int)(x4 & ((1 << WARPEDMODEL_PREC_BITS) - 1));
    iy4 = (int)(y4 >> WARPEDMODEL_PREC_BITS);
    sy4 = (int)(y4 & ((1 << WARPEDMODEL_PREC_BITS) - 1));
    for (i1 = -7; i1 < 8; i1++) {
        for (i2 = -4; i2 < 4; i2++) {
            sx = sx4 + alpha * i2 + beta * i1;
            offs = (int)Round2(sx, WARPEDDIFF_PREC_BITS) + WARPEDPIXEL_PREC_SHIFTS;
            s = 0;
            for (i3 = 0; i3 < 8; i3++)
                s += Warped_Filters[offs][i3] *
                     ref->pl[plane][Clip3(0, lastY, iy4 + i1) * ref->stride[plane] +
                                    Clip3(0, lastX, ix4 + i2 - 3 + i3)];
            inter[(i1 + 7)][(i2 + 4)] = (int32_t)Round2(s, InterRound0);
        }
    }
    for (i1 = -4; i1 < Min(4, h - i8 * 8 - 4); i1++) {
        for (i2 = -4; i2 < Min(4, w - j8 * 8 - 4); i2++) {
            sy = sy4 + gamma * i2 + delta * i1;
            offs = (int)Round2(sy, WARPEDDIFF_PREC_BITS) + WARPEDPIXEL_PREC_SHIFTS;
            s = 0;
            for (i3 = 0; i3 < 8; i3++)
                s += Warped_Filters[offs][i3] * inter[(i1 + i3 + 4)][(i2 + 4)];
            pred[i8 * 8 + i1 + 4][j8 * 8 + i2 + 4] = (int32_t)Round2(s, InterRound1);
        }
    }
}

/* 7.11.3.8 */
static int64_t ls_product(int64_t a, int64_t b) { return ((a * b) >> 2) + (a + b); }
static int64_t ls_divFactor;
static int ls_divShift;
static int64_t nondiag(int64_t v)
{
    return Clip3(-WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1, WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1,
                 Round2Signed(v * ls_divFactor, ls_divShift));
}
static int64_t diag(int64_t v)
{
    return Clip3((1 << WARPEDMODEL_PREC_BITS) - WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1,
                 (1 << WARPEDMODEL_PREC_BITS) + WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1,
                 Round2Signed(v * ls_divFactor, ls_divShift));
}
static void warp_estimation(void)
{
    int64_t A[2][2], Bx[2], By[2], det, vx, vy;
    int i, j, w4, h4, midY, midX, suy, sux, duy, dux, sy, sx, dy, dx, mvx, mvy;
    for (i = 0; i < 2; i++) {
        for (j = 0; j < 2; j++)
            A[i][j] = 0;
        Bx[i] = 0;
        By[i] = 0;
    }
    w4 = Num_4x4_Blocks_Wide[MiSize];
    h4 = Num_4x4_Blocks_High[MiSize];
    midY = MiRow * 4 + h4 * 2 - 1;
    midX = MiCol * 4 + w4 * 2 - 1;
    suy = midY * 8;
    sux = midX * 8;
    duy = suy + Mv[0][0];
    dux = sux + Mv[0][1];
    for (i = 0; i < NumSamples; i++) {
        sy = CandList[i][0] - suy;
        sx = CandList[i][1] - sux;
        dy = CandList[i][2] - duy;
        dx = CandList[i][3] - dux;
        if (Abs(sx - dx) < LS_MV_MAX && Abs(sy - dy) < LS_MV_MAX) {
            A[0][0] += ls_product(sx, sx) + 8;
            A[0][1] += ls_product(sx, sy) + 4;
            A[1][1] += ls_product(sy, sy) + 8;
            Bx[0] += ls_product(sx, dx) + 8;
            Bx[1] += ls_product(sy, dx) + 4;
            By[0] += ls_product(sx, dy) + 4;
            By[1] += ls_product(sy, dy) + 8;
        }
    }
    det = A[0][0] * A[1][1] - A[0][1] * A[0][1];
    LocalValid = det != 0;
    if (det == 0)
        return;
    resolve_divisor(det, &ls_divShift, &ls_divFactor);
    ls_divShift -= WARPEDMODEL_PREC_BITS;
    if (ls_divShift < 0) {
        ls_divFactor = ls_divFactor << (-ls_divShift);
        ls_divShift = 0;
    }
    LocalWarpParams[2] = (int)diag(A[1][1] * Bx[0] - A[0][1] * Bx[1]);
    LocalWarpParams[3] = (int)nondiag(-A[0][1] * Bx[0] + A[0][0] * Bx[1]);
    LocalWarpParams[4] = (int)nondiag(A[1][1] * By[0] - A[0][1] * By[1]);
    LocalWarpParams[5] = (int)diag(-A[0][1] * By[0] + A[0][0] * By[1]);
    mvx = Mv[0][1];
    mvy = Mv[0][0];
    vx = (int64_t)mvx * (1 << (WARPEDMODEL_PREC_BITS - 3)) -
         ((int64_t)midX * (LocalWarpParams[2] - (1 << WARPEDMODEL_PREC_BITS)) +
          (int64_t)midY * LocalWarpParams[3]);
    vy = (int64_t)mvy * (1 << (WARPEDMODEL_PREC_BITS - 3)) -
         ((int64_t)midX * LocalWarpParams[4] +
          (int64_t)midY * (LocalWarpParams[5] - (1 << WARPEDMODEL_PREC_BITS)));
    LocalWarpParams[0] = (int)Clip3(-WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - 1, vx);
    LocalWarpParams[1] = (int)Clip3(-WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - 1, vy);
}

/* 7.11.3.11: WedgeMasks built exactly as initialise_wedge_mask_table(). */
static int MasterMask[6][MASK_MASTER_SIZE][MASK_MASTER_SIZE];
static uint8_t WedgeMasks[BLOCK_SIZES][2][WEDGE_TYPES][32][32];
static int block_shape(int bsize)
{
    int w4 = Num_4x4_Blocks_Wide[bsize], h4 = Num_4x4_Blocks_High[bsize];
    if (h4 > w4)
        return 0;
    else if (h4 < w4)
        return 1;
    return 2;
}
static int get_wedge_direction(int bsize, int index) { return Wedge_Codebook[block_shape(bsize)][index][0]; }
static int get_wedge_xoff(int bsize, int index) { return Wedge_Codebook[block_shape(bsize)][index][1]; }
static int get_wedge_yoff(int bsize, int index) { return Wedge_Codebook[block_shape(bsize)][index][2]; }
static void initialise_wedge_mask_table(void)
{
    int w = MASK_MASTER_SIZE, h = MASK_MASTER_SIZE, i, j, shift, msk, bsize, wedge;
    for (j = 0; j < w; j++) {
        shift = MASK_MASTER_SIZE / 4;
        for (i = 0; i < h; i += 2) {
            MasterMask[WEDGE_OBLIQUE63][i][j] = Wedge_Master_Oblique_Even[Clip3(0, MASK_MASTER_SIZE - 1, j - shift)];
            shift -= 1;
            MasterMask[WEDGE_OBLIQUE63][i + 1][j] = Wedge_Master_Oblique_Odd[Clip3(0, MASK_MASTER_SIZE - 1, j - shift)];
            MasterMask[WEDGE_VERTICAL][i][j] = Wedge_Master_Vertical[j];
            MasterMask[WEDGE_VERTICAL][i + 1][j] = Wedge_Master_Vertical[j];
        }
    }
    for (i = 0; i < h; i++) {
        for (j = 0; j < w; j++) {
            msk = MasterMask[WEDGE_OBLIQUE63][i][j];
            MasterMask[WEDGE_OBLIQUE27][j][i] = msk;
            MasterMask[WEDGE_OBLIQUE117][i][w - 1 - j] = 64 - msk;
            MasterMask[WEDGE_OBLIQUE153][w - 1 - j][i] = 64 - msk;
            MasterMask[WEDGE_HORIZONTAL][j][i] = MasterMask[WEDGE_VERTICAL][i][j];
        }
    }
    for (bsize = BLOCK_8X8; bsize < BLOCK_SIZES; bsize++) {
        if (Wedge_Bits[bsize] > 0) {
            int dir, xoff, yoff, sum, avg, flipSign;
            w = Num_4x4_Blocks_Wide[bsize] * 4;
            h = Num_4x4_Blocks_High[bsize] * 4;
            for (wedge = 0; wedge < WEDGE_TYPES; wedge++) {
                dir = get_wedge_direction(bsize, wedge);
                xoff = MASK_MASTER_SIZE / 2 - ((get_wedge_xoff(bsize, wedge) * w) >> 3);
                yoff = MASK_MASTER_SIZE / 2 - ((get_wedge_yoff(bsize, wedge) * h) >> 3);
                sum = 0;
                for (i = 0; i < w; i++)
                    sum += MasterMask[dir][yoff][xoff + i];
                for (i = 1; i < h; i++)
                    sum += MasterMask[dir][yoff + i][xoff];
                avg = (sum + (w + h - 1) / 2) / (w + h - 1);
                flipSign = (avg < 32);
                for (i = 0; i < h; i++) {
                    for (j = 0; j < w; j++) {
                        WedgeMasks[bsize][flipSign][wedge][i][j] = (uint8_t)MasterMask[dir][yoff + i][xoff + j];
                        WedgeMasks[bsize][!flipSign][wedge][i][j] = (uint8_t)(64 - MasterMask[dir][yoff + i][xoff + j]);
                    }
                }
            }
        }
    }
}
static void wedge_mask(int w, int h)
{
    int i, j;
    for (i = 0; i < h; i++)
        for (j = 0; j < w; j++)
            Mask[i][j] = WedgeMasks[MiSize][wedge_sign][wedge_index][i][j];
}

/* 7.11.3.12 */
static void difference_weight_mask(int w, int h)
{
    int i, j, m;
    int64_t diff;
    for (i = 0; i < h; i++) {
        for (j = 0; j < w; j++) {
            diff = Abs(preds[0][i][j] - preds[1][i][j]);
            diff = Round2(diff, (BitDepth - 8) + InterPostRound);
            m = (int)Clip3(0, 64, 38 + diff / 16);
            if (mask_type)
                Mask[i][j] = 64 - m;
            else
                Mask[i][j] = m;
        }
    }
}

/* 7.11.3.13 */
static void intra_mode_variant_mask(int w, int h)
{
    int i, j, sizeScale = MAX_SB_SIZE / Max(h, w);
    for (i = 0; i < h; i++) {
        for (j = 0; j < w; j++) {
            if (interintra_mode == II_V_PRED)
                Mask[i][j] = Ii_Weights_1d[i * sizeScale];
            else if (interintra_mode == II_H_PRED)
                Mask[i][j] = Ii_Weights_1d[j * sizeScale];
            else if (interintra_mode == II_SMOOTH_PRED)
                Mask[i][j] = Ii_Weights_1d[Min(i, j) * sizeScale];
            else
                Mask[i][j] = 32;
        }
    }
}

/* 7.11.3.14 */
static void mask_blend(int plane, int dstX, int dstY, int w, int h)
{
    int subX = plane == 0 ? 0 : subsampling_x;
    int subY = plane == 0 ? 0 : subsampling_y;
    int x, y, m, pred0, pred1;
    for (y = 0; y < h; y++) {
        for (x = 0; x < w; x++) {
            if ((!subX && !subY) || (interintra && !wedge_interintra))
                m = Mask[y][x];
            else if (subX && !subY)
                m = (int)Round2(Mask[y][2 * x] + Mask[y][2 * x + 1], 1);
            else
                m = (int)Round2(Mask[2 * y][2 * x] + Mask[2 * y][2 * x + 1] +
                                    Mask[2 * y + 1][2 * x] + Mask[2 * y + 1][2 * x + 1],
                                2);
            if (interintra) {
                pred0 = Clip1(Round2(preds[0][y][x], InterPostRound));
                pred1 = CUR(plane, y + dstY, x + dstX);
                CUR(plane, y + dstY, x + dstX) = (uint16_t)Round2(m * pred1 + (64 - m) * pred0, 6);
            } else {
                pred0 = preds[0][y][x];
                pred1 = preds[1][y][x];
                CUR(plane, y + dstY, x + dstX) =
                    (uint16_t)Clip1(Round2((int64_t)m * pred0 + (int64_t)(64 - m) * pred1, 6 + InterPostRound));
            }
        }
    }
}

/* 7.11.3.15 */
static void distance_weights(int candRow, int candCol)
{
    int dist[2], refList, h, d0, d1, order, i, c0, c1;
    for (refList = 0; refList < 2; refList++) {
        h = OrderHints[RefFrames[candRow][candCol][refList]];
        dist[refList] = (int)Clip3(0, MAX_FRAME_DISTANCE, Abs(get_relative_dist(h, OrderHint)));
    }
    d0 = dist[1];
    d1 = dist[0];
    order = d0 <= d1;
    if (d0 == 0 || d1 == 0) {
        FwdWeight = Quant_Dist_Lookup[3][order];
        BckWeight = Quant_Dist_Lookup[3][1 - order];
    } else {
        for (i = 0; i < 3; i++) {
            c0 = Quant_Dist_Weight[i][order];
            c1 = Quant_Dist_Weight[i][1 - order];
            if (order) {
                if (d0 * c0 > d1 * c1)
                    break;
            } else {
                if (d0 * c0 < d1 * c1)
                    break;
            }
        }
        FwdWeight = Quant_Dist_Lookup[i][order];
        BckWeight = Quant_Dist_Lookup[i][1 - order];
    }
}

/* 7.11.3.9 / 7.11.3.10 */
static const int *get_obmc_mask(int length)
{
    if (length == 2)
        return Obmc_Mask_2;
    else if (length == 4)
        return Obmc_Mask_4;
    else if (length == 8)
        return Obmc_Mask_8;
    else if (length == 16)
        return Obmc_Mask_16;
    return Obmc_Mask_32;
}
static int32_t obmcPred[128][128];
static int predict_overlap(int plane, int candRow, int candCol, int x4, int y4,
                           int predW, int predH, int pass, const int *mask)
{
    int subX = plane == 0 ? 0 : subsampling_x;
    int subY = plane == 0 ? 0 : subsampling_y;
    const int *mv = Mvs[candRow][candCol][0];
    int refIdx = ref_frame_idx[RefFrames[candRow][candCol][0] - LAST_FRAME];
    int predX = (x4 * 4) >> subX;
    int predY = (y4 * 4) >> subY;
    int startX, startY, stepX, stepY, i, j, m, st;
    if (!slot_present[refIdx])
        return AV1_ESTATE;
    st = motion_vector_scaling(plane, refIdx, predX, predY, mv, &startX, &startY, &stepX, &stepY);
    if (st)
        return st;
    block_inter_prediction(plane, refIdx, startX, startY, stepX, stepY, predW, predH,
                           candRow, candCol, obmcPred);
    for (i = 0; i < predH; i++)
        for (j = 0; j < predW; j++)
            obmcPred[i][j] = Clip1(obmcPred[i][j]);
    for (i = 0; i < predH; i++) {
        for (j = 0; j < predW; j++) {
            m = pass == 0 ? mask[i] : mask[j];
            CUR(plane, predY + i, predX + j) =
                (uint16_t)Round2(m * CUR(plane, predY + i, predX + j) + (64 - m) * obmcPred[i][j], 6);
        }
    }
    return 0;
}
static int overlapped_motion_compensation(int plane, int w, int h)
{
    int subX = plane == 0 ? 0 : subsampling_x;
    int subY = plane == 0 ? 0 : subsampling_y;
    int pass, w4, h4, x4, y4, nCount, nLimit, candRow, candCol, candSz, step4;
    int predW, predH, st;
    const int *mask;
    if (AvailU) {
        if (Subsampled_Size[MiSize][subX][subY] >= BLOCK_8X8) {
            pass = 0;
            w4 = Num_4x4_Blocks_Wide[MiSize];
            x4 = MiCol;
            y4 = MiRow;
            nCount = 0;
            nLimit = Min(4, Mi_Width_Log2[MiSize]);
            while (nCount < nLimit && x4 < Min(MiCols, MiCol + w4)) {
                candRow = MiRow - 1;
                candCol = x4 | 1;
                candSz = MiSizes[candRow][candCol];
                step4 = (int)Clip3(2, 16, Num_4x4_Blocks_Wide[candSz]);
                if (RefFrames[candRow][candCol][0] > INTRA_FRAME) {
                    nCount += 1;
                    cov_obmc_pred++;
                    predW = Min(w, (step4 * MI_SIZE) >> subX);
                    predH = Min(h >> 1, 32 >> subY);
                    mask = get_obmc_mask(predH);
                    st = predict_overlap(plane, candRow, candCol, x4, y4, predW, predH, pass, mask);
                    if (st)
                        return st;
                }
                x4 += step4;
            }
        }
    }
    if (AvailL) {
        pass = 1;
        h4 = Num_4x4_Blocks_High[MiSize];
        x4 = MiCol;
        y4 = MiRow;
        nCount = 0;
        nLimit = Min(4, Mi_Height_Log2[MiSize]);
        while (nCount < nLimit && y4 < Min(MiRows, MiRow + h4)) {
            candCol = MiCol - 1;
            candRow = y4 | 1;
            candSz = MiSizes[candRow][candCol];
            step4 = (int)Clip3(2, 16, Num_4x4_Blocks_High[candSz]);
            if (RefFrames[candRow][candCol][0] > INTRA_FRAME) {
                nCount += 1;
                predW = Min(w >> 1, 32 >> subX);
                predH = Min(h, (step4 * MI_SIZE) >> subY);
                mask = get_obmc_mask(predW);
                st = predict_overlap(plane, candRow, candCol, x4, y4, predW, predH, pass, mask);
                if (st)
                    return st;
            }
            y4 += step4;
        }
    }
    return 0;
}

/* 7.11.3.1 */
static int ref_predict_inter(int plane, int x, int y, int w, int h, int candRow,
                             int candCol)
{
    int isCompound = RefFrames[candRow][candCol][1] > INTRA_FRAME;
    int refList, refFrame, globalValid = 0, useWarp, refIdx, i, j, i8, j8, st;
    int startX, startY, stepX, stepY, a, b, g, d;
    const int *mv;

    for (i = 0; i < 8; i++) {
        RUW[i + 1] = FrameStore[i].UpscaledWidth;
        RFW[i + 1] = FrameStore[i].FrameWidth;
        RFH[i + 1] = FrameStore[i].FrameHeight;
    }
    rounding_variables(isCompound);
    if (plane == 0 && motion_mode == LOCALWARP)
        warp_estimation();
    if (plane == 0 && motion_mode == LOCALWARP && LocalValid == 1) {
        LocalValid = setup_shear(LocalWarpParams, &a, &b, &g, &d);
        cov_local[1 + LocalValid]++;
    } else if (plane == 0 && motion_mode == LOCALWARP) {
        cov_local[0]++;
    }
    if (w < 4 || h < 4)
        cov_small_chroma++;
    cov_compound[compound_type] += plane == 0;
    for (refList = 0; refList < 1 + isCompound; refList++) {
        refFrame = RefFrames[candRow][candCol][refList];
        if ((YMode == GLOBALMV || YMode == GLOBAL_GLOBALMV) && GmType[refFrame] > TRANSLATION)
        {
            globalValid = setup_shear(gm_params[refFrame], &a, &b, &g, &d);
            cov_global_invalid += !globalValid;
        }
        if (!use_intrabc && !slot_present[ref_frame_idx[refFrame - LAST_FRAME]])
            return AV1_ESTATE;
        if (w < 8 || h < 8)
            useWarp = 0;
        else if (force_integer_mv == 1)
            useWarp = 0;
        else if (motion_mode == LOCALWARP && LocalValid == 1)
            useWarp = 1;
        else if ((YMode == GLOBALMV || YMode == GLOBAL_GLOBALMV) &&
                 GmType[refFrame] > TRANSLATION && is_scaled(refFrame) == 0 &&
                 globalValid == 1)
            useWarp = 2;
        else
            useWarp = 0;
        cov_usewarp[useWarp]++;
        mv = Mvs[candRow][candCol][refList];
        if (use_intrabc == 0) {
            refIdx = ref_frame_idx[refFrame - LAST_FRAME];
        } else {
            refIdx = -1;
            RefFrameWidth(-1) = FrameWidth;
            RefFrameHeight(-1) = FrameHeight;
            RefUpscaledWidth(-1) = UpscaledWidth;
        }
        st = motion_vector_scaling(plane, refIdx, x, y, mv, &startX, &startY, &stepX, &stepY);
        if (st)
            return st;
        if (use_intrabc == 1) {
            RefFrameWidth(-1) = MiCols * MI_SIZE;
            RefFrameHeight(-1) = MiRows * MI_SIZE;
            RefUpscaledWidth(-1) = MiCols * MI_SIZE;
        }
        if (useWarp != 0) {
            for (i8 = 0; i8 <= ((h - 1) >> 3); i8++)
                for (j8 = 0; j8 <= ((w - 1) >> 3); j8++)
                    block_warp(useWarp, plane, refList, x, y, i8, j8, w, h, preds[refList]);
        } else {
            block_inter_prediction(plane, refIdx, startX, startY, stepX, stepY, w, h,
                                   candRow, candCol, preds[refList]);
        }
    }
    if (compound_type == COMPOUND_WEDGE && plane == 0)
        wedge_mask(w, h);
    else if (compound_type == COMPOUND_INTRA)
        intra_mode_variant_mask(w, h);
    else if (compound_type == COMPOUND_DIFFWTD && plane == 0)
        difference_weight_mask(w, h);
    if (compound_type == COMPOUND_DISTANCE)
        distance_weights(candRow, candCol);
    if (isCompound == 0 && IsInterIntra == 0) {
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                CUR(plane, y + i, x + j) = (uint16_t)Clip1(preds[0][i][j]);
    } else if (compound_type == COMPOUND_AVERAGE) {
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                CUR(plane, y + i, x + j) =
                    (uint16_t)Clip1(Round2(preds[0][i][j] + preds[1][i][j], 1 + InterPostRound));
    } else if (compound_type == COMPOUND_DISTANCE) {
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                CUR(plane, y + i, x + j) = (uint16_t)Clip1(
                    Round2((int64_t)FwdWeight * preds[0][i][j] + (int64_t)BckWeight * preds[1][i][j],
                           4 + InterPostRound));
    } else {
        mask_blend(plane, x, y, w, h);
    }
    if (motion_mode == OBMC)
        return overlapped_motion_compensation(plane, w, h);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Reference: 7.11.4 palette, 7.11.5 CFL, 7.11.2.1 intra record.      */
/* ------------------------------------------------------------------ */
static void ref_predict_palette(int plane, int startX, int startY, int x, int y, int txSz)
{
    int w = Tx_Width[txSz], h = Tx_Height[txSz], i, j;
    const int *palette = plane == 0 ? palette_colors_y : (plane == 1 ? palette_colors_u : palette_colors_v);
    uint8_t(*map)[64] = plane == 0 ? ColorMapY : ColorMapUV;
    for (i = 0; i < h; i++)
        for (j = 0; j < w; j++)
            CUR(plane, startY + i, startX + j) = (uint16_t)palette[map[y * 4 + i][x * 4 + j]];
}

static int32_t ref_luma_ac[32][32];
static void ref_predict_cfl(int plane, int startX, int startY, int txSz)
{
    int w = Tx_Width[txSz], h = Tx_Height[txSz];
    int subX = subsampling_x, subY = subsampling_y;
    int alpha = plane == 1 ? CflAlphaU : CflAlphaV;
    static int L[64][64];
    int64_t lumaAvg = 0;
    int i, j, lumaX, lumaY, t, dx, dy, v, dc, scaledLuma;
    for (i = 0; i < h; i++) {
        lumaY = (startY + i) << subY;
        lumaY = Min(lumaY, MaxLumaH - (1 << subY));
        for (j = 0; j < w; j++) {
            lumaX = (startX + j) << subX;
            lumaX = Min(lumaX, MaxLumaW - (1 << subX));
            t = 0;
            for (dy = 0; dy <= subY; dy += 1)
                for (dx = 0; dx <= subX; dx += 1)
                    t += CUR(0, lumaY + dy, lumaX + dx);
            v = t << (3 - subX - subY);
            L[i][j] = v;
            lumaAvg += v;
        }
    }
    lumaAvg = Round2(lumaAvg, Tx_Width_Log2[txSz] + Tx_Height_Log2[txSz]);
    for (i = 0; i < h; i++)
        for (j = 0; j < w; j++)
            ref_luma_ac[i][j] = (int32_t)(L[i][j] - lumaAvg);
    for (i = 0; i < h; i++) {
        for (j = 0; j < w; j++) {
            dc = CUR(plane, startY + i, startX + j);
            scaledLuma = (int)Round2Signed((int64_t)alpha * (L[i][j] - lumaAvg), 6);
            CUR(plane, startY + i, startX + j) = (uint16_t)Clip1(dc + scaledLuma);
        }
    }
}

/* av1_intra.asm kernel record (lib/media/av1_intra.inc). */
struct intra_rec {
    uint64_t base;
    uint32_t stride;
    int32_t x, y;
    uint32_t w, h, bitdepth, mode;
    int32_t angle_delta;
    uint32_t plane, have_left, have_above, have_above_right, have_below_left;
    uint32_t max_x, max_y, enable_edge, filter_type;
    uint32_t use_filter_intra, filter_intra_mode;
};
extern int av1_intra_pred(struct intra_rec *r);

/* 7.11.2.8 */
static int is_smooth(int row, int col, int plane)
{
    int mode;
    if (plane == 0) {
        mode = YModes[row][col];
    } else {
        if (RefFrames[row][col][0] > INTRA_FRAME)
            return 0;
        mode = UVModes[row][col];
    }
    return (mode == SMOOTH_PRED || mode == SMOOTH_V_PRED || mode == SMOOTH_H_PRED);
}
static int get_filter_type(int plane)
{
    int aboveSmooth = 0, leftSmooth = 0, r, c;
    if ((plane == 0) ? AvailU : AvailUChroma) {
        r = MiRow - 1;
        c = MiCol;
        if (plane > 0) {
            if (subsampling_x && !(MiCol & 1))
                c++;
            if (subsampling_y && (MiRow & 1))
                r--;
        }
        aboveSmooth = is_smooth(r, c, plane);
    }
    if ((plane == 0) ? AvailL : AvailLChroma) {
        r = MiRow;
        c = MiCol - 1;
        if (plane > 0) {
            if (subsampling_x && (MiCol & 1))
                c--;
            if (subsampling_y && !(MiRow & 1))
                r++;
        }
        leftSmooth = is_smooth(r, c, plane);
    }
    return aboveSmooth || leftSmooth;
}
static int filter_type_hits[2];

/* 7.11.2.1 inputs mapped onto the kernel: maxX/maxY, angleDelta per plane,
 * filterType, use_filter_intra only for plane 0. */
static int ref_predict_intra(int plane, int x, int y, int haveLeft, int haveAbove,
                             int haveAboveRt, int haveBelowLft, int mode, int log2W,
                             int log2H)
{
    struct intra_rec r;
    int maxX = (MiCols * MI_SIZE) - 1, maxY = (MiRows * MI_SIZE) - 1;
    if (plane > 0) {
        maxX = ((MiCols * MI_SIZE) >> subsampling_x) - 1;
        maxY = ((MiRows * MI_SIZE) >> subsampling_y) - 1;
    }
    memset(&r, 0, sizeof(r));
    r.base = (uint64_t)(uintptr_t)cur_ref.pl[plane];
    r.stride = (uint32_t)cur_ref.stride[plane];
    r.x = x;
    r.y = y;
    r.w = 1u << log2W;
    r.h = 1u << log2H;
    r.bitdepth = (uint32_t)BitDepth;
    r.mode = (uint32_t)mode;
    r.angle_delta = plane == 0 ? AngleDeltaY : AngleDeltaUV;
    r.plane = (uint32_t)plane;
    r.have_left = (uint32_t)(haveLeft != 0);
    r.have_above = (uint32_t)(haveAbove != 0);
    /* AboveRow uses haveAboveRight only when haveAbove is 1 (and LeftCol
     * haveBelowLeft only when haveLeft is 1). */
    r.have_above_right = (uint32_t)(haveAbove && haveAboveRt);
    r.have_below_left = (uint32_t)(haveLeft && haveBelowLft);
    r.max_x = (uint32_t)maxX;
    r.max_y = (uint32_t)maxY;
    r.enable_edge = (uint32_t)enable_intra_edge_filter;
    r.filter_type = (uint32_t)get_filter_type(plane);
    filter_type_hits[r.filter_type]++;
    r.use_filter_intra = (uint32_t)(plane == 0 && use_filter_intra);
    r.filter_intra_mode = plane == 0 ? (uint32_t)filter_intra_mode : 0;
    return av1_intra_pred(&r) ? AV1_EINVAL : AV1_OK;
}

/* ------------------------------------------------------------------ */
/* compute_prediction() (5.11.33) driver for either implementation.   */
/* ------------------------------------------------------------------ */
static int haveAboveRtSel[3], haveBelowLftSel[3];
static int calls_inter;

static int drive_compute_prediction(int use_asm)
{
    int plane, planeSz, num4x4W, num4x4H, log2W, log2H, subX, subY, baseX, baseY;
    int candRow, candCol, mode, predW, predH, someUseIntra, r, c, x, y, st;
    for (plane = 0; plane < 1 + HasChroma * 2; plane++) {
        subX = (plane > 0) ? subsampling_x : 0;
        subY = (plane > 0) ? subsampling_y : 0;
        planeSz = Subsampled_Size[MiSize][subX][subY];
        num4x4W = Num_4x4_Blocks_Wide[planeSz];
        num4x4H = Num_4x4_Blocks_High[planeSz];
        log2W = 2 + Mi_Width_Log2[planeSz];
        log2H = 2 + Mi_Height_Log2[planeSz];
        baseX = (MiCol >> subX) * MI_SIZE;
        baseY = (MiRow >> subY) * MI_SIZE;
        candRow = (MiRow >> subY) << subY;
        candCol = (MiCol >> subX) << subX;
        IsInterIntra = (is_inter && RefFrame[1] == INTRA_FRAME);
        if (use_asm)
            W32(AV1D_IsInterIntra, IsInterIntra);
        if (IsInterIntra) {
            if (interintra_mode == II_DC_PRED)
                mode = DC_PRED;
            else if (interintra_mode == II_V_PRED)
                mode = V_PRED;
            else if (interintra_mode == II_H_PRED)
                mode = H_PRED;
            else
                mode = SMOOTH_PRED;
            if (use_asm)
                st = asm_predict_intra(plane, baseX, baseY, plane == 0 ? AvailL : AvailLChroma,
                                       plane == 0 ? AvailU : AvailUChroma, haveAboveRtSel[plane],
                                       haveBelowLftSel[plane], mode, log2W, log2H);
            else
                st = ref_predict_intra(plane, baseX, baseY, plane == 0 ? AvailL : AvailLChroma,
                                       plane == 0 ? AvailU : AvailUChroma, haveAboveRtSel[plane],
                                       haveBelowLftSel[plane], mode, log2W, log2H);
            if (st)
                return st;
        }
        if (is_inter) {
            predW = Num_4x4_Blocks_Wide[MiSize] * 4 >> subX;
            predH = Num_4x4_Blocks_High[MiSize] * 4 >> subY;
            someUseIntra = 0;
            for (r = 0; r < (num4x4H << subY); r++)
                for (c = 0; c < (num4x4W << subX); c++)
                    if (RefFrames[candRow + r][candCol + c][0] == INTRA_FRAME)
                        someUseIntra = 1;
            if (someUseIntra) {
                predW = num4x4W * 4;
                predH = num4x4H * 4;
                candRow = MiRow;
                candCol = MiCol;
            }
            r = 0;
            for (y = 0; y < num4x4H * 4; y += predH) {
                c = 0;
                for (x = 0; x < num4x4W * 4; x += predW) {
                    calls_inter++;
                    if (use_asm)
                        st = asm_predict_inter(plane, baseX + x, baseY + y, predW, predH,
                                               candRow + r, candCol + c);
                    else
                        st = ref_predict_inter(plane, baseX + x, baseY + y, predW, predH,
                                               candRow + r, candCol + c);
                    if (st)
                        return st;
                    c++;
                }
                r++;
            }
        }
    }
    return 0;
}

/* Compare the complete current frames. */
static int compare_frames(const char *tag)
{
    int p, i, n, bad = 0;
    for (p = 0; p < 3; p++) {
        n = cur_ref.stride[p] * cur_ref.rows[p];
        for (i = 0; i < n; i++) {
            if (cur_asm.pl[p][i] != cur_ref.pl[p][i]) {
                if (!bad)
                    CHECK(0, "%s: plane %d (%d,%d) asm %u ref %u", tag, p,
                          i % cur_ref.stride[p], i / cur_ref.stride[p],
                          cur_asm.pl[p][i], cur_ref.pl[p][i]);
                bad++;
            }
        }
    }
    return bad;
}

/* ------------------------------------------------------------------ */
/* Random frame / block state.                                        */
/* ------------------------------------------------------------------ */
static int ref_dim(int cur)
{
    switch (rnd() % 8) {
    case 0:
    case 1:
        return rr((cur + 1) / 2, 2 * cur); /* scaled within 1/2 .. 2 */
    case 2:
        return rr((cur + 15) / 16, (cur + 1) / 2); /* up to 16x smaller */
    default:
        return cur;
    }
}

static void random_gm(void)
{
    int rf;
    for (rf = 0; rf < 8; rf++) {
        int *p = gm_params[rf];
        int lim = (rnd() & 1) ? 4000 : 7000;
        GmType[rf] = rf ? rr(IDENTITY, AFFINE) : IDENTITY;
        p[0] = p[1] = p[3] = p[4] = 0;
        p[2] = p[5] = 1 << WARPEDMODEL_PREC_BITS;
        if (GmType[rf] >= TRANSLATION) {
            int t = (rnd() & 1) ? (1 << 20) : (1 << 23) - 1;
            p[0] = rr(-t, t);
            p[1] = rr(-t, t);
        }
        if (GmType[rf] >= ROTZOOM) {
            p[2] = (1 << WARPEDMODEL_PREC_BITS) + rr(-lim, lim);
            p[3] = rr(-lim, lim);
            if (GmType[rf] == AFFINE) {
                p[4] = rr(-lim, lim);
                p[5] = (1 << WARPEDMODEL_PREC_BITS) + rr(-lim, lim);
            } else {
                p[4] = -p[3];
                p[5] = p[2];
            }
        }
    }
}

static void random_grid(int intra_only)
{
    int r, c;
    for (r = 0; r < GRID_ROWS; r++) {
        for (c = 0; c < GRID_COLS; c++) {
            MiSizes[r][c] = rr(0, BLOCK_SIZES - 1);
            InterpFilters[r][c][0] = rr(0, 3);
            InterpFilters[r][c][1] = rr(0, 3);
            Mvs[r][c][0][0] = rr(-512, 512);
            Mvs[r][c][0][1] = rr(-512, 512);
            Mvs[r][c][1][0] = rr(-512, 512);
            Mvs[r][c][1][1] = rr(-512, 512);
            UVModes[r][c] = rr(0, 13);
            if (intra_only || rnd() % 5 == 0) {
                RefFrames[r][c][0] = INTRA_FRAME;
                RefFrames[r][c][1] = NONE;
                YModes[r][c] = (rnd() & 1) ? rr(SMOOTH_PRED, SMOOTH_H_PRED) : rr(0, 12);
            } else {
                RefFrames[r][c][0] = rr(1, 7);
                RefFrames[r][c][1] = (rnd() % 3 == 0) ? rr(1, 7) : ((rnd() % 4 == 0) ? INTRA_FRAME : NONE);
                YModes[r][c] = rr(NEARESTMV, NEW_NEWMV);
            }
        }
    }
}

static void setup_frame(int bd)
{
    int i;
    BitDepth = bd;
    subsampling_x = subsampling_y = 1;
    FrameWidth = UpscaledWidth = rr(40, 200);
    FrameHeight = rr(32, 160);
    MiCols = 2 * ((FrameWidth + 7) >> 3);
    MiRows = 2 * ((FrameHeight + 7) >> 3);
    enable_intra_edge_filter = (int)(rnd() & 1);
    enable_order_hint = rnd() % 8 != 0;
    OrderHintBits = rr(5, 8);
    OrderHint = rr(0, (1 << OrderHintBits) - 1);
    force_integer_mv = 0;
    for (i = 0; i < 8; i++) {
        int p, w = ref_dim(FrameWidth), h = ref_dim(FrameHeight);
        for (p = 0; p < 3; p++)
            free(FrameStore[i].pl[p]);
        frame_alloc(&FrameStore[i], w, h);
        FrameStore[i].UpscaledWidth = w;
        FrameStore[i].FrameWidth = w;
        FrameStore[i].FrameHeight = h;
        frame_fill(&FrameStore[i]);
        slot_present[i] = 1;
        OrderHints[i] = rr(0, (1 << OrderHintBits) - 1);
    }
    for (i = 0; i < 7; i++)
        ref_frame_idx[i] = rr(0, 7);
    random_gm();
    random_grid(0);
}

/* Default mode info for an inter block of size bsize at a random aligned
 * position; the caller adjusts it and then calls commit_block(). */
static void setup_block(int bsize)
{
    int bw4 = Num_4x4_Blocks_Wide[bsize], bh4 = Num_4x4_Blocks_High[bsize];
    MiSize = bsize;
    MiRow = rr(0, MiRows - 1) & ~(bh4 - 1);
    MiCol = rr(0, MiCols - 1) & ~(bw4 - 1);
    AvailU = MiRow > 0;
    AvailL = MiCol > 0;
    HasChroma = !((subsampling_x && bw4 == 1 && !(MiCol & 1)) ||
                  (subsampling_y && bh4 == 1 && !(MiRow & 1)));
    AvailUChroma = AvailU;
    AvailLChroma = AvailL;
    if (HasChroma) {
        if (subsampling_y && bh4 == 1)
            AvailUChroma = MiRow - 2 >= 0;
        if (subsampling_x && bw4 == 1)
            AvailLChroma = MiCol - 2 >= 0;
    }
    is_inter = 1;
    use_intrabc = 0;
    YMode = NEWMV;
    RefFrame[0] = rr(1, 7);
    RefFrame[1] = NONE;
    Mv[0][0] = rr(-512, 512);
    Mv[0][1] = rr(-512, 512);
    Mv[1][0] = rr(-512, 512);
    Mv[1][1] = rr(-512, 512);
    if (rnd() % 4 == 0) {
        Mv[0][0] &= ~7;
        Mv[0][1] &= ~7;
    }
    motion_mode = SIMPLE;
    interintra = 0;
    wedge_interintra = 0;
    interintra_mode = 0;
    wedge_index = 0;
    wedge_sign = 0;
    mask_type = 0;
    compound_type = COMPOUND_AVERAGE;
    AngleDeltaY = AngleDeltaUV = 0;
    use_filter_intra = 0;
    filter_intra_mode = 0;
    NumSamples = 0;
    LocalValid = 0;
    memset(LocalWarpParams, 0, sizeof(LocalWarpParams));
}

static int blk_filt[2];
static void commit_block(int filt0, int filt1)
{
    int r, c, bw4 = Num_4x4_Blocks_Wide[MiSize], bh4 = Num_4x4_Blocks_High[MiSize];
    blk_filt[0] = filt0;
    blk_filt[1] = filt1;
    for (r = MiRow; r < MiRow + bh4; r++) {
        for (c = MiCol; c < MiCol + bw4; c++) {
            MiSizes[r][c] = MiSize;
            YModes[r][c] = YMode;
            RefFrames[r][c][0] = RefFrame[0];
            RefFrames[r][c][1] = RefFrame[1];
            memcpy(Mvs[r][c], Mv, sizeof(Mv));
            InterpFilters[r][c][0] = filt0;
            InterpFilters[r][c][1] = filt1;
        }
    }
}

static long cases_run;
static void run_block(const char *tag)
{
    int st_a, st_r, i;
    char t[160];
    frame_fill(&cur_asm);
    frame_copy(&cur_ref, &cur_asm);
    for (i = 0; i < 3; i++) {
        haveAboveRtSel[i] = (int)(rnd() & 1);
        haveBelowLftSel[i] = (int)(rnd() & 1);
    }
    sync_ctx();
    st_a = drive_compute_prediction(1);
    st_r = drive_compute_prediction(0);
    snprintf(t, sizeof(t), "%s bsize=%d at (%d,%d) bd=%d mm=%d ct=%d ref=%d/%d filt=%d/%d",
             tag, MiSize, MiRow, MiCol, BitDepth, motion_mode, compound_type,
             RefFrame[0], RefFrame[1], blk_filt[0], blk_filt[1]);
    CHECK(st_a == st_r, "%s: status asm %d ref %d", t, st_a, st_r);
    compare_frames(t);
    if (motion_mode == LOCALWARP) {
        CHECK(R32(AV1D_LocalValid) == LocalValid, "%s: LocalValid asm %d ref %d", t,
              R32(AV1D_LocalValid), LocalValid);
        for (i = 0; i < 6; i++)
            CHECK(R32(AV1D_LocalWarpParams + 4 * i) == LocalWarpParams[i],
                  "%s: LocalWarpParams[%d] asm %d ref %d", t, i,
                  R32(AV1D_LocalWarpParams + 4 * i), LocalWarpParams[i]);
    }
    cases_run++;
}

/* ------------------------------------------------------------------ */
/* Tests.                                                             */
/* ------------------------------------------------------------------ */
static void test_block_inter(void)
{
    int bd, it, f0, f1, bs;
    for (bd = 8; bd <= 10; bd += 2) {
        /* every filter pair on every block size */
        setup_frame(bd);
        for (bs = 0; bs < BLOCK_SIZES; bs++) {
            for (f0 = 0; f0 < 4; f0++) {
                for (f1 = 0; f1 < 4; f1++) {
                    if ((bs * 16 + f0 * 4 + f1) % 23 == 0)
                        setup_frame(bd);
                    setup_block(bs);
                    commit_block(f0, f1);
                    run_block("block inter");
                }
            }
        }
        for (it = 0; it < 400; it++) {
            if (it % 10 == 0)
                setup_frame(bd);
            setup_block(rr(0, BLOCK_SIZES - 1));
            commit_block(rr(0, 3), rr(0, 3));
            run_block("block inter random");
        }
    }
}

static void test_global_warp(void)
{
    int bd, it;
    static const int sizes[] = {BLOCK_8X8, BLOCK_8X16, BLOCK_16X8, BLOCK_16X16,
                                BLOCK_32X32, BLOCK_64X64, BLOCK_128X128, BLOCK_8X32,
                                BLOCK_64X16, BLOCK_16X64, BLOCK_128X64};
    for (bd = 8; bd <= 10; bd += 2) {
        for (it = 0; it < 300; it++) {
            if (it % 6 == 0)
                setup_frame(bd);
            setup_block(sizes[it % (int)(sizeof(sizes) / sizeof(sizes[0]))]);
            YMode = GLOBALMV;
            if (it % 3 == 0) {
                YMode = GLOBAL_GLOBALMV;
                RefFrame[1] = rr(1, 7);
            }
            force_integer_mv = it % 17 == 0;
            commit_block(rr(0, 3), rr(0, 3));
            run_block("global warp");
        }
    }
}

static void test_local_warp(void)
{
    int bd, it, i;
    static const int sizes[] = {BLOCK_8X8, BLOCK_16X16, BLOCK_32X16, BLOCK_16X32,
                                BLOCK_32X32, BLOCK_64X64, BLOCK_128X128, BLOCK_8X32};
    for (bd = 8; bd <= 10; bd += 2) {
        for (it = 0; it < 300; it++) {
            int bh, bw, spread;
            if (it % 6 == 0)
                setup_frame(bd);
            setup_block(sizes[it % 8]);
            motion_mode = LOCALWARP;
            bw = Num_4x4_Blocks_Wide[MiSize] * 4;
            bh = Num_4x4_Blocks_High[MiSize] * 4;
            NumSamples = it % 9;
            spread = (it & 1) ? 40 : 400;
            for (i = 0; i < NumSamples; i++) {
                int sy = (MiRow * 4 + rr(-16, bh + 16)) * 8;
                int sx = (MiCol * 4 + rr(-16, bw + 16)) * 8;
                CandList[i][0] = sy;
                CandList[i][1] = sx;
                CandList[i][2] = sy + Mv[0][0] + rr(-spread, spread);
                CandList[i][3] = sx + Mv[0][1] + rr(-spread, spread);
            }
            if (it % 11 == 0) /* collinear samples: det == 0 */
                for (i = 0; i < NumSamples; i++)
                    CandList[i][0] = CandList[0][0], CandList[i][2] = CandList[0][2];
            commit_block(rr(0, 3), rr(0, 3));
            run_block("local warp");
        }
    }
}

static void test_obmc(void)
{
    int bd, it;
    static const int sizes[] = {BLOCK_8X8, BLOCK_8X16, BLOCK_16X8, BLOCK_16X16,
                                BLOCK_32X32, BLOCK_64X64, BLOCK_128X128, BLOCK_8X32,
                                BLOCK_32X8, BLOCK_16X64, BLOCK_64X16, BLOCK_64X128};
    for (bd = 8; bd <= 10; bd += 2) {
        for (it = 0; it < 300; it++) {
            if (it % 6 == 0)
                setup_frame(bd);
            setup_block(sizes[it % 12]);
            motion_mode = OBMC;
            commit_block(rr(0, 3), rr(0, 3));
            run_block("obmc");
        }
    }
}

static void test_compound(void)
{
    int bd, it, bs, idx, sign;
    static const int sizes[] = {BLOCK_8X8, BLOCK_8X16, BLOCK_16X8, BLOCK_16X16,
                                BLOCK_32X32, BLOCK_64X64, BLOCK_128X128, BLOCK_8X32,
                                BLOCK_32X8, BLOCK_16X64, BLOCK_64X16, BLOCK_32X64};
    for (bd = 8; bd <= 10; bd += 2) {
        for (it = 0; it < 400; it++) {
            if (it % 8 == 0)
                setup_frame(bd);
            setup_block(sizes[it % 12]);
            RefFrame[1] = rr(1, 7);
            if (RefFrame[1] == RefFrame[0])
                RefFrame[1] = 1 + (RefFrame[0] % 7);
            YMode = rr(NEAREST_NEARESTMV, NEW_NEWMV);
            switch (it % 3) {
            case 0:
                compound_type = COMPOUND_AVERAGE;
                break;
            case 1:
                compound_type = COMPOUND_DISTANCE;
                break;
            default:
                compound_type = COMPOUND_DIFFWTD;
                mask_type = (it >> 2) & 1;
                break;
            }
            commit_block(rr(0, 3), rr(0, 3));
            run_block("compound");
        }
        /* every wedge block size, wedge index and sign */
        setup_frame(bd);
        for (bs = BLOCK_8X8; bs < BLOCK_SIZES; bs++) {
            if (!Wedge_Bits[bs])
                continue;
            for (idx = 0; idx < 16; idx++) {
                for (sign = 0; sign < 2; sign++) {
                    if ((idx + sign) % 7 == 0)
                        setup_frame(bd);
                    setup_block(bs);
                    RefFrame[1] = 1 + (RefFrame[0] % 7);
                    YMode = NEW_NEWMV;
                    compound_type = COMPOUND_WEDGE;
                    wedge_index = idx;
                    wedge_sign = sign;
                    commit_block(rr(0, 3), rr(0, 3));
                    run_block("compound wedge");
                }
            }
        }
    }
}

static void test_interintra(void)
{
    int bd, bs, mode, wedge, idx;
    for (bd = 8; bd <= 10; bd += 2) {
        setup_frame(bd);
        for (bs = BLOCK_8X8; bs <= BLOCK_32X32; bs++) {
            for (mode = 0; mode < 4; mode++) {
                for (wedge = 0; wedge < 2; wedge++) {
                    for (idx = 0; idx < (wedge ? 16 : 3); idx++) {
                        if (idx % 5 == 0)
                            setup_frame(bd);
                        setup_block(bs);
                        RefFrame[1] = INTRA_FRAME;
                        YMode = rr(NEARESTMV, NEWMV);
                        interintra = 1;
                        interintra_mode = mode;
                        wedge_interintra = wedge;
                        wedge_index = idx;
                        wedge_sign = 0;
                        compound_type = wedge ? COMPOUND_WEDGE : COMPOUND_INTRA;
                        commit_block(rr(0, 3), rr(0, 3));
                        run_block("interintra");
                    }
                }
            }
        }
    }
}

static void test_intrabc(void)
{
    int bd, it;
    for (bd = 8; bd <= 10; bd += 2) {
        for (it = 0; it < 120; it++) {
            if (it % 10 == 0) {
                setup_frame(bd);
                random_grid(1);
            }
            setup_block(rr(0, BLOCK_SIZES - 1));
            use_intrabc = 1;
            RefFrame[0] = INTRA_FRAME;
            RefFrame[1] = NONE;
            YMode = DC_PRED;
            Mv[0][0] = rr(-64, 64) * 8;
            Mv[0][1] = rr(-64, 64) * 8;
            commit_block(BILINEAR, BILINEAR);
            run_block("intrabc");
        }
    }
}

static void test_errors(void)
{
    int st;
    setup_frame(8);
    setup_block(BLOCK_16X16);
    slot_present[ref_frame_idx[RefFrame[0] - LAST_FRAME]] = 0;
    commit_block(0, 0);
    sync_ctx();
    st = asm_predict_inter(0, MiCol * 4, MiRow * 4, 16, 16, MiRow, MiCol);
    CHECK(st == AV1_ESTATE, "empty reference slot: status %d", st);
    setup_frame(8);
    setup_block(BLOCK_16X16);
    {
        Frame *f = &FrameStore[ref_frame_idx[RefFrame[0] - LAST_FRAME]];
        f->UpscaledWidth = 2 * FrameWidth + 1; /* 2 * FrameWidth >= RefUpscaledWidth fails */
    }
    commit_block(0, 0);
    sync_ctx();
    st = asm_predict_inter(0, MiCol * 4, MiRow * 4, 16, 16, MiRow, MiCol);
    CHECK(st == AV1_EFORMAT, "oversized reference: status %d", st);
    setup_frame(8);
    setup_block(BLOCK_16X16);
    FrameStore[ref_frame_idx[RefFrame[0] - LAST_FRAME]].FrameHeight = (FrameHeight - 1) / 16;
    if (FrameStore[ref_frame_idx[RefFrame[0] - LAST_FRAME]].FrameHeight < 1)
        FrameStore[ref_frame_idx[RefFrame[0] - LAST_FRAME]].FrameHeight = 1;
    commit_block(0, 0);
    sync_ctx();
    st = asm_predict_inter(0, MiCol * 4, MiRow * 4, 16, 16, MiRow, MiCol);
    CHECK(st == AV1_EFORMAT, "undersized reference: status %d", st);
}

static void test_palette(void)
{
    int it, i, j;
    for (it = 0; it < 600; it++) {
        int bd = (it & 1) ? 10 : 8, plane, txSz, w, h, x, y, startX, startY, n;
        long a[10];
        if (it % 50 == 0)
            setup_frame(bd);
        BitDepth = bd;
        plane = it % 3;
        txSz = it % 19;
        w = Tx_Width[txSz];
        h = Tx_Height[txSz];
        x = rr(0, (64 - w) / 4);
        y = rr(0, (64 - h) / 4);
        startX = rr(0, cur_asm.stride[plane] - w);
        startY = rr(0, cur_asm.rows[plane] - h);
        n = rr(2, 8);
        for (i = 0; i < 8; i++) {
            palette_colors_y[i] = (int)(rnd() & ((1u << bd) - 1));
            palette_colors_u[i] = (int)(rnd() & ((1u << bd) - 1));
            palette_colors_v[i] = (int)(rnd() & ((1u << bd) - 1));
        }
        for (i = 0; i < 64; i++)
            for (j = 0; j < 64; j++) {
                ColorMapY[i][j] = (uint8_t)(rnd() % (uint32_t)n);
                ColorMapUV[i][j] = (uint8_t)(rnd() % (uint32_t)n);
            }
        frame_fill(&cur_asm);
        frame_copy(&cur_ref, &cur_asm);
        sync_ctx();
        a[0] = plane, a[1] = startX, a[2] = startY, a[3] = x, a[4] = y, a[5] = txSz;
        pred_call(ctx, av1_predict_palette, a);
        ref_predict_palette(plane, startX, startY, x, y, txSz);
        compare_frames("palette");
        cases_run++;
    }
}

static void test_cfl(void)
{
    static const int txs[] = {0, 1, 2, 3, 5, 6, 7, 8, 9, 10, 13, 14, 15, 16};
    int it;
    for (it = 0; it < 800; it++) {
        int bd = (it & 1) ? 10 : 8, plane = 1 + (it & 2) / 2, txSz = txs[it % 14];
        int w = Tx_Width[txSz], h = Tx_Height[txSz], startX, startY;
        long a[10];
        char t[96];
        if (it % 50 == 0)
            setup_frame(bd);
        BitDepth = bd;
        startX = rr(0, cur_asm.stride[1] - w - 1);
        startY = rr(0, cur_asm.rows[1] - h - 1);
        /* MaxLumaW/H: the luma extent actually decoded (may clip the block) */
        MaxLumaW = (rnd() & 1) ? 2 * (startX + w) : rr(2, 2 * (startX + w)) & ~1;
        MaxLumaH = (rnd() & 1) ? 2 * (startY + h) : rr(2, 2 * (startY + h)) & ~1;
        if (MaxLumaW < 2)
            MaxLumaW = 2;
        if (MaxLumaH < 2)
            MaxLumaH = 2;
        CflAlphaU = rr(-16, 16);
        CflAlphaV = rr(-16, 16);
        frame_fill(&cur_asm);
        frame_copy(&cur_ref, &cur_asm);
        sync_ctx();
        a[0] = plane, a[1] = startX, a[2] = startY, a[3] = txSz;
        pred_call(ctx, av1_predict_cfl, a);
        ref_predict_cfl(plane, startX, startY, txSz);
        snprintf(t, sizeof(t), "cfl plane=%d tx=%d bd=%d", plane, txSz, bd);
        compare_frames(t);
        {
            /* av1_cfl_luma_ac: the exported L - lumaAvg (row stride 32);
             * entries outside w x h must stay untouched. */
            static int32_t ac[33][32];
            int i, j;
            for (i = 0; i < 33; i++)
                for (j = 0; j < 32; j++)
                    ac[i][j] = 0x5a5a5a5a;
            a[0] = (long)(uintptr_t)ac, a[1] = startX, a[2] = startY, a[3] = txSz;
            pred_call(ctx, av1_cfl_luma_ac, a);
            for (i = 0; i < 33; i++)
                for (j = 0; j < 32; j++) {
                    int32_t want = (i < h && j < w) ? ref_luma_ac[i][j] : 0x5a5a5a5a;
                    CHECK(ac[i][j] == want, "%s: luma ac [%d][%d] asm %d ref %d", t, i, j,
                          ac[i][j], want);
                }
        }
        cases_run++;
    }
}

static void test_intra_driver(void)
{
    int it;
    for (it = 0; it < 3000; it++) {
        int bd = (it & 1) ? 10 : 8, plane, log2W, log2H, x, y, maxX, maxY;
        int hl, ha, har, hbl, mode, st_a, st_r, bs;
        char t[128];
        if (it % 100 == 0)
            setup_frame(bd);
        BitDepth = bd;
        bs = rr(0, BLOCK_SIZES - 1);
        setup_block(bs);
        is_inter = 0;
        plane = HasChroma ? it % 3 : 0;
        log2W = rr(2, 6);
        log2H = rr(2, 6);
        maxX = ((MiCols * MI_SIZE) >> (plane ? subsampling_x : 0)) - 1;
        maxY = ((MiRows * MI_SIZE) >> (plane ? subsampling_y : 0)) - 1;
        x = rr(0, maxX) & ~3;
        y = rr(0, maxY) & ~3;
        hl = x > 0 ? (int)(rnd() & 1) : 0;
        ha = y > 0 ? (int)(rnd() & 1) : 0;
        har = (int)(rnd() & 1);
        hbl = (int)(rnd() & 1);
        mode = rr(0, 12);
        AngleDeltaY = rr(-3, 3);
        AngleDeltaUV = rr(-3, 3);
        use_filter_intra = it % 4 == 0;
        filter_intra_mode = rr(0, 4);
        frame_fill(&cur_asm);
        frame_copy(&cur_ref, &cur_asm);
        sync_ctx();
        st_a = asm_predict_intra(plane, x, y, hl, ha, har, hbl, mode, log2W, log2H);
        st_r = ref_predict_intra(plane, x, y, hl, ha, har, hbl, mode, log2W, log2H);
        snprintf(t, sizeof(t), "intra plane=%d mode=%d %dx%d at (%d,%d) mi=(%d,%d) bd=%d", plane,
                 mode, 1 << log2W, 1 << log2H, x, y, MiRow, MiCol, bd);
        CHECK(st_a == AV1_OK && st_r == AV1_OK, "%s: status asm %d ref %d", t, st_a, st_r);
        compare_frames(t);
        cases_run++;
    }
}

int main(void)
{
    ctx = aligned_alloc(64, (AV1D_SIZE + 63) & ~(size_t)63);
    if (!ctx) {
        printf("out of memory\n");
        return 1;
    }
    memset(ctx, 0, AV1D_SIZE);
    BitDepth = 8;
    frame_alloc(&cur_asm, 400, 400);
    frame_alloc(&cur_ref, 400, 400);
    initialise_wedge_mask_table();

    /* every case runs on the scalar kernel table and, when the host has
     * AVX2, again on the AVX2 table (av1_select_kernels) */
    __builtin_cpu_init();
    int tables = __builtin_cpu_supports("avx2") ? 2 : 1;
    for (int t = 0; t < tables; t++) {
        av1_select_kernels(ctx + AV1D_kt, (uint32_t)t);
        test_intra_driver();
        test_palette();
        test_cfl();
        test_block_inter();
        test_global_warp();
        test_local_warp();
        test_obmc();
        test_compound();
        test_interintra();
        test_intrabc();
        test_errors();
    }

    CHECK(cov_usewarp[1] > 0 && cov_usewarp[2] > 0, "warp coverage local %ld global %ld",
          cov_usewarp[1], cov_usewarp[2]);
    CHECK(cov_global_invalid > 0, "no invalid global shear");
    CHECK(cov_local[0] > 0 && cov_local[1] > 0 && cov_local[2] > 0,
          "local warp coverage det0 %ld shear-invalid %ld valid %ld", cov_local[0],
          cov_local[1], cov_local[2]);
    CHECK(cov_scaled > 0, "no scaled reference prediction");
    CHECK(cov_filter[0] && cov_filter[1] && cov_filter[2] && cov_filter[3] &&
              cov_filter[4] && cov_filter[5],
          "filter coverage %ld %ld %ld %ld %ld %ld", cov_filter[0], cov_filter[1],
          cov_filter[2], cov_filter[3], cov_filter[4], cov_filter[5]);
    CHECK(cov_obmc_pred > 0, "no OBMC neighbour prediction");
    CHECK(cov_small_chroma > 0, "no 2xN / Nx2 chroma prediction");
    CHECK(cov_compound[0] && cov_compound[1] && cov_compound[2] && cov_compound[3] &&
              cov_compound[4],
          "compound coverage %ld %ld %ld %ld %ld", cov_compound[0], cov_compound[1],
          cov_compound[2], cov_compound[3], cov_compound[4]);
    CHECK(filter_type_hits[0] > 0 && filter_type_hits[1] > 0, "filterType coverage %d/%d",
          filter_type_hits[0], filter_type_hits[1]);

    if (failures) {
        printf("av1_pred_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_pred_test: %ld cases OK [inter calls %d, warp local %ld global %ld "
           "(global shear invalid %ld), local det0/invalid/valid %ld/%ld/%ld, scaled %ld, "
           "obmc preds %ld]\n",
           cases_run, calls_inter, cov_usewarp[1], cov_usewarp[2], cov_global_invalid,
           cov_local[0], cov_local[1], cov_local[2], cov_scaled, cov_obmc_pred);
    return 0;
}

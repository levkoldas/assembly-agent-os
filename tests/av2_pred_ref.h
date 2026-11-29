/* av2_pred_ref.h - independent C transcription of AV2 v1.0.0 section 7.13
 * (prediction processes) used as the bit-exact oracle of tests/av2_pred_test.c.
 *
 * Written directly from the specification pseudo-code with arbitrary-width
 * spec arithmetic modelled by 64-bit integers; it shares no code with
 * lib/media/av2_pred.asm.  Tables come from the committed generated table
 * file (parsed as text by the test) and the av2_tables.o shared tables.
 * Spec variables are file-scope globals under their spec names. */
#ifndef AV2_PRED_REF_H
#define AV2_PRED_REF_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef long long ll;

/* ------------------------------------------------------------ constants */
#define MI_SIZE 4
#define MI_SIZE_LOG2 2
#define ANGLE_STEP 3
#define IBP_WEIGHT_SIZE_LOG2 4
#define IBP_WEIGHT_SIZE 16
#define IBP_WEIGHT_MAX 128
#define IBP_WEIGHT_SHIFT 7
#define BLEND_WEIGHT_MAX 32
#define INTRA_EDGE_TAPS 5
#define DIV_LUT_BITS 7
#define DIV_LUT_PREC_BITS 9
#define WAIP_WH_RATIO_2_THRES 61
#define WAIP_WH_RATIO_4_THRES 73
#define WAIP_WH_RATIO_8_THRES 82
#define WAIP_WH_RATIO_16_THRES 86
#define SUBPEL_BITS 4
#define SUBPEL_MASK 15
#define SCALE_SUBPEL_BITS 10
#define REF_SCALE_SHIFT 14
#define FILTER_BITS 7
#define WARPEDMODEL_PREC_BITS 16
#define WARP_PARAM_REDUCE_BITS 6
#define WARPEDDIFF_PREC_BITS 10
#define WARPEDPIXEL_PREC_SHIFTS 64
#define EXT_WARP_TAPS 6
#define EXT_WARP_ROUND_BITS 10
#define WARPEDMODEL_TRANS_CLAMP (1 << 27)
#define LS_MV_MAX 256
#define MV_IN_USE_BITS 16
#define MV_LOW (-(1 << MV_IN_USE_BITS))
#define MV_UPP (1 << MV_IN_USE_BITS)
#define OPFL_GRAD_UNIT 16
#define OPFL_GRAD_UNIT_LOG2 4
#define MAX_LS_BITS 26
#define MV_REFINE_PREC_BITS 4
#define OPFL_MV_DELTA_LIMIT (1 << MV_REFINE_PREC_BITS)
#define MHCCP_BITS 16
#define DIV_PREC_BITS 14
#define DIV_PREC_BITS_POW2 8
#define DIV_SLOT_BITS 3
#define NUM_REF_SAM_CFL 8
#define MASK_MASTER_SIZE 128
#define WEDGE_BOUNDARY_SHARP 0
#define WEDGE_BOUNDARY_SMOOTH 1
#define CWP_EQUAL 8
#define INT32MIN (-2147483647LL - 1)
#define INT32MAX 2147483647LL

enum { DC_PRED, V_PRED, H_PRED, D45_PRED, D135_PRED, D113_PRED, D157_PRED, D203_PRED, D67_PRED,
       SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED, PAETH_PRED, UV_CFL_PRED };
enum { NEARMV = 14, GLOBALMV = 15, NEWMV = 16, NEAR_NEARMV = 19, GLOBAL_GLOBALMV = 22, NEW_NEWMV = 23,
       JOINT_NEWMV = 24 };
enum { TIP_FRAME = 7, INTRA_FRAME = 8, NONE = -1 };
enum { EIGHTTAP, EIGHTTAP_SMOOTH, EIGHTTAP_SHARP, BILINEAR };
enum { SIMPLE = 0, LOCALWARP = 2, DELTAWARP = 3, EXTENDWARP = 4 };
enum { IDENTITY = 0 };
enum { COMPOUND_WEDGE, COMPOUND_DIFFWTD, COMPOUND_AVERAGE, COMPOUND_INTRA };
enum { II_DC_PRED, II_V_PRED, II_H_PRED, II_SMOOTH_PRED };
enum { CFL_EXPLICIT, CFL_DERIVED_ALPHA, CFL_MULTI };
enum { REFINE_NONE = 0 };
enum { TIP_FRAME_AS_OUTPUT = 2 };
enum { SHARED_PART = 0 };
enum { BLOCK_8X8 = 3, BLOCK_16X16 = 6, BLOCK_64X64 = 12, BLOCK_SIZES = 29 };
#define TX_INVALID 255

/* ------------------------------------------------------------ tables */
/* generated table file (lib/media/av2_pred_tables.inc), loaded by the test */
extern int16_t Dip_Weights[6][64][11];
extern int16_t Dr_Interp_Filter[32][4];
extern int Mrl_Index_To_Delta[4];
extern int Ibp_Weights[5][16];
extern int Intra_Edge_Kernel[3][5];
extern int Refinemv_Neighbors[24][2];
extern int Subpel_Filters[6][16][8];
extern int Warped_Filters[449][8];
extern int Ext_Warped_Filters[65][6];
extern int Wedge_Cos_Lut[20], Wedge_Sin_Lut[20];
extern int Pos_Dist_2_Bld_Weight[32], Neg_Dist_2_Bld_Weight[32];
extern int Wedge_Codebook[68][3];
extern int Ii_Weights_1d[128];
extern int Cfl_Filters_420[3][3][3], Cfl_Filters_422[3][3];
extern int Division_Pow2_W[8], Division_Pow2_O[8], Division_Pow2_B[8];
static const int Tip_Weighting_Factor[8] = {8, 12, 16, 18, 20, 4, 6, -4};
/* av2_tables.o */
extern const uint8_t av2_mi_width_log2[], av2_mi_height_log2[], av2_num_4x4_blocks_wide[],
    av2_num_4x4_blocks_high[], av_mode_to_angle[], av2_tx_width[], av2_tx_height[], av2_wedge_bits[];
extern const uint16_t av2_dr_intra_derivative[], av2_div_lut[];
#define Mi_Width_Log2 av2_mi_width_log2
#define Mi_Height_Log2 av2_mi_height_log2
#define Num_4x4_Blocks_Wide av2_num_4x4_blocks_wide
#define Num_4x4_Blocks_High av2_num_4x4_blocks_high
#define Mode_To_Angle av_mode_to_angle
#define Dr_Intra_Derivative av2_dr_intra_derivative
#define Div_Lut av2_div_lut
#define Tx_Width av2_tx_width
#define Tx_Height av2_tx_height
#define Wedge_Bits av2_wedge_bits
#define Block_Width(b) (4 * Num_4x4_Blocks_Wide[b])
#define Block_Height(b) (4 * Num_4x4_Blocks_High[b])

/* ------------------------------------------------------------ state */
#define FMAX 320        /* luma plane allocation (samples, incl. padding) */
#define MIMAX (FMAX / 4)
#define NSLOTS 16

/* frames: [plane][row][col] with a fixed stride; chroma uses the top-left */
typedef struct { uint16_t p[3][FMAX * FMAX]; } RFrame;
#define PIX(f, plane, r, c) ((f)->p[plane][(r) * FMAX + (c)])

extern RFrame *CurrFrame;
extern RFrame *FrameStore[NSLOTS];
extern int BitDepth, SubsamplingX, SubsamplingY, MiCols, MiRows, MiColEnd, MiRowEnd, SbSize;
extern int MiRow, MiCol, MiSize, ChromaMiRow, ChromaMiCol, AvailU, AvailL, AvailUChroma, AvailLChroma;
extern int TreeType, is_inter, UVMode, YMode, cfl_index, cfl_ds_filter_index, mrl_index, mrl_sec_index;
extern int use_dip, dip_mode, dip_transpose, AngleDeltaY, AngleDeltaUV, enable_ibp, enable_intra_edge_filter;
extern int CflAlphaU, CflAlphaV, cfl_mh_dir, PlaneStart;
extern int palette_colors_y[8];
extern uint8_t ColorMapY[64][64];
extern int IntraPred[64][64];
/* per MI */
extern int YModes[MIMAX][MIMAX], UVSmooth[MIMAX][MIMAX], InterpFilters[MIMAX][MIMAX];
extern int MotionModes[MIMAX][MIMAX], MiSizes[2][MIMAX][MIMAX];
extern int RefFrames[MIMAX][MIMAX][2], Mvs[MIMAX][MIMAX][2][2], SubMvs[MIMAX][MIMAX][2][2];
extern int WarpParams[MIMAX][MIMAX][2][6];
extern int SubPuSize[2][MIMAX][MIMAX], SubPuRowBase[2][MIMAX][MIMAX], SubPuColBase[2][MIMAX][MIMAX];
/* frame header / reference state */
extern int FrameWidth, FrameHeight, FrameType, OrderHint, OrderHints[8], ref_frame_idx[8];
extern int RefMiCols[NSLOTS], RefMiRows[NSLOTS], RefFrameWidth[NSLOTS], RefFrameHeight[NSLOTS];
extern int GmType[8], gm_params[8][6], ClosestPast, ClosestFuture, NumPastRefs, NumFutureRefs;
extern int tip_global_wtd_index, opfl_refine_type, enable_tip_refinemv, enable_refinemv, TipInterpFilter;
extern int TipFrameMode, enable_imp_msk_bld, force_integer_mv;
/* block state */
extern int motion_mode, use_optflow, use_refinemv, use_bawp, use_bawp_chroma, explicit_bawp;
extern int explicit_bawp_scale, use_amvd, compound_type, wedge_sign, WedgeIndex, mask_type;
extern int interintra_mode, inter_intra, wedge_interintra, CwpIdx, use_intrabc, morph_pred;
extern int BlockMvs[2][2], LocalWarpParams[2][6], RefFrame[2], RefMvIdx;
extern int RefStackRowOffset[16], RefStackColOffset[16], ExtendDeltaRow, ExtendDeltaCol;
/* outputs shared with other modules */
extern int LumaUseOptflowRefinement;
extern int Mask[256][256];
extern int RefineMvs[64][64][2][2], MvDeltas[64][64][2][2];
extern int BawpAlpha;

/* functions of other modules (test-provided transcriptions / mocks) */
int ref_get_relative_dist(int a, int b);
int ref_is_scaled(int refFrame, int checkRestricted);
int ref_clamp_mv_row(int mvec);
int ref_clamp_mv_col(int mvec);
int ref_opfl_allowed_for_refs(int r0, int r1);
int ref_is_refinemv_allowed_reference(int r0, int r1);
int ref_is_switchable_refinemv(void);
int ref_is_thin_4xn_nx4_block(void);
void ref_get_tip_cand(int candRow, int candCol, int out[2][2]);
void ref_get_sub_block_warp_mv(const int *wp, int plane, int x, int y, int w, int h, int rnd, int mv[2]);
int ref_find_warp_samples(int ref, int cand[8][4]); /* returns NumSamples */

/* the processes under test */
void ref_predict_intra(int plane, int x, int y, int haveLeft, int haveAbove, int num4AboveRight,
                       int num4BelowLeft, int mode, int log2W, int log2H);
void ref_predict_inter(int plane, int x, int y, int w, int h, int candRow, int candCol,
                       int fromBuildTip, int sub8x8Inter);
void ref_predict_palette(int startX, int startY, int x, int y, int txSz);
void ref_predict_chroma_from_luma(int plane, int startX, int startY, int txSz);
void ref_wedge_mask(int w, int h);
void ref_intra_mode_variant_mask(int w, int h);
void ref_mask_blend(int plane, int dstX, int dstY, int w, int h);
void ref_reduce_warp_model(int *params);
void ref_get_warp_translation(const int *params, int refList, int *cx, int *cy);
int ref_setup_shear(const int *wp, int *alpha, int *beta, int *gamma, int *delta);
void ref_resolve_divisor(ll d, int *divShift, int *divFactor);

#endif

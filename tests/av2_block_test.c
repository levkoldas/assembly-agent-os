/* av2_block_test.c - host test of lib/media/av2_block*.asm (AV2 v1.0.0
 * spec 5.20 tile / partition / block / mode-info syntax and the 8.3.2 CDF
 * selection of every element it reads).
 *
 * Method.  A C model written from the spec text (sections 5.20, 6.19 and
 * 8.3.2, independent of the assembly) generates random valid syntax for
 * whole tiles under random intra and inter frame configurations: wherever
 * the syntax reads a symbol (S()) or literal (L(n) / NS(n)) the model picks
 * a random value (respecting the bitstream conformance requirements) and
 * records it together with the CDF row the 8.3.2 selection process chose
 * (byte offset in the CDF context) and the alphabet size N; the model adapts
 * its own CDF copy per 8.2.6.  The assembly then decodes the same tile with
 * a symbol source that replays the recorded values: av2_read_symbol checks
 * that the assembly passed exactly the recorded CDF row and N, applies the
 * 8.2.6 adaptation to the assembly's CDF row and returns the value;
 * av2_read_literal checks the bit count.  So every element's CDF selection,
 * the syntax control flow and every derived variable are compared.  The
 * per-block decoder state seen at compute_prediction(), the per-MI arrays,
 * contexts, banks, CDEF/CCSO/GDF/LR state and the whole CDF context are
 * compared with the model after every tile.  Coverage counters assert that
 * every syntax feature was exercised.
 *
 * The modules av2_block calls (mvpred, residual, prediction, frame layer)
 * are replaced here by deterministic test doubles used identically by the
 * model; get_mv_projection / reduce_warp_model / get_warp_translation /
 * get_relative_dist are transcribed from the spec (7.9.4, 7.13.3.23,
 * 5.18.3.1).
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_block_offsets.gen.h"

/* ---- spec constants (Table 3.1 / section 6 values) ---- */
enum {
    BLOCK_4X4 = 0, BLOCK_4X8, BLOCK_8X4, BLOCK_8X8, BLOCK_8X16, BLOCK_16X8,
    BLOCK_16X16, BLOCK_16X32, BLOCK_32X16, BLOCK_32X32, BLOCK_32X64,
    BLOCK_64X32, BLOCK_64X64, BLOCK_64X128, BLOCK_128X64, BLOCK_128X128,
    BLOCK_128X256, BLOCK_256X128, BLOCK_256X256, BLOCK_4X16, BLOCK_16X4,
    BLOCK_8X32, BLOCK_32X8, BLOCK_16X64, BLOCK_64X16, BLOCK_4X32, BLOCK_32X4,
    BLOCK_8X64, BLOCK_64X8, BLOCK_INVALID
};
enum { PARTITION_NONE, PARTITION_HORZ, PARTITION_VERT, PARTITION_HORZ_3,
       PARTITION_VERT_3, PARTITION_HORZ_4A, PARTITION_HORZ_4B,
       PARTITION_VERT_4A, PARTITION_VERT_4B, PARTITION_SPLIT };
enum { RECT_HORZ, RECT_VERT, RECT_INVALID };
enum { SHARED_PART, LUMA_PART, CHROMA_PART };
enum { INTRA_REGION, MIXED_REGION };
enum { BRU_INACTIVE, BRU_SUPPORT, BRU_ACTIVE };
enum { DC_PRED, V_PRED, H_PRED, D45_PRED, D135_PRED, D113_PRED, D157_PRED,
       D203_PRED, D67_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED,
       PAETH_PRED, UV_CFL_PRED };
enum { NEARMV = 14, GLOBALMV, NEWMV, WARPMV, WARP_NEWMV, NEAR_NEARMV,
       NEAR_NEWMV, NEW_NEARMV, GLOBAL_GLOBALMV, NEW_NEWMV, JOINT_NEWMV };
enum { SIMPLE, INTERINTRA, LOCALWARP, DELTAWARP, EXTENDWARP };
enum { COMPOUND_WEDGE, COMPOUND_DIFFWTD, COMPOUND_AVERAGE, COMPOUND_INTRA };
enum { EIGHTTAP, EIGHTTAP_SMOOTH, EIGHTTAP_SHARP, BILINEAR, SWITCHABLE };
enum { TX_4X4 = 0, TX_INVALID = 255 };
enum { TX_PARTITION_NONE, TX_PARTITION_SPLIT, TX_PARTITION_HORZ,
       TX_PARTITION_VERT, TX_PARTITION_HORZ4, TX_PARTITION_VERT4,
       TX_PARTITION_HORZ5, TX_PARTITION_VERT5 };
enum { RESTORE_NONE, RESTORE_PC_WIENER, RESTORE_WIENER_NONSEP,
       RESTORE_SWITCHABLE };
enum { REFINE_NONE, REFINE_SWITCHABLE, REFINE_ALL, REFINE_AUTO };
#define TIP_FRAME 7
#define INTRA_FRAME 8
#define NONE (-1)
#define CWP_EQUAL 8
#define MV_PRECISION_ONE_PEL 3
#define MV_PRECISION_TWO_PEL 2
#define MV_PRECISION_HALF_PEL 4
#define MV_PRECISION_QUARTER_PEL 5
#define MV_PRECISION_EIGHTH_PEL 6
#define MV_LOW (-(1 << 16))
#define MV_UPP (1 << 16)
#define SEG_LVL_ALT_Q 0
#define SEG_LVL_SKIP 1
#define SEG_LVL_GLOBALMV 2
#define SEG_LVL_MAX 3
#define MAX_SEGMENTS 16
#define TX_MODE_SELECT 2
#define SWITCH_FRAME 3
#define RESTRICTED_OH (-1)
#define LR_BANK_SIZE 4
#define WIENER_NS_CLASSES 16
#define WIENER_NS_CHROMA_COEFFS 18
#define MI_PAD 64
#define BANK_REFS_PER_FRAME 9

/* ---- tables from lib/media/av2_tables.asm (spec 9.2 / text tables) ---- */
extern const uint8_t av2_mi_width_log2[29], av2_mi_height_log2[29];
extern const uint8_t av2_num_4x4_blocks_wide[29], av2_num_4x4_blocks_high[29];
extern const uint8_t av2_size_group[29], av2_max_tx_size_rect[29];
extern const uint8_t av2_partition_subsize[10][29];
extern const uint8_t av2_h_partition_midsize[29];
extern const uint8_t av2_tx_width[25], av2_tx_height[25];
extern const uint8_t av2_wedge_bits[29];
extern const uint8_t av2_size_to_tx_part_group_lookup[29];
extern const uint8_t av2_size_to_tx_type_group_vert_and_horz[29];
extern const uint8_t av2_size_to_tx_type_group_vert_or_horz[29];
extern const int8_t av2_palette_color_context[9];
extern const uint8_t av2_palette_color_hash_multipliers[3];
extern const int8_t av2_para_adjustment_list[125][3];
extern const int8_t av2_wiener_ns_taps_min[2][18];
extern const uint8_t av2_wiener_ns_taps_k[2][18];
extern const uint8_t av2_wiener_ns_taps_present[2][4][18];

#define Num4W(b) ((int)av2_num_4x4_blocks_wide[b])
#define Num4H(b) ((int)av2_num_4x4_blocks_high[b])
#define BW(b) (Num4W(b) * 4)
#define BH(b) (Num4H(b) * 4)
#define MiWLog2(b) ((int)av2_mi_width_log2[b])
#define MiHLog2(b) ((int)av2_mi_height_log2[b])
#define Min(a, b) ((a) < (b) ? (a) : (b))
#define Max(a, b) ((a) > (b) ? (a) : (b))
static int Clip3(int lo, int hi, int v) { return v < lo ? lo : v > hi ? hi : v; }

/* ---- assembly under test ---- */
extern int av2_decode_tile(void);
/* av2_entropy.asm: the real symbol decoder / encoder.  The test wraps
 * av2_read_symbol / av2_read_literal (ld --wrap) to check every read
 * against the model's record before (in entropy mode) decoding it. */
extern int av2_init_symbol(void);
extern int av2_exit_symbol(void);
extern int av2_init_non_coeff_cdfs(void);
extern int av2_init_coeff_cdfs(void);
extern int __real_av2_read_symbol(void);
extern int __real_av2_read_literal(void);
extern void av2_se_init(void *se, void *buf, uint64_t cap, int disable);
extern void av2_se_symbol(void *se, uint16_t *row, int N, int sym);
extern void av2_se_literal(void *se, uint32_t v, int n);
extern int av2_se_finish(void *se);

/* call a decoder-internal routine: r15 = AV2D, rdi / rsi / rdx = a0..a2 */
static uint64_t call15(int (*fn)(void), void *c, uint64_t a0, uint64_t a1, uint64_t a2)
{
    uint64_t r;
    register uint64_t rdi __asm__("rdi") = a0;
    register uint64_t rsi __asm__("rsi") = a1;
    register uint64_t rdx __asm__("rdx") = a2;
    __asm__ volatile("mov %%rsp, %%r12\n\t"
                     "sub $128, %%rsp\n\t"
                     "and $-16, %%rsp\n\t"
                     "mov %4, %%r15\n\t"
                     "call *%5\n\t"
                     "mov %%r12, %%rsp\n\t"
                     : "=a"(r), "+r"(rdi), "+r"(rsi), "+r"(rdx)
                     : "r"(c), "r"(fn)
                     : "r12", "r15", "rcx", "r8", "r9", "r10", "r11",
                       "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7",
                       "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15",
                       "memory", "cc");
    return r;
}

/* ---- randomness ---- */
static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 11);
}
static int rndn(int n) { return (int)(rnd() % (uint32_t)n); }

/* ---- failures ---- */
static int failures;
#define FAIL(...)                                                              \
    do {                                                                       \
        failures++;                                                            \
        if (failures < 40)                                                     \
            fprintf(stderr, __VA_ARGS__);                                      \
    } while (0)

/* ======================================================================
 * 8.2.6 CDF adaptation (shared by model and replay)
 * ==================================================================== */
static int disable_cdf_update;
static int floor_log2(unsigned x) { int n = -1; while (x) { n++; x >>= 1; } return n; }
static void adapt_cdf(uint16_t *cdf, int N, int symbol)
{
    if (disable_cdf_update)
        return;
    int cnt = cdf[N];
    int ti = cnt > 31 ? 2 : cnt > 15 ? 1 : 0;
    int rate = 3 + ti + Min(floor_log2((unsigned)N), 2) +
               av2_para_adjustment_list[cdf[N - 1]][ti];
    for (int i = 0; i < N - 1; i++) {
        if (i < symbol)
            cdf[i] -= cdf[i] >> rate;
        else
            cdf[i] += ((1 << 15) - cdf[i]) >> rate;
    }
    cdf[N] += cdf[N] < 32;
}

/* ======================================================================
 * symbol event log (model -> replay)
 * ==================================================================== */
typedef struct { int kind, off, n, val; } Ev; /* kind 0 = S(), 1 = L(n) */
static Ev *evs;
static int nev, cap_ev, rd_ev;
static void push_ev(int kind, int off, int n, int val)
{
    if (nev == cap_ev) {
        cap_ev = cap_ev ? cap_ev * 2 : 4096;
        evs = realloc(evs, (size_t)cap_ev * sizeof(Ev));
    }
    evs[nev++] = (Ev){kind, off, n, val};
}

/* ======================================================================
 * frame configuration (frame / sequence header values the block syntax
 * reads) and the model state
 * ==================================================================== */
typedef struct {
    /* sequence */
    int SubX, SubY, NumPlanes, BitDepth, MaxQ;
    int enable_sdp, enable_extended_sdp, enable_ext_partitions,
        enable_uneven_4way_partitions, MaxPbAspectRatio;
    int enable_ext_seg, enable_dip, enable_mrls, enable_cfl_intra,
        enable_mhccp, enable_idtx_intra, enable_refmvbank, enable_bawp,
        enable_cwp, enable_refinemv, enable_tip_refinemv, enable_adaptive_mvd,
        enable_mvd_sign_derive, enable_flex_mvres, enable_masked_compound,
        enable_six_param_warp_delta, reduced_tx_part_set, enable_ccso;
    int lr_tools_disable[2][4];
    /* frame */
    int FrameIsIntra, FrameType, IsBridge, use_bru, bru_ref, SbSize;
    int MiRows, MiCols, FrameWidth, FrameHeight;
    int allow_intrabc, allow_screen_content_tools, force_integer_mv,
        max_bvp_drl_bits_minus_1, max_drl_bits_minus_1;
    int SegIdPreSkip, segmentation_enabled, segmentation_update_map,
        segmentation_temporal_update, LastActiveSegId, HasLosslessSegment;
    uint8_t FeatureEnabled[MAX_SEGMENTS][SEG_LVL_MAX];
    uint8_t LosslessArray[MAX_SEGMENTS];
    int delta_q_present, delta_q_res, base_q_idx, TxMode;
    int cdef_frame_enable, cdef_on_skip_txfm_frame_enable, CdefStrengths;
    int gdf_frame_enable, gdf_per_block, GdfBlkSize;
    int CcsoLumaSizeLog2, ccso_planes[3], sb_reuse_ccso[3];
    int FrameRestorationType[3], LoopRestorationSize[3], frame_filters_on[3];
    int FrameMvPrecision, UsePerBlockMvPrecision, skip_mode_present,
        reference_select, NumTotalRefs, NumSameRefCompound, TipFrameMode,
        SkipSegFrame, SkipModeFrame[2], allow_bawp, allow_warpmv_mode,
        opfl_refine_type, interpolation_filter, ClosestPast, ClosestFuture,
        FurthestFuture, NumPastRefs, NumFutureRefs, tip_global_wtd_index,
        OrderHint, OrderHintBits;
    int OrderHints[7], FrameDistance[7], GmType[7], ref_frame_idx[7];
    int RefFrameWidth[16], RefFrameHeight[16];
    int frame_enabled_motion_modes[5];
    int TileRows, TileCols, MiRowStarts[5], MiColStarts[5];
    int BruTileActive[16];
} Cfg;
static Cfg cfg;

/* ---- model per-MI record ---- */
typedef struct {
    int MiSizes[2], YModes, IntraJointModes, AngleDeltaYs, IsInters, SkipModes,
        Skips, SegmentIds, ChromaSegmentIds, PaletteSizes, MotionModes,
        InterpFilters, CompGroupIdxs, CwpIdxs, FscModes, UsesMrls, UsesAmvds,
        UseDip, UseMostProbablePrecisions, MvPrecisions, MorphPreds,
        TipSizes16x16, RegionTypes, UVCfls, UVSmooth, BruModes, IBCCoded,
        ChromaPartitionKnown, LumaPartitions, LumaTxSizes, LumaTxMiddle,
        LumaTxScanOrder, SubPuSize[2], RefFrames[2], LumaQIndex, ChromaQIndex,
        MiRowBase[2], MiColBase[2], MiRowStartGrid, MiColStartGrid,
        MiRowEndGrid, MiColEndGrid, SubPuRowBase[2], SubPuColBase[2];
    int Mvs[2][2], SubMvs[2][2], WarpParams[2][6], PaletteColors[8];
    int written; /* any field written by the model (compare scope) */
} MMI;

static int mstride, mrows; /* = AV2D.mi_stride / mi_rows_alloc */
static MMI *mmi;
static MMI *MIp(int r, int c) { return &mmi[(size_t)r * mstride + c]; }

/* above / left contexts, CDEF / GDF / CCSO / LR / segmentation */
static uint8_t *mAboveLevel[3], *mAboveDc[3], *mAboveMiSizes[2], *mAboveSegPred;
static uint8_t *mLeftLevel[3], *mLeftDc[3], *mLeftMiSizes[2], *mLeftSegPred;
static int8_t *mCdefIdx;
static int cdef_stride;
static uint8_t *mGdf, *mCcso, *mPrevSeg;
static int ccso_stride, ccso_plane_bytes;
typedef struct { int LrType; int w[18]; } MLRU;
static MLRU *mLr[3];
static int lr_stride;

/* ---- model spec variables ---- */
static int TileNum, MiRowStart, MiRowEnd, MiColStart, MiColEnd, BruTileActive;
/* first MI row of the superblock row being decoded: the left contexts of
 * the other rows are dead (never read before the next clear_left_context),
 * and av2_block.asm clears only this row's (compare_state) */
static int LeftRowStart;
static int CurrentQIndex, ReadDeltas, bru_mode;
static int MiRow, MiCol, MiSize, ChromaMiRow, ChromaMiCol, ChromaMiSize;
static int HasChroma, AvailU, AvailL, AvailUChroma, AvailLChroma;
static int PlaneStart, PlaneEnd, TreeType, RegionType, CflAllowedInSdp;
static int AllowExtraIBCRange, TopLumaHorz, TopLumaVert, TopLumaUnevenHorz,
    TopLumaUnevenVert, ChromaFollowsLuma;
static int IBCBufferValid[4], IBCBufferRow[4], IBCBufferCol[4],
    IBCBufferCurRow, IBCBufferCurCol;
static int WarpBankHits, RefMvBankHits, RefMvRemainHits, RefMvUnitHits;
static int RefMvBankSize[9], RefMvBankStart[9], RefMvBankParams[9][4][6];
static int WarpBankSize[9], WarpBankStart[9], WarpBankParams[9][4][6];
static int WienerNsPtr[3][16], WienerNsBankSize[3][16];
static int RefLrWienerNs[3][16][4][18];
static int NNum, NNumBuf, NPos[2][2], NPosBuf[2][2], NRefFrame[2][2],
    NIntra[2], NSingle[2];
static int bw4_, bh4_;
static int model_fail, model_abort; /* non-conforming block vector chosen */
static int allow_local_intrabc, allow_global_intrabc;
static int use_intrabc, skip_flag, skip_mode, segment_id, Lossless, is_inter;
static int RefFrame[2], YMode, UVMode, AngleDeltaY, AngleDeltaUV,
    IntraJointMode;
static int mrl_index, mrl_sec_index, use_dip, dip_mode, dip_transpose,
    fsc_mode, use_dpcm_y, use_dpcm_uv, dpcm_mode_y, dpcm_mode_uv;
static int PaletteSizeY, palette_colors_y[8], ColorMapY[64][64];
static int MvPrecision, use_most_probable_precision, CwpIdx, motion_mode;
static int use_bawp, explicit_bawp, explicit_bawp_scale, use_bawp_chroma;
static int use_amvd, use_optflow, use_refinemv, DecidedAgainstRefinemv;
static int warpmv_with_mvd, compound_type, comp_group_idx, interp_filter;
static int morph_pred, inter_intra, interintra_mode, wedge_interintra,
    wedge_sign, mask_type, WedgeIndex, jmvd_scale_mode, IsAdaptiveMvd,
    DeriveWrl, RefMvIdx, RefMvIdx0, RefMvIdx1, RefWarpIdx, intrabc_mode;
static int BlockMvs[2][2], LocalWarpParams[2][6], TxSize, is_cfl;
static int LumaUseOptflowRefinement;
static int prevUL, prevU, prevL, seg_id_ext_flag;
static int AllowedMotionModes[5];
static int RefStack0Mvs[6][2], RefStack1Mvs[6][2];
static int MvCtx, PaletteCache[16], ColorOrder[8], ColorContextHash;
static uint16_t *mcdf; /* model CDF context */

/* mvpred double outputs */
static int NumMvFound, NewMvContext, RefStackMv[6][2][2], RefStackCwp[6],
    GlobalMvs[2][2], WarpMvCount, WarpSampleFound[2], WarpParamStack[4][6];

/* ---- model symbol readers ---- */
static int S_pick(int off, int N, int v)
{
    if (v < 0 || v >= N) {
        fprintf(stderr, "model picked %d of %d\n", v, N);
        exit(2);
    }
    push_ev(0, off, N, v);
    adapt_cdf((uint16_t *)((uint8_t *)mcdf + off), N, v);
    return v;
}
static int S(int off, int N) { return S_pick(off, N, rndn(N)); }
static int L_pick(int n, int v) { push_ev(1, 0, n, v); return v; }
static int L(int n) { return L_pick(n, n ? (int)(rnd() & ((1u << n) - 1)) : 0); }
static int NSm(int n) /* 4.11.13 */
{
    int w = floor_log2((unsigned)n) + 1;
    int m = (1 << w) - n;
    int v = L(w - 1);
    if (v < m)
        return v;
    int extra = L(1);
    return (v << 1) - m + extra;
}

/* ======================================================================
 * test doubles of the other modules (deterministic, shared by model and
 * assembly replay) and spec transcriptions of leaf processes
 * ==================================================================== */
static uint32_t hash4(uint32_t a, uint32_t b, uint32_t c, uint32_t d)
{
    uint64_t h = 0x243F6A8885A308D3ull;
    uint32_t v[4] = {a, b, c, d};
    for (int i = 0; i < 4; i++) {
        h ^= v[i];
        h *= 0x100000001B3ull;
        h ^= h >> 29;
    }
    return (uint32_t)h;
}
static int rel_dist(int a, int b) /* 5.18.3.1 get_relative_dist */
{
    int bits = cfg.OrderHintBits;
    int diff = a - b, m = 1 << (bits - 1);
    diff = (diff & (m - 1)) - (diff & m);
    return diff;
}
static int frame_seed;
/* find_mv_stack double: fills the 7.12.2 outputs from a hash */
static void dbl_find_mv_stack(int isCompound, int mirow, int micol, int r0,
                              int r1, int ib)
{
    uint32_t h = hash4((uint32_t)mirow, (uint32_t)micol,
                       (uint32_t)(r0 + 16 * (r1 + 2) + 512 * isCompound + 4096 * ib),
                       (uint32_t)frame_seed);
    NumMvFound = (int)(h % 7);
    for (int i = 0; i < 6; i++)
        for (int l = 0; l < 2; l++)
            for (int k = 0; k < 2; k++) {
                uint32_t g = hash4(h, (uint32_t)i, (uint32_t)l, (uint32_t)k);
                int v = (int)(g % 2048) - 1024;
                if ((g >> 20) % 16 == 0)
                    v = (int)(g % 131000) - 65500; /* large vectors */
                if (ib) /* block vectors: up / left, integer pel */
                    v = k ? -32 * (int)(1 + (g >> 8) % 12) : -32 * (int)((g >> 8) % 3);
                RefStackMv[i][l][k] = v;
            }
    static const int cw[5] = {8, 12, 4, 10, 6};
    for (int i = 0; i < 6; i++)
        RefStackCwp[i] = cw[hash4(h, 77, (uint32_t)i, 0) % 5];
    for (int l = 0; l < 2; l++)
        for (int k = 0; k < 2; k++)
            GlobalMvs[l][k] = (int)(hash4(h, 99, (uint32_t)l, (uint32_t)k) % 512) - 256;
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 6; j++) {
            int v = (int)(hash4(h, 55, (uint32_t)i, (uint32_t)j) % 4096) - 2048;
            if (j == 2 || j == 5)
                v += 1 << 16;
            WarpParamStack[i][j] = v;
        }
}
static void dbl_find_mode_ctx(int isCompound, int mirow, int micol, int r0, int r1)
{
    uint32_t h = hash4((uint32_t)mirow, (uint32_t)micol,
                       (uint32_t)(r0 + 16 * (r1 + 2) + 512 * isCompound), 0xC0FFEE);
    NewMvContext = (int)(h % 5);
    WarpMvCount = (int)((h >> 8) % 5);
    WarpSampleFound[0] = (int)((h >> 12) & 1);
    WarpSampleFound[1] = (int)((h >> 13) & 1);
}
static uint64_t pack_mv(int row, int col)
{
    return (uint32_t)row | ((uint64_t)(uint32_t)col << 32);
}
static int Round2Signed(int64_t x, int n)
{
    if (n == 0)
        return (int)x;
    if (x >= 0)
        return (int)((x + ((int64_t)1 << (n - 1))) >> n);
    return (int)-((-x + ((int64_t)1 << (n - 1))) >> n);
}
static const int Div_Mult[32] = {
    0, 16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638,
    1489, 1365, 1260, 1170, 1092, 1024, 963, 910, 862, 819, 780,
    744, 712, 682, 655, 630, 606, 585, 564, 546, 528};
static void get_mv_projection(const int mv[2], int num, int den, int out[2])
{
    int cd = Min(31, den), cn = Clip3(-31, 31, num);
    for (int i = 0; i < 2; i++)
        out[i] = Clip3(MV_LOW + 1, MV_UPP - 1,
                       Round2Signed((int64_t)mv[i] * cn * Div_Mult[cd], 14));
}
static void reduce_warp_model(int p[6])
{
    int maxV = (1 << 15) - (1 << 6), minV = -maxV;
    for (int i = 2; i < 6; i++) {
        int off = (i == 2 || i == 5) ? (1 << 16) : 0;
        int cl = Clip3(minV, maxV, p[i] - off);
        p[i] = (Round2Signed(cl, 6) << 6) + off;
    }
}
static void get_warp_translation(const int p[6], int refList, int mirow,
                                 int micol, int misize, int bmv[2][2],
                                 int *cx, int *cy)
{
    int w4 = Num4W(misize), h4 = Num4H(misize);
    int64_t midY = mirow * 4 + h4 * 2 - 1, midX = micol * 4 + w4 * 2 - 1;
    int64_t vx = (int64_t)bmv[refList][1] * (1 << 13) -
                 (midX * (p[2] - (1 << 16)) + midY * p[3]);
    int64_t vy = (int64_t)bmv[refList][0] * (1 << 13) -
                 (midX * p[4] + midY * (p[5] - (1 << 16)));
    int64_t lo = -(1 << 27), hi = (1 << 27) - (1 << 6);
    *cx = (int)(vx < lo ? lo : vx > hi ? hi : vx);
    *cy = (int)(vy < lo ? lo : vy > hi ? hi : vy);
}
static uint64_t dbl_warp_mv(const int *p, int precision, int mirow, int micol)
{
    uint32_t h = hash4((uint32_t)p[0], (uint32_t)p[3], (uint32_t)precision,
                       (uint32_t)(mirow * 4096 + micol));
    return pack_mv((int)(h % 4000) - 2000, (int)((h >> 12) % 4000) - 2000);
}

/* motion field storage log (decode_block's mvMethod choice) */
typedef struct { int r, c, b, m; } MfEv;
static MfEv mfm[1 << 16], mfa[1 << 16];
static int nmfm, nmfa;

/* ======================================================================
 * model: 8.3.2 CDF selection (byte offsets in the CDF context)
 * ==================================================================== */
#define ROW(name, idx, n) ((int)CDF_##name + (idx) * ((n) + 1) * 2)

static int is_inside(int r, int c)
{
    return c >= MiColStart && c < MiColEnd && r >= MiRowStart && r < MiRowEnd;
}
static int is_inter_ref_frame(int r) { return r != INTRA_FRAME && r != NONE; }
static int is_directional_mode(int m) { return m >= V_PRED && m <= D67_PRED; }
static int get_joint_mode(int dir)
{
    int mvRow, mvCol;
    if (dir) {
        mvRow = MiRow - 1;
        mvCol = MiCol + Num4W(MiSize) - 1;
    } else {
        mvCol = MiCol - 1;
        mvRow = MiRow + Num4H(MiSize) - 1;
    }
    if (is_inside(mvRow, mvCol))
        return MIp(mvRow, mvCol)->IntraJointModes;
    return DC_PRED;
}
static MMI *NP(int n) { return MIp(NPos[n][0], NPos[n][1]); }
static MMI *NPB(int n) { return MIp(NPosBuf[n][0], NPosBuf[n][1]); }

static const int Fsc_Bsize_Groups[29] = {0, 1, 1, 2, 3, 3, 4, 5, 5, 5, 6, 6, 6, 6, 6, 6,
                                         6, 6, 6, 3, 3, 4, 4, 6, 6, 4, 4, 6, 6};
static const int Partition_Size_Adjust[29] = {0, 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 5,
                                              6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0, 0, 0, 0};
static const int Partition_Size_Adjust_Rect_Type[29] = {
    0, 0, 0, 0, 1, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 13, 14, 13, 14, 0, 0, 0, 0};

static int split_ctx(int r, int c, int bSize, const int *adj)
{
    int bsw = Max(MiWLog2(bSize), 1), bsh = Max(MiHLog2(bSize), 1);
    int ctx1 = MiHLog2(mLeftMiSizes[PlaneStart][r]) < bsh;
    int ctx2 = MiWLog2(mAboveMiSizes[PlaneStart][c]) < bsw;
    return adj[bSize] * 4 + ctx1 * 2 + ctx2;
}
static int ext_ctx(int r, int c, int bSize, int rectType)
{
    int ctx1, ctx2;
    if (rectType == RECT_HORZ) {
        int bsh = Max(MiHLog2(bSize) - 1, 1);
        ctx1 = MiHLog2(mLeftMiSizes[PlaneStart][r]) < bsh;
        ctx2 = MiHLog2(mLeftMiSizes[PlaneStart][r + (Num4H(bSize) >> 1)]) < bsh;
    } else {
        int bsw = Max(MiWLog2(bSize) - 1, 1);
        ctx1 = MiWLog2(mAboveMiSizes[PlaneStart][c]) < bsw;
        ctx2 = MiWLog2(mAboveMiSizes[PlaneStart][c + (Num4W(bSize) >> 1)]) < bsw;
    }
    return Partition_Size_Adjust[bSize] * 4 + ctx1 * 2 + ctx2;
}
static int seg_ctx(void)
{
    if (prevUL < 0)
        return 0;
    if (prevUL == prevU && prevUL == prevL)
        return 2;
    if (prevUL == prevU || prevUL == prevL || prevU == prevL)
        return 1;
    return 0;
}
static int check_backward(int rf)
{
    if (rf == TIP_FRAME)
        return 1;
    return is_inter_ref_frame(rf) && cfg.FrameDistance[rf] < 0;
}
static int count_refs(int ft)
{
    int c = 0;
    for (int n = 0; n < NNumBuf; n++)
        for (int l = 0; l < 2; l++)
            if (NRefFrame[n][l] == ft)
                c++;
    return c;
}
static int ref_ctx(int ref)
{
    int t = count_refs(ref), nx = 0;
    for (int i = ref + 1; i < cfg.NumTotalRefs; i++)
        nx += count_refs(i);
    return t == nx ? 1 : t < nx ? 0 : 2;
}
static int is_same_side(void)
{
    int a = cfg.FrameDistance[RefFrame[0]], b = cfg.FrameDistance[RefFrame[1]];
    return (a < 0 && b < 0) || (a > 0 && b > 0);
}

/* ======================================================================
 * model: syntax (5.20)
 * ==================================================================== */

static int get_plane_residual_size(int subsize, int plane);
static void update_ibc_buffers(int miRow, int miCol);
static void decode_block(int r, int c, int subSize);
static void read_lr(int r, int c, int bSize);

static const int Subsampled_Size[29][2][2] = {
    {{BLOCK_4X4, BLOCK_4X4}, {BLOCK_4X4, BLOCK_4X4}},
    {{BLOCK_4X8, BLOCK_4X4}, {BLOCK_INVALID, BLOCK_4X4}},
    {{BLOCK_8X4, BLOCK_INVALID}, {BLOCK_4X4, BLOCK_4X4}},
    {{BLOCK_8X8, BLOCK_8X4}, {BLOCK_4X8, BLOCK_4X4}},
    {{BLOCK_8X16, BLOCK_8X8}, {BLOCK_4X16, BLOCK_4X8}},
    {{BLOCK_16X8, BLOCK_16X4}, {BLOCK_8X8, BLOCK_8X4}},
    {{BLOCK_16X16, BLOCK_16X8}, {BLOCK_8X16, BLOCK_8X8}},
    {{BLOCK_16X32, BLOCK_16X16}, {BLOCK_8X32, BLOCK_8X16}},
    {{BLOCK_32X16, BLOCK_32X8}, {BLOCK_16X16, BLOCK_16X8}},
    {{BLOCK_32X32, BLOCK_32X16}, {BLOCK_16X32, BLOCK_16X16}},
    {{BLOCK_32X64, BLOCK_32X32}, {BLOCK_16X64, BLOCK_16X32}},
    {{BLOCK_64X32, BLOCK_64X16}, {BLOCK_32X32, BLOCK_32X16}},
    {{BLOCK_64X64, BLOCK_64X32}, {BLOCK_32X64, BLOCK_32X32}},
    {{BLOCK_64X128, BLOCK_64X64}, {BLOCK_INVALID, BLOCK_32X64}},
    {{BLOCK_128X64, BLOCK_INVALID}, {BLOCK_64X64, BLOCK_64X32}},
    {{BLOCK_128X128, BLOCK_128X64}, {BLOCK_64X128, BLOCK_64X64}},
    {{BLOCK_128X256, BLOCK_128X128}, {BLOCK_INVALID, BLOCK_64X128}},
    {{BLOCK_256X128, BLOCK_INVALID}, {BLOCK_128X128, BLOCK_128X64}},
    {{BLOCK_256X256, BLOCK_256X128}, {BLOCK_128X256, BLOCK_128X128}},
    {{BLOCK_4X16, BLOCK_4X8}, {BLOCK_INVALID, BLOCK_4X8}},
    {{BLOCK_16X4, BLOCK_INVALID}, {BLOCK_8X4, BLOCK_8X4}},
    {{BLOCK_8X32, BLOCK_8X16}, {BLOCK_4X32, BLOCK_4X16}},
    {{BLOCK_32X8, BLOCK_32X4}, {BLOCK_16X8, BLOCK_16X4}},
    {{BLOCK_16X64, BLOCK_16X32}, {BLOCK_8X64, BLOCK_8X32}},
    {{BLOCK_64X16, BLOCK_64X8}, {BLOCK_32X16, BLOCK_32X8}},
    {{BLOCK_4X32, BLOCK_4X16}, {BLOCK_INVALID, BLOCK_4X16}},
    {{BLOCK_32X4, BLOCK_INVALID}, {BLOCK_16X4, BLOCK_16X4}},
    {{BLOCK_8X64, BLOCK_8X32}, {BLOCK_INVALID, BLOCK_4X32}},
    {{BLOCK_64X8, BLOCK_INVALID}, {BLOCK_32X8, BLOCK_32X4}}};
static int get_plane_residual_size(int subsize, int plane)
{
    int sx = plane > 0 ? cfg.SubX : 0, sy = plane > 0 ? cfg.SubY : 0;
    return Subsampled_Size[subsize][sx][sy];
}

/* coverage counters */
enum { CV_PART0 = 0, /* 10 partitions */
       CV_SDP = 10, CV_REGION_INTRA, CV_INTRABC, CV_DPCM_Y, CV_DPCM_UV,
       CV_YSECOND, CV_YOFFSET, CV_FSC, CV_MRL, CV_MRLSEC, CV_CFL, CV_UVIDX,
       CV_PALETTE, CV_PALCACHE, CV_PALDELTA, CV_IDROW1, CV_IDROW2, CV_DIP,
       CV_SEGREAD, CV_SEGPRED, CV_SEGEXT, CV_SKIPMODE, CV_DELTAQ, CV_DQSMALL,
       CV_LOSSLESS_TX, CV_TXPART, CV_TX2OR3, CV_TXHORZ5, CV_TXVERT5,
       CV_TXSPLIT, CV_TXCHUNK, CV_INTER, CV_TIP, CV_COMPOUND, CV_SAMEREF,
       CV_JOINT, CV_OPTFLOW, CV_AMVD, CV_WARPMV, CV_WARPNEW, CV_BAWP,
       CV_EXPBAWP, CV_BAWPCHROMA, CV_SECONDDRL, CV_EXTWARP, CV_LOCALWARP,
       CV_DELTAWARP, CV_SIXPARAM, CV_INTERINTRA, CV_WEDGEII, CV_WARPII,
       CV_REFINEMV, CV_DECIDEDAGAINST, CV_WEDGE, CV_DIFFWTD, CV_CWP,
       CV_INTERP, CV_PBPREC, CV_SIGNDERIVE, CV_SHELL2, CV_SHELLOTHER,
       CV_COLREM, CV_JMVD, CV_CDEF, CV_CDEFIDX, CV_CCSO, CV_GDF, CV_LRWNS,
       CV_LRPC, CV_LRFLEX, CV_WNSNEW, CV_WNSSYM, CV_BRU, CV_BRUINACTIVE,
       CV_MORPH, CV_SKIPSEG, CV_IBCPREC, CV_EXTSDP_CHROMA, CV_REFINE_ALL,
       CV_MF1, CV_MF2, CV_ENTROPY, CV_IBCVALID, CV_IBCFAIL, CV_COUNT };
static long cov[CV_COUNT];
static const char *const cov_names[CV_COUNT] = {
    "PARTITION_NONE", "PARTITION_HORZ", "PARTITION_VERT", "PARTITION_HORZ_3", "PARTITION_VERT_3",
    "PARTITION_HORZ_4A", "PARTITION_HORZ_4B", "PARTITION_VERT_4A", "PARTITION_VERT_4B", "PARTITION_SPLIT",
    "SDP",
    "REGION_INTRA",
    "INTRABC",
    "DPCM_Y",
    "DPCM_UV",
    "YSECOND",
    "YOFFSET",
    "FSC",
    "MRL",
    "MRLSEC",
    "CFL",
    "UVIDX",
    "PALETTE",
    "PALCACHE",
    "PALDELTA",
    "IDROW1",
    "IDROW2",
    "DIP",
    "SEGREAD",
    "SEGPRED",
    "SEGEXT",
    "SKIPMODE",
    "DELTAQ",
    "DQSMALL",
    "LOSSLESS_TX",
    "TXPART",
    "TX2OR3",
    "TXHORZ5",
    "TXVERT5",
    "TXSPLIT",
    "TXCHUNK",
    "INTER",
    "TIP",
    "COMPOUND",
    "SAMEREF",
    "JOINT",
    "OPTFLOW",
    "AMVD",
    "WARPMV",
    "WARPNEW",
    "BAWP",
    "EXPBAWP",
    "BAWPCHROMA",
    "SECONDDRL",
    "EXTWARP",
    "LOCALWARP",
    "DELTAWARP",
    "SIXPARAM",
    "INTERINTRA",
    "WEDGEII",
    "WARPII",
    "REFINEMV",
    "DECIDEDAGAINST",
    "WEDGE",
    "DIFFWTD",
    "CWP",
    "INTERP",
    "PBPREC",
    "SIGNDERIVE",
    "SHELL2",
    "SHELLOTHER",
    "COLREM",
    "JMVD",
    "CDEF",
    "CDEFIDX",
    "CCSO",
    "GDF",
    "LRWNS",
    "LRPC",
    "LRFLEX",
    "WNSNEW",
    "WNSSYM",
    "BRU",
    "BRUINACTIVE",
    "MORPH",
    "SKIPSEG",
    "IBCPREC",
    "EXTSDP_CHROMA",
    "REFINE_ALL",
    "MF1",
    "MF2",
    "ENTROPY",
    "IBCVALID",
    "IBCFAIL",
};
static const char *cov_name(int i) { return cov_names[i]; }

/* ---- 5.20.2 tile level ---- */
static void clear_above_context(void)
{
    for (int i = 0; i < cfg.MiCols; i++) {
        for (int p = 0; p < 3; p++)
            mAboveDc[p][i] = mAboveLevel[p][i] = 0;
        mAboveSegPred[i] = 0;
    }
    int s4 = Num4W(cfg.SbSize), n = (cfg.MiCols + s4 - 1) / s4;
    for (int i = 0; i < n * s4; i++)
        mAboveMiSizes[0][i] = mAboveMiSizes[1][i] = BLOCK_256X256;
}
static void clear_left_context(void)
{
    for (int i = 0; i < cfg.MiRows; i++) {
        for (int p = 0; p < 3; p++)
            mLeftDc[p][i] = mLeftLevel[p][i] = 0;
        mLeftSegPred[i] = 0;
    }
    int s4 = Num4H(cfg.SbSize), n = (cfg.MiRows + s4 - 1) / s4;
    for (int i = 0; i < n * s4; i++)
        mLeftMiSizes[0][i] = mLeftMiSizes[1][i] = BLOCK_256X256;
    for (int r = 0; r < 7; r++)
        WarpBankSize[r] = WarpBankStart[r] = 0;
    for (int r = 0; r < 9; r++)
        RefMvBankSize[r] = RefMvBankStart[r] = 0;
}
static void clear_cdef(int r, int c)
{
    mCdefIdx[(r >> 4) * cdef_stride + (c >> 4)] = -1;
    int n = Num4W(cfg.SbSize) / 16;
    for (int i = 0; i < n; i++)
        for (int j = 0; j < n; j++)
            mCdefIdx[((r + i * 16) >> 4) * cdef_stride + ((c + j * 16) >> 4)] = -1;
}
static uint8_t mBlockDecoded[3][66][130];
static void clear_block_decoded_flags(int r, int c, int s4)
{
    for (int p = 0; p < cfg.NumPlanes; p++) {
        int sx = p ? cfg.SubX : 0, sy = p ? cfg.SubY : 0;
        int sbW4 = (MiColEnd - c) >> sx, sbH4 = (MiRowEnd - r) >> sy;
        for (int y = -1; y <= (s4 >> sy); y++)
            for (int x = -1; x <= ((2 * s4) >> sx); x++) {
                int v = 0;
                if (y < 0 && x < sbW4)
                    v = 1;
                else if (x < 0 && y < sbH4)
                    v = 1;
                mBlockDecoded[p][y + 1][x + 1] = (uint8_t)v;
            }
        mBlockDecoded[p][(s4 >> sy) + 1][0] = 0;
    }
}
static int params_equal(const int *a, const int *b)
{
    for (int i = 2; i < 6; i++)
        if (a[i] != b[i])
            return 0;
    return 1;
}
static void update_warp_param_bank(const int rf[2], int params[2][6], int fromAbove)
{
    int isC = is_inter_ref_frame(rf[1]) && !fromAbove;
    for (int rl = 0; rl < 1 + isC; rl++) {
        if (WarpBankHits >= 64)
            return;
        WarpBankHits++;
        int ref = rf[rl], found = -1, count = WarpBankSize[ref], start = WarpBankStart[ref], idx = 0;
        for (int i = 0; i < count; i++) {
            idx = (start + i) % 4;
            if (params_equal(WarpBankParams[ref][idx], params[rl])) {
                found = i;
                break;
            }
        }
        if (found >= 0) {
            int tmp[6];
            memcpy(tmp, WarpBankParams[ref][idx], sizeof tmp);
            for (int i = found; i < count - 1; i++)
                memcpy(WarpBankParams[ref][(start + i) % 4], WarpBankParams[ref][(start + i + 1) % 4], sizeof tmp);
            memcpy(WarpBankParams[ref][(start + count - 1) % 4], tmp, sizeof tmp);
        } else {
            memcpy(WarpBankParams[ref][(start + count) % 4], params[rl], sizeof(int) * 6);
            if (count < 4)
                WarpBankSize[ref] = count + 1;
            else
                WarpBankStart[ref] = (start + 1) % 4;
        }
    }
}
static int get_rmb_list_index(const int rf[2])
{
    if (!is_inter_ref_frame(rf[1]) && rf[0] <= 5)
        return rf[0];
    if (rf[0] == 0 && rf[1] == 0)
        return 6;
    if (rf[0] == 0 && rf[1] == 1)
        return 7;
    return 8;
}
static void update_ref_mv_count(void)
{
    if (TreeType != CHROMA_PART) {
        int s4 = Num4W(cfg.SbSize), u4 = s4 >> 3;
        int uc = Max(Num4W(MiSize) / u4, 1) * Max(Num4H(MiSize) / u4, 1);
        if (MiRow % s4 == 0 && MiCol % s4 == 0) {
            RefMvRemainHits = Max(uc, 4);
            RefMvUnitHits = 0;
        } else if (MiRow % u4 == 0 && MiCol % u4 == 0) {
            RefMvRemainHits += uc;
            RefMvUnitHits = 0;
        }
    }
}
static void update_ref_mv_bank(const int rf[2], int mvs[2][2], int cwp, int within)
{
    if (within) {
        update_ref_mv_count();
        if (RefMvRemainHits == 0 || RefMvUnitHits >= 16)
            return;
        RefMvRemainHits--;
        RefMvUnitHits++;
    }
    RefMvBankHits++;
    int r0 = rf[0], r1 = rf[1], isC = is_inter_ref_frame(r1);
    int ref = get_rmb_list_index(rf), p[6] = {0};
    p[0] = cwp;
    p[1] = isC ? r0 + (r1 + 1) * BANK_REFS_PER_FRAME : r0;
    p[2] = mvs[0][0];
    p[3] = mvs[0][1];
    if (isC) {
        p[4] = mvs[1][0];
        p[5] = mvs[1][1];
    }
    int found = -1, count = RefMvBankSize[ref], start = RefMvBankStart[ref], idx = 0;
    for (int i = 0; i < count; i++) {
        idx = (start + i) % 4;
        int eq = 1;
        for (int k = 1; k < 6; k++)
            if (RefMvBankParams[ref][idx][k] != p[k])
                eq = 0;
        if (eq) {
            found = i;
            break;
        }
    }
    if (found >= 0) {
        int tmp[6];
        memcpy(tmp, RefMvBankParams[ref][idx], sizeof tmp);
        for (int i = found; i < count - 1; i++)
            memcpy(RefMvBankParams[ref][(start + i) % 4], RefMvBankParams[ref][(start + i + 1) % 4], sizeof tmp);
        memcpy(RefMvBankParams[ref][(start + count - 1) % 4], tmp, sizeof tmp);
        return;
    }
    memcpy(RefMvBankParams[ref][(start + count) % 4], p, sizeof p);
    if (count < 4)
        RefMvBankSize[ref] = count + 1;
    else
        RefMvBankStart[ref] = (start + 1) % 4;
}
static void reset_refmv_bank(int r, int c, int s4, int topRow)
{
    WarpBankHits = RefMvBankHits = RefMvRemainHits = RefMvUnitHits = 0;
    if (cfg.FrameIsIntra || topRow)
        return;
    int rowHits = 0, candRow = r - 1, candCol = c;
    while (candCol < cfg.MiCols && candCol < c + s4 && rowHits < 4) {
        int c2 = (candCol >> 1) << 1;
        MMI *m = MIp(candRow, c2);
        if (m->IsInters) {
            rowHits++;
            update_ref_mv_bank(m->RefFrames, m->Mvs, m->CwpIdxs, 0);
            if (m->MotionModes >= LOCALWARP)
                update_warp_param_bank(m->RefFrames, m->WarpParams, 1);
        }
        candCol += Num4W(m->MiSizes[0]);
    }
}
static int ibc_buffer_index(int row, int col)
{
    if (cfg.SbSize == BLOCK_64X64)
        return col & 3;
    return (col & 1) | ((row & 1) << 1);
}
static void update_ibc_buffers(int miRow, int miCol)
{
    int br = miRow >> 4, bc = miCol >> 4;
    if (br != IBCBufferCurRow || bc != IBCBufferCurCol) {
        int k = ibc_buffer_index(IBCBufferCurRow, IBCBufferCurCol);
        IBCBufferRow[k] = IBCBufferCurRow;
        IBCBufferCol[k] = IBCBufferCurCol;
        IBCBufferValid[k] = 1;
        if (cfg.SbSize == BLOCK_64X64) {
            if (MIp(IBCBufferCurRow << 4, IBCBufferCurCol << 4)->BruModes == BRU_INACTIVE)
                for (int i = 0; i < 4; i++)
                    IBCBufferValid[i] = 0;
        }
        IBCBufferCurRow = br;
        IBCBufferCurCol = bc;
    }
}

/* ---- 5.20.3 partition ---- */
static int is_chroma_offset_for_subsize(int s)
{
    if (s == BLOCK_INVALID)
        return 0;
    if (cfg.SubY && MiHLog2(s) == 0)
        return 1;
    if (cfg.SubX && MiWLog2(s) == 0)
        return 1;
    return 0;
}
static int is_chroma_offset_for_partition(int p, int b)
{
    if (is_chroma_offset_for_subsize(av2_partition_subsize[p][b]))
        return 1;
    if (p == PARTITION_HORZ_3) {
        int mid = b == BLOCK_8X32 && cfg.SubX;
        if (!mid && is_chroma_offset_for_subsize(av2_h_partition_midsize[b]))
            return 1;
    }
    return 0;
}
static int rect_type_implied_by_bsize(int b)
{
    if (b == BLOCK_4X8 || b == BLOCK_64X128 || b == BLOCK_128X256 || b == BLOCK_4X16)
        return RECT_HORZ;
    if (b == BLOCK_8X4 || b == BLOCK_128X64 || b == BLOCK_256X128 || b == BLOCK_16X4)
        return RECT_VERT;
    if (TreeType == CHROMA_PART) {
        if (b == BLOCK_8X16 || b == BLOCK_8X32)
            return RECT_HORZ;
        if (b == BLOCK_16X8 || b == BLOCK_32X8)
            return RECT_VERT;
    }
    return RECT_INVALID;
}
static int is_ext_partition_allowed(int b, int rt)
{
    if (!cfg.enable_ext_partitions)
        return 0;
    return TreeType != CHROMA_PART || (rt == RECT_HORZ && BH(b) > 16 && BW(b) > 8) ||
           (rt == RECT_VERT && BW(b) > 16 && BH(b) > 8);
}
static int is_uneven_4way_partition_allowed(int b, int rt)
{
    if (!cfg.enable_uneven_4way_partitions)
        return 0;
    return TreeType != CHROMA_PART || (rt == RECT_HORZ && BH(b) == 64) ||
           (rt == RECT_VERT && BW(b) == 64);
}
static int block_coded(int r, int c) { return r < cfg.MiRows && c < cfg.MiCols; }
static int check_chroma(int b)
{
    if (get_plane_residual_size(b, 1) == BLOCK_INVALID)
        return 0;
    return TreeType == LUMA_PART && BW(b) >= 64 && BH(b) >= 64;
}
static int is_partition_allowed(int r, int c, int p, int b, int co, int hc, int np)
{
    int sub = av2_partition_subsize[p][b];
    if (sub == BLOCK_INVALID)
        return 0;
    if (!cfg.FrameIsIntra && RegionType == MIXED_REGION && sub == BLOCK_4X4)
        return 0;
    int rt = rect_type_implied_by_bsize(b);
    if (rt == RECT_VERT && (p == PARTITION_HORZ || p == PARTITION_HORZ_3 ||
                            p == PARTITION_HORZ_4A || p == PARTITION_HORZ_4B))
        return 0;
    if (rt == RECT_HORZ && (p == PARTITION_VERT || p == PARTITION_VERT_3 ||
                            p == PARTITION_VERT_4A || p == PARTITION_VERT_4B))
        return 0;
    int bw = BW(sub), bh = BH(sub);
    if (bw > bh * cfg.MaxPbAspectRatio || bh > bw * cfg.MaxPbAspectRatio) {
        if (p == PARTITION_NONE)
            return 0;
        if (bw >= bh * 8 || bh >= bw * 8)
            return 0;
    }
    int hw = Num4W(b) >> 1, hh = Num4H(b) >> 1;
    if (hc && TreeType != CHROMA_PART && !co)
        co = is_chroma_offset_for_partition(p, b);
    if ((hc && !co && TreeType != LUMA_PART) || check_chroma(b))
        if (get_plane_residual_size(sub, 1) == BLOCK_INVALID)
            return 0;
    if (p == PARTITION_HORZ_3) {
        if (!is_ext_partition_allowed(b, RECT_HORZ))
            return 0;
    } else if (p == PARTITION_VERT_3) {
        if (!is_ext_partition_allowed(b, RECT_VERT))
            return 0;
    } else if (p == PARTITION_HORZ_4A || p == PARTITION_HORZ_4B) {
        if (!is_ext_partition_allowed(b, RECT_HORZ) || !is_uneven_4way_partition_allowed(b, RECT_HORZ))
            return 0;
    } else if (p == PARTITION_VERT_4A || p == PARTITION_VERT_4B) {
        if (!is_ext_partition_allowed(b, RECT_VERT) || !is_uneven_4way_partition_allowed(b, RECT_VERT))
            return 0;
    } else if (p == PARTITION_NONE) {
        int hasRows = r + hh < cfg.MiRows, hasCols = c + hw < cfg.MiCols;
        if ((TreeType != CHROMA_PART || b != BLOCK_8X8) && (!hasRows || !hasCols))
            return 0;
    }
    if (hc && TreeType != LUMA_PART && np > 1 && co) {
        if (p == PARTITION_HORZ)
            return block_coded(r + hh, c);
        if (p == PARTITION_VERT)
            return block_coded(r, c + hw);
        if (p == PARTITION_HORZ_3)
            return block_coded(r + 3 * (hh >> 1), c);
        if (p == PARTITION_VERT_3)
            return block_coded(r, c + 3 * (hw >> 1));
        if (p == PARTITION_HORZ_4A || p == PARTITION_HORZ_4B)
            return block_coded(r + 7 * Num4H(sub), c);
        if (p == PARTITION_VERT_4A || p == PARTITION_VERT_4B)
            return block_coded(r, c + 7 * Num4W(sub));
    }
    return 1;
}
static int partition_implied(int r, int c, int b, int *part)
{
    *part = PARTITION_NONE;
    if (b == BLOCK_4X4 || b >= BLOCK_4X32)
        return 1;
    if (TreeType == CHROMA_PART && b == BLOCK_8X8)
        return 1;
    if (TreeType == CHROMA_PART && b == BLOCK_64X64 && MIp(r, c)->ChromaPartitionKnown) {
        *part = MIp(r, c)->LumaPartitions;
        return 1;
    }
    int nw = Num4W(b), nh = Num4H(b);
    int hasRows = r + (nh >> 1) < cfg.MiRows, hasCols = c + (nw >> 1) < cfg.MiCols;
    if (hasRows && hasCols)
        return 0;
    int ip = PARTITION_NONE;
    if (nw == nh)
        ip = hasRows ? PARTITION_VERT : PARTITION_HORZ;
    else if (nh > nw) {
        if (!hasRows)
            ip = PARTITION_HORZ;
        else if (nw >= 4 && !(c + (nw >> 2) < cfg.MiCols))
            ip = PARTITION_HORZ;
    } else {
        if (!hasCols)
            ip = PARTITION_VERT;
        else if (nh >= 4 && !(r + (nh >> 2) < cfg.MiRows))
            ip = PARTITION_VERT;
    }
    *part = ip;
    return ip != PARTITION_NONE;
}
static int read_partition(int r, int c, int b, int co, int hc)
{
    int part, allowed[10], num = 0;
    int implied = partition_implied(r, c, b, &part);
    for (int p = 0; p < 10; p++) {
        allowed[p] = is_partition_allowed(r, c, p, b, co, hc, cfg.NumPlanes);
        num += allowed[p];
    }
    if (num == 0) {
        allowed[PARTITION_NONE] = 1;
        num = 1;
    }
    if (implied && allowed[part])
        return part;
    if (num == 1)
        for (int p = 0; p < 10; p++)
            if (allowed[p])
                return p;
    if (bru_mode != BRU_ACTIVE)
        return PARTITION_NONE;
    if (allowed[PARTITION_NONE]) {
        if (!S(ROW(DoSplitCdf, PlaneStart * 64 + split_ctx(r, c, b, Partition_Size_Adjust), 2), 2))
            return PARTITION_NONE;
    }
    if (allowed[PARTITION_SPLIT]) {
        int bsw = MiWLog2(b), bsh = MiHLog2(b);
        int above = AvailU && MiWLog2(MIp(r - 1, c)->MiSizes[PlaneStart]) < bsw;
        int left = AvailL && MiHLog2(MIp(r, c - 1)->MiSizes[PlaneStart]) < bsh;
        int ctx = (b == BLOCK_256X256 ? 4 : 0) + left * 2 + above;
        if (S(ROW(DoSquareSplitCdf, PlaneStart * 8 + ctx, 2), 2))
            return PARTITION_SPLIT;
    }
    int rt = rect_type_implied_by_bsize(b);
    if (rt == RECT_INVALID) {
        int ah = allowed[1] || allowed[3] || allowed[5] || allowed[6];
        int av = allowed[2] || allowed[4] || allowed[7] || allowed[8];
        if (!ah)
            rt = RECT_VERT;
        else if (!av)
            rt = RECT_HORZ;
    }
    if (rt == RECT_INVALID)
        rt = S(ROW(RectTypeCdf, PlaneStart * 64 + split_ctx(r, c, b, Partition_Size_Adjust_Rect_Type), 2), 2);
    int ne, e3, e4;
    if (rt == RECT_HORZ) {
        ne = allowed[1];
        e3 = allowed[3];
        e4 = allowed[5] || allowed[6];
    } else {
        ne = allowed[2];
        e3 = allowed[4];
        e4 = allowed[7] || allowed[8];
    }
    int de, du = 0, ut = 0;
    if (ne && (e3 || e4))
        de = S(ROW(DoExtPartitionCdf, PlaneStart * 64 + ext_ctx(r, c, b, rt), 2), 2);
    else
        de = e3 || e4;
    if (de) {
        if (e3 && e4)
            du = S(ROW(DoUneven4wayPartitionCdf, PlaneStart * 64 + ext_ctx(r, c, b, rt), 2), 2);
        else
            du = e4;
        if (du)
            ut = L(1);
    }
    static const int tab[2][2][2][2] = {
        {{{PARTITION_HORZ, PARTITION_VERT}, {PARTITION_HORZ, PARTITION_VERT}},
         {{PARTITION_HORZ, PARTITION_VERT}, {PARTITION_HORZ, PARTITION_VERT}}},
        {{{PARTITION_HORZ_3, PARTITION_VERT_3}, {PARTITION_HORZ_3, PARTITION_VERT_3}},
         {{PARTITION_HORZ_4A, PARTITION_VERT_4A}, {PARTITION_HORZ_4B, PARTITION_VERT_4B}}}};
    return tab[de][du][ut][rt];
}
static int is_bsize_allowed_for_extended_sdp(int b, int p)
{
    int bw = BW(b), bh = BH(b);
    return bw <= 64 && bh <= 64 && bw >= 8 && bh >= 8 && p < PARTITION_HORZ_4A &&
           p != PARTITION_NONE;
}
static void decode_partition(int r, int c, int b, int parent, int co, int hc, int ext)
{
    if (model_abort)
        return;
    if (r >= cfg.MiRows || c >= cfg.MiCols) {
        for (int y = 0; y < Num4H(b); y++)
            for (int x = 0; x < Num4W(b); x++)
                MIp(r + y, c + x)->IBCCoded = 1;
        int wc = Max(1, BW(b) >> 6), hcn = Max(1, BH(b) >> 6);
        for (int cy = 0; cy < hcn; cy++)
            for (int cx = 0; cx < wc; cx++)
                update_ibc_buffers(r + (cy << 4), c + (cx << 4));
        return;
    }
    if (cfg.enable_sdp && TreeType == SHARED_PART && b == BLOCK_64X64 && cfg.FrameIsIntra) {
        cov[CV_SDP]++;
        TreeType = LUMA_PART;
        PlaneStart = 0;
        PlaneEnd = 1;
        decode_partition(r, c, BLOCK_64X64, parent, 0, 1, 0);
        if (model_abort)
            return;
        TreeType = CHROMA_PART;
        PlaneStart = 1;
        PlaneEnd = cfg.NumPlanes;
        decode_partition(r, c, BLOCK_64X64, parent, 0, 1, 0);
        TreeType = SHARED_PART;
        PlaneStart = 0;
        PlaneEnd = cfg.NumPlanes;
        return;
    }
    if (cfg.SbSize == b)
        read_lr(r, c, cfg.SbSize);
    AvailU = is_inside(r - 1, c);
    AvailL = is_inside(r, c - 1);
    int n4w = Num4W(b), hw = n4w >> 1, n4h = Num4H(b), hh = n4h >> 1;
    int partition = read_partition(r, c, b, co, hc);
    cov[CV_PART0 + partition]++;
    int sub = av2_partition_subsize[partition][b];
    int usingSdp = 0;
    if (b != cfg.SbSize && ext && TreeType == SHARED_PART &&
        is_bsize_allowed_for_extended_sdp(b, partition) && bru_mode == BRU_ACTIVE) {
        int ns = n4w * 4 * n4h * 4;
        int ctx = ns <= 128 ? 0 : ns <= 512 ? 1 : ns <= 1024 ? 2 : 3;
        if (S(ROW(RegionTypeCdf, ctx, 2), 2) == INTRA_REGION) {
            cov[CV_REGION_INTRA]++;
            TreeType = LUMA_PART;
            RegionType = INTRA_REGION;
            PlaneStart = 0;
            PlaneEnd = 1;
            usingSdp = 1;
        }
    }
    ext = ext && BW(sub) > 4 && BH(sub) > 4;
    if (partition == PARTITION_HORZ_3 || partition == PARTITION_VERT_3) {
        int s2 = av2_h_partition_midsize[b];
        ext = ext && BW(s2) > 4 && BH(s2) > 4;
    }
    if (cfg.SbSize == BLOCK_128X128) {
        if (b == BLOCK_128X128)
            AllowExtraIBCRange = partition == PARTITION_HORZ || partition == PARTITION_SPLIT;
    } else
        AllowExtraIBCRange = 0;
    if (cfg.FrameIsIntra) {
        if (TreeType == LUMA_PART && b == BLOCK_64X64) {
            TopLumaHorz = partition == PARTITION_HORZ || partition == PARTITION_HORZ_3;
            TopLumaVert = partition == PARTITION_VERT || partition == PARTITION_VERT_3;
            TopLumaUnevenHorz = partition == PARTITION_HORZ_4A || partition == PARTITION_HORZ_4B;
            TopLumaUnevenVert = partition == PARTITION_VERT_4A || partition == PARTITION_VERT_4B;
            ChromaFollowsLuma = partition == PARTITION_NONE || TopLumaHorz || TopLumaVert;
            MIp(r, c)->LumaPartitions = partition;
        }
        int th = partition == PARTITION_HORZ || partition == PARTITION_HORZ_3 ||
                 partition == PARTITION_HORZ_4A || partition == PARTITION_HORZ_4B;
        int tv = partition == PARTITION_VERT || partition == PARTITION_VERT_3 ||
                 partition == PARTITION_VERT_4A || partition == PARTITION_VERT_4B;
        if (TreeType == CHROMA_PART && b == BLOCK_64X64)
            CflAllowedInSdp = ChromaFollowsLuma || partition == PARTITION_NONE ||
                              ((TopLumaHorz || TopLumaUnevenHorz) && th) ||
                              ((TopLumaVert || TopLumaUnevenVert) && tv);
        if (TreeType == LUMA_PART && parent == BLOCK_64X64)
            if (partition == PARTITION_NONE || (TopLumaHorz && th) || (TopLumaVert && tv))
                ChromaFollowsLuma = 0;
    }
    if (!co && hc) {
        co = is_chroma_offset_for_partition(partition, b);
        ChromaMiRow = r;
        ChromaMiCol = c;
        ChromaMiSize = b;
    }
    int hnc = hc && !co;
    if (partition == PARTITION_NONE) {
        HasChroma = hc && cfg.NumPlanes > 1 && TreeType != LUMA_PART;
        decode_block(r, c, sub);
    } else if (partition == PARTITION_HORZ) {
        decode_partition(r, c, sub, b, co, hnc, ext);
        decode_partition(r + hh, c, sub, b, co, hc, ext);
    } else if (partition == PARTITION_VERT) {
        decode_partition(r, c, sub, b, co, hnc, ext);
        decode_partition(r, c + hw, sub, b, co, hc, ext);
    } else if (partition == PARTITION_HORZ_3) {
        decode_partition(r, c, sub, b, co, hnc, ext);
        int mid = b == BLOCK_8X32 && hc && cfg.SubX;
        if (mid) {
            ChromaMiRow = r + (hh >> 1);
            ChromaMiCol = c;
            ChromaMiSize = av2_partition_subsize[PARTITION_HORZ][b];
        }
        int ms = av2_h_partition_midsize[b];
        decode_partition(r + (hh >> 1), c, ms, b, co || mid, hc && !co && !mid, ext);
        decode_partition(r + (hh >> 1), c + hw, ms, b, co || mid, hnc, ext);
        decode_partition(r + 3 * (hh >> 1), c, sub, b, co, hc, ext);
    } else if (partition == PARTITION_SPLIT) {
        decode_partition(r, c, sub, b, 0, hc, ext);
        decode_partition(r, c + hw, sub, b, 0, hc, ext);
        decode_partition(r + hh, c, sub, b, 0, hc, ext);
        decode_partition(r + hh, c + hw, sub, b, 0, hc, ext);
    } else if (partition == PARTITION_VERT_3) {
        decode_partition(r, c, sub, b, co, hnc, ext);
        int mid = b == BLOCK_32X8 && hc && cfg.SubY;
        if (mid) {
            ChromaMiRow = r;
            ChromaMiCol = c + (hw >> 1);
            ChromaMiSize = av2_partition_subsize[PARTITION_VERT][b];
        }
        int ms = av2_h_partition_midsize[b];
        decode_partition(r, c + (hw >> 1), ms, b, co || mid, hc && !co && !mid, ext);
        decode_partition(r + hh, c + (hw >> 1), ms, b, co || mid, hnc, ext);
        decode_partition(r, c + 3 * (hw >> 1), sub, b, co, hc, ext);
    } else {
        int horz = partition == PARTITION_HORZ_4A || partition == PARTITION_HORZ_4B;
        int big = av2_partition_subsize[horz ? PARTITION_HORZ : PARTITION_VERT][b];
        int med = av2_partition_subsize[horz ? PARTITION_HORZ : PARTITION_VERT][big];
        int isA = partition == PARTITION_HORZ_4A || partition == PARTITION_VERT_4A;
        int q = (horz ? n4h : n4w) >> 3;
        int s2 = isA ? med : big, s3 = isA ? big : med, o3 = isA ? 3 : 5;
        decode_partition(r, c, sub, b, co, hnc, ext);
        if (horz) {
            decode_partition(r + q, c, s2, b, co, hnc, ext);
            decode_partition(r + o3 * q, c, s3, b, co, hnc, ext);
            decode_partition(r + 7 * q, c, sub, b, co, hc, ext);
        } else {
            decode_partition(r, c + q, s2, b, co, hnc, ext);
            decode_partition(r, c + o3 * q, s3, b, co, hnc, ext);
            decode_partition(r, c + 7 * q, sub, b, co, hc, ext);
        }
    }
    if (model_abort)
        return;
    if (cfg.FrameIsIntra && TreeType == LUMA_PART && b == BLOCK_64X64)
        MIp(r, c)->ChromaPartitionKnown = ChromaFollowsLuma;
    if (usingSdp) {
        cov[CV_EXTSDP_CHROMA]++;
        TreeType = CHROMA_PART;
        HasChroma = 1;
        PlaneStart = 1;
        PlaneEnd = cfg.NumPlanes;
        ChromaMiRow = r;
        ChromaMiCol = c;
        ChromaMiSize = b;
        AvailU = is_inside(r - 1, c);
        AvailL = is_inside(r, c - 1);
        decode_block(r, c, b);
        TreeType = SHARED_PART;
        PlaneStart = 0;
        PlaneEnd = cfg.NumPlanes;
        RegionType = MIXED_REGION;
    }
}

/* ---- per-block snapshot at compute_prediction( ) ---- */
typedef struct {
    int MiRow, MiCol, MiSize, ChromaMiRow, ChromaMiCol, ChromaMiSize, HasChroma;
    int AvailU, AvailL, AvailUChroma, AvailLChroma, PlaneStart, PlaneEnd,
        TreeType, RegionType, segment_id, Lossless, YMode, UVMode, AngleDeltaY,
        AngleDeltaUV, MrlIndex, PaletteSizeY, palette_colors_y[8],
        RefFrame[2], BlockMvs[2][2], RefMvIdx, CwpIdx, WedgeIndex,
        LocalWarpParams[6], TxSize, use_intrabc, use_dpcm_y, use_dpcm_uv,
        is_inter, skip_flag, fsc_mode, interintra_mode, compound_type,
        CflAllowedInSdp, skip_mode, motion_mode, inter_intra, wedge_interintra,
        wedge_sign, mask_type, use_bawp, explicit_bawp, explicit_bawp_scale,
        use_bawp_chroma, use_optflow, use_refinemv, use_amvd, interp_filter,
        morph_pred, use_dip, dip_mode, dip_transpose, mrl_sec_index,
        IntraJointMode, RefWarpIdx, warpmv_with_mvd, IsAdaptiveMvd,
        CurrentQIndex, MvPrecision, DecidedAgainstRefinemv, DeriveWrl,
        bru_mode, comp_group_idx, jmvd_scale_mode;
    int ColorMapY[64][64];
} Snap;
static Snap *snaps;
static int nsnap, cap_snap, rd_snap;
static void take_snap(void)
{
    if (nsnap == cap_snap) {
        cap_snap = cap_snap ? cap_snap * 2 : 1024;
        snaps = realloc(snaps, (size_t)cap_snap * sizeof(Snap));
    }
    Snap *s = &snaps[nsnap++];
    memset(s, 0, sizeof *s);
#define SN(x) s->x = x
    SN(MiRow); SN(MiCol); SN(MiSize); SN(ChromaMiRow); SN(ChromaMiCol);
    SN(ChromaMiSize); SN(HasChroma); SN(AvailU); SN(AvailL); SN(AvailUChroma);
    SN(AvailLChroma); SN(PlaneStart); SN(PlaneEnd); SN(TreeType); SN(RegionType);
    SN(segment_id); SN(Lossless); SN(YMode); SN(UVMode); SN(AngleDeltaY);
    SN(AngleDeltaUV); s->MrlIndex = mrl_index; SN(PaletteSizeY);
    memcpy(s->palette_colors_y, palette_colors_y, sizeof palette_colors_y);
    SN(RefFrame[0]); SN(RefFrame[1]);
    memcpy(s->BlockMvs, BlockMvs, sizeof BlockMvs); SN(RefMvIdx); SN(CwpIdx);
    SN(WedgeIndex); memcpy(s->LocalWarpParams, LocalWarpParams[0], 24);
    SN(TxSize); SN(use_intrabc); SN(use_dpcm_y); SN(use_dpcm_uv); SN(is_inter);
    SN(skip_flag); SN(fsc_mode); SN(interintra_mode); SN(compound_type);
    SN(CflAllowedInSdp); SN(skip_mode); SN(motion_mode); SN(inter_intra);
    SN(wedge_interintra); SN(wedge_sign); SN(mask_type); SN(use_bawp);
    SN(explicit_bawp); SN(explicit_bawp_scale); SN(use_bawp_chroma);
    SN(use_optflow); SN(use_refinemv); SN(use_amvd); SN(interp_filter);
    SN(morph_pred); SN(use_dip); SN(dip_mode); SN(dip_transpose);
    SN(mrl_sec_index); SN(IntraJointMode); SN(RefWarpIdx); SN(warpmv_with_mvd);
    SN(IsAdaptiveMvd); SN(CurrentQIndex); SN(MvPrecision);
    SN(DecidedAgainstRefinemv); SN(DeriveWrl); SN(bru_mode); SN(comp_group_idx);
    SN(jmvd_scale_mode);
#undef SN
    if (PlaneStart == 0 && PaletteSizeY)
        memcpy(s->ColorMapY, ColorMapY, sizeof ColorMapY);
}

/* ---- 5.20.5 mode info ---- */
static int seg_feature_active(int f)
{
    return cfg.segmentation_enabled && cfg.FeatureEnabled[segment_id][f];
}
static int neg_deinterleave(int diff, int ref, int max)
{
    if (!ref)
        return diff;
    if (ref >= max - 1)
        return max - diff - 1;
    if (2 * ref < max) {
        if (diff <= 2 * ref) {
            if (diff & 1)
                return ref + ((diff + 1) >> 1);
            return ref - (diff >> 1);
        }
        return diff;
    }
    if (diff <= 2 * (max - ref - 1)) {
        if (diff & 1)
            return ref + ((diff + 1) >> 1);
        return ref - (diff >> 1);
    }
    return max - (diff + 1);
}
static void read_segment_id(void)
{
    prevUL = (AvailU && AvailL) ? MIp(MiRow - 1, MiCol - 1)->SegmentIds : -1;
    prevU = AvailU ? MIp(MiRow - 1, MiCol)->SegmentIds : -1;
    prevL = AvailL ? MIp(MiRow, MiCol - 1)->SegmentIds : -1;
    int pred;
    if (prevU == -1)
        pred = prevL == -1 ? 0 : prevL;
    else if (prevL == -1)
        pred = prevU;
    else
        pred = prevUL == prevU ? prevU : prevL;
    if (skip_flag && !cfg.HasLosslessSegment) {
        segment_id = pred;
        return;
    }
    cov[CV_SEGREAD]++;
    /* choose a conforming result: 0..LastActiveSegId */
    int ext, sid, val, max = cfg.LastActiveSegId + 1;
    for (;;) {
        ext = cfg.enable_ext_seg ? rndn(2) : 0;
        sid = rndn(8);
        val = neg_deinterleave(sid + (ext ? 8 : 0), pred, max);
        if (val >= 0 && val <= cfg.LastActiveSegId)
            break;
    }
    int ctx = seg_ctx();
    if (cfg.enable_ext_seg) {
        S_pick(ROW(SegIdExtFlagCdf, ctx, 2), 2, ext);
        if (ext)
            cov[CV_SEGEXT]++;
    }
    seg_id_ext_flag = ext;
    if (ext)
        S_pick(ROW(SegmentIdExtCdf, ctx, 8), 8, sid);
    else
        S_pick(ROW(SegmentIdCdf, ctx, 8), 8, sid);
    segment_id = val;
}
static void intra_segment_id(void)
{
    if (TreeType == CHROMA_PART)
        segment_id = MIp(MiRow, MiCol)->SegmentIds;
    else if (cfg.segmentation_enabled)
        read_segment_id();
    else
        segment_id = 0;
    Lossless = cfg.LosslessArray[segment_id];
}
static void read_skip(void)
{
    if (cfg.SegIdPreSkip && seg_feature_active(SEG_LVL_SKIP))
        skip_flag = 1;
    else {
        int ctx = 0;
        for (int n = 0; n < NNumBuf; n++)
            ctx += NPB(n)->Skips;
        if (skip_mode)
            ctx += 3;
        skip_flag = S(ROW(SkipCdf, ctx, 2), 2);
    }
}
static int CeilLog2(int x)
{
    if (x < 2)
        return 0;
    int i = 1, p = 2;
    while (p < x) {
        i++;
        p <<= 1;
    }
    return i;
}
static void read_delta_qindex(void)
{
    if (!(MiSize == cfg.SbSize && skip_flag) && ReadDeltas) {
        int a = S(CDF_DeltaQCdf, 8);
        if (a == 7) {
            cov[CV_DQSMALL]++;
            int rb = L(3) + 1;
            int ab = L(rb);
            a = ab + (1 << rb) + 7 - 2;
        }
        if (a) {
            cov[CV_DELTAQ]++;
            int sg = L(1);
            int red = sg ? -a : a;
            CurrentQIndex = Clip3(1, cfg.MaxQ, CurrentQIndex + (red << cfg.delta_q_res));
        }
    }
    if (cfg.delta_q_present)
        CurrentQIndex = Clip3(1, cfg.MaxQ, CurrentQIndex);
}

/* ---- 5.20.10 filters ---- */
static void read_cdef(void)
{
    if ((skip_flag && !cfg.cdef_on_skip_txfm_frame_enable) || !cfg.cdef_frame_enable)
        return;
    int r = MiRow & ~15, c = MiCol & ~15;
    int8_t *e = &mCdefIdx[(r >> 4) * cdef_stride + (c >> 4)];
    if (*e == -1) {
        cov[CV_CDEF]++;
        if (cfg.CdefStrengths == 1)
            *e = 0;
        else {
            int ctx = 0, cnt = 0;
            int leftCol = (MiCol - 16) & ~15, leftRow = MiRow & ~15;
            if (leftCol >= MiColStart) {
                ctx += mCdefIdx[(leftRow >> 4) * cdef_stride + (leftCol >> 4)] == 0;
                cnt++;
            }
            int aboveCol = MiCol & ~15, aboveRow = (MiRow - 16) & ~15;
            int sh = MiWLog2(cfg.SbSize);
            if (aboveRow >= MiRowStart && (aboveRow >> sh) == (MiRow >> sh)) {
                ctx += mCdefIdx[(aboveRow >> 4) * cdef_stride + (aboveCol >> 4)] == 0;
                cnt++;
            }
            if (ctx != 0 && cnt == ctx)
                ctx++;
            if (S(ROW(CdefIndex0Cdf, ctx, 2), 2))
                *e = 0;
            else if (cfg.CdefStrengths == 2)
                *e = 1;
            else {
                int off;
                switch (cfg.CdefStrengths) {
                case 3: off = CDF_CdefIndexMinus1With3Cdf; break;
                case 4: off = CDF_CdefIndexMinus1With4Cdf; break;
                case 5: off = CDF_CdefIndexMinus1With5Cdf; break;
                case 6: off = CDF_CdefIndexMinus1With6Cdf; break;
                case 7: off = CDF_CdefIndexMinus1With7Cdf; break;
                default: off = CDF_CdefIndexMinus1With8Cdf; break;
                }
                *e = (int8_t)(S(off, cfg.CdefStrengths - 1) + 1);
                cov[CV_CDEFIDX]++;
            }
        }
        int w4 = Num4W(MiSize), h4 = Num4H(MiSize);
        for (int i = r; i < r + h4; i += 16)
            for (int j = c; j < c + w4; j += 16)
                mCdefIdx[(i >> 4) * cdef_stride + (j >> 4)] = *e;
    }
}
static void read_ccso(void)
{
    if (!cfg.enable_ccso)
        return;
    int sh = cfg.CcsoLumaSizeLog2 - 2, b4 = 1 << sh;
    if ((MiRow & (b4 - 1)) || (MiCol & (b4 - 1)))
        return;
    for (int p = 0; p < cfg.NumPlanes; p++)
        if (cfg.ccso_planes[p] && !cfg.sb_reuse_ccso[p]) {
            int ctx = 0;
            if (MiCol - b4 >= MiColStart)
                ctx = 2 * mCcso[p * ccso_plane_bytes + (MiRow >> sh) * ccso_stride + ((MiCol - b4) >> sh)];
            int v = S(ROW(CcsoBlkCdf, p * 4 + ctx, 2), 2);
            mCcso[p * ccso_plane_bytes + (MiRow >> sh) * ccso_stride + (MiCol >> sh)] = (uint8_t)v;
            cov[CV_CCSO]++;
        }
}
static void read_gdf(void)
{
    if (!cfg.gdf_frame_enable || !cfg.gdf_per_block)
        return;
    int s4 = Num4W(cfg.SbSize);
    if (MiRow % s4 || MiCol % s4)
        return;
    int sbRow = MiRow / s4, sbCol = MiCol / s4, per = cfg.GdfBlkSize / BW(cfg.SbSize);
    if (sbCol % per || sbRow % per)
        return;
    int v = S(CDF_UseGdfCdf, 2);
    mGdf[(sbRow / per) * cdef_stride + sbCol / per] = (uint8_t)v;
    cov[CV_GDF]++;
}
static int inverse_recenter(int r, int v)
{
    if (v > 2 * r)
        return v;
    if (v & 1)
        return r - ((v + 1) >> 1);
    return r + (v >> 1);
}
static int decode_signed_4part(int low, int k, int r)
{
    int ro = r - low;
    int base = S(CDF_WienerNsBaseCdf, 4);
    int num = 6 - k;
    int bits = 2 - num + Max(1, base);
    int off = base == 0 ? 0 : (1 << bits);
    int v = off + L(bits);
    int mx = 1 << k, o;
    if ((ro << 1) <= mx)
        o = inverse_recenter(ro, v);
    else
        o = mx - 1 - inverse_recenter(mx - 1 - ro, v);
    return o + low;
}
static void read_wienerns_filter(int plane, MLRU *u)
{
    if (cfg.frame_filters_on[plane])
        return;
    int merged = L(1), k = 0, c = 0, sub = 0, sym = 0;
    for (k = 0; k < WienerNsBankSize[plane][c] - 1; k++)
        if (L(1))
            break;
    int refBank = (WienerNsPtr[plane][c] - k + LR_BANK_SIZE) % LR_BANK_SIZE;
    int nC = plane > 0 ? 18 : 16;
    if (merged) {
        if (WienerNsBankSize[plane][c] == 0)
            WienerNsBankSize[plane][c] = 1;
    } else {
        cov[CV_WNSNEW]++;
        if (WienerNsBankSize[plane][c] < LR_BANK_SIZE) {
            WienerNsPtr[plane][c] = WienerNsBankSize[plane][c];
            WienerNsBankSize[plane][c]++;
        } else
            WienerNsPtr[plane][c] = (WienerNsPtr[plane][c] + 1) % LR_BANK_SIZE;
        int ns = plane == 0 ? 4 : 3;
        for (sub = 0; sub < ns - 1; sub++)
            if (S(ROW(WienerNsLengthCdf, Min(plane, 1), 2), 2) == 0)
                break;
        if (plane > 0 && sub > 0) {
            sym = S(CDF_WienerNsUvSymCdf, 2);
            if (sym)
                cov[CV_WNSSYM]++;
        }
    }
    int pz = plane != 0;
    for (int j = 0; j < nC; j++) {
        int mn = av2_wiener_ns_taps_min[pz][j], kk = av2_wiener_ns_taps_k[pz][j];
        int v = RefLrWienerNs[plane][c][refBank][j];
        if (!merged) {
            if (av2_wiener_ns_taps_present[pz][sub][j])
                v = decode_signed_4part(mn, kk, v);
            else
                v = 0;
        }
        u->w[j] = v;
        if (!merged)
            RefLrWienerNs[plane][c][WienerNsPtr[plane][c]][j] = v;
        if (!merged && plane > 0 && j >= 6 && sym) {
            u->w[j + 1] = v;
            RefLrWienerNs[plane][c][WienerNsPtr[plane][c]][j + 1] = v;
            j++;
        }
    }
}
static void read_lr_unit(int plane, int ur, int uc)
{
    MLRU *u = &mLr[plane][ur * lr_stride + uc];
    int t;
    if (cfg.FrameRestorationType[plane] == RESTORE_WIENER_NONSEP) {
        t = S(CDF_UseWienerNsCdf, 2) ? RESTORE_WIENER_NONSEP : RESTORE_NONE;
        cov[CV_LRWNS]++;
    } else if (cfg.FrameRestorationType[plane] == RESTORE_PC_WIENER) {
        t = S(CDF_UsePcWienerCdf, 2) ? RESTORE_PC_WIENER : RESTORE_NONE;
        cov[CV_LRPC]++;
    } else {
        cov[CV_LRFLEX]++;
        t = RESTORE_SWITCHABLE - 1;
        for (int tool = 0; tool < RESTORE_SWITCHABLE - 1; tool++)
            if (S(ROW(FlexRestorationTypeCdf, tool * 3 + plane, 2), 2)) {
                t = tool;
                break;
            }
    }
    u->LrType = t;
    if (t == RESTORE_WIENER_NONSEP)
        read_wienerns_filter(plane, u);
}
static int count_units(int us, int fs) { return Max((fs + (us >> 1)) / us, 1); }
static void read_lr(int row, int col, int b)
{
    int w = Num4W(b), h = Num4H(b);
    for (int p = PlaneStart; p < PlaneEnd; p++) {
        if (cfg.FrameRestorationType[p] == RESTORE_NONE)
            continue;
        int sx = p ? cfg.SubX : 0, sy = p ? cfg.SubY : 0, us = cfg.LoopRestorationSize[p];
        int miC = MiColEnd - MiColStart, miR = MiRowEnd - MiRowStart;
        int ro = (MiRowStart * 4 >> sy) / us, co = (MiColStart * 4 >> sx) / us;
        int c = col - MiColStart, r = row - MiRowStart;
        int urows = count_units(us, miR * 4 >> sy), ucols = count_units(us, miC * 4 >> sx);
        int urs = (r * (4 >> sy) + us - 1) / us;
        int ure = Min(urows, ((r + h) * (4 >> sy) + us - 1) / us);
        int ucs = (c * (4 >> sx) + us - 1) / us;
        int uce = Min(ucols, ((c + w) * (4 >> sx) + us - 1) / us);
        for (int a = urs; a < ure; a++)
            for (int bb = ucs; bb < uce; bb++)
                read_lr_unit(p, a + ro, bb + co);
    }
}

/* ---- 5.20.5.5 / 5.20.5.6 intra modes ---- */
static const int Reordered_Y_Mode[13] = {DC_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED,
                                         PAETH_PRED, D45_PRED, D67_PRED, V_PRED, D113_PRED,
                                         D135_PRED, D157_PRED, H_PRED, D203_PRED};
static const int Default_Mode_List_Y[56] = {
    17, 45, 3, 10, 24, 31, 38, 52, 15, 19, 43, 47, 1, 5, 8, 12, 22, 26, 29,
    33, 36, 40, 50, 54, 16, 18, 44, 46, 2, 4, 9, 11, 23, 25, 30, 32, 37, 39,
    51, 53, 14, 20, 42, 48, 0, 6, 7, 13, 21, 27, 28, 34, 35, 41, 49, 55};
static const int Default_Mode_List_Uv[13] = {DC_PRED, SMOOTH_PRED, SMOOTH_V_PRED,
                                             SMOOTH_H_PRED, PAETH_PRED, V_PRED, H_PRED,
                                             D45_PRED, D135_PRED, D67_PRED, D113_PRED,
                                             D157_PRED, D203_PRED};
static int get_intra_y_mode_set(int modeIdx)
{
    if (modeIdx < 5)
        return modeIdx;
    modeIdx -= 5;
    int sel[56] = {0}, dirModes[2] = {0}, count = 0;
    if (MiSize >= BLOCK_8X8) {
        for (int dir = 0; dir < 2; dir++) {
            int mode = get_joint_mode(dir);
            if (mode >= 5) {
                mode -= 5;
                if (count == 0 || mode != dirModes[0]) {
                    if (modeIdx == 0)
                        return mode + 5;
                    modeIdx--;
                    sel[mode] = 1;
                    dirModes[count++] = mode;
                }
            }
        }
        if (BW(MiSize) * BH(MiSize) > 64)
            for (int i = 1; i <= 4; i++)
                for (int j = 0; j < count; j++)
                    for (int sgn = -1; sgn <= 1; sgn += 2) {
                        int mode = dirModes[j] + i * sgn;
                        if (mode < 0)
                            mode += 56;
                        else if (mode >= 56)
                            mode -= 56;
                        if (!sel[mode]) {
                            if (modeIdx == 0)
                                return mode + 5;
                            modeIdx--;
                            sel[mode] = 1;
                        }
                    }
    }
    for (int i = 0; i < 56; i++) {
        int mode = Default_Mode_List_Y[i];
        if (!sel[mode]) {
            if (modeIdx == 0)
                return mode + 5;
            modeIdx--;
        }
    }
    fprintf(stderr, "get_intra_y_mode_set overflow\n");
    exit(2);
}
static int allow_fsc_intra(void)
{
    return cfg.enable_idtx_intra && BW(MiSize) <= 32 && BH(MiSize) <= 32;
}
static int nsum_np(size_t off)
{
    int s = 0;
    for (int n = 0; n < NNum; n++)
        s += *(int *)((char *)NP(n) + off);
    return s;
}
static void read_fsc_mode(void)
{
    int ctx = 3;
    if (cfg.FrameIsIntra || RegionType == INTRA_REGION)
        ctx = nsum_np(offsetof(MMI, FscModes));
    fsc_mode = S(ROW(FscModeCdf, ctx * 6 + Fsc_Bsize_Groups[MiSize], 2), 2);
    if (fsc_mode)
        cov[CV_FSC]++;
}
static void read_intra_y_mode(void)
{
    use_dpcm_y = Lossless ? S(CDF_UseDpcmYCdf, 2) : 0;
    if (use_dpcm_y) {
        cov[CV_DPCM_Y]++;
        dpcm_mode_y = S(CDF_DpcmModeYCdf, 2);
        AngleDeltaY = 0;
        mrl_index = 0;
        if (dpcm_mode_y) {
            YMode = H_PRED;
            IntraJointMode = 50;
        } else {
            YMode = V_PRED;
            IntraJointMode = 22;
        }
        if (allow_fsc_intra())
            read_fsc_mode();
        return;
    }
    int set = S(CDF_YModeSetCdf, 4), modeIdx;
    if (set == 0) {
        int ctx = (get_joint_mode(0) >= 5) + (get_joint_mode(1) >= 5);
        int idx = S(ROW(YModeIndexCdf, ctx, 8), 8);
        modeIdx = idx;
        if (idx == 7) {
            cov[CV_YOFFSET]++;
            modeIdx += S(ROW(YModeOffsetCdf, ctx, 6), 6);
        }
    } else {
        cov[CV_YSECOND]++;
        modeIdx = 13 + (set - 1) * 16 + L(4);
    }
    int md = get_intra_y_mode_set(modeIdx);
    IntraJointMode = md;
    if (md < 5) {
        YMode = Reordered_Y_Mode[md];
        AngleDeltaY = 0;
    } else {
        md -= 5;
        YMode = Reordered_Y_Mode[md / 7 + 5];
        AngleDeltaY = (md % 7) - 3;
    }
    if (TreeType != CHROMA_PART && allow_fsc_intra())
        read_fsc_mode();
    if (cfg.enable_mrls && is_directional_mode(YMode)) {
        int ctx = 0, ctx2 = 0;
        for (int n = 0; n < NNum; n++) {
            ctx += NP(n)->UsesMrls > 0;
            ctx2 += NP(n)->UsesMrls == 2;
        }
        mrl_index = S(ROW(MrlIndexCdf, ctx, 4), 4);
        if (mrl_index > 0) {
            cov[CV_MRL]++;
            mrl_sec_index = S(ROW(MrlSecIndexCdf, ctx2, 2), 2);
            if (mrl_sec_index)
                cov[CV_MRLSEC]++;
        }
    } else
        mrl_index = 0;
}
static int get_intra_uv_mode_set(int modeIdx)
{
    if (is_directional_mode(YMode)) {
        if (modeIdx == 0)
            return YMode;
        modeIdx--;
    }
    for (int i = 0; i < 13; i++) {
        int mode = Default_Mode_List_Uv[i];
        if (mode != YMode || !is_directional_mode(YMode)) {
            if (modeIdx == 0)
                return mode;
            modeIdx--;
        }
    }
    fprintf(stderr, "uv mode overflow\n");
    exit(2);
}
static int is_mhccp_allowed(void)
{
    int ps = get_plane_residual_size(ChromaMiSize, 1);
    if (!cfg.enable_mhccp)
        return 0;
    if (TreeType == CHROMA_PART && cfg.FrameIsIntra && !CflAllowedInSdp)
        return 0;
    if (Lossless)
        return ps == BLOCK_4X4;
    int w = BW(ps), h = BH(ps);
    return (w > 4 || h > 4) && w <= 32 && h <= 32;
}
static void read_intra_uv_mode(void)
{
    use_dpcm_uv = Lossless ? S(CDF_UseDpcmUvCdf, 2) : 0;
    if (use_dpcm_uv) {
        cov[CV_DPCM_UV]++;
        dpcm_mode_uv = S(CDF_DpcmModeUvCdf, 2);
        UVMode = dpcm_mode_uv ? H_PRED : V_PRED;
        AngleDeltaUV = UVMode == YMode ? AngleDeltaY : 0;
        return;
    }
    int ps = get_plane_residual_size(ChromaMiSize, 1), cfl;
    if (!cfg.enable_cfl_intra)
        cfl = 0;
    else if (TreeType == CHROMA_PART && cfg.FrameIsIntra && !CflAllowedInSdp)
        cfl = 0;
    else if (Lossless)
        cfl = ps == BLOCK_4X4;
    else
        cfl = BW(ps) <= 64 && BH(ps) <= 64;
    if (cfl || is_mhccp_allowed()) {
        int ctx = 0;
        if (AvailUChroma && MIp(ChromaMiRow - 1, ChromaMiCol)->UVCfls)
            ctx++;
        if (AvailLChroma && MIp(ChromaMiRow, ChromaMiCol - 1)->UVCfls)
            ctx++;
        is_cfl = S(ROW(IsCflCdf, ctx, 2), 2);
        if (is_cfl) {
            cov[CV_CFL]++;
            AngleDeltaUV = 0;
            UVMode = UV_CFL_PRED;
            return;
        }
    }
    int uv = S(ROW(UVModeCflNotAllowedCdf, is_directional_mode(YMode), 8), 8);
    if (uv == 7) {
        cov[CV_UVIDX]++;
        uv += L_pick(3, rndn(6)); /* conformance: uv_mode_idx <= 5 */
    }
    UVMode = get_intra_uv_mode_set(uv);
    AngleDeltaUV = UVMode == YMode ? AngleDeltaY : 0;
}

/* ---- 5.20.8 palette ---- */
static int get_palette_cache(void)
{
    int r = MiRow, c = MiCol, aboveN = 0, leftN = 0, ai = 0, li = 0, n = 0;
    if ((r * 4) % 64)
        aboveN = MIp(r - 1, c)->PaletteSizes;
    if (AvailL)
        leftN = MIp(r, c - 1)->PaletteSizes;
    while (ai < aboveN || li < leftN) {
        if (ai < aboveN)
            PaletteCache[n++] = MIp(r - 1, c)->PaletteColors[ai++];
        if (li < leftN)
            PaletteCache[n++] = MIp(r, c - 1)->PaletteColors[li++];
    }
    return n;
}
static void palette_mode_info(void)
{
    if (!(PlaneStart == 0 && YMode == DC_PRED))
        return;
    if (!S(CDF_PaletteYModeCdf, 2))
        return;
    cov[CV_PALETTE]++;
    PaletteSizeY = S(CDF_PaletteYSizeCdf, 7) + 2;
    int cacheN = get_palette_cache(), idx = 0, bits = 0;
    for (int i = 0; i < cacheN && idx < PaletteSizeY; i++)
        if (L(1)) {
            cov[CV_PALCACHE]++;
            palette_colors_y[idx++] = PaletteCache[i];
        }
    if (idx < PaletteSizeY)
        palette_colors_y[idx++] = L(cfg.BitDepth);
    if (idx < PaletteSizeY)
        bits = cfg.BitDepth - 3 + L(2);
    while (idx < PaletteSizeY) {
        cov[CV_PALDELTA]++;
        int d = L(bits) + 1;
        palette_colors_y[idx] = Min(palette_colors_y[idx - 1] + d, (1 << cfg.BitDepth) - 1);
        int range = (1 << cfg.BitDepth) - palette_colors_y[idx] - 1;
        bits = Min(bits, CeilLog2(range));
        idx++;
    }
    for (int i = 1; i < PaletteSizeY; i++) /* sort ascending */
        for (int j = i; j > 0 && palette_colors_y[j - 1] > palette_colors_y[j]; j--) {
            int t = palette_colors_y[j];
            palette_colors_y[j] = palette_colors_y[j - 1];
            palette_colors_y[j - 1] = t;
        }
}
static void get_palette_color_context(int r, int c, int n)
{
    int scores[8];
    for (int i = 0; i < 8; i++) {
        scores[i] = 0;
        ColorOrder[i] = i;
    }
    if (c > 0)
        scores[ColorMapY[r][c - 1]] += 2;
    if (r > 0 && c > 0)
        scores[ColorMapY[r - 1][c - 1]] += 1;
    if (r > 0)
        scores[ColorMapY[r - 1][c]] += 2;
    for (int i = 0; i < 3; i++) {
        int maxScore = scores[i], maxIdx = i;
        for (int j = i + 1; j < n; j++) {
            if (scores[j] > maxScore) {
                maxScore = scores[j];
                maxIdx = j;
            } else if (scores[j] > 0 && scores[j] == maxScore && c > 0 &&
                       j == ColorMapY[r][c - 1]) {
                maxScore = scores[j];
                maxIdx = j;
            }
        }
        if (maxIdx != i) {
            maxScore = scores[maxIdx];
            int mco = ColorOrder[maxIdx];
            for (int k = maxIdx; k > i; k--) {
                scores[k] = scores[k - 1];
                ColorOrder[k] = ColorOrder[k - 1];
            }
            scores[i] = maxScore;
            ColorOrder[i] = mco;
        }
    }
    ColorContextHash = 0;
    for (int i = 0; i < 3; i++)
        ColorContextHash += scores[i] * av2_palette_color_hash_multipliers[i];
}
static void palette_tokens(void)
{
    int bh = BH(MiSize), bw = BW(MiSize);
    int oh = Min(bh, (cfg.MiRows - MiRow) * 4), ow = Min(bw, (cfg.MiCols - MiCol) * 4);
    if (!(PlaneStart == 0 && PaletteSizeY))
        return;
    int dir = 0;
    if (bw < 64 && bh < 64)
        dir = L(1);
    int prev = 3, outer = dir ? ow : oh, inner = dir ? oh : ow;
    static const int ccdf[9] = {0, 0, CDF_PaletteSize2YColorCdf, CDF_PaletteSize3YColorCdf,
                                CDF_PaletteSize4YColorCdf, CDF_PaletteSize5YColorCdf,
                                CDF_PaletteSize6YColorCdf, CDF_PaletteSize7YColorCdf,
                                CDF_PaletteSize8YColorCdf};
    for (int i = 0; i < outer; i++) {
        int id = S_pick(ROW(IdentityRowYCdf, prev, 3), 3, i == 0 ? rndn(2) : rndn(3));
        if (id == 1)
            cov[CV_IDROW1]++;
        if (id == 2)
            cov[CV_IDROW2]++;
        for (int j = 0; j < inner; j++) {
            int r = dir ? j : i, c = dir ? i : j;
            if (id == 2)
                ColorMapY[r][c] = dir ? ColorMapY[r][c - 1] : ColorMapY[r - 1][c];
            else if (id == 1 && j > 0)
                ColorMapY[r][c] = dir ? ColorMapY[r - 1][c] : ColorMapY[r][c - 1];
            else if (r == 0 && c == 0)
                ColorMapY[0][0] = NSm(PaletteSizeY);
            else {
                get_palette_color_context(r, c, PaletteSizeY);
                int ctx = av2_palette_color_context[ColorContextHash];
                int v = S(ccdf[PaletteSizeY] + ctx * (PaletteSizeY + 1) * 2, PaletteSizeY);
                ColorMapY[r][c] = ColorOrder[v];
            }
        }
        prev = id;
    }
    for (int i = 0; i < oh; i++)
        for (int j = ow; j < bw; j++)
            ColorMapY[i][j] = ColorMapY[i][ow - 1];
    for (int i = oh; i < bh; i++)
        for (int j = 0; j < bw; j++)
            ColorMapY[i][j] = ColorMapY[oh - 1][j];
}
static void dip_mode_info(void)
{
    use_dip = 0;
    if (cfg.enable_dip && YMode == DC_PRED && PaletteSizeY == 0 && BW(MiSize) > 4 &&
        BH(MiSize) > 4 && BW(MiSize) * BH(MiSize) >= 128) {
        use_dip = S(ROW(UseDipCdf, nsum_np(offsetof(MMI, UseDip)), 2), 2);
        if (use_dip) {
            cov[CV_DIP]++;
            dip_transpose = L(1);
            dip_mode = S(CDF_DipModeCdf, 6);
        }
    }
}
static void intra_modes(void)
{
    PaletteSizeY = 0;
    if (TreeType != CHROMA_PART)
        read_intra_y_mode();
    else {
        YMode = MIp(MiRow, MiCol)->YModes;
        AngleDeltaY = MIp(MiRow, MiCol)->AngleDeltaYs;
        PaletteSizeY = MIp(MiRow, MiCol)->PaletteSizes;
    }
    if (HasChroma)
        read_intra_uv_mode(); /* read_cfl_alphas belongs to av2_residual (double: no symbols) */
    if (MiSize >= BLOCK_8X8 && BW(MiSize) <= 64 && BH(MiSize) <= 64 &&
        cfg.allow_screen_content_tools)
        palette_mode_info();
    if (TreeType != CHROMA_PART)
        dip_mode_info();
}

/* ---- 5.20.6 transform size / partition ---- */
static int find_tx_size(int w, int h)
{
    for (int t = 0; t < 25; t++)
        if (av2_tx_width[t] == w && av2_tx_height[t] == h)
            return t;
    return TX_INVALID;
}
static int set_tx_size(int row, int col, int h4, int w4, int mid, int so)
{
    int t = find_tx_size(w4 << 2, h4 << 2);
    for (int i = 0; i < h4; i++)
        for (int j = 0; j < w4; j++) {
            MMI *m = MIp(row + i, col + j);
            m->LumaTxSizes = t;
            m->LumaTxMiddle = mid;
            m->LumaTxScanOrder = so;
        }
    return t;
}
/* all sub-transform sizes of a tx partition are valid (6.19.6.3) */
static int tx_part_valid(int txSz, int p)
{
    int w = av2_tx_width[txSz], h = av2_tx_height[txSz];
    switch (p) {
    case TX_PARTITION_NONE: return 1;
    case TX_PARTITION_SPLIT: return find_tx_size(w / 2, h / 2) != TX_INVALID;
    case TX_PARTITION_HORZ: return find_tx_size(w, h / 2) != TX_INVALID;
    case TX_PARTITION_VERT: return find_tx_size(w / 2, h) != TX_INVALID;
    case TX_PARTITION_HORZ4: return find_tx_size(w, h / 4) != TX_INVALID;
    case TX_PARTITION_VERT4: return find_tx_size(w / 4, h) != TX_INVALID;
    case TX_PARTITION_HORZ5:
        return find_tx_size(w / 2, h / 4) != TX_INVALID && find_tx_size(w, h / 2) != TX_INVALID;
    default:
        return find_tx_size(w / 4, h / 2) != TX_INVALID && find_tx_size(w / 2, h) != TX_INVALID;
    }
}
static void read_tx_partition(int row, int col, int txSz)
{
    if (row >= cfg.MiRows || col >= cfg.MiCols)
        return;
    int aH = find_tx_size(av2_tx_width[txSz], av2_tx_height[txSz] >> 1) != TX_INVALID;
    int aV = find_tx_size(av2_tx_width[txSz] >> 1, av2_tx_height[txSz]) != TX_INVALID;
    int tp = TX_PARTITION_NONE;
    if (BW(MiSize) <= 64 && BH(MiSize) <= 64) {
        int base = (fsc_mode * 2 + is_inter);
        /* choose a conforming partition first, then emit its symbols */
        int dp, pt = 0, t23 = 0;
        for (;;) {
            dp = rndn(2);
            tp = TX_PARTITION_NONE;
            if (dp) {
                if (aH && aV) {
                    pt = rndn(7);
                    tp = pt + 1;
                } else if (av2_size_to_tx_type_group_vert_or_horz[MiSize] > 0) {
                    t23 = cfg.reduced_tx_part_set ? 0 : rndn(2);
                    tp = aH ? (t23 ? TX_PARTITION_HORZ4 : TX_PARTITION_HORZ)
                            : (t23 ? TX_PARTITION_VERT4 : TX_PARTITION_VERT);
                } else
                    tp = aH ? TX_PARTITION_HORZ : TX_PARTITION_VERT;
            }
            if (tx_part_valid(txSz, tp))
                break;
        }
        S_pick(ROW(TxDoPartitionCdf, base * 9 + av2_size_to_tx_part_group_lookup[MiSize], 2), 2, dp);
        if (dp) {
            cov[CV_TXPART]++;
            if (aH && aV)
                S_pick(ROW(TxPartitionTypeCdf, base * 14 + av2_size_to_tx_type_group_vert_and_horz[MiSize], 7), 7, pt);
            else if (av2_size_to_tx_type_group_vert_or_horz[MiSize] > 0 && !cfg.reduced_tx_part_set) {
                S_pick(ROW(Tx2or3PartitionTypeCdf, base * 2 + av2_size_to_tx_type_group_vert_or_horz[MiSize] - 1, 2), 2, t23);
                cov[CV_TX2OR3]++;
            }
        }
    }
    int w4 = av2_tx_width[txSz] / 4, h4 = av2_tx_height[txSz] / 4;
    if (tp == TX_PARTITION_NONE)
        TxSize = set_tx_size(row, col, h4, w4, 0, 0);
    else if (tp == TX_PARTITION_HORZ) {
        h4 >>= 1;
        set_tx_size(row, col, h4, w4, 0, 0);
        TxSize = set_tx_size(row + h4, col, h4, w4, 0, 0);
    } else if (tp == TX_PARTITION_VERT) {
        w4 >>= 1;
        set_tx_size(row, col, h4, w4, 0, 0);
        TxSize = set_tx_size(row, col + w4, h4, w4, 0, 0);
    } else if (tp == TX_PARTITION_HORZ4) {
        h4 >>= 2;
        for (int i = 0; i < 4; i++)
            TxSize = set_tx_size(row + i * h4, col, h4, w4, 0, 0);
    } else if (tp == TX_PARTITION_VERT4) {
        w4 >>= 2;
        for (int i = 0; i < 4; i++)
            TxSize = set_tx_size(row, col + i * w4, h4, w4, 0, 0);
    } else if (tp == TX_PARTITION_HORZ5) {
        cov[CV_TXHORZ5]++;
        h4 >>= 2;
        w4 >>= 1;
        set_tx_size(row, col, h4, w4, 0, 0);
        col += w4;
        set_tx_size(row, col, h4, w4, 1, 0);
        col -= w4;
        row += h4;
        h4 <<= 1;
        w4 <<= 1;
        set_tx_size(row, col, h4, w4, 1, 0);
        row += h4;
        h4 >>= 1;
        w4 >>= 1;
        set_tx_size(row, col, h4, w4, 1, 0);
        col += w4;
        TxSize = set_tx_size(row, col, h4, w4, 1, 0);
    } else if (tp == TX_PARTITION_VERT5) {
        cov[CV_TXVERT5]++;
        h4 >>= 1;
        w4 >>= 2;
        set_tx_size(row, col, h4, w4, 0, 1);
        row += h4;
        set_tx_size(row, col, h4, w4, 1, 1);
        col += w4;
        row -= h4;
        h4 <<= 1;
        w4 <<= 1;
        set_tx_size(row, col, h4, w4, 1, 1);
        col += w4;
        h4 >>= 1;
        w4 >>= 1;
        set_tx_size(row, col, h4, w4, 1, 1);
        row += h4;
        TxSize = set_tx_size(row, col, h4, w4, 1, 1);
    } else {
        cov[CV_TXSPLIT]++;
        w4 >>= 1;
        h4 >>= 1;
        set_tx_size(row, col + w4, h4, w4, 0, 0);
        set_tx_size(row, col, h4, w4, 0, 0);
        set_tx_size(row + h4, col, h4, w4, 0, 0);
        TxSize = set_tx_size(row + h4, col + w4, h4, w4, 0, 0);
    }
}
static int read_tx_size(int allowSelect)
{
    if (Lossless) {
        if (MiSize == BLOCK_4X4 || (!is_inter && !fsc_mode) || !allowSelect)
            TxSize = TX_4X4;
        else {
            cov[CV_LOSSLESS_TX]++;
            if (S(ROW(LosslessTxSizeCdf, av2_size_group[MiSize] * 2 + is_inter, 2), 2))
                TxSize = find_tx_size(Min(32, BW(MiSize)), Min(32, BH(MiSize)));
            else
                TxSize = TX_4X4;
        }
        return 0;
    }
    int mx = av2_max_tx_size_rect[MiSize];
    TxSize = mx;
    if (MiSize > BLOCK_4X4 && allowSelect && cfg.TxMode == TX_MODE_SELECT) {
        int wc = BW(MiSize) >> 6, hc = BH(MiSize) >> 6;
        if (wc > 1 || hc > 1) {
            cov[CV_TXCHUNK]++;
            for (int y = 0; y < hc; y++)
                for (int x = 0; x < wc; x++)
                    set_tx_size(MiRow + (y << 4), MiCol + (x << 4), 16, 16, 0, 0);
        } else
            read_tx_partition(MiRow, MiCol, mx);
        return 1;
    }
    return 0;
}
static void read_block_tx_size(void)
{
    int bw4 = Num4W(MiSize), bh4 = Num4H(MiSize);
    if (cfg.TxMode == TX_MODE_SELECT && MiSize > BLOCK_4X4 && is_inter && !skip_flag && !Lossless) {
        int mx = av2_max_tx_size_rect[MiSize];
        int tw = av2_tx_width[mx] / 4, th = av2_tx_height[mx] / 4;
        for (int r = MiRow; r < MiRow + bh4; r += th)
            for (int c = MiCol; c < MiCol + bw4; c += tw)
                read_tx_partition(r, c, mx);
    } else if (read_tx_size(!skip_flag || !is_inter) == 0) {
        for (int r = MiRow; r < MiRow + bh4; r++)
            for (int c = MiCol; c < MiCol + bw4; c++) {
                MMI *m = MIp(r, c);
                m->LumaTxSizes = TxSize;
                m->LumaTxMiddle = 0;
                m->LumaTxScanOrder = 0;
            }
    }
}

/* ---- 5.20.7 motion vectors ---- */
static int has_nearmv(int m) { return m == NEARMV || m == NEAR_NEARMV || m == NEAR_NEWMV || m == NEW_NEARMV; }
static int has_newmv(int m)
{
    return m == NEWMV || m == NEW_NEWMV || m == NEAR_NEWMV || m == NEW_NEARMV ||
           m == WARP_NEWMV || m == JOINT_NEWMV;
}
static int allow_amvd_mode(int m)
{
    return cfg.enable_adaptive_mvd && (m == NEWMV || m == NEW_NEWMV || m == NEAR_NEWMV ||
                                       m == NEW_NEARMV || m == JOINT_NEWMV);
}
static int has_second_drl(int m)
{
    return (m == NEAR_NEARMV || m == NEAR_NEWMV) && !skip_mode && !use_optflow;
}
static int is_scaled(int rf, int chk)
{
    if (chk && cfg.OrderHints[rf] == RESTRICTED_OH)
        return 1;
    int idx = cfg.ref_frame_idx[rf];
    int xs = ((cfg.RefFrameWidth[idx] << 14) + cfg.FrameWidth / 2) / cfg.FrameWidth;
    int ys = ((cfg.RefFrameHeight[idx] << 14) + cfg.FrameHeight / 2) / cfg.FrameHeight;
    return xs != (1 << 14) || ys != (1 << 14);
}
static int opfl_allowed_for_refs(int r0, int r1)
{
    if (cfg.FrameType == SWITCH_FRAME || is_scaled(r0, 1) || is_scaled(r1, 1))
        return 0;
    int d0 = rel_dist(cfg.OrderHint, cfg.OrderHints[r0]);
    int d1 = rel_dist(cfg.OrderHint, cfg.OrderHints[r1]);
    return (d0 <= 0) ^ (d1 <= 0);
}
static int is_thin(void)
{
    int w = BW(MiSize), h = BH(MiSize);
    return (w == 4 && h >= 16) || (h == 4 && w >= 16);
}
static int is_comp_ref_allowed(void) { return Min(BW(MiSize), BH(MiSize)) >= 8 || is_thin(); }
static void lower_mv_precision(int prec, int mv[2])
{
    int bits = 6 - prec, radix = 1 << bits;
    for (int i = 0; i < 2; i++) {
        int a = abs(mv[i]);
        int aInt = bits ? (a - 1 + (1 << (bits - 1))) >> bits : a - 1;
        if (mv[i] >= 0)
            mv[i] = aInt << bits;
        else
            mv[i] = (-aInt) * (1 << bits);
        if ((aInt << bits) != a)
            mv[i] = Clip3(MV_LOW + radix, MV_UPP - radix, mv[i]);
    }
}
static int mv_clamp_to_integer(int v)
{
    if (v < MV_LOW + 1)
        return MV_LOW + 8;
    if (v > MV_UPP - 1)
        return MV_UPP - 8;
    return v;
}
static int get_mode(int refList, int baseList)
{
    if (YMode == JOINT_NEWMV)
        return refList == baseList ? NEWMV : NEARMV;
    if (refList == 0) {
        if (YMode == NEW_NEWMV || YMode == NEW_NEARMV)
            return NEWMV;
        if (YMode < NEAR_NEARMV)
            return YMode;
        if (YMode == NEAR_NEARMV || YMode == NEAR_NEWMV)
            return NEARMV;
        return GLOBALMV;
    }
    if (YMode == NEW_NEWMV || YMode == NEAR_NEWMV)
        return NEWMV;
    if (YMode == NEAR_NEARMV || YMode == NEW_NEARMV)
        return NEARMV;
    return GLOBALMV;
}
static const int Amvd_Index_To_Mvd[8] = {2, 4, 6, 8, 16, 32, 64, 128};
static void read_mv(int diffMv[2])
{
    diffMv[0] = diffMv[1] = 0;
    MvCtx = use_intrabc ? 1 : 0;
    if (IsAdaptiveMvd) {
        int j = S(CDF_MvJointAdaptiveCdf, 4);
        if (j == 2 || j == 3)
            diffMv[0] = Amvd_Index_To_Mvd[S(ROW(AmvdIndicesCdf, 0, 8), 8)];
        if (j == 1 || j == 3)
            diffMv[1] = Amvd_Index_To_Mvd[S(ROW(AmvdIndicesCdf, 1, 8), 8)];
        return;
    }
    static const int shc[7][2][2] = { /* [P][Q] = {CDF offset, N} */
        {{CDF_JointShell0Class0Cdf, 5}, {CDF_JointShell0Class1Cdf, 6}},
        {{CDF_JointShell1Class0Cdf, 6}, {CDF_JointShell1Class1Cdf, 6}},
        {{0, 0}, {0, 0}},
        {{CDF_JointShell3Class0Cdf, 7}, {CDF_JointShell3Class1Cdf, 7}},
        {{CDF_JointShell4Class0Cdf, 7}, {CDF_JointShell4Class1Cdf, 8}},
        {{CDF_JointShell5Class0Cdf, 8}, {CDF_JointShell5Class1Cdf, 8}},
        {{CDF_JointShell6Class0Cdf, 8}, {CDF_JointShell6Class1Cdf, 8}}};
    int set = S(ROW(JointShellSetCdf, MvCtx, 2), 2);
    int N = shc[MvPrecision][set][1];
    if (N == 0) {
        fprintf(stderr, "MvPrecision 2 reached read_mv\n");
        exit(2);
    }
    int cls = S(shc[MvPrecision][set][0] + MvCtx * (N + 1) * 2, N);
    int shellClass = cls;
    if (set) {
        shellClass += (11 + MvPrecision) >> 1;
        if (MvPrecision == MV_PRECISION_EIGHTH_PEL && cls == 7)
            shellClass += S(ROW(JointShellLastTwoClassesCdf, MvCtx, 2), 2);
    }
    int off = 0;
    if (shellClass < 2)
        off = S(ROW(ShellOffsetLowClassCdf, MvCtx * 2 + shellClass, 2), 2);
    else if (shellClass == 2) {
        cov[CV_SHELL2]++;
        for (int i = 0; i < 3; i++) {
            if (i == 0)
                off = S(ROW(ShellOffsetClass2Cdf, MvCtx, 2), 2);
            else
                off = L(1) + i;
            if (off == i)
                break;
        }
    } else {
        cov[CV_SHELLOTHER]++;
        for (int i = 0; i < shellClass; i++)
            off |= S(ROW(ShellOffsetOtherClassCdf, MvCtx * 16 + i, 2), 2) << i;
    }
    int base = shellClass == 0 ? 0 : (1 << shellClass);
    int idx = base + off;
    if (idx > 0) {
        int col = 0, mp = idx >> 1;
        if (mp > 0) {
            int mb = Min(mp, 2);
            for (int i = 0; i < mb; i++) {
                int g = S(ROW(ColMvGreaterCdf, MvCtx * 2 + i, 2), 2);
                col = i + g;
                if (g == 0)
                    break;
            }
            if (mp > 2 && col == 2) {
                cov[CV_COLREM]++;
                col = NSm(mp - 1) + 2;
            }
        }
        if (col == mp && (idx & 1) == 0)
            diffMv[1] = mp;
        else {
            int ci = S(ROW(ColMvIndexCdf, MvCtx * 4 + Min(shellClass, 3), 2), 2);
            diffMv[1] = ci == 0 ? col : idx - col;
        }
        diffMv[0] = idx - diffMv[1];
        int sh = 6 - MvPrecision;
        diffMv[0] <<= sh;
        diffMv[1] <<= sh;
    }
}
static int is_mvd_sign_derive_allowed(int isC)
{
    if (use_intrabc || !cfg.enable_mvd_sign_derive || motion_mode != SIMPLE ||
        IsAdaptiveMvd || skip_mode || cfg.allow_screen_content_tools ||
        cfg.FrameMvPrecision > MV_PRECISION_QUARTER_PEL ||
        MvPrecision >= MV_PRECISION_QUARTER_PEL || has_nearmv(YMode))
        return 0;
    return isC ? RefMvIdx == 0 : 1;
}
static void unpack_mv(uint64_t v, int mv[2])
{
    mv[0] = (int)(int32_t)(uint32_t)v;
    mv[1] = (int)(int32_t)(uint32_t)(v >> 32);
}
static void assign_mv(int isC)
{
    int mvdRead[2] = {0, 0}, baseList = 0, firstDist = 0, secondDist = 0;
    int PredMvs[2][2] = {{0}}, diffMvs[2][2] = {{0}};
    if (YMode == JOINT_NEWMV) {
        firstDist = abs(rel_dist(cfg.OrderHints[RefFrame[0]], cfg.OrderHint));
        secondDist = abs(rel_dist(cfg.OrderHints[RefFrame[1]], cfg.OrderHint));
        int r0 = cfg.OrderHints[RefFrame[0]] == RESTRICTED_OH;
        int r1 = cfg.OrderHints[RefFrame[1]] == RESTRICTED_OH;
        if (firstDist < secondDist || (!r0 && r1)) {
            baseList = 1;
            int t = firstDist;
            firstDist = secondDist;
            secondDist = t;
        }
        if (!is_same_side())
            secondDist = -secondDist;
    }
    for (int i = 0; i < 1 + isC; i++) {
        int cm = use_intrabc ? (intrabc_mode ? NEARMV : NEWMV) : get_mode(i, baseList);
        if (use_intrabc)
            memcpy(PredMvs[0], RefStackMv[RefMvIdx][0], 8);
        else if (cm == GLOBALMV)
            memcpy(PredMvs[i], GlobalMvs[i], 8);
        else if (cm == WARPMV)
            unpack_mv(dbl_warp_mv(WarpParamStack[RefWarpIdx],
                                  warpmv_with_mvd ? cfg.FrameMvPrecision : MV_PRECISION_EIGHTH_PEL,
                                  MiRow, MiCol), PredMvs[0]);
        else if (has_second_drl(YMode)) {
            if (i == 0)
                memcpy(PredMvs[i], RefStack0Mvs[RefMvIdx0], 8);
            else
                memcpy(PredMvs[i], RefStack1Mvs[RefMvIdx1], 8);
        } else
            memcpy(PredMvs[i], RefStackMv[RefMvIdx][i], 8);
        if (cm == NEWMV || warpmv_with_mvd || cm == WARP_NEWMV) {
            if (!warpmv_with_mvd && MvPrecision < MV_PRECISION_HALF_PEL && !IsAdaptiveMvd)
                lower_mv_precision(MvPrecision, PredMvs[i]);
            read_mv(diffMvs[i]);
            mvdRead[i] = 1;
        }
    }
    int shift = 6 - MvPrecision, lastSign = 0, nnz = 0, lastRef = 0, lastComp = 0;
    for (int i = 0; i < 1 + isC; i++)
        if (mvdRead[i])
            for (int c = 0; c < 2; c++)
                if (diffMvs[i][c]) {
                    lastRef = i;
                    lastComp = c;
                    lastSign += diffMvs[i][c] >> shift;
                    nnz++;
                }
    int thresh = YMode == NEW_NEWMV ? 4 : 1;
    int allowed = is_mvd_sign_derive_allowed(isC) && nnz >= thresh;
    for (int i = 0; i < 1 + isC; i++)
        if (mvdRead[i])
            for (int c = 0; c < 2; c++)
                if (diffMvs[i][c]) {
                    int sg;
                    if (allowed && i == lastRef && c == lastComp) {
                        sg = lastSign & 1;
                        cov[CV_SIGNDERIVE]++;
                    } else
                        sg = L(1);
                    if (sg)
                        diffMvs[i][c] = -diffMvs[i][c];
                }
    if (YMode == JOINT_NEWMV) {
        int pm[2];
        get_mv_projection(diffMvs[baseList], secondDist, firstDist, pm);
        if (use_amvd) {
            for (int c = 0; c < 2; c++) {
                if (jmvd_scale_mode == 1)
                    pm[c] *= 2;
                else if (jmvd_scale_mode == 2)
                    pm[c] /= 2;
            }
        } else if (jmvd_scale_mode > 0) {
            int c = (jmvd_scale_mode - 1) & 1;
            if (jmvd_scale_mode <= 2)
                pm[c] *= 2;
            else
                pm[c] /= 2;
        }
        for (int c = 0; c < 2; c++) {
            BlockMvs[baseList][c] = mv_clamp_to_integer(PredMvs[baseList][c] + diffMvs[baseList][c]);
            BlockMvs[1 - baseList][c] = mv_clamp_to_integer(PredMvs[1 - baseList][c] + pm[c]);
        }
    } else {
        for (int i = 0; i < 1 + isC; i++)
            for (int c = 0; c < 2; c++)
                BlockMvs[i][c] = mv_clamp_to_integer(PredMvs[i][c] + diffMvs[i][c]);
    }
}

static int read_drl_idx(int start, int m)
{
    for (int idx = start; idx < m; idx++) {
        int off;
        if (RefFrame[0] == TIP_FRAME)
            off = ROW(TipDrlModeCdf, Min(idx, 2), 2);
        else if (skip_mode)
            off = ROW(SkipDrlModeCdf, Min(idx, 2), 2);
        else
            off = ROW(DrlModeCdf, Min(idx, 2) * 5 + NewMvContext, 2);
        if (S(off, 2) == 0)
            return idx;
    }
    return m;
}
static void read_wedge_mode(void)
{
    static const int8_t W[20][4] = {
        {-1, 0, 1, 2}, {3, 4, 5, 6}, {7, 8, 9, 10}, {11, 12, 13, 14}, {15, 16, 17, 18},
        {-1, 19, 20, 21}, {22, 23, 24, 25}, {26, 27, 28, 29}, {30, 31, 32, 33},
        {34, 35, 36, 37}, {-1, 38, 39, 40}, {-1, 41, 42, 43}, {-1, 44, 45, 46},
        {-1, 47, 48, 49}, {-1, 50, 51, 52}, {-1, 53, 54, 55}, {-1, 56, 57, 58},
        {-1, 59, 60, 61}, {-1, 62, 63, 64}, {-1, 65, 66, 67}};
    int q = S(CDF_WedgeQuadCdf, 4);
    int a = S(ROW(WedgeAngleCdf, q, 5), 5);
    int ang = q * 5 + a, dist;
    if (ang >= 10 || ang == 5 || ang == 0)
        dist = S(CDF_WedgeDist2Cdf, 3) + 1;
    else
        dist = S(CDF_WedgeDist1Cdf, 4);
    WedgeIndex = W[ang][dist];
}
static void read_interintra_mode(int isWarp)
{
    int ctx = av2_size_group[MiSize];
    if (isWarp) {
        if (BW(MiSize) <= 64 && BH(MiSize) <= 64) {
            inter_intra = S(ROW(WarpInterIntraCdf, ctx, 2), 2);
            if (inter_intra)
                cov[CV_WARPII]++;
        } else
            inter_intra = 0;
    } else
        inter_intra = S(ROW(InterIntraCdf, ctx, 2), 2);
    if (inter_intra) {
        cov[CV_INTERINTRA]++;
        interintra_mode = S(ROW(InterIntraModeCdf, ctx, 4), 4);
        RefFrame[1] = INTRA_FRAME;
        AngleDeltaY = 0;
        AngleDeltaUV = 0;
        UVMode = DC_PRED;
        wedge_interintra = av2_wedge_bits[MiSize] == 0 ? 0 : S(CDF_WedgeInterIntraCdf, 2);
        if (wedge_interintra) {
            cov[CV_WEDGEII]++;
            read_wedge_mode();
            wedge_sign = 0;
        }
    }
}
static void motion_mode_allowed(int isC)
{
    for (int i = 0; i < 5; i++)
        AllowedMotionModes[i] = 0;
    if (YMode == WARPMV) {
        AllowedMotionModes[DELTAWARP] = 1;
        return;
    }
    if (YMode == WARP_NEWMV) {
        AllowedMotionModes[LOCALWARP] = WarpSampleFound[0];
        AllowedMotionModes[EXTENDWARP] = WarpSampleFound[0];
        AllowedMotionModes[DELTAWARP] = 1;
        return;
    }
    if (skip_mode || RefFrame[0] == INTRA_FRAME || use_bawp || RefFrame[0] == TIP_FRAME ||
        seg_feature_active(SEG_LVL_SKIP) || seg_feature_active(SEG_LVL_GLOBALMV) ||
        (isC && is_thin()))
        return;
    AllowedMotionModes[INTERINTRA] = !isC && MiSize >= BLOCK_8X8 && BW(MiSize) <= 64 && BH(MiSize) <= 64;
    if (RefFrame[0] == RefFrame[1])
        return;
    if (!cfg.force_integer_mv && (YMode == GLOBALMV || YMode == GLOBAL_GLOBALMV) &&
        cfg.GmType[RefFrame[0]] > 0)
        return;
    if (Min(BW(MiSize), BH(MiSize)) < 8)
        return;
    AllowedMotionModes[LOCALWARP] = !cfg.force_integer_mv && YMode == NEW_NEWMV && !use_optflow &&
                                    cfg.opfl_refine_type != REFINE_ALL && WarpSampleFound[0] &&
                                    WarpSampleFound[1];
}
static int warp_ctx_local(void)
{
    int ctx = 0, hw = 0;
    for (int n = 0; n < NNum; n++) {
        int m = NP(n)->MotionModes;
        if (m >= LOCALWARP)
            hw = 1;
        if (m == LOCALWARP)
            ctx++;
    }
    return ctx + hw;
}
static int read_motion_mode(int isC)
{
    motion_mode_allowed(isC);
    inter_intra = 0;
    int la = AllowedMotionModes[LOCALWARP] && cfg.frame_enabled_motion_modes[LOCALWARP];
    if (YMode == WARPMV)
        return DELTAWARP;
    if (YMode == WARP_NEWMV) {
        if (AllowedMotionModes[EXTENDWARP] && cfg.frame_enabled_motion_modes[EXTENDWARP]) {
            int ctx = 0;
            for (int n = 0; n < NNum; n++)
                ctx += NP(n)->MotionModes >= LOCALWARP;
            if (S(ROW(UseExtendWarpCdf, ctx, 2), 2))
                return EXTENDWARP;
        }
        if (la && S(ROW(UseLocalWarpCdf, warp_ctx_local(), 2), 2))
            return LOCALWARP;
        return DELTAWARP;
    }
    if (AllowedMotionModes[INTERINTRA] && cfg.frame_enabled_motion_modes[INTERINTRA]) {
        read_interintra_mode(0);
        if (inter_intra)
            return INTERINTRA;
    }
    if (la && S(ROW(UseLocalWarpCdf, warp_ctx_local(), 2), 2))
        return LOCALWARP;
    return SIMPLE;
}
static int is_switchable_refinemv(void)
{
    if (YMode == NEAR_NEARMV ||
        (YMode == JOINT_NEWMV && use_optflow && cfg.opfl_refine_type == REFINE_SWITCHABLE))
        return 0;
    return 1;
}
static void read_compound_type(int isC)
{
    comp_group_idx = 0;
    if (skip_mode || use_optflow || (YMode == JOINT_NEWMV && use_amvd) ||
        (use_refinemv && is_switchable_refinemv())) {
        compound_type = COMPOUND_AVERAGE;
        return;
    }
    if (isC) {
        int n = av2_wedge_bits[MiSize];
        if (cfg.enable_masked_compound && !is_thin()) {
            int bck = abs(rel_dist(cfg.OrderHint, cfg.OrderHints[RefFrame[1]]));
            int fwd = abs(rel_dist(cfg.OrderHints[RefFrame[0]], cfg.OrderHint));
            int offset = fwd == bck, ctxs[2] = {0, 0};
            for (int k = 0; k < NNumBuf; k++) {
                if (!NSingle[k])
                    ctxs[k] = NPB(k)->CompGroupIdxs;
                else if (NRefFrame[k][0] == cfg.FurthestFuture)
                    ctxs[k] = 2;
            }
            int ctx = ctxs[1] + ctxs[0] + (Min(ctxs[1], ctxs[0]) > 0) + offset * 6;
            comp_group_idx = S(ROW(CompGroupIdxCdf, ctx, 2), 2);
            if (comp_group_idx != 0 && use_refinemv) {
                cov[CV_DECIDEDAGAINST]++;
                DecidedAgainstRefinemv = 1;
                use_refinemv = 0;
            }
        }
        if (comp_group_idx == 0)
            compound_type = COMPOUND_AVERAGE;
        else
            compound_type = n == 0 ? COMPOUND_DIFFWTD : S(CDF_CompoundTypeCdf, 2);
        if (compound_type == COMPOUND_WEDGE) {
            cov[CV_WEDGE]++;
            read_wedge_mode();
            wedge_sign = L(1);
        } else if (compound_type == COMPOUND_DIFFWTD) {
            cov[CV_DIFFWTD]++;
            mask_type = L(1);
        }
    } else
        compound_type = inter_intra ? (wedge_interintra ? COMPOUND_WEDGE : COMPOUND_INTRA)
                                    : COMPOUND_AVERAGE;
}
static void read_refinemv(int isC)
{
    use_refinemv = 0;
    DecidedAgainstRefinemv = 0;
    if (!cfg.enable_refinemv || !isC)
        return;
    if (!((BW(MiSize) >= 16 || BH(MiSize) >= 16) && BW(MiSize) >= 8 && BH(MiSize) >= 8))
        return;
    int am = 1;
    if (skip_mode || YMode == GLOBAL_GLOBALMV || motion_mode != SIMPLE)
        am = 0;
    else if (cfg.opfl_refine_type == REFINE_SWITCHABLE && has_newmv(YMode) && !use_optflow)
        am = 0;
    if (!am)
        return;
    if (cfg.FrameType == SWITCH_FRAME || is_scaled(RefFrame[0], 1) || is_scaled(RefFrame[1], 1))
        return;
    int d0 = rel_dist(cfg.OrderHint, cfg.OrderHints[RefFrame[0]]);
    int d1 = rel_dist(cfg.OrderHint, cfg.OrderHints[RefFrame[1]]);
    if (!(d0 != 0 && d0 == -d1))
        return;
    if (is_switchable_refinemv()) {
        int ctx = 1 + (YMode - NEAR_NEARMV) + 6 * use_optflow;
        if (use_optflow && YMode > GLOBAL_GLOBALMV)
            ctx--;
        use_refinemv = S(ROW(UseRefinemvCdf, ctx, 2), 2);
    } else
        use_refinemv = 1;
    if (use_refinemv)
        cov[CV_REFINEMV]++;
}
static int read_warp_delta_param(int idx, int hp)
{
    int k = idx == 3 || idx == 4;
    int v = S(ROW(WarpDeltaParamLowCdf, k, 8), 8);
    if (hp && v == 7)
        v += S(ROW(WarpDeltaParamHighCdf, k, 8), 8);
    if (v != 0 && S(CDF_WarpDeltaParamSignCdf, 2))
        v = -v;
    return v * (1 << (10 + 1 - hp));
}
static void read_warp_delta(void)
{
    int p[6];
    memcpy(p, WarpParamStack[RefWarpIdx], sizeof p);
    int six = cfg.enable_six_param_warp_delta && RefWarpIdx == 1;
    if (YMode == WARP_NEWMV && (six || RefWarpIdx == 0)) {
        int pr = S(ROW(WarpDeltaPrecisionCdf, MiSize, 2), 2);
        p[0] = p[1] = 0;
        p[2] += read_warp_delta_param(2, pr);
        p[3] += read_warp_delta_param(3, pr);
        if (six) {
            cov[CV_SIXPARAM]++;
            p[4] += read_warp_delta_param(4, pr);
            p[5] += read_warp_delta_param(5, pr);
        } else {
            p[4] = -p[3];
            p[5] = p[2];
        }
    }
    reduce_warp_model(p);
    memcpy(LocalWarpParams[0], p, sizeof p);
    int cx, cy;
    get_warp_translation(LocalWarpParams[0], 0, MiRow, MiCol, MiSize, BlockMvs, &cx, &cy);
    LocalWarpParams[0][0] = cx;
    LocalWarpParams[0][1] = cy;
}
static void read_ref_frames(void)
{
    if (skip_mode) {
        for (int n = 0; n < NNumBuf; n++) {
            if (NRefFrame[n][0] == TIP_FRAME) {
                RefFrame[0] = Min(cfg.ClosestPast, cfg.ClosestFuture);
                RefFrame[1] = Max(cfg.ClosestPast, cfg.ClosestFuture);
                return;
            }
            if (is_inter_ref_frame(NRefFrame[n][0]) && is_inter_ref_frame(NRefFrame[n][1])) {
                RefFrame[0] = NRefFrame[n][0];
                RefFrame[1] = NRefFrame[n][1];
                return;
            }
            if (is_inter_ref_frame(NRefFrame[n][0]))
                break;
        }
        RefFrame[0] = cfg.SkipModeFrame[0];
        RefFrame[1] = cfg.SkipModeFrame[1];
        return;
    }
    int bw4 = Num4W(MiSize), bh4 = Num4H(MiSize);
    if (cfg.TipFrameMode != 0 && Min(bw4, bh4) >= 2 && MiSize == ChromaMiSize) {
        int ctx = 0;
        for (int n = 0; n < NNumBuf; n++)
            ctx += NRefFrame[n][0] == TIP_FRAME;
        if (S(ROW(TipModeCdf, ctx, 2), 2)) {
            cov[CV_TIP]++;
            RefFrame[0] = TIP_FRAME;
            RefFrame[1] = NONE;
            return;
        }
    }
    if (seg_feature_active(SEG_LVL_SKIP) || seg_feature_active(SEG_LVL_GLOBALMV)) {
        cov[CV_SKIPSEG]++;
        RefFrame[0] = cfg.SkipSegFrame;
        RefFrame[1] = NONE;
        return;
    }
    int cm = 0;
    if (cfg.reference_select && is_comp_ref_allowed()) {
        int ctx;
        if (NNumBuf == 2) {
            if (NSingle[0] && NSingle[1])
                ctx = check_backward(NRefFrame[0][0]) ^ check_backward(NRefFrame[1][0]);
            else if (NSingle[0])
                ctx = 2 + (check_backward(NRefFrame[0][0]) || NIntra[0]);
            else if (NSingle[1])
                ctx = 2 + (check_backward(NRefFrame[1][0]) || NIntra[1]);
            else
                ctx = 4;
        } else if (NNumBuf == 1)
            ctx = NSingle[0] ? check_backward(NRefFrame[0][0]) : 3;
        else
            ctx = 1;
        cm = S(ROW(CompModeCdf, ctx, 2), 2);
    }
    if (cm) {
        RefFrame[0] = RefFrame[1] = cfg.NumTotalRefs - 1;
        int nF = 0;
        for (int ref = 0; ref < cfg.NumTotalRefs - 1 && nF < 2; ref++) {
            int cr;
            if (nF == 0 && ref == 2)
                cr = 1;
            else if (nF == 0 && ref + 1 >= cfg.NumSameRefCompound && ref + 1 == cfg.NumTotalRefs - 1)
                cr = 1;
            else {
                int ctx = ref_ctx(ref);
                if (nF == 0)
                    cr = S(ROW(CompRef0Cdf, ctx * 6 + ref, 2), 2);
                else {
                    int bt = (cfg.FrameDistance[RefFrame[0]] >= 0) ^ (cfg.FrameDistance[ref] >= 0);
                    cr = S(ROW(CompRef1Cdf, ctx * 12 + bt * 6 + ref, 2), 2);
                }
            }
            if (cr) {
                RefFrame[nF++] = ref;
                if (ref < cfg.NumSameRefCompound)
                    ref--;
            }
        }
    } else {
        int ref;
        for (ref = 0; ref < cfg.NumTotalRefs - 1; ref++)
            if (S(ROW(SingleRefCdf, ref_ctx(ref) * 6 + ref, 2), 2))
                break;
        RefFrame[0] = ref;
        RefFrame[1] = NONE;
    }
}

static int cwp_tab[2][5] = {{8, 12, 4, 10, 6}, {8, 12, 4, 20, -4}};
static void read_use_amvd(void)
{
    if (!allow_amvd_mode(YMode))
        return;
    int index;
    if (YMode == NEAR_NEWMV)
        index = use_optflow ? 2 : 0;
    else if (YMode == NEW_NEARMV)
        index = use_optflow ? 3 : 1;
    else if (YMode == NEWMV)
        index = 4;
    else if (YMode == JOINT_NEWMV)
        index = use_optflow ? 6 : 5;
    else
        index = use_optflow ? 8 : 7;
    int ctx = 0;
    for (int n = 0; n < NNumBuf; n++)
        ctx += NRefFrame[n][0] == RefFrame[0] && NPB(n)->UsesAmvds;
    use_amvd = S(ROW(UseAmvdCdf, index * 3 + ctx, 2), 2);
    if (use_amvd)
        cov[CV_AMVD]++;
}
static void inter_block_mode_info(void)
{
    mrl_index = use_dip = fsc_mode = use_dpcm_y = use_dpcm_uv = PaletteSizeY = 0;
    use_most_probable_precision = 0;
    MvPrecision = cfg.FrameMvPrecision;
    IntraJointMode = DC_PRED;
    use_bawp = use_amvd = 0;
    read_ref_frames();
    int isC = is_inter_ref_frame(RefFrame[1]);
    if (isC)
        cov[CV_COMPOUND]++;
    DeriveWrl = !skip_mode && !isC && RefFrame[0] != TIP_FRAME && BW(MiSize) >= 8 && BH(MiSize) >= 8;
    dbl_find_mode_ctx(isC, MiRow, MiCol, RefFrame[0], RefFrame[1]);
    if (skip_mode) {
        YMode = NEAR_NEARMV;
        use_optflow = 0;
    } else if (seg_feature_active(SEG_LVL_SKIP) || seg_feature_active(SEG_LVL_GLOBALMV)) {
        YMode = GLOBALMV;
        use_optflow = 0;
    } else if (isC) {
        if (RefFrame[0] == RefFrame[1]) {
            cov[CV_SAMEREF]++;
            int v = S(ROW(CompoundModeSameRefsCdf, NewMvContext, 4), 4);
            YMode = v < 2 ? NEAR_NEARMV + v : NEAR_NEARMV + v + 1;
        } else {
            int f = abs(rel_dist(cfg.OrderHints[RefFrame[0]], cfg.OrderHint));
            int s2 = abs(rel_dist(cfg.OrderHints[RefFrame[1]], cfg.OrderHint));
            int ctx = is_same_side() || f != s2 ||
                      (cfg.OrderHints[RefFrame[0]] == RESTRICTED_OH) != (cfg.OrderHints[RefFrame[1]] == RESTRICTED_OH);
            if (S(ROW(IsJointCdf, ctx, 2), 2)) {
                cov[CV_JOINT]++;
                YMode = JOINT_NEWMV;
            } else
                YMode = NEAR_NEARMV + S(ROW(CompoundModeNonJointCdf, NewMvContext, 5), 5);
        }
        if (cfg.opfl_refine_type == REFINE_SWITCHABLE && opfl_allowed_for_refs(RefFrame[0], RefFrame[1]) &&
            BW(MiSize) >= 8 && BH(MiSize) >= 8 && YMode != GLOBAL_GLOBALMV) {
            use_optflow = S(ROW(UseOptflowCdf, YMode != NEAR_NEARMV, 2), 2);
            if (use_optflow)
                cov[CV_OPTFLOW]++;
        } else
            use_optflow = 0;
        read_use_amvd();
    } else {
        use_optflow = 0;
        if (RefFrame[0] == TIP_FRAME) {
            YMode = S(CDF_TipPredModeCdf, 2) ? NEWMV : NEARMV;
            read_use_amvd();
        } else {
            int is_warp = 0;
            if (cfg.allow_warpmv_mode && Min(BW(MiSize), BH(MiSize)) >= 8)
                is_warp = S(ROW(IsWarpCdf, WarpMvCount, 2), 2);
            if (is_warp) {
                int wm = cfg.force_integer_mv ? 1 : S(CDF_WarpMvCdf, 2);
                YMode = wm ? WARPMV : WARP_NEWMV;
                cov[wm ? CV_WARPMV : CV_WARPNEW]++;
            } else {
                YMode = NEARMV + S(ROW(SingleModeCdf, NewMvContext, 3), 3);
                read_use_amvd();
                if (cfg.allow_bawp && !is_scaled(RefFrame[0], 1) && Min(BW(MiSize), BH(MiSize)) >= 8 &&
                    cfg.FrameType != SWITCH_FRAME && YMode != GLOBALMV) {
                    use_bawp = S(CDF_UseBawpCdf, 2);
                    if (use_bawp) {
                        cov[CV_BAWP]++;
                        int ctx = YMode == NEARMV ? 0 : (YMode == NEWMV && use_amvd ? 1 : 2);
                        explicit_bawp = S(ROW(ExplicitBawpCdf, ctx, 2), 2);
                        if (explicit_bawp) {
                            cov[CV_EXPBAWP]++;
                            explicit_bawp_scale = S(CDF_ExplicitBawpScaleCdf, 2);
                        }
                    } else
                        explicit_bawp = 0;
                    if (use_bawp && HasChroma) {
                        cov[CV_BAWPCHROMA]++;
                        use_bawp_chroma = S(CDF_UseBawpChromaCdf, 2);
                    }
                }
            }
        }
    }
    if (skip_mode)
        dbl_find_mv_stack(isC, MiRow, MiCol, RefFrame[0], RefFrame[1], 0);
    else if (has_second_drl(YMode)) {
        cov[CV_SECONDDRL]++;
        int r0 = RefFrame[0], r1 = RefFrame[1];
        dbl_find_mv_stack(0, MiRow, MiCol, r0, NONE, 0);
        for (int i = 0; i < 6; i++)
            memcpy(RefStack0Mvs[i], RefStackMv[i][0], 8);
        dbl_find_mv_stack(0, MiRow, MiCol, r1, NONE, 0);
        for (int i = 0; i < 6; i++)
            memcpy(RefStack1Mvs[i], RefStackMv[i][0], 8);
    } else
        dbl_find_mv_stack(isC, MiRow, MiCol, RefFrame[0], RefFrame[1], 0);
    motion_mode = read_motion_mode(isC);
    if (motion_mode == EXTENDWARP)
        cov[CV_EXTWARP]++;
    if (motion_mode == LOCALWARP)
        cov[CV_LOCALWARP]++;
    if (motion_mode == DELTAWARP)
        cov[CV_DELTAWARP]++;
    RefWarpIdx = 0;
    if (YMode == WARPMV || motion_mode == DELTAWARP) {
        int idx;
        for (idx = 0; idx < 3; idx++)
            if (S(ROW(WarpIdxCdf, idx, 2), 2) == 0)
                break;
        RefWarpIdx = idx;
    }
    warpmv_with_mvd = (YMode == WARPMV && RefWarpIdx < 2) ? S(CDF_WarpWithMvdCdf, 2) : 0;
    if (YMode == JOINT_NEWMV) {
        jmvd_scale_mode = use_amvd ? S(CDF_JmvdAdaptiveScaleModeCdf, 3) : S(CDF_JmvdScaleModeCdf, 5);
        if (jmvd_scale_mode)
            cov[CV_JMVD]++;
    }
    RefMvIdx = 0;
    if (has_newmv(YMode) || has_nearmv(YMode)) {
        int m = cfg.max_drl_bits_minus_1 + 1;
        if (has_second_drl(YMode)) {
            RefMvIdx0 = read_drl_idx(0, m);
            int start = (RefFrame[0] == RefFrame[1] && YMode == NEAR_NEARMV) ? RefMvIdx0 + 1 : 0;
            RefMvIdx1 = read_drl_idx(start, m);
        } else
            RefMvIdx = read_drl_idx(0, m);
    }
    IsAdaptiveMvd = cfg.enable_adaptive_mvd && use_amvd;
    if (IsAdaptiveMvd) {
        MvPrecision = cfg.FrameMvPrecision;
        use_most_probable_precision = 1;
    } else if (cfg.enable_flex_mvres && cfg.UsePerBlockMvPrecision && has_newmv(YMode)) {
        int ctx = 0;
        for (int n = 0; n < NNum; n++)
            ctx += NP(n)->UseMostProbablePrecisions;
        use_most_probable_precision = S(ROW(UseMostProbablePrecisionCdf, ctx, 2), 2);
        if (use_most_probable_precision)
            MvPrecision = cfg.FrameMvPrecision;
        else {
            cov[CV_PBPREC]++;
            int c2 = 0;
            for (int n = 0; n < NNum; n++)
                if (NP(n)->MvPrecisions < cfg.FrameMvPrecision)
                    c2 = 1;
            int pb = S(ROW(PbMvPrecisionCdf, c2 * 3 + cfg.FrameMvPrecision - MV_PRECISION_HALF_PEL, 3), 3);
            int ap = Max(MV_PRECISION_ONE_PEL, cfg.FrameMvPrecision - 2) - pb;
            MvPrecision = ap <= MV_PRECISION_TWO_PEL ? ap - 1 : ap;
        }
    } else {
        MvPrecision = cfg.FrameMvPrecision;
        use_most_probable_precision = 1;
    }
    assign_mv(isC);
    if (motion_mode == DELTAWARP)
        read_warp_delta();
    if (YMode == WARPMV)
        read_interintra_mode(1);
    read_refinemv(isC);
    read_compound_type(isC);
    CwpIdx = CWP_EQUAL;
    if (cfg.enable_cwp) {
        if (isC && skip_mode)
            CwpIdx = RefStackCwp[RefMvIdx];
        else if (isC && !use_refinemv && compound_type == COMPOUND_AVERAGE && motion_mode == SIMPLE &&
                 !use_optflow) {
            if (YMode == NEAR_NEARMV || (YMode == JOINT_NEWMV && jmvd_scale_mode == 0)) {
                int idx;
                for (idx = 0; idx < 4; idx++)
                    if (S(ROW(CwpIdxCdf, idx, 2), 2) == 0)
                        break;
                CwpIdx = cwp_tab[is_same_side()][idx];
                cov[CV_CWP]++;
            }
        }
    }
    if (isC && cfg.opfl_refine_type == REFINE_ALL && compound_type == COMPOUND_AVERAGE &&
        YMode != GLOBAL_GLOBALMV && !skip_mode && CwpIdx == CWP_EQUAL &&
        opfl_allowed_for_refs(RefFrame[0], RefFrame[1]) && BW(MiSize) >= 8 && BH(MiSize) >= 8) {
        use_optflow = 1;
        cov[CV_REFINE_ALL]++;
    }
    if (skip_mode || use_optflow || use_refinemv || DecidedAgainstRefinemv || RefFrame[0] == TIP_FRAME)
        interp_filter = EIGHTTAP_SHARP;
    else if (cfg.interpolation_filter == SWITCHABLE) {
        int large = Min(BW(MiSize), BH(MiSize)) >= 8;
        int needs = !(motion_mode >= LOCALWARP || (large && YMode == GLOBALMV) ||
                      (large && YMode == GLOBAL_GLOBALMV));
        if (needs) {
            cov[CV_INTERP]++;
            int ctx = is_inter_ref_frame(RefFrame[1]) * 4, lt = 3, at = 3;
            if (NNum > 0 && (NP(0)->RefFrames[0] == RefFrame[0] || NP(0)->RefFrames[1] == RefFrame[0]))
                lt = NP(0)->InterpFilters;
            if (NNum > 1 && (NP(1)->RefFrames[0] == RefFrame[0] || NP(1)->RefFrames[1] == RefFrame[0]))
                at = NP(1)->InterpFilters;
            if (lt == at)
                ctx += lt;
            else if (lt == 3)
                ctx += at;
            else if (at == 3)
                ctx += lt;
            else
                ctx += 3;
            interp_filter = S(ROW(InterpFilterCdf, ctx, 3), 3);
        } else
            interp_filter = EIGHTTAP;
    } else
        interp_filter = cfg.interpolation_filter;
}

/* ---- 6.19.7.12 is_mv_valid (intra block copy conformance) ---- */
static int check_valid_local_ibc(int x, int y)
{
    int actCol, actRow;
    if ((!cfg.enable_sdp || !cfg.FrameIsIntra) && HasChroma) {
        actCol = ChromaMiCol;
        actRow = ChromaMiRow;
    } else {
        actCol = MiCol;
        actRow = MiRow;
    }
    if (x >= actCol * 4 && y >= actRow * 4)
        return 0;
    if (!MIp(y >> 2, x >> 2)->IBCCoded)
        return 0;
    int bufCol = x >> 6, bufRow = y >> 6, bufIdx = ibc_buffer_index(bufRow, bufCol);
    int inCur = bufCol == IBCBufferCurCol && bufRow == IBCBufferCurRow;
    if (!inCur && (!IBCBufferValid[bufIdx] || bufCol != IBCBufferCol[bufIdx] || bufRow != IBCBufferRow[bufIdx]))
        return 0;
    if (bufIdx == ibc_buffer_index(IBCBufferCurRow, IBCBufferCurCol) && !inCur) {
        int coloY = (y & 63) | (IBCBufferCurRow << 6), coloX = (x & 63) | (IBCBufferCurCol << 6);
        if (MIp(coloY >> 2, coloX >> 2)->IBCCoded)
            return 0;
    }
    return 1;
}
static int is_mv_valid(const int mv[2])
{
    if (!use_intrabc)
        return 1;
    int bw = BW(MiSize), bh = BH(MiSize);
    int bb = (mv[0] & 7) != 0, rb = (mv[1] & 7) != 0;
    int dR = mv[0] >> 3, dC = mv[1] >> 3;
    int top = MiRow * 4 + dR, left = MiCol * 4 + dC;
    int bottom = top + bh + bb, right = left + bw + rb;
    if (HasChroma) {
        left = ChromaMiCol * 4 + dC;
        top = ChromaMiRow * 4 + dR;
    }
    if (top < MiRowStart * 4 || left < MiColStart * 4 || bottom > MiRowEnd * 4 || right > MiColEnd * 4)
        return 0;
    if (allow_local_intrabc) {
        int tc = MiCol, tr = MiRow;
        if ((!cfg.enable_sdp || !cfg.FrameIsIntra) && HasChroma) {
            bw = BW(ChromaMiSize);
            tc = ChromaMiCol;
            bh = BH(ChromaMiSize);
            tr = ChromaMiRow;
        }
        int tt = tr * 4 + dR, tl = tc * 4 + dC;
        if (check_valid_local_ibc(tl, tt) && check_valid_local_ibc(tl + bw - 1 + rb, tt + bh - 1 + bb))
            return 1;
    }
    if (!allow_global_intrabc)
        return 0;
    int sbH = BH(cfg.SbSize);
    int aRow = (MiRow * 4) / sbH, a64Col = (MiCol * 4) >> 6;
    int sRow = (bottom - 1) / sbH, s64Col = (right - 1) >> 6;
    int a64Row = (MiRow * 4) >> 6;
    int isBL = (a64Col & 1) == 0 && (a64Row & 1) == 1;
    int res = (AllowExtraIBCRange && isBL) ? -1 : 0;
    int tot = ((MiColEnd - MiColStart - 1) >> 4) + 1;
    int aSb = aRow * tot + a64Col, sSb = sRow * tot + s64Col;
    if (sSb >= aSb - 4 - res)
        return 0;
    int grad = 4 + BW(cfg.SbSize) / 64, wf = grad * (aRow - sRow);
    if (sRow > aRow || s64Col >= a64Col - 4 + wf - res)
        return 0;
    return 1;
}
static void read_intrabc_info(void)
{
    cov[CV_INTRABC]++;
    IntraJointMode = DC_PRED;
    mrl_index = use_dip = fsc_mode = AngleDeltaY = use_bawp = use_amvd = 0;
    warpmv_with_mvd = use_refinemv = DecidedAgainstRefinemv = 0;
    use_dpcm_y = use_dpcm_uv = 0;
    CwpIdx = CWP_EQUAL;
    YMode = DC_PRED;
    UVMode = DC_PRED;
    motion_mode = SIMPLE;
    compound_type = COMPOUND_AVERAGE;
    PaletteSizeY = 0;
    interp_filter = BILINEAR;
    RefFrame[0] = INTRA_FRAME;
    RefFrame[1] = NONE;
    MvPrecision = cfg.force_integer_mv ? MV_PRECISION_ONE_PEL : MV_PRECISION_QUARTER_PEL;
    use_most_probable_precision = 0;
    DeriveWrl = 0;
    IsAdaptiveMvd = 0;
    dbl_find_mv_stack(0, MiRow, MiCol, RefFrame[0], RefFrame[1], 1);
    int m = cfg.max_bvp_drl_bits_minus_1 + 1;
    /* conforming streams only (6.19.7.12): retry the choices until
     * is_mv_valid( BlockMvs[ 0 ] ), rarely keep an invalid one (the
     * assembly must then report AV2_EFORMAT) */
    int save_nev = nev, tries = 0;
    uint16_t *save_cdf = malloc(AV2_CDF_CTX_BYTES);
    memcpy(save_cdf, mcdf, AV2_CDF_CTX_BYTES);
    for (;;) {
        MvPrecision = cfg.force_integer_mv ? MV_PRECISION_ONE_PEL : MV_PRECISION_QUARTER_PEL;
        intrabc_mode = S(CDF_IntrabcModeCdf, 2);
        RefMvIdx = 0;
        for (int idx = 0; idx < m; idx++) {
            if (L(1) == 0) {
                RefMvIdx = idx;
                break;
            }
            RefMvIdx = idx + 1;
        }
        if (intrabc_mode == 0 && !cfg.force_integer_mv) {
            cov[CV_IBCPREC]++;
            MvPrecision = S(CDF_IntrabcPrecisionCdf, 2) ? MV_PRECISION_QUARTER_PEL : MV_PRECISION_ONE_PEL;
        }
        assign_mv(0);
        if (is_mv_valid(BlockMvs[0]))
            break;
        if (++tries >= 64 || rndn(200) == 0) {
            model_fail = 1;
            cov[CV_IBCFAIL]++;
            break;
        }
        nev = save_nev;
        memcpy(mcdf, save_cdf, AV2_CDF_CTX_BYTES);
    }
    free(save_cdf);
    if (!model_fail)
        cov[CV_IBCVALID]++;
    if (cfg.FrameIsIntra && cfg.allow_screen_content_tools && cfg.enable_bawp) {
        int off = ROW(MorphPredCdf, nsum_np(offsetof(MMI, MorphPreds)), 2);
        int omv[2] = {BlockMvs[0][0] - 8, BlockMvs[0][1] - 8};
        int ok = is_mv_valid(omv);
        morph_pred = S_pick(off, 2, ok || rndn(50) == 0 ? rndn(2) : 0);
        if (morph_pred && !ok)
            model_fail = 1;
        if (morph_pred)
            cov[CV_MORPH]++;
    } else
        morph_pred = 0;
}
static int intrabc_ctx(void)
{
    int ctx = 0;
    for (int n = 0; n < NNum; n++)
        if (NP(n)->RefFrames[0] == INTRA_FRAME && NP(n)->IsInters)
            ctx++;
    return ctx;
}
static void intra_frame_mode_info(void)
{
    skip_flag = 0;
    if (cfg.SegIdPreSkip)
        intra_segment_id();
    skip_mode = 0;
    use_most_probable_precision = 0;
    MvPrecision = cfg.FrameMvPrecision;
    CwpIdx = CWP_EQUAL;
    motion_mode = SIMPLE;
    if (cfg.allow_intrabc && TreeType != CHROMA_PART && BW(MiSize) <= 64 && BH(MiSize) <= 64 &&
        MiSize != BLOCK_64X64)
        use_intrabc = S(ROW(IntrabcCdf, intrabc_ctx(), 2), 2);
    else
        use_intrabc = 0;
    if (use_intrabc)
        read_skip();
    else
        skip_flag = 0;
    if (!cfg.SegIdPreSkip)
        intra_segment_id();
    if (TreeType != CHROMA_PART) {
        read_gdf();
        read_cdef();
        read_ccso();
        read_delta_qindex();
    }
    ReadDeltas = 0;
    RefFrame[0] = INTRA_FRAME;
    RefFrame[1] = NONE;
    fsc_mode = 0;
    if (use_intrabc) {
        is_inter = 1;
        mrl_index = 0;
        read_intrabc_info();
    } else {
        is_inter = 0;
        intra_modes();
    }
}
static int get_segment_id(void)
{
    int xm = Min(cfg.MiCols - MiCol, Num4W(MiSize)), ym = Min(cfg.MiRows - MiRow, Num4H(MiSize));
    int seg = MAX_SEGMENTS - 1;
    for (int y = 0; y < ym; y++)
        for (int x = 0; x < xm; x++)
            seg = Min(seg, mPrevSeg[(MiRow + y) * mstride + MiCol + x]);
    return seg;
}
static void set_seg_pred(int v)
{
    for (int i = 0; i < Num4W(MiSize); i++)
        mAboveSegPred[MiCol + i] = (uint8_t)v;
    for (int i = 0; i < Num4H(MiSize); i++)
        mLeftSegPred[MiRow + i] = (uint8_t)v;
}
static void inter_segment_id(int preSkip)
{
    if (TreeType == CHROMA_PART) {
        segment_id = MIp(MiRow, MiCol)->SegmentIds;
        return;
    }
    if (!cfg.segmentation_enabled) {
        segment_id = 0;
        return;
    }
    int pred = get_segment_id();
    if (!cfg.segmentation_update_map) {
        segment_id = pred;
        return;
    }
    if (preSkip && !cfg.SegIdPreSkip) {
        segment_id = 0;
        return;
    }
    if (!preSkip && skip_flag) {
        set_seg_pred(0);
        read_segment_id();
        return;
    }
    if (cfg.segmentation_temporal_update == 1) {
        int ctx = mLeftSegPred[MiRow] + mAboveSegPred[MiCol];
        int sp = S(ROW(SegmentIdPredictedCdf, ctx, 2), 2);
        if (sp) {
            cov[CV_SEGPRED]++;
            segment_id = pred;
        } else
            read_segment_id();
        set_seg_pred(sp);
    } else
        read_segment_id();
}
static void read_skip_mode(void)
{
    if (seg_feature_active(SEG_LVL_SKIP) || seg_feature_active(SEG_LVL_GLOBALMV) ||
        !cfg.skip_mode_present || !is_comp_ref_allowed() || RegionType == INTRA_REGION)
        skip_mode = 0;
    else {
        int ctx = 0;
        for (int n = 0; n < NNumBuf; n++)
            ctx += NPB(n)->SkipModes;
        skip_mode = S(ROW(SkipModeCdf, ctx, 2), 2);
        if (skip_mode)
            cov[CV_SKIPMODE]++;
    }
}
static void read_is_inter(void)
{
    if (RegionType == INTRA_REGION)
        is_inter = 0;
    else if (skip_mode)
        is_inter = 1;
    else if (seg_feature_active(SEG_LVL_GLOBALMV))
        is_inter = 1;
    else if (TreeType == SHARED_PART && MiSize != ChromaMiSize)
        is_inter = 1;
    else {
        int ctx;
        if (NNumBuf == 2)
            ctx = (NIntra[0] && NIntra[1]) ? 3 : (NIntra[0] || NIntra[1]);
        else if (NNumBuf == 1)
            ctx = 2 * NIntra[0];
        else
            ctx = 0;
        is_inter = S(ROW(IsInterCdf, ctx, 2), 2);
    }
    if (!is_inter && cfg.allow_intrabc && BW(MiSize) <= 64 && BH(MiSize) <= 64 &&
        MiSize != BLOCK_64X64 && RegionType == MIXED_REGION) {
        use_intrabc = S(ROW(IntrabcCdf, intrabc_ctx(), 2), 2);
        if (use_intrabc)
            is_inter = 1;
    } else
        use_intrabc = 0;
}
static void inter_frame_mode_info(void)
{
    use_intrabc = 0;
    skip_flag = 0;
    inter_segment_id(1);
    read_skip_mode();
    read_is_inter();
    if (is_inter)
        read_skip();
    else
        skip_flag = 0;
    if (!cfg.SegIdPreSkip)
        inter_segment_id(0);
    Lossless = cfg.LosslessArray[segment_id];
    if (TreeType != CHROMA_PART) {
        read_gdf();
        read_cdef();
        read_ccso();
        read_delta_qindex();
    }
    ReadDeltas = 0;
    if (use_intrabc)
        read_intrabc_info();
    else if (is_inter) {
        cov[CV_INTER]++;
        inter_block_mode_info();
    } else {
        RefFrame[0] = INTRA_FRAME;
        RefFrame[1] = NONE;
        motion_mode = SIMPLE;
        fsc_mode = 0;
        use_most_probable_precision = 0;
        MvPrecision = cfg.FrameMvPrecision;
        CwpIdx = CWP_EQUAL;
        intra_modes();
    }
}
static void bru_mode_info(void)
{
    cov[bru_mode == BRU_INACTIVE ? CV_BRUINACTIVE : CV_BRU]++;
    use_intrabc = 0;
    skip_flag = 1;
    segment_id = 0;
    Lossless = cfg.LosslessArray[0];
    skip_mode = 0;
    is_inter = 1;
    RefFrame[0] = cfg.IsBridge ? 0 : cfg.bru_ref;
    RefFrame[1] = NONE;
    mrl_index = use_dip = fsc_mode = use_dpcm_y = use_dpcm_uv = PaletteSizeY = 0;
    MvPrecision = MV_PRECISION_ONE_PEL;
    use_most_probable_precision = 0;
    IntraJointMode = DC_PRED;
    use_bawp = use_amvd = 0;
    CwpIdx = CWP_EQUAL;
    CurrentQIndex = cfg.base_q_idx;
    use_optflow = use_refinemv = 0;
    YMode = NEWMV;
    motion_mode = SIMPLE;
    BlockMvs[0][0] = BlockMvs[0][1] = 0;
    interp_filter = EIGHTTAP_SHARP;
    read_gdf();
    read_ccso();
    for (int r = MiRow; r < MiRow + Num4H(MiSize); r++)
        mLeftSegPred[r] = 0;
    for (int c = MiCol; c < MiCol + Num4W(MiSize); c++)
        mAboveSegPred[c] = 0;
}

/* ---- 5.20.4.1 decode_block ---- */
static void add_neighbor(int nr, int nc)
{
    int sh = MiWLog2(cfg.SbSize);
    int above = (MiRow >> sh) != (nr >> sh);
    if (NNum < 2 && is_inside(nr, nc) && !above) {
        NPos[NNum][0] = nr;
        NPos[NNum][1] = nc;
        NNum++;
    }
    if (NNumBuf < 2 && is_inside(nr, nc)) {
        NPosBuf[NNumBuf][0] = nr;
        NPosBuf[NNumBuf][1] = nc;
        NNumBuf++;
    }
}
static void decode_block(int r, int c, int sub)
{
    MiRow = r;
    MiCol = c;
    MiSize = sub;
    int bw4 = Num4W(sub), bh4 = Num4H(sub);
    bw4_ = bw4;
    bh4_ = bh4;
    update_ibc_buffers(r, c);
    for (int y = 0; y < bh4; y++)
        for (int x = 0; x < bw4; x++)
            MIp(r + y, c + x)->IBCCoded = 1;
    if (HasChroma) {
        AvailUChroma = is_inside(ChromaMiRow - 1, ChromaMiCol);
        AvailLChroma = is_inside(ChromaMiRow, ChromaMiCol - 1);
    } else
        AvailUChroma = AvailLChroma = 0;
    NNum = NNumBuf = 0;
    add_neighbor(r + bh4 - 1, c - 1);
    add_neighbor(r - 1, c + bw4 - 1);
    add_neighbor(r, c - 1);
    add_neighbor(r - 1, c);
    for (int n = 0; n < NNumBuf; n++) {
        for (int l = 0; l < 2; l++)
            NRefFrame[n][l] = NPB(n)->RefFrames[l];
        NIntra[n] = !NPB(n)->IsInters;
        NSingle[n] = !is_inter_ref_frame(NRefFrame[n][1]);
    }
    if (bru_mode != BRU_ACTIVE)
        bru_mode_info();
    else if (cfg.FrameIsIntra)
        intra_frame_mode_info();
    else
        inter_frame_mode_info();
    palette_tokens();
    if (TreeType != CHROMA_PART)
        read_block_tx_size();
    if (skip_flag)
        for (int p = 0; p < 1 + 2 * HasChroma; p++) {
            int cc = p ? ChromaMiCol : MiCol, rr = p ? ChromaMiRow : MiRow;
            int w4 = p ? Num4W(ChromaMiSize) : bw4, h4 = p ? Num4H(ChromaMiSize) : bh4;
            int sx = p ? cfg.SubX : 0, sy = p ? cfg.SubY : 0;
            for (int i = cc >> sx; i < ((cc + w4) >> sx); i++)
                mAboveLevel[p][i] = mAboveDc[p][i] = 0;
            for (int i = rr >> sy; i < ((rr + h4) >> sy); i++)
                mLeftLevel[p][i] = mLeftDc[p][i] = 0;
        }
    if (model_fail) { /* the decoder stops the tile with AV2_EFORMAT */
        model_abort = 1;
        return;
    }
    int isC = is_inter_ref_frame(RefFrame[1]);
    for (int y = 0; y < bh4; y++)
        for (int x = 0; x < bw4; x++) {
            if (PlaneStart != 0)
                break;
            MMI *m = MIp(r + y, c + x);
            m->written = 1;
            m->IntraJointModes = IntraJointMode;
            m->YModes = YMode;
            m->AngleDeltaYs = AngleDeltaY;
            m->RefFrames[0] = RefFrame[0];
            m->RefFrames[1] = RefFrame[1];
            m->MiSizes[0] = MiSize;
            int w = bw4 * 4, h = bh4 * 4;
            m->TipSizes16x16 = cfg.enable_tip_refinemv ? (w == 256 && h == 256) : (w >= 16 && h >= 16);
            mLeftMiSizes[0][r + y] = (uint8_t)MiSize;
            mAboveMiSizes[0][c + x] = (uint8_t)MiSize;
            m->MiColStartGrid = MiColStart;
            m->MiRowStartGrid = MiRowStart;
            m->MiColEndGrid = MiColEnd;
            m->MiRowEndGrid = MiRowEnd;
            m->MiColBase[0] = MiCol;
            m->MiRowBase[0] = MiRow;
            if (is_inter) {
                if (!use_intrabc)
                    m->CompGroupIdxs = comp_group_idx;
                m->InterpFilters = interp_filter;
                for (int l = 0; l < 1 + isC; l++) {
                    memcpy(m->Mvs[l], BlockMvs[l], 8);
                    memcpy(m->SubMvs[l], BlockMvs[l], 8);
                }
            }
            m->SubPuColBase[0] = c;
            m->SubPuRowBase[0] = r;
            m->SubPuSize[0] = av2_max_tx_size_rect[MiSize];
        }
    if (HasChroma) {
        int uvs = !is_inter && (UVMode == SMOOTH_PRED || UVMode == SMOOTH_V_PRED || UVMode == SMOOTH_H_PRED);
        for (int y = 0; y < Num4H(ChromaMiSize); y++)
            for (int x = 0; x < Num4W(ChromaMiSize); x++) {
                MMI *m = MIp(ChromaMiRow + y, ChromaMiCol + x);
                m->written = 1;
                m->MiSizes[1] = ChromaMiSize;
                mLeftMiSizes[1][ChromaMiRow + y] = (uint8_t)ChromaMiSize;
                mAboveMiSizes[1][ChromaMiCol + x] = (uint8_t)ChromaMiSize;
                m->MiColBase[1] = ChromaMiCol;
                m->MiRowBase[1] = ChromaMiRow;
                m->UVSmooth = uvs;
                m->UVCfls = !is_inter && UVMode == UV_CFL_PRED;
                m->SubPuColBase[1] = ChromaMiCol;
                m->SubPuRowBase[1] = ChromaMiRow;
                m->SubPuSize[1] = av2_max_tx_size_rect[ChromaMiSize];
                m->RegionTypes = RegionType;
                m->ChromaSegmentIds = segment_id;
                m->ChromaQIndex = CurrentQIndex;
            }
    }
    take_snap(); /* compute_prediction( ); residual( ) are doubles */
    if (is_inter && motion_mode >= LOCALWARP)
        update_warp_param_bank(RefFrame, LocalWarpParams, 0);
    if (cfg.enable_refmvbank && bru_mode == BRU_ACTIVE && RefMvBankHits < 64) {
        if (is_inter)
            update_ref_mv_bank(RefFrame, BlockMvs, CwpIdx, 1);
        else
            update_ref_mv_count();
    }
    for (int y = 0; y < bh4; y++)
        for (int x = 0; x < bw4; x++) {
            if (PlaneStart != 0)
                break;
            MMI *m = MIp(r + y, c + x);
            for (int l = 0; l < 1 + isC; l++)
                memcpy(m->WarpParams[l], LocalWarpParams[l], 24);
            m->IsInters = is_inter;
            m->SkipModes = skip_mode;
            m->Skips = skip_flag;
            m->CwpIdxs = CwpIdx;
            m->FscModes = fsc_mode;
            m->UsesMrls = mrl_index > 0 ? (mrl_sec_index ? 2 : 1) : 0;
            m->UsesAmvds = use_amvd;
            m->UseDip = use_dip;
            m->UseMostProbablePrecisions = use_most_probable_precision;
            m->MvPrecisions = use_intrabc ? cfg.FrameMvPrecision : MvPrecision;
            m->MorphPreds = use_intrabc && morph_pred;
            m->SegmentIds = segment_id;
            m->PaletteSizes = PaletteSizeY;
            for (int i = 0; i < PaletteSizeY; i++)
                m->PaletteColors[i] = palette_colors_y[i];
            m->MotionModes = motion_mode;
            m->LumaQIndex = CurrentQIndex;
        }
    if (PlaneStart == 0) {
        int meth = 0;
        if (isC && opfl_allowed_for_refs(RefFrame[0], RefFrame[1]) && use_optflow)
            meth = 1;
        else if (isC && compound_type == COMPOUND_AVERAGE && use_refinemv)
            meth = 2;
        else if (RefFrame[0] == TIP_FRAME) {
            static const int twf[8] = {8, 12, 16, 18, 20, 4, 6, -4};
            if (twf[cfg.tip_global_wtd_index] == CWP_EQUAL && cfg.enable_tip_refinemv &&
                cfg.NumFutureRefs > 0 && cfg.NumPastRefs > 0)
                meth = LumaUseOptflowRefinement ? 1 : 2;
        }
        if (meth == 1)
            cov[CV_MF1]++;
        if (meth == 2)
            cov[CV_MF2]++;
        mfm[nmfm++] = (MfEv){r, c, sub, meth};
    }
}

/* ---- model tile driver (5.20.1 per-tile steps + 5.20.2.1) ---- */
static void model_tile(void)
{
    int sh = MiHLog2(cfg.SbSize), al = 1 << sh;
    for (int r = MiRowStart; r < ((MiRowEnd + al - 1) >> sh) << sh; r++)
        for (int c = MiColStart; c < ((MiColEnd + al - 1) >> sh) << sh; c++) {
            MIp(r, c)->IBCCoded = 0;
            MIp(r, c)->RefFrames[0] = NONE; /* mvpred "not yet written" (contract) */
        }
    CurrentQIndex = cfg.base_q_idx;
    clear_above_context();
    for (int p = 0; p < 3; p++)
        for (int c = 0; c < 16; c++) {
            for (int i = 0; i < 18; i++) {
                int mn = av2_wiener_ns_taps_min[p != 0][i], k = av2_wiener_ns_taps_k[p != 0][i];
                RefLrWienerNs[p][c][0][i] = mn + ((1 << k) >> 1);
            }
            WienerNsPtr[p][c] = WienerNsBankSize[p][c] = 0;
        }
    int s4 = Num4W(cfg.SbSize);
    for (int r = MiRowStart; r < MiRowEnd; r += s4) {
        clear_left_context();
        LeftRowStart = r;
        for (int i = 0; i < 4; i++)
            IBCBufferValid[i] = 0;
        IBCBufferCurRow = r >> 4;
        IBCBufferCurCol = 0;
        for (int c = MiColStart; c < MiColEnd; c += s4) {
            reset_refmv_bank(r, c, s4, r == MiRowStart);
            ReadDeltas = cfg.delta_q_present;
            clear_cdef(r, c);
            clear_block_decoded_flags(r, c, s4);
            if (cfg.IsBridge)
                bru_mode = BRU_INACTIVE;
            else if (BruTileActive)
                bru_mode = S(CDF_BruModeCdf, 3);
            else
                bru_mode = cfg.use_bru ? BRU_INACTIVE : BRU_ACTIVE;
            MIp(r, c)->BruModes = bru_mode;
            RegionType = MIXED_REGION;
            TreeType = SHARED_PART;
            PlaneStart = 0;
            PlaneEnd = cfg.NumPlanes;
            decode_partition(r, c, cfg.SbSize, BLOCK_INVALID, 0, 1,
                             cfg.enable_extended_sdp && !cfg.FrameIsIntra);
            if (model_abort)
                return;
        }
    }
}

/* ======================================================================
 * assembly side: context, test doubles, comparison
 * ==================================================================== */
static uint8_t *ctx;   /* AV2D */
static uint8_t *acdf;  /* asm tile CDF context */
#define F32(off) (*(int32_t *)(ctx + (off)))
#define F16(off) (*(int16_t *)(ctx + (off)))
#define F8(off) (*(int8_t *)(ctx + (off)))
#define FPTR(off) (*(uint8_t **)(ctx + (off)))
static const char *phase = "";

static int entropy_mode;
int __wrap_av2_read_symbol(uint16_t *row, int N)
{
    int off = (int)((uint8_t *)row - acdf);
    if (rd_ev >= nev) {
        FAIL("%s: extra S() read (off %d N %d) at block (%d,%d)\n", phase, off, N,
             F32(AV2D_MiRow), F32(AV2D_MiCol));
        exit(1);
    }
    Ev e = evs[rd_ev++];
    if (e.kind != 0 || e.off != off || e.n != N) {
        FAIL("%s: event %d: asm S(off %d N %d) model %s(off %d N %d) block (%d,%d) size %d\n",
             phase, rd_ev - 1, off, N, e.kind ? "L" : "S", e.off, e.n, F32(AV2D_MiRow),
             F32(AV2D_MiCol), F32(AV2D_MiSize));
        exit(1);
    }
    if (entropy_mode) {
        int v = (int)call15((int (*)(void))__real_av2_read_symbol, ctx, (uint64_t)row, (uint64_t)N, 0);
        if (v != e.val) {
            FAIL("%s: event %d: entropy decoder returned %d, model coded %d\n", phase, rd_ev - 1, v, e.val);
            exit(1);
        }
        return v;
    }
    adapt_cdf(row, N, e.val);
    return e.val;
}
int __wrap_av2_read_literal(int n)
{
    if (rd_ev >= nev) {
        FAIL("%s: extra L(%d)\n", phase, n);
        exit(1);
    }
    Ev e = evs[rd_ev++];
    if (e.kind != 1 || e.n != n) {
        FAIL("%s: event %d: asm L(%d) model %s(off %d n %d) block (%d,%d)\n", phase,
             rd_ev - 1, n, e.kind ? "L" : "S", e.off, e.n, F32(AV2D_MiRow), F32(AV2D_MiCol));
        exit(1);
    }
    if (entropy_mode) {
        int v = (int)call15((int (*)(void))__real_av2_read_literal, ctx, (uint64_t)n, 0, 0);
        if (v != e.val) {
            FAIL("%s: event %d: entropy L(%d) returned %d, model coded %d\n", phase, rd_ev - 1, n, v, e.val);
            exit(1);
        }
    }
    return e.val;
}
int av2_get_relative_dist(int a, int b) { return rel_dist(a, b); }
static void export_mvpred(void)
{
    F32(AV2D_NumMvFound) = NumMvFound;
    memcpy(ctx + AV2D_RefStackMv, RefStackMv, sizeof RefStackMv);
    memcpy(ctx + AV2D_RefStackCwp, RefStackCwp, sizeof RefStackCwp);
    memcpy(ctx + AV2D_GlobalMvs, GlobalMvs, sizeof GlobalMvs);
    memcpy(ctx + AV2D_WarpParamStack, WarpParamStack, sizeof WarpParamStack);
}
int av2_find_mv_stack(int isCompound)
{
    dbl_find_mv_stack(isCompound, F32(AV2D_MiRow), F32(AV2D_MiCol), F32(AV2D_RefFrame),
                      F32(AV2D_RefFrame + 4), F32(AV2D_use_intrabc));
    export_mvpred();
    return 0;
}
void av2_find_mode_ctx(int isCompound)
{
    dbl_find_mode_ctx(isCompound, F32(AV2D_MiRow), F32(AV2D_MiCol), F32(AV2D_RefFrame),
                      F32(AV2D_RefFrame + 4));
    F32(AV2D_NewMvContext) = NewMvContext;
    F32(AV2D_WarpMvCount) = WarpMvCount;
    F32(AV2D_WarpSampleFound) = WarpSampleFound[0];
    F32(AV2D_WarpSampleFound + 4) = WarpSampleFound[1];
}
uint64_t av2_get_warp_motion_vector(const int *p, int prec)
{
    return dbl_warp_mv(p, prec, F32(AV2D_MiRow), F32(AV2D_MiCol));
}
uint64_t av2_get_mv_projection(uint64_t mv, int num, int den)
{
    int m[2], o[2];
    unpack_mv(mv, m);
    get_mv_projection(m, num, den, o);
    return pack_mv(o[0], o[1]);
}
void av2_reduce_warp_model(int *p) { reduce_warp_model(p); }
typedef struct { int64_t cx, cy; } Pair;
Pair av2_get_warp_translation(const int *p, int refList)
{
    int bmv[2][2], cx, cy;
    memcpy(bmv, ctx + AV2D_BlockMvs, sizeof bmv);
    get_warp_translation(p, refList, F32(AV2D_MiRow), F32(AV2D_MiCol), F32(AV2D_MiSize), bmv, &cx, &cy);
    return (Pair){cx, cy};
}
int av2_read_cfl_alphas(void) { return 0; }
int av2_residual(void) { return 0; }
void av2_motion_field_storage(int r, int c, int b, int m) { mfa[nmfa++] = (MfEv){r, c, b, m}; }
int av2_compute_prediction(void)
{
    if (rd_snap >= nsnap) {
        FAIL("%s: extra block at (%d,%d)\n", phase, F32(AV2D_MiRow), F32(AV2D_MiCol));
        exit(1);
    }
    Snap *s = &snaps[rd_snap++];
    int bad = 0;
#define CK(field, off)                                                         \
    if (s->field != F32(off)) {                                                \
        FAIL("%s: block %d (%d,%d): %s asm %d model %d\n", phase, rd_snap - 1,  \
             s->MiRow, s->MiCol, #field, F32(off), s->field);                  \
        bad = 1;                                                               \
    }
    CK(MiRow, AV2D_MiRow); CK(MiCol, AV2D_MiCol); CK(MiSize, AV2D_MiSize);
    CK(HasChroma, AV2D_HasChroma); CK(AvailU, AV2D_AvailU); CK(AvailL, AV2D_AvailL);
    CK(PlaneStart, AV2D_PlaneStart); CK(PlaneEnd, AV2D_PlaneEnd);
    CK(TreeType, AV2D_TreeType); CK(RegionType, AV2D_RegionType);
    CK(segment_id, AV2D_segment_id); CK(Lossless, AV2D_Lossless);
    CK(YMode, AV2D_YMode); CK(PaletteSizeY, AV2D_PaletteSizeY);
    CK(RefFrame[0], AV2D_RefFrame); CK(RefFrame[1], AV2D_RefFrame + 4);
    CK(TxSize, AV2D_TxSize); CK(use_intrabc, AV2D_use_intrabc);
    CK(is_inter, AV2D_is_inter); CK(skip_flag, AV2D_skip_flag);
    CK(fsc_mode, AV2D_fsc_mode); CK(skip_mode, AV2D_skip_mode);
    CK(motion_mode, AV2D_motion_mode); CK(compound_type, AV2D_compound_type);
    CK(interp_filter, AV2D_interp_filter); CK(CwpIdx, AV2D_CwpIdx);
    CK(MvPrecision, AV2D_MvPrecision); CK(CurrentQIndex, AV2D_CurrentQIndex);
    CK(IntraJointMode, AV2D_IntraJointMode); CK(bru_mode, AV2D_bru_mode);
    CK(use_dpcm_y, AV2D_use_dpcm_y); CK(use_dip, AV2D_use_dip);
    CK(MrlIndex, AV2D_MrlIndex); CK(use_optflow, AV2D_use_optflow);
    CK(use_refinemv, AV2D_use_refinemv); CK(use_amvd, AV2D_use_amvd);
    CK(use_bawp, AV2D_use_bawp); CK(inter_intra, AV2D_inter_intra);
    CK(RefMvIdx, AV2D_RefMvIdx); CK(DeriveWrl, AV2D_DeriveWrl);
    CK(DecidedAgainstRefinemv, AV2D_DecidedAgainstRefinemv);
    CK(comp_group_idx, AV2D_comp_group_idx); CK(IsAdaptiveMvd, AV2D_IsAdaptiveMvd);
    CK(RefWarpIdx, AV2D_RefWarpIdx); CK(warpmv_with_mvd, AV2D_warpmv_with_mvd);
    if (s->HasChroma) {
        CK(ChromaMiRow, AV2D_ChromaMiRow); CK(ChromaMiCol, AV2D_ChromaMiCol);
        CK(ChromaMiSize, AV2D_ChromaMiSize); CK(AvailUChroma, AV2D_AvailUChroma);
        CK(AvailLChroma, AV2D_AvailLChroma);
    }
    if (!s->is_inter || s->use_intrabc) {
        CK(UVMode, AV2D_UVMode); CK(AngleDeltaY, AV2D_AngleDeltaY);
        if (s->HasChroma) {
            CK(AngleDeltaUV, AV2D_AngleDeltaUV); CK(use_dpcm_uv, AV2D_use_dpcm_uv);
            CK(CflAllowedInSdp, AV2D_CflAllowedInSdp);
        }
        if (s->use_dip) {
            CK(dip_mode, AV2D_dip_mode); CK(dip_transpose, AV2D_dip_transpose);
        }
        if (s->MrlIndex)
            CK(mrl_sec_index, AV2D_mrl_sec_index);
    }
    if (s->is_inter) {
        for (int l = 0; l < 2; l++)
            for (int k = 0; k < 2; k++)
                if (s->BlockMvs[l][k] != F32(AV2D_BlockMvs + (l * 2 + k) * 4) &&
                    (l == 0 || is_inter_ref_frame(s->RefFrame[1]))) {
                    FAIL("%s: block %d (%d,%d): BlockMvs[%d][%d] asm %d model %d\n", phase,
                         rd_snap - 1, s->MiRow, s->MiCol, l, k,
                         F32(AV2D_BlockMvs + (l * 2 + k) * 4), s->BlockMvs[l][k]);
                    bad = 1;
                }
        if (s->use_intrabc)
            CK(morph_pred, AV2D_morph_pred);
        if (s->inter_intra) {
            CK(interintra_mode, AV2D_interintra_mode);
            CK(wedge_interintra, AV2D_wedge_interintra);
        }
        if (s->compound_type == COMPOUND_WEDGE) {
            CK(WedgeIndex, AV2D_WedgeIndex); CK(wedge_sign, AV2D_wedge_sign);
        }
        if (s->compound_type == COMPOUND_DIFFWTD)
            CK(mask_type, AV2D_mask_type);
        if (s->use_bawp) {
            CK(explicit_bawp, AV2D_explicit_bawp);
            if (s->explicit_bawp)
                CK(explicit_bawp_scale, AV2D_explicit_bawp_scale);
            if (s->HasChroma)
                CK(use_bawp_chroma, AV2D_use_bawp_chroma);
        }
        if (s->YMode == JOINT_NEWMV)
            CK(jmvd_scale_mode, AV2D_jmvd_scale_mode);
        if (s->motion_mode == DELTAWARP)
            for (int i = 0; i < 6; i++)
                if (s->LocalWarpParams[i] != F32(AV2D_LocalWarpParams + i * 4)) {
                    FAIL("%s: block %d: LocalWarpParams[%d] asm %d model %d\n", phase,
                         rd_snap - 1, i, F32(AV2D_LocalWarpParams + i * 4), s->LocalWarpParams[i]);
                    bad = 1;
                }
    }
    if (s->PlaneStart == 0 && s->PaletteSizeY) {
        for (int i = 0; i < s->PaletteSizeY; i++)
            if ((uint16_t)F16(AV2D_palette_colors_y + 2 * i) != s->palette_colors_y[i]) {
                FAIL("%s: block %d palette color %d\n", phase, rd_snap - 1, i);
                bad = 1;
            }
        int bw = BW(s->MiSize), bh = BH(s->MiSize);
        for (int y = 0; y < bh && !bad; y++)
            for (int x = 0; x < bw; x++)
                if (ctx[AV2D_ColorMapY + y * 64 + x] != s->ColorMapY[y][x]) {
                    FAIL("%s: block %d ColorMapY[%d][%d] asm %d model %d\n", phase,
                         rd_snap - 1, y, x, ctx[AV2D_ColorMapY + y * 64 + x], s->ColorMapY[y][x]);
                    bad = 1;
                    break;
                }
    }
#undef CK
    if (bad)
        exit(1);
    return 0;
}

/* ======================================================================
 * frame setup: random configuration, AV2D context and model arrays
 * ==================================================================== */
static uint8_t *amalloc(size_t n)
{
    uint8_t *p = aligned_alloc(64, (n + 63) & ~(size_t)63);
    if (!p) {
        fprintf(stderr, "out of memory\n");
        exit(2);
    }
    memset(p, 0, (n + 63) & ~(size_t)63);
    return p;
}
static int bit(void) { return rndn(2); }

static void random_config(int intra, int iter)
{
    memset(&cfg, 0, sizeof cfg);
    cfg.FrameIsIntra = intra;
    cfg.FrameType = intra ? (bit() ? 0 : 2) : (rndn(8) == 0 ? SWITCH_FRAME : 1);
    cfg.NumPlanes = rndn(4) ? 3 : 1;
    cfg.SubX = cfg.SubY = 1;
    cfg.BitDepth = bit() ? 10 : 8;
    cfg.MaxQ = cfg.BitDepth == 8 ? 255 : 303;
    static const int sbs[3] = {BLOCK_64X64, BLOCK_128X128, BLOCK_256X256};
    cfg.SbSize = sbs[rndn(3)];
    cfg.FrameWidth = 8 + rndn(iter % 3 == 0 ? 600 : 300);
    cfg.FrameHeight = 8 + rndn(iter % 3 == 0 ? 400 : 200);
    cfg.MiCols = 2 * ((cfg.FrameWidth + 7) >> 3);
    cfg.MiRows = 2 * ((cfg.FrameHeight + 7) >> 3);
    cfg.enable_sdp = bit();
    cfg.enable_extended_sdp = bit();
    cfg.enable_ext_partitions = rndn(4) != 0;
    cfg.enable_uneven_4way_partitions = rndn(4) != 0;
    cfg.MaxPbAspectRatio = 1 << (1 + rndn(3));
    cfg.enable_ext_seg = bit();
    cfg.enable_dip = bit();
    cfg.enable_mrls = bit();
    cfg.enable_cfl_intra = bit();
    cfg.enable_mhccp = bit();
    cfg.enable_idtx_intra = bit();
    cfg.enable_refmvbank = bit();
    cfg.enable_bawp = bit();
    cfg.enable_cwp = bit();
    cfg.enable_refinemv = rndn(4) != 0;
    cfg.enable_tip_refinemv = bit();
    cfg.enable_adaptive_mvd = bit();
    cfg.enable_mvd_sign_derive = bit();
    cfg.enable_flex_mvres = bit();
    cfg.enable_masked_compound = rndn(4) != 0;
    cfg.enable_six_param_warp_delta = bit();
    cfg.reduced_tx_part_set = bit();
    cfg.enable_ccso = bit();
    cfg.allow_screen_content_tools = bit();
    cfg.allow_intrabc = cfg.allow_screen_content_tools && bit();
    cfg.force_integer_mv = rndn(4) == 0;
    allow_local_intrabc = bit();
    allow_global_intrabc = !allow_local_intrabc || bit();
    cfg.max_bvp_drl_bits_minus_1 = rndn(3);
    cfg.max_drl_bits_minus_1 = rndn(5);
    cfg.segmentation_enabled = bit();
    if (cfg.segmentation_enabled) {
        cfg.SegIdPreSkip = bit();
        cfg.segmentation_update_map = intra ? 1 : bit();
        cfg.segmentation_temporal_update = intra ? 0 : bit();
        cfg.LastActiveSegId = rndn(cfg.enable_ext_seg ? 16 : 8);
        for (int s = 0; s < MAX_SEGMENTS; s++) {
            for (int f = 0; f < SEG_LVL_MAX; f++)
                cfg.FeatureEnabled[s][f] = rndn(6) == 0;
            cfg.LosslessArray[s] = rndn(3) == 0;
            cfg.HasLosslessSegment |= cfg.LosslessArray[s];
        }
    } else
        cfg.LosslessArray[0] = rndn(8) == 0, cfg.HasLosslessSegment = cfg.LosslessArray[0];
    cfg.delta_q_present = bit();
    cfg.delta_q_res = rndn(4);
    cfg.base_q_idx = 1 + rndn(cfg.MaxQ);
    cfg.TxMode = rndn(4) ? TX_MODE_SELECT : 1;
    cfg.cdef_frame_enable = bit();
    cfg.cdef_on_skip_txfm_frame_enable = bit();
    cfg.CdefStrengths = 1 + rndn(8);
    cfg.gdf_frame_enable = bit();
    cfg.gdf_per_block = bit();
    cfg.GdfBlkSize = BW(cfg.SbSize) * (cfg.SbSize == BLOCK_256X256 ? 1 : 1 + bit());
    cfg.CcsoLumaSizeLog2 = 6 + rndn(3);
    for (int p = 0; p < 3; p++) {
        cfg.ccso_planes[p] = p < cfg.NumPlanes && bit();
        cfg.sb_reuse_ccso[p] = rndn(4) == 0;
        cfg.FrameRestorationType[p] = p < cfg.NumPlanes ? rndn(4) : 0;
        if (p > 0 && cfg.FrameRestorationType[p] == RESTORE_PC_WIENER)
            cfg.FrameRestorationType[p] = RESTORE_WIENER_NONSEP;
        cfg.LoopRestorationSize[p] = (p ? 32 : 64) << rndn(3);
        cfg.frame_filters_on[p] = rndn(4) == 0;
    }
    cfg.FrameMvPrecision = cfg.force_integer_mv ? MV_PRECISION_ONE_PEL : 4 + rndn(3);
    cfg.UsePerBlockMvPrecision = cfg.force_integer_mv ? 0 : cfg.enable_flex_mvres;
    cfg.NumTotalRefs = 1 + rndn(7);
    cfg.NumSameRefCompound = rndn(cfg.NumTotalRefs + 1);
    cfg.reference_select = rndn(4) != 0;
    cfg.skip_mode_present = bit();
    cfg.TipFrameMode = rndn(3) == 0 ? 1 : 0;
    cfg.OrderHintBits = 7;
    cfg.OrderHint = 20 + rndn(20);
    for (int i = 0; i < 7; i++) {
        cfg.OrderHints[i] = rndn(10) == 0 ? RESTRICTED_OH
                           : rndn(3) ? cfg.OrderHint + (bit() ? 1 : -1) * (1 + rndn(2))
                                     : cfg.OrderHint - 8 + rndn(17);
        cfg.FrameDistance[i] = cfg.OrderHints[i] == RESTRICTED_OH ? 0 : cfg.OrderHint - cfg.OrderHints[i];
        cfg.GmType[i] = rndn(3);
        cfg.ref_frame_idx[i] = rndn(16);
    }
    if (rndn(3) == 0) /* symmetric references: refine MV / DMVR paths */
        for (int i = 0; i < 7; i++) {
            cfg.OrderHints[i] = cfg.OrderHint + ((i & 1) ? 1 : -1) * (1 + (i >> 2));
            cfg.FrameDistance[i] = cfg.OrderHint - cfg.OrderHints[i];
        }
    for (int i = 0; i < 16; i++) {
        cfg.RefFrameWidth[i] = rndn(5) == 0 ? cfg.FrameWidth * 2 : cfg.FrameWidth;
        cfg.RefFrameHeight[i] = cfg.FrameHeight;
    }
    cfg.ClosestPast = rndn(cfg.NumTotalRefs);
    cfg.ClosestFuture = rndn(cfg.NumTotalRefs);
    cfg.FurthestFuture = rndn(cfg.NumTotalRefs);
    cfg.SkipSegFrame = rndn(cfg.NumTotalRefs);
    cfg.SkipModeFrame[0] = rndn(cfg.NumTotalRefs);
    cfg.SkipModeFrame[1] = rndn(cfg.NumTotalRefs);
    cfg.NumPastRefs = rndn(3);
    cfg.NumFutureRefs = rndn(3);
    cfg.tip_global_wtd_index = rndn(8);
    cfg.allow_bawp = bit();
    cfg.allow_warpmv_mode = bit();
    cfg.opfl_refine_type = rndn(4);
    cfg.interpolation_filter = rndn(5);
    for (int i = 0; i < 5; i++)
        cfg.frame_enabled_motion_modes[i] = rndn(4) != 0;
    cfg.use_bru = !intra && rndn(5) == 0;
    cfg.bru_ref = rndn(cfg.NumTotalRefs);
    cfg.IsBridge = !intra && rndn(25) == 0;
    /* tiles: 1-2 columns, 1-2 rows on superblock boundaries */
    int s4 = Num4W(cfg.SbSize);
    int sbc = (cfg.MiCols + s4 - 1) / s4, sbr = (cfg.MiRows + s4 - 1) / s4;
    cfg.TileCols = sbc > 1 && bit() ? 2 : 1;
    cfg.TileRows = sbr > 1 && bit() ? 2 : 1;
    cfg.MiColStarts[0] = 0;
    cfg.MiColStarts[cfg.TileCols] = cfg.MiCols;
    if (cfg.TileCols == 2)
        cfg.MiColStarts[1] = (1 + rndn(sbc - 1)) * s4;
    cfg.MiRowStarts[0] = 0;
    cfg.MiRowStarts[cfg.TileRows] = cfg.MiRows;
    if (cfg.TileRows == 2)
        cfg.MiRowStarts[1] = (1 + rndn(sbr - 1)) * s4;
    for (int t = 0; t < 4; t++)
        cfg.BruTileActive[t] = cfg.use_bru && bit();
}

static uint8_t *a_prevseg;
static void setup_frame(void)
{
    mstride = ((cfg.FrameWidth + 7) >> 2) + MI_PAD + 1;
    mstride &= ~1;
    mrows = ((cfg.FrameHeight + 7) >> 2) + MI_PAD + 1;
    mrows &= ~1;
    size_t nmi = (size_t)mstride * mrows;
    ctx = amalloc(AV2D_SIZE);
    acdf = amalloc(AV2_CDF_CTX_BYTES);
    FPTR(AV2D_cdf_tile) = acdf;
    F32(AV2D_mi_stride) = mstride;
    F32(AV2D_mi_rows_alloc) = mrows;
    FPTR(AV2D_mi) = amalloc(nmi * MI_SIZE_BYTES);
    FPTR(AV2D_warp_params) = amalloc(nmi * WARP_MI_BYTES);
    FPTR(AV2D_pal_colors) = amalloc(nmi * PAL_MI_BYTES);
    a_prevseg = amalloc(nmi);
    FPTR(AV2D_PrevSegmentIds) = a_prevseg;
    for (int p = 0; p < 3; p++) {
        *(uint8_t **)(ctx + AV2D_AboveLevelContext + 8 * p) = amalloc((size_t)mstride);
        *(uint8_t **)(ctx + AV2D_AboveDcContext + 8 * p) = amalloc((size_t)mstride);
        *(uint8_t **)(ctx + AV2D_LeftLevelContext + 8 * p) = amalloc((size_t)mrows);
        *(uint8_t **)(ctx + AV2D_LeftDcContext + 8 * p) = amalloc((size_t)mrows);
    }
    for (int p = 0; p < 2; p++) {
        *(uint8_t **)(ctx + AV2D_AboveMiSizes + 8 * p) = amalloc((size_t)mstride);
        *(uint8_t **)(ctx + AV2D_LeftMiSizes + 8 * p) = amalloc((size_t)mrows);
    }
    FPTR(AV2D_AboveSegPredContext) = amalloc((size_t)mstride);
    FPTR(AV2D_LeftSegPredContext) = amalloc((size_t)mrows);
    cdef_stride = (mstride >> 4) + 1;
    F32(AV2D_cdef_stride) = cdef_stride;
    F32(AV2D_gdf_stride) = cdef_stride;
    size_t c64 = (size_t)cdef_stride * ((mrows >> 4) + 1);
    FPTR(AV2D_cdef_idx) = amalloc(c64);
    FPTR(AV2D_GdfBlks) = amalloc(c64);
    ccso_stride = (mstride >> 4) + 1;
    ccso_plane_bytes = ccso_stride * ((mrows >> 4) + 1);
    FPTR(AV2D_CcsoBlks) = amalloc((size_t)ccso_plane_bytes * 3);
    lr_stride = (mstride >> 3) + 1;
    for (int p = 0; p < 3; p++) {
        F32(AV2D_lr_stride + 4 * p) = lr_stride;
        *(uint8_t **)(ctx + AV2D_lr + 8 * p) = amalloc((size_t)lr_stride * ((mrows >> 3) + 1) * LRU_SIZE);
    }
    /* model arrays (same geometry) */
    mmi = calloc(nmi, sizeof(MMI));
    for (int p = 0; p < 3; p++) {
        mAboveLevel[p] = calloc((size_t)mstride, 1);
        mAboveDc[p] = calloc((size_t)mstride, 1);
        mLeftLevel[p] = calloc((size_t)mrows, 1);
        mLeftDc[p] = calloc((size_t)mrows, 1);
        mLr[p] = calloc((size_t)lr_stride * ((mrows >> 3) + 1), sizeof(MLRU));
    }
    for (int p = 0; p < 2; p++) {
        mAboveMiSizes[p] = calloc((size_t)mstride, 1);
        mLeftMiSizes[p] = calloc((size_t)mrows, 1);
    }
    mAboveSegPred = calloc((size_t)mstride, 1);
    mLeftSegPred = calloc((size_t)mrows, 1);
    mCdefIdx = calloc(c64, 1);
    mGdf = calloc(c64, 1);
    mCcso = calloc((size_t)ccso_plane_bytes * 3, 1);
    mPrevSeg = calloc(nmi, 1);
    mcdf = calloc(AV2_CDF_CTX_BYTES / 2, 2);
    for (size_t i = 0; i < nmi; i++) {
        uint8_t v = (uint8_t)rndn(cfg.LastActiveSegId + 1);
        mPrevSeg[i] = v;
        a_prevseg[i] = v;
    }

    /* sequence header */
    F32(SEQ_SubsamplingX) = cfg.SubX;
    F32(SEQ_SubsamplingY) = cfg.SubY;
    F32(SEQ_NumPlanes) = cfg.NumPlanes;
    F32(SEQ_BitDepth) = cfg.BitDepth;
    F32(SEQ_MaxQ) = cfg.MaxQ;
    F32(SEQ_MaxPbAspectRatio) = cfg.MaxPbAspectRatio;
#define SQ(n) F32(SEQ_##n) = cfg.n
    SQ(enable_sdp); SQ(enable_extended_sdp); SQ(enable_ext_partitions);
    SQ(enable_uneven_4way_partitions); SQ(enable_ext_seg); SQ(enable_dip);
    SQ(enable_mrls); SQ(enable_cfl_intra); SQ(enable_mhccp); SQ(enable_idtx_intra);
    SQ(enable_refmvbank); SQ(enable_bawp); SQ(enable_cwp); SQ(enable_refinemv);
    SQ(enable_tip_refinemv); SQ(enable_adaptive_mvd); SQ(enable_mvd_sign_derive);
    SQ(enable_flex_mvres); SQ(enable_masked_compound); SQ(enable_six_param_warp_delta);
    SQ(reduced_tx_part_set); SQ(enable_ccso);
#undef SQ
    /* frame header */
#define FH(n) F32(AV2D_##n) = cfg.n
    FH(FrameIsIntra); FH(FrameType); FH(IsBridge); FH(use_bru); FH(bru_ref); FH(SbSize);
    FH(MiRows); FH(MiCols); FH(FrameWidth); FH(FrameHeight); FH(allow_intrabc);
    FH(allow_screen_content_tools); FH(force_integer_mv); FH(max_bvp_drl_bits_minus_1);
    FH(max_drl_bits_minus_1); FH(SegIdPreSkip); FH(segmentation_enabled);
    FH(segmentation_update_map); FH(segmentation_temporal_update); FH(LastActiveSegId);
    FH(HasLosslessSegment); FH(delta_q_present); FH(delta_q_res); FH(base_q_idx); FH(TxMode);
    FH(cdef_frame_enable); FH(cdef_on_skip_txfm_frame_enable); FH(CdefStrengths);
    FH(gdf_frame_enable); FH(gdf_per_block); FH(GdfBlkSize); FH(CcsoLumaSizeLog2);
    FH(FrameMvPrecision); FH(UsePerBlockMvPrecision); FH(skip_mode_present);
    FH(reference_select); FH(NumTotalRefs); FH(NumSameRefCompound); FH(TipFrameMode);
    FH(SkipSegFrame); FH(allow_bawp); FH(allow_warpmv_mode); FH(opfl_refine_type);
    FH(interpolation_filter); FH(ClosestPast); FH(ClosestFuture); FH(FurthestFuture);
    FH(NumPastRefs); FH(NumFutureRefs); FH(tip_global_wtd_index); FH(OrderHint);
#undef FH
    for (int s = 0; s < MAX_SEGMENTS; s++) {
        for (int f = 0; f < SEG_LVL_MAX; f++)
            ctx[AV2D_FeatureEnabled + s * SEG_LVL_MAX + f] = cfg.FeatureEnabled[s][f];
        ctx[AV2D_LosslessArray + s] = cfg.LosslessArray[s];
    }
    for (int p = 0; p < 3; p++) {
        ctx[AV2D_ccso + p * CCSOP_SIZE + CCSOP_ccso_planes] = (uint8_t)cfg.ccso_planes[p];
        F32(AV2D_sb_reuse_ccso + 4 * p) = cfg.sb_reuse_ccso[p];
        F32(AV2D_FrameRestorationType + 4 * p) = cfg.FrameRestorationType[p];
        F32(AV2D_LoopRestorationSize + 4 * p) = cfg.LoopRestorationSize[p];
        F32(AV2D_frame_filters_on + 4 * p) = cfg.frame_filters_on[p];
    }
    for (int i = 0; i < 7; i++) {
        F32(AV2D_OrderHints + 4 * i) = cfg.OrderHints[i];
        F32(AV2D_FrameDistance + 4 * i) = cfg.FrameDistance[i];
        F32(AV2D_GmType + 4 * i) = cfg.GmType[i];
        F32(AV2D_ref_frame_idx + 4 * i) = cfg.ref_frame_idx[i];
    }
    for (int i = 0; i < 16; i++) {
        F32(AV2D_ref + i * REFS_SIZE + REFS_RefFrameWidth) = cfg.RefFrameWidth[i];
        F32(AV2D_ref + i * REFS_SIZE + REFS_RefFrameHeight) = cfg.RefFrameHeight[i];
    }
    F32(AV2D_allow_local_intrabc) = allow_local_intrabc;
    F32(AV2D_allow_global_intrabc) = allow_global_intrabc;
    F32(AV2D_SkipModeFrame) = cfg.SkipModeFrame[0];
    F32(AV2D_SkipModeFrame + 4) = cfg.SkipModeFrame[1];
    for (int i = 0; i < 5; i++)
        F32(AV2D_frame_enabled_motion_modes + 4 * i) = cfg.frame_enabled_motion_modes[i];
    disable_cdf_update = rndn(8) == 0;
    F32(AV2D_disable_cdf_update) = disable_cdf_update;
    frame_seed = (int)rnd();
    /* frame CDFs: the 6.17.2 defaults (av2_entropy) */
    FPTR(AV2D_cdf_frame) = amalloc(AV2_CDF_CTX_BYTES);
    FPTR(AV2D_cdf_saved) = amalloc(AV2_CDF_CTX_BYTES);
    call15(av2_init_non_coeff_cdfs, ctx, (uint64_t)FPTR(AV2D_cdf_frame), 0, 0);
    call15(av2_init_coeff_cdfs, ctx, (uint64_t)FPTR(AV2D_cdf_frame), 0, 0);
}

/* ======================================================================
 * comparison of the persistent state after a tile
 * ==================================================================== */
static int cmp_u8_arr(const char *name, const uint8_t *a, const uint8_t *m, size_t n)
{
    for (size_t i = 0; i < n; i++)
        if (a[i] != m[i]) {
            FAIL("%s: %s[%zu] asm %d model %d\n", phase, name, i, a[i], m[i]);
            return 1;
        }
    return 0;
}
static void compare_state(void)
{
    int bad = 0;
    uint8_t *ami = FPTR(AV2D_mi);
    for (int r = 0; r < mrows && !bad; r++)
        for (int c = 0; c < mstride && !bad; c++) {
            MMI *m = MIp(r, c);
            uint8_t *a = ami + ((size_t)r * mstride + c) * MI_SIZE_BYTES;
            if (a[MI_IBCCoded] != m->IBCCoded) {
                FAIL("%s: IBCCoded (%d,%d) asm %d model %d\n", phase, r, c, a[MI_IBCCoded], m->IBCCoded);
                bad = 1;
            }
            if ((int8_t)a[MI_RefFrames] != m->RefFrames[0]) {
                FAIL("%s: RefFrames[0] (%d,%d) asm %d model %d\n", phase, r, c,
                     (int8_t)a[MI_RefFrames], m->RefFrames[0]);
                bad = 1;
            }
            if (!m->written)
                continue;
#define B8(f, v)                                                               \
    if ((int)a[MI_##f] != (int)(uint8_t)(v)) {                                 \
        FAIL("%s: MI %s (%d,%d) asm %d model %d\n", phase, #f, r, c, a[MI_##f], (v)); \
        bad = 1;                                                               \
    }
#define B16(f, k, v)                                                           \
    if (*(int16_t *)(a + MI_##f + 2 * (k)) != (int16_t)(v)) {                  \
        FAIL("%s: MI %s[%d] (%d,%d) asm %d model %d\n", phase, #f, k, r, c,     \
             *(int16_t *)(a + MI_##f + 2 * (k)), (v));                         \
        bad = 1;                                                               \
    }
            B8(MiSizes, m->MiSizes[0]);
            B8(BruModes, m->BruModes);
            if (cfg.FrameIsIntra) {
                B8(ChromaPartitionKnown, m->ChromaPartitionKnown);
                B8(LumaPartitions, m->LumaPartitions);
            }
            if (r < cfg.MiRows && c < cfg.MiCols) {
                if ((int)a[MI_MiSizes + 1] != m->MiSizes[1] && m->MiSizes[1]) {
                    FAIL("%s: MiSizes[1] (%d,%d)\n", phase, r, c);
                    bad = 1;
                }
            }
            B8(YModes, m->YModes); B8(IntraJointModes, m->IntraJointModes);
            B8(AngleDeltaYs, m->AngleDeltaYs); B8(RefFrames, m->RefFrames[0]);
            if ((int8_t)a[MI_RefFrames + 1] != m->RefFrames[1]) {
                FAIL("%s: RefFrames[1] (%d,%d)\n", phase, r, c);
                bad = 1;
            }
            B8(TipSizes16x16, m->TipSizes16x16); B8(IsInters, m->IsInters);
            B8(SkipModes, m->SkipModes); B8(Skips, m->Skips); B8(CwpIdxs, m->CwpIdxs);
            B8(FscModes, m->FscModes); B8(UsesMrls, m->UsesMrls); B8(UsesAmvds, m->UsesAmvds);
            B8(UseDip, m->UseDip); B8(UseMostProbablePrecisions, m->UseMostProbablePrecisions);
            B8(MvPrecisions, m->MvPrecisions); B8(MorphPreds, m->MorphPreds);
            B8(SegmentIds, m->SegmentIds); B8(PaletteSizes, m->PaletteSizes);
            B8(MotionModes, m->MotionModes); B8(InterpFilters, m->InterpFilters);
            B8(CompGroupIdxs, m->CompGroupIdxs); B8(LumaTxSizes, m->LumaTxSizes);
            B8(LumaTxMiddle, m->LumaTxMiddle); B8(LumaTxScanOrder, m->LumaTxScanOrder);
            B8(UVSmooth, m->UVSmooth); B8(UVCfls, m->UVCfls); B8(RegionTypes, m->RegionTypes);
            B8(ChromaSegmentIds, m->ChromaSegmentIds);
            B8(SubPuSize, m->SubPuSize[0]);
            if (a[MI_SubPuSize + 1] != m->SubPuSize[1]) {
                FAIL("%s: SubPuSize[1] (%d,%d)\n", phase, r, c);
                bad = 1;
            }
            B16(LumaQIndex, 0, m->LumaQIndex); B16(ChromaQIndex, 0, m->ChromaQIndex);
            B16(MiRowBase, 0, m->MiRowBase[0]); B16(MiRowBase, 1, m->MiRowBase[1]);
            B16(MiColBase, 0, m->MiColBase[0]); B16(MiColBase, 1, m->MiColBase[1]);
            B16(MiRowStartGrid, 0, m->MiRowStartGrid); B16(MiColStartGrid, 0, m->MiColStartGrid);
            B16(MiRowEndGrid, 0, m->MiRowEndGrid); B16(MiColEndGrid, 0, m->MiColEndGrid);
            B16(SubPuRowBase, 0, m->SubPuRowBase[0]); B16(SubPuRowBase, 1, m->SubPuRowBase[1]);
            B16(SubPuColBase, 0, m->SubPuColBase[0]); B16(SubPuColBase, 1, m->SubPuColBase[1]);
            for (int k = 0; k < 4; k++) {
                if (*(int32_t *)(a + MI_Mvs + 4 * k) != m->Mvs[k >> 1][k & 1] ||
                    *(int32_t *)(a + MI_SubMvs + 4 * k) != m->SubMvs[k >> 1][k & 1]) {
                    FAIL("%s: Mvs (%d,%d)[%d] asm %d model %d\n", phase, r, c, k,
                         *(int32_t *)(a + MI_Mvs + 4 * k), m->Mvs[k >> 1][k & 1]);
                    bad = 1;
                }
            }
            int32_t *wp = (int32_t *)(FPTR(AV2D_warp_params) + ((size_t)r * mstride + c) * WARP_MI_BYTES);
            for (int k = 0; k < 12; k++)
                if (wp[k] != m->WarpParams[k / 6][k % 6]) {
                    FAIL("%s: WarpParams (%d,%d)[%d]\n", phase, r, c, k);
                    bad = 1;
                    break;
                }
            uint16_t *pc = (uint16_t *)(FPTR(AV2D_pal_colors) + ((size_t)r * mstride + c) * PAL_MI_BYTES);
            for (int k = 0; k < m->PaletteSizes; k++)
                if (pc[k] != m->PaletteColors[k]) {
                    FAIL("%s: PaletteColors (%d,%d)[%d]\n", phase, r, c, k);
                    bad = 1;
                }
#undef B8
#undef B16
        }
    for (int p = 0; p < 3; p++) {
        bad |= cmp_u8_arr("AboveLevelContext", *(uint8_t **)(ctx + AV2D_AboveLevelContext + 8 * p), mAboveLevel[p], (size_t)cfg.MiCols);
        bad |= cmp_u8_arr("AboveDcContext", *(uint8_t **)(ctx + AV2D_AboveDcContext + 8 * p), mAboveDc[p], (size_t)cfg.MiCols);
    }
    /* left contexts: the live rows, those of the current superblock row (luma
     * [r, r + sbSize4), chroma >> SubY; level / dc / segment prediction within
     * MiRows as the spec's clear) */
    int s4l = Num4H(cfg.SbSize);
    size_t l0 = (size_t)LeftRowStart, l1 = (size_t)(LeftRowStart + s4l);
    size_t ll1 = l1 < (size_t)cfg.MiRows ? l1 : (size_t)cfg.MiRows;
    for (int p = 0; p < 3; p++) {
        size_t lo = p ? l0 >> cfg.SubY : l0, hi = p ? l1 >> cfg.SubY : l1;
        if (hi > (size_t)cfg.MiRows)
            hi = (size_t)cfg.MiRows;
        bad |= cmp_u8_arr("LeftLevelContext", *(uint8_t **)(ctx + AV2D_LeftLevelContext + 8 * p) + lo,
                          mLeftLevel[p] + lo, hi - lo);
        bad |= cmp_u8_arr("LeftDcContext", *(uint8_t **)(ctx + AV2D_LeftDcContext + 8 * p) + lo,
                          mLeftDc[p] + lo, hi - lo);
    }
    for (int p = 0; p < 2; p++) {
        bad |= cmp_u8_arr("AboveMiSizes", *(uint8_t **)(ctx + AV2D_AboveMiSizes + 8 * p), mAboveMiSizes[p], (size_t)mstride);
        bad |= cmp_u8_arr("LeftMiSizes", *(uint8_t **)(ctx + AV2D_LeftMiSizes + 8 * p) + l0,
                          mLeftMiSizes[p] + l0, l1 - l0);
    }
    bad |= cmp_u8_arr("AboveSegPredContext", FPTR(AV2D_AboveSegPredContext), mAboveSegPred, (size_t)mstride);
    bad |= cmp_u8_arr("LeftSegPredContext", FPTR(AV2D_LeftSegPredContext) + l0, mLeftSegPred + l0, ll1 - l0);
    size_t c64 = (size_t)cdef_stride * ((mrows >> 4) + 1);
    bad |= cmp_u8_arr("cdef_idx", FPTR(AV2D_cdef_idx), (uint8_t *)mCdefIdx, c64);
    bad |= cmp_u8_arr("GdfBlks", FPTR(AV2D_GdfBlks), mGdf, c64);
    bad |= cmp_u8_arr("CcsoBlks", FPTR(AV2D_CcsoBlks), mCcso, (size_t)ccso_plane_bytes * 3);
    for (int p = 0; p < 3; p++) {
        uint8_t *lr = *(uint8_t **)(ctx + AV2D_lr + 8 * p);
        for (int i = 0; i < lr_stride * ((mrows >> 3) + 1); i++) {
            uint8_t *u = lr + (size_t)i * LRU_SIZE;
            if (u[LRU_LrType] != mLr[p][i].LrType) {
                FAIL("%s: LrType plane %d unit %d asm %d model %d\n", phase, p, i, u[LRU_LrType], mLr[p][i].LrType);
                bad = 1;
                break;
            }
            for (int j = 0; j < 18; j++)
                if (((int16_t *)(u + LRU_LrWienerNs))[j] != mLr[p][i].w[j]) {
                    FAIL("%s: LrWienerNs plane %d unit %d [%d] asm %d model %d\n", phase, p, i, j,
                         ((int16_t *)(u + LRU_LrWienerNs))[j], mLr[p][i].w[j]);
                    bad = 1;
                    break;
                }
        }
    }
    for (int p = 0; p < 3; p++)
        for (int c = 0; c < 16; c++) {
            if (F32(AV2D_WienerNsPtr + 4 * (p * 16 + c)) != WienerNsPtr[p][c] ||
                F32(AV2D_WienerNsBankSize + 4 * (p * 16 + c)) != WienerNsBankSize[p][c]) {
                FAIL("%s: WienerNs bank state plane %d class %d\n", phase, p, c);
                bad = 1;
            }
            for (int k = 0; k < 4; k++)
                for (int j = 0; j < 18; j++)
                    if (F16(AV2D_RefLrWienerNs + 2 * (((p * 16 + c) * 4 + k) * 18 + j)) != RefLrWienerNs[p][c][k][j]) {
                        FAIL("%s: RefLrWienerNs[%d][%d][%d][%d] asm %d model %d\n", phase, p, c, k, j, F16(AV2D_RefLrWienerNs + 2 * (((p * 16 + c) * 4 + k) * 18 + j)), RefLrWienerNs[p][c][k][j]);
                        bad = 1;
                        k = 4;
                        break;
                    }
        }
    for (int r = 0; r < 9; r++) {
        if (F32(AV2D_RefMvBankSize + 4 * r) != RefMvBankSize[r] ||
            F32(AV2D_RefMvBankStart + 4 * r) != RefMvBankStart[r] ||
            memcmp(ctx + AV2D_RefMvBankParams + r * 96, RefMvBankParams[r], 96)) {
            FAIL("%s: RefMvBank %d\n", phase, r);
            bad = 1;
        }
        if (F32(AV2D_WarpBankSize + 4 * r) != WarpBankSize[r] ||
            F32(AV2D_WarpBankStart + 4 * r) != WarpBankStart[r] ||
            memcmp(ctx + AV2D_WarpBankParams + r * 96, WarpBankParams[r], 96)) {
            FAIL("%s: WarpBank %d\n", phase, r);
            bad = 1;
        }
    }
    for (int p = 0; p < cfg.NumPlanes; p++)
        if (memcmp(ctx + AV2D_BlockDecoded + p * 66 * 130, mBlockDecoded[p], 66 * 130)) {
            FAIL("%s: BlockDecoded plane %d differs\n", phase, p);
            bad = 1;
        }
    for (int i = 0; i < 4; i++)
        if (F32(BPRIV_IBCBufferValid + 4 * i) != IBCBufferValid[i] ||
            F32(BPRIV_IBCBufferRow + 4 * i) != IBCBufferRow[i] ||
            F32(BPRIV_IBCBufferCol + 4 * i) != IBCBufferCol[i]) {
            FAIL("%s: IBC buffer %d differs\n", phase, i);
            bad = 1;
        }
    if (F32(BPRIV_IBCBufferCurRow) != IBCBufferCurRow || F32(BPRIV_IBCBufferCurCol) != IBCBufferCurCol ||
        F32(BPRIV_WarpBankHits) != WarpBankHits || F32(BPRIV_RefMvBankHits) != RefMvBankHits ||
        F32(BPRIV_RefMvRemainHits) != RefMvRemainHits || F32(BPRIV_RefMvUnitHits) != RefMvUnitHits ||
        F32(BPRIV_AllowExtraIBCRange) != AllowExtraIBCRange) {
        FAIL("%s: IBC / bank hit state differs\n", phase);
        bad = 1;
    }
    if (memcmp(acdf, mcdf, AV2_CDF_CTX_BYTES)) {
        FAIL("%s: CDF context differs\n", phase);
        bad = 1;
    }
    if (nmfa != nmfm || memcmp(mfa, mfm, sizeof(MfEv) * (size_t)nmfm)) {
        FAIL("%s: motion field storage calls differ (%d vs %d)\n", phase, nmfa, nmfm);
        bad = 1;
    }
    if (bad)
        exit(1);
}

static void reset_model_state(void)
{
    /* spec variables persist across blocks / tiles of a frame; both sides
     * start a frame from zero */
    memset(RefMvBankSize, 0, sizeof RefMvBankSize);
    memset(RefMvBankStart, 0, sizeof RefMvBankStart);
    memset(RefMvBankParams, 0, sizeof RefMvBankParams);
    memset(WarpBankSize, 0, sizeof WarpBankSize);
    memset(WarpBankStart, 0, sizeof WarpBankStart);
    memset(WarpBankParams, 0, sizeof WarpBankParams);
    memset(RefLrWienerNs, 0, sizeof RefLrWienerNs);
    memset(mBlockDecoded, 0, sizeof mBlockDecoded);
    memset(IBCBufferValid, 0, sizeof IBCBufferValid);
    memset(IBCBufferRow, 0, sizeof IBCBufferRow);
    memset(IBCBufferCol, 0, sizeof IBCBufferCol);
    use_intrabc = skip_flag = skip_mode = segment_id = Lossless = is_inter = 0;
    RefFrame[0] = RefFrame[1] = 0;
    YMode = UVMode = AngleDeltaY = AngleDeltaUV = IntraJointMode = 0;
    mrl_index = mrl_sec_index = use_dip = dip_mode = dip_transpose = fsc_mode = 0;
    use_dpcm_y = use_dpcm_uv = dpcm_mode_y = dpcm_mode_uv = PaletteSizeY = 0;
    memset(palette_colors_y, 0, sizeof palette_colors_y);
    MvPrecision = use_most_probable_precision = CwpIdx = motion_mode = 0;
    use_bawp = explicit_bawp = explicit_bawp_scale = use_bawp_chroma = 0;
    use_amvd = use_optflow = use_refinemv = DecidedAgainstRefinemv = 0;
    warpmv_with_mvd = compound_type = comp_group_idx = interp_filter = 0;
    morph_pred = inter_intra = interintra_mode = wedge_interintra = wedge_sign = 0;
    mask_type = WedgeIndex = jmvd_scale_mode = IsAdaptiveMvd = DeriveWrl = 0;
    RefMvIdx = RefMvIdx0 = RefMvIdx1 = RefWarpIdx = intrabc_mode = TxSize = 0;
    memset(BlockMvs, 0, sizeof BlockMvs);
    memset(LocalWarpParams, 0, sizeof LocalWarpParams);
    CflAllowedInSdp = ChromaFollowsLuma = TopLumaHorz = TopLumaVert = 0;
    TopLumaUnevenHorz = TopLumaUnevenVert = AllowExtraIBCRange = 0;
    HasChroma = ChromaMiRow = ChromaMiCol = ChromaMiSize = 0;
}

static void free_frame(void)
{
    uint8_t *ptrs[] = {FPTR(AV2D_mi), FPTR(AV2D_warp_params), FPTR(AV2D_pal_colors), a_prevseg,
                       FPTR(AV2D_AboveSegPredContext), FPTR(AV2D_LeftSegPredContext),
                       FPTR(AV2D_cdef_idx), FPTR(AV2D_GdfBlks), FPTR(AV2D_CcsoBlks), acdf,
                       FPTR(AV2D_cdf_frame), FPTR(AV2D_cdf_saved)};
    for (size_t i = 0; i < sizeof ptrs / sizeof ptrs[0]; i++)
        free(ptrs[i]);
    for (int p = 0; p < 3; p++) {
        free(*(uint8_t **)(ctx + AV2D_AboveLevelContext + 8 * p));
        free(*(uint8_t **)(ctx + AV2D_AboveDcContext + 8 * p));
        free(*(uint8_t **)(ctx + AV2D_LeftLevelContext + 8 * p));
        free(*(uint8_t **)(ctx + AV2D_LeftDcContext + 8 * p));
        free(*(uint8_t **)(ctx + AV2D_lr + 8 * p));
        free(mAboveLevel[p]); free(mAboveDc[p]); free(mLeftLevel[p]); free(mLeftDc[p]); free(mLr[p]);
    }
    for (int p = 0; p < 2; p++) {
        free(*(uint8_t **)(ctx + AV2D_AboveMiSizes + 8 * p));
        free(*(uint8_t **)(ctx + AV2D_LeftMiSizes + 8 * p));
        free(mAboveMiSizes[p]); free(mLeftMiSizes[p]);
    }
    free(mmi); free(mAboveSegPred); free(mLeftSegPred); free(mCdefIdx); free(mGdf);
    free(mCcso); free(mPrevSeg); free(mcdf); free(ctx);
}

static void run_frame(int intra, int iter)
{
    random_config(intra, iter);
    entropy_mode = (iter >> 1) & 1;
    setup_frame();
    reset_model_state();
    static char ph[96];
    for (int t = 0; t < cfg.TileRows * cfg.TileCols; t++) {
        int tr = t / cfg.TileCols, tc = t % cfg.TileCols;
        snprintf(ph, sizeof ph, "frame %d (%s) tile %d", iter, intra ? "intra" : "inter", t);
        phase = ph;
        TileNum = t;
        MiRowStart = cfg.MiRowStarts[tr];
        MiRowEnd = cfg.MiRowStarts[tr + 1];
        MiColStart = cfg.MiColStarts[tc];
        MiColEnd = cfg.MiColStarts[tc + 1];
        BruTileActive = cfg.use_bru ? cfg.BruTileActive[t] : 0;
        nev = rd_ev = nsnap = rd_snap = nmfm = nmfa = 0;
        memcpy(mcdf, FPTR(AV2D_cdf_frame), AV2_CDF_CTX_BYTES); /* Tile*Cdf copy */
        model_fail = model_abort = 0;
        model_tile();
        F32(AV2D_MiRowStart) = MiRowStart;
        F32(AV2D_MiRowEnd) = MiRowEnd;
        F32(AV2D_MiColStart) = MiColStart;
        F32(AV2D_MiColEnd) = MiColEnd;
        F32(AV2D_BruTileActive) = BruTileActive;
        F32(AV2D_CurrentQIndex) = cfg.base_q_idx;
        uint8_t *buf = 0;
        if (entropy_mode) {
            /* code the model's symbols with av2_entropy's encoder */
            uint16_t *ecdf = malloc(AV2_CDF_CTX_BYTES);
            memcpy(ecdf, FPTR(AV2D_cdf_frame), AV2_CDF_CTX_BYTES);
            uint8_t se[AV2SE_SIZE] __attribute__((aligned(16)));
            size_t cap = (size_t)nev * 4 + 64;
            buf = malloc(cap);
            av2_se_init(se, buf, cap, disable_cdf_update);
            for (int i = 0; i < nev; i++) {
                if (evs[i].kind == 0)
                    av2_se_symbol(se, (uint16_t *)((uint8_t *)ecdf + evs[i].off), evs[i].n, evs[i].val);
                else
                    av2_se_literal(se, (uint32_t)evs[i].val, evs[i].n);
            }
            if (av2_se_finish(se) != 0) {
                FAIL("%s: encoder overflow\n", phase);
                exit(1);
            }
            free(ecdf);
            uint64_t sz = *(uint64_t *)(se + AV2SE_size);
            int st0 = (int)call15(av2_init_symbol, ctx, 0, (uint64_t)buf, sz);
            if (st0 != 0) {
                FAIL("%s: av2_init_symbol returned %d\n", phase, st0);
                exit(1);
            }
            cov[CV_ENTROPY]++;
        } else
            memcpy(acdf, FPTR(AV2D_cdf_frame), AV2_CDF_CTX_BYTES);
        int st = (int)call15(av2_decode_tile, ctx, 0, 0, 0);
        if (model_abort) {
            if (st != 3 /* AV2_EFORMAT */)
                FAIL("%s: non-conforming block vector: av2_decode_tile returned %d, expected AV2_EFORMAT\n", phase, st);
            if (rd_ev != nev || rd_snap != nsnap)
                FAIL("%s: abort point differs (events %d/%d, blocks %d/%d)\n", phase, rd_ev, nev, rd_snap, nsnap);
            compare_state();
            free(buf);
            break; /* the frame is not decodable further */
        }
        if (entropy_mode) {
            int st1 = (int)call15(av2_exit_symbol, ctx, 0, 0, 0);
            if (st1 != 0)
                FAIL("%s: av2_exit_symbol returned %d (tile data not consumed exactly)\n", phase, st1);
            free(buf);
        }
        if (st != 0) {
            FAIL("%s: av2_decode_tile returned %d\n", phase, st);
            exit(1);
        }
        if (rd_ev != nev)
            FAIL("%s: asm consumed %d of %d events\n", phase, rd_ev, nev);
        if (rd_snap != nsnap)
            FAIL("%s: asm decoded %d of %d blocks\n", phase, rd_snap, nsnap);
        compare_state();
    }
    free_frame();
}

int main(int argc, char **argv)
{
    int frames = argc > 1 ? atoi(argv[1]) : 3000;
    if (argc > 2)
        rng_state = strtoull(argv[2], 0, 0) | 1;
    for (int i = 0; i < frames && !failures; i++)
        run_frame(i % 2 == 0, i);
    int missing = 0;
    if (getenv("AV2_BLOCK_COV"))
        for (int i = 0; i < CV_COUNT; i++)
            fprintf(stderr, "%-20s %ld\n", cov_name(i), cov[i]);
    for (int i = 0; i < CV_COUNT; i++)
        if (cov[i] == 0) {
            if (missing++ < 40)
                fprintf(stderr, "coverage: %s never exercised\n", cov_name(i));
        }
    if (missing)
        failures++;
    printf("av2_block_test: %d frames, %s\n", frames, failures ? "FAIL" : "ok");
    return failures ? 1 : 0;
}

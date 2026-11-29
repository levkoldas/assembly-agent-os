/* av2_pred_test.c - host test of lib/media/av2_pred.asm (AV2 v1.0.0 section
 * 7.13 prediction processes).
 *
 * Every case randomises the decoder state the prediction processes read,
 * mirrors it into an AV2D context (offsets generated from av2_dec.inc) and
 * into the globals of the independent C transcription in av2_pred_ref.c, runs
 * the assembly entry point and the transcription, and requires bit-exact
 * equality of every output: the three CurrFrame planes, the MI SubMvs /
 * SubPu* fields, LocalWarpParams, LumaUseOptflowRefinement, Mask, RefineMvs
 * and MvDeltas.  Cases cover every intra mode (DIP, directional with MRL /
 * IBP / edge filters, smooth, DC, subsampled DC, IBP DC, Paeth), palette,
 * CFL (explicit, derived alpha, MHCCP), and inter prediction with every
 * interpolation filter, scaled references, intra block copy, compound
 * average / CWP / implicit masked blend / wedge / difference weight, inter
 * intra blends, local / global / delta / extended warp incl. the extended
 * block warp fallback, optical flow refinement, MV refinement, TIP and
 * build-TIP prediction, BAWP and morphological prediction, at 8 and 10 bit.
 *
 * Functions of other modules that 7.13 calls (is_scaled, clamp_mv_*,
 * opfl_allowed_for_refs, ...) are provided here with the same C
 * implementation the reference uses; get_tip_cand and find_warp_samples are
 * test oracles returning randomised candidates. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_pred_offsets.gen.h"
#include "av2_pred_ref.h"

/* ------------------------------------------------------------ asm side */
extern char av2_predict_intra[], av2_predict_inter[], av2_predict_palette[], av2_predict_chroma_from_luma[];
extern char av2_wedge_mask[], av2_intra_mode_variant_mask[], av2_mask_blend[], av2_reduce_warp_model[];
extern char av2_get_warp_translation[], av2_setup_shear[];

static uint8_t *ctx;
long tramp_rdx; /* rdx after the call (second result register) */
/* call(fn, args[10]): r15 = ctx, rdi..r9 = args[0..5], stack args[6..9];
 * also checks that rbx, rbp, r12-r15 survive (returns 0xBAD on violation). */
extern long tramp(void *fn, const long *args);
__asm__(".text\n"
        "tramp:\n"
        "  push %rbp\n  push %rbx\n  push %r12\n  push %r13\n  push %r14\n  push %r15\n"
        "  sub $40, %rsp\n"
        "  mov %rdi, %rax\n"
        "  mov %rsi, %r10\n"
        "  mov 48(%r10), %r11\n  mov %r11, 0(%rsp)\n"
        "  mov 56(%r10), %r11\n  mov %r11, 8(%rsp)\n"
        "  mov 64(%r10), %r11\n  mov %r11, 16(%rsp)\n"
        "  mov 72(%r10), %r11\n  mov %r11, 24(%rsp)\n"
        "  mov ctx(%rip), %r15\n"
        "  mov $0x1111, %rbx\n  mov $0x2222, %rbp\n  mov $0x3333, %r12\n  mov $0x4444, %r13\n  mov $0x5555, %r14\n"
        "  mov 0(%r10), %rdi\n  mov 8(%r10), %rsi\n  mov 16(%r10), %rdx\n  mov 24(%r10), %rcx\n"
        "  mov 32(%r10), %r8\n  mov 40(%r10), %r9\n"
        "  call *%rax\n"
        "  mov %rdx, tramp_rdx(%rip)\n"
        "  cmp $0x1111, %rbx\n  jne 1f\n  cmp $0x2222, %rbp\n  jne 1f\n  cmp $0x3333, %r12\n  jne 1f\n"
        "  cmp $0x4444, %r13\n  jne 1f\n  cmp $0x5555, %r14\n  jne 1f\n  cmp ctx(%rip), %r15\n  jne 1f\n"
        "  jmp 2f\n"
        "1: mov $0xBAD, %eax\n"
        "2: add $40, %rsp\n"
        "  pop %r15\n  pop %r14\n  pop %r13\n  pop %r12\n  pop %rbx\n  pop %rbp\n"
        "  ret\n");
static long call(void *fn, long a0, long a1, long a2, long a3, long a4, long a5, long a6, long a7, long a8,
                 long a9)
{
    long args[10] = {a0, a1, a2, a3, a4, a5, a6, a7, a8, a9};
    return tramp(fn, args);
}

#define I32(off) (*(int32_t *)(ctx + (off)))
#define U8(off) (*(uint8_t *)(ctx + (off)))
#define SEQF(f) I32(AV2D_sh + SEQ_##f)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static int rr(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

static int failures;
#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fputc('\n', stderr);                                                                   \
            if (++failures > 20) exit(1);                                                          \
        }                                                                                          \
    } while (0)

/* ------------------------------------------------------------ tables */
static void load_tables(void)
{
    static const struct {
        const char *label;
        void *dst;
        int count;
        int i16;
    } T[] = {
        {"av2p_dip_weights", Dip_Weights, 6 * 64 * 11, 1},
        {"av2p_dr_interp_filter", Dr_Interp_Filter, 128, 1},
        {"av2p_mrl_index_to_delta", Mrl_Index_To_Delta, 4, 0},
        {"av2p_ibp_weights", Ibp_Weights, 80, 0},
        {"av2p_intra_edge_kernel", Intra_Edge_Kernel, 15, 0},
        {"av2p_refinemv_neighbors", Refinemv_Neighbors, 48, 0},
        {"av2p_warped_filters", Warped_Filters, 449 * 8, 0},
        {"av2p_ext_warped_filters", Ext_Warped_Filters, 65 * 6, 0},
        {"av2p_wedge_cos_lut", Wedge_Cos_Lut, 20, 0},
        {"av2p_wedge_sin_lut", Wedge_Sin_Lut, 20, 0},
        {"av2p_pos_dist_2_bld_weight", Pos_Dist_2_Bld_Weight, 32, 0},
        {"av2p_neg_dist_2_bld_weight", Neg_Dist_2_Bld_Weight, 32, 0},
        {"av2p_wedge_codebook", Wedge_Codebook, 204, 0},
        {"av2p_ii_weights_1d", Ii_Weights_1d, 128, 0},
        {"av2p_cfl_filters_420", Cfl_Filters_420, 27, 0},
        {"av2p_cfl_filters_422", Cfl_Filters_422, 9, 0},
        {"av2p_division_pow2_w", Division_Pow2_W, 8, 0},
        {"av2p_division_pow2_o", Division_Pow2_O, 8, 0},
        {"av2p_division_pow2_b", Division_Pow2_B, 8, 0},
    };
    FILE *f = fopen("lib/media/av2_pred_tables.inc", "r");
    if (!f) {
        fprintf(stderr, "cannot open lib/media/av2_pred_tables.inc (run from the repository root)\n");
        exit(1);
    }
    char line[4096];
    int cur = -1, n = 0;
    while (fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ') p++;
        if (!strncmp(p, "dw ", 3) || !strncmp(p, "db ", 3)) {
            if (cur < 0) continue;
            p += 3;
            for (;;) {
                char *e;
                long v = strtol(p, &e, 10);
                if (e == p) break;
                if (n >= T[cur].count) {
                    fprintf(stderr, "%s: too many values\n", T[cur].label);
                    exit(1);
                }
                if (T[cur].i16) ((int16_t *)T[cur].dst)[n++] = (int16_t)v;
                else ((int *)T[cur].dst)[n++] = (int)v;
                p = e;
                while (*p == ',' || *p == ' ') p++;
            }
            continue;
        }
        if (cur >= 0 && n != T[cur].count) {
            fprintf(stderr, "%s: %d values, expected %d\n", T[cur].label, n, T[cur].count);
            exit(1);
        }
        cur = -1;
        char *colon = strchr(line, ':');
        if (colon && colon[1] == '\n') {
            *colon = 0;
            for (unsigned k = 0; k < sizeof T / sizeof T[0]; k++)
                if (!strcmp(line, T[k].label)) {
                    cur = (int)k;
                    n = 0;
                }
        }
    }
    fclose(f);
}

/* ------------------------------------------------------------ frames */
static RFrame *refCur, *asmCur, *slotFrames[NSLOTS], *savedCur;
static uint8_t *frs;    /* FR records: [0] = cur, [1 + i] = slot i */
static uint8_t *mi_arr, *warp_arr;
#define MI_AT(r, c) (mi_arr + ((size_t)(r) * MIMAX + (c)) * MI_SIZE_BYTES)

static void fill_frame(RFrame *f, int smooth)
{
    int maxv = (1 << BitDepth) - 1;
    for (int p = 0; p < 3; p++)
        for (int r = 0; r < FMAX; r++)
            for (int c = 0; c < FMAX; c++) {
                int v;
                if (smooth) {
                    v = (int)((r * 7 + c * 3 + p * 50 + ((r * c) >> 4)) & maxv);
                    v = (v + rr(-3, 3)) & maxv;
                } else {
                    v = rr(0, maxv);
                }
                f->p[p][r * FMAX + c] = (uint16_t)v;
            }
}

/* ------------------------------------------------------------ other modules */
int ref_get_relative_dist(int a, int b)
{
    if (a == -1 && b == -1) return 0;
    if (a == -1) return 127;
    if (b == -1) return -127;
    int d = a - b;
    return d < -127 ? -127 : d > 127 ? 127 : d;
}
int ref_is_scaled(int refFrame, int checkRestricted)
{
    if (checkRestricted && OrderHints[refFrame] == -1) return 1;
    int refIdx = ref_frame_idx[refFrame];
    long xScale = (((long)RefFrameWidth[refIdx] << 14) + (FrameWidth / 2)) / FrameWidth;
    long yScale = (((long)RefFrameHeight[refIdx] << 14) + (FrameHeight / 2)) / FrameHeight;
    return xScale != (1 << 14) || yScale != (1 << 14);
}
static int clip3i(int lo, int hi, int x) { return x < lo ? lo : x > hi ? hi : x; }
int ref_clamp_mv_row(int mvec)
{
    int bh4 = Num_4x4_Blocks_High[MiSize];
    return clip3i(-(MiRow + bh4) * 4 * 8 - 128, (MiRows - MiRow) * 4 * 8 + 128, mvec);
}
int ref_clamp_mv_col(int mvec)
{
    int bw4 = Num_4x4_Blocks_Wide[MiSize];
    return clip3i(-(MiCol + bw4) * 4 * 8 - 128, (MiCols - MiCol) * 4 * 8 + 128, mvec);
}
int ref_opfl_allowed_for_refs(int r0, int r1)
{
    if (FrameType == 3 || ref_is_scaled(r0, 1) || ref_is_scaled(r1, 1)) return 0;
    int d0 = ref_get_relative_dist(OrderHint, OrderHints[r0]);
    int d1 = ref_get_relative_dist(OrderHint, OrderHints[r1]);
    return (d0 <= 0) ^ (d1 <= 0);
}
int ref_is_refinemv_allowed_reference(int r0, int r1)
{
    if (FrameType == 3 || ref_is_scaled(r0, 1) || ref_is_scaled(r1, 1)) return 0;
    int d0 = ref_get_relative_dist(OrderHint, OrderHints[r0]);
    int d1 = ref_get_relative_dist(OrderHint, OrderHints[r1]);
    return d0 != 0 && d0 == -d1;
}
int ref_is_switchable_refinemv(void)
{
    if (YMode == NEAR_NEARMV || (YMode == JOINT_NEWMV && use_optflow && opfl_refine_type == 1)) return 0;
    return 1;
}
int ref_is_thin_4xn_nx4_block(void)
{
    int w = Block_Width(MiSize), h = Block_Height(MiSize);
    return (w == 4 && h >= 16) || (h == 4 && w >= 16);
}
static int TipMf[MIMAX][MIMAX][2][2];
void ref_get_tip_cand(int candRow, int candCol, int out[2][2])
{
    for (int list = 0; list < 2; list++)
        for (int comp = 0; comp < 2; comp++)
            out[list][comp] = clip3i(MV_LOW + 1, MV_UPP - 1,
                                     TipMf[candRow >> 1][candCol >> 1][list][comp] + Mvs[candRow][candCol][0][comp]);
}
void ref_get_sub_block_warp_mv(const int *wp, int plane, int x, int y, int w, int h, int rnd_, int mv[2])
{
    int subX = plane ? SubsamplingX : 0, subY = plane ? SubsamplingY : 0;
    long long srcX = (long long)(x + (w >> 1)) << subX, srcY = (long long)(y + (h >> 1)) << subY;
    long long dstX = (long long)wp[2] * srcX + (long long)wp[3] * srcY + wp[0];
    long long dstY = (long long)wp[4] * srcX + (long long)wp[5] * srcY + wp[1];
    long long a = dstY - (srcY << 16), b = dstX - (srcX << 16);
    if (rnd_) {
        a = a >= 0 ? (a + (1 << 12)) >> 13 : -((-a + (1 << 12)) >> 13);
        b = b >= 0 ? (b + (1 << 12)) >> 13 : -((-b + (1 << 12)) >> 13);
    } else {
        a >>= 13;
        b >>= 13;
    }
    mv[0] = (int)(a < MV_LOW + 1 ? MV_LOW + 1 : a > MV_UPP - 1 ? MV_UPP - 1 : a);
    mv[1] = (int)(b < MV_LOW + 1 ? MV_LOW + 1 : b > MV_UPP - 1 ? MV_UPP - 1 : b);
}
static int WarpN[2], WarpCand[2][8][4];
int ref_find_warp_samples(int ref, int cand[8][4])
{
    memcpy(cand, WarpCand[ref], sizeof WarpCand[ref]);
    return WarpN[ref];
}

/* the same functions in the assembly calling convention (r15 untouched) */
int av2_is_scaled(int refFrame, int checkRestricted) { return ref_is_scaled(refFrame, checkRestricted); }
int av2_clamp_mv_row(int mvec) { return ref_clamp_mv_row(mvec); }
int av2_clamp_mv_col(int mvec) { return ref_clamp_mv_col(mvec); }
int av2_opfl_allowed_for_refs(int r0, int r1) { return ref_opfl_allowed_for_refs(r0, r1); }
int av2_is_refinemv_allowed_reference(int r0, int r1) { return ref_is_refinemv_allowed_reference(r0, r1); }
int av2_is_switchable_refinemv(void) { return ref_is_switchable_refinemv(); }
int av2_is_thin_4xn_nx4_block(void) { return ref_is_thin_4xn_nx4_block(); }
void av2_get_tip_cand(int candRow, int candCol, int32_t *out)
{
    int o[2][2];
    ref_get_tip_cand(candRow, candCol, o);
    for (int k = 0; k < 4; k++) out[k] = o[k >> 1][k & 1];
}
uint64_t av2_get_sub_block_warp_mv(const int32_t *wp, int plane, int x, int y, int w, int h, int rnd_)
{
    int mv[2];
    ref_get_sub_block_warp_mv(wp, plane, x, y, w, h, rnd_, mv);
    return (uint32_t)mv[0] | ((uint64_t)(uint32_t)mv[1] << 32);
}
void av2_find_warp_samples(int ref)
{
    I32(AV2D_NumSamples) = WarpN[ref];
    for (int i = 0; i < LEAST_SQUARES_SAMPLES_MAX; i++)
        for (int k = 0; k < 4; k++) I32(AV2D_CandList + (i * 4 + k) * 4) = WarpCand[ref][i][k];
}

/* ------------------------------------------------------------ state mirror */
static void sync_ctx(void)
{
    SEQF(BitDepth) = BitDepth;
    SEQF(SubsamplingX) = SubsamplingX;
    SEQF(SubsamplingY) = SubsamplingY;
    SEQF(enable_ibp) = enable_ibp;
    SEQF(enable_intra_edge_filter) = enable_intra_edge_filter;
    SEQF(cfl_ds_filter_index) = cfl_ds_filter_index;
    SEQF(enable_tip_refinemv) = enable_tip_refinemv;
    SEQF(enable_refinemv) = enable_refinemv;
    SEQF(enable_imp_msk_bld) = enable_imp_msk_bld;
#define S(f) I32(AV2D_##f) = f
    S(MiCols); S(MiRows); S(MiColEnd); S(MiRowEnd); S(SbSize); S(MiRow); S(MiCol); S(MiSize);
    S(ChromaMiRow); S(ChromaMiCol); S(AvailU); S(AvailL); S(AvailUChroma); S(AvailLChroma);
    S(TreeType); S(PlaneStart); S(is_inter); S(YMode); S(UVMode); S(AngleDeltaY); S(AngleDeltaUV);
    S(mrl_sec_index); S(use_dip); S(dip_mode); S(dip_transpose); S(CflAlphaU); S(CflAlphaV);
    S(cfl_index); S(cfl_mh_dir); S(FrameWidth); S(FrameHeight); S(FrameType); S(OrderHint);
    S(ClosestPast); S(ClosestFuture); S(NumPastRefs); S(NumFutureRefs); S(tip_global_wtd_index);
    S(opfl_refine_type); S(TipInterpFilter); S(TipFrameMode); S(force_integer_mv); S(motion_mode);
    S(use_optflow); S(use_refinemv); S(use_bawp); S(use_bawp_chroma); S(explicit_bawp);
    S(explicit_bawp_scale); S(use_amvd); S(compound_type); S(wedge_sign); S(WedgeIndex); S(mask_type);
    S(interintra_mode); S(inter_intra); S(wedge_interintra); S(CwpIdx); S(use_intrabc); S(morph_pred);
    S(RefMvIdx); S(ExtendDeltaRow); S(ExtendDeltaCol); S(LumaUseOptflowRefinement);
#undef S
    I32(AV2D_MrlIndex) = mrl_index;
    for (int i = 0; i < 8; i++) *(uint16_t *)(ctx + AV2D_palette_colors_y + i * 2) = (uint16_t)palette_colors_y[i];
    memcpy(ctx + AV2D_ColorMapY, ColorMapY, 64 * 64);
    for (int i = 0; i < 64 * 64; i++) *(int16_t *)(ctx + AV2D_IntraPred + i * 2) = (int16_t)IntraPred[i >> 6][i & 63];
    for (int i = 0; i < 7; i++) {
        I32(AV2D_OrderHints + i * 4) = OrderHints[i];
        I32(AV2D_ref_frame_idx + i * 4) = ref_frame_idx[i];
        I32(AV2D_GmType + i * 4) = GmType[i];
        for (int k = 0; k < 6; k++) I32(AV2D_gm_params + (i * 6 + k) * 4) = gm_params[i][k];
    }
    for (int i = 0; i < 2; i++) {
        I32(AV2D_RefFrame + i * 4) = RefFrame[i];
        for (int k = 0; k < 2; k++) I32(AV2D_BlockMvs + (i * 2 + k) * 4) = BlockMvs[i][k];
        for (int k = 0; k < 6; k++) I32(AV2D_LocalWarpParams + (i * 6 + k) * 4) = LocalWarpParams[i][k];
    }
    for (int i = 0; i < MAX_REF_MV_STACK_SIZE; i++) {
        I32(AV2D_RefStackRowOffset + i * 4) = RefStackRowOffset[i];
        I32(AV2D_RefStackColOffset + i * 4) = RefStackColOffset[i];
    }
    for (int s = 0; s < NSLOTS; s++) {
        uint8_t *rs = ctx + AV2D_ref + s * REFS_SIZE;
        *(int32_t *)(rs + REFS_RefMiCols) = RefMiCols[s];
        *(int32_t *)(rs + REFS_RefMiRows) = RefMiRows[s];
        *(int32_t *)(rs + REFS_RefFrameWidth) = RefFrameWidth[s];
        *(int32_t *)(rs + REFS_RefFrameHeight) = RefFrameHeight[s];
    }
    for (int r = 0; r < MIMAX; r++)
        for (int c = 0; c < MIMAX; c++) {
            uint8_t *m = MI_AT(r, c);
            m[MI_YModes] = (uint8_t)YModes[r][c];
            m[MI_UVSmooth] = (uint8_t)UVSmooth[r][c];
            m[MI_InterpFilters] = (uint8_t)InterpFilters[r][c];
            m[MI_MotionModes] = (uint8_t)MotionModes[r][c];
            m[MI_MiSizes] = (uint8_t)MiSizes[0][r][c];
            m[MI_MiSizes + 1] = (uint8_t)MiSizes[1][r][c];
            m[MI_RefFrames] = (uint8_t)(int8_t)RefFrames[r][c][0];
            m[MI_RefFrames + 1] = (uint8_t)(int8_t)RefFrames[r][c][1];
            for (int k = 0; k < 4; k++) {
                ((int32_t *)(m + MI_Mvs))[k] = Mvs[r][c][k >> 1][k & 1];
                ((int32_t *)(m + MI_SubMvs))[k] = SubMvs[r][c][k >> 1][k & 1];
            }
            for (int p = 0; p < 2; p++) {
                m[MI_SubPuSize + p] = (uint8_t)SubPuSize[p][r][c];
                ((uint16_t *)(m + MI_SubPuRowBase))[p] = (uint16_t)SubPuRowBase[p][r][c];
                ((uint16_t *)(m + MI_SubPuColBase))[p] = (uint16_t)SubPuColBase[p][r][c];
            }
            int32_t *wp = (int32_t *)(warp_arr + ((size_t)r * MIMAX + c) * WARP_MI_BYTES);
            for (int k = 0; k < 12; k++) wp[k] = WarpParams[r][c][k / 6][k % 6];
        }
    for (int i = 0; i < 256 * 256; i++) U8(AV2D_Mask + i) = (uint8_t)Mask[i >> 8][i & 255];
    for (int i = 0; i < 64 * 64 * 4; i++) {
        I32(AV2D_RefineMvs + i * 4) = ((int *)RefineMvs)[i];
        I32(AV2D_MvDeltas + i * 4) = ((int *)MvDeltas)[i];
    }
    memcpy(asmCur, refCur, sizeof *asmCur);
}

static const char *what;
static void compare(void)
{
    for (int p = 0; p < 3; p++)
        for (int i = 0; i < FMAX * FMAX; i++)
            if (asmCur->p[p][i] != refCur->p[p][i]) {
                CHECK(0, "%s: plane %d (%d,%d) asm %d ref %d", what, p, i / FMAX, i % FMAX, asmCur->p[p][i],
                      refCur->p[p][i]);
                break;
            }
    for (int r = 0; r < MIMAX; r++)
        for (int c = 0; c < MIMAX; c++) {
            uint8_t *m = MI_AT(r, c);
            for (int k = 0; k < 4; k++)
                if (((int32_t *)(m + MI_SubMvs))[k] != SubMvs[r][c][k >> 1][k & 1]) {
                    CHECK(0, "%s: SubMvs[%d][%d][%d]", what, r, c, k);
                    return;
                }
            for (int p = 0; p < 2; p++)
                if (m[MI_SubPuSize + p] != (uint8_t)SubPuSize[p][r][c] ||
                    ((uint16_t *)(m + MI_SubPuRowBase))[p] != (uint16_t)SubPuRowBase[p][r][c] ||
                    ((uint16_t *)(m + MI_SubPuColBase))[p] != (uint16_t)SubPuColBase[p][r][c]) {
                    CHECK(0, "%s: SubPu*[%d][%d][%d]", what, p, r, c);
                    return;
                }
        }
    for (int i = 0; i < 12; i++)
        CHECK(I32(AV2D_LocalWarpParams + i * 4) == LocalWarpParams[i / 6][i % 6], "%s: LocalWarpParams[%d] asm %d ref %d",
              what, i, I32(AV2D_LocalWarpParams + i * 4), LocalWarpParams[i / 6][i % 6]);
    CHECK(I32(AV2D_LumaUseOptflowRefinement) == LumaUseOptflowRefinement, "%s: LumaUseOptflowRefinement", what);
    for (int i = 0; i < 256 * 256; i++)
        if (U8(AV2D_Mask + i) != (uint8_t)Mask[i >> 8][i & 255]) {
            CHECK(0, "%s: Mask[%d][%d] asm %d ref %d", what, i >> 8, i & 255, U8(AV2D_Mask + i), Mask[i >> 8][i & 255]);
            break;
        }
    for (int i = 0; i < 64 * 64 * 4; i++) {
        if (I32(AV2D_RefineMvs + i * 4) != ((int *)RefineMvs)[i]) {
            CHECK(0, "%s: RefineMvs[%d] asm %d ref %d", what, i, I32(AV2D_RefineMvs + i * 4), ((int *)RefineMvs)[i]);
            break;
        }
        if (I32(AV2D_MvDeltas + i * 4) != ((int *)MvDeltas)[i]) {
            CHECK(0, "%s: MvDeltas[%d] asm %d ref %d", what, i, I32(AV2D_MvDeltas + i * 4), ((int *)MvDeltas)[i]);
            break;
        }
    }
}

/* ------------------------------------------------------------ setup */
static const int SB_SIZES[3] = {12, 15, 18}; /* BLOCK_64X64, 128X128, 256X256 */

static int block_of(int w4, int h4)
{
    for (int b = 0; b < BLOCK_SIZES; b++)
        if (Num_4x4_Blocks_Wide[b] == w4 && Num_4x4_Blocks_High[b] == h4) return b;
    return -1;
}

static void base_state(int bd)
{
    BitDepth = bd;
    SubsamplingX = SubsamplingY = 1;
    FrameWidth = 8 * rr(16, 32);
    FrameHeight = 8 * rr(16, 32);
    MiCols = 2 * ((FrameWidth + 7) >> 3);
    MiRows = 2 * ((FrameHeight + 7) >> 3);
    MiColEnd = MiCols;
    MiRowEnd = MiRows;
    SbSize = SB_SIZES[rr(0, 2)];
    TreeType = SHARED_PART;
    PlaneStart = 0;
    FrameType = rr(0, 4) == 0 ? 3 : 1;
    enable_ibp = rr(0, 1);
    enable_intra_edge_filter = rr(0, 1);
    cfl_ds_filter_index = rr(0, 3);
    enable_tip_refinemv = rr(0, 1);
    enable_refinemv = rr(0, 1);
    enable_imp_msk_bld = rr(0, 1);
    for (int r = 0; r < MIMAX; r++)
        for (int c = 0; c < MIMAX; c++) {
            YModes[r][c] = rr(0, 24);
            UVSmooth[r][c] = rr(0, 1);
            InterpFilters[r][c] = rr(0, 3);
            MotionModes[r][c] = rr(0, 4);
            MiSizes[0][r][c] = rr(0, 28);
            MiSizes[1][r][c] = rr(0, 28);
            RefFrames[r][c][0] = rr(0, 6);
            RefFrames[r][c][1] = rr(0, 2) ? NONE : rr(0, 6);
            for (int k = 0; k < 4; k++) {
                Mvs[r][c][k >> 1][k & 1] = rr(-600, 600);
                SubMvs[r][c][k >> 1][k & 1] = rr(-5, 5);
                TipMf[r][c][k >> 1][k & 1] = rr(-200, 200);
            }
            for (int p = 0; p < 2; p++) {
                SubPuSize[p][r][c] = rr(0, 3);
                SubPuRowBase[p][r][c] = r;
                SubPuColBase[p][r][c] = c;
            }
            for (int k = 0; k < 12; k++)
                WarpParams[r][c][k / 6][k % 6] =
                    (k % 6 == 2 || k % 6 == 5) ? 65536 + rr(-3000, 3000) : k % 6 < 2 ? rr(-90000, 90000) : rr(-3000, 3000);
        }
    memset(Mask, 0, sizeof Mask);
    memset(RefineMvs, 0, sizeof RefineMvs);
    memset(MvDeltas, 0, sizeof MvDeltas);
    for (int i = 0; i < 64; i++)
        for (int j = 0; j < 64; j++) IntraPred[i][j] = rr(0, (1 << bd) - 1);
    fill_frame(refCur, rr(0, 1));
}

/* ------------------------------------------------------------ intra tests */
static void test_intra(int bd, int iter)
{
    base_state(bd);
    /* the processes are written for any subsampling; Main profile streams
     * are 4:2:0, the other layouts exercise the generic CFL filter paths */
    int ss = rr(0, 7);
    SubsamplingX = ss < 6 ? 1 : ss == 6 ? 1 : 0;
    SubsamplingY = ss < 6 ? 1 : 0;
    int plane = rr(0, 2);
    int log2W, log2H;
    do {
        log2W = rr(2, 6);
        log2H = rr(2, 6);
    } while (abs(log2W - log2H) > 2 || (plane > 0 && (log2W > 5 || log2H > 5) && rr(0, 3)));
    int w = 1 << log2W, h = 1 << log2H;
    int subX = plane ? SubsamplingX : 0, subY = plane ? SubsamplingY : 0;
    int pw = (MiCols * 4) >> subX, ph = (MiRows * 4) >> subY;
    int x = 4 * rr(1, (pw - 4) / 4), y = 4 * rr(1, (ph - 4) / 4);
    if (x + w > FMAX - 8) x = (FMAX - 8 - w) & ~3;
    if (y + h > FMAX - 8) y = (FMAX - 8 - h) & ~3;
    if (x < 16) x = 16;
    if (y < 16) y = 16;
    MiRow = (y << subY) >> 2;
    MiCol = (x << subX) >> 2;
    MiRow &= ~1;
    MiCol &= ~1;
    ChromaMiRow = MiRow;
    ChromaMiCol = MiCol;
    MiSize = block_of((w << subX) >> 2, (h << subY) >> 2);
    if (MiSize < 0) MiSize = 3;
    AvailU = rr(0, 1);
    AvailL = rr(0, 1);
    AvailUChroma = rr(0, 1);
    AvailLChroma = rr(0, 1);
    is_inter = rr(0, 5) == 0;
    int haveLeft = rr(0, 3) != 0, haveAbove = rr(0, 3) != 0;
    int n4ar = rr(0, 3) == 0 ? 0 : rr(0, w >> 2), n4bl = rr(0, 3) == 0 ? 0 : rr(0, h >> 2);
    int mode = is_inter ? (int[]){DC_PRED, V_PRED, H_PRED, SMOOTH_PRED}[rr(0, 3)] : rr(0, 12);
    UVMode = plane > 0 && rr(0, 2) == 0 ? UV_CFL_PRED : rr(0, 12);
    if (UVMode == UV_CFL_PRED && plane > 0) mode = DC_PRED;
    cfl_index = rr(0, 2);
    mrl_index = rr(0, 1) ? rr(1, 3) : 0;
    mrl_sec_index = rr(0, 1);
    use_dip = plane == 0 && !is_inter && rr(0, 3) == 0;
    dip_mode = rr(0, 5);
    dip_transpose = rr(0, 1);
    AngleDeltaY = rr(-3, 3);
    AngleDeltaUV = rr(-3, 3);
    cfl_mh_dir = rr(0, 2);
    CflAlphaU = rr(-16, 16);
    CflAlphaV = rr(-16, 16);
    MiColEnd = (MiCol & ~15) + rr(2, 64);
    if (MiColEnd > MiCols) MiColEnd = MiCols;
    MiRowEnd = (MiRow & ~15) + rr(2, 64);
    if (MiRowEnd > MiRows) MiRowEnd = MiRows;
    if (MiColEnd <= MiCol) MiColEnd = MiCol + 2;
    if (MiRowEnd <= MiRow) MiRowEnd = MiRow + 2;
    sync_ctx();
    static char buf[200];
    snprintf(buf, sizeof buf,
             "intra bd%d it%d plane %d %dx%d at %d,%d mode %d dip %d mrl %d/%d ad %d/%d L%d A%d n4 %d/%d inter %d "
             "uv %d cfl %d ibp %d ef %d",
             bd, iter, plane, w, h, x, y, mode, use_dip, mrl_index, mrl_sec_index, AngleDeltaY, AngleDeltaUV,
             haveLeft, haveAbove, n4ar, n4bl, is_inter, UVMode, cfl_index, enable_ibp, enable_intra_edge_filter);
    what = buf;
    long rc = call(av2_predict_intra, plane, x, y, haveLeft, haveAbove, n4ar, n4bl, mode, log2W, log2H);
    CHECK(rc == 0, "%s: status %ld", what, rc);
    ref_predict_intra(plane, x, y, haveLeft, haveAbove, n4ar, n4bl, mode, log2W, log2H);
    compare();
    if (plane > 0 && UVMode == UV_CFL_PRED && !is_inter && w <= 32 && h <= 32) {
        int txSz = -1;
        for (int t = 0; t < 25; t++)
            if (Tx_Width[t] == w && Tx_Height[t] == h) txSz = t;
        snprintf(buf, sizeof buf, "cfl bd%d it%d plane %d %dx%d cfl_index %d dir %d", bd, iter, plane, w, h, cfl_index,
                 cfl_mh_dir);
        call(av2_predict_chroma_from_luma, plane, x, y, txSz, 0, 0, 0, 0, 0, 0);
        ref_predict_chroma_from_luma(plane, x, y, txSz);
        compare();
    }
}

static void test_palette(int bd, int iter)
{
    base_state(bd);
    int txSz = rr(0, 24);
    while (Tx_Width[txSz] > 64 || Tx_Height[txSz] > 64) txSz = rr(0, 24);
    int w = Tx_Width[txSz], h = Tx_Height[txSz];
    int xs = rr(0, (64 - w) / 4), ys = rr(0, (64 - h) / 4);
    for (int i = 0; i < 8; i++) palette_colors_y[i] = rr(0, (1 << bd) - 1);
    for (int i = 0; i < 64; i++)
        for (int j = 0; j < 64; j++) ColorMapY[i][j] = (uint8_t)rr(0, 7);
    int sx = 4 * rr(4, 40), sy = 4 * rr(4, 40);
    sync_ctx();
    static char buf[100];
    snprintf(buf, sizeof buf, "palette bd%d it%d tx %d", bd, iter, txSz);
    what = buf;
    call(av2_predict_palette, sx, sy, xs, ys, txSz, 0, 0, 0, 0, 0);
    ref_predict_palette(sx, sy, xs, ys, txSz);
    compare();
}

/* ------------------------------------------------------------ inter tests */
enum { K_SIMPLE, K_IBC, K_WARP, K_OPFL, K_REFINE, K_TIP, K_BUILDTIP, K_BAWP, K_INTERINTRA, K_SUB8X8, K_COUNT };
static const char *KN[K_COUNT] = {"simple", "ibc", "warp", "opfl", "refine", "tip", "buildtip", "bawp", "interintra",
                                  "sub8x8"};
static int kind_hits[K_COUNT];

static void fill_refs(int bd)
{
    BitDepth = bd;
    for (int s = 0; s < NSLOTS; s++) fill_frame(slotFrames[s], s & 1);
    /* slot 2 duplicates slot 1 (identical bi-predictions: the TIP optical
     * flow early exit); slot 3 is flat (zero BAWP regression terms) */
    memcpy(slotFrames[2], slotFrames[1], sizeof(RFrame));
    int flat = rr(0, (1 << bd) - 1);
    for (int p = 0; p < 3; p++)
        for (int i = 0; i < FMAX * FMAX; i++) slotFrames[3]->p[p][i] = (uint16_t)flat;
}

/* reference geometry: refFrame r uses slot r + 1 */
static void setup_refs(int allowScale)
{
    for (int r = 0; r < 7; r++) ref_frame_idx[r] = r + 1;
    for (int s = 0; s < NSLOTS; s++) {
        int rw = FrameWidth, rh = FrameHeight;
        if (allowScale && s > 0 && rr(0, 2) == 0) {
            int k = rr(0, 2);
            if (k == 0) { rw = FrameWidth * 2; rh = FrameHeight * 2; }
            else if (k == 1) { rw = FrameWidth * 3 / 2; rh = FrameHeight; }
            else { rw = FrameWidth / 2; rh = FrameHeight * 3 / 4; }
        }
        RefFrameWidth[s] = rw;
        RefFrameHeight[s] = rh;
        RefMiCols[s] = 2 * ((rw + 7) >> 3);
        RefMiRows[s] = 2 * ((rh + 7) >> 3);
    }
    OrderHint = 16;
    for (int r = 0; r < 7; r++) {
        OrderHints[r] = rr(0, 32);
        if (rr(0, 15) == 0) OrderHints[r] = -1;
    }
    for (int r = 0; r < 7; r++) {
        GmType[r] = rr(0, 1) ? 0 : rr(1, 3);
        gm_params[r][0] = rr(-200000, 200000);
        gm_params[r][1] = rr(-200000, 200000);
        gm_params[r][2] = 65536 + rr(-2500, 2500);
        gm_params[r][3] = rr(-2500, 2500);
        gm_params[r][4] = rr(-2500, 2500);
        gm_params[r][5] = 65536 + rr(-2500, 2500);
    }
}

static void random_warp(int *p, int big)
{
    int d = big ? 30000 : 3000;
    p[0] = rr(-300000, 300000);
    p[1] = rr(-300000, 300000);
    p[2] = 65536 + rr(-d, d);
    p[3] = rr(-d, d);
    p[4] = rr(-d, d);
    p[5] = 65536 + rr(-d, d);
}

static void clear_block_state(void)
{
    motion_mode = SIMPLE;
    use_optflow = use_refinemv = use_bawp = use_bawp_chroma = explicit_bawp = explicit_bawp_scale = 0;
    use_amvd = 0;
    compound_type = COMPOUND_AVERAGE;
    wedge_sign = WedgeIndex = mask_type = 0;
    interintra_mode = inter_intra = wedge_interintra = 0;
    CwpIdx = 8;
    use_intrabc = morph_pred = 0;
    force_integer_mv = 0;
    YMode = NEWMV;
    RefMvIdx = 0;
    ExtendDeltaRow = ExtendDeltaCol = 0;
    for (int i = 0; i < 16; i++) RefStackRowOffset[i] = RefStackColOffset[i] = 0;
    TipFrameMode = 1;
    tip_global_wtd_index = 0;
    opfl_refine_type = 0;
    TipInterpFilter = EIGHTTAP_SHARP;
    ClosestPast = 0;
    ClosestFuture = 1;
    NumPastRefs = NumFutureRefs = 1;
    LumaUseOptflowRefinement = 0;
    WarpN[0] = WarpN[1] = 0;
}

static int bawp_ok(int plane, int x, int y, int w, int h, const int mv[2])
{
    int subX = plane ? 1 : 0, subY = plane ? 1 : 0;
    int pw = MiCols * 4 >> subX, ph = MiRows * 4 >> subY;
    int bw = pw - x < w ? pw - x : w, bh = ph - y < h ? ph - y : h;
    int dy = (mv[0] + 3 + (mv[0] >= 0)) >> 3, dx = (mv[1] + 3 + (mv[1] >= 0)) >> 3;
    int refY = (MiRow * 4 + dy) >> subY, refX = (MiCol * 4 + dx) >> subX;
    if (refX < 1 || refY < 1 || refX + bw > pw || refY + bh > ph) return 0;
    if (AvailU && y < 1) return 0;
    if (AvailL && x < 1) return 0;
    return 1;
}

static void run_planes(int kind, int fromBuildTip, int iter)
{
    static char buf[300];
    int bw = Block_Width(MiSize), bh = Block_Height(MiSize);
    for (int plane = 0; plane < 3; plane++) {
        int subX = plane ? 1 : 0, subY = plane ? 1 : 0;
        int x = (MiCol * 4) >> subX, y = (MiRow * 4) >> subY, w = bw >> subX, h = bh >> subY;
        if (w < 4) w = 4;
        if (h < 4) h = 4;
        if (use_bawp && !bawp_ok(plane, x, y, w, h, BlockMvs[0])) use_bawp = 0;
        if (use_intrabc && morph_pred && plane == 0 && !bawp_ok(0, x, y, w, h, Mvs[MiRow][MiCol][0])) morph_pred = 0;
    }
    sync_ctx();
    for (int plane = 0; plane < 3; plane++) {
        int subX = plane ? 1 : 0, subY = plane ? 1 : 0;
        int x = (MiCol * 4) >> subX, y = (MiRow * 4) >> subY, w = bw >> subX, h = bh >> subY;
        if (w < 4) w = 4;
        if (h < 4) h = 4;
        snprintf(buf, sizeof buf,
                 "%s bd%d it%d plane %d bsize %d (%dx%d) at %d,%d ref %d/%d mm %d ym %d ct %d cwp %d opfl %d rmv %d "
                 "bawp %d/%d/%d ibc %d tip %d/%d tipwtd %d scaled %d/%d",
                 KN[kind], BitDepth, iter, plane, MiSize, w, h, x, y, RefFrames[MiRow][MiCol][0],
                 RefFrames[MiRow][MiCol][1], motion_mode, YMode, compound_type, CwpIdx, use_optflow, use_refinemv,
                 use_bawp, explicit_bawp, use_bawp_chroma, use_intrabc, RefFrames[MiRow][MiCol][0] == TIP_FRAME,
                 fromBuildTip, tip_global_wtd_index, ref_is_scaled(RefFrames[MiRow][MiCol][0] & 7, 0),
                 RefFrames[MiRow][MiCol][1] >= 0 && RefFrames[MiRow][MiCol][1] < 7
                     ? ref_is_scaled(RefFrames[MiRow][MiCol][1], 0) : -1);
        what = buf;
        long rc = call(av2_predict_inter, plane, x, y, w, h, MiRow, MiCol, fromBuildTip, 0, 0);
        CHECK(rc == 0, "%s: status %ld", what, rc);
        ref_predict_inter(plane, x, y, w, h, MiRow, MiCol, fromBuildTip, 0);
        if (kind == K_INTERINTRA) {
            /* compute_prediction's inter intra tail: IntraPred blend */
            if (compound_type == COMPOUND_WEDGE && plane == 0) {
                call(av2_wedge_mask, w, h, 0, 0, 0, 0, 0, 0, 0, 0);
                ref_wedge_mask(w, h);
            } else if (compound_type == COMPOUND_INTRA) {
                call(av2_intra_mode_variant_mask, w, h, 0, 0, 0, 0, 0, 0, 0, 0);
                ref_intra_mode_variant_mask(w, h);
            }
            call(av2_mask_blend, plane, x, y, w, h, 0, 0, 0, 0, 0);
            ref_mask_blend(plane, x, y, w, h);
        }
        compare();
    }
    kind_hits[kind]++;
}

static void place_block(int maxLog2)
{
    int b;
    do {
        b = rr(0, BLOCK_SIZES - 1);
    } while (Block_Width(b) > (1 << maxLog2) || Block_Height(b) > (1 << maxLog2));
    MiSize = b;
    int w4 = Num_4x4_Blocks_Wide[b], h4 = Num_4x4_Blocks_High[b];
    int ar = w4 < 2 ? 2 : w4, ac = h4 < 2 ? 2 : h4;
    MiCol = ar * rr(0, (MiCols - ar) / ar);
    MiRow = ac * rr(0, (MiRows - ac) / ac);
    if (MiCol < 2 && MiCols >= 2 * ar) MiCol = ar;
    if (MiRow < 2 && MiRows >= 2 * ac) MiRow = ac;
    ChromaMiRow = MiRow;
    ChromaMiCol = MiCol;
    AvailU = MiRow > 0 && rr(0, 3);
    AvailL = MiCol > 0 && rr(0, 3);
    AvailUChroma = AvailU;
    AvailLChroma = AvailL;
}

static void set_block_refs(int r0, int r1)
{
    RefFrame[0] = r0;
    RefFrame[1] = r1;
    for (int k = 0; k < 2; k++) {
        BlockMvs[k][0] = rr(-500, 500);
        BlockMvs[k][1] = rr(-500, 500);
    }
    int w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
    for (int r = MiRow; r < MiRow + h4 && r < MIMAX; r++)
        for (int c = MiCol; c < MiCol + w4 && c < MIMAX; c++) {
            RefFrames[r][c][0] = r0;
            RefFrames[r][c][1] = r1;
            memcpy(Mvs[r][c], BlockMvs, sizeof BlockMvs);
            InterpFilters[r][c] = rr(0, 3);
        }
}

static int pick_opposite(int *r0, int *r1, int equal)
{
    for (int t = 0; t < 50; t++) {
        int a = rr(0, 6), b = rr(0, 6);
        if (a == b) continue;
        if (equal) {
            int d = rr(1, 8);
            OrderHints[a] = OrderHint - d;
            OrderHints[b] = OrderHint + d;
        } else {
            OrderHints[a] = OrderHint - rr(1, 8);
            OrderHints[b] = OrderHint + rr(1, 8);
        }
        *r0 = rr(0, 1) ? a : b;
        *r1 = *r0 == a ? b : a;
        return 1;
    }
    return 0;
}

static void test_inter(int kind, int iter)
{
    int bd = BitDepth;
    base_state(bd);
    FrameWidth = 8 * rr(16, 20);
    FrameHeight = 8 * rr(16, 20);
    MiCols = 2 * ((FrameWidth + 7) >> 3);
    MiRows = 2 * ((FrameHeight + 7) >> 3);
    MiColEnd = MiCols;
    MiRowEnd = MiRows;
    FrameType = 1;
    clear_block_state();
    int allowScale = kind == K_SIMPLE || kind == K_WARP || kind == K_BAWP || kind == K_INTERINTRA;
    setup_refs(allowScale && rr(0, 1));
    int fromBuildTip = 0;
    int r0 = rr(0, 6), r1 = NONE;
    switch (kind) {
    case K_SIMPLE:
        place_block(rr(0, 4) ? 6 : 7);
        if (rr(0, 1)) {
            do r1 = rr(0, 6); while (r1 == r0);
            compound_type = rr(0, 2);
            if (ref_is_thin_4xn_nx4_block() && compound_type == COMPOUND_DIFFWTD) compound_type = COMPOUND_AVERAGE;
            if (compound_type == COMPOUND_WEDGE && Wedge_Bits[MiSize] == 0) compound_type = COMPOUND_DIFFWTD;
            CwpIdx = (int[]){8, 12, 4, 10, 6, 20, -4}[rr(0, 6)];
            YMode = rr(0, 3) ? NEW_NEWMV : GLOBAL_GLOBALMV;
            if (YMode == GLOBAL_GLOBALMV && rr(0, 1)) GmType[r0] = GmType[r1] = 0;
        } else {
            YMode = rr(0, 2) ? NEWMV : GLOBALMV;
            if (YMode == GLOBALMV && rr(0, 1)) GmType[r0] = 0;
        }
        wedge_sign = rr(0, 1);
        WedgeIndex = rr(0, 67);
        mask_type = rr(0, 1);
        force_integer_mv = rr(0, 7) == 0;
        set_block_refs(r0, r1);
        break;
    case K_IBC:
        place_block(6);
        use_intrabc = 1;
        YMode = DC_PRED;
        morph_pred = rr(0, 1);
        set_block_refs(INTRA_FRAME, NONE);
        for (int r = MiRow; r < MiRow + Num_4x4_Blocks_High[MiSize]; r++)
            for (int c = MiCol; c < MiCol + Num_4x4_Blocks_Wide[MiSize]; c++) InterpFilters[r][c] = BILINEAR;
        break;
    case K_WARP: {
        place_block(6);
        int sub = rr(0, 4);
        if (sub <= 2) {
            motion_mode = sub == 0 ? LOCALWARP : sub == 1 ? DELTAWARP : EXTENDWARP;
            YMode = motion_mode == EXTENDWARP ? NEWMV : (rr(0, 1) ? NEWMV : NEW_NEWMV);
            if (motion_mode == LOCALWARP && rr(0, 2) == 0) {
                do r1 = rr(0, 6); while (r1 == r0);
                YMode = NEW_NEWMV;
            }
        } else {
            YMode = sub == 3 ? GLOBALMV : GLOBAL_GLOBALMV;
            if (YMode == GLOBAL_GLOBALMV) do r1 = rr(0, 6); while (r1 == r0);
            if (GmType[r0] == 0) GmType[r0] = 2;
            if (rr(0, 3) == 0) random_warp(gm_params[r0], 1);
        }
        force_integer_mv = rr(0, 9) == 0;
        set_block_refs(r0, r1);
        random_warp(LocalWarpParams[0], rr(0, 4) == 0);
        random_warp(LocalWarpParams[1], rr(0, 4) == 0);
        if (motion_mode == DELTAWARP) {
            ref_reduce_warp_model(LocalWarpParams[0]);
            ref_reduce_warp_model(LocalWarpParams[1]);
        }
        int w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
        int cy = MiRow * 4 + h4 * 2 - 1, cx = MiCol * 4 + w4 * 2 - 1;
        for (int k = 0; k < 2; k++) {
            WarpN[k] = rr(0, 8);
            int spread = rr(0, 3) ? 40 : 1;
            for (int i = 0; i < 8; i++) {
                int sy = (cy + rr(-spread, spread)) * 8, sx = (cx + rr(-spread, spread)) * 8;
                WarpCand[k][i][0] = sy;
                WarpCand[k][i][1] = sx;
                WarpCand[k][i][2] = sy + BlockMvs[k][0] + rr(-60, 60);
                WarpCand[k][i][3] = sx + BlockMvs[k][1] + rr(-60, 60);
            }
        }
        if (motion_mode == EXTENDWARP) {
            if (MiRow < 1) MiRow = 2;
            if (MiCol < 1) MiCol = 2;
            set_block_refs(r0, NONE);
            RefMvIdx = rr(0, 3);
            RefStackRowOffset[RefMvIdx] = rr(0, 1) ? -1 : rr(0, 2);
            RefStackColOffset[RefMvIdx] = rr(0, 1) ? -1 : rr(0, 2);
            if (rr(0, 1)) { ExtendDeltaRow = -1; ExtendDeltaCol = rr(0, w4 - 1); }
            else { ExtendDeltaRow = rr(0, h4 - 1); ExtendDeltaCol = -1; }
            int dr = RefStackRowOffset[RefMvIdx], dc = RefStackColOffset[RefMvIdx];
            if (dr != -1 && dc != -1) { dr = ExtendDeltaRow; dc = ExtendDeltaCol; }
            int nr = MiRow + dr, nc = MiCol + dc;
            if (rr(0, 1)) { RefFrames[nr][nc][0] = r0; }
            else { RefFrames[nr][nc][1] = r0; if (RefFrames[nr][nc][0] == r0) RefFrames[nr][nc][0] = (r0 + 1) % 7; }
            MotionModes[nr][nc] = rr(0, 4);
            YModes[nr][nc] = rr(0, 2) ? GLOBALMV : (rr(0, 1) ? GLOBAL_GLOBALMV : NEWMV);
            if (RefFrames[nr][nc][1] == NONE && YModes[nr][nc] == GLOBAL_GLOBALMV) YModes[nr][nc] = GLOBALMV;
        }
        break;
    }
    case K_OPFL:
    case K_REFINE: {
        place_block(6);
        while (Block_Width(MiSize) < 8 || Block_Height(MiSize) < 8 ||
               (kind == K_REFINE && Block_Width(MiSize) < 16 && Block_Height(MiSize) < 16))
            place_block(6);
        pick_opposite(&r0, &r1, kind == K_REFINE ? rr(0, 3) != 0 : 0);
        YMode = rr(0, 2) ? NEW_NEWMV : (rr(0, 1) ? NEAR_NEARMV : JOINT_NEWMV);
        opfl_refine_type = rr(0, 2);
        use_optflow = kind == K_OPFL ? 1 : rr(0, 1);
        use_refinemv = kind == K_REFINE;
        CwpIdx = 8;
        set_block_refs(r0, r1);
        if (rr(0, 1)) {
            for (int k = 0; k < 2; k++) BlockMvs[k][0] = BlockMvs[k][1] = 0;
            int w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
            for (int r = MiRow; r < MiRow + h4; r++)
                for (int c = MiCol; c < MiCol + w4; c++) memcpy(Mvs[r][c], BlockMvs, sizeof BlockMvs);
        }
        break;
    }
    case K_TIP:
    case K_BUILDTIP: {
        if (kind == K_BUILDTIP) {
            MiSize = rr(0, 1) ? BLOCK_8X8 : BLOCK_16X16;
            int s4 = Num_4x4_Blocks_Wide[MiSize];
            MiCol = s4 * rr(0, MiCols / s4 - 1);
            MiRow = s4 * rr(0, MiRows / s4 - 1);
            AvailU = AvailL = AvailUChroma = AvailLChroma = 0;
        } else {
            place_block(rr(0, 3) ? 6 : 8);
        }
        int a, b, same = rr(0, 3) == 0;
        pick_opposite(&a, &b, rr(0, 1));
        if (same) {
            /* refFrames 0 / 1 use slots 1 / 2 (identical content) */
            int d = rr(1, 4);
            a = 0;
            b = 1;
            OrderHints[0] = OrderHint - d;
            OrderHints[1] = OrderHint + d;
        }
        ClosestPast = OrderHints[a] < OrderHint ? a : b;
        ClosestFuture = ClosestPast == a ? b : a;
        if (rr(0, 4) == 0) { NumFutureRefs = 0; OrderHints[ClosestFuture] = OrderHint - rr(1, 5); }
        TipFrameMode = kind == K_BUILDTIP ? TIP_FRAME_AS_OUTPUT : rr(1, 2);
        opfl_refine_type = rr(0, 3);
        TipInterpFilter = rr(0, 1) ? EIGHTTAP_SHARP : rr(0, 3);
        int refineCase = NumFutureRefs > 0 && NumPastRefs > 0 && enable_tip_refinemv &&
                         (opfl_refine_type != 0 || enable_refinemv);
        tip_global_wtd_index = refineCase ? 0 : rr(0, 7);
        if (kind == K_TIP) {
            RefFrame[0] = TIP_FRAME;
            RefFrame[1] = NONE;
            set_block_refs(TIP_FRAME, NONE);
            for (int k = 0; k < 2; k++) BlockMvs[k][0] = BlockMvs[k][1] = 0;
            int w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
            for (int r = MiRow; r < MiRow + h4; r++)
                for (int c = MiCol; c < MiCol + w4; c++) {
                    Mvs[r][c][0][0] = same ? 0 : rr(-40, 40);
                    Mvs[r][c][0][1] = same ? 0 : rr(-40, 40);
                    if (same) memset(TipMf[r >> 1][c >> 1], 0, sizeof TipMf[0][0]);
                }
            YMode = NEARMV;
        } else {
            fromBuildTip = 1;
            CwpIdx = Tip_Weighting_Factor[tip_global_wtd_index];
            use_optflow = opfl_refine_type != 0 && TipInterpFilter == EIGHTTAP_SHARP && enable_tip_refinemv;
            set_block_refs(ClosestPast, ClosestFuture);
            if (same) {
                memset(BlockMvs, 0, sizeof BlockMvs);
                memset(Mvs[MiRow][MiCol], 0, sizeof Mvs[0][0]);
            }
        }
        break;
    }
    case K_BAWP:
        place_block(6);
        YMode = (int[]){NEARMV, NEWMV, GLOBALMV}[rr(0, 2)];
        GmType[r0] = 0;
        use_bawp = 1;
        use_bawp_chroma = rr(0, 1);
        explicit_bawp = rr(0, 1);
        explicit_bawp_scale = rr(0, 1);
        use_amvd = rr(0, 1);
        set_block_refs(r0, NONE);
        for (int k = 0; k < 2; k++) {
            BlockMvs[k][0] = rr(-100, 100);
            BlockMvs[k][1] = rr(-100, 100);
        }
        memcpy(Mvs[MiRow][MiCol], BlockMvs, sizeof BlockMvs);
        break;
    case K_INTERINTRA:
        place_block(6);
        GmType[r0] = 0;
        inter_intra = 1;
        interintra_mode = rr(0, 3);
        wedge_interintra = Wedge_Bits[MiSize] ? rr(0, 1) : 0;
        compound_type = wedge_interintra ? COMPOUND_WEDGE : COMPOUND_INTRA;
        WedgeIndex = rr(0, 67);
        wedge_sign = 0;
        set_block_refs(r0, INTRA_FRAME);
        break;
    case K_SUB8X8:
        break;
    }
    run_planes(kind, fromBuildTip, iter);
}

/* compute_prediction's sub8x8Inter chroma path: several luma blocks feed one
 * chroma block, each with its own MI candidate */
static void test_sub8x8(int iter)
{
    base_state(BitDepth);
    FrameWidth = FrameHeight = 160;
    MiCols = MiRows = 40;
    MiColEnd = MiRows;
    clear_block_state();
    setup_refs(rr(0, 1));
    MiSize = 0;
    MiCol = 2 * rr(1, 18);
    MiRow = 2 * rr(1, 18);
    for (int r = MiRow; r < MiRow + 2; r++)
        for (int c = MiCol; c < MiCol + 2; c++) {
            RefFrames[r][c][0] = rr(0, 6);
            RefFrames[r][c][1] = rr(0, 1) ? NONE : rr(0, 6);
            MiSizes[0][r][c] = 0;
        }
    RefFrame[0] = RefFrames[MiRow][MiCol][0];
    RefFrame[1] = RefFrames[MiRow][MiCol][1];
    sync_ctx();
    static char buf[100];
    snprintf(buf, sizeof buf, "sub8x8 bd%d it%d", BitDepth, iter);
    what = buf;
    for (int plane = 1; plane < 3; plane++)
        for (int r = 0; r < 2; r++)
            for (int c = 0; c < 2; c++) {
                int x = (MiCol >> 1) * 4 + ((c * 4) >> 1), y = (MiRow >> 1) * 4 + ((r * 4) >> 1);
                long rc = call(av2_predict_inter, plane, x, y, 2, 2, MiRow + r, MiCol + c, 0, 1, 0);
                CHECK(rc == 0, "%s: status %ld", what, rc);
                ref_predict_inter(plane, x, y, 2, 2, MiRow + r, MiCol + c, 0, 1);
            }
    compare();
    kind_hits[K_SUB8X8]++;
}

/* exported warp helpers against the transcription */
static void test_warp_helpers(int iter)
{
    base_state(8);
    place_block(7);
    for (int k = 0; k < 2; k++) {
        BlockMvs[k][0] = rr(-2000, 2000);
        BlockMvs[k][1] = rr(-2000, 2000);
    }
    sync_ctx();
    int p[6], q[6];
    random_warp(p, 1);
    if (rr(0, 3) == 0) { p[2] = rr(-200000, 200000); p[3] = rr(-200000, 200000); }
    memcpy(q, p, sizeof p);
    call(av2_reduce_warp_model, (long)q, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    ref_reduce_warp_model(p);
    CHECK(!memcmp(p, q, sizeof p), "reduce_warp_model it%d", iter);
    int refList = rr(0, 1), cx, cy;
    long r = call(av2_get_warp_translation, (long)q, refList, 0, 0, 0, 0, 0, 0, 0, 0);
    ref_get_warp_translation(p, refList, &cx, &cy);
    CHECK((int)r == cx && (int)tramp_rdx == cy, "get_warp_translation it%d", iter);
    int a, b, g, d;
    random_warp(p, rr(0, 1));
    long v = call(av2_setup_shear, (long)p, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    CHECK((int)v == ref_setup_shear(p, &a, &b, &g, &d), "setup_shear it%d", iter);
}

int main(void)
{
    load_tables();
    ctx = aligned_alloc(64, AV2D_SIZE);
    memset(ctx, 0, AV2D_SIZE);
    refCur = calloc(1, sizeof(RFrame));
    asmCur = calloc(1, sizeof(RFrame));
    savedCur = calloc(1, sizeof(RFrame));
    for (int s = 0; s < NSLOTS; s++) slotFrames[s] = calloc(1, sizeof(RFrame));
    frs = aligned_alloc(64, (NSLOTS + 1) * FR_SIZE);
    memset(frs, 0, (NSLOTS + 1) * FR_SIZE);
    mi_arr = calloc((size_t)MIMAX * MIMAX, MI_SIZE_BYTES);
    warp_arr = calloc((size_t)MIMAX * MIMAX, WARP_MI_BYTES);
    if (!ctx || !refCur || !asmCur || !frs || !mi_arr || !warp_arr) return 1;
    CurrFrame = refCur;
    for (int i = 0; i <= NSLOTS; i++) {
        RFrame *f = i == 0 ? asmCur : slotFrames[i - 1];
        uint8_t *fr = frs + i * FR_SIZE;
        *(uint16_t **)(fr + FR_y) = f->p[0];
        *(uint16_t **)(fr + FR_u) = f->p[1];
        *(uint16_t **)(fr + FR_v) = f->p[2];
        *(int32_t *)(fr + FR_stride_y) = FMAX * 2;
        *(int32_t *)(fr + FR_stride_uv) = FMAX * 2;
        if (i) {
            *(uint8_t **)(ctx + AV2D_slot + (i - 1) * 8) = fr;
            FrameStore[i - 1] = f;
        }
    }
    *(uint8_t **)(ctx + AV2D_cur) = frs;
    *(uint8_t **)(ctx + AV2D_mi) = mi_arr;
    *(uint8_t **)(ctx + AV2D_warp_params) = warp_arr;
    I32(AV2D_mi_stride) = MIMAX;

    for (int it = 0; it < 4000; it++) test_intra(it & 1 ? 10 : 8, it);
    for (int it = 0; it < 200; it++) test_palette(it & 1 ? 10 : 8, it);
    for (int it = 0; it < 2000; it++) test_warp_helpers(it);
    for (int bd = 8; bd <= 10; bd += 2) {
        fill_refs(bd);
        for (int it = 0; it < 300; it++)
            for (int k = 0; k < K_COUNT; k++) {
                BitDepth = bd;
                if (k == K_SUB8X8) test_sub8x8(it);
                else test_inter(k, it);
            }
    }
    for (int k = 0; k < K_COUNT; k++) printf("%s: %d cases\n", KN[k], kind_hits[k]);
    if (failures) {
        fprintf(stderr, "av2_pred_test: %d failures\n", failures);
        return 1;
    }
    printf("av2_pred_test: all cases bit-exact\n");
    return 0;
}

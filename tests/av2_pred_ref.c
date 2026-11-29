/* av2_pred_ref.c - C transcription of AV2 v1.0.0 section 7.13 (see
 * av2_pred_ref.h).  Each function cites its spec process. */
#include "av2_pred_ref.h"

/* ------------------------------------------------------------ state */
int16_t Dip_Weights[6][64][11];
int16_t Dr_Interp_Filter[32][4];
int Mrl_Index_To_Delta[4], Ibp_Weights[5][16], Intra_Edge_Kernel[3][5], Refinemv_Neighbors[24][2];
/* Subpel_Filters (AV2 7.13.3.4 spec text, identical to AV1 7.11.3.4). */
int Subpel_Filters[6][16][8] = {{{0, 0, 0, 128, 0, 0, 0, 0}, {0, 2, -6, 126, 8, -2, 0, 0}, {0, 2, -10, 122, 18, -4, 0, 0}, {0, 2, -12, 116, 28, -8, 2, 0}, {0, 2, -14, 110, 38, -10, 2, 0}, {0, 2, -14, 102, 48, -12, 2, 0}, {0, 2, -16, 94, 58, -12, 2, 0}, {0, 2, -14, 84, 66, -12, 2, 0}, {0, 2, -14, 76, 76, -14, 2, 0}, {0, 2, -12, 66, 84, -14, 2, 0}, {0, 2, -12, 58, 94, -16, 2, 0}, {0, 2, -12, 48, 102, -14, 2, 0}, {0, 2, -10, 38, 110, -14, 2, 0}, {0, 2, -8, 28, 116, -12, 2, 0}, {0, 0, -4, 18, 122, -10, 2, 0}, {0, 0, -2, 8, 126, -6, 2, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 2, 28, 62, 34, 2, 0, 0}, {0, 0, 26, 62, 36, 4, 0, 0}, {0, 0, 22, 62, 40, 4, 0, 0}, {0, 0, 20, 60, 42, 6, 0, 0}, {0, 0, 18, 58, 44, 8, 0, 0}, {0, 0, 16, 56, 46, 10, 0, 0}, {0, -2, 16, 54, 48, 12, 0, 0}, {0, -2, 14, 52, 52, 14, -2, 0}, {0, 0, 12, 48, 54, 16, -2, 0}, {0, 0, 10, 46, 56, 16, 0, 0}, {0, 0, 8, 44, 58, 18, 0, 0}, {0, 0, 6, 42, 60, 20, 0, 0}, {0, 0, 4, 40, 62, 22, 0, 0}, {0, 0, 4, 36, 62, 26, 0, 0}, {0, 0, 2, 34, 62, 28, 2, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {-2, 2, -6, 126, 8, -2, 2, 0}, {-2, 6, -12, 124, 16, -6, 4, -2}, {-2, 8, -18, 120, 26, -10, 6, -2}, {-4, 10, -22, 116, 38, -14, 6, -2}, {-4, 10, -22, 108, 48, -18, 8, -2}, {-4, 10, -24, 100, 60, -20, 8, -2}, {-4, 10, -24, 90, 70, -22, 10, -2}, {-4, 12, -24, 80, 80, -24, 12, -4}, {-2, 10, -22, 70, 90, -24, 10, -4}, {-2, 8, -20, 60, 100, -24, 10, -4}, {-2, 8, -18, 48, 108, -22, 10, -4}, {-2, 6, -14, 38, 116, -22, 10, -4}, {-2, 6, -10, 26, 120, -18, 8, -2}, {-2, 4, -6, 16, 124, -12, 6, -2}, {0, 2, -2, 8, 126, -6, 2, -2}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, 0, 120, 8, 0, 0, 0}, {0, 0, 0, 112, 16, 0, 0, 0}, {0, 0, 0, 104, 24, 0, 0, 0}, {0, 0, 0, 96, 32, 0, 0, 0}, {0, 0, 0, 88, 40, 0, 0, 0}, {0, 0, 0, 80, 48, 0, 0, 0}, {0, 0, 0, 72, 56, 0, 0, 0}, {0, 0, 0, 64, 64, 0, 0, 0}, {0, 0, 0, 56, 72, 0, 0, 0}, {0, 0, 0, 48, 80, 0, 0, 0}, {0, 0, 0, 40, 88, 0, 0, 0}, {0, 0, 0, 32, 96, 0, 0, 0}, {0, 0, 0, 24, 104, 0, 0, 0}, {0, 0, 0, 16, 112, 0, 0, 0}, {0, 0, 0, 8, 120, 0, 0, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, -4, 126, 8, -2, 0, 0}, {0, 0, -8, 122, 18, -4, 0, 0}, {0, 0, -10, 116, 28, -6, 0, 0}, {0, 0, -12, 110, 38, -8, 0, 0}, {0, 0, -12, 102, 48, -10, 0, 0}, {0, 0, -14, 94, 58, -10, 0, 0}, {0, 0, -12, 84, 66, -10, 0, 0}, {0, 0, -12, 76, 76, -12, 0, 0}, {0, 0, -10, 66, 84, -12, 0, 0}, {0, 0, -10, 58, 94, -14, 0, 0}, {0, 0, -10, 48, 102, -12, 0, 0}, {0, 0, -8, 38, 110, -12, 0, 0}, {0, 0, -6, 28, 116, -10, 0, 0}, {0, 0, -4, 18, 122, -8, 0, 0}, {0, 0, -2, 8, 126, -4, 0, 0}}, {{0, 0, 0, 128, 0, 0, 0, 0}, {0, 0, 30, 62, 34, 2, 0, 0}, {0, 0, 26, 62, 36, 4, 0, 0}, {0, 0, 22, 62, 40, 4, 0, 0}, {0, 0, 20, 60, 42, 6, 0, 0}, {0, 0, 18, 58, 44, 8, 0, 0}, {0, 0, 16, 56, 46, 10, 0, 0}, {0, 0, 14, 54, 48, 12, 0, 0}, {0, 0, 12, 52, 52, 12, 0, 0}, {0, 0, 12, 48, 54, 14, 0, 0}, {0, 0, 10, 46, 56, 16, 0, 0}, {0, 0, 8, 44, 58, 18, 0, 0}, {0, 0, 6, 42, 60, 20, 0, 0}, {0, 0, 4, 40, 62, 22, 0, 0}, {0, 0, 4, 36, 62, 26, 0, 0}, {0, 0, 2, 34, 62, 30, 0, 0}}};
int Warped_Filters[449][8], Ext_Warped_Filters[65][6];
int Wedge_Cos_Lut[20], Wedge_Sin_Lut[20], Pos_Dist_2_Bld_Weight[32], Neg_Dist_2_Bld_Weight[32];
int Wedge_Codebook[68][3], Ii_Weights_1d[128], Cfl_Filters_420[3][3][3], Cfl_Filters_422[3][3];
int Division_Pow2_W[8], Division_Pow2_O[8], Division_Pow2_B[8];

RFrame *CurrFrame;
RFrame *FrameStore[NSLOTS];
int BitDepth, SubsamplingX, SubsamplingY, MiCols, MiRows, MiColEnd, MiRowEnd, SbSize;
int MiRow, MiCol, MiSize, ChromaMiRow, ChromaMiCol, AvailU, AvailL, AvailUChroma, AvailLChroma;
int TreeType, is_inter, UVMode, YMode, cfl_index, cfl_ds_filter_index, mrl_index, mrl_sec_index;
int use_dip, dip_mode, dip_transpose, AngleDeltaY, AngleDeltaUV, enable_ibp, enable_intra_edge_filter;
int CflAlphaU, CflAlphaV, cfl_mh_dir, PlaneStart;
int palette_colors_y[8];
uint8_t ColorMapY[64][64];
int IntraPred[64][64];
int YModes[MIMAX][MIMAX], UVSmooth[MIMAX][MIMAX], InterpFilters[MIMAX][MIMAX];
int MotionModes[MIMAX][MIMAX], MiSizes[2][MIMAX][MIMAX];
int RefFrames[MIMAX][MIMAX][2], Mvs[MIMAX][MIMAX][2][2], SubMvs[MIMAX][MIMAX][2][2];
int WarpParams[MIMAX][MIMAX][2][6];
int SubPuSize[2][MIMAX][MIMAX], SubPuRowBase[2][MIMAX][MIMAX], SubPuColBase[2][MIMAX][MIMAX];
int FrameWidth, FrameHeight, FrameType, OrderHint, OrderHints[8], ref_frame_idx[8];
int RefMiCols[NSLOTS], RefMiRows[NSLOTS], RefFrameWidth[NSLOTS], RefFrameHeight[NSLOTS];
int GmType[8], gm_params[8][6], ClosestPast, ClosestFuture, NumPastRefs, NumFutureRefs;
int tip_global_wtd_index, opfl_refine_type, enable_tip_refinemv, enable_refinemv, TipInterpFilter;
int TipFrameMode, enable_imp_msk_bld, force_integer_mv;
int motion_mode, use_optflow, use_refinemv, use_bawp, use_bawp_chroma, explicit_bawp;
int explicit_bawp_scale, use_amvd, compound_type, wedge_sign, WedgeIndex, mask_type;
int interintra_mode, inter_intra, wedge_interintra, CwpIdx, use_intrabc, morph_pred;
int BlockMvs[2][2], LocalWarpParams[2][6], RefFrame[2], RefMvIdx;
int RefStackRowOffset[16], RefStackColOffset[16], ExtendDeltaRow, ExtendDeltaCol;
int LumaUseOptflowRefinement;
int Mask[256][256];
int RefineMvs[64][64][2][2], MvDeltas[64][64][2][2];
int BawpAlpha;

/* ------------------------------------------------------------ 4.8 */
static ll Abs(ll x) { return x < 0 ? -x : x; }
static ll Min(ll a, ll b) { return a <= b ? a : b; }
static ll Max(ll a, ll b) { return a >= b ? a : b; }
static ll Clip3(ll lo, ll hi, ll x) { return x < lo ? lo : x > hi ? hi : x; }
static ll Clip1(ll x) { return Clip3(0, (1 << BitDepth) - 1, x); }
static ll Round2(ll x, int n)
{
    if (n == 0) return x;
    return (x + (1LL << (n - 1))) >> n;
}
static ll Round2Signed(ll x, int n) { return x >= 0 ? Round2(x, n) : -Round2(-x, n); }
static int FloorLog2(ll x)
{
    int s = 0;
    while (x != 0) { x >>= 1; s++; }
    return s - 1;
}
static int GetMsb(ll x) { return x == 0 ? 0 : FloorLog2(x); }
static int CeilLog2(ll x)
{
    if (x < 2) return 0;
    int i = 1;
    ll p = 2;
    while (p < x) { i++; p <<= 1; }
    return i;
}

#define CUR(plane, r, c) PIX(CurrFrame, plane, r, c)

/* 7.13.3.22 */
void ref_resolve_divisor(ll d, int *divShift, int *divFactor)
{
    int n = FloorLog2(Abs(d));
    ll e = Abs(d) - (1LL << n);
    ll f = n > DIV_LUT_BITS ? Round2(e, n - DIV_LUT_BITS) : e << (DIV_LUT_BITS - n);
    *divShift = n + DIV_LUT_PREC_BITS;
    *divFactor = d < 0 ? -Div_Lut[f] : Div_Lut[f];
}

/* ===================================================== 7.13.2 intra */
static int ABuf[600], LBuf[600], ASBuf[600], LSBuf[600];
#define AboveRow (ABuf + 64)
#define LeftCol (LBuf + 64)
#define AboveSecRow (ASBuf + 64)
#define LeftSecCol (LSBuf + 64)
static int CflRef[2][160][160];
static int CflAbove, CflLeft, CflRefWidth, CflRefHeight;
static int MrlIndex;

static int get_cfl_luma_sample(int chromaX, int chromaY, int clampX, int clampY)
{
    int lumaX = chromaX << SubsamplingX;
    int lumaY = chromaY << SubsamplingY;
    int sbRow = MiRow >> Mi_Height_Log2[SbSize];
    int limitLumaY = sbRow * Block_Height(SbSize) - 1;
    int filterIdx = cfl_ds_filter_index;
    if (filterIdx == 3) filterIdx = 0;
    ll t = 0;
    int subX = SubsamplingX, subY = SubsamplingY;
    for (int dy = -subY; dy <= subY; dy++) {
        for (int dx = -subX; dx <= subX; dx++) {
            ll v = CUR(0, Max(limitLumaY, lumaY + (clampY ? Max(0, dy) : dy)),
                       lumaX + (clampX ? Max(0, dx) : dx));
            if (subX && subY) t += Cfl_Filters_420[filterIdx][dy + subY][dx + subX] * v;
            else if (subX) t += Cfl_Filters_422[filterIdx][dx + subX] * v;
            else t = 8 * v;
        }
    }
    return (int)(t >> 3);
}

static int cfl_ref_luma_avail(int i, int j, int w, int h)
{
    return (i < CflAbove || j < CflLeft + w) && (i < CflAbove + h || j < CflLeft);
}

static ll approx_divide(ll num, ll den)
{
    int shift, scale;
    ref_resolve_divisor(den, &shift, &scale);
    return Round2(num * scale, shift);
}

static int predA[64][64], predB[64][64];

/* 7.13.2.2 */
static void basic_pred(int w, int h, int pred[64][64])
{
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int base = AboveRow[j] + LeftCol[i] - AboveRow[-1];
            int pLeft = (int)Abs(base - LeftCol[i]);
            int pTop = (int)Abs(base - AboveRow[j]);
            int pTopLeft = (int)Abs(base - AboveRow[-1]);
            if (pLeft <= pTop && pLeft <= pTopLeft) pred[i][j] = LeftCol[i];
            else if (pTop <= pTopLeft) pred[i][j] = AboveRow[j];
            else pred[i][j] = AboveRow[-1];
        }
}

/* 7.13.2.3 - 7.13.2.6 */
static void dip_avg(int dir, int n, int f[5])
{
    int down = n >> 2;
    for (int i = 0; i < 5; i++) {
        ll t = 0;
        for (int j = 0; j < down; j++) t += dir ? LeftCol[i * down + j] : AboveRow[i * down + j];
        f[i] = (int)((t + (down >> 1)) / down);
    }
}

static void dip_pred(int w, int h, int pred[64][64])
{
    int f[11], fAbove[5], fLeft[5];
    f[0] = AboveRow[-1];
    dip_avg(0, w, fAbove);
    dip_avg(1, h, fLeft);
    for (int i = 0; i < 4; i++) {
        f[i + 1] = dip_transpose ? fLeft[i] : fAbove[i];
        f[i + 5] = dip_transpose ? fAbove[i] : fLeft[i];
    }
    f[9] = dip_transpose ? fLeft[4] : fAbove[4];
    f[10] = dip_transpose ? fAbove[4] : fLeft[4];
    int dipPred[8][8];
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) {
            ll c = 0;
            for (int k = 0; k < 11; k++) c += (ll)Dip_Weights[dip_mode][i * 8 + j][k] * f[k];
            int v = (int)Clip1(Round2(c, 10));
            if (dip_transpose) dipPred[j][i] = v;
            else dipPred[i][j] = v;
        }
    int upx = (int)Max(1, w / 8), upy = (int)Max(1, h / 8);
    int downx = (int)Max(1, 8 / w), downy = (int)Max(1, 8 / h);
    static int horzInterp[8][64];
    for (int i = 0; i < Min(h, 8); i++) {
        int y = (i + 1) * upy - 1;
        for (int j = 0; j < Min(w, 8); j++) {
            int p0 = j == 0 ? LeftCol[y] : dipPred[i * downy][(j - 1) * downx];
            int p1 = dipPred[i * downy][j * downx];
            for (int k = 0; k < upx; k++) {
                int x = j * upx + k, w1 = k + 1;
                horzInterp[i][x] = ((upx - w1) * p0 + w1 * p1) / upx;
            }
        }
    }
    for (int x = 0; x < w; x++)
        for (int i = 0; i < Min(h, 8); i++) {
            int p0 = i == 0 ? AboveRow[x] : horzInterp[i - 1][x];
            int p1 = horzInterp[i][x];
            for (int k = 0; k < upy; k++) {
                int y = i * upy + k, w1 = k + 1;
                pred[y][x] = ((upy - w1) * p0 + w1 * p1) / upy;
            }
        }
}

/* 7.13.2.15 / 7.13.2.16 */
static int is_smooth(int row, int col, int plane)
{
    if (plane > 0) return UVSmooth[row][col];
    int mode = YModes[row][col];
    return mode == SMOOTH_PRED || mode == SMOOTH_V_PRED || mode == SMOOTH_H_PRED;
}
static int get_filter_type_above(int plane)
{
    int aboveSmooth = 0, r, c;
    if (plane == 0 ? AvailU : AvailUChroma) {
        if (plane > 0 && TreeType == SHARED_PART) { r = ChromaMiRow - 1; c = ChromaMiCol; }
        else { r = MiRow - 1; c = MiCol; }
        aboveSmooth = is_smooth(r, c, plane);
    }
    return aboveSmooth;
}
static int get_filter_type_left(int plane)
{
    int leftSmooth = 0, r, c;
    if (plane == 0 ? AvailL : AvailLChroma) {
        if (plane > 0 && TreeType == SHARED_PART) { r = ChromaMiRow; c = ChromaMiCol - 1; }
        else { r = MiRow; c = MiCol - 1; }
        leftSmooth = is_smooth(r, c, plane);
    }
    return leftSmooth;
}

/* 7.13.2.17 */
static int intra_edge_filter_strength_selection(int w, int h, int filterType, int delta)
{
    int d = (int)Abs(delta), blkWh = w + h, strength = 0;
    if (filterType == 0) {
        if (blkWh <= 8) { if (d >= 56) strength = 1; }
        else if (blkWh <= 12) { if (d >= 40) strength = 1; }
        else if (blkWh <= 16) { if (d >= 40) strength = 1; }
        else if (blkWh <= 24) {
            if (d >= 8) strength = 1;
            if (d >= 16) strength = 2;
            if (d >= 32) strength = 3;
        } else if (blkWh <= 32) {
            strength = 1;
            if (d >= 4) strength = 2;
            if (d >= 32) strength = 3;
        } else strength = 3;
    } else {
        if (blkWh <= 8) {
            if (d >= 40) strength = 1;
            if (d >= 64) strength = 2;
        } else if (blkWh <= 16) {
            if (d >= 20) strength = 1;
            if (d >= 48) strength = 2;
        } else if (blkWh <= 24) {
            if (d >= 4) strength = 3;
        } else strength = 3;
    }
    return strength;
}

/* 7.13.2.18 */
static void intra_edge_filter(int sz, int strength, int left)
{
    if (strength == 0) return;
    int edge[300];
    for (int i = 0; i < sz; i++) edge[i] = left ? LeftCol[i - 1] : AboveRow[i - 1];
    for (int i = 1; i < sz; i++) {
        int s = 0;
        for (int j = 0; j < INTRA_EDGE_TAPS; j++) {
            int k = (int)Clip3(0, sz - 1, i - 2 + j);
            s += Intra_Edge_Kernel[strength - 1][j] * edge[k];
        }
        if (left) LeftCol[i - 1] = (s + 8) >> 4;
        else AboveRow[i - 1] = (s + 8) >> 4;
    }
}

/* 7.13.2.14 */
static int filter_corner(void)
{
    int s = LeftCol[0] * 5 + AboveRow[-1] * 6 + AboveRow[0] * 5;
    return (int)Round2(s, 4);
}

/* wide_angle_mapping (5.20.7.29 neighbourhood) */
static int wide_angle_mapping(int w, int h, int pAngle)
{
    if ((h == 2 * w && pAngle < WAIP_WH_RATIO_2_THRES) || (h == 4 * w && pAngle < WAIP_WH_RATIO_4_THRES) ||
        (h == 8 * w && pAngle < WAIP_WH_RATIO_8_THRES) || (h == 16 * w && pAngle < WAIP_WH_RATIO_16_THRES))
        return 180 + pAngle;
    if ((w == 2 * h && pAngle > 270 - WAIP_WH_RATIO_2_THRES) ||
        (w == 4 * h && pAngle > 270 - WAIP_WH_RATIO_4_THRES) ||
        (w == 8 * h && pAngle > 270 - WAIP_WH_RATIO_8_THRES) ||
        (w == 16 * h && pAngle > 270 - WAIP_WH_RATIO_16_THRES))
        return pAngle - 180;
    return pAngle;
}

/* 7.13.2.8 */
static void single_dir(int pAngle, int w, int h, int mrlIndex, int plane, int pred[64][64])
{
    int enableIdif = plane == 0;
    if (enableIdif) {
        int minBase = -(1 + mrlIndex);
        int maxBase = w + h - 1 + (mrlIndex << 1);
        if (pAngle > 90 && pAngle < 180) {
            LeftCol[h] = LeftCol[h - 1];
            AboveRow[w] = AboveRow[w - 1];
            LeftCol[h + 1] = LeftCol[h - 1];
            AboveRow[w + 1] = AboveRow[w - 1];
        } else {
            LeftCol[maxBase + 1] = LeftCol[maxBase];
            AboveRow[maxBase + 1] = AboveRow[maxBase];
            LeftCol[maxBase + 2] = LeftCol[maxBase];
            AboveRow[maxBase + 2] = AboveRow[maxBase];
        }
        LeftCol[minBase - 1] = LeftCol[minBase];
        AboveRow[minBase - 1] = AboveRow[minBase];
    }
#define FILT(arr)                                                                                  \
    do {                                                                                           \
        if (enableIdif) {                                                                          \
            ll s = 0;                                                                              \
            for (int t = 0; t < 4; t++) s += Dr_Interp_Filter[shift][t] * (ll)arr[base + t - 1];   \
            pred[i][j] = (int)Clip1(Round2(s, 7));                                                 \
        } else {                                                                                   \
            pred[i][j] = (int)Round2(arr[base] * (32 - shift) + arr[base + 1] * shift, 5);         \
        }                                                                                          \
    } while (0)
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            if (pAngle < 90) {
                int dx = Dr_Intra_Derivative[pAngle];
                int idx = (i + 1 + mrlIndex) * dx;
                int base = (idx >> 6) + j;
                int shift = (idx >> 1) & 0x1F;
                int maxBaseX = w + h - 1 + (mrlIndex << 1);
                if (base < maxBaseX + enableIdif) FILT(AboveRow);
                else pred[i][j] = AboveRow[maxBaseX];
            } else if (pAngle > 90 && pAngle < 180) {
                int dx = Dr_Intra_Derivative[180 - pAngle];
                int dy = Dr_Intra_Derivative[pAngle - 90];
                int idx = (j << 6) - (i + 1 + mrlIndex) * dx;
                int base = idx >> 6;
                if (base >= -(1 + mrlIndex)) {
                    int shift = (idx >> 1) & 0x1F;
                    FILT(AboveRow);
                } else {
                    idx = (i << 6) - (j + 1 + mrlIndex) * dy;
                    base = idx >> 6;
                    int shift = (idx >> 1) & 0x1F;
                    FILT(LeftCol);
                }
            } else if (pAngle > 180) {
                int dy = Dr_Intra_Derivative[270 - pAngle];
                int idx = (j + 1 + mrlIndex) * dy;
                int base = (idx >> 6) + i;
                int shift = (idx >> 1) & 0x1F;
                int maxBaseY = w + h - 1 + (mrlIndex << 1);
                if (base < maxBaseY + enableIdif) FILT(LeftCol);
                else pred[i][j] = LeftCol[maxBaseY];
            } else if (pAngle == 90) {
                pred[i][j] = AboveRow[j];
            } else {
                pred[i][j] = LeftCol[i];
            }
        }
#undef FILT
}

/* 7.13.2.9 */
static void ibp_weights(int pAngle, int weights[16][16])
{
    pAngle = (int)Max(39, pAngle);
    int dy = Dr_Intra_Derivative[90 - pAngle];
    for (int r = 0; r < IBP_WEIGHT_SIZE; r++) {
        int y = dy;
        for (int c = 0; c < IBP_WEIGHT_SIZE; c++) {
            int dist = ((r + 1) << 6) + y;
            int shift, div;
            ref_resolve_divisor(dist, &shift, &div);
            shift -= DIV_LUT_BITS;
            weights[r][c] = (int)Round2((ll)y * div, shift);
            y += dy;
        }
    }
}

/* 7.13.2.7 */
static void directional(int plane, int x, int y, int haveLeft, int haveAbove, int mode, int w, int h,
                        int maxX, int maxY, int pred[64][64])
{
    int angleDelta = plane == 0 ? AngleDeltaY : AngleDeltaUV;
    int pAngle = Mode_To_Angle[mode] + angleDelta * ANGLE_STEP + Mrl_Index_To_Delta[MrlIndex];
    if (is_inter == 0) pAngle = wide_angle_mapping(w, h, pAngle);
    int not4x4 = w != 4 || h != 4;
    int applyIbp = enable_ibp && not4x4;
    if (enable_intra_edge_filter == 1 && MrlIndex == 0) {
        int filterTypeAbove = 0, filterTypeLeft = 0;
        int angleAbove = pAngle - 90, angleLeft = pAngle - 180;
        int needRight = pAngle < 90, needBottom = pAngle > 180;
        if (pAngle != 90 && pAngle != 180) {
            filterTypeAbove = get_filter_type_above(plane);
            filterTypeLeft = get_filter_type_left(plane);
            if (applyIbp) {
                needRight |= pAngle > 180;
                needBottom |= pAngle < 90;
                if (angleAbove > 90) angleAbove -= 180;
                if (angleLeft < -90) angleLeft += 180;
            } else {
                int filterType = filterTypeAbove | filterTypeLeft;
                filterTypeAbove = filterType;
                filterTypeLeft = filterType;
            }
            if ((applyIbp || (pAngle > 90 && pAngle < 180)) && (w + h) >= 24) {
                LeftCol[-1] = filter_corner();
                AboveRow[-1] = LeftCol[-1];
            }
            if (haveAbove == 1) {
                int strength = intra_edge_filter_strength_selection(w, h, filterTypeAbove, angleAbove);
                int numPx = (int)Min(w, (maxX - x + 1)) + (needRight ? h : 0) + 1;
                intra_edge_filter(numPx, strength, 0);
            }
            if (haveLeft == 1) {
                int strength = intra_edge_filter_strength_selection(w, h, filterTypeLeft, angleLeft);
                int numPx = (int)Min(h, (maxY - y + 1)) + (needBottom ? w : 0) + 1;
                intra_edge_filter(numPx, strength, 1);
            }
        }
    }
    single_dir(pAngle, w, h, MrlIndex, plane, pred);
    if (MrlIndex > 0 && mrl_sec_index == 1 && not4x4 == 1) {
        memcpy(LBuf, LSBuf, sizeof LBuf);
        memcpy(ABuf, ASBuf, sizeof ABuf);
        single_dir(pAngle, w, h, 0, plane, predB);
        for (int r = 0; r < h; r++)
            for (int c = 0; c < w; c++) pred[r][c] = (pred[r][c] + predB[r][c] + 1) >> 1;
        return;
    }
    int useIBP = applyIbp && (angleDelta % 2 == 0) && plane == 0 && (pAngle < 90 || pAngle > 180) &&
                 MrlIndex == 0;
    if (!useIBP) return;
    int weights[16][16], secondAngle;
    if (pAngle < 90) {
        ibp_weights(pAngle, weights);
        secondAngle = pAngle + 180;
    } else {
        ibp_weights(270 - pAngle, weights);
        secondAngle = pAngle - 180;
    }
    single_dir(secondAngle, w, h, MrlIndex, plane, predB);
    int cShift = w >> (IBP_WEIGHT_SIZE_LOG2 + 1);
    int rShift = h >> (IBP_WEIGHT_SIZE_LOG2 + 1);
    for (int r = 0; r < h; r++)
        for (int c = 0; c < w; c++) {
            int s = pAngle < 90 ? weights[r >> rShift][c >> cShift] : weights[c >> cShift][r >> rShift];
            pred[r][c] = (int)Round2((ll)pred[r][c] * s + (ll)predB[r][c] * (IBP_WEIGHT_MAX - s),
                                     IBP_WEIGHT_SHIFT);
        }
}

/* 7.13.2.10 */
static void dc_pred(int haveLeft, int haveAbove, int log2W, int log2H, int pred[64][64])
{
    int w = 1 << log2W, h = 1 << log2H, v;
    ll sum = 0;
    if (haveLeft && haveAbove) {
        for (int k = 0; k < h; k++) sum += LeftCol[k];
        for (int k = 0; k < w; k++) sum += AboveRow[k];
        v = (int)Clip1(approx_divide(sum, w + h));
    } else if (haveLeft) {
        for (int k = 0; k < h; k++) sum += LeftCol[k];
        v = (int)Round2(sum, log2H);
    } else if (haveAbove) {
        for (int k = 0; k < w; k++) sum += AboveRow[k];
        v = (int)Round2(sum, log2W);
    } else {
        v = 1 << (BitDepth - 1);
    }
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) pred[i][j] = v;
}

/* 7.13.2.11 */
static void dc_pred_sub(int haveLeft, int haveAbove, int log2W, int log2H, int pred[64][64])
{
    int w = 1 << log2W, h = 1 << log2H, avg;
    ll sum = 0;
    int count = 0;
    if (haveLeft) {
        int stepH = h > 32 ? 2 : 1;
        for (int k = 0; k < h; k += stepH) { sum += LeftCol[k]; count++; }
    }
    if (haveAbove) {
        int stepW = w > 32 ? 2 : 1;
        for (int k = 0; k < w; k += stepW) { sum += AboveRow[k]; count++; }
    }
    if (count == 0) avg = 1 << (BitDepth - 1);
    else avg = (int)Clip1(approx_divide(sum, count));
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) pred[i][j] = avg;
}

/* 7.13.2.12 */
static void ibp_dc(int haveLeft, int haveAbove, int log2W, int log2H, int w, int h, int pred[64][64])
{
    if (haveAbove)
        for (int r = 0; r < (h >> 2); r++)
            for (int c = (w < h && haveLeft) ? w >> 2 : 0; c < w; c++) {
                int s = Ibp_Weights[log2H - 2][r];
                pred[r][c] = (int)Round2(AboveRow[c] * (IBP_WEIGHT_MAX - s) + pred[r][c] * s, IBP_WEIGHT_SHIFT);
            }
    if (haveLeft)
        for (int r = (w >= h && haveAbove) ? h >> 2 : 0; r < h; r++)
            for (int c = 0; c < (w >> 2); c++) {
                int s = Ibp_Weights[log2W - 2][c];
                pred[r][c] = (int)Round2(LeftCol[r] * (IBP_WEIGHT_MAX - s) + pred[r][c] * s, IBP_WEIGHT_SHIFT);
            }
}

/* 7.13.2.13 */
static void smooth_pred(int mode, int log2W, int log2H, int w, int h, int pred[64][64])
{
    int bl = LeftCol[h], tr = AboveRow[w];
    int scale = (int)Round2(log2W + log2H - 4, 2);
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int sTop = BLEND_WEIGHT_MAX >> Min(6, (i << 1) >> scale);
            int sLeft = BLEND_WEIGHT_MAX >> Min(6, (j << 1) >> scale);
            int top = AboveRow[j], left = LeftCol[i];
            ll predH = tr + Round2((ll)(left - tr) * (w - 1 - j), log2W);
            ll predV = bl + Round2((ll)(top - bl) * (h - 1 - i), log2H);
            ll predH2 = predH + Round2((left - predH) * sLeft, 6);
            ll predV2 = predV + Round2((top - predV) * sTop, 6);
            if (mode == SMOOTH_H_PRED) pred[i][j] = (int)predH2;
            else if (mode == SMOOTH_V_PRED) pred[i][j] = (int)predV2;
            else pred[i][j] = (int)Round2(predV2 + predH2, 1);
        }
}

/* 7.13.2.1 */
void ref_predict_intra(int plane, int x, int y, int haveLeft, int haveAbove, int num4AboveRight,
                       int num4BelowLeft, int mode, int log2W, int log2H)
{
    int w = 1 << log2W, h = 1 << log2H;
    int maxX = MiCols * MI_SIZE - 1, maxY = MiRows * MI_SIZE - 1;
    if (plane > 0 && w > 32) num4AboveRight = 0;
    if (plane > 0 && h > 32) num4BelowLeft = 0;
    int pxTopRight = 4 * num4AboveRight, pxBotLeft = 4 * num4BelowLeft;
    if (plane > 0) {
        maxX = ((MiCols * MI_SIZE) >> SubsamplingX) - 1;
        maxY = ((MiRows * MI_SIZE) >> SubsamplingY) - 1;
    }
    if (is_inter == 0 && plane > 0 && UVMode == UV_CFL_PRED && cfl_index == CFL_MULTI) {
        CflAbove = haveAbove ? 2 : 0;
        CflLeft = haveLeft ? 2 : 0;
        int subX = SubsamplingX, subY = SubsamplingY;
        int lumaW = w << subX, lumaH = h << subY;
        if (lumaW <= 4 || !haveAbove) pxTopRight = 0;
        if (lumaH <= 4 || !haveLeft) pxBotLeft = 0;
        int rightLumaX = (int)Min(MiColEnd * MI_SIZE, (x + w + pxTopRight) << subX);
        int bottomLumaY = (int)Min(MiRowEnd * MI_SIZE, (y + h + pxBotLeft) << subY);
        int sbRow = MiRow >> Mi_Height_Log2[SbSize];
        int sbChromaY = (sbRow * Block_Height(SbSize)) >> subY;
        CflRefWidth = (int)Min((CflLeft << subX) + (rightLumaX - (x << subX)), 128);
        CflRefHeight = (int)Min((CflAbove << subY) + (bottomLumaY - (y << subY)), 128);
        for (int i = 0; i < h + CflAbove; i++)
            for (int j = 0; j < w + CflLeft; j++) CflRef[0][i][j] = 0;
        for (int i = 0; i < Round2(CflRefHeight, subY); i++)
            for (int j = 0; j < Round2(CflRefWidth, subX); j++) {
                int chromaX = x + j - CflLeft, chromaY = y + i - CflAbove;
                if (i < CflAbove || j < CflLeft)
                    CflRef[1][i][j] = CUR(plane, Max(chromaY, sbChromaY - 1), chromaX);
                if (cfl_ref_luma_avail(i, j, w, h))
                    CflRef[0][i][j] = get_cfl_luma_sample(chromaX, chromaY, j == 0, i == 0);
            }
    }
    MrlIndex = plane == 0 ? mrl_index : 0;
    int sbHeight = Block_Height(SbSize);
    int sbBoundary = (y & (sbHeight - 1)) == 0;
    int aboveMrlIndex = sbBoundary ? 0 : MrlIndex;
    int useDip = plane == 0 && use_dip;
    int numAboveNeeded, numLeftNeeded;
    if (useDip) {
        numAboveNeeded = w + (w >> 2);
        numLeftNeeded = h + (h >> 2);
    } else {
        numAboveNeeded = w + h + (MrlIndex << 1);
        numLeftNeeded = w + h + (MrlIndex << 1);
    }
    for (int i = 0; i < numLeftNeeded; i++) {
        if (haveLeft == 0 && haveAbove == 1) {
            LeftCol[i] = CUR(plane, y - 1 - aboveMrlIndex, x);
            LeftSecCol[i] = CUR(plane, y - 1, x);
        } else if (haveLeft == 0) {
            LeftCol[i] = (1 << (BitDepth - 1)) + 1;
            LeftSecCol[i] = (1 << (BitDepth - 1)) + 1;
        } else {
            int leftLimit = (int)Min(maxY, y + h + 4 * num4BelowLeft - 1);
            LeftCol[i] = CUR(plane, Min(leftLimit, y + i), x - 1 - MrlIndex);
            LeftSecCol[i] = CUR(plane, Min(leftLimit, y + i), x - 1);
        }
    }
    for (int i = 0; i < numAboveNeeded; i++) {
        if (haveAbove == 0 && haveLeft == 1) {
            AboveRow[i] = CUR(plane, y, x - 1 - MrlIndex);
            AboveSecRow[i] = CUR(plane, y, x - 1);
        } else if (haveAbove == 0) {
            AboveRow[i] = (1 << (BitDepth - 1)) - 1;
            AboveSecRow[i] = (1 << (BitDepth - 1)) - 1;
        } else {
            int aboveLimit = (int)Min(maxX, x + w + 4 * num4AboveRight - 1);
            AboveRow[i] = CUR(plane, y - 1 - aboveMrlIndex, Min(aboveLimit, x + i));
            AboveSecRow[i] = CUR(plane, y - 1, Min(aboveLimit, x + i));
        }
    }
    for (int i = 1; i <= 1 + MrlIndex; i++) {
        if (haveAbove == 1 && haveLeft == 1) {
            AboveRow[-i] = CUR(plane, y - 1 - aboveMrlIndex, x - i);
            LeftCol[-i] = CUR(plane, y - Min(i, 1 + aboveMrlIndex), x - 1 - MrlIndex);
            AboveSecRow[-i] = CUR(plane, y - 1, x - i);
            LeftSecCol[-i] = CUR(plane, y - 1, x - 1);
        } else if (haveAbove == 1) {
            AboveRow[-i] = CUR(plane, y - 1 - aboveMrlIndex, x);
            LeftCol[-i] = AboveRow[-i];
            AboveSecRow[-i] = CUR(plane, y - 1, x);
            LeftSecCol[-i] = AboveSecRow[-i];
        } else if (haveLeft == 1) {
            AboveRow[-i] = CUR(plane, y, x - 1 - MrlIndex);
            LeftCol[-i] = AboveRow[-i];
            AboveSecRow[-i] = CUR(plane, y, x - 1);
            LeftSecCol[-i] = AboveSecRow[-i];
        } else {
            AboveRow[-i] = 1 << (BitDepth - 1);
            LeftCol[-i] = 1 << (BitDepth - 1);
            AboveSecRow[-i] = 1 << (BitDepth - 1);
            LeftSecCol[-i] = 1 << (BitDepth - 1);
        }
    }
    int largeChroma = plane == 0 ? 0 : (w > 32 || h > 32);
    int (*pred)[64] = predA;
    if (useDip) dip_pred(w, h, pred);
    else if (mode >= V_PRED && mode <= D67_PRED)
        directional(plane, x, y, haveLeft, haveAbove, mode, w, h, maxX, maxY, pred);
    else if (mode == SMOOTH_PRED || mode == SMOOTH_V_PRED || mode == SMOOTH_H_PRED)
        smooth_pred(mode, log2W, log2H, w, h, pred);
    else if (largeChroma && mode == DC_PRED && is_inter == 0 && UVMode == UV_CFL_PRED)
        dc_pred_sub(haveLeft, haveAbove, log2W, log2H, pred);
    else if (mode == DC_PRED) dc_pred(haveLeft, haveAbove, log2W, log2H, pred);
    else basic_pred(w, h, pred);
    if (enable_ibp && !useDip && mode == DC_PRED && (w != 4 || h != 4) && (plane == 0 || UVMode != UV_CFL_PRED))
        ibp_dc(haveLeft, haveAbove, log2W, log2H, w, h, pred);
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) CUR(plane, y + i, x + j) = (uint16_t)pred[i][j];
}

/* 7.13.4 */
void ref_predict_palette(int startX, int startY, int x, int y, int txSz)
{
    int w = Tx_Width[txSz], h = Tx_Height[txSz];
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++)
            CUR(0, startY + i, startX + j) = (uint16_t)palette_colors_y[ColorMapY[y * 4 + i][x * 4 + j]];
}

/* resolve_division (7.13.3.25) */
static ll resolve_division(ll N, ll D, int shift)
{
    int signN = N < 0;
    N = Abs(N);
    int shiftN = FloorLog2(N), shiftD = FloorLog2(D);
    ll eD = D - (1LL << shiftD), fD, fN, ret;
    if (shiftD > DIV_LUT_BITS) fD = Round2(eD, shiftD - DIV_LUT_BITS);
    else fD = eD << (DIV_LUT_BITS - shiftD);
    if (shiftN > DIV_LUT_BITS) fN = Round2(N, shiftN - DIV_LUT_BITS);
    else fN = N << (DIV_LUT_BITS - shiftN);
    int shiftAdd = shiftD - shiftN - shift;
    if (shiftAdd <= 1) {
        int shift0 = DIV_LUT_PREC_BITS + DIV_LUT_BITS + shiftAdd;
        if (shift0 >= 0) ret = (Div_Lut[fD] * fN) >> shift0;
        else ret = (2LL << shift) - 1;
    } else {
        ret = 0;
    }
    ret = Min((2LL << shift) - 1, ret);
    if (signN) ret = -ret;
    return ret;
}

/* mul_fixed32_adapt (7.13.6) */
static ll mul_fixed32_adapt(ll a, ll b, int shift)
{
    int bitsA = GetMsb(Abs(a)) + 1, bitsB = GetMsb(Abs(b)) + 1;
    int need = (int)Max(0, bitsA + bitsB - 29);
    int s1 = need >> 1, s2 = need - s1;
    int adj = shift - (s1 + s2);
    ll prod = (a >> s1) * (b >> s2);
    if (adj <= 0) return prod;
    if (adj > 29) return 0;
    return Round2Signed(prod, adj);
}

/* get_division_scale_shift (7.13.8) */
static void get_division_scale_shift(ll denom, ll *scale, int *shift)
{
    *shift = FloorLog2(denom);
    ll normDiff = Clip3(1, 32767, Round2(denom << DIV_PREC_BITS, *shift)) & ((1 << DIV_PREC_BITS) - 1);
    int index = (int)(normDiff >> (DIV_PREC_BITS - DIV_SLOT_BITS));
    ll normDiff2 = normDiff - Division_Pow2_O[index];
    ll s = ((Division_Pow2_W[index] * ((normDiff2 * normDiff2) >> DIV_PREC_BITS)) >> DIV_PREC_BITS_POW2) -
           (normDiff2 >> 1) + Division_Pow2_B[index];
    *scale = s << (MHCCP_BITS - DIV_PREC_BITS);
}

/* 7.13.8 */
static void gaussian_elimination(ll ata[3][3], ll b[3], ll params[3])
{
    ll c[3][4];
    for (int i = 0; i < 3; i++) {
        for (int j = 0; j < 3; j++) c[i][j] = j >= i ? ata[i][j] : ata[j][i];
        c[i][i] += 2 << (BitDepth - 8);
        c[i][3] = b[i];
    }
    for (int i = 0; i < 3; i++) {
        ll diag = Max(1, Abs(c[i][i])), scale;
        int shift;
        get_division_scale_shift(diag, &scale, &shift);
        for (int j = i + 1; j < 4; j++) c[i][j] = mul_fixed32_adapt(c[i][j], scale, shift);
        for (int j = i + 1; j < 3; j++) {
            ll scaleFactor = c[j][i];
            for (int k = i + 1; k < 4; k++) c[j][k] -= mul_fixed32_adapt(scaleFactor, c[i][k], MHCCP_BITS);
        }
    }
    params[0] = params[1] = 0;
    params[2] = c[2][3];
    for (int i = 2; i >= 0; i--) {
        params[i] = c[i][3];
        for (int j = i + 1; j < 3; j++) params[i] -= mul_fixed32_adapt(c[i][j], params[j], MHCCP_BITS);
    }
}

/* 7.13.7 */
static void derive_multi_param(ll newParams[3])
{
    ll b[3] = {0, 0, 0}, ata[3][3] = {{0}}, v[3];
    v[2] = 1 << (BitDepth - 1);
    int count = 0;
    for (int i = 1; i < (CflRefHeight >> SubsamplingY) - 1; i++)
        for (int j = 1; j < (CflRefWidth >> SubsamplingX) - 1; j++)
            if (i < CflAbove || j < CflLeft) {
                if (cfl_mh_dir == 0) v[0] = CflRef[0][i][j];
                else if (cfl_mh_dir == 1) v[0] = CflRef[0][i - 1][j];
                else v[0] = CflRef[0][i][j - 1];
                v[1] = Round2((ll)CflRef[0][i][j] * CflRef[0][i][j], BitDepth);
                ll target = CflRef[1][i][j];
                for (int i0 = 0; i0 < 3; i0++) {
                    for (int i1 = i0; i1 < 3; i1++) ata[i0][i1] += v[i0] * v[i1];
                    b[i0] += v[i0] * target;
                }
                count++;
            }
    newParams[0] = newParams[1] = 0;
    newParams[2] = 1 << MHCCP_BITS;
    if (count == 0) return;
    int matrixShift = MHCCP_BITS + 6 - 2 * BitDepth - CeilLog2(count);
    int leftShift = matrixShift > 0 ? matrixShift : 0, rightShift = matrixShift > 0 ? 0 : -matrixShift;
    for (int i0 = 0; i0 < 3; i0++) {
        for (int i1 = i0; i1 < 3; i1++) ata[i0][i1] = (ata[i0][i1] << leftShift) >> rightShift;
        b[i0] = (b[i0] << leftShift) >> rightShift;
    }
    gaussian_elimination(ata, b, newParams);
}

/* 7.13.6 */
static void mhccp(int plane, int startX, int startY, int txSz)
{
    int w = Tx_Width[txSz], h = Tx_Height[txSz];
    ll multiParams[3], vec[3];
    derive_multi_param(multiParams);
    vec[2] = 1 << (BitDepth - 1);
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            ll a = CflRef[0][CflAbove + i][CflLeft + j];
            if (cfl_mh_dir == 0) vec[0] = a;
            else if (cfl_mh_dir == 1) vec[0] = CflRef[0][Max(0, CflAbove + i - 1)][CflLeft + j];
            else vec[0] = CflRef[0][CflAbove + i][Max(0, CflLeft + j - 1)];
            vec[1] = Round2(a * a, BitDepth);
            ll t = 0;
            for (int k = 0; k < 3; k++) t += mul_fixed32_adapt(multiParams[k], vec[k], MHCCP_BITS);
            CUR(plane, startY + i, startX + j) = (uint16_t)Clip1(t);
        }
}

/* 7.13.5 */
void ref_predict_chroma_from_luma(int plane, int startX, int startY, int txSz)
{
    if (cfl_index == CFL_MULTI) {
        mhccp(plane, startX, startY, txSz);
        return;
    }
    int w = Tx_Width[txSz], h = Tx_Height[txSz];
    int subX = SubsamplingX, subY = SubsamplingY;
    int stepW = w > 32 ? 2 : 1, stepH = h > 32 ? 2 : 1;
    int x = startX << subX, y = startY << subY;
    int filterIdx = cfl_ds_filter_index;
    if (filterIdx == 3) filterIdx = 0;
    ll lumaSum = 0;
    int lumaCount = 0;
    int lumaAbove[64], lumaLeft[64];
    for (int i = 0; i < w; i++) lumaAbove[i] = 0;
    for (int j = 0; j < h; j++) lumaLeft[j] = 0;
    if (AvailUChroma) {
        ll prevSample = 1 << (BitDepth - 1);
        int log2SbH = Mi_Height_Log2[SbSize];
        int sbTop = (MiRow >> log2SbH) << (log2SbH + MI_SIZE_LOG2);
        for (int i = 0; i < w; i++) {
            ll t = 0;
            if (i >= (MiCols * MI_SIZE - x) >> subX) {
                t = prevSample;
            } else {
                for (int dy = -subY; dy <= subY; dy++)
                    for (int dx = -subX; dx <= subX; dx++) {
                        ll v = CUR(0, Max(sbTop - 1, y - 1 - subY + dy), x + Max(0, (i << subX) + dx));
                        if (subX && subY) t += Cfl_Filters_420[filterIdx][dy + subY][dx + subX] * v;
                        else if (subX) t += Cfl_Filters_422[filterIdx][dx + subX] * v;
                        else t += 8 * v;
                    }
            }
            if (i % stepW == 0) {
                lumaSum += t;
                lumaAbove[i] = (int)(t >> 3);
            }
            prevSample = t;
        }
        lumaCount += w / stepW;
    }
    if (AvailLChroma) {
        ll prevSample = 1 << (BitDepth - 1);
        for (int j = 0; j < h; j++) {
            ll t = 0;
            if (j >= (MiRows * MI_SIZE - y) >> subY) {
                t = prevSample;
            } else {
                for (int dy = -subY; dy <= subY; dy++)
                    for (int dx = -subX; dx <= subX; dx++) {
                        ll v = CUR(0, y + Max(0, (j << subY) + dy), x - 1 - subX + dx);
                        if (subX && subY) t += Cfl_Filters_420[filterIdx][dy + subY][dx + subX] * v;
                        else if (subX) t += Cfl_Filters_422[filterIdx][dx + subX] * v;
                        else t += 8 * v;
                    }
            }
            if (j % stepH == 0) {
                lumaSum += t;
                lumaLeft[j] = (int)(t >> 3);
            }
            prevSample = t;
        }
        lumaCount += h / stepH;
    }
    ll lumaAvg = 8LL << (BitDepth - 1);
    if (lumaCount > 0) lumaAvg = Min((8LL << BitDepth) - 1, approx_divide(lumaSum, lumaCount));
    ll implicitAlpha = 0;
    if (cfl_index == CFL_DERIVED_ALPHA) {
        int count = 0, numAbove, numLeft;
        ll sumX = 0, sumY = 0, sumXY = 0, sumXX = 0;
        int samples[64];
        if (AvailUChroma && AvailLChroma) {
            if (w > h * 2) { numLeft = 0; numAbove = NUM_REF_SAM_CFL; }
            else if (h > w * 2) { numAbove = 0; numLeft = NUM_REF_SAM_CFL; }
            else { numAbove = NUM_REF_SAM_CFL >> 1; numLeft = NUM_REF_SAM_CFL >> 1; }
        } else {
            numAbove = AvailUChroma ? NUM_REF_SAM_CFL : 0;
            numLeft = AvailLChroma ? NUM_REF_SAM_CFL : 0;
        }
        numAbove = (int)Min(numAbove, w);
        numLeft = (int)Min(numLeft, h);
        if (numAbove > 0) {
            int step = w / numAbove, prevSample = 1 << (BitDepth - 1);
            for (int i = 0; i < w; i++) {
                int sample = prevSample;
                if (startX + i < (MiCols * MI_SIZE >> subX)) sample = CUR(plane, startY - 1, startX + i);
                samples[i] = sample;
                prevSample = sample;
            }
            for (int i = step >> 1; i < w; i += step) {
                ll sample = samples[i];
                sumX += lumaAbove[i];
                sumY += sample;
                sumXY += lumaAbove[i] * sample;
                sumXX += (ll)lumaAbove[i] * lumaAbove[i];
                count++;
            }
        }
        if (numLeft > 0) {
            int step = h / numLeft, prevSample = 1 << (BitDepth - 1);
            for (int j = 0; j < h; j++) {
                int sample = prevSample;
                if (j + startY < (MiRows * MI_SIZE >> subY)) sample = CUR(plane, startY + j, startX - 1);
                samples[j] = sample;
                prevSample = sample;
            }
            for (int j = step >> 1; j < h; j += step) {
                ll sample = samples[j];
                sumX += lumaLeft[j];
                sumY += sample;
                sumXY += lumaLeft[j] * sample;
                sumXX += (ll)lumaLeft[j] * lumaLeft[j];
                count++;
            }
        }
        if (count > 0) {
            ll der = sumXX - (sumX * sumX) / count;
            ll nor = sumXY - (sumX * sumY) / count;
            if (der != 0 && nor != 0) implicitAlpha = resolve_division(nor, der, 8);
        }
    }
    ll alpha;
    if (cfl_index == CFL_DERIVED_ALPHA) alpha = implicitAlpha;
    else if (plane == 1) alpha = CflAlphaU * 32;
    else alpha = CflAlphaV * 32;
    for (int i = 0; i < h; i++) {
        int lumaY = (startY + i) << subY;
        int clampY = i == 0 || lumaY % 64 == 0;
        for (int j = 0; j < w; j++) {
            int lumaX = (startX + j) << subX;
            int clampX = j == 0 || lumaX % 64 == 0;
            ll t = 0;
            for (int dy = -subY; dy <= subY; dy++)
                for (int dx = -subX; dx <= subX; dx++) {
                    ll v = CUR(0, lumaY + (clampY ? Max(dy, 0) : dy), lumaX + (clampX ? Max(dx, 0) : dx));
                    if (subX && subY) t += Cfl_Filters_420[filterIdx][dy + subY][dx + subX] * v;
                    else if (subX) t += Cfl_Filters_422[filterIdx][dx + subX] * v;
                    else t = 8 * v;
                }
            ll dc = CUR(plane, startY + i, startX + j);
            ll scaledLuma = Round2Signed(alpha * (t - lumaAvg), 11);
            CUR(plane, startY + i, startX + j) = (uint16_t)Clip1(dc + scaledLuma);
        }
    }
}

/* ===================================================== 7.13.3 inter */
static int Preds[2][264][264];
static int OpflMvs[64][64][2][2];
static int RefFirstX[2], RefFirstY[2], RefLastX[2], RefLastY[2], RefStartX[2], RefStartY[2];
static int PuWidth, PuHeight, BlockInterp, InterRound0, InterRound1, InterPostRound;
static int predPlane; /* plane of the current predict_subblock (get_mask) */

static int is_inter_ref_frame(int ref) { return ref != INTRA_FRAME && ref != NONE; }

/* 7.13.3.16 */
static void rounding_variables(int isCompound)
{
    InterRound0 = 3;
    InterRound1 = isCompound ? 7 : 11;
    InterPostRound = 2 * FILTER_BITS - (InterRound0 + InterRound1);
}

static int refW(int refIdx) { return refIdx < 0 ? FrameWidth : RefFrameWidth[refIdx]; }
static int refH(int refIdx) { return refIdx < 0 ? FrameHeight : RefFrameHeight[refIdx]; }

/* 7.13.3.17 */
static void motion_vector_scaling(int plane, int refIdx, int x, int y, const int mv[2], int prescaled,
                                  ll *startX, ll *startY, ll *stepX, ll *stepY)
{
    ll xScale = (((ll)refW(refIdx) << REF_SCALE_SHIFT) + (FrameWidth / 2)) / FrameWidth;
    ll yScale = (((ll)refH(refIdx) << REF_SCALE_SHIFT) + (FrameHeight / 2)) / FrameHeight;
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    int halfSample = 1 << (SUBPEL_BITS - 1);
    ll origX, origY;
    if (prescaled) {
        origX = ((ll)x << SUBPEL_BITS) + Round2Signed(mv[1], subX) + halfSample;
        origY = ((ll)y << SUBPEL_BITS) + Round2Signed(mv[0], subY) + halfSample;
    } else {
        origX = ((ll)x << SUBPEL_BITS) + ((2 * (ll)mv[1]) >> subX) + halfSample;
        origY = ((ll)y << SUBPEL_BITS) + ((2 * (ll)mv[0]) >> subY) + halfSample;
    }
    ll baseX = origX * xScale - ((ll)halfSample << REF_SCALE_SHIFT);
    ll baseY = origY * yScale - ((ll)halfSample << REF_SCALE_SHIFT);
    int off = (1 << (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2;
    *startX = Round2Signed(baseX, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS) + off;
    *startY = Round2Signed(baseY, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS) + off;
    *stepX = Round2Signed(xScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS);
    *stepY = Round2Signed(yScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS);
}

/* 7.13.3.18 */
static void block_inter_prediction(int plane, int refList, int refIdx, ll x, ll y, ll xStep, ll yStep,
                                   int w, int h, int useRefArea, int interp)
{
    RFrame *ref = refIdx == -1 ? CurrFrame : FrameStore[refIdx];
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    int firstX, firstY, lastX, lastY;
    if (useRefArea) {
        firstX = RefFirstX[refList];
        firstY = RefFirstY[refList];
        lastX = RefLastX[refList];
        lastY = RefLastY[refList];
    } else if (use_intrabc) {
        lastX = (MiCols * MI_SIZE >> subX) - 1;
        lastY = (MiRows * MI_SIZE >> subY) - 1;
        firstX = firstY = 0;
    } else {
        lastX = ((RefMiCols[refIdx] * MI_SIZE) >> subX) - 1;
        lastY = ((RefMiRows[refIdx] * MI_SIZE) >> subY) - 1;
        firstX = firstY = 0;
    }
    int intermediateHeight = (int)((((h - 1) * yStep + (1 << SCALE_SUBPEL_BITS) - 1) >> SCALE_SUBPEL_BITS) + 8);
    static int intermediate[600][264];
    int interpFilter = interp;
    if (w <= 4) {
        if (interpFilter == EIGHTTAP || interpFilter == EIGHTTAP_SHARP) interpFilter = 4;
        else if (interpFilter == EIGHTTAP_SMOOTH) interpFilter = 5;
    }
    for (int r = 0; r < intermediateHeight; r++)
        for (int c = 0; c < w; c++) {
            ll s = 0, p = x + xStep * c;
            for (int t = 0; t < 8; t++)
                s += (ll)Subpel_Filters[interpFilter][(p >> 6) & SUBPEL_MASK][t] *
                     PIX(ref, plane, Clip3(firstY, lastY, (y >> 10) + r - 3), Clip3(firstX, lastX, (p >> 10) + t - 3));
            intermediate[r][c] = (int)Round2(s, InterRound0);
        }
    interpFilter = interp;
    if (h <= 4) {
        if (interpFilter == EIGHTTAP || interpFilter == EIGHTTAP_SHARP) interpFilter = 4;
        else if (interpFilter == EIGHTTAP_SMOOTH) interpFilter = 5;
    }
    for (int r = 0; r < h; r++)
        for (int c = 0; c < w; c++) {
            ll s = 0, p = (y & 1023) + yStep * r;
            for (int t = 0; t < 8; t++)
                s += (ll)Subpel_Filters[interpFilter][(p >> 6) & SUBPEL_MASK][t] * intermediate[(p >> 10) + t][c];
            Preds[refList][r][c] = (int)Round2(s, InterRound1);
        }
}

/* 7.13.3.21 */
int ref_setup_shear(const int *wp, int *alpha, int *beta, int *gamma, int *delta)
{
    ll maxValue = 32767 - (1 << (WARP_PARAM_REDUCE_BITS - 1));
    ll alpha0 = Clip3(-32768, maxValue, (ll)wp[2] - (1 << WARPEDMODEL_PREC_BITS));
    ll beta0 = Clip3(-32768, maxValue, wp[3]);
    int divShift, divFactor;
    ref_resolve_divisor(wp[2], &divShift, &divFactor);
    ll v = (ll)wp[4] << WARPEDMODEL_PREC_BITS;
    ll gamma0 = Clip3(-32768, maxValue, Round2Signed(v * divFactor, divShift));
    ll w = (ll)wp[3] * wp[4];
    ll delta0 = Clip3(-32768, maxValue,
                      wp[5] - Round2Signed(w * divFactor, divShift) - (1 << WARPEDMODEL_PREC_BITS));
    *alpha = (int)(Round2Signed(alpha0, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS);
    *beta = (int)(Round2Signed(beta0, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS);
    *gamma = (int)(Round2Signed(gamma0, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS);
    *delta = (int)(Round2Signed(delta0, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS);
    if (4 * Abs(*alpha) + 7 * Abs(*beta) >= (3 << WARPEDMODEL_PREC_BITS)) return 0;
    if (4 * Abs(*gamma) + 4 * Abs(*delta) >= (3 << WARPEDMODEL_PREC_BITS)) return 0;
    return 1;
}

/* 7.13.3.19 */
static void block_warp(int useWarp, const int *wp, int plane, int refList, int x, int y, int i8, int j8,
                       int skipPred)
{
    int refIdx = ref_frame_idx[RefFrame[refList]];
    RFrame *ref = FrameStore[refIdx];
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    int firstX = 0, firstY = 0;
    int lastX = ((RefMiCols[refIdx] * MI_SIZE) >> subX) - 1;
    int lastY = ((RefMiRows[refIdx] * MI_SIZE) >> subY) - 1;
    ll srcX = (x + j8 * 8 + 4) << subX, srcY = (y + i8 * 8 + 4) << subY;
    ll dstX = (ll)wp[2] * srcX + (ll)wp[3] * srcY + wp[0];
    ll dstY = (ll)wp[4] * srcX + (ll)wp[5] * srcY + wp[1];
    if (plane == 0 && useWarp == 1) {
        int mv[2];
        mv[0] = (int)Round2Signed(dstY - (srcY << WARPEDMODEL_PREC_BITS), WARPEDMODEL_PREC_BITS - 3);
        mv[1] = (int)Round2Signed(dstX - (srcX << WARPEDMODEL_PREC_BITS), WARPEDMODEL_PREC_BITS - 3);
        mv[0] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv[0]);
        mv[1] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv[1]);
        int row = y >> MI_SIZE_LOG2, col = x >> MI_SIZE_LOG2;
        for (int i = 0; i < 2; i++)
            for (int j = 0; j < 2; j++) {
                SubMvs[row + i8 * 2 + i][col + j8 * 2 + j][refList][0] = mv[0];
                SubMvs[row + i8 * 2 + i][col + j8 * 2 + j][refList][1] = mv[1];
            }
    }
    if (skipPred == 1) return;
    int alpha, beta, gamma, delta;
    ref_setup_shear(wp, &alpha, &beta, &gamma, &delta);
    ll x4 = dstX >> subX, y4 = dstY >> subY;
    ll ix4 = x4 >> WARPEDMODEL_PREC_BITS, sx4 = x4 & ((1 << WARPEDMODEL_PREC_BITS) - 1);
    ll iy4 = y4 >> WARPEDMODEL_PREC_BITS, sy4 = y4 & ((1 << WARPEDMODEL_PREC_BITS) - 1);
    int intermediate[15][8];
    for (int i1 = -7; i1 < 8; i1++)
        for (int i2 = -4; i2 < 4; i2++) {
            ll sx = sx4 + alpha * i2 + beta * i1;
            ll offs = Round2(sx, WARPEDDIFF_PREC_BITS) + 3 * WARPEDPIXEL_PREC_SHIFTS;
            ll s = 0;
            for (int i3 = 0; i3 < 8; i3++)
                s += (ll)Warped_Filters[offs][i3] *
                     PIX(ref, plane, Clip3(firstY, lastY, iy4 + i1), Clip3(firstX, lastX, ix4 + i2 - 3 + i3));
            intermediate[i1 + 7][i2 + 4] = (int)Round2(s, InterRound0);
        }
    for (int i1 = -4; i1 < 4; i1++)
        for (int i2 = -4; i2 < 4; i2++) {
            ll sy = sy4 + gamma * i2 + delta * i1;
            ll offs = Round2(sy, WARPEDDIFF_PREC_BITS) + 3 * WARPEDPIXEL_PREC_SHIFTS;
            ll s = 0;
            for (int i3 = 0; i3 < 8; i3++) s += (ll)Warped_Filters[offs][i3] * intermediate[i1 + i3 + 4][i2 + 4];
            Preds[refList][i8 * 8 + i1 + 4][j8 * 8 + i2 + 4] = (int)Round2(s, InterRound1);
        }
}

/* 7.13.3.20 */
static void ext_block_warp(const int *wp, int plane, int refList, int x, int y, int i4, int j4, int w, int h)
{
    int refIdx = ref_frame_idx[RefFrame[refList]];
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    ll lastX = ((RefMiCols[refIdx] * MI_SIZE) >> subX) - 1;
    ll lastY = ((RefMiRows[refIdx] * MI_SIZE) >> subY) - 1;
    int scaled = ref_is_scaled(RefFrame[refList], 0);
    int i8 = i4 >> 1, j8 = j4 >> 1;
    int bboxW = (int)Min(w, 8), bboxH = (int)Min(h, 8);
    int mv[2];
    ref_get_sub_block_warp_mv(wp, plane, x + j8 * 8, y + i8 * 8, bboxW, bboxH, 0, mv);
    mv[0] = ref_clamp_mv_row(mv[0]);
    mv[1] = ref_clamp_mv_col(mv[1]);
    ll startX, startY, stepX, stepY;
    motion_vector_scaling(plane, refIdx, x + j8 * 8, y + i8 * 8, mv, 0, &startX, &startY, &stepX, &stepY);
    ll firstX = Clip3(0, lastX, (startX >> 10) - 3);
    ll firstY = Clip3(0, lastY, (startY >> 10) - 3);
    lastX = Clip3(0, lastX, ((startX + stepX * (bboxW - 1)) >> 10) + 4);
    lastY = Clip3(0, lastY, ((startY + stepY * (bboxH - 1)) >> 10) + 4);
    ll srcX = (x + j4 * 4 + 2) << subX, srcY = (y + i4 * 4 + 2) << subY;
    ll dstX = (ll)wp[2] * srcX + (ll)wp[3] * srcY + wp[0];
    ll dstY = (ll)wp[4] * srcX + (ll)wp[5] * srcY + wp[1];
    ll x4 = dstX >> subX, y4 = dstY >> subY;
    RFrame *ref = FrameStore[refIdx];
    int intermediate[40][8];
    if (scaled) {
        ll xScale = (((ll)RefFrameWidth[refIdx] << REF_SCALE_SHIFT) + (FrameWidth / 2)) / FrameWidth;
        ll yScale = (((ll)RefFrameHeight[refIdx] << REF_SCALE_SHIFT) + (FrameHeight / 2)) / FrameHeight;
        x4 -= 2LL << WARPEDMODEL_PREC_BITS;
        y4 -= 2LL << WARPEDMODEL_PREC_BITS;
        x4 = Round2Signed(x4 * xScale, REF_SCALE_SHIFT);
        y4 = Round2Signed(y4 * yScale, REF_SCALE_SHIFT);
        stepX = Round2Signed(xScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS) << (WARPEDMODEL_PREC_BITS - SCALE_SUBPEL_BITS);
        stepY = Round2Signed(yScale, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS) << (WARPEDMODEL_PREC_BITS - SCALE_SUBPEL_BITS);
        ll iy4 = y4 >> WARPEDMODEL_PREC_BITS;
        int intermediateHeight = (int)(((y4 + stepY * 3) >> WARPEDMODEL_PREC_BITS) - iy4 + EXT_WARP_TAPS);
        for (int k = 0; k < intermediateHeight; k++)
            for (int l = 0; l < 4; l++) {
                ll ix4 = (x4 + stepX * l) >> WARPEDMODEL_PREC_BITS;
                ll sx4 = (x4 + stepX * l) & ((1 << WARPEDMODEL_PREC_BITS) - 1);
                ll offsX = Round2(sx4, EXT_WARP_ROUND_BITS);
                ll intX = ix4, intY = iy4 + k - 2, s = 0;
                for (int m = 0; m < EXT_WARP_TAPS; m++)
                    s += (ll)Ext_Warped_Filters[offsX][m] *
                         PIX(ref, plane, Clip3(firstY, lastY, intY), Clip3(firstX, lastX, intX - 2 + m));
                intermediate[k][l] = (int)Round2(s, InterRound0);
            }
        for (int l = 0; l < 4; l++)
            for (int k = 0; k < 4; k++) {
                ll iy4off = ((y4 + stepY * k) >> WARPEDMODEL_PREC_BITS) - iy4;
                ll sy4 = (y4 + stepY * k) & ((1 << WARPEDMODEL_PREC_BITS) - 1);
                ll offsY = Round2(sy4, EXT_WARP_ROUND_BITS), s = 0;
                for (int m = 0; m < EXT_WARP_TAPS; m++)
                    s += (ll)Ext_Warped_Filters[offsY][m] * intermediate[iy4off + m][l];
                Preds[refList][i4 * 4 + k][j4 * 4 + l] = (int)Round2(s, InterRound1);
            }
    } else {
        ll ix4 = x4 >> WARPEDMODEL_PREC_BITS, sx4 = x4 & ((1 << WARPEDMODEL_PREC_BITS) - 1);
        ll iy4 = y4 >> WARPEDMODEL_PREC_BITS, sy4 = y4 & ((1 << WARPEDMODEL_PREC_BITS) - 1);
        ll offsX = Round2(sx4, EXT_WARP_ROUND_BITS);
        for (int k = -4; k < 5; k++)
            for (int l = -2; l < 2; l++) {
                ll s = 0;
                for (int m = 0; m < EXT_WARP_TAPS; m++)
                    s += (ll)Ext_Warped_Filters[offsX][m] *
                         PIX(ref, plane, Clip3(firstY, lastY, iy4 + k), Clip3(firstX, lastX, ix4 + l - 2 + m));
                intermediate[k + 4][l + 2] = (int)Round2(s, InterRound0);
            }
        ll offsY = Round2(sy4, EXT_WARP_ROUND_BITS);
        for (int k = -2; k < 2; k++)
            for (int l = -2; l < 2; l++) {
                ll s = 0;
                for (int m = 0; m < EXT_WARP_TAPS; m++)
                    s += (ll)Ext_Warped_Filters[offsY][m] * intermediate[k + m + 2][l + 2];
                Preds[refList][i4 * 4 + k + 2][j4 * 4 + l + 2] = (int)Round2(s, InterRound1);
            }
    }
}

/* reduce_warp_model / get_warp_translation (7.13.3.23) */
void ref_reduce_warp_model(int *params)
{
    ll maxValue = (1 << (WARPEDMODEL_PREC_BITS - 1)) - (1 << WARP_PARAM_REDUCE_BITS), minValue = -maxValue;
    for (int i = 2; i < 6; i++) {
        ll offset = (i == 2 || i == 5) ? (1 << WARPEDMODEL_PREC_BITS) : 0;
        ll original = params[i] - offset;
        ll clamped = Clip3(minValue, maxValue, original);
        ll rounded = Round2Signed(clamped, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS;
        params[i] = (int)(rounded + offset);
    }
}

void ref_get_warp_translation(const int *params, int refList, int *cx, int *cy)
{
    ll w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
    ll midY = MiRow * 4 + h4 * 2 - 1, midX = MiCol * 4 + w4 * 2 - 1;
    ll mvx = BlockMvs[refList][1], mvy = BlockMvs[refList][0];
    ll vx = mvx * (1 << (WARPEDMODEL_PREC_BITS - 3)) -
            (midX * (params[2] - (1 << WARPEDMODEL_PREC_BITS)) + midY * params[3]);
    ll vy = mvy * (1 << (WARPEDMODEL_PREC_BITS - 3)) -
            (midX * params[4] + midY * (params[5] - (1 << WARPEDMODEL_PREC_BITS)));
    *cx = (int)Clip3(-WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 << WARP_PARAM_REDUCE_BITS), vx);
    *cy = (int)Clip3(-WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 << WARP_PARAM_REDUCE_BITS), vy);
}

static ll ls_product(ll a, ll b) { return ((a * b) >> 2) + (a + b); }

/* 7.13.3.23 */
static void warp_estimation(int ref)
{
    int cand[8][4];
    int numSamples = ref_find_warp_samples(ref, cand);
    ll A[2][2] = {{0}}, Bx[2] = {0}, By[2] = {0};
    ll w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
    ll midY = MiRow * 4 + h4 * 2 - 1, midX = MiCol * 4 + w4 * 2 - 1;
    ll suy = midY * 8, sux = midX * 8;
    ll duy = suy + BlockMvs[ref][0], dux = sux + BlockMvs[ref][1];
    for (int i = 0; i < numSamples; i++) {
        ll sy = cand[i][0] - suy, sx = cand[i][1] - sux;
        ll dy = cand[i][2] - duy, dx = cand[i][3] - dux;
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
    ll det = A[0][0] * A[1][1] - A[0][1] * A[0][1];
    if (det == 0) {
        for (int i = 2; i < 6; i++) LocalWarpParams[ref][i] = (i == 2 || i == 5) ? 1 << WARPEDMODEL_PREC_BITS : 0;
        ref_get_warp_translation(LocalWarpParams[ref], ref, &LocalWarpParams[ref][0], &LocalWarpParams[ref][1]);
        return;
    }
    int divShift, divFactorI;
    ref_resolve_divisor(det, &divShift, &divFactorI);
    ll divFactor = divFactorI;
    divShift -= WARPEDMODEL_PREC_BITS;
    if (divShift < 0) {
        divFactor = divFactor << (-divShift);
        divShift = 0;
    }
#define DIAG(v) ((int)Clip3(INT32MIN, INT32MAX, Round2Signed((v) * divFactor, divShift)))
    LocalWarpParams[ref][2] = DIAG(A[1][1] * Bx[0] - A[0][1] * Bx[1]);
    LocalWarpParams[ref][3] = DIAG(-A[0][1] * Bx[0] + A[0][0] * Bx[1]);
    LocalWarpParams[ref][4] = DIAG(A[1][1] * By[0] - A[0][1] * By[1]);
    LocalWarpParams[ref][5] = DIAG(-A[0][1] * By[0] + A[0][0] * By[1]);
#undef DIAG
    ref_reduce_warp_model(LocalWarpParams[ref]);
    ref_get_warp_translation(LocalWarpParams[ref], ref, &LocalWarpParams[ref][0], &LocalWarpParams[ref][1]);
}

/* 7.13.3.24 */
static int is_global_mv_cand(int candMode, int candSize, int candRef)
{
    int large = Min(Block_Width(candSize), Block_Height(candSize)) >= 8;
    return (candMode == GLOBALMV || candMode == GLOBAL_GLOBALMV) && GmType[candRef] > IDENTITY && large;
}
static int is_global_mv_block(int mvRow, int mvCol, int mvList)
{
    return is_global_mv_cand(YModes[mvRow][mvCol], MiSizes[PlaneStart][mvRow][mvCol], RefFrames[mvRow][mvCol][mvList]);
}

static void extend_warp_estimation(const int mv[2])
{
    int deltaRow = RefStackRowOffset[RefMvIdx], deltaCol = RefStackColOffset[RefMvIdx];
    if (deltaRow != -1 && deltaCol != -1) {
        deltaRow = ExtendDeltaRow;
        deltaCol = ExtendDeltaCol;
    }
    int mvRow = MiRow + deltaRow, mvCol = MiCol + deltaCol;
    int ref = RefFrame[0];
    int neighborRef = RefFrames[mvRow][mvCol][0] == ref ? 0 : 1;
    ll params[6];
    if (MotionModes[mvRow][mvCol] >= LOCALWARP) {
        for (int i = 0; i < 6; i++) params[i] = WarpParams[mvRow][mvCol][0][i];
    } else if (is_global_mv_block(mvRow, mvCol, neighborRef)) {
        for (int i = 0; i < 6; i++) params[i] = gm_params[RefFrames[mvRow][mvCol][neighborRef]][i];
    } else {
        static const int Default_Warp_Params[6] = {0, 0, 1 << 16, 0, 0, 1 << 16};
        for (int i = 0; i < 6; i++) params[i] = Default_Warp_Params[i];
        params[0] = (ll)Mvs[mvRow][mvCol][neighborRef][1] * (1 << (WARPEDMODEL_PREC_BITS - 3));
        params[1] = (ll)Mvs[mvRow][mvCol][neighborRef][0] * (1 << (WARPEDMODEL_PREC_BITS - 3));
    }
    ll w4 = Num_4x4_Blocks_Wide[MiSize], h4 = Num_4x4_Blocks_High[MiSize];
    ll midY = MiRow * 4 + h4 * 2 - 1, midX = MiCol * 4 + w4 * 2 - 1;
    ll mvx = mv[1], mvy = mv[0];
    ll projMidX = (midX << WARPEDMODEL_PREC_BITS) + mvx * (1 << (WARPEDMODEL_PREC_BITS - 3));
    ll projMidY = (midY << WARPEDMODEL_PREC_BITS) + mvy * (1 << (WARPEDMODEL_PREC_BITS - 3));
    int neighborIsAbove = deltaRow == -1 && deltaCol >= 0;
    ll e[6];
    e[0] = e[1] = 0;
    if (neighborIsAbove) {
        e[2] = params[2];
        e[4] = params[4];
        ll aboveX = midX, aboveY = MiRow * 4 - 1;
        ll projAboveX = params[2] * aboveX + params[3] * aboveY + params[0];
        ll projAboveY = params[4] * aboveX + params[5] * aboveY + params[1];
        e[3] = Round2(projMidX - projAboveX, Mi_Height_Log2[MiSize] + MI_SIZE_LOG2 - 1);
        e[5] = Round2(projMidY - projAboveY, Mi_Height_Log2[MiSize] + MI_SIZE_LOG2 - 1);
    } else {
        e[3] = params[3];
        e[5] = params[5];
        ll leftX = MiCol * 4 - 1, leftY = midY;
        ll projLeftX = params[2] * leftX + params[3] * leftY + params[0];
        ll projLeftY = params[4] * leftX + params[5] * leftY + params[1];
        e[2] = Round2(projMidX - projLeftX, Mi_Width_Log2[MiSize] + MI_SIZE_LOG2 - 1);
        e[4] = Round2(projMidY - projLeftY, Mi_Width_Log2[MiSize] + MI_SIZE_LOG2 - 1);
    }
    /* reduce_warp_model on the (unbounded) extended params */
    ll maxValue = (1 << (WARPEDMODEL_PREC_BITS - 1)) - (1 << WARP_PARAM_REDUCE_BITS), minValue = -maxValue;
    LocalWarpParams[0][0] = (int)e[0];
    LocalWarpParams[0][1] = (int)e[1];
    for (int i = 2; i < 6; i++) {
        ll offset = (i == 2 || i == 5) ? (1 << WARPEDMODEL_PREC_BITS) : 0;
        ll clamped = Clip3(minValue, maxValue, e[i] - offset);
        LocalWarpParams[0][i] = (int)((Round2Signed(clamped, WARP_PARAM_REDUCE_BITS) << WARP_PARAM_REDUCE_BITS) + offset);
    }
    ref_get_warp_translation(LocalWarpParams[0], 0, &LocalWarpParams[0][0], &LocalWarpParams[0][1]);
}

/* 7.13.3.15 */
static int find_tx_size(int w, int h)
{
    for (int t = 0; t < 25; t++)
        if (Tx_Width[t] == w && Tx_Height[t] == h) return t;
    return TX_INVALID;
}
static void save_subpu_size(int plane, int x, int y, int w, int h)
{
    if (w == PuWidth && h == PuHeight) return;
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int subPuSz = find_tx_size(w, h);
    int lumaRow = y >> (2 - subY), lumaCol = x >> (2 - subX);
    for (int r = 0; r < h >> (MI_SIZE_LOG2 - subY); r++)
        for (int c = 0; c < w >> (MI_SIZE_LOG2 - subX); c++) {
            SubPuColBase[plane > 0][lumaRow + r][lumaCol + c] = lumaCol;
            SubPuRowBase[plane > 0][lumaRow + r][lumaCol + c] = lumaRow;
            SubPuSize[plane > 0][lumaRow + r][lumaCol + c] = subPuSz;
        }
}

/* 7.13.3.27 */
void ref_wedge_mask(int w, int h)
{
    int boundary = MiSize <= BLOCK_16X16 ? WEDGE_BOUNDARY_SHARP : WEDGE_BOUNDARY_SMOOTH;
    int bw = Block_Width(MiSize), bh = Block_Height(MiSize);
    int dir = Wedge_Codebook[WedgeIndex][0];
    int xoff = MASK_MASTER_SIZE / 2 - ((Wedge_Codebook[WedgeIndex][1] * bw) >> 3);
    int yoff = MASK_MASTER_SIZE / 2 - ((Wedge_Codebook[WedgeIndex][2] * bh) >> 3);
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            /* MasterMask[boundary][dir][yoff + i][xoff + j] */
            int n = yoff + i, m = xoff + j;
            int yy = ((n << 1) - MASK_MASTER_SIZE + 1) * Wedge_Sin_Lut[dir];
            int d = ((m << 1) - MASK_MASTER_SIZE + 1) * Wedge_Cos_Lut[dir] + yy;
            if (boundary == WEDGE_BOUNDARY_SHARP) d = d * 2;
            int clamp_d = (int)Clip3(-31, 31, d);
            int mm = (clamp_d >= 0 ? Pos_Dist_2_Bld_Weight[clamp_d] : Neg_Dist_2_Bld_Weight[-clamp_d]) << 2;
            Mask[i][j] = wedge_sign ? 64 - mm : mm;
        }
}

/* 7.13.3.28 */
static void difference_weight_mask(int w, int h)
{
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int diff = (int)Abs(Preds[0][i][j] - Preds[1][i][j]);
            diff = (int)Round2(diff, (BitDepth - 8) + InterPostRound);
            int m = (int)Clip3(0, 64, 38 + diff / 16);
            Mask[i][j] = mask_type ? 64 - m : m;
        }
}

/* 7.13.3.29 */
void ref_intra_mode_variant_mask(int w, int h)
{
    int sizeScale = 128 / (int)Max(h, w);
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            if (interintra_mode == II_V_PRED) Mask[i][j] = Ii_Weights_1d[i * sizeScale];
            else if (interintra_mode == II_H_PRED) Mask[i][j] = Ii_Weights_1d[j * sizeScale];
            else if (interintra_mode == II_SMOOTH_PRED) Mask[i][j] = Ii_Weights_1d[Min(i, j) * sizeScale];
            else Mask[i][j] = 32;
        }
}

/* 7.13.3.30 (InterPostRound of the last rounding derivation) */
void ref_mask_blend(int plane, int dstX, int dstY, int w, int h)
{
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int m;
            if (!subX || (inter_intra && !wedge_interintra)) m = Mask[y][x];
            else if (!subY) m = (int)Round2(Mask[y][2 * x] + Mask[y][2 * x + 1], 1);
            else m = (int)Round2(Mask[2 * y][2 * x] + Mask[2 * y][2 * x + 1] + Mask[2 * y + 1][2 * x] +
                                 Mask[2 * y + 1][2 * x + 1], 2);
            if (inter_intra) {
                ll pred0 = IntraPred[y][x], pred1 = CUR(plane, y + dstY, x + dstX);
                CUR(plane, y + dstY, x + dstX) = (uint16_t)Round2(m * pred0 + (64 - m) * pred1, 6);
            } else {
                ll pred0 = Preds[0][y][x], pred1 = Preds[1][y][x];
                CUR(plane, y + dstY, x + dstX) =
                    (uint16_t)Clip1(Round2(m * pred0 + (64 - m) * pred1, 6 + InterPostRound));
            }
        }
}

static int get_mask(int plane, int i, int j)
{
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int lastX = (MiCols * MI_SIZE >> subX) - 1, lastY = (MiRows * MI_SIZE >> subY) - 1;
    int refY0 = RefStartY[0] + i, refY1 = RefStartY[1] + i;
    int refX0 = RefStartX[0] + j, refX1 = RefStartX[1] + j;
    int ref0On = refX0 >= 0 && refX0 <= lastX && refY0 >= 0 && refY0 <= lastY;
    int ref1On = refX1 >= 0 && refX1 <= lastX && refY1 >= 0 && refY1 <= lastY;
    if (ref0On && !ref1On) return 2;
    if (ref1On && !ref0On) return 0;
    return 1;
}

/* 7.13.3.14 */
static void predict_subblock(int plane, int x, int y, int w, int h, int candMvs[2][2], int prescaled,
                             const int refFrames[2], int isCompound, int useRefinemv, int useOptflowRefinement,
                             int tipPred, int fromBuildTip, int useRefArea)
{
    rounding_variables(isCompound);
    save_subpu_size(plane, x, y, w, h);
    for (int refList = 0; refList < (isCompound ? 2 : 1); refList++) {
        int refFrame = refFrames[refList];
        int *mv = candMvs[refList];
        int useWarp;
        if (useRefinemv || useOptflowRefinement || tipPred || fromBuildTip || force_integer_mv) useWarp = 0;
        else if (motion_mode == LOCALWARP || motion_mode == EXTENDWARP || motion_mode == DELTAWARP) useWarp = 1;
        else if ((YMode == GLOBALMV || YMode == GLOBAL_GLOBALMV) && GmType[refFrame] > IDENTITY &&
                 Min(Block_Height(MiSize), Block_Width(MiSize)) >= 8)
            useWarp = 2;
        else useWarp = 0;
        int refIdx = use_intrabc == 0 ? ref_frame_idx[refFrame] : -1;
        ll startX, startY, stepX, stepY;
        motion_vector_scaling(plane, refIdx, x, y, mv, prescaled, &startX, &startY, &stepX, &stepY);
        if (useWarp != 0) {
            const int *params = useWarp == 1 ? LocalWarpParams[refList] : gm_params[refFrame];
            int a, b, g, d;
            int shearValid = ref_setup_shear(params, &a, &b, &g, &d);
            int skipPred = !shearValid || w < 8 || h < 8 || ref_is_scaled(refFrame, 0);
            for (int y8 = 0; y8 <= ((h - 1) >> 3); y8++)
                for (int x8 = 0; x8 <= ((w - 1) >> 3); x8++)
                    block_warp(useWarp, params, plane, refList, x, y, y8, x8, skipPred);
            if (skipPred)
                for (int y4 = 0; y4 < (h >> 2); y4++)
                    for (int x4 = 0; x4 < (w >> 2); x4++) ext_block_warp(params, plane, refList, x, y, y4, x4, w, h);
        } else {
            if (motion_mode >= LOCALWARP)
                for (int y8 = 0; y8 <= ((h - 1) >> 3); y8++)
                    for (int x8 = 0; x8 <= ((w - 1) >> 3); x8++)
                        block_warp(1, LocalWarpParams[refList], plane, refList, x, y, y8, x8, 1);
            int interp;
            if (fromBuildTip) interp = TipInterpFilter;
            else if (tipPred || useOptflowRefinement || useRefinemv) interp = EIGHTTAP_SHARP;
            else interp = BlockInterp;
            block_inter_prediction(plane, refList, refIdx, startX, startY, stepX, stepY, w, h, useRefArea, interp);
        }
        RefStartX[refList] = (int)(startX >> SCALE_SUBPEL_BITS);
        RefStartY[refList] = (int)(startY >> SCALE_SUBPEL_BITS);
    }
    if (isCompound && compound_type == COMPOUND_WEDGE && plane == 0) ref_wedge_mask(w, h);
    else if (isCompound && compound_type == COMPOUND_DIFFWTD && plane == 0) difference_weight_mask(w, h);
    int cwpWeight = tipPred ? Tip_Weighting_Factor[tip_global_wtd_index] : CwpIdx;
    int compoundWarp = YMode == NEW_NEWMV && motion_mode == LOCALWARP;
    predPlane = plane;
    if (isCompound == 0) {
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++) CUR(plane, y + i, x + j) = (uint16_t)Clip1(Preds[0][i][j]);
    } else if (compound_type == COMPOUND_AVERAGE && enable_imp_msk_bld == 1 && cwpWeight == CWP_EQUAL &&
               YMode != GLOBAL_GLOBALMV && ref_is_scaled(refFrames[0], 0) == 0 &&
               ref_is_scaled(refFrames[1], 0) == 0 && compoundWarp == 0) {
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++) {
                ll m = get_mask(plane, i, j);
                CUR(plane, y + i, x + j) =
                    (uint16_t)Clip1(Round2(m * Preds[0][i][j] + (2 - m) * Preds[1][i][j], 1 + InterPostRound));
            }
    } else if (compound_type == COMPOUND_AVERAGE) {
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++)
                CUR(plane, y + i, x + j) = (uint16_t)Clip1(
                    Round2((ll)cwpWeight * Preds[0][i][j] + (ll)(16 - cwpWeight) * Preds[1][i][j], 4 + InterPostRound));
    } else {
        ref_mask_blend(plane, x, y, w, h);
    }
}

/* 7.13.3.4 / 7.13.3.5 */
static void get_ref_area_single(int plane, int x, int y, int w, int h, int candMvs[2][2], const int refFrames[2],
                                int refList)
{
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int refIdx = ref_frame_idx[refFrames[refList]];
    ll startX, startY, stepX, stepY;
    motion_vector_scaling(plane, refIdx, x, y, candMvs[refList], 0, &startX, &startY, &stepX, &stepY);
    int lastX = ((RefMiCols[refIdx] * MI_SIZE) >> subX) - 1;
    int lastY = ((RefMiRows[refIdx] * MI_SIZE) >> subY) - 1;
    if (w == 4) {
        RefFirstX[refList] = (int)Clip3(0, lastX, (startX >> 10) - 1);
        RefLastX[refList] = (int)Clip3(0, lastX, ((startX + stepX * (w - 1)) >> 10) + 2);
    } else {
        RefFirstX[refList] = (int)Clip3(0, lastX, (startX >> 10) - 3);
        RefLastX[refList] = (int)Clip3(0, lastX, ((startX + stepX * (w - 1)) >> 10) + 4);
    }
    if (h == 4) {
        RefFirstY[refList] = (int)Clip3(0, lastY, (startY >> 10) - 1);
        RefLastY[refList] = (int)Clip3(0, lastY, ((startY + stepY * (h - 1)) >> 10) + 2);
    } else {
        RefFirstY[refList] = (int)Clip3(0, lastY, (startY >> 10) - 3);
        RefLastY[refList] = (int)Clip3(0, lastY, ((startY + stepY * (h - 1)) >> 10) + 4);
    }
}
static void get_ref_area(int plane, int x, int y, int w, int h, int candMvs[2][2], const int refFrames[2])
{
    get_ref_area_single(plane, x, y, w, h, candMvs, refFrames, 0);
    if (is_inter_ref_frame(refFrames[1])) get_ref_area_single(plane, x, y, w, h, candMvs, refFrames, 1);
}

/* 7.13.3.13 */
static void make_inter_predictions(int x, int y, int w, int h, int mvs[2][2], const int refFrames[2], int useRefArea)
{
    rounding_variables(0);
    for (int refList = 0; refList < 2; refList++) {
        int refIdx = ref_frame_idx[refFrames[refList]];
        ll startX, startY, stepX, stepY;
        motion_vector_scaling(0, refIdx, x, y, mvs[refList], 0, &startX, &startY, &stepX, &stepY);
        block_inter_prediction(0, refList, refIdx, startX, startY, stepX, stepY, w, h, useRefArea, BILINEAR);
    }
}

static ll get_sad(int w, int h, int ds)
{
    ll sad = 0;
    for (int i = 0; i < h; i += 1 + ds)
        for (int j = 0; j < w; j++) sad += Abs(Clip1(Preds[0][i][j]) - Clip1(Preds[1][i][j]));
    return sad;
}

static void offset_refinemv(int src[2][2], int dx, int dy, int dst[2][2])
{
    dst[0][0] = src[0][0] + dy * 8;
    dst[0][1] = src[0][1] + dx * 8;
    dst[1][0] = src[1][0] - dy * 8;
    dst[1][1] = src[1][1] - dx * 8;
}

static ll sad_refinemv(int x, int y, int w, int h, int dx, int dy, int candMvs[2][2], const int refFrames[2])
{
    int mvs[2][2];
    offset_refinemv(candMvs, dx, dy, mvs);
    make_inter_predictions(x, y, w, h, mvs, refFrames, 1);
    return get_sad(w, h, 1) >> (BitDepth - 8);
}

/* 7.13.3.6 */
static void search_refinemv(int x, int y, int w, int h, int tipPred, int candMvs[2][2], const int refFrames[2],
                            int *odx, int *ody)
{
    *odx = *ody = 0;
    for (int i = 0; i < 2; i++)
        for (int comp = 0; comp < 2; comp++) {
            int t = candMvs[i][comp];
            if (t - 4 * 8 < MV_LOW + 1 || t + 2 * 8 > MV_UPP - 1) return;
        }
    x -= 2;
    y -= 2;
    w += 4;
    h += 4;
    int allowCentre = tipPred || !ref_is_switchable_refinemv();
    int bestDy = 0, bestDx = 0;
    ll bestSad = 0;
    ll th = (ll)(w * h) << 1;
    if (allowCentre) {
        bestSad = sad_refinemv(x, y, w, h, 0, 0, candMvs, refFrames);
        bestSad = bestSad - (bestSad >> 3);
        if (bestSad < th) return;
    }
    for (int idx = 0; idx < 24; idx++) {
        int tryDy = Refinemv_Neighbors[idx][0], tryDx = Refinemv_Neighbors[idx][1];
        ll sad = sad_refinemv(x, y, w, h, tryDx, tryDy, candMvs, refFrames);
        if ((idx == 0 && !allowCentre) || sad < bestSad) {
            bestDy = tryDy;
            bestDx = tryDx;
            bestSad = sad;
        }
    }
    *odx = bestDx;
    *ody = bestDy;
}

/* 7.13.3.12 divide_and_round_array */
static void divide_and_round_array(ll sol[2], ll den, int shift)
{
    int denShift, invDen;
    if (den == 1) { invDen = 1; denShift = 0; }
    else ref_resolve_divisor(den, &denShift, &invDen);
    int invDenMsb = GetMsb(invDen);
    for (int i = 0; i < 2; i++) {
        ll result = 0;
        if (sol[i] != 0) {
            int sgn = sol[i] > 0;
            ll tmp = sgn ? sol[i] : -sol[i];
            int numRedBits = (int)Max(0, GetMsb(tmp) + invDenMsb + 4 - MAX_LS_BITS);
            if (numRedBits > 0) tmp = Round2Signed(tmp, numRedBits);
            int incBits = shift + numRedBits - denShift;
            if (incBits <= -31) {
                tmp = Round2Signed(tmp, -incBits - 30);
                ll mult = tmp * invDen;
                tmp = Round2Signed(mult, 30);
            } else {
                ll mult = tmp * invDen;
                if (incBits >= 0) tmp = mult << incBits;
                else tmp = Round2Signed(mult, -incBits);
            }
            result = sgn ? tmp : -tmp;
        }
        sol[i] = result;
    }
}

static int otmp[264][264], opDiff[264][264], oxGrad[264][264], oyGrad[264][264];

/* 7.13.3.12 */
static void compute_opfl_mv(int optX, int optY, int iBase, int jBase, int n, const int dist[2], int mvs[2][2])
{
    ll su2 = 0, sv2 = 0, suv = 0, suw = 0, svw = 0;
    for (int i = 0; i < n; i++)
        for (int j = 0; j < n; j++) {
            ll u = oxGrad[iBase + i][jBase + j], v = oyGrad[iBase + i][jBase + j], w = opDiff[iBase + i][jBase + j];
            su2 += u * u;
            suv += u * v;
            sv2 += v * v;
            suw += u * w;
            svw += v * w;
        }
    su2 += n * n;
    sv2 += n * n;
    int msbSu2 = 1 + GetMsb(su2), msbSv2 = 1 + GetMsb(sv2), msbSuv = 1 + GetMsb(Abs(suv));
    int msbSuw = 1 + GetMsb(Abs(suw)), msbSvw = 1 + GetMsb(Abs(svw));
    int maxMultMsb = (int)Max(msbSu2 + msbSv2, Max(Max(msbSv2 + msbSuw, msbSuv + msbSvw),
                                                   Max(msbSu2 + msbSvw, msbSuv + msbSuw)));
    int redbit = (int)Max(0, maxMultMsb - MAX_LS_BITS + 3) >> 1;
    su2 = Round2Signed(su2, redbit);
    sv2 = Round2Signed(sv2, redbit);
    suv = Round2Signed(suv, redbit);
    suw = Round2Signed(suw, redbit);
    svw = Round2Signed(svw, redbit);
    ll det = su2 * sv2 - suv * suv;
    if (det <= 0) return;
    int bits = MV_REFINE_PREC_BITS - 1;
    ll sol[2];
    sol[0] = sv2 * suw - suv * svw;
    sol[1] = su2 * svw - suv * suw;
    divide_and_round_array(sol, det, bits);
    ll vx0 = -sol[0], vy0 = -sol[1];
    ll vx1 = vx0 * dist[1], vy1 = vy0 * dist[1];
    vx0 = vx0 * dist[0];
    vy0 = vy0 * dist[0];
    int mvDelta[2][2];
    mvDelta[0][0] = (int)Clip3(-OPFL_MV_DELTA_LIMIT, OPFL_MV_DELTA_LIMIT, vy0);
    mvDelta[0][1] = (int)Clip3(-OPFL_MV_DELTA_LIMIT, OPFL_MV_DELTA_LIMIT, vx0);
    mvDelta[1][0] = (int)Clip3(-OPFL_MV_DELTA_LIMIT, OPFL_MV_DELTA_LIMIT, vy1);
    mvDelta[1][1] = (int)Clip3(-OPFL_MV_DELTA_LIMIT, OPFL_MV_DELTA_LIMIT, vx1);
    for (int list = 0; list < 2; list++)
        for (int comp = 0; comp < 2; comp++) {
            MvDeltas[(optY + iBase) >> 2][(optX + jBase) >> 2][list][comp] = mvDelta[list][comp];
            ll newComp = (ll)mvs[list][comp] * 2 + mvDelta[list][comp];
            OpflMvs[(optY + iBase) >> 2][(optX + jBase) >> 2][list][comp] = (int)Clip3(-(1 << 17), (1 << 17) - 1, newComp);
        }
}

/* 7.13.3.9 - 7.13.3.11 */
static void get_optflow_based_mv(int optX, int optY, int w, int h, int n, int mvs[2][2], const int refFrames[2])
{
    int dist[2];
    for (int i = 0; i < 2; i++) dist[i] = ref_get_relative_dist(OrderHint, OrderHints[refFrames[i]]);
    if (dist[0] == 0 || dist[1] == 0) return;
    if (Abs(dist[0]) == Abs(dist[1])) {
        dist[0] = dist[0] < 0 ? -1 : 1;
        dist[1] = dist[1] < 0 ? -1 : 1;
    } else if (Abs(dist[0]) > Abs(dist[1])) {
        dist[0] = dist[0] < 0 ? -2 : 2;
        dist[1] = dist[1] < 0 ? -1 : 1;
    } else {
        dist[0] = dist[0] < 0 ? -1 : 1;
        dist[1] = dist[1] < 0 ? -2 : 2;
    }
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            ll src0 = Clip1(Preds[0][i][j]), src1 = Clip1(Preds[1][i][j]);
            otmp[i][j] = (int)Round2Signed(dist[0] * src0 - dist[1] * src1, BitDepth - 8);
            opDiff[i][j] = (int)Round2Signed(src0 - src1, BitDepth - 8);
        }
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int jStart = (j >> OPFL_GRAD_UNIT_LOG2) << OPFL_GRAD_UNIT_LOG2;
            int jEnd = (int)Min(jStart + OPFL_GRAD_UNIT, w) - 1;
            int iStart = (i >> OPFL_GRAD_UNIT_LOG2) << OPFL_GRAD_UNIT_LOG2;
            int iEnd = (int)Min(iStart + OPFL_GRAD_UNIT, h) - 1;
            int jPrev = (int)Max(j - 1, jStart), jPrev2 = (int)Max(j - 2, jStart);
            int jNext = (int)Min(j + 1, jEnd), jNext2 = (int)Min(j + 2, jEnd);
            ll temp = 42LL * (otmp[i][jNext] - otmp[i][jPrev]) - 5LL * (otmp[i][jNext2] - otmp[i][jPrev2]);
            if (j + 1 > jEnd || j - 1 < jStart) temp = temp << 1;
            oxGrad[i][j] = (int)Round2Signed(temp, 7);
            int iPrev = (int)Max(i - 1, iStart), iPrev2 = (int)Max(i - 2, iStart);
            int iNext = (int)Min(i + 1, iEnd), iNext2 = (int)Min(i + 2, iEnd);
            temp = 42LL * (otmp[iNext][j] - otmp[iPrev][j]) - 5LL * (otmp[iNext2][j] - otmp[iPrev2][j]);
            if (i + 1 > iEnd || i - 1 < iStart) temp = temp << 1;
            oyGrad[i][j] = (int)Round2Signed(temp, 7);
        }
    for (int i = 0; i < h; i += n)
        for (int j = 0; j < w; j += n) compute_opfl_mv(optX, optY, i, j, n, dist, mvs);
}

/* 7.13.3.8 */
static void predict_optflow_block(int plane, int x, int y, int w, int h, int j, int i, int mvs[2][2],
                                  const int refFrames[2], int useRefinemv, int tipPred, int fromBuildTip, int useRefArea)
{
    if (plane == 0) make_inter_predictions(x, y, w, h, mvs, refFrames, useRefArea);
    if (tipPred == 1 || fromBuildTip == 1) {
        ll sad = get_sad(w, h, 0) >> (BitDepth - 8);
        int sadThresh = TipFrameMode == TIP_FRAME_AS_OUTPUT ? 15 : 6;
        if (sad < sadThresh) {
            predict_subblock(plane, x, y, w, h, mvs, 0, refFrames, 1, useRefinemv, 0, tipPred, fromBuildTip, useRefArea);
            return;
        }
    }
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int use4x4 = !tipPred && !fromBuildTip;
    int lumaN = ((h << subY) <= 8 && (w << subX) <= 8 && use4x4) ? 4 : 8;
    int sw = (int)Max(4, lumaN >> subX), sh = (int)Max(4, lumaN >> subY);
    if (plane == 0) get_optflow_based_mv(j, i, w, h, lumaN, mvs, refFrames);
    if (!useRefArea && tipPred && useRefinemv) {
        get_ref_area(0, x, y, w, h, mvs, refFrames);
        useRefArea = 1;
    }
    if (!useRefArea && fromBuildTip) {
        get_ref_area(0, x, y, w, h, mvs, refFrames);
        useRefArea = 1;
    }
    int setRefArea = !useRefArea && !fromBuildTip && (tipPred || plane > 0 || (sh == 8 && sw == 8));
    for (int i2 = 0; i2 < h; i2 += sh)
        for (int j2 = 0; j2 < w; j2 += sw) {
            if (setRefArea) get_ref_area(plane, x + j2, y + i2, sw, sh, mvs, refFrames);
            int opflMvs[2][2];
            for (int refList = 0; refList < 2; refList++) {
                int r = (i + i2) >> (2 - subY), c = (j + j2) >> (2 - subX);
                opflMvs[refList][0] = OpflMvs[r][c][refList][0];
                opflMvs[refList][1] = OpflMvs[r][c][refList][1];
            }
            predict_subblock(plane, x + j2, y + i2, sw, sh, opflMvs, 1, refFrames, 1, useRefinemv, 1, tipPred,
                             fromBuildTip, useRefArea || setRefArea);
        }
}

/* 7.13.3.7 */
static void predict_block(int plane, int x, int y, int w, int h, int j, int i, int mvs[2][2], const int refFrames[2],
                          int isCompound, int useRefinemv, int useOptflowRefinement, int tipPred, int fromBuildTip,
                          int useRefArea)
{
    if (plane == 0 && useOptflowRefinement == 1)
        for (int i2 = 0; i2 < h; i2 += 4)
            for (int j2 = 0; j2 < w; j2 += 4)
                for (int list = 0; list < 2; list++)
                    for (int comp = 0; comp < 2; comp++) {
                        OpflMvs[(i2 + i) >> 2][(j2 + j) >> 2][list][comp] = mvs[list][comp] * 2;
                        MvDeltas[(i2 + i) >> 2][(j2 + j) >> 2][list][comp] = 0;
                    }
    if (plane > 0 && !useOptflowRefinement && LumaUseOptflowRefinement && (tipPred || fromBuildTip) && !useRefArea) {
        get_ref_area(plane, x, y, w, h, mvs, refFrames);
        useRefArea = 1;
    }
    if (useOptflowRefinement == 1) {
        predict_optflow_block(plane, x, y, w, h, j, i, mvs, refFrames, useRefinemv, tipPred, fromBuildTip, useRefArea);
    } else if (plane > 0 && LumaUseOptflowRefinement == 1 && (tipPred == 1 || fromBuildTip == 1)) {
        int r = i >> (2 - SubsamplingY), c = j >> (2 - SubsamplingX);
        int om[2][2] = {{OpflMvs[r][c][0][0], OpflMvs[r][c][0][1]}, {OpflMvs[r][c][1][0], OpflMvs[r][c][1][1]}};
        predict_subblock(plane, x, y, w, h, om, 1, refFrames, isCompound, useRefinemv, 0, tipPred, fromBuildTip,
                         useRefArea);
    } else {
        predict_subblock(plane, x, y, w, h, mvs, 0, refFrames, isCompound, useRefinemv, 0, tipPred, fromBuildTip,
                         useRefArea);
    }
}

/* 7.13.3.3 */
static void predict_refinemv(int plane, int x, int y, int j, int i, int w, int h, int candMvs[2][2],
                             const int refFrames[2], int useOptflowRefinement, int useSearch, int tipPred)
{
    int useRefArea;
    if (tipPred) useRefArea = plane == 0 ? useSearch : (useSearch || LumaUseOptflowRefinement);
    else useRefArea = 1;
    if (useRefArea == 1) get_ref_area(plane, x, y, w, h, candMvs, refFrames);
    int offsetMvs[2][2];
    if (plane == 0) {
        int dx = 0, dy = 0;
        if (useSearch) search_refinemv(x, y, w, h, tipPred, candMvs, refFrames, &dx, &dy);
        offset_refinemv(candMvs, dx, dy, offsetMvs);
        for (int i2 = i; i2 < i + h; i2 += MI_SIZE)
            for (int j2 = j; j2 < j + w; j2 += MI_SIZE) memcpy(RefineMvs[i2 >> 2][j2 >> 2], offsetMvs, sizeof offsetMvs);
    } else {
        memcpy(offsetMvs, RefineMvs[i >> (2 - SubsamplingY)][j >> (2 - SubsamplingX)], sizeof offsetMvs);
    }
    predict_block(plane, x, y, w, h, j, i, offsetMvs, refFrames, 1, 1, useOptflowRefinement, tipPred, 0, useRefArea);
}

/* 7.13.3.2 */
static void predict_tip(int plane, int x, int y, int j, int i, int w, int h, const int refFrames[2], int useRefinemv,
                        int useOptflowRefinement)
{
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int lumaRow = y >> (2 - subY), lumaCol = x >> (2 - subX);
    int candMvs[2][2];
    ref_get_tip_cand(lumaRow, lumaCol, candMvs);
    if (useRefinemv) {
        int useSearch = enable_refinemv && ref_is_refinemv_allowed_reference(refFrames[0], refFrames[1]);
        predict_refinemv(plane, x, y, j, i, w, h, candMvs, refFrames, useOptflowRefinement, useSearch, 1);
    } else {
        if (plane == 0)
            for (int i2 = i; i2 < i + h; i2 += MI_SIZE)
                for (int j2 = j; j2 < j + w; j2 += MI_SIZE) memcpy(RefineMvs[i2 >> 2][j2 >> 2], candMvs, sizeof candMvs);
        predict_block(plane, x, y, w, h, j, i, candMvs, refFrames, refFrames[1] != NONE, 0, useOptflowRefinement, 1, 0, 0);
    }
}

/* 7.13.3.25 */
static void bawp(int plane, int x, int y, int w, int h, const int mv[2], int morphPred)
{
    int subX = plane == 0 ? 0 : SubsamplingX, subY = plane == 0 ? 0 : SubsamplingY;
    int planeWidth = MiCols * MI_SIZE >> subX, planeHeight = MiRows * MI_SIZE >> subY;
    int bw = (int)Min(planeWidth - x, w), bh = (int)Min(planeHeight - y, h);
    int dy = (mv[0] + 3 + (mv[0] >= 0 ? 1 : 0)) >> 3;
    int dx = (mv[1] + 3 + (mv[1] >= 0 ? 1 : 0)) >> 3;
    int refY = (MiRow * MI_SIZE + dy) >> subY, refX = (MiCol * MI_SIZE + dx) >> subX;
    RFrame *prevFrame = morphPred ? CurrFrame : FrameStore[ref_frame_idx[RefFrame[0]]];
    int shift = 8;
    ll alpha = 1 << 8, beta = -(1 << 7), sumX = 0, sumY = 0, sumXX = 0, sumXY = 0;
    int count = 0, bw2, bh2;
    if (plane == 0) { bw2 = (int)Min(16, bw); bh2 = (int)Min(16, bh); }
    else { bw2 = (int)Min(8, bw); bh2 = (int)Min(8, bh); }
    int width = bw2 == 12 ? 8 : bw2, height = bh2 == 12 ? 8 : bh2;
    int numUp = 0, numLeft = 0;
    if (AvailU && AvailL) {
        if (width == 16 && height == 16) { numUp = 16; numLeft = 16; }
        else if (width > 4 && height > 4) { numUp = 8; numLeft = 8; }
        else if (width < 16 && height < 16) { numUp = 4; numLeft = 4; }
        else if (width == 16) numUp = 16;
        else numLeft = 16;
    } else if (AvailU) numUp = width;
    else if (AvailL) numLeft = height;
    if (numUp > 0) {
        int upStep = width / numUp;
        for (int i = upStep >> 1; i < width; i += upStep) {
            ll recon = CUR(plane, y - 1, x + i), ref = PIX(prevFrame, plane, refY - 1, refX + i);
            sumX += ref; sumY += recon; sumXY += ref * recon; sumXX += ref * ref;
        }
        count += numUp;
    }
    if (numLeft > 0) {
        int leftStep = height / numLeft;
        for (int i = leftStep >> 1; i < height; i += leftStep) {
            ll recon = CUR(plane, y + i, x - 1), ref = PIX(prevFrame, plane, refY + i, refX - 1);
            sumX += ref; sumY += recon; sumXY += ref * recon; sumXX += ref * ref;
        }
        count += numLeft;
    }
    if (plane > 0) {
        alpha = BawpAlpha;
        if (count == 0) alpha = 1 << 8;
    } else if (explicit_bawp && !morphPred) {
        int firstRefDist = (int)Abs(ref_get_relative_dist(OrderHints[RefFrame[0]], OrderHint));
        int listIndex = YMode == NEARMV ? 0 : ((YMode == NEWMV && use_amvd) ? 1 : 2);
        int scale = listIndex + 1;
        if (firstRefDist > 4) scale += 1;
        if (!explicit_bawp_scale) scale = -scale;
        alpha = 256 + 16 * scale;
    } else if (count > 0) {
        ll nor = sumXY - sumX * sumY / count, der = sumXX - sumX * sumX / count;
        if (der != 0 && nor != 0) {
            alpha = resolve_division(nor, der, shift);
            if (alpha == 0) alpha = 1 << shift;
        } else alpha = 1 << shift;
    }
    if (count > 0) beta = ((sumY << shift) - sumX * alpha) / count;
    if (plane == 0 && !morphPred) BawpAlpha = (int)alpha;
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            ll orig = CUR(plane, y + i, x + j);
            CUR(plane, y + i, x + j) = (uint16_t)Clip1((orig * alpha + beta) >> shift);
        }
}

/* 7.13.3.1 */
void ref_predict_inter(int plane, int x, int y, int w, int h, int candRow, int candCol, int fromBuildTip,
                       int sub8x8Inter)
{
    PuWidth = w;
    PuHeight = h;
    int tipPred = RefFrames[candRow][candCol][0] == TIP_FRAME;
    int refFrames[2];
    if (tipPred && Tip_Weighting_Factor[tip_global_wtd_index] == 16) { refFrames[0] = ClosestPast; refFrames[1] = NONE; }
    else if (tipPred) { refFrames[0] = ClosestPast; refFrames[1] = ClosestFuture; }
    else if (fromBuildTip && CwpIdx == 16) { refFrames[0] = RefFrames[candRow][candCol][0]; refFrames[1] = NONE; }
    else { refFrames[0] = RefFrames[candRow][candCol][0]; refFrames[1] = RefFrames[candRow][candCol][1]; }
    BlockInterp = InterpFilters[candRow][candCol];
    int subX = plane > 0 ? SubsamplingX : 0, subY = plane > 0 ? SubsamplingY : 0;
    int isCompound;
    if (sub8x8Inter == 1) isCompound = 0;
    else if (plane > 0 && !tipPred && !fromBuildTip && ref_is_thin_4xn_nx4_block()) isCompound = 0;
    else isCompound = is_inter_ref_frame(refFrames[1]);
    int tipSize = 0;
    if (tipPred) {
        LumaUseOptflowRefinement = opfl_refine_type != REFINE_NONE &&
                                   Tip_Weighting_Factor[tip_global_wtd_index] == CWP_EQUAL &&
                                   ref_opfl_allowed_for_refs(refFrames[0], refFrames[1]) && enable_tip_refinemv;
        if (enable_tip_refinemv ? (w << subX) == 256 && (h << subY) == 256 : (w << subX) >= 16 && (h << subY) >= 16) {
            tipSize = BLOCK_16X16;
            LumaUseOptflowRefinement = 0;
        } else tipSize = BLOCK_8X8;
    } else if (isCompound && ref_opfl_allowed_for_refs(RefFrame[0], RefFrame[1])) {
        LumaUseOptflowRefinement = use_optflow;
    } else LumaUseOptflowRefinement = 0;
    int useOptflowRefinement = (tipPred || fromBuildTip) ? (plane == 0) && LumaUseOptflowRefinement
                                                         : LumaUseOptflowRefinement;
    int useRefinemv;
    if (tipPred) useRefinemv = NumFutureRefs > 0 && NumPastRefs > 0 && enable_refinemv && enable_tip_refinemv;
    else if (fromBuildTip) useRefinemv = 0;
    else useRefinemv = use_refinemv;
    if (plane == 0) {
        if (motion_mode == LOCALWARP) warp_estimation(0);
        if (motion_mode == LOCALWARP && isCompound == 1) warp_estimation(1);
        if (motion_mode == EXTENDWARP) extend_warp_estimation(BlockMvs[0]);
    }
    if (tipPred) {
        int sw = Block_Width(tipSize) >> subX, sh = Block_Height(tipSize) >> subY;
        for (int i = 0; i < h; i += sh)
            for (int j = 0; j < w; j += sw)
                predict_tip(plane, x + j, y + i, j, i, sw, sh, refFrames, useRefinemv, useOptflowRefinement);
    } else if (useRefinemv) {
        int tw = (int)Min(w, 16 >> subX), th = (int)Min(h, 16 >> subY);
        for (int i = 0; i < h; i += th)
            for (int j = 0; j < w; j += tw)
                predict_refinemv(plane, x + j, y + i, j, i, tw, th, Mvs[candRow][candCol], refFrames,
                                 useOptflowRefinement, 1, 0);
    } else {
        int mvs[2][2];
        memcpy(mvs, Mvs[candRow][candCol], sizeof mvs);
        int useRefArea = fromBuildTip && plane > 0 && enable_tip_refinemv && NumFutureRefs > 0 && NumPastRefs > 0 &&
                         (LumaUseOptflowRefinement || TipInterpFilter == EIGHTTAP_SHARP);
        if (useRefArea) get_ref_area(plane, x, y, w, h, mvs, refFrames);
        predict_block(plane, x, y, w, h, 0, 0, mvs, refFrames, isCompound, 0, useOptflowRefinement, 0, fromBuildTip,
                      useRefArea);
    }
    if (use_bawp == 1 && (plane == 0 || use_bawp_chroma)) bawp(plane, x, y, w, h, BlockMvs[0], 0);
    if (plane == 0 && use_intrabc == 1 && morph_pred == 1) bawp(0, x, y, w, h, Mvs[candRow][candCol][0], 1);
}

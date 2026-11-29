/* av2_post_test - bit-exact check of lib/media/av2_post.asm against
 * test-local C transcriptions of AV2 spec 7.2 (filter steps), 7.16 (TIP
 * deblocking), 7.17 (deblocking), 7.18 (CDEF), 7.19 (CCSO), 7.20 (loop
 * restoration: non-separable and pixel classified Wiener, GDF), 7.21.2
 * (output preparation) and 7.21.7 (film grain synthesis) on synthetic
 * frames and MI layouts at BitDepth 8 and 10, 4:2:0 and 4:0:0.
 *
 * The transcriptions below follow the spec pseudo-code literally (one
 * function per process, per-sample get_source_sample, full noise images)
 * and share no code with the assembly.  Conversion tables come from
 * av2_tables.o; the pixel classified Wiener and GDF tables are read from
 * the generated lib/media/av2_post_tables.inc text, whose values the
 * strict generator checks against the spec attachments.  AV2D / MI / FR
 * offsets come from tests/av2_post_offsets.gen.h. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_post_offsets.gen.h"

extern int av2_post_frame(void);
extern int av2_output_frame(void *out);
extern long av2_post_work_bytes(int plane_w, int plane_h, int mi_stride);

extern const uint8_t av2_num_4x4_blocks_wide[], av2_num_4x4_blocks_high[], av2_mi_width_log2[];
extern const uint8_t av2_tx_width[], av2_tx_height[], av2_max_tx_size_rect[];
extern const uint8_t av2_q_first[], av2_w_mult[], av2_q_thresh_mults[];
extern const int16_t av2_side_thresholds[], av_gaussian_sequence[], av2_pc_wiener_filters[];
extern const uint16_t av2_ccso_quant_sz[];

/* Call an r15-context routine with r15 = ctx. */
static uint8_t *ctx;
extern long tramp(void *fn, long a);
__asm__(".text\n"
        "tramp:\n"
        "  push %r15\n"
        "  mov ctx(%rip), %r15\n"
        "  mov %rdi, %rax\n"
        "  mov %rsi, %rdi\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");

/* ------------------------------------------------------------ helpers */
#define I32(off) (*(int32_t *)(ctx + (off)))
#define U8(off) (*(uint8_t *)(ctx + (off)))
#define I8(off) (*(int8_t *)(ctx + (off)))
#define I16(off) (*(int16_t *)(ctx + (off)))
#define PTR(off) (*(uint8_t **)(ctx + (off)))
#define SEQF(f) I32(AV2D_sh + SEQ_##f)

static uint64_t rng = 0x2545F4914F6CDD1Dull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static int rr(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

static int fails;
#define CHECK(c, ...)                                                                        \
    do {                                                                                     \
        if (!(c)) {                                                                          \
            if (fails < 20) {                                                                \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                        \
                fprintf(stderr, __VA_ARGS__);                                                \
                fputc('\n', stderr);                                                         \
            }                                                                                \
            fails++;                                                                         \
        }                                                                                    \
    } while (0)

static int Clip3(int lo, int hi, int x) { return x < lo ? lo : x > hi ? hi : x; }
static int Min(int a, int b) { return a < b ? a : b; }
static int Max(int a, int b) { return a > b ? a : b; }
static int Abs(int a) { return a < 0 ? -a : a; }
static long long ClipLL(long long lo, long long hi, long long x) { return x < lo ? lo : x > hi ? hi : x; }
static long long Round2(long long x, int n) { return n == 0 ? x : (x + (1ll << (n - 1))) >> n; }
static long long Round2Signed(long long x, int n) { return x >= 0 ? Round2(x, n) : -Round2(-x, n); }
static int FloorLog2(unsigned x)
{
    int s = 0;
    while (x > 1) x >>= 1, s++;
    return s;
}

/* ------------------------------------------- generated table loading */
static long long *inc_table(const char *text, const char *label, size_t count)
{
    char key[96];
    snprintf(key, sizeof key, "\n%s:\n", label);
    const char *p = strstr(text, key);
    if (!p) {
        fprintf(stderr, "table %s missing\n", label);
        exit(2);
    }
    p += strlen(key);
    long long *v = malloc(count * sizeof *v);
    size_t n = 0;
    while (n < count) {
        while (*p == ' ') p++;
        if (strncmp(p, "db ", 3) && strncmp(p, "dw ", 3)) break;
        p += 3;
        while (*p && *p != '\n') {
            char *e;
            v[n++] = strtoll(p, &e, 10);
            p = e;
            while (*p == ',' || *p == ' ') p++;
        }
        if (*p == '\n') p++;
    }
    if (n != count) {
        fprintf(stderr, "table %s: %zu of %zu values\n", label, n, count);
        exit(2);
    }
    return v;
}
static long long *T_lut_to_class, *T_sub_classify, *T_sub_classify2, *T_gdf_alpha, *T_gdf_weight,
    *T_gdf_bias, *T_gdf_intra_err, *T_gdf_inter_err;
static void load_tables(void)
{
    FILE *f = fopen("lib/media/av2_post_tables.inc", "rb");
    if (!f) {
        perror("lib/media/av2_post_tables.inc");
        exit(2);
    }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *text = malloc((size_t)len + 1);
    if (fread(text, 1, (size_t)len, f) != (size_t)len) exit(2);
    text[len] = 0;
    fclose(f);
    T_lut_to_class = inc_table(text, "av2_pc_wiener_lut_to_class", 4096);
    T_sub_classify = inc_table(text, "av2_pc_wiener_sub_classify", 4 * 256);
    T_sub_classify2 = inc_table(text, "av2_pc_wiener_sub_classify2", 4 * 8 * 256);
    T_gdf_alpha = inc_table(text, "av2_gdf_alpha", 6 * 6 * 22 * 4);
    T_gdf_weight = inc_table(text, "av2_gdf_weight", 6 * 6 * 3 * 22 * 4);
    T_gdf_bias = inc_table(text, "av2_gdf_bias", 6 * 6 * 3);
    T_gdf_intra_err = inc_table(text, "av2_gdf_intra_error", 6 * 4096);
    T_gdf_inter_err = inc_table(text, "av2_gdf_inter_error", 5 * 6 * 1000);
    free(text);
}

/* ------------------------------------------------------- test frame */
enum { PW = 224, PH = 176, MIS = 64, MIR = 48 };
enum { BLOCK_64X64 = 12, BRU_INACTIVE = 0, BRU_SUPPORT = 1, BRU_ACTIVE = 2 };
enum { RESTORE_NONE = 0, RESTORE_PC_WIENER = 1, RESTORE_WIENER_NONSEP = 2 };

static uint8_t *mi_base, *cdef_idx_arr, *gdf_blks, *ccso_blks, *lr_arr[3], *mf_arr;
static uint8_t *fr_rec, *ref_rec, *fr_fb, *ref_fb;
static uint16_t *planes[64];
static int nplanes_alloc;

static uint16_t *alloc_plane(size_t bytes)
{
    uint16_t *p = calloc(1, bytes);
    planes[nplanes_alloc++] = p;
    return p;
}

static uint8_t *MIP(int r, int c) { return mi_base + ((size_t)r * MIS + (size_t)c) * MI_SIZE_BYTES; }

/* Spec array accessors (luma MI coordinates unless stated) */
static int MiSizes(int pt, int r, int c) { return MIP(r, c)[MI_MiSizes + pt]; }
static int Skips(int r, int c) { return MIP(r, c)[MI_Skips]; }
static int SegmentIds(int r, int c) { return MIP(r, c)[MI_SegmentIds]; }
static int ChromaSegmentIds(int r, int c) { return MIP(r, c)[MI_ChromaSegmentIds]; }
static int RegionTypes(int r, int c) { return MIP(r, c)[MI_RegionTypes]; }
static int BruModes(int r, int c) { return MIP(r, c)[MI_BruModes]; }
static int LrTxSkip(int r, int c) { return MIP(r, c)[MI_LrTxSkip]; }
static int SubPuSize(int pt, int r, int c) { return MIP(r, c)[MI_SubPuSize + pt]; }
static int W16(int off, int r, int c) { return *(uint16_t *)(MIP(r, c) + off); }
static int DeblockingTxSizes(int plane, int r, int c) { return MIP(r, c)[MI_DeblockingTxSizes + plane]; }

/* The per-frame header state read by the reference. */
static int BitDepth, NumPlanes, SubX, SubY, MiCols, MiRows, SbSize, MaxQ;

static int LosslessArray(int s) { return U8(AV2D_LosslessArray + s); }

/* Reference frames: three planes of u16 with a sample stride */
typedef struct {
    uint16_t *p[3];
    int stride[3];
} Frame;

static Frame frame_new(void)
{
    Frame f;
    for (int i = 0; i < 3; i++) {
        f.stride[i] = PW;
        f.p[i] = calloc((size_t)PW * PH, 2);
    }
    return f;
}
static void frame_free(Frame *f)
{
    for (int i = 0; i < 3; i++) free(f->p[i]);
}
static void frame_copy(Frame *d, const Frame *s)
{
    for (int i = 0; i < 3; i++) memcpy(d->p[i], s->p[i], (size_t)PW * PH * 2);
}
#define S(F, pl, y, x) ((F).p[pl][(size_t)(y) * (F).stride[pl] + (x)])

static int planeW(int plane) { return (MiCols * 4) >> (plane ? SubX : 0); }
static int planeH(int plane) { return (MiRows * 4) >> (plane ? SubY : 0); }

/* ------------------------------------------------- reference get_q */
static int qlookup(int q)
{
    static const int Ac_Qlookup[25] = {64, 40, 41, 43, 44, 45, 47, 48, 49, 51, 52, 54, 55,
                                       57, 59, 60, 62, 64, 66, 68, 70, 72, 74, 76, 78};
    if (q < 25) return Ac_Qlookup[q];
    return Ac_Qlookup[((q - 1) % 24) + 1] << ((q - 1) / 24);
}
static int get_q(int qindex, int delta)
{
    if (qindex == 0 && delta <= 0) return 64;
    return qlookup(Clip3(1, MaxQ, qindex + delta));
}
static int CurrentQIndex;
static int get_qindex(int ignoreDeltaQ, int segmentId)
{
    if (I32(AV2D_segmentation_enabled) && U8(AV2D_FeatureEnabled + segmentId * 3 + 0)) {
        int data = I16(AV2D_FeatureData + (segmentId * 3 + 0) * 2);
        int qindex = I32(AV2D_base_q_idx) + data;
        if (!ignoreDeltaQ && I32(AV2D_delta_q_present)) qindex = CurrentQIndex + data;
        return Clip3(0, MaxQ, qindex);
    }
    if (!ignoreDeltaQ && I32(AV2D_delta_q_present)) return CurrentQIndex;
    return I32(AV2D_base_q_idx);
}

/* =================================================== 7.16 / 7.17 */
static Frame CurrFrame, CdefFrame, LrFrame;

static void filter_maximum_width(int plane, int filterSize, int sbEdge, int *maxWidthPos,
                                 int *maxWidthNeg)
{
    if (filterSize <= 4)
        *maxWidthPos = 1;
    else if (filterSize == 8)
        *maxWidthPos = 3;
    else if (filterSize == 16)
        *maxWidthPos = plane != 0 ? 4 : 6;
    else
        *maxWidthPos = plane != 0 ? 4 : 8;
    if (sbEdge)
        *maxWidthNeg = Min(*maxWidthPos, plane != 0 ? 2 : 6);
    else
        *maxWidthNeg = *maxWidthPos;
}

static void sample_filtering(int x, int y, int plane, int qThr, int dx, int dy, int maxWidthNeg,
                             int maxWidthPos, int prevLossless, int currLossless)
{
    int width = Max(maxWidthNeg, maxWidthPos);
    int pixmax = (1 << BitDepth) - 1;
    int q0 = S(CurrFrame, plane, y, x);
    int q1 = S(CurrFrame, plane, y + dy, x + dx);
    int p0 = S(CurrFrame, plane, y - dy, x - dx);
    int p1 = S(CurrFrame, plane, y - dy * 2, x - dx * 2);
    int qThrClamp = qThr * av2_q_thresh_mults[width - 1];
    int deltaM2 = p1 - q1 + 3 * (q0 - p0);
    deltaM2 *= 4;
    deltaM2 = Clip3(-qThrClamp, qThrClamp, deltaM2);
    long long deltaM2Neg = (long long)deltaM2 * av2_w_mult[maxWidthNeg - 1];
    long long deltaM2Pos = (long long)deltaM2 * av2_w_mult[maxWidthPos - 1];
    for (int i = 0; i < width; i++) {
        int diffNeg = (int)Round2(deltaM2Neg * (maxWidthNeg - i), 3 + 8);
        int diffPos = (int)Round2(deltaM2Pos * (maxWidthPos - i), 3 + 8);
        int qy = y + i * dy, qx = x + i * dx;
        if (!currLossless) S(CurrFrame, plane, qy, qx) = Clip3(0, pixmax, S(CurrFrame, plane, qy, qx) - diffPos);
        if (i < maxWidthNeg && !prevLossless) {
            int pi = -i - 1;
            int py = y + pi * dy, px = x + pi * dx;
            S(CurrFrame, plane, py, px) = Clip3(0, pixmax, S(CurrFrame, plane, py, px) + diffNeg);
        }
    }
}

static int filter_choice(int x, int y, int plane, int qThr, int sideThr, int dx, int dy,
                         int maxWidthNeg, int maxWidthPos, int count)
{
    if (qThr == 0 || sideThr == 0) return 0;
    int maxSamplesPos = Clip3(3, 8, maxWidthPos + 1);
    int maxSamplesNeg = Clip3(3, 8, maxWidthNeg + 1);
    int sb[16], tb[16];
    int *s = sb + 8, *t = tb + 8;
    int x2 = x + (count - 1) * dy, y2 = y + (count - 1) * dx;
    for (int dist = 0; dist < maxSamplesPos; dist++) {
        s[dist] = S(CurrFrame, plane, y + dist * dy, x + dist * dx);
        t[dist] = S(CurrFrame, plane, y2 + dist * dy, x2 + dist * dx);
    }
    for (int dist = 0; dist < maxSamplesNeg; dist++) {
        s[-dist - 1] = S(CurrFrame, plane, y - (dist + 1) * dy, x - (dist + 1) * dx);
        t[-dist - 1] = S(CurrFrame, plane, y2 - (dist + 1) * dy, x2 - (dist + 1) * dx);
    }
    int sdb[4], *secondDeriv = sdb + 2;
    for (int dist = -2; dist < 2; dist++) {
        int derivS = Abs(s[dist - 1] - (s[dist] << 1) + s[dist + 1]);
        int derivT = Abs(t[dist - 1] - (t[dist] << 1) + t[dist + 1]);
        secondDeriv[dist] = (derivS + derivT + 1) >> 1;
    }
    if (secondDeriv[-2] > sideThr || secondDeriv[1] > sideThr) return 0;
    if (maxWidthPos == 1) return 1;
    int sideThr2 = sideThr >> 2;
    if (secondDeriv[-2] > sideThr2 || secondDeriv[1] > sideThr2) return 1;
    if (secondDeriv[-1] + secondDeriv[0] > qThr * 4) return 1;
    int sideThr3 = sideThr >> 3;
    if (secondDeriv[-2] > sideThr3 || secondDeriv[1] > sideThr3) return 2;
    if (secondDeriv[-1] + secondDeriv[0] > qThr * 3) return 2;
    int endThr = (sideThr * 3) >> 4;
    int derivS, derivT;
    if (maxWidthNeg > 2) {
        derivS = Abs(s[-1] - s[-4] - 3 * (s[-1] - s[-2]));
        derivT = Abs(t[-1] - t[-4] - 3 * (t[-1] - t[-2]));
        if (((derivS + derivT + 1) >> 1) > endThr) return 2;
    }
    derivS = Abs(s[0] - s[3] - 3 * (s[0] - s[1]));
    derivT = Abs(t[0] - t[3] - 3 * (t[0] - t[1]));
    if (((derivS + derivT + 1) >> 1) > endThr) return 2;
    if (maxWidthPos == 3) return 3;
    int transition = (secondDeriv[-1] + secondDeriv[0]) << 4;
    int prevDist = 3;
    for (int dist = 4; dist <= maxWidthPos; dist += 2) {
        int qThr4 = qThr * av2_q_first[dist - 4];
        int endThr4 = (sideThr * dist) >> 4;
        if (transition > qThr4) return prevDist;
        int dist2 = Min(7, dist);
        if (maxWidthNeg >= dist2) {
            derivS = Abs(s[-1] - s[-dist2 - 1] - dist2 * (s[-1] - s[-2]));
            derivT = Abs(t[-1] - t[-dist2 - 1] - dist2 * (t[-1] - t[-2]));
            if (((derivS + derivT + 1) >> 1) > endThr4) return prevDist;
        }
        derivS = Abs(s[0] - s[dist2] - dist2 * (s[0] - s[1]));
        derivT = Abs(t[0] - t[dist2] - dist2 * (t[0] - t[1]));
        if (((derivS + derivT + 1) >> 1) > endThr4) return prevDist;
        prevDist = dist;
    }
    return maxWidthPos;
}

static void lvl_q_side(int lvl, int *qThr, int *side)
{
    *qThr = (int)(Round2(get_q(lvl, 0), 3) >> 6);
    int qInd = Clip3(0, 296 - 1, lvl - 24 * (BitDepth - 8));
    *side = Max(av2_side_thresholds[qInd] + (1 << (12 - BitDepth)), 0) >> (13 - BitDepth);
}

static int q_clamped(int qindex, int delta)
{
    if (qindex == 0 && delta <= 0) return 0;
    return Clip3(1, MaxQ, qindex + delta);
}

static void adaptive_strength(int row, int col, int plane, int pass, int *qThr, int *side)
{
    int segment = plane == 0 ? SegmentIds(row, col) : ChromaSegmentIds(row, col);
    int qindex = plane == 0 ? W16(MI_LumaQIndex, row, col) : W16(MI_ChromaQIndex, row, col);
    int i = plane == 0 ? pass : plane + 1;
    CurrentQIndex = qindex;
    int qindex2 = get_qindex(0, segment);
    int delta = 0;
    if (plane == 1) delta = I32(AV2D_DeltaQUAc) + SEQF(BaseUVAcDeltaQ);
    if (plane == 2) delta = I32(AV2D_DeltaQVAc) + SEQF(BaseUVAcDeltaQ);
    int qc = q_clamped(qindex2, delta);
    int lvl = qc + 8 * I32(AV2D_DfDeltaQ + i * 4);
    lvl_q_side(lvl, qThr, side);
}

static void filt_max_size(int pass, int isTxEdge, int *txSz, int subPuSize, int *isSubPuEdge)
{
    *isSubPuEdge = 1;
    const uint8_t *dim = pass == 0 ? av2_tx_width : av2_tx_height;
    if (dim[*txSz] < dim[subPuSize])
        *isSubPuEdge = 0;
    else if (!isTxEdge && dim[*txSz] == 8)
        *txSz = 0;
    else if (!isTxEdge && dim[*txSz] == 16 && dim[subPuSize] == 16)
        *txSz = 1;
    else
        *txSz = subPuSize;
}

static void edge_filter(int plane, int pass, int row, int col)
{
    int sbShift = av2_mi_width_log2[SbSize];
    int sbX = col >> sbShift, sbY = row >> sbShift;
    if (I32(AV2D_use_bru) && BruModes(sbY << sbShift, sbX << sbShift) != BRU_ACTIVE) return;
    int subX = plane ? SubX : 0, subY = plane ? SubY : 0;
    int dx = pass == 0, dy = pass == 1;
    int x = col * 4, y = row * 4;
    int tileVertEdge = pass == 0 && W16(MI_MiColStartGrid, row, col) == col;
    int tileHorzEdge = pass == 1 && W16(MI_MiRowStartGrid, row, col) == row;
    int horz64Edge = pass == 1 && (y % 64) == 0;
    int sbEdge = horz64Edge || tileVertEdge;
    if (SEQF(disable_loopfilters_across_tiles) && (tileVertEdge || tileHorzEdge)) return;
    if ((pass == 0 && x == 0) || (pass == 1 && y == 0)) return;
    int xP = x >> subX, yP = y >> subY;
    int prevRow = row - (dy << subY), prevCol = col - (dx << subX);
    int pt = plane > 0;
    int isSubPuEdge = I32(AV2D_allow_df_sub_pu) &&
                      (W16(MI_SubPuColBase + pt * 2, row, col) != W16(MI_SubPuColBase + pt * 2, prevRow, prevCol) ||
                       W16(MI_SubPuRowBase + pt * 2, row, col) != W16(MI_SubPuRowBase + pt * 2, prevRow, prevCol));
    int subPuSize = SubPuSize(pt, row, col);
    int currLossless = LosslessArray(pt ? ChromaSegmentIds(row, col) : SegmentIds(row, col));
    int prevLossless = LosslessArray(pt ? ChromaSegmentIds(prevRow, prevCol) : SegmentIds(prevRow, prevCol));
    int MiSize = MiSizes(pt, row, col);
    int baseRow = W16(MI_MiRowBase + pt * 2, row, col);
    int baseCol = W16(MI_MiColBase + pt * 2, row, col);
    int baseY = (baseRow * 4) >> subY, baseX = (baseCol * 4) >> subX;
    int txSz = DeblockingTxSizes(plane, row >> subY, col >> subX);
    int prevSubPuSize = SubPuSize(pt, prevRow, prevCol);
    int prevTxSz = DeblockingTxSizes(plane, prevRow >> subY, prevCol >> subX);
    int txColBase = W16(MI_TxColBase + pt * 2, row >> subY, col >> subX);
    int txRowBase = W16(MI_TxRowBase + pt * 2, row >> subY, col >> subX);
    int prevTxColBase = W16(MI_TxColBase + pt * 2, prevRow >> subY, prevCol >> subX);
    int prevTxRowBase = W16(MI_TxRowBase + pt * 2, prevRow >> subY, prevCol >> subX);
    if (plane > 0) {
        row = baseRow + av2_num_4x4_blocks_high[MiSize] - 1;
        col = baseCol + av2_num_4x4_blocks_wide[MiSize] - 1;
    }
    int skip = Skips(row, col);
    if (plane > 0 && (RegionTypes(row, col) == 0 || (I32(AV2D_FrameIsIntra) && SEQF(enable_sdp)))) skip = 0;
    int xR = xP - baseX, yR = yP - baseY;
    int isBlockEdge = (pass == 0 && xR == 0) || (pass == 1 && yR == 0);
    int isTxEdge = txColBase != prevTxColBase || txRowBase != prevTxRowBase;
    if (isSubPuEdge) {
        int unused;
        filt_max_size(pass, isTxEdge, &txSz, subPuSize, &isSubPuEdge);
        filt_max_size(pass, isTxEdge, &prevTxSz, prevSubPuSize, &unused);
        if (isBlockEdge) isSubPuEdge = 0;
    }
    int currQ, currSide, prevQ, prevSide;
    adaptive_strength(row, col, plane, pass, &currQ, &currSide);
    adaptive_strength(prevRow, prevCol, plane, pass, &prevQ, &prevSide);
    int applyFilter;
    if (!isTxEdge && !isSubPuEdge)
        applyFilter = 0;
    else if (!(currQ != 0 && currSide != 0) && !(prevQ != 0 && prevSide != 0))
        applyFilter = 0;
    else if (isBlockEdge || !skip || isSubPuEdge)
        applyFilter = 1;
    else
        applyFilter = 0;
    if (!applyFilter) return;
    int filterSize = pass == 0 ? Min(av2_tx_width[prevTxSz], av2_tx_width[txSz])
                               : Min(av2_tx_height[prevTxSz], av2_tx_height[txSz]);
    int planeWidth = MiCols * 4 >> subX, planeHeight = MiRows * 4 >> subY;
    if (plane == 0) {
        if (xP + dx * 16 > planeWidth || yP + dy * 16 > planeHeight) filterSize = Min(filterSize, 16);
    } else {
        if (xP + dx * 8 > planeWidth || yP + dy * 8 > planeHeight) filterSize = Min(filterSize, 8);
    }
    int qThr = (currQ && prevQ) ? (currQ + prevQ + 1) >> 1 : Max(currQ, prevQ);
    int side = (currSide && prevSide) ? (currSide + prevSide + 1) >> 1 : Max(currSide, prevSide);
    if (isSubPuEdge && !isTxEdge) {
        qThr >>= 3;
        side >>= 3;
    }
    if (prevLossless && currLossless) return;
    int maxWidthPos, maxWidthNeg;
    filter_maximum_width(plane, filterSize, sbEdge, &maxWidthPos, &maxWidthNeg);
    int width = filter_choice(xP, yP, plane, qThr, side, dx, dy, maxWidthNeg, maxWidthPos, 4);
    if (width == 0) return;
    for (int i = 0; i < 4; i++)
        sample_filtering(xP + dy * i, yP + dx * i, plane, qThr, dx, dy, Min(width, maxWidthNeg),
                         Min(width, maxWidthPos), prevLossless, currLossless);
}

static void ref_deblock(void)
{
    for (int plane = 0; plane < NumPlanes; plane++)
        for (int pass = 0; pass < 2; pass++)
            if (I32(AV2D_apply_deblocking_filter + (plane == 0 ? pass : plane + 1) * 4)) {
                int rowStep = plane == 0 ? 1 : 1 << SubY;
                int colStep = plane == 0 ? 1 : 1 << SubX;
                for (int row = 0; row < MiRows; row += rowStep)
                    for (int col = 0; col < MiCols; col += colStep) edge_filter(plane, pass, row, col);
            }
}

static int is_vert_tile_edge(int x, int subX)
{
    int col = (x << subX) >> 2;
    for (int t = 0; t < I32(AV2D_TileCols); t++)
        if (col == I32(AV2D_MiColStarts + t * 4)) return 1;
    return 0;
}
static int is_horz_tile_edge(int y, int subY)
{
    int row = (y << subY) >> 2;
    for (int t = 0; t < I32(AV2D_TileRows); t++)
        if (row == I32(AV2D_MiRowStarts + t * 4)) return 1;
    return 0;
}

static void ref_tip_deblock(void)
{
    int tipSize = (SEQF(enable_tip_refinemv) && I32(AV2D_TipInterpFilter) == 2) ? 8 : 16;
    for (int plane = 0; plane < NumPlanes; plane++) {
        int base = I32(AV2D_base_q_idx);
        if (plane == 1) base += I32(AV2D_DeltaQUAc) + SEQF(BaseUVAcDeltaQ);
        if (plane == 2) base += I32(AV2D_DeltaQVAc) + SEQF(BaseUVAcDeltaQ);
        int qThr, side;
        lvl_q_side(base, &qThr, &side);
        int subX = plane ? SubX : 0, subY = plane ? SubY : 0;
        int sw = tipSize >> subX, sh = tipSize >> subY;
        int h = MiRows * 4 >> subY, w = MiCols * 4 >> subX;
        int dis = SEQF(disable_loopfilters_across_tiles);
        for (int y = 0; y < h; y += 4)
            for (int x = 0; x < w; x += sw)
                if (x > 0) {
                    int vte = is_vert_tile_edge(x, subX), mp, mn;
                    filter_maximum_width(plane, sw, vte, &mp, &mn);
                    if (!dis || !vte) {
                        int width = filter_choice(x, y, plane, qThr, side, 1, 0, mn, mp, 4);
                        if (width > 0)
                            for (int i = 0; i < 4; i++)
                                sample_filtering(x, y + i, plane, qThr, 1, 0, Min(width, mn), Min(width, mp), 0, 0);
                    }
                }
        for (int x = 0; x < w; x += 4)
            for (int y = 0; y < h; y += sh)
                if (y > 0) {
                    int hte = is_horz_tile_edge(y, subY);
                    if (!dis || !hte) {
                        int h64 = ((y << subY) % 64) == 0, mp, mn;
                        filter_maximum_width(plane, sh, h64, &mp, &mn);
                        int width = filter_choice(x, y, plane, qThr, side, 0, 1, mn, mp, 4);
                        if (width > 0)
                            for (int i = 0; i < 4; i++)
                                sample_filtering(x + i, y, plane, qThr, 0, 1, Min(width, mn), Min(width, mp), 0, 0);
                    }
                }
    }
}

/* ============================================================= 7.18 */
static const int Cdef_Uv_Dir[2][2][8] = {{{0, 1, 2, 3, 4, 5, 6, 7}, {1, 2, 2, 2, 3, 4, 6, 0}},
                                         {{7, 0, 2, 4, 5, 6, 6, 6}, {0, 1, 2, 3, 4, 5, 6, 7}}};
static const int Cdef_Directions[8][2][2] = {
    {{-1, 1}, {-2, 2}}, {{0, 1}, {-1, 2}}, {{0, 1}, {0, 2}}, {{0, 1}, {1, 2}},
    {{1, 1}, {2, 2}},   {{1, 0}, {2, 1}},  {{1, 0}, {2, 0}}, {{1, 0}, {2, -1}}};
static const int Div_Table[9] = {0, 840, 420, 280, 210, 168, 140, 120, 105};
static const int Cdef_Pri_Taps[2][2] = {{4, 2}, {3, 3}};
static const int Cdef_Sec_Taps[2][2] = {{2, 1}, {2, 1}};

static int cMiRowStart, cMiRowEnd, cMiColStart, cMiColEnd;
static int is_inside_filter_region(int r, int c)
{
    if (SEQF(disable_loopfilters_across_tiles))
        return c >= cMiColStart && c < cMiColEnd && r >= cMiRowStart && r < cMiRowEnd;
    return c >= 0 && c < MiCols && r >= 0 && r < MiRows;
}

static void cdef_direction(int r, int c, int *yDir, int *var)
{
    long long cost[8] = {0};
    int partial[8][15];
    memset(partial, 0, sizeof partial);
    long long bestCost = 0;
    *yDir = 0;
    int x0 = c << 2, y0 = r << 2;
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) {
            int x = (S(CurrFrame, 0, y0 + i, x0 + j) >> (BitDepth - 8)) - 128;
            partial[0][i + j] += x;
            partial[1][i + j / 2] += x;
            partial[2][i] += x;
            partial[3][3 + i - j / 2] += x;
            partial[4][7 + i - j] += x;
            partial[5][3 - i / 2 + j] += x;
            partial[6][j] += x;
            partial[7][i / 2 + j] += x;
        }
    for (int i = 0; i < 8; i++) {
        cost[2] += partial[2][i] * partial[2][i];
        cost[6] += partial[6][i] * partial[6][i];
    }
    cost[2] *= Div_Table[8];
    cost[6] *= Div_Table[8];
    for (int i = 0; i < 7; i++) {
        cost[0] += (long long)(partial[0][i] * partial[0][i] + partial[0][14 - i] * partial[0][14 - i]) * Div_Table[i + 1];
        cost[4] += (long long)(partial[4][i] * partial[4][i] + partial[4][14 - i] * partial[4][14 - i]) * Div_Table[i + 1];
    }
    cost[0] += (long long)partial[0][7] * partial[0][7] * Div_Table[8];
    cost[4] += (long long)partial[4][7] * partial[4][7] * Div_Table[8];
    for (int i = 1; i < 8; i += 2) {
        for (int j = 0; j < 4 + 1; j++) cost[i] += partial[i][3 + j] * partial[i][3 + j];
        cost[i] *= Div_Table[8];
        for (int j = 0; j < 4 - 1; j++)
            cost[i] += (long long)(partial[i][j] * partial[i][j] + partial[i][10 - j] * partial[i][10 - j]) * Div_Table[2 * j + 2];
    }
    for (int i = 0; i < 8; i++)
        if (cost[i] > bestCost) {
            bestCost = cost[i];
            *yDir = i;
        }
    *var = (int)((bestCost - cost[(*yDir + 4) & 7]) >> 10);
}

static int constrain(int diff, int threshold, int damping)
{
    if (!threshold) return 0;
    int dampingAdj = Max(0, damping - FloorLog2((unsigned)threshold));
    int sign = diff < 0 ? -1 : 1;
    return sign * Clip3(0, Abs(diff), threshold - (Abs(diff) >> dampingAdj));
}

static int CdefAvailable;
static int cdef_get_at(int plane, int x0, int y0, int i, int j, int dir, int k, int sign, int subX, int subY)
{
    int y = y0 + i + sign * Cdef_Directions[dir][k][0];
    int x = x0 + j + sign * Cdef_Directions[dir][k][1];
    int candidateR = (y << subY) >> 2, candidateC = (x << subX) >> 2;
    if (is_inside_filter_region(candidateR, candidateC)) {
        CdefAvailable = 1;
        return S(CurrFrame, plane, y, x);
    }
    CdefAvailable = 0;
    return 0;
}

static void cdef_filter(int plane, int r, int c, int priStr, int secStr, int damping, int dir)
{
    int coeffShift = BitDepth - 8;
    cMiColStart = W16(MI_MiColStartGrid, r, c);
    cMiRowStart = W16(MI_MiRowStartGrid, r, c);
    cMiColEnd = W16(MI_MiColEndGrid, r, c);
    cMiRowEnd = W16(MI_MiRowEndGrid, r, c);
    int subX = plane > 0 ? SubX : 0, subY = plane > 0 ? SubY : 0;
    int x0 = (c * 4) >> subX, y0 = (r * 4) >> subY;
    int w = 8 >> subX, h = 8 >> subY;
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int sum = 0;
            int x = S(CurrFrame, plane, y0 + i, x0 + j);
            int max = x, min = x;
            for (int k = 0; k < 2; k++)
                for (int sign = -1; sign <= 1; sign += 2) {
                    int p = cdef_get_at(plane, x0, y0, i, j, dir, k, sign, subX, subY);
                    if (CdefAvailable) {
                        sum += Cdef_Pri_Taps[(priStr >> coeffShift) & 1][k] * constrain(p - x, priStr, damping);
                        max = Max(p, max);
                        min = Min(p, min);
                    }
                    for (int dirOff = -2; dirOff <= 2; dirOff += 4) {
                        int s = cdef_get_at(plane, x0, y0, i, j, (dir + dirOff) & 7, k, sign, subX, subY);
                        if (CdefAvailable) {
                            sum += Cdef_Sec_Taps[(priStr >> coeffShift) & 1][k] * constrain(s - x, secStr, damping);
                            max = Max(s, max);
                            min = Min(s, min);
                        }
                    }
                }
            S(CdefFrame, plane, y0 + i, x0 + j) = Clip3(min, max, x + ((8 + sum - (sum < 0)) >> 4));
        }
}

static void cdef_block(int r, int c, int idx)
{
    int startY = r * 4, endY = startY + 8, startX = c * 4, endX = startX + 8;
    for (int y = startY; y < endY; y++)
        for (int x = startX; x < endX; x++) S(CdefFrame, 0, y, x) = S(CurrFrame, 0, y, x);
    if (NumPlanes > 1) {
        startY >>= SubY;
        endY >>= SubY;
        startX >>= SubX;
        endX >>= SubX;
        for (int y = startY; y < endY; y++)
            for (int x = startX; x < endX; x++) {
                S(CdefFrame, 1, y, x) = S(CurrFrame, 1, y, x);
                S(CdefFrame, 2, y, x) = S(CurrFrame, 2, y, x);
            }
    }
    if (idx == -1) return;
    int coeffShift = BitDepth - 8;
    int skip;
    if (I32(AV2D_cdef_on_skip_txfm_frame_enable) == 0)
        skip = Skips(r, c) && Skips(r + 1, c) && Skips(r, c + 1) && Skips(r + 1, c + 1);
    else
        skip = 0;
    int skipChroma = 0;
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 2; j++) {
            skip |= LosslessArray(SegmentIds(r + i, c + j));
            if (NumPlanes > 1) skipChroma |= LosslessArray(ChromaSegmentIds(r + i, c + j));
        }
    int yDir = 0, var = 0;
    if (skip) return;
    cdef_direction(r, c, &yDir, &var);
    int priStr = U8(AV2D_cdef_y_pri_strength + idx) << coeffShift;
    int secStr = U8(AV2D_cdef_y_sec_strength + idx) << coeffShift;
    int dir = priStr == 0 ? 0 : yDir;
    int varStr = (var >> 6) ? Min(FloorLog2((unsigned)(var >> 6)), 12) : 0;
    priStr = var ? (priStr * (4 + varStr) + 8) >> 4 : 0;
    int damping = I32(AV2D_CdefDamping) + coeffShift;
    cdef_filter(0, r, c, priStr, secStr, damping, dir);
    if (NumPlanes == 1 || skipChroma) return;
    priStr = U8(AV2D_cdef_uv_pri_strength + idx) << coeffShift;
    secStr = U8(AV2D_cdef_uv_sec_strength + idx) << coeffShift;
    dir = priStr == 0 ? 0 : Cdef_Uv_Dir[SubX][SubY][yDir];
    damping = I32(AV2D_CdefDamping) + coeffShift - 1;
    cdef_filter(1, r, c, priStr, secStr, damping, dir);
    cdef_filter(2, r, c, priStr, secStr, damping, dir);
}

static void ref_cdef(void)
{
    for (int r = 0; r < MiRows; r += 2)
        for (int c = 0; c < MiCols; c += 2) {
            int idx = (int8_t)cdef_idx_arr[(r >> 4) * I32(AV2D_cdef_stride) + (c >> 4)];
            cdef_block(r, c, idx);
        }
}

/* ============================================================= 7.19 */
static const int Ccso_Pos[7][2] = {{-1, 0}, {0, -1}, {-1, -1}, {-1, 1}, {-1, -2}, {1, -2}, {0, 2}};
static int LumaStartX, LumaStartY, LumaEndX, LumaEndY, LumaStripeStartY, LumaStripeEndY;
static int get_ccso_luma(int x, int y)
{
    return S(CurrFrame, 0, Clip3(LumaStartY, LumaEndY, y), Clip3(LumaStartX, LumaEndX, x));
}
static int ccso_score(int diff, int quantStep, int edgeClassifier)
{
    if (diff > quantStep && edgeClassifier == 0) return 2;
    if (diff < -quantStep) return 0;
    return 1;
}

static void ref_ccso_plane(int plane)
{
    const uint8_t *P = ctx + AV2D_ccso + plane * CCSOP_SIZE;
    int subX = plane ? SubX : 0, subY = plane ? SubY : 0;
    int L2 = I32(AV2D_CcsoLumaSizeLog2);
    int shiftY = L2 - subY, shiftX = L2 - subX;
    int blkH = 1 << shiftY, blkW = 1 << shiftX;
    int planeWidth = MiCols * 4 >> subX, planeHeight = MiRows * 4 >> subY;
    int maxBandLog2 = P[CCSOP_ccso_max_band_log2];
    int extFilter = P[CCSOP_ccso_ext_filter];
    int quantStep = av2_ccso_quant_sz[P[CCSOP_ccso_scale_idx] * 4 + P[CCSOP_ccso_quant_idx]];
    int dy = Ccso_Pos[extFilter][0], dx = Ccso_Pos[extFilter][1];
    int cstride = (MIS >> 4) + 1;
    const uint8_t *blks = ccso_blks + (size_t)plane * cstride * ((MIR >> 4) + 1);
    const int16_t *off = (const int16_t *)(P + CCSOP_CcsoFilterOffset);
    for (int y = 0; y < planeHeight; y += blkH)
        for (int x = 0; x < planeWidth; x += blkW) {
            int useCcso = blks[(y >> shiftY) * cstride + (x >> shiftX)];
            int sbBlkW = (av2_num_4x4_blocks_wide[SbSize] * 4) >> subX;
            int sbBlkH = (av2_num_4x4_blocks_high[SbSize] * 4) >> subY;
            for (int y2 = y; y2 < Min(planeHeight, y + blkH); y2 += sbBlkH)
                for (int x2 = x; x2 < Min(planeWidth, x + blkW); x2 += sbBlkW) {
                    if (!(useCcso && BruModes(y2 >> (2 - subY), x2 >> (2 - subX)) == BRU_ACTIVE)) continue;
                    int shift = BitDepth - maxBandLog2;
                    for (int y3 = y2; y3 < Min(planeHeight, y2 + sbBlkH); y3++)
                        for (int x3 = x2; x3 < Min(planeWidth, x2 + sbBlkW); x3++) {
                            int yLuma = y3 << subY, xLuma = x3 << subX;
                            int row = yLuma >> 2, col = xLuma >> 2;
                            int s = plane > 0 ? ChromaSegmentIds(row, col) : SegmentIds(row, col);
                            if (LosslessArray(s)) continue;
                            int miColStart = 0, miRowStart = 0, miColEnd = MiCols, miRowEnd = MiRows;
                            if (SEQF(disable_loopfilters_across_tiles)) {
                                miColStart = W16(MI_MiColStartGrid, row, col);
                                miColEnd = W16(MI_MiColEndGrid, row, col);
                                miRowStart = W16(MI_MiRowStartGrid, row, col);
                                miRowEnd = W16(MI_MiRowEndGrid, row, col);
                            }
                            LumaStartX = miColStart * 4;
                            LumaStartY = miRowStart * 4;
                            LumaEndX = miColEnd * 4 - 1;
                            LumaEndY = miRowEnd * 4 - 1;
                            int cv = get_ccso_luma(xLuma, yLuma);
                            int band = cv >> shift, cls0 = 0, cls1 = 0;
                            if (!P[CCSOP_ccso_bo_only]) {
                                cls0 = ccso_score(get_ccso_luma(xLuma + dx, yLuma + dy) - cv, quantStep, P[CCSOP_ccso_edge_clf]);
                                cls1 = ccso_score(get_ccso_luma(xLuma - dx, yLuma - dy) - cv, quantStep, P[CCSOP_ccso_edge_clf]);
                            }
                            S(CdefFrame, plane, y3, x3) = Clip3(0, (1 << BitDepth) - 1,
                                                                S(CdefFrame, plane, y3, x3) + off[band * 9 + cls0 * 3 + cls1]);
                        }
                }
        }
}

static void ref_ccso(void)
{
    for (int plane = 0; plane < NumPlanes; plane++)
        if (ctx[AV2D_ccso + plane * CCSOP_SIZE + CCSOP_ccso_planes]) ref_ccso_plane(plane);
}

/* ============================================================= 7.20 */
static int lMiColStart, lMiColEnd, lMiRowStart, lMiRowEnd, BlockStartX, BlockEndX;

static int get_source_sample(int plane, int x, int y)
{
    int subX = plane == 0 ? 0 : SubX, subY = plane == 0 ? 0 : SubY;
    x = Clip3(LumaStartX >> subX, LumaEndX >> subX, x);
    y = Clip3(LumaStartY >> subY, LumaEndY >> subY, y);
    int stripeStartY = LumaStripeStartY >> subY, stripeEndY = LumaStripeEndY >> subY;
    if (y < stripeStartY) {
        y = Max(stripeStartY - 2, y);
        return S(CurrFrame, plane, y, x);
    } else if (y > stripeEndY) {
        y = Min(stripeEndY + 2, y);
        return S(CurrFrame, plane, y, x);
    }
    return S(CdefFrame, plane, y, x);
}

static const int Wiener_Ns_Config_Y[32][3] = {
    {1, 0, 0},   {-1, 0, 0},   {0, 1, 1},   {0, -1, 1},  {2, 0, 2},   {-2, 0, 2},  {0, 2, 3},
    {0, -2, 3},  {1, 1, 4},    {-1, -1, 4}, {-1, 1, 5},  {1, -1, 5},  {2, 1, 6},   {-2, -1, 6},
    {2, -1, 7},  {-2, 1, 7},   {1, 2, 8},   {-1, -2, 8}, {1, -2, 9},  {-1, 2, 9},  {3, 0, 10},
    {-3, 0, 10}, {0, 3, 11},   {0, -3, 11}, {4, 0, 12},  {-4, 0, 12}, {0, 4, 13},  {0, -4, 13},
    {3, 3, 14},  {-3, -3, 14}, {3, -3, 15}, {-3, 3, 15}};
static const int Wiener_Ns_Config_Uv[12][3] = {{1, 0, 0},  {-1, 0, 0},  {0, 1, 1},  {0, -1, 1},
                                               {1, 1, 2},  {-1, -1, 2}, {-1, 1, 3}, {1, -1, 3},
                                               {2, 0, 4},  {-2, 0, 4},  {0, 2, 5},  {0, -2, 5}};
static const int Wiener_Filters_420[2][2][2] = {{{1, 1}, {1, 1}}, {{2, 0}, {2, 0}}};

static int get_luma_sample(int x, int y)
{
    int subX = SubX, subY = SubY;
    int lastY = MiRows * 4 - 1 - subY, lastX = LumaEndX - subX;
    x = x * (1 << subX);
    y = y * (1 << subY);
    y = Clip3(0, lastY, y);
    x = Clip3(LumaStartX, lastX, x);
    int filterIdx = SEQF(cfl_ds_filter_index);
    if (filterIdx == 3) filterIdx = 0;
    if (subX && subY && filterIdx <= 1) {
        int t = 0;
        for (int dy = 0; dy < 2; dy++)
            for (int dx = 0; dx < 2; dx++) t += Wiener_Filters_420[filterIdx][dy][dx] * get_source_sample(0, x + dx, y + dy);
        return t >> 2;
    }
    return get_source_sample(0, x, y);
}

static int FilterClass[64][64];

static void ns_wiener(int plane, int unitRow, int unitCol, int x, int y, int w, int h)
{
    int nTaps = plane == 0 ? 32 : 12;
    const int(*config)[3] = plane == 0 ? Wiener_Ns_Config_Y : Wiener_Ns_Config_Uv;
    int ffo = I32(AV2D_frame_filters_on + plane * 4);
    const int16_t *unit =
        (const int16_t *)(lr_arr[plane] + ((size_t)unitRow * I32(AV2D_lr_stride + plane * 4) + unitCol) * LRU_SIZE + LRU_LrWienerNs);
    for (int r = 0; r < h; r++)
        for (int c = 0; c < w; c++) {
            int m = get_source_sample(plane, x + c, y + r);
            long long s = (long long)m << 7;
            int subcls = 0;
            if (plane == 0 && ffo && I32(AV2D_NumFilterClasses) > 1) {
                int cls = FilterClass[(y + r) >> 2][(x + c) >> 2];
                subcls = (int)T_sub_classify2[I32(AV2D_SubclassLookup) * 256 + cls];
            }
            for (int i = 0; i < nTaps; i++) {
                int dy = config[i][0], dx = config[i][1], idx = config[i][2];
                int diff = get_source_sample(plane, x + c + dx, y + r + dy) - m;
                int coeff = ffo ? I16(AV2D_FrameLrWienerNs + ((plane * 16 + subcls) * 18 + idx) * 2) : unit[idx];
                s += (long long)diff * coeff;
            }
            if (plane > 0) {
                int mLuma = get_luma_sample(x + c, y + r);
                for (int i = 0; i < nTaps; i++) {
                    int coeff = ffo ? I16(AV2D_FrameLrWienerNs + ((plane * 16 + 0) * 18 + i + 6) * 2) : unit[i + 6];
                    if (coeff != 0) {
                        int dy = config[i][0], dx = config[i][1];
                        int lumaDiff = get_luma_sample(x + c + dx, y + r + dy) - mLuma;
                        s += (long long)lumaDiff * coeff;
                    }
                }
            }
            S(LrFrame, plane, y + r, x + c) = Clip3(0, (1 << BitDepth) - 1, (int)Round2(s, 7));
        }
}

static const int Pc_Wiener_Config[25][2] = {
    {1, 0},  {-1, 0}, {0, 1},  {0, -1}, {2, 0},  {-2, 0}, {0, 2},   {0, -2}, {1, 1},
    {-1, -1}, {-1, 1}, {1, -1}, {2, 1},  {-2, -1}, {2, -1}, {-2, 1}, {1, 2},  {-1, -2},
    {1, -2}, {-1, 2}, {3, 0},  {-3, 0}, {0, 3},  {0, -3}, {0, 0}};
static const int Pc_Wiener_Normalizer[5] = {0, 3739, 3273, 3074, 7};
static const int Mode_Weights[4][3] = {{-527, 15325, 321}, {26436, -17705, 17905}, {366, -147, -194}, {202, -267, -179}};
static const int Mode_Offsets[4] = {-547, -21565, -573, -680};

static int get_tx_skip(int x, int y)
{
    x = Min(BlockEndX, x);
    x = Max(BlockStartX, x);
    y = Clip3(LumaStripeStartY, LumaStripeEndY, y);
    y = Clip3(lMiRowStart * 4, lMiRowEnd * 4 - 1, y);
    return LrTxSkip(y >> 2, x >> 2);
}
static void get_features(int x, int y, int f[4], int *skip)
{
    x = Min(BlockEndX + 2, x);
    int m = get_source_sample(0, x, y);
    int up = get_source_sample(0, x, y - 1), down = get_source_sample(0, x, y + 1);
    int vert = up - 2 * m + down;
    int upright = get_source_sample(0, x + 1, y - 1), downleft = get_source_sample(0, x - 1, y + 1);
    int antiDiag = upright - 2 * m + downleft;
    int downright = get_source_sample(0, x + 1, y + 1), upleft = get_source_sample(0, x - 1, y - 1);
    int diag = upleft - 2 * m + downright;
    f[0] = 0;
    f[1] = Abs(vert);
    f[2] = Abs(antiDiag);
    f[3] = Abs(diag);
    *skip = get_tx_skip(x, y);
}
static long long get_qval_given_tskip(int qindex, long long tskip, int i)
{
    long long qstep = get_q(qindex, 0);
    int qstepShift = 3 + 10;
    qstep = Round2(qstep, BitDepth - 8);
    int diffShift = qstepShift - 8;
    long long prod = Round2(tskip * qstep, 8);
    long long qval = Mode_Weights[i][0] * (tskip << diffShift) + Mode_Weights[i][1] * qstep + Mode_Weights[i][2] * prod;
    return 255 * (Mode_Offsets[i] + Round2Signed(qval, qstepShift));
}
static int get_filter_set_index(int q) { return q < 130 ? 0 : q < 190 ? 1 : q < 220 ? 2 : 3; }

static void pc_wiener(int x, int y, int w, int h, int skipFilter)
{
    BlockStartX = (x >> 6) << 6;
    BlockEndX = Min(lMiColEnd * 4 - 1, BlockStartX + 63);
    int qindex = I32(AV2D_base_q_idx);
    int index = get_filter_set_index(qindex);
    long long f[4] = {0};
    long long s = 0;
    for (int dy = -1; dy <= 4; dy++)
        for (int dx = -1; dx <= 4; dx++) {
            int tf[4], skip;
            get_features(x + dx, y + dy, tf, &skip);
            for (int i = 0; i < 4; i++) f[i] += tf[i];
            s += skip;
        }
    long long nf[4];
    for (int i = 0; i < 4; i++) nf[i] = Round2(f[i] * Pc_Wiener_Normalizer[i], BitDepth - 8);
    long long ns = s * Pc_Wiener_Normalizer[4];
    int lutInput = 0;
    for (int i = 0; i < 4; i++) {
        long long qval = Round2Signed(nf[i] + get_qval_given_tskip(qindex, ns, i), 14);
        qval = ClipLL(0, 255, qval) >> 5;
        lutInput += (int)qval << (3 * (3 - i));
    }
    int cls = (int)T_lut_to_class[lutInput];
    if (skipFilter) {
        FilterClass[y >> 2][x >> 2] = cls;
        return;
    }
    int filt = (int)T_sub_classify[index * 256 + cls];
    for (int r2 = 0; r2 < h; r2++)
        for (int c2 = 0; c2 < w; c2++) {
            int m = get_source_sample(0, x + c2, y + r2);
            long long sum = (long long)m << 7;
            for (int i = 0; i < 25; i++) {
                int coeff = av2_pc_wiener_filters[(index * 64 + filt) * 13 + (i >> 1)];
                sum += (long long)get_source_sample(0, x + c2 + Pc_Wiener_Config[i][1], y + r2 + Pc_Wiener_Config[i][0]) * coeff;
            }
            S(LrFrame, 0, y + r2, x + c2) = Clip3(0, (1 << BitDepth) - 1, (int)Round2(sum, 7));
        }
}

static const int Gdf_Coords[18][2] = {{6, 0}, {5, 0}, {4, 0}, {3, 0}, {2, 1}, {2, 0}, {2, -1}, {1, 2}, {1, 1},
                                      {1, 0}, {1, -1}, {1, -2}, {0, 6}, {0, 5}, {0, 4}, {0, 3}, {0, 2}, {0, 1}};
static int grad_sum(int grad[6][6], int i, int j, int down, int across)
{
    int t = 0;
    for (int i2 = 0; i2 < down; i2++)
        for (int j2 = 0; j2 < across; j2++) t += grad[i + i2][j + j2];
    return t;
}
static int get_gdf_sample(int x, int y) { return get_source_sample(0, x, y); }

static void apply_gdf_filter(int x, int y, int qpIdx, int refDstIdx, int w, int h)
{
    int grad[4][6][6];
    for (int i = 0; i < h + 2; i++)
        for (int j = 0; j < w + 2; j++)
            for (int d = 0; d < 4; d++) {
                int dx, dy;
                if (d == 0) dx = 0, dy = 1;
                else if (d == 1) dx = 1, dy = 0;
                else if (d == 2) dx = 1, dy = 1;
                else dx = 1, dy = -1;
                int a = get_gdf_sample(x - 1 + j - dx, y - 1 + i - dy);
                int b = get_gdf_sample(x - 1 + j, y - 1 + i);
                int c = get_gdf_sample(x - 1 + j + dx, y - 1 + i + dy);
                grad[d][i][j] = Abs(b * 2 - a - c);
            }
    int gdfCls[2][2];
    for (int i = (h >> 1) - 1; i >= 0; i--)
        for (int j = 0; j < w >> 1; j++) {
            int str[4];
            for (int d = 0; d < 4; d++) str[d] = grad_sum(grad[d], i * 2, j * 2, 4, 4);
            int cls = str[0] > str[1] ? 0 : 1;
            cls |= str[2] > str[3] ? 0 : 2;
            gdfCls[i][j] = cls;
        }
    int scale = refDstIdx == 0 ? 8 : 5;
    for (int i = 0; i < h; i++) {
        int y2 = i + y;
        for (int j = 0; j < w; j++) {
            int x2 = x + j;
            int cls = gdfCls[i >> 1][j >> 1];
            long long gdfIdx[3] = {0, 0, 0};
            for (int k = 0; k < 22; k++) {
                int alpha = (int)T_gdf_alpha[((refDstIdx * 6 + qpIdx) * 22 + k) * 4 + cls];
                int comb;
                if (k < 18) {
                    int dy = Gdf_Coords[k][0], dx = Gdf_Coords[k][1];
                    int sample2 = get_gdf_sample(x2, y2);
                    int sample3 = get_gdf_sample(x2 - dx, y2 - dy);
                    int sample4 = get_gdf_sample(x2 + dx, y2 + dy);
                    int above = Clip3(-alpha, alpha, (sample3 - sample2) * (1 << (10 - Min(10, BitDepth))));
                    int below = Clip3(-alpha, alpha, (sample4 - sample2) * (1 << (10 - Min(10, BitDepth))));
                    comb = Clip3(-512, 511, above + below);
                } else {
                    int d = k - 18;
                    int v = grad_sum(grad[d], (i >> 1) << 1, (j >> 1) << 1, 4, 4);
                    v = BitDepth == 8 ? v >> 2 : v >> 4;
                    comb = Min(v, alpha);
                }
                for (int idx = 0; idx < 3; idx++)
                    gdfIdx[idx] += (long long)comb * T_gdf_weight[(((refDstIdx * 6 + qpIdx) * 3 + idx) * 22 + k) * 4 + cls];
            }
            int pos = 0;
            for (int idx = 0; idx < 3; idx++) {
                long long v = Round2Signed((gdfIdx[idx] + T_gdf_bias[(refDstIdx * 6 + qpIdx) * 3 + idx]) * scale, 15);
                pos = pos * scale * 2 + (int)ClipLL(-scale, scale - 1, v) + scale;
            }
            int err = refDstIdx == 0 ? (int)T_gdf_intra_err[qpIdx * 4096 + pos]
                                     : (int)T_gdf_inter_err[((refDstIdx - 1) * 6 + qpIdx) * 1000 + pos];
            S(LrFrame, 0, y2, x2) = Clip3(0, (1 << BitDepth) - 1,
                                          S(LrFrame, 0, y2, x2) + (int)Round2Signed((long long)err * I32(AV2D_GdfPixScale), 12 - BitDepth));
        }
    }
}

static int count_units_in_frame(int unitSize, int frameSize) { return Max((frameSize + (unitSize >> 1)) / unitSize, 1); }

static void loop_restore_block(int plane, int row, int col)
{
    int frt = I32(AV2D_FrameRestorationType + plane * 4);
    int unitSize = frt == RESTORE_NONE ? 512 : I32(AV2D_LoopRestorationSize + plane * 4);
    int subX = plane ? SubX : 0, subY = plane ? SubY : 0;
    if (plane == 0 && LosslessArray(SegmentIds(row, col))) return;
    if (plane > 0 && LosslessArray(ChromaSegmentIds(row, col))) return;
    int x = col * 4 >> subX, y = row * 4 >> subY;
    lMiColStart = W16(MI_MiColStartGrid, row, col);
    lMiColEnd = W16(MI_MiColEndGrid, row, col);
    lMiRowStart = W16(MI_MiRowStartGrid, row, col);
    lMiRowEnd = W16(MI_MiRowEndGrid, row, col);
    int lrRowOffset = (lMiRowStart * 4 >> subY) / unitSize;
    int lrColOffset = (lMiColStart * 4 >> subX) / unitSize;
    int sbShift = av2_mi_width_log2[SbSize];
    int stripeRow = Min(lMiRowEnd - 1, ((row + 2) >> 4) << 4);
    if (I32(AV2D_use_bru) && BruModes((stripeRow >> sbShift) << sbShift, (col >> sbShift) << sbShift) != BRU_ACTIVE) return;
    col -= lMiColStart;
    row -= lMiRowStart;
    int miCols = lMiColEnd - lMiColStart, miRows = lMiRowEnd - lMiRowStart;
    int lumaY = row * 4;
    int stripeNum = (lumaY + 8) / 64;
    int unitRows = count_units_in_frame(unitSize, miRows * 4 >> subY);
    int unitCols = count_units_in_frame(unitSize, miCols * 4 >> subX);
    int unitRow = lrRowOffset + Min(unitRows - 1, ((row * 4 + 8) >> subY) / unitSize);
    int unitCol = lrColOffset + Min(unitCols - 1, (col * 4 >> subX) / unitSize);
    int w = 4 >> subX, h = 4 >> subY;
    int unclippedStripeStartY = lMiRowStart * 4 + stripeNum * 64 - 8;
    int unclippedStripeEndY = unclippedStripeStartY + 64;
    if (SEQF(disable_loopfilters_across_tiles)) {
        LumaStartX = lMiColStart * 4;
        LumaEndX = lMiColEnd * 4 - 1;
        LumaStartY = lMiRowStart * 4;
        LumaEndY = lMiRowEnd * 4 - 1;
    } else {
        LumaStartX = 0;
        LumaEndX = MiCols * 4 - 1;
        LumaStartY = 0;
        LumaEndY = MiRows * 4 - 1;
    }
    LumaStripeStartY = Max(LumaStartY, unclippedStripeStartY);
    LumaStripeEndY = Min(LumaEndY, unclippedStripeEndY - 1);
    int rType = frt == RESTORE_NONE
                    ? RESTORE_NONE
                    : lr_arr[plane][((size_t)unitRow * I32(AV2D_lr_stride + plane * 4) + unitCol) * LRU_SIZE + LRU_LrType];
    if (rType == RESTORE_WIENER_NONSEP) {
        if (I32(AV2D_frame_filters_on + plane * 4) && plane == 0 && I32(AV2D_NumFilterClasses) > 1)
            pc_wiener(x, y, w, h, 1);
        ns_wiener(plane, unitRow, unitCol, x, y, w, h);
    } else if (rType == RESTORE_PC_WIENER) {
        pc_wiener(x, y, w, h, 0);
    }
    int GdfBlkSize = I32(AV2D_GdfBlkSize);
    if (plane == 0 && I32(AV2D_gdf_frame_enable) &&
        (I32(AV2D_gdf_per_block) == 0 || gdf_blks[(stripeRow * 4 / GdfBlkSize) * I32(AV2D_gdf_stride) + x / GdfBlkSize])) {
        int qpBase = I32(AV2D_FrameIsIntra) ? 85 : 110;
        int qpDiff = I32(AV2D_base_q_idx) - qpBase - 24 * (BitDepth - 8);
        int qpIdx = Clip3(0, 2, (qpDiff - 37) / 25) + I32(AV2D_gdf_pic_qc_idx);
        int refDstIdx;
        if (I32(AV2D_FrameIsIntra)) {
            refDstIdx = 0;
        } else {
            int maxDist = 0;
            for (int i = 0; i < Min(I32(AV2D_NumTotalRefs), 2); i++)
                if (I32(AV2D_OrderHints + i * 4) != -1) maxDist = Max(Abs(I32(AV2D_FrameDistance + i * 4)), maxDist);
            refDstIdx = maxDist == 0 ? 5 : maxDist < 2 ? 1 : maxDist < 3 ? 2 : maxDist < 6 ? 3 : maxDist < 11 ? 4 : 5;
        }
        apply_gdf_filter(x, y, qpIdx, refDstIdx, 4, 4);
    }
}

static void ref_lr(void)
{
    frame_copy(&LrFrame, &CdefFrame);
    if (!I32(AV2D_UsesLr) && !I32(AV2D_gdf_frame_enable)) return;
    for (int plane = 0; plane < NumPlanes; plane++)
        for (int y = 0; y < MiRows * 4; y += 4)
            for (int x = 0; x < MiCols * 4; x += 4)
                if (I32(AV2D_FrameRestorationType + plane * 4) != RESTORE_NONE || (plane == 0 && I32(AV2D_gdf_frame_enable)))
                    loop_restore_block(plane, y >> 2, x >> 2);
}

/* =========================================================== 7.21.7 */
typedef struct {
    int apply_grain, chroma_scaling_from_luma, num_y_points, num_cb_points, num_cr_points;
    int grain_scaling_minus_8, ar_coeff_lag, ar_coeff_shift_minus_6, grain_scale_shift;
    int overlap_flag, clip_to_restricted_range, fg_mc_identity, film_grain_block_size;
    int cb_mult, cb_luma_mult, cr_mult, cr_luma_mult, grain_seed, cb_offset, cr_offset;
    int point_y_value[16], point_y_scaling[16], point_cb_value[16], point_cb_scaling[16];
    int point_cr_value[16], point_cr_scaling[16];
    int ar_coeffs_y[24], ar_coeffs_cb[25], ar_coeffs_cr[25];
} Grain;

static Grain G;
static int RandomRegister, GrainMin, GrainMax;
static int LumaGrain[73][82], CbGrain[73][82], CrGrain[73][82];
static int ScalingLut[3][256];

static int get_random_number(int bits)
{
    int r = RandomRegister;
    int bit = ((r >> 0) ^ (r >> 1) ^ (r >> 3) ^ (r >> 12)) & 1;
    r = (r >> 1) | (bit << 15);
    int result = (r >> (16 - bits)) & ((1 << bits) - 1);
    RandomRegister = r;
    return result;
}

static void generate_grain(int subX, int subY, int bitDepth)
{
    int shift = 12 - bitDepth + G.grain_scale_shift;
    for (int y = 0; y < 73; y++)
        for (int x = 0; x < 82; x++) {
            int g = G.num_y_points > 0 ? av_gaussian_sequence[get_random_number(11)] : 0;
            LumaGrain[y][x] = (int)Round2(g, shift);
        }
    shift = G.ar_coeff_shift_minus_6 + 6;
    for (int y = 3; y < 73; y++)
        for (int x = 3; x < 82 - 3; x++) {
            int s = 0, pos = 0;
            for (int deltaRow = -G.ar_coeff_lag; deltaRow <= 0; deltaRow++) {
                for (int deltaCol = -G.ar_coeff_lag; deltaCol <= G.ar_coeff_lag; deltaCol++) {
                    if (deltaRow == 0 && deltaCol == 0) break;
                    s += LumaGrain[y + deltaRow][x + deltaCol] * G.ar_coeffs_y[pos];
                    pos++;
                }
            }
            LumaGrain[y][x] = Clip3(GrainMin, GrainMax, LumaGrain[y][x] + (int)Round2(s, shift));
        }
    int chromaW = subX ? 44 : 82, chromaH = subY ? 38 : 73;
    shift = 12 - bitDepth + G.grain_scale_shift;
    RandomRegister = G.grain_seed ^ 0xb524;
    for (int y = 0; y < chromaH; y++)
        for (int x = 0; x < chromaW; x++) {
            int g = (G.num_cb_points > 0 || G.chroma_scaling_from_luma) ? av_gaussian_sequence[get_random_number(11)] : 0;
            CbGrain[y][x] = (int)Round2(g, shift);
        }
    RandomRegister = G.grain_seed ^ 0x49d8;
    for (int y = 0; y < chromaH; y++)
        for (int x = 0; x < chromaW; x++) {
            int g = (G.num_cr_points > 0 || G.chroma_scaling_from_luma) ? av_gaussian_sequence[get_random_number(11)] : 0;
            CrGrain[y][x] = (int)Round2(g, shift);
        }
    shift = G.ar_coeff_shift_minus_6 + 6;
    for (int y = 3; y < chromaH; y++)
        for (int x = 3; x < chromaW - 3; x++) {
            int s0 = 0, s1 = 0, pos = 0;
            for (int deltaRow = -G.ar_coeff_lag; deltaRow <= 0; deltaRow++) {
                for (int deltaCol = -G.ar_coeff_lag; deltaCol <= G.ar_coeff_lag; deltaCol++) {
                    int c0 = G.ar_coeffs_cb[pos], c1 = G.ar_coeffs_cr[pos];
                    if (deltaRow == 0 && deltaCol == 0) {
                        if (G.num_y_points > 0) {
                            int luma = 0;
                            int lumaX = ((x - 3) << subX) + 3, lumaY = ((y - 3) << subY) + 3;
                            for (int i = 0; i <= subY; i++)
                                for (int j = 0; j <= subX; j++) luma += LumaGrain[lumaY + i][lumaX + j];
                            luma = (int)Round2(luma, subX + subY);
                            s0 += luma * c0;
                            s1 += luma * c1;
                        }
                        break;
                    }
                    s0 += CbGrain[y + deltaRow][x + deltaCol] * c0;
                    s1 += CrGrain[y + deltaRow][x + deltaCol] * c1;
                    pos++;
                }
            }
            CbGrain[y][x] = Clip3(GrainMin, GrainMax, CbGrain[y][x] + (int)Round2(s0, shift));
            CrGrain[y][x] = Clip3(GrainMin, GrainMax, CrGrain[y][x] + (int)Round2(s1, shift));
        }
}

static int get_x(int plane, int i)
{
    if (plane == 0 || G.chroma_scaling_from_luma) return G.point_y_value[i];
    return plane == 1 ? G.point_cb_value[i] : G.point_cr_value[i];
}
static int get_y(int plane, int i)
{
    if (plane == 0 || G.chroma_scaling_from_luma) return G.point_y_scaling[i];
    return plane == 1 ? G.point_cb_scaling[i] : G.point_cr_scaling[i];
}
static void scaling_lookup_init(int numPlanes)
{
    for (int plane = 0; plane < numPlanes; plane++) {
        int numPoints = (plane == 0 || G.chroma_scaling_from_luma) ? G.num_y_points
                        : plane == 1                             ? G.num_cb_points
                                                                 : G.num_cr_points;
        if (numPoints == 0) {
            for (int x = 0; x < 256; x++) ScalingLut[plane][x] = 0;
            continue;
        }
        for (int x = 0; x < get_x(plane, 0); x++) ScalingLut[plane][x] = get_y(plane, 0);
        for (int i = 0; i < numPoints - 1; i++) {
            int deltaY = get_y(plane, i + 1) - get_y(plane, i);
            int deltaX = get_x(plane, i + 1) - get_x(plane, i);
            int delta = deltaY * ((65536 + (deltaX >> 1)) / deltaX);
            for (int x = 0; x < deltaX; x++) ScalingLut[plane][get_x(plane, i) + x] = get_y(plane, i) + ((x * delta + 32768) >> 16);
        }
        for (int x = get_x(plane, numPoints - 1); x < 256; x++) ScalingLut[plane][x] = get_y(plane, numPoints - 1);
    }
}
static int scale_lut(int plane, int index, int bitDepth)
{
    int shift = bitDepth - 8, x = index >> shift, rem = index - (x << shift);
    if (x == 255) return ScalingLut[plane][x];
    int start = ScalingLut[plane][x], end = ScalingLut[plane][x + 1];
    return start + (int)Round2((end - start) * rem, shift);
}

/* Out arrays: [plane][y][x] with row stride OST */
enum { OST = 256, OSH = 192 };
static int OutY[OSH][OST], OutU[OSH][OST], OutV[OSH][OST];
static int noiseStripe[16][3][34][OST + 64];
static int noiseImage[3][OSH][OST];

static void add_noise(int w, int h, int subX, int subY, int bitDepth, int numPlanes)
{
    int lumaSize = G.film_grain_block_size ? 32 : 16;
    int lumaNum = 0;
    for (int y = 0; y < (h + 1) / 2; y += (lumaSize >> 1)) {
        RandomRegister = G.grain_seed;
        int lumaRand = y >> 3;
        RandomRegister ^= ((lumaRand * 37 + 178) & 255) << 8;
        RandomRegister ^= ((lumaRand * 173 + 105) & 255);
        for (int x = 0; x < (w + 1) / 2; x += (lumaSize >> 1)) {
            int offsetY = get_random_number(9) * (3 - G.film_grain_block_size) >> 6;
            get_random_number(1);
            get_random_number(1);
            get_random_number(1);
            int offsetX = get_random_number(9) * (3 - G.film_grain_block_size) >> 6;
            get_random_number(1);
            get_random_number(1);
            get_random_number(1);
            for (int plane = 0; plane < numPlanes; plane++) {
                int planeSubX = plane > 0 ? subX : 0, planeSubY = plane > 0 ? subY : 0;
                int planeOffsetX = planeSubX ? 6 + offsetX : 9 + offsetX * 2;
                int planeOffsetY = planeSubY ? 6 + offsetY : 9 + offsetY * 2;
                for (int i = 0; i < (lumaSize + 2) >> planeSubY; i++)
                    for (int j = 0; j < (lumaSize + 2) >> planeSubX; j++) {
                        int g = plane == 0   ? LumaGrain[planeOffsetY + i][planeOffsetX + j]
                                : plane == 1 ? CbGrain[planeOffsetY + i][planeOffsetX + j]
                                             : CrGrain[planeOffsetY + i][planeOffsetX + j];
                        if (planeSubX == 0) {
                            if (j < 2 && G.overlap_flag && x > 0) {
                                int old = noiseStripe[lumaNum][plane][i][x * 2 + j];
                                g = j == 0 ? old * 27 + g * 17 : old * 17 + g * 27;
                                g = Clip3(GrainMin, GrainMax, (int)Round2(g, 5));
                            }
                            noiseStripe[lumaNum][plane][i][x * 2 + j] = g;
                        } else {
                            if (j == 0 && G.overlap_flag && x > 0) {
                                int old = noiseStripe[lumaNum][plane][i][x + j];
                                g = old * 23 + g * 22;
                                g = Clip3(GrainMin, GrainMax, (int)Round2(g, 5));
                            }
                            noiseStripe[lumaNum][plane][i][x + j] = g;
                        }
                    }
            }
        }
        lumaNum++;
    }
    for (int plane = 0; plane < numPlanes; plane++) {
        int planeSubX = plane > 0 ? subX : 0, planeSubY = plane > 0 ? subY : 0;
        for (int y = 0; y < ((h + planeSubY) >> planeSubY); y++) {
            int ln = y >> (4 + G.film_grain_block_size - planeSubY);
            int i = y - (ln << (4 + G.film_grain_block_size - planeSubY));
            for (int x = 0; x < ((w + planeSubX) >> planeSubX); x++) {
                int g = noiseStripe[ln][plane][i][x];
                if (planeSubY == 0) {
                    if (i < 2 && ln > 0 && G.overlap_flag) {
                        int old = noiseStripe[ln - 1][plane][i + lumaSize][x];
                        g = i == 0 ? old * 27 + g * 17 : old * 17 + g * 27;
                        g = Clip3(GrainMin, GrainMax, (int)Round2(g, 5));
                    }
                } else {
                    if (i < 1 && ln > 0 && G.overlap_flag) {
                        int old = noiseStripe[ln - 1][plane][i + (lumaSize >> 1)][x];
                        g = old * 23 + g * 22;
                        g = Clip3(GrainMin, GrainMax, (int)Round2(g, 5));
                    }
                }
                noiseImage[plane][y][x] = g;
            }
        }
    }
    int minValue, maxLuma, maxChroma;
    if (G.clip_to_restricted_range) {
        minValue = 16 << (bitDepth - 8);
        maxLuma = 235 << (bitDepth - 8);
        maxChroma = G.fg_mc_identity ? maxLuma : 240 << (bitDepth - 8);
    } else {
        minValue = 0;
        maxLuma = (256 << (bitDepth - 8)) - 1;
        maxChroma = maxLuma;
    }
    int ScalingShift = G.grain_scaling_minus_8 + 8;
    if (numPlanes > 1)
        for (int y = 0; y < ((h + subY) >> subY); y++)
            for (int x = 0; x < ((w + subX) >> subX); x++) {
                int lumaX = x << subX, lumaY = y << subY, lumaNextX = Min(lumaX + 1, w - 1);
                int averageLuma = subX ? (int)Round2(OutY[lumaY][lumaX] + OutY[lumaY][lumaNextX], 1) : OutY[lumaY][lumaX];
                if (G.num_cb_points > 0 || G.chroma_scaling_from_luma) {
                    int orig = OutU[y][x], merged;
                    if (G.chroma_scaling_from_luma)
                        merged = averageLuma;
                    else {
                        int combined = averageLuma * (G.cb_luma_mult - 128) + orig * (G.cb_mult - 128);
                        merged = Clip3(0, (1 << bitDepth) - 1, (combined >> 6) + ((G.cb_offset - 256) * (1 << (bitDepth - 8))));
                    }
                    int noise = (int)Round2((long long)scale_lut(1, merged, bitDepth) * noiseImage[1][y][x], ScalingShift);
                    OutU[y][x] = Clip3(minValue, maxChroma, orig + noise);
                }
                if (G.num_cr_points > 0 || G.chroma_scaling_from_luma) {
                    int orig = OutV[y][x], merged;
                    if (G.chroma_scaling_from_luma)
                        merged = averageLuma;
                    else {
                        int combined = averageLuma * (G.cr_luma_mult - 128) + orig * (G.cr_mult - 128);
                        merged = Clip3(0, (1 << bitDepth) - 1, (combined >> 6) + ((G.cr_offset - 256) * (1 << (bitDepth - 8))));
                    }
                    int noise = (int)Round2((long long)scale_lut(2, merged, bitDepth) * noiseImage[2][y][x], ScalingShift);
                    OutV[y][x] = Clip3(minValue, maxChroma, orig + noise);
                }
            }
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int orig = OutY[y][x];
            int noise = (int)Round2((long long)scale_lut(0, orig, bitDepth) * noiseImage[0][y][x], ScalingShift);
            if (G.num_y_points > 0) OutY[y][x] = Clip3(minValue, maxLuma, orig + noise);
        }
}

static void ref_film_grain(int w, int h, int subX, int subY, int bitDepth, int numPlanes)
{
    RandomRegister = G.grain_seed;
    GrainMin = -(1 << (bitDepth - 1));
    GrainMax = (1 << (bitDepth - 1)) - 1;
    generate_grain(subX, subY, bitDepth);
    scaling_lookup_init(numPlanes);
    add_noise(w, h, subX, subY, bitDepth, numPlanes);
}

/* ======================================================== test driver */
static int tx_index(int w, int h)
{
    for (int t = 0; t < 25; t++)
        if (av2_tx_width[t] == w && av2_tx_height[t] == h) return t;
    return -1;
}
static int bsize_index(int w4, int h4)
{
    for (int b = 0; b < 29; b++)
        if (av2_num_4x4_blocks_wide[b] == w4 && av2_num_4x4_blocks_high[b] == h4) return b;
    return -1;
}

static int tileColStart[3], tileRowStart[3];

static void set16(int off, int r, int c, int v) { *(uint16_t *)(MIP(r, c) + off) = (uint16_t)v; }

/* A transform size (in 4x4 units) tiling a w4 x h4 area. */
static void pick_tx(int w4, int h4, int *tw4, int *th4)
{
    for (;;) {
        int a = 1 << rr(0, 4), b = 1 << rr(0, 4);
        if (a <= w4 && b <= h4 && tx_index(a * 4, b * 4) >= 0) {
            *tw4 = a;
            *th4 = b;
            return;
        }
    }
}

static void set_block(int r0, int c0, int w4, int h4)
{
    int bs = bsize_index(w4, h4);
    int skip = rnd() & 1, seg = rr(0, 7), cseg = rnd() & 1 ? seg : rr(0, 7);
    int lq = rr(0, MaxQ), cq = rnd() & 1 ? lq : rr(0, MaxQ), region = rnd() & 1;
    /* sub-PU grid: n4 x n4 units, independently offset from the block and
       transform grids so every filt_max_size branch occurs */
    int subpu = (rnd() % 3 == 0) && w4 >= 2 && h4 >= 2;
    int sn4 = (w4 >= 4 && h4 >= 4 && (rnd() & 1)) ? 4 : 2;
    int soffr = rr(0, sn4 - 1), soffc = rr(0, sn4 - 1);
    int stx = tx_index(sn4 * 4, sn4 * 4);
    int tw4, th4, ctw4, cth4;
    pick_tx(w4, h4, &tw4, &th4);
    int cw4 = Max(1, w4 >> 1), ch4 = Max(1, h4 >> 1);
    pick_tx(cw4, ch4, &ctw4, &cth4);
    int tx = tx_index(tw4 * 4, th4 * 4), ctx_ = tx_index(ctw4 * 4, cth4 * 4);
    for (int r = r0; r < r0 + h4 && r < MIR; r++)
        for (int c = c0; c < c0 + w4 && c < MIS; c++) {
            uint8_t *m = MIP(r, c);
            m[MI_MiSizes] = m[MI_MiSizes + 1] = (uint8_t)bs;
            set16(MI_MiRowBase, r, c, r0);
            set16(MI_MiRowBase + 2, r, c, r0);
            set16(MI_MiColBase, r, c, c0);
            set16(MI_MiColBase + 2, r, c, c0);
            m[MI_Skips] = (uint8_t)skip;
            m[MI_SegmentIds] = (uint8_t)seg;
            m[MI_ChromaSegmentIds] = (uint8_t)cseg;
            set16(MI_LumaQIndex, r, c, lq);
            set16(MI_ChromaQIndex, r, c, cq);
            m[MI_RegionTypes] = (uint8_t)region;
            m[MI_LrTxSkip] = (uint8_t)(rnd() & 1);
            if (subpu) {
                int sr = r0 + (r - r0 + soffr) / sn4, sc = c0 + (c - c0 + soffc) / sn4;
                for (int pt = 0; pt < 2; pt++) {
                    set16(MI_SubPuRowBase + pt * 2, r, c, sr);
                    set16(MI_SubPuColBase + pt * 2, r, c, sc);
                    m[MI_SubPuSize + pt] = (uint8_t)stx;
                }
            } else {
                for (int pt = 0; pt < 2; pt++) {
                    set16(MI_SubPuRowBase + pt * 2, r, c, r0);
                    set16(MI_SubPuColBase + pt * 2, r, c, c0);
                    m[MI_SubPuSize + pt] = av2_max_tx_size_rect[bs];
                }
            }
            int tr = r0 + (r - r0) / th4 * th4, tc = c0 + (c - c0) / tw4 * tw4;
            m[MI_DeblockingTxSizes] = (uint8_t)tx;
            set16(MI_TxRowBase, r, c, tr);
            set16(MI_TxColBase, r, c, tc);
        }
    /* chroma transform information at chroma 4x4 positions */
    int cr0 = r0 >> 1, cc0 = c0 >> 1;
    for (int r = cr0; r < cr0 + ch4; r++)
        for (int c = cc0; c < cc0 + cw4; c++) {
            uint8_t *m = MIP(r, c);
            m[MI_DeblockingTxSizes + 1] = m[MI_DeblockingTxSizes + 2] = (uint8_t)ctx_;
            set16(MI_TxRowBase + 2, r, c, cr0 + (r - cr0) / cth4 * cth4);
            set16(MI_TxColBase + 2, r, c, cc0 + (c - cc0) / ctw4 * ctw4);
        }
}

static void gen_part(int r, int c, int n4)
{
    if (r >= MIR || c >= MIS) return;
    int k = rnd() % 4;
    if (n4 == 1 || (n4 <= 16 && k == 0)) {
        set_block(r, c, n4, n4);
    } else if (k == 1 && n4 >= 2) {
        set_block(r, c, n4, n4 / 2);
        set_block(r + n4 / 2, c, n4, n4 / 2);
    } else if (k == 2 && n4 >= 2) {
        set_block(r, c, n4 / 2, n4);
        set_block(r, c + n4 / 2, n4 / 2, n4);
    } else {
        int h = n4 / 2;
        gen_part(r, c, h);
        gen_part(r, c + h, h);
        gen_part(r + h, c, h);
        gen_part(r + h, c + h, h);
    }
}

static void gen_layout(int useBru)
{
    memset(mi_base, 0, (size_t)MIS * MIR * MI_SIZE_BYTES);
    for (int r = 0; r < MIR; r += 16)
        for (int c = 0; c < MIS; c += 16) gen_part(r, c, 16);
    for (int r = 0; r < MIR; r++)
        for (int c = 0; c < MIS; c++) {
            int tc = c >= tileColStart[1] && tileColStart[1] < MiCols ? 1 : 0;
            int tr = r >= tileRowStart[1] && tileRowStart[1] < MiRows ? 1 : 0;
            set16(MI_MiColStartGrid, r, c, tileColStart[tc]);
            set16(MI_MiColEndGrid, r, c, tileColStart[tc + 1]);
            set16(MI_MiRowStartGrid, r, c, tileRowStart[tr]);
            set16(MI_MiRowEndGrid, r, c, tileRowStart[tr + 1]);
        }
    for (int r = 0; r < MIR; r += 16)
        for (int c = 0; c < MIS; c += 16) {
            int mode = useBru ? rr(0, 2) : BRU_ACTIVE;
            if (useBru && rnd() & 1) mode = BRU_ACTIVE;
            for (int i = 0; i < 16; i++)
                for (int j = 0; j < 16; j++) MIP(r + i, c + j)[MI_BruModes] = (uint8_t)mode;
        }
}

/* asm planes <-> reference frames */
static uint16_t *asm_plane(int plane) { return *(uint16_t **)(fr_rec + FR_y + plane * 8); }
static int asm_stride(int plane) { return (plane ? *(int32_t *)(fr_rec + FR_stride_uv) : *(int32_t *)(fr_rec + FR_stride_y)) / 2; }

static void gen_pixels(void)
{
    int pixmax = (1 << BitDepth) - 1;
    for (int plane = 0; plane < 3; plane++) {
        uint16_t *p = asm_plane(plane);
        int st = asm_stride(plane);
        int w = plane ? PW / 2 : PW, h = plane ? PH / 2 : PH;
        int amp = rr(1, 24) << (BitDepth - 8), noise = rr(0, 6) << (BitDepth - 8);
        int base = rr(32, 200) << (BitDepth - 8);
        int dc[64][64];
        for (int i = 0; i < 64; i++)
            for (int j = 0; j < 64; j++) dc[i][j] = rr(-amp, amp);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                int v = base + dc[(y >> 3) & 63][(x >> 3) & 63] + rr(-noise, noise) + ((x + y) & 15);
                if (rnd() % 997 == 0) v = rr(0, pixmax);
                p[(size_t)y * st + x] = (uint16_t)Clip3(0, pixmax, v);
            }
    }
}

static void load_curr(void)
{
    for (int plane = 0; plane < 3; plane++) {
        int w = plane ? PW / 2 : PW, h = plane ? PH / 2 : PH;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) S(CurrFrame, plane, y, x) = asm_plane(plane)[(size_t)y * asm_stride(plane) + x];
    }
}

static int compare(const Frame *ref, const char *what)
{
    int bad = 0;
    for (int plane = 0; plane < NumPlanes && !bad; plane++)
        for (int y = 0; y < planeH(plane) && !bad; y++)
            for (int x = 0; x < planeW(plane); x++) {
                int a = asm_plane(plane)[(size_t)y * asm_stride(plane) + x], e = S(*ref, plane, y, x);
                if (a != e) {
                    CHECK(0, "%s: bd %d plane %d (%d,%d): asm %d ref %d", what, BitDepth, plane, x, y, a, e);
                    bad = 1;
                    break;
                }
            }
    return bad;
}

static void setup(int bd, int mono)
{
    memset(ctx, 0, AV2D_SIZE);
    BitDepth = bd;
    NumPlanes = mono ? 1 : 3;
    SubX = SubY = 1;
    MaxQ = bd == 8 ? 255 : 303;
    SbSize = BLOCK_64X64;
    MiCols = 2 * rr(8, 20);
    MiRows = 2 * rr(8, 17);
    SEQF(BitDepth) = bd;
    SEQF(MaxQ) = MaxQ;
    SEQF(NumPlanes) = NumPlanes;
    SEQF(SubsamplingX) = SubX;
    SEQF(SubsamplingY) = SubY;
    SEQF(BaseUVAcDeltaQ) = rr(-8, 8);
    SEQF(enable_sdp) = rnd() & 1;
    SEQF(disable_loopfilters_across_tiles) = rnd() & 1;
    SEQF(enable_tip_refinemv) = rnd() & 1;
    SEQF(cfl_ds_filter_index) = rr(0, 3);
    I32(AV2D_plane_w) = PW;
    I32(AV2D_plane_h) = PH;
    I32(AV2D_mi_stride) = MIS;
    I32(AV2D_mi_rows_alloc) = MIR;
    I32(AV2D_mf_stride) = MIS / 2;
    I32(AV2D_MiCols) = MiCols;
    I32(AV2D_MiRows) = MiRows;
    I32(AV2D_SbSize) = SbSize;
    PTR(AV2D_cur) = fr_rec;
    PTR(AV2D_mi) = mi_base;
    PTR(AV2D_cdef_idx) = cdef_idx_arr;
    PTR(AV2D_GdfBlks) = gdf_blks;
    PTR(AV2D_CcsoBlks) = ccso_blks;
    for (int p = 0; p < 3; p++) PTR(AV2D_lr + p * 8) = lr_arr[p];
    static uint16_t *gout[3], *lines;
    static long lines_bytes;
    for (int p = 0; p < 3; p++) {
        if (!gout[p]) gout[p] = alloc_plane(p ? (size_t)PW * PH / 2 : (size_t)PW * PH * 2);
        *(uint16_t **)(ctx + AV2D_grain_out + p * 8) = gout[p];
    }
    if (!lines) {
        lines_bytes = av2_post_work_bytes(PW, PH, MIS);
        lines = alloc_plane((size_t)lines_bytes);
    }
    PTR(AV2D_post_lines) = (uint8_t *)lines;
    *(int64_t *)(ctx + AV2D_post_lines_bytes) = lines_bytes;
    /* frame record planes and their plane buffer (a BRU run moves the
       record onto the reference's buffer: re-seat both every run) */
    static uint16_t *frp[3];
    for (int p = 0; p < 3; p++) {
        if (!frp[p]) frp[p] = alloc_plane(p ? (size_t)PW * PH / 2 : (size_t)PW * PH * 2);
        *(uint16_t **)(fr_rec + FR_y + p * 8) = frp[p];
        *(uint16_t **)(fr_fb + FB_y + p * 8) = frp[p];
    }
    *(uint8_t **)(fr_rec + FR_fb) = fr_fb;
    *(int32_t *)(fr_fb + FB_refs) = 1;
    *(int32_t *)(ref_fb + FB_refs) = 1;
    *(int32_t *)(fr_rec + FR_stride_y) = PW * 2;
    *(int32_t *)(fr_rec + FR_stride_uv) = PW;
    *(uint8_t **)(fr_rec + FR_mf) = mf_arr;
    /* one or two tiles per direction, split at a superblock boundary */
    int split = MiCols > 16 && (rnd() & 1) ? 16 : 0;
    tileColStart[0] = 0;
    tileColStart[1] = split ? split : MiCols;
    tileColStart[2] = MiCols;
    int tcols = split ? 2 : 1;
    split = MiRows > 16 && (rnd() & 1) ? 16 : 0;
    tileRowStart[0] = 0;
    tileRowStart[1] = split ? split : MiRows;
    tileRowStart[2] = MiRows;
    int trows = split ? 2 : 1;
    I32(AV2D_TileCols) = tcols;
    I32(AV2D_TileRows) = trows;
    for (int i = 0; i <= 2; i++) {
        I32(AV2D_MiColStarts + i * 4) = tileColStart[i];
        I32(AV2D_MiRowStarts + i * 4) = tileRowStart[i];
    }
    int useBru = rnd() % 3 == 0;
    I32(AV2D_use_bru) = useBru;
    gen_layout(useBru);
    /* quantizer / segmentation state */
    I32(AV2D_base_q_idx) = rr(0, MaxQ);
    I32(AV2D_DeltaQUAc) = rr(-10, 10);
    I32(AV2D_DeltaQVAc) = rr(-10, 10);
    I32(AV2D_delta_q_present) = rnd() & 1;
    I32(AV2D_segmentation_enabled) = rnd() & 1;
    for (int s = 0; s < 8; s++) {
        U8(AV2D_FeatureEnabled + s * 3) = (uint8_t)(rnd() & 1);
        I16(AV2D_FeatureData + s * 3 * 2) = (int16_t)rr(-60, 60);
        U8(AV2D_LosslessArray + s) = (uint8_t)(rnd() % 6 == 0);
    }
    for (int i = 0; i < 4; i++) {
        I32(AV2D_apply_deblocking_filter + i * 4) = rnd() % 4 != 0;
        I32(AV2D_DfDeltaQ + i * 4) = rr(-6, 6);
    }
    I32(AV2D_allow_df_sub_pu) = rnd() & 1;
    I32(AV2D_FrameIsIntra) = rnd() & 1;
    I32(AV2D_TipInterpFilter) = rr(0, 2);
    gen_pixels();
    load_curr();
}

static void filters_off(void)
{
    I32(AV2D_cdef_frame_enable) = 0;
    for (int p = 0; p < 3; p++) ctx[AV2D_ccso + p * CCSOP_SIZE + CCSOP_ccso_planes] = 0;
    I32(AV2D_UsesLr) = 0;
    I32(AV2D_gdf_frame_enable) = 0;
    for (int p = 0; p < 3; p++) I32(AV2D_FrameRestorationType + p * 4) = RESTORE_NONE;
}

static void cdef_params(void)
{
    I32(AV2D_cdef_frame_enable) = 1;
    I32(AV2D_CdefDamping) = rr(3, 6);
    int n = rr(1, 8);
    I32(AV2D_cdef_on_skip_txfm_frame_enable) = rnd() & 1;
    static const int sec[4] = {0, 1, 2, 4};
    for (int i = 0; i < n; i++) {
        U8(AV2D_cdef_y_pri_strength + i) = (uint8_t)(rnd() % 4 ? rr(0, 15) : 0);
        U8(AV2D_cdef_y_sec_strength + i) = (uint8_t)sec[rr(0, 3)];
        U8(AV2D_cdef_uv_pri_strength + i) = (uint8_t)(rnd() % 4 ? rr(0, 15) : 0);
        U8(AV2D_cdef_uv_sec_strength + i) = (uint8_t)sec[rr(0, 3)];
    }
    I32(AV2D_cdef_stride) = (MIS >> 4) + 1;
    for (int i = 0; i < ((MIS >> 4) + 1) * ((MIR >> 4) + 1); i++) cdef_idx_arr[i] = (uint8_t)(rnd() % 5 == 0 ? -1 : rr(0, n - 1));
}

static void ccso_params(void)
{
    I32(AV2D_CcsoLumaSizeLog2) = rr(6, 8);
    int nb = ((MIS >> 4) + 1) * ((MIR >> 4) + 1) * 3;
    for (int i = 0; i < nb; i++) ccso_blks[i] = (uint8_t)(rnd() % 4 != 0);
    for (int p = 0; p < NumPlanes; p++) {
        uint8_t *P = ctx + AV2D_ccso + p * CCSOP_SIZE;
        P[CCSOP_ccso_planes] = (uint8_t)(rnd() % 4 != 0);
        P[CCSOP_ccso_scale_idx] = (uint8_t)rr(0, 3);
        P[CCSOP_ccso_quant_idx] = (uint8_t)rr(0, 3);
        P[CCSOP_ccso_bo_only] = (uint8_t)(rnd() % 3 == 0);
        P[CCSOP_ccso_ext_filter] = (uint8_t)rr(0, 6);
        P[CCSOP_ccso_max_band_log2] = (uint8_t)rr(0, 6);
        P[CCSOP_ccso_edge_clf] = (uint8_t)(rnd() & 1);
        int16_t *o = (int16_t *)(P + CCSOP_CcsoFilterOffset);
        for (int i = 0; i < 64 * 9; i++) o[i] = (int16_t)rr(-15, 15);
    }
}

static void lr_params(void)
{
    int usesLr = 0;
    for (int p = 0; p < NumPlanes; p++) {
        int t = rr(0, 2);
        if (p > 0 && t == RESTORE_PC_WIENER) t = RESTORE_WIENER_NONSEP;
        if (rnd() % 4 == 0) t = RESTORE_NONE;
        I32(AV2D_FrameRestorationType + p * 4) = t;
        usesLr |= t != RESTORE_NONE;
        I32(AV2D_frame_filters_on + p * 4) = t == RESTORE_WIENER_NONSEP && (rnd() & 1);
        I32(AV2D_LoopRestorationSize + p * 4) = p ? 32 << rr(0, 2) : 64 << rr(0, 2);
        I32(AV2D_lr_stride + p * 4) = 16;
        for (int u = 0; u < 16 * 16; u++) {
            uint8_t *L = lr_arr[p] + (size_t)u * LRU_SIZE;
            L[LRU_LrType] = (uint8_t)(p ? (rnd() % 3 ? RESTORE_WIENER_NONSEP : RESTORE_NONE) : rr(0, 2));
            int16_t *cf = (int16_t *)(L + LRU_LrWienerNs);
            for (int i = 0; i < 18; i++) cf[i] = (int16_t)(rnd() % 3 ? rr(-24, 40) : 0);
        }
        for (int c = 0; c < 16; c++)
            for (int i = 0; i < 18; i++)
                I16(AV2D_FrameLrWienerNs + ((p * 16 + c) * 18 + i) * 2) = (int16_t)(rnd() % 3 ? rr(-24, 40) : 0);
    }
    static const int nfc[8] = {1, 2, 3, 4, 6, 8, 12, 16};
    int nidx = rr(0, 7);
    I32(AV2D_NumFilterClasses) = nfc[nidx];
    I32(AV2D_SubclassLookup) = get_filter_set_index(I32(AV2D_base_q_idx)) * 8 + nidx;
    I32(AV2D_UsesLr) = usesLr;
    I32(AV2D_gdf_frame_enable) = rnd() & 1;
    I32(AV2D_GdfBlkSize) = 64 << rr(0, 1);
    I32(AV2D_gdf_per_block) = rnd() & 1;
    I32(AV2D_gdf_stride) = (MIS >> 4) + 1;
    for (int i = 0; i < ((MIS >> 4) + 1) * ((MIR >> 4) + 1); i++) gdf_blks[i] = (uint8_t)(rnd() & 1);
    I32(AV2D_gdf_pic_qc_idx) = rr(0, 3);
    I32(AV2D_GdfPixScale) = rr(1, 4);
    I32(AV2D_NumTotalRefs) = rr(0, 7);
    for (int i = 0; i < 7; i++) {
        I32(AV2D_OrderHints + i * 4) = rnd() % 5 == 0 ? -1 : rr(0, 100);
        I32(AV2D_FrameDistance + i * 4) = rr(-12, 12);
    }
}

static int run_post(void) { return (int)tramp((void *)av2_post_frame, 0); }

/* Reference 7.2 filter steps for a frame that is not TIP output / BRU. */
static void ref_post(void)
{
    if (I32(AV2D_apply_deblocking_filter) || I32(AV2D_apply_deblocking_filter + 4)) ref_deblock();
    frame_copy(&CdefFrame, &CurrFrame);
    if (I32(AV2D_cdef_frame_enable)) ref_cdef();
    ref_ccso();
    ref_lr();
}

static void test_filters(int bd, int mono, int iters)
{
    for (int it = 0; it < iters; it++) {
        int kind = it % 6; /* 0 deblock, 1 cdef, 2 ccso, 3 lr, 4 all, 5 tip */
        setup(bd, mono);
        filters_off();
        memset(cdef_idx_arr, 0xFF, 64);
        if (kind != 0 && kind != 4 && kind != 5)
            for (int i = 0; i < 4; i++) I32(AV2D_apply_deblocking_filter + i * 4) = rnd() % 3 == 0;
        if (kind == 1 || kind == 4) cdef_params();
        if (kind == 2 || kind == 4) {
            if (rnd() & 1) cdef_params();
            ccso_params();
        }
        if (kind == 3 || kind == 4) lr_params();
        if (kind == 5) {
            I32(AV2D_TipFrameMode) = 2;
            I32(AV2D_apply_deblocking_filter_tip) = 1;
            ref_tip_deblock();
            frame_copy(&LrFrame, &CurrFrame);
        } else {
            ref_post();
        }
        int st = run_post();
        CHECK(st == 0, "av2_post_frame status %d", st);
        static const char *names[] = {"deblock", "cdef", "ccso", "lr", "all", "tip"};
        char what[64];
        snprintf(what, sizeof what, "%s it %d mono %d", names[kind], it, mono);
        compare(&LrFrame, what);
    }
}

static void test_bru_alias(int bd)
{
    setup(bd, 0);
    filters_off();
    I32(AV2D_bru_inactive) = 1;
    I32(AV2D_bru_ref) = rr(0, 6);
    I32(AV2D_ref_frame_idx + I32(AV2D_bru_ref) * 4) = 3;
    PTR(AV2D_slot + 3 * 8) = ref_rec;
    int pixmax = (1 << bd) - 1;
    for (int p = 0; p < 3; p++) {
        uint16_t *rp = *(uint16_t **)(ref_rec + FR_y + p * 8);
        int st = p ? PW / 2 : PW, h = p ? PH / 2 : PH;
        for (int i = 0; i < st * h; i++) rp[i] = (uint16_t)rr(0, pixmax);
        for (int y = 0; y < planeH(p); y++)
            for (int x = 0; x < planeW(p); x++) S(LrFrame, p, y, x) = rp[(size_t)y * st + x];
    }
    memset(mf_arr, 0x5A, (size_t)(MIS / 2) * (MIR / 2) * AV2_MF_ENTRY);
    int s = run_post();
    CHECK(s == 0, "bru status %d", s);
    compare(&LrFrame, "bru");
    /* LrFrame is the reference's plane buffer, shared, not a copy */
    CHECK(*(uint8_t **)(fr_rec + FR_fb) == ref_fb && *(int32_t *)(ref_fb + FB_refs) == 2 &&
              *(int32_t *)(fr_fb + FB_refs) == 0,
          "bru plane buffer refs");
    for (int p = 0; p < 3; p++)
        CHECK(*(uint16_t **)(fr_rec + FR_y + p * 8) == *(uint16_t **)(ref_rec + FR_y + p * 8), "bru plane %d alias", p);
    for (int y8 = 0; y8 < MiRows >> 1; y8++)
        for (int x8 = 0; x8 < MiCols >> 1; x8++) {
            const uint8_t *e = mf_arr + ((size_t)y8 * (MIS / 2) + x8) * AV2_MF_ENTRY;
            int ok = e[8] == I32(AV2D_bru_ref) && e[9] == I32(AV2D_bru_ref);
            for (int i = 0; i < 8; i++) ok &= e[i] == 0;
            for (int i = 10; i < 16; i++) ok &= e[i] == 0;
            CHECK(ok, "bru motion field entry (%d,%d)", y8, x8);
        }
    /* an empty slot is a missing reference */
    setup(bd, 0);
    filters_off();
    I32(AV2D_bru_inactive) = 1;
    I32(AV2D_bru_ref) = 0;
    I32(AV2D_ref_frame_idx) = 3;
    PTR(AV2D_slot + 3 * 8) = NULL;
    s = run_post();
    CHECK(s == 6 /* AV2_ESTATE */, "bru empty slot status %d", s);
}

static void random_grain(uint8_t *fgp, int bd)
{
    memset(&G, 0, sizeof G);
    G.apply_grain = 1;
    G.grain_seed = rr(0, 65535);
    G.num_y_points = rnd() % 5 ? rr(1, 14) : 0;
    G.chroma_scaling_from_luma = rnd() % 4 == 0;
    G.num_cb_points = G.chroma_scaling_from_luma ? 0 : rnd() % 4 ? rr(1, 10) : 0;
    G.num_cr_points = G.chroma_scaling_from_luma ? 0 : rnd() % 4 ? rr(1, 10) : 0;
    G.grain_scaling_minus_8 = rr(0, 3);
    G.ar_coeff_lag = rr(0, 3);
    G.ar_coeff_shift_minus_6 = rr(0, 3);
    G.grain_scale_shift = rr(0, 3);
    G.overlap_flag = rnd() & 1;
    G.clip_to_restricted_range = rnd() & 1;
    G.fg_mc_identity = rnd() & 1;
    G.film_grain_block_size = rnd() & 1;
    G.cb_mult = rr(0, 255);
    G.cb_luma_mult = rr(0, 255);
    G.cr_mult = rr(0, 255);
    G.cr_luma_mult = rr(0, 255);
    G.cb_offset = rr(0, 511);
    G.cr_offset = rr(0, 511);
    int *vals[3] = {G.point_y_value, G.point_cb_value, G.point_cr_value};
    int *scl[3] = {G.point_y_scaling, G.point_cb_scaling, G.point_cr_scaling};
    int n[3] = {G.num_y_points, G.num_cb_points, G.num_cr_points};
    for (int p = 0; p < 3; p++) {
        int v = rr(0, 30);
        for (int i = 0; i < n[p]; i++) {
            vals[p][i] = v;
            v += rr(1, 255 / 15);
            scl[p][i] = rr(0, 255);
        }
    }
    for (int i = 0; i < 24; i++) G.ar_coeffs_y[i] = rr(-128, 127);
    for (int i = 0; i < 25; i++) {
        G.ar_coeffs_cb[i] = rr(-128, 127);
        G.ar_coeffs_cr[i] = rr(-128, 127);
    }
    (void)bd;
    fgp[FGP_apply_grain] = 1;
    fgp[FGP_chroma_scaling_from_luma] = (uint8_t)G.chroma_scaling_from_luma;
    fgp[FGP_num_y_points] = (uint8_t)G.num_y_points;
    fgp[FGP_num_cb_points] = (uint8_t)G.num_cb_points;
    fgp[FGP_num_cr_points] = (uint8_t)G.num_cr_points;
    fgp[FGP_grain_scaling_minus_8] = (uint8_t)G.grain_scaling_minus_8;
    fgp[FGP_ar_coeff_lag] = (uint8_t)G.ar_coeff_lag;
    fgp[FGP_ar_coeff_shift_minus_6] = (uint8_t)G.ar_coeff_shift_minus_6;
    fgp[FGP_grain_scale_shift] = (uint8_t)G.grain_scale_shift;
    fgp[FGP_overlap_flag] = (uint8_t)G.overlap_flag;
    fgp[FGP_clip_to_restricted_range] = (uint8_t)G.clip_to_restricted_range;
    fgp[FGP_fg_mc_identity] = (uint8_t)G.fg_mc_identity;
    fgp[FGP_film_grain_block_size] = (uint8_t)G.film_grain_block_size;
    fgp[FGP_cb_mult] = (uint8_t)G.cb_mult;
    fgp[FGP_cb_luma_mult] = (uint8_t)G.cb_luma_mult;
    fgp[FGP_cr_mult] = (uint8_t)G.cr_mult;
    fgp[FGP_cr_luma_mult] = (uint8_t)G.cr_luma_mult;
    *(uint16_t *)(fgp + FGP_grain_seed) = (uint16_t)G.grain_seed;
    *(uint16_t *)(fgp + FGP_cb_offset) = (uint16_t)G.cb_offset;
    *(uint16_t *)(fgp + FGP_cr_offset) = (uint16_t)G.cr_offset;
    for (int i = 0; i < 16; i++) {
        fgp[FGP_point_y_value + i] = (uint8_t)G.point_y_value[i];
        fgp[FGP_point_y_scaling + i] = (uint8_t)G.point_y_scaling[i];
        fgp[FGP_point_cb_value + i] = (uint8_t)G.point_cb_value[i];
        fgp[FGP_point_cb_scaling + i] = (uint8_t)G.point_cb_scaling[i];
        fgp[FGP_point_cr_value + i] = (uint8_t)G.point_cr_value[i];
        fgp[FGP_point_cr_scaling + i] = (uint8_t)G.point_cr_scaling[i];
    }
    for (int i = 0; i < 24; i++) fgp[FGP_ar_coeffs_y + i] = (uint8_t)(int8_t)G.ar_coeffs_y[i];
    for (int i = 0; i < 25; i++) {
        fgp[FGP_ar_coeffs_cb + i] = (uint8_t)(int8_t)G.ar_coeffs_cb[i];
        fgp[FGP_ar_coeffs_cr + i] = (uint8_t)(int8_t)G.ar_coeffs_cr[i];
    }
}

static void test_output(int bd, int mono, int grain, int iters)
{
    for (int it = 0; it < iters; it++) {
        setup(bd, mono);
        uint8_t *q = ctx + AV2D_outq;
        I32(AV2D_out_head) = 0;
        I32(AV2D_out_count) = 1;
        I32(AV2D_ci_matrix_coefficients) = rr(0, 14);
        I32(AV2D_ci_full_range_flag) = rr(0, 1);
        *(uint8_t **)(q + OUTQ_frame) = fr_rec;
        int w = rr(1, 200), h = rr(1, 150);
        int left = rr(0, PW - 8 - w) & ~1, top = rr(0, PH - 8 - h) & ~1;
        if (left < 0) left = 0;
        if (top < 0) top = 0;
        *(int32_t *)(q + OUTQ_width) = w;
        *(int32_t *)(q + OUTQ_height) = h;
        *(int32_t *)(q + OUTQ_left) = left;
        *(int32_t *)(q + OUTQ_top) = top;
        *(int32_t *)(q + OUTQ_bit_depth) = bd;
        *(int32_t *)(q + OUTQ_num_planes) = NumPlanes;
        *(int32_t *)(q + OUTQ_subsampling_x) = 1;
        *(int32_t *)(q + OUTQ_subsampling_y) = 1;
        *(int32_t *)(q + OUTQ_order_hint) = it;
        *(int32_t *)(q + OUTQ_show_existing) = it & 1;
        *(int32_t *)(q + OUTQ_grain_present) = grain;
        random_grain(q + OUTQ_grain, bd);
        if (grain && rnd() % 8 == 0) q[OUTQ_grain + FGP_apply_grain] = 0;
        int applies = grain && q[OUTQ_grain + FGP_apply_grain];
        /* 7.21.2 copies */
        int cw = (w + 1) >> 1, chh = (h + 1) >> 1;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) OutY[y][x] = asm_plane(0)[(size_t)(y + top) * asm_stride(0) + x + left];
        for (int y = 0; y < chh; y++)
            for (int x = 0; x < cw; x++) {
                OutU[y][x] = asm_plane(1)[(size_t)(y + (top >> 1)) * asm_stride(1) + x + (left >> 1)];
                OutV[y][x] = asm_plane(2)[(size_t)(y + (top >> 1)) * asm_stride(2) + x + (left >> 1)];
            }
        if (applies) ref_film_grain(w, h, 1, 1, bd, NumPlanes);
        uint8_t desc[128];
        memset(desc, 0xEE, sizeof desc);
        int st = (int)tramp((void *)av2_output_frame, (long)desc);
        CHECK(st == 0, "output status %d", st);
        if (st) continue;
        CHECK(*(int32_t *)(desc + FRAME_width) == w && *(int32_t *)(desc + FRAME_height) == h, "output size");
        CHECK(*(int32_t *)(desc + FRAME_bit_depth) == bd && *(int32_t *)(desc + FRAME_num_planes) == NumPlanes,
              "output format");
        CHECK(*(int32_t *)(desc + FRAME_order_hint) == it && *(int32_t *)(desc + FRAME_show_existing) == (it & 1),
              "output order");
        CHECK(*(int32_t *)(desc + FRAME_matrix) == I32(AV2D_ci_matrix_coefficients) &&
                  *(int32_t *)(desc + FRAME_range) == I32(AV2D_ci_full_range_flag),
              "output colour description");
        const uint16_t *oy = *(uint16_t **)(desc + FRAME_y);
        int sy = *(int32_t *)(desc + FRAME_stride_y) / 2, suv = *(int32_t *)(desc + FRAME_stride_uv) / 2;
        int bad = 0;
        for (int y = 0; y < h && !bad; y++)
            for (int x = 0; x < w; x++)
                if (oy[(size_t)y * sy + x] != OutY[y][x]) {
                    CHECK(0, "grain %d bd %d mono %d it %d OutY(%d,%d) asm %d ref %d", applies, bd, mono, it, x, y,
                          oy[(size_t)y * sy + x], OutY[y][x]);
                    bad = 1;
                    break;
                }
        if (mono) {
            CHECK(*(uint16_t **)(desc + FRAME_u) == NULL && *(uint16_t **)(desc + FRAME_v) == NULL, "mono chroma");
            continue;
        }
        const uint16_t *ou = *(uint16_t **)(desc + FRAME_u), *ov = *(uint16_t **)(desc + FRAME_v);
        for (int y = 0; y < chh && !bad; y++)
            for (int x = 0; x < cw; x++)
                if (ou[(size_t)y * suv + x] != OutU[y][x] || ov[(size_t)y * suv + x] != OutV[y][x]) {
                    CHECK(0, "grain %d bd %d it %d OutU/V(%d,%d) asm %d/%d ref %d/%d", applies, bd, it, x, y,
                          ou[(size_t)y * suv + x], ov[(size_t)y * suv + x], OutU[y][x], OutV[y][x]);
                    bad = 1;
                    break;
                }
    }
}

int main(void)
{
    load_tables();
    ctx = aligned_alloc(64, (AV2D_SIZE + 63) & ~63u);
    mi_base = calloc((size_t)MIS * MIR, MI_SIZE_BYTES);
    cdef_idx_arr = calloc(64, 1);
    gdf_blks = calloc(64, 1);
    ccso_blks = calloc(256, 1);
    for (int p = 0; p < 3; p++) lr_arr[p] = calloc(16 * 16, LRU_SIZE);
    mf_arr = calloc((size_t)(MIS / 2) * (MIR / 2), AV2_MF_ENTRY);
    fr_rec = calloc(1, FR_SIZE);
    ref_rec = calloc(1, FR_SIZE);
    fr_fb = calloc(1, FB_SIZE);
    ref_fb = calloc(1, FB_SIZE);
    *(uint8_t **)(ref_rec + FR_fb) = ref_fb;
    for (int p = 0; p < 3; p++) {
        uint16_t *pl = alloc_plane(p ? (size_t)PW * PH / 2 : (size_t)PW * PH * 2);
        *(uint16_t **)(ref_rec + FR_y + p * 8) = pl;
        *(uint16_t **)(ref_fb + FB_y + p * 8) = pl;
    }
    CurrFrame = frame_new();
    CdefFrame = frame_new();
    LrFrame = frame_new();
    for (int bd = 8; bd <= 10; bd += 2) {
        test_filters(bd, 0, 120);
        test_filters(bd, 1, 36);
        test_bru_alias(bd);
        test_output(bd, 0, 0, 4);
        test_output(bd, 0, 1, 40);
        test_output(bd, 1, 1, 12);
    }
    frame_free(&CurrFrame);
    frame_free(&CdefFrame);
    frame_free(&LrFrame);
    if (fails) {
        fprintf(stderr, "av2_post_test: %d failures\n", fails);
        return 1;
    }
    printf("av2_post_test: ok\n");
    return 0;
}

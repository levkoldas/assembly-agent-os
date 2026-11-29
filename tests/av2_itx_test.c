/* av2_itx_test - bit-exact check of lib/media/av2_itx.asm against a
 * straightforward C transcription of AV2 spec 7.14 (dequantization,
 * reconstruct, save/get dequant with CCTX) and 7.15 (1D transforms, IST,
 * 2D inverse transform), plus forward/inverse round-trip bounds for
 * av2_fwd_txfm.
 *
 * The 1D/IST kernels, Stx_Scan_Map and Quantizer_Matrix are read from the
 * generated lib/media/av2_kernel_tables.inc text (whose values the strict
 * generator checks against the spec attachments); the in-text spec tables
 * (Transform_Shift, Transform_1d_Type, IST mappings and scan orders,
 * Cctx_Mtx, Ac_Qlookup) are transcribed here independently of the
 * assembly.  Conversion tables come from av2_tables.o.
 *
 * av2_itx.asm imports av2_get_scan from av2_residual.asm; this test links a
 * transcription of get_scan (5.20.7.30) under that name. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_itx_offsets.gen.h"

extern int av2_reconstruct(int plane, int x, int y, int txSz);
extern int av2_dequant(int plane, int txSz);
extern int av2_save_dequant(int plane, int txSz);
extern int av2_get_dequant(int plane, int txSz, int cctx);
extern int av2_get_dc_quant(int plane);
extern int av2_get_ac_quant(int plane);
extern int av2_fwd_ist(int txSz);
extern int av2_fwd_txfm(const int32_t *res, int32_t *coeff, int txSz, int txType, int bd,
                        void *scratch);

extern const uint8_t av2_tx_width[], av2_tx_height[], av2_tx_width_log2[], av2_tx_height_log2[];
extern const uint8_t av2_adjusted_tx_size[], av_mode_to_angle[];
extern const uint16_t av2_qm_offset[];

/* Call an r15-context routine: tramp(fn, a, b, c, d) loads r15 = ctx and
 * calls fn(a, b, c, d) with SysV argument registers. */
static uint8_t *ctx;
extern long tramp(void *fn, long a, long b, long c, long d);
__asm__(".text\n"
        "tramp:\n"
        "  push %r15\n"
        "  mov ctx(%rip), %r15\n"
        "  mov %rdi, %rax\n"
        "  mov %rsi, %rdi\n"
        "  mov %rdx, %rsi\n"
        "  mov %rcx, %rdx\n"
        "  mov %r8, %rcx\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");
#define R15CALL(fn, a, b, c, d) ((int)tramp((void *)(fn), (long)(a), (long)(b), (long)(c), (long)(d)))

/* ------------------------------------------------------------ helpers */
#define I32(off) (*(int32_t *)(ctx + (off)))
#define U8(off) (*(uint8_t *)(ctx + (off)))
#define I16(off) (*(int16_t *)(ctx + (off)))
#define SEQF(f) I32(AV2D_sh + SEQ_##f)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static int rrange(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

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

/* --------------------------------------------- tables from the .inc text */
static long long *load_table(const char *text, const char *label, size_t count)
{
    char key[96];
    snprintf(key, sizeof key, "\n%s:\n", label);
    const char *p = strstr(text, key);
    if (!p) {
        fprintf(stderr, "table %s missing\n", label);
        exit(1);
    }
    p += strlen(key);
    long long *v = malloc(count * sizeof *v);
    size_t n = 0;
    while (n < count) {
        while (*p == ' ') p++;
        if (strncmp(p, "dw ", 3) && strncmp(p, "db ", 3)) {
            fprintf(stderr, "table %s short\n", label);
            exit(1);
        }
        p += 3;
        while (*p != '\n') {
            char *e;
            v[n++] = strtoll(p, &e, 10);
            p = e;
            while (*p == ',' || *p == ' ') p++;
        }
        p++;
    }
    return v;
}

static long long *Dct4, *Dct8, *Dct16, *Dct32, *Adst4, *Adst8, *Adst16, *Fdst4, *Fdst8,
    *Fdst16, *Ddtx8, *Ddtx16, *Ist4, *Ist8, *ScanMap, *QmTab;

static void load_tables(void)
{
    FILE *f = fopen("lib/media/av2_kernel_tables.inc", "rb");
    if (!f) {
        perror("lib/media/av2_kernel_tables.inc");
        exit(1);
    }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *t = malloc((size_t)n + 1);
    if (fread(t, 1, (size_t)n, f) != (size_t)n) exit(1);
    t[n] = 0;
    fclose(f);
    Dct4 = load_table(t, "av2_dct_kernel4", 16);
    Dct8 = load_table(t, "av2_dct_kernel8", 64);
    Dct16 = load_table(t, "av2_dct_kernel16", 256);
    Dct32 = load_table(t, "av2_dct_kernel32", 1024);
    Adst4 = load_table(t, "av2_adst_kernel4", 16);
    Adst8 = load_table(t, "av2_adst_kernel8", 64);
    Adst16 = load_table(t, "av2_adst_kernel16", 256);
    Fdst4 = load_table(t, "av2_fdst_kernel4", 16);
    Fdst8 = load_table(t, "av2_fdst_kernel8", 64);
    Fdst16 = load_table(t, "av2_fdst_kernel16", 256);
    Ddtx8 = load_table(t, "av2_ddtx_kernel8", 64);
    Ddtx16 = load_table(t, "av2_ddtx_kernel16", 256);
    Ist4 = load_table(t, "av2_ist_4x4_kernel", 14 * 3 * 8 * 16);
    Ist8 = load_table(t, "av2_ist_8x8_kernel", 11 * 3 * 32 * 48);
    ScanMap = load_table(t, "av2_stx_scan_map", 11 * 3 * 48);
    QmTab = load_table(t, "av2_quantizer_matrix", 15 * 2 * 3600);
    free(t);
}

/* ------------------------------------------------ spec constants used */
enum { DCT, IDT, ADST, FDST, DDTX, FDDT };
enum { DCT_DCT = 0, ADST_ADST = 3, IDTX = 9, V_DCT = 10, H_DCT = 11, V_ADST = 12, H_ADST = 13,
       V_FLIPADST = 14, H_FLIPADST = 15 };
enum { V_PRED = 1, H_PRED = 2, D45_PRED = 3, D157_PRED = 6, D203_PRED = 7, D67_PRED = 8,
       SMOOTH_H_PRED = 11 };
enum { TX_8X8 = 1 };

/* get_scan (5.20.7.30), linked as av2_residual's av2_get_scan */
static uint16_t scan_buf[25][3][1024];
const uint16_t *av2_get_scan(int txSz, int txClass)
{
    int w = av2_tx_width[txSz] < 32 ? av2_tx_width[txSz] : 32;
    int h = av2_tx_height[txSz] < 32 ? av2_tx_height[txSz] : 32;
    uint16_t *out = scan_buf[txSz][txClass];
    if (txClass == 2) {
        int c = 0;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) out[c++] = (uint16_t)(y * w + x);
    } else if (txClass == 1) {
        int c = 0;
        for (int x = 0; x < w; x++)
            for (int y = 0; y < h; y++) out[c++] = (uint16_t)(y * w + x);
    } else {
        int x = 0, y = 0;
        for (int c = 0; c < w * h; c++) {
            out[c] = (uint16_t)(y * w + x);
            x += 1;
            y -= 1;
            if (y < 0 || x >= w) {
                x += 1;
                int s = x < h - 1 - y ? x : h - 1 - y;
                x -= s;
                y += s;
            }
        }
    }
    return out;
}

/* ---------------------------------------------------- reference state */
struct ref {
    int BitDepth, MaxQ, PlaneTxType, Lossless, segment_id, is_inter, use_intrabc, fsc_mode;
    int use_dpcm_y, use_dpcm_uv, sec_tx_type, most_probable_stx_set, YMode, UVMode;
    int AngleDeltaY, MrlIndex, allow_tcq, using_qmatrix, qm[3], enable_fsc, enable_inter_ddt;
    int base_q_idx, DeltaQYDc, DeltaQUDc, DeltaQUAc, DeltaQVDc, DeltaQVAc, BaseYDcDeltaQ;
    int BaseUVDcDeltaQ, BaseUVAcDeltaQ, segmentation_enabled, delta_q_present, CurrentQIndex;
    uint8_t FeatureEnabled[8][3];
    int16_t FeatureData[8][3];
    uint8_t SegQMLevel[3][16];
    uint8_t QmDataPresent[15];
    uint8_t UserQm[15][3][3][64];
    int32_t Quant[1024];
    int64_t Dequant[32][32];
    int64_t SaveDequant[3][32][32];
    int64_t Residual[64][64];
};
static struct ref R;

static int64_t Round2(int64_t x, int n) { return n == 0 ? x : (x + ((int64_t)1 << (n - 1))) >> n; }
static int64_t Round2Signed(int64_t x, int n) { return x >= 0 ? Round2(x, n) : -Round2(-x, n); }
static int64_t Clip3(int64_t lo, int64_t hi, int64_t v) { return v < lo ? lo : v > hi ? hi : v; }
static int imin(int a, int b) { return a < b ? a : b; }

/* 7.14.2 */
static const int Ac_Qlookup[25] = {64, 40, 41, 43, 44, 45, 47, 48, 49, 51, 52, 54, 55,
                                   57, 59, 60, 62, 64, 66, 68, 70, 72, 74, 76, 78};
static int64_t qlookup(int q)
{
    if (q < 25) return Ac_Qlookup[q];
    return (int64_t)Ac_Qlookup[((q - 1) % 24) + 1] << ((q - 1) / 24);
}
static int64_t get_q(int qindex, int delta)
{
    if (qindex == 0 && delta <= 0) return Ac_Qlookup[0];
    return qlookup((int)Clip3(1, R.MaxQ, qindex + delta));
}
static int get_qindex(int ignoreDeltaQ, int segmentId)
{
    if (R.segmentation_enabled && R.FeatureEnabled[segmentId][0]) {
        int data = R.FeatureData[segmentId][0];
        int qindex = R.base_q_idx + data;
        if (!ignoreDeltaQ && R.delta_q_present) qindex = R.CurrentQIndex + data;
        return (int)Clip3(0, R.MaxQ, qindex);
    }
    if (!ignoreDeltaQ && R.delta_q_present) return R.CurrentQIndex;
    return R.base_q_idx;
}
static int64_t get_dc_quant(int plane)
{
    int qi = get_qindex(0, R.segment_id);
    if (plane == 0) return get_q(qi, R.DeltaQYDc + R.BaseYDcDeltaQ);
    if (plane == 1) return get_q(qi, R.DeltaQUDc + R.BaseUVDcDeltaQ);
    return get_q(qi, R.DeltaQVDc + R.BaseUVDcDeltaQ);
}
static int64_t get_ac_quant(int plane)
{
    int qi = get_qindex(0, R.segment_id);
    if (plane == 0) return get_q(qi, 0);
    if (plane == 1) return get_q(qi, R.DeltaQUAc + R.BaseUVAcDeltaQ);
    return get_q(qi, R.DeltaQVAc + R.BaseUVAcDeltaQ);
}
static int get_tx_class(int t)
{
    if (t == V_DCT || t == V_ADST || t == V_FLIPADST) return 2;
    if (t == H_DCT || t == H_ADST || t == H_FLIPADST) return 1;
    return 0;
}

/* 7.14.4 */
static void ref_dequant(int plane, int txSz)
{
    int tw = imin(32, av2_tx_width[txSz]), th = imin(32, av2_tx_height[txSz]);
    int pels = av2_tx_width[txSz] * av2_tx_height[txSz];
    int shift = (pels > 256) + (pels > 1024);
    int useFsc = R.enable_fsc && R.PlaneTxType == IDTX && plane == 0 && (R.fsc_mode || R.is_inter);
    if (R.allow_tcq && plane == 0 && !R.Lossless && get_tx_class(R.PlaneTxType) == 0 && !useFsc)
        shift += 1;
    int dqDenom = 1 << shift, segLvl;
    if (tw > 8 || th > 8)
        segLvl = R.qm[plane];
    else
        segLvl = R.SegQMLevel[plane][R.segment_id];
    int useQm = R.using_qmatrix == 1 && R.PlaneTxType < IDTX && segLvl < 15;
    int useUserQm = useQm && tw <= 8 && th <= 8 && R.QmDataPresent[segLvl];
    for (int i = 0; i < th; i++)
        for (int j = 0; j < tw; j++) {
            int64_t q = (i == 0 && j == 0) ? get_dc_quant(plane) : get_ac_quant(plane), q2, m;
            if (useQm) {
                if (useUserQm) {
                    if (tw < th)
                        m = R.UserQm[segLvl][2][plane][i * 4 + j];
                    else if (tw > th)
                        m = R.UserQm[segLvl][1][plane][i * 8 + j];
                    else
                        m = R.UserQm[segLvl][0][plane][(i * 8 / th) * 8 + j * 8 / tw];
                } else {
                    m = QmTab[(segLvl * 2 + (plane > 0)) * 3600 + av2_qm_offset[txSz] + i * tw + j];
                }
                q2 = Round2(q * m, 5);
            } else {
                q2 = q;
            }
            int64_t qc = R.Quant[i * tw + j];
            int64_t sign = qc < 0 ? -1 : 1;
            int64_t dqHigh = (qc < 0 ? -qc : qc) * q2;
            int64_t dq = Round2(dqHigh & 0xFFFFFF, 3);
            int64_t dq2 = sign * (dq / dqDenom);
            R.Dequant[i][j] = Clip3(-(1 << (7 + R.BitDepth)), (1 << (7 + R.BitDepth)) - 1, dq2);
        }
}

/* 7.14.5 / 7.14.6 */
static const int Cctx_Mtx[6][2] = {{181, 181}, {222, 128}, {128, 222},
                                   {181, -181}, {222, -128}, {128, -222}};
static void ref_save(int plane, int txSz)
{
    for (int i = 0; i < imin(32, av2_tx_height[txSz]); i++)
        for (int j = 0; j < imin(32, av2_tx_width[txSz]); j++) R.SaveDequant[plane][i][j] = R.Dequant[i][j];
}
static void ref_get(int plane, int txSz, int cctxType)
{
    for (int i = 0; i < imin(32, av2_tx_height[txSz]); i++)
        for (int j = 0; j < imin(32, av2_tx_width[txSz]); j++) {
            int64_t v;
            if (cctxType == 0) {
                v = R.SaveDequant[plane][i][j];
            } else {
                int angle = cctxType - 1, cU, cV;
                if (plane == 1) {
                    cU = Cctx_Mtx[angle][0];
                    cV = -Cctx_Mtx[angle][1];
                } else {
                    cU = Cctx_Mtx[angle][1];
                    cV = Cctx_Mtx[angle][0];
                }
                int64_t u = R.SaveDequant[1][i][j];
                v = R.SaveDequant[2][i][j];
                v = Round2Signed(u * cU + v * cV, 8);
                v = Clip3(-(1 << (R.BitDepth + 7)), (1 << (R.BitDepth + 7)) - 1, v);
            }
            R.Dequant[i][j] = v;
        }
}

/* 7.15.2.1 */
static void inv1d(const int64_t *src, int64_t *res, int t, int sz, int shift, int colTx)
{
    for (int i = 0; i < sz; i++) {
        int64_t s = 0;
        for (int j = 0; j < sz; j++) {
            long long k;
            if (sz == 4)
                k = t == DCT ? Dct4[j * 4 + i] : t == ADST ? Adst4[j * 4 + i] : Fdst4[j * 4 + i];
            else if (sz == 8)
                k = t == DCT ? Dct8[j * 8 + i] : t == ADST ? Adst8[j * 8 + i]
                  : t == FDST ? Fdst8[j * 8 + i] : t == DDTX ? Ddtx8[j * 8 + i] : Ddtx8[j * 8 + 7 - i];
            else if (sz == 16)
                k = t == DCT ? Dct16[j * 16 + i] : t == ADST ? Adst16[j * 16 + i]
                  : t == FDST ? Fdst16[j * 16 + i] : t == DDTX ? Ddtx16[j * 16 + i]
                  : Ddtx16[j * 16 + 15 - i];
            else
                k = Dct32[j * 32 + i];
            s += k * src[j];
        }
        int b = R.BitDepth + (colTx ? 0 : 7);
        res[i] = Clip3(-(1 << b), (1 << b) - 1, Round2(s, shift));
    }
}
/* 7.15.2.2 */
static void wht(const int64_t *src, int64_t *res, int shift)
{
    int64_t a = src[0] >> shift, c = src[1] >> shift, d = src[2] >> shift, b = src[3] >> shift;
    a += c;
    d -= b;
    int64_t e = (a - d) >> 1;
    b = e - b;
    c = e - c;
    a -= b;
    d += c;
    res[0] = a;
    res[1] = b;
    res[2] = c;
    res[3] = d;
}
/* 7.15.2.3 */
static void ident(const int64_t *src, int64_t *res, int scale, int sz, int shift, int colTx)
{
    int b = R.BitDepth + (colTx ? 0 : 7);
    for (int i = 0; i < sz; i++) res[i] = Clip3(-(1 << b), (1 << b) - 1, Round2(src[i] * scale, shift));
}

/* 7.15.3 */
static const int Inv_Mp[12][7] = {
    {6, 1, 0, 5, 4, 3, 2}, {1, 6, 0, 4, 2, 5, 3}, {1, 6, 0, 4, 2, 5, 3}, {2, 6, 0, 5, 1, 4, 3},
    {3, 4, 6, 1, 0, 2, 5}, {4, 1, 3, 6, 0, 5, 2}, {4, 1, 3, 6, 0, 5, 2}, {5, 0, 6, 2, 1, 4, 3},
    {5, 0, 6, 2, 1, 4, 3}, {6, 1, 0, 5, 4, 3, 2}, {1, 6, 0, 4, 2, 5, 3}, {1, 6, 0, 4, 2, 5, 3}};
static const int Inv_Mp_Adst[12][4] = {{3, 1, 0, 2}, {1, 3, 0, 2}, {1, 3, 0, 2}, {1, 3, 0, 2},
                                       {0, 2, 3, 1}, {2, 1, 0, 3}, {2, 1, 0, 3}, {1, 0, 3, 2},
                                       {1, 0, 3, 2}, {3, 1, 0, 2}, {1, 3, 0, 2}, {1, 3, 0, 2}};
static const int Scan4[16] = {0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15};
static const int Scan8[64] = {
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48,
    41, 34, 27, 20, 13, 6,  7,  14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23,
    30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63};
static const int Mrl_Delta[4] = {0, 1, -1, 0};

static int wide_angle_mode(int mode, int w, int h, int pAngle)
{
    if ((h == 2 * w && pAngle < 61) || (h == 4 * w && pAngle < 73) || (h == 8 * w && pAngle < 82) ||
        (h == 16 * w && pAngle < 86))
        return D203_PRED;
    if ((w == 2 * h && pAngle > 270 - 61) || (w == 4 * h && pAngle > 270 - 73) ||
        (w == 8 * h && pAngle > 270 - 82) || (w == 16 * h && pAngle > 270 - 86))
        return D45_PRED;
    return mode;
}

static void ref_ist(int txSz)
{
    int w = imin(32, av2_tx_width[txSz]), h = imin(32, av2_tx_height[txSz]);
    int bwl = imin(5, av2_tx_width_log2[txSz]);
    int large = w >= 8 && h >= 8, n;
    if (!large)
        n = 8;
    else if (txSz == TX_8X8 || R.PlaneTxType == ADST_ADST)
        n = 20;
    else
        n = 32;
    int mode = R.YMode, kernel;
    if (mode >= V_PRED && mode <= D67_PRED) {
        int pAngle = av_mode_to_angle[mode] + R.AngleDeltaY * 3 + Mrl_Delta[R.MrlIndex];
        mode = wide_angle_mode(mode, av2_tx_width[txSz], av2_tx_height[txSz], pAngle);
    }
    if (R.is_inter)
        kernel = 0;
    else if (R.PlaneTxType == ADST_ADST && av2_tx_width[txSz] >= 8 && av2_tx_height[txSz] >= 8)
        kernel = Inv_Mp_Adst[mode][R.most_probable_stx_set];
    else
        kernel = Inv_Mp[mode][R.most_probable_stx_set];
    if (R.PlaneTxType == ADST_ADST) kernel += 7;
    int transpose = mode == H_PRED || mode == D157_PRED || mode == D67_PRED || mode == SMOOTH_H_PRED;
    const uint16_t *scanIn = av2_get_scan(txSz, 0);
    int64_t coefs[64];
    for (int i = 0; i < n; i++) {
        int pos = scanIn[i], x = pos & (w - 1), y = pos >> bwl;
        coefs[i] = R.Dequant[y][x];
        R.Dequant[y][x] = 0;
    }
    int scanBwl = large ? 3 : 2, scanW = 1 << scanBwl;
    int n2 = large ? 48 : 16, st = R.sec_tx_type - 1;
    for (int i = 0; i < n2; i++) {
        int64_t t = 0;
        for (int j = 0; j < n; j++)
            t += coefs[j] * (large ? Ist8[((kernel * 3 + st) * 32 + j) * 48 + i]
                                   : Ist4[((kernel * 3 + st) * 8 + j) * 16 + i]);
        int64_t v = Round2Signed(t, 7);
        v = Clip3(-(1 << (R.BitDepth + 7)), (1 << (R.BitDepth + 7)) - 1, v);
        int pos = large ? Scan8[ScanMap[(kernel * 3 + st) * 48 + i]] : Scan4[i];
        int x = pos & (scanW - 1), y = pos >> scanBwl;
        if (transpose)
            R.Dequant[x][y] = v;
        else
            R.Dequant[y][x] = v;
    }
}


/* Encoder IST (av2_fwd_ist): the transpose of ref_ist, as documented in
 * av2_itx.asm. */
static void ref_fwd_ist(int txSz)
{
    int w = imin(32, av2_tx_width[txSz]), h = imin(32, av2_tx_height[txSz]);
    int bwl = imin(5, av2_tx_width_log2[txSz]);
    int large = w >= 8 && h >= 8, n;
    if (!large)
        n = 8;
    else if (txSz == TX_8X8 || R.PlaneTxType == ADST_ADST)
        n = 20;
    else
        n = 32;
    int mode = R.YMode, kernel;
    if (mode >= V_PRED && mode <= D67_PRED) {
        int pAngle = av_mode_to_angle[mode] + R.AngleDeltaY * 3 + Mrl_Delta[R.MrlIndex];
        mode = wide_angle_mode(mode, av2_tx_width[txSz], av2_tx_height[txSz], pAngle);
    }
    if (R.is_inter)
        kernel = 0;
    else if (R.PlaneTxType == ADST_ADST && av2_tx_width[txSz] >= 8 && av2_tx_height[txSz] >= 8)
        kernel = Inv_Mp_Adst[mode][R.most_probable_stx_set];
    else
        kernel = Inv_Mp[mode][R.most_probable_stx_set];
    if (R.PlaneTxType == ADST_ADST) kernel += 7;
    int transpose = mode == H_PRED || mode == D157_PRED || mode == D67_PRED || mode == SMOOTH_H_PRED;
    int scanBwl = large ? 3 : 2, scanW = 1 << scanBwl, n2 = large ? 48 : 16, st = R.sec_tx_type - 1;
    int64_t t[48];
    for (int i = 0; i < n2; i++) {
        int pos = large ? Scan8[ScanMap[(kernel * 3 + st) * 48 + i]] : Scan4[i];
        int x = pos & (scanW - 1), y = pos >> scanBwl;
        int64_t *d = transpose ? &R.Dequant[x][y] : &R.Dequant[y][x];
        t[i] = *d;
        *d = 0;
    }
    const uint16_t *scanIn = av2_get_scan(txSz, 0);
    for (int j = 0; j < n; j++) {
        int64_t c = 0;
        for (int i = 0; i < n2; i++)
            c += t[i] * (large ? Ist8[((kernel * 3 + st) * 32 + j) * 48 + i]
                               : Ist4[((kernel * 3 + st) * 8 + j) * 16 + i]);
        c = Clip3(-(1 << (R.BitDepth + 7)), (1 << (R.BitDepth + 7)) - 1, Round2Signed(c, 7));
        int pos = scanIn[j];
        R.Dequant[pos >> bwl][pos & (w - 1)] = c;
    }
}

/* 7.15.4 */
static const int Transform_Shift[25][2] = {
    {7, 10}, {7, 11}, {6, 13}, {6, 13}, {6, 13}, {7, 10}, {7, 10}, {7, 11}, {7, 11},
    {6, 12}, {6, 12}, {6, 12}, {6, 12}, {6, 12}, {6, 12}, {6, 13}, {6, 13}, {6, 13},
    {6, 13}, {7, 11}, {7, 11}, {6, 12}, {6, 12}, {6, 13}, {6, 13}};
static const int Transform_1d_Type[16][2] = {
    {DCT, DCT}, {DCT, ADST}, {ADST, DCT}, {ADST, ADST}, {DCT, FDST}, {FDST, DCT},
    {FDST, FDST}, {FDST, ADST}, {ADST, FDST}, {IDT, IDT}, {IDT, DCT}, {DCT, IDT},
    {IDT, ADST}, {ADST, IDT}, {IDT, FDST}, {FDST, IDT}};
static int get_identity_scale(int l) { return l == 2 ? 128 : l == 3 ? 181 : l == 4 ? 256 : 362; }
static int get_1d(int dir, int sz)
{
    int useDdt = R.enable_inter_ddt && !R.use_intrabc && R.is_inter;
    int t = Transform_1d_Type[R.PlaneTxType][dir];
    if (useDdt && (t == ADST || t == FDST) && sz != 4) return t == ADST ? DDTX : FDDT;
    return t;
}
static void ref_inv2d(int plane, int txSz)
{
    int adj = av2_adjusted_tx_size[txSz];
    int log2W = av2_tx_width_log2[txSz], log2H = av2_tx_height_log2[txSz];
    int w = 1 << av2_tx_width_log2[adj], h = 1 << av2_tx_height_log2[adj];
    int pels = w * h, shift = (pels > 256) + (pels > 1024);
    if (R.Lossless && R.PlaneTxType == IDTX) {
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++) R.Residual[i][j] = R.Dequant[i][j] >> (3 - shift);
    } else {
        int rowShift = Transform_Shift[txSz][0], colShift = Transform_Shift[txSz][1];
        int rowType = get_1d(0, w), colType = get_1d(1, h);
        static int64_t inter[32][32];
        for (int i = 0; i < imin(h, 32); i++) {
            int64_t in[32], out[32];
            for (int j = 0; j < imin(w, 32); j++)
                in[j] = ((log2W - log2H) & 1) ? Round2(R.Dequant[i][j] * 2896, 12) : R.Dequant[i][j];
            if (R.Lossless)
                wht(in, out, 3);
            else if (rowType == IDT)
                ident(in, out, get_identity_scale(log2W), w, rowShift, 0);
            else
                inv1d(in, out, rowType, w, rowShift, 0);
            for (int j = 0; j < w; j++) inter[i][j] = out[j];
        }
        for (int j = 0; j < w; j++) {
            int64_t in[32], out[32];
            for (int i = 0; i < imin(h, 32); i++) in[i] = inter[i][j];
            if (R.Lossless)
                wht(in, out, 0);
            else if (colType == IDT)
                ident(in, out, get_identity_scale(log2H), h, colShift, 1);
            else
                inv1d(in, out, colType, h, colShift, 1);
            for (int i = 0; i < h; i++) R.Residual[i][j] = out[i];
        }
    }
    int useDpcm = plane == 0 ? R.use_dpcm_y : R.use_dpcm_uv;
    int mode = plane == 0 ? R.YMode : R.UVMode;
    if (useDpcm) {
        if (mode == V_PRED) {
            for (int j = 0; j < w; j++)
                for (int i = 1; i < h; i++) R.Residual[i][j] += R.Residual[i - 1][j];
        } else {
            for (int j = 1; j < w; j++)
                for (int i = 0; i < h; i++) R.Residual[i][j] += R.Residual[i][j - 1];
        }
    }
    int w2 = av2_tx_width[txSz];
    if (w != w2)
        for (int i = 0; i < h; i++)
            for (int j = w - 1; j >= 0; j--) {
                int64_t r = R.Residual[i][j];
                R.Residual[i][2 * j] = r;
                R.Residual[i][2 * j + 1] = r;
            }
    if (h != av2_tx_height[txSz])
        for (int i = h - 1; i >= 0; i--)
            for (int j = 0; j < w2; j++) {
                int64_t r = R.Residual[i][j];
                R.Residual[2 * i][j] = r;
                R.Residual[2 * i + 1][j] = r;
            }
}

/* 7.14.3 on a test frame */
#define FW 160
#define FH 160
static uint16_t ref_frame[3][FH * FW], *asm_frame[3];
static void ref_reconstruct(int plane, int x, int y, int txSz)
{
    if (plane == 0 && R.sec_tx_type) ref_ist(txSz);
    ref_inv2d(plane, txSz);
    int w = 1 << av2_tx_width_log2[txSz], h = 1 << av2_tx_height_log2[txSz];
    int64_t mx = (1 << R.BitDepth) - 1;
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            uint16_t *p = &ref_frame[plane][(y + i) * FW + x + j];
            *p = (uint16_t)Clip3(0, mx, *p + R.Residual[i][j]);
        }
}

/* ------------------------------------------------- state mirroring */
static void push_state(void)
{
    SEQF(BitDepth) = R.BitDepth;
    SEQF(MaxQ) = R.MaxQ;
    SEQF(enable_fsc) = R.enable_fsc;
    SEQF(enable_inter_ddt) = R.enable_inter_ddt;
    SEQF(BaseYDcDeltaQ) = R.BaseYDcDeltaQ;
    SEQF(BaseUVDcDeltaQ) = R.BaseUVDcDeltaQ;
    SEQF(BaseUVAcDeltaQ) = R.BaseUVAcDeltaQ;
#define S(f) I32(AV2D_##f) = R.f
    S(PlaneTxType); S(Lossless); S(segment_id); S(is_inter); S(use_intrabc); S(fsc_mode);
    S(use_dpcm_y); S(use_dpcm_uv); S(sec_tx_type); S(most_probable_stx_set); S(YMode);
    S(UVMode); S(AngleDeltaY); S(MrlIndex); S(allow_tcq); S(using_qmatrix); S(base_q_idx);
    S(DeltaQYDc); S(DeltaQUDc); S(DeltaQUAc); S(DeltaQVDc); S(DeltaQVAc);
    S(segmentation_enabled); S(delta_q_present); S(CurrentQIndex);
#undef S
    I32(AV2D_qm_y) = R.qm[0];
    I32(AV2D_qm_u) = R.qm[1];
    I32(AV2D_qm_v) = R.qm[2];
    for (int s = 0; s < 8; s++)
        for (int f = 0; f < 3; f++) {
            U8(AV2D_FeatureEnabled + s * 3 + f) = R.FeatureEnabled[s][f];
            I16(AV2D_FeatureData + (s * 3 + f) * 2) = R.FeatureData[s][f];
        }
    memcpy(ctx + AV2D_SegQMLevel, R.SegQMLevel, sizeof R.SegQMLevel);
    memcpy(ctx + AV2D_QmDataPresent, R.QmDataPresent, sizeof R.QmDataPresent);
    memcpy(ctx + AV2D_UserQm, R.UserQm, sizeof R.UserQm);
    memcpy(ctx + AV2D_Quant, R.Quant, sizeof R.Quant);
}
static void push_dequant(void)
{
    for (int i = 0; i < 32; i++)
        for (int j = 0; j < 32; j++) I32(AV2D_Dequant + (i * 32 + j) * 4) = (int32_t)R.Dequant[i][j];
}
static int cmp_dequant(int tw, int th)
{
    for (int i = 0; i < th; i++)
        for (int j = 0; j < tw; j++)
            if (I32(AV2D_Dequant + (i * 32 + j) * 4) != R.Dequant[i][j]) return 0;
    return 1;
}

static void random_state(int bd)
{
    memset(&R, 0, sizeof R);
    R.BitDepth = bd;
    R.MaxQ = bd == 8 ? 255 : 303;
}

/* -------------------------------------------------------------- tests */
static void fill_dequant(int txSz, int mode)
{
    int b = R.BitDepth + 7;
    int tw = imin(32, av2_tx_width[txSz]), th = imin(32, av2_tx_height[txSz]);
    memset(R.Dequant, 0, sizeof R.Dequant);
    for (int i = 0; i < th; i++)
        for (int j = 0; j < tw; j++) {
            int64_t v;
            switch (mode) {
            case 0: v = (rnd() & 7) ? 0 : rrange(-(1 << b), (1 << b) - 1); break; /* sparse */
            case 1: v = rrange(-(1 << b), (1 << b) - 1); break;                    /* dense full */
            case 2: v = (rnd() & 1) ? -(1 << b) : (1 << b) - 1; break;              /* extremes */
            case 3: v = (i + j) & 1 ? (1 << b) - 1 : -(1 << b); break;              /* alternating */
            default: v = i + j < 4 ? rrange(-512, 511) : 0; break;                  /* low band */
            }
            R.Dequant[i][j] = v;
        }
}

static void reset_frames(int bd)
{
    for (int p = 0; p < 3; p++)
        for (int k = 0; k < FW * FH; k++) ref_frame[p][k] = asm_frame[p][k] = (uint16_t)(rnd() & ((1 << bd) - 1));
}

static int cmp_recon(int plane, int x, int y, int txSz)
{
    int w = 1 << av2_tx_width_log2[txSz], h = 1 << av2_tx_height_log2[txSz];
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            if (I32(AV2D_Residual + (i * 64 + j) * 4) != R.Residual[i][j]) return 0;
            int k = (y + i) * FW + x + j;
            if (asm_frame[plane][k] != ref_frame[plane][k]) return 0;
        }
    return 1;
}

static int is_lossless_ok(int txSz, int txType)
{
    return txType == IDTX || txSz == 0;
}

static long recon_cases;
static void test_inverse(void)
{
    for (int bd = 8; bd <= 10; bd += 2)
        for (int txSz = 0; txSz < 25; txSz++)
            for (int txType = 0; txType < 16; txType++)
                for (int var = 0; var < 12; var++) {
                    random_state(bd);
                    R.PlaneTxType = txType;
                    int plane = var % 3;
                    R.Lossless = var == 5 && is_lossless_ok(txSz, txType);
                    R.is_inter = var >= 6 && var < 9;
                    R.enable_inter_ddt = var >= 6;
                    R.use_intrabc = var == 8;
                    R.use_dpcm_y = R.use_dpcm_uv = var == 9 || var == 10;
                    R.YMode = var == 9 ? V_PRED : H_PRED;
                    R.UVMode = var == 10 ? V_PRED : 0;
                    fill_dequant(txSz, var % 5);
                    if (R.Lossless) /* Residual of lossless blocks is small (7.14.3) */
                        for (int i = 0; i < 32; i++)
                            for (int j = 0; j < 32; j++) R.Dequant[i][j] = R.Dequant[i][j] % 4096;
                    reset_frames(bd);
                    push_state();
                    push_dequant();
                    int x = 8 * rrange(0, 4), y = 4 * rrange(0, 8);
                    int rc = R15CALL(av2_reconstruct, plane, x, y, txSz);
                    ref_reconstruct(plane, x, y, txSz);
                    CHECK(rc == 0 && cmp_recon(plane, x, y, txSz),
                          "reconstruct bd=%d txSz=%d txType=%d var=%d rc=%d", bd, txSz, txType, var, rc);
                    recon_cases++;
                }
}

static long ist_cases;
static void test_ist(void)
{
    static const int types[2] = {DCT_DCT, ADST_ADST};
    for (int bd = 8; bd <= 10; bd += 2)
        for (int txSz = 0; txSz < 25; txSz++)
            for (int ti = 0; ti < 2; ti++)
                for (int stx = 1; stx <= 3; stx++)
                    for (int mode = 0; mode < 12; mode++)
                        for (int k = 0; k < 7; k++) {
                            random_state(bd);
                            R.PlaneTxType = types[ti];
                            R.sec_tx_type = stx;
                            R.YMode = mode;
                            R.is_inter = k == 6 && mode == 0;
                            int large = av2_tx_width[txSz] >= 8 && av2_tx_height[txSz] >= 8;
                            int nsets = (types[ti] == ADST_ADST && large) ? 4 : 7;
                            R.most_probable_stx_set = k % nsets;
                            R.AngleDeltaY = rrange(-3, 3);
                            R.MrlIndex = rrange(0, 3);
                            fill_dequant(txSz, (k + mode) % 5);
                            reset_frames(bd);
                            push_state();
                            push_dequant();
                            int rc = R15CALL(av2_reconstruct, 0, 16, 8, txSz);
                            ref_reconstruct(0, 16, 8, txSz);
                            CHECK(rc == 0 && cmp_recon(0, 16, 8, txSz),
                                  "IST bd=%d txSz=%d type=%d stx=%d mode=%d set=%d rc=%d", bd, txSz,
                                  types[ti], stx, mode, k, rc);
                            /* forward IST: bit exact against ref_fwd_ist */
                            fill_dequant(txSz, (k + mode) % 5);
                            push_dequant();
                            rc = R15CALL(av2_fwd_ist, txSz, 0, 0, 0);
                            ref_fwd_ist(txSz);
                            CHECK(rc == 0 && cmp_dequant(imin(32, av2_tx_width[txSz]),
                                                         imin(32, av2_tx_height[txSz])),
                                  "fwd IST bd=%d txSz=%d type=%d stx=%d mode=%d set=%d", bd, txSz,
                                  types[ti], stx, mode, k);
                            ist_cases++;
                        }
}

static long dq_cases;
static void test_dequant(void)
{
    for (int bd = 8; bd <= 10; bd += 2)
        for (int txSz = 0; txSz < 25; txSz++)
            for (int it = 0; it < 120; it++) {
                random_state(bd);
                int plane = it % 3;
                R.PlaneTxType = rrange(0, 15);
                R.Lossless = (it % 7) == 0;
                R.allow_tcq = it & 1;
                R.enable_fsc = (it >> 1) & 1;
                R.fsc_mode = (it >> 2) & 1;
                R.is_inter = (it >> 3) & 1;
                R.using_qmatrix = (it % 5) != 0;
                R.segment_id = rrange(0, 7);
                for (int p = 0; p < 3; p++) {
                    R.qm[p] = rrange(0, 15);
                    for (int s = 0; s < 16; s++) R.SegQMLevel[p][s] = (uint8_t)rrange(0, 15);
                }
                for (int l = 0; l < 15; l++) R.QmDataPresent[l] = rnd() & 1;
                for (size_t b = 0; b < sizeof R.UserQm; b++) ((uint8_t *)R.UserQm)[b] = (uint8_t)rrange(1, 255);
                R.base_q_idx = it < 6 ? (it < 3 ? 0 : R.MaxQ) : rrange(0, R.MaxQ);
                R.DeltaQYDc = rrange(-64, 63);
                R.DeltaQUDc = rrange(-64, 63);
                R.DeltaQUAc = rrange(-64, 63);
                R.DeltaQVDc = rrange(-64, 63);
                R.DeltaQVAc = rrange(-64, 63);
                R.BaseYDcDeltaQ = rrange(-32, 32);
                R.BaseUVDcDeltaQ = rrange(-32, 32);
                R.BaseUVAcDeltaQ = rrange(-32, 32);
                R.segmentation_enabled = (it >> 4) & 1;
                R.delta_q_present = (it >> 5) & 1;
                R.CurrentQIndex = rrange(1, R.MaxQ);
                for (int s = 0; s < 8; s++) {
                    R.FeatureEnabled[s][0] = rnd() & 1;
                    R.FeatureData[s][0] = (int16_t)rrange(-255, 255);
                }
                int tw = imin(32, av2_tx_width[txSz]), th = imin(32, av2_tx_height[txSz]);
                for (int c = 0; c < tw * th; c++) {
                    int kind = it % 4;
                    R.Quant[c] = kind == 0 ? rrange(-40, 40)
                               : kind == 1 ? (int32_t)(rnd() | (rnd() << 16)) >> (rnd() % 31)
                               : kind == 2 ? ((rnd() & 1) ? INT32_MAX : -INT32_MAX)
                                           : ((rnd() & 3) ? 0 : rrange(-100000, 100000));
                }
                push_state();
                int rc = R15CALL(av2_dequant, plane, txSz, 0, 0);
                ref_dequant(plane, txSz);
                CHECK(rc == 0 && cmp_dequant(tw, th), "dequant bd=%d txSz=%d it=%d", bd, txSz, it);
                CHECK(R15CALL(av2_get_dc_quant, plane, 0, 0, 0) == get_dc_quant(plane), "dc quant");
                CHECK(R15CALL(av2_get_ac_quant, plane, 0, 0, 0) == get_ac_quant(plane), "ac quant");
                /* save / get: CCTX rotation of two saved chroma planes */
                CHECK(R15CALL(av2_save_dequant, 1, txSz, 0, 0) == 0, "save_dequant");
                ref_save(1, txSz);
                fill_dequant(txSz, it % 4);
                push_dequant();
                CHECK(R15CALL(av2_save_dequant, 2, txSz, 0, 0) == 0, "save_dequant");
                ref_save(2, txSz);
                for (int cctx = 0; cctx < 7; cctx++)
                    for (int p = 1; p <= 2; p++) {
                        rc = R15CALL(av2_get_dequant, p, txSz, cctx, 0);
                        ref_get(p, txSz, cctx);
                        CHECK(rc == 0 && cmp_dequant(tw, th), "get_dequant txSz=%d cctx=%d p=%d", txSz,
                              cctx, p);
                    }
                CHECK(R15CALL(av2_get_dequant, 1, txSz, 7, 0) == 3, "cctx range");
                dq_cases++;
            }
}

/* Round trip: fwd then the decoder's inverse (Residual) for every lossy
 * size/type and both bit depths, residuals in [-(2^bd - 1), 2^bd - 1].
 * Bound: |error| <= 3% of 2^bd + 2.  The kernels are integer roundings of
 * orthogonal bases: max |K K^T / (4096 N) - I| is 0.95% for the DCT, 0.63%
 * for ADST/FDST 8 and 1.47% for DDTX 8 (computed from the attachment
 * values), so the transpose used as forward transform is exact only up to
 * about 1.5% per axis, 3% for the 2D pair, plus rounding.  The
 * 64-point sizes keep only the folded low band, so smooth residuals are
 * used there (pairwise-constant along 64-sample axes). */
static void test_roundtrip(void)
{
    static int32_t res[64 * 64], coeff[32 * 32];
    static uint8_t scratch[AV2_FWD_TXFM_SCRATCH_BYTES] __attribute__((aligned(16)));
    int worst = 0;
    for (int bd = 8; bd <= 10; bd += 2)
        for (int txSz = 0; txSz < 25; txSz++)
            for (int txType = 0; txType < 16; txType++)
                for (int it = 0; it < 6; it++) {
                    int W = av2_tx_width[txSz], H = av2_tx_height[txSz];
                    int mx = (1 << bd) - 1;
                    for (int i = 0; i < H; i++)
                        for (int j = 0; j < W; j++) {
                            int si = H == 64 ? i & ~1 : i, sj = W == 64 ? j & ~1 : j;
                            uint32_t hsh = (uint32_t)(si * 131 + sj * 7 + it * 977 + txType * 31) * 2654435761u;
                            res[i * W + j] = it == 0 ? mx : it == 1 ? -mx
                                           : (int)(hsh >> 8) % (2 * mx + 1) - mx;
                        }
                    int rc = av2_fwd_txfm(res, coeff, txSz, txType, bd, scratch);
                    CHECK(rc == 0, "fwd rc");
                    random_state(bd);
                    R.PlaneTxType = txType;
                    int tw = imin(32, W), th = imin(32, H);
                    memset(R.Dequant, 0, sizeof R.Dequant);
                    for (int i = 0; i < th; i++)
                        for (int j = 0; j < tw; j++) R.Dequant[i][j] = coeff[i * tw + j];
                    push_state();
                    push_dequant();
                    reset_frames(bd);
                    CHECK(R15CALL(av2_reconstruct, 0, 0, 0, txSz) == 0, "reconstruct rc");
                    int lim = 3 * mx / 100 + 2, bad = 0;
                    for (int i = 0; i < H; i++)
                        for (int j = 0; j < W; j++) {
                            int e = abs(I32(AV2D_Residual + (i * 64 + j) * 4) - res[i * W + j]);
                            if (e > worst) worst = e;
                            if (e > lim) bad = 1;
                        }
                    { int we = 0; for (int q = 0; q < H * W; q++) { int e = abs(I32(AV2D_Residual + ((q / W) * 64 + q % W) * 4) - res[q]); if (e > we) we = e; } CHECK(!bad, "round trip bd=%d txSz=%d txType=%d it=%d err=%d", bd, txSz, txType, it, we); }
                }
    printf("round trip worst |error| %d\n", worst);
    CHECK(av2_fwd_txfm(res, coeff, 25, 0, 8, scratch) == 1, "fwd einval");
}

int main(void)
{
    load_tables();
    ctx = aligned_alloc(64, AV2D_SIZE);
    memset(ctx, 0, AV2D_SIZE);
    static uint8_t frec[FR_SIZE] __attribute__((aligned(64)));
    for (int p = 0; p < 3; p++) asm_frame[p] = calloc(FW * FH, 2);
    *(uint16_t **)(frec + FR_y) = asm_frame[0];
    *(uint16_t **)(frec + FR_u) = asm_frame[1];
    *(uint16_t **)(frec + FR_v) = asm_frame[2];
    *(uint32_t *)(frec + FR_stride_y) = FW * 2;
    *(uint32_t *)(frec + FR_stride_uv) = FW * 2;
    *(uint8_t **)(ctx + AV2D_cur) = frec;
    test_dequant();
    test_inverse();
    test_ist();
    test_roundtrip();
    printf("dequant %ld, reconstruct %ld, IST %ld cases; %d failures\n", dq_cases, recon_cases,
           ist_cases, fails);
    return fails != 0;
}

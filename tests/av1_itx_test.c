/* av1_itx_test.c - verification of lib/media/av1_itx.asm.
 *
 * (a) av1_reconstruct against an independent C transcription of spec 7.12.3
 *     and 7.13 (written from the spec text below, not from the assembly):
 *     every TX size x every PlaneTxType the spec defines at that size, at
 *     BitDepth 8 and 10, with impulse blocks, dense random blocks and sparse
 *     large-magnitude blocks (exercising the 0xFFFFFF mask, the Dequant clip
 *     and the H clamps), random flips/planes/quantizer state/quantizer
 *     matrices, plus lossless WHT blocks.  CurrFrame is compared over the
 *     whole plane buffer, so writes outside the block are detected too.
 * (b) av1_dc_q / av1_ac_q spot values transcribed from the spec tables
 *     Dc_Qlookup / Ac_Qlookup (7.12.2), Clip3 of the index, and
 *     av1_get_dc_quant / av1_get_ac_quant with segmentation and delta q.
 * (c) av1_fwd_txfm followed by the inverse (the C reference, bit-exact
 *     with the assembly per (a)) reproduces the residual within the stated
 *     bound for every size/type; an encoder-style round trip through
 *     av1_reconstruct at qindex 0; and av1_fwd_wht4x4 + lossless
 *     av1_reconstruct reproduces the source exactly.
 *
 * The quantizer tables and matrices for the reference are parsed from the
 * checked-in lib/media/av1_quant_tables.inc and lib/media/av1_qm.inc
 * (themselves verified against the spec by `make spec-tables-verify`). */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av1_itx_offsets.gen.h"

/* av1_kernels.asm: fills a context's kernel table (AV1_SIMD_* flags). */
extern void av1_select_kernels(void *kt, uint32_t simd);

/* ------------------------------------------------------------ asm side */
extern int av1_dc_q(void);
extern int av1_ac_q(void);
extern int av1_get_dc_quant(void);
extern int av1_get_ac_quant(void);
extern int av1_reconstruct(void);
extern int av1_fwd_txfm(const int32_t *src, int32_t *dst, int txSz,
                        int txType, int bitDepth, void *scratch);
extern void av1_fwd_wht4x4(const int32_t *src, int32_t *dst);

/* itx_call(ctx, fn, a, b, c, d): calls a decoder-internal routine with
 * r15 = ctx and (edi, esi, edx, ecx) = (a, b, c, d); returns eax. */
int itx_call(void *ctx, void *fn, int a, int b, int c, int d);
__asm__(".text\n"
        ".globl itx_call\n"
        "itx_call:\n"
        "  push %r15\n"
        "  mov %rdi, %r15\n"
        "  mov %rsi, %rax\n"
        "  mov %edx, %edi\n"
        "  mov %ecx, %esi\n"
        "  mov %r8d, %edx\n"
        "  mov %r9d, %ecx\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");

static uint8_t *g_ctx;
static int failures;

#define CTX_I32(f) (*(int32_t *)(g_ctx + AV1D_##f))

static int fail(const char *what)
{
    if (failures < 60)
        fprintf(stderr, "FAIL: %s\n", what);
    failures++;
    return 0;
}

/* ------------------------------------------------------------- spec values */
enum { TX_4X4, TX_8X8, TX_16X16, TX_32X32, TX_64X64, TX_4X8, TX_8X4,
       TX_8X16, TX_16X8, TX_16X32, TX_32X16, TX_32X64, TX_64X32, TX_4X16,
       TX_16X4, TX_8X32, TX_32X8, TX_16X64, TX_64X16, TX_SIZES_ALL };
enum { DCT_DCT, ADST_DCT, DCT_ADST, ADST_ADST, FLIPADST_DCT, DCT_FLIPADST,
       FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST, IDTX, V_DCT, H_DCT,
       V_ADST, H_ADST, V_FLIPADST, H_FLIPADST, TX_TYPES };

static const int Tx_Width_Log2[TX_SIZES_ALL] = {
    2, 3, 4, 5, 6, 2, 3, 3, 4, 4, 5, 5, 6, 2, 4, 3, 5, 4, 6 };
static const int Tx_Height_Log2[TX_SIZES_ALL] = {
    2, 3, 4, 5, 6, 3, 2, 4, 3, 5, 4, 6, 5, 4, 2, 5, 3, 6, 4 };
static const int Transform_Row_Shift[TX_SIZES_ALL] = {
    0, 1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2 };
static const int Qm_Offset[TX_SIZES_ALL] = {
    0, 16, 80, 336, 336, 1360, 1392, 1424, 1552, 1680, 2192,
    336, 336, 2704, 2768, 2832, 3088, 1680, 2192 };
static const int Cos128_Lookup[65] = {
    4096, 4095, 4091, 4085, 4076, 4065, 4052, 4036,
    4017, 3996, 3973, 3948, 3920, 3889, 3857, 3822,
    3784, 3745, 3703, 3659, 3612, 3564, 3513, 3461,
    3406, 3349, 3290, 3229, 3166, 3102, 3035, 2967,
    2896, 2824, 2751, 2675, 2598, 2520, 2440, 2359,
    2276, 2191, 2106, 2019, 1931, 1842, 1751, 1660,
    1567, 1474, 1380, 1285, 1189, 1092, 995, 897,
    799, 700, 601, 501, 401, 301, 201, 101, 0 };

#define QM_TOTAL_SIZE 3344
static int Dc_Qlookup[3][256], Ac_Qlookup[3][256];
static int Quantizer_Matrix[15][2][QM_TOTAL_SIZE];

/* Read the integers that follow `label:` on its `dw` lines. */
static int parse_words(const char *path, const char *label, int *out, int n)
{
    FILE *f = fopen(path, "r");
    char line[4096];
    int found = 0, count = 0;
    size_t ll = strlen(label);
    if (!f) {
        fprintf(stderr, "cannot open %s\n", path);
        exit(2);
    }
    while (fgets(line, sizeof line, f)) {
        if (!found) {
            if (!strncmp(line, label, ll) && line[ll] == ':')
                found = 1;
            continue;
        }
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (strncmp(p, "dw", 2))
            break;
        p += 2;
        while (*p) {
            char *e;
            long v = strtol(p, &e, 10);
            if (e == p) {
                p++;
                continue;
            }
            if (count < n)
                out[count] = (int)v;
            count++;
            p = e;
        }
    }
    fclose(f);
    if (count != n) {
        fprintf(stderr, "%s: %s has %d values, expected %d\n", path, label,
                count, n);
        exit(2);
    }
    return count;
}

static void load_tables(void)
{
    const char *qt = "lib/media/av1_quant_tables.inc";
    parse_words(qt, "av1_dc_qlookup8", Dc_Qlookup[0], 256);
    parse_words(qt, "av1_dc_qlookup10", Dc_Qlookup[1], 256);
    parse_words(qt, "av1_dc_qlookup12", Dc_Qlookup[2], 256);
    parse_words(qt, "av1_ac_qlookup8", Ac_Qlookup[0], 256);
    parse_words(qt, "av1_ac_qlookup10", Ac_Qlookup[1], 256);
    parse_words(qt, "av1_ac_qlookup12", Ac_Qlookup[2], 256);
    parse_words("lib/media/av1_qm.inc", "av1_qm_table",
                &Quantizer_Matrix[0][0][0], 15 * 2 * QM_TOTAL_SIZE);
}

/* ------------------------------------------------- reference: spec 7.12.2 */
static int Clip3(int lo, int hi, int x) { return x < lo ? lo : x > hi ? hi : x; }

static int64_t Round2(int64_t x, int n)
{
    if (n == 0)
        return x;
    return (x + ((int64_t)1 << (n - 1))) >> n;
}

static int ref_BitDepth;

static int dc_q(int b) { return Dc_Qlookup[(ref_BitDepth - 8) >> 1][Clip3(0, 255, b)]; }
static int ac_q(int b) { return Ac_Qlookup[(ref_BitDepth - 8) >> 1][Clip3(0, 255, b)]; }

/* get_qindex (7.12.2).  Also linked as av1_get_qidx for the assembly (the
 * frame layer owns that symbol in the decoder); it reads g_ctx. */
static int seg_feature_active_idx(int idx, int feature)
{
    return CTX_I32(segmentation_enabled) &&
           g_ctx[AV1D_FeatureEnabled + idx * 8 + feature];
}

int av1_get_qidx(int ignoreDeltaQ, int segmentId)
{
    int base_q_idx = CTX_I32(base_q_idx);
    int delta_q_present = CTX_I32(delta_q_present);
    int CurrentQIndex = CTX_I32(CurrentQIndex);
    if (seg_feature_active_idx(segmentId, 0)) {
        int data = *(int16_t *)(g_ctx + AV1D_FeatureData +
                                (segmentId * 8 + 0) * 2);
        int qindex = base_q_idx + data;
        if (ignoreDeltaQ == 0 && delta_q_present == 1)
            qindex = CurrentQIndex + data;
        return Clip3(0, 255, qindex);
    }
    if (ignoreDeltaQ == 0 && delta_q_present == 1)
        return CurrentQIndex;
    return base_q_idx;
}

static int get_dc_quant(int plane)
{
    int seg = CTX_I32(segment_id);
    if (plane == 0)
        return dc_q(av1_get_qidx(0, seg) + CTX_I32(DeltaQYDc));
    if (plane == 1)
        return dc_q(av1_get_qidx(0, seg) + CTX_I32(DeltaQUDc));
    return dc_q(av1_get_qidx(0, seg) + CTX_I32(DeltaQVDc));
}

static int get_ac_quant(int plane)
{
    int seg = CTX_I32(segment_id);
    if (plane == 0)
        return ac_q(av1_get_qidx(0, seg));
    if (plane == 1)
        return ac_q(av1_get_qidx(0, seg) + CTX_I32(DeltaQUAc));
    return ac_q(av1_get_qidx(0, seg) + CTX_I32(DeltaQVAc));
}

/* ------------------------------------------------- reference: spec 7.13.2 */
static int32_t T[64];
static int ref_r;

static int brev(int numBits, int x)
{
    int t = 0;
    for (int i = 0; i < numBits; i++) {
        int bit = (x >> i) & 1;
        t += bit << (numBits - 1 - i);
    }
    return t;
}

static int cos128(int angle)
{
    int angle2 = angle & 255;
    if (angle2 <= 64)
        return Cos128_Lookup[angle2];
    if (angle2 <= 128)
        return Cos128_Lookup[128 - angle2] * -1;
    if (angle2 <= 192)
        return Cos128_Lookup[angle2 - 128] * -1;
    return Cos128_Lookup[256 - angle2];
}

static int sin128(int angle) { return cos128(angle - 64); }

static void B(int a, int b, int angle, int flip)
{
    int64_t x = (int64_t)T[a] * cos128(angle) - (int64_t)T[b] * sin128(angle);
    int64_t y = (int64_t)T[a] * sin128(angle) + (int64_t)T[b] * cos128(angle);
    T[a] = (int32_t)Round2(x, 12);
    T[b] = (int32_t)Round2(y, 12);
    if (flip) {
        int32_t t = T[a];
        T[a] = T[b];
        T[b] = t;
    }
}

static int32_t clampr(int64_t v)
{
    int64_t lo = -((int64_t)1 << (ref_r - 1)), hi = ((int64_t)1 << (ref_r - 1)) - 1;
    return (int32_t)(v < lo ? lo : v > hi ? hi : v);
}

static void H(int a, int b, int f)
{
    if (f) {
        H(b, a, 0);
        return;
    }
    int64_t x = T[a], y = T[b];
    T[a] = clampr(x + y);
    T[b] = clampr(x - y);
}

static void idct_permute(int n)
{
    int32_t copyT[64];
    memcpy(copyT, T, sizeof copyT);
    for (int i = 0; i < (1 << n); i++)
        T[i] = copyT[brev(n, i)];
}

static void idct(int n)
{
    idct_permute(n);
    if (n == 6)
        for (int i = 0; i < 16; i++) B(32 + i, 63 - i, 63 - 4 * brev(4, i), 0);
    if (n >= 5)
        for (int i = 0; i < 8; i++) B(16 + i, 31 - i, 6 + (brev(3, 7 - i) << 3), 0);
    if (n == 6)
        for (int i = 0; i < 16; i++) H(32 + i * 2, 33 + i * 2, i & 1);
    if (n >= 4)
        for (int i = 0; i < 4; i++) B(8 + i, 15 - i, 12 + (brev(2, 3 - i) << 4), 0);
    if (n >= 5)
        for (int i = 0; i < 8; i++) H(16 + 2 * i, 17 + 2 * i, i & 1);
    if (n == 6)
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 2; j++)
                B(62 - i * 4 - j, 33 + i * 4 + j, 60 - 16 * brev(2, i) + 64 * j, 1);
    if (n >= 3)
        for (int i = 0; i < 2; i++) B(4 + i, 7 - i, 56 - 32 * i, 0);
    if (n >= 4)
        for (int i = 0; i < 4; i++) H(8 + 2 * i, 9 + 2 * i, i & 1);
    if (n >= 5)
        for (int i = 0; i < 2; i++)
            for (int j = 0; j < 2; j++)
                B(30 - 4 * i - j, 17 + 4 * i + j, 24 + (j << 6) + ((1 - i) << 5), 1);
    if (n == 6)
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 2; j++) H(32 + i * 4 + j, 35 + i * 4 - j, i & 1);
    for (int i = 0; i < 2; i++) B(2 * i, 2 * i + 1, 32 + 16 * i, 1 - i);
    if (n >= 3)
        for (int i = 0; i < 2; i++) H(4 + 2 * i, 5 + 2 * i, i);
    if (n >= 4)
        for (int i = 0; i < 2; i++) B(14 - i, 9 + i, 48 + 64 * i, 1);
    if (n >= 5)
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 2; j++) H(16 + 4 * i + j, 19 + 4 * i - j, i & 1);
    if (n == 6)
        for (int i = 0; i < 2; i++)
            for (int j = 0; j < 4; j++)
                B(61 - i * 8 - j, 34 + i * 8 + j, 56 - i * 32 + (j >> 1) * 64, 1);
    for (int i = 0; i < 2; i++) H(i, 3 - i, 0);
    if (n >= 3)
        B(6, 5, 32, 1);
    if (n >= 4)
        for (int i = 0; i < 2; i++)
            for (int j = 0; j < 2; j++) H(8 + 4 * i + j, 11 + 4 * i - j, i);
    if (n >= 5)
        for (int i = 0; i < 4; i++) B(29 - i, 18 + i, 48 + (i >> 1) * 64, 1);
    if (n == 6)
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 4; j++) H(32 + 8 * i + j, 39 + 8 * i - j, i & 1);
    if (n >= 3)
        for (int i = 0; i < 4; i++) H(i, 7 - i, 0);
    if (n >= 4)
        for (int i = 0; i < 2; i++) B(13 - i, 10 + i, 32, 1);
    if (n >= 5)
        for (int i = 0; i < 2; i++)
            for (int j = 0; j < 4; j++) H(16 + i * 8 + j, 23 + i * 8 - j, i);
    if (n == 6)
        for (int i = 0; i < 8; i++) B(59 - i, 36 + i, i < 4 ? 48 : 112, 1);
    if (n >= 4)
        for (int i = 0; i < 8; i++) H(i, 15 - i, 0);
    if (n >= 5)
        for (int i = 0; i < 4; i++) B(27 - i, 20 + i, 32, 1);
    if (n == 6)
        for (int i = 0; i < 8; i++) {
            H(32 + i, 47 - i, 0);
            H(48 + i, 63 - i, 1);
        }
    if (n >= 5)
        for (int i = 0; i < 16; i++) H(i, 31 - i, 0);
    if (n == 6)
        for (int i = 0; i < 8; i++) B(55 - i, 40 + i, 32, 1);
    if (n == 6)
        for (int i = 0; i < 32; i++) H(i, 63 - i, 0);
}

static void adst_in_permute(int n)
{
    int n0 = 1 << n;
    int32_t copyT[64];
    memcpy(copyT, T, sizeof copyT);
    for (int i = 0; i < n0; i++) {
        int idx = (i & 1) ? (i - 1) : (n0 - i - 1);
        T[i] = copyT[idx];
    }
}

static void adst_out_permute(int n)
{
    int n0 = 1 << n;
    int32_t copyT[64];
    memcpy(copyT, T, sizeof copyT);
    for (int i = 0; i < n0; i++) {
        int a = (i >> 3) & 1;
        int b = ((i >> 2) & 1) ^ ((i >> 3) & 1);
        int c = ((i >> 1) & 1) ^ ((i >> 2) & 1);
        int d = (i & 1) ^ ((i >> 1) & 1);
        int idx = ((d << 3) | (c << 2) | (b << 1) | a) >> (4 - n);
        T[i] = (i & 1) ? (-copyT[idx]) : copyT[idx];
    }
}

static void iadst4(void)
{
    const int64_t SINPI_1_9 = 1321, SINPI_2_9 = 2482, SINPI_3_9 = 3344,
                  SINPI_4_9 = 3803;
    int64_t s[7], x[4];
    s[0] = SINPI_1_9 * T[0];
    s[1] = SINPI_2_9 * T[0];
    s[2] = SINPI_3_9 * T[1];
    s[3] = SINPI_4_9 * T[2];
    s[4] = SINPI_1_9 * T[2];
    s[5] = SINPI_2_9 * T[3];
    s[6] = SINPI_4_9 * T[3];
    int64_t a7 = (int64_t)T[0] - T[2];
    int64_t b7 = a7 + T[3];
    s[0] = s[0] + s[3];
    s[1] = s[1] - s[4];
    s[3] = s[2];
    s[2] = SINPI_3_9 * b7;
    s[0] = s[0] + s[5];
    s[1] = s[1] - s[6];
    x[0] = s[0] + s[3];
    x[1] = s[1] + s[3];
    x[2] = s[2];
    x[3] = s[0] + s[1];
    x[3] = x[3] - s[3];
    for (int i = 0; i < 4; i++)
        T[i] = (int32_t)Round2(x[i], 12);
}

static void iadst8(void)
{
    adst_in_permute(3);
    for (int i = 0; i < 4; i++) B(2 * i, 2 * i + 1, 60 - 16 * i, 1);
    for (int i = 0; i < 4; i++) H(i, 4 + i, 0);
    for (int i = 0; i < 2; i++) B(4 + 3 * i, 5 + i, 48 - 32 * i, 1);
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 2; j++) H(4 * j + i, 2 + 4 * j + i, 0);
    for (int i = 0; i < 2; i++) B(2 + 4 * i, 3 + 4 * i, 32, 1);
    adst_out_permute(3);
}

static void iadst16(void)
{
    adst_in_permute(4);
    for (int i = 0; i < 8; i++) B(2 * i, 2 * i + 1, 62 - 8 * i, 1);
    for (int i = 0; i < 8; i++) H(i, 8 + i, 0);
    for (int i = 0; i < 2; i++) {
        B(8 + 2 * i, 9 + 2 * i, 56 - 32 * i, 1);
        B(13 + 2 * i, 12 + 2 * i, 8 + 32 * i, 1);
    }
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 2; j++) H(8 * j + i, 4 + 8 * j + i, 0);
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 2; j++) B(4 + 8 * j + 3 * i, 5 + 8 * j + i, 48 - 32 * i, 1);
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 4; j++) H(4 * j + i, 2 + 4 * j + i, 0);
    for (int i = 0; i < 4; i++) B(2 + 4 * i, 3 + 4 * i, 32, 1);
    adst_out_permute(4);
}

static void iadst(int n)
{
    if (n == 2)
        iadst4();
    else if (n == 3)
        iadst8();
    else
        iadst16();
}

static void iwht(int shift)
{
    int32_t a = T[0] >> shift, c = T[1] >> shift, d = T[2] >> shift,
            b = T[3] >> shift;
    a += c;
    d -= b;
    int32_t e = (a - d) >> 1;
    b = e - b;
    c = e - c;
    a -= b;
    d += c;
    T[0] = a;
    T[1] = b;
    T[2] = c;
    T[3] = d;
}

static void iidentity(int n)
{
    for (int i = 0; i < (1 << n); i++) {
        if (n == 2)
            T[i] = (int32_t)Round2((int64_t)T[i] * 5793, 12);
        else if (n == 3)
            T[i] = T[i] * 2;
        else if (n == 4)
            T[i] = (int32_t)Round2((int64_t)T[i] * 11586, 12);
        else
            T[i] = T[i] * 4;
    }
}

/* ------------------------------------------------- reference: spec 7.13.3 */
static int32_t Dequant[64][64], Residual[64][64];

static int row_is_dct(int t) { return t == DCT_DCT || t == ADST_DCT || t == FLIPADST_DCT || t == H_DCT; }
static int row_is_adst(int t)
{
    return t == DCT_ADST || t == ADST_ADST || t == DCT_FLIPADST ||
           t == FLIPADST_FLIPADST || t == ADST_FLIPADST || t == FLIPADST_ADST ||
           t == H_ADST || t == H_FLIPADST;
}
static int col_is_dct(int t) { return t == DCT_DCT || t == DCT_ADST || t == DCT_FLIPADST || t == V_DCT; }
static int col_is_adst(int t)
{
    return t == ADST_DCT || t == ADST_ADST || t == FLIPADST_DCT ||
           t == FLIPADST_FLIPADST || t == ADST_FLIPADST || t == FLIPADST_ADST ||
           t == V_ADST || t == V_FLIPADST;
}

/* Whether the spec defines the 1D transforms PlaneTxType selects at txSz. */
static int type_valid(int txSz, int t)
{
    int lw = Tx_Width_Log2[txSz], lh = Tx_Height_Log2[txSz];
    int rk = row_is_dct(t) ? 0 : row_is_adst(t) ? 1 : 2;
    int ck = col_is_dct(t) ? 0 : col_is_adst(t) ? 1 : 2;
    if ((rk == 1 && lw > 4) || (rk == 2 && lw > 5))
        return 0;
    if ((ck == 1 && lh > 4) || (ck == 2 && lh > 5))
        return 0;
    return 1;
}

static void inverse_transform_2d(int txSz, int Lossless, int PlaneTxType,
                                 int BitDepth)
{
    int log2W = Tx_Width_Log2[txSz], log2H = Tx_Height_Log2[txSz];
    int w = 1 << log2W, h = 1 << log2H;
    int rowShift = Lossless ? 0 : Transform_Row_Shift[txSz];
    int colShift = Lossless ? 0 : 4;
    int rowClampRange = BitDepth + 8;
    int colClampRange = BitDepth + 6 > 16 ? BitDepth + 6 : 16;
    for (int i = 0; i < h; i++) {
        for (int j = 0; j < w; j++)
            T[j] = (i < 32 && j < 32) ? Dequant[i][j] : 0;
        if (abs(log2W - log2H) == 1)
            for (int j = 0; j < w; j++)
                T[j] = (int32_t)Round2((int64_t)T[j] * 2896, 12);
        ref_r = rowClampRange;
        if (Lossless)
            iwht(2);
        else if (row_is_dct(PlaneTxType))
            idct(log2W);
        else if (row_is_adst(PlaneTxType))
            iadst(log2W);
        else
            iidentity(log2W);
        for (int j = 0; j < w; j++)
            Residual[i][j] = (int32_t)Round2(T[j], rowShift);
    }
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++)
            Residual[i][j] = Clip3(-(1 << (colClampRange - 1)),
                                   (1 << (colClampRange - 1)) - 1, Residual[i][j]);
    for (int j = 0; j < w; j++) {
        for (int i = 0; i < h; i++)
            T[i] = Residual[i][j];
        ref_r = colClampRange;
        if (Lossless)
            iwht(0);
        else if (col_is_dct(PlaneTxType))
            idct(log2H);
        else if (col_is_adst(PlaneTxType))
            iadst(log2H);
        else
            iidentity(log2H);
        for (int i = 0; i < h; i++)
            Residual[i][j] = (int32_t)Round2(T[i], colShift);
    }
}

/* ------------------------------------------------- reference: spec 7.12.3 */
static void ref_reconstruct(int plane, int x, int y, int txSz, uint16_t *buf,
                            int stridePx)
{
    int BitDepth = CTX_I32(BitDepth);
    int PlaneTxType = CTX_I32(PlaneTxType);
    int Lossless = CTX_I32(Lossless);
    int segment_id = CTX_I32(segment_id);
    const int32_t *Quant = (const int32_t *)(g_ctx + AV1D_Quant);
    int dqDenom;
    if (txSz == TX_32X32 || txSz == TX_16X32 || txSz == TX_32X16 ||
        txSz == TX_16X64 || txSz == TX_64X16)
        dqDenom = 2;
    else if (txSz == TX_64X64 || txSz == TX_32X64 || txSz == TX_64X32)
        dqDenom = 4;
    else
        dqDenom = 1;
    int log2W = Tx_Width_Log2[txSz], log2H = Tx_Height_Log2[txSz];
    int w = 1 << log2W, h = 1 << log2H;
    int tw = w < 32 ? w : 32, th = h < 32 ? h : 32;
    int flipUD = PlaneTxType == FLIPADST_DCT || PlaneTxType == FLIPADST_ADST ||
                 PlaneTxType == V_FLIPADST || PlaneTxType == FLIPADST_FLIPADST;
    int flipLR = PlaneTxType == DCT_FLIPADST || PlaneTxType == ADST_FLIPADST ||
                 PlaneTxType == H_FLIPADST || PlaneTxType == FLIPADST_FLIPADST;
    int level = g_ctx[AV1D_SegQMLevel + plane * 8 + segment_id];
    ref_BitDepth = BitDepth;
    memset(Dequant, 0, sizeof Dequant);
    for (int i = 0; i < th; i++)
        for (int j = 0; j < tw; j++) {
            int64_t q = (i == 0 && j == 0) ? get_dc_quant(plane) : get_ac_quant(plane);
            int64_t q2;
            if (CTX_I32(using_qmatrix) == 1 && PlaneTxType < IDTX && level < 15)
                q2 = Round2(q * Quantizer_Matrix[level][plane > 0][Qm_Offset[txSz] + i * tw + j], 5);
            else
                q2 = q;
            int64_t dq = (int64_t)Quant[i * tw + j] * q2;
            int64_t sign = dq < 0 ? -1 : 1;
            int64_t dq2 = sign * ((dq < 0 ? -dq : dq) & 0xFFFFFF) / dqDenom;
            int64_t lim = (int64_t)1 << (7 + BitDepth);
            Dequant[i][j] = (int32_t)(dq2 < -lim ? -lim : dq2 > lim - 1 ? lim - 1 : dq2);
        }
    inverse_transform_2d(txSz, Lossless, PlaneTxType, BitDepth);
    int pixMax = (1 << BitDepth) - 1;
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int xx = flipLR ? (w - j - 1) : j;
            int yy = flipUD ? (h - i - 1) : i;
            uint16_t *p = &buf[(y + yy) * stridePx + x + xx];
            *p = (uint16_t)Clip3(0, pixMax, *p + Residual[i][j]);
        }
}

/* --------------------------------------------------------------- harness */
static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}
static int rndi(int lo, int hi) { return lo + (int)(rnd() % (uint64_t)(hi - lo + 1)); }

#define PW 96               /* plane width/height in samples */
#define PSTRIDE (PW * 2)    /* bytes */
static uint16_t *planes[3], *ref_planes[3];
static uint8_t *fr;

static int32_t *ctx_quant(void) { return (int32_t *)(g_ctx + AV1D_Quant); }

static void setup_ctx(void)
{
    g_ctx = aligned_alloc(64, (AV1D_SIZE + 63) & ~63u);
    memset(g_ctx, 0, AV1D_SIZE);
    __builtin_cpu_init();
    av1_select_kernels((uint8_t *)g_ctx + AV1D_kt, __builtin_cpu_supports("avx2") ? 1u : 0u);
    fr = aligned_alloc(64, (FR_SIZE + 63) & ~63u);
    memset(fr, 0, FR_SIZE);
    for (int p = 0; p < 3; p++) {
        planes[p] = malloc(PW * PSTRIDE);
        ref_planes[p] = malloc(PW * PSTRIDE);
    }
    *(uint8_t **)(fr + FR_y) = (uint8_t *)planes[0];
    *(uint8_t **)(fr + FR_u) = (uint8_t *)planes[1];
    *(uint8_t **)(fr + FR_v) = (uint8_t *)planes[2];
    *(uint32_t *)(fr + FR_stride_y) = PSTRIDE;
    *(uint32_t *)(fr + FR_stride_uv) = PSTRIDE;
    *(uint8_t **)(g_ctx + AV1D_cur) = fr;
}

/* Random quantizer state: base_q_idx, deltas, segmentation, delta q,
 * quantizer matrices (or the fixed state given by qidx >= 0). */
static void random_quant_state(int BitDepth, int qidx)
{
    CTX_I32(BitDepth) = BitDepth;
    if (qidx >= 0) {
        CTX_I32(base_q_idx) = qidx;
        CTX_I32(DeltaQYDc) = CTX_I32(DeltaQUDc) = CTX_I32(DeltaQUAc) = 0;
        CTX_I32(DeltaQVDc) = CTX_I32(DeltaQVAc) = 0;
        CTX_I32(segmentation_enabled) = 0;
        CTX_I32(delta_q_present) = 0;
        CTX_I32(using_qmatrix) = 0;
        CTX_I32(segment_id) = 0;
        return;
    }
    CTX_I32(base_q_idx) = rndi(0, 255);
    CTX_I32(DeltaQYDc) = rndi(-64, 63);
    CTX_I32(DeltaQUDc) = rndi(-64, 63);
    CTX_I32(DeltaQUAc) = rndi(-64, 63);
    CTX_I32(DeltaQVDc) = rndi(-64, 63);
    CTX_I32(DeltaQVAc) = rndi(-64, 63);
    CTX_I32(segmentation_enabled) = rndi(0, 1);
    CTX_I32(delta_q_present) = rndi(0, 1);
    CTX_I32(CurrentQIndex) = rndi(1, 255);
    CTX_I32(segment_id) = rndi(0, 7);
    for (int s = 0; s < 8; s++) {
        g_ctx[AV1D_FeatureEnabled + s * 8] = (uint8_t)rndi(0, 1);
        *(int16_t *)(g_ctx + AV1D_FeatureData + s * 16) = (int16_t)rndi(-255, 255);
    }
    CTX_I32(using_qmatrix) = rndi(0, 1);
    for (int i = 0; i < 24; i++)
        g_ctx[AV1D_SegQMLevel + i] = (uint8_t)rndi(0, 15);
}

static void random_planes(int BitDepth)
{
    for (int p = 0; p < 3; p++) {
        for (int i = 0; i < PW * PW; i++)
            planes[p][i] = (uint16_t)rndi(0, (1 << BitDepth) - 1);
        memcpy(ref_planes[p], planes[p], PW * PSTRIDE);
    }
}

static const char *size_name[TX_SIZES_ALL] = {
    "4x4", "8x8", "16x16", "32x32", "64x64", "4x8", "8x4", "8x16", "16x8",
    "16x32", "32x16", "32x64", "64x32", "4x16", "16x4", "8x32", "32x8",
    "16x64", "64x16" };

/* Run asm and reference on the current Quant/state; compare all planes. */
static int run_compare(int plane, int txSz, const char *what)
{
    int x = rndi(0, 3) * 4, y = rndi(0, 3) * 4;
    int st = itx_call(g_ctx, (void *)av1_reconstruct, plane, x, y, txSz);
    if (st != 0) {
        char m[160];
        snprintf(m, sizeof m, "%s: av1_reconstruct status %d (%s type %d)", what,
                 st, size_name[txSz], CTX_I32(PlaneTxType));
        return fail(m);
    }
    ref_reconstruct(plane, x, y, txSz, ref_planes[plane], PW);
    for (int p = 0; p < 3; p++)
        if (memcmp(planes[p], ref_planes[p], PW * PSTRIDE)) {
            char m[200];
            snprintf(m, sizeof m, "%s: %s type %d plane %d bd %d lossless %d mismatch",
                     what, size_name[txSz], CTX_I32(PlaneTxType), plane,
                     CTX_I32(BitDepth), CTX_I32(Lossless));
            return fail(m);
        }
    return 1;
}

static long checks;

static void test_inverse(void)
{
    int32_t *Quant = ctx_quant();
    for (int bdi = 0; bdi < 2; bdi++) {
        int bd = bdi ? 10 : 8;
        for (int txSz = 0; txSz < TX_SIZES_ALL; txSz++) {
            int tw = 1 << Tx_Width_Log2[txSz], th = 1 << Tx_Height_Log2[txSz];
            if (tw > 32) tw = 32;
            if (th > 32) th = 32;
            int n = tw * th;
            for (int type = 0; type < TX_TYPES; type++) {
                CTX_I32(PlaneTxType) = type;
                CTX_I32(Lossless) = 0;
                if (!type_valid(txSz, type)) {
                    random_quant_state(bd, -1);
                    memset(Quant, 0, 1024 * 4);
                    Quant[0] = 1;
                    int st = itx_call(g_ctx, (void *)av1_reconstruct, 0, 0, 0, txSz);
                    if (st != 3 /* AV1_EFORMAT */) {
                        char m[120];
                        snprintf(m, sizeof m, "%s type %d: undefined 1D transform "
                                 "returned %d, not AV1_EFORMAT", size_name[txSz], type, st);
                        fail(m);
                    }
                    checks++;
                    continue;
                }
                /* impulse responses: every position for blocks up to 256
                 * coefficients, every step-th (plus the last) above */
                int step = n <= 256 ? 1 : n / 128 + 1;
                for (int pos = 0; pos < n; pos += (pos + step < n || pos == n - 1) ? step : (n - 1 - pos)) {
                    static const int mags[4] = { 1, 37, 1000, 1 << 16 };
                    random_quant_state(bd, -1);
                    random_planes(bd);
                    memset(Quant, 0, 1024 * 4);
                    Quant[pos] = mags[rndi(0, 3)] * (rndi(0, 1) ? 1 : -1);
                    run_compare(rndi(0, 2), txSz, "impulse");
                    checks++;
                    if (pos == n - 1)
                        break;
                }
                for (int k = 0; k < 6; k++) {
                    random_quant_state(bd, -1);
                    random_planes(bd);
                    memset(Quant, 0, 1024 * 4);
                    if (k < 2) {            /* dense, typical magnitudes */
                        for (int i = 0; i < n; i++)
                            Quant[i] = rndi(-40, 40);
                    } else if (k < 4) {     /* dense, large: clamps engaged */
                        for (int i = 0; i < n; i++)
                            Quant[i] = rndi(-(1 << 20), 1 << 20);
                    } else {                /* sparse, beyond the 24-bit mask */
                        for (int c = 0; c < 12; c++)
                            Quant[rndi(0, n - 1)] = (int32_t)(rnd() >> 40) * (rndi(0, 1) ? 1 : -1);
                    }
                    run_compare(rndi(0, 2), txSz, "random");
                    checks++;
                }
            }
        }
        /* Lossless (WHT), TX_4X4 only */
        for (int k = 0; k < 400; k++) {
            random_quant_state(bd, -1);
            random_planes(bd);
            CTX_I32(Lossless) = 1;
            CTX_I32(PlaneTxType) = rndi(0, 15);
            memset(Quant, 0, 1024 * 4);
            for (int i = 0; i < 16; i++)
                Quant[i] = k < 200 ? rndi(-300, 300) : rndi(-(1 << 18), 1 << 18);
            run_compare(rndi(0, 2), TX_4X4, "lossless");
            checks++;
        }
        CTX_I32(Lossless) = 1;
        if (itx_call(g_ctx, (void *)av1_reconstruct, 0, 0, 0, TX_8X8) != 3 /* AV1_EFORMAT */)
            fail("Lossless with txSz != TX_4X4 not rejected");
        CTX_I32(Lossless) = 0;
    }
    if (itx_call(g_ctx, (void *)av1_reconstruct, 0, 0, 0, TX_SIZES_ALL) != 1)
        fail("txSz out of range not rejected with AV1_EINVAL");
    if (itx_call(g_ctx, (void *)av1_reconstruct, 3, 0, 0, TX_4X4) != 1)
        fail("plane out of range not rejected with AV1_EINVAL");
}

/* (b) spot values from the spec tables Dc_Qlookup / Ac_Qlookup (7.12.2). */
static void test_quant_lookup(void)
{
    static const struct { int bd, b, dc, ac; } spot[] = {
        { 8, 0, 4, 4 },       { 8, 1, 8, 8 },       { 8, 2, 8, 9 },
        { 8, 12, 17, 19 },    { 8, 96, 87, 104 },   { 8, 128, 140, 176 },
        { 8, 200, 389, 639 }, { 8, 254, 1282, 1793 }, { 8, 255, 1336, 1828 },
        { 10, 0, 4, 4 },      { 10, 1, 9, 9 },      { 10, 2, 10, 11 },
        { 10, 100, 369, 441 }, { 10, 128, 559, 700 }, { 10, 255, 5347, 7312 },
        { 8, -5, 4, 4 },      { 8, 300, 1336, 1828 }, { 10, 1000, 5347, 7312 },
        { 10, -1, 4, 4 },
    };
    for (size_t i = 0; i < sizeof spot / sizeof spot[0]; i++) {
        CTX_I32(BitDepth) = spot[i].bd;
        int dc = itx_call(g_ctx, (void *)av1_dc_q, spot[i].b, 0, 0, 0);
        int ac = itx_call(g_ctx, (void *)av1_ac_q, spot[i].b, 0, 0, 0);
        if (dc != spot[i].dc || ac != spot[i].ac) {
            char m[120];
            snprintf(m, sizeof m, "dc_q/ac_q(%d) bd %d = %d/%d, spec %d/%d", spot[i].b,
                     spot[i].bd, dc, ac, spot[i].dc, spot[i].ac);
            fail(m);
        }
        checks++;
    }
    /* full rows against the parsed tables at BitDepth 8/10 */
    for (int bd = 8; bd <= 10; bd += 2)
        for (int b = -20; b < 280; b++) {
            CTX_I32(BitDepth) = bd;
            ref_BitDepth = bd;
            if (itx_call(g_ctx, (void *)av1_dc_q, b, 0, 0, 0) != dc_q(b) ||
                itx_call(g_ctx, (void *)av1_ac_q, b, 0, 0, 0) != ac_q(b))
                fail("dc_q/ac_q row mismatch");
            checks++;
        }
    /* get_dc_quant / get_ac_quant with segmentation and delta q */
    for (int k = 0; k < 4000; k++) {
        int bd = rndi(0, 1) ? 10 : 8;
        random_quant_state(bd, -1);
        ref_BitDepth = bd;
        int plane = rndi(0, 2);
        if (itx_call(g_ctx, (void *)av1_get_dc_quant, plane, 0, 0, 0) != get_dc_quant(plane) ||
            itx_call(g_ctx, (void *)av1_get_ac_quant, plane, 0, 0, 0) != get_ac_quant(plane))
            fail("get_dc_quant/get_ac_quant mismatch");
        checks++;
    }
}

/* (c) forward transforms */
static int32_t src_res[64 * 64], coeff[32 * 32];
static uint8_t scratch[16384] __attribute__((aligned(16)));

/* Residual whose spectrum lies in the coded 32x32 band (64-point sizes),
 * produced by the reference inverse from random low-band coefficients; the
 * amplitude is halved until no sample exceeds lim, so the residual is
 * exactly the inverse of in-band coefficients. */
static void lowband_residual(int txSz, int type, int bd, int lim)
{
    int w = 1 << Tx_Width_Log2[txSz], h = 1 << Tx_Height_Log2[txSz];
    for (int amp = 1 << (bd + 2);; amp >>= 1) {
        int peak = 0;
        memset(Dequant, 0, sizeof Dequant);
        for (int i = 0; i < 32 && i < h; i++)
            for (int j = 0; j < 32 && j < w; j++)
                Dequant[i][j] = (i + j < 6) ? rndi(-amp, amp) : rndi(-8, 8);
        inverse_transform_2d(txSz, 0, type, bd);
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++)
                if (abs(Residual[i][j]) > peak)
                    peak = abs(Residual[i][j]);
        if (peak <= lim)
            break;
    }
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++)
            src_res[i * w + j] = Residual[i][j];
}

/* libaom test/av1_inv_txfm2d_test.cc: max_error_ls, avg_error_ls */
static const int rt_max_error[TX_SIZES_ALL] = {
    2, 2, 2, 4, 3, 2, 2, 2, 2, 3, 3, 5, 5, 2, 2, 2, 2, 3, 3 };
static const double rt_avg_error[TX_SIZES_ALL] = {
    0.002, 0.05, 0.07, 0.4, 0.3, 0.02, 0.02, 0.04, 0.07, 0.4, 0.5,
    0.38, 0.39, 0.2, 0.2, 0.2, 0.2, 0.38, 0.38 };

static void test_forward(void)
{
    /* transform-only round trip: Dequant = forward coefficients */
    int worst_all = 0;
    double worst_avg = 0;
    for (int bdi = 0; bdi < 2; bdi++) {
        int bd = bdi ? 10 : 8;
        for (int txSz = 0; txSz < TX_SIZES_ALL; txSz++) {
            int w = 1 << Tx_Width_Log2[txSz], h = 1 << Tx_Height_Log2[txSz];
            int tw = w < 32 ? w : 32, th = h < 32 ? h : 32;
            int big = w == 64 || h == 64;
            for (int type = 0; type < TX_TYPES; type++) {
                if (!type_valid(txSz, type)) {
                    if (av1_fwd_txfm(src_res, coeff, txSz, type, bd, scratch) != 1)
                        fail("forward: undefined 1D transform not rejected");
                    continue;
                }
                int worst = 0;
                double sum_err = 0;
                /* libaom averages 500 blocks; the large sizes use fewer
                 * blocks of proportionally more samples */
                int iters = w * h <= 256 ? 500 : w * h <= 1024 ? 120 : 40;
                for (int k = 0; k < iters; k++) {
                    int lim = (1 << bd) - 1;
                    if (big)
                        lowband_residual(txSz, type, bd, (1 << bd) - 1);
                    else
                        for (int i = 0; i < w * h; i++)
                            /* libaom's round-trip input: constant extremes,
                             * then uniform [0, 2^bd) samples */
                            src_res[i] = k < 2 ? (k ? -lim : lim) : rndi(0, lim);
                    if (av1_fwd_txfm(src_res, coeff, txSz, type, bd, scratch) != 0) {
                        fail("av1_fwd_txfm status");
                        continue;
                    }
                    memset(Dequant, 0, sizeof Dequant);
                    for (int i = 0; i < th; i++)
                        for (int j = 0; j < tw; j++)
                            Dequant[i][j] = coeff[i * tw + j];
                    inverse_transform_2d(txSz, 0, type, bd);
                    int fu = type == FLIPADST_DCT || type == FLIPADST_ADST ||
                             type == V_FLIPADST || type == FLIPADST_FLIPADST;
                    int fl = type == DCT_FLIPADST || type == ADST_FLIPADST ||
                             type == H_FLIPADST || type == FLIPADST_FLIPADST;
                    for (int i = 0; i < h; i++)
                        for (int j = 0; j < w; j++) {
                            int yy = fu ? h - 1 - i : i, xx = fl ? w - 1 - j : j;
                            int e = abs(Residual[i][j] - src_res[yy * w + xx]);
                            sum_err += e;
                            if (e > worst)
                                worst = e;
                        }
                    checks++;
                }
                /* Bounds: libaom's own forward+inverse round-trip limits,
                 * test/av1_inv_txfm2d_test.cc max_error_ls / avg_error_ls
                 * (per sample, per TX size), which libaom applies at
                 * bd = 10 (test/av1_txfm_test.h) on the same input
                 * distribution. */
                double avg = sum_err / ((double)iters * w * h);
                if (worst > rt_max_error[txSz] || avg > rt_avg_error[txSz]) {
                    char m[200];
                    snprintf(m, sizeof m, "round trip %s type %d bd %d: max error %d "
                             "(limit %d), mean %.4f (limit %.3f)", size_name[txSz], type,
                             bd, worst, rt_max_error[txSz], avg, rt_avg_error[txSz]);
                    fail(m);
                }
                if (avg > worst_avg)
                    worst_avg = avg;
                if (worst > worst_all)
                    worst_all = worst;
            }
        }
    }
    printf("forward/inverse round trip worst error %d, worst mean %.4f\n",
           worst_all, worst_avg);

    /* encoder-style round trip at qindex 0 through av1_reconstruct:
     * Quant = Round(coeff * dqDenom / q) */
    int32_t *Quant = ctx_quant();
    for (int bd = 8; bd <= 10; bd += 2)
        for (int txSz = 0; txSz < TX_SIZES_ALL; txSz++) {
            int w = 1 << Tx_Width_Log2[txSz], h = 1 << Tx_Height_Log2[txSz];
            int tw = w < 32 ? w : 32, th = h < 32 ? h : 32;
            int big = w == 64 || h == 64;
            int dqDenom = (txSz == TX_32X32 || txSz == TX_16X32 || txSz == TX_32X16 ||
                           txSz == TX_16X64 || txSz == TX_64X16) ? 2 :
                          (txSz == TX_64X64 || txSz == TX_32X64 || txSz == TX_64X32) ? 4 : 1;
            for (int type = 0; type < TX_TYPES; type++) {
                if (!type_valid(txSz, type))
                    continue;
                random_quant_state(bd, 0);
                ref_BitDepth = bd;
                CTX_I32(PlaneTxType) = type;
                CTX_I32(Lossless) = 0;
                int q = 4;   /* dc_q(0) = ac_q(0) = 4 at BitDepth 8 and 10 */
                int worst = 0;
                for (int k = 0; k < 10; k++) {
                    int lim = (1 << bd) - 1;
                    if (big)
                        lowband_residual(txSz, type, bd, ((1 << bd) - 1) / 2);
                    else
                        for (int i = 0; i < w * h; i++)
                            src_res[i] = rndi(-lim / 2, lim / 2);
                    av1_fwd_txfm(src_res, coeff, txSz, type, bd, scratch);
                    memset(Quant, 0, 1024 * 4);
                    for (int i = 0; i < tw * th; i++) {
                        int64_t v = (int64_t)coeff[i] * dqDenom;
                        Quant[i] = (int32_t)(v >= 0 ? (v + q / 2) / q : -((-v + q / 2) / q));
                    }
                    /* predictor mid-grey so that the residual is not clipped */
                    for (int i = 0; i < PW * PW; i++)
                        planes[0][i] = (uint16_t)(1 << (bd - 1));
                    if (itx_call(g_ctx, (void *)av1_reconstruct, 0, 0, 0, txSz) != 0) {
                        fail("reconstruct status (encoder round trip)");
                        continue;
                    }
                    for (int i = 0; i < h; i++)
                        for (int j = 0; j < w; j++) {
                            int e = abs((int)planes[0][i * PW + j] - (1 << (bd - 1)) - src_res[i * w + j]);
                            if (e > worst)
                                worst = e;
                        }
                    checks++;
                }
                /* Quant rounding at qindex 0 perturbs each Dequant value
                 * by at most q / (2 * dqDenom) = 2 / dqDenom; on top of
                 * the transform-only limit this is allowed one more unit
                 * (measured worst: within the transform-only limit). */
                int bound = rt_max_error[txSz] + 1;
                if (worst > bound) {
                    char m[160];
                    snprintf(m, sizeof m, "qindex 0 round trip %s type %d bd %d: max error %d > %d",
                             size_name[txSz], type, bd, worst, bound);
                    fail(m);
                }
            }
        }

    /* lossless: fwd WHT, Quant = coeff / 4, reconstruct must be exact */
    for (int bd = 8; bd <= 10; bd += 2)
        for (int k = 0; k < 2000; k++) {
            int lim = (1 << bd) - 1;
            uint16_t orig[16];
            random_quant_state(bd, 0);
            CTX_I32(Lossless) = 1;
            CTX_I32(PlaneTxType) = DCT_DCT;
            int x = rndi(0, 20) * 4, y = rndi(0, 20) * 4;
            for (int i = 0; i < 4; i++)
                for (int j = 0; j < 4; j++) {
                    int pred = rndi(0, lim);
                    orig[i * 4 + j] = (uint16_t)(k < 20 ? (k & 1 ? lim : 0) : rndi(0, lim));
                    planes[0][(y + i) * PW + x + j] = (uint16_t)pred;
                    src_res[i * 4 + j] = orig[i * 4 + j] - pred;
                }
            av1_fwd_wht4x4(src_res, coeff);
            memset(Quant, 0, 1024 * 4);
            for (int i = 0; i < 16; i++) {
                if (coeff[i] & 3)
                    fail("fwd WHT coefficient not a multiple of UNIT_QUANT_FACTOR");
                Quant[i] = coeff[i] / 4;
            }
            if (itx_call(g_ctx, (void *)av1_reconstruct, 0, x, y, TX_4X4) != 0)
                fail("lossless reconstruct status");
            for (int i = 0; i < 4; i++)
                for (int j = 0; j < 4; j++)
                    if (planes[0][(y + i) * PW + x + j] != orig[i * 4 + j]) {
                        fail("lossless round trip not exact");
                        i = 4;
                        break;
                    }
            checks++;
        }
}

int main(void)
{
    load_tables();
    if (sizeof scratch < AV1_FWD_TXFM_SCRATCH_BYTES) {
        fprintf(stderr, "scratch smaller than AV1_FWD_TXFM_SCRATCH_BYTES\n");
        return 2;
    }
    setup_ctx();
    test_quant_lookup();
    test_inverse();
    test_forward();
    printf("av1_itx_test: %ld checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}

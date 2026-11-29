/* av1_intra_test.c - independent reference check for the AV1 intra kernels.
 *
 * The reference below is a direct transcription of AV1 section 7.11.2
 * (intra prediction), including 7.11.2.2 (basic/PAETH), 7.11.2.3 (recursive
 * filter intra), 7.11.2.4 (directional), 7.11.2.5 (DC), 7.11.2.6 (smooth),
 * 7.11.2.7 (filter corner), 7.11.2.9 (strength selection), 7.11.2.10
 * (upsample selection), 7.11.2.11 (upsample) and 7.11.2.12 (edge filter).
 * It shares no code with the assembly.
 *
 * Coverage: every mode, every 4..64 square and rectangular combination,
 * every availability combination, all angle deltas, both filter types, both
 * edge-filter enable values, all edge filter strengths and both upsample
 * outcomes, all five filter intra modes, 8/10-bit samples, and an out-of-block
 * sentinel check on every prediction; random records (block position,
 * maxX / maxY, availability, mode, delta, edge filter, filter intra) and the
 * chroma-from-luma luma average and prediction steps (7.11.5).  Every case runs on the scalar
 * entries and, host permitting, on the AVX2 entries; both must match the
 * reference.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define AV1_INTRA_MAX_EDGE 260

struct pred_rec {
    uint64_t base;
    uint32_t stride;
    int32_t x, y;
    uint32_t w, h, bitdepth, mode;
    int32_t angle_delta;
    uint32_t plane, have_left, have_above, have_above_right, have_below_left;
    uint32_t max_x, max_y, enable_edge, filter_type;
    uint32_t use_filter_intra, filter_intra_mode;
};

struct edge_rec {
    uint64_t above, left;
    uint32_t w, h, bitdepth, mode;
    int32_t angle_delta;
    uint32_t plane, have_above, have_left, filter_type;
    int32_t x, y;
    uint32_t max_x, max_y, enable;
};

struct cfl_rec {
    uint64_t dst, ac;
    uint32_t stride, w, h;
    int32_t alpha;
    uint32_t bitdepth, pad;
};

struct cfl_ac_rec {
    uint64_t luma, out;
    uint32_t stride, x, y, w, h, subx, suby, max_x, max_y, pad;
};

extern int av1_intra_pred(struct pred_rec *r);
extern int av1_intra_pred_avx2(struct pred_rec *r);
extern int av1_intra_edge_filter(struct edge_rec *r);
extern int av1_intra_edge_filter_avx2(struct edge_rec *r);
extern void av1_intra_cfl(struct cfl_rec *r);
extern void av1_intra_cfl_avx2(struct cfl_rec *r);
extern void av1_intra_cfl_ac(struct cfl_ac_rec *r);
extern void av1_intra_cfl_ac_avx2(struct cfl_ac_rec *r);

/* The entries under test: the scalar kernels, then (host permitting) the
 * AVX2 kernels; both must match the reference. */
static int (*pred_fn)(struct pred_rec *r) = av1_intra_pred;
static int (*edge_fn)(struct edge_rec *r) = av1_intra_edge_filter;
static void (*cfl_fn)(struct cfl_rec *r) = av1_intra_cfl;
static void (*cfl_ac_fn)(struct cfl_ac_rec *r) = av1_intra_cfl_ac;

static int failures;
static unsigned long long rng_state = 0x9e3779b97f4a7c15ULL;

static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 32);
}

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            printf("FAIL: ");                                                  \
            printf(__VA_ARGS__);                                               \
            printf("\n");                                                      \
            failures++;                                                        \
        }                                                                      \
    } while (0)

/* ------------------------------------------------------------------ */
/* Normative tables (transcribed from the specification).             */
/* ------------------------------------------------------------------ */

static const int mode_to_angle[13] = {0, 90, 180, 45, 135, 113, 157, 203, 67,
                                      0, 0, 0, 0};

static const int dr_derivative[90] = {
    0, 0, 0, 1023, 0, 0, 547, 0, 0, 372, 0, 0, 0, 0,
    273, 0, 0, 215, 0, 0, 178, 0, 0, 151, 0, 0, 132, 0, 0,
    116, 0, 0, 102, 0, 0, 0, 90, 0, 0, 80, 0, 0, 71, 0, 0,
    64, 0, 0, 57, 0, 0, 51, 0, 0, 45, 0, 0, 0, 40, 0, 0,
    35, 0, 0, 31, 0, 0, 27, 0, 0, 23, 0, 0, 19, 0, 0,
    15, 0, 0, 0, 0, 11, 0, 0, 7, 0, 0, 3, 0, 0};

static const int sm_4[4] = {255, 149, 85, 64};
static const int sm_8[8] = {255, 197, 146, 105, 73, 50, 37, 32};
static const int sm_16[16] = {255, 225, 196, 170, 145, 123, 102, 84,
                              68,  54,  43,  33,  26,  20,  17,  16};
static const int sm_32[32] = {255, 240, 225, 210, 196, 182, 169, 157,
                              145, 133, 122, 111, 101, 92,  83,  74,
                              66,  59,  52,  45,  39,  34,  29,  25,
                              21,  17,  14,  12,  10,  9,   8,   8};
static const int sm_64[64] = {
    255, 248, 240, 233, 225, 218, 210, 203, 196, 189, 182, 176, 169, 163,
    156, 150, 144, 138, 133, 127, 121, 116, 111, 106, 101, 96,  91,  86,
    82,  77,  73,  69,  65,  61,  57,  54,  50,  47,  44,  41,  38,  35,
    32,  29,  27,  25,  22,  20,  18,  16,  15,  13,  12,  10,  9,   8,
    7,   6,   6,   5,   5,   4,   4,   4};

static const int8_t filter_taps[5][8][7] = {
    {{-6, 10, 0, 0, 0, 12, 0},
     {-5, 2, 10, 0, 0, 9, 0},
     {-3, 1, 1, 10, 0, 7, 0},
     {-3, 1, 1, 2, 10, 5, 0},
     {-4, 6, 0, 0, 0, 2, 12},
     {-3, 2, 6, 0, 0, 2, 9},
     {-3, 2, 2, 6, 0, 2, 7},
     {-3, 1, 2, 2, 6, 3, 5}},
    {{-10, 16, 0, 0, 0, 10, 0},
     {-6, 0, 16, 0, 0, 6, 0},
     {-4, 0, 0, 16, 0, 4, 0},
     {-2, 0, 0, 0, 16, 2, 0},
     {-10, 16, 0, 0, 0, 0, 10},
     {-6, 0, 16, 0, 0, 0, 6},
     {-4, 0, 0, 16, 0, 0, 4},
     {-2, 0, 0, 0, 16, 0, 2}},
    {{-8, 8, 0, 0, 0, 16, 0},
     {-8, 0, 8, 0, 0, 16, 0},
     {-8, 0, 0, 8, 0, 16, 0},
     {-8, 0, 0, 0, 8, 16, 0},
     {-4, 4, 0, 0, 0, 0, 16},
     {-4, 0, 4, 0, 0, 0, 16},
     {-4, 0, 0, 4, 0, 0, 16},
     {-4, 0, 0, 0, 4, 0, 16}},
    {{-2, 8, 0, 0, 0, 10, 0},
     {-1, 3, 8, 0, 0, 6, 0},
     {-1, 2, 3, 8, 0, 4, 0},
     {0, 1, 2, 3, 8, 2, 0},
     {-1, 4, 0, 0, 0, 3, 10},
     {-1, 3, 4, 0, 0, 4, 6},
     {-1, 2, 3, 4, 0, 4, 4},
     {-1, 2, 2, 3, 4, 3, 3}},
    {{-12, 14, 0, 0, 0, 14, 0},
     {-10, 0, 14, 0, 0, 12, 0},
     {-9, 0, 0, 14, 0, 11, 0},
     {-8, 0, 0, 0, 14, 10, 0},
     {-10, 12, 0, 0, 0, 0, 14},
     {-9, 1, 12, 0, 0, 0, 12},
     {-8, 0, 0, 12, 0, 1, 11},
     {-7, 0, 0, 1, 12, 1, 9}}};

static const int8_t edge_kernel[3][5] = {
    {0, 4, 8, 4, 0}, {0, 5, 6, 5, 0}, {2, 4, 4, 4, 2}};

/* ------------------------------------------------------------------ */
/* Scalar helpers.                                                    */
/* ------------------------------------------------------------------ */

static int clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static int clip1(int v, int bd)
{
    int hi = (1 << bd) - 1;
    return v < 0 ? 0 : (v > hi ? hi : v);
}

static int min_i(int a, int b)
{
    return a < b ? a : b;
}

/* Arithmetic right shift (floor division by 2^n), matching the spec's
 * integer form of Round2 for signed intermediates. */
static int asr(int v, int n)
{
    if (n == 0)
        return v;
    return v >= 0 ? v >> n : -(((-v) + (1 << n) - 1) >> n);
}

/* Round2 for non-negative inputs (7.11.2 conventions). */
static int round2(int x, int n)
{
    return n == 0 ? x : (x + (1 << (n - 1))) >> n;
}

/* Sign-magnitude rounding used by Round2Signed. */
static int round2_signed(int x, int n)
{
    return x < 0 ? -round2(-x, n) : round2(x, n);
}

static int is_directional(int mode)
{
    return mode >= 1 && mode <= 8;
}

/* 7.11.2.9 */
static int strength_select(int w, int h, int filter_type, int delta)
{
    int d = delta < 0 ? -delta : delta;
    int blk = w + h;
    int strength = 0;

    if (filter_type == 0) {
        if (blk <= 8) {
            if (d >= 56)
                strength = 1;
        } else if (blk <= 12) {
            if (d >= 40)
                strength = 1;
        } else if (blk <= 16) {
            if (d >= 40)
                strength = 1;
        } else if (blk <= 24) {
            if (d >= 8)
                strength = 1;
            if (d >= 16)
                strength = 2;
            if (d >= 32)
                strength = 3;
        } else if (blk <= 32) {
            strength = 1;
            if (d >= 4)
                strength = 2;
            if (d >= 32)
                strength = 3;
        } else {
            strength = 3;
        }
    } else {
        if (blk <= 8) {
            if (d >= 40)
                strength = 1;
            if (d >= 64)
                strength = 2;
        } else if (blk <= 16) {
            if (d >= 20)
                strength = 1;
            if (d >= 48)
                strength = 2;
        } else if (blk <= 24) {
            if (d >= 4)
                strength = 3;
        } else {
            strength = 3;
        }
    }
    return strength;
}

/* 7.11.2.10 */
static int upsample_select(int w, int h, int filter_type, int delta)
{
    int d = delta < 0 ? -delta : delta;
    int blk = w + h;

    if (d <= 0 || d >= 40)
        return 0;
    if (filter_type == 0)
        return blk <= 16;
    return blk <= 8;
}

/* 7.11.2.12 */
static void edge_process(int16_t *buf, int sz, int strength)
{
    int16_t edge[AV1_INTRA_MAX_EDGE];
    int i, j;

    if (strength == 0)
        return;
    for (i = 0; i < sz; i++)
        edge[i] = buf[i - 1];
    for (i = 1; i < sz; i++) {
        int s = 0;
        for (j = 0; j < 5; j++) {
            int k = clip3(0, sz - 1, i - 2 + j);
            s += edge_kernel[strength - 1][j] * edge[k];
        }
        buf[i - 1] = (int16_t)((s + 8) >> 4);
    }
}

/* 7.11.2.11 */
static void upsample_process(int16_t *buf, int num_px, int bd)
{
    int16_t dup[AV1_INTRA_MAX_EDGE + 4];
    int i;

    dup[0] = buf[-1];
    for (i = -1; i < num_px; i++)
        dup[i + 2] = buf[i];
    dup[num_px + 2] = buf[num_px - 1];
    buf[-2] = dup[0];
    for (i = 0; i < num_px; i++) {
        int s = -dup[i] + 9 * dup[i + 1] + 9 * dup[i + 2] - dup[i + 3];
        buf[2 * i - 1] = (int16_t)clip1(asr(s + 8, 4), bd);
        buf[2 * i] = dup[i + 2];
    }
}

static int cov_strength[4];
static int cov_upsample[2];

/* 7.11.2.7 and 7.11.2.9-7.11.2.12 */
static void ref_edge_apply(int16_t *A, int16_t *L, int w, int h, int bd,
                           int mode, int angle_delta, int have_above,
                           int have_left, int filter_type, int x, int y,
                           int max_x, int max_y, int enable)
{
    int p_angle;
    int up_a, up_l, num;

    if (!enable)
        return;
    p_angle = mode_to_angle[mode] + angle_delta * 3;

    if (p_angle != 90 && p_angle != 180) {
        if (p_angle > 90 && p_angle < 180 && w + h >= 24)
            A[-1] = L[-1] =
                (int16_t)round2(L[0] * 5 + A[-1] * 6 + A[0] * 5, 4);
        if (have_above) {
            int strength = strength_select(w, h, filter_type, p_angle - 90);
            cov_strength[strength]++;
            num = min_i(w, max_x - x + 1) + (p_angle < 90 ? h : 0) + 1;
            edge_process(A, num, strength);
        }
        if (have_left) {
            int strength = strength_select(w, h, filter_type, p_angle - 180);
            cov_strength[strength]++;
            num = min_i(h, max_y - y + 1) + (p_angle > 180 ? w : 0) + 1;
            edge_process(L, num, strength);
        }
    }

    up_a = upsample_select(w, h, filter_type, p_angle - 90);
    cov_upsample[up_a]++;
    num = w + (p_angle < 90 ? h : 0);
    if (up_a)
        upsample_process(A, num, bd);

    up_l = upsample_select(w, h, filter_type, p_angle - 180);
    cov_upsample[up_l]++;
    num = h + (p_angle > 180 ? w : 0);
    if (up_l)
        upsample_process(L, num, bd);
}

static const int *sm_weights(int size)
{
    switch (size) {
    case 4:
        return sm_4;
    case 8:
        return sm_8;
    case 16:
        return sm_16;
    case 32:
        return sm_32;
    default:
        return sm_64;
    }
}

/* ------------------------------------------------------------------ */
/* Reference prediction (7.11.2).                                     */
/* ------------------------------------------------------------------ */

static void ref_predict(const struct pred_rec *r, uint16_t *base,
                        size_t stride)
{
    int w = (int)r->w, h = (int)r->h, bd = (int)r->bitdepth;
    int16_t abuf[AV1_INTRA_MAX_EDGE + 4], lbuf[AV1_INTRA_MAX_EDGE + 4];
    int16_t *A = abuf + 2, *L = lbuf + 2;
    uint16_t *dst = base + (size_t)r->y * stride + r->x;
    int bdm1 = 1 << (bd - 1);
    int i, j;
    int p_angle;

    /* AboveRow / LeftCol derivation. */
    if (!r->have_above) {
        if (r->have_left) {
            int v = base[(size_t)r->y * stride + (r->x - 1)];
            for (i = 0; i < w + h; i++)
                A[i] = (int16_t)v;
        } else {
            for (i = 0; i < w + h; i++)
                A[i] = (int16_t)(bdm1 - 1);
        }
    } else {
        int lim = r->x + (r->have_above_right ? 2 * w : w) - 1;
        int above_limit = min_i(lim, (int)r->max_x);
        for (i = 0; i < w + h; i++) {
            int xi = r->x + i;
            if (xi > above_limit)
                xi = above_limit;
            A[i] = (int16_t)base[(size_t)(r->y - 1) * stride + xi];
        }
    }
    if (!r->have_left) {
        if (r->have_above) {
            int v = base[(size_t)(r->y - 1) * stride + r->x];
            for (i = 0; i < w + h; i++)
                L[i] = (int16_t)v;
        } else {
            for (i = 0; i < w + h; i++)
                L[i] = (int16_t)(bdm1 + 1);
        }
    } else {
        int lim = r->y + (r->have_below_left ? 2 * h : h) - 1;
        int left_limit = min_i(lim, (int)r->max_y);
        for (i = 0; i < w + h; i++) {
            int yi = r->y + i;
            if (yi > left_limit)
                yi = left_limit;
            L[i] = (int16_t)base[(size_t)yi * stride + (r->x - 1)];
        }
    }
    if (r->have_above && r->have_left)
        A[-1] = (int16_t)base[(size_t)(r->y - 1) * stride + (r->x - 1)];
    else if (r->have_above)
        A[-1] = (int16_t)base[(size_t)(r->y - 1) * stride + r->x];
    else if (r->have_left)
        A[-1] = (int16_t)base[(size_t)r->y * stride + (r->x - 1)];
    else
        A[-1] = (int16_t)bdm1;
    L[-1] = A[-1];

    if (r->plane == 0 && r->use_filter_intra) {
        int w4 = w >> 2, h2 = h >> 1, i2, j4, i1, j1, k;
        for (i2 = 0; i2 < h2; i2++) {
            for (j4 = 0; j4 < w4; j4++) {
                int p[7];
                for (k = 0; k < 7; k++) {
                    if (k < 5) {
                        if (i2 == 0)
                            p[k] = A[(j4 << 2) + k - 1];
                        else if (j4 == 0 && k == 0)
                            p[k] = L[(i2 << 1) - 1];
                        else
                            p[k] = dst[((i2 << 1) - 1) * (int)stride +
                                       (j4 << 2) + k - 1];
                    } else {
                        if (j4 == 0)
                            p[k] = L[(i2 << 1) + k - 5];
                        else
                            p[k] = dst[((i2 << 1) + k - 5) * (int)stride +
                                       (j4 << 2) - 1];
                    }
                }
                for (i1 = 0; i1 < 2; i1++) {
                    for (j1 = 0; j1 < 4; j1++) {
                        int pr = 0;
                        for (k = 0; k < 7; k++)
                            pr += filter_taps[r->filter_intra_mode][(i1 << 2) + j1][k] *
                                  p[k];
                        dst[((i2 << 1) + i1) * (int)stride + (j4 << 2) + j1] =
                            (uint16_t)clip1(round2_signed(pr, 4), bd);
                    }
                }
            }
        }
        return;
    }

    if (is_directional(r->mode)) {
        ref_edge_apply(A, L, w, h, bd, r->mode, r->angle_delta,
                       r->have_above, r->have_left, r->filter_type, r->x,
                       r->y, r->max_x, r->max_y, r->enable_edge);
        p_angle = mode_to_angle[r->mode] + r->angle_delta * 3;

        if (p_angle < 90) {
            int upsample_above = r->enable_edge
                                     ? upsample_select(w, h, r->filter_type,
                                                       p_angle - 90)
                                     : 0;
            int dx = dr_derivative[p_angle];
            int max_base_x = (w + h - 1) << upsample_above;
            for (i = 0; i < h; i++) {
                int idx = (i + 1) * dx;
                int base_i = asr(idx, 6 - upsample_above);
                int shift = asr(idx * (1 << upsample_above), 1) & 0x1F;
                for (j = 0; j < w; j++) {
                    int b = base_i + (j << upsample_above);
                    int v;
                    if (b < max_base_x)
                        v = round2(A[b] * (32 - shift) + A[b + 1] * shift, 5);
                    else
                        v = A[max_base_x];
                    dst[i * (int)stride + j] = (uint16_t)v;
                }
            }
        } else if (p_angle < 180) {
            int ua = r->enable_edge
                         ? upsample_select(w, h, r->filter_type, p_angle - 90)
                         : 0;
            int ul = r->enable_edge
                         ? upsample_select(w, h, r->filter_type, p_angle - 180)
                         : 0;
            int dx = dr_derivative[180 - p_angle];
            int dy = dr_derivative[p_angle - 90];
            for (i = 0; i < h; i++) {
                for (j = 0; j < w; j++) {
                    int idx = (j << 6) - (i + 1) * dx;
                    int b = asr(idx, 6 - ua);
                    int v;
                    if (b >= -(1 << ua)) {
                        int shift = asr(idx * (1 << ua), 1) & 0x1F;
                        v = round2(A[b] * (32 - shift) + A[b + 1] * shift, 5);
                    } else {
                        int idx2 = (i << 6) - (j + 1) * dy;
                        int b2 = asr(idx2, 6 - ul);
                        int shift = asr(idx2 * (1 << ul), 1) & 0x1F;
                        v = round2(L[b2] * (32 - shift) + L[b2 + 1] * shift, 5);
                    }
                    dst[i * (int)stride + j] = (uint16_t)v;
                }
            }
        } else if (p_angle > 180) {
            int ul = r->enable_edge
                         ? upsample_select(w, h, r->filter_type, p_angle - 180)
                         : 0;
            int dy = dr_derivative[270 - p_angle];
            for (i = 0; i < h; i++) {
                for (j = 0; j < w; j++) {
                    int idx = (j + 1) * dy;
                    int b = asr(idx, 6 - ul) + (i << ul);
                    int shift = asr(idx * (1 << ul), 1) & 0x1F;
                    dst[i * (int)stride + j] =
                        (uint16_t)round2(L[b] * (32 - shift) + L[b + 1] * shift,
                                         5);
                }
            }
        } else if (p_angle == 90) {
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++)
                    dst[i * (int)stride + j] = (uint16_t)A[j];
        } else {
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++)
                    dst[i * (int)stride + j] = (uint16_t)L[i];
        }
        return;
    }

    if (r->mode == 9 || r->mode == 10 || r->mode == 11) {
        const int *wx = sm_weights(w);
        const int *wy = sm_weights(h);
        if (r->mode == 9) {
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++) {
                    int s = wy[i] * A[j] + (256 - wy[i]) * L[h - 1] +
                            wx[j] * L[i] + (256 - wx[j]) * A[w - 1];
                    dst[i * (int)stride + j] = (uint16_t)round2(s, 9);
                }
        } else if (r->mode == 10) {
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++) {
                    int s = wy[i] * A[j] + (256 - wy[i]) * L[h - 1];
                    dst[i * (int)stride + j] = (uint16_t)round2(s, 8);
                }
        } else {
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++) {
                    int s = wx[j] * L[i] + (256 - wx[j]) * A[w - 1];
                    dst[i * (int)stride + j] = (uint16_t)round2(s, 8);
                }
        }
        return;
    }

    if (r->mode == 0) {
        int v;
        if (r->have_left && r->have_above) {
            int sum = 0;
            for (i = 0; i < h; i++)
                sum += L[i];
            for (i = 0; i < w; i++)
                sum += A[i];
            sum += (w + h) >> 1;
            v = sum / (w + h);
        } else if (r->have_left) {
            int sum = 0;
            for (i = 0; i < h; i++)
                sum += L[i];
            v = clip1((sum + (h >> 1)) >> (h == 4 ? 2 : h == 8 ? 3 : h == 16 ? 4
                                                       : h == 32 ? 5
                                                                 : 6),
                      bd);
        } else if (r->have_above) {
            int sum = 0;
            for (i = 0; i < w; i++)
                sum += A[i];
            v = clip1((sum + (w >> 1)) >> (w == 4 ? 2 : w == 8 ? 3 : w == 16 ? 4
                                                       : w == 32 ? 5
                                                                 : 6),
                      bd);
        } else {
            v = 1 << (bd - 1);
        }
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                dst[i * (int)stride + j] = (uint16_t)v;
        return;
    }

    /* PAETH_PRED (7.11.2.2). */
    for (i = 0; i < h; i++) {
        for (j = 0; j < w; j++) {
            int pbase = A[j] + L[i] - A[-1];
            int p_left = abs(pbase - L[i]);
            int p_top = abs(pbase - A[j]);
            int p_tl = abs(pbase - A[-1]);
            int v;
            if (p_left <= p_top && p_left <= p_tl)
                v = L[i];
            else if (p_top <= p_tl)
                v = A[j];
            else
                v = A[-1];
            dst[i * (int)stride + j] = (uint16_t)v;
        }
    }
}

/* ------------------------------------------------------------------ */
/* Test harness.                                                      */
/* ------------------------------------------------------------------ */

#define PLANE_STRIDE 160
#define PLANE_ROWS 160
#define ORIGIN_X 32
#define ORIGIN_Y 32

static uint16_t orig_plane[PLANE_STRIDE * PLANE_ROWS];
static uint16_t got_plane[PLANE_STRIDE * PLANE_ROWS];
static uint16_t exp_plane[PLANE_STRIDE * PLANE_ROWS];

static int cov_mode[13];
static long cov_cases;
static long cov_out_of_block;

static void fill_plane(int bd)
{
    int i;
    int hi = (1 << bd) - 1;
    for (i = 0; i < PLANE_STRIDE * PLANE_ROWS; i++)
        orig_plane[i] = (uint16_t)(rnd() & hi);
    memcpy(got_plane, orig_plane, sizeof(orig_plane));
    memcpy(exp_plane, orig_plane, sizeof(exp_plane));
}

static void check_plane(int bd, int w, int h, int x, int y, const char *tag)
{
    int r, c;

    for (r = 0; r < PLANE_ROWS; r++) {
        for (c = 0; c < PLANE_STRIDE; c++) {
            int inside = r >= y && r < y + h && c >= x && c < x + w;
            uint16_t want = inside ? exp_plane[r * PLANE_STRIDE + c]
                                   : orig_plane[r * PLANE_STRIDE + c];
            if (got_plane[r * PLANE_STRIDE + c] != want) {
                if (!inside) {
                    cov_out_of_block++;
                    CHECK(0, "%s out-of-block write at (%d,%d): got %u want %u",
                          tag, c, r, got_plane[r * PLANE_STRIDE + c], want);
                } else {
                    CHECK(0,
                          "%s mismatch at (%d,%d): got %u want %u (w=%d h=%d "
                          "bd=%d)",
                          tag, c, r, got_plane[r * PLANE_STRIDE + c], want, w,
                          h, bd);
                }
                if (failures > 25)
                    return;
            }
        }
    }
}

static int delta_for(int mode, int turn)
{
    static const int deltas[7] = {-3, -2, -1, 0, 1, 2, 3};
    if (!is_directional(mode))
        return 0;
    return deltas[turn % 7];
}

static void run_case(int bd, int w, int h, int mode, int delta, int plane,
                     int combo, int ar, int bl, int enable, int ft,
                     int x, int y)
{
    struct pred_rec r;
    char tag[128];

    memset(&r, 0, sizeof(r));
    fill_plane(bd);
    r.base = (uint64_t)(uintptr_t)got_plane;
    r.stride = PLANE_STRIDE;
    r.x = x;
    r.y = y;
    r.w = (uint32_t)w;
    r.h = (uint32_t)h;
    r.bitdepth = (uint32_t)bd;
    r.mode = (uint32_t)mode;
    r.angle_delta = delta;
    r.plane = (uint32_t)plane;
    r.have_left = (uint32_t)(combo & 1);
    r.have_above = (uint32_t)((combo >> 1) & 1);
    r.have_above_right = (uint32_t)(r.have_above && ar);
    r.have_below_left = (uint32_t)(r.have_left && bl);
    r.max_x = PLANE_STRIDE - 1;
    r.max_y = PLANE_ROWS - 1;
    r.enable_edge = (uint32_t)enable;
    r.filter_type = (uint32_t)ft;
    r.use_filter_intra = 0;
    r.filter_intra_mode = 0;

    snprintf(tag, sizeof(tag),
             "pred mode=%d %dx%d bd=%d plane=%d av=%d%d ar=%d bl=%d en=%d ft=%d "
             "delta=%d",
             mode, w, h, bd, plane, r.have_left, r.have_above, ar, bl, enable,
             ft, delta);
    CHECK(pred_fn(&r) == 0, "%s returned error", tag);

    {
        struct pred_rec ref = r;
        memcpy(exp_plane, orig_plane, sizeof(exp_plane));
        ref_predict(&ref, exp_plane, PLANE_STRIDE);
    }
    check_plane(bd, w, h, x, y, tag);
    cov_mode[mode]++;
    cov_cases++;
}

static void run_filter_intra_case(int bd, int w, int h, int fimode, int combo,
                                  int ar, int bl)
{
    struct pred_rec r;
    char tag[128];

    memset(&r, 0, sizeof(r));
    fill_plane(bd);
    r.base = (uint64_t)(uintptr_t)got_plane;
    r.stride = PLANE_STRIDE;
    r.x = ORIGIN_X;
    r.y = ORIGIN_Y;
    r.w = (uint32_t)w;
    r.h = (uint32_t)h;
    r.bitdepth = (uint32_t)bd;
    r.mode = 0;
    r.angle_delta = 0;
    r.plane = 0;
    r.have_left = (uint32_t)(combo & 1);
    r.have_above = (uint32_t)((combo >> 1) & 1);
    r.have_above_right = (uint32_t)(r.have_above && ar);
    r.have_below_left = (uint32_t)(r.have_left && bl);
    r.max_x = PLANE_STRIDE - 1;
    r.max_y = PLANE_ROWS - 1;
    r.enable_edge = 0;
    r.filter_type = 0;
    r.use_filter_intra = 1;
    r.filter_intra_mode = (uint32_t)fimode;

    snprintf(tag, sizeof(tag), "filter-intra mode=%d %dx%d bd=%d", fimode, w, h,
             bd);
    CHECK(pred_fn(&r) == 0, "%s returned error", tag);
    {
        struct pred_rec ref = r;
        memcpy(exp_plane, orig_plane, sizeof(exp_plane));
        ref_predict(&ref, exp_plane, PLANE_STRIDE);
    }
    check_plane(bd, w, h, ORIGIN_X, ORIGIN_Y, tag);
    cov_cases++;
}

static void test_pred_all_modes(void)
{
    static const int sizes[5] = {4, 8, 16, 32, 64};
    int bd, mode, wi, hi, turn = 0;

    for (bd = 8; bd <= 10; bd += 2) {
        for (mode = 0; mode < 13; mode++) {
            for (wi = 0; wi < 5; wi++) {
                for (hi = 0; hi < 5; hi++) {
                    int w = sizes[wi], h = sizes[hi];
                    int combo = (turn >> 1) & 3;
                    int ar = (turn >> 3) & 1;
                    int bl = (turn >> 4) & 1;
                    int enable = (turn >> 5) & 1;
                    int ft = (turn >> 6) & 1;
                    int plane = (mode == 0 && (turn & 8)) ? 1 : 0;
                    run_case(bd, w, h, mode, delta_for(mode, turn), plane,
                             combo, ar, bl, enable, ft, ORIGIN_X, ORIGIN_Y);
                    turn++;
                }
            }
        }
    }
}

/* 7.11.2.1: a transform block starts at or before maxX/maxY but may extend
 * beyond them (frame sizes that are not a multiple of the block size). */
static void test_pred_beyond_max(void)
{
    int bd, mode, turn = 0;

    for (bd = 8; bd <= 10; bd += 2) {
        for (mode = 0; mode < 13; mode++) {
            struct pred_rec r;
            char tag[96];
            int w = 32 >> (turn % 3), h = 16 << (turn % 2);

            memset(&r, 0, sizeof(r));
            fill_plane(bd);
            r.base = (uint64_t)(uintptr_t)got_plane;
                    r.stride = PLANE_STRIDE;
            r.x = ORIGIN_X;
            r.y = ORIGIN_Y;
            r.w = (uint32_t)w;
            r.h = (uint32_t)h;
            r.bitdepth = (uint32_t)bd;
            r.mode = (uint32_t)mode;
            r.angle_delta = delta_for(mode, turn);
            r.have_left = 1;
            r.have_above = 1;
            r.have_above_right = (uint32_t)(turn & 1);
            r.have_below_left = (uint32_t)((turn >> 1) & 1);
            r.max_x = (uint32_t)(ORIGIN_X + 1 + (turn % 5));
            r.max_y = (uint32_t)(ORIGIN_Y + (turn % 3));
            r.enable_edge = 1;
            r.filter_type = (uint32_t)((turn >> 2) & 1);
            snprintf(tag, sizeof(tag), "beyond-max mode=%d %dx%d bd=%d", mode,
                     w, h, bd);
            CHECK(pred_fn(&r) == 0, "%s returned error", tag);
            {
                struct pred_rec ref = r;
                memcpy(exp_plane, orig_plane, sizeof(exp_plane));
                ref_predict(&ref, exp_plane, PLANE_STRIDE);
            }
            check_plane(bd, w, h, ORIGIN_X, ORIGIN_Y, tag);
            cov_cases++;
            turn++;
        }
    }
}

static void test_pred_availability(void)
{
    /* Explicit corner availability placements (x/y on the plane border). */
    static const struct {
        int x, y, combo;
    } cases[] = {
        {0, 0, 0}, {0, 0, 0}, {0, 40, 2}, {40, 0, 1},
        {0, 40, 2}, {40, 0, 1}, {40, 40, 0}, {40, 40, 3},
    };
    int i, mode, bd;
    for (i = 0; i < (int)(sizeof(cases) / sizeof(cases[0])); i++) {
        for (bd = 8; bd <= 10; bd += 2) {
            for (mode = 0; mode < 13; mode++) {
                int combo = cases[i].combo;
                int ar = (i + mode) & 1;
                int bl = (i + mode + 1) & 1;
                int enable = (i + mode) & 1;
                int ft = (i >> 1) & 1;
                run_case(bd, 8, 16, mode, delta_for(mode, i + mode), 0, combo,
                         ar, bl, enable, ft, cases[i].x, cases[i].y);
            }
        }
    }
}

static void test_filter_intra(void)
{
    static const int sizes[5] = {4, 8, 16, 32, 64};
    int bd, m, wi, hi, turn = 0;
    for (bd = 8; bd <= 10; bd += 2)
        for (m = 0; m < 5; m++)
            for (wi = 0; wi < 5; wi++)
                for (hi = 0; hi < 5; hi++) {
                    int combo = (turn >> 1) & 3;
                    int ar = (turn >> 3) & 1;
                    int bl = (turn >> 4) & 1;
                    run_filter_intra_case(bd, sizes[wi], sizes[hi], m, combo,
                                          ar, bl);
                    turn++;
                }
}

static void test_edge_standalone(void)
{
    static const int sizes[5] = {4, 8, 16, 32, 64};
    static const int deltas[7] = {-3, -2, -1, 0, 1, 2, 3};
    int16_t abuf[AV1_INTRA_MAX_EDGE + 8];
    int16_t lbuf[AV1_INTRA_MAX_EDGE + 8];
    int16_t aexp[AV1_INTRA_MAX_EDGE + 8];
    int16_t lexp[AV1_INTRA_MAX_EDGE + 8];
    int it;
    int bad = 0;

    for (it = 0; it < 4000; it++) {
        int bd = (it & 1) ? 10 : 8;
        int hi = (1 << bd) - 1;
        int w = sizes[rnd() % 5];
        int h = sizes[rnd() % 5];
        int mode = 1 + (int)(rnd() % 8);
        int delta = deltas[rnd() % 7];
        int ft = (int)(rnd() & 1);
        int plane = (int)(rnd() % 3);
        int have_a = (int)(rnd() & 1);
        int have_l = (int)(rnd() & 1);
        int x = ORIGIN_X, y = ORIGIN_Y;
        int i;
        struct edge_rec r;
        int16_t *A = abuf + 2, *L = lbuf + 2;
        int16_t *Ae = aexp + 2, *Le = lexp + 2;

        for (i = 0; i < AV1_INTRA_MAX_EDGE + 8; i++) {
            abuf[i] = (int16_t)(rnd() & hi);
            lbuf[i] = (int16_t)(rnd() & hi);
        }
        memcpy(aexp, abuf, sizeof(abuf));
        memcpy(lexp, lbuf, sizeof(lbuf));

        memset(&r, 0, sizeof(r));
        r.above = (uint64_t)(uintptr_t)A;
        r.left = (uint64_t)(uintptr_t)L;
        r.w = (uint32_t)w;
        r.h = (uint32_t)h;
        r.bitdepth = (uint32_t)bd;
        r.mode = (uint32_t)mode;
        r.angle_delta = delta;
        r.plane = (uint32_t)plane;
        r.have_above = (uint32_t)have_a;
        r.have_left = (uint32_t)have_l;
        r.filter_type = (uint32_t)ft;
        r.x = x;
        r.y = y;
        r.max_x = PLANE_STRIDE - 1;
        r.max_y = PLANE_ROWS - 1;
        r.enable = 1;

        CHECK(edge_fn(&r) == 0, "edge filter returned error");
        ref_edge_apply(Ae, Le, w, h, bd, mode, delta, have_a, have_l, ft, x, y,
                       PLANE_STRIDE - 1, PLANE_ROWS - 1, 1);
        if (memcmp(abuf, aexp, sizeof(abuf)) != 0 ||
            memcmp(lbuf, lexp, sizeof(lbuf)) != 0) {
            bad++;
            if (bad <= 5) {
                int k;
                for (k = 0; k < AV1_INTRA_MAX_EDGE + 8; k++) {
                    if (abuf[k] != aexp[k] || lbuf[k] != lexp[k]) {
                        CHECK(0,
                              "edge mismatch it=%d mode=%d delta=%d %dx%d bd=%d "
                              "ft=%d have=%d%d at slot %d (A %d/%d L %d/%d)",
                              it, mode, delta, w, h, bd, ft, have_a, have_l, k,
                              abuf[k], aexp[k], lbuf[k], lexp[k]);
                        break;
                    }
                }
            }
        }
    }
    CHECK(bad == 0, "edge standalone mismatches: %d", bad);
}

/* Random records over the whole plane: any block position, maxX / maxY at
 * or beyond the block start, every availability the position allows, every
 * mode, delta, edge filter setting and (plane 0) filter intra. */
static void test_pred_random(void)
{
    static const int sizes[5] = {4, 8, 16, 32, 64};
    int it;

    for (it = 0; it < 30000; it++) {
        struct pred_rec r;
        char tag[192];
        int bd = (rnd() & 1) ? 10 : 8;
        int w = sizes[rnd() % 5], h = sizes[rnd() % 5];
        int x = (int)(rnd() % (uint32_t)(PLANE_STRIDE - w + 1));
        int y = (int)(rnd() % (uint32_t)(PLANE_ROWS - h + 1));
        int mode = (int)(rnd() % 13);

        memset(&r, 0, sizeof(r));
        fill_plane(bd);
        r.base = (uint64_t)(uintptr_t)got_plane;
        r.stride = PLANE_STRIDE;
        r.x = x;
        r.y = y;
        r.w = (uint32_t)w;
        r.h = (uint32_t)h;
        r.bitdepth = (uint32_t)bd;
        r.mode = (uint32_t)mode;
        r.angle_delta = is_directional(mode) ? (int)(rnd() % 7) - 3 : 0;
        r.plane = rnd() % 3;
        r.have_left = x > 0 ? rnd() & 1 : 0;
        r.have_above = y > 0 ? rnd() & 1 : 0;
        r.have_above_right = r.have_above ? rnd() & 1 : 0;
        r.have_below_left = r.have_left ? rnd() & 1 : 0;
        r.max_x = (uint32_t)x + rnd() % (uint32_t)(PLANE_STRIDE - x);
        r.max_y = (uint32_t)y + rnd() % (uint32_t)(PLANE_ROWS - y);
        r.enable_edge = rnd() & 1;
        r.filter_type = rnd() & 1;
        if (r.plane == 0 && (rnd() % 6) == 0) {
            r.use_filter_intra = 1;
            r.filter_intra_mode = rnd() % 5;
        }
        snprintf(tag, sizeof(tag),
                 "random mode=%d %dx%d at %d,%d bd=%d plane=%u av=%u%u ar=%u bl=%u "
                 "max=%u,%u en=%u ft=%u delta=%d fi=%u/%u",
                 mode, w, h, x, y, bd, r.plane, r.have_left, r.have_above,
                 r.have_above_right, r.have_below_left, r.max_x, r.max_y,
                 r.enable_edge, r.filter_type, r.angle_delta, r.use_filter_intra,
                 r.filter_intra_mode);
        CHECK(pred_fn(&r) == 0, "%s returned error", tag);
        {
            struct pred_rec ref = r;
            memcpy(exp_plane, orig_plane, sizeof(exp_plane));
            ref_predict(&ref, exp_plane, PLANE_STRIDE);
        }
        check_plane(bd, w, h, x, y, tag);
        cov_cases++;
        if (failures > 25)
            return;
    }
}

/* 7.11.5 prediction step: dst = Clip1(DC + Round2Signed(alpha * ac, 6)) for
 * every CFL size, alpha in -16..16 and |ac| < 2^13. */
static void test_cfl(void)
{
    static const int sizes[4] = {4, 8, 16, 32};
    static int32_t ac[32 * 32];
    int it;

    for (it = 0; it < 20000; it++) {
        struct cfl_rec r;
        char tag[96];
        int bd = (rnd() & 1) ? 10 : 8;
        int w = sizes[rnd() % 4], h = sizes[rnd() % 4];
        int x = (int)(rnd() % (uint32_t)(PLANE_STRIDE - w + 1));
        int y = (int)(rnd() % (uint32_t)(PLANE_ROWS - h + 1));
        int alpha = (int)(rnd() % 33) - 16;
        int i, j;

        fill_plane(bd);
        for (i = 0; i < 32 * 32; i++)
            ac[i] = (int32_t)(rnd() % 16383) - 8191;
        memset(&r, 0, sizeof(r));
        r.dst = (uint64_t)(uintptr_t)(got_plane + y * PLANE_STRIDE + x);
        r.ac = (uint64_t)(uintptr_t)ac;
        r.stride = PLANE_STRIDE;
        r.w = (uint32_t)w;
        r.h = (uint32_t)h;
        r.alpha = alpha;
        r.bitdepth = (uint32_t)bd;
        cfl_fn(&r);
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++) {
                uint16_t *p = exp_plane + (y + i) * PLANE_STRIDE + x + j;
                *p = (uint16_t)clip1(*p + round2_signed(alpha * ac[i * 32 + j], 6), bd);
            }
        snprintf(tag, sizeof(tag), "cfl %dx%d bd=%d alpha=%d", w, h, bd, alpha);
        check_plane(bd, w, h, x, y, tag);
        cov_cases++;
        if (failures > 25)
            return;
    }
}

/* 7.11.5 luma part: L from the luma plane with the MaxLumaW / MaxLumaH
 * clamps (every subsampling, clamps cutting into or past the block start),
 * minus Round2(sum, log2(w * h)). */
static void test_cfl_ac(void)
{
    static const int sizes[4] = {4, 8, 16, 32};
    static const int subs[3][2] = {{1, 1}, {1, 0}, {0, 0}};
    static int32_t got[32 * 32], want[32 * 32];
    int it;

    for (it = 0; it < 20000; it++) {
        struct cfl_ac_rec r;
        int bd = (rnd() & 1) ? 10 : 8;
        int s = (int)(rnd() % 3), sx = subs[s][0], sy = subs[s][1];
        int w = sizes[rnd() % 4], h = sizes[rnd() % 4];
        int x = (int)(rnd() % (uint32_t)((PLANE_STRIDE >> sx) - w + 1));
        int y = (int)(rnd() % (uint32_t)((PLANE_ROWS >> sy) - h + 1));
        int max_x = 4 * (int)(1 + rnd() % (PLANE_STRIDE / 4)) - (1 << sx);
        int max_y = 4 * (int)(1 + rnd() % (PLANE_ROWS / 4)) - (1 << sy);
        int i, j, sum = 0, n, avg;

        fill_plane(bd);
        memset(got, 0x55, sizeof(got));
        memset(&r, 0, sizeof(r));
        r.luma = (uint64_t)(uintptr_t)orig_plane;
        r.out = (uint64_t)(uintptr_t)got;
        r.stride = PLANE_STRIDE;
        r.x = (uint32_t)x;
        r.y = (uint32_t)y;
        r.w = (uint32_t)w;
        r.h = (uint32_t)h;
        r.subx = (uint32_t)sx;
        r.suby = (uint32_t)sy;
        r.max_x = (uint32_t)max_x;
        r.max_y = (uint32_t)max_y;
        cfl_ac_fn(&r);
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++) {
                int ly = min_i((y + i) << sy, max_y), lx = min_i((x + j) << sx, max_x);
                int t = orig_plane[ly * PLANE_STRIDE + lx];
                if (sx)
                    t += orig_plane[ly * PLANE_STRIDE + lx + 1];
                if (sy) {
                    t += orig_plane[(ly + 1) * PLANE_STRIDE + lx];
                    if (sx)
                        t += orig_plane[(ly + 1) * PLANE_STRIDE + lx + 1];
                }
                want[i * 32 + j] = t << (3 - sx - sy);
                sum += want[i * 32 + j];
            }
        for (n = 0; (1 << n) < w * h; n++)
            ;
        avg = round2(sum, n);
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                want[i * 32 + j] -= avg;
        for (i = 0; i < h; i++)
            for (j = 0; j < w; j++)
                if (got[i * 32 + j] != want[i * 32 + j]) {
                    CHECK(0, "cfl_ac %dx%d at %d,%d sub=%d%d max=%d,%d: [%d][%d] got %d want %d",
                          w, h, x, y, sx, sy, max_x, max_y, i, j, got[i * 32 + j],
                          want[i * 32 + j]);
                    i = h;
                    break;
                }
        cov_cases++;
        if (failures > 25)
            return;
    }
}

static void test_invalid(void)
{
    struct pred_rec r;
    struct edge_rec e;
    uint16_t plane[64 * 64];
    int16_t ebuf[AV1_INTRA_MAX_EDGE + 8];

    memset(plane, 0, sizeof(plane));
    memset(ebuf, 0, sizeof(ebuf));
    memset(&r, 0, sizeof(r));
    r.base = (uint64_t)(uintptr_t)plane;
    r.stride = 64;
    r.w = 8;
    r.h = 8;
    r.bitdepth = 8;
    r.mode = 0;
    r.max_x = 63;
    r.max_y = 63;

    CHECK(pred_fn(NULL) == 1, "null pred record accepted");
    CHECK(pred_fn(&r) == 0, "valid pred record rejected");
    r.base = 0;
    CHECK(pred_fn(&r) == 1, "null base accepted");
    r.base = (uint64_t)(uintptr_t)plane;
    r.w = 6;
    CHECK(pred_fn(&r) == 1, "non-power-of-two width accepted");
    r.w = 8;
    r.h = 128;
    CHECK(pred_fn(&r) == 1, "oversized height accepted");
    r.h = 8;
    r.bitdepth = 12;
    CHECK(pred_fn(&r) == 1, "bad bit depth accepted");
    r.bitdepth = 8;
    r.mode = 13;
    CHECK(pred_fn(&r) == 1, "bad mode accepted");
    r.mode = 3;
    r.angle_delta = 4;
    CHECK(pred_fn(&r) == 1, "bad angle delta accepted");
    r.angle_delta = 0;
    r.plane = 3;
    CHECK(pred_fn(&r) == 1, "bad plane accepted");
    r.plane = 1;
    r.use_filter_intra = 1;
    CHECK(pred_fn(&r) == 1, "chroma filter intra accepted");
    r.plane = 0;
    r.filter_intra_mode = 5;
    CHECK(pred_fn(&r) == 1, "bad filter intra mode accepted");
    r.filter_intra_mode = 0;
    r.use_filter_intra = 0;
    r.x = 64;
    CHECK(pred_fn(&r) == 1, "block starting beyond max_x accepted");
    r.x = 0;
    r.y = 64;
    CHECK(pred_fn(&r) == 1, "block starting beyond max_y accepted");
    r.y = 0;
    r.x = 0;
    r.have_left = 1;
    CHECK(pred_fn(&r) == 1, "left availability at x=0 accepted");
    r.have_left = 0;
    r.have_above = 1;
    CHECK(pred_fn(&r) == 1, "above availability at y=0 accepted");
    r.have_above = 0;
    r.enable_edge = 2;
    CHECK(pred_fn(&r) == 1, "bad edge enable accepted");
    r.enable_edge = 0;
    r.stride = 4;
    CHECK(pred_fn(&r) == 1, "short stride accepted");
    r.stride = 64;

    memset(&e, 0, sizeof(e));
    CHECK(av1_intra_edge_filter(NULL) == 1, "null edge record accepted");
    e.above = (uint64_t)(uintptr_t)(ebuf + 2);
    e.left = (uint64_t)(uintptr_t)(ebuf + 2);
    e.w = 8;
    e.h = 8;
    e.bitdepth = 8;
    e.mode = 3;
    e.angle_delta = 0;
    e.max_x = 63;
    e.max_y = 63;
    e.enable = 1;
    CHECK(av1_intra_edge_filter(&e) == 0, "valid edge record rejected");
    e.above = 0;
    CHECK(av1_intra_edge_filter(&e) == 1, "null above accepted");
    e.above = (uint64_t)(uintptr_t)(ebuf + 2);
    e.mode = 0;
    CHECK(av1_intra_edge_filter(&e) == 1, "non-directional edge mode accepted");
    e.mode = 9;
    CHECK(av1_intra_edge_filter(&e) == 1, "smooth edge mode accepted");
    e.mode = 3;
    e.bitdepth = 9;
    CHECK(av1_intra_edge_filter(&e) == 1, "bad edge bit depth accepted");
    e.bitdepth = 8;
    e.enable = 0;
    CHECK(av1_intra_edge_filter(&e) == 0, "disabled edge record rejected");
}

int main(void)
{
    int i;

    __builtin_cpu_init();
    for (int k = 0; k < (__builtin_cpu_supports("avx2") ? 2 : 1); k++) {
        pred_fn = k ? av1_intra_pred_avx2 : av1_intra_pred;
        edge_fn = k ? av1_intra_edge_filter_avx2 : av1_intra_edge_filter;
        cfl_fn = k ? av1_intra_cfl_avx2 : av1_intra_cfl;
        cfl_ac_fn = k ? av1_intra_cfl_ac_avx2 : av1_intra_cfl_ac;
        test_pred_all_modes();
        test_pred_availability();
        test_pred_beyond_max();
        test_filter_intra();
        test_pred_random();
        test_cfl();
        test_cfl_ac();
        test_edge_standalone();
        test_invalid();
    }

    for (i = 0; i < 13; i++)
        CHECK(cov_mode[i] > 0, "mode %d never exercised", i);
    CHECK(cov_strength[0] > 0 && cov_strength[1] > 0 && cov_strength[2] > 0 &&
              cov_strength[3] > 0,
          "edge strength coverage %d/%d/%d/%d", cov_strength[0],
          cov_strength[1], cov_strength[2], cov_strength[3]);
    CHECK(cov_upsample[0] > 0 && cov_upsample[1] > 0,
          "upsample coverage %d/%d", cov_upsample[0], cov_upsample[1]);
    CHECK(cov_out_of_block == 0, "out-of-block writes: %ld", cov_out_of_block);

    if (failures) {
        printf("av1_intra_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_intra_test: %ld cases OK [strength=%d/%d/%d/%d up=%d/%d "
           "out_of_block=%ld]\n",
           cov_cases, cov_strength[0], cov_strength[1], cov_strength[2],
           cov_strength[3], cov_upsample[0], cov_upsample[1], cov_out_of_block);
    return 0;
}

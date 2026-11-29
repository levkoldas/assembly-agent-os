/* av1_lr_test.c - independent reference check for the AV1 loop restoration
 * block kernel.
 *
 * The reference below is a direct transcription of AV1 sections 7.17.1
 * through 7.17.6: get source sample, the Wiener filter and coefficient
 * expansion, the self-guided box filter (including the z/a2/b2 arithmetic)
 * and the projection.  It shares no code with the assembly.
 *
 * Randomized blocks cover every restoration type, both bit depths, all 16
 * SGR parameter sets, every width and height 1..8 (including rectangles),
 * stripe sources above/below the block, coordinate clamping at the plane
 * edges and the duplicated second line above/below the stripe.  Full plane
 * arrays are compared so out-of-block writes are also caught.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#define LR_PLANE 0
#define LR_BITDEPTH 4
#define LR_X 8
#define LR_Y 12
#define LR_W 16
#define LR_H 20
#define LR_TYPE 24
#define LR_STRIDE 28
#define LR_PLANE_END_X 32
#define LR_PLANE_END_Y 36
#define LR_STRIPE_START 40
#define LR_STRIPE_END 44
#define LR_SGR_SET 48
#define LR_CURR 56
#define LR_CDEF 64
#define LR_LR 72
#define LR_WIENER 80
#define LR_SGR_XQD 88
#define LR_CURR_BELOW 96
#define LR_SIZE 104

#define RESTORE_NONE 0
#define RESTORE_WIENER 2
#define RESTORE_SGRPROJ 3

#define SGR_PRJ_BITS 7
#define SGR_RST_BITS 4
#define SGR_MTABLE_BITS 20
#define SGR_RECIP_BITS 12
#define SGR_BITS 8
#define FILTER_BITS 7
#define INTER_ROUND0 3
#define INTER_ROUND1 11

struct lr {
    uint32_t plane, bitdepth, x, y, w, h, type, stride;
    uint32_t plane_end_x, plane_end_y, stripe_start, stripe_end, sgr_set;
    uint64_t curr, cdef, lr, wiener, sgr_xqd, curr_below;
};

_Static_assert(sizeof(struct lr) == LR_SIZE, "record ABI");
_Static_assert(offsetof(struct lr, curr) == LR_CURR, "curr offset");
_Static_assert(offsetof(struct lr, cdef) == LR_CDEF, "cdef offset");
_Static_assert(offsetof(struct lr, lr) == LR_LR, "lr offset");
_Static_assert(offsetof(struct lr, wiener) == LR_WIENER, "wiener offset");
_Static_assert(offsetof(struct lr, sgr_xqd) == LR_SGR_XQD, "xqd offset");
_Static_assert(offsetof(struct lr, curr_below) == LR_CURR_BELOW, "curr_below offset");

extern int av1_lr_block(struct lr *);
extern int av1_lr_plane(void *record);

#define STRIDE 48
#define ROWS 48
#define MAXPIX (STRIDE * ROWS)

static uint16_t g_curr[MAXPIX], g_cdef[MAXPIX], g_lr[MAXPIX];
/* Distinct rows-below-the-stripe source (LR_CURR_BELOW != LR_CURR). */
static uint16_t g_curr_alt[MAXPIX];
static uint16_t g_curr_before[MAXPIX], g_cdef_before[MAXPIX];

static int failures;
static uint32_t rng_state = 0x9e3779b9u;

/* Branch-coverage observations from the reference run. */
static int cov_type[4], cov_bd[2], cov_set[16], cov_plane[3], cov_w[9], cov_h[9];
static int cov_z0, cov_zmid, cov_zhi, cov_r0zero, cov_r1zero;
static int cov_above, cov_below, cov_inside;
static int cov_xclamp, cov_yclamp, cov_dupabove, cov_dupbelow;
static int cov_wneg, cov_wpos, cov_chroma0;

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            printf("FAIL: ");                                                  \
            printf(__VA_ARGS__);                                               \
            printf("\n");                                                      \
            failures++;                                                        \
        }                                                                      \
    } while (0)

static uint32_t rnd(void)
{
    uint32_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng_state = x;
    return x;
}

static int clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static int64_t round2(int64_t v, int n)
{
    if (!n)
        return v;
    return (v + ((int64_t)1 << (n - 1))) >> n;
}

static const int sgr_params[16][4] = {
    {2, 12, 1, 4},   {2, 15, 1, 6},   {2, 18, 1, 8},   {2, 21, 1, 9},
    {2, 24, 1, 10},  {2, 29, 1, 11},  {2, 36, 1, 12},  {2, 45, 1, 13},
    {2, 56, 1, 14},  {2, 68, 1, 15},  {0, 0, 1, 5},    {0, 0, 1, 8},
    {0, 0, 1, 11},   {0, 0, 1, 14},   {2, 30, 0, 0},   {2, 75, 0, 0},
};

/* Section 7.17.6. */
static int ref_get(const struct lr *r, int x, int y)
{
    const uint16_t *src;
    int ss = (int)r->stripe_start;
    int se = (int)r->stripe_end;

    if (x < 0) {
        cov_xclamp++;
        x = 0;
    } else if (x > (int)r->plane_end_x) {
        cov_xclamp++;
        x = (int)r->plane_end_x;
    }
    if (y < 0) {
        cov_yclamp++;
        y = 0;
    } else if (y > (int)r->plane_end_y) {
        cov_yclamp++;
        y = (int)r->plane_end_y;
    }

    if (y < ss) {
        cov_above++;
        if (y < ss - 2) {
            cov_dupabove++;
            y = ss - 2;
        }
        src = (const uint16_t *)r->curr;
    } else if (y > se) {
        cov_below++;
        if (y > se + 2) {
            cov_dupbelow++;
            y = se + 2;
        }
        src = (const uint16_t *)r->curr_below;
    } else {
        cov_inside++;
        src = (const uint16_t *)r->cdef;
    }
    return src[y * (int)r->stride + x];
}

/* Section 7.17.5. */
static void wiener_expand(const int32_t coeff[3], int32_t filter[7])
{
    int i;

    filter[3] = 128;
    for (i = 0; i < 3; i++) {
        int c = coeff[i];
        filter[i] = c;
        filter[6 - i] = c;
        filter[3] -= 2 * c;
    }
}

/* Section 7.17.4. */
static void ref_wiener(const struct lr *r, uint16_t *out)
{
    const int32_t *c = (const int32_t *)r->wiener;
    int32_t vfilter[7], hfilter[7];
    int32_t inter[14][8];
    int bd = (int)r->bitdepth;
    int w = (int)r->w, h = (int)r->h;
    int offset = 1 << (bd + FILTER_BITS - INTER_ROUND0 - 1);
    int limit = (1 << (bd + 1 + FILTER_BITS - INTER_ROUND0)) - 1;
    int rr, col, t;

    wiener_expand(c, vfilter);
    wiener_expand(c + 3, hfilter);
    if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[3] < 0 || c[4] < 0 ||
        c[5] < 0)
        cov_wneg++;
    if (c[0] > 0 || c[1] > 0 || c[2] > 0 || c[3] > 0 || c[4] > 0 ||
        c[5] > 0)
        cov_wpos++;
    if (r->plane != 0 && c[0] == 0)
        cov_chroma0++;

    for (rr = 0; rr < h + 6; rr++) {
        for (col = 0; col < w; col++) {
            int64_t s = 0;
            int v;
            for (t = 0; t < 7; t++)
                s += (int64_t)hfilter[t] *
                     ref_get(r, (int)r->x + col + t - 3, (int)r->y + rr - 3);
            v = (int)round2(s, INTER_ROUND0);
            inter[rr][col] = clip3(-offset, limit - offset, v);
        }
    }
    for (rr = 0; rr < h; rr++) {
        for (col = 0; col < w; col++) {
            int64_t s = 0;
            int v, maxv = (1 << bd) - 1;
            for (t = 0; t < 7; t++)
                s += (int64_t)vfilter[t] * inter[rr + t][col];
            v = (int)round2(s, INTER_ROUND1);
            out[((int)r->y + rr) * (int)r->stride + (int)r->x + col] =
                (uint16_t)clip3(0, maxv, v);
        }
    }
}

/* Section 7.17.3. */
static void ref_box(const struct lr *r, int set, int pass, int32_t F[8][8])
{
    int rpar = sgr_params[set][pass * 2 + 0];
    int eps = sgr_params[set][pass * 2 + 1];
    int bd = (int)r->bitdepth;
    int w = (int)r->w, h = (int)r->h;
    int32_t A[10][10], B[10][10];
    int64_t s;
    int n, n2e, oneOverN;
    int i, j, dy, dx;

    if (rpar == 0)
        return;

    n = (2 * rpar + 1) * (2 * rpar + 1);
    n2e = n * n * eps;
    s = ((1 << SGR_MTABLE_BITS) + n2e / 2) / n2e;
    oneOverN = ((1 << SGR_RECIP_BITS) + n / 2) / n;

    for (i = -1; i < h + 1; i++) {
        for (j = -1; j < w + 1; j++) {
            int64_t a = 0, b = 0;
            int64_t aa, d, p, z, b2;
            int a2;
            for (dy = -rpar; dy <= rpar; dy++) {
                for (dx = -rpar; dx <= rpar; dx++) {
                    int c = ref_get(r, (int)r->x + j + dx,
                                    (int)r->y + i + dy);
                    a += (int64_t)c * c;
                    b += c;
                }
            }
            aa = round2(a, 2 * (bd - 8));
            d = round2(b, bd - 8);
            p = aa * n - d * d;
            if (p < 0)
                p = 0;
            z = round2(p * s, SGR_MTABLE_BITS);
            if (z >= 255) {
                cov_zhi++;
                a2 = 256;
            } else if (z == 0) {
                cov_z0++;
                a2 = 1;
            } else {
                cov_zmid++;
                a2 = (int)(((z << SGR_BITS) + (z / 2)) / (z + 1));
            }
            b2 = (int64_t)((1 << SGR_BITS) - a2) * b * oneOverN;
            A[i + 1][j + 1] = a2;
            B[i + 1][j + 1] = (int32_t)round2(b2, SGR_RECIP_BITS);
        }
    }

    for (i = 0; i < h; i++) {
        int shift = 5;
        if (pass == 0 && (i & 1))
            shift = 4;
        for (j = 0; j < w; j++) {
            int64_t a = 0, b = 0;
            int64_t v;
            for (dy = -1; dy <= 1; dy++) {
                for (dx = -1; dx <= 1; dx++) {
                    int weight;
                    if (pass == 0) {
                        if ((i + dy) & 1)
                            weight = (dx == 0) ? 6 : 5;
                        else
                            weight = 0;
                    } else {
                        weight = (dx == 0 || dy == 0) ? 4 : 3;
                    }
                    a += (int64_t)weight * A[i + dy + 1][j + dx + 1];
                    b += (int64_t)weight * B[i + dy + 1][j + dx + 1];
                }
            }
            v = a * ((const uint16_t *)r->cdef)[((int)r->y + i) *
                                                    (int)r->stride +
                                                (int)r->x + j] +
                b;
            F[i][j] = (int32_t)round2(v, SGR_BITS + shift - SGR_RST_BITS);
        }
    }
}

/* Section 7.17.2. */
static void ref_sgr(const struct lr *r, uint16_t *out)
{
    const int32_t *xqd = (const int32_t *)r->sgr_xqd;
    int set = (int)r->sgr_set;
    int32_t flt0[8][8], flt1[8][8];
    int w0 = xqd[0], w1 = xqd[1];
    int w2 = (1 << SGR_PRJ_BITS) - w0 - w1;
    int r0 = sgr_params[set][0];
    int r1 = sgr_params[set][2];
    int bd = (int)r->bitdepth;
    int maxv = (1 << bd) - 1;
    int i, j;

    if (r0 == 0)
        cov_r0zero++;
    if (r1 == 0)
        cov_r1zero++;
    memset(flt0, 0, sizeof(flt0));
    memset(flt1, 0, sizeof(flt1));
    ref_box(r, set, 0, flt0);
    ref_box(r, set, 1, flt1);

    for (i = 0; i < (int)r->h; i++) {
        for (j = 0; j < (int)r->w; j++) {
            int64_t u = (int64_t)((const uint16_t *)r->cdef)
                            [((int)r->y + i) * (int)r->stride + (int)r->x + j]
                        << SGR_RST_BITS;
            int64_t v = (int64_t)w1 * u;
            int64_t s;
            if (r0)
                v += (int64_t)w0 * flt0[i][j];
            else
                v += (int64_t)w0 * u;
            if (r1)
                v += (int64_t)w2 * flt1[i][j];
            else
                v += (int64_t)w2 * u;
            s = round2(v, SGR_RST_BITS + SGR_PRJ_BITS);
            out[((int)r->y + i) * (int)r->stride + (int)r->x + j] =
                (uint16_t)clip3(0, maxv, (int)s);
        }
    }
}

static void ref_block(const struct lr *r, uint16_t *out)
{
    int i, j;

    if (r->type == RESTORE_NONE) {
        for (i = 0; i < (int)r->h; i++)
            for (j = 0; j < (int)r->w; j++)
                out[((int)r->y + i) * (int)r->stride + (int)r->x + j] =
                    g_cdef[((int)r->y + i) * (int)r->stride + (int)r->x + j];
    } else if (r->type == RESTORE_WIENER) {
        ref_wiener(r, out);
    } else {
        ref_sgr(r, out);
    }
}

static void fill_random(int bd, int lo, int hi)
{
    int i;
    int maxv = (1 << bd) - 1;
    for (i = 0; i < MAXPIX; i++) {
        uint32_t v = lo + rnd() % (uint32_t)(hi - lo + 1);
        if ((int)v > maxv)
            v = maxv;
        g_curr[i] = (uint16_t)v;
        g_cdef[i] = (uint16_t)v;
    }
    for (i = 0; i < MAXPIX; i++)
        g_lr[i] = (uint16_t)(0xA500u + (rnd() & 0x3FFu));
}

static void fill_flat(int bd, int value)
{
    int i;
    for (i = 0; i < MAXPIX; i++) {
        g_curr[i] = (uint16_t)value;
        g_cdef[i] = (uint16_t)value;
        g_lr[i] = 0xA5A5;
    }
    (void)bd;
}

static void rand_xqd(struct lr *r)
{
    int w0 = -96 + (int)(rnd() % 128); /* -96..31 */
    int w1 = -32 + (int)(rnd() % 128); /* -32..95 */
    r->sgr_xqd = (uint64_t)(uintptr_t)g_lr; /* overwritten below */
    {
        static int32_t xqd[2];
        xqd[0] = w0;
        xqd[1] = w1;
        r->sgr_xqd = (uint64_t)(uintptr_t)xqd;
    }
}

static void rand_wiener(struct lr *r)
{
    static int32_t coeff[6];
    coeff[0] = -5 + (int)(rnd() % 16);  /* -5..10 */
    coeff[1] = -23 + (int)(rnd() % 32); /* -23..8 */
    coeff[2] = -17 + (int)(rnd() % 64); /* -17..46 */
    coeff[3] = r->plane ? 0 : -5 + (int)(rnd() % 16);
    coeff[4] = -23 + (int)(rnd() % 32);
    coeff[5] = -17 + (int)(rnd() % 64);
    r->wiener = (uint64_t)(uintptr_t)coeff;
}

/* Run one record through both implementations and compare full planes. */
static void run_case(const struct lr *r, const char *what)
{
    uint16_t expect[MAXPIX];
    int ret;
    int i;

    memcpy(expect, g_lr, sizeof(expect));
    memcpy(g_curr_before, g_curr, sizeof(g_curr));
    memcpy(g_cdef_before, g_cdef, sizeof(g_cdef));
    ref_block(r, expect);
    ret = av1_lr_block((struct lr *)r);
    CHECK(ret == 0, "%s: av1_lr_block returned %d", what, ret);
    for (i = 0; i < MAXPIX; i++) {
        if (g_lr[i] != expect[i]) {
            CHECK(0, "%s: lr[%d] asm %u ref %u (plane %u bd %u type %u "
                     "x %u y %u w %u h %u)",
                  what, i, g_lr[i], expect[i], r->plane, r->bitdepth, r->type,
                  r->x, r->y, r->w, r->h);
            break;
        }
    }
    CHECK(memcmp(g_curr, g_curr_before, sizeof(g_curr)) == 0,
          "%s: curr plane modified", what);
    CHECK(memcmp(g_cdef, g_cdef_before, sizeof(g_cdef)) == 0,
          "%s: cdef plane modified", what);

    cov_type[r->type]++;
    cov_bd[r->bitdepth == 8 ? 0 : 1]++;
    cov_plane[r->plane]++;
    cov_w[r->w]++;
    cov_h[r->h]++;
    if (r->type == RESTORE_SGRPROJ)
        cov_set[r->sgr_set]++;
}

static void make_stripe(struct lr *r, int mode)
{
    int y = (int)r->y, h = (int)r->h;
    int pendy = (int)r->plane_end_y;

    switch (mode % 5) {
    case 0:
        r->stripe_start = (uint32_t)y;
        r->stripe_end = (uint32_t)(y + h - 1);
        break;
    case 1:
        r->stripe_start = (uint32_t)(y > 4 ? y - 4 : 0);
        r->stripe_end = (uint32_t)(y + h - 1 + 4 > pendy
                                       ? pendy : y + h - 1 + 4);
        break;
    case 2:
        r->stripe_start = (uint32_t)y;
        r->stripe_end = (uint32_t)((y + h - 1 + 3) > pendy
                                       ? pendy : y + h - 1 + 3);
        break;
    case 3:
        r->stripe_start = (uint32_t)(y > 2 ? y - 2 : 0);
        r->stripe_end = (uint32_t)(y + h - 1);
        break;
    default:
        r->stripe_start = (uint32_t)y;
        r->stripe_end = (uint32_t)(y + h - 1);
        break;
    }
    if (r->stripe_start > r->stripe_end)
        r->stripe_start = r->stripe_end;
}

static void rand_params(struct lr *r)
{
    r->sgr_set = rnd() % 16;
    rand_wiener(r);
    rand_xqd(r);
}

static void test_matrix(void)
{
    static const uint32_t types[3] = {RESTORE_NONE, RESTORE_WIENER,
                                      RESTORE_SGRPROJ};
    int bd, ti, w, h;
    int case_no = 0;

    for (bd = 8; bd <= 10; bd += 2) {
        for (ti = 0; ti < 3; ti++) {
            for (w = 1; w <= 8; w++) {
                for (h = 1; h <= 8; h++) {
                    struct lr r;
                    int W = 24, H = 24;

                    memset(&r, 0, sizeof(r));
                    fill_random(bd, 0, (1 << bd) - 1);
                    r.plane = (uint32_t)(case_no % 3);
                    r.bitdepth = (uint32_t)bd;
                    r.w = (uint32_t)w;
                    r.h = (uint32_t)h;
                    r.x = rnd() % (uint32_t)(W - w + 1);
                    r.y = rnd() % (uint32_t)(H - h + 1);
                    r.stride = STRIDE;
                    r.plane_end_x = W - 1;
                    r.plane_end_y = H - 1;
                    r.curr = (uint64_t)(uintptr_t)g_curr;
                    r.curr_below = r.curr;
                    if (case_no & 1) {
                        for (int i = 0; i < MAXPIX; i++)
                            g_curr_alt[i] = (uint16_t)(rnd() % (1u << bd));
                        r.curr_below = (uint64_t)(uintptr_t)g_curr_alt;
                    }
                    r.cdef = (uint64_t)(uintptr_t)g_cdef;
                    r.lr = (uint64_t)(uintptr_t)g_lr;
                    r.type = types[ti];
                    rand_params(&r);
                    make_stripe(&r, case_no);
                    run_case(&r, "matrix");
                    case_no++;
                }
            }
        }
    }
}

/* Targeted SGR z-branch cases (all 8-bit, set 0 unless noted). */
static void test_sgr_branches(void)
{
    struct lr r;
    int i;

    /* z == 0: perfectly flat windows. */
    memset(&r, 0, sizeof(r));
    fill_flat(8, 128);
    r.plane = 0;
    r.bitdepth = 8;
    r.x = 6;
    r.y = 6;
    r.w = 8;
    r.h = 8;
    r.stride = STRIDE;
    r.plane_end_x = 31;
    r.plane_end_y = 31;
    r.stripe_start = 4;
    r.stripe_end = 31;
    r.curr = (uint64_t)(uintptr_t)g_curr;
    r.curr_below = r.curr;
    r.cdef = (uint64_t)(uintptr_t)g_cdef;
    r.lr = (uint64_t)(uintptr_t)g_lr;
    r.type = RESTORE_SGRPROJ;
    r.sgr_set = 0;
    {
        static int32_t xqd[2] = {10, 20};
        r.sgr_xqd = (uint64_t)(uintptr_t)xqd;
    }
    run_case(&r, "sgr z=0 target");

    /* z mid-range: low-amplitude noise, set 0. */
    memset(&r, 0, sizeof(r));
    fill_random(8, 90, 130);
    r.plane = 0;
    r.bitdepth = 8;
    r.x = 4;
    r.y = 4;
    r.w = 8;
    r.h = 8;
    r.stride = STRIDE;
    r.plane_end_x = 31;
    r.plane_end_y = 31;
    r.stripe_start = 4;
    r.stripe_end = 31;
    r.curr = (uint64_t)(uintptr_t)g_curr;
    r.curr_below = r.curr;
    r.cdef = (uint64_t)(uintptr_t)g_cdef;
    r.lr = (uint64_t)(uintptr_t)g_lr;
    r.type = RESTORE_SGRPROJ;
    r.sgr_set = 0;
    {
        static int32_t xqd[2] = {3, -7};
        r.sgr_xqd = (uint64_t)(uintptr_t)xqd;
    }
    run_case(&r, "sgr z mid target");

    /* z >= 255: full-range noise, several sets. */
    for (i = 0; i < 6; i++) {
        memset(&r, 0, sizeof(r));
        fill_random(8, 0, 255);
        r.plane = (uint32_t)(i % 3);
        r.bitdepth = 8;
        r.x = (uint32_t)(2 + i);
        r.y = 3;
        r.w = 8;
        r.h = 8;
        r.stride = STRIDE;
        r.plane_end_x = 31;
        r.plane_end_y = 31;
        r.stripe_start = 0;
        r.stripe_end = 31;
        r.curr = (uint64_t)(uintptr_t)g_curr;
        r.curr_below = r.curr;
        r.cdef = (uint64_t)(uintptr_t)g_cdef;
        r.lr = (uint64_t)(uintptr_t)g_lr;
        r.type = RESTORE_SGRPROJ;
        r.sgr_set = (uint32_t)(i * 3 % 16);
        {
            static int32_t xqd[2];
            xqd[0] = -50 + i * 10;
            xqd[1] = 20 + i * 5;
            r.sgr_xqd = (uint64_t)(uintptr_t)xqd;
        }
        run_case(&r, "sgr z high target");
    }

    /* r0 == 0 sets 10..13 and r1 == 0 sets 14..15. */
    for (i = 10; i < 16; i++) {
        memset(&r, 0, sizeof(r));
        fill_random(10, 0, 1023);
        r.plane = (uint32_t)(i % 3);
        r.bitdepth = 10;
        r.x = 5;
        r.y = 7;
        r.w = 7;
        r.h = 5;
        r.stride = STRIDE;
        r.plane_end_x = 31;
        r.plane_end_y = 31;
        r.stripe_start = 7;
        r.stripe_end = 11;
        r.curr = (uint64_t)(uintptr_t)g_curr;
        r.curr_below = r.curr;
        r.cdef = (uint64_t)(uintptr_t)g_cdef;
        r.lr = (uint64_t)(uintptr_t)g_lr;
        r.type = RESTORE_SGRPROJ;
        r.sgr_set = (uint32_t)i;
        {
            static int32_t xqd[2] = {-32, 31};
            r.sgr_xqd = (uint64_t)(uintptr_t)xqd;
        }
        run_case(&r, "sgr radius-zero pass");
    }
}

/* Targeted stripe branch/clamp cases. */
static void test_stripes_and_edges(void)
{
    static const uint32_t types[2] = {RESTORE_WIENER, RESTORE_SGRPROJ};
    int ti, bd;

    for (bd = 8; bd <= 10; bd += 2) {
        for (ti = 0; ti < 2; ti++) {
            struct lr r;

            /* Third line above is folded onto the second line. */
            memset(&r, 0, sizeof(r));
            fill_random(bd, 0, (1 << bd) - 1);
            r.plane = 0;
            r.bitdepth = (uint32_t)bd;
            r.x = 7;
            r.y = 8;
            r.w = 8;
            r.h = 8;
            r.stride = STRIDE;
            r.plane_end_x = 39;
            r.plane_end_y = 39;
            r.stripe_start = 8;
            r.stripe_end = 15;
            r.curr = (uint64_t)(uintptr_t)g_curr;
            r.curr_below = r.curr;
            r.cdef = (uint64_t)(uintptr_t)g_cdef;
            r.lr = (uint64_t)(uintptr_t)g_lr;
            r.type = types[ti];
            r.sgr_set = 15;
            rand_wiener(&r);
            rand_xqd(&r);
            run_case(&r, "dup line above");

            /* Third line below is folded onto the second line. */
            memset(&r, 0, sizeof(r));
            fill_random(bd, 0, (1 << bd) - 1);
            r.plane = 0;
            r.bitdepth = (uint32_t)bd;
            r.x = 7;
            r.y = 8;
            r.w = 8;
            r.h = 8;
            r.stride = STRIDE;
            r.plane_end_x = 39;
            r.plane_end_y = 39;
            r.stripe_start = 8;
            r.stripe_end = 15;
            r.curr = (uint64_t)(uintptr_t)g_curr;
            r.curr_below = r.curr;
            r.cdef = (uint64_t)(uintptr_t)g_cdef;
            r.lr = (uint64_t)(uintptr_t)g_lr;
            r.type = types[ti];
            r.sgr_set = 15;
            rand_wiener(&r);
            rand_xqd(&r);
            run_case(&r, "dup line below");

            /* Negative coordinates and PlaneEnd clamping on all edges. */
            memset(&r, 0, sizeof(r));
            fill_random(bd, 0, (1 << bd) - 1);
            r.plane = 2;
            r.bitdepth = (uint32_t)bd;
            r.x = 0;
            r.y = 0;
            r.w = 1;
            r.h = 5;
            r.stride = STRIDE;
            r.plane_end_x = 23;
            r.plane_end_y = 23;
            r.stripe_start = 0;
            r.stripe_end = 5;
            r.curr = (uint64_t)(uintptr_t)g_curr;
            r.curr_below = r.curr;
            r.cdef = (uint64_t)(uintptr_t)g_cdef;
            r.lr = (uint64_t)(uintptr_t)g_lr;
            r.type = types[ti];
            r.sgr_set = 0;
            rand_wiener(&r);
            rand_xqd(&r);
            run_case(&r, "clamp top-left");

            memset(&r, 0, sizeof(r));
            fill_random(bd, 0, (1 << bd) - 1);
            r.plane = 1;
            r.bitdepth = (uint32_t)bd;
            r.x = 23 - 3; /* block touches PlaneEndX */
            r.y = 23 - 4; /* block touches PlaneEndY */
            r.w = 4;
            r.h = 5;
            r.stride = STRIDE;
            r.plane_end_x = 23;
            r.plane_end_y = 23;
            r.stripe_start = 14;
            r.stripe_end = 23;
            r.curr = (uint64_t)(uintptr_t)g_curr;
            r.curr_below = r.curr;
            r.cdef = (uint64_t)(uintptr_t)g_cdef;
            r.lr = (uint64_t)(uintptr_t)g_lr;
            r.type = types[ti];
            r.sgr_set = 15;
            rand_wiener(&r);
            rand_xqd(&r);
            run_case(&r, "clamp bottom-right");
        }
    }
}

static void test_wiener_coeffs(void)
{
    static const int32_t sets[4][6] = {
        {3, -7, 15, 3, -7, 15},
        {-5, -23, -17, -5, -23, -17},
        {10, 8, 46, 10, 8, 46},
        {0, 8, 46, 0, 8, 46},
    };
    int i;

    for (i = 0; i < 4; i++) {
        struct lr r;
        memset(&r, 0, sizeof(r));
        fill_random(8, 0, 255);
        r.plane = (uint32_t)(i == 0 ? 0 : (i % 3));
        r.bitdepth = 8;
        r.x = 5;
        r.y = 5;
        r.w = 6;
        r.h = 7;
        r.stride = STRIDE;
        r.plane_end_x = 31;
        r.plane_end_y = 31;
        r.stripe_start = 5;
        r.stripe_end = 11;
        r.curr = (uint64_t)(uintptr_t)g_curr;
        r.curr_below = r.curr;
        r.cdef = (uint64_t)(uintptr_t)g_cdef;
        r.lr = (uint64_t)(uintptr_t)g_lr;
        r.type = RESTORE_WIENER;
        {
            static int32_t coeff[6];
            memcpy(coeff, sets[i], sizeof(coeff));
            if (r.plane != 0)
                coeff[0] = 0; /* chroma always has a zero outer coefficient */
            r.wiener = (uint64_t)(uintptr_t)coeff;
        }
        run_case(&r, "wiener coefficients");
    }
}

static void test_invalid(void)
{
    struct lr base;
    struct lr r;
    static int32_t xqd[2] = {1, 2};
    static int32_t wiener[6] = {1, 2, 3, 4, 5, 6};

    memset(&base, 0, sizeof(base));
    base.plane = 0;
    base.bitdepth = 8;
    base.x = 2;
    base.y = 2;
    base.w = 4;
    base.h = 4;
    base.type = RESTORE_SGRPROJ;
    base.stride = STRIDE;
    base.plane_end_x = 23;
    base.plane_end_y = 23;
    base.stripe_start = 2;
    base.stripe_end = 5;
    base.sgr_set = 3;
    base.curr = (uint64_t)(uintptr_t)g_curr;
    base.curr_below = base.curr;
    base.cdef = (uint64_t)(uintptr_t)g_cdef;
    base.lr = (uint64_t)(uintptr_t)g_lr;
    base.sgr_xqd = (uint64_t)(uintptr_t)xqd;
    base.wiener = (uint64_t)(uintptr_t)wiener;

    CHECK(av1_lr_block(NULL) == 1, "null record accepted");
    CHECK(av1_lr_block(&base) == 0, "valid base record rejected");

    r = base; r.plane = 3;
    CHECK(av1_lr_block(&r) == 1, "plane 3 accepted");
    r = base; r.bitdepth = 9;
    CHECK(av1_lr_block(&r) == 1, "bitdepth 9 accepted");
    r = base; r.type = 1;
    CHECK(av1_lr_block(&r) == 1, "type 1 accepted");
    r = base; r.w = 0;
    CHECK(av1_lr_block(&r) == 1, "w 0 accepted");
    r = base; r.w = 9;
    CHECK(av1_lr_block(&r) == 1, "w 9 accepted");
    r = base; r.h = 0;
    CHECK(av1_lr_block(&r) == 1, "h 0 accepted");
    r = base; r.h = 9;
    CHECK(av1_lr_block(&r) == 1, "h 9 accepted");
    r = base; r.stride = 0;
    CHECK(av1_lr_block(&r) == 1, "stride 0 accepted");
    r = base; r.stride = 10;
    CHECK(av1_lr_block(&r) == 1, "short stride accepted");
    r = base; r.lr = 0;
    CHECK(av1_lr_block(&r) == 1, "null lr accepted");
    r = base; r.cdef = 0;
    CHECK(av1_lr_block(&r) == 1, "null cdef accepted");
    r = base; r.curr = 0;
    CHECK(av1_lr_block(&r) == 1, "null curr accepted");
    r = base; r.curr_below = 0;
    CHECK(av1_lr_block(&r) == 1, "null curr_below accepted");
    r = base; r.sgr_xqd = 0;
    CHECK(av1_lr_block(&r) == 1, "null sgr_xqd accepted");
    r = base; r.sgr_set = 16;
    CHECK(av1_lr_block(&r) == 1, "sgr_set 16 accepted");
    r = base; r.type = RESTORE_WIENER; r.wiener = 0;
    CHECK(av1_lr_block(&r) == 1, "null wiener accepted");
    r = base; r.type = RESTORE_NONE; r.curr = 0;
    CHECK(av1_lr_block(&r) == 0, "NONE with null curr rejected");
    r = base; r.x = 24;
    CHECK(av1_lr_block(&r) == 1, "x beyond PlaneEndX accepted");
    r = base; r.y = 24;
    CHECK(av1_lr_block(&r) == 1, "y beyond PlaneEndY accepted");
    r = base; r.x = 22; r.w = 4;
    CHECK(av1_lr_block(&r) == 1, "w beyond PlaneEndX accepted");
    r = base; r.y = 22; r.h = 4;
    CHECK(av1_lr_block(&r) == 1, "h beyond PlaneEndY accepted");
    r = base; r.stripe_start = 6; r.stripe_end = 2;
    CHECK(av1_lr_block(&r) == 1, "inverted stripe accepted");
}

static void test_rectangles_and_planes(void)
{
    int bd, plane, i;

    for (bd = 8; bd <= 10; bd += 2) {
        for (plane = 0; plane < 3; plane++) {
            for (i = 0; i < 24; i++) {
                struct lr r;
                int w = 1 + (int)(rnd() % 8);
                int h = 1 + (int)(rnd() % 8);
                if (i % 4 == 0) {
                    w = 8;
                    h = 1 + (int)(rnd() % 8);
                } else if (i % 4 == 1) {
                    w = 1 + (int)(rnd() % 8);
                    h = 8;
                }
                memset(&r, 0, sizeof(r));
                fill_random(bd, 0, (1 << bd) - 1);
                r.plane = (uint32_t)plane;
                r.bitdepth = (uint32_t)bd;
                r.w = (uint32_t)w;
                r.h = (uint32_t)h;
                r.x = rnd() % (uint32_t)(24 - w + 1);
                r.y = rnd() % (uint32_t)(24 - h + 1);
                r.stride = STRIDE;
                r.plane_end_x = 23;
                r.plane_end_y = 23;
                r.curr = (uint64_t)(uintptr_t)g_curr;
                r.curr_below = r.curr;
                r.cdef = (uint64_t)(uintptr_t)g_cdef;
                r.lr = (uint64_t)(uintptr_t)g_lr;
                r.type = (uint32_t)(i % 3 == 0 ? RESTORE_NONE
                                               : (i % 3 == 1 ? RESTORE_WIENER
                                                             : RESTORE_SGRPROJ));
                r.sgr_set = rnd() % 16;
                rand_wiener(&r);
                rand_xqd(&r);
                make_stripe(&r, i * 7 + plane);
                run_case(&r, "rectangles");
            }
        }
    }
}


struct pl {
    uint32_t plane, bd, subx, suby;
    uint64_t curr, cdef, lr;
    uint32_t stride, fw, fh, mic, mir, unit_size;
    uint64_t type;
    uint32_t type_stride;
    uint64_t wiener, set, xqd;
    uint32_t unit_cols, unit_rows;
};

static void ref_plane(const struct pl *p, uint16_t *out)
{
    int endx = (((int)p->fw + (1 << p->subx) - 1) >> p->subx) - 1;
    int endy = (((int)p->fh + (1 << p->suby) - 1) >> p->suby) - 1;
    const uint8_t *type = (const uint8_t *)(uintptr_t)p->type;
    const uint8_t *set = (const uint8_t *)(uintptr_t)p->set;
    const int32_t *wiener = (const int32_t *)(uintptr_t)p->wiener;
    const int32_t *xqd = (const int32_t *)(uintptr_t)p->xqd;

    for (int y = 0; y < (int)p->fh; y += 4) {
        for (int x = 0; x < (int)p->fw; x += 4) {
            int row = y >> 2, col = x >> 2;
            int xp = (col * 4) >> p->subx;
            int yp = (row * 4) >> p->suby;
            int w = 4 >> p->subx, h = 4 >> p->suby;
            int stripe, ur, uc, idx, t;
            struct lr r;
            if (w > endx - xp + 1)
                w = endx - xp + 1;
            if (h > endy - yp + 1)
                h = endy - yp + 1;
            if (w <= 0 || h <= 0)
                continue;
            stripe = (row * 4 + 8) >> 6;
            ur = ((row * 4 + 8) >> p->suby) / (int)p->unit_size;
            if (ur >= (int)p->unit_rows)
                ur = (int)p->unit_rows - 1;
            uc = ((col * 4) >> p->subx) / (int)p->unit_size;
            if (uc >= (int)p->unit_cols)
                uc = (int)p->unit_cols - 1;
            idx = ur * (int)p->unit_cols + uc;
            t = type[ur * (int)p->type_stride + uc];
            memset(&r, 0, sizeof(r));
            r.plane = p->plane;
            r.bitdepth = p->bd;
            r.x = (uint32_t)xp;
            r.y = (uint32_t)yp;
            r.w = (uint32_t)w;
            r.h = (uint32_t)h;
            r.type = (uint32_t)t;
            r.stride = p->stride;
            r.plane_end_x = (uint32_t)endx;
            r.plane_end_y = (uint32_t)endy;
            r.stripe_start = (uint32_t)((-8 + stripe * 64) >> p->suby);
            r.stripe_end =
                r.stripe_start + (uint64_t)((64 >> p->suby) - 1);
            r.sgr_set = set[idx];
            r.curr = p->curr;
            r.curr_below = r.curr;
            r.cdef = p->cdef;
            r.lr = (uint64_t)(uintptr_t)out;
            r.wiener = (uint64_t)(uintptr_t)(wiener + idx * 6);
            r.sgr_xqd = (uint64_t)(uintptr_t)(xqd + idx * 2);
            if (av1_lr_block(&r) != 0) {
                fprintf(stderr,
                        "ref block fail plane=%u bd=%u x=%u y=%u w=%u h=%u "
                        "type=%u stride=%u endx=%u endy=%u ss=%u se=%u set=%u\n",
                        r.plane, r.bitdepth, r.x, r.y, r.w, r.h, r.type,
                        r.stride, r.plane_end_x, r.plane_end_y,
                        r.stripe_start, r.stripe_end, r.sgr_set);
                return;
            }
        }
    }
}

static void test_plane(void)
{
    enum { FW = 128, FH = 128 };
    uint16_t *curr = malloc((size_t)FW * FH * 2);
    uint16_t *cdef = malloc((size_t)FW * FH * 2);
    uint16_t *ra = malloc((size_t)FW * FH * 2);
    uint16_t *rb = malloc((size_t)FW * FH * 2);
    CHECK(curr && cdef && ra && rb, "lr plane allocation");
    if (!curr || !cdef || !ra || !rb)
        return;
    for (int n = 0; n < 200; n++) {
        int sub = (n & 1);
        int unit = (n & 2) ? 128 : 64;
        int bd = (n & 4) ? 10 : 8;
        int plane = (int)(rnd() % 3);
        int w = sub ? FW / 2 : FW, h = sub ? FH / 2 : FH;
        int uc = (w + unit / 2) / unit;
        int ur = (h + unit / 2) / unit;
        int nunit = uc * ur;
        uint8_t *type = malloc((size_t)nunit);
        uint8_t *set = malloc((size_t)nunit);
        int32_t *wiener = malloc((size_t)nunit * 6 * 4);
        int32_t *xqd = malloc((size_t)nunit * 2 * 4);
        struct pl p;

        if (!type || !set || !wiener || !xqd) { CHECK(0, "alloc"); return; }
        for (int i = 0; i < nunit; i++) {
            int t = (int[]){0, 2, 3}[rnd() % 3];
            type[i] = (uint8_t)t;
            set[i] = (uint8_t)(rnd() % 16);
            for (int k = 0; k < 6; k++)
                wiener[i * 6 + k] = (int32_t)(rnd() % 65) - 32;
            xqd[i * 2 + 0] = (int32_t)(rnd() % 129) - 64;
            xqd[i * 2 + 1] = (int32_t)(rnd() % 129) - 64;
        }
        int maxv = (1 << bd) - 1;
        for (int i = 0; i < w * h; i++) {
            curr[i] = (uint16_t)(rnd() % (uint32_t)(maxv + 1));
            cdef[i] = (uint16_t)(rnd() % (uint32_t)(maxv + 1));
            ra[i] = rb[i] = cdef[i];
        }
        memset(&p, 0, sizeof(p));
        p.plane = (uint32_t)plane;
        p.bd = (uint32_t)bd;
        p.subx = p.suby = (uint32_t)sub;
        p.curr = (uint64_t)(uintptr_t)curr;
        p.cdef = (uint64_t)(uintptr_t)cdef;
        p.stride = (uint32_t)w;
        p.fw = FW;
        p.fh = FH;
        p.mic = FW / 4;
        p.mir = FH / 4;
        p.unit_size = (uint32_t)unit;
        p.type = (uint64_t)(uintptr_t)type;
        p.type_stride = (uint32_t)uc;
        p.wiener = (uint64_t)(uintptr_t)wiener;
        p.set = (uint64_t)(uintptr_t)set;
        p.xqd = (uint64_t)(uintptr_t)xqd;
        p.unit_cols = (uint32_t)uc;
        p.unit_rows = (uint32_t)ur;

        ref_plane(&p, ra);
        p.lr = (uint64_t)(uintptr_t)rb;
        CHECK(av1_lr_plane(&p) == 0, "lr plane rejected n=%d", n);
        CHECK(memcmp(ra, rb, (size_t)w * h * 2) == 0,
              "lr plane mismatch n=%d plane=%d sub=%d unit=%d bd=%d", n,
              plane, sub, unit, bd);
        free(type); free(set); free(wiener); free(xqd);
        if (failures)
            break;
    }
    free(curr); free(cdef); free(ra); free(rb);
}

int main(void)
{
    test_plane();
    int i;

    test_matrix();
    test_rectangles_and_planes();
    test_sgr_branches();
    test_stripes_and_edges();
    test_wiener_coeffs();
    test_invalid();

    CHECK(cov_type[RESTORE_NONE] > 0, "NONE never exercised");
    CHECK(cov_type[RESTORE_WIENER] > 0, "WIENER never exercised");
    CHECK(cov_type[RESTORE_SGRPROJ] > 0, "SGRPROJ never exercised");
    CHECK(cov_bd[0] > 0 && cov_bd[1] > 0, "bit depths not both exercised");
    for (i = 0; i < 3; i++)
        CHECK(cov_plane[i] > 0, "plane %d never exercised", i);
    for (i = 0; i < 16; i++)
        CHECK(cov_set[i] > 0, "SGR set %d never exercised", i);
    for (i = 1; i <= 8; i++) {
        CHECK(cov_w[i] > 0, "width %d never exercised", i);
        CHECK(cov_h[i] > 0, "height %d never exercised", i);
    }
    CHECK(cov_z0 > 0, "SGR z==0 branch never exercised");
    CHECK(cov_zmid > 0, "SGR 0<z<255 branch never exercised");
    CHECK(cov_zhi > 0, "SGR z>=255 branch never exercised");
    CHECK(cov_r0zero > 0, "SGR r0==0 branch never exercised");
    CHECK(cov_r1zero > 0, "SGR r1==0 branch never exercised");
    CHECK(cov_above > 0, "stripe-above source never exercised");
    CHECK(cov_below > 0, "stripe-below source never exercised");
    CHECK(cov_inside > 0, "stripe-inside source never exercised");
    CHECK(cov_xclamp > 0, "PlaneEndX clamp never exercised");
    CHECK(cov_yclamp > 0, "PlaneEndY clamp never exercised");
    CHECK(cov_dupabove > 0, "above duplicate line never exercised");
    CHECK(cov_dupbelow > 0, "below duplicate line never exercised");
    CHECK(cov_wneg > 0, "negative Wiener coefficients never exercised");
    CHECK(cov_wpos > 0, "positive Wiener coefficients never exercised");
    CHECK(cov_chroma0 > 0, "chroma zero coefficient never exercised");

    if (failures) {
        printf("av1_lr_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_lr_test: PASS\n");
    return 0;
}

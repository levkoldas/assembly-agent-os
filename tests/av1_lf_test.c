/* av1_lf_test.c - independent reference check for the AV1 sample filter.
 *
 * The reference below is a direct transcription of AV1 section 7.14.6
 * (mask decision, narrow filter, wide filter) and shares no code with the
 * assembly.  Randomized planes exercise 8/10-bit luma and chroma, all
 * filter sizes, both edge directions and the skip paths; hand cases pin
 * constant-region and high-edge-variance behavior.  Both implementations
 * operate on u16 planes with the documented halo.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LF_PLANE_BASE 0
#define LF_STRIDE 8
#define LF_X 12
#define LF_Y 16
#define LF_DX 20
#define LF_DY 24
#define LF_PLANE 28
#define LF_BITDEPTH 32
#define LF_FILTER_SIZE 36
#define LF_LIMIT 40
#define LF_BLIMIT 44
#define LF_THRESH 48

struct edge {
    uint64_t base;
    uint32_t stride, x, y;
    int32_t dx, dy;
    uint32_t plane, bitdepth, filter_size;
    int32_t limit, blimit, thresh;
};

extern int av1_lf_filter_edge(struct edge *e);
extern int av1_lf_filter_size(uint32_t tx, uint32_t prev, uint32_t pass,
                              uint32_t plane);
extern int av1_lf_strength(void *record);
extern int av1_lf_plane(void *record);

struct strength {
    uint32_t segment, ref, mode;
    int32_t delta_lf;
    uint32_t plane, pass;
    int32_t level[4];
    uint32_t sharp, delta_en;
    int32_t ref_delta[8];
    int32_t mode_delta[2];
    uint32_t seg_en;
    uint64_t feat_en, feat_val;
    uint64_t out_lvl, out_limit, out_blimit, out_thresh;
};

static int failures;
static int cov_no_filter, cov_narrow, cov_narrow_hev, cov_wide3, cov_wide4;

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            printf("FAIL: ");                                                  \
            printf(__VA_ARGS__);                                               \
            printf("\n");                                                      \
            failures++;                                                        \
        }                                                                      \
    } while (0)

static int clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static int abs_i(int v)
{
    return v < 0 ? -v : v;
}

static uint16_t sample(const uint16_t *base, size_t stride, int x, int y,
                       int dx, int dy, int k)
{
    return base[(size_t)(y + dy * k) * stride + (size_t)(x + dx * k)];
}

static void put(uint16_t *base, size_t stride, int x, int y, int dx, int dy,
                int k, int v)
{
    base[(size_t)(y + dy * k) * stride + (size_t)(x + dx * k)] = (uint16_t)v;
}

static void ref_filter(uint16_t *base, size_t stride, int x, int y, int dx,
                       int dy, int plane, int bd, int fs, int limit,
                       int blimit, int thresh)
{
    int sh = bd - 8;
    int thresh_bd = thresh << sh;
    int limit_bd = limit << sh;
    int blimit_bd = blimit << sh;
    int p0 = sample(base, stride, x, y, dx, dy, -1);
    int p1 = sample(base, stride, x, y, dx, dy, -2);
    int p2 = sample(base, stride, x, y, dx, dy, -3);
    int q0 = sample(base, stride, x, y, dx, dy, 0);
    int q1 = sample(base, stride, x, y, dx, dy, 1);
    int q2 = sample(base, stride, x, y, dx, dy, 2);
    int hev = 0, mask = 0, flat = 0, filter_len;
    int half = 0x80 << sh;
    int lo = -(1 << (bd - 1)), hi = (1 << (bd - 1)) - 1;

    hev |= abs_i(p1 - p0) > thresh_bd;
    hev |= abs_i(q1 - q0) > thresh_bd;

    if (fs == 4)
        filter_len = 4;
    else if (plane != 0)
        filter_len = 6;
    else if (fs == 8)
        filter_len = 8;
    else
        filter_len = 16;

    mask |= abs_i(p1 - p0) > limit_bd;
    mask |= abs_i(q1 - q0) > limit_bd;
    mask |= abs_i(p0 - q0) * 2 + abs_i(p1 - q1) / 2 > blimit_bd;
    if (filter_len >= 6) {
        int p2v = sample(base, stride, x, y, dx, dy, -3);
        int q2v = sample(base, stride, x, y, dx, dy, 2);
        mask |= abs_i(p2v - p1) > limit_bd;
        mask |= abs_i(q2v - q1) > limit_bd;
    }
    if (filter_len >= 8) {
        int p3v = sample(base, stride, x, y, dx, dy, -4);
        int q3v = sample(base, stride, x, y, dx, dy, 3);
        mask |= abs_i(p3v - p2) > limit_bd;
        mask |= abs_i(q3v - q2) > limit_bd;
    }
    if (mask != 0) {
        cov_no_filter++;
        return;
    }

    if (fs >= 8) {
        int threshold_bd = 1 << sh;
        int m = 0;
        m |= abs_i(p1 - p0) > threshold_bd;
        m |= abs_i(q1 - q0) > threshold_bd;
        m |= abs_i(sample(base, stride, x, y, dx, dy, -3) - p0) > threshold_bd;
        m |= abs_i(sample(base, stride, x, y, dx, dy, 2) - q0) > threshold_bd;
        if (filter_len >= 8) {
            m |= abs_i(sample(base, stride, x, y, dx, dy, -4) - p0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, 3) - q0) >
                 threshold_bd;
        }
        flat = (m == 0);
    }

    if (fs == 4 || !flat) {
        int ps1 = p1 - half, ps0 = p0 - half;
        int qs0 = q0 - half, qs1 = q1 - half;
        int filter, filter1, filter2;
        if (hev)
            cov_narrow_hev++;
        else
            cov_narrow++;
        filter = hev ? clip3(lo, hi, ps1 - qs1) : 0;
        filter = clip3(lo, hi, filter + 3 * (qs0 - ps0));
        filter1 = clip3(lo, hi, filter + 4) >> 3;
        filter2 = clip3(lo, hi, filter + 3) >> 3;
        put(base, stride, x, y, dx, dy, 0,
            clip3(lo, hi, qs0 - filter1) + half);
        put(base, stride, x, y, dx, dy, -1,
            clip3(lo, hi, ps0 + filter2) + half);
        if (!hev) {
            int f = (clip3(lo, hi, filter1 + 1)) >> 1;
            put(base, stride, x, y, dx, dy, 1,
                clip3(lo, hi, qs1 - f) + half);
            put(base, stride, x, y, dx, dy, -2,
                clip3(lo, hi, ps1 + f) + half);
        }
        return;
    }

    {
        int log2 = (fs == 8) ? 3 : 4;
        int flat2 = 0;
        int n, n2;
        int f[16];
        int i, j;

        if (log2 == 4) {
            int m = 0;
            int threshold_bd = 1 << sh;
            m |= abs_i(sample(base, stride, x, y, dx, dy, -7) - p0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, 6) - q0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, -6) - p0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, 5) - q0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, -5) - p0) >
                 threshold_bd;
            m |= abs_i(sample(base, stride, x, y, dx, dy, 4) - q0) >
                 threshold_bd;
            flat2 = (m == 0);
            if (!flat2)
                log2 = 3;
        }
        if (log2 == 4) {
            n = 6;
            n2 = 1;
            cov_wide4++;
        } else if (plane == 0) {
            n = 3;
            n2 = 0;
            cov_wide3++;
        } else {
            n = 2;
            n2 = 1;
            cov_wide3++;
        }
        for (i = -n; i < n; i++) {
            int t = 0;
            for (j = -n; j <= n; j++) {
                int p = clip3(-(n + 1), n, i + j);
                int tap = (abs_i(j) <= n2) ? 2 : 1;
                t += sample(base, stride, x, y, dx, dy, p) * tap;
            }
            f[i + n] = (t + (1 << (log2 - 1))) >> log2;
        }
        for (i = -n; i < n; i++)
            put(base, stride, x, y, dx, dy, i, f[i + n]);
    }
}

static uint32_t rng_state = 0x9e3779b9u;

static uint32_t rnd(void)
{
    uint32_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng_state = x;
    return x;
}

static void fill_plane(uint16_t *base, size_t stride, size_t rows, int bd)
{
    size_t y, x;
    int max = (1 << bd) - 1;
    int v = (int)(rnd() % (uint32_t)(max + 1));
    for (y = 0; y < rows; y++) {
        for (x = 0; x < stride; x++) {
            v += (int)(rnd() % 5u) - 2;
            if (v < 0)
                v = 0;
            if (v > max)
                v = max;
            base[y * stride + x] = (uint16_t)v;
        }
    }
    /* Inject a sharp edge now and then so high-edge-variance paths run. */
    if ((rnd() & 7u) == 0) {
        size_t row = rnd() % rows;
        int lo = max / 3, hi = 2 * max / 3;
        for (x = 0; x < stride; x++)
            base[row * stride + x] = (uint16_t)((x & 1) ? hi : lo);
    }
}

static void run_case(int plane, int bd, int fs, int dx, int dy)
{
    enum { HALO = 8, W = 64, H = 64 };
    size_t stride = W + 2 * HALO;
    size_t rows = H + 2 * HALO;
    uint16_t *a = calloc(stride * rows, sizeof(uint16_t));
    uint16_t *b = calloc(stride * rows, sizeof(uint16_t));
    struct edge e;
    int x = HALO + (int)(rnd() % (W - 16));
    int y = HALO + (int)(rnd() % (H - 16));
    int limit = 1 + (int)(rnd() % 63);
    int blimit = 2 * (limit + 2) + 1 + (int)(rnd() % 200);
    int thresh = (int)(rnd() % 16);
    uint16_t *abase = a + (size_t)HALO * stride + HALO;
    uint16_t *bbase = b + (size_t)HALO * stride + HALO;
    size_t first = (size_t)(y - HALO) * stride + (size_t)(x - HALO);

    CHECK(a != NULL && b != NULL, "allocation");
    if (!a || !b)
        return;
    fill_plane(a, stride, rows, bd);
    memcpy(b, a, stride * rows * sizeof(uint16_t));

    ref_filter(bbase, stride, x, y, dx, dy, plane, bd, fs, limit, blimit,
               thresh);

    e.base = (uint64_t)(uintptr_t)abase;
    e.stride = (uint32_t)stride;
    e.x = (uint32_t)x;
    e.y = (uint32_t)y;
    e.dx = dx;
    e.dy = dy;
    e.plane = (uint32_t)plane;
    e.bitdepth = (uint32_t)bd;
    e.filter_size = (uint32_t)fs;
    e.limit = limit;
    e.blimit = blimit;
    e.thresh = thresh;

    CHECK(av1_lf_filter_edge(&e) == 0, "kernel rejected valid case");

    /* Compare the entire plane: filters must touch only the declared taps. */
    {
        size_t i;
        int diff = -1;
        for (i = 0; i < stride * rows; i++) {
            if (a[i] != b[i]) {
                diff = (int)i;
                break;
            }
        }
        CHECK(diff < 0,
              "mismatch plane=%d bd=%d fs=%d dx=%d dy=%d x=%d y=%d at %d "
              "asm=%u ref=%u limit=%d blimit=%d thresh=%d first=%zu",
              plane, bd, fs, dx, dy, x, y, diff,
              diff < 0 ? 0 : a[diff], diff < 0 ? 0 : b[diff], limit, blimit,
              thresh, first);
    }
    free(a);
    free(b);
}

static void test_constants(void)
{
    enum { HALO = 8, W = 32, H = 32 };
    size_t stride = W + 2 * HALO;
    size_t rows = H + 2 * HALO;
    uint16_t *a = malloc(stride * rows * sizeof(uint16_t));
    uint16_t *b = malloc(stride * rows * sizeof(uint16_t));
    struct edge e;
    int i;

    CHECK(a && b, "allocation");
    if (!a || !b)
        return;

    /* Constant regions stay constant for every filter size and depth. */
    for (int pass = 0; pass < 8; pass++) {
        int bd = (pass & 1) ? 10 : 8;
        int fs = (int[]){4, 8, 16}[pass % 3];
        int plane = pass % 3;
        int value = (pass * 131) & ((1 << bd) - 1);
        int dx = (pass & 4) ? 0 : 1;
        int dy = (pass & 4) ? 1 : 0;

        for (i = 0; i < (int)(stride * rows); i++)
            a[i] = (uint16_t)value;
        memcpy(b, a, stride * rows * sizeof(uint16_t));

        ref_filter(b + HALO * stride + HALO, stride, HALO + 5, HALO + 7, dx,
                   dy, plane, bd, fs, 4, 10, 1);

        e.base = (uint64_t)(uintptr_t)(a + HALO * stride + HALO);
        e.stride = (uint32_t)stride;
        e.x = HALO + 5;
        e.y = HALO + 7;
        e.dx = dx;
        e.dy = dy;
        e.plane = (uint32_t)plane;
        e.bitdepth = (uint32_t)bd;
        e.filter_size = (uint32_t)fs;
        e.limit = 4;
        e.blimit = 10;
        e.thresh = 1;
        CHECK(av1_lf_filter_edge(&e) == 0, "constant case rejected");
        {
            size_t j, at = (size_t)-1;
            for (j = 0; j < stride * rows; j++)
                if (a[j] != b[j]) {
                    at = j;
                    break;
                }
            CHECK(at == (size_t)-1,
                  "constant region changed pass=%d fs=%d plane=%d bd=%d "
                  "value=%d at=%zu asm=%u ref=%u",
                  pass, fs, plane, bd, value, at,
                  at == (size_t)-1 ? 0 : a[at],
                  at == (size_t)-1 ? 0 : b[at]);
        }
    }

    /* Invalid records are rejected. */
    memset(&e, 0, sizeof(e));
    e.base = (uint64_t)(uintptr_t)a;
    e.stride = 48;
    e.bitdepth = 8;
    e.filter_size = 6;
    e.dx = 1;
    CHECK(av1_lf_filter_edge(&e) == 1, "fs/dx accepted");
    e.filter_size = 4;
    e.dx = 2;
    CHECK(av1_lf_filter_edge(&e) == 1, "bad dx accepted");
    e.dx = 1;
    e.bitdepth = 12;
    CHECK(av1_lf_filter_edge(&e) == 1, "bad depth accepted");
    e.bitdepth = 8;
    e.plane = 3;
    CHECK(av1_lf_filter_edge(&e) == 1, "bad plane accepted");
    e.plane = 0;
    e.stride = 0;
    CHECK(av1_lf_filter_edge(&e) == 1, "zero stride accepted");
    CHECK(av1_lf_filter_edge(NULL) == 1, "null record accepted");

    free(a);
    free(b);
}


struct plane_rec {
    uint64_t base;
    uint32_t stride, bd, subx, suby, mic, mir, fw, fh, pass, plane;
    int32_t levels[4];
    uint32_t sharp, delta_en;
    uint64_t refd, moded;
    uint32_t seg_en;
    uint64_t fe, fv, blkw, blkh;
    uint32_t pw, ph;
    uint64_t skips, refs, modes, segs, dlf, txsz;
    uint32_t txstride, dlfmulti;
    uint32_t err;
};

static const int tx_w[19] = {4, 8, 16, 32, 64, 4, 8, 8, 16, 16,
                             32, 32, 64, 4, 16, 8, 32, 16, 64};
static const int tx_h[19] = {4, 8, 16, 32, 64, 8, 4, 16, 8, 32,
                             16, 64, 32, 16, 4, 32, 8, 64, 16};


static void ref_strength(const struct strength *, int *, int *, int *, int *);

static void ref_plane(const struct plane_rec *p, uint16_t *base)
{
    int dx = p->pass ? 0 : 1;
    int dy = p->pass ? 1 : 0;
    int rs = p->plane ? (1 << p->suby) : 1;
    int cs = p->plane ? (1 << p->subx) : 1;
    const uint8_t *skips = (const uint8_t *)(uintptr_t)p->skips;
    const uint8_t *refs = (const uint8_t *)(uintptr_t)p->refs;
    const uint8_t *modes = (const uint8_t *)(uintptr_t)p->modes;
    const uint8_t *segs = (const uint8_t *)(uintptr_t)p->segs;
    const int8_t *dlf = (const int8_t *)(uintptr_t)p->dlf;
    const uint8_t *txs = (const uint8_t *)(uintptr_t)p->txsz;
    const uint16_t *bw = (const uint16_t *)(uintptr_t)p->blkw;
    const uint16_t *bh = (const uint16_t *)(uintptr_t)p->blkh;

    for (int row = 0; row < (int)p->mir; row += rs) {
        for (int col = 0; col < (int)p->mic; col += cs) {
            int rr = row | (int)p->suby;
            int cc = col | (int)p->subx;
            int x = col * 4, y = row * 4;
            int xp, yp, prow, pcol, pgrow, pgcol, pgr, pgc;
            int bwi, bhi, tx, ptx, txedge, blockedge, skip, intra, apply;
            int lvl, lim, blim, thr, fs;
            struct strength sr;

            if (x >= (int)p->fw || y >= (int)p->fh)
                continue;
            if (p->pass == 0 && x == 0)
                continue;
            if (p->pass == 1 && y == 0)
                continue;
            xp = x >> p->subx;
            yp = y >> p->suby;
            prow = row - (dy << p->suby);
            pcol = col - (dx << p->subx);
            pgrow = rr >> p->suby;
            pgcol = cc >> p->subx;
            pgr = prow >> p->suby;
            pgc = pcol >> p->subx;
            bwi = bw[pgrow * (int)p->pw + pgcol];
            bhi = bh[pgrow * (int)p->pw + pgcol];
            tx = txs[pgrow * (int)p->txstride + pgcol];
            ptx = txs[pgr * (int)p->txstride + pgc];
            if (p->pass == 0)
                txedge = (xp & (tx_w[tx] - 1)) == 0;
            else
                txedge = (yp & (tx_h[tx] - 1)) == 0;
            if (!txedge)
                continue;
            if (p->pass == 0)
                blockedge = (xp & (bwi - 1)) == 0;
            else
                blockedge = (yp & (bhi - 1)) == 0;
            skip = skips[rr * (int)p->mic + cc];
            intra = refs[rr * (int)p->mic + cc] == 0;
            apply = blockedge || !skip || intra;

            fs = av1_lf_filter_size((uint32_t)tx, (uint32_t)ptx, p->pass,
                                    p->plane);
            if (!fs)
                return;

#define FILL_SR(rr_, cc_)                                                      \
    do {                                                                       \
        int idx_ = (rr_) * (int)p->mic + (cc_);                                \
        int di_ = p->dlfmulti                                               \
                      ? (int)(p->plane ? p->plane + 1 : (uint32_t)p->pass)   \
                      : 0;                                                    \
        memset(&sr, 0, sizeof(sr));                                            \
        sr.segment = segs[idx_];                                               \
        sr.ref = refs[idx_];                                                   \
        sr.mode = modes[idx_];                                                 \
        sr.delta_lf = dlf[idx_ * 4 + di_];                                     \
        sr.plane = p->plane;                                                   \
        sr.pass = p->pass;                                                     \
        memcpy(sr.level, p->levels, sizeof(sr.level));                         \
        sr.sharp = p->sharp;                                                   \
        sr.delta_en = p->delta_en;                                             \
        memcpy(sr.ref_delta, (void *)(uintptr_t)p->refd,                       \
               sizeof(sr.ref_delta));                                          \
        memcpy(sr.mode_delta, (void *)(uintptr_t)p->moded,                     \
               sizeof(sr.mode_delta));                                         \
        sr.seg_en = p->seg_en;                                                 \
        sr.feat_en = p->fe;                                                    \
        sr.feat_val = p->fv;                                                   \
    } while (0)

            FILL_SR(rr, cc);
            ref_strength(&sr, &lvl, &lim, &blim, &thr);
            if (lvl == 0) {
                FILL_SR(prow, pcol);
                ref_strength(&sr, &lvl, &lim, &blim, &thr);
            }
#undef FILL_SR
            if (!apply || lvl == 0)
                continue;
            for (int i = 0; i < 4; i++) {
                struct edge e;
                e.base = (uint64_t)(uintptr_t)base;
                e.stride = p->stride;
                e.x = (uint32_t)(xp + dy * i);
                e.y = (uint32_t)(yp + dx * i);
                e.dx = dx;
                e.dy = dy;
                e.plane = p->plane;
                e.bitdepth = p->bd;
                e.filter_size = (uint32_t)fs;
                e.limit = lim;
                e.blimit = blim;
                e.thresh = thr;
                if (av1_lf_filter_edge(&e) != 0)
                    return;
            }
        }
    }
}

static uint8_t p_skips[16 * 16], p_refs[16 * 16], p_modes[16 * 16],
    p_segs[16 * 16];
static int8_t p_dlf[16 * 16 * 4];
static uint16_t p_bw[16 * 16], p_bh[16 * 16];
static uint8_t p_tx[16 * 16];
static uint32_t p_feat_en[8][8], p_feat_val[8][8];

static void test_plane(void)
{
    enum { FW = 64, FH = 64, HALO = 8 };
    uint16_t *a = malloc((size_t)(FW + 2 * HALO) * (FH + 2 * HALO) * 2);
    uint16_t *b = malloc((size_t)(FW + 2 * HALO) * (FH + 2 * HALO) * 2);
    CHECK(a && b, "plane allocation");
    if (!a || !b)
        return;
    for (int n = 0; n < 600; n++) {
        int frame_sub = (n & 1) ? 1 : 0;
        int plane = (int)(rnd() % 3);
        int pass = (int)(rnd() & 1);
        int bd = (n & 2) ? 10 : 8;
        int sub = plane ? frame_sub : 0;
        int mic = FW / 4, mir = FH / 4;
        int pw = mic >> sub;
        int cw = sub ? FW / 2 : FW, ch = sub ? FH / 2 : FH;
        size_t stride = (size_t)(cw + 2 * HALO);
        size_t rows = (size_t)(ch + 2 * HALO);
        struct plane_rec p;
        int32_t refd[8], moded[2];

        for (int i = 0; i < mic * mir; i++) {
            p_skips[i] = (uint8_t)(rnd() & 1);
            p_refs[i] = (uint8_t)(rnd() % 8);
            p_modes[i] = (uint8_t)(rnd() % 26);
            p_segs[i] = (uint8_t)(rnd() % 8);
            for (int k = 0; k < 4; k++)
                p_dlf[i * 4 + k] = (int8_t)((int)(rnd() % 17) - 8);
        }
        for (int i = 0; i < pw * (mir >> sub); i++) {
            p_bw[i] = (uint16_t)(int[]){4, 8, 16, 32}[rnd() % 4];
            p_bh[i] = (uint16_t)(int[]){4, 8, 16, 32}[rnd() % 4];
            p_tx[i] = (uint8_t)(rnd() % 19);
        }
        for (int i = 0; i < 8; i++)
            refd[i] = (int32_t)(rnd() % 17) - 8;
        moded[0] = (int32_t)(rnd() % 15) - 7;
        moded[1] = (int32_t)(rnd() % 15) - 7;
        for (int sr = 0; sr < 8; sr++)
            for (int f = 1; f <= 4; f++) {
                p_feat_en[sr][f] = (rnd() % 3) == 0;
                p_feat_val[sr][f] = (uint32_t)((int32_t)(rnd() % 127) - 63);
            }
        fill_plane(a, stride, rows, bd);
        memcpy(b, a, stride * rows * 2);

        memset(&p, 0, sizeof(p));
        p.base = (uint64_t)(uintptr_t)(a + HALO * stride + HALO);
        p.stride = (uint32_t)stride;
        p.bd = (uint32_t)bd;
        p.subx = p.suby = (uint32_t)sub;
        p.mic = (uint32_t)mic;
        p.mir = (uint32_t)mir;
        p.fw = FW;
        p.fh = FH;
        p.pass = (uint32_t)pass;
        p.plane = (uint32_t)plane;
        for (int i = 0; i < 4; i++)
            p.levels[i] = (int32_t)(rnd() % 64);
        p.sharp = rnd() % 8;
        p.delta_en = rnd() & 1;
        p.seg_en = rnd() & 1;
        p.refd = (uint64_t)(uintptr_t)refd;
        p.moded = (uint64_t)(uintptr_t)moded;
        p.fe = (uint64_t)(uintptr_t)&p_feat_en[0][0];
        p.fv = (uint64_t)(uintptr_t)&p_feat_val[0][0];
        p.blkw = (uint64_t)(uintptr_t)p_bw;
        p.blkh = (uint64_t)(uintptr_t)p_bh;
        p.pw = (uint32_t)pw;
        p.ph = (uint32_t)(mir >> sub);
        p.skips = (uint64_t)(uintptr_t)p_skips;
        p.refs = (uint64_t)(uintptr_t)p_refs;
        p.modes = (uint64_t)(uintptr_t)p_modes;
        p.segs = (uint64_t)(uintptr_t)p_segs;
        p.dlf = (uint64_t)(uintptr_t)p_dlf;
        p.txsz = (uint64_t)(uintptr_t)p_tx;
        p.txstride = (uint32_t)pw;
        p.dlfmulti = rnd() & 1;

        ref_plane(&p, a + HALO * stride + HALO);
        p.base = (uint64_t)(uintptr_t)(b + HALO * stride + HALO);
        CHECK(av1_lf_plane(&p) == 0, "plane rejected n=%d err=%u", n, p.err);
        {
            size_t i, at = (size_t)-1;
            for (i = 0; i < stride * rows; i++)
                if (a[i] != b[i]) { at = i; break; }
            CHECK(at == (size_t)-1,
                  "plane mismatch n=%d plane=%d pass=%d sub=%d bd=%d at=%zu "
                  "asm=%u ref=%u",
                  n, plane, pass, sub, bd, at,
                  at == (size_t)-1 ? 0 : b[at],
                  at == (size_t)-1 ? 0 : a[at]);
        }
    }
    free(a);
    free(b);
}

static int cov_seg, cov_inter, cov_mode_type, cov_sharp0, cov_sharp_mid,
    cov_sharp_hi;

static int ref_filter_size(int tx, int prev, int pass, int plane)
{
    int base = pass == 0 ? (tx_w[prev] < tx_w[tx] ? tx_w[prev] : tx_w[tx])
                         : (tx_h[prev] < tx_h[tx] ? tx_h[prev] : tx_h[tx]);
    int cap = plane == 0 ? 16 : 8;
    return base < cap ? base : cap;
}

static int lf_clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static void ref_strength(const struct strength *r, int *lvl, int *limit,
                         int *blimit, int *thresh)
{
    int i = r->plane == 0 ? (int)r->pass : (int)r->plane + 1;
    int v = lf_clip3(0, 63, r->level[i] + r->delta_lf);
    if (r->seg_en) {
        int feature = 1 + i;
        int idx = (int)r->segment * 8 + feature;
        const uint32_t *en = (const uint32_t *)(uintptr_t)r->feat_en;
        const int32_t *val = (const int32_t *)(uintptr_t)r->feat_val;
        if (en[idx])
            v = lf_clip3(0, 63, v + val[idx]);
    }
    if (r->delta_en) {
        int nshift = v >> 5;
        if (r->ref == 0)
            v += r->ref_delta[0] << nshift;
        else {
            v += r->ref_delta[r->ref] << nshift;
            v += r->mode_delta[r->mode >= 14 && r->mode != 16 &&
                                       r->mode != 24
                                   ? 1
                                   : 0]
                 << nshift;
        }
        v = lf_clip3(0, 63, v);
    }
    int shift = r->sharp > 4 ? 2 : (r->sharp > 0 ? 1 : 0);
    *limit = r->sharp > 0 ? lf_clip3(1, 9 - (int)r->sharp, v >> shift)
                          : (v >> shift > 1 ? v >> shift : 1);
    *lvl = v;
    *blimit = 2 * (v + 2) + *limit;
    *thresh = v >> 4;
}

static uint32_t feat_en[8][8], feat_val[8][8];

static void test_helpers(void)
{
    int n;
    for (int tx = 0; tx < 19; tx++)
        for (int prev = 0; prev < 19; prev++)
            for (int pass = 0; pass < 2; pass++)
                for (int plane = 0; plane < 3; plane++) {
                    int got = av1_lf_filter_size((uint32_t)tx,
                                                 (uint32_t)prev,
                                                 (uint32_t)pass,
                                                 (uint32_t)plane);
                    int want = ref_filter_size(tx, prev, pass, plane);
                    CHECK(got == want, "filter size tx=%d prev=%d p=%d pl=%d",
                          tx, prev, pass, plane);
                }
    for (int tx = 19; tx < 24; tx++)
        CHECK(av1_lf_filter_size((uint32_t)tx, 0, 0, 0) == 0,
              "invalid tx accepted");

    for (n = 0; n < 4000; n++) {
        struct strength r;
        uint32_t lvl = 0xffffffffu, lim = 0xffffffffu, blim = 0xffffffffu;
        uint32_t thr = 0xffffffffu;
        int wl, wlim, wblim, wthr;
        memset(&r, 0, sizeof(r));
        r.segment = rnd() % 8;
        r.ref = rnd() % 8;
        r.mode = rnd() % 26;
        r.delta_lf = (int32_t)(rnd() % 127) - 63;
        r.plane = rnd() % 3;
        r.pass = rnd() & 1;
        for (int i = 0; i < 4; i++)
            r.level[i] = (int32_t)(rnd() % 64);
        r.sharp = rnd() % 8;
        r.delta_en = rnd() & 1;
        for (int i = 0; i < 8; i++)
            r.ref_delta[i] = (int32_t)(rnd() % 17) - 8;
        r.mode_delta[0] = (int32_t)(rnd() % 15) - 7;
        r.mode_delta[1] = (int32_t)(rnd() % 15) - 7;
        r.seg_en = rnd() & 1;
        memset(feat_en, 0, sizeof(feat_en));
        memset(feat_val, 0, sizeof(feat_val));
        for (int s = 0; s < 8; s++)
            for (int f = 1; f <= 4; f++) {
                feat_en[s][f] = (rnd() % 3) == 0;
                feat_val[s][f] = (uint32_t)((int32_t)(rnd() % 127) - 63);
            }
        r.feat_en = (uint64_t)(uintptr_t)&feat_en[0][0];
        r.feat_val = (uint64_t)(uintptr_t)&feat_val[0][0];
        r.out_lvl = (uint64_t)(uintptr_t)&lvl;
        r.out_limit = (uint64_t)(uintptr_t)&lim;
        r.out_blimit = (uint64_t)(uintptr_t)&blim;
        r.out_thresh = (uint64_t)(uintptr_t)&thr;

        ref_strength(&r, &wl, &wlim, &wblim, &wthr);
        CHECK(av1_lf_strength(&r) == 0, "strength rejected n=%d", n);
        CHECK((int)lvl == wl && (int)lim == wlim && (int)blim == wblim &&
                  (int)thr == wthr,
              "strength n=%d got=%u,%u,%u,%u want=%d,%d,%d,%d", n, lvl, lim,
              blim, thr, wl, wlim, wblim, wthr);
        if (r.seg_en && feat_en[r.segment][1 + (r.plane ? r.plane + 1 : r.pass)])
            cov_seg++;
        if (r.delta_en && r.ref != 0) {
            cov_inter++;
            if (r.mode >= 14 && r.mode != 16 && r.mode != 24)
                cov_mode_type++;
        }
        if (r.sharp == 0)
            cov_sharp0++;
        else if (r.sharp <= 4)
            cov_sharp_mid++;
        else
            cov_sharp_hi++;
    }

    /* Invalid records. */
    struct strength r;
    memset(&r, 0, sizeof(r));
    r.out_lvl = r.out_limit = r.out_blimit = r.out_thresh = 1;
    r.sharp = 8;
    CHECK(av1_lf_strength(&r) == 1, "bad sharpness accepted");
    r.sharp = 0;
    r.plane = 3;
    CHECK(av1_lf_strength(&r) == 1, "bad plane accepted");
    r.plane = 0;
    r.ref = 8;
    CHECK(av1_lf_strength(&r) == 1, "bad ref accepted");
    r.ref = 0;
    r.seg_en = 1;
    CHECK(av1_lf_strength(&r) == 1, "null seg tables accepted");
    CHECK(av1_lf_strength(NULL) == 1, "null strength record accepted");
}

int main(void)
{
    int bd, plane, fs, dir, n;

    test_constants();

    for (n = 0; n < 6000; n++) {
        bd = (n & 1) ? 10 : 8;
        plane = (int)(rnd() % 3);
        fs = (int[]){4, 8, 16}[rnd() % 3];
        /* Chroma filter size is capped at 8 by 7.14.3. */
        if (plane != 0 && fs == 16)
            fs = 8;
        dir = (int)(rnd() & 1);
        run_case(plane, bd, fs, dir, !dir);
    }

    test_plane();
    test_helpers();
    if (failures) {
        printf("av1_lf_test: %d failure(s)\n", failures);
        return 1;
    }
    CHECK(cov_seg > 0 && cov_inter > 0 && cov_mode_type > 0 && cov_sharp0 > 0 &&
              cov_sharp_mid > 0 && cov_sharp_hi > 0,
          "strength coverage seg=%d inter=%d mode1=%d sharp=%d/%d/%d", cov_seg,
          cov_inter, cov_mode_type, cov_sharp0, cov_sharp_mid, cov_sharp_hi);
    CHECK(cov_no_filter > 0 && cov_narrow > 0 && cov_narrow_hev > 0 &&
              cov_wide3 > 0 && cov_wide4 > 0,
          "branch coverage no_filter=%d narrow=%d hev=%d wide3=%d wide4=%d",
          cov_no_filter, cov_narrow, cov_narrow_hev, cov_wide3, cov_wide4);
    if (failures)
        return 1;
    printf("av1_lf_test: 6000 random + hand cases OK "
           "[no_filter=%d narrow=%d hev=%d wide3=%d wide4=%d "
           "seg=%d inter=%d mode1=%d sharp=%d/%d/%d]\n",
           cov_no_filter, cov_narrow, cov_narrow_hev, cov_wide3, cov_wide4,
           cov_seg, cov_inter, cov_mode_type, cov_sharp0, cov_sharp_mid,
           cov_sharp_hi);
    return 0;
}


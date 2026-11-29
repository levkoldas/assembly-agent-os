/* yuv_bgrx_test.c - yuv420u16_to_bgrx against a double-precision reference.
 *
 * For every supported matrix code (BT.601 as 5 and 6, BT.709, BT.2020-NCL,
 * unspecified on both sides of the 720-line rule), both ranges, bit depths
 * 8 and 10, colour and monochrome, odd and even sizes and both kernels
 * (SSE2 always, AVX2 when the host has it): each B, G, R byte is within
 * 1 LSB of round(255 * X) of the exact H.273 conversion of the exactly
 * upsampled (left-sited bilinear) chroma, X is 255, the SSE2 and AVX2
 * outputs are byte-identical, and no byte outside the width x height
 * pixels changes.  Each plane ends at its last sample, right before a
 * PROT_NONE page, so a read past the plane faults.  Argument and matrix
 * errors return their codes without writing, including empty and
 * out-of-frame row bands.  Bands: for heights 1..67, 1..16 bands that
 * partition the rows (split at random points) give the whole-frame bytes
 * exactly, on both kernels.
 */
#define _DEFAULT_SOURCE
#include <math.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int yuv420u16_to_bgrx(uint8_t *dst, uint64_t dst_stride, const uint16_t *y, uint64_t y_stride,
                             const uint16_t *u, const uint16_t *v, uint64_t c_stride, uint32_t w,
                             uint32_t h, uint32_t bit_depth, uint32_t matrix, uint32_t range,
                             uint32_t simd, uint32_t y0, uint32_t y1);

enum { E_ARGS = 1, E_MATRIX = 2 };
enum { GUARD = 0xA5 };

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)rng;
}

/* A plane of `bytes` bytes whose last byte precedes an inaccessible page. */
struct guarded { uint8_t *map; size_t len; void *p; };

static void *guarded_alloc(struct guarded *g, size_t bytes)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    size_t body = (bytes + page - 1) / page * page;
    g->len = body + page;
    g->map = mmap(NULL, g->len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (g->map == MAP_FAILED || mprotect(g->map + body, page, PROT_NONE) != 0) return NULL;
    g->p = g->map + body - bytes;
    return g->p;
}

static void guarded_free(struct guarded *g) { munmap(g->map, g->len); }

static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }

/* Upsampled chroma at pixel (x, r): near row r/2 weight 3/4, far row
 * (r/2 - 1 for even r, r/2 + 1 for odd r, clamped) weight 1/4; even
 * columns co-sited with chroma column x/2, odd columns the mean of x/2 and
 * x/2 + 1 (clamped). */
static double chroma_at(const uint16_t *p, int cs, int cw, int ch, int x, int r)
{
    int k = r >> 1, f = (r & 1) ? imin(k + 1, ch - 1) : imax(k - 1, 0);
    int j = x >> 1, j1 = imin(j + 1, cw - 1);
    double v0 = 0.75 * p[k * cs + j] + 0.25 * p[f * cs + j];
    if (!(x & 1)) return v0;
    double v1 = 0.75 * p[k * cs + j1] + 0.25 * p[f * cs + j1];
    return 0.5 * (v0 + v1);
}

static int quant(double x)
{
    double q = floor(255.0 * x + 0.5);
    return q < 0 ? 0 : q > 255 ? 255 : (int)q;
}

struct kmat { double kr, kb; };

static int resolve(uint32_t mc, uint32_t h, struct kmat *k)
{
    if (mc == 2) mc = h >= 720 ? 1 : 6;
    switch (mc) {
    case 1: *k = (struct kmat){0.2126, 0.0722}; return 1;
    case 5:
    case 6: *k = (struct kmat){0.299, 0.114}; return 1;
    case 9: *k = (struct kmat){0.2627, 0.0593}; return 1;
    default: return 0;
    }
}

static long checked, max_seen;

static int run_case(int w, int h, int bd, uint32_t mc, int range, int mono, int simd_max, int fill)
{
    int cw = (w + 1) / 2, ch = (h + 1) / 2;
    int ys = w + 3, cs = cw + 2;            /* strides in samples, padded */
    int ds = w * 4 + 12;                    /* dst stride in bytes, padded */
    int maxv = (1 << bd) - 1;
    struct guarded gy, gu, gv;
    /* each plane ends with the last sample of its last row */
    uint16_t *yp = guarded_alloc(&gy, sizeof *yp * ((size_t)ys * (h - 1) + w));
    uint16_t *up = guarded_alloc(&gu, sizeof *up * ((size_t)cs * (ch - 1) + cw));
    uint16_t *vp = guarded_alloc(&gv, sizeof *vp * ((size_t)cs * (ch - 1) + cw));
    uint8_t *out[2] = {malloc((size_t)ds * h), malloc((size_t)ds * h)};
    if (!yp || !up || !vp || !out[0] || !out[1]) return 1;
    for (int i = 0; i < ys * (h - 1) + w; i++) {
        uint32_t r = rnd();
        /* fill 0: uniform; 1: extremes mixed in; 2: all extremes */
        if (fill == 2 || (fill == 1 && (r & 3) == 0))
            yp[i] = (r >> 8) & 1 ? (uint16_t)maxv : 0;
        else
            yp[i] = (uint16_t)((r >> 8) % (uint32_t)(maxv + 1));
    }
    for (int i = 0; i < cs * (ch - 1) + cw; i++) {
        uint32_t a = rnd(), b = rnd();
        if (fill == 2 || (fill == 1 && (a & 3) == 0)) {
            up[i] = (a >> 8) & 1 ? (uint16_t)maxv : 0;
            vp[i] = (b >> 8) & 1 ? (uint16_t)maxv : 0;
        } else {
            up[i] = (uint16_t)((a >> 8) % (uint32_t)(maxv + 1));
            vp[i] = (uint16_t)((b >> 8) % (uint32_t)(maxv + 1));
        }
    }
    struct kmat k;
    if (!resolve(mc, (uint32_t)h, &k)) return 1;
    double kg = 1.0 - k.kr - k.kb;
    double yo, yr, cr, co = (double)(1 << (bd - 1));
    if (range) {
        yo = 0.0;
        yr = cr = (double)maxv;
    } else {
        yo = (double)(16 << (bd - 8));
        yr = (double)(219 << (bd - 8));
        cr = (double)(224 << (bd - 8));
    }
    for (int s = 0; s <= simd_max; s++) {
        memset(out[s], GUARD, (size_t)ds * h);
        int rc = yuv420u16_to_bgrx(out[s], (uint64_t)ds, yp, (uint64_t)ys * 2, mono ? NULL : up,
                                   mono ? NULL : vp, (uint64_t)cs * 2, (uint32_t)w, (uint32_t)h,
                                   (uint32_t)bd, mc, (uint32_t)range, (uint32_t)s, 0, (uint32_t)h);
        if (rc != 0) {
            fprintf(stderr, "%dx%d bd%d mc%u range%d mono%d simd%d: rc %d\n", w, h, bd, mc, range, mono,
                    s, rc);
            return 1;
        }
        for (int r = 0; r < h; r++) {
            const uint8_t *row = out[s] + (size_t)r * ds;
            for (int x = w * 4; x < ds; x++)
                if (row[x] != GUARD) {
                    fprintf(stderr, "%dx%d simd%d: padding byte %d of row %d written\n", w, h, s, x, r);
                    return 1;
                }
            for (int x = 0; x < w; x++) {
                double yy = (yp[r * ys + x] - yo) / yr;
                double cb = 0.0, cc = 0.0;
                if (!mono) {
                    cb = (chroma_at(up, cs, cw, ch, x, r) - co) / cr;
                    cc = (chroma_at(vp, cs, cw, ch, x, r) - co) / cr;
                }
                int ref[3] = {
                    quant(yy + 2.0 * (1.0 - k.kb) * cb),
                    quant(yy - 2.0 * k.kb * (1.0 - k.kb) / kg * cb - 2.0 * k.kr * (1.0 - k.kr) / kg * cc),
                    quant(yy + 2.0 * (1.0 - k.kr) * cc),
                };
                const uint8_t *px = row + x * 4;
                for (int c = 0; c < 3; c++) {
                    int d = abs((int)px[c] - ref[c]);
                    if (d > max_seen) max_seen = d;
                    if (d > 1) {
                        fprintf(stderr,
                                "%dx%d bd%d mc%u range%d mono%d simd%d: pixel (%d,%d) channel %d = %d, "
                                "reference %d\n",
                                w, h, bd, mc, range, mono, s, x, r, c, px[c], ref[c]);
                        return 1;
                    }
                }
                if (px[3] != 255) {
                    fprintf(stderr, "%dx%d simd%d: X byte %d at (%d,%d)\n", w, h, s, px[3], x, r);
                    return 1;
                }
                checked++;
            }
        }
    }
    if (simd_max == 1 && memcmp(out[0], out[1], (size_t)ds * h) != 0) {
        fprintf(stderr, "%dx%d bd%d mc%u range%d mono%d: SSE2 and AVX2 outputs differ\n", w, h, bd, mc,
                range, mono);
        return 1;
    }
    guarded_free(&gy);
    guarded_free(&gu);
    guarded_free(&gv);
    free(out[0]);
    free(out[1]);
    return 0;
}

static int errors(void)
{
    uint16_t y[64] = {0}, c[32] = {0};
    uint8_t d[256];
    memset(d, GUARD, sizeof d);
#define CALL(dst, ds, yp, ystr, u, v, cstr, w, h, bd, mc, rg, s) \
    yuv420u16_to_bgrx(dst, ds, yp, ystr, u, v, cstr, w, h, bd, mc, rg, s, 0, h)
    if (CALL(d, 16, y, 8, c, c, 4, 4, 4, 8, 1, 0, 0) != 0) return 1;
    memset(d, GUARD, sizeof d);
    struct { int expect; uint8_t *dst; uint64_t ds; const uint16_t *yp; uint64_t ystr; const uint16_t *u, *v;
             uint64_t cstr; uint32_t w, h, bd, mc, rg, s; } t[] = {
        {E_ARGS, NULL, 16, y, 8, c, c, 4, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, NULL, 8, c, c, 4, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, NULL, 4, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 15, y, 8, c, c, 4, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 7, c, c, 4, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 3, 4, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 0, 4, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 0, 8, 1, 0, 0},
        {E_ARGS, d, 40000, y, 20000, c, c, 10000, 8193, 1, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 8193, 8, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 4, 9, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 4, 12, 1, 0, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 4, 8, 1, 2, 0},
        {E_ARGS, d, 16, y, 8, c, c, 4, 4, 4, 8, 1, 0, 2},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 0, 0, 0},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 3, 0, 0},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 4, 0, 0},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 7, 0, 0},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 8, 0, 0},
        {E_MATRIX, d, 16, y, 8, c, c, 4, 4, 4, 8, 10, 0, 0},
        {E_MATRIX, d, 16, y, 8, NULL, NULL, 0, 4, 4, 10, 14, 1, 0},
    };
    /* row bands: empty, inverted and past the frame */
    static const uint32_t bad_bands[][2] = {{0, 0}, {2, 2}, {3, 2}, {0, 5}, {4, 5}};
    for (size_t i = 0; i < sizeof bad_bands / sizeof *bad_bands; i++)
        if (yuv420u16_to_bgrx(d, 16, y, 8, c, c, 4, 4, 4, 8, 1, 0, 0, bad_bands[i][0], bad_bands[i][1]) !=
            E_ARGS) {
            fprintf(stderr, "band [%u, %u) accepted\n", bad_bands[i][0], bad_bands[i][1]);
            return 1;
        }
    for (size_t i = 0; i < sizeof t / sizeof *t; i++) {
        int rc = CALL(t[i].dst, t[i].ds, t[i].yp, t[i].ystr, t[i].u, t[i].v, t[i].cstr, t[i].w, t[i].h,
                      t[i].bd, t[i].mc, t[i].rg, t[i].s);
        if (rc != t[i].expect) {
            fprintf(stderr, "error case %zu: rc %d, expected %d\n", i, rc, t[i].expect);
            return 1;
        }
    }
#undef CALL
    for (size_t i = 0; i < sizeof d; i++)
        if (d[i] != GUARD) {
            fprintf(stderr, "error cases wrote dst byte %zu\n", i);
            return 1;
        }
    return 0;
}

/* Bands that partition [0, h) equal one whole-frame call byte for byte. */
static int bands(int simd_max)
{
    enum { W = 37, HMAX = 67 };
    static uint16_t yp[W * HMAX], up[(W + 1) / 2 * (HMAX + 1) / 2], vp[(W + 1) / 2 * (HMAX + 1) / 2];
    static uint8_t whole[W * 4 * HMAX], banded[W * 4 * HMAX];
    for (size_t i = 0; i < sizeof yp / sizeof *yp; i++)
        yp[i] = (uint16_t)(rnd() & 1023);
    for (size_t i = 0; i < sizeof up / sizeof *up; i++)
        up[i] = (uint16_t)(rnd() & 1023), vp[i] = (uint16_t)(rnd() & 1023);
    for (int h = 1; h <= HMAX; h++)
        for (int nb = 1; nb <= 16; nb++)
            for (int s = 0; s <= simd_max; s++) {
                const uint64_t cs = 2 * ((W + 1) / 2);
                if (yuv420u16_to_bgrx(whole, W * 4, yp, W * 2, up, vp, cs, W, (uint32_t)h, 10, 1, 0,
                                      (uint32_t)s, 0, (uint32_t)h) != 0)
                    return 1;
                memset(banded, GUARD, sizeof banded);
                /* nb - 1 distinct random cut rows in (0, h), fewer when h is small */
                uint32_t cut[17], n = 0;
                cut[n++] = 0;
                for (int k = 1; k < nb && (int)n < h; k++) {
                    uint32_t r = 1 + rnd() % (uint32_t)(h > 1 ? h - 1 : 1);
                    int dup = 0;
                    for (uint32_t q = 0; q < n; q++)
                        dup |= cut[q] == r;
                    if (!dup && (int)r < h)
                        cut[n++] = r;
                }
                for (uint32_t a = 1; a < n; a++)
                    for (uint32_t b = a; b > 0 && cut[b - 1] > cut[b]; b--) {
                        uint32_t t = cut[b];
                        cut[b] = cut[b - 1];
                        cut[b - 1] = t;
                    }
                cut[n] = (uint32_t)h;
                for (uint32_t q = 0; q < n; q++)
                    if (yuv420u16_to_bgrx(banded, W * 4, yp, W * 2, up, vp, cs, W, (uint32_t)h, 10, 1, 0,
                                          (uint32_t)s, cut[q], cut[q + 1]) != 0)
                        return 1;
                if (memcmp(whole, banded, (size_t)W * 4 * h)) {
                    fprintf(stderr, "bands: height %d, %u bands, simd %d differ from whole frame\n", h, n, s);
                    return 1;
                }
            }
    return 0;
}

int main(void)
{
    __builtin_cpu_init();
    int simd_max = __builtin_cpu_supports("avx2") ? 1 : 0;
    static const int sizes[][2] = {
        {1, 1}, {2, 2}, {3, 5}, {4, 4}, {7, 3}, {9, 2}, {10, 9}, {16, 16}, {17, 11}, {18, 4},
        {33, 7}, {35, 6}, {64, 3}, {127, 31}, {150, 20}, {255, 5}, {40, 719}, {38, 720},
    };
    static const uint32_t mcs[] = {1, 2, 5, 6, 9};
    if (errors()) return 1;
    if (bands(simd_max)) return 1;
    for (size_t si = 0; si < sizeof sizes / sizeof *sizes; si++)
        for (size_t mi = 0; mi < sizeof mcs / sizeof *mcs; mi++)
            for (int range = 0; range < 2; range++)
                for (int bd = 8; bd <= 10; bd += 2)
                    for (int mono = 0; mono < 2; mono++)
                        for (int fill = 0; fill < 3; fill++)
                            if (run_case(sizes[si][0], sizes[si][1], bd, mcs[mi], range, mono, simd_max,
                                         fill))
                                return 1;
    printf("yuv_bgrx_test: passed (%ld pixel checks, max |error| %ld LSB, avx2 %s)\n", checked, max_seen,
           simd_max ? "tested" : "not available on host");
    return 0;
}

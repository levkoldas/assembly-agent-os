/* paint_test.c - image.asm paint sources (BLEND_SRC_LINEAR, RADIAL, SWEEP,
 * IMAGE) and gradient_build against independent references.
 *
 * References:
 *  - Cairo 1.18 (pixman) for linear and two-point conical radial gradients
 *    with stops interpolated in sRGB (cairo's only space), every extend mode,
 *    identity and affine pattern matrices: every 8-bit channel within 1 LSB
 *    for opaque stops; alpha within 1 LSB for translucent stops (cairo
 *    premultiplies in sRGB space, the native pipeline in linear light, so
 *    translucent colour bytes are only comparable to the double reference).
 *  - A double-precision evaluation of the same definitions (SVG 2 §14, the
 *    HTML canvas two-point conical rule, IEC 61966-2-1 transfer) for every
 *    kind, both interpolation spaces, coverage rows, opacity and all
 *    destination formats: within 1 LSB.
 *  - A double-precision image-pattern sampler (nearest, bilinear, area
 *    midpoint quadrature; PAD/REPEAT/REFLECT/NONE per texel coordinate) on
 *    every source format: within 1 LSB.
 * pixman wraps REPEAT / REFLECT gradients from the last stop to the first
 * instead of holding the end colours up to t = 0 and 1 as SVG 2 §14.3
 * defines, so the cairo comparisons for those extends use stop sets that
 * start at 0 and end at 1, where both definitions coincide.
 * The gradient LUT has 256 cells, so the stop sets keep each channel's change
 * at most 4 codes per 1/255 of t (the accuracy envelope documented in
 * image.asm); stop offsets sit on cell boundaries.  Pixels within 1e-3 px of
 * a discontinuity of the reference (REPEAT seam, sweep seam, edge of the
 * radial cone, switch between conical roots) are excluded, because 16.16
 * (pixman) or f64 rounding legitimately picks either side there; the test
 * requires them to stay below 2% of each image.
 */
#define _DEFAULT_SOURCE
#include <cairo.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IMG_FMT_BGRA 1
#define IMG_FMT_BGRX 2
#define IMG_FMT_RGBA 67
#define IMG_FMT_A8 100
#define IMG_SIZE 96

enum { K_LINEAR = 4, K_RADIAL = 5, K_SWEEP = 6, K_IMAGE = 7 };
enum { E_PAD, E_REPEAT, E_REFLECT, E_NONE };
enum { F_NEAREST, F_BILINEAR, F_AREA };
enum { SP_SRGB, SP_LINEAR };

struct bs {                     /* graphics.inc BS_* */
    uint32_t kind, color;
    const void *data;
    int32_t x, y;
    const uint8_t *cover;
};
struct gradient {               /* graphics.inc GR_* */
    uint16_t lut[257][4];
    float inv[6];
    uint32_t extend, pad;
    float geom[6];
};
struct pattern {                /* graphics.inc IP_* */
    void *image;
    float inv[6];
    uint32_t filter, extend;
};
struct stop { float offset; uint32_t argb; };

_Static_assert(sizeof(struct bs) == 32, "BS_SIZE");
_Static_assert(offsetof(struct gradient, inv) == 2056 && offsetof(struct gradient, extend) == 2080 &&
               offsetof(struct gradient, geom) == 2088 && sizeof(struct gradient) == 2112, "GR_*");
_Static_assert(offsetof(struct pattern, filter) == 32 && sizeof(struct pattern) == 40, "IP_*");

extern int image_blend_span(void *dst, int count, uint32_t fmt, const struct bs *src);
extern int gradient_build(struct gradient *g, const struct stop *stops, uint32_t count, uint32_t space);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt,
                             uint64_t bytes);

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "paint_test: " __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } } while (0)

static uint64_t rng = 0x243F6A8885A308D3ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static double frnd(double lo, double hi) { return lo + (hi - lo) * (rnd() / 4294967296.0); }
static float q16(double v) { return (float)(floor(v * 16.0 + 0.5) / 16.0); }

static double dec[256], enc_edge[256];
static double srgb_to_linear(double c)
{
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}
static void init_tables(void)
{
    for (int i = 0; i < 256; i++) dec[i] = srgb_to_linear(i / 255.0);
    for (int k = 1; k < 256; k++) enc_edge[k] = srgb_to_linear((k - 0.5) / 255.0);
}
static int enc(double l)
{
    int lo = 0, hi = 255;
    while (lo < hi) {
        int mid = (lo + hi + 1) / 2;
        if (enc_edge[mid] <= l) lo = mid; else hi = mid - 1;
    }
    return lo;
}
static int alpha_byte(double a)
{
    double r = floor(a * 255.0 + 0.5);
    return r < 0 ? 0 : r > 255 ? 255 : (int)r;
}

/* ---------------------------------------------------------- references -- */

/* Straight colour at t: c[0..2] = linear B, G, R; *a = alpha. */
static void stop_color(const struct stop *s, int n, int space, double t, double c[3], double *a)
{
    double eff[16], prev = 0;
    for (int i = 0; i < n; i++) {
        double o = s[i].offset;
        o = o < 0 ? 0 : o > 1 ? 1 : o;
        if (i > 0 && o < prev) o = prev;
        eff[i] = prev = o;
    }
    int k = 0;
    while (k + 1 < n && eff[k + 1] <= t) k++;
    const struct stop *A = &s[k], *B = A;
    double f = 0;
    if (k + 1 < n && t >= eff[k]) { B = &s[k + 1]; f = (t - eff[k]) / (eff[k + 1] - eff[k]); }
    double aa = A->argb >> 24, ab = B->argb >> 24;
    *a = (aa + (ab - aa) * f) / 255.0;
    for (int ch = 0; ch < 3; ch++) {
        double ca = (A->argb >> (8 * ch) & 255) / 255.0, cb = (B->argb >> (8 * ch) & 255) / 255.0;
        if (space == SP_SRGB) c[ch] = srgb_to_linear(ca + (cb - ca) * f);
        else {
            double la = srgb_to_linear(ca), lb = srgb_to_linear(cb);
            c[ch] = la + (lb - la) * f;
        }
    }
}

struct gcase {
    int kind, extend, space, n;
    struct stop stops[8];
    float inv[6], geom[6];
};

/* Gradient parameter of device point (x, y) -> 1 if painted, 2 for
 * degenerate geometry (the last stop everywhere), 0 outside the cone. */
static int raw_t(const struct gcase *g, double x, double y, double *t)
{
    double u = g->inv[0] * x + g->inv[2] * y + g->inv[4];
    double v = g->inv[1] * x + g->inv[3] * y + g->inv[5];
    const float *p = g->geom;
    if (g->kind == K_LINEAR) {
        double dx = p[2] - p[0], dy = p[3] - p[1], l2 = dx * dx + dy * dy;
        if (l2 == 0) { *t = 1; return 2; }
        *t = ((u - p[0]) * dx + (v - p[1]) * dy) / l2;
        return 1;
    }
    if (g->kind == K_SWEEP) {
        if (p[3] == p[2]) { *t = 1; return 2; }
        double turn = atan2(v - p[1], u - p[0]) / (2 * M_PI);
        if (turn < 0) turn += 1;
        *t = (turn - p[2]) / (p[3] - p[2]);
        return 1;
    }
    double cdx = p[3] - p[0], cdy = p[4] - p[1], r0 = p[2], dr = p[5] - p[2];
    if (cdx == 0 && cdy == 0 && dr == 0) { *t = 1; return 2; }
    double px = u - p[0], py = v - p[1];
    double a = cdx * cdx + cdy * cdy - dr * dr;
    double b = px * cdx + py * cdy + r0 * dr;
    double c = px * px + py * py - r0 * r0;
    if (a == 0) {
        if (b == 0) return 0;
        *t = c / (2 * b);
        return r0 + *t * dr >= 0;
    }
    double disc = b * b - a * c;
    if (disc < 0) return 0;
    double s = sqrt(disc), t1 = (b + s) / a, t2 = (b - s) / a;
    double hi = t1 > t2 ? t1 : t2, lo = t1 > t2 ? t2 : t1;
    if (r0 + hi * dr >= 0) { *t = hi; return 1; }
    if (r0 + lo * dr >= 0) { *t = lo; return 1; }
    return 0;
}

static double extend_t(double t, int e)
{
    if (e == E_PAD) return t < 0 ? 0 : t > 1 ? 1 : t;
    if (e == E_REPEAT) return t - floor(t);
    double m = t - 2 * floor(t * 0.5);
    return 1 - fabs(m - 1);
}

/* Pixel centre (x, y) is within 1e-3 px of a discontinuity. */
static int ambiguous(const struct gcase *g, double x, double y)
{
    static const double d[4][2] = { { 1e-3, 0 }, { -1e-3, 0 }, { 0, 1e-3 }, { 0, -1e-3 } };
    double tc, tn;
    int vc = raw_t(g, x, y, &tc);
    for (int i = 0; i < 4; i++) {
        int vn = raw_t(g, x + d[i][0], y + d[i][1], &tn);
        if (vn != vc) return 1;
        if (!vc) continue;
        if (fabs(tn - tc) > 0.05) return 1;
        if (g->extend == E_REPEAT && floor(tn) != floor(tc)) return 1;
    }
    return 0;
}

/* Expected premultiplied linear source (B, G, R, A) of pixel (x, y). */
static int ref_pixel(const struct gcase *g, int x, int y, double out[4])
{
    double t, c[3], a;
    int painted = raw_t(g, x + 0.5, y + 0.5, &t);
    if (!painted) { memset(out, 0, 4 * sizeof *out); return 0; }
    int ext = painted == 2 ? E_PAD : g->extend;
    stop_color(g->stops, g->n, g->space, extend_t(t, ext), c, &a);
    for (int i = 0; i < 3; i++) out[i] = c[i] * a;
    out[3] = a;
    return 1;
}

/* --------------------------------------------------------- composition -- */

static const uint32_t formats[4] = { IMG_FMT_BGRX, IMG_FMT_BGRA, IMG_FMT_RGBA, IMG_FMT_A8 };
static int bpp_of(uint32_t f) { return f == IMG_FMT_A8 ? 1 : 4; }
static void channel_offsets(uint32_t fmt, int off[3])
{
    if (fmt == IMG_FMT_RGBA) { off[0] = 2; off[1] = 1; off[2] = 0; }
    else { off[0] = 0; off[1] = 1; off[2] = 2; }
}

/* Source-over of premultiplied linear s (scaled by k) onto `before`. */
static int check_over(uint32_t fmt, const uint8_t *before, const uint8_t *after, const double s[4],
                      double k, int *worst)
{
    double a = s[3] * k;
    if (fmt == IMG_FMT_A8) {
        int e = abs(after[0] - alpha_byte(a + before[0] / 255.0 * (1 - a)));
        if (e > *worst) *worst = e;
        return e <= 1;
    }
    int off[3], ok = 1;
    channel_offsets(fmt, off);
    for (int c = 0; c < 3; c++) {
        int e = abs(after[off[c]] - enc(s[c] * k + dec[before[off[c]]] * (1 - a)));
        if (e > *worst) *worst = e;
        ok &= e <= 1;
    }
    if (fmt == IMG_FMT_BGRX) return ok && after[3] == before[3];
    int e = abs(after[3] - alpha_byte(a + before[3] / 255.0 * (1 - a)));
    if (e > *worst) *worst = e;
    return ok && e <= 1;
}

/* Paints a W x H destination row by row in random spans. */
static void paint_rows(uint8_t *dst, int w, int h, uint32_t fmt, uint32_t kind, const void *rec,
                       uint32_t opacity, const uint8_t *cover)
{
    int bpp = bpp_of(fmt);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w;) {
            int len = 1 + (int)(rnd() % 150);
            if (len > w - x) len = w - x;
            struct bs s = { kind, opacity << 24, rec, x, y, cover ? cover + (size_t)y * w + x : NULL };
            CHECK(image_blend_span(dst + ((size_t)y * w + x) * bpp, len, fmt, &s) == 1,
                  "span rejected (kind %u)", kind);
            x += len;
        }
}

/* ----------------------------------------------------------- gradients -- */

#define GW 96
#define GH 64

static const float transforms[4][6] = {
    { 1, 0, 0, 1, 0, 0 },
    { 0.75f, 0, 0, 1.25f, 4, -6 },
    { 1, 0.25f, -0.5f, 1, 12, -3 },
    { 0.75f, 0.5f, -0.5f, 0.75f, 20, -8 },
};

/* 2..5 stops on cell boundaries, channels changing <= 4 codes per cell;
 * `full` puts the first stop at 0 and the last at 1. */
static void gen_stops(struct gcase *g, int opaque, int full)
{
    int n = 2 + (int)(rnd() % 4), lo = (int)(rnd() % 40), hi = 255 - (int)(rnd() % 40);
    if (full) { lo = 0; hi = 255; }
    int prev[4] = { (int)(rnd() & 255), (int)(rnd() & 255), (int)(rnd() & 255), 64 + (int)(rnd() % 192) };
    int prevpos = lo;
    g->n = n;
    for (int i = 0; i < n; i++) {
        int pos = lo + (hi - lo) * i / (n - 1);
        int span = 4 * (pos - prevpos);
        uint32_t argb = 0;
        for (int c = 0; c < 4; c++) {
            int v = prev[c];
            if (i > 0 && span > 0) v += (int)(rnd() % (2 * span + 1)) - span;
            v = v < 0 ? 0 : v > 255 ? 255 : v;
            if (c == 3 && opaque) v = 255;
            prev[c] = v;
            argb |= (uint32_t)v << (c == 3 ? 24 : 8 * c);
        }
        g->stops[i].offset = (float)(pos / 255.0);
        g->stops[i].argb = argb;
        prevpos = pos;
    }
}

static void gen_geom(struct gcase *g, int variant)
{
    float *p = g->geom;
    if (g->kind == K_LINEAR) {
        double x0 = frnd(0, GW), y0 = frnd(0, GH), ang = frnd(0, 2 * M_PI), len = frnd(24, 80);
        p[0] = q16(x0); p[1] = q16(y0); p[2] = q16(x0 + len * cos(ang)); p[3] = q16(y0 + len * sin(ang));
        return;
    }
    if (g->kind == K_SWEEP) {
        p[0] = q16(frnd(10, GW - 10)); p[1] = q16(frnd(10, GH - 10));
        p[2] = (float)((rnd() % 32) / 64.0);
        p[3] = p[2] + (float)((8 + rnd() % 88) / 64.0);
        return;
    }
    static const float fixed[6][6] = {
        { 48, 32, 0, 48, 32, 30 },          /* concentric */
        { 40, 28, 0, 48, 32, 30 },          /* focal point inside */
        { 44, 30, 6, 48, 32, 34 },          /* focal circle inside */
        { 10, 10, 4, 60, 40, 14 },          /* start circle outside: cone */
        { 30, 32, 0, 50, 32, 20 },          /* a = 0: focus on the edge */
        { 48, 32, 30, 52, 36, 5 },          /* shrinking */
    };
    if (variant < 6) { memcpy(p, fixed[variant], sizeof fixed[0]); return; }
    /* random start circle at least 8 px inside the end circle (near-tangent
     * circles put most pixels next to a REPEAT seam) */
    double r1 = frnd(16, 48), r0 = frnd(0, r1 / 3), dist = frnd(0, r1 - r0 - 8), ang = frnd(0, 2 * M_PI);
    double cx = frnd(0, GW), cy = frnd(0, GH);
    p[3] = q16(cx); p[4] = q16(cy); p[5] = q16(r1); p[2] = q16(r0);
    p[0] = q16(cx + dist * cos(ang)); p[1] = q16(cy + dist * sin(ang));
}

static void build(struct gradient *gr, const struct gcase *g)
{
    CHECK(gradient_build(gr, g->stops, (uint32_t)g->n, (uint32_t)g->space) == 0, "gradient_build failed");
    memcpy(gr->inv, g->inv, sizeof gr->inv);
    gr->extend = (uint32_t)g->extend;
    memcpy(gr->geom, g->geom, sizeof gr->geom);
}

static void render_cairo(const struct gcase *g, uint32_t *out)
{
    cairo_surface_t *s = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, GW, GH);
    cairo_t *cr = cairo_create(s);
    const float *p = g->geom;
    cairo_pattern_t *pat = g->kind == K_LINEAR ? cairo_pattern_create_linear(p[0], p[1], p[2], p[3])
                                               : cairo_pattern_create_radial(p[0], p[1], p[2], p[3], p[4], p[5]);
    for (int i = 0; i < g->n; i++) {
        uint32_t c = g->stops[i].argb;
        cairo_pattern_add_color_stop_rgba(pat, g->stops[i].offset, (c >> 16 & 255) / 255.0,
                                          (c >> 8 & 255) / 255.0, (c & 255) / 255.0, (c >> 24) / 255.0);
    }
    static const cairo_extend_t ext[3] = { CAIRO_EXTEND_PAD, CAIRO_EXTEND_REPEAT, CAIRO_EXTEND_REFLECT };
    cairo_pattern_set_extend(pat, ext[g->extend]);
    cairo_pattern_set_dither(pat, CAIRO_DITHER_NONE);
    cairo_matrix_t m;
    cairo_matrix_init(&m, g->inv[0], g->inv[1], g->inv[2], g->inv[3], g->inv[4], g->inv[5]);
    cairo_pattern_set_matrix(pat, &m);
    cairo_set_source(cr, pat);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_paint(cr);
    cairo_surface_flush(s);
    const uint8_t *data = cairo_image_surface_get_data(s);
    int stride = cairo_image_surface_get_stride(s);
    for (int y = 0; y < GH; y++) memcpy(out + y * GW, data + (size_t)y * stride, GW * 4);
    cairo_pattern_destroy(pat);
    cairo_destroy(cr);
    cairo_surface_destroy(s);
}

static const char *kname(int k) { return k == K_LINEAR ? "linear" : k == K_RADIAL ? "radial" : "sweep"; }

/* One gradient case into a zeroed BGRA image: double reference always, cairo
 * for linear / radial in sRGB. */
static long total_skipped, total_pixels;

static void run_gradient(const struct gcase *g, int with_cairo, int *worst_ref, int *worst_cairo)
{
    static struct gradient gr;
    static uint32_t img[GW * GH], ref[GW * GH];
    build(&gr, g);
    memset(img, 0, sizeof img);
    paint_rows((uint8_t *)img, GW, GH, IMG_FMT_BGRA, (uint32_t)g->kind, &gr, 255, NULL);
    if (with_cairo) render_cairo(g, ref);
    int skipped = 0, opaque = 1;
    for (int i = 0; i < g->n; i++) opaque &= g->stops[i].argb >> 24 == 255;
    for (int y = 0; y < GH; y++)
        for (int x = 0; x < GW; x++) {
            if (ambiguous(g, x + 0.5, y + 0.5)) { skipped++; continue; }
            const uint8_t *got = (const uint8_t *)&img[y * GW + x];
            double s[4];
            static const uint8_t zero[4];
            int painted = ref_pixel(g, x, y, s);
            CHECK(check_over(IMG_FMT_BGRA, zero, got, s, 1.0, worst_ref),
                  "%s ext %d space %d (%d,%d): got %d,%d,%d,%d want premul %.5f %.5f %.5f a %.5f (%s)",
                  kname(g->kind), g->extend, g->space, x, y, got[0], got[1], got[2], got[3], s[0], s[1], s[2],
                  s[3], painted ? "painted" : "outside");
            if (!with_cairo) continue;
            const uint8_t *cb = (const uint8_t *)&ref[y * GW + x];
            for (int c = opaque ? 0 : 3; c < 4; c++) {
                int e = abs(got[c] - cb[c]);
                if (e > *worst_cairo) *worst_cairo = e;
                CHECK(e <= 1, "%s ext %d (%d,%d) channel %d: got %d cairo %d", kname(g->kind), g->extend,
                      x, y, c, got[c], cb[c]);
            }
        }
    total_skipped += skipped;
    total_pixels += GW * GH;
    CHECK(skipped * 50 <= GW * GH, "%s ext %d geom %g %g %g %g %g %g: %d ambiguous pixels", kname(g->kind),
          g->extend, g->geom[0], g->geom[1], g->geom[2], g->geom[3], g->geom[4], g->geom[5], skipped);
}

static void test_gradients(void)
{
    int worst_ref = 0, worst_cairo = 0, cases = 0, cairo_cases = 0;
    for (int kind = K_LINEAR; kind <= K_SWEEP; kind++)
        for (int variant = 0; variant < 14; variant++)
            for (int ext = 0; ext < 3; ext++)
                for (int space = 0; space < 2; space++)
                    for (int opaque = 0; opaque < 2; opaque++) {
                        struct gcase g = { .kind = kind, .extend = ext, .space = space };
                        int with_cairo = kind != K_SWEEP && space == SP_SRGB;
                        gen_stops(&g, opaque, with_cairo && ext != E_PAD);
                        gen_geom(&g, variant);
                        memcpy(g.inv, transforms[variant % 4], sizeof g.inv);
                        run_gradient(&g, with_cairo, &worst_ref, &worst_cairo);
                        cases++;
                        cairo_cases += with_cairo;
                    }
    printf("gradients: %d cases (%d vs cairo), max |d| %d LSB vs double, %d LSB vs cairo, "
           "%ld of %ld pixels next to a discontinuity\n", cases, cairo_cases, worst_ref, worst_cairo,
           total_skipped, total_pixels);
}

/* Degenerate geometry paints the last stop; LUT entries match the exact
 * colour at i / 255 including offset normalisation. */
static void test_gradient_build(void)
{
    static struct gradient gr;
    for (int round = 0; round < 200; round++) {
        struct gcase g = { .space = round & 1 };
        g.n = 1 + (int)(rnd() % 8);
        for (int i = 0; i < g.n; i++) {
            g.stops[i].offset = (float)frnd(-0.3, 1.3);
            g.stops[i].argb = rnd();
        }
        CHECK(gradient_build(&gr, g.stops, (uint32_t)g.n, (uint32_t)g.space) == 0, "build failed");
        for (int i = 0; i < 256; i++) {
            double c[3], a;
            stop_color(g.stops, g.n, g.space, i / 255.0, c, &a);
            for (int ch = 0; ch < 3; ch++)
                CHECK(abs(gr.lut[i][ch] - (int)floor(c[ch] * a * 65535 + 0.5)) <= 1,
                      "LUT %d channel %d: %u want %.2f", i, ch, gr.lut[i][ch], c[ch] * a * 65535);
            CHECK(abs(gr.lut[i][3] - (int)floor(a * 65535 + 0.5)) <= 1, "LUT %d alpha", i);
        }
        CHECK(!memcmp(gr.lut[256], gr.lut[255], 8), "LUT entry 256 != 255");
    }
    struct stop st[2] = { { 0.5f, 0xFF000000 }, { NAN, 0xFFFFFFFF } };
    memset(&gr, 0x5A, sizeof gr);
    CHECK(gradient_build(&gr, st, 0, 0) == 1, "no stops accepted");
    CHECK(gradient_build(&gr, st, 1, 2) == 1, "bad space accepted");
    CHECK(gradient_build(&gr, st, 2, 0) == 1, "NaN offset accepted");
    CHECK(gr.lut[0][0] == 0x5A5A, "rejected build wrote");

    /* degenerate linear / sweep / radial: last stop everywhere */
    int worst = 0, worst_c = 0;
    for (int kind = K_LINEAR; kind <= K_SWEEP; kind++)
        for (int ext = 0; ext < 3; ext++) {
            struct gcase g = { .kind = kind, .extend = ext, .space = SP_SRGB };
            gen_stops(&g, 1, 0);
            memcpy(g.inv, transforms[0], sizeof g.inv);
            float d[6] = { 30, 20, 30, 20, 30, 20 };
            if (kind == K_RADIAL) { d[2] = 10; d[3] = 30; d[4] = 20; d[5] = 10; }
            if (kind == K_SWEEP) { d[2] = 0.25f; d[3] = 0.25f; }
            memcpy(g.geom, d, sizeof d);
            run_gradient(&g, 0, &worst, &worst_c);
            static uint32_t img[GW * GH];
            memset(img, 0, sizeof img);
            build(&gr, &g);
            paint_rows((uint8_t *)img, GW, GH, IMG_FMT_BGRA, (uint32_t)kind, &gr, 255, NULL);
            for (int i = 1; i < GW * GH; i++) CHECK(img[i] == img[0], "degenerate %s not uniform", kname(kind));
        }
    printf("gradient_build: 200 LUTs within 1 UNORM16 LSB, errors and degenerate geometry checked\n");
}

/* Coverage rows, opacity and every destination format, on random
 * destinations, against the double source-over reference. */
static void test_coverage(void)
{
    static struct gradient gr;
    static uint8_t dst[GW * GH * 4], before[GW * GH * 4], cover[GW * GH];
    int worst = 0;
    for (int round = 0; round < 48; round++) {
        uint32_t fmt = formats[round % 4];
        int bpp = bpp_of(fmt);
        struct gcase g = { .kind = K_LINEAR + round % 3, .extend = (round / 3) % 3, .space = round & 1 };
        gen_stops(&g, round & 4, 0);
        gen_geom(&g, round % 14);
        memcpy(g.inv, transforms[round % 4], sizeof g.inv);
        build(&gr, &g);
        uint32_t op = (round % 5 == 0) ? 255 : rnd() % 256;
        for (int i = 0; i < GW * GH; i++) {
            uint32_t r = rnd() % 8;
            cover[i] = r == 0 ? 0 : r == 1 ? 255 : (uint8_t)rnd();
        }
        if (round % 7 == 0) memset(cover + 3 * GW, 0, 2 * GW);     /* whole empty chunks */
        for (int i = 0; i < GW * GH * bpp; i++) before[i] = dst[i] = (uint8_t)rnd();
        paint_rows(dst, GW, GH, fmt, (uint32_t)g.kind, &gr, op, (round & 8) ? NULL : cover);
        for (int y = 0; y < GH; y++)
            for (int x = 0; x < GW; x++) {
                size_t i = (size_t)y * GW + x;
                if (ambiguous(&g, x + 0.5, y + 0.5)) continue;
                double s[4];
                ref_pixel(&g, x, y, s);
                double k = op / 255.0 * ((round & 8) ? 1.0 : cover[i] / 255.0);
                if (k == 0 || s[3] == 0) {
                    CHECK(!memcmp(dst + i * bpp, before + i * bpp, bpp), "zero source changed pixel");
                    continue;
                }
                CHECK(check_over(fmt, before + i * bpp, dst + i * bpp, s, k, &worst),
                      "coverage round %d fmt %u (%d,%d) op %u cover %u", round, fmt, x, y, op, cover[i]);
            }
    }
    printf("coverage/opacity: 48 images on 4 destination formats, max |d| %d LSB\n", worst);
}

/* -------------------------------------------------------------- images -- */

#define SW 13
#define SH 9
#define DW 64
#define DH 48

struct src_image { uint32_t fmt; uint8_t px[SW * SH * 4]; };

static void texel_ref(const struct src_image *si, int x, int y, double out[4])
{
    if (si->fmt == IMG_FMT_A8) {
        out[0] = out[1] = out[2] = 0;
        out[3] = si->px[y * SW + x] / 255.0;
        return;
    }
    const uint8_t *p = si->px + (y * SW + x) * 4;
    int off[3];
    channel_offsets(si->fmt, off);
    double a = si->fmt == IMG_FMT_BGRX ? 1.0 : p[3] / 255.0;
    for (int c = 0; c < 3; c++) out[c] = dec[p[off[c]]] * a;
    out[3] = a;
}

static int extend_i(long i, int n, int e, int *valid)
{
    *valid = 1;
    if (e == E_REPEAT) return (int)(((i % n) + n) % n);
    if (e == E_REFLECT) {
        long m = ((i % (2L * n)) + 2L * n) % (2L * n);
        return (int)(m < n ? m : 2L * n - 1 - m);
    }
    if (e == E_NONE && (i < 0 || i >= n)) *valid = 0;
    return (int)(i < 0 ? 0 : i >= n ? n - 1 : i);
}

static void fetch_ref(const struct src_image *si, int e, double u, double v, double out[4])
{
    int vx, vy;
    int x = extend_i((long)floor(u), SW, e, &vx), y = extend_i((long)floor(v), SH, e, &vy);
    if (vx && vy) texel_ref(si, x, y, out);
    else memset(out, 0, 4 * sizeof *out);
}

static void image_ref(const struct src_image *si, const struct pattern *p, int x, int y, double out[4])
{
    double a = p->inv[0], b = p->inv[1], c = p->inv[2], d = p->inv[3], e = p->inv[4], f = p->inv[5];
    double px = x + 0.5, py = y + 0.5, cy = c * py, dy = d * py;
    double u = a * px + cy, v = b * px + dy;
    u = u + e;
    v = v + f;
    int ext = (int)p->extend;
    if (p->filter == F_NEAREST) { fetch_ref(si, ext, u, v, out); return; }
    if (p->filter == F_BILINEAR) {
        double su = u - 0.5, sv = v - 0.5, x0 = floor(su), y0 = floor(sv), fx = su - x0, fy = sv - y0;
        double t[4][4];
        fetch_ref(si, ext, x0, y0, t[0]);
        fetch_ref(si, ext, x0 + 1, y0, t[1]);
        fetch_ref(si, ext, x0, y0 + 1, t[2]);
        fetch_ref(si, ext, x0 + 1, y0 + 1, t[3]);
        for (int ch = 0; ch < 4; ch++)
            out[ch] = (1 - fy) * ((1 - fx) * t[0][ch] + fx * t[1][ch]) + fy * ((1 - fx) * t[2][ch] + fx * t[3][ch]);
        return;
    }
    double sx = fabs(a) + fabs(c), sy = fabs(b) + fabs(d);
    int nx = (int)ceil(fmin(sx, 8)), ny = (int)ceil(fmin(sy, 8));
    nx = nx < 1 ? 1 : nx;
    ny = ny < 1 ? 1 : ny;
    double acc[4] = { 0 };
    for (int j = 0; j < ny; j++)
        for (int k = 0; k < nx; k++) {
            double ox = ((2 * k + 1) / (double)nx - 1.0) * (sx * 0.5);
            double oy = ((2 * j + 1) / (double)ny - 1.0) * (sy * 0.5);
            double t[4];
            fetch_ref(si, ext, u + ox, v + oy, t);
            for (int ch = 0; ch < 4; ch++) acc[ch] += t[ch];
        }
    for (int ch = 0; ch < 4; ch++) out[ch] = acc[ch] / (nx * ny);
}

static void test_images(void)
{
    static struct src_image si;
    static uint8_t dst[DW * DH * 4];
    uint8_t img[IMG_SIZE] __attribute__((aligned(16)));
    static const char *fname[3] = { "nearest", "bilinear", "area" };
    int worst[3] = { 0 }, checked = 0;
    for (int round = 0; round < 384; round++) {
        si.fmt = formats[round % 4];
        uint32_t filter = (uint32_t)(round / 4) % 3, ext = (uint32_t)(round / 12) % 4;
        for (size_t i = 0; i < sizeof si.px; i++) si.px[i] = (uint8_t)rnd();
        size_t pitch = si.fmt == IMG_FMT_A8 ? SW : SW * 4;
        CHECK(image_init_packed(img, si.px, SW, SH, si.fmt, pitch * SH) == 1, "image init");
        double ang = frnd(0, 2 * M_PI);
        double scale = filter == F_AREA ? frnd(0.4, 3.5) : frnd(0.15, 1.5);   /* texels per pixel */
        double sk = frnd(0.8, 1.25);
        struct pattern p = { img, { (float)(scale * cos(ang)), (float)(scale * sk * sin(ang)),
                                    (float)(-scale * sin(ang)), (float)(scale * sk * cos(ang)),
                                    (float)frnd(-12, 12), (float)frnd(-8, 8) }, filter, ext };
        if (round % 24 == 0) {                          /* axis aligned, texel-centred */
            p.inv[0] = 0.5f; p.inv[1] = 0; p.inv[2] = 0; p.inv[3] = 0.25f; p.inv[4] = -3; p.inv[5] = 1;
        } else if (filter == F_AREA && (round / 48) % 2) {
            /* axis aligned minification (image.asm img_axis_*: per-span sample rows), footprints past
             * the 8-sample cap, mirrored axes and -0 off-diagonal terms */
            p.inv[0] = (float)(frnd(0.6, 11) * (rnd() & 1 ? -1 : 1));
            p.inv[3] = (float)(frnd(0.6, 11) * (rnd() & 1 ? -1 : 1));
            p.inv[1] = rnd() & 1 ? -0.0f : 0.0f;
            p.inv[2] = rnd() & 1 ? -0.0f : 0.0f;
            p.inv[4] = (float)frnd(-40, 40);
            p.inv[5] = (float)frnd(-30, 30);
        }
        memset(dst, 0, sizeof dst);
        paint_rows(dst, DW, DH, IMG_FMT_BGRA, K_IMAGE, &p, 255, NULL);
        for (int y = 0; y < DH; y++)
            for (int x = 0; x < DW; x++) {
                double s[4];
                static const uint8_t zero[4];
                image_ref(&si, &p, x, y, s);
                const uint8_t *got = dst + ((size_t)y * DW + x) * 4;
                CHECK(check_over(IMG_FMT_BGRA, zero, got, s, 1.0, &worst[filter]),
                      "image %s fmt %u ext %u (%d,%d): got %d,%d,%d,%d want %.5f %.5f %.5f a %.5f",
                      fname[filter], si.fmt, ext, x, y, got[0], got[1], got[2], got[3], s[0], s[1], s[2], s[3]);
                checked++;
            }
    }
    printf("image patterns: %d pixels, max |d| nearest %d, bilinear %d, area %d LSB\n", checked, worst[0],
           worst[1], worst[2]);
}

/* Rejected records write nothing and return 0. */
static void test_errors(void)
{
    static struct gradient gr;
    uint8_t img[IMG_SIZE] __attribute__((aligned(16)));
    uint32_t px[8], spx[4] = { 0 };
    struct gcase g = { .kind = K_LINEAR };
    gen_stops(&g, 1, 0);
    g.geom[2] = 10;
    build(&gr, &g);
    for (int i = 0; i < 8; i++) px[i] = 0x11223344;
    gr.extend = E_NONE;
    struct bs s = { K_LINEAR, 0xFF000000, &gr, 0, 0, NULL };
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "gradient extend NONE accepted");
    gr.extend = E_PAD;
    s.data = NULL;
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "null gradient accepted");
    s.data = &gr;
    CHECK(image_blend_span(px, 8, 7, &s) == 0, "bad destination format accepted");
    s.kind = 8;
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "bad kind accepted");
    CHECK(image_init_packed(img, spx, 2, 2, IMG_FMT_BGRA, sizeof spx) == 1, "image init");
    struct pattern p = { img, { 1, 0, 0, 1, 0, 0 }, 3, E_PAD };
    s = (struct bs){ K_IMAGE, 0xFF000000, &p, 0, 0, NULL };
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "bad filter accepted");
    p.filter = F_NEAREST;
    p.extend = 4;
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "bad extend accepted");
    p.extend = E_PAD;
    p.image = NULL;
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 0, "null image accepted");
    for (int i = 0; i < 8; i++) CHECK(px[i] == 0x11223344, "rejected span wrote");
    p.image = img;
    s.color = 0;                                         /* zero opacity: identity */
    CHECK(image_blend_span(px, 8, IMG_FMT_BGRA, &s) == 1, "zero opacity rejected");
    for (int i = 0; i < 8; i++) CHECK(px[i] == 0x11223344, "zero opacity wrote");
    printf("error contract: rejected records leave the destination untouched\n");
}

int main(void)
{
    init_tables();
    test_errors();
    test_gradient_build();
    test_gradients();
    test_coverage();
    test_images();
    return 0;
}

/* strip_test.c - lib/graphics/path.o sparse-strip rasterizer on the host.
 *
 * 1. Coverage: 500 random polygons (self-intersecting, nested multi-contour,
 *    collinear / back-tracking, degenerate, sub-pixel, axis-aligned
 *    staircases with horizontal edges inside tiles, and large shapes that
 *    leave the clip on every side) under both fill rules, built with
 *    strip_build over unaligned clips and stored with strip_fill_a8.  The
 *    reference clips every contour to each pixel square (Sutherland-Hodgman)
 *    and sums the shoelace areas in double precision: the exact integral of
 *    the winding number over the pixel.  The fill rule maps it to coverage
 *    (nonzero min(|a|, 1); even-odd |a| mod 2 folded at 1), the coverage
 *    model of the rasterizer (graphics.inc / path.asm header); for simple
 *    contours it is the exact covered area.  Gate: |alpha - 255 coverage|
 *    <= 1 + 0.5 LSB (1/255 plus the u8 rounding).  Pixels outside the clip
 *    keep their sentinel and all ink lies inside the reported bounds.
 * 2. strip_composite of a solid white paint onto A8 equals the stored mask
 *    within 1 LSB, and compositing 16x16 tiles one at a time (the render
 *    tile path: row index + binary search) is byte-identical to one call.
 * 3. path_flatten: random quadratics and cubics under a random affine
 *    transform stay within 24/256 px (path_flatten's tolerance)
 *    + 24.8 rounding of the exact curve,
 *    end points are exact, subpaths close; budget and malformed errors.
 * 4. Budget and invalid-argument returns of strip_build. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void strip_work_init(void *work, void *buf, uint64_t bytes);
extern int strip_build(void *work, const float *lines, uint64_t count, uint32_t rule, const int32_t *clip);
extern int strip_fill_a8(void *work, void *img);
extern int strip_composite(void *work, void *img, const void *paint, const int32_t *clip);
typedef struct { uint64_t status, lines; } FlatResult;   /* rax, rdx */
extern FlatResult path_flatten(const void *rec, const float *xform, float *out, uint64_t cap);
extern int image_init_packed(void *img, void *pixels, uint32_t w, uint32_t h, uint32_t fmt, uint64_t bytes);

/* graphics.inc */
enum { IMG_SIZE = 96, IMG_FMT_A8 = 100, SW_SIZE = 128, SW_TILE_COUNT = 76, SW_STRIP_COUNT = 80,
       SW_BX0 = 112, BS_SIZE = 32, PSEG_MOVE = 0, PSEG_LINE = 1, PSEG_QUAD = 2, PSEG_CUBIC = 3,
       PSEG_CLOSE = 4, STRIP_E_BUDGET = 1, STRIP_E_INVALID = 2, PATH_E_BUDGET = 1,
       PATH_E_MALFORMED = 2 };

typedef struct { uint32_t verb, pad; float p[6]; } PSeg;
typedef struct { const PSeg *segs; uint32_t count, pad; } PathRec;
_Static_assert(sizeof(PSeg) == 32, "PSEG_SIZE");
_Static_assert(sizeof(PathRec) == 16, "PATHREC_SIZE");

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "strip_test: " __VA_ARGS__); \
    fputc('\n', stderr); if (++failures > 20) exit(1); } } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 32);
}
static double urand(double lo, double hi) { return lo + (hi - lo) * (rnd() / 4294967296.0); }

enum { W = 100, H = 72, MAXC = 6, MAXV = 40 };
typedef struct { int n; double x[MAXV], y[MAXV]; } Contour;
typedef struct { int nc; Contour c[MAXC]; } Poly;

/* Sutherland-Hodgman against x >= e (axis 0, sign +1), x <= e (axis 0,
 * sign -1) and likewise for y. */
static int clip_half(const double *ix, const double *iy, int n, double *ox, double *oy,
                     int axis, double e, int sign) {
    int m = 0;
    for (int i = 0; i < n; i++) {
        int j = (i + 1) % n;
        double ai = (axis ? iy[i] : ix[i]) - e, aj = (axis ? iy[j] : ix[j]) - e;
        int in_i = sign * ai >= 0, in_j = sign * aj >= 0;
        if (in_i) { ox[m] = ix[i]; oy[m] = iy[i]; m++; }
        if (in_i != in_j) {
            double t = ai / (ai - aj);
            ox[m] = ix[i] + t * (ix[j] - ix[i]);
            oy[m] = iy[i] + t * (iy[j] - iy[i]);
            if (axis) oy[m] = e; else ox[m] = e;
            m++;
        }
    }
    return m;
}

static double pixel_integral(const Poly *p, int px, int py) {
    double sum = 0;
    for (int c = 0; c < p->nc; c++) {
        double ax[4 * MAXV], ay[4 * MAXV], bx[4 * MAXV], by[4 * MAXV];
        int n = p->c[c].n;
        memcpy(ax, p->c[c].x, n * sizeof(double));
        memcpy(ay, p->c[c].y, n * sizeof(double));
        n = clip_half(ax, ay, n, bx, by, 0, px, 1);
        n = clip_half(bx, by, n, ax, ay, 0, px + 1, -1);
        n = clip_half(ax, ay, n, bx, by, 1, py, 1);
        n = clip_half(bx, by, n, ax, ay, 1, py + 1, -1);
        double a = 0;
        for (int i = 0; i < n; i++) {
            int j = (i + 1) % n;
            a += ax[i] * ay[j] - ax[j] * ay[i];
        }
        sum += 0.5 * a;
    }
    return sum;
}

static double rule_cov(double a, int rule) {
    a = fabs(a);
    if (!rule) return a < 1 ? a : 1;
    a = fmod(a, 2.0);
    return a > 1 ? 2 - a : a;
}

static void add_vertex(Contour *c, double x, double y) {
    if (c->n < MAXV) { c->x[c->n] = x; c->y[c->n] = y; c->n++; }
}

/* Coordinates are rounded to f32 so the reference sees the rasterizer's
 * input exactly. */
static double f(double v) { return (double)(float)v; }

static void gen_poly(Poly *p, int k) {
    memset(p, 0, sizeof *p);
    int kind = k % 7;
    if (kind == 0) {                /* self-intersecting random polygon */
        p->nc = 1;
        int n = 3 + rnd() % 14;
        for (int i = 0; i < n; i++) add_vertex(&p->c[0], f(urand(-10, W + 10)), f(urand(-10, H + 10)));
    } else if (kind == 1) {         /* nested contours, mixed orientation */
        p->nc = 2 + rnd() % 4;
        double cx = urand(10, W - 10), cy = urand(10, H - 10);
        for (int c = 0; c < p->nc; c++) {
            int n = 3 + rnd() % 12;
            double r = 30.0 / (c + 1) + urand(-2, 2), ph = urand(0, 6.283);
            int dir = rnd() & 1 ? 1 : -1;
            for (int i = 0; i < n; i++) {
                double t = ph + dir * 6.283185307 * i / n;
                add_vertex(&p->c[c], f(cx + r * cos(t) * urand(0.8, 1.0)), f(cy + r * sin(t) * urand(0.8, 1.0)));
            }
        }
    } else if (kind == 2) {         /* collinear runs and back-tracking edges */
        p->nc = 1 + rnd() % 2;
        for (int c = 0; c < p->nc; c++) {
            double x0 = urand(0, W), y0 = urand(0, H), x1 = urand(0, W), y1 = urand(0, H);
            int n = 4 + rnd() % 8;
            for (int i = 0; i < n; i++) {
                double t = urand(0, 1);
                add_vertex(&p->c[c], f(x0 + t * (x1 - x0)), f(y0 + t * (y1 - y0)));
            }
            add_vertex(&p->c[c], f(urand(0, W)), f(urand(0, H)));
            add_vertex(&p->c[c], f(x1), f(y1));
            /* axis-aligned edges on tile boundaries */
            double gx = 4.0 * (rnd() % (W / 4)), gy = 4.0 * (rnd() % (H / 4));
            add_vertex(&p->c[c], gx, gy);
            add_vertex(&p->c[c], gx, gy + 4.0 * (1 + rnd() % 4));
            add_vertex(&p->c[c], gx + 4.0 * (1 + rnd() % 4), gy + 4.0 * (1 + rnd() % 4));
        }
    } else if (kind == 3) {         /* degenerate: repeated points, zero area */
        p->nc = 2;
        double x = urand(0, W), y = urand(0, H);
        for (int i = 0; i < 6; i++) add_vertex(&p->c[0], f(x), f(y + (i & 1) * urand(0, 9)));
        int n = 3 + rnd() % 6;
        for (int i = 0; i < n; i++) {
            double px = f(urand(0, W)), py = f(urand(0, H));
            add_vertex(&p->c[1], px, py);
            add_vertex(&p->c[1], px, py);
        }
    } else if (kind == 4) {         /* sub-pixel shapes */
        p->nc = 1 + rnd() % 4;
        for (int c = 0; c < p->nc; c++) {
            double x = urand(0, W - 2), y = urand(0, H - 2);
            int n = 3 + rnd() % 5;
            for (int i = 0; i < n; i++) add_vertex(&p->c[c], f(x + urand(0, 0.9)), f(y + urand(0, 0.9)));
        }
    } else if (kind == 6) {         /* axis-aligned staircases: horizontal edges inside tiles */
        p->nc = 1 + rnd() % 3;
        for (int c = 0; c < p->nc; c++) {
            double x = urand(-6, W - 20), y = urand(-6, H - 20);
            int steps = 1 + rnd() % 8;
            for (int i = 0; i < steps; i++) {
                add_vertex(&p->c[c], f(x), f(y));
                x += urand(0.2, 9);
                add_vertex(&p->c[c], f(x), f(y));
                y += urand(0.2, 9);
            }
            add_vertex(&p->c[c], f(x), f(y));
            add_vertex(&p->c[c], f(urand(-6, x)), f(y));
            if (rnd() & 1) {        /* reverse: mixed orientation across contours */
                Contour *q = &p->c[c];
                for (int i = 0; i < q->n / 2; i++) {
                    double tx = q->x[i], ty = q->y[i];
                    q->x[i] = q->x[q->n - 1 - i]; q->y[i] = q->y[q->n - 1 - i];
                    q->x[q->n - 1 - i] = tx; q->y[q->n - 1 - i] = ty;
                }
            }
        }
    } else {                        /* large shapes leaving the clip on every side */
        p->nc = 1 + rnd() % 2;
        for (int c = 0; c < p->nc; c++) {
            int n = 3 + rnd() % 8;
            for (int i = 0; i < n; i++) add_vertex(&p->c[c], f(urand(-80, W + 80)), f(urand(-80, H + 80)));
        }
    }
}

static int lines_of(const Poly *p, float *out) {
    int k = 0;
    for (int c = 0; c < p->nc; c++)
        for (int i = 0; i < p->c[c].n; i++) {
            int j = (i + 1) % p->c[c].n;
            out[k * 4 + 0] = (float)p->c[c].x[i];
            out[k * 4 + 1] = (float)p->c[c].y[i];
            out[k * 4 + 2] = (float)p->c[c].x[j];
            out[k * 4 + 3] = (float)p->c[c].y[j];
            k++;
        }
    return k;
}

static uint8_t work[SW_SIZE] __attribute__((aligned(16)));
static uint8_t buf[1 << 22] __attribute__((aligned(16)));

static void coverage_tests(void) {
    static const int32_t clips[][4] = {
        {0, 0, W, H}, {3, 5, 97, 70}, {-7, -3, 61, 45}, {13, 9, 14, 66}, {1, 2, 99, 3}, {21, 17, 83, 59},
    };
    uint8_t img[IMG_SIZE], cimg[IMG_SIZE];
    static uint8_t px[W * H], cpx[W * H], tpx[W * H];
    double worst = 0, sum = 0;
    long counted = 0, strips = 0, tiles = 0;
    CHECK(image_init_packed(img, px, W, H, IMG_FMT_A8, sizeof px) == 1, "image_init_packed");
    CHECK(image_init_packed(cimg, cpx, W, H, IMG_FMT_A8, sizeof cpx) == 1, "image_init_packed");
    for (int k = 0; k < 500; k++) {
        Poly p;
        gen_poly(&p, k);
        float lines[MAXC * MAXV * 4];
        int n = lines_of(&p, lines);
        const int32_t *clip = clips[k % 6];
        for (int rule = 0; rule < 2; rule++) {
            strip_work_init(work, buf, sizeof buf);
            int st = strip_build(work, lines, n, rule, clip);
            CHECK(st == 0, "poly %d rule %d: strip_build %d", k, rule, st);
            if (st) continue;
            memset(px, 0xA5, sizeof px);
            CHECK(strip_fill_a8(work, img) == 0, "poly %d: strip_fill_a8", k);
            int32_t b[4];
            memcpy(b, work + SW_BX0, sizeof b);
            strips += *(uint32_t *)(work + SW_STRIP_COUNT);
            tiles += *(uint32_t *)(work + SW_TILE_COUNT);
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++) {
                    int in = x >= clip[0] && x < clip[2] && y >= clip[1] && y < clip[3];
                    uint8_t v = px[y * W + x];
                    if (!in) {
                        CHECK(v == 0xA5, "poly %d rule %d: pixel %d,%d outside the clip written", k, rule, x, y);
                        continue;
                    }
                    double ref = 255.0 * rule_cov(pixel_integral(&p, x, y), rule);
                    double e = fabs(v - ref);
                    if (e > worst) worst = e;
                    sum += e;
                    counted++;
                    CHECK(e <= 1.5, "poly %d rule %d pixel %d,%d: alpha %u, exact %.4f", k, rule, x, y, v, ref);
                    CHECK(!v || (x >= b[0] && x < b[2] && y >= b[1] && y < b[3]),
                          "poly %d rule %d: ink at %d,%d outside bounds %d,%d..%d,%d", k, rule, x, y,
                          b[0], b[1], b[2], b[3]);
                }
            /* composite: one call, then per 16x16 tile */
            static const uint8_t paint[BS_SIZE] = {0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF};
            memset(cpx, 0, sizeof cpx);
            CHECK(strip_composite(work, cimg, paint, NULL) == 0, "poly %d: strip_composite", k);
            memcpy(tpx, cpx, sizeof tpx);
            memset(cpx, 0, sizeof cpx);
            for (int ty = 0; ty < H; ty += 16)
                for (int tx = 0; tx < W; tx += 16) {
                    int32_t tc[4] = {tx, ty, tx + 16, ty + 16};
                    CHECK(strip_composite(work, cimg, paint, tc) == 0, "poly %d: tile composite", k);
                }
            CHECK(!memcmp(tpx, cpx, sizeof cpx), "poly %d rule %d: tiled composite differs", k, rule);
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++) {
                    int in = x >= clip[0] && x < clip[2] && y >= clip[1] && y < clip[3];
                    int want = in ? px[y * W + x] : 0;
                    CHECK(abs((int)cpx[y * W + x] - want) <= 1, "poly %d rule %d: composite %d,%d = %u, mask %d",
                          k, rule, x, y, cpx[y * W + x], want);
                }
        }
    }
    printf("strip_test: coverage max |err| %.4f LSB, mean %.5f LSB over %ld pixels (%ld tiles, %ld strips)\n",
           worst, sum / counted, counted, tiles, strips);
}

static void build_errors(void) {
    float sq[] = {0, 0, 16, 0, 16, 0, 16, 16, 16, 16, 0, 16, 0, 16, 0, 0};
    int32_t clip[4] = {0, 0, 32, 32};
    strip_work_init(work, buf, 64);
    CHECK(strip_build(work, sq, 4, 0, clip) == STRIP_E_BUDGET, "small buffer must report the budget");
    strip_work_init(work, buf, sizeof buf);
    CHECK(strip_build(work, sq, 4, 2, clip) == STRIP_E_INVALID, "rule 2 must be invalid");
    int32_t big[4] = {0, 0, 300000, 10};
    CHECK(strip_build(work, sq, 4, 0, big) == STRIP_E_INVALID, "oversized clip must be invalid");
    int32_t empty[4] = {5, 5, 5, 9};
    CHECK(strip_build(work, sq, 4, 0, empty) == 0, "empty clip is an empty result");
    CHECK(*(uint32_t *)(work + SW_STRIP_COUNT) == 0, "empty clip has strips");
    /* the minimal buffer for the square succeeds, one byte less fails */
    uint64_t lo = 64, hi = sizeof buf;
    while (lo < hi) {
        uint64_t mid = (lo + hi) / 2;
        strip_work_init(work, buf, mid);
        if (strip_build(work, sq, 4, 0, clip) == 0) hi = mid; else lo = mid + 1;
    }
    strip_work_init(work, buf, lo);
    CHECK(strip_build(work, sq, 4, 0, clip) == 0, "minimal buffer");
    printf("strip_test: 16x16 square needs %lu work bytes\n", (unsigned long)lo);
}

/* distance from point to segment */
static double seg_dist(double px, double py, const float *l) {
    double ax = l[0], ay = l[1], bx = l[2], by = l[3];
    double dx = bx - ax, dy = by - ay, len = dx * dx + dy * dy;
    double t = len > 0 ? ((px - ax) * dx + (py - ay) * dy) / len : 0;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    double qx = ax + t * dx - px, qy = ay + t * dy - py;
    return sqrt(qx * qx + qy * qy);
}

static void flatten_tests(void) {
    static float out[4 * 4096];
    double worst = 0;
    for (int k = 0; k < 400; k++) {
        int cubic = k & 1;
        float m[6] = {(float)urand(0.3, 2), (float)urand(-0.5, 0.5), (float)urand(-0.5, 0.5),
                      (float)urand(0.3, 2), (float)urand(-50, 50), (float)urand(-50, 50)};
        PSeg s[3];
        memset(s, 0, sizeof s);
        s[0].verb = PSEG_MOVE;
        s[0].p[0] = (float)urand(0, 300);
        s[0].p[1] = (float)urand(0, 300);
        s[1].verb = cubic ? PSEG_CUBIC : PSEG_QUAD;
        for (int i = 0; i < (cubic ? 6 : 4); i++) s[1].p[i] = (float)urand(-100, 400);
        s[2].verb = PSEG_CLOSE;
        PathRec rec = {s, 3, 0};
        FlatResult r = path_flatten(&rec, m, out, 4096);
        int st = (int)r.status, n = (int)r.lines;
        CHECK(st == 0 && n >= 2, "curve %d: path_flatten %d (%d lines)", k, st, n);
        if (st) continue;
        /* transformed control points (f32 like the library) */
        double P[4][2];
        int np = cubic ? 4 : 3;
        float src[4][2] = {{s[0].p[0], s[0].p[1]}, {s[1].p[0], s[1].p[1]}, {s[1].p[2], s[1].p[3]},
                           {s[1].p[4], s[1].p[5]}};
        for (int i = 0; i < np; i++) {
            P[i][0] = (float)((float)(m[0] * src[i][0]) + (float)(m[2] * src[i][1])) + m[4];
            P[i][1] = (float)((float)(m[1] * src[i][0]) + (float)(m[3] * src[i][1])) + m[5];
        }
        CHECK(out[0] == (float)P[0][0] && out[1] == (float)P[0][1], "curve %d: start not exact", k);
        CHECK(out[(n - 1) * 4 + 2] == (float)P[0][0] && out[(n - 1) * 4 + 3] == (float)P[0][1],
              "curve %d: subpath not closed", k);
        for (int i = 0; i + 1 < n; i++)
            CHECK(out[i * 4 + 2] == out[i * 4 + 4] && out[i * 4 + 3] == out[i * 4 + 5], "curve %d: gap at %d", k, i);
        int last = n - 2;           /* the curve's final line precedes the closing line */
        CHECK(out[last * 4 + 2] == (float)P[np - 1][0] && out[last * 4 + 3] == (float)P[np - 1][1],
              "curve %d: end not exact", k);
        for (int j = 0; j <= 2000; j++) {
            double t = j / 2000.0, u = 1 - t, x, y;
            if (cubic) {
                x = u * u * u * P[0][0] + 3 * u * u * t * P[1][0] + 3 * u * t * t * P[2][0] + t * t * t * P[3][0];
                y = u * u * u * P[0][1] + 3 * u * u * t * P[1][1] + 3 * u * t * t * P[2][1] + t * t * t * P[3][1];
            } else {
                x = u * u * P[0][0] + 2 * u * t * P[1][0] + t * t * P[2][0];
                y = u * u * P[0][1] + 2 * u * t * P[1][1] + t * t * P[2][1];
            }
            double d = 1e30;
            for (int i = 0; i < n - 1; i++) {
                double e = seg_dist(x, y, out + i * 4);
                if (e < d) d = e;
            }
            if (d > worst) worst = d;
            CHECK(d <= 24.0 / 256 + 2.0 / 256, "curve %d t=%.4f: %.4f px from the polyline", k, t, d);
        }
    }
    printf("strip_test: flatten max deviation %.4f px (tolerance 24/256 + 24.8 rounding)\n", worst);
    PSeg bad[2] = {{PSEG_LINE, 0, {1, 1}}, {PSEG_CLOSE, 0, {0}}};
    PathRec rb = {bad, 2, 0};
    CHECK(path_flatten(&rb, NULL, out, 16).status == PATH_E_MALFORMED, "line before move must be malformed");
    PSeg verb[2] = {{PSEG_MOVE, 0, {1, 1}}, {9, 0, {0}}};
    PathRec rv = {verb, 2, 0};
    CHECK(path_flatten(&rv, NULL, out, 16).status == PATH_E_MALFORMED, "unknown verb must be malformed");
    PSeg tri[4] = {{PSEG_MOVE, 0, {0, 0}}, {PSEG_LINE, 0, {4, 0}}, {PSEG_LINE, 0, {4, 4}}, {PSEG_LINE, 0, {0, 4}}};
    PathRec rt = {tri, 4, 0};
    FlatResult r = path_flatten(&rt, NULL, out, 3);
    CHECK(r.status == PATH_E_BUDGET && r.lines == 3, "4 lines into 3 must report the budget");
    r = path_flatten(&rt, NULL, out, 4);
    CHECK(r.status == 0 && r.lines == 4, "implicit close");
    PSeg q[2] = {{PSEG_MOVE, 0, {0, 0}}, {PSEG_QUAD, 0, {500, 0, 500, 500}}};
    PathRec rq = {q, 2, 0};
    CHECK(path_flatten(&rq, NULL, out, 4).status == PATH_E_BUDGET, "curve larger than the output");
}

int main(void) {
    coverage_tests();
    build_errors();
    flatten_tests();
    if (failures) {
        fprintf(stderr, "strip_test: %d failure(s)\n", failures);
        return 1;
    }
    puts("strip_test: ok");
    return 0;
}

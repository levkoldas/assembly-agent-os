/* stroke_test.c - lib/graphics/stroke.asm against Cairo 1.18 stroking.
 *
 * Every case is stroked twice:
 *
 * 1. Cairo gate (64x64 compared pixels).  stroke_expand strokes the path
 *    scaled by 4 (exact for f32) at tolerance 1/64 sample px = 1/256 compared
 *    px; the outline is filled with the nonzero rule into a 256x256 image by
 *    an exact-area rasterizer (bands between every vertex and crossing y,
 *    analytic per-column trapezoid areas) and box-filtered 4x4.  Cairo
 *    strokes the path scaled by 16 into a 1024x1024 A8 surface at its minimum
 *    tolerance (1/256 sample px), box-filtered 16x16.  Gate: every edge pixel
 *    within 2/255, every interior pixel (exactly empty or full in the exact
 *    image, with its 8 neighbours) equal.
 *
 *    Why these resolutions: a boundary displaced by e moves up to e of a
 *    pixel's area, so the production tolerance of 0.25 px alone would allow
 *    64/255 per pixel; 1/256 px bounds the outline's share to 1/255.  Cairo's
 *    scan converter (15 sub-rows per pixel) measured against the exact
 *    rasterizer on random polygons is off by up to 5/255 after a 4x4 box
 *    filter and 1/255 after 16x16, so Cairo is sampled at 16x (4x would fail
 *    the gate on Cairo's rasterization alone).
 *
 *    Adjudication: Cairo's stroker is itself approximate where the curvature
 *    radius is below half the width (it misses parts of the swept area on
 *    the inner side), at cusps (its fan stops short of the half disc), on
 *    dash phases (it measures arc length on its flattened polyline) and on
 *    zero-length subpaths with square caps (it draws nothing; SVG 2 draws the
 *    square).  A pixel outside the gate is therefore checked against an
 *    independent brute-force reference built from the definition (below):
 *    it passes only when stroke_expand is within 2/255 of the definition.
 *    The summary line counts these pixels.
 *
 * 2. Tolerance contract.  The path in compared-pixel units is stroked at the
 *    production tolerance 0.25 px.  On a 1/16 px point-sample grid every
 *    sample whose nonzero insideness differs from the fine outline must lie
 *    within 0.25 + 1/256 px of a fine outline line.  (The outline is a union
 *    of overlapping pieces; a piece's error is measured to that piece's own
 *    exact edge, which may lie inside the union, so the distance is to every
 *    line rather than to the union's boundary.)
 *
 * 3. Inner corners through the production rasterizer.  Joins between two
 *    lines run their inner side through the inner offset intersection, so
 *    the outline has no winding-2 overlap there and the strip rasterizer's
 *    analytic coverage (min(|integral of winding|, 1), lib/graphics/path.asm)
 *    equals the exact covered area.  Closed rectangles and an open zigzag
 *    (inner corners on both sides) at widths 1, 2.5 and 4 under every join
 *    are expanded at 0.25 px and rasterized by strip_build + strip_fill_a8;
 *    every pixel must be within 1/255 + 0.5 LSB of exact_fill, and the
 *    inner corner pixels of the 1 px rectangle with corners at (1, 1) and
 *    (10, 10) must be 0.75 (191).
 *
 * Cases: 200 random paths (lines, quadratics, cubics, closed and open
 * subpaths, every join and cap, miter limits, dashes with odd counts, zero
 * entries and negative offsets) plus hairlines, zero-length subpaths with
 * round and square caps, a cubic cusp, 180-degree turns and both sides of
 * the miter-limit boundary.  Error returns: budget, invalid style, invalid
 * verbs, non-finite points, zero width.
 */
#define _DEFAULT_SOURCE
#include <cairo.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint32_t verb, pad; float x1, y1, x2, y2, x3, y3; } Pseg;
typedef struct { const Pseg *segs; uint32_t count, pad; } PathRec;
typedef struct {
    float width;
    uint32_t join, cap;
    float miter, tolerance;
    uint32_t dash_count;
    float dash_offset;
    uint32_t pad;
    const float *dash;
} StrokeStyle;
typedef struct { float *lines; uint32_t capacity, count; } StrokeWork;

_Static_assert(sizeof(Pseg) == 32, "PSEG_SIZE");
_Static_assert(sizeof(PathRec) == 16, "PATHREC_SIZE");
_Static_assert(sizeof(StrokeStyle) == 40, "SS_SIZE");
_Static_assert(sizeof(StrokeWork) == 16, "SW_SIZE");

extern int stroke_expand(StrokeWork *work, const PathRec *path, const StrokeStyle *style);
/* lib/graphics/path.asm, lib/graphics/image.asm (graphics.inc SW_SIZE,
   IMG_SIZE, IMG_FMT_A8) */
extern void strip_work_init(void *work, void *buf, uint64_t bytes);
extern int strip_build(void *work, const float *lines, uint64_t count, uint32_t rule, const int32_t *clip);
extern int strip_fill_a8(void *work, void *image);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt, uint64_t bytes);

enum { MOVE, LINE, QUAD, CUBIC, CLOSE };
enum { E_OK, E_BUDGET, E_INVALID };

#define CW 64                 /* compared image */
#define SS 4                  /* exact-fill supersampling */
#define HW (CW * SS)          /* exact sample image */
#define CS 16                 /* Cairo supersampling (see header) */
#define CHW (CW * CS)         /* Cairo sample image */
#define GRID 16               /* point samples per px for the tolerance check */
#define GW (CW * GRID)
#define MAX_SEGS 64
#define MAX_LINES (1u << 20)

typedef struct {
    Pseg segs[MAX_SEGS];
    uint32_t count;
    StrokeStyle st;
    float dash[8];
    const char *name;
} Case;

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static double frand(void) { return (rnd() & 0xFFFFFF) / (double)0x1000000; }

/* ------------------------------------------------------------ exact fill -- */
typedef struct { double x0, y0, x1, y1; int w; } Edge;   /* y0 < y1 */
typedef struct { double y; int w; } Step;                /* left-border winding change */

static double gpos(double x0, double x1, double h, double c) {
    /* integral over a band of height h of max(x(y) - c, 0), x linear */
    if (x0 >= c && x1 >= c) return h * (0.5 * (x0 + x1) - c);
    if (x0 <= c && x1 <= c) return 0.0;
    double hi = x0 > x1 ? x0 : x1;
    return h * (hi - c) * (hi - c) / (2.0 * fabs(x1 - x0));
}

static void col_add(double *row, double *left, int w, double x0, double x1, double h, double sign) {
    /* row[c] += sign * integral of clamp(x(y) - c, 0, 1): h for columns left
       of the edge (accumulated in the prefix array `left`), the analytic
       partial area for columns it crosses */
    double lo = x0 < x1 ? x0 : x1, hi = x0 > x1 ? x0 : x1;
    int c0 = (int)floor(lo), c1 = (int)floor(hi);
    if (c0 > 0) left[c0 < w ? c0 : w] += sign * h;
    for (int c = c0 < 0 ? 0 : c0; c <= c1 && c < w; c++)
        row[c] += sign * (gpos(x0, x1, h, c) - gpos(x0, x1, h, c + 1));
}

static int cmp_d(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}
static int cmp_step(const void *a, const void *b) {
    double x = ((const Step *)a)->y, y = ((const Step *)b)->y;
    return x < y ? -1 : x > y;
}
typedef struct { double xm, xa, xb; int w; uint32_t id; } Span;

/* Exact nonzero coverage of a line soup into cov[w*h]: the window of sample
 * pixels whose origin is (ox,oy).  Every edge is split at x = 0 and x = w:
 * pieces right of the window never bound covered area inside it and are
 * dropped (a span still open after the last piece runs to x = w); pieces
 * left of it only set the winding at x = 0 and are kept as y-ranged winding
 * steps.  Each pixel row is cut into bands at every vertex y and every
 * crossing y of the window's pieces, so within a band the pieces are
 * ordered and straight: the covered spans (nonzero winding) are trapezoids
 * whose per-column areas are exact. */
static void exact_fill(const float *lines, uint32_t n, double *cov, int w, int h, double ox, double oy) {
    memset(cov, 0, sizeof(double) * (size_t)w * h);
    size_t ecap = (size_t)n * 3 + 1;
    Edge *e = malloc(sizeof(Edge) * ecap);
    Edge *lb = malloc(sizeof(Edge) * ecap);
    uint32_t ne = 0, nl = 0;
    for (uint32_t i = 0; i < n; i++) {
        double x0 = lines[4 * i] - ox, y0 = lines[4 * i + 1] - oy;
        double x1 = lines[4 * i + 2] - ox, y1 = lines[4 * i + 3] - oy;
        if (y0 == y1 || (y0 >= h && y1 >= h) || (y0 <= 0 && y1 <= 0)) continue;
        int dir = 1;
        if (y0 > y1) {
            double t = x0; x0 = x1; x1 = t;
            t = y0; y0 = y1; y1 = t;
            dir = -1;
        }
        /* split at the window's vertical borders */
        double ts[4] = {0, 1, 1, 1};
        int nt = 1;
        double dx = x1 - x0;
        if (dx != 0) {
            double ta = (0 - x0) / dx, tb = (w - x0) / dx;
            if (ta > 0 && ta < 1) ts[nt++] = ta;
            if (tb > 0 && tb < 1) ts[nt++] = tb;
        }
        ts[nt++] = 1;
        qsort(ts, (size_t)nt, sizeof(double), cmp_d);
        for (int k = 0; k + 1 < nt; k++) {
            double ta = ts[k], tb = ts[k + 1];
            if (tb <= ta) continue;
            double ya = y0 + (y1 - y0) * ta, yb = y0 + (y1 - y0) * tb;
            if (yb <= ya) continue;
            double xa = x0 + dx * ta, xb = x0 + dx * tb, xm = 0.5 * (xa + xb);
            if (xm >= w) continue;
            if (xm <= 0) lb[nl++] = (Edge){0, ya, 0, yb, dir};
            else e[ne++] = (Edge){xa < 0 ? 0 : xa > w ? w : xa, ya, xb < 0 ? 0 : xb > w ? w : xb, yb, dir};
        }
    }
    Edge **act = malloc(sizeof(Edge *) * (ne ? ne : 1));
    Step *steps = malloc(sizeof(Step) * (2 * (size_t)nl + 1));
    size_t ys_cap = 64;
    double *ys = malloc(sizeof(double) * ys_cap);
    Span *sp = malloc(sizeof(Span) * (ne ? ne : 1));
    double *left = malloc(sizeof(double) * (size_t)(w + 1));
    uint32_t *order = malloc(sizeof(uint32_t) * (ne ? ne : 1)), *order2 = malloc(sizeof(uint32_t) * (ne ? ne : 1));
    uint8_t *mark = calloc(ne ? ne : 1, 1);
    for (int r = 0; r < h; r++) {
        double ra = r, rb = r + 1;
        uint32_t na = 0, ns_steps = 0;
        int w0 = 0;
        for (uint32_t i = 0; i < ne; i++)
            if (e[i].y1 > ra && e[i].y0 < rb) act[na++] = &e[i];
        for (uint32_t i = 0; i < nl; i++) {
            if (!(lb[i].y1 > ra && lb[i].y0 < rb)) continue;
            if (lb[i].y0 <= ra) w0 += lb[i].w;
            else steps[ns_steps++] = (Step){lb[i].y0, lb[i].w};
            if (lb[i].y1 < rb) steps[ns_steps++] = (Step){lb[i].y1, -lb[i].w};
        }
        if (!na && !w0 && !ns_steps) continue;
        qsort(steps, ns_steps, sizeof(Step), cmp_step);
        size_t need = (size_t)na * na + 2 * (size_t)na + ns_steps + 2;
        if (ys_cap < need) {
            ys_cap = need;
            ys = realloc(ys, sizeof(double) * ys_cap);
        }
        size_t ny = 0;
        ys[ny++] = ra;
        ys[ny++] = rb;
        for (uint32_t i = 0; i < ns_steps; i++) ys[ny++] = steps[i].y;
        for (uint32_t i = 0; i < na; i++) {
            if (act[i]->y0 > ra) ys[ny++] = act[i]->y0;
            if (act[i]->y1 < rb) ys[ny++] = act[i]->y1;
        }
        for (uint32_t i = 0; i < na; i++)
            for (uint32_t j = i + 1; j < na; j++) {
                const Edge *a = act[i], *b = act[j];
                double ax = a->x1 - a->x0, ay = a->y1 - a->y0, bx = b->x1 - b->x0, by = b->y1 - b->y0;
                double den = ax * by - ay * bx;
                if (den == 0) continue;
                double cx = b->x0 - a->x0, cy = b->y0 - a->y0;
                double t = (cx * by - cy * bx) / den, u = (cx * ay - cy * ax) / den;
                if (t <= 0 || t >= 1 || u <= 0 || u >= 1) continue;
                double y = a->y0 + t * ay;
                if (y > ra && y < rb) ys[ny++] = y;
            }
        qsort(ys, ny, sizeof(double), cmp_d);
        for (uint32_t i = 0; i < na; i++) order[i] = i;
        double *row = cov + (size_t)r * w;
        memset(left, 0, sizeof(double) * (size_t)(w + 1));
        uint32_t si = 0;
        for (size_t k = 0; k + 1 < ny; k++) {
            double ya = ys[k], yb = ys[k + 1];
            while (si < ns_steps && steps[si].y <= ya) w0 += steps[si++].w;
            if (yb <= ya) continue;
            double ym = 0.5 * (ya + yb);
            /* spans in the previous band's order, then insertion sort:
               adjacent bands differ by a few swaps and entries */
            uint32_t ns = 0;
            for (uint32_t i = 0; i < na; i++) {
                const Edge *a = act[order[i]];
                if (a->y0 > ym || a->y1 < ym) continue;
                double inv = (a->x1 - a->x0) / (a->y1 - a->y0);
                sp[ns].xa = a->x0 + (ya - a->y0) * inv;
                sp[ns].xb = a->x0 + (yb - a->y0) * inv;
                sp[ns].xm = a->x0 + (ym - a->y0) * inv;
                sp[ns].w = a->w;
                sp[ns].id = order[i];
                ns++;
            }
            for (uint32_t i = 1; i < ns; i++)
                for (uint32_t j = i; j > 0 && sp[j - 1].xm > sp[j].xm; j--) {
                    Span t = sp[j]; sp[j] = sp[j - 1]; sp[j - 1] = t;
                }
            uint32_t no = 0;
            for (uint32_t i = 0; i < ns; i++) mark[sp[i].id] = 1, order2[no++] = sp[i].id;
            for (uint32_t i = 0; i < na; i++)
                if (!mark[order[i]]) order2[no++] = order[i];
            for (uint32_t i = 0; i < na; i++) mark[order2[i]] = 0, order[i] = order2[i];
            /* covered = nonzero winding: area between each piece where the
               winding leaves zero and the piece where it returns; a span
               open at x = 0 starts there (no area left of it) and one open
               after the last piece runs to x = w */
            int wind = w0;
            for (uint32_t i = 0; i < ns; i++) {
                int before = wind;
                wind += sp[i].w;
                if (before == 0 && wind != 0) col_add(row, left, w, sp[i].xa, sp[i].xb, yb - ya, -1.0);
                else if (before != 0 && wind == 0) col_add(row, left, w, sp[i].xa, sp[i].xb, yb - ya, 1.0);
            }
            if (wind != 0) col_add(row, left, w, w, w, yb - ya, 1.0);
        }
        double run = 0;
        for (int c = w - 1; c >= 0; c--) {
            run += left[c + 1];
            row[c] += run;
        }
    }
    free(mark);
    free(order2);
    free(order);
    free(left);
    free(sp);
    free(ys);
    free(steps);
    free(act);
    free(lb);
    free(e);
}

/* -------------------------------------------------------- point samples -- */
static void sample_fill(const float *lines, uint32_t n, uint8_t *in, double scale) {
    /* insideness of sample centres ((i+0.5)/GRID px) under the nonzero rule */
    typedef struct { double x; int w; } X;
    X *xs = malloc(sizeof(X) * (n ? n : 1));
    for (int r = 0; r < GW; r++) {
        double y = (r + 0.5) / GRID;
        uint32_t nx = 0;
        for (uint32_t i = 0; i < n; i++) {
            double x0 = lines[4 * i] * scale, y0 = lines[4 * i + 1] * scale;
            double x1 = lines[4 * i + 2] * scale, y1 = lines[4 * i + 3] * scale;
            int w = 1;
            if (y0 > y1) {
                double t = x0; x0 = x1; x1 = t;
                t = y0; y0 = y1; y1 = t;
                w = -1;
            }
            if (!(y >= y0 && y < y1)) continue;
            xs[nx].x = x0 + (y - y0) * (x1 - x0) / (y1 - y0);
            xs[nx].w = w;
            nx++;
        }
        for (uint32_t i = 1; i < nx; i++)
            for (uint32_t j = i; j > 0 && xs[j - 1].x > xs[j].x; j--) {
                X t = xs[j]; xs[j] = xs[j - 1]; xs[j - 1] = t;
            }
        uint32_t k = 0;
        int wind = 0;
        for (int c = 0; c < GW; c++) {
            double x = (c + 0.5) / GRID;
            while (k < nx && xs[k].x < x) wind += xs[k++].w;
            in[(size_t)r * GW + c] = wind != 0;
        }
    }
    free(xs);
}

/* ---------------------------------------------------------------- cairo -- */
static void cairo_path(cairo_t *cr, const Case *cs, double s) {
    double cx = 0, cy = 0, sx = 0, sy = 0;
    for (uint32_t i = 0; i < cs->count; i++) {
        const Pseg *g = &cs->segs[i];
        switch (g->verb) {
        case MOVE:
            cairo_move_to(cr, g->x1 * s, g->y1 * s);
            cx = sx = g->x1; cy = sy = g->y1;
            break;
        case LINE:
            cairo_line_to(cr, g->x1 * s, g->y1 * s);
            cx = g->x1; cy = g->y1;
            break;
        case QUAD: {
            double qx = g->x1, qy = g->y1, ex = g->x2, ey = g->y2;
            cairo_curve_to(cr, (cx + 2.0 / 3.0 * (qx - cx)) * s, (cy + 2.0 / 3.0 * (qy - cy)) * s,
                           (ex + 2.0 / 3.0 * (qx - ex)) * s, (ey + 2.0 / 3.0 * (qy - ey)) * s, ex * s, ey * s);
            cx = ex; cy = ey;
            break;
        }
        case CUBIC:
            cairo_curve_to(cr, g->x1 * s, g->y1 * s, g->x2 * s, g->y2 * s, g->x3 * s, g->y3 * s);
            cx = g->x3; cy = g->y3;
            break;
        case CLOSE:
            cairo_close_path(cr);
            cx = sx; cy = sy;
            break;
        }
    }
}

/* Cairo stroke at CS x CS samples per compared pixel, box-filtered into
   dst[CW*CW] with rounding. */
static void cairo_stroke_a8(const Case *cs, uint8_t *dst) {
    cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_A8, CHW, CHW);
    cairo_t *cr = cairo_create(surf);
    cairo_set_tolerance(cr, 1.0 / 256.0);
    cairo_set_line_width(cr, cs->st.width * CS);
    cairo_set_line_join(cr, (cairo_line_join_t)cs->st.join);
    cairo_set_line_cap(cr, (cairo_line_cap_t)cs->st.cap);
    cairo_set_miter_limit(cr, cs->st.miter);
    if (cs->st.dash_count) {
        double d[8];
        for (uint32_t i = 0; i < cs->st.dash_count; i++) d[i] = cs->dash[i] * CS;
        cairo_set_dash(cr, d, (int)cs->st.dash_count, cs->st.dash_offset * CS);
    }
    cairo_path(cr, cs, CS);
    cairo_stroke(cr);
    if (cairo_status(cr) != CAIRO_STATUS_SUCCESS) {
        fprintf(stderr, "cairo: %s\n", cairo_status_to_string(cairo_status(cr)));
        exit(1);
    }
    cairo_surface_flush(surf);
    const uint8_t *d = cairo_image_surface_get_data(surf);
    int stride = cairo_image_surface_get_stride(surf);
    for (int y = 0; y < CW; y++)
        for (int x = 0; x < CW; x++) {
            unsigned sum = 0;
            for (int j = 0; j < CS; j++)
                for (int i = 0; i < CS; i++) sum += d[(size_t)(y * CS + j) * stride + x * CS + i];
            dst[y * CW + x] = (uint8_t)((sum + CS * CS / 2) / (CS * CS));
        }
    cairo_destroy(cr);
    cairo_surface_destroy(surf);
}

/* ----------------------------------------------------------------- run -- */
static float *lines_buf, *fine_buf;

/* Distance from (px,py) to the nearest line of a line soup.  The stroke
   outline is a union of overlapping pieces (segment bodies, joins, caps), so
   a tolerance-bounded piece may differ from its exact counterpart only
   within the tolerance of that piece's exact edge, which can lie inside the
   union; the check therefore measures to every exact outline line. */
static double line_distance(const float *l, uint32_t n, double px, double py) {
    double best = INFINITY;
    for (uint32_t i = 0; i < n; i++) {
        double x0 = l[4 * i], y0 = l[4 * i + 1], x1 = l[4 * i + 2], y1 = l[4 * i + 3];
        double dx = x1 - x0, dy = y1 - y0, ll = dx * dx + dy * dy;
        double t = ll > 0 ? ((px - x0) * dx + (py - y0) * dy) / ll : 0;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
        double d = hypot(px - (x0 + t * dx), py - (y0 + t * dy));
        if (d < best) best = d;
    }
    return best;
}

static int expand(const Case *cs, double scale, float tol, uint32_t *count) {
    Pseg segs[MAX_SEGS];
    float dash[8];
    for (uint32_t i = 0; i < cs->count; i++) {
        segs[i] = cs->segs[i];
        segs[i].x1 *= scale; segs[i].y1 *= scale; segs[i].x2 *= scale;
        segs[i].y2 *= scale; segs[i].x3 *= scale; segs[i].y3 *= scale;
    }
    for (uint32_t i = 0; i < cs->st.dash_count; i++) dash[i] = cs->dash[i] * scale;
    PathRec pr = {segs, cs->count, 0};
    StrokeStyle st = cs->st;
    st.width *= scale;
    st.dash_offset *= scale;
    st.dash = dash;
    st.tolerance = tol;
    StrokeWork w = {lines_buf, MAX_LINES, 0xDEADBEEF};
    int rc = stroke_expand(&w, &pr, &st);
    *count = w.count;
    return rc;
}

/* --------------------------------------------------- definition reference -- */
/* An independent brute-force stroker used only to adjudicate pixels where
 * Cairo and stroke_expand differ by more than the gate.  It builds the
 * stroke from its definition: the union of the normal segments (length =
 * width) swept along every dash, the outer join wedge at every vertex inside
 * a dash, the caps at dash ends and the cap pair of zero-length dashes and
 * subpaths.  Each piece is a simple polygon emitted with positive
 * orientation, so the nonzero fill of the result is exactly the union.
 * Bodies are quads between parameter samples refined until consecutive
 * tangents differ by at most 0.004 rad; a turn that survives 50 bisections
 * (a cusp) is closed by the fans swept by both normal halves.  Quads whose
 * normals cross split into the two triangles swept about the crossing.
 * Arcs use 0.002 rad steps.  Arc length is 5-point Gauss-Legendre per
 * sample step, inverted by bisection.  Coordinates are sample pixels. */
typedef struct { double x, y; } D2;
typedef struct { D2 c[4]; double len[257]; } RSeg;

static float *rbuf;
static uint32_t rn, rcap;

static D2 d2(double x, double y) { return (D2){x, y}; }
static D2 d2add(D2 a, D2 b) { return d2(a.x + b.x, a.y + b.y); }
static D2 d2sub(D2 a, D2 b) { return d2(a.x - b.x, a.y - b.y); }
static D2 d2mul(D2 a, double s) { return d2(a.x * s, a.y * s); }
static D2 d2rot(D2 a, double ang) {
    double c = cos(ang), s = sin(ang);
    return d2(a.x * c - a.y * s, a.x * s + a.y * c);
}
static D2 d2perp(D2 a) { return d2(-a.y, a.x); }
static D2 d2unit(D2 a) { return d2mul(a, 1.0 / hypot(a.x, a.y)); }

static void r_line(D2 a, D2 b) {
    if (rn == rcap) {
        rcap = rcap ? 2 * rcap : 65536;
        rbuf = realloc(rbuf, sizeof(float) * 4 * rcap);
    }
    rbuf[4 * rn] = (float)a.x;
    rbuf[4 * rn + 1] = (float)a.y;
    rbuf[4 * rn + 2] = (float)b.x;
    rbuf[4 * rn + 3] = (float)b.y;
    rn++;
}
static void r_poly(const D2 *p, int n) {
    double area = 0;
    for (int i = 0; i < n; i++) {
        D2 a = p[i], b = p[(i + 1) % n];
        area += a.x * b.y - a.y * b.x;
    }
    for (int i = 0; i < n; i++) {
        if (area >= 0) r_line(p[i], p[(i + 1) % n]);
        else r_line(p[(i + 1) % n], p[i]);
    }
}
/* polygon centre, centre + v rotated by 0..ang (ang signed) */
static void r_fan(D2 c, D2 v, double ang) {
    int k = (int)ceil(fabs(ang) / 0.002);
    if (k < 1) k = 1;
    D2 *p = malloc(sizeof(D2) * (size_t)(k + 2));
    p[0] = c;
    for (int i = 0; i <= k; i++) p[i + 1] = d2add(c, d2rot(v, ang * i / k));
    r_poly(p, k + 2);
    free(p);
}

static void r_eval(const D2 *c, double t, D2 *p, D2 *q) {
    double m = 1 - t;
    p->x = m * m * m * c[0].x + 3 * m * m * t * c[1].x + 3 * m * t * t * c[2].x + t * t * t * c[3].x;
    p->y = m * m * m * c[0].y + 3 * m * m * t * c[1].y + 3 * m * t * t * c[2].y + t * t * t * c[3].y;
    q->x = 3 * (m * m * (c[1].x - c[0].x) + 2 * m * t * (c[2].x - c[1].x) + t * t * (c[3].x - c[2].x));
    q->y = 3 * (m * m * (c[1].y - c[0].y) + 2 * m * t * (c[2].y - c[1].y) + t * t * (c[3].y - c[2].y));
}
/* unit tangent at t; side -1 looks backward where the derivative vanishes */
static D2 r_tan(const D2 *c, double t, int side) {
    D2 p, q;
    r_eval(c, t, &p, &q);
    if (hypot(q.x, q.y) > 1e-9) return d2unit(q);
    double h = side > 0 ? 1e-6 : -1e-6;
    D2 p2, q2;
    r_eval(c, t + h, &p2, &q2);
    return d2unit(side > 0 ? d2sub(p2, p) : d2sub(p, p2));
}
static double r_gl5(const D2 *c, double a, double b) {
    static const double x[5] = {-0.9061798459386640, -0.5384693101056831, 0, 0.5384693101056831, 0.9061798459386640};
    static const double w[5] = {0.2369268850561891, 0.4786286704993665, 0.5688888888888889, 0.4786286704993665,
                                0.2369268850561891};
    double h = 0.5 * (b - a), m = 0.5 * (a + b), s = 0;
    for (int i = 0; i < 5; i++) {
        D2 p, q;
        r_eval(c, m + h * x[i], &p, &q);
        s += w[i] * hypot(q.x, q.y);
    }
    return h * s;
}
static double r_param(const RSeg *g, double s) {
    /* t with arc length s from the segment start */
    int k = 0;
    while (k < 255 && g->len[k + 1] < s) k++;
    double lo = k / 256.0, hi = (k + 1) / 256.0, base = g->len[k];
    for (int i = 0; i < 80; i++) {
        double mid = 0.5 * (lo + hi);
        if (base + r_gl5(g->c, k / 256.0, mid) < s) lo = mid;
        else hi = mid;
    }
    return 0.5 * (lo + hi);
}

static void r_quad(D2 p0, D2 n0, D2 p1, D2 n1) {
    D2 l0 = d2add(p0, n0), r0 = d2sub(p0, n0), l1 = d2add(p1, n1), r1 = d2sub(p1, n1);
    D2 a = d2sub(l0, r0), b = d2sub(l1, r1), cc = d2sub(r1, r0);
    double den = a.x * b.y - a.y * b.x;
    if (den != 0) {
        double u = (cc.x * b.y - cc.y * b.x) / den, v = (cc.x * a.y - cc.y * a.x) / den;
        if (u > 0 && u < 1 && v > 0 && v < 1) {
            D2 x = d2add(r0, d2mul(a, u));
            D2 t1[3] = {x, l0, l1}, t2[3] = {x, r0, r1};
            r_poly(t1, 3);
            r_poly(t2, 3);
            return;
        }
    }
    D2 q[4] = {l0, l1, r1, r0};
    r_poly(q, 4);
}
static void r_step(const D2 *c, double t0, double t1, double d, int depth) {
    D2 p0, p1, q;
    r_eval(c, t0, &p0, &q);
    r_eval(c, t1, &p1, &q);
    D2 u0 = r_tan(c, t0, 1), u1 = r_tan(c, t1, -1);
    double ang = atan2(u0.x * u1.y - u0.y * u1.x, u0.x * u1.x + u0.y * u1.y);
    if (fabs(ang) > 0.004 && depth < 50) {
        double tm = 0.5 * (t0 + t1);
        r_step(c, t0, tm, d, depth + 1);
        r_step(c, tm, t1, d, depth + 1);
        return;
    }
    r_quad(p0, d2mul(d2perp(u0), d), p1, d2mul(d2perp(u1), d));
    if (fabs(ang) > 0.004) {
        r_fan(p1, d2mul(d2perp(u0), d), ang);
        r_fan(p1, d2mul(d2perp(u0), -d), ang);
    }
}
static void r_body(const D2 *c, double ta, double tb, double d) {
    for (int k = 0; k < 256; k++) {
        double t = ta + (tb - ta) * (k + 1) / 256.0;
        r_step(c, ta + (tb - ta) * k / 256.0, t, d, 0);
        if (k == 255) break;
        /* a cusp at a sample point turns between the two steps */
        D2 u0 = r_tan(c, t, -1), u1 = r_tan(c, t, 1), p, q;
        double ang = atan2(u0.x * u1.y - u0.y * u1.x, u0.x * u1.x + u0.y * u1.y);
        if (fabs(ang) > 0.004) {
            r_eval(c, t, &p, &q);
            r_fan(p, d2mul(d2perp(u0), d), ang);
            r_fan(p, d2mul(d2perp(u0), -d), ang);
        }
    }
}
static void r_cap(D2 p, D2 t, double d, uint32_t cap) {
    /* t: unit tangent pointing out of the stroke */
    D2 n = d2mul(d2perp(t), d);
    if (cap == 1) r_fan(p, n, -M_PI);
    if (cap == 2) {
        D2 e = d2mul(t, d), q[4] = {d2add(p, n), d2add(d2add(p, n), e), d2add(d2sub(p, n), e), d2sub(p, n)};
        r_poly(q, 4);
    }
}
static void r_join(D2 v, D2 ta, D2 tb, double d, uint32_t join, double ml) {
    double cr = ta.x * tb.y - ta.y * tb.x, dt = ta.x * tb.x + ta.y * tb.y;
    double side = cr > 0 ? -1 : 1;
    D2 o0 = d2add(v, d2mul(d2perp(ta), side * d)), o1 = d2add(v, d2mul(d2perp(tb), side * d));
    if (join == 1) {
        r_fan(v, d2sub(o0, v), (cr > 0 ? 1 : -1) * atan2(fabs(cr), dt));
        return;
    }
    if (join == 0 && 2 <= ml * ml * (1 + dt) && cr != 0) {
        D2 m = d2add(o0, d2mul(ta, d * fabs(cr) / (1 + dt))), q[4] = {v, o0, m, o1};
        r_poly(q, 4);
        return;
    }
    D2 q[3] = {v, o0, o1};
    r_poly(q, 3);
}
static void r_dot(D2 p, D2 t, double d, uint32_t cap) {
    r_cap(p, t, d, cap);
    r_cap(p, d2mul(t, -1), d, cap);
}

typedef struct { double a, b; } Ival;

static void r_subpath(const Case *cs, RSeg *sg, int ns, int closed, int drew, D2 start, double scale) {
    double d = 0.5 * cs->st.width * scale;
    uint32_t dn = 0;
    double dash[8], total = 0;
    for (uint32_t i = 0; i < cs->st.dash_count; i++) {
        dash[i] = cs->dash[i] * scale;
        total += dash[i];
    }
    if (total > 0) dn = cs->st.dash_count;
    uint32_t idx = 0;
    int on = 1;
    double rem = 0;
    if (dn) {
        double period = (dn & 1) ? 2 * total : total;
        double off = fmod(cs->st.dash_offset * scale, period);
        if (off < 0) off += period;
        rem = dash[0];
        while (off >= rem) {
            off -= rem;
            idx = (idx + 1) % dn;
            rem = dash[idx];
            on = !on;
        }
        rem -= off;
    }
    if (ns == 0) {
        if (drew && on) r_dot(start, d2(1, 0), d, cs->st.cap);
        return;
    }
    double L = 0, *S = malloc(sizeof(double) * (size_t)(ns + 1));
    for (int i = 0; i < ns; i++) {
        S[i] = L;
        sg[i].len[0] = 0;
        for (int k = 0; k < 256; k++) sg[i].len[k + 1] = sg[i].len[k] + r_gl5(sg[i].c, k / 256.0, (k + 1) / 256.0);
        L += sg[i].len[256];
    }
    S[ns] = L;
    Ival *iv = malloc(sizeof(Ival) * 4096);
    int ni = 0;
    if (!dn) iv[ni++] = (Ival){0, L};
    else {
        double s = 0, st = 0;
        for (;;) {
            double e = s + rem;
            if (e >= L) break;
            if (on && dash[(idx + 1) % dn] == 0) {
                s = e;
                idx = (idx + 2) % dn;
                rem = dash[idx];
                continue;
            }
            if (on) {
                if (ni == 4096) { printf("reference: too many dashes\n"); exit(1); }
                iv[ni++] = (Ival){st, e};
            } else st = e;
            s = e;
            idx = (idx + 1) % dn;
            rem = dash[idx];
            on = !on;
        }
        if (on) iv[ni++] = (Ival){st, L};
    }
    int closing = closed && ni > 0 && iv[0].a == 0 && iv[0].b > 0 && iv[ni - 1].b == L && iv[ni - 1].a < L;
    for (int k = 0; k < ni; k++) {
        double a = iv[k].a, b = iv[k].b;
        if (a == b) {
            int i = 0;
            while (i + 1 < ns && S[i + 1] <= a) i++;
            double t = r_param(&sg[i], a - S[i]);
            D2 p, q;
            r_eval(sg[i].c, t, &p, &q);
            r_dot(p, r_tan(sg[i].c, t, 1), d, cs->st.cap);
            continue;
        }
        for (int i = 0; i < ns; i++) {
            double lo = a > S[i] ? a : S[i], hi = b < S[i + 1] ? b : S[i + 1];
            if (hi <= lo) continue;
            double ta = lo == S[i] ? 0 : r_param(&sg[i], lo - S[i]);
            double tb = hi == S[i + 1] ? 1 : r_param(&sg[i], hi - S[i]);
            r_body(sg[i].c, ta, tb, d);
            if (i > 0 && S[i] > a && S[i] < b)
                r_join(sg[i].c[0], r_tan(sg[i - 1].c, 1, -1), r_tan(sg[i].c, 0, 1), d, cs->st.join, cs->st.miter);
        }
        if (!(closing && k == 0)) {
            int i = 0;
            while (i + 1 < ns && S[i + 1] <= a) i++;
            double t = a == S[i] ? 0 : r_param(&sg[i], a - S[i]);
            D2 p, q;
            r_eval(sg[i].c, t, &p, &q);
            r_cap(p, d2mul(r_tan(sg[i].c, t, 1), -1), d, cs->st.cap);
        }
        if (!(closing && k == ni - 1)) {
            int i = ns - 1;
            while (i > 0 && S[i] >= b) i--;
            double t = b == S[i + 1] ? 1 : r_param(&sg[i], b - S[i]);
            D2 p, q;
            r_eval(sg[i].c, t, &p, &q);
            r_cap(p, r_tan(sg[i].c, t, -1), d, cs->st.cap);
        }
    }
    if (closing) r_join(sg[0].c[0], r_tan(sg[ns - 1].c, 1, -1), r_tan(sg[0].c, 0, 1), d, cs->st.join, cs->st.miter);
    free(iv);
    free(S);
}

/* Builds the reference outline of a case in sample pixels into rbuf/rn. */
static void reference_stroke(const Case *cs, double scale) {
    static RSeg sg[MAX_SEGS];
    rn = 0;
    int ns = 0, closed = 0, drew = 0, have = 0;
    D2 cur = {0, 0}, start = {0, 0};
    for (uint32_t i = 0; i <= cs->count; i++) {
        const Pseg *g = i < cs->count ? &cs->segs[i] : NULL;
        if (!g || g->verb == MOVE || g->verb == CLOSE) {
            if (g && g->verb == CLOSE) {
                if (cur.x != start.x || cur.y != start.y) {
                    D2 *c = sg[ns++].c;
                    c[0] = cur;
                    c[1] = d2add(cur, d2mul(d2sub(start, cur), 1.0 / 3.0));
                    c[2] = d2add(cur, d2mul(d2sub(start, cur), 2.0 / 3.0));
                    c[3] = start;
                }
                closed = 1;
                drew = 1;
            }
            if (have && cs->st.width > 0) r_subpath(cs, sg, ns, closed, drew, start, scale);
            if (!g) break;
            if (g->verb == MOVE) cur = start = d2(g->x1 * scale, g->y1 * scale);
            else cur = start;
            have = 1;
            ns = closed = drew = 0;
            continue;
        }
        D2 c[4];
        c[0] = cur;
        if (g->verb == LINE) {
            D2 e = d2(g->x1 * scale, g->y1 * scale);
            c[1] = d2add(cur, d2mul(d2sub(e, cur), 1.0 / 3.0));
            c[2] = d2add(cur, d2mul(d2sub(e, cur), 2.0 / 3.0));
            c[3] = e;
        } else if (g->verb == QUAD) {
            D2 q = d2(g->x1 * scale, g->y1 * scale), e = d2(g->x2 * scale, g->y2 * scale);
            c[1] = d2add(cur, d2mul(d2sub(q, cur), 2.0 / 3.0));
            c[2] = d2add(e, d2mul(d2sub(q, e), 2.0 / 3.0));
            c[3] = e;
        } else {
            c[1] = d2(g->x1 * scale, g->y1 * scale);
            c[2] = d2(g->x2 * scale, g->y2 * scale);
            c[3] = d2(g->x3 * scale, g->y3 * scale);
        }
        drew = 1;
        cur = c[3];
        if (c[1].x == c[0].x && c[1].y == c[0].y && c[2].x == c[0].x && c[2].y == c[0].y && c[3].x == c[0].x &&
            c[3].y == c[0].y)
            continue;
        memcpy(sg[ns++].c, c, sizeof c);
    }
}

static int worst_edge, worst_definition, adjudicated;
static uint64_t total_lines_fine, total_lines_coarse;

static int run_case(const Case *cs, int idx) {
    static double cov[HW * HW];
    static uint8_t in_fine[GW * GW], in_coarse[GW * GW];
    uint32_t n;
    int rc = expand(cs, SS, 1.0f / 64.0f, &n);
    if (rc != E_OK) {
        printf("case %d (%s): stroke_expand fine -> %d\n", idx, cs->name, rc);
        return 1;
    }
    total_lines_fine += n;
    for (uint32_t i = 0; i < 4 * n; i++)
        if (!isfinite(lines_buf[i])) {
            printf("case %d (%s): non-finite output\n", idx, cs->name);
            return 1;
        }
    exact_fill(lines_buf, n, cov, HW, HW, 0, 0);
    sample_fill(lines_buf, n, in_fine, 1.0 / SS);
    uint8_t mine[CW * CW], cairo[CW * CW], extreme[CW * CW];
    cairo_stroke_a8(cs, cairo);
    for (int y = 0; y < CW; y++)
        for (int x = 0; x < CW; x++) {
            double sum = 0;
            int all0 = 1, all1 = 1;
            for (int j = 0; j < SS; j++)
                for (int i = 0; i < SS; i++) {
                    double c = cov[(size_t)(y * SS + j) * HW + x * SS + i];
                    sum += c;
                    if (c > 1e-9) all0 = 0;
                    if (c < 1 - 1e-9) all1 = 0;
                }
            double m = sum / (SS * SS);
            if (m > 1) m = 1;
            if (m < 0) m = 0;
            mine[y * CW + x] = (uint8_t)floor(m * 255.0 + 0.5);
            extreme[y * CW + x] = all0 ? 1 : all1 ? 2 : 0;
        }
    /* Cairo gate; a pixel outside it is adjudicated by the definition
       reference: it passes only when stroke_expand is within 2/255 of the
       definition and Cairo is not. */
    int built = 0;
    for (int y = 0; y < CW; y++)
        for (int x = 0; x < CW; x++) {
            int interior = extreme[y * CW + x] != 0;
            for (int j = -1; j <= 1 && interior; j++)
                for (int i = -1; i <= 1; i++) {
                    int xx = x + i, yy = y + j;
                    if (xx < 0 || yy < 0 || xx >= CW || yy >= CW) continue;
                    if (extreme[yy * CW + xx] != extreme[y * CW + x]) interior = 0;
                }
            int m = mine[y * CW + x], c = cairo[y * CW + x], d = abs(m - c);
            if (interior ? d == 0 : d <= 2) {
                if (d > worst_edge) worst_edge = d;
                continue;
            }
            if (!built) {
                reference_stroke(cs, SS);
                built = 1;
            }
            double win[SS * SS], sum = 0;
            exact_fill(rbuf, rn, win, SS, SS, x * SS, y * SS);
            for (int i = 0; i < SS * SS; i++) sum += win[i];
            double r = sum / (SS * SS);
            int def = (int)floor((r > 1 ? 1 : r < 0 ? 0 : r) * 255.0 + 0.5);
            int dm = abs(m - def);
            if (dm <= 2) {
                adjudicated++;
                if (dm > worst_definition) worst_definition = dm;
                continue;
            }
            printf("case %d (%s): pixel (%d,%d) stroke_expand %d cairo %d definition %d (w %.3f join %u cap %u "
                   "miter %.3f dashes %u)\n",
                   idx, cs->name, x, y, m, c, def, cs->st.width, cs->st.join, cs->st.cap, cs->st.miter,
                   cs->st.dash_count);
            return 1;
        }

    /* tolerance contract at 0.25 px in compared-pixel units */
    uint32_t nf = n;
    for (uint32_t i = 0; i < 4 * nf; i++) fine_buf[i] = lines_buf[i] / SS;
    rc = expand(cs, 1.0, 0.25f, &n);
    if (rc != E_OK) {
        printf("case %d (%s): stroke_expand coarse -> %d\n", idx, cs->name, rc);
        return 1;
    }
    total_lines_coarse += n;
    sample_fill(lines_buf, n, in_coarse, 1.0);
    const double bound = 0.25 + 1.0 / 256.0 + 1e-6;
    for (int y = 0; y < GW; y++)
        for (int x = 0; x < GW; x++) {
            if (in_fine[(size_t)y * GW + x] == in_coarse[(size_t)y * GW + x]) continue;
            double d = line_distance(fine_buf, nf, (x + 0.5) / GRID, (y + 0.5) / GRID);
            if (d > bound) {
                printf("case %d (%s): 0.25 px outline differs at (%.4f,%.4f), %.4f px from the exact outline\n",
                       idx, cs->name, (x + 0.5) / GRID, (y + 0.5) / GRID, d);
                return 1;
            }
        }
    return 0;
}

/* ------------------------------------------------------------- builders -- */
static void style(Case *c, float w, uint32_t join, uint32_t cap, float miter) {
    memset(&c->st, 0, sizeof c->st);
    c->st.width = w;
    c->st.join = join;
    c->st.cap = cap;
    c->st.miter = miter;
}
static void seg(Case *c, uint32_t verb, float x1, float y1, float x2, float y2, float x3, float y3) {
    c->segs[c->count++] = (Pseg){verb, 0, x1, y1, x2, y2, x3, y3};
}
static float coord(void) { return (float)(6.0 + 52.0 * frand()); }

static void random_case(Case *c) {
    memset(c, 0, sizeof *c);
    c->name = "random";
    style(c, (float)exp(log(0.3) + frand() * (log(16.0) - log(0.3))), rnd() % 3, rnd() % 3,
          (float)(1.0 + 9.0 * frand()));
    if (rnd() % 100 < 35) {
        uint32_t n = 1 + rnd() % 4;
        float sum = 0;
        for (uint32_t i = 0; i < n; i++) {
            c->dash[i] = rnd() % 6 == 0 ? 0.0f : (float)(12.0 * frand());
            sum += c->dash[i];
        }
        if (sum < 1) c->dash[0] += 2;
        c->st.dash_count = n;
        c->st.dash_offset = (float)(40.0 * frand() - 20.0);
    }
    uint32_t subs = 1 + rnd() % 3;
    for (uint32_t s = 0; s < subs; s++) {
        seg(c, MOVE, coord(), coord(), 0, 0, 0, 0);
        uint32_t n = 1 + rnd() % 6;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t k = rnd() % 10;
            if (k < 5) seg(c, LINE, coord(), coord(), 0, 0, 0, 0);
            else if (k < 7) seg(c, QUAD, coord(), coord(), coord(), coord(), 0, 0);
            else seg(c, CUBIC, coord(), coord(), coord(), coord(), coord(), coord());
        }
        if (rnd() % 10 < 3) seg(c, CLOSE, 0, 0, 0, 0, 0, 0);
    }
}

static int special_cases(int *idx) {
    Case c;
    int fails = 0;
    for (uint32_t cap = 0; cap < 3; cap++)
        for (uint32_t join = 0; join < 3; join++) {
            /* hairlines */
            memset(&c, 0, sizeof c);
            c.name = "hairline";
            style(&c, cap == 0 ? 0.25f : 0.1f, join, cap, 4);
            seg(&c, MOVE, 8, 50, 0, 0, 0, 0);
            seg(&c, LINE, 30, 10.3f, 0, 0, 0, 0);
            seg(&c, CUBIC, 60, 10, 10, 60, 55, 55);
            fails += run_case(&c, (*idx)++);
            /* 180-degree turn */
            memset(&c, 0, sizeof c);
            c.name = "u-turn";
            style(&c, 9, join, cap, 4);
            seg(&c, MOVE, 10, 20, 0, 0, 0, 0);
            seg(&c, LINE, 50, 20, 0, 0, 0, 0);
            seg(&c, LINE, 10, 20, 0, 0, 0, 0);
            seg(&c, MOVE, 12, 45, 0, 0, 0, 0);
            seg(&c, LINE, 40, 40, 0, 0, 0, 0);
            seg(&c, LINE, 12, 45, 0, 0, 0, 0);
            fails += run_case(&c, (*idx)++);
            /* cubic cusp at t = 0.5 */
            memset(&c, 0, sizeof c);
            c.name = "cusp";
            style(&c, 7, join, cap, 4);
            seg(&c, MOVE, 12, 48, 0, 0, 0, 0);
            seg(&c, CUBIC, 52, 8, 12, 8, 52, 48);
            fails += run_case(&c, (*idx)++);
            /* zero-length subpath and zero-length interior segment */
            memset(&c, 0, sizeof c);
            c.name = "zero-length";
            style(&c, 10, join, cap, 4);
            seg(&c, MOVE, 20, 20, 0, 0, 0, 0);
            seg(&c, LINE, 20, 20, 0, 0, 0, 0);
            seg(&c, MOVE, 10, 45, 0, 0, 0, 0);
            seg(&c, LINE, 30, 45, 0, 0, 0, 0);
            seg(&c, LINE, 30, 45, 0, 0, 0, 0);
            seg(&c, LINE, 50, 30, 0, 0, 0, 0);
            fails += run_case(&c, (*idx)++);
        }
    /* miter-limit boundary: limit 2 <=> a 120-degree turn; just inside and
       just outside the limit, both turn directions */
    for (int side = 0; side < 2; side++)
        for (int sgn = -1; sgn <= 1; sgn += 2) {
            double turn = (120.0 + (side ? 0.05 : -0.05)) * M_PI / 180.0;
            memset(&c, 0, sizeof c);
            c.name = side ? "miter-limit-outside" : "miter-limit-inside";
            style(&c, 6, 0, 0, 2.0f);
            double ax = 12, ay = 40, bx = 34, by = 40;
            double cx = bx + 18 * cos(sgn * turn), cy = by + 18 * sin(sgn * turn);
            if (sgn < 0) { ay = by = 24; cy = by + 18 * sin(-turn); }
            seg(&c, MOVE, (float)ax, (float)ay, 0, 0, 0, 0);
            seg(&c, LINE, (float)bx, (float)by, 0, 0, 0, 0);
            seg(&c, LINE, (float)cx, (float)cy, 0, 0, 0, 0);
            fails += run_case(&c, (*idx)++);
        }
    return fails;
}

/* section 3: strip coverage of stroke outlines vs exact_fill */
enum { IC_W = 64, IC_SW = 128, IC_IMG = 96, IC_A8 = 100 };
static int inner_corner_case(const Pseg *segs, uint32_t n, float width, uint32_t join, const char *name,
                             const int (*corners)[2], int ncorners) {
    static uint8_t rec[IC_SW] __attribute__((aligned(16))), img[IC_IMG], a8[IC_W * IC_W];
    static uint8_t buf[1 << 22] __attribute__((aligned(16)));
    static double cov[IC_W * IC_W];
    static const int32_t clip[4] = {0, 0, IC_W, IC_W};
    PathRec pr = {segs, n, 0};
    StrokeStyle st = {width, join, 0, 4, 0.25f, 0, 0, 0, 0};
    StrokeWork w = {lines_buf, MAX_LINES, 0};
    if (stroke_expand(&w, &pr, &st) != E_OK) { printf("inner corners %s: stroke_expand failed\n", name); return 1; }
    if (image_init_packed(img, a8, IC_W, IC_W, IC_A8, sizeof a8) != 1) { printf("a8 image\n"); return 1; }
    strip_work_init(rec, buf, sizeof buf);
    if (strip_build(rec, lines_buf, w.count, 0, clip) != 0 || strip_fill_a8(rec, img) != 0) {
        printf("inner corners %s: strip_build failed\n", name);
        return 1;
    }
    exact_fill(lines_buf, w.count, cov, IC_W, IC_W, 0, 0);
    int fails = 0;
    for (int i = 0; i < IC_W * IC_W; i++) {
        double d = fabs(a8[i] - 255.0 * cov[i]);
        if (d > 1.5 && fails++ < 3)
            printf("inner corners %s w %g join %u: pixel (%d,%d) strip %u exact %.1f\n", name, width, join,
                   i % IC_W, i / IC_W, a8[i], 255.0 * cov[i]);
    }
    for (int k = 0; k < ncorners; k++) {
        int i = corners[k][1] * IC_W + corners[k][0];
        if (a8[i] != 191 && fails++ < 6)
            printf("inner corners %s w %g join %u: corner pixel (%d,%d) = %u, want 191 (0.75)\n", name, width, join,
                   corners[k][0], corners[k][1], a8[i]);
    }
    return fails != 0;
}

static int inner_corner_cases(void) {
    static const Pseg rect[5] = {{MOVE, 0, 1, 1, 0, 0, 0, 0}, {LINE, 0, 10, 1, 0, 0, 0, 0},
                                 {LINE, 0, 10, 10, 0, 0, 0, 0}, {LINE, 0, 1, 10, 0, 0, 0, 0},
                                 {CLOSE, 0, 0, 0, 0, 0, 0, 0}};
    static const Pseg big[5] = {{MOVE, 0, 8.5f, 6.25f, 0, 0, 0, 0}, {LINE, 0, 50.25f, 9, 0, 0, 0, 0},
                                {LINE, 0, 47, 52.5f, 0, 0, 0, 0}, {LINE, 0, 6, 49, 0, 0, 0, 0},
                                {CLOSE, 0, 0, 0, 0, 0, 0, 0}};
    static const Pseg zig[5] = {{MOVE, 0, 4, 20, 0, 0, 0, 0}, {LINE, 0, 20, 6.5f, 0, 0, 0, 0},
                                {LINE, 0, 34.25f, 40, 0, 0, 0, 0}, {LINE, 0, 50, 12, 0, 0, 0, 0},
                                {LINE, 0, 60, 58, 0, 0, 0, 0}};
    static const int rect_corners[4][2] = {{1, 1}, {9, 1}, {9, 9}, {1, 9}};
    static const float widths[3] = {1, 2.5f, 4};
    int fails = 0;
    for (uint32_t join = 0; join < 3; join++) {
        fails += inner_corner_case(rect, 5, 1, join, "rect 1px", rect_corners, 4);
        for (int k = 0; k < 3; k++) {
            fails += inner_corner_case(big, 5, widths[k], join, "quad", NULL, 0);
            fails += inner_corner_case(zig, 5, widths[k], join, "zigzag", NULL, 0);
        }
    }
    printf("stroke: inner corners: 21 outlines through strip_build within 1/255 of exact area, 1 px rect corners "
           "0.75\n");
    return fails;
}

static int error_cases(void) {
    int fails = 0;
    Pseg segs[3] = {{MOVE, 0, 10, 10, 0, 0, 0, 0}, {LINE, 0, 50, 50, 0, 0, 0, 0}, {LINE, 0, 10, 50, 0, 0, 0, 0}};
    PathRec pr = {segs, 3, 0};
    StrokeStyle st = {4, 0, 1, 4, 0.25f, 0, 0, 0, 0};
    float buf[4 * 4];
    StrokeWork w = {buf, 4, 0};
    if (stroke_expand(&w, &pr, &st) != E_BUDGET || w.count != 4) {
        printf("budget: expected E_BUDGET with 4 lines\n");
        fails++;
    }
    StrokeWork big = {lines_buf, MAX_LINES, 0};
    StrokeStyle bad = st;
    bad.width = NAN;
    if (stroke_expand(&big, &pr, &bad) != E_INVALID) { printf("NaN width accepted\n"); fails++; }
    bad = st;
    bad.tolerance = 0;
    if (stroke_expand(&big, &pr, &bad) != E_INVALID) { printf("zero tolerance accepted\n"); fails++; }
    bad = st;
    bad.join = 3;
    if (stroke_expand(&big, &pr, &bad) != E_INVALID) { printf("join 3 accepted\n"); fails++; }
    bad = st;
    bad.miter = 0.5f;
    if (stroke_expand(&big, &pr, &bad) != E_INVALID) { printf("miter limit < 1 accepted\n"); fails++; }
    float neg[2] = {3, -1};
    bad = st;
    bad.dash = neg;
    bad.dash_count = 2;
    if (stroke_expand(&big, &pr, &bad) != E_INVALID) { printf("negative dash accepted\n"); fails++; }
    Pseg nomove[1] = {{LINE, 0, 5, 5, 0, 0, 0, 0}};
    PathRec pr2 = {nomove, 1, 0};
    if (stroke_expand(&big, &pr2, &st) != E_INVALID) { printf("LINE without MOVE accepted\n"); fails++; }
    Pseg badverb[2] = {{MOVE, 0, 5, 5, 0, 0, 0, 0}, {9, 0, 5, 5, 0, 0, 0, 0}};
    PathRec pr3 = {badverb, 2, 0};
    if (stroke_expand(&big, &pr3, &st) != E_INVALID) { printf("verb 9 accepted\n"); fails++; }
    Pseg inf[2] = {{MOVE, 0, 5, 5, 0, 0, 0, 0}, {LINE, 0, INFINITY, 5, 0, 0, 0, 0}};
    PathRec pr4 = {inf, 2, 0};
    if (stroke_expand(&big, &pr4, &st) != E_INVALID) { printf("infinite point accepted\n"); fails++; }
    /* zero width strokes nothing */
    StrokeStyle zero = st;
    zero.width = 0;
    if (stroke_expand(&big, &pr, &zero) != E_OK || big.count != 0) { printf("zero width produced lines\n"); fails++; }
    return fails;
}

int main(int argc, char **argv) {
    int ncases = argc > 1 ? atoi(argv[1]) : 200;
    lines_buf = malloc(sizeof(float) * 4 * MAX_LINES);
    fine_buf = malloc(sizeof(float) * 4 * MAX_LINES);
    int fails = error_cases();
    fails += inner_corner_cases();
    int idx = 0;
    fails += special_cases(&idx);
    Case c;
    for (int i = 0; i < ncases; i++) {
        random_case(&c);
        fails += run_case(&c, idx++);
    }
    printf("stroke: %d cases, %d failures; max |stroke_expand - cairo| %d/255; %d pixels where cairo deviates from the "
           "definition, max |stroke_expand - definition| there %d/255; lines fine %llu coarse %llu\n",
           idx, fails, worst_edge, adjudicated, worst_definition, (unsigned long long)total_lines_fine,
           (unsigned long long)total_lines_coarse);
    return fails != 0;
}

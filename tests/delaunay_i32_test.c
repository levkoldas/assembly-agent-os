/* delaunay_i32: parts-contract determinism and exact Delaunay checks.
 *
 * Every case is triangulated serially with one part as the reference, then
 * with other part counts, in a seeded permutation of the parts and on 1..8
 * threads; points, triangle count and triangle bytes must be identical.
 * The reference output is checked independently: CCW triangles, reciprocal
 * edge-matched adjacency, every distinct point used exactly as the first
 * copy of its coordinate, triangle count 2d - b - 2 and summed area equal
 * to the hull area (from a separate monotone chain), and the empty-circle
 * property with an exact 256-bit incircle, against every point for small
 * and medium cases and edge by edge (local Delaunay) for the largest.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

typedef struct { int32_t x, y; } Pt;
typedef struct { uint32_t v[3]; int32_t n[3]; } Tri;

/* DL_SIZE and the caller fields of lib/geometry/delaunay_i32.inc. */
#define DL_SIZE 2296
typedef union {
    struct {
        PartsHeader h;
        Pt *points;
        uint64_t count;
        Tri *tris;
        uint64_t tricap;
        uint64_t seed;
        uint64_t tricount;
    } f;
    unsigned char bytes[DL_SIZE];
} DL;

extern int delaunay_i32_plan(void *ctx, uint32_t parts);
extern int delaunay_i32_part(void *ctx, uint32_t part, void *work);
extern int delaunay_i32_merge(void *ctx);

enum { DL_OK = 0, DL_EINVAL = 1, DL_ECAP = 2, DL_EDEGEN = 3 };

static int failures;

static void check(int ok, const char *what, const char *name)
{
    if (!ok) {
        printf("FAIL %s: %s\n", name, what);
        failures++;
    }
}

/* ---------------------------------------------------------------- exact */

static int orient(Pt a, Pt b, Pt c)
{
    __int128 v = (__int128)((int64_t)b.x - a.x) * ((int64_t)c.y - a.y) -
                 (__int128)((int64_t)b.y - a.y) * ((int64_t)c.x - a.x);
    return v > 0 ? 1 : v < 0 ? -1 : 0;
}

static __int128 cross2(Pt a, Pt b, Pt c)
{
    return (__int128)((int64_t)b.x - a.x) * ((int64_t)c.y - a.y) -
           (__int128)((int64_t)b.y - a.y) * ((int64_t)c.x - a.x);
}

typedef struct { uint64_t w[4]; } U256;

static U256 mul128(unsigned __int128 a, unsigned __int128 b)
{
    uint64_t a0 = (uint64_t)a, a1 = (uint64_t)(a >> 64);
    uint64_t b0 = (uint64_t)b, b1 = (uint64_t)(b >> 64);
    unsigned __int128 p00 = (unsigned __int128)a0 * b0;
    unsigned __int128 p01 = (unsigned __int128)a0 * b1;
    unsigned __int128 p10 = (unsigned __int128)a1 * b0;
    unsigned __int128 p11 = (unsigned __int128)a1 * b1;
    unsigned __int128 mid = (p00 >> 64) + (uint64_t)p01 + (uint64_t)p10;
    unsigned __int128 hi = (mid >> 64) + (p01 >> 64) + (p10 >> 64) +
                           (uint64_t)p11;
    U256 r = {{(uint64_t)p00, (uint64_t)mid, (uint64_t)hi,
               (uint64_t)((hi >> 64) + (p11 >> 64))}};
    return r;
}

static U256 add256(U256 a, U256 b)
{
    U256 r;
    unsigned carry = 0;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 s = (unsigned __int128)a.w[i] + b.w[i] + carry;
        r.w[i] = (uint64_t)s;
        carry = (unsigned)(s >> 64);
    }
    return r;
}

static U256 neg256(U256 a)
{
    U256 one = {{1, 0, 0, 0}};
    for (int i = 0; i < 4; i++)
        a.w[i] = ~a.w[i];
    return add256(a, one);
}

/* lift * cross as a signed 256-bit value; |lift| < 2^66, |cross| < 2^67. */
static U256 term(unsigned __int128 lift, __int128 cross, int negate)
{
    int neg = cross < 0;
    U256 m = mul128(lift, neg ? (unsigned __int128)-cross
                              : (unsigned __int128)cross);
    return neg != negate ? neg256(m) : m;
}

/* 1 when d is strictly inside the circle through the CCW triangle abc. */
static int incircle(Pt a, Pt b, Pt c, Pt d)
{
    int64_t adx = (int64_t)a.x - d.x, ady = (int64_t)a.y - d.y;
    int64_t bdx = (int64_t)b.x - d.x, bdy = (int64_t)b.y - d.y;
    int64_t cdx = (int64_t)c.x - d.x, cdy = (int64_t)c.y - d.y;
    unsigned __int128 al = (unsigned __int128)((__int128)adx * adx) +
                           (unsigned __int128)((__int128)ady * ady);
    unsigned __int128 bl = (unsigned __int128)((__int128)bdx * bdx) +
                           (unsigned __int128)((__int128)bdy * bdy);
    unsigned __int128 cl = (unsigned __int128)((__int128)cdx * cdx) +
                           (unsigned __int128)((__int128)cdy * cdy);
    __int128 cb = (__int128)bdx * cdy - (__int128)bdy * cdx;
    __int128 ac = (__int128)adx * cdy - (__int128)ady * cdx;
    __int128 ab = (__int128)adx * bdy - (__int128)ady * bdx;
    U256 s = add256(add256(term(al, cb, 0), term(bl, ac, 1)),
                    term(cl, ab, 0));
    if ((int64_t)s.w[3] < 0)
        return -1;
    return (s.w[0] | s.w[1] | s.w[2] | s.w[3]) ? 1 : 0;
}

/* ------------------------------------------------------------ reference */

static int pt_cmp(const void *pa, const void *pb)
{
    const Pt *a = pa, *b = pb;
    if (a->x != b->x)
        return a->x < b->x ? -1 : 1;
    return (a->y > b->y) - (a->y < b->y);
}

/* Strict hull of sorted distinct points (monotone chain), CCW. */
static uint32_t hull_of(const Pt *s, uint32_t d, Pt *h)
{
    uint32_t k = 0;
    for (uint32_t i = 0; i < d; i++) {
        while (k >= 2 && orient(h[k - 2], h[k - 1], s[i]) <= 0)
            k--;
        h[k++] = s[i];
    }
    for (uint32_t i = d - 1, t = k + 1; i-- > 0;) {
        while (k >= t && orient(h[k - 2], h[k - 1], s[i]) <= 0)
            k--;
        h[k++] = s[i];
    }
    return k - 1;
}

static int on_segment(Pt a, Pt b, Pt p)
{
    if (orient(a, b, p) != 0)
        return 0;
    return ((p.x >= a.x && p.x <= b.x) || (p.x >= b.x && p.x <= a.x)) &&
           ((p.y >= a.y && p.y <= b.y) || (p.y >= b.y && p.y <= a.y));
}

/* Independent checks of one successful triangulation. */
static void validate(const Pt *in, uint32_t n, const Pt *p, const Tri *t,
                     uint64_t count, int exhaustive, const char *name)
{
    char msg[160];
    Pt *s = malloc(n * sizeof *s);
    memcpy(s, in, n * sizeof *s);
    qsort(s, n, sizeof *s, pt_cmp);
    check(memcmp(s, p, n * sizeof *s) == 0, "points sorted in place", name);
    uint32_t d = 0;
    for (uint32_t i = 0; i < n; i++)
        if (i == 0 || pt_cmp(&s[i], &s[i - 1]))
            s[d++] = s[i];
    Pt *h = malloc((d + 1) * sizeof *h);
    uint32_t hn = hull_of(s, d, h);
    uint32_t b = 0;
    for (uint32_t i = 0; i < d; i++)
        for (uint32_t k = 0; k < hn; k++)
            if (on_segment(h[k], h[(k + 1) % hn], s[i])) {
                b++;
                break;
            }
    __int128 hull_area = 0;
    for (uint32_t k = 0; k < hn; k++)
        hull_area += cross2(h[0], h[k], h[(k + 1) % hn]);
    snprintf(msg, sizeof msg, "count %llu != 2*%u-%u-2",
             (unsigned long long)count, d, b);
    check(count == 2ull * d - b - 2, msg, name);

    uint8_t *used = calloc(n, 1);
    __int128 area = 0;
    uint64_t hull_edges = 0;
    int bad = 0;
    for (uint64_t i = 0; i < count && bad < 5; i++) {
        const Tri *a = &t[i];
        int ok = a->v[0] < n && a->v[1] < n && a->v[2] < n;
        if (!ok) {
            check(0, "vertex range", name);
            bad++;
            continue;
        }
        for (int e = 0; e < 3; e++)
            used[a->v[e]] = 1;
        if (orient(p[a->v[0]], p[a->v[1]], p[a->v[2]]) <= 0) {
            snprintf(msg, sizeof msg, "triangle %llu not CCW",
                     (unsigned long long)i);
            check(0, msg, name);
            bad++;
        }
        area += cross2(p[a->v[0]], p[a->v[1]], p[a->v[2]]);
        for (int e = 0; e < 3; e++) {
            int32_t nb = a->n[e];
            uint32_t u = a->v[(e + 1) % 3], w = a->v[(e + 2) % 3];
            if (nb == -1) {
                hull_edges++;
                continue;
            }
            int found = 0;
            if (nb >= 0 && (uint64_t)nb < count)
                for (int f = 0; f < 3; f++)
                    if (t[nb].v[(f + 1) % 3] == w &&
                        t[nb].v[(f + 2) % 3] == u && t[nb].n[f] == (int32_t)i)
                        found = 1;
            if (!found) {
                snprintf(msg, sizeof msg, "adjacency tri %llu edge %d",
                         (unsigned long long)i, e);
                check(0, msg, name);
                bad++;
            }
        }
    }
    check(area == hull_area, "area equals hull area", name);
    check(hull_edges == b, "boundary edges equal hull points", name);
    for (uint32_t q = 0; q < n; q++) {
        int first = q == 0 || pt_cmp(&p[q], &p[q - 1]);
        if (used[q] != first) {
            snprintf(msg, sizeof msg, "point %u used=%d first=%d", q,
                     used[q], first);
            check(0, msg, name);
            break;
        }
    }

    if (exhaustive) {
        for (uint64_t i = 0; i < count && bad < 5; i++)
            for (uint32_t q = 0; q < n; q++)
                if (incircle(p[t[i].v[0]], p[t[i].v[1]], p[t[i].v[2]],
                             p[q]) > 0) {
                    snprintf(msg, sizeof msg, "point %u inside tri %llu", q,
                             (unsigned long long)i);
                    check(0, msg, name);
                    bad++;
                    break;
                }
    } else {
        for (uint64_t i = 0; i < count && bad < 5; i++)
            for (int e = 0; e < 3; e++) {
                int32_t nb = t[i].n[e];
                if (nb < 0)
                    continue;
                for (int f = 0; f < 3; f++)
                    if (t[nb].n[f] == (int32_t)i &&
                        incircle(p[t[i].v[0]], p[t[i].v[1]], p[t[i].v[2]],
                                 p[t[nb].v[f]]) > 0) {
                        check(0, "illegal edge", name);
                        bad++;
                    }
            }
    }
    free(used);
    free(h);
    free(s);
}

/* ---------------------------------------------------------------- driver */

typedef struct {
    int status;
    uint64_t count;
    Pt *points;
    Tri *tris;
} Result;

static Result run(const Pt *in, uint32_t n, uint64_t cap, uint64_t seed,
                  uint32_t parts, int mode, unsigned threads, uint64_t hseed)
{
    Result r = {0, 0, malloc((n ? n : 1) * sizeof(Pt)),
                malloc((cap ? cap : 1) * sizeof(Tri))};
    memcpy(r.points, in, n * sizeof(Pt));
    memset(r.tris, 0xa5, (cap ? cap : 1) * sizeof(Tri));
    DL c;
    memset(&c, 0, sizeof c);
    c.f.points = r.points;
    c.f.count = n;
    c.f.tris = r.tris;
    c.f.tricap = cap;
    c.f.seed = seed;
    r.status = delaunay_i32_plan(&c, parts);
    if (r.status)
        return r;
    check(c.f.h.part_work == 0, "no part work", "plan");
    uint64_t bmax = n < 65536 ? n : 65536;
    check(c.f.h.shared_work ==
              33ull * n + 8 * (((uint64_t)n + 63) / 64) + 136 * bmax,
          "shared work size", "plan");
    void *shared = malloc(c.f.h.shared_work);
    c.f.h.shared = shared;
    r.status = parts_drive(&c, delaunay_i32_part, delaunay_i32_merge, mode,
                           threads, hseed);
    r.count = c.f.tricount;
    free(shared);
    return r;
}

static void release(Result *r)
{
    free(r->points);
    free(r->tris);
}

static int same(const Result *a, const Result *b, uint32_t n)
{
    return a->status == b->status && a->count == b->count &&
           memcmp(a->points, b->points, n * sizeof(Pt)) == 0 &&
           memcmp(a->tris, b->tris, a->count * sizeof(Tri)) == 0;
}

enum { SWEEP_LIGHT, SWEEP_FULL };

static void case_run(const Pt *in, uint32_t n, uint64_t seed, int sweep,
                     int exhaustive, const char *name)
{
    uint64_t cap = 2ull * n;
    Result ref = run(in, n, cap, seed, 1, PARTS_SERIAL, 1, 1);
    char msg[160];
    snprintf(msg, sizeof msg, "status %d", ref.status);
    check(ref.status == DL_OK, msg, name);
    if (ref.status == DL_OK)
        validate(in, n, ref.points, ref.tris, ref.count, exhaustive, name);

    static const uint32_t light_parts[] = {3, 64};
    static const uint32_t full_parts[] = {2, 3, 5, 8, 16, 64, 256, 1000};
    const uint32_t *plist = sweep == SWEEP_FULL ? full_parts : light_parts;
    unsigned pn = sweep == SWEEP_FULL ? 8 : 2;
    for (unsigned i = 0; i < pn; i++) {
        Result r = run(in, n, cap, seed, plist[i], PARTS_SERIAL, 1, 1);
        snprintf(msg, sizeof msg, "serial parts=%u differs", plist[i]);
        check(same(&ref, &r, n), msg, name);
        release(&r);
        r = run(in, n, cap, seed, plist[i], PARTS_PERMUTED, 1,
                0x1234 + plist[i]);
        snprintf(msg, sizeof msg, "permuted parts=%u differs", plist[i]);
        check(same(&ref, &r, n), msg, name);
        release(&r);
    }
    unsigned wmax = sweep == SWEEP_FULL ? 8 : 4;
    for (unsigned w = sweep == SWEEP_FULL ? 1 : 4; w <= wmax; w++) {
        uint32_t parts = sweep == SWEEP_FULL ? 8 * w : 7;
        Result r = run(in, n, cap, seed, parts, PARTS_THREADS, w, 77 + w);
        snprintf(msg, sizeof msg, "threads W=%u parts=%u differs", w, parts);
        check(same(&ref, &r, n), msg, name);
        release(&r);
    }
    release(&ref);
}

static uint64_t rng_state = 0x243f6a8885a308d3ULL;

static uint32_t next_random(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)rng_state;
}

static void fill_points(Pt *p, uint32_t n, int32_t span, int unique)
{
    p[0] = (Pt){0, 0};
    p[1] = (Pt){span, 0};
    p[2] = (Pt){0, span};
    for (uint32_t i = 3; i < n; i++) {
        Pt q;
        int again;
        do {
            again = 0;
            q = (Pt){(int32_t)(next_random() % (uint32_t)(span + 1)),
                     (int32_t)(next_random() % (uint32_t)(span + 1))};
            if (unique)
                for (uint32_t k = 0; k < i; k++)
                    if (p[k].x == q.x && p[k].y == q.y) {
                        again = 1;
                        break;
                    }
        } while (again);
        p[i] = q;
    }
}

static void shuffle(Pt *p, uint32_t n)
{
    for (uint32_t i = n; i > 1; i--) {
        uint32_t j = next_random() % i;
        Pt t = p[i - 1];
        p[i - 1] = p[j];
        p[j] = t;
    }
}

static void expect_status(const Pt *in, uint32_t n, uint64_t cap,
                          int expect, const char *name)
{
    for (uint32_t parts = 1; parts <= 8; parts += 7) {
        Result r = run(in, n, cap, 5, parts, PARTS_THREADS, 4, 9);
        char msg[96];
        snprintf(msg, sizeof msg, "parts=%u status %d expected %d", parts,
                 r.status, expect);
        check(r.status == expect, msg, name);
        release(&r);
    }
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

int main(void)
{
    Pt square[] = {{0, 0}, {2, 0}, {2, 2}, {0, 2}};
    case_run(square, 4, 1, SWEEP_LIGHT, 1, "square");
    Pt pent[] = {{0, 0}, {4, 0}, {5, 3}, {2, 5}, {-1, 3}};
    case_run(pent, 5, 1, SWEEP_LIGHT, 1, "pentagon");
    Pt tri[] = {{0, 0}, {4, 0}, {0, 4}, {1, 1}};
    case_run(tri, 4, 1, SWEEP_LIGHT, 1, "triangle-interior");
    Pt diag[] = {{0, 0}, {2, 0}, {2, 2}, {0, 2}, {1, 1}};
    case_run(diag, 5, 1, SWEEP_LIGHT, 1, "square-centre");
    Pt grid3[] = {{0, 0}, {1, 0}, {2, 0}, {0, 1}, {1, 1},
                  {2, 1}, {0, 2}, {1, 2}, {2, 2}};
    case_run(grid3, 9, 1, SWEEP_LIGHT, 1, "grid-3x3");
    Pt triple[] = {{5, 5}, {0, 0}, {9, 1}, {5, 5}, {0, 0}, {9, 1},
                   {0, 0}, {9, 1}, {5, 5}};
    case_run(triple, 9, 3, SWEEP_LIGHT, 1, "three-points-repeated");

    for (int t = 0; t < 200; t++) {
        uint32_t n = 3 + next_random() % 16;
        Pt p[19];
        fill_points(p, n, 10, 1);
        case_run(p, n, t, SWEEP_LIGHT, 1, "random-small");
    }
    for (int t = 0; t < 100; t++) {
        uint32_t n = 3 + next_random() % 40;
        Pt p[43];
        fill_points(p, n, 6, 0);
        case_run(p, n, t, SWEEP_LIGHT, 1, "random-dup");
    }
    for (int t = 0; t < 6; t++) {
        uint32_t n = 50 + (uint32_t)t * 150;
        Pt *p = malloc(n * sizeof *p);
        fill_points(p, n, 1000, 1);
        case_run(p, n, t, SWEEP_LIGHT, 1, "random-medium");
        free(p);
    }

    /* Grid: every unit square is cocircular, rows and columns collinear. */
    {
        uint32_t k = 40, n = k * k;
        Pt *p = malloc(n * sizeof *p);
        for (uint32_t i = 0; i < n; i++)
            p[i] = (Pt){(int32_t)(i % k) * 3 - 50, (int32_t)(i / k) * 3 + 7};
        shuffle(p, n);
        case_run(p, n, 11, SWEEP_FULL, 1, "grid-40x40");
        free(p);
    }
    /* All 180 lattice points of x^2 + y^2 = 5525^2 plus the centre and
       interior lattice points: massive cocircularity. */
    {
        int64_t r = 5525;
        Pt *p = malloc(400 * sizeof *p);
        uint32_t n = 0;
        for (int64_t x = -r; x <= r; x++) {
            int64_t y2 = r * r - x * x, y = 0;
            while ((y + 1) * (y + 1) <= y2)
                y++;
            if (y * y == y2) {
                p[n++] = (Pt){(int32_t)x, (int32_t)y};
                if (y)
                    p[n++] = (Pt){(int32_t)x, (int32_t)-y};
            }
        }
        check(n == 180, "circle lattice count", "circle");
        p[n++] = (Pt){0, 0};
        for (int i = 0; i < 60; i++)
            p[n++] = (Pt){(int32_t)(next_random() % 4001) - 2000,
                          (int32_t)(next_random() % 4001) - 2000};
        shuffle(p, n);
        case_run(p, n, 5, SWEEP_FULL, 1, "circle-5525");
        case_run(p, 181, 6, SWEEP_LIGHT, 1, "circle-only");
        free(p);
    }
    /* Square boundary with every lattice point on its edges: collinear
       hull points inserted on hull edges, plus interior points. */
    {
        Pt *p = malloc(600 * sizeof *p);
        uint32_t n = 0;
        for (int32_t i = 0; i < 100; i++) {
            p[n++] = (Pt){i, 0};
            p[n++] = (Pt){100, i};
            p[n++] = (Pt){100 - i, 100};
            p[n++] = (Pt){0, 100 - i};
        }
        for (int i = 0; i < 150; i++)
            p[n++] = (Pt){1 + (int32_t)(next_random() % 99),
                          1 + (int32_t)(next_random() % 99)};
        shuffle(p, n);
        case_run(p, n, 8, SWEEP_FULL, 1, "square-boundary");
        free(p);
    }
    /* Convex position: everything is hull (Chew phase only). */
    {
        uint32_t n = 801;
        Pt *p = malloc(n * sizeof *p);
        for (uint32_t i = 0; i < n; i++) {
            int32_t x = (int32_t)i - 400;
            p[i] = (Pt){x, x * x};
        }
        shuffle(p, n);
        case_run(p, n, 2, SWEEP_LIGHT, 1, "parabola");
        free(p);
    }
    /* Extreme coordinates exercise the full predicate range. */
    {
        uint32_t n = 300;
        Pt *p = malloc(n * sizeof *p);
        p[0] = (Pt){INT32_MIN, INT32_MIN};
        p[1] = (Pt){INT32_MAX, INT32_MIN};
        p[2] = (Pt){INT32_MAX, INT32_MAX};
        p[3] = (Pt){INT32_MIN, INT32_MAX};
        p[4] = (Pt){0, 0};
        p[5] = (Pt){INT32_MIN, 0};
        for (uint32_t i = 6; i < n; i++)
            p[i] = (Pt){(int32_t)next_random(), (int32_t)next_random()};
        case_run(p, n, 4, SWEEP_LIGHT, 1, "extreme");
        free(p);
    }
    /* Heavy duplicates of a small lattice. */
    {
        uint32_t n = 2000;
        Pt *p = malloc(n * sizeof *p);
        for (uint32_t i = 0; i < n; i++)
            p[i] = (Pt){(int32_t)(next_random() % 9),
                        (int32_t)(next_random() % 9)};
        p[0] = (Pt){0, 0};
        p[1] = (Pt){8, 8};
        p[2] = (Pt){0, 8};
        case_run(p, n, 9, SWEEP_FULL, 1, "duplicates");
        free(p);
    }
    /* Random, all-point check, full schedule sweep. */
    {
        uint32_t n = 3000;
        Pt *p = malloc(n * sizeof *p);
        for (uint32_t i = 0; i < n; i++)
            p[i] = (Pt){(int32_t)(next_random() % 200001) - 100000,
                        (int32_t)(next_random() % 200001) - 100000};
        case_run(p, n, 12, SWEEP_FULL, 1, "random-3000");
        free(p);
    }

    /* Degenerate and failing inputs. */
    {
        Pt col[] = {{0, 0}, {1, 1}, {2, 2}, {3, 3}, {2, 2}};
        expect_status(col, 5, 16, DL_EDEGEN, "collinear");
        Pt two[] = {{0, 0}, {5, 1}, {0, 0}, {5, 1}};
        expect_status(two, 4, 16, DL_EDEGEN, "two-distinct");
        Pt hull6[] = {{0, 0}, {4, 0}, {6, 3}, {4, 6}, {0, 6}, {-2, 3}};
        expect_status(hull6, 6, 3, DL_ECAP, "capacity-hull");
        expect_status(diag, 5, 3, DL_ECAP, "capacity-interior");
        Result r = run(diag, 5, 4, 1, 1, PARTS_SERIAL, 1, 1);
        check(r.status == DL_OK && r.count == 4, "exact capacity", "cap");
        release(&r);
        DL c;
        memset(&c, 0, sizeof c);
        check(delaunay_i32_plan(NULL, 1) == DL_EINVAL, "null ctx", "plan");
        c.f.points = square;
        c.f.count = 4;
        c.f.tris = (Tri *)square;
        c.f.tricap = 4;
        check(delaunay_i32_plan(&c, 0) == DL_EINVAL, "zero parts", "plan");
        c.f.count = 2;
        check(delaunay_i32_plan(&c, 1) == DL_EINVAL, "count 2", "plan");
        c.f.count = 4;
        c.f.points = NULL;
        check(delaunay_i32_plan(&c, 1) == DL_EINVAL, "null points", "plan");
        c.f.points = square;
        c.f.tris = NULL;
        check(delaunay_i32_plan(&c, 1) == DL_EINVAL, "null tris", "plan");
        c.f.tris = (Tri *)square;
        c.f.count = 0x40000000;
        check(delaunay_i32_plan(&c, 1) == DL_EINVAL, "count limit", "plan");
    }

    /* Large random case: local Delaunay check, identical output and
       timing on one and eight threads. */
    {
        uint32_t n = 200000;
        Pt *p = malloc(n * sizeof *p);
        for (uint32_t i = 0; i < n; i++)
            p[i] = (Pt){(int32_t)(next_random() % 2000001) - 1000000,
                        (int32_t)(next_random() % 2000001) - 1000000};
        uint64_t cap = 2ull * n;
        double t0 = now();
        Result ref = run(p, n, cap, 21, 1, PARTS_SERIAL, 1, 1);
        double t1 = now();
        check(ref.status == DL_OK, "status", "random-200k");
        if (ref.status == DL_OK)
            validate(p, n, ref.points, ref.tris, ref.count, 0,
                     "random-200k");
        double tw[9] = {0};
        for (unsigned w = 1; w <= 8; w += 7) {
            double s = now();
            Result r = run(p, n, cap, 21, 64, PARTS_THREADS, w, 5 + w);
            tw[w] = now() - s;
            char msg[64];
            snprintf(msg, sizeof msg, "threads W=%u differs", w);
            check(same(&ref, &r, n), msg, "random-200k");
            release(&r);
        }
        printf("random-200k: 1 part %.3f s; 64 parts W=1 %.3f s, W=8 %.3f s "
               "(W1/W8 %.2fx)\n", t1 - t0, tw[1], tw[8], tw[1] / tw[8]);
        release(&ref);
        free(p);
    }

    printf("delaunay_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

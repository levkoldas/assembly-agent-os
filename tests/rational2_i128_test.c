#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { __int128 x, y, den; } HPoint;
typedef struct { int32_t x, y; } P2;
typedef struct { int32_t ax, ay, bx, by, cx, cy, dx, dy; } Seg;

extern void hpoint_from_i32(HPoint *, P2 *);
extern int32_t hpoint_cmp_x(const HPoint *, const HPoint *);
extern int32_t hpoint_cmp_y(const HPoint *, const HPoint *);
extern int32_t hpoint_cmp_xy(const HPoint *, const HPoint *);
extern int32_t segment_intersection_i32(HPoint *, const Seg *, int32_t *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static int ref_seg(const Seg *s, HPoint *out)
{
    __int128 rx = (__int128)s->bx - s->ax, ry = (__int128)s->by - s->ay;
    __int128 sx = (__int128)s->dx - s->cx, sy = (__int128)s->dy - s->cy;
    __int128 qx = (__int128)s->cx - s->ax, qy = (__int128)s->cy - s->ay;
    if (!rx && !ry) return 3;
    if (!sx && !sy) return 3;
    __int128 den = rx * sy - ry * sx;
    if (!den) {
        __int128 cr = qx * ry - qy * rx;
        return cr ? 0 : 2;
    }
    __int128 tn = qx * sy - qy * sx;
    __int128 un = qx * ry - qy * rx;
    if (den < 0) { den = -den; tn = -tn; un = -un; }
    if (tn < 0 || tn > den || un < 0 || un > den) return 0;
    out->x = (__int128)s->ax * den + rx * tn;
    out->y = (__int128)s->ay * den + ry * tn;
    out->den = den;
    return 1;
}

static int ref_cmp(__int128 a, __int128 ad, __int128 b, __int128 bd)
{
    __int128 l = a * bd, r = b * ad;
    return l < r ? -1 : l > r ? 1 : 0;
}

int main(void)
{
    P2 p = {-7, 13};
    HPoint h;
    hpoint_from_i32(&h, &p);
    check(h.x == -7 && h.y == 13 && h.den == 1, "from i32");

    HPoint a = {1, 2, 2}, b = {2, 4, 4}, c = {-1, 2, 2}, d = {1, 2, 1};
    check(hpoint_cmp_x(&a, &b) == 0, "scaled equal x");
    check(hpoint_cmp_y(&a, &b) == 0, "scaled equal y");
    check(hpoint_cmp_xy(&a, &b) == 0, "scaled equal xy");
    check(hpoint_cmp_x(&c, &a) < 0, "negative x");
    check(hpoint_cmp_x(&d, &a) > 0, "larger denominator x");
    check(hpoint_cmp_y(&a, &d) < 0, "y compare");
    check(hpoint_cmp_xy(&a, &d) < 0, "xy lexicographic x first");

    uint64_t rng = 0x243f6a8885a308d3ULL;
    for (int t = 0; t < 50000; t++) {
        HPoint x, y;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        x.x = (int64_t)rng >> 2;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        x.y = (int64_t)rng >> 2;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        x.den = (int64_t)(rng | 1) >> 2;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        y.x = (int64_t)rng >> 2;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        y.y = (int64_t)rng >> 2;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        y.den = (int64_t)(rng | 1) >> 2;
        if (x.den < 0) x.den = -x.den;
        if (y.den < 0) y.den = -y.den;
        if (x.den == 0) x.den = 1;
        if (y.den == 0) y.den = 1;
        check(hpoint_cmp_x(&x, &y) ==
                  ref_cmp(x.x, x.den, y.x, y.den), "random x");
        check(hpoint_cmp_y(&x, &y) ==
                  ref_cmp(x.y, x.den, y.y, y.den), "random y");
        int cx = hpoint_cmp_x(&x, &y);
        int expect = cx ? cx : ref_cmp(x.y, x.den, y.y, y.den);
        check(hpoint_cmp_xy(&x, &y) == expect, "random xy");
    }

    Seg sg = {0, 0, 10, 10, 0, 10, 10, 0};
    HPoint hit;
    int32_t st;
    check(segment_intersection_i32(&hit, &sg, &st) == 0, "seg status");
    check(st == 1 && hit.x == 1000 && hit.y == 1000 && hit.den == 200,
          "seg crossing");

    Seg touch = {0, 0, 10, 0, 10, 0, 10, 10};
    check(segment_intersection_i32(&hit, &touch, &st) == 0 && st == 1,
          "seg endpoint");
    Seg disjoint = {0, 0, 1, 0, 2, 1, 3, 1};
    check(segment_intersection_i32(&hit, &disjoint, &st) == 0 && st == 0,
          "seg disjoint");
    Seg parallel = {0, 0, 10, 0, 0, 1, 10, 1};
    check(segment_intersection_i32(&hit, &parallel, &st) == 0 && st == 0,
          "seg parallel");
    Seg collinear = {0, 0, 10, 0, 5, 0, 15, 0};
    check(segment_intersection_i32(&hit, &collinear, &st) == 0 && st == 2,
          "seg collinear");
    Seg degenerate = {1, 1, 1, 1, 0, 0, 2, 2};
    check(segment_intersection_i32(&hit, &degenerate, &st) == 0 && st == 3,
          "seg degenerate");
    check(segment_intersection_i32(NULL, &sg, &st) == 1, "seg null out");
    check(segment_intersection_i32(&hit, NULL, &st) == 1, "seg null input");

    for (int t = 0; t < 30000; t++) {
        Seg r;
        int32_t *v = (int32_t *)&r;
        for (int i = 0; i < 8; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            v[i] = (int32_t)(rng % 21) - 10;
        }
        HPoint want = {0}, got = {0};
        int32_t rst = ref_seg(&r, &want);
        int32_t gst = 99;
        check(segment_intersection_i32(&got, &r, &gst) == 0,
              "random seg status");
        check(gst == rst, "random seg kind");
        if (rst == 1)
            check(got.x == want.x && got.y == want.y &&
                      got.den == want.den,
                  "random seg point");
    }

    printf("rational2_i128: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

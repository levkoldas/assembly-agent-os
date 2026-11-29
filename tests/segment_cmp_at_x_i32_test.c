#include <stdint.h>
#include <stdio.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } Pt;
extern int segment_cmp_at_x_i32(const Seg *, const Seg *, const Pt *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0xa0761d6478bd642full;
static uint64_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}

static void height(const Seg *s, __int128 D, __int128 X, __int128 *num, __int128 *den) {
    __int128 dx = (__int128)s->x1 - s->x0;
    __int128 dy = (__int128)s->y1 - s->y0;
    __int128 n = (__int128)s->y0 * dx * D + dy * (X - (__int128)s->x0 * D);
    __int128 d = dx * D;
    if (d < 0) { n = -n; d = -d; }
    *num = n;
    *den = d;
}

int main(void) {
    /* Full i32 range, integer x: no intermediate overflows __int128. */
    for (int t = 0; t < 100000; t++) {
        Seg a = {(int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd()};
        Seg b = {(int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd()};
        if (a.x0 == a.x1) a.x1 ^= 1;
        if (b.x0 == b.x1) b.x1 ^= 1;
        Pt p = {(int32_t)rnd(), 0, 1};
        __int128 na, da, nb, db;
        height(&a, 1, p.x, &na, &da);
        height(&b, 1, p.x, &nb, &db);
        __int128 lhs = na * db, rhs = nb * da;
        int want = lhs < rhs ? -1 : lhs > rhs ? 1 : 0;
        int got = segment_cmp_at_x_i32(&a, &b, &p);
        CHECK(got == want, "full-range order");
    }

    /* Rational x with moderate coordinates exercises non-unit denominators. */
    for (int t = 0; t < 100000; t++) {
        Seg a = {(int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000,
                 (int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000};
        Seg b = {(int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000,
                 (int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000};
        if (a.x0 == a.x1) a.x1 ^= 1;
        if (b.x0 == b.x1) b.x1 ^= 1;
        __int128 D = (__int128)(rnd() % 1000) + 1;
        Pt p = {(int32_t)(rnd() % 4001) - 2000, 0, D};
        __int128 na, da, nb, db;
        height(&a, D, p.x, &na, &da);
        height(&b, D, p.x, &nb, &db);
        __int128 lhs = na * db, rhs = nb * da;
        int want = lhs < rhs ? -1 : lhs > rhs ? 1 : 0;
        int got = segment_cmp_at_x_i32(&a, &b, &p);
        CHECK(got == want, "rational order");
    }

    {
        Seg a = {0, 0, 10, 10}, b = {0, 5, 10, 15};
        Pt p = {5, 0, 1};
        CHECK(segment_cmp_at_x_i32(&a, &a, &p) == 0, "same line");
        CHECK(segment_cmp_at_x_i32(&a, &b, &p) == -1, "below");
        CHECK(segment_cmp_at_x_i32(&b, &a, &p) == 1, "above");
        /* a is y=x, b is y=x+5: a is below at x=1/2. */
        p.x = 1; p.den = 2;
        CHECK(segment_cmp_at_x_i32(&a, &b, &p) == -1, "rational below");
        p.den = 0;
        CHECK(segment_cmp_at_x_i32(&a, &b, &p) == 3, "zero denominator");
        p.den = -1;
        CHECK(segment_cmp_at_x_i32(&a, &b, &p) == 3, "negative denominator");
    }
    {
        Seg v = {5, 0, 5, 10}, h = {0, 0, 10, 10};
        Pt p = {5, 0, 1};
        CHECK(segment_cmp_at_x_i32(&v, &h, &p) == 2, "vertical left");
        CHECK(segment_cmp_at_x_i32(&h, &v, &p) == 2, "vertical right");
        CHECK(segment_cmp_at_x_i32(NULL, &h, &p) == 3, "null a");
        CHECK(segment_cmp_at_x_i32(&h, NULL, &p) == 3, "null b");
        CHECK(segment_cmp_at_x_i32(&h, &v, NULL) == 3, "null x");
    }

    printf("segment_cmp_at_x_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

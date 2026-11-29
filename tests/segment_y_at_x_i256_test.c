#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } Pt;
typedef struct { int64_t v[4]; } I256;

extern uint32_t segment_y_at_x_i256(I256 out[2], const Seg *s, const Pt *p);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0xd1b54a32d192ed03ull;
static uint64_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}

static void set_i128_i256(I256 *o, __int128 v) {
    o->v[0] = (int64_t)v;
    o->v[1] = (int64_t)(v >> 64);
    o->v[2] = v < 0 ? -1 : 0;
    o->v[3] = v < 0 ? -1 : 0;
}

static int eq256(const I256 *a, const I256 *b) {
    return !memcmp(a, b, sizeof(*a));
}

int main(void) {
    CHECK(sizeof(I256) == 32, "layout");

    for (int t = 0; t < 200000; t++) {
        Seg s = {
            (int32_t)rnd(), (int32_t)rnd(),
            (int32_t)rnd(), (int32_t)rnd()
        };
        if (s.x0 == s.x1) s.x1 ^= 1;
        __int128 D = (__int128)(rnd() & 0x7fffffff) + 1;
        __int128 X = (int32_t)rnd();
        Pt p = { X, 0, D };

        __int128 dx = (__int128)s.x1 - s.x0;
        __int128 dy = (__int128)s.y1 - s.y0;
        __int128 num = (__int128)s.y0 * dx * D + dy * (X - (__int128)s.x0 * D);
        __int128 den = dx * D;
        if (den < 0) { num = -num; den = -den; }

        I256 out[2], want[2];
        uint32_t st = segment_y_at_x_i256(out, &s, &p);
        set_i128_i256(&want[0], num);
        set_i128_i256(&want[1], den);
        CHECK(st == 0, "status");
        CHECK(eq256(&out[0], &want[0]), "numerator");
        CHECK(eq256(&out[1], &want[1]), "denominator");
    }

    {
        Seg s = {0, 0, 0, 10};
        Pt p = {1, 0, 1};
        I256 out[2];
        CHECK(segment_y_at_x_i256(out, &s, &p) == 2, "vertical");
    }
    {
        Seg s = {0, 0, 10, 10};
        Pt p = {1, 0, 0};
        I256 out[2];
        CHECK(segment_y_at_x_i256(out, &s, &p) == 1, "zero den");
        p.den = -1;
        CHECK(segment_y_at_x_i256(out, &s, &p) == 1, "negative den");
        CHECK(segment_y_at_x_i256(out, NULL, &p) == 1, "null segment");
        CHECK(segment_y_at_x_i256(NULL, &s, &p) == 1, "null out");
        CHECK(segment_y_at_x_i256(out, &s, NULL) == 1, "null x");
    }
    {
        /* Variant forms of the same rational height: y = 1/2 at x = 3/2. */
        Seg s = {0, 0, 4, 2};
        Pt p = {3, 0, 2};
        I256 out[2];
        CHECK(segment_y_at_x_i256(out, &s, &p) == 0, "rational status");
        /* Height at x=3/2 is 3/4: numerator 6, denominator 8. */
        CHECK(out[0].v[0] == 6 && out[0].v[1] == 0, "rational numerator");
        CHECK(out[1].v[0] == 8 && out[1].v[1] == 0, "rational denominator");
    }

    printf("segment_y_at_x_i256: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct {
    uint32_t a, b, status, reserved;
    __int128 px, py, pden;
} Rec;
typedef struct { const Seg *segments; uint64_t count; Rec *out; uint64_t capacity; uint64_t result; } PWI;

extern uint32_t pairwise_segment_intersections(PWI *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0xe7037ed1a0b428dbull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static __int128 orient(int32_t ax, int32_t ay, int32_t bx, int32_t by, int32_t cx, int32_t cy) {
    return ((__int128)bx - ax) * ((__int128)cy - ay) - ((__int128)by - ay) * ((__int128)cx - ax);
}
static int on_seg(int32_t ax, int32_t ay, int32_t bx, int32_t by, int32_t px, int32_t py) {
    return px >= (ax < bx ? ax : bx) && px <= (ax > bx ? ax : bx) &&
           py >= (ay < by ? ay : by) && py <= (ay > by ? ay : by);
}
static int sign(__int128 v) { return v < 0 ? -1 : v > 0 ? 1 : 0; }

static int ref_status(const Seg *s, const Seg *t) {
    int o1 = sign(orient(s->x0, s->y0, s->x1, s->y1, t->x0, t->y0));
    int o2 = sign(orient(s->x0, s->y0, s->x1, s->y1, t->x1, t->y1));
    int o3 = sign(orient(t->x0, t->y0, t->x1, t->y1, s->x0, s->y0));
    int o4 = sign(orient(t->x0, t->y0, t->x1, t->y1, s->x1, s->y1));
    if (o1 == 0 && o2 == 0 && o3 == 0 && o4 == 0) {
        int overlap = (on_seg(s->x0, s->y0, s->x1, s->y1, t->x0, t->y0) ||
                       on_seg(s->x0, s->y0, s->x1, s->y1, t->x1, t->y1) ||
                       on_seg(t->x0, t->y0, t->x1, t->y1, s->x0, s->y0) ||
                       on_seg(t->x0, t->y0, t->x1, t->y1, s->x1, s->y1));
        return overlap ? 2 : 0;
    }
    if ((o1 > 0 && o2 < 0) || (o1 < 0 && o2 > 0)) {
        if ((o3 > 0 && o4 < 0) || (o3 < 0 && o4 > 0)) return 1;
    }
    if (o1 == 0 && on_seg(s->x0, s->y0, s->x1, s->y1, t->x0, t->y0)) return 1;
    if (o2 == 0 && on_seg(s->x0, s->y0, s->x1, s->y1, t->x1, t->y1)) return 1;
    if (o3 == 0 && on_seg(t->x0, t->y0, t->x1, t->y1, s->x0, s->y0)) return 1;
    if (o4 == 0 && on_seg(t->x0, t->y0, t->x1, t->y1, s->x1, s->y1)) return 1;
    return 0;
}

static void check_point(const Seg *s, const Rec *r) {
    CHECK(r->pden > 0, "positive point denominator");
    __int128 den = r->pden, x = r->px, y = r->py;
    __int128 ex = x - (__int128)s->x0 * den;
    __int128 ey = y - (__int128)s->y0 * den;
    __int128 dx = (__int128)s->x1 - s->x0;
    __int128 dy = (__int128)s->y1 - s->y0;
    CHECK(ex * dy - ey * dx == 0, "point on segment");
    int32_t lo = s->x0 < s->x1 ? s->x0 : s->x1;
    int32_t hi = s->x0 > s->x1 ? s->x0 : s->x1;
    CHECK(x >= (__int128)lo * den && x <= (__int128)hi * den, "point x bounds");
    lo = s->y0 < s->y1 ? s->y0 : s->y1;
    hi = s->y0 > s->y1 ? s->y0 : s->y1;
    CHECK(y >= (__int128)lo * den && y <= (__int128)hi * den, "point y bounds");
}

static void run_case(Seg *segs, int n) {
    Rec out[4096];
    PWI c = {segs, (uint64_t)n, out, 4096, 0};
    uint32_t st = pairwise_segment_intersections(&c);
    CHECK(st == 0, "enumeration status");
    uint64_t k = 0;
    for (int i = 0; i < n; i++) {
        for (int j = i + 1; j < n; j++) {
            int want = ref_status(&segs[i], &segs[j]);
            if (!want) continue;
            CHECK(k < c.result, "result count");
            if (k >= c.result) return;
            CHECK(out[k].a == (uint32_t)i && out[k].b == (uint32_t)j, "pair order");
            CHECK(out[k].status == (uint32_t)want, "pair status");
            if (want == 1) {
                check_point(&segs[i], &out[k]);
                check_point(&segs[j], &out[k]);
            }
            k++;
        }
    }
    CHECK(k == c.result, "result count exact");
}

int main(void) {
    for (int t = 0; t < 400; t++) {
        Seg segs[16];
        for (int i = 0; i < 16; i++) {
            segs[i] = (Seg){(int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100,
                            (int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100};
        }
        run_case(segs, 16);
    }

    /* Full i32 range: compare pair/status sets only. */
    for (int t = 0; t < 60; t++) {
        Seg segs[24];
        for (int i = 0; i < 24; i++) {
            segs[i] = (Seg){(int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd()};
        }
        Rec out[1024];
        PWI c = {segs, 24, out, 1024, 0};
        CHECK(pairwise_segment_intersections(&c) == 0, "full-range status");
        uint64_t k = 0;
        for (int i = 0; i < 24; i++) {
            for (int j = i + 1; j < 24; j++) {
                int want = ref_status(&segs[i], &segs[j]);
                if (!want) continue;
                CHECK(k < c.result && out[k].a == (uint32_t)i && out[k].b == (uint32_t)j &&
                      out[k].status == (uint32_t)want, "full-range pair");
                k++;
            }
        }
        CHECK(k == c.result, "full-range count");
    }

    {
        Seg segs[4] = {{0, 0, 10, 10}, {0, 10, 10, 0}, {0, 0, 5, 5}, {20, 20, 30, 30}};
        Rec out[2];
        PWI c = {segs, 4, out, 2, 0};
        CHECK(pairwise_segment_intersections(&c) == 1, "full result");
        CHECK(c.result == 2, "partial count");
        CHECK(out[0].a == 0 && out[0].b == 1 && out[0].status == 1, "first record");
        CHECK(out[1].a == 0 && out[1].b == 2 && out[1].status == 2, "collinear record");
        CHECK(out[1].px == 0 && out[1].py == 0 && out[1].pden == 0, "collinear point zero");
    }
    {
        Seg s = {0, 0, 10, 10};
        Rec out[1];
        PWI c = {&s, 1, out, 1, 0};
        CHECK(pairwise_segment_intersections(&c) == 0 && c.result == 0, "single segment");
        c.count = 0;
        CHECK(pairwise_segment_intersections(&c) == 0 && c.result == 0, "empty");
        c.count = 1;
        CHECK(pairwise_segment_intersections(NULL) == 3, "null context");
        c.segments = NULL;
        CHECK(pairwise_segment_intersections(&c) == 3, "null segments");
        c.segments = &s;
        c.out = NULL;
        CHECK(pairwise_segment_intersections(&c) == 3, "null output");
        c.out = out;
        c.capacity = 0;
        CHECK(pairwise_segment_intersections(&c) == 3, "zero capacity");
        c.capacity = 1;
        c.count = 0x100000000ull;
        CHECK(pairwise_segment_intersections(&c) == 3, "oversized count");
    }

    printf("pairwise_segment_intersections: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

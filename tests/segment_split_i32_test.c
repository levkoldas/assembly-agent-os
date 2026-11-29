#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } HP;
typedef struct { uint32_t a, b, status, reserved; HP p; } Rec;
typedef struct { uint32_t seg, piece, reserved; HP start, end; } Piece;
typedef struct { const Seg *segments; uint64_t count; const Rec *ints; uint64_t intcount; Piece *out; uint64_t outcap, outcount; } SPL;
typedef struct { const Seg *segments; uint64_t count; Rec *out; uint64_t capacity; uint64_t result; } PWI;

extern uint32_t segment_split_at_intersections(SPL *);
extern uint32_t pairwise_segment_intersections(PWI *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0x13198a2e03707344ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static int cmp_hp(HP a, HP b) {
    __int128 l = a.x * b.den, r = b.x * a.den;
    if (l != r) return l < r ? -1 : 1;
    l = a.y * b.den; r = b.y * a.den;
    return l < r ? -1 : l > r;
}
static HP endpoint(int32_t x, int32_t y) { HP p = {x, y, 1}; return p; }
static int eq_hp(HP a, HP b) { return cmp_hp(a, b) == 0; }

static void run_case(Seg *segs, uint32_t n) {
    Rec ints[1024];
    PWI pwi = {segs, n, ints, 1024, 0};
    CHECK(pairwise_segment_intersections(&pwi) == 0, "reference");

    Piece out[2048];
    SPL spl = {segs, n, ints, pwi.result, out, 2048, 0};
    CHECK(segment_split_at_intersections(&spl) == 0, "split");

    for (uint32_t i = 0; i < n; i++) {
        HP a = endpoint(segs[i].x0, segs[i].y0), b = endpoint(segs[i].x1, segs[i].y1);
        if (cmp_hp(a, b) > 0) { HP t = a; a = b; b = t; }
        if (eq_hp(a, b)) continue;

        uint64_t first = 0, count = 0;
        for (uint64_t k = 0; k < spl.outcount; k++) if (out[k].seg == i) {
            if (count == 0) first = k;
            count++;
            CHECK(out[k].piece == count - 1, "piece index");
        }
        CHECK(count > 0, "pieces emitted");
        if (!count) continue;
        CHECK(eq_hp(out[first].start, a), "starts at segment start");
        CHECK(eq_hp(out[first + count - 1].end, b), "ends at segment end");
        for (uint64_t k = 1; k < count; k++)
            CHECK(eq_hp(out[first + k - 1].end, out[first + k].start), "continuous");

        for (uint64_t k = 0; k < pwi.result; k++) {
            if (ints[k].status != 1 || (ints[k].a != i && ints[k].b != i)) continue;
            if (eq_hp(ints[k].p, a) || eq_hp(ints[k].p, b)) continue;
            int found = 0;
            for (uint64_t q = 0; q < count; q++) if (eq_hp(out[first + q].end, ints[k].p)) found = 1;
            CHECK(found, "interior point is a boundary");
        }
    }
}

int main(void) {
    CHECK(sizeof(Piece) == 112, "piece layout");
    {
        Seg s[2] = {{0,0,10,10}, {0,10,10,0}};
        run_case(s, 2);
    }
    {
        Seg s[2] = {{5,0,5,10}, {0,5,10,5}};
        run_case(s, 2);
    }
    for (int t = 0; t < 300; t++) {
        Seg s[8];
        for (int i = 0; i < 8; i++) {
            s[i] = (Seg){(int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100,
                         (int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100};
        }
        run_case(s, 8);
    }
    {
        Seg s[2] = {{0,0,10,10}, {0,10,10,0}};
        Rec ints[4];
        PWI pwi = {s, 2, ints, 4, 0};
        CHECK(pairwise_segment_intersections(&pwi) == 0, "full reference");
        Piece out[1];
        SPL spl = {s, 2, ints, pwi.result, out, 1, 0};
        CHECK(segment_split_at_intersections(&spl) == 1, "output full");
        CHECK(spl.outcount == 1, "partial output count");
    }
    {
        Piece out[1];
        SPL spl = {NULL, 0, NULL, 0, out, 1, 0};
        CHECK(segment_split_at_intersections(&spl) == 0, "empty splits");
        CHECK(spl.outcount == 0, "empty output");
        spl.out = NULL;
        CHECK(segment_split_at_intersections(&spl) == 3, "null output");
        CHECK(segment_split_at_intersections(NULL) == 3, "null context");
    }

    printf("segment_split_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

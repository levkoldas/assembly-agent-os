#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } HP;
typedef struct { HP p; uint64_t payload; uint64_t kind; } Event;
typedef struct { Event *events; uint64_t cap; uint64_t count; } Heap;
typedef struct { const Seg *segments; uint64_t count; uint32_t *ids; uint64_t active; uint64_t capacity; } AES;
typedef struct { uint32_t a, b, status, reserved; __int128 px, py, pden; } Rec;
typedef struct {
    const Seg *segments; uint64_t count; HP current; Heap heap; AES active;
    uint32_t *ids; uint64_t idcap; Rec *out; uint64_t outcap; uint64_t outcount;
    Event *events; uint64_t eventcap;
} SW;
typedef struct { const Seg *segments; uint64_t count; Rec *out; uint64_t capacity; uint64_t result; } PWI;

extern uint32_t segment_sweep_init(SW *);
extern uint32_t segment_sweep_run(SW *);
extern uint32_t pairwise_segment_intersections(PWI *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0x243f6a8885a308d3ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

static void run_case(Seg *segs, uint32_t n) {
    uint32_t ids[64];
    Event evs[4096];
    Rec out[1024];
    SW sw = {segs, n, {0, 0, 1}, {evs, 4096, 0}, {segs, n, ids, 0, n},
             ids, n, out, 1024, 0, evs, 4096};
    CHECK(segment_sweep_init(&sw) == 0, "init");
    CHECK(segment_sweep_run(&sw) == 0, "run");

    Rec refout[1024];
    PWI pwi = {segs, n, refout, 1024, 0};
    CHECK(pairwise_segment_intersections(&pwi) == 0, "reference");

    uint64_t got[64], want[64];
    uint64_t ng = 0, nw = 0;
    for (uint64_t i = 0; i < sw.outcount; i++) {
        if (out[i].status == 1 && ng < 64) got[ng++] = ((uint64_t)out[i].a << 32) | out[i].b;
    }
    for (uint64_t i = 0; i < pwi.result; i++) {
        if (refout[i].status == 1 && nw < 64) want[nw++] = ((uint64_t)refout[i].a << 32) | refout[i].b;
    }
    qsort(got, ng, sizeof(uint64_t), cmp_u64);
    qsort(want, nw, sizeof(uint64_t), cmp_u64);
    if (ng != nw || memcmp(got, want, ng * sizeof(uint64_t))) {
        fprintf(stderr, "pair mismatch n=%u got=%llu want=%llu\n", n,
                (unsigned long long)ng, (unsigned long long)nw);
        for (uint64_t i = 0; i < ng; i++) fprintf(stderr, "g %llx\n", (unsigned long long)got[i]);
        for (uint64_t i = 0; i < nw; i++) fprintf(stderr, "w %llx\n", (unsigned long long)want[i]);
        failures++;
    }
}

int main(void) {
    CHECK(sizeof(Event) == 64, "event layout");
    {
        Seg s[6] = {{0,0,10,10}, {0,10,10,0}, {-5,5,15,6},
                    {0,3,8,12}, {3,-2,7,9}, {1,12,9,-4}};
        run_case(s, 6);
    }
    {
        Seg s[2] = {{0,0,10,10}, {10,10,20,0}};
        run_case(s, 2);
    }
    {
        Seg s[2] = {{0,0,10,10}, {4,4,20,0}};
        run_case(s, 2);
    }
    for (int t = 0; t < 1000; t++) {
        Seg s[10];
        for (int i = 0; i < 10; i++) {
            do {
                s[i] = (Seg){(int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000,
                             (int32_t)(rnd() % 2001) - 1000, (int32_t)(rnd() % 2001) - 1000};
            } while (s[i].x0 == s[i].x1);
        }
        run_case(s, 10);
    }

    {
        uint32_t ids[8]; Event evs[64]; Rec out[8];
        SW sw = {NULL, 0, {0,0,1}, {evs,64,0}, {NULL,0,ids,0,8},
                 ids, 8, out, 8, 0, evs, 64};
        /* init rejects a null segment array even for zero segments */
        CHECK(segment_sweep_init(&sw) == 3, "empty requires segment pointer");
    }
    {
        Seg s[2] = {{0,0,10,10}, {0,10,10,0}};
        uint32_t ids[2]; Event evs[3]; Rec out[4];
        SW sw = {s, 2, {0,0,1}, {evs,3,0}, {s,2,ids,0,2},
                 ids, 2, out, 4, 0, evs, 3};
        CHECK(segment_sweep_init(&sw) == 1, "event capacity full at init");
    }
    {
        Seg s[3] = {{0,0,10,10}, {0,10,10,0}, {0,2,10,2}};
        uint32_t ids[3]; Event evs[32]; Rec out[1];
        SW sw = {s, 3, {0,0,1}, {evs,32,0}, {s,3,ids,0,3},
                 ids, 3, out, 1, 0, evs, 32};
        CHECK(segment_sweep_init(&sw) == 0, "full-output init");
        CHECK(segment_sweep_run(&sw) == 1, "output full run");
        CHECK(sw.outcount == 1, "one result retained");
    }
    {
        Seg s[2] = {{0,0,0,10}, {5,0,5,10}};
        uint32_t ids[2]; Event evs[8]; Rec out[4];
        SW sw = {s, 2, {0,0,1}, {evs,8,0}, {s,2,ids,0,2},
                 ids, 2, out, 4, 0, evs, 8};
        CHECK(segment_sweep_init(&sw) == 0, "vertical init");
        CHECK(segment_sweep_run(&sw) == 0, "vertical run");
        CHECK(sw.outcount == 0, "vertical skipped");
    }

    printf("segment_sweep_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

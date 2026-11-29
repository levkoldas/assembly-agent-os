#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } HP;
typedef struct { HP p; uint64_t payload; uint64_t kind; } Event;
typedef struct { Event *events; uint64_t cap; uint64_t count; } Heap;

extern uint32_t segment_sweep_push_endpoints(Heap *, const Seg *, uint64_t);
extern uint32_t event_heap_pop(Heap *, Event *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

int main(void) {
    CHECK(sizeof(Event) == 64, "event layout");
    Seg segs[6] = {
        {0, 0, 10, 10}, {10, 5, 0, 1}, {3, 0, 3, 9},
        {-5, 4, 7, -2}, {0, 7, 2, 7}, {-1, -1, -1, 4}
    };
    Event evs[12];
    Heap h = {evs, 12, 0};
    CHECK(segment_sweep_push_endpoints(&h, segs, 6) == 0, "push status");
    CHECK(h.count == 8, "non-vertical endpoint count");

    Event popped[8];
    for (int i = 0; i < 8; i++) {
        CHECK(event_heap_pop(&h, &popped[i]) == 1, "pop");
    }
    CHECK(event_heap_pop(&h, &popped[0]) == 0, "empty pop");

    for (int i = 1; i < 8; i++) {
        Event *a = &popped[i - 1], *b = &popped[i];
        int less = a->p.x < b->p.x || (a->p.x == b->p.x &&
                   (a->p.y < b->p.y || (a->p.y == b->p.y &&
                   (a->payload < b->payload || (a->payload == b->payload &&
                    a->kind < b->kind)))));
        CHECK(less, "heap order");
    }

    for (int s = 0; s < 6; s++) {
        if (segs[s].x0 == segs[s].x1) {
            for (int i = 0; i < 8; i++) CHECK(popped[i].payload != (uint64_t)s, "vertical skipped");
            continue;
        }
        int left = segs[s].x0 < segs[s].x1 ? 0 : 1;
        for (int want = 0; want < 2; want++) {
            __int128 x = want == 0 ? (left ? segs[s].x1 : segs[s].x0)
                                   : (left ? segs[s].x0 : segs[s].x1);
            __int128 y = want == 0 ? (left ? segs[s].y1 : segs[s].y0)
                                   : (left ? segs[s].y0 : segs[s].y1);
            int found = 0;
            for (int i = 0; i < 8; i++) {
                if (popped[i].payload == (uint64_t)s && popped[i].kind == (want == 0 ? 1 : 3)
                    && popped[i].p.x == x && popped[i].p.y == y && popped[i].p.den == 1) found++;
            }
            CHECK(found == 1, "endpoint present once");
        }
    }

    {
        Event one[1];
        Heap small = {one, 1, 0};
        CHECK(segment_sweep_push_endpoints(&small, segs, 1) == 1, "heap full");
    }
    CHECK(segment_sweep_push_endpoints(NULL, segs, 1) == 3, "null heap");
    CHECK(segment_sweep_push_endpoints(&h, NULL, 1) == 3, "null segments");
    CHECK(segment_sweep_push_endpoints(&h, segs, 1ull << 32) == 3, "oversized count");

    printf("segment_sweep_endpoints: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

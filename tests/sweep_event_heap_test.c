#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    __int128 x, y, den;
    uint64_t payload;
    uint8_t kind;
    uint8_t pad[7];
} Event;
typedef struct { Event *events; uint64_t cap, count; } Heap;

extern int event_heap_init(Heap *, Event *, uint64_t);
extern int event_heap_push(Heap *, Event *);
extern int event_heap_pop(Heap *, Event *);
extern Event *event_heap_peek(Heap *);

static int failures;
static void check(int c, const char *m)
{
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static int cmp(const Event *a, const Event *b)
{
    __int128 l = a->x * b->den, r = b->x * a->den;
    if (l != r) return l < r ? -1 : 1;
    l = a->y * b->den;
    r = b->y * a->den;
    if (l != r) return l < r ? -1 : 1;
    if (a->kind != b->kind) return (a->kind > b->kind) - (a->kind < b->kind);
    if (a->payload != b->payload) return a->payload < b->payload ? -1 : 1;
    return 0;
}

int main(void)
{
    uint64_t seed = 0x9e3779b97f4a7c15ULL;
    for (int t = 0; t < 2000; t++) {
        enum { N = 64 };
        Event events[N], out;
        Heap h;
        check(event_heap_init(&h, events, N) == 0, "init");
        Event input[N];
        for (int i = 0; i < N; i++) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            input[i].x = (int64_t)(seed % 41) - 20;
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            input[i].y = (int64_t)(seed % 41) - 20;
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            input[i].den = 1 + (int64_t)(seed % 17);
            input[i].payload = seed % 7;
            input[i].kind = (uint8_t)(seed % 5);
            memset(input[i].pad, 0, sizeof input[i].pad);
            check(event_heap_push(&h, &input[i]) == 0, "push");
        }
        check(event_heap_push(&h, &input[0]) == 1, "full");
        check(event_heap_peek(&h) == &events[0], "peek");
        for (int i = 0; i < N; i++) {
            check(event_heap_pop(&h, &out) == 1, "pop");
            int rem = N - i;
            Event best = input[0];
            int besti = 0;
            for (int j = 1; j < rem; j++)
                if (cmp(&input[j], &best) < 0) { best = input[j]; besti = j; }
            check(cmp(&out, &best) == 0, "order");
            input[besti] = input[rem - 1];
        }
        check(event_heap_pop(&h, &out) == 0, "empty");
        check(event_heap_peek(&h) == NULL, "empty peek");
    }

    Heap h;
    check(event_heap_init(&h, NULL, 1) == 1, "null events");
    check(event_heap_init(NULL, NULL, 1) == 1, "null ctx");
    check(event_heap_init(&h, (Event *)1, 0) == 1, "zero capacity");

    printf("sweep_event_heap: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

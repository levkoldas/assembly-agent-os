#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } Pt;
typedef struct {
    const Seg *segments;
    uint64_t count;
    uint32_t *ids;
    uint64_t active;
    uint64_t capacity;
} AES;

extern uint32_t active_edge_set_insert(AES *, uint32_t, const Pt *);
extern uint32_t active_edge_set_remove(AES *, uint32_t);
extern uint32_t active_edge_set_contains(const AES *, uint32_t);
extern uint32_t active_edge_set_swap(AES *, uint32_t, uint32_t);
extern int active_edge_set_index(const AES *, uint32_t);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0x8ebc6af09c88c6e3ull;
static uint64_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}

static void height(const Seg *s, __int128 X, __int128 D, __int128 *n, __int128 *d) {
    __int128 dx = (__int128)s->x1 - s->x0;
    __int128 dy = (__int128)s->y1 - s->y0;
    __int128 num = (__int128)s->y0 * dx * D + dy * (X - (__int128)s->x0 * D);
    __int128 den = dx * D;
    if (den < 0) { num = -num; den = -den; }
    *n = num;
    *d = den;
}

static int ref_cmp(const Seg *segs, uint32_t a, uint32_t b, __int128 X, __int128 D) {
    __int128 na, da, nb, db;
    height(&segs[a], X, D, &na, &da);
    height(&segs[b], X, D, &nb, &db);
    __int128 l = na * db, r = nb * da;
    if (l < r) return -1;
    if (l > r) return 1;
    return a < b ? -1 : a > b ? 1 : 0;
}

static void expected_insert(uint32_t *exp, uint64_t *n, uint32_t id,
                            const Seg *segs, __int128 X, __int128 D) {
    uint64_t pos = 0;
    while (pos < *n && ref_cmp(segs, exp[pos], id, X, D) < 0) pos++;
    memmove(exp + pos + 1, exp + pos, (*n - pos) * sizeof(uint32_t));
    exp[pos] = id;
    (*n)++;
}

static void verify(const AES *c, const uint32_t *exp, uint64_t n, const Seg *segs,
                   __int128 X, __int128 D) {
    CHECK(c->active == n, "active count");
    for (uint64_t i = 0; i < n; i++) CHECK(c->ids[i] == exp[i], "active order");
    for (uint64_t i = 1; i < n; i++)
        CHECK(ref_cmp(segs, c->ids[i - 1], c->ids[i], X, D) < 0, "adjacent order");
}

int main(void) {
    for (int round = 0; round < 500; round++) {
        enum { N = 64 };
        Seg segs[N];
        uint32_t input[N];
        uint32_t storage[N];
        uint32_t exp[N];
        uint64_t en = 0;
        AES c = {segs, N, storage, 0, N};
        __int128 D = (__int128)(rnd() % 1000) + 1;
        __int128 X = (int32_t)(rnd() % 4001) - 2000;

        for (int i = 0; i < N; i++) {
            segs[i] = (Seg){(int32_t)(rnd() % 2001) - 1000,
                            (int32_t)(rnd() % 2001) - 1000,
                            (int32_t)(rnd() % 2001) - 1000,
                            (int32_t)(rnd() % 2001) - 1000};
            if (segs[i].x0 == segs[i].x1) segs[i].x1 ^= 1;
            input[i] = i;
        }
        Pt p = {X, 0, D};

        for (int k = 0; k < N; k++) {
            int pick = (int)(rnd() % (N - k)) + k;
            uint32_t t = input[k]; input[k] = input[pick]; input[pick] = t;
            uint32_t id = input[k];
            CHECK(active_edge_set_insert(&c, id, &p) == 0, "insert");
            expected_insert(exp, &en, id, segs, X, D);
            verify(&c, exp, en, segs, X, D);
            CHECK(active_edge_set_contains(&c, id) == 1, "contains inserted");
        }
        CHECK(active_edge_set_insert(&c, input[0], &p) == 0, "duplicate insert status");
        CHECK(c.active == N, "duplicate does not grow");

        while (en) {
            int pick = (int)(rnd() % en);
            uint32_t id = exp[pick];
            CHECK(active_edge_set_remove(&c, id) == 0, "remove");
            memmove(exp + pick, exp + pick + 1, (en - pick - 1) * sizeof(uint32_t));
            en--;
            verify(&c, exp, en, segs, X, D);
            CHECK(active_edge_set_contains(&c, id) == 0, "contains removed");
            CHECK(active_edge_set_remove(&c, id) == 1, "remove absent");
        }
    }

    /* Full i32 coordinates with integer x exercise the exact comparator path. */
    for (int round = 0; round < 500; round++) {
        enum { N = 32 };
        Seg segs[N];
        uint32_t input[N], storage[N], exp[N];
        uint64_t en = 0;
        AES c = {segs, N, storage, 0, N};
        __int128 X = (int32_t)rnd();
        for (int i = 0; i < N; i++) {
            segs[i] = (Seg){(int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd(), (int32_t)rnd()};
            if (segs[i].x0 == segs[i].x1) segs[i].x1 ^= 1;
            input[i] = (uint32_t)i;
        }
        Pt p = {X, 0, 1};
        for (int i = 0; i < N; i++) {
            CHECK(active_edge_set_insert(&c, input[i], &p) == 0, "full insert");
            expected_insert(exp, &en, input[i], segs, X, 1);
            verify(&c, exp, en, segs, X, 1);
        }
    }

    {
        Seg segs[4] = {{0, 0, 10, 10}, {5, 0, 5, 10}, {0, 1, 10, 11}, {0, 3, 10, 13}};
        uint32_t storage[2];
        AES c = {segs, 4, storage, 0, 2};
        Pt p = {5, 0, 1};
        CHECK(active_edge_set_insert(&c, 0, &p) == 0, "small insert a");
        CHECK(active_edge_set_insert(&c, 1, &p) == 2, "vertical insert");
        CHECK(active_edge_set_insert(&c, 2, &p) == 0, "small insert b");
        CHECK(active_edge_set_insert(&c, 3, &p) == 1, "full set");
        CHECK(c.active == 2, "capacity count");
        CHECK(active_edge_set_remove(&c, 0) == 0, "remove for space");
        CHECK(active_edge_set_insert(&c, 0, &p) == 0, "insert into space");
        CHECK(active_edge_set_insert(&c, 2, &p) == 0, "duplicate");
        CHECK(c.active == 2, "duplicate does not grow small");
        CHECK(active_edge_set_insert(NULL, 0, &p) == 3, "null context");
        CHECK(active_edge_set_insert(&c, 9, &p) == 3, "bad id");
        CHECK(active_edge_set_index(&c, 0) == 0, "index 0");
        CHECK(active_edge_set_index(&c, 2) == 1, "index 2");
        CHECK(active_edge_set_index(&c, 3) == -1, "index absent");
        CHECK(active_edge_set_index(NULL, 0) == -2, "index invalid");
        CHECK(active_edge_set_swap(&c, 0, 2) == 0, "swap");
        CHECK(c.active == 2 && c.ids[0] == 2 && c.ids[1] == 0, "swap order");
        CHECK(active_edge_set_swap(&c, 0, 0) == 1, "swap equal ids");
        CHECK(active_edge_set_swap(&c, 0, 3) == 1, "swap absent");
        CHECK(active_edge_set_swap(NULL, 0, 2) == 3, "swap null");
        CHECK(active_edge_set_swap(&c, 0, 2) == 0, "swap back");
        CHECK(active_edge_set_remove(NULL, 0) == 3, "remove null");
        CHECK(active_edge_set_contains(NULL, 0) == 3, "contains null");
    }

    printf("active_edge_set_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

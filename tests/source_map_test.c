/* Independent checks for source_map. */
#include <stdint.h>
#include <stdio.h>

typedef struct {
    uint64_t out_start;
    uint64_t out_length;
    uint64_t src_offset;
    uint32_t line;
    uint32_t column;
} Ent;

typedef struct {
    uint64_t entries;
    uint64_t count;
    uint64_t capacity;
    uint64_t sorted;
} Map;

_Static_assert(sizeof(Map) == 32, "source_map context is 32 bytes");
_Static_assert(sizeof(Ent) == 32, "source_map entry is 32 bytes");

extern uint32_t source_map_init(Map *m, Ent *e, uint64_t cap);
extern uint32_t source_map_add(Map *m, uint64_t start, uint64_t len,
                               uint64_t src, uint32_t line, uint32_t column);
extern uint32_t source_map_sort(Map *m);
extern uint32_t source_map_lookup(Map *m, uint64_t offset, uint64_t *src,
                                  uint32_t *line, uint32_t *column);
extern uint32_t source_map_find(Map *m, uint64_t offset, uint64_t *index);

enum { SM_OK = 0, SM_EINVAL = 1, SM_EFULL = 2, SM_EOVERLAP = 3,
       SM_EUNSORTED = 4, SM_EMISS = 5 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static uint64_t rng_state = 0x082efa98ec4e6c89ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

int main(void)
{
    Ent e[16];
    Map m;
    check(source_map_init(&m, e, 16) == SM_OK, "init");
    check(m.count == 0 && m.capacity == 16 &&
              m.entries == (uint64_t)(uintptr_t)e,
          "init fields");
    check(source_map_add(&m, 100, 10, 1000, 7, 3) == SM_OK, "add 1");
    check(source_map_add(&m, 0, 20, 2000, 1, 0) == SM_OK, "add 2");
    check(source_map_add(&m, 50, 5, 3000, 4, 1) == SM_OK, "add 3");
    uint64_t s = 0;
    uint32_t l = 0, c = 0;
    check(source_map_lookup(&m, 5, &s, &l, &c) == SM_EUNSORTED,
          "lookup unsorted");
    check(source_map_sort(&m) == SM_OK, "sort");
    check(source_map_lookup(&m, 0, &s, &l, &c) == SM_OK && s == 2000 &&
              l == 1 && c == 0,
          "first start");
    check(source_map_lookup(&m, 19, &s, &l, &c) == SM_OK && s == 2000,
          "first end");
    check(source_map_lookup(&m, 20, &s, &l, &c) == SM_EMISS, "gap");
    check(source_map_lookup(&m, 50, &s, &l, &c) == SM_OK && s == 3000 &&
              l == 4 && c == 1,
          "middle");
    check(source_map_lookup(&m, 54, &s, &l, &c) == SM_OK, "middle end");
    check(source_map_lookup(&m, 55, &s, &l, &c) == SM_EMISS, "middle miss");
    check(source_map_lookup(&m, 100, &s, &l, &c) == SM_OK && s == 1000,
          "last");
    check(source_map_lookup(&m, 109, &s, &l, &c) == SM_OK, "last end");
    check(source_map_lookup(&m, 110, &s, &l, &c) == SM_EMISS, "last miss");
    check(source_map_lookup(&m, UINT64_MAX, &s, &l, &c) == SM_EMISS,
          "huge offset");
    uint64_t idx = 99;
    check(source_map_find(&m, 52, &idx) == SM_OK && idx == 1 &&
              e[idx].src_offset == 3000,
          "find middle index");
    idx = 99;
    check(source_map_find(&m, 20, &idx) == SM_EMISS && idx == 99,
          "find gap leaves index");
    check(source_map_find(&m, 0, NULL) == SM_EINVAL, "find null out");

    Ent oe[4];
    Map om;
    check(source_map_init(&om, oe, 4) == SM_OK, "overlap init");
    check(source_map_add(&om, 0, 10, 0, 0, 0) == SM_OK, "overlap a");
    check(source_map_add(&om, 9, 10, 0, 0, 0) == SM_OK, "overlap b");
    check(source_map_sort(&om) == SM_EOVERLAP, "overlap");
    check(source_map_add(&om, UINT64_MAX, 1, 0, 0, 0) == SM_EINVAL,
          "range overflow");
    check(source_map_add(&om, 0, 0, 0, 0, 0) == SM_EINVAL, "zero length");

    Ent fe[2];
    Map fm;
    check(source_map_init(&fm, fe, 2) == SM_OK, "full init");
    check(source_map_add(&fm, 0, 1, 0, 0, 0) == SM_OK, "full a");
    check(source_map_add(&fm, 1, 1, 0, 0, 0) == SM_OK, "full b");
    check(source_map_add(&fm, 2, 1, 0, 0, 0) == SM_EFULL, "full c");
    fm.count = 3;
    check(source_map_add(&fm, 3, 1, 0, 0, 0) == SM_EINVAL, "corrupt count");
    check(source_map_lookup(&fm, 0, &s, &l, &c) == SM_EINVAL,
          "corrupt lookup");
    check(source_map_init(NULL, fe, 2) == SM_EINVAL, "null ctx");
    check(source_map_init(&fm, NULL, 2) == SM_EINVAL, "null entries");
    check(source_map_init(&fm, fe, 0) == SM_EINVAL, "zero capacity");

    /* Random non-overlapping intervals and independent linear lookup. */
    Ent re[64];
    Map rm;
    check(source_map_init(&rm, re, 64) == SM_OK, "random init");
    uint64_t starts[32];
    uint64_t lens[32];
    uint64_t srcs[32];
    uint64_t pos = 0;
    for (int i = 0; i < 32; i++) {
        pos += rnd() % 5;
        starts[i] = pos;
        lens[i] = 1 + rnd() % 20;
        srcs[i] = rnd();
        pos += lens[i];
        check(source_map_add(&rm, starts[i], lens[i], srcs[i],
                             (uint32_t)i, (uint32_t)(i * 7)) == SM_OK,
              "random add");
    }
    check(source_map_sort(&rm) == SM_OK, "random sort");
    for (int t = 0; t < 5000; t++) {
        uint64_t off = rnd() % (pos + 10);
        int hit = -1;
        for (int i = 0; i < 32; i++)
            if (off >= starts[i] && off < starts[i] + lens[i])
                hit = i;
        uint64_t gs = 0xdeadbeef;
        uint32_t gl = 0xdeadbeef, gc = 0xdeadbeef;
        uint32_t st = source_map_lookup(&rm, off, &gs, &gl, &gc);
        if (hit < 0) {
            check(st == SM_EMISS, "random miss status");
            check(gs == 0xdeadbeef && gl == 0xdeadbeef && gc == 0xdeadbeef,
                  "random miss unchanged");
        } else {
            check(st == SM_OK, "random hit status");
            check(gs == srcs[hit] && gl == (uint32_t)hit &&
                      gc == (uint32_t)(hit * 7),
                  "random hit data");
        }
        uint64_t fi = UINT64_MAX;
        uint32_t fs = source_map_find(&rm, off, &fi);
        check(fs == st, "random find status");
        if (hit >= 0)
            check(fi < 32 && re[fi].out_start == starts[hit] &&
                      re[fi].src_offset == srcs[hit],
                  "random find entry");
    }

    printf("source_map: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

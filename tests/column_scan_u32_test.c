#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* Mirror of the documented column_u32 and out_state layouts. */
typedef struct {
    const uint32_t *values;
    const uint32_t *validity;
    uint64_t rows;
    uint64_t valid_rows;
} column_u32;

typedef struct {
    uint64_t count;
    uint64_t truncated;
} scan_state;

extern int column_u32_scan_eq(const column_u32 *, uint32_t, uint64_t,
                              uint64_t, uint32_t *, uint64_t, scan_state *);
extern int column_u32_scan_lt(const column_u32 *, uint32_t, uint64_t,
                              uint64_t, uint32_t *, uint64_t, scan_state *);
extern int column_u32_scan_ge(const column_u32 *, uint32_t, uint64_t,
                              uint64_t, uint32_t *, uint64_t, scan_state *);
extern int column_u32_sum_valid(const column_u32 *, uint64_t, uint64_t,
                                uint64_t *);

_Static_assert(sizeof(column_u32) == 32, "column_u32 layout");
_Static_assert(sizeof(scan_state) == 16, "scan_state layout");

#define MAXROWS 10008
#define SENTINEL 0xDEADBEEF

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t rstate = 0x9E3779B97F4A7C15ULL;
static uint64_t rnd64(void) {
    uint64_t z = (rstate += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}
static uint32_t rnd32(void) { return (uint32_t)rnd64(); }

static int row_valid(const column_u32 *c, uint64_t i) {
    return !c->validity || ((c->validity[i >> 5] >> (i & 31)) & 1);
}

/* Scalar reference oracle: writes at most cap IDs, counts all matches. */
static void ref_scan(const column_u32 *c, int pred, uint32_t v, uint64_t s,
                     uint64_t e, uint32_t *out, uint64_t cap, uint64_t *count,
                     uint64_t *trunc) {
    uint64_t n = 0;
    for (uint64_t i = s; i < e; i++) {
        if (!row_valid(c, i))
            continue;
        uint32_t x = c->values[i];
        int m = pred == 0 ? (x == v) : pred == 1 ? (x < v) : (x >= v);
        if (!m)
            continue;
        if (n < cap)
            out[n] = (uint32_t)i;
        n++;
    }
    *count = n < cap ? n : cap;
    *trunc = n > cap;
}

static uint64_t ref_sum(const column_u32 *c, uint64_t s, uint64_t e) {
    uint64_t sum = 0;
    for (uint64_t i = s; i < e; i++)
        if (row_valid(c, i))
            sum += c->values[i];
    return sum;
}

static int asm_scan(const column_u32 *c, int pred, uint32_t v, uint64_t s,
                    uint64_t e, uint32_t *out, uint64_t cap, scan_state *st) {
    if (pred == 0)
        return column_u32_scan_eq(c, v, s, e, out, cap, st);
    if (pred == 1)
        return column_u32_scan_lt(c, v, s, e, out, cap, st);
    return column_u32_scan_ge(c, v, s, e, out, cap, st);
}

static uint32_t got[MAXROWS];
static uint32_t want[MAXROWS];

/* Compare one scan against the scalar oracle, including truncation, ID order,
 * untouched capacity past the produced count, and the zeroed state. */
static void cmp_scan(const char *tag, const column_u32 *c, int pred,
                     uint32_t v, uint64_t s, uint64_t e, uint64_t cap) {
    uint32_t *out = cap ? got : NULL;
    for (uint64_t i = 0; i < cap; i++)
        got[i] = SENTINEL;
    scan_state st = {0x1234, 0x5678};
    uint64_t rcount = 0, rtrunc = 0;
    ref_scan(c, pred, v, s, e, want, cap, &rcount, &rtrunc);
    int rc = asm_scan(c, pred, v, s, e, out, cap, &st);
    if (rc != 0) {
        printf("FAIL %s: status %d\n", tag, rc);
        failures++;
        return;
    }
    if (st.count != rcount || st.truncated != rtrunc) {
        printf("FAIL %s: count %llu/%llu trunc %llu/%llu\n", tag,
               (unsigned long long)st.count, (unsigned long long)rcount,
               (unsigned long long)st.truncated,
               (unsigned long long)rtrunc);
        failures++;
        return;
    }
    for (uint64_t i = 0; i < rcount; i++) {
        if (got[i] != want[i]) {
            printf("FAIL %s: id[%llu] %u/%u\n", tag, (unsigned long long)i,
                   got[i], want[i]);
            failures++;
            return;
        }
    }
    for (uint64_t i = rcount; i < cap; i++) {
        if (got[i] != SENTINEL) {
            printf("FAIL %s: wrote past count at %llu\n", tag,
                   (unsigned long long)i);
            failures++;
            return;
        }
    }
}

static void cmp_sum(const char *tag, const column_u32 *c, uint64_t s,
                    uint64_t e) {
    uint64_t got_sum = 0xAAAAAAAAAAAAAAAAULL;
    uint64_t want_sum = ref_sum(c, s, e);
    int rc = column_u32_sum_valid(c, s, e, &got_sum);
    if (rc != 0 || got_sum != want_sum) {
        printf("FAIL %s: status %d sum %llu/%llu\n", tag, rc,
               (unsigned long long)got_sum, (unsigned long long)want_sum);
        failures++;
    }
}

static void basic_cases(void) {
    uint32_t vals[10];
    for (uint32_t i = 0; i < 10; i++)
        vals[i] = i;
    column_u32 c = {vals, NULL, 10, 10};
    static const uint32_t probes[] = {0, 5, 9, 10, 0xFFFFFFFFu};
    static const uint64_t ranges[][2] = {{0, 10}, {0, 0}, {3, 7},
                                         {10, 10}, {0, 1}, {9, 10}};
    static const uint64_t caps[] = {0, 1, 3, 10, 20};
    for (int p = 0; p < 3; p++)
        for (unsigned q = 0; q < sizeof probes / sizeof probes[0]; q++)
            for (unsigned r = 0; r < sizeof ranges / sizeof ranges[0]; r++)
                for (unsigned k = 0; k < sizeof caps / sizeof caps[0]; k++)
                    cmp_scan("basic", &c, p, probes[q], ranges[r][0],
                             ranges[r][1], caps[k]);
    for (unsigned r = 0; r < sizeof ranges / sizeof ranges[0]; r++)
        cmp_sum("basic sum", &c, ranges[r][0], ranges[r][1]);
}

static void validity_cases(void) {
    enum { N = 19 };
    uint32_t vals[N], bitmap[1];
    for (uint32_t i = 0; i < N; i++)
        vals[i] = (i * 7) % 11;
    bitmap[0] = 0;
    for (uint32_t i = 0; i < N; i++)
        if (i % 3 != 1)
            bitmap[0] |= 1u << i;
    column_u32 c = {vals, bitmap, N, 13};
    for (int p = 0; p < 3; p++)
        for (uint32_t v = 0; v < 12; v++)
            for (uint64_t s = 0; s <= N; s += 3)
                cmp_scan("partial validity", &c, p, v, s, N,
                         (s / 3) % 5);
    for (uint64_t s = 0; s <= N; s++)
        cmp_sum("partial validity sum", &c, s, N);

    bitmap[0] = 0;
    column_u32 none = {vals, bitmap, N, 0};
    for (int p = 0; p < 3; p++) {
        cmp_scan("all invalid", &none, p, 0, 0, N, 32);
        cmp_scan("all invalid cap0", &none, p, 0, 0, N, 0);
    }
    cmp_sum("all invalid sum", &none, 0, N);

    bitmap[0] = (1u << N) - 1;
    column_u32 full = {vals, bitmap, N, N};
    for (int p = 0; p < 3; p++)
        cmp_scan("full validity", &full, p, 7, 0, N, 100);
    cmp_sum("full validity sum", &full, 0, N);

    uint32_t none_vals[3] = {5, 6, 7};
    bitmap[0] = 0;
    column_u32 none_small = {none_vals, bitmap, 3, 0};
    cmp_scan("all invalid 3", &none_small, 0, 5, 0, 3, 3);
    cmp_sum("all invalid 3 sum", &none_small, 0, 3);
}

static void tail_widths(void) {
    uint32_t vals[40];
    uint32_t bitmap[2];
    for (uint32_t i = 0; i < 40; i++)
        vals[i] = (i * 2654435761u) ^ (i << 3);
    static const uint64_t sizes[] = {1, 2, 3, 5, 7, 13, 17, 19, 31, 33, 39};
    for (unsigned z = 0; z < sizeof sizes / sizeof sizes[0]; z++) {
        uint64_t n = sizes[z];
        bitmap[0] = 0xA5A5A5A5u;
        bitmap[1] = 0x0F0F0F0Fu;
        column_u32 c = {vals, NULL, n, n};
        column_u32 cv = {vals, bitmap, n, 0};
        for (int p = 0; p < 3; p++)
            for (uint64_t s = 0; s < n; s += 2) {
                cmp_scan("tail no validity", &c, p, vals[s], s, n, n);
                cmp_scan("tail validity", &cv, p, vals[s], s, n, n / 2);
            }
        cmp_sum("tail sum", &c, 0, n);
        cmp_sum("tail sum validity", &cv, 0, n);
    }
}

static void extremes(void) {
    uint32_t vals[] = {0,          1,          0x7FFFFFFFu, 0x80000000u,
                       0xFFFFFFFEu, 0xFFFFFFFFu, 0,         0xFFFFFFFFu,
                       0x80000000u, 0};
    enum { N = sizeof vals / sizeof vals[0] };
    uint32_t bitmap[1] = {0x3FF};
    column_u32 c = {vals, NULL, N, N};
    column_u32 cv = {vals, bitmap, N, 10};
    static const uint32_t probes[] = {0, 1, 0x7FFFFFFFu, 0x80000000u,
                                      0xFFFFFFFFu};
    for (int p = 0; p < 3; p++)
        for (unsigned q = 0; q < sizeof probes / sizeof probes[0]; q++) {
            cmp_scan("extremes", &c, p, probes[q], 0, N, N);
            cmp_scan("extremes range", &cv, p, probes[q], 2, N, 40);
        }
    cmp_sum("extremes sum", &c, 0, N);
    cmp_sum("extremes sum validity", &cv, 0, N);
}

static void capacity_cases(void) {
    enum { N = 10 };
    uint32_t vals[N];
    for (uint32_t i = 0; i < N; i++)
        vals[i] = i % 2 ? 1 : 2;
    column_u32 c = {vals, NULL, N, N};
    for (uint64_t cap = 0; cap <= 7; cap++)
        cmp_scan("capacity", &c, 1, 1, 0, N, cap);

    uint32_t out[N + 1];
    scan_state st = {111, 222};
    memset(out, 0xAB, sizeof out);
    check(column_u32_scan_eq(&c, 1, 0, N, NULL, 0, &st) == 0 &&
              st.count == 0 && st.truncated == 1,
          "cap 0 truncates with null ids");
    memset(out, 0xAB, sizeof out);
    st.count = st.truncated = 0;
    check(column_u32_scan_eq(&c, 1, 0, N, out, 3, &st) == 0 && st.count == 3 &&
              st.truncated == 1 && out[0] == 1 && out[1] == 3 && out[2] == 5,
          "cap 3 truncates in order");

    /* Invalid arguments: no output or state writes. */
    uint32_t ids[4] = {7, 7, 7, 7};
    scan_state bad_state = {7, 7};
    column_u32 huge = {vals, NULL, 0x100000001ULL, 0};
    check(column_u32_scan_eq(&huge, 0, 0, 0, NULL, 0, &bad_state) == 1,
          "rows beyond packed u32 IDs");
    check(column_u32_scan_eq(NULL, 0, 0, 0, ids, 4, &bad_state) == 1,
          "null column");
    check(column_u32_scan_eq(&c, 0, 5, 4, ids, 4, &bad_state) == 1,
          "reversed range");
    check(column_u32_scan_eq(&c, 0, 0, N + 1, ids, 4, &bad_state) == 1,
          "past rows");
    check(column_u32_scan_eq(&c, 0, 0, N, ids, 4, NULL) == 1,
          "null state");
    check(column_u32_scan_eq(&c, 0, 0, N, NULL, 4, &bad_state) == 1,
          "null ids with capacity");
    check(ids[0] == 7 && ids[1] == 7 && ids[2] == 7 && ids[3] == 7 &&
              bad_state.count == 7 && bad_state.truncated == 7,
          "invalid args untouched");

    uint64_t sum = 12345;
    check(column_u32_sum_valid(NULL, 0, 0, &sum) == 1, "sum null column");
    check(column_u32_sum_valid(&c, 0, 0, NULL) == 1, "sum null out");
    check(column_u32_sum_valid(&c, 4, 3, &sum) == 1, "sum reversed range");
    check(column_u32_sum_valid(&c, 0, N + 1, &sum) == 1, "sum past rows");
    check(sum == 12345, "sum invalid untouched");
}

static void empty_cases(void) {
    column_u32 zero = {NULL, NULL, 0, 0};
    scan_state st = {5, 5};
    uint64_t sum = 123;
    check(column_u32_scan_eq(&zero, 0, 0, 0, NULL, 0, &st) == 0 &&
              st.count == 0 && st.truncated == 0,
          "empty column eq");
    check(column_u32_scan_lt(&zero, 1, 0, 0, NULL, 0, &st) == 0 &&
              st.count == 0 && st.truncated == 0,
          "empty column lt");
    check(column_u32_scan_ge(&zero, 0, 0, 0, NULL, 0, &st) == 0 &&
              st.count == 0 && st.truncated == 0,
          "empty column ge");
    check(column_u32_sum_valid(&zero, 0, 0, &sum) == 0 && sum == 0,
          "empty column sum");

    uint32_t vals[4] = {1, 2, 3, 4};
    column_u32 c = {vals, NULL, 4, 4};
    check(column_u32_scan_eq(&c, 2, 2, 2, NULL, 0, &st) == 0 &&
              st.count == 0 && st.truncated == 0,
          "empty range with matches elsewhere");
    check(column_u32_scan_eq(&c, 3, 3, 2, NULL, 0, &st) == 1,
          "reversed range rejected");
}

/* Two columns sharing one allocation: B follows A. Scans must not bleed. */
static void interleaved_columns(void) {
    enum { N = 64 };
    uint32_t buf[2 * N];
    for (uint32_t i = 0; i < 2 * N; i++)
        buf[i] = (i % 5 == 0) ? 9 : i % 7;
    column_u32 a = {buf, NULL, N, N};
    column_u32 b = {buf + N, NULL, N, N};
    for (uint32_t s = 0; s < N; s += 7) {
        for (int p = 0; p < 3; p++) {
            cmp_scan("interleaved a", &a, p, 9, s, N, N);
            cmp_scan("interleaved b", &b, p, 9, s, N, N);
        }
        cmp_sum("interleaved a sum", &a, s, N);
        cmp_sum("interleaved b sum", &b, s, N);
    }
    /* Check a handful explicitly against the oracle. */
    for (int p = 0; p < 3; p++) {
        cmp_scan("interleaved a full", &a, p, 3, 0, N, 5);
        cmp_scan("interleaved b full", &b, p, 3, 0, N, 5);
    }
}

/* Values and validity placed flush against an inaccessible page: any read
 * beyond the documented range faults. */
static void guard_pages(void) {
    long ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0) { check(0, "page size"); return; }
    size_t len = (size_t)ps * 2;

    unsigned char *m = mmap(NULL, len, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (m == MAP_FAILED) { check(0, "mmap values"); return; }
    if (mprotect(m + ps, (size_t)ps, PROT_NONE) != 0) {
        check(0, "mprotect values");
        munmap(m, len);
        return;
    }
    uint32_t *vals = (uint32_t *)(m + ps - 13 * 4);
    for (uint32_t i = 0; i < 13; i++)
        vals[i] = i * 3;
    column_u32 c = {vals, NULL, 13, 13};
    scan_state st;
    uint32_t out[13];
    check(column_u32_scan_eq(&c, 9, 0, 13, out, 13, &st) == 0 &&
              st.count == 1 && out[0] == 3,
          "guard values eq");
    check(column_u32_scan_lt(&c, 100, 0, 13, out, 13, &st) == 0 &&
              st.count == 13,
          "guard values lt");
    check(column_u32_scan_ge(&c, 30, 0, 13, out, 13, &st) == 0 &&
              st.count == 3 && out[0] == 10 && out[1] == 11 && out[2] == 12,
          "guard values ge");
    uint64_t sum = 0;
    uint64_t want = 0;
    for (uint32_t i = 0; i < 13; i++)
        want += vals[i];
    check(column_u32_sum_valid(&c, 0, 13, &sum) == 0 && sum == want,
          "guard values sum");

    unsigned char *m2 = mmap(NULL, len, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (m2 == MAP_FAILED) { check(0, "mmap bitmap"); munmap(m, len); return; }
    if (mprotect(m2 + ps, (size_t)ps, PROT_NONE) != 0) {
        check(0, "mprotect bitmap");
        munmap(m, len);
        munmap(m2, len);
        return;
    }
    uint32_t *bm = (uint32_t *)(m2 + ps - 4);
    *bm = 0x00000FFFu; /* rows 0..11 valid, row 12 invalid */
    column_u32 cv = {vals, bm, 13, 12};
    check(column_u32_scan_ge(&cv, 0, 0, 13, out, 13, &st) == 0 &&
              st.count == 12,
          "guard validity ge");
    sum = 123;
    want = 0;
    for (uint32_t i = 0; i < 12; i++)
        want += vals[i];
    check(column_u32_sum_valid(&cv, 0, 13, &sum) == 0 && sum == want,
          "guard validity sum");
    check(column_u32_scan_lt(&cv, 100, 5, 13, out, 13, &st) == 0 &&
              st.count == 7,
          "guard validity tail");
    munmap(m2, len);
    munmap(m, len);
}

static void randomized(void) {
    uint32_t *vals = malloc(sizeof(uint32_t) * MAXROWS);
    uint32_t *bitmap = calloc((MAXROWS + 31) / 32, sizeof(uint32_t));
    if (!vals || !bitmap) { check(0, "random alloc"); exit(2); }
    static const uint32_t specials[] = {0,          1,          0x7FFFFFFFu,
                                        0x80000000u, 0xFFFFFFFEu, 0xFFFFFFFFu};
    unsigned nspecial = sizeof specials / sizeof specials[0];

    for (int iter = 0; iter < 400; iter++) {
        uint64_t rows = iter < 4 ? (iter == 0 ? 10000 : (uint64_t)(iter * 17))
                                 : rnd64() % (MAXROWS + 1);
        uint64_t words = (rows + 31) / 32;
        for (uint64_t i = 0; i < rows; i++)
            vals[i] = (rnd64() & 3) ? rnd32() : specials[rnd64() % nspecial];
        memset(bitmap, 0, words * sizeof(uint32_t));
        int mode = iter % 4;
        column_u32 c = {vals, NULL, rows, rows};
        if (mode == 1 || mode == 2) {
            for (uint64_t w = 0; w < words; w++)
                bitmap[w] = mode == 1 ? (uint32_t)rnd64() : 0xFFFFFFFFu;
            c.validity = bitmap;
            c.valid_rows = 0;
            for (uint64_t i = 0; i < rows; i++)
                c.valid_rows += (uint64_t)row_valid(&c, i);
        }
        for (int p = 0; p < 3; p++) {
            uint64_t s = rnd64() % (rows + 1);
            uint64_t e = s + rnd64() % (rows - s + 1);
            uint32_t v = (rnd64() & 1) && rows
                             ? vals[rnd64() % rows]
                             : specials[rnd64() % nspecial];
            uint64_t cap;
            switch ((int)(rnd64() % 5)) {
            case 0: cap = 0; break;
            case 1: cap = 1; break;
            case 2: cap = rnd64() % 8; break;
            case 3: cap = rnd64() % 200; break;
            default: cap = (rows - s) + 1; break;
            }
            cmp_scan("random", &c, p, v, s, e, cap);
        }
        uint64_t s = rnd64() % (rows + 1);
        uint64_t e = s + rnd64() % (rows - s + 1);
        cmp_sum("random sum", &c, s, e);
    }

    /* Saturated u32 values: the exact u64 total, well past 32-bit range. */
    for (uint64_t i = 0; i < 10000; i++)
        vals[i] = 0xFFFFFFFFu;
    column_u32 big = {vals, NULL, 10000, 10000};
    uint64_t sum = 0;
    check(column_u32_sum_valid(&big, 0, 10000, &sum) == 0 &&
              sum == 4294967295ULL * 10000ULL,
          "large sum");
    cmp_sum("large sum oracle", &big, 0, 10000);
    cmp_scan("large scan cap", &big, 0, 0xFFFFFFFFu, 0, 10000, 3);

    free(bitmap);
    free(vals);
}

int main(void) {
    basic_cases();
    validity_cases();
    tail_widths();
    extremes();
    capacity_cases();
    empty_cases();
    interleaved_columns();
    guard_pages();
    randomized();
    if (failures) {
        printf("column_scan_u32: %d failures\n", failures);
        return 1;
    }
    printf("column_scan_u32: all tests passed\n");
    return 0;
}

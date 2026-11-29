/* csr_f32_test.c - canonical CSR validation and merge-path SpMV parts.
 *
 * Every matrix runs through spmv_csr_f32 and through plan/parts/merge for
 * parts 1..16 in serial, permuted and threaded schedules (W = 1..8 on the
 * representative matrices). y must match, bit for bit, the reproducible-sum
 * reference: per row, the binary64 products a*x[c] summed unsplit by
 * repro_reduce_f64 and rounded once to f32. That reference is checked in
 * turn against an independent long double sum (tolerance) and, for small
 * integer data whose sums are exact, against the exact value. The merge path
 * is recomputed here by walking it item by item, to assert that the
 * matrices really split rows across 3+ parts and hold empty rows, and to
 * place column-order violations exactly at part boundaries.
 */
#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "parts_harness.h"

typedef struct {
    uint64_t rows, cols, nnz;
    uint32_t *off, *col;
    float *val;
} Csr;

typedef struct {
    PartsHeader h;
    const Csr *m;
    const float *x;
    float *y;
} SpmvCtx;

extern int csr_validate_f32(const Csr *m);
extern int spmv_csr_f32(const Csr *m, const float *x, float *y);
extern int spmv_csr_f32_plan(void *ctx, uint32_t parts);
extern int spmv_csr_f32_part(void *ctx, uint32_t part, void *work);
extern int spmv_csr_f32_merge(void *ctx);
extern int repro_reduce_f64_init(void *acc);
extern int repro_reduce_f64_accumulate(void *acc, const double *v, size_t n);
extern double repro_reduce_f64_value(const void *acc);

#define REPRO_BYTES 8224
#define PART_WORK (REPRO_BYTES + 64 * 8)

static int failures;
static void check(int c, const char *what, const char *name)
{
    if (!c) {
        printf("FAIL %s: %s\n", name, what);
        failures++;
    }
}

static uint64_t rng = 0x243f6a8885a308d3ULL;
static uint64_t next(void)
{
    rng ^= rng >> 12;
    rng ^= rng << 25;
    rng ^= rng >> 27;
    return rng * 0x2545F4914F6CDD1DULL;
}

static uint32_t bits(float f)
{
    uint32_t u;
    memcpy(&u, &f, 4);
    return u;
}

/* f32 with a random sign, mantissa and an exponent in [lo, hi]. */
static float rand_f32(int lo, int hi)
{
    float m = 1.0f + (float)(next() >> 41) / 8388608.0f;
    float v = ldexpf(m, lo + (int)(next() % (uint64_t)(hi - lo + 1)));
    return (next() & 1) ? -v : v;
}

/* Reproducible-sum reference: y[r] = f32(value(repro(products of row r))). */
static void reference(const Csr *m, const float *x, float *y)
{
    static _Alignas(16) unsigned char acc[REPRO_BYTES];
    double *p = malloc((m->nnz ? m->nnz : 1) * sizeof *p);
    for (uint64_t r = 0; r < m->rows; r++) {
        uint32_t s = m->off[r], e = m->off[r + 1];
        for (uint32_t j = s; j < e; j++)
            p[j - s] = (double)m->val[j] * (double)x[m->col[j]];
        repro_reduce_f64_init(acc);
        repro_reduce_f64_accumulate(acc, p, e - s);
        y[r] = (float)repro_reduce_f64_value(acc);
    }
    free(p);
}

/* Independent check of the reference: long double sum and IEEE specials. */
static void check_accuracy(const Csr *m, const float *x, const float *y,
                           const char *name)
{
    for (uint64_t r = 0; r < m->rows; r++) {
        long double s = 0, mag = 0;
        int nan = 0, pinf = 0, ninf = 0;
        for (uint32_t j = m->off[r]; j < m->off[r + 1]; j++) {
            long double p = (long double)m->val[j] * x[m->col[j]];
            if (isnan(p))
                nan = 1;
            else if (isinf(p))
                *(p > 0 ? &pinf : &ninf) = 1;
            else {
                s += p;
                mag += fabsl(p);
            }
        }
        if (nan || (pinf && ninf)) {
            check(bits(y[r]) == 0x7FC00000u, "canonical NaN", name);
            continue;
        }
        if (pinf || ninf) {
            check(isinf(y[r]) && (y[r] > 0) == pinf, "infinity", name);
            continue;
        }
        if (fabsl(s) >= (long double)FLT_MAX + 0x1p103L) {
            check(isinf(y[r]) && (y[r] > 0) == (s > 0), "overflow", name);
            continue;
        }
        long double err = fabsl((long double)y[r] - s);
        long double ulp = 0x1p-149L;
        if (s != 0 && ilogbl(fabsl(s)) - 23 > -149)
            ulp = ldexpl(1.0L, ilogbl(fabsl(s)) - 23);
        check(err <= 0.5L * ulp * (1 + 0x1p-20L) + 1e-15L * mag, "accuracy",
              name);
        if (mag == 0)
            check(bits(y[r]) == 0, "all-zero products give +0", name);
    }
}

/* Merge-path coordinate of diagonal d, walked item by item. */
static void path_walk(const Csr *m, uint64_t d, uint64_t *i, uint64_t *j)
{
    uint64_t a = 0, b = 0;
    for (uint64_t k = 0; k < d; k++) {
        if (a < m->rows && m->off[a + 1] <= b)
            a++;
        else
            b++;
    }
    *i = a;
    *j = b;
}

static uint64_t expected_parts(const Csr *m, uint32_t parts)
{
    uint64_t total = m->rows + m->nnz;
    if (total == 0)
        return 1;
    return parts < total ? parts : total;
}

static int run_parts(const Csr *m, const float *x, float *y, uint32_t parts,
                     int mode, unsigned threads, uint64_t seed,
                     const char *name)
{
    SpmvCtx c = { { 0 }, m, x, y };
    int rc = spmv_csr_f32_plan(&c, parts);
    if (rc)
        return rc;
    uint64_t p = expected_parts(m, parts);
    check(c.h.parts == p, "plan parts", name);
    check(c.h.phase == 0, "plan phase", name);
    check(c.h.part_work == PART_WORK, "plan part work", name);
    check(c.h.shared_work == 2 * (p - 1) * REPRO_BYTES, "plan shared work",
          name);
    void *shared = malloc(c.h.shared_work ? c.h.shared_work : 1);
    memset(shared, 0x5a, c.h.shared_work);
    c.h.shared = shared;
    rc = parts_drive(&c, spmv_csr_f32_part, spmv_csr_f32_merge, mode,
                     threads, seed);
    free(shared);
    return rc;
}

/* Single call plus every parts count and schedule; all must equal ref. */
static void check_matrix(const Csr *m, const float *x, const char *name,
                         unsigned wmax)
{
    check(csr_validate_f32(m) == 0, "valid", name);
    uint64_t rows = m->rows ? m->rows : 1;
    float *ref = malloc(rows * 4), *y = malloc(rows * 4);
    reference(m, x, ref);
    check_accuracy(m, x, ref, name);
    memset(y, 0xa5, rows * 4);
    check(spmv_csr_f32(m, x, y) == 0, "single call status", name);
    check(memcmp(y, ref, m->rows * 4) == 0, "single call bits", name);
    for (uint32_t parts = 1; parts <= 16; parts++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned lo = 1, hi = 1;
            if (mode == PARTS_THREADS) {
                lo = wmax >= 8 ? 1 : 3;
                hi = wmax;
            }
            for (unsigned w = lo; w <= hi; w += (wmax >= 8 ? 1 : 5)) {
                memset(y, 0xa5, rows * 4);
                int rc = run_parts(m, x, y, parts, mode, w,
                                   parts * 977u + (unsigned)mode * 31u + w,
                                   name);
                check(rc == 0, "parts status", name);
                check(memcmp(y, ref, m->rows * 4) == 0, "parts bits", name);
            }
        }
    free(ref);
    free(y);
}

static void build(Csr *m, uint64_t rows, uint64_t cols, const uint32_t *len)
{
    m->rows = rows;
    m->cols = cols;
    m->off = malloc((rows + 1) * 4);
    m->off[0] = 0;
    for (uint64_t r = 0; r < rows; r++)
        m->off[r + 1] = m->off[r] + len[r];
    m->nnz = m->off[rows];
    m->col = malloc((m->nnz ? m->nnz : 1) * 4);
    m->val = malloc((m->nnz ? m->nnz : 1) * 4);
    uint8_t *used = malloc(cols ? cols : 1);
    for (uint64_t r = 0; r < rows; r++) {
        /* A random distinct sorted column set per row. */
        memset(used, 0, cols);
        for (uint32_t k = 0; k < len[r];) {
            uint64_t c = next() % cols;
            if (!used[c]) {
                used[c] = 1;
                k++;
            }
        }
        uint32_t j = m->off[r];
        for (uint64_t c = 0; c < cols; c++)
            if (used[c])
                m->col[j++] = (uint32_t)c;
    }
    free(used);
}

static void release(Csr *m)
{
    free(m->off);
    free(m->col);
    free(m->val);
}

/* Rows split into 3+ pieces and empty rows at parts = P (coverage). */
static void coverage(const Csr *m, uint32_t parts, int *long_rows,
                     int *empty_rows)
{
    uint64_t p = expected_parts(m, parts), total = m->rows + m->nnz;
    uint64_t *bi = malloc(p * 8), *bj = malloc(p * 8);
    for (uint64_t t = 1; t < p; t++)
        path_walk(m, t * total / p, &bi[t], &bj[t]);
    *long_rows = 0;
    *empty_rows = 0;
    for (uint64_t r = 0; r < m->rows; r++) {
        int inside = 0;
        for (uint64_t t = 1; t < p; t++)
            if (bi[t] == r && bj[t] > m->off[r] && bj[t] < m->off[r + 1])
                inside++;
        if (inside >= 2)
            (*long_rows)++;
        if (m->off[r] == m->off[r + 1])
            (*empty_rows)++;
    }
    free(bi);
    free(bj);
}

static void test_known_answer(void)
{
    uint32_t off[] = { 0, 2, 2, 5, 7 };
    uint32_t col[] = { 1, 3, 0, 2, 4, 1, 4 };
    float val[] = { 2, 3, 1, 4, 5, 6, 7 };
    float x[] = { 1, 2, 3, 4, 5 };
    float y[4];
    Csr m = { 4, 5, 7, off, col, val };
    const char *n = "known answer";
    check(csr_validate_f32(&m) == 0, "validate", n);
    check(spmv_csr_f32(&m, x, y) == 0, "status", n);
    check(bits(y[0]) == 0x41800000u && bits(y[1]) == 0 &&
          bits(y[2]) == 0x42180000u && bits(y[3]) == 0x423C0000u,
          "values 16 0 38 47", n);
    check(csr_validate_f32(&m) == 0, "validation is read-only", n);
    check_matrix(&m, x, n, 8);

    /* Each invalid form is rejected by validation and by every split. */
    struct { uint32_t *p; uint32_t v; const char *what; } bad[] = {
        { &off[0], 1, "first offset nonzero" },
        { &off[4], 6, "last offset differs from nnz" },
        { &off[2], 1, "offsets decrease" },
        { &off[3], 8, "offset beyond nnz" },
        { &col[0], 5, "column out of range" },
        { &col[1], 1, "duplicate column" },
        { &col[3], 0, "columns decrease" },
    };
    for (unsigned b = 0; b < sizeof bad / sizeof bad[0]; b++) {
        uint32_t keep = *bad[b].p;
        *bad[b].p = bad[b].v;
        check(csr_validate_f32(&m) == 1, bad[b].what, "validate");
        check(spmv_csr_f32(&m, x, y) == 1, bad[b].what, "single call");
        for (uint32_t parts = 1; parts <= 11; parts++)
            for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++)
                check(run_parts(&m, x, y, parts, mode, 4, parts + b, "bad")
                          == 1, bad[b].what, "parts");
        *bad[b].p = keep;
    }

    /* Vectors: aliasing or overlap, and missing pointers. */
    float buf[16] = { 1, 2, 3, 4, 5 };
    check(spmv_csr_f32(&m, x, (float *)x) == 1, "y aliases x", n);
    check(spmv_csr_f32(&m, buf, buf + 4) == 1, "y overlaps x end", n);
    check(spmv_csr_f32(&m, buf + 3, buf) == 1, "x overlaps y end", n);
    check(spmv_csr_f32(&m, buf, buf + 5) == 0, "adjacent x then y", n);
    check(spmv_csr_f32(&m, buf + 4, buf) == 0, "adjacent y then x", n);
    check(spmv_csr_f32(&m, NULL, y) == 1, "null x", n);
    check(spmv_csr_f32(&m, x, NULL) == 1, "null y", n);
    check(spmv_csr_f32(NULL, x, y) == 1, "null matrix", n);
    m.col = NULL;
    check(spmv_csr_f32(&m, x, y) == 1, "null column IDs", n);
    m.col = col;
    m.val = NULL;
    check(spmv_csr_f32(&m, x, y) == 1, "null values", n);
    m.val = val;
    m.off = NULL;
    check(spmv_csr_f32(&m, x, y) == 1, "null offsets", n);
    m.off = off;
    m.nnz = 0x100000000ULL;
    check(spmv_csr_f32(&m, x, y) == 1, "nnz beyond u32", n);
    m.nnz = 7;
    m.rows = 1ULL << 62;
    check(spmv_csr_f32(&m, x, y) == 1, "rows beyond 2^62", n);
    m.rows = 4;

    /* Plan and part arguments. */
    SpmvCtx c = { { 0 }, &m, x, y };
    check(spmv_csr_f32_plan(NULL, 4) == 1, "plan null ctx", n);
    check(spmv_csr_f32_plan(&c, 0) == 1, "plan zero parts", n);
    check(spmv_csr_f32_plan(&c, 3) == 0, "plan", n);
    check(spmv_csr_f32_part(&c, 3, NULL) == 1, "part out of range", n);
    check(spmv_csr_f32_plan(&c, 1000) == 0 && c.h.parts == 11,
          "parts capped by path items", n);
}

/* Merrill and Garland's merge-path binary search, transcribed: with invalid
 * offsets it can place part boundaries backwards, which plan must reject. */
static void path_search(const Csr *m, uint64_t d, uint64_t *i, uint64_t *j)
{
    uint64_t lo = d > m->nnz ? d - m->nnz : 0, hi = d < m->rows ? d : m->rows;
    while (lo < hi) {
        uint64_t p = (lo + hi) / 2;
        if (m->off[p + 1] <= d - p - 1)
            lo = p + 1;
        else
            hi = p;
    }
    *i = lo;
    *j = d - lo;
}

static void test_invalid_offsets(void)
{
    /* Decreasing offsets whose overlapping rows still have increasing
     * columns: only the offset order check rejects them. */
    uint32_t off[] = { 0, 3, 1, 4 };
    uint32_t col[] = { 0, 1, 2, 3 };
    float val[] = { 1, 2, 3, 4 }, x[4] = { 1, 1, 1, 1 }, y[3];
    Csr m = { 3, 4, 4, off, col, val };
    check(csr_validate_f32(&m) == 1, "validate", "overlapping rows");
    check(spmv_csr_f32(&m, x, y) == 1, "single call", "overlapping rows");
    for (uint32_t parts = 1; parts <= 8; parts++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++)
            check(run_parts(&m, x, y, parts, mode, 3, parts, "overlap") == 1,
                  "parts", "overlapping rows");

    /* Random offsets with valid ends over globally increasing columns, so
     * only offset checks can fail: every split rejects them, and plan
     * itself rejects the splits whose boundaries go backwards. */
    enum { ROWS = 24, NNZ = 40 };
    uint32_t o[ROWS + 1], c[NNZ];
    float v[NNZ], xx[NNZ], yy[ROWS];
    for (int j = 0; j < NNZ; j++) {
        c[j] = (uint32_t)j;
        v[j] = 1.0f;
        xx[j] = 1.0f;
    }
    Csr r = { ROWS, NNZ, NNZ, o, c, v };
    uint64_t total = ROWS + NNZ;
    int backwards = 0;
    for (int trial = 0; trial < 300; trial++) {
        o[0] = 0;
        o[ROWS] = NNZ;
        int valid = 1;
        for (int k = 1; k < ROWS; k++)
            o[k] = (uint32_t)(next() % (NNZ + 1));
        for (int k = 0; k < ROWS; k++)
            valid &= o[k] <= o[k + 1];
        if (valid)
            continue;
        check(csr_validate_f32(&r) == 1, "validate", "random offsets");
        for (uint32_t parts = 1; parts <= 16; parts++) {
            uint64_t pi = 0, pj = 0;
            int monotone = 1;
            for (uint64_t t = 1; t < parts; t++) {
                uint64_t i, j;
                path_search(&r, t * total / parts, &i, &j);
                monotone &= i >= pi && j >= pj;
                pi = i;
                pj = j;
            }
            if (!monotone) {
                SpmvCtx cc = { { 0 }, &r, xx, yy };
                backwards++;
                check(spmv_csr_f32_plan(&cc, parts) == 1,
                      "plan rejects backwards boundaries", "random offsets");
            }
            check(run_parts(&r, xx, yy, parts, (trial + (int)parts) % 3, 4,
                            (uint64_t)trial * 16 + parts, "random offsets")
                      == 1, "parts reject", "random offsets");
        }
    }
    check(backwards > 0, "some split has backwards boundaries",
          "random offsets");
}

static void test_empty(void)
{
    /* nnz = 0: rows of +0; with no columns x may be NULL. */
    uint32_t off[8] = { 0 };
    float x[3] = { 1, 2, 3 };
    Csr m = { 7, 3, 0, off, NULL, NULL };
    check_matrix(&m, x, "all rows empty", 3);
    m.cols = 0;
    float y[7];
    memset(y, 0xff, sizeof y);
    check(spmv_csr_f32(&m, NULL, y) == 0, "no columns status", "empty");
    for (int r = 0; r < 7; r++)
        check(bits(y[r]) == 0, "no columns gives +0", "empty");
    check_matrix(&m, NULL, "no columns", 3);
    off[3] = 1;
    check(csr_validate_f32(&m) == 1, "nonzero offset", "empty validate");
    check(spmv_csr_f32(&m, NULL, y) == 1, "nonzero offset", "empty");
    off[3] = 0;
    /* No rows: nothing is written, y may be NULL. */
    m.rows = 0;
    m.cols = 3;
    check(spmv_csr_f32(&m, x, NULL) == 0, "no rows", "empty");
    check(run_parts(&m, x, NULL, 5, PARTS_THREADS, 4, 9, "no rows") == 0,
          "no rows parts", "empty");
}

/* Mixed rows: empty, short, and rows longer than a part share. */
static void test_mixed(void)
{
    enum { ROWS = 300, COLS = 2000 };
    uint32_t len[ROWS];
    for (int r = 0; r < ROWS; r++) {
        uint64_t k = next() % 10;
        len[r] = k < 3 ? 0 : k < 6 ? 1 : k < 9 ? 2 + (uint32_t)(next() % 9)
                                            : 20 + (uint32_t)(next() % 60);
    }
    len[0] = len[1] = 0;
    len[ROWS - 1] = 0;
    len[40] = 1500;
    len[41] = 0;
    len[42] = 900;
    len[200] = 1200;
    Csr m;
    build(&m, ROWS, COLS, len);
    float *x = malloc(COLS * 4);
    for (int c = 0; c < COLS; c++)
        x[c] = rand_f32(-8, 8);
    for (uint64_t j = 0; j < m.nnz; j++)
        m.val[j] = rand_f32(-12, 12);
    int long_rows, empty_rows;
    coverage(&m, 16, &long_rows, &empty_rows);
    check(long_rows >= 3 && empty_rows >= 40, "coverage", "mixed");
    check_matrix(&m, x, "mixed", 8);

    /* Strict column order is checked across every part boundary: make the
     * first nonzero of each part equal to its predecessor in the row. */
    float *y = malloc(ROWS * 4);
    for (uint32_t parts = 2; parts <= 16; parts += 7) {
        uint64_t total = m.rows + m.nnz;
        for (uint32_t t = 1; t < parts; t++) {
            uint64_t i, j;
            path_walk(&m, t * total / parts, &i, &j);
            if (i >= m.rows || j <= m.off[i] || j >= m.off[i + 1])
                continue;
            uint32_t keep = m.col[j];
            m.col[j] = m.col[j - 1];
            check(run_parts(&m, x, y, parts, PARTS_THREADS, 4, t, "mixed")
                      == 1, "duplicate at a part boundary", "mixed");
            m.col[j] = keep;
        }
    }
    free(y);
    free(x);
    release(&m);
}

/* One row holding every nonzero: every part is inside it. */
static void test_single_row(void)
{
    uint32_t len[1] = { 1000 };
    Csr m;
    build(&m, 1, 1500, len);
    float *x = malloc(1500 * 4);
    for (int c = 0; c < 1500; c++)
        x[c] = rand_f32(-20, 20);
    for (uint64_t j = 0; j < m.nnz; j++)
        m.val[j] = rand_f32(-20, 20);
    check_matrix(&m, x, "single row", 8);
    free(x);
    release(&m);
}

/* Small integers: every row sum is exact in f32, so y equals it exactly. */
static void test_exact_integers(void)
{
    enum { ROWS = 120, COLS = 300 };
    uint32_t len[ROWS];
    for (int r = 0; r < ROWS; r++)
        len[r] = (uint32_t)(next() % 40);
    len[7] = 250;
    Csr m;
    build(&m, ROWS, COLS, len);
    float *x = malloc(COLS * 4), *y = malloc(ROWS * 4);
    for (int c = 0; c < COLS; c++)
        x[c] = (float)((int)(next() % 17) - 8);
    for (uint64_t j = 0; j < m.nnz; j++)
        m.val[j] = (float)((int)(next() % 33) - 16);
    check_matrix(&m, x, "exact integers", 3);
    check(run_parts(&m, x, y, 13, PARTS_PERMUTED, 1, 5, "exact") == 0,
          "status", "exact integers");
    for (int r = 0; r < ROWS; r++) {
        int64_t s = 0;
        for (uint32_t j = m.off[r]; j < m.off[r + 1]; j++)
            s += (int64_t)m.val[j] * (int64_t)x[m.col[j]];
        check(bits(y[r]) == bits((float)s), "exact sum", "exact integers");
    }
    free(x);
    free(y);
    release(&m);
}

/* Exact cancellation, wide exponents and IEEE specials, split anywhere.
 * Every nonzero has its own column, so x is set per product. */
static void test_specials(void)
{
    enum { ROWS = 12, NNZ = 70 };
    static const uint32_t len[ROWS] = { 3, 0, 5, 4, 2, 2, 3, 0, 40, 6, 3, 2 };
    uint32_t off[ROWS + 1], col[NNZ];
    float v[NNZ], x[NNZ], y[ROWS];
    off[0] = 0;
    for (int r = 0; r < ROWS; r++)
        off[r + 1] = off[r] + len[r];
    for (int j = 0; j < NNZ; j++) {
        col[j] = (uint32_t)j;
        v[j] = rand_f32(-30, 30);
        x[j] = 1.0f;
    }
    const float big = 0x1p100f, inf = INFINITY;
    /* row 0 [0,3): 2^100 + 1 - 2^100 = 1 exactly (sequential f32 gives 0) */
    v[0] = big; v[1] = 1.0f; v[2] = -big;
    /* row 2 [3,8): products of 2^200 cancel, leaving 2^-100 */
    v[3] = big; v[4] = big; v[5] = 0x1p-100f; v[6] = -big; v[7] = -big;
    x[3] = big; x[4] = big; x[6] = big; x[7] = big;
    /* row 3: NaN; row 4: +Inf; row 5: +Inf and -Inf; row 6: Inf * 0 */
    v[9] = NAN;
    v[13] = inf;
    v[14] = inf; v[15] = -inf;
    v[16] = inf; x[16] = 0.0f;
    /* row 8 [19,59): subnormal products, then a sum beyond f32 range */
    for (int j = 19; j < 39; j++)
        v[j] = 0x1p-140f;
    v[39] = v[40] = v[41] = 0x1p127f;
    v[42] = -0x1p-149f;
    /* row 9 [59,65): zeros of both signs give +0 */
    for (int j = 59; j < 65; j++)
        v[j] = (j & 1) ? -0.0f : 0.0f;
    /* row 10 [65,68): -2^-160 rounds to -0 in f32 */
    v[65] = -0x1p-100f; x[65] = 0x1p-60f; v[66] = 0.0f; v[67] = 0.0f;
    Csr m = { ROWS, NNZ, NNZ, off, col, v };
    check_matrix(&m, x, "specials", 8);
    check(spmv_csr_f32(&m, x, y) == 0, "status", "specials");
    check(bits(y[0]) == bits(1.0f), "exact cancellation", "specials");
    check(bits(y[2]) == bits(0x1p-100f), "cancellation beyond f32",
          "specials");
    check(bits(y[3]) == 0x7FC00000u && bits(y[5]) == 0x7FC00000u &&
          bits(y[6]) == 0x7FC00000u, "canonical NaN", "specials");
    check(bits(y[4]) == 0x7F800000u && bits(y[8]) == 0x7F800000u,
          "infinity", "specials");
    check(bits(y[1]) == 0 && bits(y[7]) == 0 && bits(y[9]) == 0,
          "empty rows and zeros give +0", "specials");
    check(bits(y[10]) == 0x80000000u, "tiny negative rounds to -0",
          "specials");
}

int main(void)
{
    test_known_answer();
    test_invalid_offsets();
    test_empty();
    test_mixed();
    test_single_row();
    test_exact_integers();
    test_specials();
    if (failures) {
        printf("csr_f32: %d failures\n", failures);
        return 1;
    }
    printf("csr_f32: all tests passed\n");
    return 0;
}

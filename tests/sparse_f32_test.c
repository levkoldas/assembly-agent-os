#include <stdio.h>
#include <stdint.h>
#include <string.h>

#define MAXR 8
#define MAXC 8
#define MAXE 64

typedef struct {
    uint32_t row, col;
    float value;
    uint32_t reserved;
} Coo;

typedef struct {
    uint64_t rows, cols, nnz;
    uint32_t *offsets;
    uint32_t *columns;
    float *values;
} Csr;

extern int coo_to_csr_f32(const void *coo, uint64_t count, uint64_t rows,
                          uint64_t cols, uint32_t *out_offsets,
                          uint32_t *out_columns, float *out_values,
                          uint64_t capacity, uint64_t *out_nnz,
                          void *scratch);
extern int sparse_csr_validate_f32(uint64_t rows, uint64_t cols,
                            const uint32_t *offsets, const uint32_t *columns,
                            const float *values, uint64_t nnz);
extern int spgemm_csr_f32(const Csr *a, const Csr *b, Csr *c, void *scratch);

static int failures;

static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static uint32_t rng_state;
static uint32_t rnd(void) {
    rng_state = rng_state * 1664525u + 1013904223u;
    return rng_state >> 8;
}

static int float_ok(float got, float want, int exact) {
    if (exact) return got == want;
    if (want == 0.0f) return got == 0.0f;
    {
        float d = got - want;
        float e = want;
        if (d < 0.0f) d = -d;
        if (e < 0.0f) e = -e;
        return d / e <= 1e-6f;
    }
}

static void coo_dense(const Coo *e, uint64_t n, uint64_t rows, uint64_t cols,
                      float *dense, unsigned char *present) {
    uint64_t i, k;
    for (i = 0; i < rows * cols; i++) { dense[i] = 0.0f; present[i] = 0; }
    for (i = 0; i < n; i++) {
        k = (uint64_t)e[i].row * cols + e[i].col;
        dense[k] += e[i].value;
        present[k] = 1;
    }
}

/* Verify canonical structure and values against a dense reference. */
static int verify_csr(const Csr *c, const float *dense,
                      const unsigned char *present, int exact) {
    int errs = 0;
    uint64_t r, j;
    if (c->offsets[0] != 0) errs++;
    if (c->offsets[c->rows] != c->nnz) errs++;
    for (r = 0; r < c->rows; r++) {
        uint32_t p;
        if (c->offsets[r] > c->offsets[r + 1]) errs++;
        for (p = c->offsets[r]; p < c->offsets[r + 1]; p++) {
            uint32_t col;
            if (p >= c->nnz) { errs++; break; }
            col = c->columns[p];
            if (col >= c->cols) errs++;
            if (!present[r * c->cols + col]) errs++;
            if (!float_ok(c->values[p], dense[r * c->cols + col], exact)) errs++;
            if (p > c->offsets[r] && col <= c->columns[p - 1]) errs++;
        }
    }
    for (r = 0; r < c->rows; r++) {
        for (j = 0; j < c->cols; j++) {
            if (present[r * c->cols + j]) {
                uint32_t p;
                int found = 0;
                for (p = c->offsets[r]; p < c->offsets[r + 1]; p++)
                    if (c->columns[p] == j) found = 1;
                if (!found) errs++;
            }
        }
    }
    return errs;
}

/* Build canonical CSR from a dense row-major array, ignoring zero values. */
static int make_csr(const float *d, uint64_t rows, uint64_t cols, Csr *out,
                    Coo *coo, uint32_t *off, uint32_t *col, float *val,
                    void *coo_scratch) {
    uint64_t n = 0, r, c, nnz = 0;
    int rc;
    for (r = 0; r < rows; r++) {
        for (c = 0; c < cols; c++) {
            if (d[r * cols + c] != 0.0f) {
                coo[n].row = (uint32_t)r;
                coo[n].col = (uint32_t)c;
                coo[n].value = d[r * cols + c];
                coo[n].reserved = 0;
                n++;
            }
        }
    }
    rc = coo_to_csr_f32(coo, n, rows, cols, off, col, val, n, &nnz, coo_scratch);
    out->rows = rows;
    out->cols = cols;
    out->nnz = nnz;
    out->offsets = off;
    out->columns = col;
    out->values = val;
    return rc;
}

/* Dense reference SpGEMM in the same accumulation order as the kernel:
   ascending A column (= ascending k). */
static void dense_spgemm_ref(const Csr *a, const Csr *b, uint64_t cols,
                             float *dense, unsigned char *present) {
    uint64_t i;
    for (i = 0; i < a->rows * cols; i++) { dense[i] = 0.0f; present[i] = 0; }
    for (i = 0; i < a->rows; i++) {
        uint32_t p;
        for (p = a->offsets[i]; p < a->offsets[i + 1]; p++) {
            uint32_t q, brow = a->columns[p];
            float av = a->values[p];
            for (q = b->offsets[brow]; q < b->offsets[brow + 1]; q++) {
                uint64_t idx = i * cols + b->columns[q];
                dense[idx] += av * b->values[q];
                present[idx] = 1;
            }
        }
    }
}

static void test_coo_basic(void) {
    Coo e[5] = {
        {2, 1, 1.5f, 0}, {1, 0, 2.0f, 0}, {2, 1, 2.5f, 0},
        {0, 3, 4.0f, 0}, {1, 0, -1.0f, 0}
    };
    uint32_t off[4], col[3];
    float val[3];
    uint64_t nnz = 0xDEADBEEF;
    unsigned char scratch[5 * 16];
    int i;

    check(coo_to_csr_f32(e, 5, 3, 4, off, col, val, 3, &nnz, scratch) == 0,
          "coo basic status");
    check(nnz == 3, "coo basic nnz");
    check(off[0] == 0 && off[1] == 1 && off[2] == 2 && off[3] == 3,
          "coo basic offsets");
    check(col[0] == 3 && col[1] == 0 && col[2] == 1, "coo basic columns");
    check(val[0] == 4.0f && val[1] == 1.0f && val[2] == 4.0f, "coo basic values");

    /* Capacity failure must not write any output. */
    for (i = 0; i < 4; i++) off[i] = 0xA5A5A5A5u;
    for (i = 0; i < 3; i++) { col[i] = 0xA5A5A5A5u; val[i] = 123.5f; }
    nnz = 0x1122334455667788ULL;
    check(coo_to_csr_f32(e, 5, 3, 4, off, col, val, 2, &nnz, scratch) == 1,
          "coo capacity status");
    check(nnz == 0x1122334455667788ULL, "coo capacity nnz untouched");
    check(off[0] == 0xA5A5A5A5u && off[3] == 0xA5A5A5A5u,
          "coo capacity offsets untouched");
    check(col[0] == 0xA5A5A5A5u && col[2] == 0xA5A5A5A5u,
          "coo capacity columns untouched");
    check(val[0] == 123.5f && val[2] == 123.5f, "coo capacity values untouched");

    /* Empty matrix. */
    {
        uint32_t eoff[3] = {7, 7, 7};
        uint64_t ennz = 77;
        check(coo_to_csr_f32(NULL, 0, 2, 5, eoff, NULL, NULL, 0, &ennz, NULL) == 0,
              "coo empty status");
        check(ennz == 0 && eoff[0] == 0 && eoff[1] == 0 && eoff[2] == 0,
              "coo empty contents");
    }
    {
        uint32_t zoff[1] = {9};
        uint64_t znnz = 5;
        check(coo_to_csr_f32(NULL, 0, 0, 0, zoff, NULL, NULL, 0, &znnz, NULL) == 0,
              "coo zero rows status");
        check(znnz == 0 && zoff[0] == 0, "coo zero rows contents");
    }

    /* Invalid coordinates and null arguments. */
    {
        Coo bad[1] = {{3, 0, 1.0f, 0}};
        Coo bad2[1] = {{0, 4, 1.0f, 0}};
        uint64_t bnnz = 0;
        check(coo_to_csr_f32(bad, 1, 3, 4, off, col, val, 3, &bnnz, scratch) == 1,
              "coo row bound");
        check(coo_to_csr_f32(bad2, 1, 3, 4, off, col, val, 3, &bnnz, scratch) == 1,
              "coo col bound");
        check(coo_to_csr_f32(NULL, 1, 3, 4, off, col, val, 3, &bnnz, scratch) == 1,
              "coo null input");
        check(coo_to_csr_f32(e, 5, 3, 4, NULL, col, val, 3, &bnnz, scratch) == 1,
              "coo null offsets");
        check(coo_to_csr_f32(e, 5, 3, 4, off, col, val, 3, NULL, scratch) == 1,
              "coo null nnz");
        check(coo_to_csr_f32(e, 5, 3, 4, off, col, val, 3, &bnnz, NULL) == 1,
              "coo null scratch");
    }

    /* Duplicate coordinates that cancel keep one explicit zero entry. */
    {
        Coo z[2] = {{0, 0, 1.0f, 0}, {0, 0, -1.0f, 0}};
        uint32_t zoff[2], zcol[1];
        float zval[1];
        uint64_t znnz = 5;
        check(coo_to_csr_f32(z, 2, 1, 1, zoff, zcol, zval, 1, &znnz, scratch) == 0,
              "coo cancel status");
        check(znnz == 1 && zoff[1] == 1 && zcol[0] == 0 && zval[0] == 0.0f,
              "coo cancel kept explicit zero");
    }

    /* Stable summation: input order 1e8, 1, -1e8 must round to 0, not 1. */
    {
        Coo s[3] = {{0, 0, 1.0e8f, 0}, {0, 0, 1.0f, 0}, {0, 0, -1.0e8f, 0}};
        uint32_t soff[2], scol[1];
        float sval[1];
        uint64_t snnz = 0;
        check(coo_to_csr_f32(s, 3, 1, 1, soff, scol, sval, 1, &snnz, scratch) == 0,
              "coo stable status");
        check(snnz == 1 && sval[0] == 0.0f, "coo stable summation order");
    }

    /* Rows without entries keep equal offsets. */
    {
        Coo g[2] = {{0, 1, 1.0f, 0}, {2, 0, 5.0f, 0}};
        uint32_t goff[4], gcol[2];
        float gval[2];
        uint64_t gnnz = 0;
        check(coo_to_csr_f32(g, 2, 3, 2, goff, gcol, gval, 2, &gnnz, scratch) == 0,
              "coo empty row status");
        check(gnnz == 2 && goff[0] == 0 && goff[1] == 1 && goff[2] == 1 &&
              goff[3] == 2, "coo empty row offsets");
        check(gcol[0] == 1 && gcol[1] == 0 && gval[0] == 1.0f && gval[1] == 5.0f,
              "coo empty row entries");
    }

    /* Dense output: every coordinate of a 3x3 matrix. */
    {
        Coo d[9];
        uint32_t doff[4], dcol[9];
        float dval[9];
        uint64_t dnnz = 0;
        for (i = 0; i < 9; i++) {
            d[i].row = (uint32_t)(8 - i) / 3;
            d[i].col = (uint32_t)(8 - i) % 3;
            d[i].value = (float)(i + 1);
            d[i].reserved = 0;
        }
        check(coo_to_csr_f32(d, 9, 3, 3, doff, dcol, dval, 9, &dnnz, scratch) == 0,
              "coo dense status");
        check(dnnz == 9 && doff[0] == 0 && doff[1] == 3 && doff[2] == 6 &&
              doff[3] == 9, "coo dense offsets");
        for (i = 0; i < 9; i++) {
            uint32_t r = (uint32_t)i / 3, c = (uint32_t)i % 3;
            check(dcol[doff[r] + c] == c, "coo dense column");
            check(dval[doff[r] + c] ==
                  (float)((2 - (int)r) * 3 + (2 - (int)c) + 1),
                  "coo dense value");
        }
        check(coo_to_csr_f32(d, 9, 3, 3, doff, dcol, dval, 8, &dnnz, scratch) == 1,
              "coo dense capacity");
    }
}

static void test_coo_random(void) {
    int seed;
    for (seed = 1; seed <= 8; seed++) {
        Coo e[MAXE];
        uint32_t off[MAXR + 1], col[MAXE];
        float val[MAXE];
        unsigned char scratch[MAXE * 16];
        float dense[MAXR * MAXC];
        unsigned char present[MAXR * MAXC];
        uint64_t rows, cols, count, nnz, i;
        int rc, exact = (seed <= 5);
        rng_state = (uint32_t)seed * 2654435761u + 1u;
        rows = 1 + rnd() % MAXR;
        cols = 1 + rnd() % MAXC;
        count = rnd() % (rows * cols * 2 + 1);
        if (count > MAXE) count = MAXE;
        for (i = 0; i < count; i++) {
            e[i].row = rnd() % (uint32_t)rows;
            e[i].col = rnd() % (uint32_t)cols;
            e[i].value = exact ? (float)((int)(rnd() % 7) - 3)
                               : (float)((int)(rnd() % 201) - 100) / 16.0f;
            e[i].reserved = 0;
        }
        coo_dense(e, count, rows, cols, dense, present);
        nnz = 999;
        rc = coo_to_csr_f32(e, count, rows, cols, off, col, val, count, &nnz,
                            scratch);
        check(rc == 0, "coo random status");
        if (rc == 0) {
            Csr c = {rows, cols, nnz, off, col, val};
            check(verify_csr(&c, dense, present, exact) == 0, "coo random compare");
        }
    }
}

static void test_validate(void) {
    uint32_t off[4] = {0, 1, 2, 3};
    uint32_t col[3] = {0, 1, 2};
    float val[3] = {1.0f, 2.0f, 3.0f};
    uint32_t off_a[4] = {1, 1, 2, 3};
    uint32_t off_b[4] = {0, 1, 2, 2};
    uint32_t off_c[4] = {0, 2, 1, 3};
    uint32_t off_d[4] = {0, 1, 2, 4};
    uint32_t off_e[4] = {0, 0, 0, 0};
    uint32_t off_f[4] = {0, 0, 1, 1};
    uint32_t col_oob[3] = {0, 1, 3};
    uint32_t off_dup[4] = {0, 2, 2, 3};
    uint32_t col_dup[3] = {0, 0, 1};
    uint32_t col_desc[3] = {2, 1, 0};
    uint32_t off_single[2] = {0, 3};

    check(sparse_csr_validate_f32(3, 3, off, col, val, 3) == 0, "validate valid");
    check(sparse_csr_validate_f32(3, 3, off_a, col, val, 3) == 1, "validate start");
    check(sparse_csr_validate_f32(3, 3, off_b, col, val, 3) == 1, "validate end");
    check(sparse_csr_validate_f32(3, 3, off_c, col, val, 3) == 1, "validate monotone");
    check(sparse_csr_validate_f32(3, 3, off_d, col, val, 3) == 1, "validate end beyond nnz");
    check(sparse_csr_validate_f32(3, 3, off, col_oob, val, 3) == 1, "validate column bound");
    check(sparse_csr_validate_f32(3, 3, off_dup, col_dup, val, 3) == 1,
          "validate duplicate column");
    check(sparse_csr_validate_f32(1, 4, off_single, col_desc, val, 3) == 1,
          "validate descending column");
    check(sparse_csr_validate_f32(3, 3, off_e, NULL, NULL, 0) == 0, "validate empty");
    check(sparse_csr_validate_f32(3, 3, off_f, NULL, NULL, 0) == 1, "validate empty nonzero");
    check(sparse_csr_validate_f32(3, 3, NULL, col, val, 3) == 1, "validate null offsets");
    check(sparse_csr_validate_f32(3, 3, off, NULL, val, 3) == 1, "validate null columns");
    check(sparse_csr_validate_f32(3, 3, off, col, NULL, 3) == 1, "validate null values");
    check(sparse_csr_validate_f32(3, 3, off, col, val, 4) == 1, "validate nnz mismatch");
    check(sparse_csr_validate_f32(0, 0, off_e, NULL, NULL, 0) == 0, "validate zero rows");
}

static void test_spgemm_basic(void) {
    /* A = [[1,0,2],[0,3,0],[0,0,0],[4,0,0]]  (4x3, empty row 2)
       B = [[1,2,0,0],[0,1,1,0],[3,0,0,5]]     (3x4) */
    float da[12] = {1.0f, 0.0f, 2.0f,
                    0.0f, 3.0f, 0.0f,
                    0.0f, 0.0f, 0.0f,
                    4.0f, 0.0f, 0.0f};
    float db[12] = {1.0f, 2.0f, 0.0f, 0.0f,
                    0.0f, 1.0f, 1.0f, 0.0f,
                    3.0f, 0.0f, 0.0f, 5.0f};
    float ref[64];
    unsigned char pres[64];
    Coo coo[MAXE];
    uint32_t aoff[MAXR + 1], acol[MAXE], boff[MAXR + 1], bcol[MAXE];
    uint32_t coff[MAXR + 1], ccol[MAXE];
    float aval[MAXE], bval[MAXE], cval[MAXE];
    unsigned char coo_scratch[MAXE * 16];
    unsigned char sg_scratch[MAXC * 12];
    Csr a, b, c;
    int i;

    check(make_csr(da, 4, 3, &a, coo, aoff, acol, aval, coo_scratch) == 0,
          "spgemm make A");
    check(make_csr(db, 3, 4, &b, coo, boff, bcol, bval, coo_scratch) == 0,
          "spgemm make B");
    dense_spgemm_ref(&a, &b, 4, ref, pres);

    c.rows = 0; c.cols = 0; c.nnz = 16;
    c.offsets = coff; c.columns = ccol; c.values = cval;
    check(spgemm_csr_f32(&a, &b, &c, sg_scratch) == 0, "spgemm basic status");
    check(c.rows == 4 && c.cols == 4, "spgemm basic dims");
    check(verify_csr(&c, ref, pres, 1) == 0, "spgemm basic compare");
    check(c.nnz == 7, "spgemm basic nnz");
    check(coff[2] == coff[3], "spgemm empty row preserved");
    check(ccol[coff[0]] == 0 && cval[coff[0]] == 7.0f, "spgemm row0 col0");
    check(ccol[coff[0] + 1] == 1 && cval[coff[0] + 1] == 2.0f, "spgemm row0 col1");

    /* Dense output: A(2x3) and B(3x4) all ones. */
    {
        float oa[6], ob[12];
        for (i = 0; i < 6; i++) oa[i] = 1.0f;
        for (i = 0; i < 12; i++) ob[i] = 1.0f;
        check(make_csr(oa, 2, 3, &a, coo, aoff, acol, aval, coo_scratch) == 0,
              "spgemm dense A");
        check(make_csr(ob, 3, 4, &b, coo, boff, bcol, bval, coo_scratch) == 0,
              "spgemm dense B");
        dense_spgemm_ref(&a, &b, 4, ref, pres);
        c.nnz = 8;
        c.offsets = coff; c.columns = ccol; c.values = cval;
        check(spgemm_csr_f32(&a, &b, &c, sg_scratch) == 0, "spgemm dense status");
        check(c.nnz == 8, "spgemm dense nnz");
        check(verify_csr(&c, ref, pres, 1) == 0, "spgemm dense compare");
        for (i = 0; i < 8; i++) check(cval[i] == 3.0f, "spgemm dense value");
    }
}

static void test_spgemm_zero_and_capacity(void) {
    /* A 1x2 with a stored zero; B 2x1.  C = 0*5 + 2*3 = 6. */
    uint32_t aoff[2] = {0, 2}, acol[2] = {0, 1};
    float aval[2] = {0.0f, 2.0f};
    uint32_t boff[3] = {0, 1, 2}, bcol[2] = {0, 0};
    float bval[2] = {5.0f, 3.0f};
    uint32_t coff[2], ccol[4];
    float cval[4];
    unsigned char sg_scratch[MAXC * 12];
    Csr a = {1, 2, 2, aoff, acol, aval};
    Csr b = {2, 1, 2, boff, bcol, bval};
    Csr c = {0, 0, 4, coff, ccol, cval};
    int i;

    check(spgemm_csr_f32(&a, &b, &c, sg_scratch) == 0, "spgemm zero status");
    check(c.nnz == 1 && c.rows == 1 && c.cols == 1 && coff[0] == 0 && coff[1] == 1,
          "spgemm zero structure");
    check(ccol[0] == 0 && cval[0] == 6.0f, "spgemm stored zero term");

    /* Cancellation keeps a canonical zero entry (structurally present). */
    {
        float ac[2] = {1.0f, -1.0f};
        uint32_t bco[2] = {0, 0};
        float bcv[2] = {1.0f, 1.0f};
        Csr a2 = {1, 2, 2, aoff, acol, ac};
        Csr b2 = {2, 1, 2, boff, bco, bcv};
        c.nnz = 4; c.offsets = coff; c.columns = ccol; c.values = cval;
        check(spgemm_csr_f32(&a2, &b2, &c, sg_scratch) == 0, "spgemm cancel status");
        check(c.nnz == 1 && cval[0] == 0.0f, "spgemm cancel zero kept");
    }

    /* Capacity failure: no entry at or beyond capacity may be written. */
    {
        bcol[0] = 0; bcol[1] = 0;
        for (i = 0; i < 4; i++) { ccol[i] = 0xFFFFFFFFu; cval[i] = -12345.0f; }
        c.nnz = 0; /* capacity 0, output needs 1 */
        c.offsets = coff; c.columns = ccol; c.values = cval;
        check(spgemm_csr_f32(&a, &b, &c, sg_scratch) == 1, "spgemm cap0 status");
        check(c.nnz == 0, "spgemm cap0 nnz unchanged");
        for (i = 0; i < 4; i++) {
            check(ccol[i] == 0xFFFFFFFFu, "spgemm cap0 column untouched");
            check(cval[i] == -12345.0f, "spgemm cap0 value untouched");
        }
    }
    {
        /* Two-column row exceeds a capacity of one entry. */
        uint32_t a2off[2] = {0, 2}, a2col[2] = {0, 1};
        float a2val[2] = {1.0f, 1.0f};
        uint32_t b2off[3] = {0, 1, 2}, b2col[2] = {0, 1};
        float b2val[2] = {1.0f, 1.0f};
        Csr a2 = {1, 2, 2, a2off, a2col, a2val};
        Csr b2 = {2, 2, 2, b2off, b2col, b2val};
        for (i = 0; i < 4; i++) { ccol[i] = 0xFFFFFFFFu; cval[i] = -12345.0f; }
        c.nnz = 1; c.rows = 0; c.cols = 0;
        c.offsets = coff; c.columns = ccol; c.values = cval;
        check(spgemm_csr_f32(&a2, &b2, &c, sg_scratch) == 1, "spgemm cap status");
        check(c.nnz == 1, "spgemm cap nnz unchanged");
        check(ccol[1] == 0xFFFFFFFFu && cval[1] == -12345.0f,
              "spgemm cap beyond untouched");
        check(ccol[2] == 0xFFFFFFFFu && ccol[3] == 0xFFFFFFFFu,
              "spgemm cap tail untouched");
    }

    /* Empty product: A 3x0 times B 0x4. */
    {
        uint32_t eoff[4] = {0, 0, 0, 0};
        uint32_t boffz[1] = {0};
        uint32_t zoff[4], zcol[1];
        float zval[1];
        Csr az = {3, 0, 0, eoff, NULL, NULL};
        Csr bz = {0, 4, 0, boffz, NULL, NULL};
        Csr zc = {0, 0, 0, zoff, zcol, zval};
        check(spgemm_csr_f32(&az, &bz, &zc, sg_scratch) == 0, "spgemm empty status");
        check(zc.rows == 3 && zc.cols == 4 && zc.nnz == 0 &&
              zoff[0] == 0 && zoff[1] == 0 && zoff[2] == 0 && zoff[3] == 0,
              "spgemm empty result");
    }
}

static void test_spgemm_random(void) {
    int seed;
    for (seed = 1; seed <= 8; seed++) {
        float da[64], db[64], ref[64];
        unsigned char pres[64];
        Coo coo[MAXE];
        uint32_t aoff[MAXR + 1], acol[MAXE], boff[MAXR + 1], bcol[MAXE];
        uint32_t coff[MAXR + 1], ccol[MAXE];
        float aval[MAXE], bval[MAXE], cval[MAXE];
        uint32_t aoff0[MAXR + 1], acol0[MAXE], boff0[MAXR + 1], bcol0[MAXE];
        float aval0[MAXE], bval0[MAXE];
        unsigned char coo_scratch[MAXE * 16];
        unsigned char sg_scratch[MAXC * 12];
        Csr a, b, c;
        uint64_t ar, ak, bc, i, j;
        int exact = (seed <= 6);

        rng_state = (uint32_t)seed * 2246822519u + 7u;
        ar = 1 + rnd() % MAXR;
        ak = rnd() % MAXR;            /* may be 0 */
        bc = 1 + rnd() % MAXC;
        for (i = 0; i < 64; i++) { da[i] = 0.0f; db[i] = 0.0f; }
        for (i = 0; i < ar; i++)
            for (j = 0; j < ak; j++)
                if (rnd() % 3)
                    da[i * ak + j] = exact ? (float)((int)(rnd() % 7) - 3)
                                           : (float)((int)(rnd() % 101) - 50) / 8.0f;
        for (i = 0; i < ak; i++)
            for (j = 0; j < bc; j++)
                if (rnd() % 3)
                    db[i * bc + j] = exact ? (float)((int)(rnd() % 7) - 3)
                                           : (float)((int)(rnd() % 101) - 50) / 8.0f;

        memset(aoff, 0, sizeof(aoff)); memset(acol, 0, sizeof(acol));
        memset(aval, 0, sizeof(aval)); memset(boff, 0, sizeof(boff));
        memset(bcol, 0, sizeof(bcol)); memset(bval, 0, sizeof(bval));
        check(make_csr(da, ar, ak, &a, coo, aoff, acol, aval, coo_scratch) == 0,
              "spgemm rnd make A");
        check(make_csr(db, ak, bc, &b, coo, boff, bcol, bval, coo_scratch) == 0,
              "spgemm rnd make B");
        memcpy(aoff0, aoff, sizeof(aoff)); memcpy(acol0, acol, sizeof(acol));
        memcpy(aval0, aval, sizeof(aval)); memcpy(boff0, boff, sizeof(boff));
        memcpy(bcol0, bcol, sizeof(bcol)); memcpy(bval0, bval, sizeof(bval));

        dense_spgemm_ref(&a, &b, bc, ref, pres);
        c.rows = 0; c.cols = 0; c.nnz = ar * bc;
        c.offsets = coff; c.columns = ccol; c.values = cval;
        check(spgemm_csr_f32(&a, &b, &c, sg_scratch) == 0, "spgemm rnd status");
        check(c.rows == ar && c.cols == bc, "spgemm rnd dims");
        check(verify_csr(&c, ref, pres, exact) == 0, "spgemm rnd compare");
        check(memcmp(aoff, aoff0, sizeof(aoff)) == 0 &&
              memcmp(acol, acol0, sizeof(acol)) == 0 &&
              memcmp(aval, aval0, sizeof(aval)) == 0,
              "spgemm A not mutated");
        check(memcmp(boff, boff0, sizeof(boff)) == 0 &&
              memcmp(bcol, bcol0, sizeof(bcol)) == 0 &&
              memcmp(bval, bval0, sizeof(bval)) == 0,
              "spgemm B not mutated");
    }
}

static void test_two_workspaces(void) {
    float da1[16] = {1, 2, 0, 3, 0, 1, 2, 0, 2, 0, 0, 1, 0, 4, 1, 0};
    float db1[16] = {1, 0, 4, 5, 2, 0, 1, 1, 0, 3, 1, 0, 2, 1, 0, 1};
    float da2[16] = {0, 1, 2, 0, 3, 0, 1, 0, 2, 2, 0, 1, 0, 0, 5, 1};
    float db2[16] = {2, 0, 1, 0, 3, 1, 1, 2, 0, 1, 0, 3, 4, 0, 2, 1};
    float ref1[64], ref2[64];
    unsigned char pres1[64], pres2[64];
    Coo coo[MAXE];
    uint32_t a1off[MAXR + 1], a1col[MAXE], b1off[MAXR + 1], b1col[MAXE];
    uint32_t c1off[MAXR + 1], c1col[MAXE];
    uint32_t a2off[MAXR + 1], a2col[MAXE], b2off[MAXR + 1], b2col[MAXE];
    uint32_t c2off[MAXR + 1], c2col[MAXE];
    float a1val[MAXE], b1val[MAXE], c1val[MAXE];
    float a2val[MAXE], b2val[MAXE], c2val[MAXE];
    unsigned char coo_scratch1[MAXE * 16], coo_scratch2[MAXE * 16];
    unsigned char sg_scratch1[MAXC * 12], sg_scratch2[MAXC * 12];
    Csr a1, b1, c1, a2, b2, c2;

    check(make_csr(da1, 4, 4, &a1, coo, a1off, a1col, a1val, coo_scratch1) == 0,
          "ws make A1");
    check(make_csr(db1, 4, 4, &b1, coo, b1off, b1col, b1val, coo_scratch1) == 0,
          "ws make B1");
    check(make_csr(da2, 4, 4, &a2, coo, a2off, a2col, a2val, coo_scratch2) == 0,
          "ws make A2");
    check(make_csr(db2, 4, 4, &b2, coo, b2off, b2col, b2val, coo_scratch2) == 0,
          "ws make B2");

    dense_spgemm_ref(&a1, &b1, 4, ref1, pres1);
    dense_spgemm_ref(&a2, &b2, 4, ref2, pres2);

    c1.nnz = 16; c1.offsets = c1off; c1.columns = c1col; c1.values = c1val;
    c2.nnz = 16; c2.offsets = c2off; c2.columns = c2col; c2.values = c2val;
    check(spgemm_csr_f32(&a1, &b1, &c1, sg_scratch1) == 0, "ws run 1");
    check(spgemm_csr_f32(&a2, &b2, &c2, sg_scratch2) == 0, "ws run 2");
    check(verify_csr(&c1, ref1, pres1, 1) == 0, "ws compare 1");
    check(verify_csr(&c2, ref2, pres2, 1) == 0, "ws compare 2");

    /* Re-run in reverse order to prove no cross-call state. */
    c1.nnz = 16; c2.nnz = 16;
    check(spgemm_csr_f32(&a2, &b2, &c2, sg_scratch2) == 0, "ws rerun 2");
    check(spgemm_csr_f32(&a1, &b1, &c1, sg_scratch1) == 0, "ws rerun 1");
    check(verify_csr(&c1, ref1, pres1, 1) == 0, "ws recompare 1");
    check(verify_csr(&c2, ref2, pres2, 1) == 0, "ws recompare 2");
}

int main(void) {
    test_coo_basic();
    test_coo_random();
    test_validate();
    test_spgemm_basic();
    test_spgemm_zero_and_capacity();
    test_spgemm_random();
    test_two_workspaces();
    if (failures) {
        printf("sparse_f32: %d failures\n", failures);
        return 1;
    }
    printf("sparse_f32: all tests passed\n");
    return 0;
}

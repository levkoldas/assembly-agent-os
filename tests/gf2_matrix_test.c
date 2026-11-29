#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t rows;
    uint64_t cols;
    uint64_t words;
    uint64_t *data;
} Gf2;

extern int gf2_validate(const Gf2 *ctx);
extern int gf2_matmul(const Gf2 *a, const Gf2 *b, uint64_t *c);
extern int gf2_echelon(Gf2 *mut_ctx, uint32_t *row_order, uint64_t *out_rank);
extern int gf2_rank_work(const Gf2 *ctx, uint64_t *work, uint64_t *out_rank);
extern int gf2_solve(const Gf2 *a, const uint64_t *b, uint64_t *x,
                     uint64_t *work);

#define MAXD 6
#define BUFWORDS 64

static int failures;

static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t rnd64(void) {
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

typedef struct {
    int r, c;
    unsigned char v[MAXD][MAXD];
} Ref;

static void ref_rand(Ref *m, int r, int c) {
    int i, j;
    m->r = r;
    m->c = c;
    for (i = 0; i < MAXD; i++)
        for (j = 0; j < MAXD; j++)
            m->v[i][j] = 0;
    for (i = 0; i < r; i++)
        for (j = 0; j < c; j++)
            m->v[i][j] = (unsigned char)(rnd64() & 1);
}

static void ref_mul(const Ref *a, const Ref *b, Ref *c) {
    int i, j, k;
    c->r = a->r;
    c->c = b->c;
    for (i = 0; i < MAXD; i++)
        for (j = 0; j < MAXD; j++)
            c->v[i][j] = 0;
    for (i = 0; i < c->r; i++) {
        for (j = 0; j < c->c; j++) {
            unsigned x = 0;
            for (k = 0; k < a->c; k++)
                x ^= (unsigned)a->v[i][k] & (unsigned)b->v[k][j];
            c->v[i][j] = (unsigned char)x;
        }
    }
}

static int ref_rank(const Ref *a) {
    unsigned char m[MAXD][MAXD];
    int rank = 0;
    int i, j, col;
    for (i = 0; i < MAXD; i++)
        for (j = 0; j < MAXD; j++)
            m[i][j] = a->v[i][j];
    for (col = 0; col < a->c; col++) {
        int piv = -1;
        for (i = rank; i < a->r; i++) {
            if (m[i][col]) {
                piv = i;
                break;
            }
        }
        if (piv < 0)
            continue;
        if (piv != rank) {
            for (j = 0; j < a->c; j++) {
                unsigned char t = m[piv][j];
                m[piv][j] = m[rank][j];
                m[rank][j] = t;
            }
        }
        for (i = 0; i < a->r; i++) {
            if (i != rank && m[i][col]) {
                for (j = 0; j < a->c; j++)
                    m[i][j] ^= m[rank][j];
            }
        }
        rank++;
    }
    return rank;
}

/* Independent brute-force solve over all 2^n candidate vectors. */
static int ref_solve(const Ref *a, uint64_t b, uint64_t *x) {
    int n = a->r;
    uint64_t cand, limit;
    if (ref_rank(a) != n)
        return 0;
    if (n > MAXD)
        return 0;
    limit = 1ULL << n;
    for (cand = 0; cand < limit; cand++) {
        int i, j;
        int ok = 1;
        for (i = 0; i < n && ok; i++) {
            unsigned p = 0;
            for (j = 0; j < n; j++)
                p ^= (unsigned)a->v[i][j] & (unsigned)((cand >> j) & 1);
            if (p != (unsigned)((b >> i) & 1))
                ok = 0;
        }
        if (ok) {
            *x = cand;
            return 1;
        }
    }
    return 0;
}

static void ref_to_ctx(const Ref *m, Gf2 *ctx, uint64_t *data) {
    uint64_t words = ((uint64_t)m->c + 63) / 64;
    int i, j;
    memset(data, 0, (size_t)m->r * (size_t)words * sizeof(uint64_t));
    for (i = 0; i < m->r; i++) {
        for (j = 0; j < m->c; j++) {
            if (m->v[i][j])
                data[(uint64_t)i * words + ((uint64_t)j >> 6)] |=
                    UINT64_C(1) << (j & 63);
        }
    }
    ctx->rows = (uint64_t)m->r;
    ctx->cols = (uint64_t)m->c;
    ctx->words = words;
    ctx->data = data;
}

static int ctx_bit(const Gf2 *m, uint64_t r, uint64_t c) {
    return (int)((m->data[r * m->words + (c >> 6)] >> (c & 63)) & 1);
}

static void ctx_to_ref(const Gf2 *m, Ref *out) {
    int i, j;
    out->r = (int)m->rows;
    out->c = (int)m->cols;
    for (i = 0; i < MAXD; i++)
        for (j = 0; j < MAXD; j++)
            out->v[i][j] = 0;
    for (i = 0; i < out->r; i++)
        for (j = 0; j < out->c; j++)
            out->v[i][j] = (unsigned char)ctx_bit(m, (uint64_t)i,
                                                  (uint64_t)j);
}

static int mul_bits_ok(const Ref *want, const uint64_t *c) {
    int cw = (want->c + 63) / 64;
    int i, j;
    for (i = 0; i < want->r; i++) {
        for (j = 0; j < want->c; j++) {
            int got = (int)((c[(uint64_t)i * (uint64_t)cw +
                               ((uint64_t)j >> 6)] >>
                             (j & 63)) &
                            1);
            if (got != (int)want->v[i][j])
                return 0;
        }
        for (j = want->c; j < cw * 64; j++) {
            if ((c[(uint64_t)i * (uint64_t)cw +
                   ((uint64_t)j >> 6)] >>
                 (j & 63)) &
                1)
                return 0;
        }
    }
    return 1;
}

static int data_equal(const uint64_t *a, const uint64_t *b, size_t n) {
    size_t i;
    for (i = 0; i < n; i++)
        if (a[i] != b[i])
            return 0;
    return 1;
}

static int echelon_ok(const Gf2 *m, const uint32_t *ro, uint64_t rank) {
    uint64_t c, r, c2;
    uint64_t pivots = 0;
    if (rank > m->rows || rank > m->cols)
        return 0;
    for (c = 0; c < m->cols; c++) {
        uint64_t p = ro[c];
        if (p == UINT32_C(0xFFFFFFFF))
            continue;
        if (p >= m->rows)
            return 0;
        if (!ctx_bit(m, p, c))
            return 0;
        for (r = p + 1; r < m->rows; r++)
            if (ctx_bit(m, r, c))
                return 0;
        for (c2 = 0; c2 < c; c2++)
            if (ro[c2] == ro[c])
                return 0;
        pivots++;
    }
    return pivots == rank;
}

static void test_matmul_all(void) {
    int ar, ak, bc, t;
    for (ar = 0; ar <= MAXD; ar++) {
        for (ak = 0; ak <= MAXD; ak++) {
            for (bc = 0; bc <= MAXD; bc++) {
                Ref a[2], b[2], expect[2];
                Gf2 ca[2], cb[2];
                uint64_t abuf[2][BUFWORDS];
                uint64_t bbuf[2][BUFWORDS];
                uint64_t cbuf[2][BUFWORDS];
                for (t = 0; t < 2; t++) {
                    ref_rand(&a[t], ar, ak);
                    ref_rand(&b[t], ak, bc);
                    ref_mul(&a[t], &b[t], &expect[t]);
                    ref_to_ctx(&a[t], &ca[t], abuf[t]);
                    ref_to_ctx(&b[t], &cb[t], bbuf[t]);
                    memset(cbuf[t], 0xA5, sizeof(cbuf[t]));
                }
                for (t = 0; t < 2; t++) {
                    check(gf2_matmul(&ca[t], &cb[t], cbuf[t]) == 0,
                          "matmul status");
                    check(mul_bits_ok(&expect[t], cbuf[t]),
                          "matmul bits");
                }
                if (ar == 0 || bc == 0) {
                    check(gf2_matmul(&ca[0], &cb[0], NULL) == 0,
                          "matmul empty null output");
                }
            }
        }
    }
}

static void test_rank_echelon_all(void) {
    int r, c, trial, t;
    for (r = 0; r <= MAXD; r++) {
        for (c = 0; c <= MAXD; c++) {
            for (trial = 0; trial < 4; trial++) {
                Ref a[2];
                Gf2 ctx[2], mut[2];
                uint64_t data[2][BUFWORDS];
                uint64_t saved[2][BUFWORDS];
                uint64_t work[2][BUFWORDS];
                uint64_t mbuf[2][BUFWORDS];
                uint64_t rank[2], erank[2];
                uint32_t ro[2][MAXD + 2];
                size_t nwords;
                for (t = 0; t < 2; t++) {
                    ref_rand(&a[t], r, c);
                    ref_to_ctx(&a[t], &ctx[t], data[t]);
                    memcpy(saved[t], data[t], sizeof(data[t]));
                    memcpy(mbuf[t], data[t], sizeof(data[t]));
                    mut[t] = ctx[t];
                    mut[t].data = mbuf[t];
                    memset(ro[t], 0x5A, sizeof(ro[t]));
                }
                nwords = (size_t)r * (size_t)ctx[0].words;
                for (t = 0; t < 2; t++) {
                    check(gf2_rank_work(&ctx[t], work[t], &rank[t]) == 0,
                          "rank status");
                    check((int)rank[t] == ref_rank(&a[t]), "rank value");
                    check(data_equal(data[t], saved[t], nwords),
                          "rank does not mutate ctx");
                }
                for (t = 0; t < 2; t++) {
                    check(gf2_echelon(&mut[t], ro[t], &erank[t]) == 0,
                          "echelon status");
                    check(erank[t] == rank[t], "echelon rank");
                    check(echelon_ok(&mut[t], ro[t], erank[t]),
                          "echelon form");
                    check(gf2_validate(&mut[t]) == 0,
                          "echelon output validates");
                    {
                        Ref out;
                        ctx_to_ref(&mut[t], &out);
                        check(ref_rank(&out) == (int)erank[t],
                              "echelon preserved rank");
                    }
                }
            }
        }
    }
}

static void verify_equation(const Ref *a, uint64_t b, uint64_t x) {
    int i, j;
    for (i = 0; i < a->r; i++) {
        unsigned p = 0;
        for (j = 0; j < a->c; j++)
            p ^= (unsigned)a->v[i][j] & (unsigned)((x >> j) & 1);
        check(p == (unsigned)((b >> i) & 1), "solve residual");
    }
}

static void test_solve_all(void) {
    int n, trial, t;
    for (n = 0; n <= MAXD; n++) {
        for (trial = 0; trial < 24; trial++) {
            Ref a[2];
            Gf2 ctx[2];
            uint64_t data[2][BUFWORDS];
            uint64_t saved[2][BUFWORDS];
            uint64_t work[2][BUFWORDS];
            uint64_t bbits[2];
            uint64_t x[2];
            int want[2], status[2];
            uint64_t mask = (n == 0) ? 0 : ((UINT64_C(1) << n) - 1);
            size_t nwords;
            for (t = 0; t < 2; t++) {
                ref_rand(&a[t], n, n);
                ref_to_ctx(&a[t], &ctx[t], data[t]);
                memcpy(saved[t], data[t], sizeof(data[t]));
                bbits[t] = rnd64() & mask;
                x[t] = UINT64_C(0xDEADBEEFCAFEF00D);
                want[t] = ref_rank(&a[t]) == n;
                memset(work[t], 0x3C, sizeof(work[t]));
            }
            nwords = (size_t)n * (size_t)ctx[0].words;
            for (t = 0; t < 2; t++)
                status[t] = gf2_solve(&ctx[t], &bbits[t], &x[t], work[t]);
            for (t = 0; t < 2; t++) {
                check(status[t] == (want[t] ? 0 : 1), "solve status");
                check(data_equal(data[t], saved[t], nwords),
                      "solve does not mutate a");
                if (want[t]) {
                    uint64_t exact = 0;
                    check(ref_solve(&a[t], bbits[t], &exact),
                          "reference solve");
                    check(x[t] == exact, "solve value");
                    check(x[t] == (x[t] & mask), "solve x range");
                    verify_equation(&a[t], bbits[t], x[t]);
                }
            }
        }
    }
}

static void test_solve_special(void) {
    int n, i;
    uint64_t work[BUFWORDS];
    for (n = 0; n <= MAXD; n++) {
        Ref zero, ident;
        Gf2 cz, ci;
        uint64_t zdata[BUFWORDS], idata[BUFWORDS];
        uint64_t b = rnd64() & ((n == 0) ? 0 : ((UINT64_C(1) << n) - 1));
        uint64_t x;
        ref_rand(&zero, n, n);
        ref_rand(&ident, n, n);
        for (i = 0; i < n; i++) {
            int j;
            for (j = 0; j < n; j++) {
                zero.v[i][j] = 0;
                ident.v[i][j] = (unsigned char)(i == j);
            }
        }
        ref_to_ctx(&zero, &cz, zdata);
        ref_to_ctx(&ident, &ci, idata);
        x = 0;
        check(gf2_solve(&cz, &b, &x, work) == (n == 0 ? 0 : 1),
              "zero matrix status");
        x = 0;
        check(gf2_solve(&ci, &b, &x, work) == 0, "identity solve status");
        check(x == b, "identity solve value");
        verify_equation(&ident, b, x);
    }
    /* Dependent rows: r2 = r0 xor r1, singular 3x3. */
    {
        Ref dep;
        Gf2 cd;
        uint64_t ddata[BUFWORDS];
        uint64_t b = 5, x = 0;
        ref_rand(&dep, 3, 3);
        dep.v[0][0] = 1; dep.v[0][1] = 1; dep.v[0][2] = 0;
        dep.v[1][0] = 0; dep.v[1][1] = 1; dep.v[1][2] = 1;
        dep.v[2][0] = 1; dep.v[2][1] = 0; dep.v[2][2] = 1;
        ref_to_ctx(&dep, &cd, ddata);
        check(ref_rank(&dep) == 2, "dependent rank");
        check(gf2_solve(&cd, &b, &x, work) == 1, "dependent singular");
    }
}

static void test_solve64(void) {
    static uint64_t work[4128]; /* 8*64*64 + 4*64 bytes */
    uint64_t adata[64];
    Gf2 a;
    uint64_t b, x;
    int i, j;
    a.rows = 64;
    a.cols = 64;
    a.words = 1;
    a.data = adata;
    for (i = 0; i < 64; i++)
        adata[i] = UINT64_C(1) << i;
    b = rnd64();
    x = 0;
    check(gf2_solve(&a, &b, &x, work) == 0, "64 identity status");
    check(x == b, "64 identity value");
    /* Random upper-triangular system is invertible. */
    for (i = 0; i < 64; i++) {
        uint64_t row = UINT64_C(1) << i;
        for (j = i + 1; j < 64; j++)
            if (rnd64() & 1)
                row |= UINT64_C(1) << j;
        adata[i] = row;
    }
    b = rnd64();
    x = 0;
    check(gf2_solve(&a, &b, &x, work) == 0, "64 triangular status");
    for (i = 0; i < 64; i++) {
        uint64_t t = adata[i] & x;
        unsigned parity = 0;
        while (t) {
            parity ^= (unsigned)(t & 1);
            t >>= 1;
        }
        check(parity == (unsigned)((b >> i) & 1), "64 triangular residual");
    }
    for (i = 0; i < 64; i++)
        adata[i] = 0;
    x = 0;
    check(gf2_solve(&a, &b, &x, work) == 1, "64 singular status");
    /* n = 63 exercises the last n < 64 augmented-bit path. */
    for (i = 0; i < 63; i++)
        adata[i] = UINT64_C(1) << i;
    a.rows = 63;
    a.cols = 63;
    b = rnd64() & ((UINT64_C(1) << 63) - 1);
    x = 0;
    check(gf2_solve(&a, &b, &x, work) == 0, "63 identity status");
    check(x == b, "63 identity value");
}

/* Multiword (130 columns) checks. */
#define BIGR 4
#define BIGK 130
#define BIGC 70
#define MAXBIGC 130

static unsigned char Abits[BIGR][BIGK];
static unsigned char Bbits[BIGK][BIGC];
static unsigned char BigRef[MAXD][MAXBIGC];
static uint64_t Abig[BIGR * 3];
static uint64_t Bbig[BIGK * 2];
static uint64_t Cbig[BIGR * 2];

static int big_ref_rank(int r, int c, unsigned char v[MAXD][MAXBIGC]) {
    unsigned char m[MAXD][MAXBIGC];
    int rank = 0;
    int i, j, col;
    for (i = 0; i < MAXD; i++)
        for (j = 0; j < MAXBIGC; j++)
            m[i][j] = v[i][j];
    for (col = 0; col < c; col++) {
        int piv = -1;
        for (i = rank; i < r; i++) {
            if (m[i][col]) {
                piv = i;
                break;
            }
        }
        if (piv < 0)
            continue;
        if (piv != rank) {
            for (j = 0; j < c; j++) {
                unsigned char t = m[piv][j];
                m[piv][j] = m[rank][j];
                m[rank][j] = t;
            }
        }
        for (i = 0; i < r; i++) {
            if (i != rank && m[i][col]) {
                for (j = 0; j < c; j++)
                    m[i][j] ^= m[rank][j];
            }
        }
        rank++;
    }
    return rank;
}

static int big_bit(uint64_t rows, uint64_t words, const uint64_t *data,
                   uint64_t r, uint64_t c) {
    (void)rows;
    return (int)((data[r * words + (c >> 6)] >> (c & 63)) & 1);
}

static int echelon_ok_big(uint64_t rows, uint64_t cols, uint64_t words,
                          const uint64_t *data, const uint32_t *ro,
                          uint64_t rank) {
    uint64_t c, r, c2;
    uint64_t pivots = 0;
    if (rank > rows || rank > cols)
        return 0;
    for (c = 0; c < cols; c++) {
        uint64_t p = ro[c];
        if (p == UINT32_C(0xFFFFFFFF))
            continue;
        if (p >= rows)
            return 0;
        if (!big_bit(rows, words, data, p, c))
            return 0;
        for (r = p + 1; r < rows; r++)
            if (big_bit(rows, words, data, r, c))
                return 0;
        for (c2 = 0; c2 < c; c2++)
            if (ro[c2] == ro[c])
                return 0;
        pivots++;
    }
    return pivots == rank;
}

static void test_multiword(void) {
    int i, j, k;
    uint64_t work[BUFWORDS];
    uint64_t rank;
    uint32_t ro[MAXBIGC];
    for (i = 0; i < BIGR; i++)
        for (j = 0; j < BIGK; j++)
            Abits[i][j] = (unsigned char)(rnd64() & 1);
    for (i = 0; i < BIGK; i++)
        for (j = 0; j < BIGC; j++)
            Bbits[i][j] = (unsigned char)(rnd64() & 1);
    memset(Abig, 0, sizeof(Abig));
    memset(Bbig, 0, sizeof(Bbig));
    for (i = 0; i < BIGR; i++)
        for (j = 0; j < BIGK; j++)
            if (Abits[i][j])
                Abig[(uint64_t)i * 3 + ((uint64_t)j >> 6)] |=
                    UINT64_C(1) << (j & 63);
    for (i = 0; i < BIGK; i++)
        for (j = 0; j < BIGC; j++)
            if (Bbits[i][j])
                Bbig[(uint64_t)i * 2 + ((uint64_t)j >> 6)] |=
                    UINT64_C(1) << (j & 63);
    {
        Gf2 a, b;
        a.rows = BIGR; a.cols = BIGK; a.words = 3; a.data = Abig;
        b.rows = BIGK; b.cols = BIGC; b.words = 2; b.data = Bbig;
        memset(Cbig, 0x5A, sizeof(Cbig));
        check(gf2_matmul(&a, &b, Cbig) == 0, "multiword matmul status");
        for (i = 0; i < BIGR; i++) {
            for (j = 0; j < BIGC; j++) {
                unsigned want = 0;
                int got;
                for (k = 0; k < BIGK; k++)
                    want ^= (unsigned)Abits[i][k] &
                            (unsigned)Bbits[k][j];
                got = (int)((Cbig[(uint64_t)i * 2 +
                                  ((uint64_t)j >> 6)] >>
                             (j & 63)) &
                            1);
                check(got == (int)want, "multiword matmul bit");
            }
            for (j = BIGC; j < 128; j++) {
                check(((Cbig[(uint64_t)i * 2 + ((uint64_t)j >> 6)] >>
                        (j & 63)) &
                       1) == 0,
                      "multiword matmul high bits");
            }
        }
        /* Rank and echelon over three-word rows. */
        check(gf2_rank_work(&a, work, &rank) == 0, "multiword rank status");
        for (i = 0; i < BIGR; i++)
            for (j = 0; j < BIGK; j++)
                BigRef[i][j] = Abits[i][j];
        check((int)rank == big_ref_rank(BIGR, BIGK, BigRef),
              "multiword rank value");
        {
            uint64_t mcopy[BIGR * 3];
            Gf2 mut;
            uint64_t erank;
            memcpy(mcopy, Abig, sizeof(mcopy));
            mut.rows = BIGR; mut.cols = BIGK; mut.words = 3;
            mut.data = mcopy;
            check(gf2_echelon(&mut, ro, &erank) == 0,
                  "multiword echelon status");
            check(erank == rank, "multiword echelon rank");
            check(echelon_ok_big(BIGR, BIGK, 3, mcopy, ro, erank),
                  "multiword echelon form");
        }
    }
}

static void test_zero_identity(void) {
    int n, i, j;
    for (n = 0; n <= MAXD; n++) {
        Ref z, id, a, expect;
        Gf2 cz, ci, ca, mut;
        uint64_t zd[BUFWORDS], idd[BUFWORDS], ad[BUFWORDS];
        uint64_t work[BUFWORDS];
        uint64_t cbuf[BUFWORDS];
        uint64_t rank, erank;
        uint32_t ro[MAXD + 2];
        for (i = 0; i < MAXD; i++) {
            for (j = 0; j < MAXD; j++) {
                z.v[i][j] = 0;
                id.v[i][j] = (unsigned char)(i == j);
            }
        }
        z.r = z.c = n;
        id.r = id.c = n;
        ref_rand(&a, n, n);
        ref_to_ctx(&z, &cz, zd);
        ref_to_ctx(&id, &ci, idd);
        ref_to_ctx(&a, &ca, ad);
        check(gf2_rank_work(&cz, work, &rank) == 0, "zero rank status");
        check(rank == 0, "zero rank value");
        check(gf2_rank_work(&ci, work, &rank) == 0, "identity rank status");
        check(rank == (uint64_t)n, "identity rank value");
        memset(cbuf, 0xC3, sizeof(cbuf));
        check(gf2_matmul(&ci, &ca, cbuf) == 0, "identity matmul status");
        ref_mul(&id, &a, &expect);
        check(mul_bits_ok(&expect, cbuf), "identity matmul value");
        memset(cbuf, 0xC3, sizeof(cbuf));
        check(gf2_matmul(&cz, &ca, cbuf) == 0, "zero matmul status");
        ref_mul(&z, &a, &expect);
        check(mul_bits_ok(&expect, cbuf), "zero matmul value");
        memcpy(ad, idd, sizeof(ad));
        mut = ci;
        mut.data = ad;
        check(gf2_echelon(&mut, ro, &erank) == 0,
              "identity echelon status");
        check(erank == (uint64_t)n, "identity echelon rank");
        for (i = 0; i < n; i++)
            check(ro[i] == (uint32_t)i, "identity pivot rows");
        memcpy(ad, zd, sizeof(ad));
        mut = cz;
        mut.data = ad;
        for (i = 0; i < MAXD + 2; i++)
            ro[i] = 0;
        check(gf2_echelon(&mut, ro, &erank) == 0, "zero echelon status");
        check(erank == 0, "zero echelon rank");
        for (i = 0; i < n; i++)
            check(ro[i] == UINT32_C(0xFFFFFFFF), "zero echelon sentinels");
    }
}

static void test_invalid(void) {
    uint64_t buf[BUFWORDS];
    uint64_t work[BUFWORDS];
    uint64_t rank, x;
    uint32_t ro[BUFWORDS];
    Gf2 m;

    memset(buf, 0, sizeof(buf));
    check(gf2_validate(NULL) == 1, "validate null");
    m.rows = 1; m.cols = 65; m.words = 1; m.data = buf;
    check(gf2_validate(&m) == 1, "words_per_row mismatch");
    m.words = 2;
    buf[0] = 0;
    buf[1] = UINT64_C(1) << 5;
    check(gf2_validate(&m) == 1, "unused high bit set");
    buf[1] = 1;
    check(gf2_validate(&m) == 0, "65 columns valid");
    m.rows = 1; m.cols = 5; m.words = 1; m.data = NULL;
    check(gf2_validate(&m) == 1, "null data when used");
    m.rows = 1; m.cols = 0; m.words = 0; m.data = NULL;
    check(gf2_validate(&m) == 0, "zero columns valid");
    m.rows = 0; m.cols = 5; m.words = 1; m.data = NULL;
    check(gf2_validate(&m) == 0, "zero rows valid");
    m.rows = UINT64_MAX; m.cols = 65; m.words = 2; m.data = buf;
    check(gf2_validate(&m) == 1, "row span overflow");
    m.rows = 1; m.cols = 64; m.words = 1;
    buf[0] = UINT64_MAX;
    check(gf2_validate(&m) == 0, "full 64-column word valid");
    /* Every row's final word is checked, not only the last row. */
    m.rows = 2; m.cols = 65; m.words = 2;
    buf[0] = 0; buf[1] = UINT64_C(1) << 5;
    buf[2] = 0; buf[3] = 0;
    check(gf2_validate(&m) == 1, "early row unused high bit");
    buf[1] = 0; buf[3] = UINT64_C(1) << 5;
    check(gf2_validate(&m) == 1, "final row unused high bit");
    buf[3] = 0;
    check(gf2_validate(&m) == 0, "two canonical rows valid");

    /* matmul layout and aliasing failures */
    {
        uint64_t abuf[BUFWORDS], bbuf[BUFWORDS], cbuf[BUFWORDS];
        Gf2 a, b;
        memset(abuf, 0, sizeof(abuf));
        memset(bbuf, 0, sizeof(bbuf));
        memset(cbuf, 0, sizeof(cbuf));
        a.rows = 2; a.cols = 3; a.words = 1; a.data = abuf;
        b.rows = 2; b.cols = 2; b.words = 1; b.data = bbuf;
        check(gf2_validate(&a) == 0, "matmul a valid");
        check(gf2_validate(&b) == 0, "matmul b valid");
        check(gf2_matmul(&a, &b, cbuf) == 1, "matmul dimension mismatch");
        b.rows = 3;
        check(gf2_matmul(&a, &b, cbuf) == 0, "matmul matching dims");
        check(gf2_matmul(&a, &b, NULL) == 1, "matmul null output");
        check(gf2_matmul(&a, &b, abuf) == 1, "matmul aliases a");
        check(gf2_matmul(&a, &b, bbuf) == 1, "matmul aliases b");
        check(gf2_matmul(&a, &b, abuf + 1) == 1,
              "matmul partial overlap a");
        check(gf2_matmul(&a, &b, bbuf + 1) == 1,
              "matmul partial overlap b");
        check(gf2_matmul(NULL, &b, cbuf) == 1, "matmul null a");
        check(gf2_matmul(&a, NULL, cbuf) == 1, "matmul null b");
    }

    /* empty products are valid without output storage */
    {
        uint64_t out[BUFWORDS];
        Gf2 a, b;
        a.rows = 0; a.cols = 3; a.words = 1; a.data = NULL;
        b.rows = 3; b.cols = 4; b.words = 1; b.data = out;
        check(gf2_validate(&a) == 0, "0x3 valid");
        check(gf2_validate(&b) == 0, "3x4 valid");
        check(gf2_matmul(&a, &b, NULL) == 0, "empty rows product");
        a.rows = 3; a.cols = 0; a.words = 0;
        b.rows = 0; b.cols = 4; b.words = 1;
        memset(out, 0xFF, sizeof(out));
        check(gf2_matmul(&a, &b, out) == 0, "zero inner product");
        for (int i = 0; i < 3; i++)
            check(out[i] == 0, "zero inner product output");
    }

    /* rank/echelon argument failures */
    {
        uint64_t dbuf[BUFWORDS];
        Gf2 d;
        memset(dbuf, 0, sizeof(dbuf));
        d.rows = 2; d.cols = 2; d.words = 1; d.data = dbuf;
        check(gf2_rank_work(&d, NULL, &rank) == 1, "rank null work");
        check(gf2_rank_work(&d, work, NULL) == 1, "rank null out_rank");
        check(gf2_rank_work(NULL, work, &rank) == 1, "rank null ctx");
        check(gf2_rank_work(&d, dbuf, &rank) == 1,
              "rank workspace aliases ctx");
        check(gf2_rank_work(&d, work, &rank) == 0,
              "rank distinct workspace");
        check(gf2_rank_work(&d, work, dbuf) == 1,
              "rank out_rank aliases ctx");
        check(gf2_rank_work(&d, work, work) == 1,
              "rank out_rank aliases work");
        check(gf2_echelon(&d, NULL, &rank) == 1, "echelon null row_order");
        check(gf2_echelon(&d, ro, NULL) == 1, "echelon null out_rank");
        check(gf2_echelon(NULL, ro, &rank) == 1, "echelon null ctx");
        d.rows = 0; d.cols = 0; d.words = 0; d.data = NULL;
        check(gf2_echelon(&d, NULL, &rank) == 0, "echelon empty");
        check(rank == 0, "echelon empty rank");
        check(gf2_rank_work(&d, NULL, &rank) == 0, "rank empty null work");
        check(rank == 0, "rank empty rank");
    }

    /* solve argument and singularity failures */
    {
        uint64_t sbuf[BUFWORDS], rbuf[BUFWORDS], big[130];
        uint64_t b = 1;
        Gf2 s, r, s65;
        memset(sbuf, 0, sizeof(sbuf));
        memset(rbuf, 0, sizeof(rbuf));
        memset(big, 0, sizeof(big));
        s.rows = 2; s.cols = 2; s.words = 1; s.data = sbuf;
        r.rows = 2; r.cols = 3; r.words = 1; r.data = rbuf;
        s65.rows = 65; s65.cols = 65; s65.words = 2; s65.data = big;
        sbuf[0] = 1; sbuf[1] = 2; /* identity */
        x = 0;
        check(gf2_solve(&s, NULL, &x, work) == 1, "solve null b");
        check(gf2_solve(&s, &b, NULL, work) == 1, "solve null x");
        check(gf2_solve(&s, &b, &x, sbuf) == 1,
              "solve workspace aliases a");
        check(gf2_solve(&s, &b, &x, &b) == 1,
              "solve workspace aliases b");
        check(gf2_solve(&s, &b, &x, &x) == 1,
              "solve workspace aliases x");
        check(gf2_solve(&s, &b, sbuf, work) == 1,
              "solve x aliases a");
        {
            uint64_t y = 3;
            check(gf2_solve(&s, &y, &y, work) == 0,
                  "solve b aliases x");
            check(y == 3, "solve b aliases x value");
        }
        check(gf2_solve(&r, &b, &x, work) == 1, "solve non-square");
        sbuf[0] = 1; sbuf[1] = 0;
        sbuf[2] = 1; sbuf[3] = 1; /* [[1,1],[1,1]] singular */
        check(gf2_solve(&s, &b, &x, work) == 1, "solve singular");
        check(gf2_validate(&s65) == 0, "65x65 context valid");
        check(gf2_solve(&s65, &b, &x, work) == 1, "solve n > 64 rejected");
        {
            Gf2 z;
            z.rows = 0; z.cols = 0; z.words = 0; z.data = NULL;
            x = 0xFFFF;
            check(gf2_solve(&z, &b, &x, NULL) == 0, "solve 0x0");
            check(x == 0, "solve 0x0 value");
        }
    }
}

int main(void) {
    test_matmul_all();
    test_rank_echelon_all();
    test_solve_all();
    test_solve_special();
    test_solve64();
    test_multiword();
    test_zero_identity();
    test_invalid();
    if (failures) {
        printf("gf2_matrix: %d failures\n", failures);
        return 1;
    }
    printf("gf2_matrix: all tests passed\n");
    return 0;
}

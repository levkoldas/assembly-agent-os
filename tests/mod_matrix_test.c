#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int mod_matrix_validate(void *ctx);
extern int mod_matmul(void *a, void *b, void *c);
extern int mod_rank_work(void *ctx, uint32_t *work, uint64_t *out_rank);
extern int mod_solve(void *a, void *b, void *x, uint32_t *work);
extern int mod_freivalds(void *a, void *b, void *c, const uint32_t *rvec,
                         uint32_t *scratch);

#define MAXD 8
#define MAXN (MAXD * MAXD)

typedef struct {
    uint64_t rows;
    uint64_t cols;
    uint32_t modulus;
    uint32_t flags;
    uint32_t *data;
    uint64_t size;
} MM;

static int failures;
static void check(int cond, const char *msg) {
    if (!cond) { printf("FAIL %s\n", msg); failures++; }
}

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint64_t next64(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}
static uint32_t rnd_mod(uint32_t p) {
    return (uint32_t)(next64() % (uint64_t)p);
}

static uint32_t ref_inv(uint32_t a, uint32_t p) {
    int64_t t = 0, newt = 1, r = (int64_t)p, newr = (int64_t)(a % p);
    while (newr) {
        int64_t q = r / newr;
        int64_t tmp = t - q * newt; t = newt; newt = tmp;
        tmp = r - q * newr; r = newr; newr = tmp;
    }
    if (r != 1) return 0;
    t %= (int64_t)p;
    if (t < 0) t += (int64_t)p;
    return (uint32_t)t;
}

static uint32_t ref_mul(uint32_t a, uint32_t b, uint32_t p) {
    return (uint32_t)(((unsigned __int128)a * b) % p);
}

static void ref_matmul(const uint32_t *A, uint64_t m, uint64_t k,
                       const uint32_t *B, uint64_t n, uint32_t *C,
                       uint32_t p) {
    uint64_t i, j, t;
    for (i = 0; i < m; i++) {
        for (j = 0; j < n; j++) {
            unsigned __int128 acc = 0;
            for (t = 0; t < k; t++)
                acc = (acc + (unsigned __int128)A[i*k+t] * B[t*n+j]) % p;
            C[i*n+j] = (uint32_t)acc;
        }
    }
}

static void ref_matvec(const uint32_t *A, uint64_t m, uint64_t k,
                       const uint32_t *x, uint32_t *y, uint32_t p) {
    uint64_t i, t;
    for (i = 0; i < m; i++) {
        unsigned __int128 acc = 0;
        for (t = 0; t < k; t++)
            acc = (acc + (unsigned __int128)A[i*k+t] * x[t]) % p;
        y[i] = (uint32_t)acc;
    }
}

static uint64_t ref_rank(const uint32_t *A, uint64_t m, uint64_t n,
                         uint32_t p) {
    uint32_t w[MAXN];
    uint64_t rank = 0, col, i, j;
    memcpy(w, A, (size_t)(m * n) * sizeof(uint32_t));
    for (col = 0; col < n; col++) {
        uint64_t piv = rank;
        while (piv < m && w[piv*n+col] == 0) piv++;
        if (piv == m) continue;
        if (piv != rank) {
            for (j = 0; j < n; j++) {
                uint32_t t = w[rank*n+j];
                w[rank*n+j] = w[piv*n+j];
                w[piv*n+j] = t;
            }
        }
        uint32_t inv = ref_inv(w[rank*n+col], p);
        for (j = col + 1; j < n; j++)
            w[rank*n+j] = ref_mul(w[rank*n+j], inv, p);
        w[rank*n+col] = 1;
        for (i = rank + 1; i < m; i++) {
            uint32_t f = w[i*n+col];
            if (!f) continue;
            for (j = col + 1; j < n; j++) {
                uint32_t sub = ref_mul(f, w[rank*n+j], p);
                uint32_t v = w[i*n+j];
                w[i*n+j] = (uint32_t)(((uint64_t)v + p - sub) % p);
            }
            w[i*n+col] = 0;
        }
        rank++;
    }
    return rank;
}

/* Returns 0 on success, 1 when singular. */
static int ref_solve(const uint32_t *A, const uint32_t *b, uint32_t *x,
                     uint64_t n, uint32_t p) {
    uint32_t w[MAXN], y[MAXD];
    uint64_t col, i, j;
    memcpy(w, A, (size_t)(n * n) * sizeof(uint32_t));
    memcpy(y, b, (size_t)n * sizeof(uint32_t));
    for (col = 0; col < n; col++) {
        uint64_t piv = col;
        while (piv < n && w[piv*n+col] == 0) piv++;
        if (piv == n) return 1;
        if (piv != col) {
            for (j = 0; j < n; j++) {
                uint32_t t = w[col*n+j];
                w[col*n+j] = w[piv*n+j];
                w[piv*n+j] = t;
            }
            uint32_t t = y[col]; y[col] = y[piv]; y[piv] = t;
        }
        uint32_t inv = ref_inv(w[col*n+col], p);
        if (!inv) return 1;
        for (j = col + 1; j < n; j++)
            w[col*n+j] = ref_mul(w[col*n+j], inv, p);
        w[col*n+col] = 1;
        y[col] = ref_mul(y[col], inv, p);
        for (i = col + 1; i < n; i++) {
            uint32_t f = w[i*n+col];
            if (!f) continue;
            for (j = col + 1; j < n; j++) {
                uint32_t sub = ref_mul(f, w[col*n+j], p);
                uint32_t v = w[i*n+j];
                w[i*n+j] = (uint32_t)(((uint64_t)v + p - sub) % p);
            }
            uint32_t sub = ref_mul(f, y[col], p);
            y[i] = (uint32_t)(((uint64_t)y[i] + p - sub) % p);
            w[i*n+col] = 0;
        }
    }
    for (i = n; i-- > 0;) {
        uint32_t s = y[i];
        for (j = i + 1; j < n; j++) {
            uint32_t sub = ref_mul(w[i*n+j], x[j], p);
            s = (uint32_t)(((uint64_t)s + p - sub) % p);
        }
        x[i] = s;
    }
    return 0;
}

static int ref_verify_solution(const uint32_t *A, const uint32_t *b,
                               const uint32_t *x, uint64_t n, uint32_t p) {
    uint32_t y[MAXD];
    uint64_t i;
    ref_matvec(A, n, n, x, y, p);
    for (i = 0; i < n; i++)
        if (y[i] != b[i]) return 0;
    return 1;
}

static MM mk(uint64_t rows, uint64_t cols, uint32_t p, uint32_t *data) {
    MM m;
    m.rows = rows; m.cols = cols; m.modulus = p; m.flags = 1;
    m.data = data; m.size = 40;
    return m;
}

static const uint32_t primes[] = { 3u, 5u, 97u, 65537u, 4294967291u };
#define NPRIMES (sizeof primes / sizeof primes[0])

static void test_validate(void) {
    size_t pi;
    for (pi = 0; pi < NPRIMES; pi++) {
        uint32_t p = primes[pi];
        uint32_t d[4] = { 0, 1, p - 1, 0 };
        MM m = mk(2, 2, p, d);
        check(mod_matrix_validate(&m) == 0, "validate base");

        m.flags = 0;
        check(mod_matrix_validate(&m) == 1, "validate column-major rejected");
        m.flags = 2;
        check(mod_matrix_validate(&m) == 1, "validate flag 2 rejected");
        m.flags = 3;
        check(mod_matrix_validate(&m) == 1, "validate flag 3 rejected");
        m.flags = 1;

        m.modulus = 4;
        check(mod_matrix_validate(&m) == 1, "validate even modulus");
        m.modulus = 1;
        check(mod_matrix_validate(&m) == 1, "validate modulus 1");
        m.modulus = 0;
        check(mod_matrix_validate(&m) == 1, "validate modulus 0");
        m.modulus = p;

        d[3] = p;
        check(mod_matrix_validate(&m) == 1, "validate residue == p");
        d[3] = 0xFFFFFFFFu;
        check(mod_matrix_validate(&m) == 1, "validate residue 2^32-1");
        d[3] = 0;

        m.data = NULL;
        check(mod_matrix_validate(&m) == 1, "validate null data nonempty");
        m.data = d;

        m.rows = 0; m.cols = 0; m.data = NULL;
        check(mod_matrix_validate(&m) == 0, "validate 0x0 empty");
        m.rows = 0; m.cols = 4;
        check(mod_matrix_validate(&m) == 0, "validate 0x4 empty");
        m.rows = 3; m.cols = 0;
        check(mod_matrix_validate(&m) == 0, "validate 3x0 empty");

        m.rows = 1ULL << 40; m.cols = 1ULL << 40;
        check(mod_matrix_validate(&m) == 1, "validate dimension overflow");
    }
    check(mod_matrix_validate(NULL) == 1, "validate null context");
}

static void test_matmul(void) {
    static const uint64_t dims[][3] = {
        { 3, 4, 3 }, { 2, 3, 4 }, { 1, 1, 1 }, { 6, 6, 6 }, { 4, 1, 5 }
    };
    size_t pi, di;
    uint32_t A[MAXN], B[MAXN], C[MAXN], R[MAXN], Ac[MAXN], Bc[MAXN];

    for (pi = 0; pi < NPRIMES; pi++) {
        uint32_t p = primes[pi];
        for (di = 0; di < sizeof dims / sizeof dims[0]; di++) {
            uint64_t m = dims[di][0], k = dims[di][1], n = dims[di][2];
            uint64_t i;
            for (i = 0; i < m*k; i++) A[i] = rnd_mod(p);
            for (i = 0; i < k*n; i++) B[i] = rnd_mod(p);
            memcpy(Ac, A, (size_t)(m*k) * 4);
            memcpy(Bc, B, (size_t)(k*n) * 4);
            ref_matmul(A, m, k, B, n, R, p);
            for (i = 0; i < m*n; i++) C[i] = 0xDEADBEEFu;
            MM a = mk(m, k, p, A), b = mk(k, n, p, B), c = mk(m, n, p, C);
            check(mod_matmul(&a, &b, &c) == 0, "matmul status");
            check(memcmp(C, R, (size_t)(m*n) * 4) == 0, "matmul result");
            check(memcmp(A, Ac, (size_t)(m*k) * 4) == 0, "matmul a preserved");
            check(memcmp(B, Bc, (size_t)(k*n) * 4) == 0, "matmul b preserved");
        }

        /* Extreme residues: (p-1)^2 is close to 2^64. */
        {
            uint64_t i;
            for (i = 0; i < 36; i++) A[i] = p - 1;
            for (i = 0; i < 36; i++) B[i] = p - 1;
            ref_matmul(A, 6, 6, B, 6, R, p);
            MM a = mk(6, 6, p, A), b = mk(6, 6, p, B), c = mk(6, 6, p, C);
            check(mod_matmul(&a, &b, &c) == 0, "matmul extreme status");
            check(memcmp(C, R, 36 * 4) == 0, "matmul extreme result");
        }
    }

    /* Degenerate shapes. */
    {
        uint32_t Bv[6] = { 1, 2, 3, 4, 5, 6 };
        uint32_t Cv[6];
        MM a = mk(2, 0, 97, NULL), b = mk(0, 3, 97, Bv), c = mk(2, 3, 97, Cv);
        check(mod_matmul(&a, &b, &c) == 0, "matmul k=0 status");
        check(Cv[0] == 0 && Cv[5] == 0, "matmul k=0 zeros");
        MM a2 = mk(0, 2, 97, NULL), b2 = mk(2, 3, 97, Bv), c2 = mk(0, 3, 97, NULL);
        check(mod_matmul(&a2, &b2, &c2) == 0, "matmul m=0 status");
        MM a3 = mk(3, 2, 97, Bv), b3 = mk(2, 0, 97, NULL), c3 = mk(3, 0, 97, NULL);
        check(mod_matmul(&a3, &b3, &c3) == 0, "matmul n=0 status");
    }

    /* Invalid layouts and aliasing. */
    {
        uint32_t A[9], B[9], C[9];
        uint64_t i;
        for (i = 0; i < 9; i++) { A[i] = (uint32_t)i % 5; B[i] = (uint32_t)i % 3; }
        MM a = mk(3, 3, 5, A), b = mk(3, 3, 5, B), c = mk(3, 3, 5, C);
        MM bad = b;
        bad.rows = 2;
        check(mod_matmul(&a, &bad, &c) == 1, "matmul inner dims");
        bad = b; bad.modulus = 7;
        check(mod_matmul(&a, &bad, &c) == 1, "matmul modulus mismatch");
        bad = c; bad.cols = 2;
        check(mod_matmul(&a, &b, &bad) == 1, "matmul c dims");
        bad = c; bad.data = A;
        check(mod_matmul(&a, &b, &bad) == 1, "matmul c aliases a");
        bad = c; bad.data = B;
        check(mod_matmul(&a, &b, &bad) == 1, "matmul c aliases b");
        check(mod_matmul(NULL, &b, &c) == 1, "matmul null a");
        check(mod_matmul(&a, NULL, &c) == 1, "matmul null b");
        check(mod_matmul(&a, &b, NULL) == 1, "matmul null c");
    }
}

static void test_rank(void) {
    size_t pi;
    uint32_t work[MAXN];
    uint64_t r;
    for (pi = 0; pi < NPRIMES; pi++) {
        uint32_t p = primes[pi];
        uint32_t A[MAXN];
        uint64_t i, j;

        for (i = 0; i < 16; i++) A[i] = rnd_mod(p);
        MM a = mk(4, 4, p, A);
        check(mod_rank_work(&a, work, &r) == 0, "rank full status");
        check(r == ref_rank(A, 4, 4, p), "rank full value");

        for (j = 0; j < 4; j++) A[2*4+j] = A[j];
        check(mod_rank_work(&a, work, &r) == 0, "rank dup status");
        check(r == ref_rank(A, 4, 4, p), "rank dup value");

        for (j = 0; j < 4; j++) A[3*4+j] = ref_mul(2, A[4+j], p);
        check(mod_rank_work(&a, work, &r) == 0, "rank dep status");
        check(r == ref_rank(A, 4, 4, p), "rank dep value");

        for (i = 0; i < 15; i++) A[i] = rnd_mod(p);
        MM rect = mk(5, 3, p, A);
        check(mod_rank_work(&rect, work, &r) == 0, "rank 5x3 status");
        check(r == ref_rank(A, 5, 3, p), "rank 5x3 value");
        MM rect2 = mk(3, 5, p, A);
        check(mod_rank_work(&rect2, work, &r) == 0, "rank 3x5 status");
        check(r == ref_rank(A, 3, 5, p), "rank 3x5 value");

        for (i = 0; i < 36; i++) A[i] = p - 1;
        MM big = mk(6, 6, p, A);
        check(mod_rank_work(&big, work, &r) == 0, "rank 6x6 extreme status");
        check(r == ref_rank(A, 6, 6, p), "rank 6x6 extreme value");
    }

    {
        uint32_t work2[MAXN];
        uint64_t r0 = 123;
        MM z = mk(0, 0, 97, NULL);
        check(mod_rank_work(&z, NULL, &r0) == 0, "rank 0x0 status");
        check(r0 == 0, "rank 0x0 value");
        MM z2 = mk(5, 0, 97, NULL);
        check(mod_rank_work(&z2, NULL, &r0) == 0, "rank 5x0 status");
        check(r0 == 0, "rank 5x0 value");
        MM z3 = mk(0, 5, 97, NULL);
        check(mod_rank_work(&z3, NULL, &r0) == 0, "rank 0x5 status");
        check(r0 == 0, "rank 0x5 value");

        uint32_t A[4] = { 1, 2, 3, 4 };
        MM a = mk(2, 2, 5, A);
        check(mod_rank_work(&a, NULL, &r) == 1, "rank null work");
        check(mod_rank_work(&a, A, &r) == 1, "rank work aliases data");
        check(mod_rank_work(&a, work2, NULL) == 1, "rank null out");
        check(mod_rank_work(NULL, work2, &r) == 1, "rank null ctx");
        MM bad = a;
        bad.flags = 0;
        check(mod_rank_work(&bad, work2, &r) == 1, "rank invalid ctx");
    }
}

static void test_solve(void) {
    size_t pi;
    for (pi = 0; pi < NPRIMES; pi++) {
        uint32_t p = primes[pi];
        uint32_t A[MAXN], b[MAXD], x[MAXD], xr[MAXD], work[MAXN + MAXD];
        uint32_t Ac[MAXN], bc[MAXD];
        uint64_t n = 4, i, j;
        int tries;

        tries = 0;
        do {
            for (i = 0; i < n*n; i++) A[i] = rnd_mod(p);
            for (i = 0; i < n; i++) b[i] = rnd_mod(p);
            tries++;
        } while (ref_solve(A, b, xr, n, p) != 0 && tries < 200);
        check(tries < 200, "solve generated nonsingular");
        memcpy(Ac, A, sizeof A);
        memcpy(bc, b, sizeof b);
        MM a = mk(n, n, p, A), bb = mk(n, 1, p, b), xx = mk(n, 1, p, x);
        check(mod_solve(&a, &bb, &xx, work) == 0, "solve status");
        check(memcmp(x, xr, n * 4) == 0, "solve value");
        check(ref_verify_solution(A, b, x, n, p), "solve residual");
        check(memcmp(A, Ac, (size_t)(n*n) * 4) == 0, "solve a preserved");
        check(memcmp(b, bc, n * 4) == 0, "solve b preserved");

        /* n == 1 */
        {
            uint32_t one[1], rhs[1], sol[1], refsol[1], w1[2];
            do { one[0] = rnd_mod(p); } while (!one[0]);
            rhs[0] = rnd_mod(p);
            ref_solve(one, rhs, refsol, 1, p);
            MM a1 = mk(1, 1, p, one), b1 = mk(1, 1, p, rhs),
               x1 = mk(1, 1, p, sol);
            check(mod_solve(&a1, &b1, &x1, w1) == 0, "solve 1x1 status");
            check(sol[0] == refsol[0], "solve 1x1 value");
        }

        /* Larger system near the modulus boundary. */
        n = 6;
        tries = 0;
        do {
            for (i = 0; i < n*n; i++) A[i] = rnd_mod(p);
            for (i = 0; i < n; i++) b[i] = rnd_mod(p);
            tries++;
        } while (ref_solve(A, b, xr, n, p) != 0 && tries < 200);
        check(tries < 200, "solve 6x6 generated nonsingular");
        MM a6 = mk(n, n, p, A), b6 = mk(n, 1, p, b), x6 = mk(n, 1, p, x);
        check(mod_solve(&a6, &b6, &x6, work) == 0, "solve 6x6 status");
        check(memcmp(x, xr, n * 4) == 0, "solve 6x6 value");
        check(ref_verify_solution(A, b, x, n, p), "solve 6x6 residual");

        /* Singular matrices. */
        {
            uint32_t S[9] = { 1, 2, 3, 4, 5, 6, 7, 8, 9 };
            uint32_t sb[3] = { 1, 2, 3 }, sx[3], sw[12];
            MM sa = mk(3, 3, p, S), sbx = mk(3, 1, p, sb), sxx = mk(3, 1, p, sx);
            for (j = 0; j < 3; j++) S[3*1+j] = S[j];
            check(mod_solve(&sa, &sbx, &sxx, sw) == 1, "solve singular dup");
            for (j = 0; j < 3; j++) S[j] = 0;
            check(mod_solve(&sa, &sbx, &sxx, sw) == 1, "solve singular zero row");
            S[0] = 1; S[1] = 0; S[2] = 0;
            S[3] = 2; S[4] = 0; S[5] = 3;
            S[6] = 4; S[7] = 0; S[8] = 5;
            check(mod_solve(&sa, &sbx, &sxx, sw) == 1, "solve singular zero col");
        }
    }

    {
        uint32_t work[MAXN + MAXD], A[4] = { 1, 2, 3, 4 };
        uint32_t b[2] = { 1, 2 }, x[2];
        MM a = mk(2, 2, 5, A), bb = mk(2, 1, 5, b), xx = mk(2, 1, 5, x);
        MM z = mk(0, 0, 97, NULL), zb = mk(0, 1, 97, NULL),
           zx = mk(0, 1, 97, NULL);
        check(mod_solve(&z, &zb, &zx, NULL) == 0, "solve 0x0 status");

        MM bad = a; bad.cols = 1;
        check(mod_solve(&bad, &bb, &xx, work) == 1, "solve non-square a");
        bad = bb; bad.cols = 2;
        check(mod_solve(&a, &bad, &xx, work) == 1, "solve b not vector");
        bad = xx; bad.rows = 1;
        check(mod_solve(&a, &bb, &bad, work) == 1, "solve x wrong rows");
        bad = bb; bad.modulus = 7;
        check(mod_solve(&a, &bad, &xx, work) == 1, "solve modulus mismatch");
        check(mod_solve(&a, &bb, &xx, NULL) == 1, "solve null work");
        check(mod_solve(&a, &bb, &xx, A) == 1, "solve work aliases a");
        bad = xx; bad.data = b;
        check(mod_solve(&a, &bb, &bad, work) == 1, "solve x aliases b");
        bad = xx; bad.data = A;
        check(mod_solve(&a, &bb, &bad, work) == 1, "solve x aliases a");
        check(mod_solve(NULL, &bb, &xx, work) == 1, "solve null a");
    }
}

static void test_freivalds(void) {
    size_t pi;
    for (pi = 0; pi < NPRIMES; pi++) {
        uint32_t p = primes[pi];
        uint64_t dims[3][3] = { { 4, 3, 4 }, { 6, 6, 6 }, { 3, 5, 2 } };
        size_t di;
        for (di = 0; di < 3; di++) {
            uint64_t m = dims[di][0], k = dims[di][1], n = dims[di][2];
            uint32_t A[MAXN], B[MAXN], C[MAXN], R[MAXN];
            uint32_t rvec[MAXD], scratch[3 * MAXD];
            uint64_t i;
            int trial;
            for (i = 0; i < m*k; i++) A[i] = rnd_mod(p);
            for (i = 0; i < k*n; i++) B[i] = rnd_mod(p);
            ref_matmul(A, m, k, B, n, R, p);
            memcpy(C, R, (size_t)(m*n) * 4);
            MM a = mk(m, k, p, A), b = mk(k, n, p, B), c = mk(m, n, p, C);
            for (trial = 0; trial < 5; trial++) {
                uint64_t j;
                rvec[0] = 1;
                for (j = 1; j < n; j++) rvec[j] = rnd_mod(p);
                check(mod_freivalds(&a, &b, &c, rvec, scratch) == 0,
                      "freivalds accept");
            }
            C[0] = (uint32_t)(((uint64_t)C[0] + 1) % p);
            for (trial = 0; trial < 5; trial++) {
                uint64_t j;
                rvec[0] = 1;
                for (j = 1; j < n; j++) rvec[j] = rnd_mod(p);
                check(mod_freivalds(&a, &b, &c, rvec, scratch) == 1,
                      "freivalds reject corrupt");
            }
            C[0] = R[0];
            /* Several corrupt positions, each detectable through r[0]=1. */
            for (i = 0; i < 5; i++) {
                uint64_t idx = (i * 7) % (m*n);
                C[idx] = (uint32_t)(((uint64_t)C[idx] + p - 1) % p);
                if (idx == 0)
                    C[idx] = (uint32_t)(((uint64_t)C[idx] + 2) % p);
                rvec[0] = 1;
                {
                    uint64_t j;
                    for (j = 1; j < n; j++) rvec[j] = rnd_mod(p);
                }
                if (idx % n == 0)
                    check(mod_freivalds(&a, &b, &c, rvec, scratch) == 1,
                          "freivalds reject varied");
                C[idx] = R[idx];
            }
        }
    }

    {
        uint32_t scratch[2 * MAXD];
        uint32_t rvec[3] = { 1, 2, 0 };
        uint32_t C[6] = { 0, 0, 0, 0, 0, 0 };
        MM a = mk(2, 0, 97, NULL), b = mk(0, 3, 97, NULL), c = mk(2, 3, 97, C);
        check(mod_freivalds(&a, &b, &c, rvec, scratch) == 0,
              "freivalds k=0 accept");
        C[0] = 1;
        check(mod_freivalds(&a, &b, &c, rvec, scratch) == 1,
              "freivalds k=0 reject");

        uint32_t A26[6] = { 1, 2, 3, 4, 5, 6 };
        uint32_t B32[6] = { 7, 8, 9, 10, 11, 12 };
        MM a2 = mk(2, 3, 97, A26), b2 = mk(3, 0, 97, NULL), c2 = mk(2, 0, 97, NULL);
        check(mod_freivalds(&a2, &b2, &c2, NULL, NULL) == 0,
              "freivalds n=0 accept");
        MM a3 = mk(0, 3, 97, NULL), b3 = mk(3, 2, 97, B32), c3 = mk(0, 2, 97, NULL);
        check(mod_freivalds(&a3, &b3, &c3, NULL, NULL) == 0,
              "freivalds m=0 accept");

        {
            uint32_t A[9] = { 0, 0, 0, 0, 0, 0, 0, 0, 0 };
            uint32_t B[9] = { 1, 0, 0, 0, 1, 0, 0, 0, 1 };
            uint32_t C2[9] = { 0 };
            uint32_t rv[3] = { 1, 1, 1 };
            uint32_t sc[3 + 6];
            MM xa = mk(3, 3, 5, A), xb = mk(3, 3, 5, B), xc = mk(3, 3, 5, C2);
            check(mod_freivalds(&xa, &xb, &xc, rv, sc) == 0,
                  "freivalds zero product accept");
            C2[0] = 1;
            check(mod_freivalds(&xa, &xb, &xc, rv, sc) == 1,
                  "freivalds zero product reject");
            MM bad = xb; bad.rows = 2;
            check(mod_freivalds(&xa, &bad, &xc, rv, sc) == 1,
                  "freivalds dims mismatch");
            bad = xb; bad.modulus = 7;
            check(mod_freivalds(&xa, &bad, &xc, rv, sc) == 1,
                  "freivalds modulus mismatch");
            check(mod_freivalds(NULL, &xb, &xc, rv, sc) == 1,
                  "freivalds null a");
        }
    }
}

static void test_interleaved(void) {
    uint32_t A97[16], A5[16], work[16];
    uint32_t A97c[16], A5c[16];
    uint64_t r97, r5, i;
    for (i = 0; i < 16; i++) { A97[i] = rnd_mod(97); A5[i] = rnd_mod(5); }
    memcpy(A97c, A97, sizeof A97);
    memcpy(A5c, A5, sizeof A5);
    MM a97 = mk(4, 4, 97, A97), a5 = mk(4, 4, 5, A5);
    check(mod_matrix_validate(&a97) == 0 && mod_matrix_validate(&a5) == 0,
          "interleaved validate");
    check(mod_rank_work(&a97, work, &r97) == 0, "interleaved rank 97");
    check(mod_rank_work(&a5, work, &r5) == 0, "interleaved rank 5");
    check(r97 == ref_rank(A97, 4, 4, 97), "interleaved rank 97 value");
    check(r5 == ref_rank(A5, 4, 4, 5), "interleaved rank 5 value");
    check(memcmp(A97, A97c, sizeof A97) == 0, "interleaved 97 preserved");
    check(memcmp(A5, A5c, sizeof A5) == 0, "interleaved 5 preserved");

    {
        uint32_t B97[16], C[16];
        for (i = 0; i < 16; i++) B97[i] = rnd_mod(97);
        MM b97 = mk(4, 4, 97, B97), c = mk(4, 4, 97, C);
        check(mod_matmul(&a97, &b97, &c) == 0, "interleaved matmul 97");
        check(mod_matmul(&a5, &b97, &c) == 1, "interleaved cross modulus");
    }
}

int main(void) {
    test_validate();
    test_matmul();
    test_rank();
    test_solve();
    test_freivalds();
    test_interleaved();

    if (failures) {
        printf("mod_matrix: %d failures\n", failures);
        return 1;
    }
    printf("mod_matrix: all tests passed\n");
    return 0;
}

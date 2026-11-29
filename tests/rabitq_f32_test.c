/* Independent RaBitQ one-bit estimator tests. */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t d, pad;
    uint64_t seed;
    int8_t *signs;
    float *work, *work2;
    uint32_t status, bits, code_bytes, reserved;
} RQ;

typedef struct {
    uint8_t *code;
    float xnorm, cos, frescale, fadd, ferror;
} RQData;

typedef struct {
    float *qhat;
    float *work;
    float qnorm2, qsum, qnorm;
    uint32_t ready;
} RQQuery;

_Static_assert(sizeof(RQ) == 56, "RQ layout");
_Static_assert(offsetof(RQ, signs) == 16, "signs offset");
_Static_assert(offsetof(RQ, work) == 24, "work offset");
_Static_assert(offsetof(RQ, status) == 40, "status offset");
_Static_assert(offsetof(RQ, bits) == 44, "bits offset");
_Static_assert(offsetof(RQ, code_bytes) == 48, "code_bytes offset");
_Static_assert(sizeof(RQData) == 32, "RQData layout");
_Static_assert(offsetof(RQData, cos) == 12, "data cos offset");
_Static_assert(sizeof(RQQuery) == 32, "RQQuery layout");

extern long rabitq_init(RQ *);
extern long rabitq_init_bits(RQ *, uint32_t);
extern long rabitq_encode(RQ *, const float *, RQData *);
extern long rabitq_prepare_query(RQ *, const float *, RQQuery *);
extern float rabitq_estimate_l2(RQ *, RQQuery *, RQData *);
extern float rabitq_error(RQ *, RQQuery *, RQData *);

static uint64_t rng = 0x123456789abcdef0ULL;
static float frand(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (float)(rng >> 40) / 16777216.0f * 2.0f - 1.0f;
}

static float exact_l2(const float *a, const float *b, uint32_t d)
{
    double s = 0;
    for (uint32_t i = 0; i < d; i++) {
        double t = (double)a[i] - b[i];
        s += t * t;
    }
    return (float)s;
}

static RQ make_ctx(uint32_t d, uint32_t pad)
{
    RQ q;
    memset(&q, 0, sizeof q);
    q.d = d;
    q.seed = 0x9e3779b97f4a7c15ULL;
    q.code_bytes = (pad + 7) / 8;
    q.signs = malloc(pad);
    q.work = malloc((size_t)pad * sizeof(float));
    q.work2 = malloc((size_t)pad * sizeof(float));
    if (!q.signs || !q.work || !q.work2) {
        fprintf(stderr, "allocation\n");
        exit(1);
    }
    return q;
}

static void free_ctx(RQ *q)
{
    free(q->signs);
    free(q->work);
    free(q->work2);
}

static void exact_top10(const float *exact, int n, int *top)
{
    for (int k = 0; k < 10; k++) {
        int best = -1;
        float bd = 1e30f;
        for (int i = 0; i < n; i++) {
            int seen = 0;
            for (int j = 0; j < k; j++) if (top[j] == i) seen = 1;
            if (seen) continue;
            if (exact[i] < bd) { bd = exact[i]; best = i; }
        }
        top[k] = best;
    }
}

static void est_top10(const float *est, int n, int *top)
{
    for (int k = 0; k < 10; k++) {
        int best = -1;
        float bd = 1e30f;
        for (int i = 0; i < n; i++) {
            int seen = 0;
            for (int j = 0; j < k; j++) if (top[j] == i) seen = 1;
            if (seen) continue;
            if (est[i] < bd) { bd = est[i]; best = i; }
        }
        top[k] = best;
    }
}

int main(void)
{
    enum { N = 192, D = 64, QN = 24 };
    float *vecs = malloc((size_t)N * D * sizeof(float));
    RQData *data = calloc(N, sizeof(RQData));
    if (!vecs || !data) return 1;
    for (int i = 0; i < N * D; i++)
        vecs[i] = frand() * 4.0f + (i % D == 0 ? 0.5f : 0.0f);
    for (int i = 0; i < N; i++) {
        data[i].code = calloc(D / 8, 1);
        if (!data[i].code) return 1;
    }

    RQ a = make_ctx(D, D);
    RQ b = make_ctx(D, D);
    if (rabitq_init(&a) != 0 || rabitq_init(&b) != 0) {
        fprintf(stderr, "init failed\n");
        return 1;
    }
    if (a.pad != D) {
        fprintf(stderr, "init dimensions %u %u\n", a.pad, D);
        return 1;
    }

    for (int i = 0; i < N; i++) {
        if (rabitq_encode(&a, vecs + (size_t)i * D, &data[i]) != 0) {
            fprintf(stderr, "encode a %d\n", i);
            return 1;
        }
        RQData tmp = {0};
        tmp.code = malloc(D / 8);
        if (!tmp.code) return 1;
        if (rabitq_encode(&b, vecs + (size_t)(N - 1 - i) * D, &tmp) != 0) {
            fprintf(stderr, "encode b %d\n", i);
            return 1;
        }
        free(tmp.code);
    }
    {
        float badv[D];
        RQData tmp = {0};
        tmp.code = malloc(D / 8);
        memcpy(badv, vecs, sizeof badv);
        badv[3] = NAN;
        if (rabitq_encode(&a, badv, &tmp) != 2) {
            fprintf(stderr, "NaN not rejected\n");
            return 1;
        }
        free(tmp.code);
    }

    float *qhat = malloc((size_t)D * sizeof(float));
    float *qwork = malloc((size_t)D * sizeof(float));
    float *exact = malloc((size_t)N * sizeof(float));
    float *est = malloc((size_t)N * sizeof(float));
    if (!qhat || !qwork || !exact || !est) return 1;
    RQQuery qc = {qhat, qwork, 0, 0, 0, 0};

    int hits1 = 0, hits10 = 0, total10 = 0;
    for (int t = 0; t < QN; t++) {
        int qi = (t * 37) % N;
        if (rabitq_prepare_query(&a, vecs + (size_t)qi * D, &qc) != 0) {
            fprintf(stderr, "prepare %d\n", t);
            return 1;
        }
        float err = rabitq_error(&a, &qc, &data[qi]);
        if (!isfinite(err) || err < 0) {
            fprintf(stderr, "error radius %d\n", t);
            return 1;
        }
        int ebest = -1;
        float ebest_d = 1e30f;
        for (int i = 0; i < N; i++) {
            float d = rabitq_estimate_l2(&a, &qc, &data[i]);
            if (!isfinite(d)) {
                fprintf(stderr, "estimate failed %d %d\n", t, i);
                return 1;
            }
            est[i] = d;
            if (d < ebest_d) { ebest_d = d; ebest = i; }
            exact[i] = exact_l2(vecs + (size_t)qi * D,
                                vecs + (size_t)i * D, D);
        }
        int top[10], etop[10];
        exact_top10(exact, N, top);
        est_top10(est, N, etop);
        if (ebest == top[0]) hits1++;
        for (int k = 0; k < 10; k++) {
            total10++;
            for (int j = 0; j < 10; j++)
                if (top[k] == etop[j]) { hits10++; break; }
        }
    }
    if (hits1 * 2 < QN) {
        fprintf(stderr, "too many top-1 misses: %d/%d\n", hits1, QN);
        return 1;
    }
    if (hits10 * 2 < total10) {
        fprintf(stderr, "top-10 recall too low: %d/%d\n", hits10, total10);
        return 1;
    }

    /* Four-bit codes: same rotation, packed unsigned levels. */
    {
        enum { MB = 4, MN = 128 };
        RQ m = make_ctx(D, D);
        m.bits = MB;
        m.code_bytes = (D * MB + 7) / 8;
        if (rabitq_init_bits(&m, MB) != 0 || m.bits != MB ||
            m.code_bytes != D * MB / 8) {
            fprintf(stderr, "multibit init\n");
            return 1;
        }
        RQData *md = calloc(MN, sizeof(RQData));
        if (!md) return 1;
        for (int i = 0; i < MN; i++) {
            md[i].code = calloc(m.code_bytes, 1);
            if (!md[i].code) return 1;
            if (rabitq_encode(&m, vecs + (size_t)(i % N) * D, &md[i]) != 0) {
                fprintf(stderr, "multibit encode %d\n", i);
                return 1;
            }
        }
        int mh1 = 0, mh10 = 0, mt10 = 0;
        for (int t = 0; t < QN; t++) {
            int qi = (t * 37) % MN;
            if (rabitq_prepare_query(&m, vecs + (size_t)(qi % N) * D, &qc) != 0)
                return 1;
            int best = -1;
            float bd = 1e30f;
            for (int i = 0; i < MN; i++) {
                float d = rabitq_estimate_l2(&m, &qc, &md[i]);
                if (!isfinite(d)) return 1;
                est[i] = d;
                exact[i] = exact_l2(vecs + (size_t)(qi % N) * D,
                                    vecs + (size_t)(i % N) * D, D);
                if (d < bd) { bd = d; best = i; }
            }
            int top[10], etop[10];
            exact_top10(exact, MN, top);
            est_top10(est, MN, etop);
            if (best == top[0]) mh1++;
            for (int k = 0; k < 10; k++) {
                mt10++;
                for (int j = 0; j < 10; j++)
                    if (top[k] == etop[j]) { mh10++; break; }
            }
        }
        printf("rabitq4: top1 %d/%d top10 %d/%d\n", mh1, QN, mh10, mt10);
        if (mh1 * 9 < QN * 8 || mh10 * 2 < mt10) {
            fprintf(stderr, "multibit recall too low\n");
            return 1;
        }
        for (int i = 0; i < MN; i++) free(md[i].code);
        free(md);
        free_ctx(&m);
    }

    /* Non-power-of-two dimension pads and still estimates finitely. */
    {
        RQ p = make_ctx(52, 64);
        if (rabitq_init(&p) != 0 || p.pad != 64) {
            fprintf(stderr, "padding init\n");
            return 1;
        }
        RQData pd = {0};
        pd.code = calloc(8, 1);
        if (rabitq_encode(&p, vecs, &pd) != 0) return 1;
        float pqhat[64], pqwork[64];
        RQQuery pq = {pqhat, pqwork, 0, 0, 0, 0};
        if (rabitq_prepare_query(&p, vecs, &pq) != 0) return 1;
        float d = rabitq_estimate_l2(&p, &pq, &pd);
        if (!isfinite(d)) {
            fprintf(stderr, "padding estimate\n");
            return 1;
        }
        free(pd.code);
        free_ctx(&p);
    }

    printf("rabitq: top1 %d/%d top10 %d/%d\n", hits1, QN, hits10, total10);
    free(qhat); free(qwork); free(exact); free(est);
    for (int i = 0; i < N; i++) free(data[i].code);
    free(data);
    free_ctx(&a); free_ctx(&b); free(vecs);
    return 0;
}

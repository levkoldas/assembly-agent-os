#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include "parts_harness.h"

extern int attention_f32_plan(void *ctx, uint32_t parts);
extern int attention_f32_part(void *ctx, uint32_t part, void *work);
extern int attention_f32_merge(void *ctx);

typedef struct {
    PartsHeader h;
    const float *q, *k, *v;
    float *out;
    uint64_t n, m, d;
    float scale;
    uint32_t causal;
} AttnCtx;

/* Plan with `parts` and run every part serially in index order. */
static int attention(AttnCtx *c, uint32_t parts)
{
    int rc = attention_f32_plan(c, parts);
    if (rc)
        return rc;
    return parts_drive(c, attention_f32_part, attention_f32_merge,
                       PARTS_SERIAL, 1, 1);
}

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0xfeedfacecafebeefULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

static void ref_attn(const AttnCtx *c, double *out) {
    for (uint64_t i = 0; i < c->n; i++) {
        double mx = -1e300, sum = 0;
        double *acc = calloc(c->d, sizeof(double));
        for (uint64_t j = 0; j < c->m; j++) {
            if (c->causal && j > i) continue;
            double dot = 0;
            for (uint64_t l = 0; l < c->d; l++)
                dot += (double)c->q[i*c->d+l] * c->k[j*c->d+l];
            dot *= (double)c->scale;
            if (dot > mx) {
                double f = exp(mx - dot);
                for (uint64_t l = 0; l < c->d; l++) acc[l] *= f;
                sum *= f;
                mx = dot;
            }
            double e = exp(dot - mx);
            sum += e;
            for (uint64_t l = 0; l < c->d; l++)
                acc[l] += e * (double)c->v[j*c->d+l];
        }
        for (uint64_t l = 0; l < c->d; l++)
            out[i*c->d+l] = sum > 0 ? acc[l] / sum : 0.0;
        free(acc);
    }
}

/* full: every part count 1..9 under every schedule (threads W = 1..8);
   otherwise the finest split under each schedule with W = 4. */
static void run_case(uint64_t n, uint64_t m, uint64_t d, uint32_t causal,
                     int full) {
    float *q = malloc(n*d*sizeof(float));
    float *k = malloc(m*d*sizeof(float));
    float *v = malloc(m*d*sizeof(float));
    float *out = malloc(n*d*sizeof(float));
    float *alt = malloc(n*d*sizeof(float));
    double *ref = malloc(n*d*sizeof(double));
    check(q && k && v && out && alt && ref, "allocation");
    if (!q || !k || !v || !out || !alt || !ref) return;
    for (uint64_t i = 0; i < n*d; i++) q[i] = (float)rnd();
    for (uint64_t i = 0; i < m*d; i++) { k[i] = (float)rnd(); v[i] = (float)rnd(); }
    AttnCtx c = {{0}, q, k, v, out, n, m, d, (float)(1.0/sqrt((double)d)),
                 causal};
    check(attention(&c, 1) == 0, "attention status");
    check(c.h.parts == 1 && c.h.part_work == d*sizeof(float) &&
          c.h.shared_work == 0, "plan sizes");
    ref_attn(&c, ref);
    double worst = 0;
    for (uint64_t i = 0; i < n*d; i++) {
        double e = fabs((double)out[i] - ref[i]);
        if (e > worst) worst = e;
    }
    check(worst < 2e-5, "attention matches reference");
    /* Query-block parts: every split and schedule writes the same bits. */
    for (uint32_t parts = full ? 1 : (uint32_t)n; parts <= (full ? 9 : n);
         parts++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++)
            for (unsigned w = mode == PARTS_THREADS && !full ? 4 : 1;
                 w <= (mode == PARTS_THREADS ? (full ? 8u : 4u) : 1u); w++) {
                memset(alt, 0xa5, n*d*sizeof(float));
                AttnCtx p = c;
                p.out = alt;
                check(attention_f32_plan(&p, parts) == 0, "parts plan");
                check(p.h.parts == (parts < n ? parts : (uint32_t)n),
                      "parts count");
                check(parts_drive(&p, attention_f32_part, attention_f32_merge,
                                  mode, w, parts * 131 + w + n) == 0,
                      "parts status");
                check(memcmp(alt, out, n*d*sizeof(float)) == 0,
                      "parts bit-identical");
            }
    free(q); free(k); free(v); free(out); free(alt); free(ref);
}

int main(void) {
    for (uint64_t n = 1; n <= 6; n++)
        for (uint64_t m = 1; m <= 6; m++)
            for (uint64_t d = 1; d <= 8; d++) {
                run_case(n, m, d, 0, 0);
                run_case(n, m, d, 1, 0);
            }
    run_case(37, 29, 16, 0, 1);
    run_case(37, 41, 16, 1, 1);

    /* Zero scores give a uniform average of V. */
    uint64_t n = 3, m = 4, d = 2;
    float q[6] = {0}, k[8] = {0}, v[8] = {1,2,3,4,5,6,7,8};
    float out[6];
    AttnCtx c = {{0}, q, k, v, out, n, m, d, 0.5f, 0};
    check(attention(&c, 2) == 0, "uniform status");
    for (uint64_t i = 0; i < n; i++) {
        check(fabs(out[i*d+0] - 4.0f) < 1e-6, "uniform d0");
        check(fabs(out[i*d+1] - 5.0f) < 1e-6, "uniform d1");
    }

    /* Causal row 0 sees only key 0. */
    float q2[4] = {1,0, 0,1}, k2[4] = {1,0, 0,1}, v2[4] = {2,3, 4,5};
    float out2[4];
    AttnCtx c2 = {{0}, q2, k2, v2, out2, 2, 2, 2, 1.0f, 1};
    check(attention(&c2, 2) == 0, "causal status");
    check(fabs(out2[0] - 2.0f) < 1e-6 && fabs(out2[1] - 3.0f) < 1e-6,
          "causal first row");

    check(attention_f32_plan(NULL, 1) == 1, "null context");
    AttnCtx bad = {{0}, q, k, v, out, n, m, d, 1.0f, 0};
    check(attention_f32_plan(&bad, 0) == 1, "zero parts");
    bad.q = NULL;
    check(attention_f32_plan(&bad, 1) == 1, "null q");
    bad.q = q; bad.n = 0;
    check(attention_f32_plan(&bad, 1) == 1, "zero n");
    bad.n = n; bad.d = 0;
    check(attention_f32_plan(&bad, 1) == 1, "zero d");
    bad.d = 1ULL << 62;
    check(attention_f32_plan(&bad, 1) == 2, "work size overflow");
    bad.d = d;
    check(attention_f32_plan(&bad, 2) == 0, "valid plan");
    check(attention_f32_part(&bad, 2, out) == 1, "part out of range");
    check(attention_f32_part(&bad, 0, NULL) == 2, "null part work");

    if (failures) { printf("attention_f32: %d failures\n", failures); return 1; }
    printf("attention_f32: all tests passed\n");
    return 0;
}

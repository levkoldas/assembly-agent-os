/* Independent strided tensor contraction tests. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

typedef struct {
    const float *a, *b;
    float *c;
    uint32_t i0, i1, k0, k1;
    uint32_t a_si0, a_sk0, a_sk1;
    uint32_t b_sk0, b_sk1, b_si1;
    uint32_t c_si0, c_si1;
    uint32_t status, reserved;
} TC;

_Static_assert(sizeof(TC) == 80, "TC layout");
_Static_assert(offsetof(TC, c) == 16, "c offset");
_Static_assert(offsetof(TC, a_si0) == 40, "a_si0 offset");
_Static_assert(offsetof(TC, c_si1) == 68, "c_si1 offset");

extern long tensor_contract2_f32(TC *);
extern long tensor_contract2_u8_i32(TC *);

int main(void)
{
    enum { I0 = 2, I1 = 3, K0 = 4, K1 = 5 };
    enum { ASZ = 512, BSZ = 512, CSZ = 128 };
    float *a = malloc(ASZ * sizeof(float));
    float *b = malloc(BSZ * sizeof(float));
    float *c = malloc(CSZ * sizeof(float));
    float *ref = malloc(CSZ * sizeof(float));
    if (!a || !b || !c || !ref) return 1;
    for (int i = 0; i < ASZ; i++) a[i] = -777.0f;
    for (int i = 0; i < BSZ; i++) b[i] = -888.0f;
    for (int i = 0; i < CSZ; i++) c[i] = -999.0f;

    TC t;
    memset(&t, 0, sizeof t);
    t.i0 = I0; t.i1 = I1; t.k0 = K0; t.k1 = K1;
    t.a_si0 = 100; t.a_sk0 = 10; t.a_sk1 = 1;
    t.b_sk0 = 80; t.b_sk1 = 4; t.b_si1 = 1;
    t.c_si0 = 32; t.c_si1 = 1;
    t.a = a; t.b = b; t.c = c;

    for (uint32_t i0 = 0; i0 < I0; i0++)
        for (uint32_t k0 = 0; k0 < K0; k0++)
            for (uint32_t k1 = 0; k1 < K1; k1++)
                a[i0 * t.a_si0 + k0 * t.a_sk0 + k1 * t.a_sk1] =
                    (float)(i0 * 7 + k0 * 3 + k1) * 0.25f;
    for (uint32_t k0 = 0; k0 < K0; k0++)
        for (uint32_t k1 = 0; k1 < K1; k1++)
            for (uint32_t i1 = 0; i1 < I1; i1++)
                b[k0 * t.b_sk0 + k1 * t.b_sk1 + i1 * t.b_si1] =
                    (float)(k0 * 5 + k1 * 2 - i1) * 0.5f;

    for (uint32_t i0 = 0; i0 < I0; i0++) {
        for (uint32_t i1 = 0; i1 < I1; i1++) {
            double s = 0;
            for (uint32_t k0 = 0; k0 < K0; k0++)
                for (uint32_t k1 = 0; k1 < K1; k1++)
                    s += (double)a[i0 * t.a_si0 + k0 * t.a_sk0 + k1 * t.a_sk1]
                       * (double)b[k0 * t.b_sk0 + k1 * t.b_sk1 + i1 * t.b_si1];
            ref[i0 * t.c_si0 + i1 * t.c_si1] = (float)s;
        }
    }

    if (tensor_contract2_f32(&t) != 0) {
        fprintf(stderr, "contract failed\n");
        return 1;
    }
    for (uint32_t i0 = 0; i0 < I0; i0++) {
        for (uint32_t i1 = 0; i1 < I1; i1++) {
            float got = c[i0 * t.c_si0 + i1 * t.c_si1];
            float want = ref[i0 * t.c_si0 + i1 * t.c_si1];
            if (fabsf(got - want) > fabsf(want) * 1e-5f + 1.0f) {
                fprintf(stderr, "mismatch %u %u: %f vs %f\n", i0, i1, got, want);
                return 1;
            }
        }
    }
    /* Padding and overlap guard values remain untouched. */
    if (a[ASZ-1] != -777.0f || b[BSZ-1] != -888.0f || c[CSZ-1] != -999.0f) {
        fprintf(stderr, "guard overwritten\n");
        return 1;
    }

    /* Invalid argument. */
    t.a = NULL;
    if (tensor_contract2_f32(&t) != 1) {
        fprintf(stderr, "invalid not rejected\n");
        return 1;
    }

    /* Two independent contexts, including a rank-1-like contraction. */
    {
        float av[6] = {1, 2, 3, 4, 5, 6};
        float bv[6] = {1, 0, 1, 0, 1, 0};
        float cv[6] = {0}, dv[6] = {0};
        TC x = {av, bv, cv, 2, 3, 1, 2, 3, 1, 1, 1, 1, 2, 3, 1, 0, 0};
        TC y = {av, bv, dv, 2, 3, 1, 2, 3, 1, 1, 1, 1, 2, 3, 1, 0, 0};
        if (tensor_contract2_f32(&x) || tensor_contract2_f32(&y)) return 1;
        for (int i0 = 0; i0 < 2; i0++)
            for (int i1 = 0; i1 < 3; i1++)
                if (cv[i0*3+i1] != dv[i0*3+i1] ||
                    cv[i0*3+i1] != av[i0*3]) {
                fprintf(stderr, "two-context mismatch\n");
                return 1;
            }
    }


    /* Quantized u8 contraction with padded byte strides. */
    {
        enum { I0B = 2, I1B = 4, K0B = 3, K1B = 2 };
        uint8_t *qa = calloc(128, 1), *qb = calloc(128, 1);
        int32_t *qc = malloc(64 * sizeof(int32_t));
        if (!qa || !qb || !qc) return 1;
        TC u;
        memset(&u, 0, sizeof u);
        u.i0 = I0B; u.i1 = I1B; u.k0 = K0B; u.k1 = K1B;
        u.a_si0 = 20; u.a_sk0 = 6; u.a_sk1 = 1;
        u.b_sk0 = 12; u.b_sk1 = 3; u.b_si1 = 1;
        u.c_si0 = 16; u.c_si1 = 1;
        u.a = (float *)qa; u.b = (float *)qb; u.c = (float *)qc;
        for (uint32_t i0 = 0; i0 < I0B; i0++)
            for (uint32_t k0 = 0; k0 < K0B; k0++)
                for (uint32_t k1 = 0; k1 < K1B; k1++)
                    qa[i0*u.a_si0 + k0*u.a_sk0 + k1*u.a_sk1] =
                        (uint8_t)(i0*11 + k0*7 + k1*3 + 1);
        for (uint32_t k0 = 0; k0 < K0B; k0++)
            for (uint32_t k1 = 0; k1 < K1B; k1++)
                for (uint32_t i1 = 0; i1 < I1B; i1++)
                    qb[k0*u.b_sk0 + k1*u.b_sk1 + i1*u.b_si1] =
                        (uint8_t)(k0*5 + k1*2 + i1 + 1);
        if (tensor_contract2_u8_i32(&u) != 0) {
            fprintf(stderr, "u8 contract failed\n");
            return 1;
        }
        for (uint32_t i0 = 0; i0 < I0B; i0++) {
            for (uint32_t i1 = 0; i1 < I1B; i1++) {
                int32_t refv = 0;
                for (uint32_t k0 = 0; k0 < K0B; k0++)
                    for (uint32_t k1 = 0; k1 < K1B; k1++)
                        refv += (int32_t)qa[i0*u.a_si0 + k0*u.a_sk0 + k1*u.a_sk1]
                              * (int32_t)qb[k0*u.b_sk0 + k1*u.b_sk1 + i1*u.b_si1];
                if (qc[i0*u.c_si0 + i1*u.c_si1] != refv) {
                    fprintf(stderr, "u8 mismatch %u %u\n", i0, i1);
                    return 1;
                }
            }
        }
        /* k0*k1 bound is enforced. */
        u.k0 = 200; u.k1 = 200;
        if (tensor_contract2_u8_i32(&u) != 1) {
            fprintf(stderr, "u8 k bound not enforced\n");
            return 1;
        }
        free(qa); free(qb); free(qc);
    }

    puts("tensor_contract: all tests passed");
    free(a); free(b); free(c); free(ref);
    return 0;
}

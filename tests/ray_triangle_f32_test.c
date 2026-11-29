#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    float o[4];
    float d[4];
    float a[4], b[4], c[4];
    double tmin, tmax;
    double t, u, v;
} RT;

extern int32_t ray_triangle_f32(RT *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static double dot(const double a[3], const double b[3])
{
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static void sub(const double a[3], const double b[3], double o[3])
{
    for (int i = 0; i < 3; i++) o[i] = a[i] - b[i];
}

static void cross(const double a[3], const double b[3], double o[3])
{
    o[0] = a[1] * b[2] - a[2] * b[1];
    o[1] = a[2] * b[0] - a[0] * b[2];
    o[2] = a[0] * b[1] - a[1] * b[0];
}

static int moller(const RT *r, double *tout, double *uout, double *vout)
{
    double o[3] = {r->o[0], r->o[1], r->o[2]};
    double d[3] = {r->d[0], r->d[1], r->d[2]};
    double a[3] = {r->a[0], r->a[1], r->a[2]};
    double b[3] = {r->b[0], r->b[1], r->b[2]};
    double c[3] = {r->c[0], r->c[1], r->c[2]};
    double e1[3], e2[3], h[3], s[3], q[3];
    sub(b, a, e1);
    sub(c, a, e2);
    cross(d, e2, h);
    double det = dot(e1, h);
    if (fabs(det) <= 1e-14)
        return 0;
    double inv = 1.0 / det;
    sub(o, a, s);
    double u = dot(s, h) * inv;
    if (u < -1e-12 || u > 1.0 + 1e-12)
        return 0;
    cross(s, e1, q);
    double v = dot(d, q) * inv;
    if (v < -1e-12 || u + v > 1.0 + 1e-12)
        return 0;
    double t = dot(e2, q) * inv;
    if (t < r->tmin || t > r->tmax)
        return 0;
    *tout = t;
    *uout = u;
    *vout = v;
    return 1;
}

static RT make_rt(void)
{
    RT r;
    memset(&r, 0, sizeof r);
    r.tmin = 0.0;
    r.tmax = 1e30;
    return r;
}

int main(void)
{
    RT r = make_rt();
    r.o[0] = 0.2f; r.o[1] = 0.2f; r.o[2] = 1.0f;
    r.d[2] = -1.0f;
    r.b[0] = 1.0f;
    r.c[1] = 1.0f;
    check(ray_triangle_f32(&r) == 1, "center hit");
    check(fabs(r.t - 1.0) < 1e-7, "center t");
    check(fabs(r.u - 0.2) < 1e-7 && fabs(r.v - 0.2) < 1e-7,
          "center barycentrics");

    r.o[0] = 2.0f; r.o[1] = 0.2f;
    check(ray_triangle_f32(&r) == 0, "outside miss");
    r.o[0] = 0.2f; r.o[1] = 0.2f; r.d[2] = 0.0f;
    check(ray_triangle_f32(&r) == 0, "parallel miss");
    r.d[2] = -1.0f;
    RT deg = make_rt();
    deg.o[2] = 1.0f; deg.d[2] = -1.0f;
    deg.b[0] = 1.0f; deg.c[0] = 2.0f;
    check(ray_triangle_f32(&deg) == 0, "degenerate miss");

    r.o[0] = 0.0f; r.o[1] = 0.0f;
    check(ray_triangle_f32(&r) == 1, "vertex hit");
    r.o[0] = 0.5f; r.o[1] = 0.0f;
    check(ray_triangle_f32(&r) == 1, "edge hit");
    r.o[0] = 0.5f; r.o[1] = 0.5f;
    check(ray_triangle_f32(&r) == 1, "diagonal edge hit");

    r = make_rt();
    r.o[0] = 0.2f; r.o[1] = 0.2f; r.o[2] = 1.0f; r.d[2] = -1.0f;
    r.b[0] = 1.0f; r.c[1] = 1.0f;
    r.tmin = 1.1;
    check(ray_triangle_f32(&r) == 0, "tmin rejection");
    r.tmin = 0.0; r.tmax = 0.9;
    check(ray_triangle_f32(&r) == 0, "tmax rejection");

    r.tmax = 2.0;
    check(ray_triangle_f32(&r) == 1, "tmax acceptance");

    uint64_t rng = 0x9e3779b97f4a7c15ULL;
    for (int t = 0; t < 20000; t++) {
        RT q = make_rt();
        for (int i = 0; i < 3; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            q.a[i] = (float)((int32_t)(rng % 2001) - 1000) * 0.01f;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            q.b[i] = (float)((int32_t)(rng % 2001) - 1000) * 0.01f;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            q.c[i] = (float)((int32_t)(rng % 2001) - 1000) * 0.01f;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            q.o[i] = (float)((int32_t)(rng % 2001) - 1000) * 0.02f;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            q.d[i] = (float)((int32_t)(rng % 2001) - 1000) * 0.01f;
        }
        q.d[2] += 0.3f;
        double rt, ru, rv;
        int want = moller(&q, &rt, &ru, &rv);
        int got = ray_triangle_f32(&q);
        check((got == 1) == (want == 1), "random hit");
        if (got == 1 && want == 1) {
            check(fabs(q.t - rt) <= 2e-3, "random t");
            check(fabs(q.u - ru) <= 2e-3 && fabs(q.v - rv) <= 2e-3,
                  "random barycentrics");
        }
    }

    /* Two triangles sharing edge a-c; an edge ray must hit both. */
    RT s1 = make_rt(), s2 = make_rt();
    float a[3] = {0, 0, 0}, b[3] = {1, 0, 0}, c[3] = {0, 1, 0},
          d[3] = {-1, 1, 0};
    memcpy(s1.a, a, 12); memcpy(s1.b, b, 12); memcpy(s1.c, c, 12);
    memcpy(s2.a, a, 12); memcpy(s2.b, c, 12); memcpy(s2.c, d, 12);
    for (int i = 0; i < 2; i++) {
        RT *s = i ? &s2 : &s1;
        s->o[0] = 0.0f; s->o[1] = 0.5f; s->o[2] = 1.0f; s->d[2] = -1.0f;
        check(ray_triangle_f32(s) == 1, "shared edge crack");
    }

    RT bad = make_rt();
    check(ray_triangle_f32(NULL) == 2, "null context");
    bad.tmin = 2; bad.tmax = 1;
    check(ray_triangle_f32(&bad) == 2, "inverted t interval");

    printf("ray_triangle_f32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

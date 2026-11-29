/* Host microbenchmarks for the new pure assembly kernels. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct { int32_t x, y; } P2;
typedef struct { uint32_t v0, v1, v2; int32_t n0, n1, n2; } Tri;
/* lib/geometry/delaunay_i32.inc: parts header, caller fields, DL_SIZE. */
typedef union {
    struct {
        uint32_t parts, phase;
        uint64_t part_work, shared_work;
        void *shared;
        P2 *points;
        uint64_t count;
        Tri *tris;
        uint64_t tricap, seed, tricount;
    } f;
    uint8_t bytes[2296];
} DL;
typedef struct { float a, b, c, d, e, f; } Mat;
typedef struct {
    float *dst; uint64_t dw, dh, ds;
    float *src; uint64_t sw, sh, ss;
    Mat inv; uint64_t size;
} Warp;
typedef struct { float *base; uint64_t w, h; float **levels; uint64_t cap;
                 float *scratch; float *arena; uint64_t count; uint64_t size; } Pyr;
typedef struct { float o[4], d[4], a[4], b[4], c[4]; double tmin, tmax, t, u, v; } RT;
typedef struct { int32_t ax, ay, bx, by, cx, cy, dx, dy; } Seg;
typedef struct { __int128 x, y, den; } HP;

extern int32_t delaunay_i32_plan(DL *, uint32_t);
extern int32_t delaunay_i32_part(DL *, uint32_t, void *);
extern int32_t delaunay_i32_merge(DL *);
extern int32_t srgb_rgba_u8_to_linear_f32(uint8_t *, float *, uint64_t);
extern int32_t linear_f32_to_srgb_rgba_u8(float *, uint8_t *, uint64_t);
extern int32_t blend_premul_f32(float *, float *, uint64_t);
extern int32_t sat_u32_build(uint32_t *, uint64_t, uint64_t, uint64_t *, uint64_t);
extern int32_t downsample2_f32(float *, uint64_t, uint64_t, float *, uint64_t, float *);
extern int32_t pyramid_build_f32(Pyr *);
extern int32_t image_warp_affine_premul_f32(Warp *);
extern int32_t ray_triangle_f32(RT *);
extern int32_t segment_intersection_i32(HP *, const Seg *, int32_t *);
extern uint32_t u256_mul_u128(const uint64_t *, const uint64_t *, uint64_t *);
extern int32_t hpoint_cmp_xy(const HP *, const HP *);

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint32_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)rng;
}
static uint64_t ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}
static void report(const char *name, uint64_t elapsed, uint64_t ops) {
    double per = (double)elapsed / (double)ops;
    double rate = 1e9 / per;
    printf("%-22s %10.2f ns/op %10.2f Mops/s\n", name, per, rate / 1e6);
}
static void fail(const char *name, int status) {
    fprintf(stderr, "%s failed: %d\n", name, status);
    exit(1);
}

int main(void)
{
    /* Delaunay: 700 points, 7 iterations. */
    {
        enum { N = 700, IT = 7 };
        P2 *pts = malloc(N * sizeof *pts);
        for (int i = 0; i < N; i++) {
            pts[i].x = (int32_t)(rnd() % 20001) - 10000;
            pts[i].y = (int32_t)(rnd() % 20001) - 10000;
        }
        Tri *tris = malloc((2 * N - 2) * sizeof *tris);
        void *shared = NULL;
        uint64_t start = ns();
        for (int it = 0; it < IT; it++) {
            DL c;
            memset(&c, 0, sizeof c);
            c.f.points = pts;
            c.f.count = N;
            c.f.tris = tris;
            c.f.tricap = 2 * N - 2;
            c.f.seed = it;
            if (delaunay_i32_plan(&c, 1))
                fail("delaunay plan", 1);
            if (!shared)
                shared = malloc(c.f.shared_work);
            c.f.shared = shared;
            /* One part per phase, run on this thread. */
            int32_t rc;
            do {
                rc = delaunay_i32_part(&c, 0, NULL);
                if (rc)
                    fail("delaunay", rc);
                rc = delaunay_i32_merge(&c);
            } while (rc == 0x7FFFFFFF);
            if (rc)
                fail("delaunay", rc);
        }
        report("delaunay_700", ns() - start, (uint64_t)N * IT);
        free(pts); free(tris); free(shared);
    }

    /* Color: 1 MiB pixels decode + encode + blend. */
    {
        enum { P = 1 << 18 };
        uint8_t *src = malloc(P * 4), *enc = malloc(P * 4);
        float *lin = malloc(P * 16), *dst = malloc(P * 16);
        for (int i = 0; i < P * 4; i++) src[i] = (uint8_t)rnd();
        uint64_t start = ns();
        if (srgb_rgba_u8_to_linear_f32(src, lin, P)) fail("decode", 1);
        report("srgb_decode", ns() - start, P);
        start = ns();
        if (linear_f32_to_srgb_rgba_u8(lin, enc, P)) fail("encode", 1);
        report("srgb_encode", ns() - start, P);
        memcpy(dst, lin, P * 16);
        start = ns();
        if (blend_premul_f32(lin, dst, P)) fail("blend", 1);
        report("premul_blend", ns() - start, P);
        free(src); free(enc); free(lin); free(dst);
    }

    /* SAT 1024x1024. */
    {
        enum { W = 1024, H = 1024 };
        uint32_t *img = malloc((size_t)W * H * 4);
        uint64_t *tab = malloc((size_t)(W + 1) * (H + 1) * 8);
        for (int i = 0; i < W * H; i++) img[i] = rnd();
        uint64_t start = ns();
        if (sat_u32_build(img, W, H, tab, W + 1)) fail("sat", 1);
        report("sat_1024", ns() - start, (uint64_t)W * H);
        free(img); free(tab);
    }

    /* Downsample and pyramid 1024x1024. */
    {
        enum { W = 1024, H = 1024 };
        float *src = malloc((size_t)W * H * 4), *dst = malloc((size_t)(W / 2) * (H / 2) * 4);
        float *scratch = malloc((size_t)(W / 2) * H * 4);
        for (int i = 0; i < W * H; i++) src[i] = (float)rnd() / 4294967296.0f;
        uint64_t start = ns();
        if (downsample2_f32(src, W, H, dst, W / 2, scratch)) fail("down", 1);
        report("downsample_1024", ns() - start, (uint64_t)W * H);
        float *levels[12], *arena = malloc(4 * 1024 * 1024);
        Pyr p = {src, W, H, levels, 12, scratch, arena, 0, sizeof p};
        start = ns();
        if (pyramid_build_f32(&p)) fail("pyramid", 1);
        report("pyramid_1024", ns() - start, (uint64_t)W * H);
        free(src); free(dst); free(scratch); free(arena);
    }

    /* Affine warp 512x512. */
    {
        enum { W = 512, H = 512 };
        float *src = malloc((size_t)W * H * 16), *dst = malloc((size_t)W * H * 16);
        Warp w;
        memset(&w, 0, sizeof w);
        for (int i = 0; i < W * H * 4; i++) src[i] = (float)rnd() / 4294967296.0f;
        w.dst = dst; w.dw = W; w.dh = H; w.ds = W;
        w.src = src; w.sw = W; w.sh = H; w.ss = W;
        w.inv = (Mat){1, 0, 0, 1, -0.5f, -0.25f};
        w.size = sizeof w;
        uint64_t start = ns();
        if (image_warp_affine_premul_f32(&w)) fail("warp", 1);
        report("warp_512", ns() - start, (uint64_t)W * H);
        free(src); free(dst);
    }

    /* Ray/triangle 1M. */
    {
        RT rt;
        memset(&rt, 0, sizeof rt);
        rt.tmax = 1e30;
        rt.a[0] = -1; rt.a[1] = -1; rt.a[2] = 0;
        rt.b[0] = 1; rt.b[1] = -1; rt.b[2] = 0;
        rt.c[0] = 0; rt.c[1] = 1; rt.c[2] = 0;
        enum { N = 1000000 };
        uint64_t hits = 0, start = ns();
        for (int i = 0; i < N; i++) {
            rt.o[0] = (float)(rnd() % 1000) / 500.0f - 1.0f;
            rt.o[1] = (float)(rnd() % 1000) / 500.0f - 1.0f;
            rt.o[2] = 1.0f;
            rt.d[0] = 0; rt.d[1] = 0; rt.d[2] = -1;
            hits += ray_triangle_f32(&rt);
        }
        (void)hits;
        report("ray_triangle", ns() - start, N);
    }

    /* Segment intersection and rational compare. */
    {
        enum { N = 1000000 };
        HP hp;
        int32_t st;
        uint64_t start = ns(), hits = 0;
        for (int i = 0; i < N; i++) {
            Seg s;
            s.ax = (int32_t)(rnd() % 2001) - 1000;
            s.ay = (int32_t)(rnd() % 2001) - 1000;
            s.bx = (int32_t)(rnd() % 2001) - 1000;
            s.by = (int32_t)(rnd() % 2001) - 1000;
            s.cx = (int32_t)(rnd() % 2001) - 1000;
            s.cy = (int32_t)(rnd() % 2001) - 1000;
            s.dx = (int32_t)(rnd() % 2001) - 1000;
            s.dy = (int32_t)(rnd() % 2001) - 1000;
            if (segment_intersection_i32(&hp, &s, &st)) fail("segment", 1);
            hits += st == 1;
        }
        (void)hits;
        report("segment_intersect", ns() - start, N);

        HP a = {1, 2, 3}, b = {4, 5, 7};
        start = ns();
        int sum = 0;
        for (int i = 0; i < N; i++) {
            a.x = (int64_t)rnd();
            b.y = (int64_t)rnd();
            sum += hpoint_cmp_xy(&a, &b);
        }
        (void)sum;
        report("rational_cmp", ns() - start, N);
    }

    /* 256-bit multiply. */
    {
        enum { N = 10000000 };
        uint64_t a[2] = {rng, rng ^ 1}, b[2] = {rng, rng ^ 2}, out[4];
        uint64_t start = ns();
        for (int i = 0; i < N; i++) {
            a[0] += i;
            if (u256_mul_u128(a, b, out)) fail("u256", 1);
        }
        report("u256_mul", ns() - start, N);
    }

    return 0;
}

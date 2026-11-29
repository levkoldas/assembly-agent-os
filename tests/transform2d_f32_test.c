#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { float a, b, c, d, e, f; } Mat;

typedef struct {
    float *dst;
    uint64_t dst_w, dst_h, dst_stride;
    float *src;
    uint64_t src_w, src_h, src_stride;
    Mat inv;
    uint64_t size;
} Warp;

extern int32_t transform2d_mul_f32(Mat *, Mat *, Mat *);
extern int32_t transform2d_invert_f32(Mat *, Mat *);
extern int32_t image_warp_affine_premul_f32(Warp *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static float sample(float *src, uint64_t w, uint64_t h, uint64_t stride,
                    float sx, float sy, int c)
{
    float u = sx - 0.5f, v = sy - 0.5f;
    if (!(u >= 0.0f && v >= 0.0f && u <= (float)(w - 1) &&
          v <= (float)(h - 1)))
        return 0.0f;
    uint64_t ix = (uint64_t)u, iy = (uint64_t)v;
    float fx = u - (float)ix, fy = v - (float)iy;
    float p00 = src[(iy * stride + ix) * 4 + c];
    float p10 = ix + 1 < w ? src[(iy * stride + ix + 1) * 4 + c] : 0.0f;
    float p01 = iy + 1 < h ? src[((iy + 1) * stride + ix) * 4 + c] : 0.0f;
    float p11 = (ix + 1 < w && iy + 1 < h)
                    ? src[((iy + 1) * stride + ix + 1) * 4 + c]
                    : 0.0f;
    float top = p00 * (1.0f - fx) + p10 * fx;
    float bot = p01 * (1.0f - fx) + p11 * fx;
    return top * (1.0f - fy) + bot * fy;
}

static void apply(Mat *m, float x, float y, float *ox, float *oy)
{
    *ox = m->a * x + m->c * y + m->e;
    *oy = m->b * x + m->d * y + m->f;
}

static void warp_ref(Warp *ctx, float *out)
{
    for (uint64_t y = 0; y < ctx->dst_h; y++)
        for (uint64_t x = 0; x < ctx->dst_w; x++) {
            float sx, sy;
            apply(&ctx->inv, (float)x + 0.5f, (float)y + 0.5f, &sx, &sy);
            for (int c = 0; c < 4; c++)
                out[(y * ctx->dst_stride + x) * 4 + c] =
                    sample(ctx->src, ctx->src_w, ctx->src_h, ctx->src_stride,
                           sx, sy, c);
        }
}

static void fill_random(float *p, uint64_t n, uint64_t *state)
{
    for (uint64_t i = 0; i < n; i++) {
        *state ^= *state << 13; *state ^= *state >> 7; *state ^= *state << 17;
        p[i] = (float)(*state % 2001) / 1000.0f - 1.0f;
    }
}

int main(void)
{
    uint64_t rng = 0x123456789abcdef0ULL;
    for (int t = 0; t < 1000; t++) {
        Mat a, b, c, inv, back;
        for (int i = 0; i < 6; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            ((float *)&a)[i] = (float)(rng % 2001) / 1000.0f - 1.0f;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            ((float *)&b)[i] = (float)(rng % 2001) / 1000.0f - 1.0f;
        }
        float det = a.a * a.d - a.b * a.c;
        if (fabsf(det) < 0.05f)
            continue;
        check(transform2d_mul_f32(&c, &a, &b) == 0, "mul status");
        float rx, ry;
        apply(&a, b.e, b.f, &rx, &ry);
        check(fabsf(c.e - rx) <= 1e-4f && fabsf(c.f - ry) <= 1e-4f,
              "mul translation");
        check(transform2d_invert_f32(&inv, &a) == 0, "invert status");
        check(transform2d_mul_f32(&back, &inv, &a) == 0, "compose status");
        check(fabsf(back.a - 1) < 1e-4f && fabsf(back.d - 1) < 1e-4f &&
                  fabsf(back.b) < 1e-4f && fabsf(back.c) < 1e-4f &&
                  fabsf(back.e) < 1e-4f && fabsf(back.f) < 1e-4f,
              "inverse identity");
    }

    Mat zero = {0, 0, 0, 0, 0, 0};
    Mat out;
    check(transform2d_invert_f32(&out, &zero) == 1, "singular zero");
    Mat singular = {1, 2, 2, 4, 0, 0};
    check(transform2d_invert_f32(&out, &singular) == 1, "singular dependent");

    enum { SW = 9, SH = 7, DW = 11, DH = 8 };
    float src[SW * SH * 4], dst[DW * DH * 4], ref[DW * DH * 4];
    fill_random(src, SW * SH * 4, &rng);
    Warp w = {
        .dst = dst, .dst_w = DW, .dst_h = DH, .dst_stride = DW,
        .src = src, .src_w = SW, .src_h = SH, .src_stride = SW,
        .inv = {1, 0, 0, 1, 0, 0}, .size = sizeof(Warp),
    };
    check(image_warp_affine_premul_f32(&w) == 0, "identity warp status");
    for (int y = 0; y < DH; y++)
        for (int x = 0; x < DW; x++)
            for (int c = 0; c < 4; c++) {
                float want = (x < SW && y < SH)
                                 ? src[(y * SW + x) * 4 + c] : 0.0f;
                check(dst[(y * DW + x) * 4 + c] == want, "identity pixels");
            }

    w.inv = (Mat){1, 0, 0, 1, -2, -1};
    check(image_warp_affine_premul_f32(&w) == 0, "translation status");
    warp_ref(&w, ref);
    for (int i = 0; i < DW * DH * 4; i++)
        check(fabsf(dst[i] - ref[i]) <= 1e-6f, "translation reference");

    w.inv = (Mat){1, 0, 0, 1, -0.5f, -0.25f};
    check(image_warp_affine_premul_f32(&w) == 0, "subpixel status");
    warp_ref(&w, ref);
    for (int i = 0; i < DW * DH * 4; i++)
        check(fabsf(dst[i] - ref[i]) <= 1e-6f, "subpixel reference");

    for (int t = 0; t < 200; t++) {
        float ang = (float)(t + 1) * 0.017f;
        float scale = 0.5f + (float)(t % 7) * 0.1f;
        Mat rot = {cosf(ang) * scale, sinf(ang) * scale,
                   -sinf(ang) * scale, cosf(ang) * scale,
                   (float)(t % 5) - 2.0f, (float)(t % 3) - 1.0f};
        check(transform2d_invert_f32(&w.inv, &rot) == 0, "random inverse");
        check(image_warp_affine_premul_f32(&w) == 0, "random warp status");
        warp_ref(&w, ref);
        for (int i = 0; i < DW * DH * 4; i++)
            check(fabsf(dst[i] - ref[i]) <= 2e-5f, "random warp reference");
    }

    Warp bad = w;
    bad.dst = NULL;
    check(image_warp_affine_premul_f32(&bad) == 1, "null dst");
    bad = w;
    bad.src = NULL;
    check(image_warp_affine_premul_f32(&bad) == 1, "null src");
    bad = w;
    bad.dst_stride = 0;
    check(image_warp_affine_premul_f32(&bad) == 1, "short dst stride");
    bad = w;
    bad.src_stride = 0;
    check(image_warp_affine_premul_f32(&bad) == 1, "short src stride");
    check(image_warp_affine_premul_f32(NULL) == 1, "null context");

    printf("transform2d_f32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

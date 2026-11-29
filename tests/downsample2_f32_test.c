#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int32_t downsample2_f32(float *, uint64_t, uint64_t, float *, uint64_t,
                               float *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static float tap(float *src, uint64_t w, uint64_t h, int64_t x, int64_t y)
{
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if ((uint64_t)x >= w) x = (int64_t)w - 1;
    if ((uint64_t)y >= h) y = (int64_t)h - 1;
    return src[(uint64_t)y * w + (uint64_t)x];
}

static float ref_pixel(float *src, uint64_t w, uint64_t h, uint64_t ox,
                       uint64_t oy)
{
    static const float wt[5] = {1.0f / 16, 4.0f / 16, 6.0f / 16, 4.0f / 16,
                                1.0f / 16};
    int64_t cx = (int64_t)(2 * ox);
    int64_t cy = (int64_t)(2 * oy);
    float v = 0;
    for (int j = -2; j <= 2; j++)
        for (int i = -2; i <= 2; i++)
            v += tap(src, w, h, cx + i, cy + j) * wt[i + 2] * wt[j + 2];
    return v;
}

int main(void)
{
    uint64_t rng = 0x9e3779b97f4a7c15ULL;
    for (int t = 0; t < 500; t++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        uint64_t w = 1 + rng % 17;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        uint64_t h = 1 + rng % 17;
        uint64_t w2 = (w + 1) / 2, h2 = (h + 1) / 2;
        uint64_t stride = w2 + rng % 3;
        float *src = malloc(w * h * sizeof *src);
        float *scratch = malloc(w2 * h * sizeof *scratch);
        float *dst = malloc(stride * h2 * sizeof *dst);
        for (uint64_t i = 0; i < w * h; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            src[i] = (float)(int32_t)(rng % 2001) / 100.0f - 10.0f;
        }
        check(downsample2_f32(src, w, h, dst, stride, scratch) == 0,
              "downsample status");
        for (uint64_t y = 0; y < h2; y++)
            for (uint64_t x = 0; x < w2; x++) {
                float got = dst[y * stride + x];
                float want = ref_pixel(src, w, h, x, y);
                check(fabsf(got - want) <= 2e-5f, "downsample value");
            }
        free(src);
        free(scratch);
        free(dst);
    }

    float one = 7.25f;
    float src1[1] = {one}, scratch1[1], dst1[1];
    check(downsample2_f32(src1, 1, 1, dst1, 1, scratch1) == 0, "1x1 status");
    check(fabsf(dst1[0] - one) <= 1e-7f, "1x1 constant");

    check(downsample2_f32(NULL, 1, 1, dst1, 1, scratch1) == 1, "null src");
    check(downsample2_f32(src1, 0, 1, dst1, 1, scratch1) == 1, "zero width");
    check(downsample2_f32(src1, 1, 0, dst1, 1, scratch1) == 1, "zero height");
    check(downsample2_f32(src1, 1, 1, NULL, 1, scratch1) == 1, "null dst");
    check(downsample2_f32(src1, 1, 1, dst1, 1, NULL) == 1, "null scratch");
    check(downsample2_f32(src1, 3, 1, dst1, 1, scratch1) == 1,
          "short stride");

    printf("downsample2_f32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

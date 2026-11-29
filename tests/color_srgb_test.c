#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int32_t srgb_rgba_u8_to_linear_f32(uint8_t *, float *, uint64_t);
extern int32_t linear_f32_to_srgb_rgba_u8(float *, uint8_t *, uint64_t);
extern int32_t blend_premul_f32(float *, float *, uint64_t);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static float ref_linear(unsigned code)
{
    double c = (double)code / 255.0;
    if (c <= 0.04045)
        return (float)(c / 12.92);
    return (float)pow((c + 0.055) / 1.055, 2.4);
}

int main(void)
{
    uint8_t src[256 * 4], out[256 * 4], back[256 * 4];
    float lin[256 * 4];
    for (unsigned i = 0; i < 256; i++) {
        src[i * 4 + 0] = (uint8_t)i;
        src[i * 4 + 1] = (uint8_t)(255 - i);
        src[i * 4 + 2] = (uint8_t)((i * 73) & 255);
        src[i * 4 + 3] = (uint8_t)i;
    }

    check(srgb_rgba_u8_to_linear_f32(src, lin, 256) == 0, "decode status");
    for (unsigned i = 0; i < 256; i++) {
        float a = (float)i / 255.0f;
        check(fabsf(lin[i * 4] - ref_linear(i) * a) <= 1e-7f,
              "premultiplied red transfer");
        check(fabsf(lin[i * 4 + 1] - ref_linear(255 - i) * a) <= 1e-7f,
              "premultiplied green transfer");
        check(fabsf(lin[i * 4 + 2] - ref_linear((i * 73) & 255) * a) <= 1e-7f,
              "premultiplied blue transfer");
        check(fabsf(lin[i * 4 + 3] - a) <= 1e-7f, "alpha transfer");
    }

    check(linear_f32_to_srgb_rgba_u8(lin, back, 256) == 0, "encode status");
    for (unsigned i = 0; i < 256; i++) {
        if (i == 0) {
            check(back[0] == 0 && back[1] == 0 && back[2] == 0 && back[3] == 0,
                  "zero alpha round trip");
        } else {
            check(memcmp(src + i * 4, back + i * 4, 4) == 0,
                  "all-code round trip");
        }
    }

    float one[4] = {0.5f, 0.0f, 0.0f, 0.5f};
    float dst[4] = {0.0f, 0.4f, 0.0f, 1.0f};
    check(blend_premul_f32(dst, one, 1) == 0, "blend status");
    check(fabsf(dst[0] - 0.5f) <= 1e-6f, "blend red");
    check(fabsf(dst[1] - 0.2f) <= 1e-6f, "blend green");
    check(fabsf(dst[2] - 0.0f) <= 1e-6f, "blend blue");
    check(fabsf(dst[3] - 1.0f) <= 1e-6f, "blend alpha");

    uint64_t rng = 1;
    for (int t = 0; t < 1000; t++) {
        float a[4], d[4], save[4];
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        float sa = (float)(rng & 0xffff) / 65535.0f;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        float da = (float)(rng & 0xffff) / 65535.0f;
        a[0] = sa * 0.37f; a[1] = sa * 0.21f; a[2] = sa * 0.42f; a[3] = sa;
        d[0] = da * 0.11f; d[1] = da * 0.71f; d[2] = da * 0.18f; d[3] = da;
        memcpy(save, d, sizeof save);
        check(blend_premul_f32(d, a, 1) == 0, "random blend status");
        for (int c = 0; c < 4; c++) {
            float want = a[c] + save[c] * (1.0f - a[3]);
            char msg[32];
            snprintf(msg, sizeof msg, "random blend %d", c);
            check(fabsf(d[c] - want) <= 1e-5f, msg);
        }
    }

    float neg[4] = {-0.5f, 0.0f, 0.0f, 0.25f};
    linear_f32_to_srgb_rgba_u8(neg, out, 1);
    check(out[0] == 0, "encode clamps low");
    float high[4] = {2.0f, 1.0f, 0.5f, 2.0f};
    linear_f32_to_srgb_rgba_u8(high, out, 1);
    check(out[0] == 255 && out[1] == 255 && out[3] == 255,
          "encode clamps high");

    check(srgb_rgba_u8_to_linear_f32(NULL, lin, 1) == 1, "decode null");
    check(linear_f32_to_srgb_rgba_u8(NULL, out, 1) == 1, "encode null");
    check(blend_premul_f32(NULL, lin, 1) == 1, "blend null");
    check(srgb_rgba_u8_to_linear_f32(NULL, NULL, 0) == 0, "empty decode");
    check(linear_f32_to_srgb_rgba_u8(NULL, NULL, 0) == 0, "empty encode");
    check(blend_premul_f32(NULL, NULL, 0) == 0, "empty blend");

    printf("color_srgb: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

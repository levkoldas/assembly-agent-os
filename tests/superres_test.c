#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern const int16_t av1_superres_filter[];

extern int av1_superres_upscale(uint16_t *dst, const uint16_t *src,
                                uint32_t down_w, uint32_t up_w, int32_t max_x,
                                uint32_t plane_h, uint32_t dst_stride,
                                uint32_t src_stride, uint32_t bit_depth);

/* Upscale_Filter transcribed from the spec text (section 7.16), independent
 * of the generated lib/media/av1_superres.inc. */
static const int spec_upscale_filter[64][8] = {
    { 0, 0, 0, 128, 0, 0, 0, 0 },        { 0, 0, -1, 128, 2, -1, 0, 0 },
    { 0, 1, -3, 127, 4, -2, 1, 0 },      { 0, 1, -4, 127, 6, -3, 1, 0 },
    { 0, 2, -6, 126, 8, -3, 1, 0 },      { 0, 2, -7, 125, 11, -4, 1, 0 },
    { -1, 2, -8, 125, 13, -5, 2, 0 },    { -1, 3, -9, 124, 15, -6, 2, 0 },
    { -1, 3, -10, 123, 18, -6, 2, -1 },  { -1, 3, -11, 122, 20, -7, 3, -1 },
    { -1, 4, -12, 121, 22, -8, 3, -1 },  { -1, 4, -13, 120, 25, -9, 3, -1 },
    { -1, 4, -14, 118, 28, -9, 3, -1 },  { -1, 4, -15, 117, 30, -10, 4, -1 },
    { -1, 5, -16, 116, 32, -11, 4, -1 }, { -1, 5, -16, 114, 35, -12, 4, -1 },
    { -1, 5, -17, 112, 38, -12, 4, -1 }, { -1, 5, -18, 111, 40, -13, 5, -1 },
    { -1, 5, -18, 109, 43, -14, 5, -1 }, { -1, 6, -19, 107, 45, -14, 5, -1 },
    { -1, 6, -19, 105, 48, -15, 5, -1 }, { -1, 6, -19, 103, 51, -16, 5, -1 },
    { -1, 6, -20, 101, 53, -16, 6, -1 }, { -1, 6, -20, 99, 56, -17, 6, -1 },
    { -1, 6, -20, 97, 58, -17, 6, -1 },  { -1, 6, -20, 95, 61, -18, 6, -1 },
    { -2, 7, -20, 93, 64, -18, 6, -2 },  { -2, 7, -20, 91, 66, -19, 6, -1 },
    { -2, 7, -20, 88, 69, -19, 6, -1 },  { -2, 7, -20, 86, 71, -19, 6, -1 },
    { -2, 7, -20, 84, 74, -20, 7, -2 },  { -2, 7, -20, 81, 76, -20, 7, -1 },
    { -2, 7, -20, 79, 79, -20, 7, -2 },  { -1, 7, -20, 76, 81, -20, 7, -2 },
    { -2, 7, -20, 74, 84, -20, 7, -2 },  { -1, 6, -19, 71, 86, -20, 7, -2 },
    { -1, 6, -19, 69, 88, -20, 7, -2 },  { -1, 6, -19, 66, 91, -20, 7, -2 },
    { -2, 6, -18, 64, 93, -20, 7, -2 },  { -1, 6, -18, 61, 95, -20, 6, -1 },
    { -1, 6, -17, 58, 97, -20, 6, -1 },  { -1, 6, -17, 56, 99, -20, 6, -1 },
    { -1, 6, -16, 53, 101, -20, 6, -1 }, { -1, 5, -16, 51, 103, -19, 6, -1 },
    { -1, 5, -15, 48, 105, -19, 6, -1 }, { -1, 5, -14, 45, 107, -19, 6, -1 },
    { -1, 5, -14, 43, 109, -18, 5, -1 }, { -1, 5, -13, 40, 111, -18, 5, -1 },
    { -1, 4, -12, 38, 112, -17, 5, -1 }, { -1, 4, -12, 35, 114, -16, 5, -1 },
    { -1, 4, -11, 32, 116, -16, 5, -1 }, { -1, 4, -10, 30, 117, -15, 4, -1 },
    { -1, 3, -9, 28, 118, -14, 4, -1 },  { -1, 3, -9, 25, 120, -13, 4, -1 },
    { -1, 3, -8, 22, 121, -12, 4, -1 },  { -1, 3, -7, 20, 122, -11, 3, -1 },
    { -1, 2, -6, 18, 123, -10, 3, -1 },  { 0, 2, -6, 15, 124, -9, 3, -1 },
    { 0, 2, -5, 13, 125, -8, 2, -1 },    { 0, 1, -4, 11, 125, -7, 2, 0 },
    { 0, 1, -3, 8, 126, -6, 2, 0 },      { 0, 1, -3, 6, 127, -4, 1, 0 },
    { 0, 1, -2, 4, 127, -3, 1, 0 },      { 0, 0, -1, 2, 128, -1, 0, 0 },
};

/* Spec 7.16 for one plane; '/' is C division (truncation toward zero). */
static void ref_upscale16(uint16_t *dst, const uint16_t *src, int down,
                          int up, int max_x, int h, int ds, int ss, int bd)
{
    int step = ((down << 14) + (up / 2)) / up;
    int err = up * step - (down << 14);
    int initial = (-((up - down) << 13) + up / 2) / up + (1 << 7) - err / 2;
    initial &= (1 << 14) - 1;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < up; x++) {
            int src_x = -(1 << 14) + initial + x * step;
            int px = src_x >> 14;
            int sub = (src_x & ((1 << 14) - 1)) >> 8;
            int sum = 0;
            for (int k = 0; k < 8; k++) {
                int sx = px + (k - 3);
                if (sx < 0) sx = 0;
                if (sx > max_x) sx = max_x;
                sum += src[y * ss + sx] * spec_upscale_filter[sub][k];
            }
            int v = (sum + 64) >> 7;
            if (v < 0) v = 0;
            if (v > (1 << bd) - 1) v = (1 << bd) - 1;
            dst[y * ds + x] = (uint16_t)v;
        }
}

static int test_u16(void)
{
    enum { SS = 320, DS = 320, H = 6 };
    static uint16_t src[H * SS], a[H * DS], b[H * DS];
    int fails = 0;
    /* table check against the spec text */
    for (int i = 0; i < 64 * 8; i++)
        if (av1_superres_filter[i] != spec_upscale_filter[i / 8][i % 8]) {
            printf("av1_superres_filter[%d] = %d, spec %d\n", i,
                   av1_superres_filter[i], spec_upscale_filter[i / 8][i % 8]);
            return 1;
        }
    uint32_t seed = 12345;
    for (int bd = 8; bd <= 10; bd += 2)
        for (int denom = 9; denom <= 16; denom++)
            for (int uw = 16; uw <= 300; uw += 23)
                for (int sub = 0; sub <= 1; sub++) {
                    /* FrameWidth from UpscaledWidth per 5.9.8 compute_image_size */
                    int fw = (uw * 8 + denom / 2) / denom;
                    int down = (fw + sub) >> sub, up = (uw + sub) >> sub;
                    if (up <= down) continue;
                    int mi_cols = 2 * ((fw + 7) >> 3);
                    int max_x = (mi_cols >> sub) * 4 - 1;
                    for (int i = 0; i < H * SS; i++) {
                        seed = seed * 1103515245u + 12345u;
                        src[i] = (uint16_t)((seed >> 8) & ((1u << bd) - 1));
                        if ((seed >> 20) & 1)
                            src[i] = (seed >> 21) & 1 ? (uint16_t)((1u << bd) - 1) : 0;
                    }
                    memset(a, 0xA5, sizeof a);
                    memset(b, 0xA5, sizeof b);
                    if (av1_superres_upscale(a, src, (uint32_t)down, (uint32_t)up,
                                             max_x, H, DS * 2, SS * 2, (uint32_t)bd)) {
                        printf("u16 rejected bd=%d denom=%d fw=%d\n", bd, denom, fw);
                        fails++;
                        continue;
                    }
                    ref_upscale16(b, src, down, up, max_x, H, DS, SS, bd);
                    if (memcmp(a, b, sizeof a)) {
                        printf("u16 mismatch bd=%d denom=%d fw=%d sub=%d\n", bd, denom, fw, sub);
                        fails++;
                    }
                }
    if (av1_superres_upscale(a, src, 8, 8, 7, 1, DS * 2, SS * 2, 8) == 0) fails++;
    if (av1_superres_upscale(a, src, 8, 10, 7, 1, DS * 2, SS * 2, 12) == 0) fails++;
    return fails;
}

int main(void)
{
    if (test_u16()) return 1;
    puts("superres_test: passed");
    return 0;
}

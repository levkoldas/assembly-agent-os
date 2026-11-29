#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int32_t sat_u32_build(uint32_t *, uint64_t, uint64_t, uint64_t *,
                             uint64_t);
extern uint64_t sat_u32_rect(uint64_t *, uint64_t, uint64_t, uint64_t,
                             uint64_t, uint64_t);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static uint64_t naive(uint32_t *src, uint64_t w, uint64_t h, uint64_t x0,
                      uint64_t y0, uint64_t x1, uint64_t y1)
{
    (void)h;
    uint64_t s = 0;
    for (uint64_t y = y0; y < y1; y++)
        for (uint64_t x = x0; x < x1; x++)
            s += src[y * w + x];
    return s;
}

int main(void)
{
    uint32_t small[9];
    for (unsigned i = 0; i < 9; i++)
        small[i] = i + 1;
    uint64_t sat[5 * 5];
    memset(sat, 0xff, sizeof sat);
    check(sat_u32_build(small, 3, 3, sat, 5) == 0, "small build");
    static const uint64_t want[5][5] = {
        {0, 0, 0, 0, 0},
        {0, 1, 3, 6, 0},
        {0, 5, 12, 21, 0},
        {0, 12, 27, 45, 0},
        {0, 0, 0, 0, 0},
    };
    for (unsigned y = 0; y <= 3; y++)
        for (unsigned x = 0; x <= 3; x++)
            check(sat[y * 5 + x] == want[y][x], "small table");

    for (uint64_t y0 = 0; y0 <= 3; y0++)
        for (uint64_t y1 = y0; y1 <= 3; y1++)
            for (uint64_t x0 = 0; x0 <= 3; x0++)
                for (uint64_t x1 = x0; x1 <= 3; x1++) {
                    char msg[64];
                    snprintf(msg, sizeof msg, "small rect %llu %llu %llu %llu",
                             (unsigned long long)x0, (unsigned long long)y0,
                             (unsigned long long)x1, (unsigned long long)y1);
                    check(sat_u32_rect(sat, 5, x0, y0, x1, y1) ==
                              naive(small, 3, 3, x0, y0, x1, y1),
                          msg);
                }

    uint64_t rng = 0x123456789abcdef0ULL;
    for (int t = 0; t < 200; t++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        uint64_t w = 1 + rng % 20;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        uint64_t h = 1 + rng % 20;
        uint64_t stride = w + 1 + rng % 3;
        uint32_t *src = malloc(w * h * sizeof *src);
        uint64_t *tab = malloc(stride * (h + 1) * sizeof *tab);
        memset(tab, 0xff, stride * (h + 1) * sizeof *tab);
        for (uint64_t i = 0; i < w * h; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            src[i] = (uint32_t)rng;
        }
        check(sat_u32_build(src, w, h, tab, stride) == 0, "random build");
        for (uint64_t y = 0; y <= h; y++) {
            for (uint64_t x = 0; x <= w; x++) {
                uint64_t expect = 0;
                if (y && x)
                    expect = naive(src, w, h, 0, 0, x, y);
                check(tab[y * stride + x] == expect, "random table");
            }
            for (uint64_t x = w + 1; x < stride; x++) {
                uint64_t want_pad = y == 0 ? 0 : 0xffffffffffffffffULL;
                check(tab[y * stride + x] == want_pad, "padding contract");
            }
        }
        for (int q = 0; q < 30; q++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint64_t x0 = rng % (w + 1);
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint64_t x1 = x0 + rng % (w - x0 + 1);
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint64_t y0 = rng % (h + 1);
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint64_t y1 = y0 + rng % (h - y0 + 1);
            check(sat_u32_rect(tab, stride, x0, y0, x1, y1) ==
                      naive(src, w, h, x0, y0, x1, y1),
                  "random rect");
        }
        free(src);
        free(tab);
    }

    check(sat_u32_build(NULL, 1, 1, sat, 2) == 1, "null src");
    check(sat_u32_build(small, 0, 1, sat, 2) == 1, "zero width");
    check(sat_u32_build(small, 1, 0, sat, 2) == 1, "zero height");
    check(sat_u32_build(small, 3, 3, sat, 3) == 1, "short stride");
    check(sat_u32_build(small, 3, 3, NULL, 4) == 1, "null dst");

    printf("sat_u32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

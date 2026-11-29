/* yuv_planes_test.c - yuv420_layout geometry, halo, monochrome and overflow
 * checks.  The BGRX presentation kernel is covered by tests/yuv_bgrx_test.c. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int yuv420_layout(uint64_t w, uint64_t h, uint32_t bytes,
                         uint32_t halo, uint32_t flags, void *out);

#define YPL_W 0
#define YPL_H 4
#define YPL_STRIDE 8
#define YPL_CW 12
#define YPL_CH 16
#define YPL_CSTRIDE 20
#define YPL_BYTES 24
#define YPL_HALO 28
#define YPL_FLAGS 32
#define YPL_LUMA 40
#define YPL_CHROMA 48
#define YPL_TOTAL 56

static uint64_t u32(const unsigned char *p) { uint64_t v; memcpy(&v, p, 4); return (uint32_t)v; }
static uint64_t u64(const unsigned char *p) { uint64_t v; memcpy(&v, p, 8); return v; }

int main(void) {
    unsigned char l[64];
    memset(l, 0, sizeof l);
    if (yuv420_layout(1920, 1080, 1, 4, 0, l) != 0) return 1;
    if (u32(l + YPL_W) != 1920 || u32(l + YPL_H) != 1080) return 1;
    if (u32(l + YPL_STRIDE) != 1984) { printf("stride %llu\n", (unsigned long long)u32(l + YPL_STRIDE)); return 1; }
    if (u32(l + YPL_CW) != 960 || u32(l + YPL_CH) != 540) return 1;
    if (u32(l + YPL_CSTRIDE) != 1024) return 1;
    uint64_t luma = 1984ull * (1080 + 8) * 1;
    uint64_t chroma = 1024ull * (540 + 8) * 1;
    if (u64(l + YPL_LUMA) != luma) return 1;
    if (u64(l + YPL_CHROMA) != chroma) return 1;
    if (u64(l + YPL_TOTAL) != luma + 2 * chroma) return 1;

    memset(l, 0, sizeof l);
    if (yuv420_layout(3840, 2160, 2, 0, 0, l) != 0) return 1;
    if (u32(l + YPL_STRIDE) != 3840 || u32(l + YPL_CSTRIDE) != 1920) return 1;
    if (u32(l + YPL_BYTES) != 2) return 1;
    if (u64(l + YPL_TOTAL) != (3840ull * 2160 + 2ull * 1920 * 1080) * 2) return 1;

    memset(l, 0, sizeof l);
    if (yuv420_layout(640, 480, 1, 8, 1, l) != 0) return 1;
    if (u64(l + YPL_CHROMA) != 0 || u64(l + YPL_TOTAL) != u64(l + YPL_LUMA)) return 1;

    if (yuv420_layout(0, 480, 1, 0, 0, l) == 0) return 1;
    if (yuv420_layout(641, 480, 1, 0, 0, l) == 0) return 1;
    if (yuv420_layout(640, 480, 3, 0, 0, l) == 0) return 1;
    if (yuv420_layout(8194, 8192, 2, 64, 0, l) == 0) return 1;
    puts("yuv_planes_test: passed");
    return 0;
}

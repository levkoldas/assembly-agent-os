/* Independent known-answer and boundary tests for pure pointer mapping. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern void pointer_map_abs(const uint8_t *snap, uint32_t w, uint32_t h,
                            uint32_t *out);
extern void pointer_map_rel(const uint8_t *snap, uint32_t w, uint32_t h,
                            uint32_t *out);

enum { X = 0, Y = 4, MINX = 20, MAXX = 24, MINY = 28, MAXY = 32,
       DX = 40, DY = 44, SNAP = 48 };

static void put32(uint8_t *p, unsigned off, uint32_t v)
{
    memcpy(p + off, &v, sizeof v);
}

static void puti32(uint8_t *p, unsigned off, int32_t v)
{
    memcpy(p + off, &v, sizeof v);
}

static int abs_case(const char *tag, uint32_t x, uint32_t y,
                    uint32_t minx, uint32_t maxx, uint32_t miny, uint32_t maxy,
                    uint32_t w, uint32_t h, uint32_t ex, uint32_t ey)
{
    uint8_t snap[SNAP] = {0};
    uint32_t out[2] = {0xffffffffu, 0xffffffffu};
    put32(snap, X, x);
    put32(snap, Y, y);
    put32(snap, MINX, minx);
    put32(snap, MAXX, maxx);
    put32(snap, MINY, miny);
    put32(snap, MAXY, maxy);
    pointer_map_abs(snap, w, h, out);
    if (out[0] != ex || out[1] != ey) {
        fprintf(stderr, "%s got %u,%u want %u,%u\n", tag, out[0], out[1],
                ex, ey);
        return 1;
    }
    return 0;
}

static int rel_case(const char *tag, uint32_t x, uint32_t y, int32_t dx,
                    int32_t dy, uint32_t w, uint32_t h,
                    uint32_t ex, uint32_t ey)
{
    uint8_t snap[SNAP] = {0};
    uint32_t out[2] = {x, y};
    puti32(snap, DX, dx);
    puti32(snap, DY, dy);
    pointer_map_rel(snap, w, h, out);
    if (out[0] != ex || out[1] != ey) {
        fprintf(stderr, "%s got %u,%u want %u,%u\n", tag, out[0], out[1],
                ex, ey);
        return 1;
    }
    return 0;
}

int main(void)
{
    if (abs_case("center", 2048, 1536, 0, 4095, 0, 3071, 1024, 768,
                 512, 384)) return 1;
    if (abs_case("endpoints", 4095, 3071, 0, 4095, 0, 3071, 1024, 768,
                 1023, 767)) return 1;
    if (abs_case("clamp-low", 1, 2, 100, 200, 100, 200, 64, 64, 0, 0))
        return 1;
    if (abs_case("clamp-high", 999, 999, 100, 200, 100, 200, 64, 64,
                 63, 63)) return 1;
    if (abs_case("offset-range", 50, 75, 10, 110, 20, 120, 11, 11, 4, 6))
        return 1;
    if (abs_case("zero-span", 50, 75, 10, 10, 20, 20, 11, 11, 0, 0))
        return 1;
    if (abs_case("small", 5, 5, 0, 10, 0, 10, 2, 2, 1, 1)) return 1;
    if (rel_case("move", 100, 100, 17, -9, 640, 480, 117, 91)) return 1;
    if (rel_case("clamp-left", 10, 10, -50, -50, 640, 480, 0, 0)) return 1;
    if (rel_case("clamp-right", 630, 470, 50, 50, 640, 480, 639, 479))
        return 1;
    if (rel_case("full-range", 0, 0, 0x7fffffff, 0x7fffffff, 640, 480,
                 639, 479)) return 1;
    if (rel_case("negative-range", 639, 479, -0x80000000, -0x80000000,
                 640, 480, 0, 0)) return 1;
    if (abs_case("zero-width", 50, 75, 10, 110, 20, 120, 0, 11, 0, 6))
        return 1;
    if (abs_case("zero-height", 50, 75, 10, 110, 20, 120, 11, 0, 4, 0))
        return 1;
    if (rel_case("zero-width", 100, 100, 17, -9, 0, 480, 0, 91)) return 1;
    if (rel_case("zero-height", 100, 100, 17, -9, 640, 0, 117, 0))
        return 1;
    return 0;
}

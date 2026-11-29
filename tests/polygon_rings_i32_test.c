#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x, y; } P2;
typedef struct { const P2 *points; uint64_t count; } Ring;

extern int32_t polygon_rings_contains_i32(const Ring *, uint64_t, int32_t,
                                          int32_t);
extern int32_t polygon_ring_area2_i32(const Ring *, __int128 *);
extern int32_t point_in_polygon_i32(const P2 *, uint64_t, int32_t, int32_t);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

int main(void)
{
    P2 outer[] = {{0, 0}, {4, 0}, {4, 4}, {0, 4}};
    P2 hole[] = {{1, 1}, {1, 3}, {3, 3}, {3, 1}};
    Ring rings[2] = {{outer, 4}, {hole, 4}};
    __int128 area;

    check(polygon_ring_area2_i32(&rings[0], &area) == 0 && area == 32,
          "outer area");
    check(polygon_ring_area2_i32(&rings[1], &area) == 0 && area == -8,
          "hole area");

    check(polygon_rings_contains_i32(rings, 2, 2, 2) == 0,
          "inside hole");
    check(polygon_rings_contains_i32(rings, 2, 0, 2) == -1,
          "outer boundary");
    check(polygon_rings_contains_i32(rings, 2, 1, 2) == -1,
          "hole boundary");
    check(polygon_rings_contains_i32(rings, 2, 5, 5) == 0, "outside");
    check(polygon_rings_contains_i32(rings, 2, 0, 0) == -1, "vertex");
    check(polygon_rings_contains_i32(rings, 2, 1, 0) == -1, "edge");

    P2 overlap_a[] = {{0, 0}, {4, 0}, {4, 4}, {0, 4}};
    P2 overlap_b[] = {{2, 2}, {6, 2}, {6, 6}, {2, 6}};
    Ring overlap[2] = {{overlap_a, 4}, {overlap_b, 4}};
    check(polygon_rings_contains_i32(overlap, 2, 3, 3) == 1,
          "overlap winding");

    Ring bad = {NULL, 4};
    check(polygon_rings_contains_i32(&bad, 1, 0, 0) == -2, "null ring");
    bad = rings[0];
    bad.count = 2;
    check(polygon_rings_contains_i32(&bad, 1, 0, 0) == -2, "short ring");
    check(polygon_rings_contains_i32(NULL, 1, 0, 0) == -2, "null rings");
    check(polygon_rings_contains_i32(rings, 0, 0, 0) == -2, "zero rings");
    check(polygon_ring_area2_i32(NULL, &area) == 1, "area null ring");
    check(polygon_ring_area2_i32(&rings[0], NULL) == 1, "area null out");

    P2 poly[] = {{0, 0}, {10, 0}, {10, 10}, {5, 15}, {0, 10}};
    Ring one = {poly, 5};
    for (int y = -2; y <= 17; y++)
        for (int x = -2; x <= 12; x++) {
            int want = point_in_polygon_i32(poly, 5, x, y);
            int got = polygon_rings_contains_i32(&one, 1, x, y);
            check(got == want, "single-ring reference");
        }

    uint64_t rng = 0x243f6a8885a308d3ULL;
    for (int t = 0; t < 2000; t++) {
        P2 p[8];
        for (int i = 0; i < 8; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            p[i].x = (int32_t)(rng % 21) - 10;
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            p[i].y = (int32_t)(rng % 21) - 10;
        }
        Ring r = {p, 8};
        __int128 ref = 0;
        for (int i = 0; i < 8; i++) {
            int j = (i + 1) & 7;
            ref += (__int128)p[i].x * p[j].y - (__int128)p[i].y * p[j].x;
        }
        check(polygon_ring_area2_i32(&r, &area) == 0 && area == ref,
              "random area");
    }

    printf("polygon_rings_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

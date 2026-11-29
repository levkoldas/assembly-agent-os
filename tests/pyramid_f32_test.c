#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    float *base;
    uint64_t width, height;
    float **level_ptrs;
    uint64_t level_capacity;
    float *scratch;
    float *arena;
    uint64_t level_count;
    uint64_t size;
} Pyramid;

extern int32_t pyramid_build_f32(Pyramid *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static uint64_t level_floats(uint64_t w, uint64_t h)
{
    return w * h;
}

int main(void)
{
    float base[17 * 5];
    for (unsigned i = 0; i < 17 * 5; i++)
        base[i] = 3.5f;
    float arena[512];
    float *levels[16];
    float scratch[17 * 5];
    Pyramid p = {
        .base = base,
        .width = 17,
        .height = 5,
        .level_ptrs = levels,
        .level_capacity = 16,
        .scratch = scratch,
        .arena = arena,
        .level_count = 0,
        .size = sizeof(Pyramid),
    };
    check(pyramid_build_f32(&p) == 0, "build status");
    check(p.level_count == 6, "level count 17x5");
    uint64_t w = 17, h = 5;
    uint64_t used = 0;
    check(levels[0] == base, "base level pointer");
    uint64_t rw = (w + 1) / 2, rh = (h + 1) / 2;
    for (uint64_t i = 1; i < p.level_count; i++) {
        check(levels[i] == arena + used, "packed level pointer");
        used += level_floats(rw, rh);
        rw = (rw + 1) / 2;
        rh = (rh + 1) / 2;
    }
    w = 17;
    h = 5;
    for (uint64_t i = 0; i < p.level_count; i++) {
        for (uint64_t k = 0; k < level_floats(w, h); k++)
            check(levels[i][k] == 3.5f, "constant level");
        w = (w + 1) / 2;
        h = (h + 1) / 2;
    }
    check(w == 1 && h == 1, "terminal dimensions");
    check(used <= sizeof(arena) / sizeof(arena[0]), "arena fits");

    float one[1] = {2.0f};
    float one_arena[1];
    float *one_levels[1];
    Pyramid q = {
        .base = one,
        .width = 1,
        .height = 1,
        .level_ptrs = one_levels,
        .level_capacity = 1,
        .scratch = scratch,
        .arena = NULL,
        .level_count = 0,
        .size = sizeof(Pyramid),
    };
    check(pyramid_build_f32(&q) == 0, "1x1 status");
    check(q.level_count == 1 && one_levels[0] == one, "1x1 level");
    (void)one_arena;

    float base2[8 * 6];
    for (unsigned i = 0; i < 8 * 6; i++)
        base2[i] = 1.0f;
    float *levels2[10];
    Pyramid r = {
        .base = base2,
        .width = 8,
        .height = 6,
        .level_ptrs = levels2,
        .level_capacity = 2,
        .scratch = scratch,
        .arena = arena,
        .level_count = 0,
        .size = sizeof(Pyramid),
    };
    check(pyramid_build_f32(&r) == 0, "capacity status");
    check(r.level_count == 2, "capacity level count");

    Pyramid bad = r;
    bad.base = NULL;
    check(pyramid_build_f32(&bad) == 1, "null base");
    bad = r;
    bad.width = 0;
    check(pyramid_build_f32(&bad) == 1, "zero width");
    bad = r;
    bad.level_ptrs = NULL;
    check(pyramid_build_f32(&bad) == 1, "null levels");
    bad = r;
    bad.level_capacity = 0;
    check(pyramid_build_f32(&bad) == 1, "zero capacity");
    bad = r;
    bad.scratch = NULL;
    check(pyramid_build_f32(&bad) == 1, "null scratch");
    bad = r;
    bad.arena = NULL;
    check(pyramid_build_f32(&bad) == 1, "null arena");
    check(pyramid_build_f32(NULL) == 1, "null context");

    printf("pyramid_f32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

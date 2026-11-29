/* Independent __int128 oracle for exact i32 orientation. */
#include <stdint.h>
#include <stdio.h>

typedef struct {
    int32_t x;
    int32_t y;
} Pt;


/* Declared with the real ABI below. */
__asm__(
    ".globl orient_i32_wrap\n"
    "orient_i32_wrap:\n"
    "  call orient_i32\n"
    "  testl %eax, %eax\n"
    "  jnz .Lorient_bad\n"
    "  movslq %edx, %rax\n"
    "  ret\n"
    ".Lorient_bad:\n"
    "  movq $0x7fffffff, %rax\n"
    "  ret\n");

extern int64_t orient_i32_wrap(const Pt *a, const Pt *b, const Pt *c);

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static int ref(const Pt *a, const Pt *b, const Pt *c)
{
    __int128 dx1 = (__int128)b->x - a->x;
    __int128 dy1 = (__int128)b->y - a->y;
    __int128 dx2 = (__int128)c->x - a->x;
    __int128 dy2 = (__int128)c->y - a->y;
    __int128 v = dx1 * dy2 - dy1 * dx2;
    return v > 0 ? 1 : v < 0 ? -1 : 0;
}

static uint64_t rng_state = 0xa4093822299f31d0ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

static void one(Pt a, Pt b, Pt c)
{
    int64_t got = orient_i32_wrap(&a, &b, &c);
    int want = ref(&a, &b, &c);
    if (got != want) {
        fprintf(stderr, "FAIL orientation (%d,%d) (%d,%d) (%d,%d): %lld != %d\n",
                a.x, a.y, b.x, b.y, c.x, c.y, (long long)got, want);
        failures++;
    }
}

int main(void)
{
    Pt a = {0, 0}, b = {1, 0}, c = {0, 1};
    check(orient_i32_wrap(&a, &b, &c) == 1, "ccw");
    c.y = -1;
    check(orient_i32_wrap(&a, &b, &c) == -1, "cw");
    c.y = 0;
    check(orient_i32_wrap(&a, &b, &c) == 0, "collinear");
    check(orient_i32_wrap(NULL, &b, &c) == 0x7fffffff, "null a");
    check(orient_i32_wrap(&a, NULL, &c) == 0x7fffffff, "null b");
    check(orient_i32_wrap(&a, &b, NULL) == 0x7fffffff, "null c");

    Pt ex[8] = {
        {INT32_MIN, INT32_MIN}, {INT32_MIN, INT32_MAX},
        {INT32_MAX, INT32_MIN}, {INT32_MAX, INT32_MAX},
        {INT32_MIN, 0}, {INT32_MAX, 0}, {0, INT32_MIN}, {0, INT32_MAX}
    };
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++)
            for (int k = 0; k < 8; k++)
                one(ex[i], ex[j], ex[k]);

    for (int i = 0; i < 100000; i++) {
        Pt p = {(int32_t)rnd(), (int32_t)rnd()};
        Pt q = {(int32_t)rnd(), (int32_t)rnd()};
        Pt r = {(int32_t)rnd(), (int32_t)rnd()};
        one(p, q, r);
    }

    printf("orient_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

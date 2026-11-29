#include <stdint.h>
#include <stdio.h>

typedef struct { __int128 x, y, den; } HP;

extern int hpoint_orient(const HP *a, const HP *b, const HP *c);

static int failures;

#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, msg); failures++; } \
} while (0)

static void expect(const HP *a, const HP *b, const HP *c, int want, const char *msg)
{
    int got = hpoint_orient(a, b, c);
    if (got != want) {
        printf("FAIL %s: got %d want %d\n", msg, got, want);
        failures++;
    }
}

int main(void)
{
    const HP o = {0, 0, 1};
    const HP x = {1, 0, 1};
    const HP y = {0, 1, 1};
    const HP diag = {2, 2, 1};
    const HP half = {1, 1, 2};
    const HP bx = {3, 1, 2};
    const HP cy = {1, 3, 2};
    const HP h1 = {1, 2, 2};
    const HP neg = {1, 0, -1};

    expect(&o, &x, &y, 1, "unit ccw");
    expect(&o, &y, &x, -1, "unit cw");
    expect(&o, &diag, &half, 0, "collinear");
    expect(&o, &h1, &x, -1, "rational support point");
    expect(&half, &bx, &cy, 1, "rational unit triangle");
    CHECK(hpoint_orient(&o, &neg, &x) == 3, "negative denominator rejected");
    CHECK(hpoint_orient(&o, &x, &neg) == 3, "negative target denominator rejected");

    printf("hpoint_orient: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

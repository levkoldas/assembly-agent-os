/* Independent 192-bit oracle for exact i32 in-circle signs. */
#include <stdint.h>
#include <stdio.h>

typedef struct {
    int32_t x;
    int32_t y;
} Pt;

extern int64_t incircle_i32_wrap(const Pt *a, const Pt *b, const Pt *c,
                                 const Pt *d);

__asm__(
    ".globl incircle_i32_wrap\n"
    "incircle_i32_wrap:\n"
    "  call incircle_i32\n"
    "  testl %eax, %eax\n"
    "  jnz .Linc_bad\n"
    "  movslq %edx, %rax\n"
    "  ret\n"
    ".Linc_bad:\n"
    "  movq $0x7fffffff, %rax\n"
    "  ret\n");

typedef unsigned __int128 u128;

typedef struct {
    u128 lo;
    uint64_t hi;
} U192;

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static U192 add192(U192 a, U192 b)
{
    U192 r;
    u128 lo = a.lo + b.lo;
    uint64_t carry = lo < a.lo;
    r.lo = lo;
    r.hi = a.hi + b.hi + carry;
    return r;
}

static U192 neg192(U192 a)
{
    U192 r;
    r.lo = ~a.lo;
    r.hi = ~a.hi;
    r.lo += 1;
    r.hi += (r.lo == 0);
    return r;
}

static U192 sub192(U192 a, U192 b)
{
    return add192(a, neg192(b));
}

static U192 mul66(u128 a, u128 b)
{
    const u128 mask = (u128)UINT64_MAX;
    uint64_t a0 = (uint64_t)a, a1 = (uint64_t)(a >> 64);
    uint64_t b0 = (uint64_t)b, b1 = (uint64_t)(b >> 64);
    u128 p00 = (u128)a0 * b0;
    u128 p01 = (u128)a0 * b1;
    u128 p10 = (u128)a1 * b0;
    uint64_t p11 = a1 * b1;
    u128 s1 = (p00 >> 64) + (uint64_t)p01 + (uint64_t)p10;
    u128 s2 = (p01 >> 64) + (p10 >> 64) + p11 + (s1 >> 64);
    U192 r;
    r.lo = (p00 & mask) | ((u128)(uint64_t)s1 << 64);
    r.hi = (uint64_t)s2;
    return r;
}

static U192 term(__int128 cross, u128 lift)
{
    int neg = cross < 0;
    u128 mag = neg ? (u128)(-cross) : (u128)cross;
    U192 p = mul66(mag, lift);
    return neg ? neg192(p) : p;
}

static int sign192(U192 x)
{
    if (x.hi >> 63)
        return -1;
    if (x.hi || x.lo)
        return 1;
    return 0;
}

static int ref(const Pt *a, const Pt *b, const Pt *c, const Pt *d)
{
    int64_t adx, ady, bdx, bdy, cdx, cdy;
    adx = (int64_t)a->x - d->x;
    ady = (int64_t)a->y - d->y;
    bdx = (int64_t)b->x - d->x;
    bdy = (int64_t)b->y - d->y;
    cdx = (int64_t)c->x - d->x;
    cdy = (int64_t)c->y - d->y;
    u128 alift = (u128)adx * adx + (u128)ady * ady;
    u128 blift = (u128)bdx * bdx + (u128)bdy * bdy;
    u128 clift = (u128)cdx * cdx + (u128)cdy * cdy;
    __int128 cb = (__int128)bdx * cdy - (__int128)bdy * cdx;
    __int128 ac = (__int128)adx * cdy - (__int128)ady * cdx;
    __int128 ab = (__int128)adx * bdy - (__int128)ady * bdx;
    U192 t1 = term(cb, alift);
    U192 t2 = term(ac, blift);
    U192 t3 = term(ab, clift);
    return sign192(sub192(add192(t1, t3), t2));
}

static uint64_t rng_state = 0x452821e638d01377ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

static void one(Pt a, Pt b, Pt c, Pt d)
{
    int64_t got = incircle_i32_wrap(&a, &b, &c, &d);
    int want = ref(&a, &b, &c, &d);
    if (got != want) {
        fprintf(stderr,
                "FAIL incircle (%d,%d) (%d,%d) (%d,%d) (%d,%d): %lld != %d\n",
                a.x, a.y, b.x, b.y, c.x, c.y, d.x, d.y, (long long)got,
                want);
        failures++;
    }
}

int main(void)
{
    Pt a = {1, 0}, b = {0, 1}, c = {-1, 0}, d = {0, 0};
    check(incircle_i32_wrap(&a, &b, &c, &d) == 1, "inside");
    d.x = 2;
    check(incircle_i32_wrap(&a, &b, &c, &d) == -1, "outside");
    d.x = 1;
    d.y = 0;
    check(incircle_i32_wrap(&a, &b, &c, &d) == 0, "on circle");
    check(incircle_i32_wrap(NULL, &b, &c, &d) == 0x7fffffff, "null a");
    check(incircle_i32_wrap(&a, NULL, &c, &d) == 0x7fffffff, "null b");
    check(incircle_i32_wrap(&a, &b, NULL, &d) == 0x7fffffff, "null c");
    check(incircle_i32_wrap(&a, &b, &c, NULL) == 0x7fffffff, "null d");

    Pt ex[8] = {
        {INT32_MIN, INT32_MIN}, {INT32_MIN, INT32_MAX},
        {INT32_MAX, INT32_MIN}, {INT32_MAX, INT32_MAX},
        {INT32_MIN, 0}, {INT32_MAX, 0}, {0, INT32_MIN}, {0, INT32_MAX}
    };
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++)
            for (int k = 0; k < 8; k++)
                for (int l = 0; l < 8; l++)
                    one(ex[i], ex[j], ex[k], ex[l]);

    for (int i = 0; i < 20000; i++) {
        Pt p = {(int32_t)rnd(), (int32_t)rnd()};
        Pt q = {(int32_t)rnd(), (int32_t)rnd()};
        Pt r = {(int32_t)rnd(), (int32_t)rnd()};
        Pt s = {(int32_t)rnd(), (int32_t)rnd()};
        one(p, q, r, s);
    }

    printf("incircle_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

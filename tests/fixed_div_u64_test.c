/* Independent exact checks for invariant-divisor unsigned division. */
#include <stdint.h>
#include <stdio.h>

typedef struct {
    uint64_t quot;
    uint64_t rem;
} DivResult;

extern uint32_t fixed_div_u64_prepare(uint64_t divisor, uint64_t *params);
extern DivResult fixed_div_u64(uint64_t dividend, const uint64_t *params);

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

typedef struct {
    uint64_t pre;
    uint64_t params[3];
    uint64_t post;
} GuardedParams;

static const uint64_t guard_lo = 0x0123456789abcdefULL;
static const uint64_t guard_hi = 0xfedcba9876543210ULL;

static void one(const uint64_t *params, uint64_t d, uint64_t n)
{
    DivResult got = fixed_div_u64(n, params);
    check(got.quot == n / d, "quotient");
    check(got.rem == n % d, "remainder");
    check(got.rem < d, "remainder range");
}

static void test_divisor(uint64_t d)
{
    GuardedParams gp = {guard_lo, {0, 0, 0}, guard_hi};
    uint32_t st = fixed_div_u64_prepare(d, gp.params);
    check(st == 0, "prepare status");
    check(gp.pre == guard_lo && gp.post == guard_hi, "prepare stays in bounds");

    uint64_t dividends[8];
    unsigned count = 0;
    dividends[count++] = 0;
    dividends[count++] = 1;
    dividends[count++] = 2;
    dividends[count++] = d - 1;
    dividends[count++] = d;
    if (d != UINT64_MAX)
        dividends[count++] = d + 1;
    dividends[count++] = 0x8000000000000000ULL;
    dividends[count++] = UINT64_MAX;
    for (unsigned i = 0; i < count; i++)
        one(gp.params, d, dividends[i]);
}

/* Dividends at quotient and remainder boundaries, including the last
   multiple below 2^64 and the 65-bit-sum overflow region. */
static void test_boundaries(uint64_t d)
{
    GuardedParams gp = {guard_lo, {0, 0, 0}, guard_hi};
    check(fixed_div_u64_prepare(d, gp.params) == 0, "boundary prepare");
    check(gp.pre == guard_lo && gp.post == guard_hi, "boundary bounds");

    uint64_t qmax = UINT64_MAX / d;
    __uint128_t cand[9];
    unsigned count = 0;
    cand[count++] = (__uint128_t)qmax * d;
    cand[count++] = (__uint128_t)qmax * d - 1;
    cand[count++] = (__uint128_t)qmax * d + (d - 1);
    cand[count++] = (__uint128_t)qmax * d + d;
    cand[count++] = (__uint128_t)d + (d - 1);
    cand[count++] = (__uint128_t)2 * d;
    cand[count++] = (__uint128_t)2 * d - 1;
    cand[count++] = UINT64_MAX;
    cand[count++] = (__uint128_t)UINT64_MAX - 1;
    for (unsigned i = 0; i < count; i++) {
        if (cand[i] <= UINT64_MAX)
            one(gp.params, d, (uint64_t)cand[i]);
    }
}

int main(void)
{
    static const uint64_t divisors[] = {
        1, 2, 3, 5, 7, 10,
        0xffffffffULL, 0x100000000ULL, 0x100000001ULL,
        0x8000000000000000ULL, 0x8000000000000001ULL,
        UINT64_MAX
    };

    for (unsigned i = 0; i < sizeof(divisors) / sizeof(divisors[0]); i++)
        test_divisor(divisors[i]);

    /* Divisors adjacent to every power of two, with boundary dividends. */
    for (unsigned k = 1; k < 64; k++) {
        uint64_t p = 1ULL << k;
        test_boundaries(p - 1);
        test_boundaries(p);
        test_boundaries(p + 1);
    }
    test_boundaries(UINT64_MAX);
    test_boundaries(UINT64_MAX - 1);

    /* prepare rejects a zero divisor and writes nothing. */
    {
        uint64_t params[3] = {0x1111111111111111ULL, 0x2222222222222222ULL,
                              0x3333333333333333ULL};
        uint32_t st = fixed_div_u64_prepare(0, params);
        check(st == 1, "prepare(0) status");
        check(params[0] == 0x1111111111111111ULL &&
                  params[1] == 0x2222222222222222ULL &&
                  params[2] == 0x3333333333333333ULL,
              "prepare(0) writes nothing");
    }

    /* Re-preparing the same storage must fully replace the parameters. */
    {
        uint64_t params[3];
        check(fixed_div_u64_prepare(7, params) == 0, "reprepare 7");
        check(fixed_div_u64_prepare(3, params) == 0, "reprepare 3");
        for (unsigned i = 0; i < 64; i++) {
            uint64_t n = rnd();
            one(params, 3, n);
        }
    }

    /* Thousands of random 64-bit divisor/dividend pairs. */
    for (int i = 0; i < 20000; i++) {
        uint64_t d = rnd();
        if (d == 0)
            d = 1;
        GuardedParams gp = {guard_lo, {0, 0, 0}, guard_hi};
        check(fixed_div_u64_prepare(d, gp.params) == 0, "random prepare");
        check(gp.pre == guard_lo && gp.post == guard_hi, "random bounds");
        for (int j = 0; j < 3; j++)
            one(gp.params, d, rnd());
    }

    /* Two prepared divisors used interleaved. */
    {
        uint64_t pa[3], pb[3];
        const uint64_t da = UINT64_MAX;
        const uint64_t db = 0x100000001ULL;
        check(fixed_div_u64_prepare(da, pa) == 0, "interleave prepare a");
        check(fixed_div_u64_prepare(db, pb) == 0, "interleave prepare b");
        for (int i = 0; i < 20000; i++) {
            uint64_t n = rnd();
            if (i & 1) {
                one(pa, da, n);
                one(pb, db, n ^ 0x5555555555555555ULL);
            } else {
                one(pb, db, n);
                one(pa, da, n ^ 0xaaaaaaaaaaaaaaaaULL);
            }
        }
    }

    /* Two more interleaved contexts: d = 1 and d = 2^32. */
    {
        uint64_t pa[3], pb[3];
        check(fixed_div_u64_prepare(1, pa) == 0, "interleave one");
        check(fixed_div_u64_prepare(0x100000000ULL, pb) == 0, "interleave pow2");
        for (int i = 0; i < 4096; i++) {
            uint64_t n = rnd();
            one(pa, 1, n);
            one(pb, 0x100000000ULL, rnd());
        }
    }

    printf("fixed_div_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

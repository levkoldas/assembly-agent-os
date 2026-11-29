/* Independent host-__int128 oracle for ck_divmod_u128_u128. */
#include <stdint.h>
#include <stdio.h>

extern uint32_t ck_divmod_u128_u128(uint64_t num_lo, uint64_t num_hi,
                                    uint64_t den_lo, uint64_t den_hi,
                                    uint64_t *q_lo, uint64_t *q_hi,
                                    uint64_t *rem_lo, uint64_t *rem_hi);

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

static void one(uint64_t nl, uint64_t nh, uint64_t dl, uint64_t dh)
{
    __uint128_t n = ((__uint128_t)nh << 64) | nl;
    __uint128_t d = ((__uint128_t)dh << 64) | dl;
    uint64_t ql = 0xdeadbeefdeadbeefULL, qh = 0xfeedfacefeedfaceULL;
    uint64_t rl = 0x123456789abcdef0ULL, rh = 0x0f1e2d3c4b5a6978ULL;
    uint32_t st = ck_divmod_u128_u128(nl, nh, dl, dh, &ql, &qh, &rl, &rh);
    if (d == 0) {
        check(st == 1, "zero divisor status");
        check(ql == 0xdeadbeefdeadbeefULL && qh == 0xfeedfacefeedfaceULL &&
                  rl == 0x123456789abcdef0ULL && rh == 0x0f1e2d3c4b5a6978ULL,
              "zero divisor writes nothing");
        return;
    }
    check(st == 0, "status");
    __uint128_t want_q = n / d;
    __uint128_t want_r = n % d;
    __uint128_t got_q = ((__uint128_t)qh << 64) | ql;
    __uint128_t got_r = ((__uint128_t)rh << 64) | rl;
    check(got_q == want_q, "quotient");
    check(got_r == want_r, "remainder");
}

int main(void)
{
    const uint64_t max = UINT64_MAX;
    one(0, 0, 1, 0);
    one(max, max, 1, 0);
    one(max, max, max, max);
    one(max, max, 0, 1);
    one(0, 1, max, 0);
    one(max, 0, max, 0);
    one(1, 0, 2, 0);
    one(3, 0, 2, 0);
    one(0xffffffffffffffffULL, 0, 0x100000000ULL, 0);
    one(5, 0, 7, 0);
    one(0, 1, 2, 0);
    one(0, 0, 0, 0);
    one(1, 0, 0, 0);
    for (int i = 0; i < 5000; i++) {
        uint64_t nl = rnd();
        uint64_t nh = rnd();
        uint64_t dl = rnd();
        uint64_t dh = rnd();
        if ((dl | dh) == 0)
            dl = 1;
        one(nl, nh, dl, dh);
    }
    printf("checked_u128_div: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

/* Independent exact modular arithmetic tests. */
#include <stdint.h>
#include <stdio.h>

extern uint64_t mod_add_u64(uint64_t, uint64_t, uint64_t);
extern uint64_t mod_sub_u64(uint64_t, uint64_t, uint64_t);
extern uint64_t mod_mul_u64(uint64_t, uint64_t, uint64_t);
extern uint64_t mod_pow_u64(uint64_t, uint64_t, uint64_t);
extern uint64_t mod_inv_u64(uint64_t, uint64_t);
extern uint64_t mod_inv_prime_u64(uint64_t, uint64_t);

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint64_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static uint64_t ref_pow(uint64_t b, uint64_t e, uint64_t m)
{
    unsigned __int128 r = 1 % m;
    b %= m;
    while (e) {
        if (e & 1) r = (r * b) % m;
        unsigned __int128 sq = (unsigned __int128)b * b;
        b = (uint64_t)(sq % m);
        e >>= 1;
    }
    return (uint64_t)r;
}

int main(void)
{
    const uint64_t m = 18446744073709551557ULL;
    for (int i = 0; i < 2000; i++) {
        uint64_t a = rnd() % m, b = rnd() % m;
        unsigned __int128 s = (unsigned __int128)a + b;
        unsigned __int128 d = (unsigned __int128)a + m - b;
        unsigned __int128 p = (unsigned __int128)a * b;
        if (mod_add_u64(a, b, m) != (uint64_t)(s % m) ||
            mod_sub_u64(a, b, m) != (uint64_t)(d % m) ||
            mod_mul_u64(a, b, m) != (uint64_t)(p % m)) {
            fprintf(stderr, "random failure %d\n", i);
            return 1;
        }
    }
    for (uint64_t e = 0; e < 64; e++) {
        uint64_t b = rnd();
        uint64_t got = mod_pow_u64(b, e, m);
        uint64_t want = ref_pow(b, e, m);
        if (got != want) {
            fprintf(stderr, "pow failure e=%llu b=%llu got=%llu want=%llu\n",
                    (unsigned long long)e, (unsigned long long)b,
                    (unsigned long long)got, (unsigned long long)want);
            return 1;
        }
    }
    if (mod_add_u64(m - 1, m - 1, m) != m - 2 ||
        mod_sub_u64(0, m - 1, m) != 1 ||
        mod_mul_u64(m - 1, m - 1, m) != 1 ||
        mod_pow_u64(2, 10, m) != 1024 ||
        mod_pow_u64(m - 1, 2, m) != 1 ||
        mod_add_u64(0, 0, 1) != 0 ||
        mod_mul_u64(0, 0, 1) != 0 ||
        mod_pow_u64(0, 0, 1) != 0) {
        fprintf(stderr, "edge failure\n");
        return 1;
    }
    for (int i = 0; i < 128; i++) {
        uint64_t a = (rnd() % (m - 1)) + 1;
        uint64_t inv = mod_inv_prime_u64(a, m);
        if (inv == UINT64_MAX || mod_mul_u64(a, inv, m) != 1) {
            fprintf(stderr, "inverse failure\n");
            return 1;
        }
    }
    if (mod_inv_prime_u64(0, m) != UINT64_MAX ||
        mod_inv_prime_u64(1, 1) != UINT64_MAX) {
        fprintf(stderr, "inverse validation failure\n");
        return 1;
    }
    {
        const uint64_t cm = 3ULL * 5 * 7 * 11 * 13;
        for (uint64_t a = 1; a < cm; a += 2) {
            uint64_t inv = mod_inv_u64(a, cm);
            if (inv == UINT64_MAX) {
                /* Odd a is coprime to 3*5*7*11*13 unless divisible by a factor. */
                if (a % 3 && a % 5 && a % 7 && a % 11 && a % 13) {
                    fprintf(stderr, "composite inverse missing\n");
                    return 1;
                }
                continue;
            }
            if (mod_mul_u64(a, inv, cm) != 1) {
                fprintf(stderr, "composite inverse wrong\n");
                return 1;
            }
        }
        if (mod_inv_u64(15, cm) != UINT64_MAX ||
            mod_inv_u64(1, 1) != UINT64_MAX) {
            fprintf(stderr, "composite inverse validation\n");
            return 1;
        }
    }
    puts("modular_u64: all tests passed");
    return 0;
}

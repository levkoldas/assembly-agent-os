#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { uint64_t l[4]; } I256;
typedef struct { uint64_t lo, hi; } I128;

extern void i256_from_i128(uint64_t, uint64_t, I256 *);
extern uint32_t i256_mul_i128(const uint64_t *, const uint64_t *, I256 *);
extern int32_t i256_cmp(const I256 *, const I256 *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static void neg128(uint64_t in[2])
{
    in[0] = ~in[0];
    in[1] = ~in[1];
    in[0]++;
    if (!in[0]) in[1]++;
}

static void ref_mul_u128(const uint64_t a[2], const uint64_t b[2], I256 *o)
{
    memset(o, 0, sizeof *o);
    for (int i = 0; i < 2; i++) {
        unsigned __int128 carry = 0;
        for (int j = 0; j < 2; j++) {
            unsigned __int128 cur = (unsigned __int128)a[i] * b[j] +
                                    o->l[i + j] + carry;
            o->l[i + j] = (uint64_t)cur;
            carry = cur >> 64;
        }
        o->l[i + 2] = (uint64_t)carry;
    }
}

static void ref_mul(const uint64_t a[2], const uint64_t b[2], I256 *o)
{
    uint64_t am[2] = {a[0], a[1]}, bm[2] = {b[0], b[1]};
    int sign = (int)((a[1] >> 63) ^ (b[1] >> 63));
    if (a[1] >> 63) neg128(am);
    if (b[1] >> 63) neg128(bm);
    ref_mul_u128(am, bm, o);
    if (sign) {
        for (int i = 0; i < 4; i++) o->l[i] = ~o->l[i];
        o->l[0]++;
        if (!o->l[0]) o->l[1]++;
        if (!o->l[1]) o->l[2]++;
        if (!o->l[2]) o->l[3]++;
    }
}

static int ref_cmp(const I256 *a, const I256 *b)
{
    int sa = (int)(a->l[3] >> 63), sb = (int)(b->l[3] >> 63);
    if (sa != sb) return sa ? -1 : 1;
    for (int i = 3; i >= 0; i--)
        if (a->l[i] != b->l[i]) return a->l[i] > b->l[i] ? 1 : -1;
    return 0;
}

int main(void)
{
    I256 x, z, r;
    i256_from_i128(0x0123456789abcdefULL, 0x0fedcba987654321ULL, &x);
    check(x.l[0] == 0x0123456789abcdefULL, "positive lo");
    check(x.l[1] == 0x0fedcba987654321ULL, "positive hi");
    check(x.l[2] == 0 && x.l[3] == 0, "positive extension");
    i256_from_i128(1, 0xffffffffffffffffULL, &x);
    check(x.l[2] == UINT64_MAX && x.l[3] == UINT64_MAX, "negative extension");

    uint64_t seed = 0x9e3779b97f4a7c15ULL;
    for (int t = 0; t < 50000; t++) {
        uint64_t a[2], b[2];
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        a[0] = seed;
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        a[1] = seed;
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        b[0] = seed;
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        b[1] = seed;
        if (t % 97 == 0) {
            a[0] = 0; a[1] = 0x8000000000000000ULL;
        }
        if (t % 193 == 0) {
            b[0] = 0; b[1] = 0x8000000000000000ULL;
        }
        ref_mul(a, b, &r);
        check(i256_mul_i128(a, b, &z) == 0, "mul status");
        check(memcmp(&z, &r, sizeof z) == 0, "signed product");

        I256 az, bz;
        i256_from_i128(a[0], a[1], &az);
        i256_from_i128(b[0], b[1], &bz);
        check(i256_cmp(&az, &bz) == ref_cmp(&az, &bz), "cmp reference");

        if (t % 31 == 0) {
            memcpy(&z, a, 16);
            check(i256_mul_i128((uint64_t *)&z, b, &z) == 0,
                  "alias status");
            check(memcmp(&z, &r, sizeof z) == 0, "alias product");
        }
    }

    I256 neg, pos;
    i256_from_i128(5, 0xffffffffffffffffULL, &neg);
    i256_from_i128(5, 0, &pos);
    check(i256_cmp(&neg, &pos) < 0, "negative less");
    check(i256_cmp(&pos, &neg) > 0, "positive greater");
    check(i256_cmp(&pos, &pos) == 0, "equal");

    printf("i256: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

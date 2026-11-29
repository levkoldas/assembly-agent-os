#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { uint64_t l[4]; } U256;

extern void u256_from_u128(uint64_t, uint64_t, U256 *);
extern uint32_t u256_add(const U256 *, const U256 *, U256 *);
extern uint32_t u256_sub(const U256 *, const U256 *, U256 *);
extern int32_t u256_cmp(const U256 *, const U256 *);
extern uint32_t u256_mul_u128(const uint64_t *, const uint64_t *, U256 *);

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static void ref_mul(const uint64_t a[2], const uint64_t b[2], U256 *out)
{
    memset(out, 0, sizeof *out);
    for (int i = 0; i < 2; i++) {
        unsigned __int128 carry = 0;
        for (int j = 0; j < 2; j++) {
            unsigned __int128 cur = (unsigned __int128)a[i] * b[j] +
                                    out->l[i + j] + carry;
            out->l[i + j] = (uint64_t)cur;
            carry = cur >> 64;
        }
        out->l[i + 2] = (uint64_t)carry;
    }
}

int main(void)
{
    U256 x, y, z, r;
    u256_from_u128(0x0123456789abcdefULL, 0xfedcba9876543210ULL, &x);
    check(x.l[0] == 0x0123456789abcdefULL, "from lo");
    check(x.l[1] == 0xfedcba9876543210ULL, "from hi");
    check(x.l[2] == 0 && x.l[3] == 0, "from upper zero");

    memset(&y, 0, sizeof y);
    memset(&z, 0, sizeof z);
    y.l[0] = UINT64_MAX;
    check(u256_add(&x, &y, &z) == 0, "add carry");
    check(z.l[0] == 0x0123456789abcdeeULL, "add limb0");
    check(z.l[1] == 0xfedcba9876543211ULL, "add limb1");
    check(u256_add(&x, &x, &z) == 0, "add x+x carry");
    check(z.l[0] == 0x02468acf13579bdeULL, "double lo");
    check(z.l[1] == 0xfdb97530eca86420ULL, "double hi");

    y = x;
    check(u256_sub(&x, &y, &z) == 0, "sub equal");
    check((z.l[0] | z.l[1] | z.l[2] | z.l[3]) == 0, "sub zero");
    y.l[0] = 1;
    check(u256_sub(&x, &y, &z) == 0, "sub one");
    check(u256_sub(&y, &x, &z) == 1, "borrow");

    check(u256_cmp(&x, &y) > 0, "cmp greater");
    check(u256_cmp(&y, &x) < 0, "cmp less");
    check(u256_cmp(&x, &x) == 0, "cmp equal");
    r = x;
    r.l[3] = 1;
    check(u256_cmp(&r, &x) > 0, "cmp top limb");

    uint64_t a[2], b[2];
    uint64_t rng = 0x243f6a8885a308d3ULL;
    for (int t = 0; t < 20000; t++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        a[0] = rng;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        a[1] = rng;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        b[0] = rng;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        b[1] = rng;
        ref_mul(a, b, &r);
        check(u256_mul_u128(a, b, &z) == 0, "mul status");
        check(memcmp(&z, &r, sizeof z) == 0, "mul reference");
        if (t % 17 == 0) {
            memcpy(&z, a, 16);
            check(u256_mul_u128((uint64_t *)&z, b, &z) == 0,
                  "mul alias a");
            check(memcmp(&z, &r, sizeof z) == 0, "mul alias result");
        }
    }

    uint64_t maxa[2] = {UINT64_MAX, UINT64_MAX};
    uint64_t maxb[2] = {UINT64_MAX, UINT64_MAX};
    ref_mul(maxa, maxb, &r);
    u256_mul_u128(maxa, maxb, &z);
    check(memcmp(&z, &r, sizeof z) == 0, "mul max");
    check(z.l[0] == 1 && z.l[1] == 0 &&
              z.l[2] == 0xfffffffffffffffeULL &&
              z.l[3] == 0xffffffffffffffffULL,
          "mul max limbs");

    printf("u256: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

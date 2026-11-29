#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { uint64_t v[8]; } U512;
typedef struct { int64_t v[8]; } I512;
typedef struct { uint64_t v[4]; } U256;
typedef struct { int64_t v[4]; } I256;

extern void u512_from_u256(const U256 *, U512 *);
extern uint32_t u512_add(const U512 *, const U512 *, U512 *);
extern uint32_t u512_sub(const U512 *, const U512 *, U512 *);
extern int u512_cmp(const U512 *, const U512 *);
extern void u512_mul_u256(const U256 *, const U256 *, U512 *);
extern void i512_from_i256(const I256 *, I512 *);
extern int i512_cmp(const I512 *, const I512 *);
extern void i512_mul_i256(const I256 *, const I256 *, I512 *);

static unsigned failures;

#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}

static void random_u512(U512 *x) {
    for (int i = 0; i < 8; i++) x->v[i] = rnd();
}
static void random_u256(U256 *x) {
    for (int i = 0; i < 4; i++) x->v[i] = rnd();
}

static uint32_t ref_add(const U512 *a, const U512 *b, U512 *o) {
    unsigned __int128 c = 0;
    for (int i = 0; i < 8; i++) {
        c += (unsigned __int128)a->v[i] + b->v[i];
        o->v[i] = (uint64_t)c;
        c >>= 64;
    }
    return (uint32_t)c;
}
static uint32_t ref_sub(const U512 *a, const U512 *b, U512 *o) {
    unsigned __int128 borrow = 0;
    for (int i = 0; i < 8; i++) {
        unsigned __int128 x = (unsigned __int128)a->v[i] - b->v[i] - borrow;
        o->v[i] = (uint64_t)x;
        borrow = (x >> 64) & 1;
    }
    return (uint32_t)borrow;
}
static int ref_cmp(const U512 *a, const U512 *b) {
    for (int i = 7; i >= 0; i--) {
        if (a->v[i] > b->v[i]) return 1;
        if (a->v[i] < b->v[i]) return -1;
    }
    return 0;
}
static void ref_mul(const U256 *a, const U256 *b, U512 *o) {
    memset(o, 0, sizeof(*o));
    for (int i = 0; i < 4; i++) {
        unsigned __int128 carry = 0;
        for (int j = 0; j < 4; j++) {
            unsigned __int128 t = (unsigned __int128)a->v[i] * b->v[j]
                                + o->v[i + j] + carry;
            o->v[i + j] = (uint64_t)t;
            carry = t >> 64;
        }
        o->v[i + 4] = (uint64_t)carry;
    }
}
static void ref_neg512(U512 *x) {
    unsigned __int128 carry = 1;
    for (int i = 0; i < 8; i++) {
        unsigned __int128 t = (unsigned __int128)(~x->v[i]) + carry;
        x->v[i] = (uint64_t)t;
        carry = t >> 64;
    }
}
static void ref_neg256(U256 *x) {
    unsigned __int128 carry = 1;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 t = (unsigned __int128)(~x->v[i]) + carry;
        x->v[i] = (uint64_t)t;
        carry = t >> 64;
    }
}
static void ref_mul_i(const I256 *a, const I256 *b, I512 *o) {
    U256 ma = {{(uint64_t)a->v[0], (uint64_t)a->v[1], (uint64_t)a->v[2], (uint64_t)a->v[3]}};
    U256 mb = {{(uint64_t)b->v[0], (uint64_t)b->v[1], (uint64_t)b->v[2], (uint64_t)b->v[3]}};
    int sa = a->v[3] < 0, sb = b->v[3] < 0;
    if (sa) ref_neg256(&ma);
    if (sb) ref_neg256(&mb);
    U512 m;
    ref_mul(&ma, &mb, &m);
    if (sa ^ sb) ref_neg512(&m);
    memcpy(o, &m, sizeof(m));
}

int main(void) {
    CHECK(sizeof(U512) == 64 && sizeof(I512) == 64, "layout");

    for (int t = 0; t < 20000; t++) {
        U512 a, b, out, ref;
        random_u512(&a); random_u512(&b);
        uint32_t c = u512_add(&a, &b, &out);
        uint32_t cr = ref_add(&a, &b, &ref);
        CHECK(c == cr && !memcmp(&out, &ref, sizeof(out)), "add");
        c = u512_sub(&a, &b, &out);
        cr = ref_sub(&a, &b, &ref);
        CHECK(c == cr && !memcmp(&out, &ref, sizeof(out)), "sub");
        CHECK(u512_cmp(&a, &b) == ref_cmp(&a, &b), "cmp");
    }

    /* carry, borrow and comparisons at the limb boundaries */
    {
        U512 a = {{0}}, b = {{0}}, out;
        a.v[0] = UINT64_MAX; b.v[0] = 1;
        CHECK(u512_add(&a, &b, &out) == 0 && out.v[1] == 1 && out.v[0] == 0, "add carry");
        a.v[0] = 0; b.v[0] = 1;
        CHECK(u512_sub(&a, &b, &out) == 1 && out.v[0] == UINT64_MAX, "sub borrow");
        a.v[7] = 1; b.v[7] = 0;
        CHECK(u512_cmp(&a, &b) == 1, "high limb cmp");
        CHECK(u512_cmp(&b, &a) == -1, "high limb cmp reverse");
    }

    for (int t = 0; t < 20000; t++) {
        U256 a, b;
        random_u256(&a); random_u256(&b);
        U512 out, ref;
        u512_mul_u256(&a, &b, &out);
        ref_mul(&a, &b, &ref);
        CHECK(!memcmp(&out, &ref, sizeof(out)), "mul");

        U512 z;
        u512_from_u256(&a, &z);
        CHECK(z.v[0] == a.v[0] && z.v[3] == a.v[3] && z.v[4] == 0 && z.v[7] == 0,
              "from_u256");
    }

    {
        U256 a = {{UINT64_MAX, UINT64_MAX, UINT64_MAX, UINT64_MAX}};
        U512 out;
        u512_mul_u256(&a, &a, &out);
        /* (2^256-1)^2 = 2^512 - 2^257 + 1 */
        CHECK(out.v[0] == 1, "max square low");
        CHECK(out.v[1] == 0, "max square limb1");
        CHECK(out.v[2] == 0 && out.v[3] == 0, "max square middle");
        CHECK(out.v[4] == 0xfffffffffffffffeull, "max square limb4");
        CHECK(out.v[5] == 0xffffffffffffffffull && out.v[6] == 0xffffffffffffffffull,
              "max square upper");
        CHECK(out.v[7] == 0xffffffffffffffffull, "max square high");
    }

    for (int t = 0; t < 20000; t++) {
        I256 a, b;
        for (int i = 0; i < 4; i++) { a.v[i] = (int64_t)rnd(); b.v[i] = (int64_t)rnd(); }
        I512 z;
        i512_from_i256(&a, &z);
        CHECK(z.v[0] == a.v[0] && z.v[3] == a.v[3], "i512 low");
        int64_t ext = a.v[3] < 0 ? -1 : 0;
        CHECK(z.v[4] == ext && z.v[7] == ext, "i512 sign extend");

        I512 out, ref;
        i512_mul_i256(&a, &b, &out);
        ref_mul_i(&a, &b, &ref);
        CHECK(!memcmp(&out, &ref, sizeof(out)), "i512 mul");
        CHECK(i512_cmp(&out, &ref) == 0, "i512 mul cmp");
    }

    {
        I256 a = {{0, 0, 0, INT64_MIN}}, b = {{1, 0, 0, 0}};
        I512 out;
        i512_mul_i256(&a, &b, &out);
        CHECK(out.v[3] == INT64_MIN && out.v[4] == -1 && out.v[7] == -1, "min * 1");
    }

    for (int t = 0; t < 5000; t++) {
        I512 a, b;
        for (int i = 0; i < 8; i++) { a.v[i] = (int64_t)rnd(); b.v[i] = (int64_t)rnd(); }
        int got = i512_cmp(&a, &b);
        int want = 0;
        if (a.v[7] != b.v[7]) want = a.v[7] > b.v[7] ? 1 : -1;
        else {
            for (int i = 6; i >= 0; i--) {
                if (a.v[i] != b.v[i]) { want = a.v[i] > b.v[i] ? 1 : -1; break; }
            }
        }
        CHECK(got == want, "i512 cmp");
    }

    printf("u512/i512: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

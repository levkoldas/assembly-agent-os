/* opus_range_test.c - host tests for lib/media/opus_range.asm.
 *
 * 1. Known answers: pseudo-random symbol scripts (every encoder entry point)
 *    are encoded and the byte stream, final range and ec_tell are compared
 *    with values produced by the RFC 6716 reference coder (libopus 1.5.2
 *    celt/entenc.c + entdec.c compiled from the same script generator).
 * 2. Round trip: the assembly decoder recovers every symbol, and ec_tell /
 *    ec_tell_frac agree between encoder and decoder after every symbol (the
 *    property CELT bit allocation relies on), and the decoder's final range
 *    equals the encoder's.
 * 3. ec_enc_patch_initial_bits, ec_enc_shrink, overflow, and ec_dec_uint's
 *    corrupt-value error.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint8_t *buf;
    uint32_t storage, end_offs, end_window;
    int32_t nend_bits, nbits_total;
    uint32_t offs, rng, val, ext;
    int32_t rem, error;
} ec_t;

_Static_assert(sizeof(ec_t) == 56, "EC_SIZE");
_Static_assert(offsetof(ec_t, rng) == 32, "EC_RNG");
_Static_assert(offsetof(ec_t, error) == 48, "EC_ERROR");

extern void ec_dec_init(ec_t *, uint8_t *, uint32_t);
extern uint32_t ec_decode(ec_t *, uint32_t);
extern uint32_t ec_decode_bin(ec_t *, uint32_t);
extern void ec_dec_update(ec_t *, uint32_t, uint32_t, uint32_t);
extern int ec_dec_bit_logp(ec_t *, uint32_t);
extern int ec_dec_icdf(ec_t *, const uint8_t *, uint32_t);
extern uint32_t ec_dec_uint(ec_t *, uint32_t);
extern uint32_t ec_dec_bits(ec_t *, uint32_t);
extern int ec_tell(ec_t *);
extern uint32_t ec_tell_frac(ec_t *);
extern void ec_enc_init(ec_t *, uint8_t *, uint32_t);
extern void ec_encode(ec_t *, uint32_t, uint32_t, uint32_t);
extern void ec_encode_bin(ec_t *, uint32_t, uint32_t, uint32_t);
extern void ec_enc_bit_logp(ec_t *, int, uint32_t);
extern void ec_enc_icdf(ec_t *, int, const uint8_t *, uint32_t);
extern void ec_enc_uint(ec_t *, uint32_t, uint32_t);
extern void ec_enc_bits(ec_t *, uint32_t, uint32_t);
extern void ec_enc_patch_initial_bits(ec_t *, uint32_t, uint32_t);
extern void ec_enc_shrink(ec_t *, uint32_t);
extern void ec_enc_done(ec_t *);

#define MAX_OPS 4000
#define BUF_BYTES 16384

typedef struct {
    int kind;
    uint32_t a, b, c, d;
} op_t;

/* Inverse CDFs (8-bit scale) of the shapes Opus uses: a skewed one taken
 * from the CELT spread icdf and a 16-symbol flat-ish table. */
static const uint8_t ICDF_A[4] = {25, 23, 2, 0};
static const uint8_t ICDF_B[16] = {240, 224, 208, 192, 176, 160, 144, 128,
                                   112, 96, 80, 64, 48, 32, 16, 0};

static uint64_t rng_state;
static uint32_t rnd(void)
{
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(rng_state >> 32);
}
static uint32_t rnd_range(uint32_t lo, uint32_t hi) /* inclusive */
{
    return lo + (uint32_t)(((uint64_t)rnd() * (uint64_t)(hi - lo + 1)) >> 32);
}

static int make_script(op_t *ops, uint64_t seed, int count)
{
    rng_state = seed;
    for (int i = 0; i < count; i++) {
        op_t *o = &ops[i];
        o->kind = (int)rnd_range(0, 5);
        switch (o->kind) {
        case 0: /* ec_encode: [fl, fh) of ft */
            o->c = rnd_range(2, 32768);
            o->a = rnd_range(0, o->c - 1);
            o->b = rnd_range(o->a + 1, o->c);
            break;
        case 1: /* ec_encode_bin */
            o->c = rnd_range(1, 15);
            o->a = rnd_range(0, (1u << o->c) - 1);
            o->b = rnd_range(o->a + 1, 1u << o->c);
            break;
        case 2: /* bit_logp */
            o->b = rnd_range(1, 15);
            o->a = (rnd() >> 7) < (0x2000000u >> o->b);
            break;
        case 3: /* icdf */
            o->c = rnd_range(0, 1);
            o->a = o->c ? rnd_range(0, 15) : rnd_range(0, 3);
            if (!o->c && o->a == 1 && (rnd() & 1))
                o->a = 0;
            break;
        case 4: /* uint */
            o->b = (rnd() & 1) ? rnd_range(2, 300) : rnd_range(2, 0xFFFFFFFFu);
            o->a = rnd_range(0, o->b - 1);
            break;
        default: /* raw bits */
            o->b = rnd_range(1, 25);
            o->a = rnd() & ((1u << o->b) - 1);
            break;
        }
    }
    return count;
}

static void encode_op(ec_t *e, const op_t *o)
{
    switch (o->kind) {
    case 0: ec_encode(e, o->a, o->b, o->c); break;
    case 1: ec_encode_bin(e, o->a, o->b, o->c); break;
    case 2: ec_enc_bit_logp(e, (int)o->a, o->b); break;
    case 3: ec_enc_icdf(e, (int)o->a, o->c ? ICDF_B : ICDF_A, 8); break;
    case 4: ec_enc_uint(e, o->a, o->b); break;
    default: ec_enc_bits(e, o->a, o->b); break;
    }
}

/* Returns 0 if the decoded symbol matches. */
static int decode_op(ec_t *d, const op_t *o)
{
    uint32_t v;
    switch (o->kind) {
    case 0:
        v = ec_decode(d, o->c);
        if (v < o->a || v >= o->b)
            return 1;
        ec_dec_update(d, o->a, o->b, o->c);
        return 0;
    case 1:
        v = ec_decode_bin(d, o->c);
        if (v < o->a || v >= o->b)
            return 1;
        ec_dec_update(d, o->a, o->b, 1u << o->c);
        return 0;
    case 2: return ec_dec_bit_logp(d, o->b) != (int)o->a;
    case 3: return ec_dec_icdf(d, o->c ? ICDF_B : ICDF_A, 8) != (int)o->a;
    case 4: return ec_dec_uint(d, o->b) != o->a;
    default: return ec_dec_bits(d, o->b) != o->a;
    }
}

static uint32_t fnv1a(const uint8_t *p, uint32_t n)
{
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < n; i++) {
        h ^= p[i];
        h *= 16777619u;
    }
    return h;
}

static op_t ops[MAX_OPS];
static int tell_enc[MAX_OPS];
static uint32_t frac_enc[MAX_OPS];
static uint8_t buf[BUF_BYTES];

static int fails;
#define CHECK(cond, ...)                                                     \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);            \
            fprintf(stderr, __VA_ARGS__);                                    \
            fputc('\n', stderr);                                             \
            fails++;                                                         \
        }                                                                    \
    } while (0)

/* Reference values: libopus 1.5.2 entenc.c/entdec.c on the same scripts
 * (seed, op count, frame size) -> (fnv1a of the frame, final rng, tell). */
static const struct {
    uint64_t seed;
    int count;
    uint32_t size, hash, rng;
    int tell;
} KAT[] = {
    {1u, 10, 64, 0x0ddbf6c0u, 0x04599800u, 63},
    {2u, 200, 1024, 0xbe6d5dc2u, 0x6aa9a6a8u, 1347},
    {3u, 1000, 8000, 0xcafd44deu, 0x035fccafu, 6877},
    {4u, 3000, 16384, 0x322005c0u, 0x00b798a0u, 20478},
    {5u, 50, 40, 0x6d299d4fu, 0x171da000u, 299},
    {6u, 4000, 16384, 0x4623755au, 0x0971d000u, 26975},
    {7u, 1, 2, 0x117697cdu, 0x7fff0000u, 2},
    {8u, 333, 2000, 0x104034f3u, 0x3e910000u, 2109},
};

static void run_script(uint64_t seed, int count, uint32_t size, int kat)
{
    ec_t e, d;
    make_script(ops, seed, count);
    memset(buf, 0xA5, sizeof buf);
    ec_enc_init(&e, buf, size);
    for (int i = 0; i < count; i++) {
        encode_op(&e, &ops[i]);
        tell_enc[i] = ec_tell(&e);
        frac_enc[i] = ec_tell_frac(&e);
    }
    int tell_end = ec_tell(&e);
    uint32_t rng_end = e.rng;
    ec_enc_done(&e);
    CHECK(e.error == 0, "seed %llu: encoder overflow", (unsigned long long)seed);
    CHECK(tell_end <= (int)size * 8, "seed %llu: tell beyond frame", (unsigned long long)seed);
    if (kat >= 0) {
        CHECK(KAT[kat].hash == fnv1a(buf, size), "seed %llu: frame bytes differ from reference",
              (unsigned long long)seed);
        CHECK(KAT[kat].rng == rng_end, "seed %llu: final range %08x != %08x",
              (unsigned long long)seed, rng_end, KAT[kat].rng);
        CHECK(KAT[kat].tell == tell_end, "seed %llu: tell %d != %d",
              (unsigned long long)seed, tell_end, KAT[kat].tell);
    }
    ec_dec_init(&d, buf, size);
    for (int i = 0; i < count; i++) {
        if (decode_op(&d, &ops[i])) {
            CHECK(0, "seed %llu: op %d (kind %d) decoded wrong", (unsigned long long)seed, i,
                  ops[i].kind);
            return;
        }
        if (ec_tell(&d) != tell_enc[i] || ec_tell_frac(&d) != frac_enc[i]) {
            CHECK(0, "seed %llu: op %d tell %d/%u vs encoder %d/%u", (unsigned long long)seed,
                  i, ec_tell(&d), ec_tell_frac(&d), tell_enc[i], frac_enc[i]);
            return;
        }
    }
    CHECK(d.rng == rng_end, "seed %llu: decoder final range %08x != %08x",
          (unsigned long long)seed, d.rng, rng_end);
    CHECK(d.error == 0, "seed %llu: decoder error", (unsigned long long)seed);
}

static void test_patch_and_shrink(void)
{
    ec_t e, d;
    uint8_t frame[64];
    /* Two equiprobable bits first, then data; patch the bits afterwards. */
    ec_enc_init(&e, frame, sizeof frame);
    ec_enc_bit_logp(&e, 0, 1);
    ec_enc_bit_logp(&e, 0, 1);
    for (uint32_t i = 0; i < 40; i++)
        ec_encode(&e, i % 7, i % 7 + 1, 7);
    ec_enc_bits(&e, 0x15A, 9);
    ec_enc_patch_initial_bits(&e, 3, 2);
    ec_enc_shrink(&e, 40);
    ec_enc_done(&e);
    CHECK(e.error == 0, "patch/shrink: encoder error");
    ec_dec_init(&d, frame, 40);
    CHECK(ec_dec_bit_logp(&d, 1) == 1 && ec_dec_bit_logp(&d, 1) == 1, "patched bits");
    for (uint32_t i = 0; i < 40; i++) {
        uint32_t v = ec_decode(&d, 7);
        CHECK(v == i % 7, "shrunk symbol %u", i);
        ec_dec_update(&d, i % 7, i % 7 + 1, 7);
    }
    CHECK(ec_dec_bits(&d, 9) == 0x15A, "raw bits after shrink");

    /* Patch before any byte left the coder (value still in val). */
    ec_enc_init(&e, frame, 8);
    ec_enc_bit_logp(&e, 1, 1);
    ec_enc_patch_initial_bits(&e, 0, 1);
    ec_enc_done(&e);
    ec_dec_init(&d, frame, 8);
    CHECK(ec_dec_bit_logp(&d, 1) == 0, "patch in val");
}

static void test_overflow(void)
{
    ec_t e;
    uint8_t frame[4];
    ec_enc_init(&e, frame, sizeof frame);
    for (int i = 0; i < 64; i++)
        ec_encode(&e, 3, 4, 100);
    ec_enc_done(&e);
    CHECK(e.error != 0, "overflow must set the sticky error");
}

static void test_uint_error(void)
{
    /* ft = 257: ec_dec_uint codes t>>1 in an alphabet of 129 and the low bit
     * raw.  A stream carrying top part 128 and raw bit 1 is t = 257 > 256,
     * which only a corrupt encoder can produce; the decoder must clamp to
     * ft-1 and set the error flag.  The valid neighbour 256 must not. */
    uint8_t frame[8];
    ec_t e, d;
    for (uint32_t low = 0; low < 2; low++) {
        ec_enc_init(&e, frame, sizeof frame);
        ec_encode(&e, 128, 129, 129);
        ec_enc_bits(&e, low, 1);
        ec_enc_done(&e);
        ec_dec_init(&d, frame, sizeof frame);
        uint32_t v = ec_dec_uint(&d, 257);
        CHECK(v == 256, "uint clamp/limit value %u (low bit %u)", v, low);
        CHECK((d.error != 0) == (low == 1), "uint error flag (low bit %u)", low);
    }
}

int main(void)
{
    int nkat = (int)(sizeof KAT / sizeof KAT[0]);
    for (int k = 0; k < nkat; k++)
        run_script(KAT[k].seed, KAT[k].count, KAT[k].size, k);
    for (uint64_t s = 1000; s < 1400; s++)
        run_script(s, 1 + (int)(s % 997) * 4 % MAX_OPS, BUF_BYTES, -1);
    test_patch_and_shrink();
    test_overflow();
    test_uint_error();
    if (fails) {
        fprintf(stderr, "opus_range_test: %d failure(s)\n", fails);
        return 1;
    }
    printf("opus_range_test: ok (%d reference scripts, 400 round trips)\n", nkat);
    return 0;
}

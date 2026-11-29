/*
 * Reprobin f64 summation test harness.
 *
 * Checks order/chunking independence bit-for-bit, partial-sum merging,
 * interleaved accumulators, special values, empty inputs, exact integer sums,
 * and a measured error bound against a long double reference.
 */

#include <float.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define REPRO_F64_BYTES 8224
#define REPRO_F64_HEADER_BYTES 32
#define REPRO_F64_BINS 512

#define FLAG_NAN 1
#define FLAG_POS_INF 2
#define FLAG_NEG_INF 4
#define FLAG_OVERFLOW 8

typedef struct {
    _Alignas(16) unsigned char raw[REPRO_F64_BYTES];
} Acc;

extern int repro_reduce_f64_init(void *acc);
extern int repro_reduce_f64_reset(void *acc);
extern int repro_reduce_f64_accumulate(void *acc, const double *values,
                                       size_t count);
extern int repro_reduce_f64_merge(void *dst, const void *src);
extern double repro_reduce_f64_value(const void *acc);

static uint64_t failures;

static uint64_t bits_of(double x)
{
    uint64_t u;
    memcpy(&u, &x, sizeof u);
    return u;
}

static void fail(const char *name, const char *detail)
{
    fprintf(stderr, "FAIL %s: %s\n", name, detail);
    failures++;
}

static void expect_ok(const char *name, int rc)
{
    if (rc != 0) {
        fprintf(stderr, "FAIL %s: return %d, expected 0\n", name, rc);
        failures++;
    }
}

static void expect_err(const char *name, int rc, int expected)
{
    if (rc != expected) {
        fprintf(stderr, "FAIL %s: return %d, expected %d\n", name, rc,
                expected);
        failures++;
    }
}

static void expect_bits(const char *name, double got, uint64_t want)
{
    uint64_t g = bits_of(got);
    if (g != want) {
        fprintf(stderr, "FAIL %s: got 0x%016llx want 0x%016llx\n",
                name, (unsigned long long)g, (unsigned long long)want);
        failures++;
    }
}

static void expect_acc_equal(const char *name, const Acc *a, const Acc *b)
{
    if (memcmp(a->raw, b->raw, REPRO_F64_BYTES) != 0) {
        fprintf(stderr, "FAIL %s: accumulators differ\n", name);
        failures++;
    }
}

/* Deterministic xorshift64* generator. */
static uint64_t rng_state = 0x9E3779B97F4A7C15ull;

static uint64_t rng_next(void)
{
    uint64_t x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return x * 0x2545F4914F6CDD1Dull;
}

static double random_double(void)
{
    for (;;) {
        uint64_t u = rng_next();
        unsigned exp = (unsigned)((u >> 52) & 0x7FF);
        if (exp == 0x7FF)
            continue;
        double d;
        memcpy(&d, &u, sizeof d);
        /* Keep a mix of subnormals, zeros and ordinary values. */
        return d;
    }
}

static void shuffle(double *a, size_t n)
{
    for (size_t i = n; i > 1; i--) {
        size_t j = (size_t)(rng_next() % i);
        double t = a[i - 1];
        a[i - 1] = a[j];
        a[j] = t;
    }
}

static long double reference_sum(const double *a, size_t n)
{
    long double s = 0.0L;
    for (size_t i = 0; i < n; i++)
        s += (long double)a[i];
    return s;
}

static const char *max_err_name;
static long double max_err_ratio;

/*
 * Reference is a sequential 80-bit long double sum (64-bit mantissa on this
 * target) over the original array order.  The implementation is exact until
 * the final bin-to-double conversion and compensated reduction, so the
 * asserted bound is |value - ref| <= 1e-14 * sum|x| + 1e-30.  The measured
 * maximum on this suite is printed at the end (observed: 5.551e-17).
 */

static void check_reference(const char *name, const double *a, size_t n,
                            double got)
{
    long double ref = reference_sum(a, n);
    long double sum_abs = 0.0L;
    for (size_t i = 0; i < n; i++)
        sum_abs += fabsl((long double)a[i]);
    long double err = fabsl((long double)got - ref);
    if (got != got) {
        fprintf(stderr, "FAIL %s: value is NaN\n", name);
        failures++;
        return;
    }
    if (fabsl(ref) > (long double)DBL_MAX) {
        if (!isinf(got)) {
            fprintf(stderr, "FAIL %s: reference exceeds binary64, got %g\n",
                    name, got);
            failures++;
        }
        return;
    }
    if (isinf(got)) {
        fprintf(stderr, "FAIL %s: unexpected infinity\n", name);
        failures++;
        return;
    }
    long double ratio = sum_abs > 0.0L ? err / sum_abs : 0.0L;
    if (ratio > max_err_ratio) {
        max_err_ratio = ratio;
        max_err_name = name;
    }
    /* Documented conversion + final compensated-sum bound. */
    if (err > 1e-14L * sum_abs + 1e-30L) {
        fprintf(stderr,
                "FAIL %s: |err| %.3Le > 1e-14 * sum|c| (%.3Le), ratio %.3Le\n",
                name, err, sum_abs, ratio);
        failures++;
    }
}

static double acc_value(const Acc *a)
{
    return repro_reduce_f64_value(a);
}

static void test_basic(void)
{
    Acc a;
    static const double vals[] = {1.0, 2.0, 3.0};
    static const double one_third[] = {1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0};

    expect_ok("init", repro_reduce_f64_init(&a));
    expect_ok("basic accumulate",
              repro_reduce_f64_accumulate(&a, vals, 3));
    expect_bits("basic sum", acc_value(&a), bits_of(6.0));

    expect_ok("basic reinit", repro_reduce_f64_init(&a));
    expect_ok("third accumulate",
              repro_reduce_f64_accumulate(&a, one_third, 3));
    /* Exact sum of three binary64 1/3 values is a tie at 1.0; ties-to-even
     * and the single bin conversion select 1.0. */
    expect_bits("thirds tie", acc_value(&a), bits_of(1.0));
    check_reference("thirds", one_third, 3, acc_value(&a));

    static const double tenths[] = {0.1, 0.2};
    expect_ok("tenths reinit", repro_reduce_f64_init(&a));
    expect_ok("tenths accumulate",
              repro_reduce_f64_accumulate(&a, tenths, 2));
    /* Exact 0.1+0.2 rounds to this binary64; both inputs share one bin. */
    expect_bits("tenths", acc_value(&a), 0x3FD3333333333334ull);
}

static void test_large_counts(void)
{
    enum { N = 1 << 20 };
    static double vals[N];
    Acc a;

    for (int i = 0; i < N; i++)
        vals[i] = 1.0;
    expect_ok("ones init", repro_reduce_f64_init(&a));
    expect_ok("ones accumulate", repro_reduce_f64_accumulate(&a, vals, N));
    expect_bits("ones sum", acc_value(&a), bits_of(1048576.0));

    for (int i = 0; i < N; i++)
        vals[i] = ldexp(1.0, -1000);
    expect_ok("pow init", repro_reduce_f64_init(&a));
    expect_ok("pow accumulate", repro_reduce_f64_accumulate(&a, vals, N));
    expect_bits("pow sum", acc_value(&a), bits_of(ldexp(1.0, -980)));

    for (int i = 0; i < N; i++)
        vals[i] = ldexp(1.0, -1074);
    expect_ok("sub init", repro_reduce_f64_init(&a));
    expect_ok("sub accumulate", repro_reduce_f64_accumulate(&a, vals, N));
    expect_bits("sub sum", acc_value(&a), bits_of(ldexp(1.0, -1054)));
}

static void test_rescale_fallback(void)
{
    enum { NPOS = 2, NNEG = 32 };
    static double vals[NPOS + NNEG];
    Acc a;

    for (int i = 0; i < NPOS; i++)
        vals[i] = ldexp(1.0, 1023);
    for (int i = 0; i < NNEG; i++)
        vals[NPOS + i] = -ldexp(1.0, 1019);
    /* Exact total 2^1024 - 2^1024 = 0; the positive bin alone is 2^1024,
     * which overflows binary64, so this exercises the scaled pass. */
    expect_ok("rescale zero init", repro_reduce_f64_init(&a));
    expect_ok("rescale zero accumulate",
              repro_reduce_f64_accumulate(&a, vals, NPOS + NNEG));
    expect_bits("rescale zero", acc_value(&a), bits_of(0.0));

    /* Exact total 2^1023: finite, but the positive bin sums to 2^1024. */
    expect_ok("rescale finite init", repro_reduce_f64_init(&a));
    expect_ok("rescale finite accumulate",
              repro_reduce_f64_accumulate(
                  &a, vals, NPOS + NNEG / 2));
    expect_bits("rescale finite", acc_value(&a), bits_of(ldexp(1.0, 1023)));

    /* A total genuinely beyond binary64 range must be an infinity, not NaN. */
    double huge[] = {ldexp(1.0, 1023), ldexp(1.0, 1023)};
    expect_ok("overflow init", repro_reduce_f64_init(&a));
    expect_ok("overflow accumulate",
              repro_reduce_f64_accumulate(&a, huge, 2));
    expect_bits("overflow posinf", acc_value(&a), 0x7FF0000000000000ull);
    huge[0] = -huge[0];
    huge[1] = -huge[1];
    expect_ok("overflow neg init", repro_reduce_f64_init(&a));
    expect_ok("overflow neg accumulate",
              repro_reduce_f64_accumulate(&a, huge, 2));
    expect_bits("overflow neginf", acc_value(&a), 0xFFF0000000000000ull);
}

static void test_empty_and_zero(void)
{
    Acc a;
    static const double zeros[] = {0.0, -0.0, 0.0, -0.0};

    expect_ok("empty init", repro_reduce_f64_init(&a));
    expect_bits("empty value", acc_value(&a), bits_of(0.0));
    expect_ok("empty null accumulate",
              repro_reduce_f64_accumulate(&a, NULL, 0));
    expect_bits("empty null value", acc_value(&a), bits_of(0.0));

    expect_ok("zeros accumulate",
              repro_reduce_f64_accumulate(&a, zeros, 4));
    expect_bits("zeros value", acc_value(&a), bits_of(0.0));

    expect_err("null acc", repro_reduce_f64_accumulate(NULL, zeros, 4), 1);
    expect_err("null values with count",
              repro_reduce_f64_accumulate(&a, NULL, 4), 1);
    expect_err("null init", repro_reduce_f64_init(NULL), 1);
}

static void test_special_values(void)
{
    Acc a;
    const double qnan = NAN;
    const double inf = INFINITY;

    expect_ok("special init", repro_reduce_f64_init(&a));
    double vals1[] = {1.0, qnan, 2.0};
    expect_ok("nan accumulate",
              repro_reduce_f64_accumulate(&a, vals1, 3));
    expect_bits("nan value", acc_value(&a), 0x7FF8000000000000ull);

    expect_ok("posinf init", repro_reduce_f64_init(&a));
    double vals2[] = {inf, 1.0, -2.0};
    expect_ok("posinf accumulate",
              repro_reduce_f64_accumulate(&a, vals2, 3));
    expect_bits("posinf value", acc_value(&a), 0x7FF0000000000000ull);

    expect_ok("neginf init", repro_reduce_f64_init(&a));
    double vals3[] = {-inf, 5.0};
    expect_ok("neginf accumulate",
              repro_reduce_f64_accumulate(&a, vals3, 2));
    expect_bits("neginf value", acc_value(&a), 0xFFF0000000000000ull);

    expect_ok("both inf init", repro_reduce_f64_init(&a));
    double vals4[] = {inf, -inf};
    expect_ok("both inf accumulate",
              repro_reduce_f64_accumulate(&a, vals4, 2));
    expect_bits("both inf value", acc_value(&a), 0x7FF8000000000000ull);

    /* NaN in one chunk, finites in another, then merged. */
    Acc b;
    expect_ok("split nan init", repro_reduce_f64_init(&a));
    expect_ok("split nan init 2", repro_reduce_f64_init(&b));
    double vals5[] = {3.0, -1.0};
    expect_ok("split nan a",
              repro_reduce_f64_accumulate(&a, vals5, 2));
    expect_ok("split nan b",
              repro_reduce_f64_accumulate(&b, &qnan, 1));
    expect_ok("split nan merge", repro_reduce_f64_merge(&a, &b));
    expect_bits("split nan value", acc_value(&a), 0x7FF8000000000000ull);
}

static void test_exact_integers(void)
{
    enum { N = 4096 };
    static double vals[N];
    __int128 exact = 0;
    Acc a;

    for (int i = 0; i < N; i++) {
        int64_t v = (int64_t)(rng_next() % 2000001ull) - 1000000;
        vals[i] = (double)v;
        exact += v;
    }
    expect_ok("integer init", repro_reduce_f64_init(&a));
    expect_ok("integer accumulate",
              repro_reduce_f64_accumulate(&a, vals, N));
    double got = acc_value(&a);
    double want = (double)exact; /* |exact| < 2^53: exact conversion */
    expect_bits("exact integer sum", got, bits_of(want));
    check_reference("exact integers", vals, N, got);
}

static void test_permutations_and_chunks(void)
{
    enum { N = 2000 };
    static double base[N], work[N];
    Acc a, b, c, d;
    uint64_t baseline;

    for (int i = 0; i < N; i++)
        base[i] = random_double();
    /* Guarantee a mix of extreme magnitudes. */
    base[0] = 1e300;
    base[1] = -1e300;
    base[2] = 1e-300;
    base[3] = -1e-300;
    base[4] = 5e-324;
    base[5] = -5e-324;

    expect_ok("perm init", repro_reduce_f64_init(&a));
    expect_ok("perm baseline", repro_reduce_f64_accumulate(&a, base, N));
    baseline = bits_of(acc_value(&a));
    check_reference("baseline", base, N, acc_value(&a));

    for (int trial = 0; trial < 8; trial++) {
        memcpy(work, base, sizeof work);
        shuffle(work, N);
        expect_ok("perm init b", repro_reduce_f64_init(&b));
        expect_ok("perm accumulate",
                  repro_reduce_f64_accumulate(&b, work, N));
        if (bits_of(acc_value(&b)) != baseline)
            fail("permutation", "value changed under permutation");
        expect_acc_equal("permutation bins", &a, &b);
    }

    /* Sequential accumulation over random chunk boundaries. */
    for (int trial = 0; trial < 8; trial++) {
        memcpy(work, base, sizeof work);
        shuffle(work, N);
        expect_ok("chunk init c", repro_reduce_f64_init(&c));
        size_t pos = 0;
        while (pos < N) {
            size_t take = 1 + (size_t)(rng_next() % 57);
            if (take > N - pos)
                take = N - pos;
            expect_ok("chunk accumulate",
                      repro_reduce_f64_accumulate(&c, work + pos, take));
            pos += take;
        }
        if (bits_of(acc_value(&c)) != baseline)
            fail("chunking", "value changed under chunk partition");
        expect_acc_equal("chunk bins", &a, &c);
    }

    /* Every split point of a small prefix, accumulated in two calls. */
    expect_ok("split ref init", repro_reduce_f64_init(&d));
    expect_ok("split ref acc",
              repro_reduce_f64_accumulate(&d, base, 32));
    uint64_t prefix_bits = bits_of(acc_value(&d));
    for (size_t split = 0; split <= 32; split++) {
        expect_ok("split init", repro_reduce_f64_init(&b));
        expect_ok("split first",
                  repro_reduce_f64_accumulate(&b, base, split));
        expect_ok("split second",
                  repro_reduce_f64_accumulate(&b, base + split, 32 - split));
        if (bits_of(acc_value(&b)) != prefix_bits)
            fail("split point", "two-call sum differs from one-call sum");
    }

    /* Merged chunk accumulators, random boundaries, random merge order. */
    for (int trial = 0; trial < 8; trial++) {
        enum { CHUNKS = 7 };
        Acc parts[CHUNKS];
        size_t boundary[CHUNKS + 1];
        boundary[0] = 0;
        boundary[CHUNKS] = N;
        for (int i = 1; i < CHUNKS; i++)
            boundary[i] = 1 + (size_t)(rng_next() % (N - 1));
        for (int i = 1; i < CHUNKS; i++) {
            size_t key = boundary[i];
            int j = i - 1;
            while (j >= 0 && boundary[j] > key) {
                boundary[j + 1] = boundary[j];
                j--;
            }
            boundary[j + 1] = key;
        }
        for (int i = 0; i < CHUNKS; i++) {
            expect_ok("part init", repro_reduce_f64_init(&parts[i]));
            expect_ok("part accumulate",
                      repro_reduce_f64_accumulate(
                          &parts[i], base + boundary[i],
                          boundary[i + 1] - boundary[i]));
        }
        int order[CHUNKS] = {0, 1, 2, 3, 4, 5, 6};
        for (int i = CHUNKS; i > 1; i--) {
            int j = (int)(rng_next() % (uint64_t)i);
            int t = order[i - 1];
            order[i - 1] = order[j];
            order[j] = t;
        }
        expect_ok("merge init", repro_reduce_f64_init(&d));
        expect_ok("merge first", repro_reduce_f64_merge(&d, &parts[order[0]]));
        for (int i = 1; i < CHUNKS; i++)
            expect_ok("merge next",
                      repro_reduce_f64_merge(&d, &parts[order[i]]));
        if (bits_of(acc_value(&d)) != baseline)
            fail("merging", "merged result differs from sequential result");
        expect_acc_equal("merge bins", &a, &d);
    }
}

static void test_cancellation_and_extremes(void)
{
    enum { N = 1000 };
    static double vals[N];
    Acc a, b;

    for (int i = 0; i < N; i += 4) {
        vals[i] = 1e16;
        vals[i + 1] = 1.0;
        vals[i + 2] = -1e16;
        vals[i + 3] = -1.0;
    }
    expect_ok("cancel init", repro_reduce_f64_init(&a));
    expect_ok("cancel accumulate", repro_reduce_f64_accumulate(&a, vals, N));
    double got = acc_value(&a);
    expect_bits("cancel zero", got, bits_of(0.0));
    check_reference("cancellation", vals, N, got);

    /* Huge values that nearly cancel, and tiny values alongside them. */
    for (int i = 0; i < N; i++)
        vals[i] = (i & 1) ? -1e308 : 1e308;
    vals[0] = 1e308;
    vals[1] = 1e308;
    vals[2] = -1e308;
    expect_ok("extreme accumulate",
              repro_reduce_f64_accumulate(&a, vals, N));
    got = acc_value(&a);
    check_reference("extreme cancellation", vals, N, got);

    for (int i = 0; i < N; i += 2) {
        vals[i] = 4.9406564584124654e-324; /* min subnormal */
        vals[i + 1] = -2.2250738585072014e-308; /* min normal */
    }
    expect_ok("subnormal init", repro_reduce_f64_init(&b));
    expect_ok("subnormal accumulate",
              repro_reduce_f64_accumulate(&b, vals, N));
    got = acc_value(&b);
    check_reference("subnormals", vals, N, got);
}

static void test_interleaved(void)
{
    enum { N = 512 };
    static double vals[N];
    Acc a, b, c;

    for (int i = 0; i < N; i++)
        vals[i] = random_double();

    expect_ok("interleave init a", repro_reduce_f64_init(&a));
    expect_ok("interleave init b", repro_reduce_f64_init(&b));
    for (int i = 0; i < N; i += 2) {
        expect_ok("interleave a",
                  repro_reduce_f64_accumulate(&a, &vals[i], 1));
        expect_ok("interleave b",
                  repro_reduce_f64_accumulate(&b, &vals[i + 1], 1));
    }
    expect_ok("interleave merge", repro_reduce_f64_merge(&a, &b));

    expect_ok("interleave ref init", repro_reduce_f64_init(&c));
    expect_ok("interleave ref",
              repro_reduce_f64_accumulate(&c, vals, N));
    if (bits_of(acc_value(&a)) != bits_of(acc_value(&c)))
        fail("interleaved", "two-accumulator result differs");

    /* Reset b and confirm a is unaffected by independent use. */
    expect_ok("independent init", repro_reduce_f64_init(&b));
    expect_ok("independent acc",
              repro_reduce_f64_accumulate(&b, vals, N / 2));
    if (bits_of(acc_value(&a)) != bits_of(acc_value(&c)))
        fail("independent", "accumulator state leaked");
}

static uint32_t acc_word(const Acc *a, size_t off)
{
    uint32_t w;
    memcpy(&w, a->raw + off, sizeof w);
    return w;
}

/* The touched-bin hull [lo, hi) at +8/+12 lets reset, merge and value skip
 * untouched bins; reset must restore the exact init state. */
static void test_reset_and_range(void)
{
    enum { N = 777 };
    static double vals[N];
    Acc zero, a, b;

    for (int i = 0; i < N; i++)
        vals[i] = random_double();
    expect_ok("range zero init", repro_reduce_f64_init(&zero));
    expect_ok("range init a", repro_reduce_f64_init(&a));
    expect_ok("range acc a", repro_reduce_f64_accumulate(&a, vals, N));
    double specials[] = {NAN, INFINITY, -INFINITY};
    expect_ok("range specials", repro_reduce_f64_accumulate(&a, specials, 3));
    expect_ok("reset", repro_reduce_f64_reset(&a));
    expect_acc_equal("reset equals init", &a, &zero);
    expect_ok("reset empty", repro_reduce_f64_reset(&a));
    expect_acc_equal("reset of empty", &a, &zero);
    expect_err("reset null", repro_reduce_f64_reset(NULL), 1);

    /* A reset accumulator behaves exactly like a fresh one. */
    expect_ok("reuse acc a", repro_reduce_f64_accumulate(&a, vals, N / 2));
    expect_ok("reuse init b", repro_reduce_f64_init(&b));
    expect_ok("reuse acc b", repro_reduce_f64_accumulate(&b, vals, N / 2));
    expect_acc_equal("reuse after reset", &a, &b);

    /* Hull: bin(e) = floor(e / 4) + 256; zeros and specials touch none. */
    double hull[] = {0.0, 1.0, ldexp(-1.0, -41), ldexp(1.0, 9), -0.0};
    expect_ok("hull init", repro_reduce_f64_init(&a));
    expect_ok("hull acc", repro_reduce_f64_accumulate(&a, hull, 5));
    if (acc_word(&a, 8) != 245 || acc_word(&a, 12) != 259)
        fail("hull", "touched range is not [245, 259)");
    expect_ok("hull specials init", repro_reduce_f64_init(&b));
    expect_ok("hull specials acc", repro_reduce_f64_accumulate(&b, specials, 3));
    if (acc_word(&b, 8) != 0 || acc_word(&b, 12) != 0)
        fail("hull specials", "a special value touched a bin");
    expect_ok("hull zeros init", repro_reduce_f64_init(&b));
    expect_ok("hull zeros acc", repro_reduce_f64_accumulate(&b, hull, 1));
    expect_ok("hull zeros acc 2", repro_reduce_f64_accumulate(&b, hull + 4, 1));
    expect_acc_equal("zero touches no bin", &b, &zero);

    /* Merging: an empty source leaves dst's hull, an empty dst takes the
     * source's, and overlapping hulls widen to their union. */
    expect_ok("hull merge empty src", repro_reduce_f64_merge(&a, &b));
    if (acc_word(&a, 8) != 245 || acc_word(&a, 12) != 259)
        fail("hull merge empty src", "range changed");
    expect_ok("hull merge empty dst", repro_reduce_f64_merge(&b, &a));
    expect_acc_equal("hull merge into empty", &b, &a);
    double wide[] = {ldexp(1.0, 100), ldexp(1.0, -100)};
    expect_ok("hull wide init", repro_reduce_f64_init(&b));
    expect_ok("hull wide acc", repro_reduce_f64_accumulate(&b, wide, 2));
    expect_ok("hull merge wide", repro_reduce_f64_merge(&a, &b));
    if (acc_word(&a, 8) != 231 || acc_word(&a, 12) != 282)
        fail("hull merge wide", "range is not [231, 282)");
    double expect = 1.0 + ldexp(-1.0, -41) + ldexp(1.0, 9) + ldexp(1.0, 100)
                    + ldexp(1.0, -100);
    expect_bits("hull merge value", acc_value(&a), bits_of(expect));

    /* Overflow inside the hull: bin 256 holds 2^127 - 1, adding 1.0 overflows
     * it; the flag is set, the bin stays inside the hull and reset clears
     * everything back to the init state. */
    expect_ok("overflow hull init", repro_reduce_f64_init(&a));
    uint64_t max_lo = ~0ull, max_hi = 0x7FFFFFFFFFFFFFFFull;
    uint32_t lo = 256, hi = 257;
    memcpy(a.raw + 8, &lo, 4);
    memcpy(a.raw + 12, &hi, 4);
    memcpy(a.raw + REPRO_F64_HEADER_BYTES + 256 * 16, &max_lo, 8);
    memcpy(a.raw + REPRO_F64_HEADER_BYTES + 256 * 16 + 8, &max_hi, 8);
    double one = 1.0;
    expect_err("overflow bin", repro_reduce_f64_accumulate(&a, &one, 1), 1);
    if (!(a.raw[0] & FLAG_OVERFLOW))
        fail("overflow bin", "flag bit 3 not set");
    expect_err("overflow merge", repro_reduce_f64_merge(&a, &zero), 1);
    expect_ok("overflow reset", repro_reduce_f64_reset(&a));
    expect_acc_equal("overflow reset equals init", &a, &zero);
}

static void test_arguments(void)
{
    Acc a;
    double v = 1.0;

    expect_ok("args init", repro_reduce_f64_init(&a));
    expect_err("merge null dst", repro_reduce_f64_merge(NULL, &a), 1);
    expect_err("merge null src", repro_reduce_f64_merge(&a, NULL), 1);
    expect_err("merge self", repro_reduce_f64_merge(&a, &a), 1);
    expect_ok("args accumulate", repro_reduce_f64_accumulate(&a, &v, 1));
    expect_bits("args value", acc_value(&a), bits_of(1.0));
}

int main(void)
{
    test_basic();
    test_large_counts();
    test_rescale_fallback();
    test_empty_and_zero();
    test_special_values();
    test_exact_integers();
    test_permutations_and_chunks();
    test_cancellation_and_extremes();
    test_interleaved();
    test_reset_and_range();
    test_arguments();

    if (failures) {
        fprintf(stderr, "repro_reduce_f64: %llu failure(s)\n",
                (unsigned long long)failures);
        return 1;
    }
    printf("repro_reduce_f64: PASS (max |err|/sum|c| = %.3Le at %s)\n",
           max_err_ratio, max_err_name ? max_err_name : "n/a");
    return 0;
}

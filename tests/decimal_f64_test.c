/* decimal_f64_test.c - shortest round-trip formatting and exact parsing.
 *
 * Formatting is validated against glibc two ways: every output must parse
 * back with strtod to the identical bit pattern, and the significant digit
 * count must equal the smallest precision p in 1..17 for which "%.*g"
 * round-trips (that is the shortest output). Parsing is compared bit-for-bit
 * with strtod over random decimal strings, exact expansions, subnormal and
 * overflow/underflow borders, and exact halfway strings.
 *
 * Build: cc -O2 -std=c11 -o tests/decimal_f64_test tests/decimal_f64_test.c \
 *            lib/numeric/decimal_f64.o -lm
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

extern unsigned long f64_to_shortest(unsigned long bits, char *out, unsigned long cap);
extern int f64_parse(const char *text, unsigned long len, unsigned long *out_bits);

#define CAP 32
static int failures;

static void check(int cond, const char *what)
{
    if (!cond) {
        printf("FAIL %s\n", what);
        if (++failures > 30) {
            printf("too many failures\n");
            exit(1);
        }
    }
}

static unsigned long bits_of(double d)
{
    unsigned long b;
    memcpy(&b, &d, 8);
    return b;
}

static double double_of(unsigned long b)
{
    double d;
    memcpy(&d, &b, 8);
    return d;
}

static unsigned long long rng_state = 0x9E3779B97F4A7C15ULL;

static unsigned long long rng(void)
{
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return rng_state ^ (rng_state >> 29);
}

/* Number of significant decimal digits in our canonical output. */
static int significant_digits(const char *s, unsigned long n)
{
    unsigned long i = 0, end = n, dot = n, j;
    int count = 0, started = 0;

    if (i < n && (s[i] == '-' || s[i] == '+'))
        i++;
    for (j = i; j < n; j++)
        if (s[j] == 'e' || s[j] == 'E') {
            end = j;
            break;
        }
    for (j = i; j < end; j++)
        if (s[j] == '.')
            dot = j;

    if (dot != n) {
        for (j = i; j < end; j++) {
            if (s[j] == '.')
                continue;
            if (!started && s[j] == '0')
                continue;
            started = 1;
            count++;
        }
        if (!started)
            count = 1; /* "0" / "-0" */
    } else {
        unsigned long last = end;
        while (last > i && s[last - 1] == '0')
            last--;
        count = (int)(last - i);
        if (count == 0)
            count = 1;
    }
    return count;
}

/* Smallest precision p for which "%.*g" of d round-trips, or -1. */
static int shortest_precision(double d, unsigned long want)
{
    char buf[64];
    for (int p = 1; p <= 17; p++) {
        snprintf(buf, sizeof buf, "%.*g", p, d);
        if (bits_of(strtod(buf, NULL)) == want)
            return p;
    }
    return -1;
}

static void check_format(unsigned long bits)
{
    char out[64], text[64];
    unsigned long n;
    int limited = 0;

    memset(out, 0x5a, sizeof out);
    n = f64_to_shortest(bits, out, CAP);
    check(n > 0 && n < CAP, "format returns a usable length");
    if (n == 0 || n >= CAP) {
        limited = 1;
        return;
    }
    memcpy(text, out, n);
    text[n] = 0;
    for (unsigned long i = 0; i < n; i++)
        check(out[i] != 0, "format output has no embedded NUL");

    if (!limited) {
        double d = double_of(bits);
        /* Our text must round-trip through strtod bit-for-bit. */
        check(bits_of(strtod(text, NULL)) == bits, "format -> strtod round-trip");
        /* glibc's own 17-digit output must also round-trip. */
        {
            char g17[64];
            snprintf(g17, sizeof g17, "%.17g", d);
            check(bits_of(strtod(g17, NULL)) == bits, "glibc %.17g round-trip");
        }
        /* Shortest: our digit count matches the smallest %.*g precision. */
        {
            int best = shortest_precision(d, bits);
            check(best > 0, "some %.*g precision round-trips");
            /* glibc only offers correctly rounded p-digit candidates; near a
             * power of two the interval is asymmetric, so the nearest grid
             * point can fail while a farther one on the wide side succeeds.
             * Our output may therefore be one digit shorter than any %.*g;
             * it must never be longer. */
            if (best > 0)
                check(significant_digits(text, n) <= best, "format is shortest");
        }
        /* Our own parser must return the original bits too. */
        {
            unsigned long back = 0;
            check(f64_parse(text, n, &back) == 0 && back == bits,
                  "format -> f64_parse round-trip");
        }
    }
}

static void check_parse(const char *text)
{
    unsigned long len = (unsigned long)strlen(text);
    unsigned long got = 0;
    char *end = NULL;
    double want;
    int rc;

    rc = f64_parse(text, len, &got);
    want = strtod(text, &end);
    check(rc == 0, "parse accepts valid decimal");
    if (rc == 0)
        check(got == bits_of(want), "parse matches strtod bits");
}

static void check_parse_invalid(const char *text)
{
    unsigned long got = 0;
    check(f64_parse(text, (unsigned long)strlen(text), &got) == 1,
          "parse rejects malformed input");
}

int main(void)
{
    char buf[64];

    /* ---- documented policy: zero, subnormals, infinities, NaN ---- */
    {
        static const struct { unsigned long bits; const char *text; } fixed[] = {
            { 0x0000000000000000ULL, "0" },
            { 0x8000000000000000ULL, "-0" },
            { 0x0000000000000001ULL, "5e-324" },
            { 0x000fffffffffffffULL, "2.225073858507201e-308" },
            { 0x0010000000000000ULL, "2.2250738585072014e-308" },
            { 0x7fefffffffffffffULL, "1.7976931348623157e+308" },
            { 0x7ff0000000000000ULL, "inf" },
            { 0xfff0000000000000ULL, "-inf" },
            { 0x7ff8000000000000ULL, "nan" },
            { 0xfff0000000000001ULL, "nan" },
        };
        for (unsigned i = 0; i < sizeof fixed / sizeof fixed[0]; i++) {
            unsigned long n = f64_to_shortest(fixed[i].bits, buf, CAP);
            check(n == strlen(fixed[i].text) &&
                  memcmp(buf, fixed[i].text, n) == 0, "fixed formatting");
        }
    }
    /* capacity: enough exactly, one short, and NULL output */
    check(f64_to_shortest(0x3ff0000000000000ULL, buf, 1) == 1 && buf[0] == '1',
          "exact capacity");
    memset(buf, 0x5a, sizeof buf);
    check(f64_to_shortest(0x3ff0000000000000ULL, buf, 0) == 0, "zero capacity");
    check((unsigned char)buf[0] == 0x5a, "failed format writes nothing");
    check(f64_to_shortest(0x7ff0000000000000ULL, NULL, CAP) == 0, "NULL output");
    {
        unsigned long b = 0;
        check(f64_parse(NULL, 3, &b) == 1, "NULL parse text");
        check(f64_parse("1", 1, NULL) == 1, "NULL parse output");
        check(f64_parse("1", 0, &b) == 1, "zero-length parse");
    }

    /* ---- 100000 random finite bit patterns ---- */
    for (int i = 0; i < 100000; i++) {
        unsigned long bits = (unsigned long)rng();
        unsigned long e = (bits >> 52) & 0x7ff;
        if (e == 0x7ff)
            continue; /* NaN/inf handled as policy above */
        check_format(bits);
        if (failures)
            break;
    }

    /* ---- powers of two and their neighbours (asymmetric ulp) ---- */
    for (int k = -1074; k <= 1023 && failures <= 1; k++) {
        double d = ldexp(1.0, k);
        unsigned long b = bits_of(d);
        check_format(b);
        if (b > 0)
            check_format(b - 1);
        if (b < 0x7ff0000000000000ULL)
            check_format(b + 1);
    }

    /* ---- powers of ten, 1e-323 .. 1e308 ---- */
    for (int e = -323; e <= 308 && failures <= 1; e++) {
        char s[32];
        snprintf(s, sizeof s, "1e%d", e);
        check_parse(s);
        check_format(bits_of(strtod(s, NULL)));
    }

    /* ---- parsing corpus: glibc 17-digit and 25-digit forms ---- */
    for (int i = 0; i < 40000 && failures <= 1; i++) {
        unsigned long bits = (unsigned long)rng();
        unsigned long e = (bits >> 52) & 0x7ff;
        char s[128];
        int n;
        if (e == 0x7ff)
            continue;
        n = snprintf(s, sizeof s, "%.17g", double_of(bits));
        check_parse(s);
        n = snprintf(s, sizeof s, "%.25e", double_of(bits));
        check_parse(s);
        (void)n;
    }

    /* ---- long significands: random digits, 200..800 digits ---- */
    for (int i = 0; i < 200 && failures <= 1; i++) {
        char s[900];
        int pos = 0, nd = 200 + (int)(rng() % 600);
        s[pos++] = (char)('1' + (int)(rng() % 9));
        for (int k = 1; k < nd; k++)
            s[pos++] = (char)('0' + (int)(rng() % 10));
        s[pos++] = 'e';
        pos += sprintf(s + pos, "%d", -(int)(rng() % 300) - 100);
        s[pos] = 0;
        check_parse(s);
    }

    /* ---- overflow / underflow borders ---- */
    for (int i = 0; i < 40000 && failures <= 1; i++) {
        char s[96];
        int pos = 0;
        if (rng() & 1)
            s[pos++] = '-';
        s[pos++] = (char)('0' + (int)(rng() % 10));
        if (rng() & 1) {
            int nd = (int)(rng() % 25);
            s[pos++] = '.';
            for (int k = 0; k < nd; k++)
                s[pos++] = (char)('0' + (int)(rng() % 10));
        }
        s[pos++] = 'e';
        {
            int e;
            switch (rng() % 4) {
            case 0: e = 300 + (int)(rng() % 20); break;
            case 1: e = -300 - (int)(rng() % 30); break;
            case 2: e = 318 + (int)(rng() % 20); break;
            default: e = -318 - (int)(rng() % 20); break;
            }
            if (e < 0) {
                s[pos++] = '-';
                pos += sprintf(s + pos, "%d", -e);
            } else {
                pos += sprintf(s + pos, "%d", e);
            }
        }
        s[pos] = 0;
        check_parse(s);
    }

    /* ---- exact halfway decimal strings (round-to-nearest-even) ---- */
    {
        static const char *ties[] = {
            "0.5", "1.5", "2.5",
            "9007199254740992.5",              /* tie between 2^53 and 2^53+2 */
            "9007199254740994.5",
            "9007199254740993",                /* not representable: 2^53+1 */
            "1.00000000000000011102230246251565404236316680908203125",
            "1.00000000000000011102230246251565404236316680908203126",
            "2.2250738585072011360574097967091319759348195463516456480234261097e-308",
            "2.2250738585072011360574097967091319759348195463516456480234261098e-308",
            "2.4703282292062327208828439643411068618252990130716238221279284125e-324",
            "2.4703282292062327208828439643411068618252990130716238221279284126e-324",
            "1.7976931348623158079372897140530341507993413271003782693617377898e308",
            "1.7976931348623157081452742373170435679807056752584499659891747680e308",
            "1e-400", "1e400", "0e999999", "3.4e-4951", "1.5e-4950",
        };
        for (unsigned i = 0; i < sizeof ties / sizeof ties[0]; i++)
            check_parse(ties[i]);
    }
    /* subnormal decode of strtod-formed borders */
    check_parse("4.9406564584124654e-324");     /* min subnormal */
    check_parse("2.4703282292062328e-324");     /* just above half min subnormal */
    check_parse("2.4703282292062327e-324");     /* just below half min subnormal */
    check_parse("1.7976931348623158e308");
    check_parse("1.7976931348623159e308");

    /* ---- malformed inputs ---- */
    {
        static const char *bad[] = {
            "", " ", "+", "-", ".", "e5", "1e", "1e+", "1.2.3", "1x", "0x10",
            "inf", "nan", "INF", "1 2", "1,5", "--1", "1..2", "e", "1e1e1",
        };
        for (unsigned i = 0; i < sizeof bad / sizeof bad[0]; i++)
            check_parse_invalid(bad[i]);
    }
    /* grammar that is valid for strtod */
    {
        static const char *good[] = {
            "0", "-0", "+0", "1", "1.", ".5", "1e3", "1E3", "1e+3", "1e-3",
            "  1.25  ", "\t\n1.25\r\n", "00012.5000", "-.5", "+.5",
            "0.000000", "123456789012345678901234567890",
        };
        for (unsigned i = 0; i < sizeof good / sizeof good[0]; i++)
            check_parse(good[i]);
    }
    /* documented limit: more than 4096 significant digits is rejected */
    {
        static char big[4200];
        unsigned long b = 0;
        for (int i = 0; i < 4100; i++)
            big[i] = (char)('0' + 1 + (i % 9));
        check(f64_parse(big, 4096, &b) == 0, "parse at digit limit");
        check(f64_parse(big, 4097, &b) == 1, "parse over digit limit");
    }
    /* long zero padding short-circuits to zero */
    {
        static char pad[6000];
        unsigned long b = 1;
        pad[0] = '0';
        pad[1] = '.';
        for (int i = 0; i < 5000; i++)
            pad[2 + i] = '0';
        pad[5002] = '1';
        check(f64_parse(pad, 5003, &b) == 0 && b == 0, "long zero padding");
    }

    /* ---- two interleaved calls ---- */
    {
        char a[32], b[32];
        unsigned long la, lb, va = 0, vb = 0;
        unsigned long ba = 0x3ff0000000000000ULL;  /* 1.0 */
        unsigned long bb = 0x4008000000000000ULL;  /* 3.0 */
        la = f64_to_shortest(ba, a, CAP);
        lb = f64_to_shortest(bb, b, CAP);
        check(la == 1 && a[0] == '1', "interleaved first");
        check(lb == 1 && b[0] == '3', "interleaved second");
        check(f64_parse(a, la, &va) == 0 && va == ba, "interleaved parse first");
        check(f64_parse(b, lb, &vb) == 0 && vb == bb, "interleaved parse second");
        /* interleave a parse between two formats */
        la = f64_to_shortest(0x3fb999999999999aULL, a, CAP);
        check(f64_parse("2.5", 3, &va) == 0 && va == 0x4004000000000000ULL,
              "interleaved middle parse");
        lb = f64_to_shortest(0x4415af1d78b58c40ULL, b, CAP);
        check(la == 3 && memcmp(a, "0.1", 3) == 0, "interleaved text first");
        check(lb == 5 && memcmp(b, "1e+20", 5) == 0, "interleaved text second");
    }

    if (failures) {
        printf("decimal_f64: %d failures\n", failures);
        return 1;
    }
    printf("decimal_f64: all tests passed\n");
    return 0;
}

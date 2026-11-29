/* av1_entropy_test.c - host tests for the AV1 binary range coder foundation.
 *
 * The C decoder below is an independent transcription of the normative
 * AV1 symbol decoder (spec 8.2.3/8.3.2).  The assembly encoder/decoder are
 * checked against it, against each other, and against exhaustive bit
 * sequences, skewed distributions, truncation and capacity failures.
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int av1_cdf_uniform(uint16_t *cdf, uint32_t n);
extern int av1_cdf_adapt(uint16_t *cdf, uint32_t n, uint32_t symbol);
extern int av1_cdf_reset_counter(uint16_t *cdf, uint32_t n);
extern int av1_ec_dec_init(void *dec, const uint8_t *buf, uint64_t size);
extern int av1_ec_read_symbol(void *dec, uint16_t *cdf, uint32_t n,
                              uint32_t update, uint32_t *out);
extern int av1_ec_read_bit(void *dec, uint16_t *cdf, uint32_t *out);
extern int av1_ec_read_bool(void *dec, uint32_t *out);
extern int av1_ec_enc_init(void *enc, uint8_t *buf, uint64_t cap);
extern int av1_ec_write_symbol(void *enc, uint16_t *cdf, uint32_t n,
                               uint32_t symbol, uint32_t update);
extern int av1_ec_write_bit(void *enc, uint16_t *cdf, uint32_t bit);
extern int av1_ec_write_bool(void *enc, uint32_t bit);
extern int av1_ec_enc_finish(void *enc, uint64_t *out_size);

enum {
    EC_OK = 0,
    EC_ARG = 1,
    EC_CDF = 2,
    EC_TRUNCATED = 3,
    EC_OVERFLOW = 4,
    EC_RANGE = 5,
    STATE_BYTES = 56,
    MAX_SYMBOLS = 16,
    MAX_SEQ = 300
};

typedef union {
    uint8_t b[STATE_BYTES];
    uint64_t u[STATE_BYTES / 8];
} coder_state;

static uint32_t rng_state = 0x12345678u;

static uint32_t rnd(void)
{
    uint32_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng_state = x;
    return x;
}

static int flog2_u32(uint32_t x)
{
    int r = -1;
    while (x) {
        r++;
        x >>= 1;
    }
    return r;
}

/* ------------------------------------------------------------------ */
/* Independent spec decoder                                            */
/* ------------------------------------------------------------------ */

typedef struct {
    const uint8_t *buf;
    uint64_t size;
    uint64_t pos;
    uint32_t value;
    uint32_t range;
    int64_t maxbits;
} ref_dec;

static uint32_t ref_bits(ref_dec *d, int n)
{
    uint32_t v = 0;
    int i;
    for (i = 0; i < n; i++) {
        uint32_t bit = 0;
        if (d->pos < d->size * 8) {
            bit = (d->buf[d->pos >> 3] >> (7 - (d->pos & 7))) & 1;
        }
        d->pos++;
        v = (v << 1) | bit;
    }
    return v;
}

static void ref_init(ref_dec *d, const uint8_t *buf, uint64_t size)
{
    int nb = size * 8 < 15 ? (int)(size * 8) : 15;
    uint32_t b;
    d->buf = buf;
    d->size = size;
    d->pos = 0;
    b = ref_bits(d, nb);
    d->value = 0x7FFFu ^ (b << (15 - nb));
    d->range = 32768;
    d->maxbits = (int64_t)size * 8 - 15;
}

static void ref_adapt(uint16_t *cdf, uint32_t n, uint32_t sym)
{
    uint32_t rate = 3 + (cdf[n] > 15) + (cdf[n] > 31) +
                    (flog2_u32(n) < 2 ? (uint32_t)flog2_u32(n) : 2);
    uint32_t tmp = 0;
    uint32_t i;
    for (i = 0; i + 1 < n; i++) {
        if (i == sym) tmp = 32768;
        if (tmp < cdf[i])
            cdf[i] = (uint16_t)(cdf[i] - ((cdf[i] - tmp) >> rate));
        else
            cdf[i] = (uint16_t)(cdf[i] + ((tmp - cdf[i]) >> rate));
    }
    if (cdf[n] < 32) cdf[n]++;
}

static int ref_read_symbol(ref_dec *d, uint16_t *cdf, uint32_t n,
                           uint32_t *out)
{
    uint32_t cur = d->range;
    uint32_t sym = 0;
    for (;;) {
        uint32_t prev = cur;
        uint32_t f = 32768u - cdf[sym];
        cur = (((d->range >> 8) * (f >> 6)) >> 1) + 4u * (n - sym - 1);
        if (d->value >= cur) {
            d->range = prev - cur;
            d->value -= cur;
            break;
        }
        sym++;
        if (sym >= n) return 1;
    }
    {
        int bits = 15 - flog2_u32(d->range);
        int nb = bits;
        uint32_t newdata;
        if (nb > d->maxbits) nb = d->maxbits > 0 ? (int)d->maxbits : 0;
        d->range <<= bits;
        newdata = ref_bits(d, nb);
        d->value = (newdata << (bits - nb)) ^
                   (((d->value + 1) << bits) - 1);
        d->maxbits -= bits;
    }
    ref_adapt(cdf, n, sym);
    *out = sym;
    return 0;
}

static int ref_read_bool(ref_dec *d, uint32_t *out)
{
    uint16_t cdf[3] = { 16384, 32768, 0 };
    return ref_read_symbol(d, cdf, 2, out);
}

/* ------------------------------------------------------------------ */
/* Independent libaom reference encoder/decoder                       */
/*                                                                    */
/* Transcribed from libaom revision                                    */
/* 04fc2a69e977441fc09d7fed0123197813e547bd:                             */
/* aom_dsp/entenc.h, aom_dsp/entenc.c and aom_dsp/entdec.c.               */
/*   od_ec_enc_reset / od_ec_enc_normalize_state / od_ec_enc_flush /  */
/*   write_enc_data_to_out_buf / propagate_carry_bwd /                */
/*   od_ec_encode_cdf_q15_state / od_ec_enc_done, and                 */
/*   od_ec_dec_init / od_ec_dec_refill / od_ec_dec_normalize /        */
/*   od_ec_decode_cdf_q15.                                            */
/* libaom takes the inverse CDF; cdf_inv = 32768 - cumulative_cdf.    */
/*                                                                    */
/* Copyright (c) 2001-2016, Alliance for Open Media. All rights reserved. */
/* BSD 2-Clause License: assets/spec/av1-conformance/LICENSE.           */
/* Alliance for Open Media Patent License 1.0: PATENTS.                */
/* ------------------------------------------------------------------ */

typedef struct {
    uint8_t *buf;
    uint64_t cap;
    uint32_t offs;
    uint64_t low;
    uint32_t rng;
    int cnt;
} ref_enc;

typedef struct {
    const uint8_t *buf;
    uint64_t size;
    uint64_t bptr;
    uint32_t dif;
    uint32_t rng;
    int cnt;
} ref_win_dec;

static void ref_carry_bwd(uint8_t *buf, uint32_t offs)
{
    uint16_t sum, carry = 1;
    do {
        sum = (uint16_t)buf[offs] + 1;
        buf[offs--] = (uint8_t)sum;
        carry = sum >> 8;
    } while (carry);
}

/* od_ec_enc_flush() / write_enc_data_to_out_buf().  libaom stores eight
 * bytes and reports only num_bytes_ready; writing the ready prefix is
 * equivalent for the returned byte stream. */
static uint64_t ref_enc_flush(ref_enc *e, uint64_t low, int c, int s)
{
    uint32_t offs = e->offs;
    uint8_t nb = (uint8_t)((s >> 3) + 1);
    uint64_t output, mask, carry;
    uint32_t i;
    c += 24 - (int)(nb << 3);
    output = low >> c;
    low &= ((uint64_t)1 << c) - 1;
    mask = (uint64_t)1 << (nb << 3);
    carry = output & mask;
    mask -= 1;
    output &= mask;
    for (i = 0; i < nb; i++)
        e->buf[offs + i] = (uint8_t)(output >> ((nb - 1 - i) << 3));
    if (carry) ref_carry_bwd(e->buf, offs - 1);
    e->offs = offs + nb;
    return low;
}

static void ref_enc_reset(ref_enc *e, uint8_t *buf, uint64_t cap)
{
    e->buf = buf;
    e->cap = cap;
    e->offs = 0;
    e->low = 0;
    e->rng = 0x8000;
    e->cnt = -9;
}

/* od_ec_enc_normalize_state(). */
static void ref_enc_norm(ref_enc *e, uint64_t low, unsigned rng)
{
    int d = 15 ^ flog2_u32(rng);
    int s = e->cnt + d;
    if (s >= 40) {
        low = ref_enc_flush(e, low, e->cnt, s);
        s = (s & 7) - 8;
    }
    e->low = low << d;
    e->rng = rng << d;
    e->cnt = s;
}

/* od_ec_encode_cdf_q15_state() on a forward cumulative CDF. */
static void ref_enc_symbol(ref_enc *e, const uint16_t *cdf, uint32_t n,
                           uint32_t s)
{
    unsigned r = e->rng;
    uint32_t N = n - 1;
    unsigned fl = 32768u - cdf[s - (s > 0)];
    unsigned fh = 32768u - cdf[s];
    unsigned r8 = r >> 8;
    unsigned pu = r8 * (fl >> 6) >> 1;
    unsigned pv = r8 * (fh >> 6) >> 1;
    unsigned rk = r - 4 * (N - s);
    unsigned um = (s > 0 && fl < 32768) ? pu + 4 : rk;
    ref_enc_norm(e, e->low + (rk - um), um - pv);
}

/* od_ec_enc_done(). */
static uint64_t ref_enc_done(ref_enc *e)
{
    uint64_t l = e->low, m = 0x3FFF;
    uint64_t ee = ((l + m) & ~m) | (m + 1);
    int c = e->cnt;
    int s = 10 + c;
    uint32_t offs = e->offs;
    if (s > 0) {
        uint64_t nn = ((uint64_t)1 << (c + 16)) - 1;
        do {
            uint16_t val = (uint16_t)(ee >> (c + 16));
            e->buf[offs] = (uint8_t)(val & 0xFF);
            if (val & 0x0100) ref_carry_bwd(e->buf, offs - 1);
            offs++;
            ee &= nn;
            s -= 8;
            c -= 8;
            nn >>= 8;
        } while (s > 0);
    }
    return offs;
}

/* od_ec_dec_refill().  libaom's 16384-bit sentinel is unnecessary here:
 * once bptr reaches size no further byte is loaded either way. */
static void ref_win_refill(ref_win_dec *d)
{
    uint32_t dif = d->dif;
    int cnt = d->cnt;
    uint64_t bptr = d->bptr;
    int s = 32 - 9 - (cnt + 15);
    for (; s >= 0 && bptr < d->size; s -= 8, bptr++) {
        dif ^= (uint32_t)d->buf[bptr] << s;
        cnt += 8;
    }
    d->dif = dif;
    d->cnt = cnt;
    d->bptr = bptr;
}

/* od_ec_dec_init(). */
static void ref_win_init(ref_win_dec *d, const uint8_t *buf, uint64_t size)
{
    d->buf = buf;
    d->size = size;
    d->bptr = 0;
    d->dif = (1u << 31) - 1;
    d->rng = 0x8000;
    d->cnt = -15;
    ref_win_refill(d);
}

/* od_ec_dec_normalize(). */
static void ref_win_norm(ref_win_dec *d, uint32_t dif, unsigned rng)
{
    int dd = 15 - flog2_u32(rng);
    d->cnt -= dd;
    d->dif = ((dif + 1) << dd) - 1;
    d->rng = rng << dd;
    if (d->cnt < 0) ref_win_refill(d);
}

/* od_ec_decode_cdf_q15() on a forward cumulative CDF. */
static uint32_t ref_win_symbol(ref_win_dec *d, uint16_t *cdf, uint32_t n)
{
    uint32_t dif = d->dif, r = d->rng;
    uint32_t c = dif >> 16;
    uint32_t N = n - 1;
    uint32_t u = 0, v;
    int ret = -1;
    v = r;
    do {
        u = v;
        v = ((r >> 8) * ((32768u - cdf[++ret]) >> 6)) >> 1;
        v += 4 * (N - ret);
    } while (c < v);
    r = u - v;
    dif -= v << 16;
    ref_win_norm(d, dif, r);
    return (uint32_t)ret;
}

/* ------------------------------------------------------------------ */
/* Helpers                                                            */
/* ------------------------------------------------------------------ */

static void uniform(uint16_t *cdf, uint32_t n)
{
    uint32_t i;
    for (i = 0; i < n; i++) cdf[i] = (uint16_t)(((i + 1) * 32768u) / n);
    cdf[n] = 0;
}

static int encode_symbols(uint16_t *cdf, uint32_t n, const uint32_t *syms,
                          size_t len, uint8_t *buf, size_t cap, uint64_t *size)
{
    coder_state enc;
    size_t i;
    int r = av1_ec_enc_init(&enc, buf, cap);
    if (r) return r;
    for (i = 0; i < len; i++) {
        r = av1_ec_write_symbol(&enc, cdf, n, syms[i], 1);
        if (r) return r;
    }
    return av1_ec_enc_finish(&enc, size);
}

static int encode_bools(const uint32_t *bits, size_t len, uint8_t *buf,
                        size_t cap, uint64_t *size)
{
    coder_state enc;
    size_t i;
    int r = av1_ec_enc_init(&enc, buf, cap);
    if (r) return r;
    for (i = 0; i < len; i++) {
        r = av1_ec_write_bool(&enc, bits[i]);
        if (r) return r;
    }
    return av1_ec_enc_finish(&enc, size);
}

static int check_decode_pair(const uint8_t *buf, uint64_t size,
                             const uint16_t *cdf, uint32_t n,
                             const uint32_t *syms, size_t len)
{
    coder_state dec;
    ref_dec rd;
    uint16_t acdf[MAX_SYMBOLS + 1], rcdf[MAX_SYMBOLS + 1];
    size_t i;

    memcpy(acdf, cdf, (n + 1) * sizeof(uint16_t));
    memcpy(rcdf, cdf, (n + 1) * sizeof(uint16_t));
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    ref_init(&rd, buf, size);
    for (i = 0; i < len; i++) {
        uint32_t a = 0xFFFFFFFFu, b = 0xFFFFFFFFu;
        if (av1_ec_read_symbol(&dec, acdf, n, 1, &a)) {
            printf("asm decode failed at %zu/%zu\n", i, len);
            return 1;
        }
        if (ref_read_symbol(&rd, rcdf, n, &b)) {
            printf("ref decode failed at %zu/%zu\n", i, len);
            return 1;
        }
        if (a != b || a != syms[i]) {
            printf("symbol mismatch at %zu: asm=%u ref=%u want=%u\n",
                   i, a, b, syms[i]);
            return 1;
        }
    }
    if (memcmp(acdf, rcdf, (n + 1) * sizeof(uint16_t)) != 0) {
        printf("cdf divergence for n=%u\n", n);
        return 1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Tests                                                              */
/* ------------------------------------------------------------------ */

static void random_cdf(uint16_t *cdf, uint32_t n)
{
    uint32_t i;
    cdf[0] = (uint16_t)(1 + rnd() % 32767);
    for (i = 1; i + 1 < n; i++) {
        uint32_t lo = cdf[i - 1];
        if (lo >= 32768)
            cdf[i] = 32768;
        else
            cdf[i] = (uint16_t)(lo + rnd() % (32768 - lo));
    }
    cdf[n - 1] = 32768;
    cdf[n] = 0;
}

/* Decode buf with the libaom window decoder and check every symbol and the
 * adapted CDF.  This is the conformance gate for the assembly encoder. */
static int check_libaom_decodes(const uint8_t *buf, uint64_t size,
                                const uint16_t *init_cdf, uint32_t n,
                                const uint16_t *final_cdf,
                                const uint32_t *syms, size_t len)
{
    ref_win_dec rd;
    uint16_t cdf[MAX_SYMBOLS + 1];
    size_t i;

    memcpy(cdf, init_cdf, (n + 1) * sizeof(uint16_t));
    ref_win_init(&rd, buf, size);
    for (i = 0; i < len; i++) {
        uint32_t s = ref_win_symbol(&rd, cdf, n);
        if (s != syms[i]) {
            printf("libaom decoder mismatch at %zu: got=%u want=%u\n",
                   i, s, syms[i]);
            return 1;
        }
        ref_adapt(cdf, n, s);
    }
    if (memcmp(cdf, final_cdf, (n + 1) * sizeof(uint16_t)) != 0) {
        printf("libaom decoder cdf divergence n=%u\n", n);
        return 1;
    }
    return 0;
}

/* Encode with the libaom reference encoder, then decode with the assembly
 * decoder.  This is the conformance gate for the assembly decoder,
 * including od_ec_enc_done's minimal end-of-stream. */
static int check_asm_decodes_libaom(const uint16_t *init_cdf, uint32_t n,
                                    const uint32_t *syms, size_t len)
{
    uint8_t buf[4096];
    ref_enc re;
    uint16_t ecdf[MAX_SYMBOLS + 1], dcdf[MAX_SYMBOLS + 1];
    uint64_t size;
    coder_state dec;
    size_t i;

    memcpy(ecdf, init_cdf, (n + 1) * sizeof(uint16_t));
    ref_enc_reset(&re, buf, sizeof buf);
    for (i = 0; i < len; i++) {
        ref_enc_symbol(&re, ecdf, n, syms[i]);
        ref_adapt(ecdf, n, syms[i]);
    }
    size = ref_enc_done(&re);
    if (size > sizeof buf) return 1;

    memcpy(dcdf, init_cdf, (n + 1) * sizeof(uint16_t));
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    for (i = 0; i < len; i++) {
        uint32_t s = 0xFFFFFFFFu;
        int r = av1_ec_read_symbol(&dec, dcdf, n, 1, &s);
        if (r) {
            printf("asm decode of libaom stream failed at %zu/%zu: %d\n",
                   i, len, r);
            return 1;
        }
        if (s != syms[i]) {
            printf("asm decoder mismatch at %zu: got=%u want=%u\n",
                   i, s, syms[i]);
            return 1;
        }
    }
    if (memcmp(dcdf, ecdf, (n + 1) * sizeof(uint16_t)) != 0) {
        printf("asm decoder cdf divergence n=%u\n", n);
        return 1;
    }
    return 0;
}

static int test_libaom_decodes_asm(void)
{
    static const uint32_t ns[] = { 2, 3, 4, 5, 6, 8, 11, 16 };
    uint32_t syms[MAX_SEQ];
    uint8_t buf[4096];
    uint32_t ni, trial, i;
    for (ni = 0; ni < sizeof ns / sizeof ns[0]; ni++) {
        uint32_t n = ns[ni];
        for (trial = 0; trial < 10; trial++) {
            uint16_t init[MAX_SYMBOLS + 1], final[MAX_SYMBOLS + 1];
            uint64_t size = 0;
            size_t len = 32 + (rnd() % (MAX_SEQ - 31));
            random_cdf(init, n);
            memcpy(final, init, (n + 1) * sizeof(uint16_t));
            for (i = 0; i < len; i++) syms[i] = rnd() % n;
            if (encode_symbols(final, n, syms, len, buf, sizeof buf,
                               &size)) {
                printf("asm encode failed n=%u trial=%u\n", n, trial);
                return 1;
            }
            if (check_libaom_decodes(buf, size, init, n, final, syms, len))
                return 1;
        }
    }
    return 0;
}

static int test_asm_decodes_libaom(void)
{
    static const uint32_t ns[] = { 2, 3, 4, 5, 6, 8, 11, 16 };
    static const uint16_t s2a[3] = { 1, 32768, 0 };
    static const uint16_t s2b[3] = { 32767, 32768, 0 };
    static const uint16_t s16[17] = {
        1, 2, 4, 8, 16, 32, 64, 128,
        256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 0
    };
    static const uint32_t known[24] = {
        1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1
    };
    uint32_t syms[MAX_SEQ];
    uint32_t ni, trial, i;
    for (ni = 0; ni < sizeof ns / sizeof ns[0]; ni++) {
        uint32_t n = ns[ni];
        for (trial = 0; trial < 10; trial++) {
            uint16_t cdf[MAX_SYMBOLS + 1];
            size_t len = 32 + (rnd() % (MAX_SEQ - 31));
            random_cdf(cdf, n);
            for (i = 0; i < len; i++) syms[i] = rnd() % n;
            if (check_asm_decodes_libaom(cdf, n, syms, len)) return 1;
        }
    }
    if (check_asm_decodes_libaom(s2a, 2, known, 24)) return 1;
    if (check_asm_decodes_libaom(s2b, 2, known, 24)) return 1;
    if (check_asm_decodes_libaom(s16, 16, known, 24)) return 1;
    return 0;
}

/* A stream produced by the libaom reference encoder (od_ec_enc_done)
 * whose final symbol used the one-filled end-of-window bits.  The old
 * read_bits-based decoder returned symbol 2 instead of 8 at index 11. */
static int test_libaom_stream(void)
{
    static const uint16_t cdf0[14] = {
        1104, 17671, 32037, 32500, 32697, 32755, 32763,
        32765, 32766, 32766, 32766, 32766, 32768, 0
    };
    static const uint32_t syms[12] = {
        3, 10, 0, 4, 11, 0, 11, 0, 4, 8, 2, 8
    };
    static const uint8_t bytes[11] = {
        0xfd, 0xb7, 0xd0, 0x7d, 0xcf, 0xf8, 0x38, 0xea, 0xc8, 0xe2, 0x18
    };
    coder_state dec;
    uint16_t cdf[14];
    uint32_t i;

    memcpy(cdf, cdf0, sizeof cdf0);
    if (av1_ec_dec_init(&dec, bytes, sizeof bytes)) return 1;
    for (i = 0; i < 12; i++) {
        uint32_t s = 0xFFFFFFFFu;
        if (av1_ec_read_symbol(&dec, cdf, 13, 1, &s)) {
            printf("libaom stream decode failed at %u\n", i);
            return 1;
        }
        if (s != syms[i]) {
            printf("libaom stream symbol %u: got=%u want=%u\n",
                   i, s, syms[i]);
            return 1;
        }
    }
    return 0;
}

static int test_uniform(void)
{
    uint32_t n, i;
    for (n = 2; n <= MAX_SYMBOLS; n++) {
        uint16_t a[MAX_SYMBOLS + 1], b[MAX_SYMBOLS + 1];
        memset(a, 0xA5, sizeof a);
        memset(b, 0, sizeof b);
        if (av1_cdf_uniform(a, n)) return 1;
        uniform(b, n);
        if (memcmp(a, b, (n + 1) * sizeof(uint16_t)) != 0) {
            printf("uniform mismatch n=%u\n", n);
            return 1;
        }
        if (a[n] != 0 || a[n - 1] != 32768) return 1;
        for (i = 1; i < n; i++)
            if (a[i] <= a[i - 1]) return 1;
    }
    {
        uint16_t a[MAX_SYMBOLS + 1];
        if (av1_cdf_uniform(a, 1) == 0) return 1;
        if (av1_cdf_uniform(a, MAX_SYMBOLS + 1) == 0) return 1;
        if (av1_cdf_uniform(NULL, 2) == 0) return 1;
    }
    return 0;
}

static int test_adaptation(void)
{
    uint32_t n, t;
    for (n = 2; n <= MAX_SYMBOLS; n++) {
        uint16_t a[MAX_SYMBOLS + 1], b[MAX_SYMBOLS + 1];
        uniform(a, n);
        uniform(b, n);
        for (t = 0; t < 200; t++) {
            uint32_t sym = rnd() % n;
            if (av1_cdf_adapt(a, n, sym)) return 1;
            ref_adapt(b, n, sym);
            if (memcmp(a, b, (n + 1) * sizeof(uint16_t)) != 0) {
                printf("adapt mismatch n=%u t=%u\n", n, t);
                return 1;
            }
        }
        if (a[n] != 32) return 1;
        if (av1_cdf_reset_counter(a, n)) return 1;
        if (a[n] != 0 || memcmp(a, b, n * sizeof(uint16_t)) != 0) return 1;
        b[n] = 0;
        for (t = 0; t < 40; t++) {
            uint32_t sym = rnd() % n;
            if (av1_cdf_adapt(a, n, sym)) return 1;
            ref_adapt(b, n, sym);
            if (memcmp(a, b, (n + 1) * sizeof(uint16_t)) != 0) return 1;
        }
        if (av1_cdf_adapt(a, n, n) == 0) return 1;
        a[n] = 33;
        if (av1_cdf_adapt(a, n, 0) == 0) return 1;
    }
    return 0;
}

static int test_exhaustive_bools(void)
{
    uint32_t bits[12], len, mask;
    uint8_t buf[64];
    for (len = 1; len <= 11; len++) {
        for (mask = 0; mask < (1u << len); mask++) {
            uint64_t size = 0;
            coder_state dec;
            uint32_t i, got;
            for (i = 0; i < len; i++)
                bits[i] = (mask >> (len - 1 - i)) & 1;
            if (encode_bools(bits, len, buf, sizeof buf, &size)) return 1;
            if (av1_ec_dec_init(&dec, buf, size)) return 1;
            for (i = 0; i < len; i++) {
                if (av1_ec_read_bool(&dec, &got)) return 1;
                if (got != bits[i]) {
                    printf("bool mismatch len=%u mask=%u i=%u\n",
                           len, mask, i);
                    return 1;
                }
            }
            {
                ref_dec rd;
                ref_init(&rd, buf, size);
                for (i = 0; i < len; i++) {
                    if (ref_read_bool(&rd, &got)) return 1;
                    if (got != bits[i]) {
                        printf("ref bool mismatch len=%u mask=%u i=%u\n",
                               len, mask, i);
                        return 1;
                    }
                }
            }
        }
    }
    return 0;
}

static int test_symbol_sequences(void)
{
    static const uint32_t ns[] = { 2, 3, 4, 5, 6, 8, 11, 16 };
    uint32_t syms[MAX_SEQ];
    uint8_t buf[4096];
    uint32_t ni, trial, i;
    for (ni = 0; ni < sizeof ns / sizeof ns[0]; ni++) {
        uint32_t n = ns[ni];
        for (trial = 0; trial < 8; trial++) {
            uint16_t cdf[MAX_SYMBOLS + 1];
            uint64_t size = 0;
            size_t len = 32 + (rnd() % (MAX_SEQ - 31));
            uniform(cdf, n);
            for (i = 0; i < len; i++) syms[i] = rnd() % n;
            if (encode_symbols(cdf, n, syms, len, buf, sizeof buf, &size))
                return 1;
            uniform(cdf, n);
            if (check_decode_pair(buf, size, cdf, n, syms, len)) return 1;
        }
    }
    return 0;
}

static int test_skewed(void)
{
    static const uint16_t s2a[3] = { 1, 32768, 0 };
    static const uint16_t s2b[3] = { 32767, 32768, 0 };
    static const uint16_t s2c[3] = { 32768, 32768, 0 };
    static const uint16_t s4[5] = { 1, 100, 32767, 32768, 0 };
    static const uint16_t s3min[4] = { 10922, 32768, 32768, 0 };
    static const uint16_t s16[17] = {
        1, 2, 4, 8, 16, 32, 64, 128,
        256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 0
    };
    struct {
        const uint16_t *cdf;
        uint32_t n;
    } cases[] = {
        { s2a, 2 }, { s2b, 2 }, { s2c, 2 }, { s3min, 3 },
        { s4, 4 }, { s16, 16 }
    };
    uint32_t syms[MAX_SEQ];
    uint8_t buf[4096];
    uint32_t ci, i, trial;
    for (ci = 0; ci < sizeof cases / sizeof cases[0]; ci++) {
        uint32_t n = cases[ci].n;
        for (trial = 0; trial < 16; trial++) {
            uint16_t enc_cdf[MAX_SYMBOLS + 1];
            uint64_t size = 0;
            size_t len = 200;
            memcpy(enc_cdf, cases[ci].cdf, (n + 1) * sizeof(uint16_t));
            for (i = 0; i < len; i++) syms[i] = rnd() % n;
            if (encode_symbols(enc_cdf, n, syms, len, buf, sizeof buf,
                               &size)) {
                printf("skew encode failed case=%u trial=%u\n", ci, trial);
                return 1;
            }
            if (check_decode_pair(buf, size, cases[ci].cdf, n, syms, len))
                return 1;
        }
    }
    return 0;
}

static int test_bit_cdf(void)
{
    uint16_t init_cdf[3] = { 10000, 32768, 0 };
    uint16_t enc_cdf[3], dec_cdf[3], ref_cdf[3];
    uint32_t bits[256], i, a, b;
    uint8_t buf[1024];
    uint64_t size = 0;
    coder_state enc, dec;
    ref_dec rd;

    memcpy(enc_cdf, init_cdf, sizeof init_cdf);
    memcpy(dec_cdf, init_cdf, sizeof init_cdf);
    memcpy(ref_cdf, init_cdf, sizeof init_cdf);
    for (i = 0; i < 256; i++) bits[i] = rnd() & 1;
    if (av1_ec_enc_init(&enc, buf, sizeof buf)) return 1;
    for (i = 0; i < 256; i++)
        if (av1_ec_write_bit(&enc, enc_cdf, bits[i])) return 1;
    if (av1_ec_enc_finish(&enc, &size)) return 1;
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    ref_init(&rd, buf, size);
    for (i = 0; i < 256; i++) {
        if (av1_ec_read_bit(&dec, dec_cdf, &a)) return 1;
        if (ref_read_symbol(&rd, ref_cdf, 2, &b)) return 1;
        if (a != b || a != bits[i]) {
            printf("bit-cdf mismatch at %u\n", i);
            return 1;
        }
    }
    if (memcmp(dec_cdf, ref_cdf, sizeof dec_cdf) != 0) return 1;
    if (av1_ec_read_bit(&dec, NULL, &a) == 0) return 1;
    if (av1_ec_write_bit(&enc, NULL, 0) == 0) return 1;
    return 0;
}

static int test_no_update(void)
{
    uint16_t cdf[MAX_SYMBOLS + 1], fixed[MAX_SYMBOLS + 1];
    uint32_t syms[64];
    uint8_t buf[512];
    uint64_t size = 0;
    coder_state enc, dec;
    uint32_t i, got;
    uint32_t n = 4;

    uniform(cdf, n);
    memcpy(fixed, cdf, (n + 1) * sizeof(uint16_t));
    if (av1_ec_enc_init(&enc, buf, sizeof buf)) return 1;
    for (i = 0; i < 64; i++) {
        syms[i] = rnd() % n;
        memcpy(cdf, fixed, (n + 1) * sizeof(uint16_t));
        if (av1_ec_write_symbol(&enc, cdf, n, syms[i], 1)) return 1;
    }
    if (av1_ec_enc_finish(&enc, &size)) return 1;
    /* The encoder's update = 0 path writes the same bytes and leaves the
       row untouched. */
    {
        uint8_t buf2[512];
        uint64_t size2 = 0;
        memcpy(cdf, fixed, (n + 1) * sizeof(uint16_t));
        if (av1_ec_enc_init(&enc, buf2, sizeof buf2)) return 1;
        for (i = 0; i < 64; i++)
            if (av1_ec_write_symbol(&enc, cdf, n, syms[i], 0)) return 1;
        if (av1_ec_enc_finish(&enc, &size2)) return 1;
        if (size2 != size || memcmp(buf, buf2, size)) return 1;
        if (memcmp(cdf, fixed, (n + 1) * sizeof(uint16_t)) != 0) return 1;
    }
    memcpy(cdf, fixed, (n + 1) * sizeof(uint16_t));
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    for (i = 0; i < 64; i++) {
        if (av1_ec_read_symbol(&dec, cdf, n, 0, &got)) return 1;
        if (got != syms[i]) {
            printf("no-update mismatch at %u\n", i);
            return 1;
        }
    }
    if (memcmp(cdf, fixed, (n + 1) * sizeof(uint16_t)) != 0) return 1;
    return 0;
}

static int test_reset(void)
{
    uint16_t cdf[MAX_SYMBOLS + 1], fresh[MAX_SYMBOLS + 1];
    uint32_t syms[128];
    uint8_t buf[1024];
    uint64_t size = 0;
    coder_state dec;
    uint32_t i, got;
    uint32_t n = 5;

    uniform(cdf, n);
    memcpy(fresh, cdf, (n + 1) * sizeof(uint16_t));
    for (i = 0; i < 128; i++) syms[i] = rnd() % n;
    if (encode_symbols(cdf, n, syms, 128, buf, sizeof buf, &size)) return 1;
    memcpy(cdf, fresh, (n + 1) * sizeof(uint16_t));
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    for (i = 0; i < 128; i++) {
        if (av1_ec_read_symbol(&dec, cdf, n, 1, &got)) return 1;
        if (got != syms[i]) return 1;
    }
    if (av1_cdf_uniform(cdf, n)) return 1;
    if (memcmp(cdf, fresh, (n + 1) * sizeof(uint16_t)) != 0) return 1;
    if (av1_ec_dec_init(&dec, buf, size)) return 1;
    for (i = 0; i < 128; i++) {
        if (av1_ec_read_symbol(&dec, cdf, n, 1, &got)) return 1;
        if (got != syms[i]) {
            printf("reset decode mismatch at %u\n", i);
            return 1;
        }
    }
    return 0;
}

static int test_truncation(void)
{
    uint32_t bits[MAX_SEQ];
    uint8_t buf[2048], big[4096];
    uint64_t size = 0;
    coder_state dec;
    uint32_t i, got;
    int r;

    for (i = 0; i < MAX_SEQ; i++) bits[i] = rnd() & 1;
    if (encode_bools(bits, MAX_SEQ, buf, sizeof buf, &size)) return 1;
    if (size < 5) return 1;

    if (av1_ec_dec_init(&dec, buf, size - 3)) return 1;
    r = 0;
    for (i = 0; i < MAX_SEQ; i++) {
        r = av1_ec_read_bool(&dec, &got);
        if (r) break;
    }
    if (r != EC_TRUNCATED) {
        printf("truncated decode returned %d\n", r);
        return 1;
    }

    if (av1_ec_dec_init(&dec, buf, 1)) return 1;
    for (i = 0; i < MAX_SEQ; i++) {
        r = av1_ec_read_bool(&dec, &got);
        if (r) break;
    }
    if (r != EC_TRUNCATED) return 1;

    if (av1_ec_dec_init(&dec, buf, 0) == 0) return 1;
    if (av1_ec_dec_init(NULL, buf, 4) == 0) return 1;
    if (av1_ec_dec_init(&dec, NULL, 4) == 0) return 1;

    memset(big, 0, sizeof big);
    memcpy(big, buf, size);
    if (av1_ec_dec_init(&dec, big, sizeof big)) return 1;
    for (i = 0; i < MAX_SEQ; i++) {
        if (av1_ec_read_bool(&dec, &got)) return 1;
        if (got != bits[i]) {
            printf("padded decode mismatch at %u\n", i);
            return 1;
        }
    }
    return 0;
}

static int test_invalid(void)
{
    uint16_t cdf[MAX_SYMBOLS + 2];
    coder_state dec, enc;
    uint8_t buf[64];
    uint64_t size = 0;
    uint32_t out;

    memset(buf, 0, sizeof buf);
    if (av1_ec_dec_init(&dec, buf, sizeof buf)) return 1;
    if (av1_ec_read_symbol(&dec, cdf, 1, 1, &out) == 0) return 1;
    if (av1_ec_read_symbol(&dec, cdf, 17, 1, &out) == 0) return 1;
    if (av1_ec_read_symbol(NULL, cdf, 2, 1, &out) == 0) return 1;
    if (av1_ec_read_symbol(&dec, cdf, 2, 1, NULL) == 0) return 1;

    uniform(cdf, 4);
    cdf[3] = 30000;
    if (av1_ec_read_symbol(&dec, cdf, 4, 1, &out) == 0) return 1;
    uniform(cdf, 4);
    cdf[1] = 1;
    if (av1_ec_read_symbol(&dec, cdf, 4, 1, &out) == 0) return 1;
    uniform(cdf, 4);
    cdf[0] = 0;
    if (av1_ec_read_symbol(&dec, cdf, 4, 1, &out) == 0) return 1;
    uniform(cdf, 4);
    cdf[4] = 33;
    if (av1_ec_read_symbol(&dec, cdf, 4, 1, &out) == 0) return 1;

    uniform(cdf, 4);
    if (av1_ec_enc_init(&enc, buf, 1)) return 1;
    if (av1_ec_write_bool(&enc, 2) == 0) return 1;
    if (av1_ec_enc_init(&enc, buf, 1)) return 1;
    {
        int orc = 0, k;
        for (k = 0; k < 64; k++) {
            orc = av1_ec_write_bool(&enc, 1);
            if (orc) break;
        }
        if (orc != EC_OVERFLOW) return 1;
    }
    if (av1_ec_write_bool(&enc, 1) != EC_OVERFLOW) return 1;
    if (av1_ec_enc_finish(&enc, &size) != EC_OVERFLOW) return 1;
    if (av1_ec_enc_init(NULL, buf, 8) == 0) return 1;
    if (av1_ec_enc_init(&enc, NULL, 8) == 0) return 1;
    if (av1_ec_enc_init(&enc, buf, 0) == 0) return 1;

    uniform(cdf, 4);
    if (av1_ec_enc_init(&enc, buf, sizeof buf)) return 1;
    if (av1_ec_write_symbol(&enc, cdf, 4, 4, 1) == 0) return 1;
    if (av1_ec_write_symbol(&enc, cdf, 1, 0, 1) == 0) return 1;
    if (av1_ec_write_symbol(&enc, cdf, 17, 0, 1) == 0) return 1;
    if (av1_ec_write_symbol(&enc, NULL, 4, 0, 1) == 0) return 1;

    return 0;
}

int main(void)
{
#define RUN(fn) do { if (fn()) { printf("FAIL %s\n", #fn); return 1; } } while (0)
    RUN(test_uniform);
    RUN(test_adaptation);
    RUN(test_libaom_decodes_asm);
    RUN(test_asm_decodes_libaom);
    RUN(test_libaom_stream);
    RUN(test_exhaustive_bools);
    RUN(test_symbol_sequences);
    RUN(test_skewed);
    RUN(test_bit_cdf);
    RUN(test_no_update);
    RUN(test_reset);
    RUN(test_truncation);
    RUN(test_invalid);
#undef RUN
    puts("av1_entropy_test: passed");
    return 0;
}

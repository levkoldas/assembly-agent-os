/* opus_celt_test.c - host tests for lib/media/opus_celt.asm (CELT decoder,
 * shared band coding) and lib/media/opus_celt_enc.asm (CELT encoder).
 *
 * Independent reference: the host libopus (public API, -lopus).  Every
 * frame produced by the assembly encoder is wrapped in a code-0 Opus
 * packet (RFC 6716 section 3.1: TOC config 28..31 = CELT-only fullband
 * 2.5/5/10/20 ms, stereo flag) and decoded by both the assembly decoder and
 * opus_decode_float.  Checks:
 *   1. Encoder conformance: for mono/stereo, all four frame sizes and five
 *      bit rates, the final range of the assembly decoder and libopus'
 *      OPUS_GET_FINAL_RANGE both equal the encoder's final range on every
 *      frame (the range coder state after the last symbol depends on every
 *      decoded symbol, so equality means both decoders parsed exactly the
 *      symbols the encoder wrote).
 *   2. Decoder agreement: assembly vs libopus PCM >= 60 dB SNR (both are
 *      float CELT decoders that differ only in rounding; measured about
 *      85 dB against host libopus 1.6.1).
 *   3. Coding quality: decoded vs input SNR (120-sample codec delay) above
 *      per-configuration floors 3 dB below the values measured when the
 *      test was written (mono 20 ms: 11.0/14.8/16.2/21.7/23.5 dB at
 *      24/48/64/128/256 kb/s).  The encoder uses fixed allocation analysis
 *      (trim 5, no dynalloc), so these are regression bounds, not
 *      perceptual claims; the input's -24 dB white noise caps the
 *      waveform SNR near 23.5 dB at the band-cap limited high rates.
 *   4. Truncated packets and random payloads: identical final range and
 *      return value to libopus, finite output, decoder vs libopus SNR.
 *   5. Packet loss concealment sequences (single losses and bursts): the
 *      following received frames keep identical final ranges, output stays
 *      finite and close to libopus' classic PLC.
 *   6. API contract: argument errors, accumulate mode, the exported
 *      celt_window120 against the closed-form Vorbis power window.
 */
#include <math.h>
#include <opus/opus.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PI 3.14159265358979323846

/* Record layout from lib/media/opus_celt.inc. */
enum {
    CELT_DEC_CHANNELS = 0,
    CELT_DEC_STREAM_CHANNELS = 4,
    CELT_DEC_START = 8,
    CELT_DEC_END = 12,
    CELT_DEC_DISABLE_INV = 16,
    CELT_DEC_RNG = 20,
    CELT_DEC_SIZE = 60096,
    CELT_ENC_RNG = 4,
    CELT_ENC_SIZE = 38080,
};

typedef struct {
    uint8_t *buf;
    uint32_t storage, end_offs, end_window;
    int32_t nend_bits, nbits_total;
    uint32_t offs, rng, val, ext;
    int32_t rem, error;
} ec_t;

extern int celt_decoder_init(void *st, int channels);
extern void celt_decoder_reset(void *st);
extern int celt_decode(void *st, const uint8_t *data, int len, float *pcm,
                       int frame_size, ec_t *ec, uint32_t accum);
extern int celt_encoder_init(void *st, int channels);
extern void celt_encoder_reset(void *st);
extern int celt_encode(void *st, const float *pcm, int frame_size,
                       uint8_t *dst, int nb_bytes, ec_t *ec);
extern void ec_enc_init(ec_t *, uint8_t *, uint32_t);
extern const float celt_window120[120];

static int failures;

#define CHECK(cond, ...)                                                   \
    do {                                                                   \
        if (!(cond)) {                                                     \
            failures++;                                                    \
            if (failures < 40) {                                           \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);       \
                fprintf(stderr, __VA_ARGS__);                              \
                fputc('\n', stderr);                                       \
            }                                                              \
        }                                                                  \
    } while (0)

static uint32_t rnd_state = 0x12345678u;
static uint32_t rnd(void)
{
    rnd_state = rnd_state * 1664525u + 1013904223u;
    return rnd_state;
}

static double snr_db(double sig, double err)
{
    if (err <= 0) return 300.0;
    return 10.0 * log10(sig / err);
}

/* Synthetic input: three tones (channel-dependent detune and phase), a
 * slow amplitude modulation and -24 dB white noise. */
static void synth(float *x, long pos, int n, int C, uint32_t *seed)
{
    for (int i = 0; i < n; i++) {
        double t = (pos + i) / 48000.0;
        double env = 0.75 + 0.25 * sin(2 * PI * 1.3 * t);
        for (int c = 0; c < C; c++) {
            *seed = *seed * 1103515245u + 12345u;
            double noise = ((double)(*seed >> 8) / 16777216.0) * 2.0 - 1.0;
            x[i * C + c] = (float)(env * (0.3 * sin(2 * PI * 440 * t * (1 + 0.05 * c))
                                          + 0.2 * sin(2 * PI * 1500 * t + c)
                                          + 0.1 * sin(2 * PI * 5200 * t))
                                   + 0.06 * noise);
        }
    }
}

static int all_finite(const float *x, int n)
{
    for (int i = 0; i < n; i++)
        if (!isfinite(x[i])) return 0;
    return 1;
}

static uint8_t toc_for(int frame_size, int C)
{
    int cfg = 28 + (frame_size == 240) + 2 * (frame_size == 480) + 3 * (frame_size == 960);
    return (uint8_t)(cfg << 3 | (C == 2) << 2);
}

typedef struct {
    void *dec;
    OpusDecoder *ref;
    int C;
} pair_t;

static void pair_open(pair_t *p, int C)
{
    int err;
    p->C = C;
    p->dec = aligned_alloc(64, CELT_DEC_SIZE);
    CHECK(celt_decoder_init(p->dec, C) == 0, "celt_decoder_init");
    p->ref = opus_decoder_create(48000, C, &err);
    CHECK(err == OPUS_OK && p->ref, "opus_decoder_create");
}

static void pair_close(pair_t *p)
{
    free(p->dec);
    opus_decoder_destroy(p->ref);
}

/* Decode one CELT payload (or a loss when payload == NULL) with both
 * decoders.  Returns the assembly decoder's return value; *ref_ret gets
 * libopus' value. */
static int pair_decode(pair_t *p, const uint8_t *payload, int len, int frame_size,
                       float *ours, float *theirs, int *ref_ret, uint32_t *rng_ours,
                       uint32_t *rng_ref)
{
    uint8_t pkt[1276];
    int r = celt_decode(p->dec, payload, len, ours, frame_size, NULL, 0);
    if (payload) {
        pkt[0] = toc_for(frame_size, p->C);
        memcpy(pkt + 1, payload, (size_t)len);
        *ref_ret = opus_decode_float(p->ref, pkt, len + 1, theirs, frame_size, 0);
    } else {
        *ref_ret = opus_decode_float(p->ref, NULL, 0, theirs, frame_size, 0);
    }
    *rng_ours = *(uint32_t *)((uint8_t *)p->dec + CELT_DEC_RNG);
    opus_decoder_ctl(p->ref, OPUS_GET_FINAL_RANGE(rng_ref));
    return r;
}

/* 1-3: encoder conformance, decoder agreement, coding quality. */
static void test_encode_decode(void)
{
    static const int sizes[4] = {120, 240, 480, 960};
    static const int rates[5] = {24000, 48000, 64000, 128000, 256000};
    /* Input-SNR floors in dB, [C-1][frame size][rate]: the values measured
     * when the test was written minus 3 dB, rounded down.  The very low
     * floors at 2.5 ms / 7 bytes reflect 22 kb/s split over 400 frames/s,
     * where almost all bits go to band energies. */
    static const double floor_db[2][4][5] = {
        {{-4, 9, 11, 17, 20}, {5, 11, 12, 18, 20}, {6, 10, 13, 18, 20}, {8, 11, 13, 18, 20}},
        {{-5, 1, 3, 12, 17}, {0, 7, 9, 12, 18}, {1, 8, 9, 13, 18}, {2, 8, 8, 13, 18}},
    };
    for (int C = 1; C <= 2; C++) {
        for (int si = 0; si < 4; si++) {
            int fs = sizes[si];
            for (int ri = 0; ri < 5; ri++) {
                int nb = rates[ri] * fs / (8 * 48000);   /* total rate */
                if (nb < 2) nb = 2;
                if (nb > 1275) nb = 1275;
                uint8_t *enc = aligned_alloc(64, CELT_ENC_SIZE);
                CHECK(celt_encoder_init(enc, C) == 0, "celt_encoder_init");
                pair_t p;
                pair_open(&p, C);
                int frames = 48000 / fs;            /* one second */
                float *hist = calloc((size_t)(frames + 1) * fs * C, sizeof(float));
                float in[1920], o1[1920], o2[1920];
                uint8_t payload[1275];
                uint32_t seed = 99;
                int rng_ok = 0, ref_rng_ok = 0;
                double s_in = 0, e_in = 0, s_ref = 0, e_ref = 0, s_lib = 0, e_lib = 0;
                for (int f = 0; f < frames; f++) {
                    synth(in, (long)f * fs, fs, C, &seed);
                    memcpy(hist + (size_t)f * fs * C, in, sizeof(float) * fs * C);
                    int n = celt_encode(enc, in, fs, payload, nb, NULL);
                    CHECK(n == nb, "encode returned %d, want %d", n, nb);
                    if (n != nb) break;
                    uint32_t erng = *(uint32_t *)(enc + CELT_ENC_RNG), r1, r2;
                    int rr;
                    int r = pair_decode(&p, payload, nb, fs, o1, o2, &rr, &r1, &r2);
                    CHECK(r == fs && rr == fs, "decode returned %d / libopus %d", r, rr);
                    rng_ok += r1 == erng;
                    ref_rng_ok += r2 == erng;
                    CHECK(all_finite(o1, fs * C), "non-finite output");
                    for (int i = 0; i < fs * C; i++) {
                        double d = (double)o1[i] - o2[i];
                        s_ref += (double)o2[i] * o2[i];
                        e_ref += d * d;
                    }
                    if (f >= 4) {
                        for (int i = 0; i < fs * C; i++) {
                            double x = hist[(size_t)f * fs * C + i - 120 * C];
                            s_in += x * x;
                            e_in += (o1[i] - x) * (o1[i] - x);
                            s_lib += x * x;
                            e_lib += (o2[i] - x) * (o2[i] - x);
                        }
                    }
                }
                double snr_in = snr_db(s_in, e_in), snr_ref = snr_db(s_ref, e_ref);
                printf("encode C=%d %3d samples %4d bytes (%6d b/s): range ok %d/%d, libopus range ok %d/%d, "
                       "SNR vs input %.2f dB (libopus decode %.2f dB), ours vs libopus %.1f dB\n",
                       C, fs, nb, nb * 8 * 48000 / fs, rng_ok, frames, ref_rng_ok, frames, snr_in,
                       snr_db(s_lib, e_lib), snr_ref);
                CHECK(rng_ok == frames, "final range mismatch (ours) C=%d fs=%d nb=%d", C, fs, nb);
                CHECK(ref_rng_ok == frames, "final range mismatch (libopus) C=%d fs=%d nb=%d", C, fs, nb);
                CHECK(snr_ref >= 60.0, "decoder vs libopus %.1f dB C=%d fs=%d nb=%d", snr_ref, C, fs, nb);
                CHECK(snr_in >= floor_db[C - 1][si][ri], "coding SNR %.2f dB below floor %.1f (C=%d fs=%d nb=%d)",
                      snr_in, floor_db[C - 1][si][ri], C, fs, nb);
                free(hist);
                free(enc);
                pair_close(&p);
            }
        }
    }
}

/* Encoded packets of a mono and a stereo stream (20 ms, 96 kb/s). */
static int make_stream(int C, int fs, int nb, int frames, uint8_t (*out)[1275])
{
    uint8_t *enc = aligned_alloc(64, CELT_ENC_SIZE);
    float in[1920];
    uint32_t seed = 5;
    int ok = celt_encoder_init(enc, C) == 0;
    for (int f = 0; f < frames && ok; f++) {
        synth(in, (long)f * fs, fs, C, &seed);
        ok = celt_encode(enc, in, fs, out[f], nb, NULL) == nb;
    }
    free(enc);
    return ok;
}

/* 4: truncated packets and random payloads. */
static void test_truncated_and_garbage(void)
{
    static uint8_t pk[60][1275];
    float o1[1920], o2[1920];
    for (int C = 1; C <= 2; C++) {
        CHECK(make_stream(C, 960, 240, 60, pk), "make_stream");
        pair_t p;
        pair_open(&p, C);
        int same = 0, total = 0;
        double s = 0, e = 0;
        for (int f = 0; f < 60; f++) {
            int len = 2 + (int)(rnd() % 239);
            uint32_t r1, r2;
            int rr, r = pair_decode(&p, pk[f], len, 960, o1, o2, &rr, &r1, &r2);
            total++;
            same += r == rr && r1 == r2;
            CHECK(all_finite(o1, 960 * C), "non-finite output (truncated)");
            for (int i = 0; i < 960 * C; i++) {
                s += (double)o2[i] * o2[i];
                e += ((double)o1[i] - o2[i]) * ((double)o1[i] - o2[i]);
            }
        }
        printf("truncated C=%d: %d/%d frames identical return and final range, ours vs libopus %.1f dB\n",
               C, same, total, snr_db(s, e));
        CHECK(same == total, "truncated packets disagree with libopus");
        CHECK(snr_db(s, e) >= 60.0, "truncated: decoder vs libopus %.1f dB", snr_db(s, e));
        pair_close(&p);

        /* Random payloads at every frame size; each frame size gets a
         * fresh decoder pair because libopus resets on configuration
         * changes. */
        static const int sizes[4] = {120, 240, 480, 960};
        for (int si = 0; si < 4; si++) {
            pair_open(&p, C);
            same = total = 0;
            for (int f = 0; f < 50; f++) {
                uint8_t junk[1275];
                int len = 2 + (int)(rnd() % (f < 25 ? 40 : 1273));
                for (int i = 0; i < len; i++) junk[i] = (uint8_t)(rnd() >> 24);
                uint32_t r1, r2;
                int rr, r = pair_decode(&p, junk, len, sizes[si], o1, o2, &rr, &r1, &r2);
                total++;
                same += r == rr && (r < 0 || r1 == r2);
                CHECK(r == sizes[si] || r == -3, "garbage decode returned %d", r);
                if (r > 0) CHECK(all_finite(o1, sizes[si] * C), "non-finite output (garbage)");
            }
            printf("garbage C=%d %3d samples: %d/%d frames identical return and final range\n",
                   C, sizes[si], same, total);
            CHECK(same == total, "garbage payloads disagree with libopus");
            pair_close(&p);
        }
    }
}

/* 5: packet loss concealment sequences. */
static void test_plc(void)
{
    static uint8_t pk[100][1275];
    float o1[1920], o2[1920];
    for (int C = 1; C <= 2; C++) {
        for (int pattern = 0; pattern < 2; pattern++) {
            CHECK(make_stream(C, 960, 160, 100, pk), "make_stream");
            pair_t p;
            pair_open(&p, C);
            int recv = 0, same = 0, lost = 0;
            double s = 0, e = 0;
            for (int f = 0; f < 100; f++) {
                /* pattern 0: every 7th frame lost; pattern 1: bursts of 5 */
                int is_lost = pattern == 0 ? f % 7 == 6 : (f % 25) >= 20;
                uint32_t r1, r2;
                int rr, r = pair_decode(&p, is_lost ? NULL : pk[f], 160, 960, o1, o2, &rr, &r1, &r2);
                CHECK(r == 960 && rr == 960, "decode returned %d / %d", r, rr);
                CHECK(all_finite(o1, 960 * C), "non-finite PLC output");
                if (is_lost) {
                    lost++;
                } else {
                    recv++;
                    same += r1 == r2;
                }
                for (int i = 0; i < 960 * C; i++) {
                    s += (double)o2[i] * o2[i];
                    e += ((double)o1[i] - o2[i]) * ((double)o1[i] - o2[i]);
                }
            }
            printf("PLC C=%d %s: %d lost, %d/%d received frames with identical final range, "
                   "ours vs libopus %.1f dB\n", C, pattern ? "bursts" : "single", lost, same, recv,
                   snr_db(s, e));
            CHECK(same == recv, "PLC: final range diverged after concealment");
            CHECK(snr_db(s, e) >= 40.0, "PLC: ours vs libopus %.1f dB", snr_db(s, e));
            pair_close(&p);
        }
    }
}

/* 6: API contract. */
static void test_api(void)
{
    uint8_t *dec = aligned_alloc(64, CELT_DEC_SIZE);
    uint8_t *enc = aligned_alloc(64, CELT_ENC_SIZE);
    float pcm[1920], acc[1920], plain[1920];
    uint8_t buf[1275];
    CHECK(celt_decoder_init(dec, 0) == -1, "decoder channels 0");
    CHECK(celt_decoder_init(dec, 3) == -1, "decoder channels 3");
    CHECK(celt_encoder_init(enc, 3) == -1, "encoder channels 3");
    CHECK(celt_decoder_init(dec, 1) == 0, "decoder init");
    CHECK(*(uint32_t *)(dec + CELT_DEC_DISABLE_INV) == 1, "mono disables phase inversion");
    CHECK(*(uint32_t *)(dec + CELT_DEC_END) == 21 && *(uint32_t *)(dec + CELT_DEC_START) == 0,
          "default band range");
    CHECK(celt_decoder_init(dec, 2) == 0, "decoder init stereo");
    CHECK(*(uint32_t *)(dec + CELT_DEC_DISABLE_INV) == 0, "stereo keeps phase inversion");
    CHECK(*(uint32_t *)(dec + CELT_DEC_STREAM_CHANNELS) == 2, "stream channels");
    CHECK(celt_encoder_init(enc, 2) == 0, "encoder init");
    memset(pcm, 0, sizeof pcm);
    CHECK(celt_encode(enc, pcm, 1000, buf, 100, NULL) == -1, "encode bad frame size");
    CHECK(celt_encode(enc, pcm, 960, buf, 1, NULL) == -1, "encode 1 byte");
    CHECK(celt_encode(enc, NULL, 960, buf, 100, NULL) == -1, "encode NULL pcm");
    CHECK(celt_decode(dec, buf, 10, pcm, 1000, NULL, 0) == -1, "decode bad frame size");
    CHECK(celt_decode(dec, buf, 1276, pcm, 960, NULL, 0) == -1, "decode len > 1275");
    CHECK(celt_decode(dec, buf, -1, pcm, 960, NULL, 0) == -1, "decode len < 0");
    CHECK(celt_decode(dec, buf, 10, NULL, 960, NULL, 0) == -1, "decode NULL pcm");

    /* Caller-provided range encoder gives the same frame as the private one. */
    uint8_t buf2[1275];
    float in[1920];
    uint32_t seed = 3;
    uint8_t *enc2 = aligned_alloc(64, CELT_ENC_SIZE);
    celt_encoder_init(enc, 2);
    celt_encoder_init(enc2, 2);
    int same = 1;
    for (int f = 0; f < 10; f++) {
        ec_t ec;
        synth(in, f * 480L, 480, 2, &seed);
        int a = celt_encode(enc, in, 480, buf, 120, NULL);
        ec_enc_init(&ec, buf2, 120);
        int b = celt_encode(enc2, in, 480, buf2, 120, &ec);
        same &= a == 120 && b == 120 && !memcmp(buf, buf2, 120);
    }
    CHECK(same, "caller range encoder differs from the private one");

    /* Accumulate mode adds the decoded frame into the output. */
    void *d1 = aligned_alloc(64, CELT_DEC_SIZE), *d2 = aligned_alloc(64, CELT_DEC_SIZE);
    celt_decoder_init(d1, 2);
    celt_decoder_init(d2, 2);
    celt_encoder_init(enc, 2);
    seed = 4;
    int acc_ok = 1;
    for (int f = 0; f < 5; f++) {
        synth(in, f * 960L, 960, 2, &seed);
        celt_encode(enc, in, 960, buf, 200, NULL);
        for (int i = 0; i < 1920; i++) acc[i] = 0.25f * (float)(i % 7);
        celt_decode(d1, buf, 200, plain, 960, NULL, 0);
        celt_decode(d2, buf, 200, acc, 960, NULL, 1);
        for (int i = 0; i < 1920; i++)
            acc_ok &= acc[i] == 0.25f * (float)(i % 7) + plain[i];
    }
    CHECK(acc_ok, "accumulate mode");

    /* Reset: decoding after celt_decoder_reset equals a fresh decoder. */
    celt_decoder_reset(d1);
    celt_decoder_init(d2, 2);
    celt_decode(d1, buf, 200, plain, 960, NULL, 0);
    celt_decode(d2, buf, 200, acc, 960, NULL, 0);
    CHECK(!memcmp(plain, acc, sizeof plain), "reset state differs from init state");

    /* celt_window120[i] = sin(pi/2 sin^2(pi/2 (i+.5)/120)) (RFC 6716 4.3.7) */
    double werr = 0;
    for (int i = 0; i < 120; i++) {
        double s = sin(0.5 * PI * (i + 0.5) / 120);
        double w = sin(0.5 * PI * s * s);
        if (fabs(w - celt_window120[i]) > werr) werr = fabs(w - celt_window120[i]);
    }
    CHECK(werr < 1e-6, "celt_window120 error %g", werr);
    free(d1);
    free(d2);
    free(enc2);
    free(dec);
    free(enc);
}

int main(void)
{
    test_api();
    test_encode_decode();
    test_truncated_and_garbage();
    test_plc();
    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("opus_celt_test: all checks passed\n");
    return 0;
}

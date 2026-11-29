/* opus_silk_enc_test.c - SILK encoder (lib/media/opus_silk_enc.asm) test.
 *
 * Every stream below is a synthetic speech-like signal (glottal pulse train
 * with a pitch glide through three formant resonators, a noise burst,
 * digital silence, a second voiced section, low-level noise), generated
 * with integer/IEEE-basic arithmetic only so it is bit-identical on every
 * host.  It is encoded at NB/MB/WB, 10/20/40/60 ms and two bitrates per
 * bandwidth; every payload gets a code-0 SILK-only TOC (RFC 6716 3.1,
 * Table 2) and is checked as follows:
 *  1. the host libopus (1.6.1, public API) decodes it and reports the same
 *     OPUS_GET_FINAL_RANGE as our range encoder: the bitstream is
 *     conformant and both sides agree on every coded symbol;
 *  2. our decoder (lib/media/opus_silk.asm, silk_decode) reproduces the
 *     libopus 48 kHz output sample for sample, with the same final range;
 *  3. ec_tell never exceeds the max_bits cap given to silk_encode: the
 *     stream alternates normal (2x the per-packet target) and tight (1x)
 *     caps, all of which must fit; every 7th packet is additionally
 *     encoded on a byte copy of the encoder with a 40% cap, which must
 *     either fit or be refused with SILK_ENC_PAYLOAD_BUF_TOO_SHORT (both
 *     outcomes must occur);
 *  4. the average bitrate stays within the target (VBR with a bit
 *     reservoir), and is not degenerate (> 30% of the target);
 *  5. quality: the decoded signal (aligned by a lag search) has a global
 *     SNR and a segmental SNR over active 20 ms segments above per-stream
 *     floors.  SILK is a perceptual (noise-shaped, parametric-excitation)
 *     coder, so waveform SNR is modest; the floors are 3 dB below the
 *     values of the reference encoder on this signal (see 6), and the
 *     higher bitrate of each bandwidth/frame size must not give a lower
 *     segmental SNR than the lower one;
 *  6. determinism: FNV-1a over all packets equals PACKET_HASH, which was
 *     produced offline by libopus 1.5.2 silk_Encode (complexity 1, mono,
 *     no FEC/DTX, VBR with the same caps) on the same input: the assembly
 *     encoder is a bit-exact port of that encoder.
 * API misuse (rates, frame sizes, bitrates, sample counts, caps) must be
 * rejected without touching the encoder state.
 */
#include <math.h>
#include <opus/opus.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SILK_ENC_BYTES 31104                /* SILK_ENC_SIZE */
#define SILK_DEC_BYTES 15680                /* SILK_DEC_SIZE */
#define SILK_ENC_PAYLOAD_BUF_TOO_SHORT (-104)

typedef struct {
    uint8_t *buf;
    uint32_t storage, end_offs, end_window;
    int32_t nend_bits, nbits_total;
    uint32_t offs, rng, val, ext;
    int32_t rem, error;
} ec_t;

extern int silk_encoder_init(void *st, int internal_rate_hz, int bitrate_bps, int frame_ms);
extern int silk_encode(void *st, const int16_t *pcm, int n_samples_48k, ec_t *ec, int max_bits);
extern int silk_decoder_init(void *st);
extern int silk_decode(void *st, int32_t *ctl, int lost_flag, int new_packet, void *ec, int16_t *pcm, int32_t *n_samples_out);
extern void ec_enc_init(ec_t *ec, uint8_t *buf, uint32_t size);
extern void ec_enc_done(ec_t *ec);
extern void ec_dec_init(ec_t *ec, uint8_t *buf, uint32_t storage);
extern int ec_tell(ec_t *ec);

/* ---- signal generator (shared verbatim with the offline reference run) ---- */
#define FS_IN 48000
#define STREAM_SAMPLES (FS_IN * 12 / 5)     /* 2.4 s, a multiple of 60 ms */

static uint32_t gen_seed;
static uint32_t gen_rand(void)
{
    gen_seed = gen_seed * 1664525u + 1013904223u;
    return gen_seed;
}

/* Two-pole resonator y = x + a1 y1 + a2 y2 with a1 = 2 r cos(w), a2 = -r^2,
 * r = exp(-pi B / 48000), w = 2 pi F / 48000, for formants F with
 * bandwidths B of 60-120 Hz (precomputed to 7 decimals). */
typedef struct { double a1, a2, y1, y2; } reson;
static const double formants[2][3][2] = {
    { { 1.9812091, -0.9895827 }, { 1.9629539, -0.9882882 }, { 1.8705340, -0.9844148 } },  /* /a/ 700, 1220, 2600 Hz */
    { { 1.9906255, -0.9921768 }, { 1.8975795, -0.9869953 }, { 1.8333036, -0.9844148 } },  /* /i/ 300, 2300, 3000 Hz */
};

static double reson_step(reson *r, double x)
{
    double y = x + r->a1 * r->y1 + r->a2 * r->y2;
    r->y2 = r->y1;
    r->y1 = y;
    return y;
}

static void gen_signal(int16_t *x, int n, int variant)
{
    reson rs[3];
    double phase = 0.0, noise_lp = 0.0;
    gen_seed = 0x5EED0000u + (uint32_t)variant;
    for (int i = 0; i < n; i++) {
        double t = (double)i / FS_IN;
        int vowel = t < 1.2 ? 0 : 1;
        if (i == 0 || i == FS_IN * 18 / 10)
            for (int k = 0; k < 3; k++) {
                rs[k].a1 = formants[vowel][k][0];
                rs[k].a2 = formants[vowel][k][1];
                rs[k].y1 = rs[k].y2 = 0.0;
            }
        double v = 0.0;
        double noise = (double)(int32_t)(gen_rand() >> 16) - 32768.0;
        if (t < 1.2 || t >= 1.8) {
            /* pitch glide 95 -> 210 Hz (and back down in the second part),
               syllable envelope from a triangle wave */
            double f0 = t < 1.2 ? 95.0 + 95.0 * t + 8.0 * variant : 260.0 - 50.0 * t;
            phase += f0 / FS_IN;
            double pulse = 0.0;
            if (phase >= 1.0) {
                phase -= 1.0;
                pulse = 1.0;
            }
            double syl = (double)(i % 14400) / 7200.0;
            double env = syl < 1.0 ? syl : 2.0 - syl;
            double exc = pulse + noise * (0.004 / 32768.0);
            for (int k = 0; k < 3; k++)
                exc = reson_step(&rs[k], exc) * 0.25;
            v = exc * env * (60.0 + 25.0 * variant);    /* peaks 8000-14000 */
        } else if (t < 1.45) {
            noise_lp = 0.6 * noise_lp + 0.4 * noise;     /* fricative-like burst */
            v = noise_lp * 0.1;
        } else if (t < 1.65) {
            v = 0.0;                                     /* digital silence */
        } else {
            v = noise * (12.0 / 32768.0);                /* low-level noise */
        }
        if (v > 32767.0) v = 32767.0;
        if (v < -32768.0) v = -32768.0;
        x[i] = (int16_t)(v >= 0.0 ? v + 0.5 : v - 0.5);
    }
}
/* ---- end of shared generator ---- */

/* FNV-1a of all packets (TOC + payload) from libopus 1.5.2 silk_Encode */
#define PACKET_HASH 0xcefaf687f9ce7c5cULL

typedef struct { int rate, ms, bitrate; } stream_cfg;
static const stream_cfg streams[] = {
    { 8000, 10, 8000 },  { 8000, 10, 14000 },  { 8000, 20, 8000 },  { 8000, 20, 14000 },
    { 8000, 40, 8000 },  { 8000, 40, 14000 },  { 8000, 60, 8000 },  { 8000, 60, 14000 },
    { 12000, 10, 10000 }, { 12000, 10, 20000 }, { 12000, 20, 10000 }, { 12000, 20, 20000 },
    { 12000, 40, 10000 }, { 12000, 40, 20000 }, { 12000, 60, 10000 }, { 12000, 60, 20000 },
    { 16000, 10, 12000 }, { 16000, 10, 32000 }, { 16000, 20, 12000 }, { 16000, 20, 32000 },
    { 16000, 40, 12000 }, { 16000, 40, 32000 }, { 16000, 60, 12000 }, { 16000, 60, 32000 },
};
#define N_STREAMS (int)(sizeof streams / sizeof streams[0])

/* Per-stream quality floors (dB): global SNR, segmental SNR; 3 dB below
 * the values of the encoder on this signal (identical to the values of
 * libopus 1.5.2 silk_Encode, see 6 above). */
static const double snr_floor[N_STREAMS][2] = {
    { 2.5, 2.9 }, { 9.5, 9.8 }, { 5.8, 5.5 }, { 7.6, 10.5 },
    { 4.7, 5.6 }, { 10.9, 10.5 }, { 4.2, 5.8 }, { 9.9, 11.0 },
    { 4.7, 4.1 }, { 8.4, 11.5 }, { 6.0, 5.9 }, { 12.5, 13.1 },
    { 4.7, 5.5 }, { 11.3, 12.9 }, { 6.8, 6.4 }, { 8.8, 12.5 },
    { 4.4, 4.1 }, { 14.3, 15.7 }, { 4.7, 6.1 }, { 13.1, 16.0 },
    { 5.9, 5.6 }, { 10.5, 15.3 }, { 6.3, 6.2 }, { 14.4, 16.0 },
};

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

static uint64_t fnv(uint64_t h, const uint8_t *p, int n)
{
    for (int i = 0; i < n; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static int toc_config(int rate, int ms)
{
    int bw = rate == 8000 ? 0 : rate == 12000 ? 1 : 2;
    int fr = ms == 10 ? 0 : ms == 20 ? 1 : ms == 40 ? 2 : 3;
    return bw * 4 + fr;
}

/* Cap given to silk_encode for packet p: tight (the per-packet target) or
 * normal (twice the target). */
static int packet_cap(const stream_cfg *c, int p)
{
    int target = c->bitrate * c->ms / 1000;
    return p % 3 == 1 ? target : target * 2;
}

static double seg_snr_and_global(const int16_t *ref, const int16_t *dec, int n, int lag, double *global)
{
    double sig = 0, err = 0, seg_sum = 0;
    int segs = 0;
    for (int s = 0; s + 960 <= n - lag; s += 960) {
        double ss = 0, ee = 0;
        for (int i = s; i < s + 960; i++) {
            double r = ref[i], d = dec[i + lag];
            ss += r * r;
            ee += (r - d) * (r - d);
        }
        sig += ss;
        err += ee;
        if (ss > 960.0 * 300.0 * 300.0) {         /* active: RMS above ~-41 dBFS */
            double snr = 10.0 * log10((ss + 1.0) / (ee + 1.0));
            if (snr > 35.0) snr = 35.0;
            if (snr < -10.0) snr = -10.0;
            seg_sum += snr;
            segs++;
        }
    }
    *global = 10.0 * log10((sig + 1.0) / (err + 1.0));
    return segs ? seg_sum / segs : -100.0;
}

static int best_lag(const int16_t *ref, const int16_t *dec, int n)
{
    int best = 0;
    double best_c = -1e300;
    for (int lag = 0; lag < 900; lag++) {
        double c = 0;
        for (int i = FS_IN / 2; i < FS_IN; i++)
            c += (double)ref[i] * dec[i + lag];
        if (c > best_c) {
            best_c = c;
            best = lag;
        }
    }
    (void)n;
    return best;
}

static void api_checks(void)
{
    static _Alignas(64) uint8_t st[SILK_ENC_BYTES];
    static uint8_t snap[SILK_ENC_BYTES];
    CHECK(silk_encoder_init(st, 44100, 20000, 20) == -1, "rate 44100 accepted");
    CHECK(silk_encoder_init(st, 16000, 20000, 30) == -1, "30 ms accepted");
    CHECK(silk_encoder_init(st, 16000, 4999, 20) == -1, "4999 b/s accepted");
    CHECK(silk_encoder_init(st, 16000, 80001, 20) == -1, "80001 b/s accepted");
    CHECK(silk_encoder_init(st, 16000, 20000, 20) == 0, "valid init rejected");
    memcpy(snap, st, sizeof snap);
    int16_t pcm[2880] = { 0 };
    uint8_t buf[1275];
    ec_t ec;
    ec_enc_init(&ec, buf, sizeof buf);
    CHECK(silk_encode(st, pcm, 480, &ec, 1000) == -1, "wrong sample count accepted");
    CHECK(silk_encode(st, pcm, 960, &ec, 0) == -1, "max_bits 0 accepted");
    CHECK(memcmp(snap, st, sizeof snap) == 0, "rejected call modified the state");
    CHECK(ec_tell(&ec) == 1, "rejected call wrote to the range coder");
}

int main(void)
{
    static _Alignas(64) uint8_t enc[SILK_ENC_BYTES];
    static _Alignas(64) uint8_t dec[SILK_DEC_BYTES];
    static int16_t in[STREAM_SAMPLES], out_ref[STREAM_SAMPLES + 2880], out_asm[STREAM_SAMPLES + 2880];
    uint64_t hash = 1469598103934665603ULL;
    long packets = 0, tight_ok = 0, tight_refused = 0;
    double seg_snrs[N_STREAMS];

    api_checks();
    for (int s = 0; s < N_STREAMS; s++) {
        const stream_cfg *c = &streams[s];
        int err, np = STREAM_SAMPLES / (c->ms * 48), frames = c->ms == 10 ? 1 : c->ms / 20;
        long bits = 0;
        gen_signal(in, STREAM_SAMPLES, s % 3);
        CHECK(silk_encoder_init(enc, c->rate, c->bitrate, c->ms) == 0, "init %d", s);
        OpusDecoder *od = opus_decoder_create(48000, 1, &err);
        CHECK(od && err == OPUS_OK, "opus_decoder_create");
        silk_decoder_init(dec);
        int32_t ctl[6] = { 1, 1, 48000, c->rate, c->ms, 0 };
        for (int p = 0; p < np; p++) {
            uint8_t pkt[1276];
            ec_t ec;
            int cap = packet_cap(c, p);
            if (p % 7 == 3) {
                /* very tight cap on a copy of the encoder */
                static _Alignas(64) uint8_t copy[SILK_ENC_BYTES];
                int vcap = c->bitrate * c->ms / 1000 * 2 / 5;
                memcpy(copy, enc, sizeof copy);
                ec_enc_init(&ec, pkt + 1, 1275);
                int r = silk_encode(copy, in + p * c->ms * 48, c->ms * 48, &ec, vcap);
                if (r == 0) {
                    tight_ok++;
                    CHECK(ec_tell(&ec) <= vcap, "s%d p%d: %d bits over cap %d", s, p, ec_tell(&ec), vcap);
                } else {
                    tight_refused++;
                    CHECK(r == SILK_ENC_PAYLOAD_BUF_TOO_SHORT && ec_tell(&ec) > vcap,
                          "s%d p%d: tight cap result %d with %d bits", s, p, r, ec_tell(&ec));
                }
            }
            pkt[0] = (uint8_t)(toc_config(c->rate, c->ms) << 3);
            ec_enc_init(&ec, pkt + 1, 1275);
            CHECK(silk_encode(enc, in + p * c->ms * 48, c->ms * 48, &ec, cap) == 0, "encode s%d p%d", s, p);
            int used = ec_tell(&ec);
            int len = (used + 7) >> 3;
            CHECK(used <= cap, "s%d p%d: %d bits over cap %d", s, p, used, cap);
            ec_enc_done(&ec);
            CHECK(ec.error == 0, "s%d p%d: range coder overflow", s, p);
            uint32_t enc_rng = ec.rng;
            bits += 8 * (len + 1);
            hash = fnv(hash, pkt, len + 1);
            packets++;
            /* libopus */
            int16_t *o1 = out_ref + p * c->ms * 48, *o2 = out_asm + p * c->ms * 48;
            int got = opus_decode(od, pkt, len + 1, o1, c->ms * 48, 0);
            opus_uint32 dec_rng = 0;
            opus_decoder_ctl(od, OPUS_GET_FINAL_RANGE(&dec_rng));
            CHECK(got == c->ms * 48, "s%d p%d: opus_decode returned %d", s, p, got);
            CHECK(dec_rng == enc_rng, "s%d p%d: libopus final range %08x != encoder %08x", s, p, dec_rng, enc_rng);
            /* our decoder */
            ec_t dc;
            int32_t n = 0, total = 0;
            ec_dec_init(&dc, pkt + 1, (uint32_t)len);
            for (int f = 0; f < frames; f++) {
                CHECK(silk_decode(dec, ctl, 0, f == 0, &dc, o2 + total, &n) == 0, "silk_decode s%d p%d", s, p);
                total += n;
            }
            CHECK(total == c->ms * 48, "s%d p%d: silk_decode gave %d samples", s, p, total);
            CHECK(dc.rng == enc_rng, "s%d p%d: silk_decode final range %08x != %08x", s, p, dc.rng, enc_rng);
            CHECK(memcmp(o1, o2, (size_t)total * 2) == 0, "s%d p%d: silk_decode PCM differs from libopus", s, p);
        }
        opus_decoder_destroy(od);
        double rate = bits * 1000.0 / (np * c->ms);
        CHECK(rate <= c->bitrate * 1.05, "s%d: %.0f b/s above target %d", s, rate, c->bitrate);
        CHECK(rate >= c->bitrate * 0.3, "s%d: %.0f b/s degenerate for target %d", s, rate, c->bitrate);
        int lag = best_lag(in, out_ref, STREAM_SAMPLES);
        double global, seg = seg_snr_and_global(in, out_ref, STREAM_SAMPLES, lag, &global);
        seg_snrs[s] = seg;
        printf("stream %2d: %5d Hz %2d ms %5d b/s -> %6.0f b/s, lag %d, SNR %.2f dB, segSNR %.2f dB\n",
               s, c->rate, c->ms, c->bitrate, rate, lag, global, seg);
        CHECK(global >= snr_floor[s][0], "s%d: SNR %.2f below %.2f", s, global, snr_floor[s][0]);
        CHECK(seg >= snr_floor[s][1], "s%d: segSNR %.2f below %.2f", s, seg, snr_floor[s][1]);
        if (s & 1)
            CHECK(seg_snrs[s] >= seg_snrs[s - 1], "s%d: higher bitrate lowered segSNR", s);
    }
    printf("%ld packets, hash %016llx; 40%% caps: %ld fitted, %ld refused\n", packets,
           (unsigned long long)hash, tight_ok, tight_refused);
    CHECK(tight_ok > 0 && tight_refused > 0, "40%% caps did not exercise both outcomes");
    CHECK(hash == PACKET_HASH, "packet hash %016llx != reference %016llx", (unsigned long long)hash,
          (unsigned long long)PACKET_HASH);
    if (failures) {
        fprintf(stderr, "opus_silk_enc_test: %d failures\n", failures);
        return 1;
    }
    printf("opus_silk_enc_test: ok\n");
    return 0;
}

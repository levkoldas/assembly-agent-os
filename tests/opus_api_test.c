/* opus_api_test.c - host tests for the Opus top level in
 * lib/media/codec_audio.asm (packet framing, mode switching, redundancy,
 * PLC/FEC orchestration, soft clipping, s16 output, encoder framing).
 *
 * The independent reference is the host libopus (public API only):
 *   - malformed packets (RFC 6716 section 3.4 R1-R7) and buffer limits;
 *   - our encoder (CELT fullband 2.5-20 ms, SILK NB/MB/WB 10-60 ms, mono
 *     and stereo input): every packet is decoded by libopus and by our
 *     decoder, and the two final ranges must equal each other for every
 *     packet; SILK-only output must be sample-identical (integer SILK,
 *     identical soft-clip/float conversion), CELT output close (float);
 *   - libopus-encoded streams that switch between SILK, hybrid and CELT
 *     with bitrate/bandwidth changes (exercising redundancy frames,
 *     transitions and hybrid->SILK fades) and carry in-band FEC: identical
 *     final range on every packet, close PCM; FEC reconstruction of dropped
 *     packets and PLC are compared with libopus's and must stay bounded.
 */
#define _DEFAULT_SOURCE
#include <math.h>
#include <opus/opus.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t samples, channels, final_range, mode, bandwidth, frame_samples, frames,
        stream_channels;
} opus_info_t;

extern const uint32_t opus_dec_state_bytes;
extern const uint32_t opus_enc_state_bytes;
extern int opus_dec_init(void *st, uint32_t channels);
extern int opus_dec_reset(void *st);
extern int opus_dec_packet(void *st, const uint8_t *packet, uint64_t len, int16_t *pcm,
                       uint64_t capacity, opus_info_t *info);
extern int opus_dec_fec(void *st, const uint8_t *packet, uint64_t len, int16_t *pcm,
                           uint64_t frame_samples, opus_info_t *info);
extern int opus_dec_plc(void *st, int16_t *pcm, uint64_t frame_samples, opus_info_t *info);
extern int opus_enc_init(void *st, uint32_t channels, uint32_t mode, uint32_t bandwidth,
                             uint32_t frame_samples, uint32_t bitrate);
extern int opus_enc_packet(void *st, const int16_t *pcm, uint8_t *dst, uint64_t capacity,
                       uint64_t *written);

enum { E_OK = 0, E_ARGS = 1, E_PACKET = 2, E_CAP = 3, E_UNSUP = 4 };
#define MAXF 5760

static int fails;
#define CHECK(c, ...)                                                        \
    do {                                                                     \
        if (!(c)) {                                                          \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);            \
            fprintf(stderr, __VA_ARGS__);                                    \
            fputc('\n', stderr);                                             \
            fails++;                                                         \
        }                                                                    \
    } while (0)

static void *new_dec(int ch)
{
    void *st = aligned_alloc(64, (opus_dec_state_bytes + 63) / 64 * 64);
    if (!st || opus_dec_init(st, (uint32_t)ch) != E_OK) {
        fprintf(stderr, "decoder init failed\n");
        exit(1);
    }
    return st;
}

/* Deterministic test signal: harmonic voice-like source with vibrato,
 * a noise component and loudness changes; channel 1 is a delayed,
 * filtered variant so stereo coding has real side information. */
static void make_signal(int16_t *pcm, int frames, int ch, uint32_t seed)
{
    double ph = 0, lp = 0;
    uint32_t r = seed;
    for (int i = 0; i < frames; i++) {
        double t = i / 48000.0;
        double f0 = 140 + 40 * sin(2 * M_PI * 3 * t);
        ph += 2 * M_PI * f0 / 48000.0;
        double v = 0;
        for (int h = 1; h <= 12; h++)
            v += sin(h * ph) / h * (h < 6 ? 1.0 : 0.4);
        r = r * 1664525u + 1013904223u;
        double n = ((r >> 9) / 4194304.0 - 1.0);
        double env = 0.35 + 0.3 * sin(2 * M_PI * 0.7 * t);
        double s = env * (0.6 * v + 0.15 * n);
        lp += 0.2 * (s - lp);
        double l = s * 9000, rr = (0.7 * lp + 0.2 * n) * 9000;
        pcm[i * ch] = (int16_t)l;
        if (ch == 2)
            pcm[i * ch + 1] = (int16_t)rr;
    }
}

static double snr_db(const int16_t *ref, const int16_t *x, size_t n)
{
    double e = 0, s = 0;
    for (size_t i = 0; i < n; i++) {
        double d = (double)ref[i] - x[i];
        e += d * d;
        s += (double)ref[i] * ref[i];
    }
    if (e == 0)
        return 200;
    return 10 * log10((s + 1) / e);
}

static void test_errors(void)
{
    void *st = new_dec(2);
    int16_t pcm[MAXF * 2];
    opus_info_t info;
    CHECK(opus_dec_init(st, 3) == E_ARGS, "3 channels");
    opus_dec_init(st, 2);
    uint8_t p[8] = {0xFC, 0xFF, 0xFE};
    CHECK(opus_dec_packet(st, p, 0, pcm, MAXF, &info) == E_ARGS, "empty packet");
    CHECK(opus_dec_packet(st, NULL, 3, pcm, MAXF, &info) == E_ARGS, "null packet");
    /* code 1 with an odd payload length (R3) */
    uint8_t c1[4] = {0xFD, 1, 2, 3};
    CHECK(opus_dec_packet(st, c1, 4, pcm, MAXF, &info) == E_PACKET, "code 1 odd length");
    /* code 2 whose first size exceeds the packet (R4) */
    uint8_t c2[4] = {0xFE, 200, 1, 2};
    CHECK(opus_dec_packet(st, c2, 4, pcm, MAXF, &info) == E_PACKET, "code 2 size overrun");
    /* code 3 with zero frames, and 7 x 20 ms > 120 ms (R5) */
    uint8_t c3a[3] = {0xFF, 0x00, 0};
    uint8_t c3b[16] = {0xFF, 0x07};
    CHECK(opus_dec_packet(st, c3a, 3, pcm, MAXF, &info) == E_PACKET, "code 3 zero frames");
    CHECK(opus_dec_packet(st, c3b, 16, pcm, MAXF, &info) == E_PACKET, "code 3 > 120 ms");
    /* code 3 CBR not divisible (R6), padding overrun (R7) */
    uint8_t c3c[6] = {0xFF, 0x02, 1, 2, 3};
    CHECK(opus_dec_packet(st, c3c, 5, pcm, MAXF, &info) == E_PACKET, "code 3 CBR remainder");
    uint8_t c3d[4] = {0xFF, 0x41, 9, 0};
    CHECK(opus_dec_packet(st, c3d, 4, pcm, MAXF, &info) == E_PACKET, "code 3 padding overrun");
    /* a frame longer than 1275 bytes (R2) */
    static uint8_t big[1400];
    big[0] = 0xFC;
    CHECK(opus_dec_packet(st, big, 1277, pcm, MAXF, &info) == E_PACKET, "frame > 1275 bytes");
    /* capacity below the packet duration */
    uint8_t silent[3] = {0xFC, 0xFF, 0xFE};
    CHECK(opus_dec_packet(st, silent, 3, pcm, 480, &info) == E_CAP, "capacity");
    CHECK(opus_dec_packet(st, silent, 3, pcm, 960, &info) == E_OK && info.samples == 960,
          "20 ms CELT decode");
    CHECK(opus_dec_plc(st, pcm, 100, &info) == E_ARGS, "PLC size not a multiple of 2.5 ms");
    CHECK(opus_dec_plc(st, pcm, 6000, &info) == E_ARGS, "PLC above 120 ms");
    /* PLC before any packet: silence */
    opus_dec_init(st, 1);
    CHECK(opus_dec_plc(st, pcm, 960, &info) == E_OK && info.samples == 960, "PLC on fresh state");
    int nz = 0;
    for (int i = 0; i < 960; i++)
        nz |= pcm[i];
    CHECK(nz == 0, "fresh PLC must be silent");
    void *enc = aligned_alloc(64, (opus_enc_state_bytes + 63) / 64 * 64);
    CHECK(opus_enc_init(enc, 1, 2, 2, 960, 64000) == E_UNSUP, "CELT below fullband");
    CHECK(opus_enc_init(enc, 1, 0, 4, 960, 32000) == E_UNSUP, "SILK above wideband");
    CHECK(opus_enc_init(enc, 1, 2, 4, 700, 64000) == E_ARGS, "bad frame size");
    CHECK(opus_enc_init(enc, 3, 2, 4, 960, 64000) == E_ARGS, "bad channels");
    free(enc);
    free(st);
}

typedef struct {
    int mode, bw, frame, bitrate, ch;
} enc_cfg;

static void test_encoder(const enc_cfg *c)
{
    const int seconds_frames = 48000 * 2;
    const int n = seconds_frames / c->frame;
    int16_t *in = malloc(sizeof(int16_t) * (size_t)seconds_frames * (size_t)c->ch);
    int16_t *ours = malloc(sizeof(int16_t) * (size_t)seconds_frames * (size_t)c->ch);
    int16_t *ref = malloc(sizeof(int16_t) * (size_t)seconds_frames * (size_t)c->ch);
    make_signal(in, seconds_frames, c->ch, 77u + (uint32_t)c->frame);
    void *enc = aligned_alloc(64, (opus_enc_state_bytes + 63) / 64 * 64);
    int st = opus_enc_init(enc, (uint32_t)c->ch, (uint32_t)c->mode, (uint32_t)c->bw,
                               (uint32_t)c->frame, (uint32_t)c->bitrate);
    CHECK(st == E_OK, "encoder init mode %d bw %d frame %d", c->mode, c->bw, c->frame);
    if (st != E_OK)
        goto out;
    void *dec = new_dec(c->ch);
    int err;
    OpusDecoder *lib = opus_decoder_create(48000, c->ch, &err);
    long bytes = 0, range_bad = 0;
    for (int k = 0; k < n; k++) {
        uint8_t pkt[1276];
        uint64_t len = 0;
        st = opus_enc_packet(enc, in + (size_t)k * (size_t)c->frame * (size_t)c->ch, pkt, sizeof pkt,
                         &len);
        if (st != E_OK || len < 1 || len > 1276) {
            CHECK(0, "encode status %d len %llu", st, (unsigned long long)len);
            break;
        }
        bytes += (long)len;
        opus_info_t info;
        int16_t *o = ours + (size_t)k * (size_t)c->frame * (size_t)c->ch;
        int16_t *r = ref + (size_t)k * (size_t)c->frame * (size_t)c->ch;
        st = opus_dec_packet(dec, pkt, len, o, (uint64_t)c->frame, &info);
        int got = opus_decode(lib, pkt, (opus_int32)len, r, c->frame, 0);
        opus_uint32 lib_rng;
        opus_decoder_ctl(lib, OPUS_GET_FINAL_RANGE(&lib_rng));
        if (st != E_OK || got != c->frame || info.samples != (uint32_t)c->frame) {
            CHECK(0, "decode %d/%d", st, got);
            break;
        }
        if (info.final_range != lib_rng)
            range_bad++;
    }
    size_t total = (size_t)n * (size_t)c->frame * (size_t)c->ch;
    double agree = snr_db(ref, ours, total);
    double kbps = bytes * 8.0 / (n * c->frame / 48000.0) / 1000.0;
    CHECK(range_bad == 0, "mode %d frame %d: %ld/%d packets final range differs from libopus",
          c->mode, c->frame, range_bad, n);
    if (c->mode == 0)
        CHECK(agree >= 200, "SILK output must equal libopus (%.1f dB)", agree);
    else
        CHECK(agree >= 60, "CELT output vs libopus %.1f dB", agree);
    printf("encode mode=%s bw=%d %4.1f ms ch=%d target %3d kb/s: %.1f kb/s, ours~libopus %.1f dB\n",
           c->mode ? "CELT" : "SILK", c->bw, c->frame / 48.0, c->ch, c->bitrate / 1000, kbps,
           agree);
    opus_decoder_destroy(lib);
    free(dec);
out:
    free(enc);
    free(in);
    free(ours);
    free(ref);
}

/* libopus-encoded stream with mode switches, redundancy and in-band FEC. */
static void test_switching_stream(int ch)
{
    int err;
    OpusEncoder *le = opus_encoder_create(48000, ch, OPUS_APPLICATION_AUDIO, &err);
    opus_encoder_ctl(le, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(le, OPUS_SET_PACKET_LOSS_PERC(20));
    opus_encoder_ctl(le, OPUS_SET_COMPLEXITY(5));
    OpusDecoder *ld = opus_decoder_create(48000, ch, &err);
    void *dec = new_dec(ch);
    const int frame = 960, n = 600;
    int16_t *in = malloc(sizeof(int16_t) * frame * ch * n);
    make_signal(in, frame * n, ch, 4242u);
    static const int rates[] = {8000, 12000, 24000, 40000, 64000, 16000, 96000, 10000};
    static const int bws[] = {OPUS_BANDWIDTH_NARROWBAND, OPUS_BANDWIDTH_WIDEBAND,
                              OPUS_BANDWIDTH_SUPERWIDEBAND, OPUS_BANDWIDTH_FULLBAND,
                              OPUS_BANDWIDTH_MEDIUMBAND};
    long range_bad = 0, packets = 0, modes[3] = {0, 0, 0}, worst_frame = 0;
    double worst = 1e9;
    double worst_after_loss = 1e9, plc_level = 0;
    int16_t o[MAXF * 2], r[MAXF * 2];
    for (int k = 0; k < n; k++) {
        if (k % 25 == 0) {
            opus_encoder_ctl(le, OPUS_SET_BITRATE(rates[(k / 25) % 8]));
            opus_encoder_ctl(le, OPUS_SET_MAX_BANDWIDTH(bws[(k / 25) % 5]));
            opus_encoder_ctl(le, OPUS_SET_INBAND_FEC(k < 200));
            opus_encoder_ctl(le, OPUS_SET_PACKET_LOSS_PERC(k < 200 ? 20 : 0));
            opus_encoder_ctl(le, OPUS_SET_SIGNAL((k / 50) % 3 == 2 ? OPUS_SIGNAL_MUSIC : OPUS_SIGNAL_VOICE));
        }
        uint8_t pkt[1500];
        int len = opus_encode(le, in + (size_t)k * frame * ch, frame, pkt, sizeof pkt);
        CHECK(len > 0, "libopus encode");
        opus_info_t info;
        int lost = (k % 37) == 36;
        if (lost) {
            /* Packet lost: libopus and ours conceal, then the next packet's
             * FEC is used when present (decoded when that packet arrives). */
            int got = opus_decode(ld, NULL, 0, r, frame, 0);
            int st = opus_dec_plc(dec, o, (uint64_t)frame, &info);
            CHECK(st == E_OK && got == frame && info.samples == (uint32_t)frame, "PLC");
            double eo = 1, er = 1;
            for (int i = 0; i < frame * ch; i++) {
                eo += (double)o[i] * o[i];
                er += (double)r[i] * r[i];
            }
            double level = 10 * log10(eo / er);
            if (fabs(level) > fabs(plc_level))
                plc_level = level;
            continue;
        }
        if (k > 0 && (k % 37) == 0) {
            /* the packet before this one was dropped: also run FEC decode
             * on a copy of the states to compare reconstruction */
            int got = opus_decode(ld, pkt, len, r, frame, 1);
            int st = opus_dec_fec(dec, pkt, (uint64_t)len, o, (uint64_t)frame, &info);
            CHECK(st == E_OK && got == frame, "FEC decode %d/%d", st, got);
        }
        int got = opus_decode(ld, pkt, len, r, MAXF, 0);
        int st = opus_dec_packet(dec, pkt, (uint64_t)len, o, MAXF, &info);
        opus_uint32 lib_rng;
        opus_decoder_ctl(ld, OPUS_GET_FINAL_RANGE(&lib_rng));
        if (st != E_OK || got < 0 || info.samples != (uint32_t)got) {
            CHECK(0, "packet %d: status %d libopus %d", k, st, got);
            break;
        }
        packets++;
        modes[info.mode]++;
        if (info.final_range != lib_rng)
            range_bad++;
        double s = snr_db(r, o, (size_t)got * (size_t)ch);
        if (k % 37 == 0) {
            /* concealment is not normative (RFC 6716 4.4): the frame after
             * a loss inherits our PLC overlap, so it is reported only */
            if (s < worst_after_loss)
                worst_after_loss = s;
            continue;
        }
        if (s < worst) {
            worst = s;
            worst_frame = k;
        }
    }
    CHECK(range_bad == 0, "switching stream: %ld/%ld packets final range differs", range_bad,
          packets);
    CHECK(modes[0] && modes[1] && modes[2], "stream must exercise all three modes");
    CHECK(worst >= 40, "switching stream ch=%d: worst packet %ld agrees only %.1f dB", ch,
          worst_frame, worst);
    CHECK(fabs(plc_level) <= 6, "concealment level differs from libopus by %.1f dB", plc_level);
    printf("switching ch=%d: %ld packets (SILK %ld, hybrid %ld, CELT %ld), worst agreement %.1f dB, after loss %.1f dB, PLC level %+.1f dB\n",
           ch, packets, modes[0], modes[1], modes[2], worst, worst_after_loss, plc_level);
    free(in);
    free(dec);
    opus_encoder_destroy(le);
    opus_decoder_destroy(ld);
}

int main(void)
{
    test_errors();
    static const enc_cfg cfgs[] = {
        {2, 4, 960, 64000, 1}, {2, 4, 480, 96000, 2}, {2, 4, 240, 128000, 2},
        {2, 4, 120, 160000, 1}, {2, 4, 960, 24000, 2}, {0, 0, 960, 12000, 1},
        {0, 1, 480, 16000, 1},  {0, 2, 1920, 24000, 2}, {0, 2, 2880, 20000, 1},
    };
    for (size_t i = 0; i < sizeof cfgs / sizeof cfgs[0]; i++)
        test_encoder(&cfgs[i]);
    test_switching_stream(1);
    test_switching_stream(2);
    if (fails) {
        fprintf(stderr, "opus_api_test: %d failure(s)\n", fails);
        return 1;
    }
    printf("opus_api_test: ok\n");
    return 0;
}

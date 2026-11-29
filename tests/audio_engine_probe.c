/* Audio engine probe: the guest's virtio-sound output is captured by QEMU's
 * wav audiodev (48 kHz stereo S16) while the shell starts background
 * playback, and the recording is checked on the host.
 *
 *   1. `beep`: a 440 Hz tone (250 ms).
 *   2. `audio-mix-demo`: 440 Hz and 660 Hz at once (500 ms), two sources
 *      mixed by the engine.
 *   3. `audio-stream-play` of a 1.536 s, 1 kHz stereo FLAC this probe
 *      encodes (verbatim subframes, RFC 9639).
 *   4. `audio-stream-play` of a 2 s stereo Ogg Opus file this probe encodes
 *      with libopus + libogg (RFC 7845: OpusHead with the encoder's
 *      lookahead as pre-skip, end trimming by the last granule).
 *   5. `audio-stream-play` of a 1.5 s 48 kHz stereo s16 WAV.
 * The host service on 127.0.0.1:12019 serves the three files in that order,
 * one per connection; the guest stores each as /stream.audio and streams it
 * from the file (apps/player.asm on media_task).  While each plays, the
 * probe times `shell state` round trips (send to prompt); their p99 over
 * all three must stay below ECHO_P99.
 *
 * The recording is cut into 20 ms Hann-windowed frames (10 ms hop); each
 * audible frame (RMS > 0.02 of full scale) is classified by Goertzel power
 * (G. Goertzel, "An algorithm for the evaluation of finite trigonometric
 * series", Amer. Math. Monthly 65, 1958) at 440, 550, 660, 1000 and 1300 Hz:
 * a tone counts as present when its power exceeds 20 times that of every
 * probe frequency that is not part of the expected sound.  The beep, the
 * two-tone mix and the FLAC file must each cover at least 60% of their
 * nominal frames, in that order.  The Opus and WAV playbacks are located
 * by FFT cross-correlation of the recording's left channel with the host
 * reference (libopus's decode of the same packets after pre-skip and
 * trimming; the WAV samples) and must reach a normalized cross-correlation
 * (both channels, at the best lag) of at least NCC_MIN. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <ogg/ogg.h>
#include <opus/opus.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define WHO "audio engine probe"
#define PI 3.14159265358979323846
#define RATE 48000
#define FLAC_PORT 12019
#define FLAC_BLOCK 4096
#define FLAC_BLOCKS 18 /* 73728 frames, 1.536 s */
#define FLAC_HZ 1000.0
#define WIN 960        /* 20 ms */
#define HOP 480        /* 10 ms */
#define ECHO_P99 0.050 /* seconds */
#define ECHO_SAMPLES 25 /* shell round trips timed per playback */
#define NCC_MIN 0.99
#define OPUS_FRAMES 96000 /* 2 s */
#define WAV_FRAMES 72000  /* 1.5 s */

static unsigned char *flac;
static size_t flac_len;
/* Files served in connection order, and the host reference PCM of the two
 * correlated ones (stereo s16 at 48 kHz). */
static struct {
    const unsigned char *data;
    size_t len;
} served[3];
static int served_next;
static pthread_mutex_t served_lock = PTHREAD_MUTEX_INITIALIZER;
static int16_t *opus_ref, *wav_ref;

/* ------------------------------------------------------------------ */
/* FLAC encoding (verbatim subframes)                                  */

static uint8_t crc8(const uint8_t *p, size_t n)
{
    uint8_t c = 0;
    while (n--) {
        c ^= *p++;
        for (int i = 0; i < 8; i++) c = (uint8_t)(c & 0x80 ? (c << 1) ^ 0x07 : c << 1);
    }
    return c;
}

static uint16_t crc16(const uint8_t *p, size_t n)
{
    uint16_t c = 0;
    while (n--) {
        c ^= (uint16_t)(*p++ << 8);
        for (int i = 0; i < 8; i++) c = (uint16_t)(c & 0x8000 ? (c << 1) ^ 0x8005 : c << 1);
    }
    return c;
}

static void encode_flac(void)
{
    size_t frames = (size_t)FLAC_BLOCK * FLAC_BLOCKS;
    size_t cap = 64 + FLAC_BLOCKS * (16 + 2 + 2 * (1 + 2 * FLAC_BLOCK));
    uint8_t *b = qp_alloc(cap), *p = b;
    memcpy(p, "fLaC", 4), p += 4;
    *p++ = 0x80; /* last metadata block, STREAMINFO */
    *p++ = 0, *p++ = 0, *p++ = 34;
    *p++ = FLAC_BLOCK >> 8, *p++ = FLAC_BLOCK & 0xff; /* min block size */
    *p++ = FLAC_BLOCK >> 8, *p++ = FLAC_BLOCK & 0xff; /* max block size */
    memset(p, 0, 6), p += 6;                          /* frame sizes unknown */
    /* rate (20 bits) | channels-1 (3) | bps-1 (5) | total samples (36) */
    uint64_t v = (uint64_t)RATE << 44 | (uint64_t)1 << 41 | (uint64_t)15 << 36 | frames;
    for (int i = 7; i >= 0; i--) *p++ = (uint8_t)(v >> (8 * i));
    memset(p, 0, 16), p += 16; /* no MD5 */
    for (int f = 0; f < FLAC_BLOCKS; f++) {
        uint8_t *frame = p;
        *p++ = 0xff, *p++ = 0xf8; /* sync, fixed block size */
        *p++ = 0xca;              /* 4096 samples, 48 kHz */
        *p++ = 0x18;              /* two independent channels, 16 bits */
        *p++ = (uint8_t)f;        /* frame number (UTF-8, < 128) */
        *p = crc8(frame, (size_t)(p - frame)), p++;
        for (int ch = 0; ch < 2; ch++) {
            *p++ = 0x02; /* verbatim */
            for (int i = 0; i < FLAC_BLOCK; i++) {
                size_t n = (size_t)f * FLAC_BLOCK + (size_t)i;
                int16_t s = (int16_t)lrint(0.3 * 32767.0 * sin(2 * PI * FLAC_HZ * (double)n / RATE));
                *p++ = (uint8_t)((uint16_t)s >> 8), *p++ = (uint8_t)s;
            }
        }
        uint16_t c = crc16(frame, (size_t)(p - frame));
        *p++ = (uint8_t)(c >> 8), *p++ = (uint8_t)c;
    }
    flac = b;
    flac_len = (size_t)(p - b);
}

/* ------------------------------------------------------------------ */
/* Ogg Opus and WAV fixtures                                           */

static void opus_signal(size_t i, float *l, float *r)
{
    double t = (double)i / RATE;
    *l = (float)(0.3 * sin(2 * PI * 523.25 * t) + 0.15 * sin(2 * PI * 1567 * t));
    *r = (float)(0.3 * sin(2 * PI * 784 * t) * (0.6 + 0.4 * sin(2 * PI * 3 * t)));
}

static void put_le16(unsigned char *p, unsigned v) { p[0] = (unsigned char)v, p[1] = (unsigned char)(v >> 8); }
static void put_le32(unsigned char *p, uint32_t v)
{
    for (int i = 0; i < 4; i++) p[i] = (unsigned char)(v >> (8 * i));
}

struct sink {
    unsigned char *p;
    size_t len, cap;
};
static void sink_page(struct sink *k, const ogg_page *pg)
{
    size_t n = (size_t)pg->header_len + (size_t)pg->body_len;
    if (k->len + n > k->cap) k->cap = (k->len + n) * 2, k->p = realloc(k->p, k->cap);
    memcpy(k->p + k->len, pg->header, (size_t)pg->header_len);
    memcpy(k->p + k->len + pg->header_len, pg->body, (size_t)pg->body_len);
    k->len += n;
}

/* RFC 7845: ID header, comment header, 20 ms packets; the last page's
 * granule trims the padding.  The reference decodes the same packets with
 * libopus (int16, as opus_decode does in float builds), drops the pre-skip
 * and keeps OPUS_FRAMES frames. */
static void encode_opus(void)
{
    int err;
    OpusEncoder *enc = opus_encoder_create(RATE, 2, OPUS_APPLICATION_AUDIO, &err);
    OpusDecoder *dec = opus_decoder_create(RATE, 2, &err);
    if (!enc || !dec) qp_fail(WHO ": libopus init failed");
    opus_encoder_ctl(enc, OPUS_SET_BITRATE(128000));
    opus_int32 lookahead = 0;
    opus_encoder_ctl(enc, OPUS_GET_LOOKAHEAD(&lookahead));
    ogg_stream_state os;
    ogg_stream_init(&os, 0x4f505553);
    ogg_page pg;
    struct sink k = {0};
    unsigned char head[19];
    memcpy(head, "OpusHead", 8);
    head[8] = 1, head[9] = 2;
    put_le16(head + 10, (unsigned)lookahead);
    put_le32(head + 12, RATE);
    put_le16(head + 16, 0);
    head[18] = 0;
    ogg_packet op = {.packet = head, .bytes = 19, .b_o_s = 1, .granulepos = 0, .packetno = 0};
    ogg_stream_packetin(&os, &op);
    while (ogg_stream_flush(&os, &pg)) sink_page(&k, &pg);
    unsigned char tags[8 + 4 + 5 + 4];
    memcpy(tags, "OpusTags", 8);
    put_le32(tags + 8, 5);
    memcpy(tags + 12, "probe", 5);
    put_le32(tags + 17, 0);
    op = (ogg_packet){.packet = tags, .bytes = sizeof tags, .granulepos = 0, .packetno = 1};
    ogg_stream_packetin(&os, &op);
    while (ogg_stream_flush(&os, &pg)) sink_page(&k, &pg);

    size_t need = OPUS_FRAMES + (size_t)lookahead, packets = (need + 959) / 960;
    int16_t *dec_pcm = qp_alloc(packets * 960 * 2 * sizeof *dec_pcm);
    float in[960 * 2];
    unsigned char pkt[4000];
    for (size_t n = 0; n < packets; n++) {
        for (size_t i = 0; i < 960; i++) {
            size_t f = n * 960 + i;
            if (f < OPUS_FRAMES) opus_signal(f, &in[2 * i], &in[2 * i + 1]);
            else in[2 * i] = in[2 * i + 1] = 0;
        }
        opus_int32 len = opus_encode_float(enc, in, 960, pkt, sizeof pkt);
        if (len < 0) qp_fail(WHO ": opus_encode_float: %d", len);
        if (opus_decode(dec, pkt, len, dec_pcm + n * 960 * 2, 960, 0) != 960) qp_fail(WHO ": opus_decode");
        int last = n + 1 == packets;
        op = (ogg_packet){.packet = pkt, .bytes = len, .e_o_s = last, .packetno = (ogg_int64_t)n + 2,
                          .granulepos = last ? (ogg_int64_t)need : (ogg_int64_t)((n + 1) * 960)};
        ogg_stream_packetin(&os, &op);
        while (ogg_stream_pageout(&os, &pg)) sink_page(&k, &pg);
    }
    while (ogg_stream_flush(&os, &pg)) sink_page(&k, &pg);
    ogg_stream_clear(&os);
    opus_encoder_destroy(enc);
    opus_decoder_destroy(dec);
    opus_ref = qp_alloc((size_t)OPUS_FRAMES * 2 * sizeof *opus_ref);
    memcpy(opus_ref, dec_pcm + (size_t)lookahead * 2, (size_t)OPUS_FRAMES * 2 * sizeof *opus_ref);
    served[1].data = k.p, served[1].len = k.len;
}

static void encode_wav(void)
{
    size_t bytes = (size_t)WAV_FRAMES * 4;
    unsigned char *w = qp_alloc(44 + bytes);
    memcpy(w, "RIFF", 4), put_le32(w + 4, (uint32_t)(36 + bytes)), memcpy(w + 8, "WAVEfmt ", 8);
    put_le32(w + 16, 16), put_le16(w + 20, 1), put_le16(w + 22, 2), put_le32(w + 24, RATE);
    put_le32(w + 28, RATE * 4), put_le16(w + 32, 4), put_le16(w + 34, 16);
    memcpy(w + 36, "data", 4), put_le32(w + 40, (uint32_t)bytes);
    wav_ref = qp_alloc(bytes);
    double ph = 0;
    for (size_t i = 0; i < WAV_FRAMES; i++) {
        double t = (double)i / RATE;
        ph += 2 * PI * (300 + 1800 * t) / RATE; /* chirp */
        wav_ref[2 * i] = (int16_t)lrint(0.35 * 32767 * sin(ph));
        wav_ref[2 * i + 1] = (int16_t)lrint(32767 * (0.25 * sin(2 * PI * 440 * t) + 0.2 * sin(2 * PI * 1210 * t)));
        put_le16(w + 44 + 4 * i, (uint16_t)wav_ref[2 * i]);
        put_le16(w + 46 + 4 * i, (uint16_t)wav_ref[2 * i + 1]);
    }
    served[2].data = w, served[2].len = 44 + bytes;
}

/* ------------------------------------------------------------------ */
/* Host FLAC service                                                   */

static void *flac_client(void *arg)
{
    int fd = (int)(intptr_t)arg;
    pthread_mutex_lock(&served_lock);
    int which = served_next < 3 ? served_next++ : 2;
    pthread_mutex_unlock(&served_lock);
    const unsigned char *p = served[which].data;
    size_t len = served[which].len;
    while (len) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        p += n;
        len -= (size_t)n;
    }
    qp_sleep(0.25); /* let the guest read everything before the FIN */
    close(fd);
    return NULL;
}

static void *serve(void *arg)
{
    int lfd = (int)(intptr_t)arg;
    for (;;) {
        int fd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            qp_fail(WHO ": accept: %s", strerror(errno));
        }
        pthread_t t;
        if (pthread_create(&t, NULL, flac_client, (void *)(intptr_t)fd))
            qp_fail(WHO ": cannot start a service thread");
        pthread_detach(t);
    }
    return NULL;
}

static void start_service(void)
{
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), one = 1;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(FLAC_PORT)};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (fd < 0 || setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) ||
        bind(fd, (struct sockaddr *)&addr, sizeof addr) || listen(fd, 4))
        qp_fail(WHO ": cannot listen on 127.0.0.1:%d: %s", FLAC_PORT, strerror(errno));
    pthread_t t;
    if (pthread_create(&t, NULL, serve, (void *)(intptr_t)fd)) qp_fail(WHO ": cannot start the service");
    pthread_detach(t);
}

/* ------------------------------------------------------------------ */
/* Guest interaction                                                   */

static struct qp_serial *ser;

/* Run cmd, require expect between its echo and the next prompt; return the
 * seconds from sending to the prompt. */
static double command(const char *cmd, const char *expect, double timeout)
{
    double t0 = qp_now();
    size_t len;
    const char *r = qp_command(ser, cmd, timeout, &len);
    double dt = qp_now() - t0;
    if (!qp_contains(r, len, expect))
        qp_fail(WHO ": '%s' answered without '%s': %s", cmd, expect, qp_tail(r, len, 400));
    return dt;
}

/* ------------------------------------------------------------------ */
/* Recording analysis                                                  */

static const double probe_hz[] = {440, 550, 660, 1000, 1300};
enum { P440, P550, P660, P1000, P1300, NPROBE };

static double goertzel(const double *x, int n, double hz, int rate)
{
    double w = 2 * PI * hz / rate, c = 2 * cos(w), s1 = 0, s2 = 0;
    for (int i = 0; i < n; i++) {
        double s0 = x[i] + c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - c * s1 * s2;
}

/* Tones in mask present, every other probe frequency 20x weaker. */
static bool tones(const double *p, unsigned mask)
{
    double weakest = INFINITY, strongest_other = 0;
    for (int i = 0; i < NPROBE; i++) {
        if (mask >> i & 1) weakest = fmin(weakest, p[i]);
        else strongest_other = fmax(strongest_other, p[i]);
    }
    return weakest > 20 * strongest_other;
}

static uint32_t le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint16_t le16(const unsigned char *p) { return (uint16_t)(p[0] | p[1] << 8); }

/* ------------------------------------------------------------------ */
/* Correlation with the host references                                */

static void fft(double *re, double *im, size_t n, int inverse)
{
    for (size_t i = 1, j = 0; i < n; i++) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            double t = re[i]; re[i] = re[j]; re[j] = t;
            t = im[i]; im[i] = im[j]; im[j] = t;
        }
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        double a = (inverse ? 2 : -2) * PI / (double)len;
        for (size_t i = 0; i < n; i += len)
            for (size_t k = 0; k < len / 2; k++) {
                double c = cos(a * (double)k), s = sin(a * (double)k);
                double *ur = re + i + k, *ui = im + i + k, *vr = re + i + k + len / 2, *vi = im + i + k + len / 2;
                double xr = *vr * c - *vi * s, xi = *vr * s + *vi * c;
                *vr = *ur - xr, *vi = *ui - xi;
                *ur += xr, *ui += xi;
            }
    }
}

/* Best lag of ref (stereo s16, n frames) in the recording (stereo s16,
 * frames) by FFT cross-correlation of the left channels, then the
 * normalized cross-correlation of both channels at that lag. */
static double locate(const int16_t *rec, size_t frames, const int16_t *ref, size_t n, long *at)
{
    size_t m = 1;
    while (m < frames + n) m <<= 1;
    double *ar = calloc(m, sizeof *ar), *ai = calloc(m, sizeof *ai), *br = calloc(m, sizeof *br),
           *bi = calloc(m, sizeof *bi);
    if (!ar || !ai || !br || !bi) qp_fail(WHO ": out of memory");
    for (size_t i = 0; i < frames; i++) ar[i] = rec[2 * i];
    for (size_t i = 0; i < n; i++) br[i] = ref[2 * i];
    fft(ar, ai, m, 0);
    fft(br, bi, m, 0);
    for (size_t i = 0; i < m; i++) {
        double r = ar[i] * br[i] + ai[i] * bi[i], im = ai[i] * br[i] - ar[i] * bi[i];
        ar[i] = r, ai[i] = im; /* A * conj(B) */
    }
    fft(ar, ai, m, 1);
    size_t best = 0;
    for (size_t i = 0; i + n <= frames; i++)
        if (ar[i] > ar[best]) best = i;
    free(ar), free(ai), free(br), free(bi);
    double xy = 0, xx = 0, yy = 0;
    for (size_t i = 0; i < 2 * n; i++) {
        double x = rec[2 * best + i], y = ref[i];
        xy += x * y, xx += x * x, yy += y * y;
    }
    *at = (long)best;
    return xx > 0 && yy > 0 ? xy / sqrt(xx * yy) : 0;
}

static void analyze(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) qp_fail(WHO ": no recording at %s", path);
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *w = qp_alloc((size_t)size + 1);
    if (size < 44 || fread(w, 1, (size_t)size, f) != (size_t)size) qp_fail(WHO ": short recording");
    fclose(f);
    if (memcmp(w, "RIFF", 4) || memcmp(w + 8, "WAVE", 4)) qp_fail(WHO ": recording is not RIFF/WAVE");
    unsigned channels = 0, rate = 0, bits = 0;
    size_t data = 0, data_len = 0;
    for (size_t at = 12; at + 8 <= (size_t)size;) {
        uint32_t len = le32(w + at + 4);
        if (!memcmp(w + at, "fmt ", 4) && at + 24 <= (size_t)size) {
            channels = le16(w + at + 10);
            rate = le32(w + at + 12);
            bits = le16(w + at + 22);
        } else if (!memcmp(w + at, "data", 4)) {
            data = at + 8;
            /* QEMU writes the sizes when it closes the file. */
            data_len = len && data + len <= (size_t)size ? len : (size_t)size - data;
            break;
        }
        at += 8 + len + (len & 1);
    }
    if (!data || channels != 2 || bits != 16 || rate != RATE)
        qp_fail(WHO ": recording format %u ch %u Hz %u bits, want 2 ch %d Hz 16 bits", channels, rate,
                bits, RATE);
    size_t frames = data_len / 4;
    double *mono = qp_alloc(frames * sizeof *mono), win[WIN], x[WIN];
    for (size_t i = 0; i < frames; i++)
        mono[i] = ((int16_t)le16(w + data + 4 * i) + (int16_t)le16(w + data + 4 * i + 2)) / 65536.0;
    for (int i = 0; i < WIN; i++) win[i] = 0.5 - 0.5 * cos(2 * PI * i / (WIN - 1));

    size_t beep = 0, mix = 0, file = 0, audible = 0;
    long first_beep = -1, first_mix = -1, first_file = -1;
    for (size_t at = 0; at + WIN <= frames; at += HOP) {
        double e = 0, p[NPROBE];
        for (int i = 0; i < WIN; i++) {
            e += mono[at + i] * mono[at + i];
            x[i] = mono[at + i] * win[i];
        }
        if (sqrt(e / WIN) < 0.02) continue;
        audible++;
        for (int k = 0; k < NPROBE; k++) p[k] = goertzel(x, WIN, probe_hz[k], RATE);
        long frame = (long)(at / HOP);
        if (tones(p, 1u << P440)) {
            beep++;
            if (first_beep < 0) first_beep = frame;
        } else if (tones(p, 1u << P440 | 1u << P660)) {
            mix++;
            if (first_mix < 0) first_mix = frame;
        } else if (tones(p, 1u << P1000)) {
            file++;
            if (first_file < 0) first_file = frame;
        }
    }
    printf(WHO ": %zu frames recorded, %zu audible 20 ms windows: beep %zu, mix %zu, file %zu\n", frames,
           audible, beep, mix, file);
    /* Nominal windows: (duration - 20 ms) / 10 ms. */
    if (beep < 14) qp_fail(WHO ": 440 Hz beep in %zu windows, want >= 14 of 23", beep);
    if (mix < 29) qp_fail(WHO ": 440+660 Hz mix in %zu windows, want >= 29 of 48", mix);
    if (file < 91) qp_fail(WHO ": 1 kHz file in %zu windows, want >= 91 of 151", file);
    if (!(first_beep < first_mix && first_mix < first_file))
        qp_fail(WHO ": sounds out of order (beep %ld, mix %ld, file %ld)", first_beep, first_mix, first_file);

    int16_t *rec = qp_alloc(frames * 4);
    for (size_t i = 0; i < 2 * frames; i++) rec[i] = (int16_t)le16(w + data + 2 * i);
    long at_opus, at_wav;
    double c_opus = locate(rec, frames, opus_ref, OPUS_FRAMES, &at_opus);
    double c_wav = locate(rec, frames, wav_ref, WAV_FRAMES, &at_wav);
    printf(WHO ": Ogg Opus at %.3f s, correlation %.5f; WAV at %.3f s, correlation %.5f\n", (double)at_opus / RATE,
           c_opus, (double)at_wav / RATE, c_wav);
    if (c_opus < NCC_MIN) qp_fail(WHO ": Ogg Opus playback correlation %.5f < %.2f", c_opus, NCC_MIN);
    if (c_wav < NCC_MIN) qp_fail(WHO ": WAV playback correlation %.5f < %.2f", c_wav, NCC_MIN);
    if (!(at_opus > first_file * HOP && at_wav > at_opus))
        qp_fail(WHO ": Opus at frame %ld and WAV at %ld out of order", at_opus, at_wav);
}

static double echo[3 * ECHO_SAMPLES + 3];
static size_t nechos;

/* Start the next served file and time shell round trips while it plays. */
static void stream_and_time(int samples)
{
    char play[64];
    snprintf(play, sizeof play, "audio-stream-play 10 0 2 2 %d", FLAC_PORT);
    command(play, "stream status 0 ", 30.0);
    for (int i = 0; i < samples; i++) echo[nechos++] = command("shell state", "status=", 5.0);
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

int main(void)
{
    encode_flac();
    served[0].data = flac, served[0].len = flac_len;
    encode_opus();
    encode_wav();
    start_service();

    char dir[] = "/tmp/audio-engine-probe-XXXXXX";
    if (!mkdtemp(dir)) qp_fail(WHO ": mkdtemp: %s", strerror(errno));
    char wav[sizeof dir + 16], audiodev[sizeof dir + 128];
    snprintf(wav, sizeof wav, "%s/out.wav", dir);
    snprintf(audiodev, sizeof audiodev,
             "wav,id=audio0,path=%s,out.frequency=%d,out.channels=2,out.format=s16", wav, RATE);
    const char *extra[] = {"-audiodev", audiodev, "-device", "virtio-sound-pci,audiodev=audio0,vectors=5", NULL};
    struct qp_options opt = {.extra_args = extra};
    struct qp_guest *g = qp_start("assembly-agent-audio", &opt);
    ser = qp_serial(g, false);
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": guest did not reach workspace readiness: %s", qp_tail(b, len, 1200));
    }

    command("beep", "tone playing", 10.0);
    qp_sleep(0.6);
    command("audio-mix-demo", "audio mix status 0", 10.0);
    qp_sleep(0.8);
    stream_and_time(3);
    qp_sleep(2.0); /* the FLAC file ends 1.536 s after its start */
    stream_and_time(ECHO_SAMPLES);
    qp_sleep(2.5); /* the Opus file plays 2 s */
    stream_and_time(ECHO_SAMPLES);
    qp_sleep(2.0); /* the WAV file plays 1.5 s */

    qsort(echo, nechos, sizeof *echo, cmp_double);
    double p99 = echo[(size_t)ceil(0.99 * (double)nechos) - 1];
    printf(WHO ": %zu shell round trips during playback: median %.1f ms, p99 %.1f ms, max %.1f ms\n", nechos,
           echo[nechos / 2] * 1000, p99 * 1000, echo[nechos - 1] * 1000);
    if (p99 >= ECHO_P99) qp_fail(WHO ": shell p99 %.1f ms during playback, limit %.0f ms", p99 * 1000, ECHO_P99 * 1000);

    qp_stop(g);
    analyze(wav);
    unlink(wav);
    rmdir(dir);
    puts(WHO ": PASS");
    return 0;
}

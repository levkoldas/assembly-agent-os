/* opus_vectors_test.c - RFC 6716 section 6 decoder conformance on the
 * official RFC 8251 test vectors in a caller-supplied directory.
 *
 * For every vector and for both stereo and mono output this test does what
 * RFC 6716 section 6.1 / run_vectors.sh prescribe for `opus_demo -d 48000 C`:
 *   1. decode every packet of testvectorNN.bit with lib/media/codec_audio's
 *      opus_dec_packet and require the decoder's final range to equal the
 *      encoder's (stored in the .bit file) for every packet;
 *   2. compare the 48 kHz output with the reference using the opus_compare
 *      metric (tests/opus_compare.c); the vector passes when the quality is
 *      >= 0 against testvectorNN.dec or testvectorNNm.dec (RFC 8251 section
 *      11: the 'm' outputs do not apply the CELT stereo phase inversion,
 *      which this decoder, like the reference, disables for mono output).
 * Before use, each bitstream and reference PCM stream must match its RFC
 * 8251 SHA-1 in assets/spec/opus/SHA1SUMS; any mismatch fails.
 * The RFC recommends quality above 90 at 48 kHz; this test requires it.
 */
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "opus_compare.h"

#define MANIFEST "assets/spec/opus/SHA1SUMS"
#define NVEC 12
#define QUALITY_FLOOR 90.0
#define MAX_FRAME_SAMPLES 5760 /* 120 ms at 48 kHz */

typedef struct {
    uint32_t samples;         /* per channel written by this call */
    uint32_t channels;        /* output channels */
    uint32_t final_range;     /* range coder state after the last frame */
    uint32_t mode;            /* 0 SILK-only, 1 hybrid, 2 CELT-only */
    uint32_t bandwidth;       /* 0 NB .. 4 FB */
    uint32_t frame_samples;   /* per frame */
    uint32_t frames;          /* frames in the packet */
    uint32_t stream_channels; /* 1 or 2 coded channels */
} opus_info_t;

extern const uint32_t opus_dec_state_bytes;
extern int opus_dec_init(void *st, uint32_t channels);
extern int opus_dec_packet(void *st, const uint8_t *packet, uint64_t len, int16_t *pcm,
                       uint64_t capacity, opus_info_t *info);
extern int opus_dec_plc(void *st, int16_t *pcm, uint64_t frame_samples, opus_info_t *info);

/* ---- SHA-1 (RFC 3174) ---------------------------------------------------- */
typedef struct {
    uint32_t h[5];
    uint64_t len;
    uint8_t block[64];
    size_t fill;
} sha1_t;

static uint32_t rol(uint32_t x, int n) { return (x << n) | (x >> (32 - n)); }

static void sha1_block(sha1_t *s, const uint8_t *p)
{
    uint32_t w[80];
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 |
               p[4 * i + 3];
    for (int i = 16; i < 80; i++)
        w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    uint32_t a = s->h[0], b = s->h[1], c = s->h[2], d = s->h[3], e = s->h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20) {
            f = (b & c) | (~b & d);
            k = 0x5A827999;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ED9EBA1;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8F1BBCDC;
        } else {
            f = b ^ c ^ d;
            k = 0xCA62C1D6;
        }
        uint32_t t = rol(a, 5) + f + e + k + w[i];
        e = d;
        d = c;
        c = rol(b, 30);
        b = a;
        a = t;
    }
    s->h[0] += a;
    s->h[1] += b;
    s->h[2] += c;
    s->h[3] += d;
    s->h[4] += e;
}

static void sha1_init(sha1_t *s)
{
    static const uint32_t iv[5] = {0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0};
    memcpy(s->h, iv, sizeof iv);
    s->len = 0;
    s->fill = 0;
}

static void sha1_update(sha1_t *s, const uint8_t *p, size_t n)
{
    s->len += n;
    while (n) {
        size_t take = 64 - s->fill < n ? 64 - s->fill : n;
        memcpy(s->block + s->fill, p, take);
        s->fill += take;
        p += take;
        n -= take;
        if (s->fill == 64) {
            sha1_block(s, s->block);
            s->fill = 0;
        }
    }
}

static void sha1_hex(sha1_t *s, char out[41])
{
    uint64_t bits = s->len * 8;
    uint8_t pad = 0x80;
    sha1_update(s, &pad, 1);
    pad = 0;
    while (s->fill != 56)
        sha1_update(s, &pad, 1);
    uint8_t lenb[8];
    for (int i = 0; i < 8; i++)
        lenb[i] = (uint8_t)(bits >> (56 - 8 * i));
    sha1_update(s, lenb, 8);
    for (int i = 0; i < 5; i++)
        snprintf(out + 8 * i, 9, "%08x", s->h[i]);
}

/* ---- inputs ---------------------------------------------------------------- */
static uint8_t *read_file(int dir, const char *path, size_t *len)
{
    int fd = openat(dir, path, O_RDONLY);
    if (fd < 0)
        return NULL;
    FILE *f = fdopen(fd, "rb");
    if (!f) {
        close(fd);
        return NULL;
    }
    uint8_t *buf = NULL;
    size_t cap = 0, n = 0;
    for (;;) {
        if (n == cap) {
            cap = cap ? cap * 2 : 1 << 20;
            uint8_t *nb = realloc(buf, cap);
            if (!nb) {
                free(buf);
                fclose(f);
                return NULL;
            }
            buf = nb;
        }
        size_t got = fread(buf + n, 1, cap - n, f);
        n += got;
        if (got == 0)
            break;
    }
    if (ferror(f)) {
        free(buf);
        fclose(f);
        return NULL;
    }
    fclose(f);
    *len = n;
    return buf;
}

#define MANIFEST_MAX 64
static struct {
    char name[32];
    char sha1[41];
} manifest[MANIFEST_MAX];
static int manifest_count;

static const char *manifest_sha1(const char *name)
{
    for (int i = 0; i < manifest_count; i++)
        if (strcmp(manifest[i].name, name) == 0)
            return manifest[i].sha1;
    return NULL;
}

static int load_manifest(void)
{
    size_t len;
    uint8_t *text = read_file(AT_FDCWD, MANIFEST, &len);
    if (!text) {
        fprintf(stderr, "cannot read " MANIFEST "\n");
        return -1;
    }
    char *p = (char *)text, *end = p + len;
    while (p < end) {
        char *nl = memchr(p, '\n', (size_t)(end - p));
        char *line_end = nl ? nl : end;
        if (p < line_end && *p != '#') {
            char hex[41], name[32];
            if (manifest_count == MANIFEST_MAX || line_end - p > 100 ||
                sscanf(p, "%40[0-9a-f]  %31s", hex, name) != 2 || strlen(hex) != 40) {
                fprintf(stderr, "malformed manifest line\n");
                free(text);
                return -1;
            }
            strcpy(manifest[manifest_count].sha1, hex);
            strcpy(manifest[manifest_count].name, name);
            manifest_count++;
        }
        p = line_end + 1;
    }
    free(text);
    /* The RFC 8251 list: 12 bitstreams and 24 reference outputs. */
    for (int v = 1; v <= NVEC; v++) {
        static const char *suffix[3] = {".bit", ".dec", "m.dec"};
        for (int k = 0; k < 3; k++) {
            char name[32];
            snprintf(name, sizeof name, "testvector%02d%s", v, suffix[k]);
            if (!manifest_sha1(name)) {
                fprintf(stderr, "manifest lacks %s\n", name);
                return -1;
            }
        }
    }
    return manifest_count == 3 * NVEC ? 0 : -1;
}

static uint8_t *read_vector(int dir, const char *name, size_t *len)
{
    uint8_t *data = read_file(dir, name, len);
    if (!data) {
        fprintf(stderr, "cannot read %s in the Opus vector directory\n", name);
        return NULL;
    }
    sha1_t h;
    sha1_init(&h);
    sha1_update(&h, data, *len);
    char hex[41];
    sha1_hex(&h, hex);
    const char *expected = manifest_sha1(name);
    if (strcmp(hex, expected) != 0) {
        fprintf(stderr, "%s: SHA-1 %s != RFC 8251 %s\n", name, hex, expected);
        free(data);
        return NULL;
    }
    return data;
}

/* The official reference is 48 kHz stereo s16le, native sample order on
 * the x86-64 host. Read and hash it without a conversion buffer. */
static int16_t *load_reference(int dir, const char *name, size_t *frames)
{
    size_t len;
    uint8_t *data = read_vector(dir, name, &len);
    if (!data)
        return NULL;
    const size_t stride = 2 * sizeof(int16_t);
    if (!len || len % stride) {
        fprintf(stderr, "%s: expected complete stereo PCM frames\n", name);
        free(data);
        return NULL;
    }
    *frames = len / stride;
    return (int16_t *)data;
}

/* ---- decoding job ---------------------------------------------------------- */
typedef struct {
    int vec;
    int channels;
    const uint8_t *bit;
    size_t bit_len;
    const int16_t *ref, *ref_m;
    size_t ref_frames;
    /* results */
    int ok;
    long packets, range_mismatch;
    double q_std, q_m;
    char error[160];
} job_t;

static void run_job(job_t *j)
{
    void *st = aligned_alloc(64, (opus_dec_state_bytes + 63) / 64 * 64);
    size_t out_cap = j->ref_frames + MAX_FRAME_SAMPLES;
    int16_t *out = malloc(out_cap * (size_t)j->channels * sizeof(int16_t));
    size_t out_frames = 0;
    j->ok = 0;
    if (!st || !out) {
        snprintf(j->error, sizeof j->error, "out of memory");
        goto done;
    }
    if (opus_dec_init(st, (uint32_t)j->channels) != 0) {
        snprintf(j->error, sizeof j->error, "opus_dec_init failed");
        goto done;
    }
    size_t pos = 0;
    uint32_t last_samples = 960;
    while (pos < j->bit_len) {
        if (j->bit_len - pos < 8) {
            snprintf(j->error, sizeof j->error, "truncated packet header");
            goto done;
        }
        const uint8_t *h = j->bit + pos;
        uint32_t len = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];
        uint32_t rng = (uint32_t)h[4] << 24 | (uint32_t)h[5] << 16 | (uint32_t)h[6] << 8 | h[7];
        pos += 8;
        if (len > j->bit_len - pos || out_frames + MAX_FRAME_SAMPLES > out_cap) {
            snprintf(j->error, sizeof j->error, "packet %ld overruns the input", j->packets);
            goto done;
        }
        opus_info_t info;
        int st_code;
        if (len == 0) {
            st_code = opus_dec_plc(st, out + out_frames * (size_t)j->channels, last_samples, &info);
        } else {
            st_code = opus_dec_packet(st, j->bit + pos, len, out + out_frames * (size_t)j->channels,
                                  MAX_FRAME_SAMPLES, &info);
            if (st_code == 0 && info.final_range != rng)
                j->range_mismatch++;
        }
        if (st_code != 0) {
            snprintf(j->error, sizeof j->error, "packet %ld: status %d", j->packets, st_code);
            goto done;
        }
        last_samples = info.samples;
        out_frames += info.samples;
        pos += len;
        j->packets++;
    }
    if (j->range_mismatch) {
        snprintf(j->error, sizeof j->error, "%ld of %ld packets: final range mismatch",
                 j->range_mismatch, j->packets);
        goto done;
    }
    double err;
    if (opus_compare_48k(j->ref, j->ref_frames, out, out_frames, j->channels, &j->q_std, &err) ||
        opus_compare_48k(j->ref_m, j->ref_frames, out, out_frames, j->channels, &j->q_m, &err)) {
        snprintf(j->error, sizeof j->error, "sample count %zu != reference %zu", out_frames,
                 j->ref_frames);
        goto done;
    }
    double best = j->q_std > j->q_m ? j->q_std : j->q_m;
    if (best < QUALITY_FLOOR) {
        snprintf(j->error, sizeof j->error, "quality %.1f below %.0f", best, QUALITY_FLOOR);
        goto done;
    }
    j->ok = 1;
done:
    free(st);
    free(out);
}

static job_t jobs[2 * NVEC];
static int next_job;
static pthread_mutex_t job_lock = PTHREAD_MUTEX_INITIALIZER;

static void *worker(void *arg)
{
    (void)arg;
    for (;;) {
        pthread_mutex_lock(&job_lock);
        int k = next_job < 2 * NVEC ? next_job++ : -1;
        pthread_mutex_unlock(&job_lock);
        if (k < 0)
            return NULL;
        run_job(&jobs[k]);
    }
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s <opus_newvectors-directory>\n", argv[0]);
        return 2;
    }
    if (load_manifest())
        return 1;
    int dir = open(argv[1], O_RDONLY | O_DIRECTORY);
    if (dir < 0) {
        perror(argv[1]);
        return 1;
    }
    static uint8_t *bits[NVEC];
    static size_t bit_len[NVEC];
    static int16_t *ref[NVEC], *ref_m[NVEC];
    static size_t ref_frames[NVEC];
    int fail = 0;
    for (int v = 0; v < NVEC; v++) {
        char name[32];
        snprintf(name, sizeof name, "testvector%02d.bit", v + 1);
        bits[v] = read_vector(dir, name, &bit_len[v]);
        if (!bits[v])
            return 1;
        snprintf(name, sizeof name, "testvector%02d.dec", v + 1);
        ref[v] = load_reference(dir, name, &ref_frames[v]);
        if (!ref[v])
            return 1;
        char mname[32];
        snprintf(mname, sizeof mname, "testvector%02dm.dec", v + 1);
        if (strcmp(manifest_sha1(mname), manifest_sha1(name)) == 0) {
            ref_m[v] = ref[v]; /* RFC 8251 lists identical hashes */
        } else {
            size_t mf = 0;
            ref_m[v] = load_reference(dir, mname, &mf);
            if (!ref_m[v] || mf != ref_frames[v])
                return 1;
        }
        for (int c = 0; c < 2; c++) {
            job_t *j = &jobs[2 * v + c];
            j->vec = v + 1;
            j->channels = 2 - c;
            j->bit = bits[v];
            j->bit_len = bit_len[v];
            j->ref = ref[v];
            j->ref_m = ref_m[v];
            j->ref_frames = ref_frames[v];
        }
    }
    close(dir);
    enum { THREADS = 8 };
    pthread_t th[THREADS];
    for (int t = 0; t < THREADS; t++)
        if (pthread_create(&th[t], NULL, worker, NULL) != 0) {
            fprintf(stderr, "pthread_create failed\n");
            return 1;
        }
    for (int t = 0; t < THREADS; t++)
        pthread_join(th[t], NULL);
    long packets = 0;
    for (int k = 0; k < 2 * NVEC; k++) {
        job_t *j = &jobs[k];
        packets += j->packets;
        if (j->ok)
            printf("testvector%02d %s: %ld packets, final range ok, quality %.1f (.dec) %.1f (m.dec)\n",
                   j->vec, j->channels == 2 ? "stereo" : "mono  ", j->packets, j->q_std, j->q_m);
        else {
            fprintf(stderr, "testvector%02d %s: FAIL: %s\n", j->vec,
                    j->channels == 2 ? "stereo" : "mono", j->error);
            fail = 1;
        }
    }
    if (fail)
        return 1;
    printf("opus_vectors_test: all %d decodes pass (%ld packets)\n", 2 * NVEC, packets);
    return 0;
}

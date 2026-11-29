/* FLAC encode/decode round trip, STREAMINFO MD5 (RFC 9639 section 8.2) and
 * cross-checks against the host reference `flac` 1.x tool. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern long flac_encode(const int16_t *, uint64_t, uint64_t, uint64_t,
                        uint8_t *, uint64_t, uint64_t *, uint64_t);
extern long flac_decode(const uint8_t *, uint64_t, int32_t *, uint64_t,
                        uint8_t *);
extern long codec_audio_self_test(void);
extern int md5(const void *, uint64_t, uint8_t[16]);

enum { FLAC_E_FORMAT = 2, FLAC_E_MD5 = 6, F_MD5 = 1, F_MD5_OK = 2 };
enum { INFO_FLAGS = 12, INFO_MD5 = 32, INFO_SAMPLES = 72 };

static unsigned failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL: " __VA_ARGS__); \
    fputc('\n', stderr); failures++; } } while (0)

static char dir[4096];
static char tmp_a[4200], tmp_b[4200];

static uint32_t info_u32(const uint8_t *info, int off)
{
    uint32_t v;
    memcpy(&v, info + off, 4);
    return v;
}

static uint64_t info_u64(const uint8_t *info, int off)
{
    uint64_t v;
    memcpy(&v, info + off, 8);
    return v;
}

static uint64_t rng = 0x243F6A8885A308D3ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 32);
}

/* FLAC frame CRC-16: polynomial 0x8005, initial value 0, MSB first. */
static uint16_t crc16(const uint8_t *p, size_t n)
{
    uint16_t c = 0;
    for (size_t i = 0; i < n; i++) {
        c ^= (uint16_t)(p[i] << 8);
        for (int b = 0; b < 8; b++)
            c = (uint16_t)(c & 0x8000 ? (c << 1) ^ 0x8005 : c << 1);
    }
    return c;
}

/* Byte offset of the first frame: skip "fLaC" and every metadata block. */
static size_t first_frame(const uint8_t *s, size_t len)
{
    size_t p = 4;
    for (;;) {
        if (p + 4 > len) return 0;
        uint8_t hdr = s[p];
        size_t blen = (size_t)s[p + 1] << 16 | (size_t)s[p + 2] << 8 | s[p + 3];
        p += 4 + blen;
        if (hdr & 0x80) return p;
    }
}

static int write_file(const char *path, const void *data, size_t n)
{
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    int ok = fwrite(data, 1, n, f) == n;
    return fclose(f) == 0 && ok;
}

static uint8_t *read_file(const char *path, size_t *n)
{
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    size_t cap = 1 << 16, len = 0;
    uint8_t *b = malloc(cap);
    while (b) {
        size_t r = fread(b + len, 1, cap - len, f);
        len += r;
        if (len < cap) break;
        uint8_t *nb = realloc(b, cap *= 2);
        if (!nb) { free(b); b = NULL; }
        else b = nb;
    }
    fclose(f);
    *n = len;
    return b;
}

static int make_temp(char *buf)
{
    snprintf(buf, 4200, "%s/codec_audio_rt_XXXXXX", dir);
    int fd = mkstemp(buf);
    if (fd < 0) return 0;
    close(fd);
    return 1;
}

static int run(const char *cmd)
{
    int r = system(cmd);
    return r == 0;
}

/* Encode with the host reference encoder from signed little-endian raw
 * samples, then decode with flac_decode: samples must match and the
 * reference encoder's STREAMINFO MD5 must verify. */
static void reference_stream(int bps, int ch, int n)
{
    int bytes = bps / 8;
    size_t slots = (size_t)n * ch;
    uint8_t *raw = malloc(slots * bytes);
    int32_t *want = malloc(slots * sizeof *want);
    int32_t *got = malloc(slots * sizeof *got);
    if (!raw || !want || !got) { failures++; goto out; }
    for (size_t i = 0; i < slots; i++) {
        /* tonal component plus noise so LPC, residual and stereo paths run */
        int32_t lim = 1 << (bps - 1);
        int32_t v = (int32_t)((int64_t)(lim / 2) * (int32_t)((i / ch * 37 % 400) - 200) / 200);
        v += (int32_t)(rnd() % (uint32_t)(lim / 8)) - lim / 16;
        if (i % ch) v = -v / 2 + (int32_t)(rnd() % 7);
        if (v >= lim) v = lim - 1;
        if (v < -lim) v = -lim;
        want[i] = v;
        for (int b = 0; b < bytes; b++) raw[i * bytes + b] = (uint8_t)((uint32_t)v >> (8 * b));
    }
    char cmd[9000];
    if (!make_temp(tmp_a) || !make_temp(tmp_b)) { failures++; goto out; }
    CHECK(write_file(tmp_a, raw, slots * bytes), "write raw");
    snprintf(cmd, sizeof cmd,
             "flac -s -f --force-raw-format --endian=little --sign=signed "
             "--channels=%d --bps=%d --sample-rate=44100 -o '%s' '%s'",
             ch, bps, tmp_b, tmp_a);
    CHECK(run(cmd), "reference flac encode bps=%d ch=%d", bps, ch);
    size_t len = 0;
    uint8_t *stream = read_file(tmp_b, &len);
    if (!stream) { failures++; goto out; }
    uint8_t info[128];
    memset(info, 0, sizeof info);
    long st = flac_decode(stream, len, got, slots, info);
    CHECK(st == 0, "decode reference stream bps=%d ch=%d: %ld", bps, ch, st);
    CHECK(info_u32(info, INFO_FLAGS) == (F_MD5 | F_MD5_OK),
          "reference MD5 not verified bps=%d ch=%d flags=%u", bps, ch,
          info_u32(info, INFO_FLAGS));
    CHECK(info_u64(info, INFO_SAMPLES) == (uint64_t)n, "reference sample count");
    CHECK(!memcmp(got, want, slots * sizeof *got), "reference samples bps=%d ch=%d", bps, ch);
    free(stream);
out:
    unlink(tmp_a);
    unlink(tmp_b);
    free(raw); free(want); free(got);
}

int main(int argc, char **argv)
{
    (void)argc;
    snprintf(dir, sizeof dir, "%s", argv[0]);
    char *slash = strrchr(dir, '/');
    if (slash) *slash = 0;
    else snprintf(dir, sizeof dir, ".");

    enum { N = 8192, CH = 2 };
    static int16_t pcm[N * CH];
    for (int i = 0; i < N; i++) {
        pcm[i * 2] = (int16_t)((i * 97) % 20000 - 10000);
        pcm[i * 2 + 1] = (int16_t)((i * 53) % 16000 - 8000);
    }
    uint8_t *stream = malloc(1 << 20);
    uint8_t *copy = malloc(1 << 20);
    int32_t *decoded = malloc((size_t)N * CH * 2 * sizeof(int32_t));
    uint8_t info[128];
    memset(info, 0, sizeof info);
    if (!stream || !copy || !decoded) return 1;

    long self = codec_audio_self_test();
    CHECK(self == 0, "codec self-test failed at case %ld", self);

    uint64_t written = 0;
    long st = flac_encode(pcm, N, CH, 44100, stream, 1 << 20, &written, 0);
    if (st != 0 || written == 0) {
        fprintf(stderr, "flac encode %ld %llu\n", st, (unsigned long long)written);
        return 1;
    }

    /* STREAMINFO MD5 (block bytes 18..33) is the MD5 of the PCM bytes. */
    uint8_t digest[16];
    CHECK(md5(pcm, sizeof pcm, digest) == 0, "md5 status");
    CHECK(!memcmp(stream + 26, digest, 16), "STREAMINFO MD5 != md5(pcm)");

    st = flac_decode(stream, written, decoded, (uint64_t)N * CH, info);
    CHECK(st == 0, "flac decode %ld", st);
    for (int i = 0; i < N * CH; i++)
        if (decoded[i] != pcm[i]) {
            fprintf(stderr, "sample %d: %d vs %d\n", i, decoded[i], pcm[i]);
            return 1;
        }
    uint32_t sample_rate = info_u32(info, 0), channels = info_u32(info, 4),
             bps = info_u32(info, 8);
    uint64_t total = info_u64(info, 16);
    CHECK(sample_rate == 44100 && channels == CH && bps == 16 && total == N,
          "info %u %u %u %llu", sample_rate, channels, bps, (unsigned long long)total);
    CHECK(info_u32(info, INFO_FLAGS) == (F_MD5 | F_MD5_OK), "MD5 not verified");
    CHECK(!memcmp(info + INFO_MD5, digest, 16), "flac_info MD5 field");

    /* Zero MD5 means "not computed": decodes, never claims verification. */
    memcpy(copy, stream, written);
    memset(copy + 26, 0, 16);
    st = flac_decode(copy, written, decoded, (uint64_t)N * CH, info);
    CHECK(st == 0, "zero-MD5 stream status %ld", st);
    CHECK(info_u32(info, INFO_FLAGS) == 0, "zero-MD5 flags %u", info_u32(info, INFO_FLAGS));
    CHECK(info_u64(info, INFO_SAMPLES) == N, "zero-MD5 samples");

    /* Early stop (max_frames): existing status, MD5 not claimed verified. */
    memset(info, 0, sizeof info);
    uint32_t one = 1;
    memcpy(info + 92, &one, 4);
    st = flac_decode(stream, written, decoded, (uint64_t)N * CH, info);
    CHECK(st == 5, "max_frames status %ld", st);
    CHECK(info_u32(info, INFO_FLAGS) == F_MD5, "max_frames flags %u", info_u32(info, INFO_FLAGS));
    memset(info, 0, sizeof info);
    st = flac_decode(stream, written, decoded, 4096 * CH, info);
    CHECK(st == 3, "capacity status %ld", st);
    CHECK(info_u32(info, INFO_FLAGS) == F_MD5, "capacity flags %u", info_u32(info, INFO_FLAGS));

    /* Host reference decoder accepts our stream (`flac -t` checks frame CRCs
     * and the STREAMINFO MD5) and decodes it to the original samples. */
    {
        char cmd[9000];
        if (!make_temp(tmp_a) || !make_temp(tmp_b)) return 1;
        CHECK(write_file(tmp_a, stream, written), "write stream");
        snprintf(cmd, sizeof cmd, "flac -t -s '%s'", tmp_a);
        CHECK(run(cmd), "flac -t rejected encoder output");
        snprintf(cmd, sizeof cmd,
                 "flac -d -s -f --force-raw-format --endian=little --sign=signed -o '%s' '%s'",
                 tmp_b, tmp_a);
        CHECK(run(cmd), "flac -d failed");
        size_t rlen = 0;
        uint8_t *raw = read_file(tmp_b, &rlen);
        CHECK(raw && rlen == sizeof pcm && !memcmp(raw, pcm, sizeof pcm),
              "flac -d samples differ (%zu bytes)", rlen);
        free(raw);
        unlink(tmp_a);
        unlink(tmp_b);
    }

    /* Corrupted samples with a recomputed frame CRC-16: only the MD5 can
     * detect it.  One mono frame of full-scale noise makes the encoder
     * choose a VERBATIM subframe, so flipping a bit of a stored sample keeps
     * the frame well formed. */
    {
        enum { M = 4096 };
        static int16_t noise[M];
        for (int i = 0; i < M; i++) noise[i] = (int16_t)rnd();
        uint64_t wn = 0;
        st = flac_encode(noise, M, 1, 48000, stream, 1 << 20, &wn, M);
        CHECK(st == 0, "noise encode %ld", st);
        size_t f = first_frame(stream, wn);
        /* header: sync(2) bs/rate(1) ch/bps(1) frame#(1) CRC-8(1) */
        CHECK(f && f + 6 + 1 + 2 * M + 2 == wn, "noise stream is one verbatim frame");
        CHECK(stream[f + 6] == 0x02, "subframe type 0x%02x is not VERBATIM", stream[f + 6]);
        st = flac_decode(stream, wn, decoded, M, info);
        CHECK(st == 0 && info_u32(info, INFO_FLAGS) == (F_MD5 | F_MD5_OK), "noise decode");

        size_t sample_byte = f + 6 + 1 + 2 * 1000; /* MSB of sample 1000 */
        stream[sample_byte] ^= 0x10;
        uint16_t c = crc16(stream + f, wn - 2 - f);
        stream[wn - 2] = (uint8_t)(c >> 8);
        stream[wn - 1] = (uint8_t)c;
        st = flac_decode(stream, wn, decoded, M, info);
        CHECK(st == FLAC_E_MD5, "corrupted sample status %ld (want %d)", st, FLAC_E_MD5);
        CHECK(info_u64(info, INFO_SAMPLES) == M, "corrupted sample count");
        CHECK(info_u32(info, INFO_FLAGS) == F_MD5, "corrupted flags %u", info_u32(info, INFO_FLAGS));
        CHECK(decoded[1000] == (noise[1000] ^ 0x1000), "corrupted sample value");

        /* Same bytes without CRC repair are a CRC failure, not an MD5 one. */
        stream[wn - 1] ^= 1;
        st = flac_decode(stream, wn, decoded, M, info);
        CHECK(st == FLAC_E_FORMAT, "bad CRC status %ld", st);
        stream[wn - 1] ^= 1;

        /* The reference decoder agrees that only the MD5 is wrong. */
        char cmd[9000];
        if (!make_temp(tmp_a)) return 1;
        CHECK(write_file(tmp_a, stream, wn), "write corrupted stream");
        snprintf(cmd, sizeof cmd, "flac -t -s '%s' 2>/dev/null", tmp_a);
        CHECK(!run(cmd), "flac -t accepted the corrupted stream");
        unlink(tmp_a);
    }

    /* Decoder MD5 serialisation for 8/16/24-bit, mono and stereo, against
     * streams produced by the reference encoder. */
    reference_stream(8, 1, 5000);
    reference_stream(8, 2, 5000);
    reference_stream(16, 2, 9000);
    reference_stream(24, 1, 7000);
    reference_stream(24, 2, 7000);

    /* Insufficient output capacity is rejected before writing. */
    uint64_t small_written = 123;
    CHECK(flac_encode(pcm, N, CH, 44100, stream, 16, &small_written, 256) == 3 &&
              small_written == 0, "capacity not rejected");

    free(stream); free(copy); free(decoded);
    if (failures) {
        fprintf(stderr, "codec_audio: %u failures\n", failures);
        return 1;
    }
    puts("codec_audio: FLAC round-trip, MD5 and reference flac checks passed");
    return 0;
}

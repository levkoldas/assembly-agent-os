/* audio-playback-test: container -> decoded PCM through lib/media/audio_stream.asm
 * (the playback pipeline of apps/player.asm) and the peak pyramid
 * (lib/media/peaks.asm), against host references (host equipment only).
 *
 * Fixtures are made by the Makefile rule with the host ffmpeg; the
 * references are ffmpeg's decodes to raw PCM (WAV s16/s24/f32, FLAC 16 and
 * 24 bit natively, in Ogg and in Matroska) and, for Ogg Opus, a decode with
 * libogg + libopus written here per RFC 7845 (pre-skip dropped, the stream
 * cut at the last page's granule position).
 *
 * Every run streams the file through the DMX_NEED window protocol: each
 * window holds at most AST_WINDOW_MIN bytes and ends right before a
 * PROT_NONE page, so any read past it faults.  The kind comes from
 * media_sniff.  Checks:
 *   1. WAV, FLAC, Ogg FLAC, Matroska FLAC: every sample bit-exact (f32
 *      output scaled back to the integer source), frame count and
 *      AST_TOTAL exact, positions contiguous from 0.
 *   2. Ogg Opus: exactly the reference length (pre-skip and end trimming),
 *      every sample within OPUS_TOL LSB of libopus's float-build s16 output.
 *      The same Opus stream remuxed into WebM (CodecDelay, DiscardPadding)
 *      decodes bit-identically to the Ogg file.
 *   3. Seeks to random targets: the first delivered frame is the target and
 *      the samples equal the reference there (exact formats); Opus after
 *      its pre-roll reproduces the sequential decode within SEEK_SNR_DB
 *      (Ogg at the exact position, WebM within one 1 ms block-timestamp
 *      tick, the precision Matroska muxers store).
 *   4. Damage: a corrupted byte in a native FLAC frame or an Ogg Opus page
 *      is skipped and counted (Opus: at most two pages, 2 s at ffmpeg's page
 *      duration, are lost), every delivered block of FLAC still matches the
 *      reference at its reported position; a truncated FLAC file ends after
 *      its last complete frame.
 *   5. Peaks: the pyramid over a decode equals a direct min/max computation
 *      at every level, with ample storage (256-frame buckets) and with
 *      small storage (repeated level shifts, doubled bucket width).
 *
 * usage: audio_playback_test <fixture dir>
 */
#define _GNU_SOURCE
#include <math.h>
#include <ogg/ogg.h>
#include <opus/opus.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { DMX_OK, DMX_NEED, DMX_END, DMX_E_ARGS, DMX_E_FORMAT, DMX_E_TRUNC, DMX_E_UNSUP, DMX_E_CRC, DMX_E_CAP,
       AST_E_DECODE };
enum { KIND_OGG = 8, KIND_WAV = 9, KIND_FLAC = 10, KIND_WEBM = 7 };

/* lib/media/audio_stream.inc */
#define AST_WINDOW_MIN 524288u
#define AST_DMX 2624
#define F_U32(st, off) (*(uint32_t *)((uint8_t *)(st) + (off)))
#define F_U64(st, off) (*(uint64_t *)((uint8_t *)(st) + (off)))
#define AST_CHANNELS (AST_DMX + 12)
#define AST_RATE (AST_DMX + 16)
#define AST_BPS (AST_DMX + 20)
#define AST_ERRORS (AST_DMX + 28)
#define AST_TOTAL (AST_DMX + 32)
#define AST_OUT (AST_DMX + 56)
#define AST_OUT_FRAMES (AST_DMX + 64)
#define AST_OUT_POS (AST_DMX + 72)
#define DMX_WIN_PTR 0
#define DMX_WIN_LEN 8
#define DMX_WIN_OFF 16
#define DMX_NEED_OFF 40
#define DMX_NEED_LEN 48

extern const uint32_t astream_state_bytes, astream_work_bytes;
int astream_open(void *, uint32_t, uint64_t, uint64_t, void *);
int astream_headers(void *);
int astream_read(void *);
int astream_seek(void *, uint64_t);
uint32_t media_sniff(const void *, uint64_t, uint32_t);

/* lib/media/peaks.inc */
typedef struct {
    float *store;
    uint32_t cap0, levels, width, ch, open_n;
    float open_min, open_max;
    uint32_t pad;
    uint64_t frames;
    uint32_t count[32];
} peaks_t;
_Static_assert(sizeof(peaks_t) == 176, "PK_SIZE");
int peaks_init(peaks_t *, void *, uint64_t, uint32_t);
void peaks_add(peaks_t *, const float *, uint64_t);

#define OPUS_TOL 2
#define SEEK_SNR_DB 30.0

static int failures;
#define CHECK(c, ...)                                                                              \
    do {                                                                                           \
        if (!(c)) {                                                                                \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                 \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fputc('\n', stderr);                                                                   \
            if (++failures > 30) exit(1);                                                          \
        }                                                                                          \
    } while (0)

static const char *dir;
static uint64_t rng = 0x2545F4914F6CDD1Dull;
static uint64_t rnd(void)
{
    rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17;
    return rng;
}

static uint8_t *load(const char *name, size_t *len)
{
    char path[512];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "missing fixture %s\n", path);
        exit(1);
    }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)n + 1);
    if (fread(b, 1, (size_t)n, f) != (size_t)n) exit(1);
    fclose(f);
    *len = (size_t)n;
    return b;
}

/* ------------------------------------------------------------ driver --- */
struct run {
    const uint8_t *file;
    size_t size;
    uint8_t *st, *work, *win, *win_end; /* win_end: first PROT_NONE byte */
    size_t win_cap;
};

static void run_init(struct run *r, const uint8_t *file, size_t size)
{
    memset(r, 0, sizeof *r);
    r->file = file, r->size = size;
    r->st = aligned_alloc(64, (astream_state_bytes + 63) & ~63u);
    r->work = aligned_alloc(64, astream_work_bytes);
    size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    r->win_cap = AST_WINDOW_MIN;
    size_t span = (r->win_cap + pg - 1) / pg * pg;
    r->win = mmap(NULL, span + pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (r->win == MAP_FAILED) exit(1);
    mprotect(r->win + span, pg, PROT_NONE);
    r->win_end = r->win + span;
}

static void run_free(struct run *r)
{
    size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    munmap(r->win, (r->win_end - r->win) + pg);
    free(r->st), free(r->work);
}

/* Load the window the demuxer asked for, flush against the guard page. */
static void serve(struct run *r)
{
    uint64_t off = F_U64(r->st, DMX_NEED_OFF), len = F_U64(r->st, DMX_NEED_LEN);
    CHECK(len >= 1 && len <= r->win_cap && off + len <= r->size, "NEED [%llu, +%llu) of %zu",
          (unsigned long long)off, (unsigned long long)len, r->size);
    size_t n = r->size - off < r->win_cap ? r->size - off : r->win_cap;
    uint8_t *p = r->win_end - n;
    memcpy(p, r->file + off, n);
    F_U64(r->st, DMX_WIN_PTR) = (uint64_t)(uintptr_t)p;
    F_U64(r->st, DMX_WIN_LEN) = n;
    F_U64(r->st, DMX_WIN_OFF) = off;
}

static int open_stream(struct run *r)
{
    uint32_t kind = media_sniff(r->file, r->size < 1445 ? r->size : 1445, 0);
    int st = astream_open(r->st, kind, r->size, r->win_cap, r->work);
    if (st) return st;
    while ((st = astream_headers(r->st)) == DMX_NEED) serve(r);
    return st;
}

static int step(struct run *r)
{
    int st;
    while ((st = astream_read(r->st)) == DMX_NEED) serve(r);
    return st;
}

static int seek(struct run *r, uint64_t target)
{
    int st;
    while ((st = astream_seek(r->st, target)) == DMX_NEED) serve(r);
    return st;
}

struct pcm {
    float *f;
    size_t frames, cap;
    unsigned ch;
};
static void pcm_add(struct pcm *p, const float *f, size_t n)
{
    if (p->frames + n > p->cap) {
        p->cap = (p->frames + n) * 2;
        p->f = realloc(p->f, p->cap * p->ch * sizeof *p->f);
    }
    memcpy(p->f + p->frames * p->ch, f, n * p->ch * sizeof *f);
    p->frames += n;
}

/* Decode a whole file; positions must be contiguous from 0. */
static int decode_all(const uint8_t *file, size_t size, struct pcm *out, uint32_t *errors, const char *name)
{
    struct run r;
    run_init(&r, file, size);
    int st = open_stream(&r);
    CHECK(st == DMX_OK, "%s: headers status %d", name, st);
    if (st) return run_free(&r), -1;
    memset(out, 0, sizeof *out);
    out->ch = F_U32(r.st, AST_CHANNELS);
    while ((st = step(&r)) == DMX_OK) {
        uint64_t pos = F_U64(r.st, AST_OUT_POS);
        CHECK(pos == out->frames, "%s: block at %llu, want %zu", name, (unsigned long long)pos, out->frames);
        pcm_add(out, (const float *)(uintptr_t)F_U64(r.st, AST_OUT), F_U32(r.st, AST_OUT_FRAMES));
    }
    CHECK(st == DMX_END, "%s: read ended with %d", name, st);
    if (errors) *errors = F_U32(r.st, AST_ERRORS);
    else CHECK(F_U32(r.st, AST_ERRORS) == 0, "%s: %u damaged units", name, F_U32(r.st, AST_ERRORS));
    uint64_t total = F_U64(r.st, AST_TOTAL);
    CHECK(total == 0 || total == out->frames, "%s: AST_TOTAL %llu, decoded %zu", name, (unsigned long long)total,
          out->frames);
    run_free(&r);
    return 0;
}

/* Reference raw PCM made by ffmpeg: s16, s32 (24-bit << 8) or f32. */
struct ref {
    void *p;
    size_t frames;
    unsigned ch, fmt; /* 16, 24 or 32 (float) */
};
static void ref_load(struct ref *r, const char *raw, unsigned ch, unsigned fmt)
{
    size_t n;
    r->p = load(raw, &n);
    r->ch = ch, r->fmt = fmt;
    r->frames = n / (ch * (fmt == 16 ? 2u : 4u));
}
static int32_t ref_int(const struct ref *r, size_t i)
{
    if (r->fmt == 16) return ((const int16_t *)r->p)[i];
    return ((const int32_t *)r->p)[i] >> 8;
}
static int sample_eq(const struct ref *r, size_t i, float v)
{
    if (r->fmt == 32) return !memcmp(&((const float *)r->p)[i], &v, 4);
    double s = ldexp(v, r->fmt == 16 ? 15 : 23);
    return s == (double)ref_int(r, i);
}

static void check_exact(const char *file, const char *raw, unsigned ch, unsigned fmt, unsigned rate)
{
    size_t size;
    uint8_t *b = load(file, &size);
    struct ref ref;
    ref_load(&ref, raw, ch, fmt);
    struct pcm out;
    if (decode_all(b, size, &out, NULL, file)) return;
    CHECK(out.ch == ch, "%s: %u channels", file, out.ch);
    CHECK(out.frames == ref.frames, "%s: %zu frames, reference %zu", file, out.frames, ref.frames);
    size_t n = (out.frames < ref.frames ? out.frames : ref.frames) * ch, bad = 0;
    for (size_t i = 0; i < n; i++)
        if (!sample_eq(&ref, i, out.f[i]) && bad++ < 3)
            fprintf(stderr, "%s: sample %zu = %.9g\n", file, i, out.f[i]);
    CHECK(bad == 0, "%s: %zu samples differ", file, bad);

    /* seeks */
    struct run r;
    run_init(&r, b, size);
    CHECK(open_stream(&r) == DMX_OK, "%s: reopen", file);
    CHECK(F_U32(r.st, AST_RATE) == rate, "%s: rate %u", file, F_U32(r.st, AST_RATE));
    for (int t = 0; t < 12; t++) {
        uint64_t target = t == 0 ? 0 : t == 1 ? ref.frames - 1 : rnd() % ref.frames;
        int st = seek(&r, target);
        CHECK(st == DMX_OK, "%s: seek %llu status %d", file, (unsigned long long)target, st);
        st = step(&r);
        CHECK(st == DMX_OK && F_U64(r.st, AST_OUT_POS) == target, "%s: after seek %llu: %d at %llu", file,
              (unsigned long long)target, st, (unsigned long long)F_U64(r.st, AST_OUT_POS));
        if (st) continue;
        const float *f = (const float *)(uintptr_t)F_U64(r.st, AST_OUT);
        size_t k = F_U32(r.st, AST_OUT_FRAMES) * ch;
        for (size_t i = 0; i < k; i++)
            if (!sample_eq(&ref, target * ch + i, f[i])) {
                CHECK(0, "%s: seek %llu sample %zu differs", file, (unsigned long long)target, i);
                break;
            }
    }
    run_free(&r);
    printf("%s: %zu frames exact, seeks exact\n", file, out.frames);
    free(out.f), free(ref.p), free(b);
}

/* Decode keeping every block with its position (gaps allowed). */
struct blocks {
    uint64_t *pos;
    uint32_t *len;
    float **data;
    size_t n, cap, delivered;
    uint64_t end;
    uint32_t errors;
};
static void blocks_free(struct blocks *d)
{
    for (size_t i = 0; i < d->n; i++) free(d->data[i]);
    free(d->pos), free(d->len), free(d->data);
}
static int decode_blocks(const uint8_t *file, size_t size, struct blocks *d, const char *name)
{
    struct run r;
    run_init(&r, file, size);
    memset(d, 0, sizeof *d);
    int st = open_stream(&r);
    CHECK(st == DMX_OK, "%s: headers status %d", name, st);
    if (st) return run_free(&r), -1;
    unsigned ch = F_U32(r.st, AST_CHANNELS);
    while ((st = step(&r)) == DMX_OK) {
        if (d->n == d->cap) {
            d->cap = d->cap ? d->cap * 2 : 64;
            d->pos = realloc(d->pos, d->cap * sizeof *d->pos);
            d->len = realloc(d->len, d->cap * sizeof *d->len);
            d->data = realloc(d->data, d->cap * sizeof *d->data);
        }
        uint64_t pos = F_U64(r.st, AST_OUT_POS);
        uint32_t k = F_U32(r.st, AST_OUT_FRAMES);
        CHECK(pos >= d->end, "%s: block at %llu before %llu", name, (unsigned long long)pos,
              (unsigned long long)d->end);
        d->pos[d->n] = pos, d->len[d->n] = k;
        d->data[d->n] = malloc((size_t)k * ch * 4);
        memcpy(d->data[d->n], (const float *)(uintptr_t)F_U64(r.st, AST_OUT), (size_t)k * ch * 4);
        d->n++;
        d->delivered += k;
        d->end = pos + k;
    }
    CHECK(st == DMX_END, "%s: damaged read ended with %d", name, st);
    d->errors = F_U32(r.st, AST_ERRORS);
    run_free(&r);
    return 0;
}

/* ------------------------------------------------- Opus reference ------ */
static int16_t *opus_reference(const uint8_t *file, size_t size, unsigned *ch, size_t *frames)
{
    ogg_sync_state oy;
    ogg_stream_state os;
    ogg_page og;
    ogg_packet op;
    ogg_sync_init(&oy);
    char *buf = ogg_sync_buffer(&oy, (long)size);
    memcpy(buf, file, size);
    ogg_sync_wrote(&oy, (long)size);
    int started = 0, packets = 0, err;
    unsigned preskip = 0;
    OpusDecoder *dec = NULL;
    int16_t *pcm = NULL;
    size_t n = 0, cap = 0;
    int64_t last_granule = -1;
    while (ogg_sync_pageout(&oy, &og) == 1) {
        if (!started) ogg_stream_init(&os, ogg_page_serialno(&og)), started = 1;
        ogg_stream_pagein(&os, &og);
        if (ogg_page_granulepos(&og) >= 0) last_granule = ogg_page_granulepos(&og);
        while (ogg_stream_packetout(&os, &op) == 1) {
            if (packets == 0) {
                *ch = op.packet[9];
                preskip = op.packet[10] | op.packet[11] << 8;
                dec = opus_decoder_create(48000, (int)*ch, &err);
            } else if (packets > 1) {
                if (n + 5760 > cap) cap = (n + 5760) * 2, pcm = realloc(pcm, cap * *ch * sizeof *pcm);
                int k = opus_decode(dec, op.packet, (opus_int32)op.bytes, pcm + n * *ch, 5760, 0);
                if (k < 0) {
                    fprintf(stderr, "libopus reference decode failed\n");
                    exit(1);
                }
                n += (size_t)k;
            }
            packets++;
        }
    }
    size_t total = (size_t)(last_granule - preskip);
    if (total > n - preskip) total = n - preskip;
    memmove(pcm, pcm + (size_t)preskip * *ch, total * *ch * sizeof *pcm);
    *frames = total;
    opus_decoder_destroy(dec);
    ogg_stream_clear(&os);
    ogg_sync_clear(&oy);
    return pcm;
}

static double snr_db(const float *a, const float *b, size_t n)
{
    double s = 0, e = 0;
    for (size_t i = 0; i < n; i++) s += (double)a[i] * a[i], e += ((double)a[i] - b[i]) * ((double)a[i] - b[i]);
    return e == 0 ? INFINITY : 10 * log10(s / e);
}

static void check_opus(const char *ogg, const char *webm)
{
    size_t size;
    uint8_t *b = load(ogg, &size);
    unsigned ch = 0;
    size_t frames = 0;
    int16_t *ref = opus_reference(b, size, &ch, &frames);
    struct pcm out;
    if (decode_all(b, size, &out, NULL, ogg)) return;
    CHECK(out.ch == ch && out.frames == frames, "%s: %u ch %zu frames, reference %u ch %zu", ogg, out.ch,
          out.frames, ch, frames);
    size_t n = (out.frames < frames ? out.frames : frames) * ch;
    long worst = 0;
    for (size_t i = 0; i < n; i++) {
        long d = labs(lrint(out.f[i] * 32768.0) - ref[i]);
        if (d > worst) worst = d;
    }
    CHECK(worst <= OPUS_TOL, "%s: max |diff| %ld LSB vs libopus", ogg, worst);

    size_t wsize;
    uint8_t *w = load(webm, &wsize);
    struct pcm wout;
    if (!decode_all(w, wsize, &wout, NULL, webm)) {
        CHECK(wout.frames == out.frames && !memcmp(wout.f, out.f, out.frames * ch * 4),
              "%s: %zu frames, not identical to the Ogg decode (%zu)", webm, wout.frames, out.frames);
    }

    /* seeks: target exact in position, converged after the pre-roll */
    double worst_snr = INFINITY;
    const uint8_t *files[2] = {b, w};
    size_t sizes[2] = {size, wsize};
    for (int fi = 0; fi < 2; fi++) {
        struct run r;
        run_init(&r, files[fi], sizes[fi]);
        CHECK(open_stream(&r) == DMX_OK, "opus reopen");
        for (int t = 0; t < 10; t++) {
            uint64_t target = 48000 + rnd() % (out.frames - 96000);
            int st = seek(&r, target);
            CHECK(st == DMX_OK, "%s: seek status %d", fi ? webm : ogg, st);
            size_t got = 0;
            float *tmp = malloc(9600 * ch * sizeof *tmp);
            while (got < 9600 && (st = step(&r)) == DMX_OK) {
                if (got == 0)
                    CHECK(F_U64(r.st, AST_OUT_POS) == target, "%s: seek landed at %llu, want %llu",
                          fi ? webm : ogg, (unsigned long long)F_U64(r.st, AST_OUT_POS),
                          (unsigned long long)target);
                size_t k = F_U32(r.st, AST_OUT_FRAMES);
                if (k > 9600 - got) k = 9600 - got;
                memcpy(tmp + got * ch, (const float *)(uintptr_t)F_U64(r.st, AST_OUT), k * ch * 4);
                got += k;
            }
            /* Matroska block timestamps are whole ticks: the position may be
             * off by up to one 1 ms tick (48 frames); take the best lag */
            double s = -INFINITY;
            int span = fi ? 48 : 0;
            for (int lag = -span; lag <= span; lag++) {
                size_t from = (size_t)((int64_t)target + lag) * ch;
                if (from + got * ch > out.frames * ch) continue;
                double v = snr_db(out.f + from, tmp, got * ch);
                if (v > s) s = v;
            }
            if (s < worst_snr) worst_snr = s;
            CHECK(got == 9600 && s >= SEEK_SNR_DB, "%s: seek %llu: %zu frames, SNR %.1f dB", fi ? webm : ogg,
                  (unsigned long long)target, got, s);
            free(tmp);
        }
        run_free(&r);
    }

    /* damage: one corrupted byte in the middle of the Ogg file: that page
     * is dropped, timing re-anchors on the next granule */
    uint8_t *bad = malloc(size);
    memcpy(bad, b, size);
    bad[size / 2] ^= 0x5A;
    struct blocks d;
    if (!decode_blocks(bad, size, &d, ogg)) {
        CHECK(d.errors >= 1, "%s: damage not counted", ogg);
        CHECK(d.end == frames && d.delivered < frames && d.delivered + 96000 > frames,
              "%s damaged: ends at %llu, %zu of %zu frames", ogg, (unsigned long long)d.end, d.delivered, frames);
        printf("%s damaged: %u units skipped, %zu of %zu frames\n", ogg, d.errors, d.delivered, frames);
        blocks_free(&d);
    }
    printf("%s: %zu frames, max |diff| %ld LSB vs libopus; %s identical; seek SNR >= %.1f dB\n", ogg,
           out.frames, worst, webm, worst_snr);
    free(bad), free(out.f), free(wout.f), free(ref), free(b), free(w);
}

/* ---------------------------------------------------------- damage ---- */
static void check_flac_damage(const char *file, const char *raw, unsigned ch, unsigned fmt)
{
    size_t size;
    uint8_t *b = load(file, &size);
    struct ref ref;
    ref_load(&ref, raw, ch, fmt);
    /* a corrupted byte in the middle: one frame fails its CRC and is skipped */
    uint8_t *bad = malloc(size);
    memcpy(bad, b, size);
    bad[size / 2] ^= 0x10;
    struct blocks d;
    if (!decode_blocks(bad, size, &d, file)) {
        size_t mismatched = 0;
        for (size_t i = 0; i < d.n; i++)
            for (size_t k = 0; k < (size_t)d.len[i] * ch; k++)
                if (!sample_eq(&ref, d.pos[i] * ch + k, d.data[i][k])) {
                    mismatched++;
                    break;
                }
        CHECK(d.errors >= 1 && mismatched == 0 && d.end == ref.frames && d.delivered < ref.frames &&
                  d.delivered + 65536 > ref.frames,
              "%s damaged: %u errors, %zu blocks differ, %zu of %zu frames", file, d.errors, mismatched,
              d.delivered, ref.frames);
        printf("%s damaged: %u units skipped, %zu of %zu frames, rest exact\n", file, d.errors, d.delivered,
               ref.frames);
        blocks_free(&d);
    }
    /* truncated in the middle of a frame: ends after the last whole frame */
    size_t cut = size - 1000;
    if (!decode_blocks(b, cut, &d, file)) {
        size_t mismatched = 0;
        for (size_t i = 0; i < d.n; i++)
            for (size_t k = 0; k < (size_t)d.len[i] * ch; k++)
                if (!sample_eq(&ref, d.pos[i] * ch + k, d.data[i][k])) {
                    mismatched++;
                    break;
                }
        CHECK(d.errors == 1 && mismatched == 0 && d.delivered == d.end && d.end < ref.frames &&
                  d.end + 65536 > ref.frames,
              "%s truncated: %u errors, %zu blocks differ, %zu frames", file, d.errors, mismatched, d.delivered);
        blocks_free(&d);
    }
    free(bad), free(b), free(ref.p);
}

/* ------------------------------------------------------------- peaks --- */
static void check_peaks(const char *file, size_t storage)
{
    size_t size;
    uint8_t *b = load(file, &size);
    struct pcm out;
    if (decode_all(b, size, &out, NULL, file)) return;
    void *store = malloc(storage);
    peaks_t pk;
    CHECK(peaks_init(&pk, store, storage, out.ch) == 0, "peaks_init");
    /* feed in uneven pieces */
    for (size_t at = 0; at < out.frames;) {
        size_t n = 1 + rnd() % 3000;
        if (n > out.frames - at) n = out.frames - at;
        peaks_add(&pk, out.f + at * out.ch, n);
        at += n;
    }
    size_t cap0 = 1;
    while (cap0 * 2 * 16 <= storage) cap0 *= 2;
    size_t w = 256;
    while (out.frames / w >= cap0) w *= 2;
    size_t count0 = out.frames / w;
    CHECK(pk.cap0 == cap0 && pk.width == w && pk.count[0] == count0 && pk.open_n == out.frames % w &&
              pk.frames == out.frames,
          "%s peaks: cap0 %u width %u count %u open %u, want %zu %zu %zu %zu", file, pk.cap0, pk.width,
          pk.count[0], pk.open_n, cap0, w, count0, out.frames % w);
    size_t bad = 0, base = 0;
    for (unsigned k = 0; k < pk.levels; k++) {
        size_t span = w << k, want = count0 >> k;
        CHECK(pk.count[k] == want, "%s peaks: level %u count %u, want %zu", file, k, pk.count[k], want);
        for (size_t i = 0; i < pk.count[k]; i++) {
            float mn = INFINITY, mx = -INFINITY;
            for (size_t f = i * span * out.ch; f < (i + 1) * span * out.ch; f++)
                mn = fminf(mn, out.f[f]), mx = fmaxf(mx, out.f[f]);
            const float *e = pk.store + 2 * (base + i);
            if (e[0] != mn || e[1] != mx) bad++;
        }
        base += cap0 >> k;
    }
    CHECK(bad == 0, "%s peaks: %zu entries differ", file, bad);
    printf("%s peaks: %zu bytes storage, bucket %zu frames, %u levels exact\n", file, storage, w, pk.levels);
    free(store), free(out.f), free(b);
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: audio_playback_test <fixture dir>\n");
        return 2;
    }
    dir = argv[1];
    check_exact("s16.wav", "s16.raw", 2, 16, 44100);
    check_exact("s24.wav", "s24.raw", 1, 24, 48000);
    check_exact("f32.wav", "f32.raw", 2, 32, 48000);
    check_exact("ext24.wav", "ext24.raw", 2, 24, 96000);
    check_exact("a16.flac", "a16.raw", 2, 16, 44100);
    check_exact("a24.flac", "a24.raw", 1, 24, 96000);
    check_exact("a16.oga", "a16.raw", 2, 16, 44100);
    check_exact("a16.mka", "a16.raw", 2, 16, 44100);
    check_opus("st.opus", "st.webm");
    check_opus("mono.opus", "mono.webm");
    check_flac_damage("a16.flac", "a16.raw", 2, 16);
    check_peaks("s16.wav", 1 << 20);
    check_peaks("s16.wav", 2048);
    check_peaks("st.opus", 100);
    if (failures) {
        fprintf(stderr, "audio-playback-test: %d failures\n", failures);
        return 1;
    }
    puts("audio-playback-test: PASS");
    return 0;
}

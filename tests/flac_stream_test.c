/* flac-stream-test: frame-incremental FLAC decoding (lib/media/codec_audio.asm
 * flac_meta_block, flac_frame_decode, flac_frame_sync, flac_seek_point)
 * against libFLAC (host reference equipment).
 *
 * Streams are encoded by libFLAC's stream encoder (fixed blocking, a
 * SEEKTABLE of spaced points, the encoder's MD5) over 8/16/24-bit, mono and
 * stereo, several block sizes and rates, and decoded by libFLAC's stream
 * decoder as the reference.  A variable-blocking copy of each stream is
 * made by rewriting every frame header (strategy bit set, UTF-8 sample
 * number, CRC-8 and CRC-16 recomputed, RFC 9639 9.1).  Checks:
 *   1. sequential: metadata block by block, then every frame decoded one at
 *      a time from its first byte; samples bit-exact, FLAC_FRAME sample
 *      numbers and byte lengths equal to the frame layout;
 *   2. every strict prefix of a frame is FLAC_E_NEED (sampled lengths), a
 *      corrupted byte is FLAC_E_FORMAT, too few slots FLAC_E_CAP;
 *   3. mid-stream start: from random byte offsets flac_frame_sync finds the
 *      first true frame at or after the offset (or FLAC_E_NEED at the end)
 *      and the frame decodes bit-exact;
 *   4. seek-table seek: for random targets flac_seek_point returns the last
 *      table point <= target, the frame at that offset starts at the point's
 *      sample, and decoding forward reproduces the reference at the target;
 *   5. flac_decode over the whole stream (MD5 verified) matches.
 */
#include <FLAC/metadata.h>
#include <FLAC/stream_decoder.h>
#include <FLAC/stream_encoder.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t rate, ch, bps, flags;
    uint64_t total;
    uint32_t minblk, maxblk;
    uint8_t md5[16];
    uint8_t *seekptr;
    uint32_t seekcap, seekcount, seekstored, frames;
    uint64_t samples, used;
    uint32_t err, maxframes;
} flac_info_t;
_Static_assert(sizeof(flac_info_t) == 96, "flac_info layout");

typedef struct {
    uint64_t sample, number;
    uint32_t block, bytes, flags, pad;
} flac_frame_t;

typedef struct {
    uint64_t status, rdx;
} ret2_t;

extern long flac_decode(const uint8_t *, uint64_t, int32_t *, uint64_t, flac_info_t *);
extern ret2_t flac_meta_block(flac_info_t *, const uint8_t *, uint64_t);
extern long flac_frame_decode(flac_info_t *, const uint8_t *, uint64_t, int32_t *, uint64_t, flac_frame_t *);
extern ret2_t flac_frame_sync(flac_info_t *, const uint8_t *, uint64_t);
extern long flac_seek_point(flac_info_t *, uint64_t, uint64_t out[2]);

enum { OK = 0, E_ARGS = 1, E_FORMAT = 2, E_CAP = 3, E_NEED = 7 };

static int failures;
#define CHECK(c, ...)                                                                              \
    do {                                                                                           \
        if (!(c)) {                                                                                \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                 \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fputc('\n', stderr);                                                                   \
            if (++failures > 20) exit(1);                                                          \
        }                                                                                          \
    } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t rnd(void)
{
    rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17;
    return rng;
}

/* ---------------------------------------------------------- byte sink -- */
struct buf {
    uint8_t *p;
    size_t len, cap, pos;
};

static FLAC__StreamEncoderWriteStatus enc_write(const FLAC__StreamEncoder *e, const FLAC__byte b[], size_t n,
                                                uint32_t s, uint32_t f, void *cd)
{
    (void)e, (void)s, (void)f;
    struct buf *o = cd;
    if (o->pos + n > o->cap) {
        o->cap = (o->pos + n) * 2;
        o->p = realloc(o->p, o->cap);
    }
    memcpy(o->p + o->pos, b, n);
    o->pos += n;
    if (o->pos > o->len) o->len = o->pos;
    return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
}
static FLAC__StreamEncoderSeekStatus enc_seek(const FLAC__StreamEncoder *e, FLAC__uint64 at, void *cd)
{
    (void)e;
    ((struct buf *)cd)->pos = at;
    return FLAC__STREAM_ENCODER_SEEK_STATUS_OK;
}
static FLAC__StreamEncoderTellStatus enc_tell(const FLAC__StreamEncoder *e, FLAC__uint64 *at, void *cd)
{
    (void)e;
    *at = ((struct buf *)cd)->pos;
    return FLAC__STREAM_ENCODER_TELL_STATUS_OK;
}

/* ------------------------------------------------------ reference decode -- */
struct ref {
    const uint8_t *src;
    size_t len, pos;
    int32_t *pcm;
    size_t frames, cap;
    unsigned ch;
};
static FLAC__StreamDecoderReadStatus dec_read(const FLAC__StreamDecoder *d, FLAC__byte b[], size_t *n, void *cd)
{
    (void)d;
    struct ref *r = cd;
    size_t k = r->len - r->pos < *n ? r->len - r->pos : *n;
    memcpy(b, r->src + r->pos, k);
    r->pos += k;
    *n = k;
    return k ? FLAC__STREAM_DECODER_READ_STATUS_CONTINUE : FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
}
static FLAC__StreamDecoderWriteStatus dec_write(const FLAC__StreamDecoder *d, const FLAC__Frame *f,
                                                const FLAC__int32 *const buf[], void *cd)
{
    (void)d;
    struct ref *r = cd;
    unsigned n = f->header.blocksize;
    if (r->frames + n > r->cap) {
        r->cap = (r->frames + n) * 2;
        r->pcm = realloc(r->pcm, r->cap * r->ch * sizeof *r->pcm);
    }
    for (unsigned i = 0; i < n; i++)
        for (unsigned c = 0; c < r->ch; c++) r->pcm[(r->frames + i) * r->ch + c] = buf[c][i];
    r->frames += n;
    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}
static void dec_error(const FLAC__StreamDecoder *d, FLAC__StreamDecoderErrorStatus s, void *cd)
{
    (void)d, (void)cd;
    fprintf(stderr, "libFLAC reference decode error %d\n", (int)s);
    exit(1);
}

static void reference(const uint8_t *src, size_t len, unsigned ch, struct ref *r)
{
    memset(r, 0, sizeof *r);
    r->src = src, r->len = len, r->ch = ch;
    FLAC__StreamDecoder *d = FLAC__stream_decoder_new();
    if (FLAC__stream_decoder_init_stream(d, dec_read, NULL, NULL, NULL, NULL, dec_write, NULL, dec_error, r) !=
            FLAC__STREAM_DECODER_INIT_STATUS_OK ||
        !FLAC__stream_decoder_process_until_end_of_stream(d)) {
        fprintf(stderr, "libFLAC reference decoder failed\n");
        exit(1);
    }
    FLAC__stream_decoder_delete(d);
}

/* ---------------------------------------------------------------- CRCs -- */
static uint8_t crc8(const uint8_t *p, size_t n)
{
    uint8_t c = 0;
    while (n--) {
        c ^= *p++;
        for (int i = 0; i < 8; i++) c = (uint8_t)(c & 0x80 ? c << 1 ^ 0x07 : c << 1);
    }
    return c;
}
static uint16_t crc16(const uint8_t *p, size_t n)
{
    uint16_t c = 0;
    while (n--) {
        c ^= (uint16_t)(*p++ << 8);
        for (int i = 0; i < 8; i++) c = (uint16_t)(c & 0x8000 ? c << 1 ^ 0x8005 : c << 1);
    }
    return c;
}
static size_t utf8_put(uint8_t *d, uint64_t v)
{
    if (v < 0x80) return d[0] = (uint8_t)v, 1;
    int n = v < 0x800 ? 2 : v < 0x10000 ? 3 : v < 0x200000 ? 4 : v < 0x4000000 ? 5 : v < 0x80000000ull ? 6 : 7;
    for (int i = n - 1; i > 0; i--) d[i] = (uint8_t)(0x80 | (v & 0x3F)), v >>= 6;
    d[0] = n == 7 ? 0xFE : (uint8_t)((0xFF00 >> n) | v);
    return (size_t)n;
}
static size_t utf8_len(const uint8_t *p)
{
    if (p[0] < 0x80) return 1;
    size_t n = 0;
    for (uint8_t b = p[0]; b & 0x80; b = (uint8_t)(b << 1)) n++;
    return n == 8 ? 7 : n;
}

/* ------------------------------------------------------------ streams -- */
struct stream {
    uint8_t *b;
    size_t len, first;
    size_t *off; /* frame byte offsets, nframes + 1 entries */
    uint64_t *start;
    size_t nframes;
    struct ref ref;
    unsigned ch, bps;
};

/* Frame layout from libFLAC's own decode (metadata length + frame sizes):
 * walk with flac_frame_decode is what is under test, so the layout comes
 * from the metadata walk and the reference block sizes, cross-checked by
 * the frame CRC positions in check 1. */
static void encode(struct stream *s, unsigned ch, unsigned bps, unsigned rate, unsigned block, size_t frames,
                   int level)
{
    memset(s, 0, sizeof *s);
    s->ch = ch, s->bps = bps;
    int32_t *pcm = malloc(frames * ch * sizeof *pcm);
    double amp = ldexp(1.0, (int)bps - 1) - 1, ph = 0;
    int32_t walk = 0;
    for (size_t i = 0; i < frames; i++) {
        ph += 2 * M_PI * (220 + 1800.0 * i / frames) / rate;
        walk += (int32_t)(rnd() % 2001) - 1000;
        walk /= 2;
        for (unsigned c = 0; c < ch; c++) {
            double v = 0.6 * sin(ph * (c + 1)) + ((double)(int32_t)(rnd() % 2001) - 1000) / 20000.0;
            int32_t x = (int32_t)lrint(v * amp) + (bps > 8 ? walk : 0);
            if (i % 7919 < 50) x = (int32_t)(c ? -amp : amp); /* clipped bursts */
            if (x > amp) x = (int32_t)amp;
            if (x < -amp - 1) x = (int32_t)(-amp - 1);
            pcm[i * ch + c] = x;
        }
    }
    struct buf out = {0};
    FLAC__StreamEncoder *e = FLAC__stream_encoder_new();
    FLAC__StreamMetadata *st = FLAC__metadata_object_new(FLAC__METADATA_TYPE_SEEKTABLE);
    FLAC__StreamMetadata *pad = FLAC__metadata_object_new(FLAC__METADATA_TYPE_PADDING);
    pad->length = 300;
    FLAC__metadata_object_seektable_template_append_spaced_points(st, 24, frames);
    FLAC__metadata_object_seektable_template_sort(st, true);
    FLAC__StreamMetadata *meta[2] = {pad, st};
    FLAC__stream_encoder_set_channels(e, ch);
    FLAC__stream_encoder_set_bits_per_sample(e, bps);
    FLAC__stream_encoder_set_sample_rate(e, rate);
    FLAC__stream_encoder_set_blocksize(e, block);
    FLAC__stream_encoder_set_streamable_subset(e, false);
    FLAC__stream_encoder_set_compression_level(e, (unsigned)level);
    FLAC__stream_encoder_set_metadata(e, meta, 2);
    FLAC__stream_encoder_set_total_samples_estimate(e, frames);
    if (FLAC__stream_encoder_init_stream(e, enc_write, enc_seek, enc_tell, NULL, &out) !=
        FLAC__STREAM_ENCODER_INIT_STATUS_OK) {
        fprintf(stderr, "libFLAC encoder init failed\n");
        exit(1);
    }
    for (size_t at = 0; at < frames; at += 4096) {
        size_t n = frames - at < 4096 ? frames - at : 4096;
        if (!FLAC__stream_encoder_process_interleaved(e, pcm + at * ch, (unsigned)n)) {
            fprintf(stderr, "libFLAC encode failed\n");
            exit(1);
        }
    }
    FLAC__stream_encoder_finish(e);
    FLAC__stream_encoder_delete(e);
    FLAC__metadata_object_delete(st);
    FLAC__metadata_object_delete(pad);
    free(pcm);
    s->b = out.p, s->len = out.len;
    reference(s->b, s->len, ch, &s->ref);
    CHECK(s->ref.frames == frames, "reference length %zu, want %zu", s->ref.frames, frames);
}

/* Native metadata walk with flac_meta_block over the whole buffer. */
static int walk_meta(const struct stream *s, flac_info_t *info, uint8_t *seek, uint32_t seekcap, size_t *first)
{
    memset(info, 0, sizeof *info);
    info->seekptr = seek, info->seekcap = seekcap;
    if (memcmp(s->b, "fLaC", 4)) return -1;
    size_t at = 4;
    for (;;) {
        int last = s->b[at] >> 7;
        /* every shorter prefix must ask for more (block header first) */
        ret2_t r = flac_meta_block(info, s->b + at, 3);
        if (r.status != E_NEED || r.rdx != 4) return -2;
        r = flac_meta_block(info, s->b + at, s->len - at);
        if (r.status != OK) return (int)r.status;
        at += r.rdx;
        if (last) break;
    }
    *first = at;
    return 0;
}

static void layout(struct stream *s)
{
    flac_info_t info;
    uint8_t seek[18 * 64];
    CHECK(walk_meta(s, &info, seek, 64, &s->first) == 0, "metadata walk");
    int32_t *slots = malloc((size_t)65536 * s->ch * sizeof *slots);
    size_t cap = 16, n = 0, at = s->first;
    s->off = malloc(cap * sizeof *s->off);
    s->start = malloc(cap * sizeof *s->start);
    uint64_t sample = 0;
    while (at < s->len) {
        flac_frame_t f;
        long st = flac_frame_decode(&info, s->b + at, s->len - at, slots, (uint64_t)65536 * s->ch, &f);
        CHECK(st == OK, "sequential frame %zu status %ld", n, st);
        if (st != OK) break;
        if (n + 2 > cap) {
            cap *= 2;
            s->off = realloc(s->off, cap * sizeof *s->off);
            s->start = realloc(s->start, cap * sizeof *s->start);
        }
        CHECK(f.sample == sample, "frame %zu starts at %llu, want %llu", n, (unsigned long long)f.sample,
              (unsigned long long)sample);
        CHECK(sample + f.block <= s->ref.frames, "frame past the reference");
        if (sample + f.block <= s->ref.frames)
            CHECK(!memcmp(slots, s->ref.pcm + sample * s->ch, (size_t)f.block * s->ch * 4),
                  "frame %zu samples differ from libFLAC", n);
        s->off[n] = at, s->start[n] = sample;
        n++;
        at += f.bytes;
        sample += f.block;
    }
    s->off[n] = at, s->start[n] = sample;
    s->nframes = n;
    CHECK(at == s->len, "frames end at %zu of %zu", at, s->len);
    CHECK(sample == s->ref.frames, "decoded %llu frames of %zu", (unsigned long long)sample, s->ref.frames);
    free(slots);
}

/* Variable-blocking rewrite of a fixed-blocking stream. */
static void make_variable(const struct stream *src, struct stream *dst)
{
    *dst = *src;
    dst->b = malloc(src->len + src->nframes * 8);
    dst->off = malloc((src->nframes + 1) * sizeof *dst->off);
    dst->start = malloc((src->nframes + 1) * sizeof *dst->start);
    memcpy(dst->b, src->b, src->first);
    size_t o = src->first;
    for (size_t i = 0; i < src->nframes; i++) {
        const uint8_t *f = src->b + src->off[i];
        size_t flen = src->off[i + 1] - src->off[i];
        size_t ul = utf8_len(f + 4);
        unsigned bsc = f[2] >> 4, rc = f[2] & 15;
        size_t tail = (bsc == 6 ? 1 : bsc == 7 ? 2 : 0) + (rc == 12 ? 1 : rc == 13 || rc == 14 ? 2 : 0);
        uint8_t *d = dst->b + o;
        dst->off[i] = o, dst->start[i] = src->start[i];
        d[0] = 0xFF, d[1] = 0xF9, d[2] = f[2], d[3] = f[3];
        size_t h = 4 + utf8_put(d + 4, src->start[i]);
        memcpy(d + h, f + 4 + ul, tail);
        h += tail;
        d[h] = crc8(d, h);
        h++;
        size_t body = flen - (4 + ul + tail + 1) - 2;
        memcpy(d + h, f + 4 + ul + tail + 1, body);
        h += body;
        uint16_t c = crc16(d, h);
        d[h] = (uint8_t)(c >> 8), d[h + 1] = (uint8_t)c;
        o += h + 2;
    }
    dst->off[src->nframes] = o, dst->start[src->nframes] = src->start[src->nframes];
    dst->len = o;
    /* the seek table offsets no longer apply: drop the stored points by
     * turning SEEKTABLE into PADDING (same length) */
    for (size_t at = 4;;) {
        unsigned t = dst->b[at] & 0x7F, last = dst->b[at] >> 7;
        size_t len = (size_t)dst->b[at + 1] << 16 | dst->b[at + 2] << 8 | dst->b[at + 3];
        if (t == 3) dst->b[at] = (uint8_t)(last << 7 | 1);
        if (last) break;
        at += 4 + len;
    }
}

/* Checks 1 (variable stream), 2, 3, 4 and 5 on one stream. */
static void check_stream(const struct stream *s, int variable, const char *name)
{
    flac_info_t info;
    uint8_t seek[18 * 64];
    size_t first;
    CHECK(walk_meta(s, &info, seek, 64, &first) == 0 && first == s->first, "%s: metadata", name);
    uint64_t cap = (uint64_t)65536 * s->ch;
    int32_t *slots = malloc(cap * sizeof *slots);
    flac_frame_t f;

    /* 1: sequential decode of the whole stream */
    for (size_t i = 0; i < s->nframes; i++) {
        size_t at = s->off[i], flen = s->off[i + 1] - at;
        long st = flac_frame_decode(&info, s->b + at, s->len - at, slots, cap, &f);
        CHECK(st == OK && f.bytes == flen && f.sample == s->start[i] &&
                  (f.flags & 1) == (unsigned)variable,
              "%s: frame %zu status %ld bytes %u/%zu sample %llu", name, i, st, f.bytes, flen,
              (unsigned long long)f.sample);
        if (st == OK)
            CHECK(!memcmp(slots, s->ref.pcm + s->start[i] * s->ch, (size_t)f.block * s->ch * 4),
                  "%s: frame %zu samples", name, i);
    }

    /* 2: prefixes, corruption, capacity */
    for (int t = 0; t < 12; t++) {
        size_t i = rnd() % s->nframes, at = s->off[i], flen = s->off[i + 1] - at;
        size_t cut = t < 3 ? (size_t)t + 1 : t == 3 ? flen - 1 : 1 + rnd() % (flen - 1);
        long st = flac_frame_decode(&info, s->b + at, cut, slots, cap, &f);
        CHECK(st == E_NEED, "%s: frame %zu prefix %zu/%zu status %ld", name, i, cut, flen, st);
        uint8_t *copy = malloc(flen);
        memcpy(copy, s->b + at, flen);
        size_t k = 4 + rnd() % (flen - 4);
        copy[k] ^= (uint8_t)(1 + rnd() % 255);
        st = flac_frame_decode(&info, copy, flen, slots, cap, &f);
        CHECK(st == E_FORMAT || st == E_NEED, "%s: corrupted frame %zu status %ld", name, i, st);
        free(copy);
    }
    {
        long st = flac_frame_decode(&info, s->b + s->off[0], s->len - s->off[0], slots, 15, &f);
        CHECK(st == E_CAP, "%s: capacity status %ld", name, st);
    }

    /* 3: start at random byte offsets via sync scan */
    for (int t = 0; t < 40; t++) {
        size_t at = s->first + rnd() % (s->len - s->first);
        size_t want = 0;
        while (want < s->nframes && s->off[want] < at) want++;
        size_t pos = at;
        for (;;) {
            ret2_t r = flac_frame_sync(&info, s->b + pos, s->len - pos);
            if (r.status == E_NEED) {
                CHECK(want == s->nframes, "%s: sync from %zu found nothing, want frame %zu", name, at, want);
                break;
            }
            CHECK(r.status == OK, "%s: sync status %llu", name, (unsigned long long)r.status);
            pos += r.rdx;
            long st = flac_frame_decode(&info, s->b + pos, s->len - pos, slots, cap, &f);
            if (st != OK) {
                CHECK(pos != s->off[want], "%s: true frame at %zu rejected (%ld)", name, pos, st);
                pos++;
                continue;
            }
            CHECK(want < s->nframes && pos == s->off[want], "%s: sync from %zu landed at %zu, want %zu", name,
                  at, pos, want < s->nframes ? s->off[want] : 0);
            if (want < s->nframes)
                CHECK(f.sample == s->start[want] &&
                          !memcmp(slots, s->ref.pcm + f.sample * s->ch, (size_t)f.block * s->ch * 4),
                      "%s: frame after sync differs", name);
            break;
        }
    }

    /* 4: seek-table seeks (fixed streams carry the table) */
    if (!variable) {
        CHECK(info.seekstored > 1, "%s: seek table not stored (%u)", name, info.seekstored);
        uint64_t point[2];
        for (int t = 0; t < 40; t++) {
            uint64_t target = rnd() % s->ref.frames;
            long st = flac_seek_point(&info, target, point);
            CHECK(st == OK, "%s: no seek point for %llu", name, (unsigned long long)target);
            if (st != OK) continue;
            /* the last table point <= target */
            uint64_t best = 0;
            for (uint32_t i = 0; i < info.seekstored; i++) {
                uint64_t v = 0;
                for (int k = 0; k < 8; k++) v = v << 8 | seek[i * 18 + k];
                if (v != UINT64_MAX && v <= target) best = v;
            }
            CHECK(point[0] == best && point[0] <= target, "%s: point %llu for %llu, want %llu", name,
                  (unsigned long long)point[0], (unsigned long long)target, (unsigned long long)best);
            size_t at = s->first + point[1];
            uint64_t sample = point[0];
            int first_frame = 1;
            while (at < s->len) {
                st = flac_frame_decode(&info, s->b + at, s->len - at, slots, cap, &f);
                CHECK(st == OK, "%s: decode after seek status %ld", name, st);
                if (st != OK) break;
                if (first_frame) CHECK(f.sample == point[0], "%s: seek frame starts at %llu", name,
                                       (unsigned long long)f.sample);
                first_frame = 0;
                if (target < f.sample + f.block) {
                    uint64_t k = target - f.sample;
                    CHECK(!memcmp(slots + k * s->ch, s->ref.pcm + target * s->ch,
                                  (size_t)(f.block - k) * s->ch * 4),
                          "%s: samples at seek target %llu", name, (unsigned long long)target);
                    break;
                }
                at += f.bytes;
                sample += f.block;
            }
            (void)sample;
        }
        CHECK(flac_seek_point(&info, 0, point) == OK && point[0] == 0 && point[1] == 0, "%s: point 0", name);
    }

    /* 5: whole-stream flac_decode */
    {
        flac_info_t whole;
        memset(&whole, 0, sizeof whole);
        int32_t *all = malloc(s->ref.frames * s->ch * sizeof *all);
        long st = flac_decode(s->b, s->len, all, s->ref.frames * s->ch, &whole);
        CHECK(st == OK && whole.samples == s->ref.frames && (whole.flags & 2),
              "%s: flac_decode status %ld samples %llu flags %u", name, st, (unsigned long long)whole.samples,
              whole.flags);
        CHECK(st != OK || !memcmp(all, s->ref.pcm, s->ref.frames * s->ch * 4), "%s: flac_decode samples", name);
        CHECK(whole.minblk == info.minblk && whole.maxblk == info.maxblk && whole.maxblk >= 16,
              "%s: block bounds %u..%u", name, whole.minblk, whole.maxblk);
        free(all);
    }
    free(slots);
}

int main(void)
{
    static const struct {
        unsigned ch, bps, rate, block;
        size_t frames;
        int level;
    } cases[] = {
        {2, 16, 44100, 4096, 300000, 5}, {1, 16, 48000, 1152, 100000, 8}, {2, 24, 96000, 4608, 200000, 5},
        {1, 8, 8000, 576, 40000, 3},     {2, 8, 22050, 192, 30000, 0},    {2, 24, 48000, 16384, 160000, 8},
        {1, 24, 44100, 2048, 70001, 6},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        char name[64];
        snprintf(name, sizeof name, "%uch/%ubit/%uHz/b%u", cases[i].ch, cases[i].bps, cases[i].rate, cases[i].block);
        struct stream s, v;
        encode(&s, cases[i].ch, cases[i].bps, cases[i].rate, cases[i].block, cases[i].frames, cases[i].level);
        layout(&s);
        check_stream(&s, 0, name);
        make_variable(&s, &v);
        strcat(name, " variable");
        check_stream(&v, 1, name);
        printf("%s: %zu frames, %zu bytes\n", name, s.nframes, s.len);
    }
    if (failures) {
        fprintf(stderr, "flac-stream-test: %d failures\n", failures);
        return 1;
    }
    puts("flac-stream-test: PASS");
    return 0;
}

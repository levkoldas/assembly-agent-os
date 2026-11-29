/*
 * av2_decode_probe - host driver for the assembly AV2 decoder.
 *
 * usage: av2_decode_probe [-t N] [-o out.yuv] [-m frames.md5] stream.obu
 *
 * stream.obu is an AV2 Annex B length-delimited bitstream (leb128 obu_length
 * then the OBU, AV2 spec Annex B), as written by `avmenc --obu`.  Each OBU is
 * passed to av2_dec_decode as it is reached, every output frame is drained
 * with av2_dec_frame, and av2_dec_decode(ctx, 0, 0) flushes the implicit
 * outputs at the end of the bitstream (spec 7.1).  The decoder is sized for
 * the largest max_frame_width/height of all sequence headers in the stream.
 * For each output frame:
 *   -o  appends it to out.yuv in avmdec --rawvideo layout (8-bit samples for
 *       BitDepth 8, 16-bit little-endian for BitDepth 10, luma only for
 *       monochrome);
 *   -m  checks its MD5 (of exactly those bytes) against the next line of a
 *       per-frame MD5 list (assets/spec/av2-conformance/<stream>.obu.md5).
 *   -t N  decodes through av2_dec_run / av2_dec_job / av2_dec_run_continue
 *       with each stage's jobs (a frame's tiles, then its post filter bands)
 *       as one task graph on N host exec workers (runtime/exec.asm,
 *       tests/host_exec.c), each job in the participant context of the
 *       worker running it, with random sched_yield injection; the output
 *       must equal the serial decode's.  The decode wall time is printed.
 * Exit status 0 only when the stream decoded and every requested check
 * passed.  The MD5 is RFC 1321, implemented below as test equipment.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "host_exec.h"

/* lib/media/av2_dec.inc AV2_FRAME and AV2_PROBE layouts. */
struct av2_frame {
    uint16_t *y, *u, *v;
    uint32_t stride_y, stride_uv;
    uint32_t width, height, bit_depth, subsampling_x, subsampling_y;
    uint32_t num_planes, order_hint, show_existing, matrix, range;
};

struct av2_probe {
    uint32_t seq_profile_idc, seq_level_idx, seq_tier, bit_depth;
    uint32_t chroma_format_idc, monochrome, max_width, max_height;
    uint32_t still_picture, single_picture_header_flag, max_tlayer_id, max_mlayer_id;
};

_Static_assert(sizeof(struct av2_frame) == 72, "AV2_FRAME_SIZE");
_Static_assert(sizeof(struct av2_probe) == 48, "AV2_PROBE_SIZE");

uint64_t av2_dec_work_size(uint32_t max_w, uint32_t max_h);
int av2_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h);
int av2_dec_decode(void *ctx, const uint8_t *data, uint64_t len);
int av2_dec_run(void *ctx, const uint8_t *data, uint64_t len);
int av2_dec_run_continue(void *ctx, int status);
int av2_dec_job(void *ctx, uint32_t job, void *part);
uint32_t av2_dec_job_count(void *ctx);
uint64_t av2_dec_tile_ctx_size(void *ctx);
int av2_dec_frame(void *ctx, struct av2_frame *out);
int av2_probe(const uint8_t *data, uint64_t len, struct av2_probe *out);

enum { AV2_OK = 0, AV2_ESTATE = 6, AV2_ENOFRAME = 7, AV2_JOBS = 9 };

/* ------------------------------------------------------------ RFC 1321 */
struct md5 {
    uint32_t a, b, c, d;
    uint64_t len;
    uint8_t buf[64];
    size_t n;
};

static uint32_t rol(uint32_t x, int s) { return (x << s) | (x >> (32 - s)); }

static void md5_block(struct md5 *m, const uint8_t *p)
{
    static const uint32_t k[64] = {
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a,
        0xa8304613, 0xfd469501, 0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
        0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821, 0xf61e2562, 0xc040b340,
        0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8,
        0x676f02d9, 0x8d2a4c8a, 0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
        0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, 0x289b7ec6, 0xeaa127fa,
        0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92,
        0xffeff47d, 0x85845dd1, 0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
        0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391 };
    static const int r[64] = {
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21 };
    uint32_t w[16];
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[4 * i] | (uint32_t)p[4 * i + 1] << 8 |
               (uint32_t)p[4 * i + 2] << 16 | (uint32_t)p[4 * i + 3] << 24;
    uint32_t a = m->a, b = m->b, c = m->c, d = m->d;
    for (int i = 0; i < 64; i++) {
        uint32_t f;
        int g;
        if (i < 16) { f = (b & c) | (~b & d); g = i; }
        else if (i < 32) { f = (d & b) | (~d & c); g = (5 * i + 1) & 15; }
        else if (i < 48) { f = b ^ c ^ d; g = (3 * i + 5) & 15; }
        else { f = c ^ (b | ~d); g = (7 * i) & 15; }
        uint32_t t = d;
        d = c;
        c = b;
        b = b + rol(a + f + k[i] + w[g], r[i]);
        a = t;
    }
    m->a += a; m->b += b; m->c += c; m->d += d;
}

static void md5_init(struct md5 *m)
{
    m->a = 0x67452301; m->b = 0xefcdab89; m->c = 0x98badcfe; m->d = 0x10325476;
    m->len = 0;
    m->n = 0;
}

static void md5_update(struct md5 *m, const void *data, size_t len)
{
    const uint8_t *p = data;
    m->len += len;
    while (len) {
        size_t take = 64 - m->n < len ? 64 - m->n : len;
        memcpy(m->buf + m->n, p, take);
        m->n += take;
        p += take;
        len -= take;
        if (m->n == 64) {
            md5_block(m, m->buf);
            m->n = 0;
        }
    }
}

static void md5_final(struct md5 *m, char hex[33])
{
    uint64_t bits = m->len * 8;
    uint8_t pad = 0x80, zero = 0, lenb[8];
    md5_update(m, &pad, 1);
    while (m->n != 56)
        md5_update(m, &zero, 1);
    for (int i = 0; i < 8; i++)
        lenb[i] = (uint8_t)(bits >> (8 * i));
    md5_update(m, lenb, 8);
    uint32_t v[4] = { m->a, m->b, m->c, m->d };
    for (int i = 0; i < 16; i++)
        sprintf(hex + 2 * i, "%02x", (v[i / 4] >> (8 * (i % 4))) & 0xff);
}

/* -------------------------------------------------------------- frames */
static uint8_t *rowbuf;

/* Emit one plane row by row into the yuv file, the per-frame MD5 (fill:
 * libaom's mid-grey chroma of monochrome frames) and the MD5 of the whole
 * raw output (exactly the bytes the yuv file receives). */
static void put_plane(FILE *out, struct md5 *m, struct md5 *all, const uint16_t *p,
                      uint32_t stride, uint32_t w, uint32_t h, uint32_t bd, int fill)
{
    size_t bytes = bd > 8 ? (size_t)w * 2 : w;
    for (uint32_t y = 0; y < h; y++) {
        const uint16_t *row = (const uint16_t *)((const uint8_t *)p + (size_t)y * stride);
        for (uint32_t x = 0; x < w; x++) {
            uint16_t s = fill ? (uint16_t)(1u << (bd - 1)) : row[x];
            if (bd > 8) {
                rowbuf[2 * x] = (uint8_t)s;
                rowbuf[2 * x + 1] = (uint8_t)(s >> 8);
            } else {
                rowbuf[x] = (uint8_t)s;
            }
        }
        if (out && !fill && fwrite(rowbuf, 1, bytes, out) != bytes) {
            perror("write");
            exit(2);
        }
        if (all && !fill)
            md5_update(all, rowbuf, bytes);
        if (m)
            md5_update(m, rowbuf, bytes);
    }
}

static int next_md5(FILE *list, char want[33])
{
    char line[512];
    while (fgets(line, sizeof line, list)) {
        if (strlen(line) >= 32) {
            memcpy(want, line, 32);
            want[32] = 0;
            return 1;
        }
    }
    return 0;
}


static size_t leb128(const uint8_t *p, size_t avail, uint64_t *value)
{
    uint64_t v = 0;
    for (size_t i = 0; i < 8 && i < avail; i++) {
        v |= (uint64_t)(p[i] & 0x7f) << (7 * i);
        if (!(p[i] & 0x80)) {
            *value = v;
            return i + 1;
        }
    }
    return 0;
}

static unsigned frames, bad;
static FILE *out, *list;
static const char *in_path;

static int drain(void *ctx)
{
    for (;;) {
        struct av2_frame fr;
        int st = av2_dec_frame(ctx, &fr);
        if (st == AV2_ENOFRAME)
            return 0;
        if (st != AV2_OK) {
            fprintf(stderr, "%s: av2_dec_frame failed (%d)\n", in_path, st);
            return 1;
        }
        uint32_t cw = (fr.width + fr.subsampling_x) >> fr.subsampling_x;
        uint32_t ch = (fr.height + fr.subsampling_y) >> fr.subsampling_y;
        struct md5 m;
        md5_init(&m);
        put_plane(out, list ? &m : NULL, NULL, fr.y, fr.stride_y, fr.width, fr.height,
                  fr.bit_depth, 0);
        if (fr.num_planes > 1) {
            put_plane(out, list ? &m : NULL, NULL, fr.u, fr.stride_uv, cw, ch, fr.bit_depth, 0);
            put_plane(out, list ? &m : NULL, NULL, fr.v, fr.stride_uv, cw, ch, fr.bit_depth, 0);
        }
        if (list) {
            char got[33], want[33];
            md5_final(&m, got);
            if (!next_md5(list, want)) {
                fprintf(stderr, "%s: frame %u: more frames than the MD5 list\n",
                        in_path, frames);
                bad++;
            } else if (strcmp(got, want)) {
                fprintf(stderr, "%s: frame %u (%ux%u): md5 %s, expected %s\n",
                        in_path, frames, fr.width, fr.height, got, want);
                bad++;
            }
        }
        frames++;
    }
}

/* -t: one stage's jobs as a task graph on the host executor */
enum { MAX_JOBS = 4096 };
static struct dag_node job_nodes[MAX_JOBS];
static uint32_t job_remaining[MAX_JOBS];
static struct exgraph job_graph;
static struct wait job_wait;
static void *job_owner;
static uint8_t *part_ctxs;
static uint64_t part_bytes;

static int job_node(struct exgraph *g, uint32_t node, uint8_t *scratch)
{
    (void)g;
    return av2_dec_job(job_owner, node, scratch);
}

static int decode_threaded(void *work, const uint8_t *data, uint64_t len)
{
    int st = av2_dec_run(work, data, len);
    while (st == AV2_JOBS) {
        uint32_t n = av2_dec_job_count(work);
        if (n > MAX_JOBS) {
            fprintf(stderr, "%s: %u jobs in one stage\n", in_path, n);
            exit(1);
        }
        for (uint32_t i = 0; i < n; i++)
            job_nodes[i] = (struct dag_node){0};
        job_graph = (struct exgraph){
            .nodes = job_nodes, .succ = job_remaining, .remaining = job_remaining, .n = n,
            .scratch = part_ctxs, .stride = part_bytes, .run = job_node,
            .owner_kind = EXO_WAIT, .owner_ref = &job_wait};
        job_owner = work;
        uint64_t err = exec_run(&job_graph);
        st = av2_dec_run_continue(work, err == EXEC_OK ? 0 : (int)(uint32_t)err);
    }
    return st;
}

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

int main(int argc, char **argv)
{
    const char *out_path = NULL, *md5_path = NULL;
    int threads = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc)
            out_path = argv[++i];
        else if (!strcmp(argv[i], "-m") && i + 1 < argc)
            md5_path = argv[++i];
        else if (!strcmp(argv[i], "-t") && i + 1 < argc)
            threads = atoi(argv[++i]);
        else
            in_path = argv[i];
    }
    if (!in_path || threads < 0 || threads > HX_CPU_MAX) {
        fprintf(stderr, "usage: %s [-t N] [-o out.yuv] [-m frames.md5] stream.obu\n", argv[0]);
        return 2;
    }
    FILE *f = fopen(in_path, "rb");
    if (!f) {
        perror(in_path);
        return 2;
    }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc((size_t)size);
    if (!data || fread(data, 1, (size_t)size, f) != (size_t)size) {
        fprintf(stderr, "%s: read failed\n", in_path);
        return 2;
    }
    fclose(f);

    /* The decoder is sized for the largest sequence header of the stream: a
     * stream may hold several coded video sequences with different maximum
     * frame sizes.  av2_probe reports AV2_ESTATE for an OBU that is not a
     * sequence header. */
    uint32_t max_w = 0, max_h = 0;
    int st;
    for (size_t off = 0; off < (size_t)size;) {
        uint64_t len;
        size_t n = leb128(data + off, (size_t)size - off, &len);
        if (!n || len > (size_t)size - off - n) {
            fprintf(stderr, "%s: malformed Annex B obu_length at byte %zu\n", in_path, off);
            return 1;
        }
        struct av2_probe pr;
        st = av2_probe(data + off, n + len, &pr);
        if (st == AV2_OK) {
            if (pr.max_width > max_w)
                max_w = pr.max_width;
            if (pr.max_height > max_h)
                max_h = pr.max_height;
        } else if (st != AV2_ESTATE) {
            fprintf(stderr, "%s: av2_probe failed (%d) at byte %zu\n", in_path, st, off);
            return 1;
        }
        off += n + len;
    }
    if (!max_w) {
        fprintf(stderr, "%s: no sequence header\n", in_path);
        return 1;
    }
    uint64_t need = av2_dec_work_size(max_w, max_h);
    void *work = NULL;
    if (!need || posix_memalign(&work, 64, need)) {
        fprintf(stderr, "%s: cannot size decoder for %ux%u\n", in_path, max_w, max_h);
        return 1;
    }
    st = av2_dec_init(work, need, max_w, max_h);
    if (st != AV2_OK) {
        fprintf(stderr, "%s: av2_dec_init failed (%d)\n", in_path, st);
        return 1;
    }
    if (threads) {
        host_exec_start(threads);
        host_exec_yield = 1;
        part_bytes = av2_dec_tile_ctx_size(work);
        /* every participant id exec hands a job (workers 0 .. N - 1) has
           its own context */
        if (posix_memalign((void **)&part_ctxs, 64, part_bytes * (size_t)threads)) {
            perror("participant contexts");
            return 2;
        }
    }
    rowbuf = malloc((size_t)max_w * 2 + 64);
    out = out_path ? fopen(out_path, "wb") : NULL;
    list = md5_path ? fopen(md5_path, "r") : NULL;
    if ((out_path && !out) || (md5_path && !list) || !rowbuf) {
        perror("open");
        return 2;
    }

    unsigned obus = 0;
    double ms = 0;
    for (size_t off = 0; off < (size_t)size; obus++) {
        uint64_t len;
        size_t n = leb128(data + off, (size_t)size - off, &len);
        if (!n || len > (size_t)size - off - n) {
            fprintf(stderr, "%s: malformed Annex B obu_length at byte %zu\n", in_path, off);
            return 1;
        }
        double t0 = now_ms();
        st = threads ? decode_threaded(work, data + off, n + len)
                     : av2_dec_decode(work, data + off, n + len);
        ms += now_ms() - t0;
        off += n + len;
        if (st != AV2_OK) {
            fprintf(stderr, "%s: OBU %u: av2_dec_decode failed (%d)\n", in_path, obus, st);
            return 1;
        }
        if (drain(work))
            return 1;
    }
    st = av2_dec_decode(work, NULL, 0);
    if (st != AV2_OK) {
        fprintf(stderr, "%s: end-of-bitstream flush failed (%d)\n", in_path, st);
        return 1;
    }
    if (drain(work))
        return 1;
    if (list) {
        char want[33];
        if (next_md5(list, want)) {
            fprintf(stderr, "%s: decoded %u frames, MD5 list has more\n", in_path, frames);
            bad++;
        }
        fclose(list);
    }
    if (out)
        fclose(out);
    printf("%s: %u OBUs, %u frames, decode %.1f ms, %s\n", in_path, obus, frames, ms,
           bad ? "MISMATCH" : "ok");
    free(work);
    free(rowbuf);
    free(data);
    return bad ? 1 : 0;
}

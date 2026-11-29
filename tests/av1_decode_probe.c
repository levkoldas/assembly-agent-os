/*
 * av1_decode_probe - host driver for the assembly AV1 decoder.
 *
 * usage: av1_decode_probe [--simd scalar|avx2] [--annexb] [--all-layers]
 *                         [-o out.yuv] [-m frames.md5] [--verify md5]
 *                         [--work-size] stream
 *
 * Decodes every temporal unit of an IVF, Section 5 OBU or (--annexb)
 * Annex B stream with av1_dec_decode and takes its output frames with
 * av1_dec_frame: by default one per temporal unit (the highest spatial
 * layer, AV1 spec 7.18.1 note; `dav1d --alllayers 0`), with --all-layers
 * every shown frame of operating point 0 in decode order
 * (av1_dec_set_output mode 1; `dav1d --alllayers 1`).  For each frame:
 *   -o  appends the frame to out.yuv in dav1d's raw layout (8-bit samples
 *       for BitDepth 8, 16-bit little-endian for BitDepth 10, luma only for
 *       monochrome), so `cmp` against `dav1d -o` is exact;
 *   -m  checks the frame's MD5 against the next line of a libaom per-frame
 *       MD5 list (libaom hashes monochrome frames with mid-grey chroma
 *       planes, (1 << (BitDepth - 1)) per sample, which is reproduced here);
 *   --verify md5  compares the MD5 of the whole raw output (the bytes -o
 *       writes) with the given hex digest (`dav1d --verify`, the Argon
 *       md5_ref files);
 *   --simd  the decoder's kernel table (av1_dec_init AV1_SIMD_* flags):
 *       scalar or avx2; default avx2 when the host supports it;
 *   --work-size  only prints the largest frame size and the work area bytes
 *       the decoder needs for it ("WxH bytes"), then exits;
 *   -t N  decodes frame-threaded on N host exec workers (runtime/exec.asm,
 *       tests/host_exec.c) through tests/av1_host_dec.c: each frame's graph
 *       (av1_dec_send, av1_dec_graph, av1_dec_node) runs on the workers,
 *       every node in the participant context of the worker that runs it,
 *       with random sched_yield injection; the output must equal the serial
 *       decode's;
 *   -f N  the frame contexts of -t (default av1_dec_frame_contexts(N)).
 * The decoder is sized from the frames the stream codes: a header-only pass
 * (av1_dec_parse_headers on a 16x16 context, which accepts every frame
 * size) reports the largest UpscaledWidth and FrameHeight through
 * av1_dec_peak_size; the sequence header's max_frame_width/height may be
 * larger.  Exit status 0 only when every temporal unit decoded and every
 * requested check passed.  The MD5 is RFC 1321, implemented below as test
 * equipment.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "av1_host_dec.h"

int av1_dec_parse_headers(void *ctx, const uint8_t *data, uint64_t len);
int av1_dec_peak_size(void *ctx, uint32_t wh[2]);

/* --simd: the kernel table av1_dec_init selects (default: AVX2 when the
 * host CPU and OS support it). */
static uint32_t simd;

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

/* ------------------------------------------------------- input formats */
struct tu {
    const uint8_t *data;
    size_t len;
};

static struct tu *tus;
static size_t ntus, captus;

static void add_tu(const uint8_t *data, size_t len)
{
    if (ntus == captus) {
        captus = captus ? captus * 2 : 64;
        tus = realloc(tus, captus * sizeof *tus);
        if (!tus) {
            perror("realloc");
            exit(2);
        }
    }
    tus[ntus].data = data;
    tus[ntus].len = len;
    ntus++;
}

/* leb128() (AV1 spec 4.10.5); returns bytes used, 0 on overrun. */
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

static int split_ivf(const uint8_t *data, size_t size)
{
    size_t off = data[6] | data[7] << 8;
    while (off + 12 <= size) {
        uint32_t len = data[off] | data[off + 1] << 8 | data[off + 2] << 16 |
                       (uint32_t)data[off + 3] << 24;
        if (off + 12 + len > size)
            return -1;
        add_tu(data + off + 12, len);
        off += 12 + len;
    }
    return off == size ? 0 : -1;
}

/* Low-overhead bitstream format (spec 5.2): every OBU carries obu_size;
 * a temporal unit starts at each temporal delimiter OBU. */
static int split_obu(const uint8_t *data, size_t size)
{
    size_t off = 0, start = 0;
    while (off < size) {
        uint8_t h = data[off];
        size_t hl = (h & 4) ? 2 : 1;
        uint64_t sz;
        if (!(h & 2) || off + hl > size)
            return -1;
        size_t n = leb128(data + off + hl, size - off - hl, &sz);
        if (!n || sz > size - off - hl - n)
            return -1;
        if (((h >> 3) & 15) == 2 && off > start) {
            add_tu(data + start, off - start);
            start = off;
        }
        off += hl + n + sz;
    }
    if (off > start)
        add_tu(data + start, off - start);
    return 0;
}

/* Annex B (spec B.2): temporal_unit(size) -> frame_unit(size) -> obu_length
 * + OBU without obu_size.  Each OBU is rewritten into the low-overhead
 * form (obu_has_size_field = 1 and an inserted leb128 obu_size) so
 * av1_dec_decode receives a section 5.2 temporal unit. */
static int split_annexb(const uint8_t *data, size_t size)
{
    size_t off = 0;
    while (off < size) {
        uint64_t tsz;
        size_t n = leb128(data + off, size - off, &tsz);
        if (!n || tsz > size - off - n)
            return -1;
        size_t tend = off + n + tsz, p = off + n;
        uint8_t *buf = malloc(tsz * 2 + 64), *w = buf;
        if (!buf)
            return -1;
        while (p < tend) {
            uint64_t fsz;
            n = leb128(data + p, tend - p, &fsz);
            if (!n || fsz > tend - p - n)
                return -1;
            size_t fend = p + n + fsz;
            p += n;
            while (p < fend) {
                uint64_t olen;
                n = leb128(data + p, fend - p, &olen);
                if (!n || !olen || olen > fend - p - n)
                    return -1;
                p += n;
                uint8_t h = data[p];
                size_t hl = (h & 4) ? 2 : 1;
                if (hl > olen)
                    return -1;
                if (h & 2) {
                    /* B.3 note: obu_size and obu_length must agree, else
                     * the packed bitstream is invalid. */
                    uint64_t inner;
                    size_t m = leb128(data + p + hl, olen - hl, &inner);
                    if (!m || inner != olen - hl - m)
                        return -1;
                    memcpy(w, data + p, olen);
                    w += olen;
                } else {
                    uint64_t payload = olen - hl;
                    *w++ = h | 2;
                    if (hl == 2)
                        *w++ = data[p + 1];
                    uint64_t v = payload;
                    do {
                        uint8_t b = v & 0x7f;
                        v >>= 7;
                        *w++ = b | (v ? 0x80 : 0);
                    } while (v);
                    memcpy(w, data + p + hl, payload);
                    w += payload;
                }
                p += olen;
            }
        }
        add_tu(buf, (size_t)(w - buf));
        off = tend;
    }
    return 0;
}

/* Header-only pass over the whole stream on a minimal context: the largest
 * frame it codes (av1_dec_peak_size).  0 on success. */
static int scan_frame_size(const char *in_path, uint32_t mode, uint32_t wh[2])
{
    uint64_t bytes = av1_dec_work_size(16, 16, 1);
    void *ctx = NULL;
    if (!bytes || posix_memalign(&ctx, 64, bytes)) {
        fprintf(stderr, "%s: cannot allocate the header-scan context\n", in_path);
        return -1;
    }
    int st = av1_dec_init(ctx, bytes, 16, 16, 1, simd);
    if (st == AV1_OK)
        st = av1_dec_set_output(ctx, mode);
    if (st != AV1_OK) {
        fprintf(stderr, "%s: header-scan context setup failed (%d)\n", in_path, st);
        free(ctx);
        return -1;
    }
    for (size_t i = 0; i < ntus; i++) {
        st = av1_dec_parse_headers(ctx, tus[i].data, tus[i].len);
        if (st != AV1_OK) {
            fprintf(stderr, "%s: temporal unit %zu: av1_dec_parse_headers failed (%d)\n",
                    in_path, i, st);
            free(ctx);
            return -1;
        }
    }
    st = av1_dec_peak_size(ctx, wh);
    free(ctx);
    if (st != AV1_OK) {
        fprintf(stderr, "%s: no frame header in the stream (%d)\n", in_path, st);
        return -1;
    }
    return 0;
}

/* the output checks, per frame in output order */
struct sink {
    const char *path;
    FILE *out, *list;
    struct md5 all;
    int verify;
    unsigned frames, bad, tu;
};

static int take_frame(void *arg, const struct av1_frame *fr)
{
    struct sink *k = arg;
    uint32_t cw = (fr->width + fr->subsampling_x) >> fr->subsampling_x;
    uint32_t ch = (fr->height + fr->subsampling_y) >> fr->subsampling_y;
    struct md5 m;
    md5_init(&m);
    struct md5 *pm = k->list ? &m : NULL, *pa = k->verify ? &k->all : NULL;
    put_plane(k->out, pm, pa, fr->y, fr->stride_y, fr->width, fr->height, fr->bit_depth, 0);
    put_plane(k->out, pm, pa, fr->u, fr->stride_uv, cw, ch, fr->bit_depth, fr->mono_chrome);
    put_plane(k->out, pm, pa, fr->v, fr->stride_uv, cw, ch, fr->bit_depth, fr->mono_chrome);
    if (k->list) {
        char got[33], want[33];
        md5_final(&m, got);
        if (!next_md5(k->list, want)) {
            fprintf(stderr, "%s: frame %u: more frames than the MD5 list\n", k->path,
                    k->frames);
            k->bad++;
        } else if (strcmp(got, want)) {
            fprintf(stderr, "%s: frame %u (TU %llu, %ux%u): md5 %s, expected %s\n", k->path,
                    k->frames, (unsigned long long)fr->tag, fr->width, fr->height, got, want);
            k->bad++;
        }
    }
    k->frames++;
    return 0;
}

int main(int argc, char **argv)
{
    const char *out_path = NULL, *md5_path = NULL, *in_path = NULL, *verify = NULL;
    int annexb = 0, size_only = 0, bad_simd = 0, threads = 0, n_fc = 0;
    uint32_t mode = 0;
    __builtin_cpu_init();
    simd = __builtin_cpu_supports("avx2") ? AV1_SIMD_AVX2 : 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--simd") && i + 1 < argc) {
            i++;
            if (!strcmp(argv[i], "scalar"))
                simd = 0;
            else if (!strcmp(argv[i], "avx2") && __builtin_cpu_supports("avx2"))
                simd = AV1_SIMD_AVX2;
            else
                bad_simd = 1;
        } else if (!strcmp(argv[i], "--annexb"))
            annexb = 1;
        else if (!strcmp(argv[i], "--all-layers"))
            mode = 1;
        else if (!strcmp(argv[i], "-o") && i + 1 < argc)
            out_path = argv[++i];
        else if (!strcmp(argv[i], "-m") && i + 1 < argc)
            md5_path = argv[++i];
        else if (!strcmp(argv[i], "--verify") && i + 1 < argc)
            verify = argv[++i];
        else if (!strcmp(argv[i], "-t") && i + 1 < argc)
            threads = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-f") && i + 1 < argc)
            n_fc = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--work-size"))
            size_only = 1;
        else
            in_path = argv[i];
    }
    if (threads < 0 || threads >= HX_CPU_MAX || n_fc < 0 || n_fc > AV1_MAX_FC ||
        (n_fc && !threads))
        in_path = NULL;
    if (threads && !n_fc)
        n_fc = (int)av1_dec_frame_contexts((uint32_t)threads);
    if (!threads)
        n_fc = 1;
    if (!in_path || bad_simd || (verify && strlen(verify) != 32)) {
        fprintf(stderr, "usage: %s [--simd scalar|avx2] [--annexb] [--all-layers] [-o out.yuv] "
                "[-m frames.md5] [--verify md5] [-t threads [-f frame_contexts]] "
                "[--work-size] stream.ivf|stream.obu\n", argv[0]);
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
    int split;
    if (annexb)
        split = split_annexb(data, (size_t)size);
    else if (size >= 32 && !memcmp(data, "DKIF", 4) && !memcmp(data + 8, "AV01", 4))
        split = split_ivf(data, (size_t)size);
    else
        split = split_obu(data, (size_t)size);
    if (split) {
        fprintf(stderr, "%s: malformed %s container\n", in_path,
                annexb ? "Annex B" : "IVF/OBU");
        return 1;
    }

    uint32_t wh[2];
    if (scan_frame_size(in_path, mode, wh))
        return 1;
    int st;
    uint64_t need = av1_dec_work_size(wh[0], wh[1], (uint32_t)n_fc);
    if (size_only) {
        printf("%ux%u %llu\n", wh[0], wh[1], (unsigned long long)need);
        free(data);
        return need ? 0 : 1;
    }
    void *work = NULL;
    if (!need || posix_memalign(&work, 64, need)) {
        fprintf(stderr, "%s: cannot size decoder for %ux%u\n", in_path, wh[0], wh[1]);
        return 1;
    }
    st = av1_dec_init(work, need, wh[0], wh[1], (uint32_t)n_fc, simd);
    if (st == AV1_OK)
        st = av1_dec_set_output(work, mode);
    if (st != AV1_OK) {
        fprintf(stderr, "%s: decoder setup failed (%d)\n", in_path, st);
        return 1;
    }
    struct av1_host_dec hd;
    if (threads) {
        host_exec_start(threads);
        host_exec_yield = 1;
        if (av1_host_dec_init(&hd, work, (uint32_t)n_fc, threads)) {
            perror("frame contexts");
            return 2;
        }
    }
    rowbuf = malloc((size_t)wh[0] * 2 + 64);
    struct sink k = {.path = in_path, .verify = verify != NULL};
    k.out = out_path ? fopen(out_path, "wb") : NULL;
    k.list = md5_path ? fopen(md5_path, "r") : NULL;
    FILE *list = k.list, *out = k.out;
    if ((out_path && !out) || (md5_path && !list) || !rowbuf) {
        perror("open");
        return 2;
    }

    md5_init(&k.all);
    unsigned tu = 0;
    for (; tu < ntus; tu++) {
        if (threads) {
            st = av1_host_dec_unit(&hd, tus[tu].data, tus[tu].len, tu, take_frame, &k);
            if (st != AV1_OK) {
                fprintf(stderr, "%s: temporal unit %u: frame-threaded decode failed (%d)\n",
                        in_path, tu, st);
                return 1;
            }
            continue;
        }
        st = av1_dec_decode(work, tus[tu].data, tus[tu].len);
        if (st != AV1_OK) {
            fprintf(stderr, "%s: temporal unit %u: av1_dec_decode failed (%d)\n",
                    in_path, tu, st);
            return 1;
        }
        struct av1_frame fr;
        while ((st = av1_dec_frame(work, &fr)) == AV1_OK) {
            fr.tag = tu;
            take_frame(&k, &fr);
        }
        if (st != AV1_ENOFRAME) {
            fprintf(stderr, "%s: temporal unit %u: av1_dec_frame failed (%d)\n",
                    in_path, tu, st);
            return 1;
        }
    }
    if (threads) {
        st = av1_host_dec_flush(&hd, take_frame, &k);
        if (st != AV1_OK) {
            fprintf(stderr, "%s: frame-threaded decode failed at the end (%d)\n", in_path, st);
            return 1;
        }
    }
    unsigned frames = k.frames, bad = k.bad;
    struct md5 all = k.all;
    if (list) {
        char want[33];
        if (next_md5(list, want)) {
            fprintf(stderr, "%s: decoded %u frames, MD5 list has more\n", in_path, frames);
            bad++;
        }
        fclose(list);
    }
    if (verify) {
        char got[33];
        md5_final(&all, got);
        if (strcasecmp(got, verify)) {
            fprintf(stderr, "%s: output md5 %s, expected %s\n", in_path, got, verify);
            bad++;
        }
    }
    if (out)
        fclose(out);
    printf("%s: %u temporal units, %u frames, %s\n", in_path, tu, frames,
           bad ? "MISMATCH" : "ok");
    free(work);
    free(rowbuf);
    free(data);
    return bad ? 1 : 0;
}

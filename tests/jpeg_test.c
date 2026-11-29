/* jpeg_test.c - lib/media/codec_jpeg.asm against libjpeg-turbo 3.x.
 *
 *   jpeg_test emit <dir>    writes the source images (PPM/PGM) the Makefile
 *                           rule encodes with the host cjpeg/jpegtran, and
 *                           the CMYK/YCCK (Adobe) fixtures made through
 *                           libjpeg's compression API.
 *   jpeg_test verify <dir> <workers>
 *                           decodes every <dir>/<name>.jpg at scales 1/1,
 *                           1/2, 1/4, 1/8 with both IDCT kernels (SSE2,
 *                           AVX2), running the decoder's task graphs in
 *                           node index order, and requires byte-exact
 *                           equality with libjpeg-turbo (JDCT_ISLOW, fancy
 *                           upsampling, no block smoothing, JCS_EXT_BGRA;
 *                           CMYK output mapped by R = round(C*K/255) etc.).
 *                           Every decode is repeated in a random topological
 *                           order and on <workers> executor threads
 *                           (runtime/exec.asm, tests/graph_drive.h) and must
 *                           give the same bytes.  Fixtures named x_* must be
 *                           rejected with the status in their name.  Also
 *                           checks jpeg_info fields, the exact work size (one
 *                           byte less fails), unaligned work, writes confined
 *                           to the output rows, reads/writes confined to
 *                           input, work and participant work (guard pages),
 *                           EXIF orientation parsing, default (K.3) tables
 *                           when DHT is absent, truncation, argument errors
 *                           and 900 corrupted streams (every schedule agrees
 *                           on success and pixels).
 *   jpeg_test bench <file> <workers>
 *                           decode time of <file> serially and on <workers>
 *                           executor threads (best of 9).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <jpeglib.h>

#include "graph_drive.h"

extern int jpeg_info(const void *bytes, uint64_t len, void *info);
extern int jpeg_start(void *work, uint64_t work_bytes, const void *bytes, uint64_t len, void *dst,
                      uint64_t stride, uint32_t scale, uint32_t simd);
extern int jpeg_node(void *work, uint32_t node, void *part);

#define JI_WIDTH 0
#define JI_HEIGHT 4
#define JI_COMPONENTS 8
#define JI_COLOR 9
#define JI_PROCESS 10
#define JI_ORIENTATION 11
#define JI_WORK 16
#define JI_PART 48
#define JI_SIZE 64

/* JG graph header at the start of the work memory */
typedef struct {
    struct dag_node *nodes;
    uint32_t *succ, *remain;
    uint32_t nnodes, nsucc;
} jg_t;

enum { E_OK, E_ARGS, E_FORMAT, E_UNSUPPORTED, E_DATA, E_TRUNCATED, E_WORK };

typedef struct {
    uint32_t w, h;
    uint8_t ncomp, color, process, orientation;
    uint64_t work[4];
    uint32_t part[4];
} info_t;

static int failures;
#define FAIL(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } while (0)

static int get_info(const unsigned char *b, size_t n, info_t *o) {
    unsigned char rec[JI_SIZE];
    memset(rec, 0xCC, sizeof rec);
    int st = jpeg_info(b, n, rec);
    memcpy(&o->w, rec + JI_WIDTH, 4);
    memcpy(&o->h, rec + JI_HEIGHT, 4);
    o->ncomp = rec[JI_COMPONENTS];
    o->color = rec[JI_COLOR];
    o->process = rec[JI_PROCESS];
    o->orientation = rec[JI_ORIENTATION];
    memcpy(o->work, rec + JI_WORK, 32);
    memcpy(o->part, rec + JI_PART, 16);
    return st;
}

/* ---- guarded buffers: [base, base+len) ends exactly at a PROT_NONE page */
typedef struct { void *map; size_t maplen; unsigned char *p; } guard_t;

static unsigned char *guard_alloc(guard_t *g, size_t len) {
    long pg = sysconf(_SC_PAGESIZE);
    size_t body = (len + (size_t)pg - 1) / (size_t)pg * (size_t)pg;
    g->maplen = body + (size_t)pg;
    g->map = mmap(NULL, g->maplen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (g->map == MAP_FAILED) { perror("mmap"); exit(2); }
    if (mprotect((unsigned char *)g->map + body, (size_t)pg, PROT_NONE) != 0) { perror("mprotect"); exit(2); }
    g->p = (unsigned char *)g->map + body - len;
    return g->p;
}

static void guard_free(guard_t *g) { munmap(g->map, g->maplen); }

/* ---- deterministic generator */
static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void) {
    uint64_t x = rng_state;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    rng_state = x;
    return (uint32_t)(x >> 32);
}

/* ---- source images */
enum { PAT_GRAD, PAT_NOISE, PAT_TEXT, PAT_MIX };

static void render(unsigned char *px, int w, int h, int pat) {
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            unsigned char *p = px + ((size_t)y * w + x) * 3;
            int fx = w > 1 ? x * 255 / (w - 1) : 128, fy = h > 1 ? y * 255 / (h - 1) : 64;
            switch (pat) {
            case PAT_GRAD:
                p[0] = (unsigned char)fx;
                p[1] = (unsigned char)fy;
                p[2] = (unsigned char)((fx + fy) / 2 ^ ((x / 16 + y / 16) & 1) * 40);
                break;
            case PAT_NOISE:
                p[0] = (unsigned char)rnd(); p[1] = (unsigned char)rnd(); p[2] = (unsigned char)rnd();
                break;
            default:
                p[0] = p[1] = p[2] = 255;
                if (pat == PAT_MIX) {
                    p[0] = (unsigned char)(fx ^ (rnd() & 15));
                    p[1] = (unsigned char)(fy + (rnd() & 31));
                    p[2] = (unsigned char)((x * 7 + y * 3) & 255);
                }
                break;
            }
        }
    if (pat == PAT_TEXT || pat == PAT_MIX) {
        /* glyph-like strokes: thin horizontal/vertical bars and boxes */
        int strokes = w * h / 60 + 4;
        for (int s = 0; s < strokes; s++) {
            int x0 = (int)(rnd() % (unsigned)w), y0 = (int)(rnd() % (unsigned)h);
            int vert = rnd() & 1, len = 2 + (int)(rnd() % 9), thick = 1 + (int)(rnd() % 2);
            unsigned char c[3] = {0, 0, 0};
            if ((rnd() & 3) == 0) { c[0] = (unsigned char)rnd(); c[1] = (unsigned char)rnd(); c[2] = (unsigned char)rnd(); }
            for (int i = 0; i < len; i++)
                for (int t = 0; t < thick; t++) {
                    int x = vert ? x0 + t : x0 + i, y = vert ? y0 + i : y0 + t;
                    if (x < w && y < h) memcpy(px + ((size_t)y * w + x) * 3, c, 3);
                }
        }
    }
}

static void write_pnm(const char *dir, const char *name, int w, int h, int pat, int gray) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    unsigned char *px = malloc((size_t)w * h * 3);
    render(px, w, h, pat);
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    fprintf(f, "%s\n%d %d\n255\n", gray ? "P5" : "P6", w, h);
    if (gray) {
        for (size_t i = 0; i < (size_t)w * h; i++) fputc((px[i * 3] * 2 + px[i * 3 + 1] * 5 + px[i * 3 + 2]) / 8, f);
    } else {
        fwrite(px, 3, (size_t)w * h, f);
    }
    fclose(f);
    free(px);
}

/* CMYK/YCCK through the libjpeg compression API (Adobe APP14 marker). */
static void write_cmyk(const char *dir, const char *name, J_COLOR_SPACE cs, int sub, int prog, int restart) {
    int w = 97, h = 61;
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    unsigned char *rgb = malloc((size_t)w * h * 3), *cmyk = malloc((size_t)w * h * 4);
    render(rgb, w, h, PAT_MIX);
    for (int i = 0; i < w * h; i++) {
        int k = 255 - (rgb[i * 3] > rgb[i * 3 + 1] ? (rgb[i * 3] > rgb[i * 3 + 2] ? rgb[i * 3] : rgb[i * 3 + 2])
                                                   : (rgb[i * 3 + 1] > rgb[i * 3 + 2] ? rgb[i * 3 + 1] : rgb[i * 3 + 2]));
        /* Adobe-inverted CMYK: stored value = 255 - ink */
        cmyk[i * 4 + 0] = (unsigned char)(255 - (255 - rgb[i * 3 + 0] - k < 0 ? 0 : 255 - rgb[i * 3 + 0] - k));
        cmyk[i * 4 + 1] = (unsigned char)(255 - (255 - rgb[i * 3 + 1] - k < 0 ? 0 : 255 - rgb[i * 3 + 1] - k));
        cmyk[i * 4 + 2] = (unsigned char)(255 - (255 - rgb[i * 3 + 2] - k < 0 ? 0 : 255 - rgb[i * 3 + 2] - k));
        cmyk[i * 4 + 3] = (unsigned char)(255 - k);
    }
    struct jpeg_compress_struct c;
    struct jpeg_error_mgr e;
    c.err = jpeg_std_error(&e);
    jpeg_create_compress(&c);
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    jpeg_stdio_dest(&c, f);
    c.image_width = (JDIMENSION)w;
    c.image_height = (JDIMENSION)h;
    c.input_components = 4;
    c.in_color_space = JCS_CMYK;
    jpeg_set_defaults(&c);
    jpeg_set_colorspace(&c, cs);
    jpeg_set_quality(&c, 85, TRUE);
    if (sub) {
        c.comp_info[0].h_samp_factor = 2; c.comp_info[0].v_samp_factor = 2;
        c.comp_info[3].h_samp_factor = 2; c.comp_info[3].v_samp_factor = 2;
    }
    if (prog) jpeg_simple_progression(&c);
    c.restart_interval = (unsigned)restart;
    jpeg_start_compress(&c, TRUE);
    while (c.next_scanline < c.image_height) {
        JSAMPROW row = cmyk + (size_t)c.next_scanline * w * 4;
        jpeg_write_scanlines(&c, &row, 1);
    }
    jpeg_finish_compress(&c);
    jpeg_destroy_compress(&c);
    fclose(f);
    free(rgb);
    free(cmyk);
}

static int emit(const char *dir) {
    write_pnm(dir, "grad.ppm", 333, 201, PAT_GRAD, 0);
    write_pnm(dir, "noise.ppm", 333, 201, PAT_NOISE, 0);
    write_pnm(dir, "text.ppm", 333, 201, PAT_TEXT, 0);
    write_pnm(dir, "tiny.ppm", 1, 1, PAT_MIX, 0);
    write_pnm(dir, "odd.ppm", 17, 9, PAT_MIX, 0);
    write_pnm(dir, "small.ppm", 2, 7, PAT_MIX, 0);
    write_pnm(dir, "mix.ppm", 640, 480, PAT_MIX, 0);
    write_pnm(dir, "gray.pgm", 333, 201, PAT_TEXT, 1);
    write_cmyk(dir, "c_cmyk444.jpg", JCS_CMYK, 0, 0, 0);
    write_cmyk(dir, "c_ycck420.jpg", JCS_YCCK, 1, 0, 3);
    write_cmyk(dir, "c_cmykprog.jpg", JCS_CMYK, 0, 1, 0);
    write_cmyk(dir, "c_ycckprog.jpg", JCS_YCCK, 1, 1, 0);
    return 0;
}

/* ---- libjpeg-turbo reference */
static unsigned char mul255(unsigned a, unsigned b) {
    unsigned t = a * b + 128;
    return (unsigned char)((t + (t >> 8)) >> 8);
}

static unsigned char *ref_decode(const unsigned char *b, size_t n, unsigned scale, unsigned *ow, unsigned *oh) {
    struct jpeg_decompress_struct c;
    struct jpeg_error_mgr e;
    c.err = jpeg_std_error(&e);
    jpeg_create_decompress(&c);
    jpeg_mem_src(&c, b, (unsigned long)n);
    jpeg_read_header(&c, TRUE);
    c.scale_num = 1;
    c.scale_denom = 1u << scale;
    c.dct_method = JDCT_ISLOW;
    c.do_fancy_upsampling = TRUE;
    c.do_block_smoothing = FALSE;
    int cmyk = c.num_components == 4;
    c.out_color_space = cmyk ? JCS_CMYK : JCS_EXT_BGRA;
    jpeg_start_decompress(&c);
    *ow = c.output_width;
    *oh = c.output_height;
    unsigned char *out = malloc((size_t)*ow * *oh * 4);
    while (c.output_scanline < c.output_height) {
        unsigned char *row = out + (size_t)c.output_scanline * *ow * 4;
        jpeg_read_scanlines(&c, &row, 1);
        if (cmyk)
            for (unsigned x = 0; x < *ow; x++) {
                unsigned char *p = row + x * 4, cc = p[0], m = p[1], y = p[2], k = p[3];
                p[0] = mul255(y, k);
                p[1] = mul255(m, k);
                p[2] = mul255(cc, k);
                p[3] = 255;
            }
    }
    jpeg_finish_decompress(&c);
    jpeg_destroy_decompress(&c);
    return out;
}

static int ref_header(const unsigned char *b, size_t n, struct jpeg_decompress_struct *c, struct jpeg_error_mgr *e) {
    c->err = jpeg_std_error(e);
    jpeg_create_decompress(c);
    jpeg_mem_src(c, b, (unsigned long)n);
    return jpeg_read_header(c, TRUE);
}

static int sof_process(const unsigned char *b, size_t n) {
    for (size_t i = 2; i + 4 <= n;) {
        if (b[i] != 0xFF) return -1;
        unsigned m = b[i + 1];
        if (m == 0xC0 || m == 0xC1 || m == 0xC2) return (int)(m - 0xC0);
        i += 2 + ((size_t)b[i + 2] << 8 | b[i + 3]);
    }
    return -1;
}

static int workers = 1;

/* Participant blocks, each ending at a guard page: block p at base + p *
 * stride. */
typedef struct { guard_t g; unsigned char *base; uint64_t stride; } parts_t;

static void parts_alloc(parts_t *pt, uint32_t part, int count) {
    long pg = sysconf(_SC_PAGESIZE);
    size_t body = (part + (size_t)pg - 1) / (size_t)pg * (size_t)pg;
    pt->stride = body + (size_t)pg;
    guard_alloc(&pt->g, pt->stride * (size_t)count - (size_t)pg);
    unsigned char *map = pt->g.p;
    for (int i = 0; i + 1 < count; i++)
        if (mprotect(map + pt->stride * (size_t)i + body, (size_t)pg, PROT_NONE) != 0) { perror("mprotect"); exit(2); }
    pt->base = map + body - part;
}

/* The driver of codec_jpeg.inc: jpeg_start, then each graph under `sched`
 * until JG_NNODES is 0. */
static int run_decode(enum gd_sched sched, unsigned char *work, uint64_t work_bytes, const unsigned char *in,
                      size_t n, unsigned char *dst, size_t stride, unsigned scale, unsigned simd,
                      parts_t *pt) {
    int st = jpeg_start(work, work_bytes, in, n, dst, stride, scale, simd);
    jg_t *g = (jg_t *)work;
    while (st == E_OK && g->nnodes)
        st = gd_run(sched, (gd_node_fn)jpeg_node, work, g->nodes, g->succ, g->remain, g->nnodes, pt->base,
                    pt->stride);
    return st;
}

/* Decode with our implementation into a stride-padded, sentinel-filled
 * buffer; input, work and participant work end at guard pages.  Returns
 * status; on success *out holds tightly packed rows.  Nothing outside the
 * output rows is written, whatever the status. */
static int our_decode_sched(const unsigned char *b, size_t n, unsigned scale, unsigned simd, uint64_t work_bytes,
                            uint32_t part, enum gd_sched sched, unsigned ow, unsigned oh, unsigned char **out) {
    guard_t gi, gw;
    parts_t pt;
    unsigned char *in = guard_alloc(&gi, n);
    memcpy(in, b, n);
    unsigned char *work = guard_alloc(&gw, (work_bytes + 63) & ~(uint64_t)63);
    parts_alloc(&pt, part, sched == GD_THREADS ? workers : 1);
    size_t stride = (size_t)ow * 4 + 12;
    size_t dlen = stride * (oh + 1) + 64;
    unsigned char *dst = malloc(dlen);
    memset(dst, 0xA5, dlen);
    int st = run_decode(sched, work, work_bytes, in, n, dst, stride, scale, simd, &pt);
    if (st == E_OK) *out = malloc((size_t)ow * oh * 4 + 1);
    for (unsigned y = 0; y < oh; y++) {
        if (st == E_OK) memcpy(*out + (size_t)y * ow * 4, dst + y * stride, (size_t)ow * 4);
        for (size_t i = (size_t)ow * 4; i < stride; i++)
            if (dst[y * stride + i] != 0xA5) { FAIL("write outside row %u (status %d)", y, st); break; }
    }
    for (size_t i = stride * oh; i < dlen; i++)
        if (dst[i] != 0xA5) { FAIL("write below the image (status %d)", st); break; }
    free(dst);
    guard_free(&gi);
    guard_free(&gw);
    guard_free(&pt.g);
    return st;
}

/* Serial decode; the permuted and threaded schedules must agree with it
 * (same pixels on success, failure on failure). */
static int our_decode(const unsigned char *b, size_t n, unsigned scale, unsigned simd, uint64_t work_bytes,
                      uint32_t part, unsigned ow, unsigned oh, unsigned char **out) {
    int st = our_decode_sched(b, n, scale, simd, work_bytes, part, GD_SERIAL, ow, oh, out);
    for (int k = GD_PERMUTED; k <= GD_THREADS; k++) {
        unsigned char *other = NULL;
        int st2 = our_decode_sched(b, n, scale, simd, work_bytes, part, (enum gd_sched)k, ow, oh, &other);
        if ((st == E_OK) != (st2 == E_OK))
            FAIL("schedule %d: status %d, serial %d", k, st2, st);
        else if (st == E_OK && memcmp(*out, other, (size_t)ow * oh * 4) != 0)
            FAIL("schedule %d: pixels differ from the serial decode", k);
        free(other);
    }
    return st;
}

static unsigned char *load(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc((size_t)len);
    if (fread(b, 1, (size_t)len, f) != (size_t)len) { perror(path); exit(2); }
    fclose(f);
    *n = (size_t)len;
    return b;
}

static long comparisons;

static void verify_fixture(const char *name, const unsigned char *b, size_t n, int simd_count) {
    struct jpeg_decompress_struct c;
    struct jpeg_error_mgr e;
    ref_header(b, n, &c, &e);
    info_t in;
    int st = get_info(b, n, &in);
    if (st != E_OK) { FAIL("%s: jpeg_info status %d", name, st); jpeg_destroy_decompress(&c); return; }
    static const int csmap[] = {[JCS_GRAYSCALE] = 0, [JCS_YCbCr] = 1, [JCS_RGB] = 2, [JCS_CMYK] = 3, [JCS_YCCK] = 4};
    int proc = sof_process(b, n);
    if (in.w != c.image_width || in.h != c.image_height || in.ncomp != c.num_components ||
        in.color != csmap[c.jpeg_color_space] || in.process != proc || in.orientation != 1 ||
        (in.process == 2) != (c.progressive_mode != 0))
        FAIL("%s: info mismatch w %u/%u h %u/%u n %u/%d cs %u/%d proc %u/%d orient %u", name, in.w, c.image_width,
             in.h, c.image_height, in.ncomp, c.num_components, in.color, csmap[c.jpeg_color_space], in.process, proc,
             in.orientation);
    jpeg_destroy_decompress(&c);
    for (unsigned s = 0; s < 4; s++) {
        unsigned ow, oh;
        unsigned char *ref = ref_decode(b, n, s, &ow, &oh);
        if (ow != (in.w + (1u << s) - 1) >> s || oh != (in.h + (1u << s) - 1) >> s)
            FAIL("%s: scale %u reference size %ux%u", name, s, ow, oh);
        if (s > 0 && in.work[s] > in.work[s - 1]) FAIL("%s: work grows with scale", name);
        for (int simd = 0; simd < simd_count; simd++) {
            unsigned char *ours = NULL;
            st = our_decode(b, n, s, (unsigned)simd, in.work[s], in.part[s], ow, oh, &ours);
            comparisons++;
            if (st != E_OK) { FAIL("%s: scale %u simd %d status %d", name, s, simd, st); continue; }
            if (memcmp(ours, ref, (size_t)ow * oh * 4) != 0) {
                size_t i = 0;
                while (ours[i] == ref[i]) i++;
                FAIL("%s: scale %u simd %d differs at pixel (%zu,%zu) channel %zu: %u vs ref %u", name, s, simd,
                     i / 4 % ow, i / 4 / ow, i % 4, ours[i], ref[i]);
            }
            free(ours);
            if (in.work[s] > 0) {
                unsigned char *dummy = NULL;
                st = our_decode_sched(b, n, s, (unsigned)simd, in.work[s] - 1, in.part[s], GD_SERIAL, ow, oh,
                                      &dummy);
                if (st != E_WORK) FAIL("%s: scale %u work-1 status %d", name, s, st);
                free(dummy);
            }
        }
        free(ref);
    }
}

/* Insert an APP1 EXIF segment after SOI. */
static unsigned char *with_exif(const unsigned char *b, size_t n, int big, unsigned tag_type, unsigned count,
                                unsigned value, int truncate_ifd, size_t *outn) {
    unsigned char t[64];
    size_t k = 0;
    memcpy(t, "Exif\0\0", 6);
    k = 6;
    unsigned char *tiff = t + k;
#define P16(o, v) do { if (big) { tiff[o] = (unsigned char)((v) >> 8); tiff[(o) + 1] = (unsigned char)(v); } \
                       else { tiff[o] = (unsigned char)(v); tiff[(o) + 1] = (unsigned char)((v) >> 8); } } while (0)
#define P32(o, v) do { if (big) { P16(o, (v) >> 16); P16((o) + 2, (v) & 0xFFFF); } \
                       else { P16(o, (v) & 0xFFFF); P16((o) + 2, (v) >> 16); } } while (0)
    tiff[0] = tiff[1] = big ? 'M' : 'I';
    P16(2, 42);
    P32(4, 8);
    P16(8, 2);                                  /* two entries */
    P16(10, 0x010F); P16(12, 2); P32(14, 4); P32(18, 0x00434241);   /* Make, ASCII */
    P16(22, 0x0112); P16(24, tag_type); P32(26, count);
    tiff[30] = tiff[31] = tiff[32] = tiff[33] = 0;
    P16(30, value);
    P32(34, 0);                                 /* next IFD */
    size_t tlen = truncate_ifd ? 30 : 38;
    k += tlen;
    size_t seg = 2 + k;
    unsigned char *o = malloc(n + seg + 2);
    o[0] = 0xFF; o[1] = 0xD8; o[2] = 0xFF; o[3] = 0xE1;
    o[4] = (unsigned char)(seg >> 8); o[5] = (unsigned char)seg;
    memcpy(o + 6, t, k);
    memcpy(o + 6 + k, b + 2, n - 2);
    *outn = n + seg + 2;
    return o;
#undef P16
#undef P32
}

/* Copy without the DHT segments before the first SOS (Motion-JPEG style). */
static unsigned char *without_dht(const unsigned char *b, size_t n, size_t *outn) {
    unsigned char *o = malloc(n);
    size_t i = 2, k = 2;
    memcpy(o, b, 2);
    while (i + 4 <= n && b[i] == 0xFF && b[i + 1] != 0xDA) {
        size_t seg = 2 + ((size_t)b[i + 2] << 8 | b[i + 3]);
        if (b[i + 1] != 0xC4) { memcpy(o + k, b + i, seg); k += seg; }
        i += seg;
    }
    memcpy(o + k, b + i, n - i);
    *outn = k + n - i;
    return o;
}

/* Sequential streams without DHT use the T.81 K.3 tables (as libjpeg-turbo
 * does); progressive ones have no default and must be rejected. */
static void default_table_checks(const unsigned char *b, size_t n, const unsigned char *prog, size_t pn) {
    size_t m;
    unsigned char *x = without_dht(b, n, &m);
    if (m >= n) FAIL("no DHT segment removed");
    verify_fixture("b_text_q90_2x2 without DHT", x, m, 2);
    free(x);
    x = without_dht(prog, pn, &m);
    info_t in;
    unsigned char *dummy = NULL;
    if (get_info(x, m, &in) != E_OK) FAIL("progressive without DHT: info rejected");
    else if (our_decode(x, m, 0, 0, in.work[0], in.part[0], in.w, in.h, &dummy) != E_FORMAT)
        FAIL("progressive without DHT accepted");
    free(dummy);
    free(x);
}

static void exif_checks(const unsigned char *b, size_t n) {
    struct { int big; unsigned type, count, value; int trunc; unsigned want; } cases[] = {
        {0, 3, 1, 6, 0, 6}, {1, 3, 1, 8, 0, 8}, {0, 3, 1, 3, 0, 3}, {1, 3, 1, 9, 0, 1},
        {0, 4, 1, 6, 0, 1}, {0, 3, 2, 6, 0, 1}, {1, 3, 1, 5, 1, 1}, {0, 3, 1, 0, 0, 1},
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        size_t m;
        unsigned char *x = with_exif(b, n, cases[i].big, cases[i].type, cases[i].count, cases[i].value,
                                     cases[i].trunc, &m);
        info_t in;
        int st = get_info(x, m, &in);
        if (st != E_OK || in.orientation != cases[i].want)
            FAIL("exif case %zu: status %d orientation %u want %u", i, st, in.orientation, cases[i].want);
        unsigned ow, oh;
        unsigned char *ref = ref_decode(b, n, 0, &ow, &oh), *ours = NULL;
        st = our_decode(x, m, 0, 0, in.work[0], in.part[0], ow, oh, &ours);
        if (st != E_OK || memcmp(ours, ref, (size_t)ow * oh * 4) != 0) FAIL("exif case %zu: pixels changed", i);
        free(ours);
        free(ref);
        free(x);
    }
}

static void error_checks(const unsigned char *b, size_t n, const unsigned char *prog, size_t pn,
                         const unsigned char *rst, size_t rn) {
    info_t in;
    unsigned char *dummy = NULL;
    get_info(b, n, &in);
    unsigned ow = in.w, oh = in.h;
    static const unsigned char png[] = {0x89, 'P', 'N', 'G', 13, 10, 26, 10, 0, 0, 0, 13};
    if (get_info(png, sizeof png, &in) != E_FORMAT) FAIL("png signature not rejected");
    if (get_info(b, 1, &in) != E_FORMAT) FAIL("1-byte input not rejected");
    if (get_info(b, 40, &in) != E_TRUNCATED) FAIL("header truncation not reported");
    if (jpeg_info(NULL, n, &in) != E_ARGS) FAIL("null bytes accepted");
    get_info(b, n, &in);
    for (size_t cut = n / 3; cut < n; cut += n / 3) {
        int st = our_decode(b, cut, 0, 0, in.work[0], in.part[0], ow, oh, &dummy);
        if (st != E_TRUNCATED) FAIL("truncated at %zu: status %d", cut, st);
    }
    if (our_decode(b, n - 2, 0, 0, in.work[0], in.part[0], ow, oh, &dummy) != E_TRUNCATED)
        FAIL("missing EOI accepted");
    unsigned char *work = aligned_alloc(64, (in.work[0] + 127) & ~(uint64_t)63), *dst = malloc((size_t)ow * oh * 4);
    parts_t pt;
    parts_alloc(&pt, in.part[0], 1);
    if (jpeg_start(work, in.work[0], b, n, dst, (uint64_t)ow * 4, 4, 0) != E_ARGS) FAIL("scale 4 accepted");
    if (jpeg_start(work, in.work[0], b, n, dst, (uint64_t)ow * 4, 0, 2) != E_ARGS) FAIL("simd 2 accepted");
    if (jpeg_start(work, in.work[0], b, n, NULL, (uint64_t)ow * 4, 0, 0) != E_ARGS) FAIL("null dst accepted");
    if (jpeg_start(work + 8, in.work[0], b, n, dst, (uint64_t)ow * 4, 0, 0) != E_ARGS) FAIL("unaligned work accepted");
    if (jpeg_start(work, 100, b, n, dst, (uint64_t)ow * 4, 0, 0) != E_WORK) FAIL("tiny work accepted");
    if (run_decode(GD_SERIAL, work, in.work[0], b, n, dst, (uint64_t)ow * 4 - 1, 0, 0, &pt) != E_ARGS)
        FAIL("short stride accepted");
    guard_free(&pt.g);
    free(work);
    free(dst);
    /* Corrupted streams: any defined status, no access outside the buffers
     * (guard pages), no dst writes outside the rows; the schedules agree. */
    const unsigned char *srcs[3] = {b, prog, rst};
    size_t lens[3] = {n, pn, rn};
    int seen[7] = {0}, simd_pairs = 0;
    for (int i = 0; i < 900; i++) {
        const unsigned char *s = srcs[i % 3];
        size_t len = lens[i % 3];
        unsigned char *x = malloc(len);
        memcpy(x, s, len);
        int flips = 1 + (int)(rnd() % 8);
        for (int f = 0; f < flips; f++) {
            size_t at = (i % 5 == 0) ? 2 + rnd() % 600 % (len - 2) : len / 4 + rnd() % (len - len / 4);
            x[at] = (rnd() & 3) == 0 ? 0xFF : (unsigned char)rnd();
        }
        info_t xi;
        unsigned sc = (i & 4) ? (unsigned)(i % 4) : 0;
        int st = get_info(x, len, &xi);
        if (st == E_OK && xi.work[sc] < (256u << 20) && (uint64_t)xi.w * xi.h < (16u << 20)) {
            unsigned xow = (xi.w + (1u << sc) - 1) >> sc, xoh = (xi.h + (1u << sc) - 1) >> sc;
            st = our_decode(x, len, sc, 0, xi.work[sc], xi.part[sc], xow, xoh, &dummy);
            if (st == E_OK) {
                /* garbage coefficients reach the IDCT range limits: the two
                 * kernels must still agree bit for bit */
                unsigned char *other = NULL;
                int st2 = our_decode_sched(x, len, sc, 1, xi.work[sc], xi.part[sc], GD_SERIAL, xow, xoh, &other);
                if (st2 != E_OK || memcmp(dummy, other, (size_t)xow * xoh * 4) != 0)
                    FAIL("corrupt %d: SSE2 and AVX2 decodes differ (status %d)", i, st2);
                free(other);
                simd_pairs++;
            }
            free(dummy);
            dummy = NULL;
        }
        if (st < E_OK || st > E_TRUNCATED) FAIL("corrupt %d: status %d", i, st);
        else seen[st]++;
        free(x);
    }
    printf("corrupted streams: ok %d (%d SSE2/AVX2 pairs equal) format %d unsupported %d data %d truncated %d\n",
           seen[E_OK], simd_pairs, seen[E_FORMAT], seen[E_UNSUPPORTED], seen[E_DATA], seen[E_TRUNCATED]);
}

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

static int bench(const char *path) {
    size_t n;
    unsigned char *b = load(path, &n);
    info_t in;
    if (get_info(b, n, &in) != E_OK) { fprintf(stderr, "%s: not a JPEG\n", path); return 1; }
    unsigned char *work = aligned_alloc(64, (in.work[0] + 63) & ~(uint64_t)63);
    unsigned char *dst = malloc((size_t)in.w * in.h * 4);
    parts_t pt;
    parts_alloc(&pt, in.part[0], workers);
    int simd = __builtin_cpu_supports("avx2") ? 1 : 0;
    double best[2] = {1e9, 1e9};
    for (int rep = 0; rep < 9; rep++)
        for (int k = 0; k < 2; k++) {
            double t = now_s();
            int st = run_decode(k ? GD_THREADS : GD_SERIAL, work, in.work[0], b, n, dst, (size_t)in.w * 4, 0,
                                (unsigned)simd, &pt);
            t = now_s() - t;
            if (st != E_OK) { fprintf(stderr, "%s: status %d\n", path, st); return 1; }
            if (t < best[k]) best[k] = t;
        }
    printf("%s %ux%u: serial %.2f ms, %d workers %.2f ms (x%.2f)\n", path, in.w, in.h, best[0] * 1e3, workers,
           best[1] * 1e3, best[0] / best[1]);
    return 0;
}

static int cmpstr(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

static int verify(const char *dir) {
    if (!__builtin_cpu_supports("avx2")) {
        fprintf(stderr, "jpeg_test: host lacks AVX2; the AVX2 IDCT kernel cannot be verified\n");
        return 1;
    }
    DIR *d = opendir(dir);
    if (!d) { perror(dir); return 2; }
    char *names[256];
    int count = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) && count < 256) {
        size_t l = strlen(ent->d_name);
        if (l > 4 && strcmp(ent->d_name + l - 4, ".jpg") == 0) names[count++] = strdup(ent->d_name);
    }
    closedir(d);
    qsort(names, (size_t)count, sizeof names[0], cmpstr);
    int fixtures = 0;
    unsigned char *base = NULL, *prog = NULL, *rst = NULL;
    size_t basen = 0, progn = 0, rstn = 0;
    for (int i = 0; i < count; i++) {
        char path[4096];
        snprintf(path, sizeof path, "%s/%s", dir, names[i]);
        size_t n;
        unsigned char *b = load(path, &n);
        if (strncmp(names[i], "x_", 2) == 0) {
            /* x_<status>_*.jpg: must be rejected with that status */
            int want = atoi(names[i] + 2);
            info_t in;
            int st = get_info(b, n, &in);
            if (st != want) FAIL("%s: jpeg_info status %d, want %d", names[i], st, want);
            free(b);
            continue;
        }
        verify_fixture(names[i], b, n, 2);
        fixtures++;
        if (!base && strcmp(names[i], "b_text_q90_2x2.jpg") == 0) { base = b; basen = n; }
        else if (!prog && strcmp(names[i], "p_noise_q90_2x2.jpg") == 0) { prog = b; progn = n; }
        else if (!rst && strcmp(names[i], "r_noise_3b_2x1.jpg") == 0) { rst = b; rstn = n; }
        else free(b);
    }
    if (!base || !prog || !rst) {
        FAIL("reference fixtures b_text_q90_2x2.jpg / p_noise_q90_2x2.jpg / r_noise_3b_2x1.jpg missing");
        return 1;
    }
    exif_checks(base, basen);
    default_table_checks(base, basen, prog, progn);
    error_checks(base, basen, prog, progn, rst, rstn);
    if (fixtures < 60) FAIL("only %d fixtures", fixtures);
    printf("jpeg_test: %d fixtures, %ld byte-exact decodes (4 scales x SSE2/AVX2, each also permuted and on %d "
           "workers): %s\n", fixtures, comparisons, workers, failures ? "FAILED" : "passed");
    for (int i = 0; i < count; i++) free(names[i]);
    free(base);
    free(prog);
    free(rst);
    return failures ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "emit") == 0) return emit(argv[2]);
    if (argc == 4 && (strcmp(argv[1], "verify") == 0 || strcmp(argv[1], "bench") == 0)) {
        workers = atoi(argv[3]);
        if (workers < 1 || workers > HX_CPU_MAX) { fprintf(stderr, "jpeg_test: workers 1..%d\n", HX_CPU_MAX); return 2; }
        host_exec_start(workers);
        return argv[1][0] == 'v' ? verify(argv[2]) : bench(argv[2]);
    }
    fprintf(stderr, "usage: jpeg_test emit <dir> | verify <dir> <workers> | bench <file> <workers>\n");
    return 2;
}

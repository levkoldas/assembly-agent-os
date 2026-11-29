/* webp_test.c - lib/media/codec_webp.inc against libwebp 1.6.
 *
 *   webp_test gen <dir>    writes the fixture set
 *   webp_test check <dir>  decodes every fixture with the assembly decoder
 *
 * Fixtures are encoded at test time by libwebp's encoder - the library the
 * cwebp / img2webp tools are front ends of (WebPConfig fields stand for
 * their -q, -m, -segments, -sns, -f, -sharpness, -strong/-nostrong,
 * -partition_limit/-af, -sharp_yuv, -alpha_q, -alpha_method,
 * -alpha_filter, -exact, -near_lossless, -lossless -z options;
 * WebPAnimEncoder stands for img2webp, WebPMux for webpmux -frame) - from
 * deterministic synthetic pictures (gradients, hard-edged shapes, noise,
 * photo-like fields, few-colour palettes, alpha ramps and masks).
 *
 * Reference: WebPDecodeRGBA for still images and WebPAnimDecoder
 * (MODE_RGBA) for animations - libwebp's default "fancy" upsampling.  The
 * gate is byte-exact equality of every canvas pixel (BGRA vs RGBA swizzled)
 * after every frame, equal frame counts, durations (timestamps) and canvas
 * sizes.  Work memory starts at webp_info's WEBPI_WORK and grows only on
 * WEBP_E_BUDGET (at most one retry per frame, then it must succeed);
 * canvases and work buffers end at a PROT_NONE guard page and canvas rows
 * carry padding that must stay untouched.  Every fixture is also decoded
 * truncated at several lengths and with random byte corruptions: the
 * decoder must return (OK or an error) without touching memory outside
 * its buffers.
 *
 * webp_frame_next runs each frame's task graph in node index order; every
 * file (fixtures, truncated and corrupted copies) is decoded again with the
 * graphs run by webp_frame_start / webp_frame_node in a random topological
 * order and on <workers> executor threads (runtime/exec.asm,
 * tests/graph_drive.h): the same frames must succeed with the same canvas
 * bytes, and the same frames must fail.
 *
 *   webp_test check <dir> <workers>
 *   webp_test bench <file.webp> <workers>   serial vs threaded decode time
 */
#define _DEFAULT_SOURCE
#include <dirent.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <time.h>

#include <webp/decode.h>
#include <webp/demux.h>
#include <webp/encode.h>
#include <webp/mux.h>

#include "graph_drive.h"

/* codec_webp.inc */
enum { WEBP_OK, WEBP_END, WEBP_E_FORMAT, WEBP_E_TRUNCATED, WEBP_E_BITSTREAM,
       WEBP_E_BUDGET, WEBP_E_ARG };
typedef struct {
    uint32_t width, height, frames, loop, bgcolor, flags;
    uint64_t duration, work;
} webp_info_t;
typedef struct {
    const uint8_t *src, *end;
    uint8_t *canvas;
    uint64_t stride;
    const uint8_t *next;
    uint64_t need;
    uint32_t width, height, frames, index, state, anim;
    uint32_t prev_x, prev_y, prev_w, prev_h, prev_dispose, prev_key;
} webp_dec_t;
typedef struct {
    uint32_t index, duration, x, y, w, h, flags;
} webp_frame_t;
_Static_assert(sizeof(webp_info_t) == 40, "WEBPI_SIZE");
_Static_assert(offsetof(webp_info_t, work) == 32, "WEBPI_WORK");
_Static_assert(sizeof(webp_dec_t) == 96, "WEBPD_SIZE");
_Static_assert(offsetof(webp_dec_t, need) == 40, "WEBPD_NEED");
_Static_assert(offsetof(webp_dec_t, prev_key) == 92, "WEBPD_PREV_KEY");
_Static_assert(sizeof(webp_frame_t) == 28, "WEBPF_SIZE");

int webp_info(const uint8_t *src, size_t len, webp_info_t *info);
int webp_begin(webp_dec_t *dec, const uint8_t *src, size_t len,
               uint8_t *canvas, size_t stride);
int webp_frame_next(webp_dec_t *dec, webp_frame_t *frame, void *work,
                    size_t bytes);
int webp_frame_start(webp_dec_t *dec, webp_frame_t *frame, void *work,
                     size_t bytes);
int webp_frame_node(void *ctx, uint32_t node, void *part);
/* WG header at the frame context ((work + 63) & ~63) */
typedef struct {
    struct dag_node *nodes;
    uint32_t *succ, *remain;
    uint32_t nnodes, nsucc;
    uint64_t part;
} wg_t;
static int workers = 1;

/* ---------------------------------------------------------------- RNG */
static uint64_t rng_state;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 11);
}

/* ------------------------------------------------------ guarded memory */
typedef struct {
    uint8_t *map;
    size_t map_len;
    uint8_t *ptr;               /* ends exactly at the guard page */
} guarded_t;

static void guarded_alloc(guarded_t *g, size_t bytes)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    size_t body = (bytes + page - 1) / page * page;
    g->map_len = body + page;
    g->map = mmap(NULL, g->map_len, PROT_READ | PROT_WRITE,
                  MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (g->map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    if (mprotect(g->map + body, page, PROT_NONE)) {
        perror("mprotect");
        exit(2);
    }
    g->ptr = g->map + body - bytes;
}

static void guarded_free(guarded_t *g)
{
    munmap(g->map, g->map_len);
}

/* ---------------------------------------------------------- pictures */
enum { PIC_GRADIENT, PIC_SHAPES, PIC_NOISE, PIC_PHOTO, PIC_PALETTE,
       PIC_STRIPES };
enum { ALPHA_NONE, ALPHA_RAMP, ALPHA_MASK, ALPHA_HOLES };

/* RGBA picture: kind, alpha mode, palette size (PIC_PALETTE), seed. */
static uint8_t *make_picture(int kind, int alpha, int colors, int w, int h,
                             uint32_t seed)
{
    uint8_t *p = malloc((size_t)w * h * 4);
    uint32_t pal[256];
    rng_state = 0x9e3779b97f4a7c15ull ^ seed;
    for (int i = 0; i < 256; i++)
        pal[i] = rnd();
    int cx = (int)(rnd() % (unsigned)w), cy = (int)(rnd() % (unsigned)h);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            uint8_t *q = p + ((size_t)y * w + x) * 4;
            int r, g, b;
            switch (kind) {
            case PIC_GRADIENT:
                r = x * 255 / (w > 1 ? w - 1 : 1);
                g = y * 255 / (h > 1 ? h - 1 : 1);
                b = (x + y) * 255 / (w + h);
                break;
            case PIC_SHAPES: {
                int dx = x - cx, dy = y - cy;
                int in_circle = dx * dx + dy * dy < (w * w + h * h) / 16;
                int in_rect = x > w / 5 && x < w / 2 && y > h / 3 && y < h - 3;
                r = in_circle ? 230 : 20;
                g = in_rect ? 200 : (in_circle ? 40 : 90);
                b = ((x / 7 + y / 5) & 1) ? 180 : 60;
                break;
            }
            case PIC_NOISE:
                r = (int)(rnd() & 255);
                g = (int)(rnd() & 255);
                b = (int)(rnd() & 255);
                break;
            case PIC_PHOTO: {
                int n = (int)(rnd() % 13) - 6;
                r = 128 + (int)(90 * sin(x * 0.07 + y * 0.02)) + n;
                g = 120 + (int)(80 * cos(y * 0.05 - x * 0.03)) + n;
                b = 100 + (int)(70 * sin((x + y) * 0.04)) + n;
                break;
            }
            case PIC_PALETTE: {
                uint32_t c = pal[((x / 3) * 7 + (y / 2) * 3 + (x * y) % 5)
                                 % colors];
                r = c & 255;
                g = (c >> 8) & 255;
                b = (c >> 16) & 255;
                break;
            }
            default:
                r = (x & 1) ? 255 : 0;
                g = ((x + y) % 3) * 120;
                b = (y & 2) ? 250 : 10;
                break;
            }
            q[0] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            q[1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            q[2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            switch (alpha) {
            case ALPHA_RAMP:
                q[3] = (uint8_t)((x * 255 / (w > 1 ? w - 1 : 1) + y * 3) & 255);
                break;
            case ALPHA_MASK: {
                int dx = x - cx, dy = y - cy;
                q[3] = dx * dx + dy * dy < (w * w + h * h) / 10 ? 255 : 0;
                break;
            }
            case ALPHA_HOLES:
                q[3] = (uint8_t)(((x / 4 + y / 4) % 3) * 127);
                break;
            default:
                q[3] = 255;
                break;
            }
        }
    }
    return p;
}

/* -------------------------------------------------------- encoding */
typedef struct {
    float quality;
    int method, lossless, level;             /* level: -z preset or -1 */
    int segments, sns, filter, sharpness, filter_type, autofilter;
    int partitions, sharp_yuv;
    int alpha_comp, alpha_filter, alpha_q, exact, near_lossless;
} enc_t;

static enc_t enc_default(void)
{
    enc_t e = { 75.0f, 4, 0, -1, 4, 50, 60, 0, 1, 0, 0, 0, 1, 1, 100, 0,
                100 };
    return e;
}

static void apply_config(WebPConfig *cfg, const enc_t *e)
{
    if (!WebPConfigInit(cfg)) {
        fprintf(stderr, "WebPConfigInit\n");
        exit(2);
    }
    if (e->lossless && e->level >= 0) {
        if (!WebPConfigLosslessPreset(cfg, e->level)) {
            fprintf(stderr, "lossless preset\n");
            exit(2);
        }
    } else {
        cfg->lossless = e->lossless;
        cfg->quality = e->quality;
        cfg->method = e->method;
    }
    cfg->segments = e->segments;
    cfg->sns_strength = e->sns;
    cfg->filter_strength = e->filter;
    cfg->filter_sharpness = e->sharpness;
    cfg->filter_type = e->filter_type;
    cfg->autofilter = e->autofilter;
    cfg->partitions = e->partitions;
    cfg->use_sharp_yuv = e->sharp_yuv;
    cfg->alpha_compression = e->alpha_comp;
    cfg->alpha_filtering = e->alpha_filter;
    cfg->alpha_quality = e->alpha_q;
    cfg->exact = e->exact;
    cfg->near_lossless = e->near_lossless;
    if (!WebPValidateConfig(cfg)) {
        fprintf(stderr, "invalid config\n");
        exit(2);
    }
}

static void encode(const uint8_t *rgba, int w, int h, const enc_t *e,
                   WebPMemoryWriter *out)
{
    WebPConfig cfg;
    WebPPicture pic;
    apply_config(&cfg, e);
    if (!WebPPictureInit(&pic)) {
        fprintf(stderr, "WebPPictureInit\n");
        exit(2);
    }
    pic.use_argb = 1;
    pic.width = w;
    pic.height = h;
    if (!WebPPictureImportRGBA(&pic, rgba, w * 4)) {
        fprintf(stderr, "import\n");
        exit(2);
    }
    WebPMemoryWriterInit(out);
    pic.writer = WebPMemoryWrite;
    pic.custom_ptr = out;
    if (!WebPEncode(&cfg, &pic)) {
        fprintf(stderr, "WebPEncode error %d\n", pic.error_code);
        exit(2);
    }
    WebPPictureFree(&pic);
}

static void write_file(const char *dir, const char *name, const uint8_t *d,
                       size_t n)
{
    char path[512];
    snprintf(path, sizeof path, "%s/%s.webp", dir, name);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(d, 1, n, f) != n || fclose(f)) {
        perror(path);
        exit(2);
    }
}

static int fixture_count;

static void still(const char *dir, const char *name, int kind, int alpha,
                  int colors, int w, int h, const enc_t *e)
{
    uint8_t *rgba = make_picture(kind, alpha, colors, w, h,
                                 (uint32_t)fixture_count * 7919u + 1);
    WebPMemoryWriter out;
    encode(rgba, w, h, e, &out);
    write_file(dir, name, out.mem, out.size);
    WebPMemoryWriterClear(&out);
    free(rgba);
    fixture_count++;
}

/* Animation through WebPAnimEncoder (img2webp). */
static void anim_encoder(const char *dir, const char *name, int w, int h,
                         int frames, int mixed, int minimize, int kmin,
                         int kmax, int lossless, int alpha)
{
    WebPAnimEncoderOptions opt;
    if (!WebPAnimEncoderOptionsInit(&opt)) {
        fprintf(stderr, "anim options\n");
        exit(2);
    }
    opt.allow_mixed = mixed;
    opt.minimize_size = minimize;
    opt.kmin = kmin;
    opt.kmax = kmax;
    opt.anim_params.loop_count = 3;
    opt.anim_params.bgcolor = 0xff336699u;
    WebPAnimEncoder *enc = WebPAnimEncoderNew(w, h, &opt);
    if (!enc) {
        fprintf(stderr, "WebPAnimEncoderNew\n");
        exit(2);
    }
    uint8_t *bg = make_picture(PIC_PHOTO, alpha ? ALPHA_RAMP : ALPHA_NONE,
                               0, w, h, 99u + (uint32_t)fixture_count);
    int ts = 0;
    for (int f = 0; f < frames; f++) {
        uint8_t *img = malloc((size_t)w * h * 4);
        memcpy(img, bg, (size_t)w * h * 4);
        /* a moving square, and for odd frames a translucent band */
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                uint8_t *q = img + ((size_t)y * w + x) * 4;
                int sx = (f * 7) % (w > 8 ? w - 8 : 1);
                int sy = (f * 5) % (h > 8 ? h - 8 : 1);
                if (x >= sx && x < sx + w / 3 && y >= sy && y < sy + h / 3) {
                    q[0] = (uint8_t)(40 * f);
                    q[1] = 200;
                    q[2] = (uint8_t)(255 - 30 * f);
                    q[3] = 255;
                }
                if ((f & 1) && y > h / 2 && y < h / 2 + 6)
                    q[3] = (uint8_t)(alpha ? 90 : 255);
            }
        }
        WebPConfig cfg;
        enc_t e = enc_default();
        e.lossless = lossless;
        e.quality = 70.0f + (float)f * 5.0f;
        apply_config(&cfg, &e);
        WebPPicture pic;
        if (!WebPPictureInit(&pic)) exit(2);
        pic.use_argb = 1;
        pic.width = w;
        pic.height = h;
        if (!WebPPictureImportRGBA(&pic, img, w * 4)) exit(2);
        if (!WebPAnimEncoderAdd(enc, &pic, ts, &cfg)) {
            fprintf(stderr, "WebPAnimEncoderAdd: %s\n",
                    WebPAnimEncoderGetError(enc));
            exit(2);
        }
        WebPPictureFree(&pic);
        free(img);
        ts += 40 + 30 * (f % 3);
    }
    if (!WebPAnimEncoderAdd(enc, NULL, ts, NULL)) exit(2);
    WebPData data;
    WebPDataInit(&data);
    if (!WebPAnimEncoderAssemble(enc, &data)) {
        fprintf(stderr, "assemble\n");
        exit(2);
    }
    write_file(dir, name, data.bytes, data.size);
    WebPDataClear(&data);
    WebPAnimEncoderDelete(enc);
    free(bg);
    fixture_count++;
}

/* Explicit ANMF frames (webpmux -frame): rectangle, dispose and blend. */
typedef struct {
    int x, y, w, h, kind, alpha, lossless, quality, duration;
    int dispose_bg, blend;
} mux_frame_t;

static void anim_mux(const char *dir, const char *name, int cw, int ch,
                     const mux_frame_t *fr, int n)
{
    WebPMux *mux = WebPMuxNew();
    WebPMemoryWriter outs[16];
    for (int i = 0; i < n; i++) {
        enc_t e = enc_default();
        e.lossless = fr[i].lossless;
        e.quality = (float)fr[i].quality;
        uint8_t *rgba = make_picture(fr[i].kind, fr[i].alpha, 6, fr[i].w,
                                     fr[i].h, 1000u + (uint32_t)i * 31u);
        encode(rgba, fr[i].w, fr[i].h, &e, &outs[i]);
        free(rgba);
        WebPMuxFrameInfo info;
        memset(&info, 0, sizeof info);
        info.bitstream.bytes = outs[i].mem;
        info.bitstream.size = outs[i].size;
        info.x_offset = fr[i].x;
        info.y_offset = fr[i].y;
        info.duration = fr[i].duration;
        info.id = WEBP_CHUNK_ANMF;
        info.dispose_method = fr[i].dispose_bg ? WEBP_MUX_DISPOSE_BACKGROUND
                                               : WEBP_MUX_DISPOSE_NONE;
        info.blend_method = fr[i].blend ? WEBP_MUX_BLEND : WEBP_MUX_NO_BLEND;
        if (WebPMuxPushFrame(mux, &info, 1) != WEBP_MUX_OK) {
            fprintf(stderr, "WebPMuxPushFrame %s %d\n", name, i);
            exit(2);
        }
    }
    WebPMuxAnimParams params = { 0xff102030u, 0 };
    if (WebPMuxSetAnimationParams(mux, &params) != WEBP_MUX_OK ||
        WebPMuxSetCanvasSize(mux, cw, ch) != WEBP_MUX_OK) {
        fprintf(stderr, "mux params\n");
        exit(2);
    }
    WebPData data;
    if (WebPMuxAssemble(mux, &data) != WEBP_MUX_OK) {
        fprintf(stderr, "WebPMuxAssemble %s\n", name);
        exit(2);
    }
    write_file(dir, name, data.bytes, data.size);
    WebPDataClear(&data);
    WebPMuxDelete(mux);
    for (int i = 0; i < n; i++)
        WebPMemoryWriterClear(&outs[i]);
    fixture_count++;
}

/* Hand-built VP8L streams (RFC 9649 section 3) whose entropy image selects
 * one prefix-code group per 4x4 tile: every group is five single-symbol
 * ("simple") codes, so tiles are solid colours and pixel data costs no
 * bits, while the decoder needs one table set per used group - far beyond
 * the one-group budget webp_info reports.  `stride` spaces the group
 * indices so that unused indices (read and validated, never built) lie in
 * between. */
typedef struct {
    uint8_t *buf;
    size_t len, cap;
    uint64_t acc;
    int nbits;
} bitw_t;

static void bw_put(bitw_t *b, uint32_t v, int n)
{
    for (int i = 0; i < n; i++) {
        b->acc |= (uint64_t)((v >> i) & 1) << b->nbits;
        if (++b->nbits == 8) {
            if (b->len == b->cap) {
                b->cap = b->cap ? b->cap * 2 : 256;
                b->buf = realloc(b->buf, b->cap);
            }
            b->buf[b->len++] = (uint8_t)b->acc;
            b->acc = 0;
            b->nbits = 0;
        }
    }
}

static void bw_simple(bitw_t *b, int symbol)
{
    bw_put(b, 1, 1);                /* simple code */
    bw_put(b, 0, 1);                /* one symbol */
    if (symbol < 2) {
        bw_put(b, 0, 1);
        bw_put(b, (uint32_t)symbol, 1);
    } else {
        bw_put(b, 1, 1);
        bw_put(b, (uint32_t)symbol, 8);
    }
}

/* Normal code: symbols 0..255 have length 8, the rest of `alphabet` 0.
 * Code-length code: lengths 0 and 8 both 1 bit (codes 0 and 1). */
static void bw_uniform8(bitw_t *b, int alphabet)
{
    static const int order[19] = { 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8,
                                    9, 10, 11, 12, 13, 14, 15 };
    bw_put(b, 0, 1);                /* normal code */
    bw_put(b, 12 - 4, 4);           /* code-length codes up to symbol 8 */
    for (int i = 0; i < 12; i++)
        bw_put(b, (order[i] == 0 || order[i] == 8) ? 1 : 0, 3);
    bw_put(b, 0, 1);                /* lengths for the whole alphabet */
    for (int s = 0; s < alphabet; s++)
        bw_put(b, s < 256 ? 1 : 0, 1);
}

static void bw_sym8(bitw_t *b, int v)
{
    for (int i = 7; i >= 0; i--)
        bw_put(b, (uint32_t)(v >> i) & 1, 1);
}

static void many_groups(const char *dir, const char *name, int w, int h,
                        int stride)
{
    bitw_t b = { 0 };
    int hx = (w + 3) / 4, hy = (h + 3) / 4, tiles = hx * hy;
    bw_put(&b, 0x2f, 8);
    bw_put(&b, (uint32_t)(w - 1), 14);
    bw_put(&b, (uint32_t)(h - 1), 14);
    bw_put(&b, 1, 1);               /* alpha hint */
    bw_put(&b, 0, 3);               /* version */
    bw_put(&b, 0, 1);               /* no transform */
    bw_put(&b, 0, 1);               /* no colour cache */
    bw_put(&b, 1, 1);               /* entropy image */
    bw_put(&b, 0, 3);               /* 2^2 x 2^2 tiles */
    /* entropy image: no cache, green and red uniform 8-bit codes */
    bw_put(&b, 0, 1);
    bw_uniform8(&b, 280);
    bw_uniform8(&b, 256);
    bw_simple(&b, 0);               /* blue */
    bw_simple(&b, 0);               /* alpha */
    bw_simple(&b, 0);               /* distance */
    int nmax = 0;
    for (int t = 0; t < tiles; t++) {
        int g = t * stride + (t % 3);
        bw_sym8(&b, g & 255);       /* green: low byte */
        bw_sym8(&b, g >> 8);        /* red: high byte */
        if (g + 1 > nmax)
            nmax = g + 1;
    }
    /* groups 0..nmax-1: solid colour per group */
    for (int g = 0; g < nmax; g++) {
        bw_simple(&b, (g * 37) & 255);          /* green */
        bw_simple(&b, (g * 11 + 5) & 255);      /* red */
        bw_simple(&b, (g * 3) & 255);           /* blue */
        bw_simple(&b, 255 - (g & 63));          /* alpha */
        bw_simple(&b, 0);                       /* distance */
    }
    bw_put(&b, 0, 7);               /* flush */
    size_t n = b.len;
    uint8_t *file = malloc(20 + n + 1);
    memcpy(file, "RIFF", 4);
    uint32_t riff = (uint32_t)(12 + n + (n & 1));
    memcpy(file + 4, &riff, 4);
    memcpy(file + 8, "WEBPVP8L", 8);
    uint32_t sz = (uint32_t)n;
    memcpy(file + 16, &sz, 4);
    memcpy(file + 20, b.buf, n);
    file[20 + n] = 0;
    write_file(dir, name, file, 20 + n + (n & 1));
    free(file);
    free(b.buf);
    fixture_count++;
}

static void generate(const char *dir)
{
    char name[128];
    enc_t e;
    static const int sizes[][2] = { {1, 1}, {2, 3}, {17, 33}, {64, 48},
                                    {127, 65}, {200, 150} };

    /* lossy quality ladder over picture kinds and sizes */
    static const float q[] = { 10, 75, 100 };
    for (int k = 0; k < 4; k++) {
        for (int i = 0; i < 3; i++) {
            e = enc_default();
            e.quality = q[i];
            int s = (k + i) % 6;
            snprintf(name, sizeof name, "lossy_k%d_q%d_%dx%d", k, (int)q[i],
                     sizes[s][0], sizes[s][1]);
            still(dir, name, k, ALPHA_NONE, 0, sizes[s][0], sizes[s][1], &e);
        }
    }
    /* sharp YUV, methods, segments / SNS */
    for (int m = 0; m <= 6; m += 2) {
        e = enc_default();
        e.method = m;
        e.sharp_yuv = (m == 2 || m == 6);
        snprintf(name, sizeof name, "lossy_m%d_sharp%d", m, e.sharp_yuv);
        still(dir, name, PIC_SHAPES, ALPHA_NONE, 0, 96, 80, &e);
    }
    for (int sg = 1; sg <= 4; sg++) {
        e = enc_default();
        e.segments = sg;
        e.sns = sg == 4 ? 100 : 25 * sg;
        e.quality = 40;
        snprintf(name, sizeof name, "lossy_seg%d_sns%d", sg, e.sns);
        still(dir, name, PIC_PHOTO, ALPHA_NONE, 0, 160, 120, &e);
    }
    /* loop filter: strength, sharpness, simple vs normal, autofilter */
    static const int fs[] = { 0, 20, 60, 100 };
    for (int i = 0; i < 4; i++) {
        for (int t = 0; t < 2; t++) {
            e = enc_default();
            e.filter = fs[i];
            e.filter_type = t;
            e.sharpness = (i * 3 + t) % 8;
            e.quality = 30;
            snprintf(name, sizeof name, "lossy_f%d_%s_sh%d", fs[i],
                     t ? "strong" : "simple", e.sharpness);
            still(dir, name, i & 1 ? PIC_SHAPES : PIC_PHOTO, ALPHA_NONE, 0,
                  77, 61, &e);
        }
    }
    e = enc_default();
    e.autofilter = 1;
    still(dir, "lossy_autofilter", PIC_PHOTO, ALPHA_NONE, 0, 130, 70, &e);
    /* token partitions */
    for (int p = 0; p < 4; p++) {
        e = enc_default();
        e.partitions = p;
        e.quality = 90;
        snprintf(name, sizeof name, "lossy_partitions%d", 1 << p);
        still(dir, name, PIC_NOISE, ALPHA_NONE, 0, 64, 160, &e);
    }
    /* macroblock-row wavefront: 5 chunks a row (wider than 4 chunks of
     * WEBP_MB_CHUNK macroblocks), partial last chunk, odd heights, alpha */
    for (int p = 1; p < 4; p++) {
        e = enc_default();
        e.partitions = p;
        snprintf(name, sizeof name, "lossy_wavefront%d", 1 << p);
        still(dir, name, p == 2 ? PIC_NOISE : PIC_PHOTO,
              p == 3 ? ALPHA_RAMP : ALPHA_NONE, 0, 600 + 17 * p, 97 + 2 * p, &e);
    }
    /* lossy + alpha: raw / lossless alpha, filters, level reduction */
    for (int c = 0; c < 2; c++) {
        for (int f = 0; f < 3; f++) {
            e = enc_default();
            e.alpha_comp = c;
            e.alpha_filter = f;
            e.alpha_q = (f == 2) ? 30 : 100;
            snprintf(name, sizeof name, "lossy_alpha_c%d_f%d_q%d", c, f,
                     e.alpha_q);
            still(dir, name, f == 1 ? PIC_GRADIENT : PIC_SHAPES,
                  f == 0 ? ALPHA_RAMP : f == 1 ? ALPHA_MASK : ALPHA_HOLES,
                  0, 90 + 3 * f, 70 - c, &e);
        }
    }
    e = enc_default();
    e.exact = 1;
    still(dir, "lossy_alpha_exact", PIC_NOISE, ALPHA_HOLES, 0, 33, 17, &e);
    e = enc_default();
    still(dir, "lossy_alpha_1x1", PIC_NOISE, ALPHA_RAMP, 0, 1, 1, &e);
    /* lossless: every -z level over different pictures */
    static const int lk[] = { PIC_PHOTO, PIC_NOISE, PIC_PALETTE, PIC_SHAPES,
                              PIC_GRADIENT, PIC_STRIPES };
    for (int z = 0; z <= 9; z++) {
        e = enc_default();
        e.lossless = 1;
        e.level = z;
        int k = lk[z % 6];
        snprintf(name, sizeof name, "lossless_z%d_k%d", z, k);
        still(dir, name, k, z & 1 ? ALPHA_RAMP : ALPHA_NONE, 40, 100 + z,
              60 + 2 * z, &e);
    }
    /* palettes with 1, 2, 4 and 8 bits per index, and > 16 colours */
    static const int colors[] = { 2, 3, 5, 16, 17, 200 };
    for (int i = 0; i < 6; i++) {
        e = enc_default();
        e.lossless = 1;
        e.level = 6;
        snprintf(name, sizeof name, "lossless_palette%d", colors[i]);
        still(dir, name, PIC_PALETTE, i == 4 ? ALPHA_MASK : ALPHA_NONE,
              colors[i], 61 + i, 45, &e);
    }
    e = enc_default();
    e.lossless = 1;
    e.level = 9;
    e.exact = 1;
    still(dir, "lossless_exact_alpha", PIC_NOISE, ALPHA_HOLES, 0, 50, 50, &e);
    e = enc_default();
    e.lossless = 1;
    e.quality = 80;
    e.near_lossless = 40;
    still(dir, "lossless_near40", PIC_PHOTO, ALPHA_NONE, 0, 120, 90, &e);
    e = enc_default();
    e.lossless = 1;
    e.level = 5;
    still(dir, "lossless_1x1", PIC_NOISE, ALPHA_RAMP, 0, 1, 1, &e);
    still(dir, "lossless_large", PIC_PHOTO, ALPHA_NONE, 0, 300, 220, &e);
    e = enc_default();
    e.quality = 85;
    still(dir, "lossy_large", PIC_PHOTO, ALPHA_NONE, 0, 333, 251, &e);

    /* many prefix-code groups: the work-memory measure/retry path */
    many_groups(dir, "lossless_groups256", 64, 64, 1);
    many_groups(dir, "lossless_groups_sparse", 40, 24, 47);

    /* animations: img2webp-style */
    anim_encoder(dir, "anim_lossy", 64, 48, 5, 0, 0, 2, 3, 0, 0);
    anim_encoder(dir, "anim_lossless_alpha", 50, 40, 4, 0, 1, 0, 0, 1, 1);
    anim_encoder(dir, "anim_mixed", 72, 56, 6, 1, 0, 3, 5, 0, 1);
    anim_encoder(dir, "anim_mixed_minimize", 40, 40, 5, 1, 1, 0, 0, 0, 0);
    anim_encoder(dir, "anim_keyframes", 48, 36, 6, 0, 0, 1, 2, 1, 1);
    /* explicit rectangles, dispose and blend combinations */
    {
        mux_frame_t f[] = {
            { 0, 0, 64, 48, PIC_PHOTO, ALPHA_NONE, 0, 80, 100, 0, 1 },
            { 8, 6, 30, 20, PIC_SHAPES, ALPHA_RAMP, 1, 0, 50, 0, 1 },
            { 20, 10, 32, 30, PIC_NOISE, ALPHA_MASK, 0, 70, 0, 1, 1 },
            { 10, 4, 40, 30, PIC_GRADIENT, ALPHA_HOLES, 1, 0, 70, 0, 1 },
            { 2, 2, 20, 20, PIC_PALETTE, ALPHA_RAMP, 0, 60, 30, 1, 0 },
            { 0, 0, 30, 46, PIC_STRIPES, ALPHA_HOLES, 1, 0, 20, 0, 1 },
        };
        anim_mux(dir, "mux_blend_dispose", 64, 48, f, 6);
    }
    {
        mux_frame_t f[] = {
            { 4, 4, 20, 20, PIC_SHAPES, ALPHA_RAMP, 1, 0, 10, 1, 1 },
            { 0, 0, 40, 30, PIC_PHOTO, ALPHA_RAMP, 0, 50, 20, 1, 1 },
            { 6, 8, 26, 16, PIC_NOISE, ALPHA_HOLES, 1, 0, 30, 0, 1 },
            { 0, 0, 40, 30, PIC_GRADIENT, ALPHA_NONE, 0, 90, 40, 0, 0 },
            { 12, 2, 18, 18, PIC_PALETTE, ALPHA_MASK, 1, 0, 50, 1, 1 },
        };
        anim_mux(dir, "mux_partial_first", 40, 30, f, 5);
    }
    {
        mux_frame_t f[] = {
            { 0, 0, 36, 36, PIC_PHOTO, ALPHA_RAMP, 1, 0, 25, 1, 1 },
            { 10, 10, 20, 20, PIC_SHAPES, ALPHA_HOLES, 0, 40, 25, 1, 1 },
            { 14, 0, 22, 30, PIC_NOISE, ALPHA_RAMP, 1, 0, 25, 1, 1 },
            { 0, 14, 30, 22, PIC_GRADIENT, ALPHA_MASK, 0, 75, 25, 0, 1 },
        };
        anim_mux(dir, "mux_dispose_chain", 36, 36, f, 4);
    }
    {
        mux_frame_t f[] = {
            { 0, 0, 30, 20, PIC_SHAPES, ALPHA_NONE, 0, 60, 0, 0, 0 },
            { 30, 20, 30, 20, PIC_PHOTO, ALPHA_HOLES, 0, 60, 0, 0, 1 },
            { 0, 20, 30, 20, PIC_PALETTE, ALPHA_RAMP, 1, 0, 1000, 1, 0 },
            { 30, 0, 30, 20, PIC_NOISE, ALPHA_MASK, 1, 0, 16777215, 0, 1 },
        };
        anim_mux(dir, "mux_quadrants", 60, 40, f, 4);
    }
}

/* -------------------------------------------------------- checking */
static int failures;
static int budget_retries;

static uint8_t *read_file(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        exit(2);
    }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = malloc((size_t)n);
    if (fread(d, 1, (size_t)n, f) != (size_t)n) {
        perror(path);
        exit(2);
    }
    fclose(f);
    *len = (size_t)n;
    return d;
}

/* Compares canvas (BGRA, stride) with ref (RGBA, packed); checks padding. */
static int compare(const char *name, int frame, const uint8_t *canvas,
                   size_t stride, const uint8_t *ref, int w, int h)
{
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            const uint8_t *a = canvas + (size_t)y * stride + (size_t)x * 4;
            const uint8_t *b = ref + ((size_t)y * w + x) * 4;
            if (a[0] != b[2] || a[1] != b[1] || a[2] != b[0] ||
                a[3] != b[3]) {
                fprintf(stderr,
                        "%s frame %d: pixel (%d,%d) BGRA %u,%u,%u,%u "
                        "want %u,%u,%u,%u\n", name, frame, x, y, a[0], a[1],
                        a[2], a[3], b[2], b[1], b[0], b[3]);
                return 1;
            }
        }
        for (size_t p = (size_t)w * 4; p < stride; p++) {
            if (canvas[(size_t)y * stride + p] != 0xa5) {
                fprintf(stderr, "%s: row %d padding written\n", name, y);
                return 1;
            }
        }
    }
    return 0;
}

typedef struct {
    guarded_t mem;
    size_t bytes;
} work_t;

static void work_size(work_t *wk, size_t bytes)
{
    if (wk->bytes)
        guarded_free(&wk->mem);
    guarded_alloc(&wk->mem, bytes);
    wk->bytes = bytes;
}

/* Decodes the next frame, growing the work memory on WEBP_E_BUDGET. */
static int next_frame(webp_dec_t *dec, webp_frame_t *fr, work_t *wk,
                      int *retries)
{
    size_t canvas_bytes = (size_t)dec->stride * dec->height;
    uint8_t *before = malloc(canvas_bytes);
    uint32_t index = dec->index;
    memcpy(before, dec->canvas, canvas_bytes);
    int st = webp_frame_next(dec, fr, wk->mem.ptr, wk->bytes);
    if (st == WEBP_E_BUDGET) {
        if (dec->need <= wk->bytes || dec->index != index ||
            memcmp(before, dec->canvas, canvas_bytes)) {
            fprintf(stderr, "budget error changed state or need\n");
            free(before);
            return -1;
        }
        work_size(wk, dec->need);
        ++*retries;
        st = webp_frame_next(dec, fr, wk->mem.ptr, wk->bytes);
    }
    free(before);
    return st;
}

/* One frame through its task graph under `sched`, growing the work memory
 * on WEBP_E_BUDGET as next_frame does (start or a node may report it). */
static int graph_frame(enum gd_sched sched, webp_dec_t *dec, webp_frame_t *fr,
                       work_t *wk)
{
    for (int attempt = 0;; attempt++) {
        int st = webp_frame_start(dec, fr, wk->mem.ptr, wk->bytes);
        if (st == WEBP_OK) {
            uint8_t *ctx = (uint8_t *)(((uintptr_t)wk->mem.ptr + 63) & ~(uintptr_t)63);
            wg_t *g = (wg_t *)ctx;
            uint64_t pb = (g->part + 63) & ~(uint64_t)63;
            uint8_t *parts = aligned_alloc(64, pb * (uint64_t)workers + 64);
            st = gd_run(sched, (gd_node_fn)webp_frame_node, ctx, g->nodes,
                        g->succ, g->remain, g->nnodes, parts, pb);
            free(parts);
        }
        if (st != WEBP_E_BUDGET || attempt || dec->need <= wk->bytes)
            return st;
        work_size(wk, dec->need);
    }
}

/* Decodes every frame of a file under `sched` (sched < 0: webp_frame_next)
 * -> number of frames composed; the canvas after each is appended to
 * *shots, the final status to *last. */
static int decode_all(int sched, const uint8_t *data, size_t len,
                      const webp_info_t *info, uint8_t **shots, int *last)
{
    size_t stride = (size_t)info->width * 4;
    size_t bytes = stride * info->height;
    guarded_t canvas;
    guarded_alloc(&canvas, bytes);
    memset(canvas.ptr, 0, bytes);
    webp_dec_t dec;
    int frames = 0;
    *shots = NULL;
    *last = webp_begin(&dec, data, len, canvas.ptr, stride);
    if (*last == WEBP_OK) {
        work_t wk = { { 0 }, 0 };
        work_size(&wk, info->work);
        for (unsigned f = 0; f <= info->frames; f++) {
            webp_frame_t fr;
            int retries = 0;
            *last = dec.need > (64u << 20) ? WEBP_E_BUDGET
                    : sched < 0 ? next_frame(&dec, &fr, &wk, &retries)
                    : graph_frame((enum gd_sched)sched, &dec, &fr, &wk);
            if (*last != WEBP_OK)
                break;
            *shots = realloc(*shots, bytes * (size_t)(frames + 1));
            memcpy(*shots + bytes * (size_t)frames, canvas.ptr, bytes);
            frames++;
        }
        guarded_free(&wk.mem);
    }
    guarded_free(&canvas);
    return frames;
}

/* The graph schedules agree with webp_frame_next on `data`. */
static void schedules_agree(const char *name, const uint8_t *data, size_t len)
{
    webp_info_t info;
    if (webp_info(data, len, &info) != WEBP_OK ||
        (uint64_t)info.width * info.height > (1u << 22))
        return;
    uint8_t *ref;
    int ref_last;
    int nref = decode_all(-1, data, len, &info, &ref, &ref_last);
    size_t bytes = (size_t)info.width * 4 * info.height;
    for (int k = GD_PERMUTED; k <= GD_THREADS; k++) {
        uint8_t *got;
        int last;
        int n = decode_all(k, data, len, &info, &got, &last);
        if (n != nref || (last == WEBP_OK) != (ref_last == WEBP_OK) ||
            (n && memcmp(got, ref, bytes * (size_t)n))) {
            fprintf(stderr, "%s: schedule %d: %d frames (status %d), serial "
                    "%d (status %d)%s\n", name, k, n, last, nref, ref_last,
                    n == nref ? ", canvases differ" : "");
            failures++;
        }
        free(got);
    }
    free(ref);
}

static void check_file(const char *path, const char *name)
{
    size_t len;
    uint8_t *data = read_file(path, &len);
    webp_info_t info;
    int st = webp_info(data, len, &info);
    if (st != WEBP_OK) {
        fprintf(stderr, "%s: webp_info %d\n", name, st);
        failures++;
        free(data);
        return;
    }
    WebPData wd = { data, len };
    WebPAnimDecoderOptions opt;
    if (!WebPAnimDecoderOptionsInit(&opt)) exit(2);
    opt.color_mode = MODE_RGBA;
    opt.use_threads = 0;
    WebPAnimDecoder *ad = WebPAnimDecoderNew(&wd, &opt);
    WebPAnimInfo ai;
    if (!ad || !WebPAnimDecoderGetInfo(ad, &ai)) {
        fprintf(stderr, "%s: libwebp cannot decode\n", name);
        exit(2);
    }
    int animated = (info.flags & 2) != 0;
    if (ai.canvas_width != info.width || ai.canvas_height != info.height ||
        ai.frame_count != info.frames ||
        (animated && ai.loop_count != info.loop)) {
        fprintf(stderr, "%s: info %ux%u %u frames loop %u, libwebp %ux%u %u "
                "loop %u\n", name, info.width, info.height, info.frames,
                info.loop, ai.canvas_width, ai.canvas_height, ai.frame_count,
                ai.loop_count);
        failures++;
    }
    int w = (int)info.width, h = (int)info.height;
    size_t stride = (size_t)w * 4 + (size_t)(w % 3) * 4;
    guarded_t canvas;
    guarded_alloc(&canvas, stride * h);
    memset(canvas.ptr, 0xa5, stride * h);
    webp_dec_t dec;
    st = webp_begin(&dec, data, len, canvas.ptr, stride);
    if (st != WEBP_OK || dec.need != info.work) {
        fprintf(stderr, "%s: webp_begin %d\n", name, st);
        failures++;
        goto out;
    }
    work_t wk = { { 0 }, 0 };
    work_size(&wk, info.work);
    {
        /* contract: short work and short stride are rejected cleanly */
        webp_frame_t fr;
        webp_dec_t probe;
        if (webp_frame_next(&dec, &fr, wk.mem.ptr + 1, info.work - 1)
                != WEBP_E_BUDGET || dec.need != info.work || dec.index ||
            dec.state) {
            fprintf(stderr, "%s: short work not reported as budget\n", name);
            failures++;
        }
        if (webp_begin(&probe, data, len, canvas.ptr, (size_t)w * 4 - 1)
                != WEBP_E_ARG) {
            fprintf(stderr, "%s: short stride accepted\n", name);
            failures++;
        }
    }
    int retries = 0, frames = 0, prev_ts = 0;
    uint8_t *still_ref = NULL;
    if (!animated) {
        int rw, rh;
        still_ref = WebPDecodeRGBA(data, len, &rw, &rh);
        if (!still_ref || rw != w || rh != h) {
            fprintf(stderr, "%s: WebPDecodeRGBA\n", name);
            exit(2);
        }
    }
    for (;;) {
        webp_frame_t fr;
        st = next_frame(&dec, &fr, &wk, &retries);
        if (st == WEBP_END)
            break;
        if (st != WEBP_OK) {
            fprintf(stderr, "%s: frame %d status %d\n", name, frames, st);
            failures++;
            break;
        }
        uint8_t *ref;
        int ts;
        if (!WebPAnimDecoderGetNext(ad, &ref, &ts)) {
            fprintf(stderr, "%s: libwebp has no frame %d\n", name, frames);
            failures++;
            break;
        }
        if (animated && (int)fr.duration != ts - prev_ts) {
            fprintf(stderr, "%s: frame %d duration %u want %d\n", name,
                    frames, fr.duration, ts - prev_ts);
            failures++;
        }
        prev_ts = ts;
        if (compare(name, frames, canvas.ptr, stride,
                    animated ? ref : still_ref, w, h)) {
            failures++;
            break;
        }
        frames++;
    }
    if (st == WEBP_END && frames != (int)info.frames) {
        fprintf(stderr, "%s: %d frames, info says %u\n", name, frames,
                info.frames);
        failures++;
    }
    if (st == WEBP_END && webp_frame_next(&dec, NULL, wk.mem.ptr, wk.bytes)
                              != WEBP_END) {
        fprintf(stderr, "%s: WEBP_END is not sticky\n", name);
        failures++;
    }
    budget_retries += retries;
    schedules_agree(name, data, len);
    printf("%-28s %4ux%-4u %2d frame(s) work %8llu%s ok\n", name, info.width,
           info.height, frames, (unsigned long long)wk.bytes,
           retries ? " (grown)" : "");
    free(still_ref);
    guarded_free(&wk.mem);
out:
    guarded_free(&canvas);
    WebPAnimDecoderDelete(ad);
    free(data);
}

/* Truncated and corrupted inputs: any status, no access outside buffers. */
static void robustness(const char *path, uint32_t seed)
{
    size_t len;
    uint8_t *data = read_file(path, &len);
    rng_state = 0x1234567ull + seed;
    for (int trial = 0; trial < 12; trial++) {
        size_t n = len;
        uint8_t *copy;
        guarded_t in;
        if (trial < 6) {
            n = trial == 0 ? len / 2 : (size_t)(rnd() % (uint32_t)len);
        }
        guarded_alloc(&in, n ? n : 1);
        copy = in.ptr + (n ? 0 : 1);
        memcpy(copy, data, n);
        if (trial >= 6) {
            int flips = 1 + (int)(rnd() % 8);
            for (int i = 0; i < flips; i++) {
                size_t at = 20 + rnd() % (uint32_t)(len > 21 ? len - 20 : 1);
                if (at < n)
                    copy[at] ^= (uint8_t)(1u << (rnd() & 7));
            }
        }
        schedules_agree("corrupt copy", copy, n);
        webp_info_t info;
        if (webp_info(copy, n, &info) == WEBP_OK &&
            (uint64_t)info.width * info.height <= (1u << 22)) {
            size_t stride = (size_t)info.width * 4;
            guarded_t canvas;
            guarded_alloc(&canvas, stride * info.height);
            webp_dec_t dec;
            if (webp_begin(&dec, copy, n, canvas.ptr, stride) == WEBP_OK) {
                work_t wk = { { 0 }, 0 };
                work_size(&wk, info.work);
                for (unsigned f = 0; f <= info.frames; f++) {
                    webp_frame_t fr;
                    int retries = 0;
                    int st = (dec.need > (64u << 20)) ? WEBP_E_BUDGET
                             : next_frame(&dec, &fr, &wk, &retries);
                    if (st != WEBP_OK)
                        break;
                }
                guarded_free(&wk.mem);
            }
            guarded_free(&canvas);
        }
        guarded_free(&in);
    }
    free(data);
}

static int by_name(const struct dirent **a, const struct dirent **b)
{
    return strcmp((*a)->d_name, (*b)->d_name);
}

static int check(const char *dir)
{
    struct dirent **list;
    int n = scandir(dir, &list, NULL, by_name);
    int count = 0;
    if (n < 0) {
        perror(dir);
        return 2;
    }
    for (int i = 0; i < n; i++) {
        const char *nm = list[i]->d_name;
        size_t l = strlen(nm);
        if (l > 5 && !strcmp(nm + l - 5, ".webp")) {
            char path[512], name[128];
            snprintf(path, sizeof path, "%s/%s", dir, nm);
            snprintf(name, sizeof name, "%.*s", (int)(l - 5), nm);
            check_file(path, name);
            robustness(path, (uint32_t)i);
            count++;
        }
        free(list[i]);
    }
    free(list);
    if (count < 60) {
        fprintf(stderr, "only %d fixtures\n", count);
        failures++;
    }
    if (!budget_retries) {
        fprintf(stderr, "no fixture exercised WEBP_E_BUDGET\n");
        failures++;
    }
    /* contract checks */
    {
        static const uint8_t junk[] = "RIFF\x04\0\0\0WEBPVP8 ";
        webp_info_t info;
        if (webp_info(junk, sizeof junk - 1, &info) == WEBP_OK) {
            fprintf(stderr, "junk accepted\n");
            failures++;
        }
    }
    printf("webp-test: %d fixtures, %d failure(s)\n", count, failures);
    return failures ? 1 : 0;
}

static double now_s(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

/* Decode time of the first frame, serial (index order) vs on the executor
 * threads, best of 9. */
static int bench(const char *path)
{
    size_t len;
    uint8_t *data = read_file(path, &len);
    webp_info_t info;
    if (webp_info(data, len, &info) != WEBP_OK) {
        fprintf(stderr, "%s: not WebP\n", path);
        return 1;
    }
    size_t stride = (size_t)info.width * 4;
    uint8_t *canvas = malloc(stride * info.height);
    work_t wk = { { 0 }, 0 };
    work_size(&wk, info.work);
    double best[2] = { 1e9, 1e9 };
    for (int rep = 0; rep < 9; rep++)
        for (int k = 0; k < 2; k++) {
            webp_dec_t dec;
            webp_frame_t fr;
            webp_begin(&dec, data, len, canvas, stride);
            double t = now_s();
            int st = graph_frame(k ? GD_THREADS : GD_SERIAL, &dec, &fr, &wk);
            t = now_s() - t;
            if (st != WEBP_OK) {
                fprintf(stderr, "%s: status %d\n", path, st);
                return 1;
            }
            if (t < best[k])
                best[k] = t;
        }
    printf("%s %ux%u: serial %.2f ms, %d workers %.2f ms (x%.2f)\n", path,
           info.width, info.height, best[0] * 1e3, workers, best[1] * 1e3,
           best[0] / best[1]);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "gen")) {
        generate(argv[2]);
        printf("webp-test: wrote %d fixtures to %s\n", fixture_count,
               argv[2]);
        return 0;
    }
    if (argc == 4 && (!strcmp(argv[1], "check") || !strcmp(argv[1], "bench"))) {
        workers = atoi(argv[3]);
        if (workers < 1 || workers > HX_CPU_MAX) {
            fprintf(stderr, "workers 1..%d\n", HX_CPU_MAX);
            return 2;
        }
        host_exec_start(workers);
        return argv[1][0] == 'c' ? check(argv[2]) : bench(argv[2]);
    }
    fprintf(stderr, "usage: %s gen <dir> | check <dir> <workers> | "
            "bench <file> <workers>\n", argv[0]);
    return 2;
}

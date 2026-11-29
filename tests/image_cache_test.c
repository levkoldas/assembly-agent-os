/* image_cache_test.c - runtime/image_cache.asm and runtime/media_task.asm on
 * the host, with a fake task layer.
 *
 * The cache runs unmodified (the BOOT_DIAGNOSTICS object, which adds its
 * boot self-test) against C stand-ins for the services it imports: an
 * in-memory object store for fs_*, page allocations for vmap_*, a recording
 * wait_complete, and time_sleep_ns, which plays media_task: it drains the
 * media queue (media_take -> imgc_media_step -> media_finish) exactly as
 * system/work_dispatch.asm does.  Everything else is the production code:
 * S3-FIFO, sniffing and the PNG/JPEG/GIF/WebP decoders.
 *
 * References (host equipment): libpng's simplified reader, libjpeg-turbo
 * (JDCT_ISLOW, fancy upsampling, scale 1/2^k, JCS_EXT_BGRA - byte-exact with
 * codec_jpeg by its contract), giflib with the GIF89a composition stated in
 * lib/media/codec_gif.inc, libwebp WebPDecodeBGRA and WebPAnimDecoder.  The
 * EXIF orientation reference is derived independently from the TIFF 6.0
 * definition (where stored row 0 / column 0 lie), the box reduction from
 * its specification in image_cache.asm with the color_srgb tables, and
 * separately against a double-precision IEC 61966-2-1 reduction (<= 1 LSB).
 *
 * Checks: orientation 1..8 at scales 1 and 1/2; reduction at 1/2, 1/4, 1/8
 * with partial edge blocks; BGRX/BGRA choice; imgc_select_scale against a
 * reference over a grid; the byte budget, S3-FIFO eviction order, hold
 * pins, frame pins and the transient IMGC_E_BUSY; IMGC_E_SIZE / IO / STALE /
 * FORMAT / DECODE / ARG; reuse of a finer resident scale; the intrinsic size
 * of a PENDING request; waiter completion; the animation iterator against
 * the references; no page leak; the boot self-test fixtures' expected
 * values (assets/spec/image) and the self-test itself.
 *
 * Modes: `image_cache_test emit DIR` writes the boot fixtures;
 * `image_cache_test FIXDIR` checks.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <gif_lib.h>
#include <jpeglib.h>
#include <math.h>
#include <png.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <webp/decode.h>
#include <webp/demux.h>
#include <webp/encode.h>
#include <webp/mux.h>

#include "host_cpu.h"

/* ---- records (runtime/image_cache.inc, runtime/media_task.inc, graphics.inc) */
enum { IMGC_READY, IMGC_PENDING, IMGC_END, IMGC_E_ARG, IMGC_E_IO, IMGC_E_STALE,
       IMGC_E_FORMAT, IMGC_E_DECODE, IMGC_E_SIZE, IMGC_E_NOMEM, IMGC_E_BUSY };
#define IMGC_HOLD 1
#define IMG_FMT_BGRA 1
#define IMG_FMT_BGRX 2
#define MEDIA_JOB_IMAGE 1
#define MJ_KIND 8
#define MJ_STATE 12

typedef struct {
    uint64_t object, rev;
    uint32_t disp_w, disp_h;
    uint64_t wait;
    uint32_t flags, kind;
    uint64_t image;
    uint32_t width, height, frames, scale, hold, pad;
} Req;
_Static_assert(sizeof(Req) == 72, "IR_SIZE");

typedef struct {
    uint32_t flags, w, h, format, pitch, plane_count;
    uint64_t planes, alloc_base, alloc_bytes;
    uint32_t revision;
} Img;
static const uint8_t *img_base(const Img *im) { return *(const uint8_t *const *)(uintptr_t)im->planes; }

typedef struct {
    uint8_t image[96];
    uint64_t src, src_pages, len, canvas, canvas_pages, aux, aux_pages;
    uint32_t kind, width, height, frames, loop, index, delay_ms, pad;
    uint8_t wdec[96], frame[40];
    uint64_t canvas2, canvas2_pages;
    uint32_t pf, pf_status;
    uint8_t pad2[40], wait[64], graph[128], dag[32];
    uint32_t rem;
    uint8_t pad3[28];
} Imga;
_Static_assert(sizeof(Imga) == 640, "IA_SIZE");

typedef struct {
    uint64_t data, len;
    uint32_t dw, dh, iw, ih, scale, fmt;
    uint64_t hash;
} SelfCase;

extern int imgc_init(uint64_t budget);
extern int imgc_request(Req *r);
extern int imgc_release(uint32_t token);
extern void imgc_frame_end(void);
extern uint64_t imgc_used(void);
extern int imgc_select_scale(uint32_t w, uint32_t h, uint32_t dw, uint32_t dh);
extern int imgc_media_step(void *job);
extern int imga_open(Imga *a, uint64_t obj, uint64_t rev);
extern int imga_next(Imga *a);
extern int imga_rewind(Imga *a);
extern void imga_close(Imga *a);
extern int image_cache_self_test(void);
extern const SelfCase imgc_selftest_cases[];
extern const uint32_t imgc_selftest_count;
extern const uint64_t imgc_selftest_anim_hash;
extern void media_init(void *wait);
extern void *media_take(void);
extern void media_finish(void *job, int result);
extern const uint16_t color_srgb_decode_u16[256];
extern const uint8_t color_srgb_encode_u8[65536];

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)
#define DIE(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); exit(2); } while (0)

/* ---- fake services ------------------------------------------------------ */
uint32_t cpu_caps; /* defs.inc CAP_*: CAP_AVX2 = 1 */
uint32_t cpu_count = 3; /* exec workers: JPEG decodes allocate a participant block each */
static uint8_t media_wait[64];
static long live_pages;

void *vmap_alloc(uint64_t pages)
{
    void *p = aligned_alloc(4096, pages * 4096);
    if (!p) return NULL;
    memset(p, 0, pages * 4096);
    live_pages += (long)pages;
    return p;
}
void vmap_free(void *p, uint64_t pages)
{
    live_pages -= (long)pages;
    free(p);
}

typedef struct { uint64_t id, rev; char name[32]; uint8_t *data; uint64_t len; int live; } Obj;
static Obj objs[256];
static uint64_t next_id = 100;

static Obj *obj_get(uint64_t id)
{
    for (int i = 0; i < 256; i++) if (objs[i].live && objs[i].id == id) return &objs[i];
    return NULL;
}
static uint64_t obj_put(const char *name, const void *data, size_t len)
{
    for (int i = 0; i < 256; i++) if (!objs[i].live) {
        Obj *o = &objs[i];
        memset(o, 0, sizeof *o);
        o->live = 1;
        o->id = next_id++;
        o->rev = 1;
        snprintf(o->name, sizeof o->name, "%s", name);
        o->data = malloc(len ? len : 1);
        memcpy(o->data, data, len);
        o->len = len;
        return o->id;
    }
    DIE("object table full");
}
uint64_t fs_find(uint64_t coll, const char *name, uint32_t len)
{
    (void)coll;
    for (int i = 0; i < 256; i++)
        if (objs[i].live && strlen(objs[i].name) == len && !memcmp(objs[i].name, name, len)) return objs[i].id;
    return 0;
}
int fs_create(uint64_t coll, const char *name, uint32_t len, uint32_t type, uint64_t *out)
{
    (void)coll; (void)type;
    char n[32];
    snprintf(n, sizeof n, "%.*s", (int)len, name);
    if (fs_find(1, name, len)) return -1;
    *out = obj_put(n, "", 0);
    return 0;
}
int fs_write(uint64_t id, uint64_t off, const void *buf, uint32_t len)
{
    Obj *o = obj_get(id);
    if (!o) return -1;
    if (off + len > o->len) { o->data = realloc(o->data, off + len); o->len = off + len; }
    memcpy(o->data + off, buf, len);
    o->rev++;
    return (int)len;
}
int fs_delete_name(uint64_t coll, const char *name, uint32_t len)
{
    uint64_t id = fs_find(coll, name, len);
    Obj *o = obj_get(id);
    if (!o) return -1;
    free(o->data);
    o->live = 0;
    return 0;
}
int fs_stat(uint64_t id, uint64_t *len, uint32_t *type, uint64_t *rev)
{
    Obj *o = obj_get(id);
    if (!o) return -1;
    if (len) *len = o->len;
    if (type) *type = 1;
    if (rev) *rev = o->rev;
    return 0;
}
int fs_read(uint64_t id, uint64_t off, void *buf, uint32_t len)
{
    Obj *o = obj_get(id);
    if (!o) return -1;
    if (off >= o->len) return 0;
    uint64_t n = o->len - off < len ? o->len - off : len;
    memcpy(buf, o->data + off, n);
    return (int)n;
}

static void *woken[64];
static int nwoken;
void wait_complete(void *w, uint64_t result)
{
    (void)result;
    if (w == media_wait) return;
    if (nwoken < 64) woken[nwoken++] = w;
}
/* The executor model (tests/host_exec_model.c) finishes every graph inside
 * exec_submit, so imga_settle never finds a graph out: it prepares, sees
 * EXG_DONE and never parks. */
void wait_prepare(void *w) { (void)w; }
int sched_started(void) { return 1; }
int wait_park(void *w, uint64_t deadline)
{
    (void)w, (void)deadline;
    fprintf(stderr, "image_cache_test: wait_park on a finished prefetch\n");
    abort();
}
static int was_woken(void *w)
{
    for (int i = 0; i < nwoken; i++) if (woken[i] == w) return 1;
    return 0;
}

uint64_t time_now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

/* media_task, as in system/work_dispatch.asm. */
static int run_media(void)
{
    int steps = 0;
    for (;;) {
        void *job = media_take();
        if (!job) return steps;
        if (*(uint32_t *)((uint8_t *)job + MJ_KIND) != MEDIA_JOB_IMAGE) DIE("unknown job kind");
        media_finish(job, imgc_media_step(job));
        steps++;
    }
}
void time_sleep_ns(uint64_t ns) { (void)ns; run_media(); }

/* ---- encoders ----------------------------------------------------------- */
typedef struct { uint8_t *p; size_t n, cap; } Buf;
static void buf_put(Buf *b, const void *d, size_t n)
{
    if (b->n + n > b->cap) { b->cap = (b->n + n) * 2 + 64; b->p = realloc(b->p, b->cap); }
    memcpy(b->p + b->n, d, n);
    b->n += n;
}

static Buf png_rgba(const uint8_t *rgba, int w, int h, int alpha)
{
    png_image im;
    memset(&im, 0, sizeof im);
    im.version = PNG_IMAGE_VERSION;
    im.width = (png_uint_32)w;
    im.height = (png_uint_32)h;
    im.format = alpha ? PNG_FORMAT_RGBA : PNG_FORMAT_RGB;
    uint8_t *src = (uint8_t *)rgba, *tmp = NULL;
    if (!alpha) {
        tmp = malloc((size_t)w * h * 3);
        for (int i = 0; i < w * h; i++) memcpy(tmp + i * 3, rgba + i * 4, 3);
        src = tmp;
    }
    png_alloc_size_t size = 0;
    if (!png_image_write_to_memory(&im, NULL, &size, 0, src, 0, NULL)) DIE("png size");
    Buf b = {malloc(size), size, size};
    if (!png_image_write_to_memory(&im, b.p, &size, 0, src, 0, NULL)) DIE("png write");
    b.n = size;
    free(tmp);
    return b;
}

static Buf jpeg_rgb(const uint8_t *rgba, int w, int h, int orient, int quality)
{
    struct jpeg_compress_struct c;
    struct jpeg_error_mgr e;
    c.err = jpeg_std_error(&e);
    jpeg_create_compress(&c);
    unsigned char *mem = NULL;
    unsigned long size = 0;
    jpeg_mem_dest(&c, &mem, &size);
    c.image_width = (JDIMENSION)w;
    c.image_height = (JDIMENSION)h;
    c.input_components = 4;
    c.in_color_space = JCS_EXT_RGBX;
    jpeg_set_defaults(&c);
    jpeg_set_quality(&c, quality, TRUE);
    jpeg_start_compress(&c, TRUE);
    if (orient) {
        /* "Exif\0\0", TIFF little-endian, IFD0 with one SHORT 0x0112 */
        uint8_t exif[] = {'E', 'x', 'i', 'f', 0, 0, 'I', 'I', 42, 0, 8, 0, 0, 0,
                          1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, (uint8_t)orient, 0, 0, 0,
                          0, 0, 0, 0};
        jpeg_write_marker(&c, JPEG_APP0 + 1, exif, sizeof exif);
    }
    while (c.next_scanline < c.image_height) {
        JSAMPROW row = (JSAMPROW)(rgba + (size_t)c.next_scanline * w * 4);
        jpeg_write_scanlines(&c, &row, 1);
    }
    jpeg_finish_compress(&c);
    jpeg_destroy_compress(&c);
    Buf b = {malloc(size), size, size};
    memcpy(b.p, mem, size);
    free(mem);
    return b;
}

static int gif_write(GifFileType *g, const GifByteType *d, int n)
{
    buf_put(g->UserData, d, (size_t)n);
    return n;
}

/* The boot GIF: 12x10, 4-colour global table, loop forever; frame 0 covers
 * the screen (index 3 transparent on a diagonal band, disposal 1, 100 ms);
 * frame 1 is 6x5 at (3,2) (index 3 transparent on its odd pixels,
 * disposal 2, 200 ms). */
static Buf gif_fixture(void)
{
    Buf b = {0};
    int err = 0;
    GifFileType *g = EGifOpen(&b, gif_write, &err);
    if (!g) DIE("EGifOpen");
    EGifSetGifVersion(g, true);
    GifColorType pal[4] = {{200, 30, 40}, {20, 180, 60}, {30, 40, 220}, {0, 0, 0}};
    ColorMapObject *map = GifMakeMapObject(4, pal);
    if (EGifPutScreenDesc(g, 12, 10, 8, 0, map) != GIF_OK) DIE("screen");
    uint8_t loop[3] = {1, 0, 0};
    EGifPutExtensionLeader(g, APPLICATION_EXT_FUNC_CODE);
    EGifPutExtensionBlock(g, 11, "NETSCAPE2.0");
    EGifPutExtensionBlock(g, 3, loop);
    EGifPutExtensionTrailer(g);
    for (int f = 0; f < 2; f++) {
        GraphicsControlBlock gcb = {f ? 2 : 1, false, f ? 20 : 10, 3};
        GifByteType ext[4];
        EGifGCBToExtension(&gcb, ext);
        EGifPutExtension(g, GRAPHICS_EXT_FUNC_CODE, 4, ext);
        int x0 = f ? 3 : 0, y0 = f ? 2 : 0, w = f ? 6 : 12, h = f ? 5 : 10;
        if (EGifPutImageDesc(g, x0, y0, w, h, false, NULL) != GIF_OK) DIE("desc");
        for (int y = 0; y < h; y++) {
            GifPixelType line[12];
            for (int x = 0; x < w; x++)
                line[x] = (GifPixelType)(f ? (((x + y) & 1) ? 3 : (x + 2 * y) % 3)
                                           : ((x - y + 12) % 6 == 0 ? 3 : (x / 3 + y) % 3));
            if (EGifPutLine(g, line, w) != GIF_OK) DIE("line");
        }
    }
    if (EGifCloseFile(g, &err) != GIF_OK) DIE("gif close");
    GifFreeMapObject(map);
    return b;
}

static Buf webp_lossless(const uint8_t *bgra, int w, int h)
{
    uint8_t *out = NULL;
    size_t n = WebPEncodeLosslessBGRA(bgra, w, h, w * 4, &out);
    if (!n) DIE("webp lossless");
    Buf b = {malloc(n), n, n};
    memcpy(b.p, out, n);
    WebPFree(out);
    return b;
}
static Buf webp_lossy(const uint8_t *bgra, int w, int h)
{
    uint8_t *out = NULL;
    size_t n = WebPEncodeBGRA(bgra, w, h, w * 4, 75.0f, &out);
    if (!n) DIE("webp lossy");
    Buf b = {malloc(n), n, n};
    memcpy(b.p, out, n);
    WebPFree(out);
    return b;
}
static Buf webp_anim(int w, int h, int frames)
{
    WebPAnimEncoderOptions opt;
    if (!WebPAnimEncoderOptionsInit(&opt)) DIE("anim opt");
    opt.anim_params.loop_count = 0;
    WebPAnimEncoder *enc = WebPAnimEncoderNew(w, h, &opt);
    int ts = 0;
    for (int f = 0; f < frames; f++) {
        uint8_t *img = malloc((size_t)w * h * 4);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                uint8_t *q = img + ((size_t)y * w + x) * 4;
                q[0] = (uint8_t)(x * 9 + f * 50);
                q[1] = (uint8_t)(y * 11);
                q[2] = (uint8_t)(200 - f * 40);
                q[3] = (uint8_t)((x + f) % 4 == 0 ? 0 : 160 + x);
            }
        WebPConfig cfg;
        WebPConfigInit(&cfg);
        cfg.lossless = f & 1;
        WebPPicture pic;
        WebPPictureInit(&pic);
        pic.use_argb = 1;
        pic.width = w;
        pic.height = h;
        WebPPictureImportRGBA(&pic, img, w * 4);
        if (!WebPAnimEncoderAdd(enc, &pic, ts, &cfg)) DIE("anim add");
        WebPPictureFree(&pic);
        free(img);
        ts += 50 + 10 * f;
    }
    WebPAnimEncoderAdd(enc, NULL, ts, NULL);
    WebPData d;
    WebPDataInit(&d);
    if (!WebPAnimEncoderAssemble(enc, &d)) DIE("assemble");
    Buf b = {malloc(d.size), d.size, d.size};
    memcpy(b.p, d.bytes, d.size);
    WebPDataClear(&d);
    WebPAnimEncoderDelete(enc);
    return b;
}

/* Deterministic pictures: 8-bit RGBA bytes. */
static uint32_t rng = 12345;
static uint32_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }

static uint8_t *picture(int w, int h, int kind)
{
    uint8_t *p = malloc((size_t)w * h * 4);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            uint8_t *q = p + ((size_t)y * w + x) * 4;
            q[0] = (uint8_t)(x * 12 + y * 3);
            q[1] = (uint8_t)(y * 19 + 40);
            q[2] = (uint8_t)((x * y * 7) ^ 0x55);
            q[3] = 255;
            if (kind == 1) q[3] = (uint8_t)((x + y) % 5 == 0 ? 0 : ((x * 13 + y * 7) % 3 == 0 ? 255 : (x * 13 + y * 7)));
            if (kind == 2) { q[0] = (uint8_t)rnd(); q[1] = (uint8_t)rnd(); q[2] = (uint8_t)rnd();
                             uint32_t a = rnd() % 4; q[3] = a == 0 ? 0 : a == 1 ? 255 : (uint8_t)rnd(); }
        }
    return p;
}
static uint8_t *rgba_to_bgra(const uint8_t *p, int n)
{
    uint8_t *o = malloc((size_t)n * 4);
    for (int i = 0; i < n; i++) { o[i*4] = p[i*4+2]; o[i*4+1] = p[i*4+1]; o[i*4+2] = p[i*4]; o[i*4+3] = p[i*4+3]; }
    return o;
}

/* ---- the boot fixtures --------------------------------------------------- */
static const char *fixture_names[5] = {"imgc-rgba-21x13.png", "imgc-orient6-33x17.jpg",
    "imgc-anim-12x10.gif", "imgc-alpha-16x16.webp", "imgc-lossy-24x20.webp"};

static Buf make_fixture(int i)
{
    uint8_t *p, *b;
    Buf r;
    switch (i) {
    case 0: p = picture(21, 13, 1); r = png_rgba(p, 21, 13, 1); free(p); return r;
    case 1: p = picture(33, 17, 0); r = jpeg_rgb(p, 33, 17, 6, 90); free(p); return r;
    case 2: return gif_fixture();
    case 3: p = picture(16, 16, 1); b = rgba_to_bgra(p, 256); r = webp_lossless(b, 16, 16); free(p); free(b); return r;
    default: p = picture(24, 20, 0); b = rgba_to_bgra(p, 480); r = webp_lossy(b, 24, 20); free(p); free(b); return r;
    }
}

/* ---- references ----------------------------------------------------------- */
typedef struct { int w, h; uint32_t *px; } Pix;   /* u32 0xAARRGGBB = B,G,R,A bytes */

static Pix ref_png(const uint8_t *d, size_t n)
{
    png_image im;
    memset(&im, 0, sizeof im);
    im.version = PNG_IMAGE_VERSION;
    if (!png_image_begin_read_from_memory(&im, d, n)) DIE("png ref");
    im.format = PNG_FORMAT_BGRA;
    Pix p = {(int)im.width, (int)im.height, malloc((size_t)im.width * im.height * 4)};
    if (!png_image_finish_read(&im, NULL, p.px, 0, NULL)) DIE("png ref read");
    return p;
}
static Pix ref_jpeg(const uint8_t *d, size_t n, int k)
{
    struct jpeg_decompress_struct c;
    struct jpeg_error_mgr e;
    c.err = jpeg_std_error(&e);
    jpeg_create_decompress(&c);
    jpeg_mem_src(&c, d, n);
    jpeg_read_header(&c, TRUE);
    c.out_color_space = JCS_EXT_BGRA;
    c.dct_method = JDCT_ISLOW;
    c.do_fancy_upsampling = TRUE;
    c.do_block_smoothing = FALSE;
    c.scale_num = 1;
    c.scale_denom = 1u << k;
    jpeg_start_decompress(&c);
    Pix p = {(int)c.output_width, (int)c.output_height, malloc((size_t)c.output_width * c.output_height * 4)};
    while (c.output_scanline < c.output_height) {
        JSAMPROW row = (JSAMPROW)(p.px + (size_t)c.output_scanline * p.w);
        jpeg_read_scanlines(&c, &row, 1);
    }
    jpeg_finish_decompress(&c);
    jpeg_destroy_decompress(&c);
    return p;
}
static Pix ref_webp(const uint8_t *d, size_t n)
{
    int w, h;
    uint8_t *o = WebPDecodeBGRA(d, n, &w, &h);
    if (!o) DIE("webp ref");
    Pix p = {w, h, malloc((size_t)w * h * 4)};
    memcpy(p.px, o, (size_t)w * h * 4);
    WebPFree(o);
    return p;
}

static int gif_read(GifFileType *g, GifByteType *d, int n)
{
    Buf *b = g->UserData;
    if ((size_t)n > b->cap - b->n) n = (int)(b->cap - b->n);
    memcpy(d, b->p + b->n, (size_t)n);
    b->n += (size_t)n;
    return n;
}
/* GIF89a composition (codec_gif.inc rules) of frames 0..upto. */
static Pix ref_gif(const uint8_t *d, size_t n, int upto, int *frames)
{
    Buf rb = {(uint8_t *)d, 0, n};
    int err;
    GifFileType *g = DGifOpen(&rb, gif_read, &err);
    if (!g || DGifSlurp(g) != GIF_OK) DIE("gif ref");
    *frames = g->ImageCount;
    Pix p = {g->SWidth, g->SHeight, calloc((size_t)g->SWidth * g->SHeight, 4)};
    uint32_t *saved = calloc((size_t)p.w * p.h, 4);
    int pd = 0, px0 = 0, py0 = 0, pw = 0, ph = 0;
    for (int i = 0; i <= upto && i < g->ImageCount; i++) {
        SavedImage *s = &g->SavedImages[i];
        GraphicsControlBlock gcb = {0, false, 0, NO_TRANSPARENT_COLOR};
        DGifSavedExtensionToGCB(g, i, &gcb);
        if (i > 0 && pd == 2)
            for (int y = py0; y < py0 + ph; y++) for (int x = px0; x < px0 + pw; x++) p.px[y * p.w + x] = 0;
        if (i > 0 && pd == 3) memcpy(p.px, saved, (size_t)p.w * p.h * 4);
        memcpy(saved, p.px, (size_t)p.w * p.h * 4);
        ColorMapObject *m = s->ImageDesc.ColorMap ? s->ImageDesc.ColorMap : g->SColorMap;
        int x0 = s->ImageDesc.Left, y0 = s->ImageDesc.Top, w = s->ImageDesc.Width, h = s->ImageDesc.Height;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                int c = s->RasterBits[y * w + x];
                if (c == gcb.TransparentColor || x0 + x >= p.w || y0 + y >= p.h) continue;
                GifColorType col = c < m->ColorCount ? m->Colors[c] : (GifColorType){0, 0, 0};
                p.px[(y0 + y) * p.w + x0 + x] = 0xFF000000u | (uint32_t)col.Red << 16 | (uint32_t)col.Green << 8 | col.Blue;
            }
        pd = gcb.DisposalMode; px0 = x0; py0 = y0;
        pw = x0 + w > p.w ? p.w - x0 : w; ph = y0 + h > p.h ? p.h - y0 : h;
    }
    free(saved);
    DGifCloseFile(g, &err);
    return p;
}

/* TIFF 6.0 Orientation: sides of stored row 0 and column 0. */
static Pix ref_orient(Pix s, int v)
{
    enum { TOP, BOTTOM, LEFT, RIGHT };
    static const int row0[9] = {0, TOP, TOP, BOTTOM, BOTTOM, LEFT, RIGHT, RIGHT, LEFT};
    static const int col0[9] = {0, LEFT, RIGHT, RIGHT, LEFT, TOP, TOP, BOTTOM, BOTTOM};
    int swap = v >= 5;
    Pix o = {swap ? s.h : s.w, swap ? s.w : s.h, malloc((size_t)s.w * s.h * 4)};
    for (int sy = 0; sy < s.h; sy++)
        for (int sx = 0; sx < s.w; sx++) {
            int vx, vy;
            if (!swap) {
                vy = row0[v] == TOP ? sy : s.h - 1 - sy;
                vx = col0[v] == LEFT ? sx : s.w - 1 - sx;
            } else {
                vx = row0[v] == LEFT ? sy : s.h - 1 - sy;
                vy = col0[v] == TOP ? sx : s.w - 1 - sx;
            }
            o.px[vy * o.w + vx] = s.px[sy * s.w + sx];
        }
    return o;
}

/* The reduction exactly as specified in image_cache.asm. */
static Pix ref_reduce(Pix s, int k)
{
    int b = 1 << k;
    Pix o = {(s.w + b - 1) >> k, (s.h + b - 1) >> k, NULL};
    o.px = malloc((size_t)o.w * o.h * 4);
    for (int oy = 0; oy < o.h; oy++)
        for (int ox = 0; ox < o.w; ox++) {
            uint64_t n = 0, A = 0, C[3] = {0, 0, 0};
            for (int y = oy * b; y < oy * b + b && y < s.h; y++)
                for (int x = ox * b; x < ox * b + b && x < s.w; x++) {
                    uint32_t p = s.px[y * s.w + x], a = p >> 24;
                    n++; A += a;
                    for (int c = 0; c < 3; c++) C[c] += (uint64_t)color_srgb_decode_u16[(p >> (8 * c)) & 255] * a;
                }
            uint32_t out = 0;
            if (A) {
                out = (uint32_t)((A + n / 2) / n) << 24;
                for (int c = 0; c < 3; c++) out |= (uint32_t)color_srgb_encode_u8[(C[c] + A / 2) / A] << (8 * c);
            }
            o.px[oy * o.w + ox] = out;
        }
    return o;
}
static double srgb_to_lin(int c) { double v = c / 255.0; return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4); }
static double lin_to_srgb(double l) { return 255.0 * (l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055); }
/* max |asm - double-precision reduction| over colour channels of pixels with alpha > 0 */
static double reduce_error(Pix s, int k, const uint32_t *got)
{
    int b = 1 << k, ow = (s.w + b - 1) >> k, oh = (s.h + b - 1) >> k;
    double worst = 0;
    for (int oy = 0; oy < oh; oy++)
        for (int ox = 0; ox < ow; ox++) {
            double A = 0, C[3] = {0, 0, 0};
            for (int y = oy * b; y < oy * b + b && y < s.h; y++)
                for (int x = ox * b; x < ox * b + b && x < s.w; x++) {
                    uint32_t p = s.px[y * s.w + x];
                    double a = (p >> 24) / 255.0;
                    A += a;
                    for (int c = 0; c < 3; c++) C[c] += srgb_to_lin((p >> (8 * c)) & 255) * a;
                }
            if (A <= 0) continue;
            for (int c = 0; c < 3; c++) {
                double e = fabs(lin_to_srgb(C[c] / A) - ((got[oy * ow + ox] >> (8 * c)) & 255));
                if (e > worst) worst = e;
            }
        }
    return worst;
}

static uint64_t fnv_pix(Pix p, uint32_t fmt)
{
    uint64_t h = 0xCBF29CE484222325u;
    uint32_t hdr[3] = {(uint32_t)p.w, (uint32_t)p.h, fmt};
    const uint8_t *b = (const uint8_t *)hdr;
    for (int i = 0; i < 12; i++) h = (h ^ b[i]) * 0x100000001B3u;
    b = (const uint8_t *)p.px;
    for (size_t i = 0; i < (size_t)p.w * p.h * 4; i++) h = (h ^ b[i]) * 0x100000001B3u;
    return h;
}
static uint32_t pix_fmt(Pix p)
{
    for (int i = 0; i < p.w * p.h; i++) if ((p.px[i] >> 24) != 255) return IMG_FMT_BGRA;
    return IMG_FMT_BGRX;
}

/* ---- cache driving -------------------------------------------------------- */
static int request(uint64_t id, uint32_t dw, uint32_t dh, uint32_t flags, void *wait, Req *r)
{
    memset(r, 0, sizeof *r);
    r->object = id;
    r->disp_w = dw;
    r->disp_h = dh;
    r->flags = flags;
    r->wait = (uint64_t)(uintptr_t)wait;
    uint64_t rev;
    if (fs_stat(id, NULL, NULL, &rev) == 0) r->rev = rev;
    return imgc_request(r);
}
/* Request until not PENDING, draining the media queue between tries. */
static int load(uint64_t id, uint32_t dw, uint32_t dh, uint32_t flags, Req *r)
{
    int st;
    for (int i = 0; i < 4; i++) {
        st = request(id, dw, dh, flags, NULL, r);
        if (st != IMGC_PENDING) return st;
        run_media();
    }
    return st;
}
static int same_pixels(const Req *r, Pix p, const char *what)
{
    const Img *im = (const Img *)(uintptr_t)r->image;
    if ((int)im->w != p.w || (int)im->h != p.h) {
        fprintf(stderr, "%s: size %ux%u want %dx%d\n", what, im->w, im->h, p.w, p.h);
        return 0;
    }
    const uint8_t *base = img_base(im);
    for (int y = 0; y < p.h; y++)
        for (int x = 0; x < p.w; x++) {
            uint32_t g = ((const uint32_t *)(base + (size_t)y * im->pitch))[x], w = p.px[y * p.w + x];
            if (im->format == IMG_FMT_BGRX) { g |= 0xFF000000u; w |= 0xFF000000u; }
            if (g != w) {
                fprintf(stderr, "%s: (%d,%d) %08x want %08x\n", what, x, y, g, w);
                return 0;
            }
        }
    return 1;
}

static void child(void (*fn)(void), const char *name)
{
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    if (pid == 0) {
        failures = 0;
        fn();
        exit(failures ? 1 : 0);
    }
    int st;
    waitpid(pid, &st, 0);
    if (!WIFEXITED(st) || WEXITSTATUS(st)) { fprintf(stderr, "FAIL scenario %s\n", name); failures++; }
    else printf("ok %s\n", name);
}

/* ---- scenarios ------------------------------------------------------------- */
static void t_orientation(void)
{
    imgc_init(128u << 20);
    uint8_t *pic = picture(13, 7, 0);
    for (int v = 1; v <= 8; v++)
        for (int k = 0; k <= 1; k++) {
            Buf j = jpeg_rgb(pic, 13, 7, v, 92);
            uint64_t id = obj_put("o", j.p, j.n);
            Pix ref = ref_orient(ref_jpeg(j.p, j.n, k), v);
            Req r;
            /* display size that selects scale k exactly */
            uint32_t dw = k ? (uint32_t)ref.w : 0, dh = k ? (uint32_t)ref.h : 0;
            int st = load(id, dw, dh, 0, &r);
            char what[64];
            snprintf(what, sizeof what, "orientation %d scale %d", v, k);
            CHECK(st == IMGC_READY, "%s: status %d", what, st);
            if (st != IMGC_READY) continue;
            CHECK(r.scale == (uint32_t)k, "%s: scale %u", what, r.scale);
            CHECK(r.width == (v >= 5 ? 7u : 13u) && r.height == (v >= 5 ? 13u : 7u),
                  "%s: intrinsic %ux%u", what, r.width, r.height);
            CHECK(((Img *)(uintptr_t)r.image)->format == IMG_FMT_BGRX, "%s: format", what);
            CHECK(same_pixels(&r, ref, what), "%s: pixels", what);
            free(j.p);
        }
    free(pic);
}

static void t_reduce(void)
{
    imgc_init(128u << 20);
    for (int kind = 0; kind <= 2; kind++) {
        int w = 37, h = 23;
        uint8_t *p = picture(w, h, kind);
        Buf b = png_rgba(p, w, h, kind != 0);
        uint64_t id = obj_put("r", b.p, b.n);
        Pix full = ref_png(b.p, b.n);
        /* coarsest first: a resident finer scale would serve a coarser request */
        for (int k = 3; k >= 1; k--) {
            Pix ref = ref_reduce(full, k);
            Req r;
            int st = load(id, (uint32_t)ref.w, (uint32_t)ref.h, 0, &r);
            char what[64];
            snprintf(what, sizeof what, "reduce kind %d scale %d", kind, k);
            CHECK(st == IMGC_READY && r.scale == (uint32_t)k, "%s: status %d scale %u", what, st, r.scale);
            if (st != IMGC_READY) continue;
            const Img *im = (const Img *)(uintptr_t)r.image;
            CHECK(im->format == pix_fmt(ref), "%s: format %u", what, im->format);
            CHECK(same_pixels(&r, ref, what), "%s: pixels", what);
            double e = reduce_error(full, k, (const uint32_t *)img_base(im));
            CHECK(e <= 1.0, "%s: %.3f LSB from the double-precision reduction", what, e);
        }
        Req r;
        CHECK(load(id, 0, 0, 0, &r) == IMGC_READY && same_pixels(&r, full, "full size"), "png full size");
        free(p);
        free(b.p);
    }
}

static int ref_scale(uint32_t w, uint32_t h, uint32_t dw, uint32_t dh)
{
    if (!dw || !dh) return 0;
    for (int k = 3; k > 0; k--)
        if (((w + (1u << k) - 1) >> k) >= dw && ((h + (1u << k) - 1) >> k) >= dh) return k;
    return 0;
}
static void t_select(void)
{
    for (uint32_t w = 1; w < 70; w += 3)
        for (uint32_t h = 1; h < 70; h += 5)
            for (uint32_t dw = 0; dw < 75; dw++)
                for (uint32_t dh = 0; dh < 75; dh += 7)
                    CHECK(imgc_select_scale(w, h, dw, dh) == ref_scale(w, h, dw, dh),
                          "select %ux%u in %ux%u", w, h, dw, dh);
    CHECK(imgc_select_scale(16384, 16384, 1, 1) == 3, "select max");
    CHECK(imgc_select_scale(4000, 3000, 320, 240) == 3, "select 4000x3000");
}

static uint64_t opaque_png(int w, int h, int seed)
{
    uint8_t *p = picture(w, h, 0);
    p[0] = (uint8_t)seed;
    Buf b = png_rgba(p, w, h, 0);
    uint64_t id = obj_put("b", b.p, b.n);
    free(p);
    free(b.p);
    return id;
}
static int resident(uint64_t id)
{
    Req r;
    return request(id, 0, 0, 0, NULL, &r) == IMGC_READY;
}

/* 256x256 opaque surfaces are 64 pages: four fill a 1 MiB budget. */
static void t_budget_order(void)
{
    imgc_init(1u << 20);
    uint64_t o[8];
    for (int i = 0; i < 8; i++) o[i] = opaque_png(256, 256, i);
    Req r;
    for (int i = 0; i < 4; i++) {
        CHECK(load(o[i], 0, 0, 0, &r) == IMGC_READY, "load %d", i);
        imgc_frame_end();
    }
    CHECK(imgc_used() == 1u << 20, "used %lu", (unsigned long)imgc_used());
    /* o0 is referenced again; o1 is the oldest one-hit entry */
    for (int i = 0; i < 2; i++) CHECK(resident(o[0]), "o0 hit");
    imgc_frame_end();
    CHECK(load(o[4], 0, 0, 0, &r) == IMGC_READY, "load o4");
    CHECK(imgc_used() <= 1u << 20, "budget exceeded: %lu", (unsigned long)imgc_used());
    imgc_frame_end();
    CHECK(resident(o[0]), "the re-referenced o0 was evicted");
    CHECK(resident(o[2]) && resident(o[3]) && resident(o[4]), "a newer entry was evicted");
}

static void t_budget_victim(void)
{
    imgc_init(1u << 20);
    uint64_t o[5];
    for (int i = 0; i < 5; i++) o[i] = opaque_png(256, 256, i);
    Req r;
    for (int i = 0; i < 4; i++) { CHECK(load(o[i], 0, 0, 0, &r) == IMGC_READY, "load %d", i); imgc_frame_end(); }
    for (int i = 0; i < 2; i++) CHECK(resident(o[0]), "o0 hit");
    imgc_frame_end();
    CHECK(load(o[4], 0, 0, 0, &r) == IMGC_READY, "load o4");
    imgc_frame_end();
    /* exactly one surface left; it must be o1 (S3-FIFO: o0 was promoted) */
    Req q;
    int st1 = request(o[1], 0, 0, 0, NULL, &q);
    CHECK(st1 == IMGC_PENDING, "o1 should have been the victim (status %d)", st1);
    CHECK(imgc_used() <= 1u << 20, "used");
}

static void t_hold(void)
{
    imgc_init(1u << 20);
    uint64_t o[12];
    for (int i = 0; i < 12; i++) o[i] = opaque_png(256, 256, i);
    Req held;
    CHECK(load(o[0], 0, 0, IMGC_HOLD, &held) == IMGC_READY, "held load");
    CHECK(held.hold != 0xFFFFFFFFu, "hold token");
    imgc_frame_end();
    Req r;
    for (int i = 1; i < 8; i++) {
        CHECK(load(o[i], 0, 0, 0, &r) == IMGC_READY, "load %d", i);
        imgc_frame_end();
        CHECK(imgc_used() <= 1u << 20, "budget");
    }
    CHECK(resident(o[0]), "a held surface was evicted");
    CHECK(imgc_release(held.hold) == 0, "release");
    CHECK(imgc_release(held.hold) == 1, "double release accepted");
    imgc_frame_end();
    for (int i = 8; i < 12; i++) { CHECK(load(o[i], 0, 0, 0, &r) == IMGC_READY, "load %d", i); imgc_frame_end(); }
    Req q;
    CHECK(request(o[0], 0, 0, 0, NULL, &q) == IMGC_PENDING, "released surface never left");
}

static void t_frame_pins(void)
{
    imgc_init(512u << 10);
    uint64_t a = opaque_png(256, 256, 1), b = opaque_png(256, 256, 2), c = opaque_png(256, 256, 3);
    Req r;
    CHECK(load(a, 0, 0, 0, &r) == IMGC_READY, "a");
    CHECK(load(b, 0, 0, 0, &r) == IMGC_READY, "b");
    imgc_frame_end();
    /* one frame uses a and b: c cannot get bytes until the frame ends */
    CHECK(resident(a) && resident(b), "a b");
    CHECK(request(c, 0, 0, 0, NULL, &r) == IMGC_PENDING, "c header queued");
    run_media();
    int st = request(c, 0, 0, 0, NULL, &r);
    if (st == IMGC_PENDING) { run_media(); st = request(c, 0, 0, 0, NULL, &r); }
    CHECK(st == IMGC_E_BUSY, "c decoded while every byte was frame-pinned (status %d)", st);
    CHECK(resident(a) && resident(b), "a frame-pinned surface was evicted");
    imgc_frame_end();
    CHECK(load(c, 0, 0, 0, &r) == IMGC_READY, "c after the frame");
    CHECK(imgc_used() <= 512u << 10, "budget");
    /* a surface larger than the whole budget */
    uint64_t big = opaque_png(512, 512, 4);
    CHECK(load(big, 0, 0, 0, &r) == IMGC_E_SIZE, "oversized surface");
}

static void t_errors(void)
{
    imgc_init(128u << 20);
    Req r;
    memset(&r, 0, sizeof r);
    r.object = 1ull << 56;
    CHECK(imgc_request(&r) == IMGC_E_ARG, "object id range");
    CHECK(load(999999, 0, 0, 0, &r) == IMGC_E_IO, "missing object");
    uint64_t t = obj_put("t", "hello world, plain text\n", 24);
    CHECK(load(t, 0, 0, 0, &r) == IMGC_E_FORMAT, "text object");
    uint64_t png = opaque_png(16, 16, 9);
    Obj *o = obj_get(png);
    o->data[40] ^= 0xFF;                       /* IDAT data: CRC mismatch */
    CHECK(load(png, 0, 0, 0, &r) == IMGC_E_DECODE, "corrupt PNG");
    uint64_t s = opaque_png(16, 16, 10);
    Req q;
    memset(&q, 0, sizeof q);
    q.object = s;
    q.rev = 77;
    CHECK(imgc_request(&q) == IMGC_PENDING, "stale queued");
    run_media();
    CHECK(imgc_request(&q) == IMGC_E_STALE, "stale revision");
    /* a rewritten object is a new key */
    uint64_t w = opaque_png(16, 16, 11);
    CHECK(load(w, 0, 0, 0, &r) == IMGC_READY, "w");
    uint8_t *p = picture(8, 8, 1);
    Buf b = png_rgba(p, 8, 8, 1);
    fs_write(w, 0, b.p, (uint32_t)b.n);
    obj_get(w)->len = b.n;
    CHECK(load(w, 0, 0, 0, &r) == IMGC_READY && r.width == 8, "new revision decoded");
    free(p);
    free(b.p);
}

static void t_scales_and_waiters(void)
{
    imgc_init(128u << 20);
    uint64_t id = opaque_png(64, 64, 5);
    static uint8_t w1[64], w2[64];
    Req r;
    /* first request: nothing known yet */
    CHECK(request(id, 32, 32, 0, w1, &r) == IMGC_PENDING && r.width == 0, "header pending");
    nwoken = 0;
    run_media();
    CHECK(was_woken(w1), "waiter not completed");
    CHECK(request(id, 32, 32, 0, NULL, &r) == IMGC_READY && r.scale == 1, "scale 1 ready");
    /* full size: header known, surface pending */
    CHECK(request(id, 0, 0, 0, w2, &r) == IMGC_PENDING, "full size pending");
    CHECK(r.width == 64 && r.height == 64 && r.kind == 1 && r.frames == 1, "intrinsic size while pending %ux%u",
          r.width, r.height);
    nwoken = 0;
    run_media();
    CHECK(was_woken(w2), "waiter 2");
    CHECK(request(id, 0, 0, 0, NULL, &r) == IMGC_READY && r.scale == 0, "scale 0");
    /* 8x8 would be scale 3: the nearest resident finer scale (1) serves it */
    CHECK(request(id, 8, 8, 0, NULL, &r) == IMGC_READY && r.scale == 1, "finer scale reuse");
    /* layout asks for the size only: no surface is decoded */
    uint64_t lay = opaque_png(48, 20, 6);
    uint64_t before = imgc_used();
    CHECK(request(lay, 0, 0, 2, NULL, &r) == IMGC_PENDING, "size-only pending");
    run_media();
    CHECK(request(lay, 0, 0, 2, NULL, &r) == IMGC_READY && r.width == 48 && r.height == 20 && r.image == 0,
          "size-only ready");
    CHECK(imgc_used() == before, "size-only request decoded a surface");
    CHECK(request(lay, 24, 10, 0, NULL, &r) == IMGC_PENDING && r.width == 48, "paint after layout pending");
    run_media();
    CHECK(request(lay, 24, 10, 0, NULL, &r) == IMGC_READY && r.scale == 1, "paint after layout ready");
    /* nine distinct waiters: the ninth is refused */
    static uint8_t ws[9][64];
    int st = 0;
    for (int i = 0; i < 9; i++) st = request(opaque_png(8, 8, 20 + i), 0, 0, 0, ws[i], &r);
    CHECK(st == IMGC_E_BUSY, "waiter set overflow status %d", st);
    run_media();
}

static void t_anim(void)
{
    imgc_init(128u << 20);
    Buf g = gif_fixture();
    uint64_t gid = obj_put("g", g.p, g.n);
    Imga a;
    CHECK(imga_open(&a, gid, 1) == IMGC_READY, "gif open");
    int frames;
    for (int f = 0; f < 2; f++) {
        CHECK(imga_next(&a) == IMGC_READY && a.index == (uint32_t)f, "gif frame %d", f);
        Pix ref = ref_gif(g.p, g.n, f, &frames);
        CHECK(!memcmp(img_base((Img *)a.image), ref.px, (size_t)ref.w * ref.h * 4), "gif frame %d pixels", f);
        CHECK(a.delay_ms == (f ? 200u : 100u), "gif delay %u", a.delay_ms);
    }
    CHECK(imga_next(&a) == IMGC_END, "gif end");
    CHECK(imga_rewind(&a) == IMGC_READY && imga_next(&a) == IMGC_READY && a.index == 0, "gif rewind");
    imga_close(&a);
    CHECK(imga_open(&a, gid, 5) == IMGC_E_STALE, "anim stale");
    Buf w = webp_anim(40, 30, 4);
    uint64_t wid = obj_put("w", w.p, w.n);
    CHECK(imga_open(&a, wid, 1) == IMGC_READY && a.frames == 4, "webp open");
    WebPAnimDecoderOptions o;
    WebPAnimDecoderOptionsInit(&o);
    o.color_mode = MODE_BGRA;
    WebPData wd = {w.p, w.n};
    WebPAnimDecoder *dec = WebPAnimDecoderNew(&wd, &o);
    for (int f = 0; f < 4; f++) {
        uint8_t *buf;
        int ts;
        WebPAnimDecoderGetNext(dec, &buf, &ts);
        CHECK(imga_next(&a) == IMGC_READY && a.index == (uint32_t)f, "webp frame %d", f);
        CHECK(!memcmp(img_base((Img *)a.image), buf, 40 * 30 * 4), "webp frame %d pixels", f);
    }
    WebPAnimDecoderDelete(dec);
    CHECK(imga_next(&a) == IMGC_END, "webp end");
    imga_close(&a);
    uint64_t still = opaque_png(8, 8, 1);
    CHECK(imga_open(&a, still, 1) == IMGC_E_FORMAT, "png is not an animation");
    CHECK(live_pages == 0, "animation pages leaked: %ld", live_pages);
}

/* Expected values of the boot fixtures from the references. */
static void t_fixtures(const char *dir)
{
    CHECK(imgc_selftest_count == 5, "fixture count");
    for (int i = 0; i < 5; i++) {
        char path[512];
        snprintf(path, sizeof path, "%s/%s", dir, fixture_names[i]);
        FILE *f = fopen(path, "rb");
        if (!f) DIE("open %s", path);
        static uint8_t data[1 << 16];
        size_t n = fread(data, 1, sizeof data, f);
        fclose(f);
        const SelfCase *c = &imgc_selftest_cases[i];
        CHECK(c->len == n && !memcmp((const void *)(uintptr_t)c->data, data, n), "%s: embedded bytes differ", path);
        Pix p;
        int frames;
        if (i == 0) p = ref_png(data, n);
        else if (i == 1) p = ref_orient(ref_jpeg(data, n, (int)c->scale), 6);
        else if (i == 2) p = ref_gif(data, n, 0, &frames);
        else p = ref_webp(data, n);
        int iw = i == 1 ? p.w : p.w, ih = p.h;
        if (i == 1) { Pix full = ref_orient(ref_jpeg(data, n, 0), 6); iw = full.w; ih = full.h; }
        if (i != 1 && c->scale) p = ref_reduce(p, (int)c->scale);
        if (i == 1) p.px[0] |= 0;
        uint32_t fmt = i == 1 ? IMG_FMT_BGRX : pix_fmt(p);
        if (i == 1) for (int k = 0; k < p.w * p.h; k++) p.px[k] |= 0xFF000000u;
        int want_scale = imgc_select_scale((uint32_t)iw, (uint32_t)ih, c->dw, c->dh);
        uint64_t h = fnv_pix(p, fmt);
        printf("fixture %d: %dx%d scale %d fmt %u hash 0x%016llX\n", i, iw, ih, want_scale, fmt,
               (unsigned long long)h);
        CHECK(c->iw == (uint32_t)iw && c->ih == (uint32_t)ih, "%s: intrinsic", path);
        CHECK(c->scale == (uint32_t)want_scale, "%s: scale", path);
        CHECK(c->fmt == fmt, "%s: format", path);
        CHECK(c->hash == h, "%s: hash", path);
        if (i == 2) {
            Pix f1 = ref_gif(data, n, 1, &frames);
            uint64_t ah = fnv_pix(f1, IMG_FMT_BGRA);
            printf("fixture anim frame 1 hash 0x%016llX\n", (unsigned long long)ah);
            CHECK(imgc_selftest_anim_hash == ah, "anim hash");
        }
    }
}

static void t_selftest(void)
{
    imgc_init(128u << 20);
    int st = image_cache_self_test();
    CHECK(st == 0, "image_cache_self_test failed at 0x%x", st);
    CHECK(fs_find(1, "imgc-check-0", 12) == 0, "self-test objects left behind");
    /* only frame-pinned surfaces remain resident */
    CHECK(live_pages * 4096 == (long)imgc_used(), "pages %ld vs surfaces %lu", live_pages,
          (unsigned long)imgc_used());
}

int main(int argc, char **argv)
{
    host_cpu_bind_thread();
    if (argc == 3 && !strcmp(argv[1], "emit")) {
        for (int i = 0; i < 5; i++) {
            Buf b = make_fixture(i);
            char path[512];
            snprintf(path, sizeof path, "%s/%s", argv[2], fixture_names[i]);
            FILE *f = fopen(path, "wb");
            if (!f || fwrite(b.p, 1, b.n, f) != b.n || fclose(f)) DIE("write %s", path);
            free(b.p);
        }
        return 0;
    }
    if (argc != 2) DIE("usage: image_cache_test FIXDIR | emit DIR");
    cpu_caps = __builtin_cpu_supports("avx2") ? 1u : 0u;
    media_init(media_wait);
    t_fixtures(argv[1]);
    child(t_select, "select scale");
    child(t_orientation, "orientation 1-8");
    child(t_reduce, "box reduction");
    child(t_budget_order, "budget");
    child(t_budget_victim, "eviction order");
    child(t_hold, "hold pins");
    child(t_frame_pins, "frame pins and size");
    child(t_errors, "errors");
    child(t_scales_and_waiters, "scales and waiters");
    child(t_anim, "animation iterator");
    child(t_selftest, "boot self-test");
    if (failures) { fprintf(stderr, "image-cache-test: %d failures\n", failures); return 1; }
    puts("image-cache-test: PASS");
    return 0;
}

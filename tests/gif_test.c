/* gif_test.c - lib/media/codec_gif.asm against giflib and a GIF89a
 * composition reference.
 *
 * Fixtures are generated at run time: 27 with giflib's encoder (EGifPut*:
 * minimum code sizes 2..8, sizes from 1x1 to 640x480, interlace including
 * every height 1..9, global and local colour tables, transparency,
 * disposal methods 0-3 and reserved 5, images clipped by or entirely
 * outside the logical screen, NETSCAPE2.0 and ANIMEXTS1.0 loop counts,
 * GIF87a, a Plain Text Extension consuming a Graphic Control block, giflib's
 * table-full Clear at code 4095, and four seeded random animations) and 3
 * with a first-party LZW encoder for streams giflib does not write: a
 * deferred Clear (the table stays full at 4096 codes and 12-bit codes
 * continue), a stream without the initial Clear and without End of
 * Information, and an early End of Information.
 *
 * Reference: DGifSlurp decodes every fixture it accepts; its de-interlaced
 * rasters must equal the generator's pixels, its image descriptors and GCBs
 * the generator's values.  The expected canvas after each frame is composed
 * here by the GIF89a rules stated in lib/media/codec_gif.inc (disposal of
 * the previous image clipped to the screen, 2 -> transparent black, 3 ->
 * restore the rectangle saved before it was drawn; transparent index skips;
 * clipping to the logical screen).  Every frame of the asm decoder must be
 * byte-exact with it, the frame records and gif_info must match, the canvas
 * stride padding and the save buffer bounds must stay untouched, and a
 * second gif_begin must replay the first frame.
 *
 * Errors: every truncation of a 5-frame animation returns GIF_E_TRUNCATED
 * after exactly the frames whose data lies before the cut (independent
 * block walker here); an undefined LZW code is GIF_E_LZW; bad signature,
 * zero screen, missing colour table and minimum code sizes 1 and 9 are
 * GIF_E_FORMAT.
 */
#include <gif_lib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* codec_gif.inc statuses (giflib owns the GIF_OK/GIF_ERROR names). */
#define CG_OK 0
#define CG_END 1
#define CG_E_FORMAT 2
#define CG_E_TRUNCATED 3
#define CG_E_LZW 4
#define CG_LOOP_NONE 0xFFFFFFFFu
#define GIF_DEC_SIZE 18560

struct gif_info {
    uint32_t width, height, frames, loop;
    uint64_t duration;
};
struct gif_frame {
    uint32_t index, delay, disposal, x, y, w, h, transparent, interlaced, loop;
};

extern int gif_info(const uint8_t *src, size_t len, struct gif_info *out);
extern int gif_begin(void *dec, const uint8_t *src, size_t len, uint32_t *canvas,
                     size_t stride, void *saved);
extern int gif_frame_next(void *dec, struct gif_frame *out);

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "gif_test: " __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } } while (0)

static uint64_t rng;
static uint32_t rnd(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}

enum { P_RANDOM, P_SMOOTH, P_CONST, P_TRANS, P_STRIPES };
enum { LOOP_NONE, LOOP_NETSCAPE, LOOP_ANIMEXTS };
/* custom LZW options */
#define LZ_CUSTOM 1
#define LZ_DEFERRED 2
#define LZ_NO_CLEAR 4
#define LZ_NO_EOI 8
#define LZ_EARLY_EOI 16       /* End of Information after half the pixels */

typedef struct {
    int x, y, w, h, lct_bits, interlace, gce, disp, trans, delay, pattern, plaintext;
    int lzw;                  /* LZ_* for custom streams */
} FSpec;

typedef struct {
    const char *name;
    int W, H, gct_bits, gif89, loop_kind, loop, nf;
    FSpec f[10];
} Fix;

typedef struct { uint8_t *b; size_t n, cap; } Buf;

static void put(Buf *o, const void *p, size_t n)
{
    if (o->n + n > o->cap) {
        o->cap = (o->n + n) * 2 + 256;
        o->b = realloc(o->b, o->cap);
        CHECK(o->b, "out of memory");
    }
    memcpy(o->b + o->n, p, n);
    o->n += n;
}
static void put8(Buf *o, int v) { uint8_t b = (uint8_t)v; put(o, &b, 1); }
static void put16(Buf *o, int v) { put8(o, v & 255); put8(o, v >> 8); }

static int wfn(GifFileType *g, const GifByteType *b, int n)
{
    put(g->UserData, b, (size_t)n);
    return n;
}

typedef struct { const uint8_t *b; size_t n, pos; } RBuf;
static int rfn(GifFileType *g, GifByteType *b, int n)
{
    RBuf *r = g->UserData;
    size_t k = r->n - r->pos;
    if (k > (size_t)n) k = (size_t)n;
    memcpy(b, r->b + r->pos, k);
    r->pos += k;
    return (int)k;
}

/* Generated content of one fixture. */
typedef struct {
    int nf;
    uint8_t *raster[10];      /* natural row order */
    uint8_t *valid[10];       /* pixels the stream defines */
    GifColorType gct[256], lct[10][256];
} Gen;

static void make_palette(GifColorType *p, int bits)
{
    for (int i = 0; i < (1 << bits); i++) {
        p[i].Red = (GifByteType)rnd();
        p[i].Green = (GifByteType)rnd();
        p[i].Blue = (GifByteType)rnd();
    }
}

static void make_raster(const Fix *fx, int i, Gen *g)
{
    const FSpec *f = &fx->f[i];
    int bits = f->lct_bits ? f->lct_bits : fx->gct_bits;
    int n = 1 << bits;
    size_t px = (size_t)f->w * (size_t)f->h;
    uint8_t *r = malloc(px ? px : 1), *v = malloc(px ? px : 1);
    CHECK(r && v, "out of memory");
    for (int y = 0; y < f->h; y++)
        for (int x = 0; x < f->w; x++) {
            int c;
            switch (f->pattern) {
            case P_SMOOTH: c = (x / 3 + y / 2) % n; break;
            case P_CONST: c = n - 1; break;
            case P_TRANS: c = (f->trans >= 0 && rnd() % 10 < 4) ? f->trans : (int)(rnd() % (unsigned)n); break;
            case P_STRIPES: c = (x * 7 + y * 13) / 5 % n; break;
            default: c = (int)(rnd() % (unsigned)n); break;
            }
            r[(size_t)y * f->w + x] = (uint8_t)c;
        }
    memset(v, 1, px ? px : 1);
    g->raster[i] = r;
    g->valid[i] = v;
}

/* Rows in stream order (Appendix E). */
static int stream_rows(int h, int interlace, int *rows)
{
    int k = 0;
    if (!interlace) {
        for (int y = 0; y < h; y++) rows[k++] = y;
        return k;
    }
    static const int start[4] = {0, 4, 2, 1}, step[4] = {8, 8, 4, 2};
    for (int p = 0; p < 4; p++)
        for (int y = start[p]; y < h; y += step[p]) rows[k++] = y;
    return k;
}

/* ---- first-party LZW encoder (GIF Appendix F) for the custom streams ---- */
static int16_t lzdict[4096][256];
typedef struct { Buf *o; uint8_t blk[255]; int nblk; uint32_t acc; int nacc; } BitW;
static void bw_byte(BitW *w, int b)
{
    w->blk[w->nblk++] = (uint8_t)b;
    if (w->nblk == 255) { put8(w->o, 255); put(w->o, w->blk, 255); w->nblk = 0; }
}
static void bw_code(BitW *w, int code, int width)
{
    w->acc |= (uint32_t)code << w->nacc;
    w->nacc += width;
    while (w->nacc >= 8) { bw_byte(w, (int)(w->acc & 255)); w->acc >>= 8; w->nacc -= 8; }
}
static void bw_flush(BitW *w)
{
    if (w->nacc > 0) bw_byte(w, (int)(w->acc & 255));
    w->acc = 0; w->nacc = 0;
    if (w->nblk) { put8(w->o, w->nblk); put(w->o, w->blk, (size_t)w->nblk); w->nblk = 0; }
    put8(w->o, 0);
}

static void lzw_encode(Buf *o, const uint8_t *px, size_t n, int min, int opt)
{
    int clear = 1 << min, eoi = clear + 1, width = min + 1, next = clear + 2;
    BitW w = {.o = o};
    memset(lzdict, -1, sizeof lzdict);
    put8(o, min);
    if (!(opt & LZ_NO_CLEAR)) bw_code(&w, clear, width);
    if (opt & LZ_EARLY_EOI) n /= 2;
    if (n) {
        int cur = px[0];
        for (size_t i = 1; i <= n; i++) {
            int c = i < n ? px[i] : -1;
            if (c >= 0 && lzdict[cur][c] >= 0) { cur = lzdict[cur][c]; continue; }
            bw_code(&w, cur, width);
            if (c < 0) break;
            if (next < 4096) {
                if (next >= (1 << width) && width < 12) width++;
                lzdict[cur][c] = (int16_t)next++;
            } else if (!(opt & LZ_DEFERRED)) {
                bw_code(&w, clear, width);
                memset(lzdict, -1, sizeof lzdict);
                width = min + 1;
                next = clear + 2;
            }
            cur = c;
        }
    }
    if (!(opt & LZ_NO_EOI)) bw_code(&w, eoi, width);
    bw_flush(&w);
}

static void put_gce(Buf *o, const FSpec *f)
{
    put8(o, 0x21); put8(o, 0xF9); put8(o, 4);
    put8(o, (f->disp << 2) | (f->trans >= 0));
    put16(o, f->delay);
    put8(o, f->trans >= 0 ? f->trans : 0);
    put8(o, 0);
}

/* Custom container writer (frames with f.lzw set use lzw_encode). */
static void build_custom(const Fix *fx, Gen *g, Buf *o)
{
    put(o, fx->gif89 ? "GIF89a" : "GIF87a", 6);
    put16(o, fx->W); put16(o, fx->H);
    put8(o, fx->gct_bits ? 0x80 | 0x70 | (fx->gct_bits - 1) : 0x70);
    put8(o, 0); put8(o, 0);
    for (int i = 0; fx->gct_bits && i < (1 << fx->gct_bits); i++) {
        put8(o, g->gct[i].Red); put8(o, g->gct[i].Green); put8(o, g->gct[i].Blue);
    }
    for (int i = 0; i < fx->nf; i++) {
        const FSpec *f = &fx->f[i];
        if (f->gce) put_gce(o, f);
        put8(o, 0x2C);
        put16(o, f->x); put16(o, f->y); put16(o, f->w); put16(o, f->h);
        put8(o, (f->lct_bits ? 0x80 | (f->lct_bits - 1) : 0) | (f->interlace ? 0x40 : 0));
        for (int k = 0; f->lct_bits && k < (1 << f->lct_bits); k++) {
            put8(o, g->lct[i][k].Red); put8(o, g->lct[i][k].Green); put8(o, g->lct[i][k].Blue);
        }
        int bits = f->lct_bits ? f->lct_bits : fx->gct_bits;
        size_t px = (size_t)f->w * f->h;
        uint8_t *s = malloc(px ? px : 1);
        int *rows = malloc(sizeof(int) * (size_t)(f->h ? f->h : 1));
        int nr = stream_rows(f->h, f->interlace, rows);
        for (int k = 0; k < nr; k++)
            memcpy(s + (size_t)k * f->w, g->raster[i] + (size_t)rows[k] * f->w, (size_t)f->w);
        lzw_encode(o, s, px, bits < 2 ? 2 : bits, f->lzw);
        if (f->lzw & LZ_EARLY_EOI) {
            memset(g->valid[i], 0, px);
            for (size_t k = 0; k < px / 2; k++)
                g->valid[i][(size_t)rows[k / f->w] * f->w + k % f->w] = 1;
        }
        free(s);
        free(rows);
    }
    put8(o, 0x3B);
}

static void build_giflib(const Fix *fx, Gen *g, Buf *o)
{
    int err = 0;
    GifFileType *gf = EGifOpen(o, wfn, &err);
    CHECK(gf, "%s: EGifOpen %d", fx->name, err);
    EGifSetGifVersion(gf, fx->gif89 != 0);
    ColorMapObject *gm = fx->gct_bits ? GifMakeMapObject(1 << fx->gct_bits, g->gct) : NULL;
    CHECK(EGifPutScreenDesc(gf, fx->W, fx->H, 8, 0, gm) == GIF_OK, "%s: screen %d", fx->name, gf->Error);
    if (fx->loop_kind) {
        uint8_t d[3] = {1, (uint8_t)(fx->loop & 255), (uint8_t)(fx->loop >> 8)};
        EGifPutExtensionLeader(gf, APPLICATION_EXT_FUNC_CODE);
        EGifPutExtensionBlock(gf, 11, fx->loop_kind == LOOP_NETSCAPE ? "NETSCAPE2.0" : "ANIMEXTS1.0");
        EGifPutExtensionBlock(gf, 3, d);
        EGifPutExtensionTrailer(gf);
    }
    for (int i = 0; i < fx->nf; i++) {
        const FSpec *f = &fx->f[i];
        if (f->gce) {
            GraphicsControlBlock gcb = {f->disp, false, f->delay, f->trans};
            GifByteType ext[4];
            EGifGCBToExtension(&gcb, ext);
            CHECK(EGifPutExtension(gf, GRAPHICS_EXT_FUNC_CODE, 4, ext) == GIF_OK, "%s: gce", fx->name);
        }
        if (f->plaintext) {
            static const uint8_t hdr[12] = {0, 0, 0, 0, 8, 8, 8, 8, 1, 1, 0, 1};
            EGifPutExtensionLeader(gf, PLAINTEXT_EXT_FUNC_CODE);
            EGifPutExtensionBlock(gf, 12, hdr);
            EGifPutExtensionBlock(gf, 2, "hi");
            EGifPutExtensionTrailer(gf);
        }
        ColorMapObject *lm = f->lct_bits ? GifMakeMapObject(1 << f->lct_bits, g->lct[i]) : NULL;
        CHECK(EGifPutImageDesc(gf, f->x, f->y, f->w, f->h, f->interlace != 0, lm) == GIF_OK,
              "%s: image desc %d", fx->name, i);
        int *rows = malloc(sizeof(int) * (size_t)f->h);
        int nr = stream_rows(f->h, f->interlace, rows);
        for (int k = 0; k < nr; k++)
            CHECK(EGifPutLine(gf, g->raster[i] + (size_t)rows[k] * f->w, f->w) == GIF_OK,
                  "%s: line", fx->name);
        free(rows);
        if (lm) GifFreeMapObject(lm);
    }
    CHECK(EGifCloseFile(gf, &err) == GIF_OK, "%s: close %d", fx->name, err);
    if (gm) GifFreeMapObject(gm);
}

static int custom_fixture(const Fix *fx)
{
    for (int i = 0; i < fx->nf; i++)
        if (fx->f[i].lzw) return 1;
    return 0;
}

static uint32_t argb(GifColorType c) { return 0xFF000000u | (uint32_t)c.Red << 16 | (uint32_t)c.Green << 8 | c.Blue; }

/* Expected canvas after each frame (codec_gif.inc composition rules). */
static uint32_t **compose(const Fix *fx, const Gen *g)
{
    size_t npx = (size_t)fx->W * fx->H;
    uint32_t **out = calloc((size_t)fx->nf, sizeof *out);
    uint32_t *cv = calloc(npx, 4), *saved = calloc(npx, 4);
    int pdisp = 0, px0 = 0, py0 = 0, pw = 0, ph = 0;
    for (int i = 0; i < fx->nf; i++) {
        const FSpec *f = &fx->f[i];
        for (int y = py0; y < py0 + ph; y++)
            for (int x = px0; x < px0 + pw; x++) {
                if (pdisp == 2) cv[(size_t)y * fx->W + x] = 0;
                if (pdisp == 3) cv[(size_t)y * fx->W + x] = saved[(size_t)y * fx->W + x];
            }
        int gce = f->gce && !f->plaintext;
        int disp = gce ? f->disp : 0, trans = gce ? f->trans : -1;
        int vw = fx->W - f->x, vh = fx->H - f->y;
        if (vw < 0) vw = 0;
        if (vw > f->w) vw = f->w;
        if (vh < 0) vh = 0;
        if (vh > f->h) vh = f->h;
        if (vw == 0) vh = 0;
        if (disp == 3) memcpy(saved, cv, npx * 4);
        const GifColorType *pal = f->lct_bits ? g->lct[i] : g->gct;
        int ncol = 1 << (f->lct_bits ? f->lct_bits : fx->gct_bits);
        for (int y = 0; y < vh; y++)
            for (int x = 0; x < vw; x++) {
                size_t s = (size_t)y * f->w + x;
                int c = g->raster[i][s];
                if (!g->valid[i][s] || c == trans) continue;
                cv[(size_t)(f->y + y) * fx->W + f->x + x] = c < ncol ? argb(pal[c]) : 0xFF000000u;
            }
        pdisp = disp; px0 = f->x; py0 = f->y; pw = vw; ph = vh;
        out[i] = malloc(npx * 4);
        memcpy(out[i], cv, npx * 4);
    }
    free(cv);
    free(saved);
    return out;
}

/* giflib cross-check of the generated stream. */
static void giflib_check(const Fix *fx, const Gen *g, const Buf *o)
{
    RBuf rb = {o->b, o->n, 0};
    int err = 0;
    GifFileType *gf = DGifOpen(&rb, rfn, &err);
    CHECK(gf, "%s: DGifOpen %d", fx->name, err);
    int ok = DGifSlurp(gf);
    int early = 0;
    for (int i = 0; i < fx->nf; i++) early |= fx->f[i].lzw & LZ_EARLY_EOI;
    if (early) {
        /* giflib rejects an image whose data ends before its last pixel. */
        CHECK(ok == GIF_ERROR, "%s: giflib accepted an early End of Information", fx->name);
        DGifCloseFile(gf, &err);
        return;
    }
    CHECK(ok == GIF_OK, "%s: DGifSlurp error %d", fx->name, gf->Error);
    CHECK(gf->SWidth == fx->W && gf->SHeight == fx->H, "%s: giflib screen", fx->name);
    CHECK(gf->ImageCount == fx->nf, "%s: giflib image count %d", fx->name, gf->ImageCount);
    for (int i = 0; i < fx->nf; i++) {
        const FSpec *f = &fx->f[i];
        SavedImage *si = &gf->SavedImages[i];
        CHECK(si->ImageDesc.Left == f->x && si->ImageDesc.Top == f->y && si->ImageDesc.Width == f->w &&
              si->ImageDesc.Height == f->h && si->ImageDesc.Interlace == (f->interlace != 0),
              "%s: giflib descriptor %d", fx->name, i);
        CHECK(memcmp(si->RasterBits, g->raster[i], (size_t)f->w * f->h) == 0,
              "%s: giflib raster %d differs from the generator", fx->name, i);
        GraphicsControlBlock gcb;
        if (f->gce && !f->plaintext) {
            CHECK(DGifSavedExtensionToGCB(gf, i, &gcb) == GIF_OK, "%s: gcb %d", fx->name, i);
            CHECK(gcb.DisposalMode == f->disp && gcb.DelayTime == f->delay && gcb.TransparentColor == f->trans,
                  "%s: giflib gcb %d", fx->name, i);
        }
    }
    DGifCloseFile(gf, &err);
}

static uint8_t dec[GIF_DEC_SIZE] __attribute__((aligned(64)));

/* Decodes with the asm codec and compares every frame with ref. */
static void asm_check(const Fix *fx, const Buf *o, uint32_t **ref)
{
    size_t npx = (size_t)fx->W * fx->H;
    size_t stride = (size_t)fx->W * 4 + 12;
    uint8_t *cv = malloc(stride * fx->H + 64);
    uint8_t *saved = malloc(npx * 4 + 64);
    memset(cv, 0xA5, stride * fx->H + 64);
    memset(saved, 0x5A, npx * 4 + 64);

    struct gif_info gi;
    int st = gif_info(o->b, o->n, &gi);
    CHECK(st == CG_OK, "%s: gif_info %d", fx->name, st);
    uint64_t dur = 0;
    for (int i = 0; i < fx->nf; i++)
        if (fx->f[i].gce && !fx->f[i].plaintext) dur += (uint64_t)fx->f[i].delay;
    uint32_t loop = fx->loop_kind ? (uint32_t)fx->loop : CG_LOOP_NONE;
    CHECK(gi.width == (uint32_t)fx->W && gi.height == (uint32_t)fx->H && gi.frames == (uint32_t)fx->nf &&
          gi.loop == loop && gi.duration == dur, "%s: gif_info %ux%u frames %u loop %u dur %llu",
          fx->name, gi.width, gi.height, gi.frames, gi.loop, (unsigned long long)gi.duration);

    for (int pass = 0; pass < 2; pass++) {
        st = gif_begin(dec, o->b, o->n, (uint32_t *)cv, stride, saved);
        CHECK(st == CG_OK, "%s: gif_begin %d", fx->name, st);
        int nf = pass ? 1 : fx->nf;
        for (int i = 0; i < nf; i++) {
            const FSpec *f = &fx->f[i];
            struct gif_frame fr;
            st = gif_frame_next(dec, &fr);
            CHECK(st == CG_OK, "%s: frame %d status %d", fx->name, i, st);
            int gce = f->gce && !f->plaintext;
            CHECK(fr.index == (uint32_t)i && fr.delay == (uint32_t)(gce ? f->delay : 0) &&
                  fr.disposal == (uint32_t)(gce ? f->disp : 0) && fr.x == (uint32_t)f->x &&
                  fr.y == (uint32_t)f->y && fr.w == (uint32_t)f->w && fr.h == (uint32_t)f->h &&
                  fr.transparent == (uint32_t)(gce ? f->trans : -1) &&
                  fr.interlaced == (uint32_t)(f->interlace != 0) && fr.loop == loop,
                  "%s: frame %d record", fx->name, i);
            for (int y = 0; y < fx->H; y++) {
                const uint32_t *row = (const uint32_t *)(cv + (size_t)y * stride);
                for (int x = 0; x < fx->W; x++)
                    CHECK(row[x] == ref[i][(size_t)y * fx->W + x],
                          "%s: frame %d pixel (%d,%d) %08x expected %08x", fx->name, i, x, y,
                          row[x], ref[i][(size_t)y * fx->W + x]);
                for (size_t k = (size_t)fx->W * 4; k < stride; k++)
                    CHECK(cv[(size_t)y * stride + k] == 0xA5, "%s: stride padding written", fx->name);
            }
        }
        if (!pass) {
            struct gif_frame fr;
            CHECK(gif_frame_next(dec, &fr) == CG_END, "%s: no CG_END", fx->name);
            CHECK(gif_frame_next(dec, &fr) == CG_END, "%s: CG_END not sticky", fx->name);
        }
    }
    for (int k = 0; k < 64; k++) {
        CHECK(saved[npx * 4 + k] == 0x5A, "%s: save buffer overrun", fx->name);
        CHECK(cv[stride * fx->H + k] == 0xA5, "%s: canvas overrun", fx->name);
    }
    free(cv);
    free(saved);
}

static Gen gen_fixture(const Fix *fx, Buf *o)
{
    Gen g;
    memset(&g, 0, sizeof g);
    g.nf = fx->nf;
    rng = 0xCBF29CE484222325ull;                  /* FNV-1a of the name */
    for (const char *c = fx->name; *c; c++) rng = (rng ^ (uint8_t)*c) * 0x100000001B3ull;
    if (fx->gct_bits) make_palette(g.gct, fx->gct_bits);
    for (int i = 0; i < fx->nf; i++) {
        if (fx->f[i].lct_bits) make_palette(g.lct[i], fx->f[i].lct_bits);
        make_raster(fx, i, &g);
    }
    if (custom_fixture(fx)) build_custom(fx, &g, o);
    else build_giflib(fx, &g, o);
    return g;
}

static void free_gen(Gen *g, uint32_t **ref, int nf)
{
    for (int i = 0; i < nf; i++) { free(g->raster[i]); free(g->valid[i]); free(ref[i]); }
    free(ref);
}

static void truncation_check(const Fix *fx, const Buf *o, uint32_t **ref)
{
    /* Offsets just past each image's block terminator (independent walker). */
    size_t img_ends[16];
    int nimg = 0;
    {
        size_t p = 13;
        const uint8_t *b = o->b;
        if (b[10] & 0x80) p += 3u * (2u << (b[10] & 7));
        while (b[p] != 0x3B) {
            int image = b[p] == 0x2C;
            if (image) {
                uint8_t pk = b[p + 9];
                p += 10;
                if (pk & 0x80) p += 3u * (2u << (pk & 7));
                p++;
            } else {
                p += 2;
            }
            while (b[p]) p += 1u + b[p];
            p++;
            if (image) img_ends[nimg++] = p;
        }
        CHECK(nimg == fx->nf, "truncation walker found %d images", nimg);
    }
    size_t stride = (size_t)fx->W * 4;
    uint32_t *cv = malloc(stride * fx->H);
    uint8_t *saved = malloc(stride * fx->H);
    for (size_t L = 0; L < o->n; L++) {
        struct gif_info gi;
        int st = gif_info(o->b, L, &gi);
        CHECK(st == CG_E_TRUNCATED, "cut %zu: gif_info %d", L, st);
        int expect = 0;
        while (expect < nimg && img_ends[expect] <= L) expect++;
        st = gif_begin(dec, o->b, L, cv, stride, saved);
        if (L < 13 + 3u * (2u << (o->b[10] & 7))) {
            CHECK(st == CG_E_TRUNCATED, "cut %zu: gif_begin %d", L, st);
            struct gif_frame fr;
            CHECK(gif_frame_next(dec, &fr) == CG_E_TRUNCATED, "cut %zu: begin error not sticky", L);
            continue;
        }
        CHECK(st == CG_OK, "cut %zu: gif_begin %d", L, st);
        int got = 0;
        struct gif_frame fr;
        while ((st = gif_frame_next(dec, &fr)) == CG_OK) {
            CHECK(got < nimg && memcmp(cv, ref[got], stride * fx->H) == 0, "cut %zu: frame %d", L, got);
            got++;
        }
        CHECK(st == CG_E_TRUNCATED && got == expect, "cut %zu: status %d after %d frames, expected %d",
              L, st, got, expect);
        CHECK(gif_frame_next(dec, &fr) == CG_E_TRUNCATED, "cut %zu: error not sticky", L);
    }
    free(cv);
    free(saved);
}

static void error_checks(void)
{
    struct gif_info gi;
    struct gif_frame fr;
    uint32_t cv[16];
    uint8_t saved[64];
    /* 2x2, 4-colour global table, one image, min code 2: Clear, 0, then 7
     * while the next free code is 6. */
    uint8_t lzw[] = {'G', 'I', 'F', '8', '9', 'a', 2, 0, 2, 0, 0x81, 0, 0,
                     0, 0, 0, 255, 255, 255, 1, 2, 3, 4, 5, 6,
                     0x2C, 0, 0, 0, 0, 2, 0, 2, 0, 0,
                     2, 2, 0xC4, 0x01, 0, 0x3B};
    CHECK(gif_info(lzw, sizeof lzw, &gi) == CG_OK && gi.frames == 1, "lzw fixture structure");
    CHECK(gif_begin(dec, lzw, sizeof lzw, cv, 8, saved) == CG_OK, "lzw begin");
    CHECK(gif_frame_next(dec, &fr) == CG_E_LZW, "undefined code not CG_E_LZW");
    CHECK(gif_frame_next(dec, &fr) == CG_E_LZW, "CG_E_LZW not sticky");
    /* giflib is not a reference here: its decoder resolves an undefined
     * code leniently through the prefix of the last code instead of
     * rejecting it. */

    uint8_t bad[sizeof lzw];
    memcpy(bad, lzw, sizeof lzw);
    bad[4] = '8';
    CHECK(gif_info(bad, sizeof bad, &gi) == CG_E_FORMAT, "bad signature");
    CHECK(gif_begin(dec, bad, sizeof bad, cv, 8, saved) == CG_E_FORMAT, "bad signature begin");
    memcpy(bad, lzw, sizeof lzw);
    bad[6] = 0;
    CHECK(gif_info(bad, sizeof bad, &gi) == CG_E_FORMAT, "zero width");
    memcpy(bad, lzw, sizeof lzw);
    bad[35] = 1;
    CHECK(gif_info(bad, sizeof bad, &gi) == CG_E_FORMAT, "min code size 1");
    CHECK(gif_begin(dec, bad, sizeof bad, cv, 8, saved) == CG_OK &&
          gif_frame_next(dec, &fr) == CG_E_FORMAT, "min code size 1 frame");
    bad[35] = 9;
    CHECK(gif_info(bad, sizeof bad, &gi) == CG_E_FORMAT, "min code size 9");
    /* No global table and no local table. */
    uint8_t nopal[] = {'G', 'I', 'F', '8', '9', 'a', 1, 0, 1, 0, 0, 0, 0,
                       0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 0x01, 0, 0x3B};
    CHECK(gif_info(nopal, sizeof nopal, &gi) == CG_E_FORMAT, "missing colour table");
    CHECK(gif_begin(dec, nopal, sizeof nopal, cv, 4, saved) == CG_OK &&
          gif_frame_next(dec, &fr) == CG_E_FORMAT, "missing colour table frame");
    /* Unknown block introducer. */
    memcpy(bad, lzw, sizeof lzw);
    bad[25] = 0x2D;
    CHECK(gif_info(bad, sizeof bad, &gi) == CG_E_FORMAT, "unknown block");
    /* Trailer without an image. */
    uint8_t empty[] = {'G', 'I', 'F', '8', '9', 'a', 1, 0, 1, 0, 0, 0, 0, 0x3B};
    CHECK(gif_info(empty, sizeof empty, &gi) == CG_E_FORMAT, "no image");
}

#define F(x, y, w, h, l, i, g, d, t, dl, p) {x, y, w, h, l, i, g, d, t, dl, p, 0, 0}
#define FP(x, y, w, h, l, i, g, d, t, dl, p) {x, y, w, h, l, i, g, d, t, dl, p, 1, 0}
#define FL(x, y, w, h, l, i, g, d, t, dl, p, z) {x, y, w, h, l, i, g, d, t, dl, p, 0, z}

static Fix fixtures[] = {
    {"min2-1x1", 1, 1, 1, 1, 0, 0, 1, {F(0, 0, 1, 1, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"min2-5x3", 5, 3, 2, 1, 0, 0, 1, {F(0, 0, 5, 3, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"min3-17x9", 17, 9, 3, 1, 0, 0, 1, {F(0, 0, 17, 9, 0, 0, 0, 0, -1, 0, P_STRIPES)}},
    {"min4-64x48", 64, 48, 4, 1, 0, 0, 1, {F(0, 0, 64, 48, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"min5-100x1", 100, 1, 5, 1, 0, 0, 1, {F(0, 0, 100, 1, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"min6-1x100", 1, 100, 6, 1, 0, 0, 1, {F(0, 0, 1, 100, 0, 0, 0, 0, -1, 0, P_SMOOTH)}},
    {"min7-257x13", 257, 13, 7, 1, 0, 0, 1, {F(0, 0, 257, 13, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"min8-640x480", 640, 480, 8, 1, 0, 0, 1, {F(0, 0, 640, 480, 0, 0, 0, 0, -1, 0, P_RANDOM)}},
    {"interlace-37x29", 37, 29, 4, 1, 0, 0, 1, {F(0, 0, 37, 29, 0, 1, 0, 0, -1, 0, P_SMOOTH)}},
    {"interlace-heights", 5, 9, 3, 1, LOOP_NETSCAPE, 0, 9,
     {F(0, 0, 5, 1, 0, 1, 1, 1, -1, 1, P_RANDOM), F(0, 0, 5, 2, 0, 1, 1, 1, -1, 1, P_RANDOM),
      F(0, 0, 5, 3, 0, 1, 1, 1, -1, 1, P_RANDOM), F(0, 0, 5, 4, 0, 1, 1, 1, -1, 1, P_RANDOM),
      F(0, 0, 5, 5, 0, 1, 1, 1, -1, 1, P_RANDOM), F(0, 0, 5, 6, 0, 1, 1, 1, -1, 1, P_RANDOM),
      F(0, 0, 5, 7, 0, 1, 1, 1, -1, 1, P_RANDOM), F(0, 0, 5, 8, 0, 1, 1, 1, -1, 1, P_RANDOM),
      F(0, 0, 5, 9, 0, 1, 1, 1, -1, 1, P_RANDOM)}},
    {"local-palettes", 40, 30, 0, 1, 0, 0, 4,
     {F(0, 0, 40, 30, 1, 0, 1, 1, -1, 10, P_RANDOM), F(5, 5, 20, 10, 3, 0, 1, 1, -1, 20, P_SMOOTH),
      F(10, 0, 30, 30, 8, 1, 1, 1, -1, 30, P_RANDOM), F(0, 20, 40, 10, 5, 0, 1, 0, -1, 40, P_STRIPES)}},
    {"transparency", 32, 32, 4, 1, 0, 0, 3,
     {F(0, 0, 32, 32, 0, 0, 1, 0, -1, 5, P_RANDOM), F(4, 4, 24, 24, 0, 0, 1, 0, 3, 5, P_TRANS),
      F(0, 0, 32, 32, 2, 1, 1, 1, 0, 5, P_TRANS)}},
    {"disposal-1", 24, 20, 3, 1, 0, 0, 3,
     {F(0, 0, 24, 20, 0, 0, 1, 1, -1, 7, P_RANDOM), F(3, 2, 10, 10, 0, 0, 1, 1, 2, 7, P_TRANS),
      F(12, 9, 12, 11, 0, 0, 1, 1, -1, 7, P_SMOOTH)}},
    {"disposal-2", 24, 20, 3, 1, 0, 0, 4,
     {F(0, 0, 24, 20, 0, 0, 1, 2, -1, 7, P_RANDOM), F(3, 2, 10, 10, 0, 0, 1, 2, 1, 7, P_TRANS),
      F(12, 9, 12, 11, 0, 1, 1, 2, -1, 7, P_SMOOTH), F(1, 1, 5, 5, 0, 0, 1, 2, -1, 7, P_RANDOM)}},
    {"disposal-3", 24, 20, 3, 1, 0, 0, 5,
     {F(0, 0, 24, 20, 0, 0, 1, 1, -1, 7, P_RANDOM), F(3, 2, 10, 10, 0, 0, 1, 3, 1, 7, P_TRANS),
      F(5, 5, 12, 11, 0, 1, 1, 3, -1, 7, P_SMOOTH), F(1, 1, 22, 5, 0, 0, 1, 1, 4, 7, P_TRANS),
      F(0, 0, 3, 3, 0, 0, 1, 3, -1, 7, P_RANDOM)}},
    {"clipped", 30, 25, 4, 1, 0, 0, 4,
     {F(20, 15, 20, 20, 0, 0, 1, 2, -1, 3, P_RANDOM), F(25, 0, 10, 40, 0, 1, 1, 3, 2, 3, P_TRANS),
      F(0, 20, 50, 9, 0, 0, 1, 2, -1, 3, P_SMOOTH), F(29, 24, 2, 2, 0, 0, 1, 3, -1, 3, P_RANDOM)}},
    {"offscreen", 16, 16, 2, 1, 0, 0, 3,
     {F(0, 0, 16, 16, 0, 0, 1, 1, -1, 2, P_RANDOM), F(16, 0, 8, 8, 0, 0, 1, 2, -1, 2, P_RANDOM),
      F(3, 40, 8, 8, 0, 1, 1, 3, -1, 2, P_RANDOM)}},
    {"mixed-loop0", 40, 30, 4, 1, LOOP_NETSCAPE, 0, 5,
     {F(0, 0, 40, 30, 0, 0, 1, 1, -1, 10, P_SMOOTH), F(5, 4, 20, 13, 3, 1, 1, 2, 5, 10, P_TRANS),
      F(10, 10, 25, 15, 0, 0, 1, 3, 1, 10, P_TRANS), F(0, 0, 9, 30, 6, 1, 1, 1, -1, 10, P_RANDOM),
      F(30, 20, 15, 15, 0, 0, 1, 2, 0, 10, P_TRANS)}},
    {"animexts-loop7", 20, 10, 2, 1, LOOP_ANIMEXTS, 7, 2,
     {F(0, 0, 20, 10, 0, 0, 1, 0, -1, 50, P_RANDOM), F(0, 0, 10, 10, 0, 0, 1, 0, -1, 65535, P_RANDOM)}},
    {"uniform-300x200", 300, 200, 4, 1, 0, 0, 1, {F(0, 0, 300, 200, 0, 0, 0, 0, -1, 0, P_CONST)}},
    {"gif87a", 50, 40, 5, 0, 0, 0, 2,
     {F(0, 0, 50, 40, 0, 0, 0, 0, -1, 0, P_RANDOM), F(10, 10, 20, 20, 2, 1, 0, 0, -1, 0, P_SMOOTH)}},
    {"plaintext-gce", 12, 12, 3, 1, 0, 0, 2,
     {F(0, 0, 12, 12, 0, 0, 1, 1, -1, 4, P_RANDOM), FP(0, 0, 12, 12, 0, 0, 1, 2, 3, 9, P_TRANS)}},
    {"reserved-disposal", 16, 16, 3, 1, 0, 0, 3,
     {F(0, 0, 16, 16, 0, 0, 1, 5, -1, 1, P_RANDOM), F(4, 4, 8, 8, 0, 0, 1, 7, 2, 1, P_TRANS),
      F(2, 2, 4, 4, 0, 0, 1, 4, -1, 1, P_RANDOM)}},
    /* Seeded random animations (filled in by randomize()). */
    {"random-a", 0, 0, 0, 1, LOOP_NETSCAPE, 3, 0, {{0}}},
    {"random-b", 0, 0, 0, 1, LOOP_NONE, 0, 0, {{0}}},
    {"random-c", 0, 0, 0, 1, LOOP_NETSCAPE, 0, 0, {{0}}},
    {"random-d", 0, 0, 0, 1, LOOP_NONE, 0, 0, {{0}}},
    /* First-party LZW streams. */
    {"deferred-clear", 320, 240, 8, 1, 0, 0, 2,
     {FL(0, 0, 320, 240, 0, 0, 0, 0, -1, 0, P_RANDOM, LZ_CUSTOM | LZ_DEFERRED),
      FL(0, 0, 200, 100, 4, 1, 1, 1, 3, 0, P_TRANS, LZ_CUSTOM | LZ_DEFERRED)}},
    {"no-clear-no-eoi", 33, 17, 2, 1, 0, 0, 2,
     {FL(0, 0, 33, 17, 0, 0, 0, 0, -1, 0, P_RANDOM, LZ_CUSTOM | LZ_NO_CLEAR | LZ_NO_EOI),
      FL(3, 3, 20, 9, 0, 1, 1, 0, 1, 0, P_TRANS, LZ_CUSTOM | LZ_NO_CLEAR | LZ_NO_EOI)}},
    {"early-eoi", 30, 20, 4, 1, 0, 0, 2,
     {FL(0, 0, 30, 20, 0, 0, 1, 1, -1, 0, P_RANDOM, LZ_CUSTOM),
      FL(2, 2, 25, 17, 0, 1, 1, 0, -1, 0, P_SMOOTH, LZ_CUSTOM | LZ_EARLY_EOI)}},
};

static void randomize(Fix *fx, uint64_t seed)
{
    rng = seed;
    fx->W = 1 + (int)(rnd() % 120);
    fx->H = 1 + (int)(rnd() % 90);
    fx->gct_bits = (int)(rnd() % 9);              /* 0: no global table */
    fx->nf = 2 + (int)(rnd() % 7);
    for (int i = 0; i < fx->nf; i++) {
        FSpec *f = &fx->f[i];
        f->x = (int)(rnd() % (unsigned)(fx->W + 8));
        f->y = (int)(rnd() % (unsigned)(fx->H + 8));
        f->w = 1 + (int)(rnd() % (unsigned)(fx->W + 4));
        f->h = 1 + (int)(rnd() % (unsigned)(fx->H + 4));
        if (rnd() % 3 == 0) { f->x = 0; f->y = 0; }
        f->lct_bits = (!fx->gct_bits || rnd() % 3 == 0) ? 1 + (int)(rnd() % 8) : 0;
        f->interlace = (int)(rnd() & 1);
        f->gce = rnd() % 5 != 0;
        f->disp = (int)(rnd() % 4);
        int bits = f->lct_bits ? f->lct_bits : fx->gct_bits;
        f->trans = rnd() & 1 ? (int)(rnd() % (1u << bits)) : -1;
        f->delay = (int)(rnd() % 200);
        f->pattern = (int)(rnd() % 5);
    }
}

int main(void)
{
    int n = (int)(sizeof fixtures / sizeof fixtures[0]);
    uint64_t seeds[4] = {0x1234567u, 0xC0FFEEu, 0xBADC0DEu, 0x5EED5EEDu};
    int r = 0;
    for (int i = 0; i < n; i++)
        if (!strncmp(fixtures[i].name, "random-", 7)) randomize(&fixtures[i], seeds[r++]);
    for (int i = 0; i < n; i++) {
        const Fix *fx = &fixtures[i];
        Buf o = {0};
        Gen g = gen_fixture(fx, &o);
        CHECK(o.n > 6 && o.b[4] == (fx->gif89 ? '9' : '7'), "%s: header version", fx->name);
        giflib_check(fx, &g, &o);
        uint32_t **ref = compose(fx, &g);
        asm_check(fx, &o, ref);
        if (!strcmp(fx->name, "mixed-loop0")) truncation_check(fx, &o, ref);
        free_gen(&g, ref, fx->nf);
        free(o.b);
    }
    error_checks();
    printf("gif_test: %d fixtures byte-exact, truncation and error cases ok\n", n);
    return 0;
}

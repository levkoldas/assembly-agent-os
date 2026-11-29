/* paragraph_test.c - host verification of lib/text/paragraph.asm (step C2).
 *
 * An independent C model lays out 300 generated paragraphs (Latin with
 * kerning, ligatures and combining marks, Arabic, Hebrew with points,
 * mixed bidi, CJK, Devanagari, digits, soft hyphens, tabs, long words,
 * LF/CRLF/LS breaks, variation selectors, multi-kilobyte single-run text)
 * at 3 widths each, with random style runs over a 12-slot face table built
 * from the repository faces (Inter, IBM Plex Serif, Victor Mono, Noto Sans
 * Arabic, some slots absent), and compares every line, glyph and caret box.
 *
 * Reference equipment (host only): bidi levels from ICU ubidi (UAX #9) per
 * paragraph separator, Bidi_Class from ICU u_charDirection, scripts from
 * HarfBuzz's Unicode functions with the documented inheritance, cmap
 * coverage from hb_font_get_nominal_glyph, and every item shaped by hb_shape
 * through hb_buffer_add_utf8 with item_offset/item_length (so HarfBuzz sees
 * its own pre/post context).  Line-break opportunities come from the
 * repository's UAX #14 tables (linebreak_scan, verified by linebreak-test
 * against LineBreakTest.txt), grapheme clusters and GCB/East_Asian_Width
 * from the repository's UAX #29/#11 tables (grapheme-test); no ICU break
 * iterator.  The greedy breaker, per-line L1, segment L2 reordering, line
 * metrics, alignment and caret boxes are written here in C.  Positions are
 * computed in double precision from HarfBuzz font units; the fit decision
 * uses the contract's 16.16 per-glyph rounding (a discrete decision must
 * not depend on 1-ulp differences).
 *
 * Acceptance: identical line breaks, glyph ids, faces, clusters, flags and
 * box byte ranges; glyph x/y/advance, box edges and line geometry within
 * 1/64 px; para_caret -> para_hit -> para_caret reproduces the same x and
 * line for every caret stop and both affinities (and the same byte on
 * unidirectional lines); the LAYOUT is position independent; budget and
 * argument errors are reported.
 */
#define _DEFAULT_SOURCE
#include <hb.h>
#include <hb-ot.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unicode/ubidi.h>
#include <unicode/uchar.h>

/* ---- contract mirrored from lib/text/paragraph.inc ---------------------- */
enum {
    FACE_SLOTS = 12, FACE_COZETTE = 255,
    PARA_OK = 0, PARA_E_BUDGET = 1, PARA_E_SHAPE = 2, PARA_E_ARG = 3,
    PARA_DOWNSTREAM = 0, PARA_UPSTREAM = 1,
    PARA_GF_BITMAP = 1, PARA_GF_RTL = 2,
    FONT_RECSIZE = 288, SHAPE_MAX_BYTES = 4096,
};
typedef struct { uint32_t end; uint8_t face, pad[3]; uint32_t size, argb, flags; } prun;
typedef struct {
    const char *text; uint32_t len, nruns; const prun *runs; void *const *faces;
    int32_t width; uint32_t align, dir, bm_adv, bm_asc, bm_desc;
    void *layout; uint32_t layout_cap, pad;
} para_in;
typedef struct {
    uint32_t bytes, text_len, nlines, nglyphs, nboxes, nruns, lines, glyphs, boxes, runs;
    int32_t width, height;
} lay_hdr;
typedef struct {
    uint32_t start, end, next, glyph, nglyphs, box, nboxes;
    int32_t top, height, baseline, x, width; uint32_t level;
} lay_line;
typedef struct { uint32_t gid, cluster; int32_t x, y, adv; uint8_t face, flags; uint16_t run; } lay_glyph;
typedef struct { uint32_t start, end; int32_t x0, x1; uint32_t level; } lay_box;
_Static_assert(sizeof(prun) == 20, "PARA_RUN_BYTES");
_Static_assert(sizeof(para_in) == 72, "PARA_IN_BYTES");
_Static_assert(sizeof(lay_hdr) == 48, "PARA_LAYOUT_HDR");
_Static_assert(sizeof(lay_line) == 52, "PARA_LINE_BYTES");
_Static_assert(sizeof(lay_glyph) == 24, "PARA_GLYPH_BYTES");
_Static_assert(sizeof(lay_box) == 20, "PARA_BOX_BYTES");
typedef struct { uint64_t a, b; } pair;

int para_layout(const para_in *in, void *work, uint64_t bytes);
uint64_t para_work_bytes(uint64_t len);
uint64_t para_layout_bytes(uint64_t len, uint64_t nruns);
pair para_hit(const void *layout, int32_t x, int32_t y);
pair para_caret(const void *layout, uint32_t byte, uint32_t affinity);

int font_init(const void *data, size_t size, void *face);
/* shaper repertoire oracle (shape.inc): SHAPE_EUNSUPPORTED marks an item the
 * first-party shaper declines (complex-script shapers, variation
 * selectors); the paragraph contract lays such items out in Cozette. */
typedef struct { const char *text; uint32_t len, start, end, dir, script, pad; } shape_item_rec;
int shape_item(void *work, void *face, const shape_item_rec *item, void *out, uint64_t cap);
uint64_t shape_work_bytes(void);
int unicode_script(uint32_t cp);
enum { SHAPE_EUNSUPPORTED = -6, SCRIPT_COMMON = 26, SCRIPT_INHERITED = 59 };
/* repository Unicode tables used as reference data */
typedef struct {
    const uint32_t *cp; uint32_t count, res; uint8_t *breaks; uint8_t *work; uint32_t cap, status;
} lbx_ctx;
long linebreak_scan(lbx_ctx *ctx);
int unicode_east_asian_wide(uint32_t cp);
int grapheme_gcb(uint32_t cp);
int grapheme_state_init(void *state);
long grapheme_next(const char *utf8, uint64_t len, uint64_t start, void *state);
enum { GCB_EXTEND = 4, GCB_ZWJ = 5 };

static int failures, checks;
static long st_lines, st_glyphs, st_rtl, st_bitmap, st_split, st_unsupported, st_wrapped;
#define FAIL(...) do { if (failures < 40) { fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } failures++; } while (0)

/* ---- faces -------------------------------------------------------------- */
enum { NFONT = 4 };
static const char *const font_path[NFONT] = {
    "assets/fonts/inter-ui.otf", "assets/fonts/ibm-plex-serif-regular.otf",
    "assets/fonts/victor-mono-console.otf", "assets/fonts/noto-sans-arabic.ttf",
};
/* FACE_ID = family * 4 + style: SANS 0..3, SERIF 4..7, MONO 8..11 */
static const int slot_font[FACE_SLOTS] = { 0, 0, -1, -1, 1, 3, 3, 1, 2, -1, 2, -1 };
static unsigned char font_rec[NFONT][FONT_RECSIZE] __attribute__((aligned(16)));
static void *face_table[FACE_SLOTS];
static hb_font_t *hbf[NFONT];
static int upem[NFONT], hh_asc[NFONT], hh_desc[NFONT], hh_gap[NFONT];

#define BM_ADV (6 * 64)
#define BM_ASC (10 * 64)
#define BM_DESC (3 * 64)

static unsigned char *load(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *d = malloc((size_t)n);
    if (fread(d, 1, (size_t)n, f) != (size_t)n) { fprintf(stderr, "read %s\n", path); exit(1); }
    fclose(f);
    *size = (size_t)n;
    return d;
}

static int be16(const unsigned char *p) { return (int16_t)(p[0] << 8 | p[1]); }

static void load_faces(void)
{
    for (int i = 0; i < NFONT; i++) {
        size_t size;
        unsigned char *data = load(font_path[i], &size);
        if (font_init(data, size, font_rec[i])) { fprintf(stderr, "font_init %s\n", font_path[i]); exit(1); }
        hb_blob_t *blob = hb_blob_create((const char *)data, (unsigned)size, HB_MEMORY_MODE_READONLY, NULL, NULL);
        hb_face_t *hface = hb_face_create(blob, 0);
        hbf[i] = hb_font_create(hface);
        upem[i] = (int)hb_face_get_upem(hface);
        hb_blob_t *hhea = hb_face_reference_table(hface, HB_TAG('h', 'h', 'e', 'a'));
        unsigned hl;
        const unsigned char *h = (const unsigned char *)hb_blob_get_data(hhea, &hl);
        if (hl < 36) { fprintf(stderr, "hhea %s\n", font_path[i]); exit(1); }
        hh_asc[i] = be16(h + 4);
        hh_desc[i] = be16(h + 6);
        hh_gap[i] = be16(h + 8);
        hb_blob_destroy(hhea);
        hb_face_destroy(hface);
        hb_blob_destroy(blob);
    }
    for (int s = 0; s < FACE_SLOTS; s++) face_table[s] = slot_font[s] >= 0 ? font_rec[slot_font[s]] : NULL;
}

/* ---- reference model ---------------------------------------------------- */

static size_t decode(const unsigned char *s, size_t n, uint32_t *cp, uint32_t *off)
{
    size_t i = 0, k = 0;
    while (i < n) {
        unsigned b = s[i], need = 0, lo = 0x80, hi = 0xBF;
        uint32_t v = b;
        off[k] = (uint32_t)i;
        if (b < 0x80) { cp[k++] = b; i++; continue; }
        if (b >= 0xC2 && b <= 0xDF) { need = 1; v = b & 0x1F; }
        else if (b >= 0xE0 && b <= 0xEF) { need = 2; v = b & 0x0F; if (b == 0xE0) lo = 0xA0; if (b == 0xED) hi = 0x9F; }
        else if (b >= 0xF0 && b <= 0xF4) { need = 3; v = b & 0x07; if (b == 0xF0) lo = 0x90; if (b == 0xF4) hi = 0x8F; }
        else { cp[k++] = 0xFFFD; i++; continue; }
        size_t j = i + 1;
        unsigned got = 0;
        while (got < need && j < n && s[j] >= lo && s[j] <= hi) {
            v = (v << 6) | (s[j] & 0x3F);
            j++; got++; lo = 0x80; hi = 0xBF;
        }
        cp[k++] = got == need ? v : 0xFFFD;
        i = j;
    }
    off[k] = (uint32_t)n;
    return k;
}

static int ignorable(uint32_t c)
{
    if (c == 0xAD || c == 0x34F || c == 0x61C) return 1;
    if (c >= 0x17B4 && c <= 0x17B5) return 1;
    if (c >= 0x180B && c <= 0x180F) return 1;
    if ((c >= 0x200B && c <= 0x200F) || (c >= 0x202A && c <= 0x202E) || (c >= 0x2060 && c <= 0x206F)) return 1;
    if ((c >= 0xFE00 && c <= 0xFE0F) || c == 0xFEFF || (c >= 0xFFF0 && c <= 0xFFF8)) return 1;
    if (c >= 0x1D173 && c <= 0x1D17A) return 1;
    return c >= 0xE0000 && c <= 0xE0FFF;
}

static int mandatory(uint32_t c)
{
    return (c >= 0x0A && c <= 0x0D) || c == 0x85 || c == 0x2028 || c == 0x2029;
}

enum { F_CB = 1, F_BAD = 2, F_MAND = 4, F_HANG = 8, F_ISO = 16, F_PSEP = 32, F_GSTART = 64 };

typedef struct { uint32_t gid, cs; int64_t adv16; double adv, xoff, yoff; int face, bmp, run; } rglyph;
typedef struct { uint32_t start, end; int level, run, face; hb_script_t script; uint32_t g0, gn; } ritem;
typedef struct {
    uint32_t start, end, next, nglyphs, nboxes, level;
    double top, height, baseline, x, width;
    lay_glyph *g; double *gx, *gy, *gadv;
    lay_box *b; double *bx0, *bx1;
} rline;

#define MAXN 16384
static uint32_t R_cp[MAXN + 1], R_off[MAXN + 1], R_runix[MAXN], R_itemix[MAXN], R_gof[MAXN + 1], R_hs[MAXN + 1];
static uint8_t R_level[MAXN], R_plevel[MAXN], R_flag[MAXN], R_face[MAXN], R_brk[MAXN + 1], R_lbw[2 * MAXN];
static hb_script_t R_script[MAXN];
static int R_sid[MAXN];
static void *shape_work;
static unsigned char shape_out[8192 * 24];
static int64_t R_pre[MAXN + 1];
static ritem R_items[MAXN];
static rglyph R_g[2 * MAXN + 256];
static uint32_t R_lines[MAXN + 2];
static uint32_t R_ng, R_nitems, R_nlines;
static rline R_line[MAXN + 2];
static lay_glyph RL_g[2 * MAXN + 256];
static double RL_gx[2 * MAXN + 256], RL_gy[2 * MAXN + 256], RL_gadv[2 * MAXN + 256];
static lay_box RL_b[MAXN];
static double RL_bx0[MAXN], RL_bx1[MAXN];

static int64_t scale16(int v, uint32_t size, int up)
{
    int64_t p = (int64_t)v * size, h = up / 2;
    return p >= 0 ? (p + h) / up : -((-p + h) / up);
}

static void chain(int id, int out[3])
{
    int fam = id >> 2, style = id & 3, k = 1;
    out[0] = id;
    for (int f = 0; f < 3; f++) if (f != fam) out[k++] = f * 4 + style;
}

static int covers(int slot, uint32_t cp)
{
    hb_codepoint_t g;
    return hb_font_get_nominal_glyph(hbf[slot_font[slot]], cp, &g) && g != 0;
}

static int resolve_face(int id, uint32_t a, uint32_t b)
{
    int c[3];
    chain(id, c);
    for (int k = 0; k < 3; k++) {
        if (slot_font[c[k]] < 0) continue;
        int ok = 1;
        for (uint32_t x = a; x < b && ok; x++) if (!ignorable(R_cp[x]) && !covers(c[k], R_cp[x])) ok = 0;
        if (ok) return c[k];
    }
    uint32_t x = a;
    while (x < b && ignorable(R_cp[x])) x++;
    if (x == b) return FACE_COZETTE;
    for (int k = 0; k < 3; k++) if (slot_font[c[k]] >= 0 && covers(c[k], R_cp[x])) return c[k];
    return FACE_COZETTE;
}

static int first_face(int id)
{
    int c[3];
    chain(id, c);
    for (int k = 0; k < 3; k++) if (slot_font[c[k]] >= 0) return c[k];
    return FACE_COZETTE;
}

static void bitmap_item(ritem *it)
{
    uint32_t cs = it->start;
    for (uint32_t x = it->start; x < it->end; x++) {
        if (R_flag[x] & F_GSTART) cs = x;
        uint32_t c = R_cp[x];
        int64_t adv = 0;
        int gcb = grapheme_gcb(c);
        if (!ignorable(c) && gcb != GCB_EXTEND && gcb != GCB_ZWJ)
            adv = (int64_t)BM_ADV << 10 << (unicode_east_asian_wide(c) ? 1 : 0);
        R_g[R_ng++] = (rglyph){ c, cs, adv, adv / 65536.0, 0, 0, FACE_COZETTE, 1, it->run };
        R_flag[cs] |= F_CB;
    }
}

static int fit_width(uint32_t s, uint32_t p, int64_t *w)
{
    uint32_t h = R_hs[p] < s ? s : R_hs[p];
    *w = R_pre[h] - R_pre[s];
    return 0;
}

/* returns line count; fills R_line from text, runs, width, align, dir */
static int reference(const char *text, uint32_t len, const prun *runs, uint32_t nruns, int32_t width,
                     int align, int dir)
{
    uint32_t n = (uint32_t)decode((const unsigned char *)text, len, R_cp, R_off);
    R_cp[n] = 0;
    /* flags */
    for (uint32_t i = 0; i < n; i++) {
        uint32_t c = R_cp[i];
        uint8_t f = 0;
        if (c == 0xFFFD && !(R_off[i + 1] - R_off[i] == 3 && (unsigned char)text[R_off[i]] == 0xEF &&
                             (unsigned char)text[R_off[i] + 1] == 0xBF && (unsigned char)text[R_off[i] + 2] == 0xBD))
            f |= F_BAD;
        if (mandatory(c)) f |= F_MAND | F_HANG | F_CB;
        UCharDirection d = u_charDirection((UChar32)c);
        if (d == U_WHITE_SPACE_NEUTRAL) f |= F_HANG;
        else if (d == U_BLOCK_SEPARATOR) f |= F_PSEP;
        else if (d == U_LEFT_TO_RIGHT_ISOLATE || d == U_RIGHT_TO_LEFT_ISOLATE || d == U_FIRST_STRONG_ISOLATE ||
                 d == U_POP_DIRECTIONAL_ISOLATE) f |= F_ISO;
        R_flag[i] = f;
    }
    /* bidi per paragraph (ICU) */
    static UChar u16[2 * MAXN];
    static int32_t u16of[MAXN];
    for (uint32_t a = 0; a < n;) {
        uint32_t b = a;
        while (b < n) {
            uint8_t f = R_flag[b++];
            if (f & F_PSEP) {
                if (R_cp[b - 1] == 0x0D && b < n && R_cp[b] == 0x0A) b++;
                break;
            }
        }
        int32_t m = 0;
        for (uint32_t i = a; i < b; i++) {
            u16of[i - a] = m;
            if (R_cp[i] >= 0x10000) { u16[m++] = (UChar)(0xD7C0 + (R_cp[i] >> 10)); u16[m++] = (UChar)(0xDC00 | (R_cp[i] & 0x3FF)); }
            else u16[m++] = (UChar)R_cp[i];
        }
        UErrorCode err = U_ZERO_ERROR;
        UBiDi *bidi = ubidi_open();
        ubidi_setPara(bidi, u16, m, dir == 0 ? UBIDI_DEFAULT_LTR : dir == 2 ? 1 : 0, NULL, &err);
        if (U_FAILURE(err)) { FAIL("ubidi_setPara"); ubidi_close(bidi); return -1; }
        int pl = ubidi_getParaLevel(bidi);
        for (uint32_t i = a; i < b; i++) { R_level[i] = ubidi_getLevelAt(bidi, u16of[i - a]); R_plevel[i] = (uint8_t)pl; }
        ubidi_close(bidi);
        for (uint32_t i = a; i < b; i++) {
            if (!ignorable(R_cp[i])) continue;
            if (i > a) R_level[i] = R_level[i - 1];
            else {
                uint32_t j = a + 1;
                while (j < b && ignorable(R_cp[j])) j++;
                if (j < b) for (uint32_t k = a; k < j; k++) R_level[k] = R_level[j];
            }
        }
        a = b;
    }
    /* scripts */
    hb_unicode_funcs_t *uf = hb_unicode_funcs_get_default();
    hb_script_t cur = HB_SCRIPT_INVALID;
    for (uint32_t i = 0; i < n; i++) {
        hb_script_t s = hb_unicode_script(uf, R_cp[i]);
        if (s != HB_SCRIPT_COMMON && s != HB_SCRIPT_INHERITED) cur = s;
        R_script[i] = cur;
    }
    hb_script_t first = HB_SCRIPT_COMMON;
    for (uint32_t i = 0; i < n; i++) if (R_script[i] != HB_SCRIPT_INVALID) { first = R_script[i]; break; }
    for (uint32_t i = 0; i < n && R_script[i] == HB_SCRIPT_INVALID; i++) R_script[i] = first;
    {
        int c = -1, f = SCRIPT_COMMON;
        for (uint32_t i = 0; i < n; i++) {
            int sid = unicode_script(R_cp[i]);
            if (sid != SCRIPT_COMMON && sid != SCRIPT_INHERITED) c = sid;
            R_sid[i] = c;
        }
        for (uint32_t i = 0; i < n; i++) if (R_sid[i] >= 0) { f = R_sid[i]; break; }
        for (uint32_t i = 0; i < n && R_sid[i] < 0; i++) R_sid[i] = f;
    }
    /* runs, clusters, faces */
    for (uint32_t i = 0, r = 0; i < n; i++) {
        while (R_off[i] >= runs[r].end) r++;
        R_runix[i] = r;
    }
    for (uint32_t i = 0; i < n;) {
        if (R_flag[i] & F_BAD) {
            R_flag[i] |= F_GSTART;
            R_face[i] = (uint8_t)resolve_face(runs[R_runix[i]].face, i, i + 1);
            i++;
            continue;
        }
        uint32_t j = i;
        while (j < n && !(R_flag[j] & F_BAD)) j++;
        unsigned char st[24];
        grapheme_state_init(st);
        for (uint32_t k = i; k < j;) {
            long e = grapheme_next(text, R_off[j], R_off[k], st);
            if (e < 0) { FAIL("grapheme_next"); return -1; }
            uint32_t k2 = k + 1;
            while (k2 < j && R_off[k2] < (uint32_t)e) k2++;
            R_flag[k] |= F_GSTART;
            int f = resolve_face(runs[R_runix[k]].face, k, k2);
            for (uint32_t x = k; x < k2; x++) { R_runix[x] = R_runix[k]; R_face[x] = (uint8_t)f; }
            k = k2;
        }
        i = j;
    }
    /* UAX #14 opportunities */
    lbx_ctx lb = { R_cp, n, 0, R_brk, R_lbw, 2 * n, 0 };
    if (linebreak_scan(&lb) < 0) { FAIL("linebreak_scan"); return -1; }
    /* items */
    R_nitems = 0;
    for (uint32_t i = 0; i < n;) {
        if (R_flag[i] & F_MAND) { R_itemix[i] = UINT32_MAX; i++; continue; }
        uint32_t a = i, j = i + 1, lastg = a;
        while (j < n) {
            if (R_flag[j] & F_MAND) break;
            if (R_level[j] != R_level[a] || R_script[j] != R_script[a] || R_runix[j] != R_runix[a] || R_face[j] != R_face[a]) break;
            if (R_off[j + 1] - R_off[a] > SHAPE_MAX_BYTES - 40) {
                if (!(R_flag[j] & F_GSTART) && lastg != a) j = lastg;
                break;
            }
            if (R_flag[j] & F_GSTART) lastg = j;
            j++;
        }
        R_items[R_nitems] = (ritem){ a, j, R_level[a], (int)R_runix[a], R_face[a], R_script[a], 0, 0 };
        for (uint32_t x = a; x < j; x++) R_itemix[x] = R_nitems;
        R_nitems++;
        i = j;
    }
    /* shaping */
    R_ng = 0;
    hb_buffer_t *buf = hb_buffer_create();
    for (uint32_t t = 0; t < R_nitems; t++) {
        ritem *it = &R_items[t];
        it->g0 = R_ng;
        R_flag[it->start] |= F_CB;
        int unsupported = 0;
        if (it->face != FACE_COZETTE) {
            uint32_t wa = it->start > 5 ? it->start - 5 : 0, wb = it->end + 5 < n ? it->end + 5 : n;
            shape_item_rec si = { text + R_off[wa], R_off[wb] - R_off[wa], R_off[it->start] - R_off[wa],
                                  R_off[it->end] - R_off[wa], (uint32_t)(it->level & 1), (uint32_t)R_sid[it->start], 0 };
            unsupported = shape_item(shape_work, face_table[it->face], &si, shape_out, 8192) == SHAPE_EUNSUPPORTED;
        }
        st_unsupported += unsupported;
        if (t && R_items[t - 1].end == it->start && R_items[t - 1].level == it->level &&
            R_items[t - 1].run == it->run && R_items[t - 1].face == it->face && R_items[t - 1].script == it->script)
            st_split++;
        if (it->face == FACE_COZETTE || unsupported) {
            it->face = FACE_COZETTE;
            bitmap_item(it);
        } else {
            int fi = slot_font[it->face];
            uint32_t size = runs[it->run].size;
            double sc = size / 65536.0 / upem[fi];
            hb_buffer_clear_contents(buf);
            hb_buffer_add_utf8(buf, text, (int)len, R_off[it->start], (int)(R_off[it->end] - R_off[it->start]));
            hb_buffer_set_direction(buf, (it->level & 1) ? HB_DIRECTION_RTL : HB_DIRECTION_LTR);
            hb_buffer_set_script(buf, it->script);
            hb_shape(hbf[fi], buf, NULL, 0);
            unsigned gl;
            hb_glyph_info_t *gi = hb_buffer_get_glyph_infos(buf, &gl);
            hb_glyph_position_t *gp = hb_buffer_get_glyph_positions(buf, &gl);
            uint32_t j = it->start;
            for (unsigned k = 0; k < gl; k++) {
                unsigned g = (it->level & 1) ? gl - 1 - k : k;
                while (j + 1 < it->end && R_off[j + 1] <= gi[g].cluster) j++;
                R_g[R_ng++] = (rglyph){ gi[g].codepoint, j, scale16(gp[g].x_advance, size, upem[fi]),
                                        gp[g].x_advance * sc, gp[g].x_offset * sc, gp[g].y_offset * sc,
                                        it->face, 0, it->run };
                R_flag[j] |= F_CB;
            }
            if (gl && R_g[it->g0].cs != it->start) {
                uint32_t c = R_g[it->g0].cs;
                R_flag[c] &= (uint8_t)~F_CB;
                for (uint32_t g = it->g0; g < R_ng && R_g[g].cs == c; g++) R_g[g].cs = it->start;
            }
        }
        it->gn = R_ng - it->g0;
    }
    hb_buffer_destroy(buf);
    /* prefix sums */
    {
        uint32_t g = 0;
        int64_t acc = 0;
        for (uint32_t i = 0; i <= n; i++) {
            R_gof[i] = g;
            R_pre[i] = acc;
            if (i == n) break;
            while (g < R_ng && R_g[g].cs == i) acc += R_g[g++].adv16;
        }
    }
    R_hs[0] = 0;
    for (uint32_t p = 1; p <= n; p++) R_hs[p] = (R_flag[p - 1] & F_HANG) ? R_hs[p - 1] : p;
    /* greedy breaking */
    int64_t W16 = (int64_t)width << 10;
    R_nlines = 0;
    uint32_t s = 0;
    int64_t last = -1;
    if (n) {
        for (uint32_t p = 1; p <= n;) {
            if (p < n && (!R_brk[p] || !(R_flag[p] & F_CB))) { p++; continue; }
            int64_t w;
            fit_width(s, p, &w);
            int fits = w <= W16;
            if (!fits && last >= 0) { R_lines[R_nlines++] = s; s = (uint32_t)last; last = -1; continue; }
            if (!fits) {
                int64_t q = -1;
                for (uint32_t r = s + 1; r < p; r++) {
                    if (!(R_flag[r] & F_CB)) continue;
                    fit_width(s, r, &w);
                    if (w > W16) break;
                    q = r;
                }
                if (q < 0) for (uint32_t r = s + 1; r < p; r++) if (R_flag[r] & F_CB) { q = r; break; }
                if (q >= 0) { R_lines[R_nlines++] = s; s = (uint32_t)q; continue; }
            }
            if (R_flag[p - 1] & F_MAND) { R_lines[R_nlines++] = s; s = p; last = -1; }
            else last = p;
            p++;
        }
    }
    if (n == 0 || s < n || (R_flag[n - 1] & F_MAND)) R_lines[R_nlines++] = s;
    R_lines[R_nlines] = n;
    /* lines */
    uint32_t gout = 0, bout = 0;
    double top = 0;
    static uint32_t seg_s[MAXN + 1], seg_e[MAXN + 1], order[MAXN + 1];
    static int seg_l[MAXN + 1], seg_it[MAXN + 1];
    for (uint32_t k = 0; k < R_nlines; k++) {
        rline *L = &R_line[k];
        uint32_t ls = R_lines[k], le = R_lines[k + 1], ce = le;
        while (ce > ls && (R_flag[ce - 1] & F_MAND)) ce--;
        int plev;
        if (ls < n) plev = R_plevel[ls];
        else if (n && !(R_flag[n - 1] & F_PSEP)) plev = R_plevel[n - 1];
        else plev = dir == 2;
        for (uint32_t t = ce; t > ls && (R_flag[t - 1] & (F_HANG | F_ISO)); t--) R_level[t - 1] = (uint8_t)plev;
        int nseg = 0;
        for (uint32_t i = ls; i < ce;) {
            uint32_t j = i + 1;
            while (j < ce && (!(R_flag[j] & F_CB) || (R_level[j] == R_level[i] && R_itemix[j] == R_itemix[i]))) j++;
            seg_s[nseg] = i; seg_e[nseg] = j; seg_l[nseg] = R_level[i]; seg_it[nseg] = (int)R_itemix[i];
            order[nseg] = (uint32_t)nseg;
            nseg++;
            i = j;
        }
        int maxl = 0, minodd = 255;
        for (int g = 0; g < nseg; g++) {
            if (seg_l[g] > maxl) maxl = seg_l[g];
            if ((seg_l[g] & 1) && seg_l[g] < minodd) minodd = seg_l[g];
        }
        for (int l = maxl; l >= minodd; l--)
            for (int r = 0; r < nseg;) {
                if (seg_l[order[r]] < l) { r++; continue; }
                int e = r;
                while (e < nseg && seg_l[order[e]] >= l) e++;
                for (int a = r, b = e - 1; a < b; a++, b--) { uint32_t t2 = order[a]; order[a] = order[b]; order[b] = t2; }
                r = e;
            }
        /* metrics */
        double A = 0, D = 0;
        int nm = nseg ? nseg : 1;
        for (int g = 0; g < nm; g++) {
            int face, run;
            if (nseg) { face = R_items[seg_it[g]].face; run = R_items[seg_it[g]].run; }
            else { run = ls < n ? (int)R_runix[ls] : (int)nruns - 1; face = first_face(runs[run].face); }
            double a, d;
            if (face == FACE_COZETTE) { a = BM_ASC / 64.0; d = BM_DESC / 64.0; }
            else {
                int fi = slot_font[face];
                double sc = runs[run].size / 65536.0 / upem[fi];
                double gap = hh_gap[fi] > 0 ? hh_gap[fi] : 0;
                a = (hh_asc[fi] + gap / 2) * sc;
                d = (-hh_desc[fi] + gap / 2) * sc;
            }
            if (a > A) A = a;
            if (d > D) D = d;
        }
        /* widths, alignment (positions in double) */
        double all = 0, hang = 0;
        uint32_t h = R_hs[ce] < ls ? ls : R_hs[ce];
        for (uint32_t g = R_gof[ls]; g < R_gof[ce]; g++) { all += R_g[g].adv; if (g >= R_gof[h]) hang += R_g[g].adv; }
        double cw = all - hang, wpx = width / 64.0, left = 0;
        if (align == 2) left = wpx - cw;
        if (align == 1) left = (wpx - cw) / 2;
        double pen = left - ((plev & 1) ? hang : 0);
        L->start = R_off[ls]; L->end = R_off[ce]; L->next = R_off[le];
        L->top = top; L->baseline = top + A; L->height = A + D; L->x = pen; L->width = cw; L->level = (uint32_t)plev;
        L->g = &RL_g[gout]; L->gx = &RL_gx[gout]; L->gy = &RL_gy[gout]; L->gadv = &RL_gadv[gout];
        L->b = &RL_b[bout]; L->bx0 = &RL_bx0[bout]; L->bx1 = &RL_bx1[bout];
        uint32_t g0 = gout, b0 = bout;
        for (int v = 0; v < nseg; v++) {
            int sg = (int)order[v], odd = seg_l[sg] & 1;
            uint32_t ga = R_gof[seg_s[sg]], gb = R_gof[seg_e[sg]];
            int64_t curcs = -1;
            for (uint32_t q = 0; q < gb - ga; q++) {
                rglyph *G = &R_g[odd ? gb - 1 - q : ga + q];
                if ((int64_t)G->cs != curcs) {
                    if (curcs >= 0) RL_bx1[bout - 1] = pen;
                    curcs = G->cs;
                    uint32_t ne = G->cs + 1;
                    while (ne < seg_e[sg] && !(R_flag[ne] & F_CB)) ne++;
                    RL_b[bout] = (lay_box){ R_off[G->cs], R_off[ne], 0, 0, (uint32_t)seg_l[sg] };
                    RL_bx0[bout] = pen;
                    bout++;
                }
                RL_g[gout] = (lay_glyph){ G->gid, R_off[G->cs], 0, 0, 0, (uint8_t)G->face,
                                          (uint8_t)(G->bmp | (odd ? PARA_GF_RTL : 0)), (uint16_t)G->run };
                RL_gx[gout] = pen + G->xoff;
                RL_gy[gout] = top + A - G->yoff;
                RL_gadv[gout] = G->adv;
                gout++;
                pen += G->adv;
            }
            if (curcs >= 0) RL_bx1[bout - 1] = pen;
        }
        L->nglyphs = gout - g0;
        L->nboxes = bout - b0;
        top += A + D;
    }
    return (int)R_nlines;
}

/* ---- comparison --------------------------------------------------------- */

static int near(int32_t got, double want) { return llabs((long long)got - (long long)floor(want * 64 + 0.5)) <= 1; }

static void *work;
static size_t work_bytes;
static unsigned char *layout;
static size_t layout_cap;

static void describe(const char *text, uint32_t len)
{
    fprintf(stderr, "  text (%u bytes): \"", len);
    for (uint32_t i = 0; i < len && i < 400; i++) {
        unsigned char c = (unsigned char)text[i];
        if (c >= 0x20 && c < 0x7F) fputc(c, stderr); else fprintf(stderr, "\\x%02X", c);
    }
    fprintf(stderr, "\"\n");
}

static void check_caret(const unsigned char *L, const char *what)
{
    const lay_hdr *H = (const lay_hdr *)L;
    const lay_line *ln = (const lay_line *)(L + H->lines);
    const lay_box *bx = (const lay_box *)(L + H->boxes);
    for (uint32_t k = 0; k < H->nlines; k++) {
        int unidir = ln[k].level == 0;
        for (uint32_t b = 0; b < ln[k].nboxes; b++) {
            const lay_box *B = &bx[ln[k].box + b];
            if (B->level != 0 || B->x0 == B->x1) unidir = 0;
        }
        uint32_t stops[2 * 4096 + 1], ns = 0;
        for (uint32_t b = 0; b < ln[k].nboxes && ns < 8192; b++) {
            stops[ns++] = bx[ln[k].box + b].start;
            stops[ns++] = bx[ln[k].box + b].end;
        }
        stops[ns++] = ln[k].end;
        for (uint32_t i = 0; i < ns; i++)
            for (uint32_t aff = 0; aff < 2; aff++) {
                checks++;
                pair c1 = para_caret(L, stops[i], aff);
                int32_t x = (int32_t)c1.a;
                uint32_t line = (uint32_t)c1.b;
                if (line >= H->nlines) { FAIL("%s: caret line %u out of range", what, line); return; }
                int32_t y = ln[line].top + ln[line].height / 2;
                pair h = para_hit(L, x, y);
                pair c2 = para_caret(L, (uint32_t)h.a, (uint32_t)h.b);
                if ((int32_t)c2.a != x || (uint32_t)c2.b != line) {
                    FAIL("%s: caret(%u,%u)=(%d,%u) hit=(%u,%u) caret=(%d,%u)", what, stops[i], aff, x, line,
                         (uint32_t)h.a, (uint32_t)h.b, (int32_t)c2.a, (uint32_t)c2.b);
                    return;
                }
                if (unidir && line == k && (uint32_t)h.a != stops[i]) {
                    FAIL("%s: LTR line %u caret stop %u hit back as %u", what, k, stops[i], (uint32_t)h.a);
                    return;
                }
            }
    }
}

static void compare(const char *text, uint32_t len, const prun *runs, uint32_t nruns, int32_t width, int align,
                    int dir, const char *tag)
{
    para_in in = { text, len, nruns, runs, face_table, width, (uint32_t)align, (uint32_t)dir,
                   BM_ADV, BM_ASC, BM_DESC, layout, (uint32_t)layout_cap, 0 };
    checks++;
    int rc = para_layout(&in, work, work_bytes);
    if (rc) { FAIL("%s: para_layout -> %d", tag, rc); describe(text, len); return; }
    int nl = reference(text, len, runs, nruns, width, align, dir);
    if (nl < 0) return;
    const lay_hdr *H = (const lay_hdr *)layout;
    if (H->text_len != len || H->nruns != nruns || H->bytes > layout_cap ||
        memcmp(layout + H->runs, runs, nruns * sizeof *runs)) {
        FAIL("%s: header", tag);
        return;
    }
    if (H->nlines != (uint32_t)nl) {
        FAIL("%s: %u lines, reference %d (width %d)", tag, H->nlines, nl, width);
        describe(text, len);
        const lay_line *ln = (const lay_line *)(layout + H->lines);
        for (uint32_t k = 0; k < H->nlines && k < 12; k++) fprintf(stderr, "  ours [%u,%u)\n", ln[k].start, ln[k].end);
        for (int k = 0; k < nl && k < 12; k++) fprintf(stderr, "  ref  [%u,%u)\n", R_line[k].start, R_line[k].end);
        return;
    }
    const lay_line *ln = (const lay_line *)(layout + H->lines);
    const lay_glyph *gl = (const lay_glyph *)(layout + H->glyphs);
    const lay_box *bx = (const lay_box *)(layout + H->boxes);
    double maxw = 0;
    for (int k = 0; k < nl; k++) {
        const lay_line *O = &ln[k];
        const rline *R = &R_line[k];
        if (R->width > maxw) maxw = R->width;
        if (O->start != R->start || O->end != R->end || O->next != R->next || O->level != R->level ||
            O->nglyphs != R->nglyphs || O->nboxes != R->nboxes) {
            FAIL("%s: line %d ours [%u,%u,%u) lv%u g%u b%u, ref [%u,%u,%u) lv%u g%u b%u", tag, k, O->start,
                 O->end, O->next, O->level, O->nglyphs, O->nboxes, R->start, R->end, R->next, R->level, R->nglyphs,
                 R->nboxes);
            describe(text, len);
            for (uint32_t g = 0; g < O->nglyphs && g < 24; g++)
                fprintf(stderr, "  ours g%u c%u f%u x%d\n", gl[O->glyph + g].gid, gl[O->glyph + g].cluster,
                        gl[O->glyph + g].face, gl[O->glyph + g].x);
            for (uint32_t g = 0; g < R->nglyphs && g < 24; g++)
                fprintf(stderr, "  ref  g%u c%u f%u x%.1f\n", R->g[g].gid, R->g[g].cluster, R->g[g].face, R->gx[g] * 64);
            return;
        }
        if (!near(O->top, R->top) || !near(O->baseline, R->baseline) || !near(O->x, R->x) ||
            !near(O->width, R->width) || abs(O->height - (int32_t)floor(R->height * 64 + 0.5)) > 2) {
            describe(text, len);
            for (uint32_t r = 0; r < nruns; r++) fprintf(stderr, "  run end %u face %u size %u\n", runs[r].end, runs[r].face, runs[r].size);
            FAIL("%s: line %d geometry top %d/%.3f base %d/%.3f x %d/%.3f w %d/%.3f h %d/%.3f", tag, k, O->top,
                 R->top * 64, O->baseline, R->baseline * 64, O->x, R->x * 64, O->width, R->width * 64, O->height,
                 R->height * 64);
            for (uint32_t g = 0; g < O->nglyphs && g < 60; g++)
                fprintf(stderr, "  g%u c%u f%u x%d a%d | ref g%u c%u f%u x%.1f a%.1f\n", gl[O->glyph + g].gid, gl[O->glyph + g].cluster,
                        gl[O->glyph + g].face, gl[O->glyph + g].x, gl[O->glyph + g].adv, R->g[g].gid, R->g[g].cluster, R->g[g].face, R->gx[g] * 64, R->gadv[g]*64);
            return;
        }
        for (uint32_t g = 0; g < O->nglyphs; g++) {
            const lay_glyph *a = &gl[O->glyph + g], *b = &R->g[g];
            if (a->gid != b->gid || a->cluster != b->cluster || a->face != b->face || a->flags != b->flags ||
                a->run != b->run || !near(a->x, R->gx[g]) || !near(a->y, R->gy[g]) ||
                abs(a->adv - (int32_t)floor(R->gadv[g] * 64 + 0.5)) > 2) {
                FAIL("%s: line %d glyph %u ours g%u c%u f%u fl%u r%u (%d,%d) a%d; ref g%u c%u f%u fl%u r%u "
                     "(%.2f,%.2f) a%.2f", tag, k, g, a->gid, a->cluster, a->face, a->flags, a->run, a->x, a->y,
                     a->adv, b->gid, b->cluster, b->face, b->flags, b->run, R->gx[g] * 64, R->gy[g] * 64,
                     R->gadv[g] * 64);
                describe(text, len);
                return;
            }
        }
        for (uint32_t b = 0; b < O->nboxes; b++) {
            const lay_box *a = &bx[O->box + b], *r = &R->b[b];
            if (a->start != r->start || a->end != r->end || a->level != r->level || !near(a->x0, R->bx0[b]) ||
                !near(a->x1, R->bx1[b])) {
                FAIL("%s: line %d box %u ours [%u,%u) lv%u %d..%d ref [%u,%u) lv%u %.2f..%.2f", tag, k, b, a->start,
                     a->end, a->level, a->x0, a->x1, r->start, r->end, r->level, R->bx0[b] * 64, R->bx1[b] * 64);
                describe(text, len);
                return;
            }
        }
    }
    st_lines += nl;
    st_wrapped += nl > 1;
    for (uint32_t g = 0; g < H->nglyphs; g++) {
        st_glyphs++;
        st_rtl += (gl[g].flags & PARA_GF_RTL) != 0;
        st_bitmap += (gl[g].flags & PARA_GF_BITMAP) != 0;
    }
    if (!near(H->width, maxw)) FAIL("%s: layout width %d vs %.3f", tag, H->width, maxw * 64);
    check_caret(layout, tag);
    /* position independence: a moved copy answers identically */
    unsigned char *copy = malloc(H->bytes);
    memcpy(copy, layout, H->bytes);
    for (uint32_t b = 0; b <= len; b += 1 + len / 16) {
        pair p1 = para_caret(layout, b, PARA_DOWNSTREAM), p2 = para_caret(copy, b, PARA_DOWNSTREAM);
        if (p1.a != p2.a || p1.b != p2.b) { FAIL("%s: moved LAYOUT differs at %u", tag, b); break; }
    }
    free(copy);
}

/* ---- corpus ------------------------------------------------------------- */

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(uint32_t n)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng % n);
}

static const char *const latin[] = {
    "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "office", "fifty", "AV", "Wa", "To",
    "typography", "na\xC3\xAFve", "caf\xC3\xA9", "r\xC3\xA9sum\xC3\xA9", "e\xCC\x81", "a\xCC\x88\xCC\xA3",
    "x\xCC\xA3\xCC\x82", "12345", "3.14", "(", ")", ",", ".", "\xE2\x80\x94", "!", "?", "\"quoted\"",
    "well-known", "https://example.org/a/b?c=d", "hyph\xC2\xAD" "en\xC2\xAD" "ation", "\xCE\xB1\xCE\xB2\xCE\xB3",
    "\xD0\xBF\xD1\x80\xD0\xB8\xD0\xB2\xD0\xB5\xD1\x82", "x->y", "a != b", "<=>", "50%", "$9.99",
};
static const char *const arabic[] = {
    "\xD8\xA7\xD9\x84\xD8\xB3\xD9\x84\xD8\xA7\xD9\x85", "\xD8\xB9\xD9\x84\xD9\x8A\xD9\x83\xD9\x85",
    "\xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7", "\xD8\xA8\xD8\xA7\xD9\x84\xD8\xB9\xD8\xA7\xD9\x84\xD9\x85",
    "\xD8\xA7\xD9\x84\xD8\xB9\xD8\xB1\xD8\xA8\xD9\x8A\xD8\xA9", "\xD9\x83\xD8\xAA\xD8\xA7\xD8\xA8",
    "\xD9\x84\xD8\xA7", "\xD8\xA8\xD9\x8E\xD9\x91\xD8\xA8", "\xD9\xA1\xD9\xA2\xD9\xA3", "(\xD8\xB9\xD8\xB1\xD8\xA8\xD9\x8A)",
};
static const char *const hebrew[] = {
    "\xD7\xA9\xD7\x9C\xD7\x95\xD7\x9D", "\xD7\xA2\xD7\x95\xD7\x9C\xD7\x9D", "\xD7\xA2\xD7\x91\xD7\xA8\xD7\x99\xD7\xAA",
    "\xD7\xA9\xD6\xB8\xD7\x81\xD7\x9C\xD7\x95\xD6\xB9\xD7\x9D",
};
static const char *const cjk[] = {
    "\xE4\xB8\xAD\xE6\x96\x87", "\xE6\xBC\xA2\xE5\xAD\x97", "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E",
    "\xE3\x81\x8B\xE3\x81\xAA", "\xE3\x83\x86\xE3\x82\xAD\xE3\x82\xB9\xE3\x83\x88", "\xE3\x80\x82", "\xE3\x80\x81",
    "\xED\x95\x9C\xEA\xB5\xAD\xEC\x96\xB4",
};
static const char *const other[] = {
    "\xE0\xA4\xA8\xE0\xA4\xAE\xE0\xA4\xB8\xE0\xA5\x8D\xE0\xA4\xA4\xE0\xA5\x87", "\xF0\x9F\x98\x80",
    "a\xEF\xB8\x8F", "\xE2\x9D\xA4\xEF\xB8\x8F", "\t", "\xEF\xBF\xBD", "\xC3(", "\xE2\x80\xA8",
};

static size_t gen(char *out, size_t cap, int kind)
{
    size_t n = 0;
    int tokens = kind == 2 ? 1500 : 3 + (int)rnd(40);
    for (int t = 0; t < tokens; t++) {
        const char *w;
        char longw[96];
        uint32_t r = rnd(100);
        if (kind == 2) w = latin[rnd(14)];
        else if (r < 40) w = latin[rnd(sizeof latin / sizeof *latin)];
        else if (r < 55) w = arabic[rnd(sizeof arabic / sizeof *arabic)];
        else if (r < 63) w = hebrew[rnd(sizeof hebrew / sizeof *hebrew)];
        else if (r < 71) w = cjk[rnd(sizeof cjk / sizeof *cjk)];
        else if (r < 75) w = other[rnd(sizeof other / sizeof *other)];
        else if (r < 79) {
            size_t l = 20 + rnd(70);
            for (size_t i = 0; i < l; i++) longw[i] = (char)('a' + rnd(26));
            longw[l] = 0;
            w = longw;
        } else if (r < 83) w = r & 1 ? "\n" : "\r\n";
        else w = latin[rnd(sizeof latin / sizeof *latin)];
        size_t l = strlen(w);
        if (n + l + 2 >= cap) break;
        memcpy(out + n, w, l);
        n += l;
        uint32_t sep = rnd(10);
        if (sep < 7) out[n++] = ' ';
        else if (sep == 7) { out[n++] = ' '; out[n++] = ' '; }
    }
    return n;
}

static uint32_t make_runs(const char *text, uint32_t len, prun *runs, int single)
{
    uint32_t nr = single ? 1 : 1 + rnd(5);
    uint32_t ends[8];
    for (uint32_t i = 0; i + 1 < nr; i++) {
        uint32_t p = len ? rnd(len) : 0;
        while (p > 0 && ((unsigned char)text[p] & 0xC0) == 0x80) p--;
        ends[i] = p;
    }
    ends[nr - 1] = len;
    for (uint32_t i = 0; i + 1 < nr; i++)
        for (uint32_t j = i + 1; j + 1 < nr; j++) if (ends[j] < ends[i]) { uint32_t t = ends[i]; ends[i] = ends[j]; ends[j] = t; }
    static const uint32_t sizes[] = { 14u << 16, 17u << 16, 30u << 16, (27u << 16) / 2, 24u << 16 };
    for (uint32_t i = 0; i < nr; i++)
        runs[i] = (prun){ ends[i], (uint8_t)rnd(FACE_SLOTS), { 0, 0, 0 }, sizes[rnd(5)], 0xFF000000u | rnd(1u << 24),
                          rnd(16) };
    return nr;
}

static void error_cases(void)
{
    static const char text[] = "hello world";
    prun run = { 11, 0, { 0, 0, 0 }, 17u << 16, 0xFF000000u, 0 };
    para_in in = { text, 11, 1, &run, face_table, 200 * 64, 0, 0, BM_ADV, BM_ASC, BM_DESC, layout,
                   (uint32_t)layout_cap, 0 };
    checks += 6;
    if (para_layout(&in, work, para_work_bytes(11) - 1) != PARA_E_BUDGET) FAIL("short work not PARA_E_BUDGET");
    in.layout_cap = 60;
    if (para_layout(&in, work, work_bytes) != PARA_E_BUDGET) FAIL("short LAYOUT not PARA_E_BUDGET");
    in.layout_cap = (uint32_t)layout_cap;
    run.end = 10;
    if (para_layout(&in, work, work_bytes) != PARA_E_ARG) FAIL("runs not covering text not PARA_E_ARG");
    run.end = 11;
    run.face = 12;
    if (para_layout(&in, work, work_bytes) != PARA_E_ARG) FAIL("face id 12 not PARA_E_ARG");
    run.face = 0;
    in.width = 0;
    if (para_layout(&in, work, work_bytes) != PARA_E_ARG) FAIL("zero width not PARA_E_ARG");
    in.width = 200 * 64;
    if (para_layout(&in, (char *)work + 8, work_bytes - 8) != PARA_E_ARG) FAIL("misaligned work not PARA_E_ARG");
    /* empty text: one empty line at the run's face metrics */
    in.len = 0;
    run.end = 0;
    checks++;
    if (para_layout(&in, work, work_bytes) != PARA_OK) FAIL("empty paragraph");
    else {
        const lay_hdr *H = (const lay_hdr *)layout;
        const lay_line *ln = (const lay_line *)(layout + H->lines);
        if (H->nlines != 1 || H->nglyphs || ln[0].start || ln[0].end || ln[0].height <= 0) FAIL("empty paragraph layout");
        pair c = para_caret(layout, 0, PARA_DOWNSTREAM);
        pair h = para_hit(layout, 5000, 5000);
        if ((int32_t)c.a != 0 || c.b != 0 || h.a != 0 || h.b != PARA_DOWNSTREAM) FAIL("empty paragraph caret");
    }
}

int main(void)
{
    load_faces();
    work_bytes = para_work_bytes(MAXN);
    work = aligned_alloc(64, (work_bytes + 63) & ~(size_t)63);
    layout_cap = para_layout_bytes(MAXN, 8);
    layout = malloc(layout_cap);
    shape_work = aligned_alloc(64, shape_work_bytes());
    if (!work || !layout || !shape_work) return 1;
    error_cases();
    static char text[MAXN];
    prun runs[8];
    static const int32_t widths[3] = { 96 * 64, 300 * 64 + 17, 760 * 64 };
    for (int p = 0; p < 300; p++) {
        int kind = p % 30 == 29 ? 2 : 0;
        uint32_t len = (uint32_t)gen(text, sizeof text, kind);
        uint32_t nr = make_runs(text, len, runs, kind == 2);
        int align = (int)rnd(3), dir = (int)rnd(3);
        for (int w = 0; w < 3; w++) {
            char tag[64];
            snprintf(tag, sizeof tag, "para %d width %d align %d dir %d", p, widths[w] / 64, align, dir);
            compare(text, len, runs, nr, widths[w], align, dir, tag);
        }
    }
    printf("paragraph-test: %ld lines (%ld multi-line layouts), %ld glyphs (%ld right-to-left, %ld Cozette), "
           "%ld size-split items, %ld shaper-declined items\n", st_lines, st_wrapped, st_glyphs, st_rtl, st_bitmap,
           st_split, st_unsupported);
    printf("paragraph-test: %d checks, %d failures\n", checks, failures);
    return failures != 0;
}

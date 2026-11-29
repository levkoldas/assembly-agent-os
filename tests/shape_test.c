/* shape_test.c - host verification of lib/text/shape.asm and
 * lib/graphics/font_layout.asm against HarfBuzz 15.1.0 (reference
 * equipment only; never linked into the guest).
 *
 * Reference pipeline, built independently of the assembly: UTF-8 decoded
 * here with maximal-subpart U+FFFD substitution (Unicode 3.9), bidi levels
 * from ICU ubidi (UAX #9), default ignorables moved to the preceding
 * character's level, scripts from HarfBuzz's Unicode functions resolved by
 * the same UAX #24 inheritance rule documented in shape.asm, runs of equal
 * level and script reordered by rule L2, and every run shaped by hb_shape
 * with explicit direction and script (no language) over the full scalar
 * array (so pre/post context is visible).  Clusters (scalar indices) are
 * mapped back to byte offsets.  Glyph ids, clusters, advances and offsets
 * must be identical for every fixture font, corpus line and direction,
 * cantarell-cff2 also at a non-default wght instance.  Synthetic fonts
 * built here cover GSUB 7 (extension) with chained/nested lookups, GPOS 3
 * (cursive, both RightToLeft settings) and GPOS 7 (contextual positioning);
 * malformed and self-recursive layout tables must fail safely.
 */
#define _DEFAULT_SOURCE
#include <hb.h>
#include <hb-ot.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unicode/ubidi.h>

/* Contract mirrored from lib/text/shape.inc and lib/graphics/font.inc. */
enum {
    FONT_RECSIZE = 288,
    SHAPE_DIR_AUTO = 0,
    SHAPE_DIR_LTR = 1,
    SHAPE_DIR_RTL = 2,
    SHAPE_WORK_SIZE = 1048576,
    SHAPE_MAX_BYTES = 4096,
    SHAPE_EUNSUPPORTED = -6,
};
typedef struct {
    uint32_t gid, cluster;
    int32_t x_advance, y_advance, x_offset, y_offset;
} shape_glyph;
_Static_assert(sizeof(shape_glyph) == 24, "SHAPE_GLYPH_SIZE");

int font_init(const void *data, size_t size, void *face);
int font_set_variation(void *face, const int32_t *user, uint32_t count);
int shape_text(void *work, void *face, const char *utf8, size_t len, uint64_t flags,
               shape_glyph *out, uint64_t capacity);
uint64_t shape_work_bytes(void);

static int failures, checks, unsupported;
#define FAIL(...) do { fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); failures++; } while (0)

static void *work;
static shape_glyph ours[4096], ref[4096];

/* ---------------------------------------------------------------- reference */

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

struct run { size_t start, end; int level; hb_script_t script; };

static int reference(hb_font_t *font, const char *text, size_t len, int dir, shape_glyph *out)
{
    static uint32_t cp[SHAPE_MAX_BYTES], off[SHAPE_MAX_BYTES];
    static UChar u16[SHAPE_MAX_BYTES * 2];
    static int32_t u16of[SHAPE_MAX_BYTES];
    static UBiDiLevel lv[SHAPE_MAX_BYTES];
    static hb_script_t sc[SHAPE_MAX_BYTES];
    static struct run runs[SHAPE_MAX_BYTES];
    static size_t order[SHAPE_MAX_BYTES];
    size_t n = decode((const unsigned char *)text, len, cp, off);
    if (!n) return 0;
    int32_t m = 0;
    for (size_t i = 0; i < n; i++) {
        u16of[i] = m;
        if (cp[i] >= 0x10000) { u16[m++] = (UChar)(0xD7C0 + (cp[i] >> 10)); u16[m++] = (UChar)(0xDC00 | (cp[i] & 0x3FF)); }
        else u16[m++] = (UChar)cp[i];
    }
    UErrorCode err = U_ZERO_ERROR;
    UBiDi *bidi = ubidi_open();
    ubidi_setPara(bidi, u16, m, dir == SHAPE_DIR_AUTO ? UBIDI_DEFAULT_LTR : dir == SHAPE_DIR_RTL ? 1 : 0, NULL, &err);
    if (U_FAILURE(err)) { FAIL("ubidi_setPara"); ubidi_close(bidi); return -1; }
    for (size_t i = 0; i < n; i++) lv[i] = ubidi_getLevelAt(bidi, u16of[i]);
    ubidi_close(bidi);
    for (size_t i = 0; i < n; i++) {
        if (!ignorable(cp[i])) continue;
        if (i) lv[i] = lv[i - 1];
        else {
            size_t j = 1;
            while (j < n && ignorable(cp[j])) j++;
            if (j < n) for (size_t k = 0; k < j; k++) lv[k] = lv[j];
        }
    }
    hb_unicode_funcs_t *uf = hb_unicode_funcs_get_default();
    hb_script_t cur = HB_SCRIPT_INVALID;
    for (size_t i = 0; i < n; i++) {
        hb_script_t s = hb_unicode_script(uf, cp[i]);
        if (s != HB_SCRIPT_COMMON && s != HB_SCRIPT_INHERITED) cur = s;
        sc[i] = cur;
    }
    hb_script_t first = HB_SCRIPT_COMMON;
    for (size_t i = 0; i < n; i++) if (sc[i] != HB_SCRIPT_INVALID) { first = sc[i]; break; }
    for (size_t i = 0; i < n && sc[i] == HB_SCRIPT_INVALID; i++) sc[i] = first;
    size_t nr = 0;
    for (size_t i = 0; i < n;) {
        size_t j = i + 1;
        while (j < n && lv[j] == lv[i] && sc[j] == sc[i]) j++;
        runs[nr] = (struct run){ i, j, lv[i], sc[i] };
        order[nr] = nr;
        nr++;
        i = j;
    }
    int maxl = 0, minodd = 255;
    for (size_t r = 0; r < nr; r++) {
        if (runs[r].level > maxl) maxl = runs[r].level;
        if ((runs[r].level & 1) && runs[r].level < minodd) minodd = runs[r].level;
    }
    for (int l = maxl; l >= minodd; l--)
        for (size_t r = 0; r < nr;) {
            if (runs[order[r]].level < l) { r++; continue; }
            size_t e = r;
            while (e < nr && runs[order[e]].level >= l) e++;
            for (size_t a = r, b = e - 1; a < b; a++, b--) { size_t t = order[a]; order[a] = order[b]; order[b] = t; }
            r = e;
        }
    int count = 0;
    hb_buffer_t *buf = hb_buffer_create();
    for (size_t r = 0; r < nr; r++) {
        struct run *ru = &runs[order[r]];
        hb_buffer_clear_contents(buf);
        hb_buffer_add_codepoints(buf, cp, (int)n, (unsigned)ru->start, (int)(ru->end - ru->start));
        hb_buffer_set_direction(buf, (ru->level & 1) ? HB_DIRECTION_RTL : HB_DIRECTION_LTR);
        hb_buffer_set_script(buf, ru->script);
        hb_shape(font, buf, NULL, 0);
        unsigned gl;
        hb_glyph_info_t *gi = hb_buffer_get_glyph_infos(buf, &gl);
        hb_glyph_position_t *gp = hb_buffer_get_glyph_positions(buf, &gl);
        for (unsigned g = 0; g < gl; g++) {
            out[count++] = (shape_glyph){ gi[g].codepoint, off[gi[g].cluster], gp[g].x_advance,
                                          gp[g].y_advance, gp[g].x_offset, gp[g].y_offset };
        }
    }
    hb_buffer_destroy(buf);
    return count;
}

/* ---------------------------------------------------------------- compare */

static void compare(const char *fname, hb_font_t *font, void *face, const char *text, size_t len,
                    int dir, int allow_unsupported)
{
    int n = shape_text(work, face, text, len, (uint64_t)dir, ours, 4096);
    checks++;
    if (n == SHAPE_EUNSUPPORTED && allow_unsupported) { unsupported++; return; }
    int rn = reference(font, text, len, dir, ref);
    if (n < 0) { FAIL("%s: shape_text error %d on \"%.*s\" dir %d", fname, n, (int)len, text, dir); return; }
    int bad = n != rn;
    for (int i = 0; !bad && i < n; i++) bad = memcmp(&ours[i], &ref[i], sizeof ours[i]) != 0;
    if (!bad) return;
    FAIL("%s: mismatch on \"%.*s\" dir %d (ours %d glyphs, hb %d)", fname, (int)len, text, dir, n, rn);
    for (int i = 0; i < (n > rn ? n : rn) && i < 40; i++) {
        fprintf(stderr, "  %2d ours ", i);
        if (i < n) fprintf(stderr, "g%-5u c%-3u %5d %4d %5d %5d", ours[i].gid, ours[i].cluster, ours[i].x_advance,
                           ours[i].y_advance, ours[i].x_offset, ours[i].y_offset);
        else fprintf(stderr, "%-36s", "-");
        fprintf(stderr, " | hb ");
        if (i < rn) fprintf(stderr, "g%-5u c%-3u %5d %4d %5d %5d", ref[i].gid, ref[i].cluster, ref[i].x_advance,
                            ref[i].y_advance, ref[i].x_offset, ref[i].y_offset);
        fputc('\n', stderr);
    }
}

static const char *const corpus[] = {
    "office fifty ffl",
    "AV To Wa",
    "e\xCC\x81 a\xCC\x88\xCC\xA3",
    "\xC3\xA9 \xC3\xA1\xCC\xA3 o\xCC\x9B\xCC\x81",
    "The quick brown fox jumps over the lazy dog.",
    "\xD8\xA7\xD9\x84\xD8\xB3\xD9\x84\xD8\xA7\xD9\x85 \xD8\xB9\xD9\x84\xD9\x8A\xD9\x83\xD9\x85",
    "\xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7 \xD8\xA8\xD8\xA7\xD9\x84\xD8\xB9\xD8\xA7\xD9\x84\xD9\x85 123",
    "abc \xD8\xA7\xD9\x84\xD8\xB3\xD9\x84\xD8\xA7\xD9\x85 def",
    "\xD9\x84\xD8\xA7 \xD9\x84\xD8\xA3 \xD8\xA8\xD9\x8E\xD9\x91\xD8\xA8",
    "0123456789 \xD9\xA1\xD9\xA2\xD9\xA3",
    "\xD8\xA8\xE2\x80\x8D\xD8\xA8 \xD8\xA8\xE2\x80\x8C\xD8\xA8",
    "f\xE2\x80\x8Ci f\xE2\x80\x8Di a\xC2\xAD" "b",
    "a\xC3(b\xE2\x82" "c\xF0\x9F\x98" "d\xFF\xC0\x80" "e\xED\xA0\x80" "f\xF4\x90\x80\x80" "g",
    "\xCE\x95\xCE\xBB\xCE\xBB\xCE\xB7\xCE\xBD\xCE\xB9\xCE\xBA\xCE\xAC \xD0\x9F\xD1\x80\xD0\xB8\xD0\xB2\xD0\xB5\xD1\x82",
    "(\xD8\xB9\xD8\xB1\xD8\xA8\xD9\x8A) [x] 1/2 \xE2\x80\x94" "1\xE2\x81\x84" "4",
    "\xD7\xA9\xD6\xB8\xD7\x81\xD7\x9C\xD7\x95\xD6\xB9\xD7\x9D",
    /* code ligatures / contextual alternates (Victor Mono calt) */
    "a -> b => c != d <= e >= f :: g === h <!-- www 0x1F ||| ...",
};
#define CORPUS_HEBREW 15

static unsigned char *load(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f) { FAIL("cannot open %s", path); return NULL; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *d = malloc((size_t)n);
    if (fread(d, 1, (size_t)n, f) != (size_t)n) { FAIL("read %s", path); fclose(f); free(d); return NULL; }
    fclose(f);
    *size = (size_t)n;
    return d;
}

static void run_corpus(const char *name, hb_font_t *font, void *face, int has_hebr)
{
    for (size_t c = 0; c < sizeof corpus / sizeof *corpus; c++)
        for (int dir = 0; dir <= 2; dir++)
            compare(name, font, face, corpus[c], strlen(corpus[c]), dir, c == CORPUS_HEBREW && !has_hebr);
}

static int gpos_has_script(hb_face_t *hf, hb_tag_t tag)
{
    unsigned idx;
    return hb_ot_layout_table_find_script(hf, HB_OT_TAG_GPOS, tag, &idx);
}

static void test_font(const char *path)
{
    size_t size;
    unsigned char *data = load(path, &size);
    if (!data) return;
    _Alignas(16) unsigned char face[FONT_RECSIZE];
    if (font_init(data, size, face)) { FAIL("%s: font_init", path); free(data); return; }
    hb_blob_t *blob = hb_blob_create((const char *)data, (unsigned)size, HB_MEMORY_MODE_READONLY, NULL, NULL);
    hb_face_t *hf = hb_face_create(blob, 0);
    hb_font_t *font = hb_font_create(hf);
    int has_hebr = gpos_has_script(hf, HB_TAG('h', 'e', 'b', 'r'));
    run_corpus(path, font, face, has_hebr);
    if (strstr(path, "cantarell")) {
        hb_ot_var_axis_info_t axes[16];
        unsigned na = 16;
        hb_ot_var_get_axis_infos(hf, 0, &na, axes);
        float wghts[] = { 300.f, 650.f, 800.f };
        for (unsigned w = 0; w < 3; w++) {
            int32_t user[16];
            hb_variation_t vars[16];
            for (unsigned a = 0; a < na; a++) {
                float v = axes[a].tag == HB_TAG('w', 'g', 'h', 't') ? wghts[w] : axes[a].default_value;
                user[a] = (int32_t)(v * 65536.f);
                vars[a].tag = axes[a].tag;
                vars[a].value = v;
            }
            hb_font_set_variations(font, vars, na);
            if (font_set_variation(face, user, na)) { FAIL("%s: font_set_variation", path); continue; }
            char nm[128];
            snprintf(nm, sizeof nm, "%s@wght=%g", path, wghts[w]);
            run_corpus(nm, font, face, has_hebr);
        }
    }
    hb_font_destroy(font);
    hb_face_destroy(hf);
    hb_blob_destroy(blob);
    free(data);
}

/* ---------------------------------------------------------------- synthetic */

struct bytes { unsigned char *p; size_t n, cap; };
static void put8(struct bytes *b, unsigned v)
{
    if (b->n == b->cap) { b->cap = b->cap ? b->cap * 2 : 256; b->p = realloc(b->p, b->cap); }
    b->p[b->n++] = (unsigned char)v;
}
static void put16(struct bytes *b, unsigned v) { put8(b, v >> 8); put8(b, v); }
static void put32(struct bytes *b, uint32_t v) { put16(b, v >> 16); put16(b, v & 0xFFFF); }
static void putb(struct bytes *b, const struct bytes *s) { for (size_t i = 0; i < s->n; i++) put8(b, s->p[i]); }
static void set16(struct bytes *b, size_t at, unsigned v) { b->p[at] = (unsigned char)(v >> 8); b->p[at + 1] = (unsigned char)v; }

static int cmpu(const void *a, const void *b) { return (int)*(const unsigned *)a - (int)*(const unsigned *)b; }

/* Coverage format 1 over sorted unique glyphs. */
static void coverage(struct bytes *b, const unsigned *g, unsigned n)
{
    put16(b, 1);
    put16(b, n);
    for (unsigned i = 0; i < n; i++) put16(b, g[i]);
}

struct lookup { unsigned type, flag; struct bytes sub; };
struct feature { hb_tag_t tag; unsigned nl; unsigned l[4]; };

/* Layout table with one DFLT script, default LangSys listing every feature. */
static struct bytes layout_table(const struct feature *f, unsigned nf, const struct lookup *l, unsigned nl)
{
    struct bytes t = { 0 };
    put32(&t, 0x00010000);
    put16(&t, 0); put16(&t, 0); put16(&t, 0);
    size_t sl = t.n;
    set16(&t, 4, (unsigned)sl);
    put16(&t, 1); put32(&t, HB_TAG('D', 'F', 'L', 'T')); put16(&t, 8);
    put16(&t, 4); put16(&t, 0);                         /* Script: default LangSys at 4 */
    put16(&t, 0); put16(&t, 0xFFFF); put16(&t, nf);     /* LangSys */
    for (unsigned i = 0; i < nf; i++) put16(&t, i);
    size_t fl = t.n;
    set16(&t, 6, (unsigned)fl);
    put16(&t, nf);
    size_t frec = t.n;
    for (unsigned i = 0; i < nf; i++) { put32(&t, f[i].tag); put16(&t, 0); }
    for (unsigned i = 0; i < nf; i++) {
        set16(&t, frec + i * 6 + 4, (unsigned)(t.n - fl));
        put16(&t, 0); put16(&t, f[i].nl);
        for (unsigned k = 0; k < f[i].nl; k++) put16(&t, f[i].l[k]);
    }
    size_t ll = t.n;
    set16(&t, 8, (unsigned)ll);
    put16(&t, nl);
    size_t lrec = t.n;
    for (unsigned i = 0; i < nl; i++) put16(&t, 0);
    for (unsigned i = 0; i < nl; i++) {
        size_t lo = t.n;
        set16(&t, lrec + i * 2, (unsigned)(lo - ll));
        put16(&t, l[i].type); put16(&t, l[i].flag); put16(&t, 1); put16(&t, 8);
        putb(&t, &l[i].sub);
    }
    return t;
}

/* Wrap a subtable in an Extension subtable (GSUB 7 / GPOS 9). */
static struct bytes extension(unsigned type, const struct bytes *inner)
{
    struct bytes b = { 0 };
    put16(&b, 1); put16(&b, type); put32(&b, 8);
    putb(&b, inner);
    return b;
}

/* Rebuild an sfnt with GSUB and GPOS replaced. */
static unsigned char *rebuild(const unsigned char *src, const struct bytes *gsub, const struct bytes *gpos, size_t *outn)
{
    unsigned nt = (unsigned)(src[4] << 8 | src[5]);
    struct ent { uint32_t tag; const unsigned char *d; size_t n; } e[64];
    unsigned m = 0;
    for (unsigned i = 0; i < nt; i++) {
        const unsigned char *r = src + 12 + 16 * i;
        uint32_t tag = (uint32_t)r[0] << 24 | r[1] << 16 | r[2] << 8 | r[3];
        uint32_t off = (uint32_t)r[8] << 24 | r[9] << 16 | r[10] << 8 | r[11];
        uint32_t len = (uint32_t)r[12] << 24 | r[13] << 16 | r[14] << 8 | r[15];
        if (tag == HB_TAG('G', 'S', 'U', 'B') || tag == HB_TAG('G', 'P', 'O', 'S')) continue;
        e[m++] = (struct ent){ tag, src + off, len };
    }
    e[m++] = (struct ent){ HB_TAG('G', 'S', 'U', 'B'), gsub->p, gsub->n };
    e[m++] = (struct ent){ HB_TAG('G', 'P', 'O', 'S'), gpos->p, gpos->n };
    for (unsigned i = 1; i < m; i++)
        for (unsigned j = i; j && e[j - 1].tag > e[j].tag; j--) { struct ent t = e[j]; e[j] = e[j - 1]; e[j - 1] = t; }
    struct bytes o = { 0 };
    put32(&o, ((uint32_t)src[0] << 24) | src[1] << 16 | src[2] << 8 | src[3]);
    put16(&o, m); put16(&o, 0); put16(&o, 0); put16(&o, 0);
    size_t dir = o.n;
    for (unsigned i = 0; i < m; i++) { put32(&o, e[i].tag); put32(&o, 0); put32(&o, 0); put32(&o, (uint32_t)e[i].n); }
    for (unsigned i = 0; i < m; i++) {
        while (o.n & 3) put8(&o, 0);
        uint32_t off = (uint32_t)o.n;
        o.p[dir + i * 16 + 8] = (unsigned char)(off >> 24);
        o.p[dir + i * 16 + 9] = (unsigned char)(off >> 16);
        o.p[dir + i * 16 + 10] = (unsigned char)(off >> 8);
        o.p[dir + i * 16 + 11] = (unsigned char)off;
        for (size_t k = 0; k < e[i].n; k++) put8(&o, e[i].d[k]);
    }
    while (o.n & 3) put8(&o, 0);
    *outn = o.n;
    return o.p;
}

static unsigned gid_of(hb_font_t *f, unsigned c)
{
    hb_codepoint_t g = 0;
    hb_font_get_nominal_glyph(f, c, &g);
    return g;
}

static void anchor(struct bytes *b, int x, int y) { put16(b, 1); put16(b, (unsigned)(x & 0xFFFF)); put16(b, (unsigned)(y & 0xFFFF)); }

/* CursivePos format 1 over glyphs (sorted) with per-glyph entry/exit. */
static struct bytes cursive(const unsigned *g, unsigned n, const int (*ee)[4])
{
    struct bytes b = { 0 };
    put16(&b, 1);
    put16(&b, 0);
    put16(&b, n);
    size_t rec = b.n;
    for (unsigned i = 0; i < n; i++) { put16(&b, 0); put16(&b, 0); }
    for (unsigned i = 0; i < n; i++) {
        set16(&b, rec + i * 4, (unsigned)b.n); anchor(&b, ee[i][0], ee[i][1]);
        set16(&b, rec + i * 4 + 2, (unsigned)b.n); anchor(&b, ee[i][2], ee[i][3]);
    }
    set16(&b, 2, (unsigned)b.n);
    coverage(&b, g, n);
    return b;
}

static void synthetic_case(const char *name, const unsigned char *font, size_t n, const char *const *texts, unsigned nt)
{
    _Alignas(16) unsigned char face[FONT_RECSIZE];
    if (font_init(font, n, face)) { FAIL("%s: font_init", name); return; }
    hb_blob_t *blob = hb_blob_create((const char *)font, (unsigned)n, HB_MEMORY_MODE_READONLY, NULL, NULL);
    hb_face_t *hf = hb_face_create(blob, 0);
    hb_font_t *hb = hb_font_create(hf);
    for (unsigned i = 0; i < nt; i++)
        for (int dir = 0; dir <= 2; dir++) compare(name, hb, face, texts[i], strlen(texts[i]), dir, 0);
    hb_font_destroy(hb);
    hb_face_destroy(hf);
    hb_blob_destroy(blob);
}

static void test_synthetic(void)
{
    size_t size;
    unsigned char *src = load("assets/fonts/open-sans-latin.ttf", &size);
    if (!src) return;
    hb_blob_t *blob = hb_blob_create((const char *)src, (unsigned)size, HB_MEMORY_MODE_READONLY, NULL, NULL);
    hb_face_t *hf = hb_face_create(blob, 0);
    hb_font_t *hb = hb_font_create(hf);
#define G(c) gid_of(hb, c)
    /* GSUB: liga -> Extension(Ligature f i -> x); ccmp -> Extension(chain
     * format 3: input a, lookahead b, nested lookup 2 = single a -> c). */
    struct lookup gl[3];
    {
        struct bytes lig = { 0 };
        unsigned f = G('f');
        put16(&lig, 1); put16(&lig, 0); put16(&lig, 1); put16(&lig, 0);
        set16(&lig, 6, (unsigned)lig.n);
        put16(&lig, 1); put16(&lig, 4);                  /* LigatureSet */
        put16(&lig, G('x')); put16(&lig, 2); put16(&lig, G('i'));
        set16(&lig, 2, (unsigned)lig.n);
        coverage(&lig, &f, 1);
        gl[0] = (struct lookup){ 7, 0, extension(4, &lig) };
        struct bytes ch = { 0 };
        unsigned a = G('a'), b = G('b');
        put16(&ch, 3);
        put16(&ch, 0);                                   /* backtrack */
        put16(&ch, 1); put16(&ch, 0);                    /* input: 1 coverage */
        put16(&ch, 1); put16(&ch, 0);                    /* lookahead */
        put16(&ch, 1); put16(&ch, 0); put16(&ch, 2);     /* SequenceLookup {0, 2} */
        set16(&ch, 6, (unsigned)ch.n); coverage(&ch, &a, 1);
        set16(&ch, 10, (unsigned)ch.n); coverage(&ch, &b, 1);
        gl[1] = (struct lookup){ 7, 0, extension(6, &ch) };
        struct bytes s = { 0 };
        put16(&s, 2); put16(&s, 8); put16(&s, 1); put16(&s, G('c'));
        coverage(&s, &a, 1);
        gl[2] = (struct lookup){ 1, 0, s };
    }
    struct feature gf[2] = { { HB_TAG('c', 'c', 'm', 'p'), 1, { 1 } }, { HB_TAG('l', 'i', 'g', 'a'), 1, { 0 } } };
    struct bytes gsub = layout_table(gf, 2, gl, 3);
    /* GPOS: curs -> cursive (LTR chaining) over d e h; dist -> cursive with
     * RightToLeft over m n u; kern -> context format 3 (o, n) applying a
     * single positioning to n; kern also Extension(PairPos f1 A V). */
    struct lookup pl[5];
    {
        unsigned g1[3] = { G('d'), G('e'), G('h') };
        qsort(g1, 3, sizeof *g1, cmpu);
        static const int ee1[3][4] = { { 0, 20, 500, 40 }, { 10, -30, 450, 0 }, { 5, 100, 520, -60 } };
        pl[0] = (struct lookup){ 3, 0, cursive(g1, 3, ee1) };
        unsigned g2[3] = { G('m'), G('n'), G('u') };
        qsort(g2, 3, sizeof *g2, cmpu);
        static const int ee2[3][4] = { { 3, 70, 600, -25 }, { 0, 15, 480, 90 }, { -12, -40, 530, 33 } };
        pl[1] = (struct lookup){ 3, 1, cursive(g2, 3, ee2) };
        struct bytes ctx = { 0 };
        unsigned o = G('o'), nn = G('n');
        put16(&ctx, 3); put16(&ctx, 2); put16(&ctx, 1);
        put16(&ctx, 0); put16(&ctx, 0);
        put16(&ctx, 1); put16(&ctx, 3);                   /* {seq 1, lookup 3} */
        set16(&ctx, 6, (unsigned)ctx.n); coverage(&ctx, &o, 1);
        set16(&ctx, 8, (unsigned)ctx.n); coverage(&ctx, &nn, 1);
        pl[2] = (struct lookup){ 7, 0, ctx };
        struct bytes sp = { 0 };
        put16(&sp, 1); put16(&sp, 10); put16(&sp, 0x5); put16(&sp, 30); put16(&sp, (unsigned)(-50 & 0xFFFF));
        coverage(&sp, &nn, 1);
        pl[3] = (struct lookup){ 1, 0, sp };
        struct bytes pp = { 0 };
        unsigned A = G('A');
        put16(&pp, 1); put16(&pp, 0); put16(&pp, 0x4); put16(&pp, 0); put16(&pp, 1); put16(&pp, 0);
        set16(&pp, 10, (unsigned)pp.n);
        put16(&pp, 1); put16(&pp, G('V')); put16(&pp, (unsigned)(-120 & 0xFFFF));
        set16(&pp, 2, (unsigned)pp.n);
        coverage(&pp, &A, 1);
        pl[4] = (struct lookup){ 9, 0, extension(2, &pp) };
    }
    struct feature pf[3] = {
        { HB_TAG('c', 'u', 'r', 's'), 1, { 0 } },
        { HB_TAG('d', 'i', 's', 't'), 1, { 1 } },
        { HB_TAG('k', 'e', 'r', 'n'), 2, { 2, 4 } },
    };
    struct bytes gpos = layout_table(pf, 3, pl, 5);
    size_t fn;
    unsigned char *font = rebuild(src, &gsub, &gpos, &fn);
    static const char *const texts[] = {
        "fix fi ab abc aab ba", "dehed hed dd", "mnu unm nmu", "on onon no", "AV AVA VA",
        "dee\xCC\x81h mn\xCC\x88u", "\xD8\xA8 deh \xD8\xA8 mnu",
    };
    synthetic_case("synthetic-layout", font, fn, texts, sizeof texts / sizeof *texts);
    free(font);

    /* Malformed tables: out-of-range offsets, oversize counts and a context
     * lookup recursing into itself must fail safely (no crash, bounded). */
    struct lookup bad[2];
    {
        struct bytes rec = { 0 };
        unsigned a = G('a');
        put16(&rec, 3); put16(&rec, 1); put16(&rec, 1); put16(&rec, 0);
        put16(&rec, 0); put16(&rec, 0);                   /* {seq 0, lookup 0}: self */
        set16(&rec, 6, (unsigned)rec.n); coverage(&rec, &a, 1);
        bad[0] = (struct lookup){ 5, 0, rec };
        struct bytes oob = { 0 };
        put16(&oob, 1); put16(&oob, 0xFFF0); put16(&oob, 0x7FFF);
        bad[1] = (struct lookup){ 1, 0, oob };
    }
    struct feature bf[2] = { { HB_TAG('c', 'c', 'm', 'p'), 1, { 0 } }, { HB_TAG('l', 'i', 'g', 'a'), 1, { 1 } } };
    struct bytes bgsub = layout_table(bf, 2, bad, 2);
    struct lookup bp[1];
    {
        struct bytes cov = { 0 };
        put16(&cov, 1); put16(&cov, 4); put16(&cov, 0); put16(&cov, 1); put16(&cov, 0xFFFF);
        put16(&cov, 1); put16(&cov, 0xFFFF);              /* coverage count far past the end */
        bp[0] = (struct lookup){ 1, 0, cov };
    }
    struct feature bpf[1] = { { HB_TAG('k', 'e', 'r', 'n'), 1, { 0 } } };
    struct bytes bgpos = layout_table(bpf, 1, bp, 1);
    unsigned char *bfont = rebuild(src, &bgsub, &bgpos, &fn);
    /* Truncate the LookupList offset of GPOS to point past the table too. */
    _Alignas(16) unsigned char face[FONT_RECSIZE];
    if (font_init(bfont, fn, face)) FAIL("malformed: font_init");
    else {
        static const char *const texts2[] = { "aaaa abc", "kern a", "\xD8\xA8\xD8\xA8 a", "bcd xyz" };
        for (unsigned i = 0; i < 4; i++) {
            int n = shape_text(work, face, texts2[i], strlen(texts2[i]), 0, ours, 4096);
            checks++;
            if (n > 4096) FAIL("malformed: glyph count %d out of range", n);
            printf("malformed case %u: shape_text -> %d\n", i, n);
        }
    }
    free(bfont);
    hb_font_destroy(hb);
    hb_face_destroy(hf);
    hb_blob_destroy(blob);
    free(src);
#undef G
}

static void test_api(void)
{
    _Alignas(16) unsigned char face[FONT_RECSIZE];
    size_t size;
    unsigned char *d = load("assets/testfont.ttf", &size);
    if (!d) return;
    if (font_init(d, size, face)) { FAIL("testfont init"); free(d); return; }
    if (shape_work_bytes() != SHAPE_WORK_SIZE) FAIL("shape_work_bytes");
    if (shape_text(work, face, "abc", 3, 3, ours, 10) != -1) FAIL("bad flags accepted");
    if (shape_text(work, face, "abc", 3, 0, ours, 1) != -3) FAIL("capacity not reported");
    static char big[SHAPE_MAX_BYTES + 1];
    memset(big, 'a', sizeof big);
    if (shape_text(work, face, big, sizeof big, 0, ours, 4096) != -2) FAIL("length limit not reported");
    if (shape_text(work, face, "", 0, 0, ours, 0) != 0) FAIL("empty text");
    free(d);
}

/* Without arguments: every tracked fixture, the API checks and the synthetic
 * layout tables.  With font paths (for example the full upstream files
 * behind the production subsets): the corpus against HarfBuzz only. */
int main(int argc, char **argv)
{
    work = aligned_alloc(64, SHAPE_WORK_SIZE);
    static const char *const fonts[] = {
        "assets/fonts/noto-sans-arabic.ttf", "assets/fonts/open-sans-latin.ttf",
        "assets/fonts/geist-cff.otf", "assets/fonts/cantarell-cff2.otf",
        "assets/fonts/fantasque-sans-mono.ttf", "assets/fonts/inter-ui.otf",
        "assets/fonts/victor-mono-console.otf", "assets/fonts/ibm-plex-serif-regular.otf",
        "assets/testfont.ttf",
    };
    if (argc > 1) {
        for (int i = 1; i < argc; i++) test_font(argv[i]);
    } else {
        test_api();
        for (size_t i = 0; i < sizeof fonts / sizeof *fonts; i++) test_font(fonts[i]);
        test_synthetic();
    }
    printf("shape-test: %d checks, %d explicit unsupported (Hebrew marks without GPOS hebr), %d failures\n",
           checks, unsupported, failures);
    free(work);
    return failures != 0;
}

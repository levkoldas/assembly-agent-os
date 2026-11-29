/* Compare assembled Cozette records and bitmap payloads with the pinned BDF.
 *
 * usage: cozette_strike_test BDF STRIKE.BIN
 *
 * The BDF is parsed independently of tools/cozette_strike.c so the assembled
 * table is checked against the upstream source rather than the generator. */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct expect {
    long scalar, left, top, width, height, advance;
    unsigned char *bitmap;
    size_t bitmap_len;
};

static void fail(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs("Cozette strike: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

static unsigned char *slurp(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) fail("cannot open %s", path);
    unsigned char *buf = NULL;
    size_t n = 0, cap = 0, got;
    do {
        if (n + 65537 > cap) {
            cap = (n + 65537) * 2;
            buf = realloc(buf, cap);
            if (!buf) fail("out of memory");
        }
        got = fread(buf + n, 1, 65536, f);
        n += got;
    } while (got);
    if (ferror(f)) fail("cannot read %s", path);
    fclose(f);
    buf[n] = 0;
    *len = n;
    return buf;
}

/* Find "KEY ..." at the start of a line inside [s, e); return the text after
 * the key or NULL. */
static const char *field(const char *s, const char *e, const char *key)
{
    size_t k = strlen(key);
    for (const char *p = s; p < e; p++) {
        if ((p == s || p[-1] == '\n') && (size_t)(e - p) > k && !strncmp(p, key, k))
            return p + k;
    }
    return NULL;
}

static long number(const char **p, const char *what)
{
    char *end;
    long v = strtol(*p, &end, 10);
    if (end == *p) fail("malformed %s", what);
    *p = end;
    return v;
}

static int hexval(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int by_scalar(const void *a, const void *b)
{
    long x = ((const struct expect *)a)->scalar, y = ((const struct expect *)b)->scalar;
    return (x > y) - (x < y);
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s BDF STRIKE.BIN\n", argv[0]);
        return 2;
    }
    size_t src_len, packed_len;
    char *src = (char *)slurp(argv[1], &src_len);
    unsigned char *packed = slurp(argv[2], &packed_len);
    char *src_end = src + src_len;

    const char *chars = field(src, src_end, "CHARS ");
    if (!chars) fail("CHARS not found");
    long count = number(&chars, "CHARS");
    if (*chars != '\n' || count <= 0) fail("malformed CHARS line");

    struct expect *exp = calloc((size_t)count + 1, sizeof *exp);
    if (!exp) fail("out of memory");
    size_t n = 0;
    for (const char *p = src; (p = field(p, src_end, "STARTCHAR ")); ) {
        const char *end = field(p, src_end, "ENDCHAR");
        if (!end || (end[0] != '\n' && end[0] != 0)) fail("unterminated glyph block");
        end -= strlen("ENDCHAR");
        if ((long)n >= count) fail("scalar index does not match the complete BDF");
        struct expect *g = &exp[n++];
        const char *enc = field(p, end, "ENCODING ");
        const char *dw = field(p, end, "DWIDTH ");
        const char *bbx = field(p, end, "BBX ");
        if (!enc || !dw || !bbx) fail("glyph block missing ENCODING, DWIDTH or BBX");
        g->scalar = number(&enc, "ENCODING");
        g->advance = number(&dw, "DWIDTH");
        if (strncmp(dw, " 0\n", 3)) fail("U+%04lX has a vertical advance", g->scalar);
        g->width = number(&bbx, "BBX");
        g->height = number(&bbx, "BBX");
        g->left = number(&bbx, "BBX");
        long bottom = number(&bbx, "BBX");
        g->top = bottom + g->height;
        const char *rows = strstr(p, "\nBITMAP\n");
        if (!rows || rows > end) fail("U+%04lX has no BITMAP", g->scalar);
        rows += strlen("\nBITMAP\n");
        g->bitmap = malloc((size_t)(end - rows) / 2 + 1);
        if (!g->bitmap) fail("out of memory");
        int hi = -1;
        for (const char *r = rows; r < end; r++) {
            if (*r == ' ' || *r == '\n' || *r == '\t' || *r == '\r') {
                if (hi >= 0) fail("odd hex digit count for U+%04lX", g->scalar);
                continue;
            }
            int v = hexval(*r);
            if (v < 0) fail("invalid hex for U+%04lX", g->scalar);
            if (hi < 0) hi = v;
            else g->bitmap[g->bitmap_len++] = (unsigned char)(hi << 4 | v), hi = -1;
        }
        if (hi >= 0) fail("odd hex digit count for U+%04lX", g->scalar);
        p = end + strlen("ENDCHAR");
    }
    if ((long)n != count) fail("scalar index does not match the complete BDF");
    qsort(exp, n, sizeof *exp, by_scalar);
    for (size_t i = 1; i < n; i++)
        if (exp[i].scalar == exp[i - 1].scalar)
            fail("scalar index does not match the complete BDF");

    const size_t record = 13;
    if (packed_len < n * record) fail("scalar index does not match the complete BDF");
    const unsigned char *bitmaps = packed + n * record;
    size_t bitmaps_len = packed_len - n * record, cursor = 0;
    for (size_t i = 0; i < n; i++) {
        const unsigned char *r = packed + i * record;
        uint32_t scalar = (uint32_t)r[0] | (uint32_t)r[1] << 8 | (uint32_t)r[2] << 16 | (uint32_t)r[3] << 24;
        uint32_t offset = (uint32_t)r[4] | (uint32_t)r[5] << 8 | (uint32_t)r[6] << 16 | (uint32_t)r[7] << 24;
        if ((long)scalar != exp[i].scalar) fail("scalar index does not match the complete BDF");
        const struct expect *g = &exp[i];
        size_t end = cursor + g->bitmap_len;
        if (offset != cursor || (signed char)r[8] != g->left || (signed char)r[9] != g->top ||
            r[10] != g->width || r[11] != g->height || r[12] != g->advance ||
            end > bitmaps_len || memcmp(bitmaps + cursor, g->bitmap, g->bitmap_len))
            fail("metrics or bitmap differ for U+%04lX", g->scalar);
        cursor = end;
    }
    if (cursor != bitmaps_len) fail("unexpected trailing bitmap data");
    return 0;
}

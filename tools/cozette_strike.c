/* Emit the Cozette fallback strike from the pinned Cozette v.1.30.0 BDF.
 *
 * usage: cozette_strike BDF
 *
 * Prints sorted scalar records and byte-packed, top-down BDF rows
 * (assets/cozette-full.inc, included by runtime/render.asm). */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char SOURCE_SHA256[] =
    "8d740166af3a14053773ac7a8846bf288c8818a44f73ab28d4725d91b03a5639";

static void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs("cozette_strike: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

/* FIPS 180-4 SHA-256, used only to pin the upstream source bytes. */
static const uint32_t K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

static uint32_t ror(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

static void sha256_block(uint32_t h[8], const unsigned char *p)
{
    uint32_t w[64], a, b, c, d, e, f, g, k;
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 |
               (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4]; f = h[5]; g = h[6]; k = h[7];
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = k + (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
        uint32_t t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        k = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += k;
}

static void sha256_hex(const unsigned char *data, size_t len, char out[65])
{
    uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                     0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    unsigned char tail[128] = {0};
    size_t full = len & ~(size_t)63, rest = len - full;
    for (size_t i = 0; i < full; i += 64)
        sha256_block(h, data + i);
    memcpy(tail, data + full, rest);
    tail[rest] = 0x80;
    size_t tail_len = rest + 9 <= 64 ? 64 : 128;
    uint64_t bits = (uint64_t)len * 8;
    for (int i = 0; i < 8; i++)
        tail[tail_len - 1 - i] = (unsigned char)(bits >> (8 * i));
    for (size_t i = 0; i < tail_len; i += 64)
        sha256_block(h, tail + i);
    for (int i = 0; i < 8; i++)
        snprintf(out + 8 * i, 9, "%08x", h[i]);
}

struct glyph {
    long scalar, advance, width, height, left, bottom;
    char **rows;
};

static int hexval(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static char *dup_range(const char *s, const char *e)
{
    char *r = malloc((size_t)(e - s) + 1);
    if (!r) die("out of memory");
    memcpy(r, s, (size_t)(e - s));
    r[e - s] = 0;
    return r;
}

static long parse_long(const char **p, long scalar)
{
    char *end;
    long v = strtol(*p, &end, 10);
    if (end == *p) die("invalid metric for U+%04lX", scalar);
    *p = end;
    return v;
}

/* Adobe BDF 2.2: BBX offsets are relative to the origin, and rows are
 * ordered from the top with the leftmost pixel in the highest bit. */
static struct glyph *read_glyphs(char *src, size_t *count)
{
    size_t cap = 0, n = 0;
    struct glyph *out = NULL;
    const char *marker = "\nSTARTCHAR ";
    char *at = strstr(src, marker);
    while (at) {
        char *block = at + strlen(marker);
        char *next = strstr(block, marker);
        char *bitmap = strstr(block, "\nBITMAP\n");
        if (!bitmap || (next && bitmap > next)) die("glyph without BITMAP");
        const char *enc = NULL, *dw = NULL, *bbx = NULL;
        char *line = strchr(block, '\n');
        while (line && line < bitmap) {
            char *l = line + 1;
            if (!strncmp(l, "ENCODING ", 9)) enc = l + 9;
            else if (!strncmp(l, "DWIDTH ", 7)) dw = l + 7;
            else if (!strncmp(l, "BBX ", 4)) bbx = l + 4;
            line = strchr(l, '\n');
        }
        if (!enc || !dw || !bbx) die("glyph without ENCODING, DWIDTH or BBX");
        struct glyph g;
        g.scalar = parse_long(&enc, -1);
        g.advance = parse_long(&dw, g.scalar);
        long vertical = parse_long(&dw, g.scalar);
        g.width = parse_long(&bbx, g.scalar);
        g.height = parse_long(&bbx, g.scalar);
        g.left = parse_long(&bbx, g.scalar);
        g.bottom = parse_long(&bbx, g.scalar);
        char *rows = bitmap + strlen("\nBITMAP\n");
        char *rows_end = strstr(rows - 1, "\nENDCHAR");
        if (!rows_end) die("unterminated bitmap for U+%04lX", g.scalar);
        size_t nrows = 0;
        g.rows = calloc((size_t)(g.height > 0 ? g.height : 0) + 1, sizeof *g.rows);
        if (!g.rows) die("out of memory");
        char *r = rows;
        while (r < rows_end) {
            char *e = memchr(r, '\n', (size_t)(rows_end - r));
            if (!e) e = rows_end;
            if (nrows >= (size_t)g.height) { nrows++; break; }
            g.rows[nrows++] = dup_range(r, e);
            r = e + 1;
        }
        if (vertical || nrows != (size_t)g.height)
            die("invalid bitmap metrics for U+%04lX", g.scalar);
        if (n == cap) {
            cap = cap ? cap * 2 : 1024;
            out = realloc(out, cap * sizeof *out);
            if (!out) die("out of memory");
        }
        out[n++] = g;
        at = next;
    }
    *count = n;
    return out;
}

static int by_scalar(const void *a, const void *b)
{
    long x = ((const struct glyph *)a)->scalar, y = ((const struct glyph *)b)->scalar;
    return (x > y) - (x < y);
}

static void emit_full_strike(struct glyph *g, size_t n)
{
    qsort(g, n, sizeof *g, by_scalar);
    puts("; Cozette v.1.30.0; see assets/Cozette-LICENSE.");
    puts("; Record: u32 scalar, u32 bitmap offset, i8 left, i8 top, u8 width/height/advance.");
    puts("cozette_records:");
    long offset = 0, previous = -1;
    for (size_t i = 0; i < n; i++) {
        long s = g[i].scalar;
        if (!(previous < s && s <= 0x10FFFF) || (s >= 0xD800 && s <= 0xDFFF))
            die("invalid or duplicate scalar U+%04lX", s);
        long top = g[i].bottom + g[i].height;
        if (!(g[i].left >= -128 && g[i].left <= 127 && top >= -128 && top <= 127 &&
              g[i].advance >= 0 && g[i].advance <= 255 && g[i].width >= 0 &&
              g[i].width <= 16 && g[i].height >= 0 && g[i].height <= 255))
            die("unrepresentable metrics for U+%04lX", s);
        printf("    dd 0x%04lx, %ld\n", s, offset);
        printf("    db %ld, %ld, %ld, %ld, %ld\n", g[i].left, top, g[i].width,
               g[i].height, g[i].advance);
        long stride = (g[i].width + 7) / 8;
        for (long r = 0; r < g[i].height; r++)
            if ((long)strlen(g[i].rows[r]) != stride * 2)
                die("invalid row stride for U+%04lX", s);
        offset += stride * g[i].height;
        previous = s;
    }
    puts("cozette_records_end:");
    puts("cozette_bitmaps:");
    for (size_t i = 0; i < n; i++) {
        int first = 1;
        for (long r = 0; r < g[i].height; r++) {
            const char *v = g[i].rows[r];
            for (size_t k = 0; v[k]; k += 2) {
                int hi = hexval(v[k]), lo = hexval(v[k + 1]);
                if (hi < 0 || lo < 0) die("invalid bitmap row for U+%04lX", g[i].scalar);
                printf(first ? "    db 0x%02x" : ",0x%02x", hi << 4 | lo);
                first = 0;
            }
        }
        if (!first) putchar('\n');
    }
    puts("cozette_bitmaps_end:");
    printf("assert cozette_records_end - cozette_records = %zu * 13\n", n);
    printf("assert cozette_bitmaps_end - cozette_bitmaps = %ld\n", offset);
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s BDF\n", argv[0]);
        return 2;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) die("cannot open %s", argv[1]);
    char *src = NULL;
    size_t len = 0, cap = 0, got;
    do {
        if (len + 65536 + 1 > cap) {
            cap = (len + 65536 + 1) * 2;
            src = realloc(src, cap);
            if (!src) die("out of memory");
        }
        got = fread(src + len, 1, 65536, f);
        len += got;
    } while (got);
    if (ferror(f)) die("cannot read %s", argv[1]);
    fclose(f);
    src[len] = 0;
    char digest[65];
    sha256_hex((unsigned char *)src, len, digest);
    if (strcmp(digest, SOURCE_SHA256)) die("expected the pinned Cozette v.1.30.0 BDF");
    if (memchr(src, 0, len)) die("source contains NUL bytes");
    size_t n;
    struct glyph *g = read_glyphs(src, &n);
    emit_full_strike(g, n);
    if (fflush(stdout) || ferror(stdout)) die("write failed");
    return 0;
}

/* sniff_test.c - lib/media/sniff.asm media_sniff against a table of byte
 * prefixes per kind, with negative cases for every signature (one byte off,
 * one byte short, wrong RIFF form, EBML without or with another DocType,
 * DocType past the 38-byte scan window, AV2 delimiter length/extension
 * mismatch), the WHATWG binary-byte rule for text, the ".md" flag, SVG
 * prologs (BOM, XML declaration, comments, DOCTYPE with internal subset and
 * quoted '>'), and the 1445-byte resource-header bound.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    K_UNKNOWN, K_PNG, K_JPEG, K_GIF, K_WEBP, K_SVG, K_IVF, K_WEBM, K_OGG, K_WAV,
    K_FLAC, K_AV1, K_AV2, K_MARKDOWN, K_TEXT
};
#define MD 1
#define WINDOW 1445

extern int media_sniff(const void *bytes, size_t len, uint32_t flags);

typedef struct { const char *name; const char *b; size_t n; uint32_t flags; int kind; } Case;
#define C(name, lit, flags, kind) {name, lit, sizeof(lit) - 1, flags, kind}

static const Case cases[] = {
    C("png", "\x89PNG\r\n\x1a\n\0\0\0\rIHDR", 0, K_PNG),
    C("png short", "\x89PNG\r\n\x1a", 0, K_UNKNOWN),
    C("png bad", "\x89PNG\r\n\x1b\n\0\0\0\r", 0, K_UNKNOWN),
    C("jpeg", "\xff\xd8\xff\xe0\0\x10JFIF", 0, K_JPEG),
    C("jpeg 3 bytes", "\xff\xd8\xff", 0, K_JPEG),
    C("jpeg bad", "\xff\xd8\xfe\xe0\0\x10", 0, K_UNKNOWN),
    C("high bytes are text", "\xff\xd8\xfe", 0, K_TEXT),
    C("gif87a", "GIF87a\x01\0\x01\0", 0, K_GIF),
    C("gif89a", "GIF89a", 0, K_GIF),
    C("gif88a", "GIF88a", 0, K_TEXT),
    C("gif89b", "GIF89b", 0, K_TEXT),
    C("gif short", "GIF89", 0, K_TEXT),
    C("webp lossy", "RIFF\x24\0\0\0WEBPVP8 ", 0, K_WEBP),
    C("webp lossless", "RIFF\x24\0\0\0WEBPVP8L", 0, K_WEBP),
    C("webp extended", "RIFF\x24\0\0\0WEBPVP8X", 0, K_WEBP),
    C("webp short", "RIFF\x24\0\0\0WEBPV", 0, K_UNKNOWN),
    C("webp other chunk", "RIFF\x24\0\0\0WEBPXX", 0, K_UNKNOWN),
    C("wav", "RIFF\x24\0\0\0WAVEfmt ", 0, K_WAV),
    C("riff avi", "RIFF\x24\0\0\0AVI LIST", 0, K_UNKNOWN),
    C("ogg", "OggS\0\x02", 0, K_OGG),
    C("ogg bad version byte", "OggS\x01", 0, K_UNKNOWN),
    C("ogg short", "OggS", 0, K_TEXT),
    C("flac", "fLaC\0\0\0\x22", 0, K_FLAC),
    C("flac case", "flac", 0, K_TEXT),
    C("ivf", "DKIF\0\0\x20\0AV01", 0, K_IVF),
    C("webm", "\x1a\x45\xdf\xa3\x9f\x42\x86\x81\x01\x42\xf7\x81\x01\x42\xf2\x81\x04\x42\xf3\x81\x08"
              "\x42\x82\x84webm\x42\x87\x81\x04", 0, K_WEBM),
    C("matroska", "\x1a\x45\xdf\xa3\xa3\x42\x86\x81\x01\x42\x82\x88matroska\x42\x87\x81\x04", 0, K_WEBM),
    C("webm 2-byte size", "\x1a\x45\xdf\xa3\x8b\x42\x82\x40\x04webm", 0, K_WEBM),
    C("webm nul padded", "\x1a\x45\xdf\xa3\x8b\x42\x82\x86webm\0\0", 0, K_WEBM),
    C("ebml other doctype", "\x1a\x45\xdf\xa3\x8b\x42\x82\x84webx", 0, K_UNKNOWN),
    C("ebml no doctype", "\x1a\x45\xdf\xa3\x84\x42\x86\x81\x01", 0, K_UNKNOWN),
    C("ebml doctype past header", "\x1a\x45\xdf\xa3\x8b\x42\x82\x88webm", 0, K_UNKNOWN),
    C("ebml zero vint", "\x1a\x45\xdf\xa3\x8b\x42\x82\x00webm", 0, K_UNKNOWN),
#define EBML_FILL11 "\xec\x81\x01\xec\x81\x01\xec\x81\x01\xec\x81\x01\xec\x81\x01\xec\x81\x01" \
                    "\xec\x81\x01\xec\x81\x01\xec\x81\x01\xec\x81\x01\xec\x81\x01"
    /* 4 + 33 filler bytes: the DocType ID starts at offset 37 (last scanned). */
    C("ebml doctype at 37", "\x1a\x45\xdf\xa3" EBML_FILL11 "\x42\x82\x84webm", 0, K_WEBM),
    /* One more filler byte: the ID starts at 38, outside the scan. */
    C("ebml doctype at 38", "\x1a\x45\xdf\xa3" EBML_FILL11 "\xec\x42\x82\x84webm", 0, K_UNKNOWN),
    C("av1 td", "\x12\x00\x0a\x0b", 0, K_AV1),
    C("av1 td no size", "\x10", 0, K_AV1),
    C("av1 seq header first", "\x0a\x0b\x00", 0, K_UNKNOWN),
    C("av2 td", "\x01\x08\x0b", 0, K_AV2),
    C("av2 td ext", "\x02\x88\x1f", 0, K_AV2),
    C("av2 ext truncated", "\x02", 0, K_UNKNOWN),
    C("av2 len1 with ext", "\x01\x88", 0, K_UNKNOWN),
    C("av2 len2 no ext", "\x02\x08", 0, K_UNKNOWN),
    C("svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"/>", 0, K_SVG),
    C("svg bare", "<svg>", 0, K_SVG),
    C("svg self", "<svg/>", 0, K_SVG),
    C("svg prolog", "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<!-- Created with x -->\r\n\t"
                    "<!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"a>b\" [ <!ENTITY e \"x>\"> ]>\n"
                    "<?pi data?><svg\nwidth=\"1\">", 0, K_SVG),
    C("svg comment with dashes", "<!-- a -- b --><svg>", 0, K_SVG),
    C("svgz name", "<svgx>", 0, K_TEXT),
    C("svg prefix only", "<svg", 0, K_TEXT),
    C("html", "<!DOCTYPE html><html><svg></svg></html>", 0, K_TEXT),
    C("svg unterminated comment", "<!-- <svg>", 0, K_TEXT),
    C("svg unterminated pi", "<?xml <svg>", 0, K_TEXT),
    C("svg text before", "x<svg>", 0, K_TEXT),
    C("svg in md", "<svg>", MD, K_MARKDOWN),
    C("markdown", "# Notebook 1\n", MD, K_MARKDOWN),
    C("markdown empty", "", MD, K_MARKDOWN),
    C("markdown binary", "# a\x01", MD, K_UNKNOWN),
    C("png named md", "\x89PNG\r\n\x1a\n", MD, K_PNG),
    C("text", "hello, world\n\tline 2\r\n\x0c\x1b[0m", 0, K_TEXT),
    C("text utf8", "gr\xc3\xbc\xc3\x9f \xe2\x82\xac\n", 0, K_TEXT),
    C("empty", "", 0, K_TEXT),
    C("binary nul", "abc\0def", 0, K_UNKNOWN),
    C("binary 0b", "abc\x0b", 0, K_UNKNOWN),
    C("binary 1c", "abc\x1c", 0, K_UNKNOWN),
    C("binary 0e", "\x0e", 0, K_UNKNOWN),
    C("utf16 bom", "\xff\xfeh\0i\0", 0, K_UNKNOWN),
    C("one byte text", "a", 0, K_TEXT),
    C("two byte binary", "\x00\x00", 0, K_UNKNOWN),
};

int main(void)
{
    int fails = 0, n = (int)(sizeof cases / sizeof cases[0]);
    for (int i = 0; i < n; i++) {
        /* Exact-size heap copy so out-of-bounds reads hit the allocation edge. */
        char *b = malloc(cases[i].n ? cases[i].n : 1);
        memcpy(b, cases[i].b, cases[i].n);
        int k = media_sniff(b, cases[i].n, cases[i].flags);
        if (k != cases[i].kind) {
            fprintf(stderr, "sniff_test: %s: kind %d expected %d\n", cases[i].name, k, cases[i].kind);
            fails++;
        }
        free(b);
    }

    /* Resource-header bound: a binary byte at offset 1445 is outside the
     * window, at 1444 inside; an <svg root after a 1500-byte comment is not
     * seen. */
    static char big[4096];
    memset(big, 'a', sizeof big);
    big[WINDOW] = 0;
    if (media_sniff(big, sizeof big, 0) != K_TEXT) { fprintf(stderr, "sniff_test: window end\n"); fails++; }
    big[WINDOW - 1] = 0;
    if (media_sniff(big, sizeof big, 0) != K_UNKNOWN) { fprintf(stderr, "sniff_test: window last\n"); fails++; }
    memset(big, ' ', sizeof big);
    memcpy(big, "<!--", 4);
    memcpy(big + 1500, "--><svg>", 8);
    if (media_sniff(big, sizeof big, 0) != K_TEXT) { fprintf(stderr, "sniff_test: svg window\n"); fails++; }
    memcpy(big + 1500, "        ", 8);
    memcpy(big + 1400, "--><svg>", 8);
    if (media_sniff(big, sizeof big, 0) != K_SVG) { fprintf(stderr, "sniff_test: svg in window\n"); fails++; }

    if (fails) return 1;
    printf("sniff_test: %d cases + window bounds ok\n", n);
    return 0;
}

/* Generate the CommonMark character tables of lib/text/markdown_data.inc.
 *
 * usage: gen_markdown_data UnicodeData.txt entities.json OUTPUT.inc
 *
 * md_class_ranges: code point ranges of the CommonMark 0.31.2 section 2.1
 *   classes used by emphasis flanking: class 1 = Unicode punctuation
 *   character (General_Category P* or S*), class 2 = Unicode whitespace
 *   character (Zs, U+0009, U+000A, U+000C, U+000D).  Unlisted code points
 *   are class 0.
 * md_entity_index / md_entity_names / md_entity_values: the HTML named
 *   character references that end in ';', sorted by name (bytes), as
 *   {dw name offset, db name length, db value length, dw value offset,
 *   dw 0}; names exclude '&' and ';', values are UTF-8. */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

struct entity {
    char *name;
    unsigned char value[16];
    unsigned value_len;
};

static int by_name(const void *a, const void *b)
{
    return strcmp(((const struct entity *)a)->name, ((const struct entity *)b)->name);
}

static unsigned utf8_put(unsigned char *out, uint32_t cp)
{
    if (cp < 0x80) {
        out[0] = (unsigned char)cp;
        return 1;
    }
    if (cp < 0x800) {
        out[0] = (unsigned char)(0xC0 | cp >> 6);
        out[1] = (unsigned char)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = (unsigned char)(0xE0 | cp >> 12);
        out[1] = (unsigned char)(0x80 | (cp >> 6 & 0x3F));
        out[2] = (unsigned char)(0x80 | (cp & 0x3F));
        return 3;
    }
    if (cp > 0x10FFFF) ucd_die("code point %X out of range", cp);
    out[0] = (unsigned char)(0xF0 | cp >> 18);
    out[1] = (unsigned char)(0x80 | (cp >> 12 & 0x3F));
    out[2] = (unsigned char)(0x80 | (cp >> 6 & 0x3F));
    out[3] = (unsigned char)(0x80 | (cp & 0x3F));
    return 4;
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_markdown_data";
    if (argc != 4) {
        fprintf(stderr, "usage: gen_markdown_data UnicodeData.txt entities.json OUTPUT.inc\n");
        return 2;
    }

    uint8_t *cls = ucd_alloc(UCD_CODEPOINTS);
    struct ucd_file f;
    char *line, *fields[16];
    uint32_t first = 0;
    int in_range = 0;
    ucd_open(&f, NULL, argv[1]);
    while ((line = ucd_next(&f))) {
        if (!*line) continue;
        if (ucd_split(line, ';', fields, 15) < 3) ucd_die("bad line in %s", f.path);
        uint32_t cp = ucd_hex(fields[0]);
        const char *gc = fields[2];
        uint8_t v = (gc[0] == 'P' || gc[0] == 'S') ? 1 : !strcmp(gc, "Zs") ? 2 : 0;
        size_t nl = strlen(fields[1]);
        if (nl > 8 && !strcmp(fields[1] + nl - 8, ", First>")) {
            first = cp;
            in_range = 1;
            continue;
        }
        if (in_range) {
            for (uint32_t c = first; c <= cp; c++) cls[c] = v;
            in_range = 0;
        } else {
            cls[cp] = v;
        }
    }
    cls[0x09] = cls[0x0A] = cls[0x0C] = cls[0x0D] = 2;

    /* entities.json is one JSON object whose members are
     *   "&name;": { "codepoints": [n, ...], "characters": "..." } */
    struct entity *ents = NULL;
    size_t nents = 0, cents = 0;
    FILE *jf = fopen(argv[2], "rb");
    if (!jf) ucd_die("cannot open %s", argv[2]);
    if (fseek(jf, 0, SEEK_END)) ucd_die("cannot seek %s", argv[2]);
    long jsize = ftell(jf);
    if (jsize < 0 || fseek(jf, 0, SEEK_SET)) ucd_die("cannot size %s", argv[2]);
    char *json = ucd_alloc((size_t)jsize + 1);
    if (fread(json, 1, (size_t)jsize, jf) != (size_t)jsize) ucd_die("cannot read %s", argv[2]);
    fclose(jf);
    for (char *p = json; (p = strstr(p, "\"&")); ) {
        char *name = p + 2;
        char *end = strchr(name, '"');
        if (!end) ucd_die("unterminated entity name in %s", argv[2]);
        char *cps = strstr(end, "\"codepoints\"");
        char *open = cps ? strchr(cps, '[') : NULL;
        char *close = open ? strchr(open, ']') : NULL;
        if (!close) ucd_die("entity without codepoints in %s", argv[2]);
        p = close + 1;
        if (end[-1] != ';') continue;
        ents = ucd_grow(ents, &cents, nents + 1, sizeof *ents);
        struct entity *e = &ents[nents++];
        size_t len = (size_t)(end - 1 - name);
        if (len == 0 || len > 255) ucd_die("bad entity name length in %s", argv[2]);
        e->name = ucd_alloc(len + 1);
        memcpy(e->name, name, len);
        e->value_len = 0;
        for (char *q = open + 1; q < close; ) {
            char *next;
            unsigned long cp = strtoul(q, &next, 10);
            if (next == q) ucd_die("bad code point list in %s", argv[2]);
            if (e->value_len + 4 > sizeof e->value) ucd_die("entity value too long in %s", argv[2]);
            e->value_len += utf8_put(e->value + e->value_len, (uint32_t)cp);
            q = next;
            while (q < close && (*q == ',' || *q == ' ')) q++;
        }
        if (e->value_len == 0) ucd_die("empty entity value in %s", argv[2]);
    }
    qsort(ents, nents, sizeof *ents, by_name);
    for (size_t i = 1; i < nents; i++)
        if (!strcmp(ents[i - 1].name, ents[i].name)) ucd_die("duplicate entity %s", ents[i].name);

    FILE *out = ucd_create(argv[3]);
    fputs("; Generated from Unicode 18.0.0 UnicodeData.txt and the WHATWG HTML\n"
          "; entities.json by tools/gen_markdown_data. Do not edit by hand.\n", out);

    size_t n = 0;
    for (int pass = 0; pass < 2; pass++) {
        if (pass) fprintf(out, "\nMD_CLASS_RANGE_COUNT = %zu\nalign 16\nmd_class_ranges:\n", n);
        n = 0;
        uint32_t lo = 0;
        for (uint32_t c = 1; c <= UCD_CODEPOINTS; c++) {
            if (c < UCD_CODEPOINTS && cls[c] == cls[lo]) continue;
            if (cls[lo]) {
                if (pass) fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", lo, c - 1, cls[lo]);
                n++;
            }
            lo = c;
        }
    }

    size_t name_bytes = 0, value_bytes = 0, max_name = 0;
    for (size_t i = 0; i < nents; i++) {
        size_t len = strlen(ents[i].name);
        if (len > max_name) max_name = len;
        name_bytes += len;
        value_bytes += ents[i].value_len;
    }
    if (name_bytes > 0xFFFF || value_bytes > 0xFFFF) ucd_die("entity pools exceed 16-bit offsets");
    fprintf(out, "\nMD_ENTITY_COUNT = %zu\nMD_ENTITY_MAX_NAME = %zu\nalign 8\nmd_entity_index:\n",
            nents, max_name);
    size_t no = 0, vo = 0;
    for (size_t i = 0; i < nents; i++) {
        size_t len = strlen(ents[i].name);
        fprintf(out, "    dw %zu\n    db %zu, %u\n    dw %zu, 0\n", no, len, ents[i].value_len, vo);
        no += len;
        vo += ents[i].value_len;
    }
    fputs("\nmd_entity_names:\n", out);
    for (size_t i = 0; i < nents; i++) fprintf(out, "    db '%s'\n", ents[i].name);
    fputs("\nmd_entity_values:\n", out);
    for (size_t i = 0; i < nents; i++) {
        fputs("    db ", out);
        for (unsigned j = 0; j < ents[i].value_len; j++)
            fprintf(out, "%s0x%02X", j ? ", " : "", ents[i].value[j]);
        fputc('\n', out);
    }
    ucd_close(out, argv[3]);
    return 0;
}

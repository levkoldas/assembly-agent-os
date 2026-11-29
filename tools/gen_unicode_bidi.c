/* Generate Unicode 18.0.0 Bidi_Class and Bidi_Paired_Bracket tables.
 *
 * usage: gen_unicode_bidi UCD_DIR OUTPUT.inc */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

static const struct {
    const char *name, *long_name;
} CLASSES[] = {
    {"L", "Left_To_Right"}, {"R", "Right_To_Left"}, {"AL", "Arabic_Letter"},
    {"EN", "European_Number"}, {"ES", "European_Separator"},
    {"ET", "European_Terminator"}, {"AN", "Arabic_Number"},
    {"CS", "Common_Separator"}, {"NSM", "Nonspacing_Mark"},
    {"BN", "Boundary_Neutral"}, {"B", "Paragraph_Separator"},
    {"S", "Segment_Separator"}, {"WS", "White_Space"}, {"ON", "Other_Neutral"},
    {"LRE", "Left_To_Right_Embedding"}, {"LRO", "Left_To_Right_Override"},
    {"RLE", "Right_To_Left_Embedding"}, {"RLO", "Right_To_Left_Override"},
    {"PDF", "Pop_Directional_Format"}, {"LRI", "Left_To_Right_Isolate"},
    {"RLI", "Right_To_Left_Isolate"}, {"FSI", "First_Strong_Isolate"},
    {"PDI", "Pop_Directional_Isolate"},
};

static unsigned char class_value(const char *name)
{
    for (size_t i = 0; i < sizeof CLASSES / sizeof CLASSES[0]; i++)
        if (!strcmp(name, CLASSES[i].name) || !strcmp(name, CLASSES[i].long_name))
            return (unsigned char)i;
    ucd_die("unknown Bidi_Class '%s'", name);
}

struct assign {
    uint32_t lo, hi;
    unsigned char value;
};

struct pair {
    uint32_t cp, other, kind;
};

static int by_pair(const void *a, const void *b)
{
    const struct pair *x = a, *y = b;
    if (x->cp != y->cp) return x->cp < y->cp ? -1 : 1;
    if (x->other != y->other) return x->other < y->other ? -1 : 1;
    return (x->kind > y->kind) - (x->kind < y->kind);
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_bidi";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_unicode_bidi UCD_DIR OUTPUT.inc\n");
        return 2;
    }
    const char *ucd = argv[1], *output = argv[2];
    unsigned char *values = ucd_alloc(UCD_CODEPOINTS); /* L */
    struct assign *missing = NULL, *explicit = NULL;
    size_t nmissing = 0, cmissing = 0, nexplicit = 0, cexplicit = 0;
    struct ucd_file f;
    char *line, *fields[3];
    ucd_open(&f, ucd, "DerivedBidiClass.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_trim(line);
        static const char tag[] = "# @missing:";
        if (!strncmp(raw, tag, strlen(tag))) {
            char *body = ucd_strip_comment(raw + strlen(tag));
            if (ucd_split(body, ';', fields, 2) != 2) ucd_die("bad @missing line");
            missing = ucd_grow(missing, &cmissing, nmissing + 1, sizeof *missing);
            ucd_range(fields[0], &missing[nmissing].lo, &missing[nmissing].hi);
            missing[nmissing++].value = class_value(fields[1]);
        } else if (*raw && *raw != '#') {
            char *body = ucd_strip_comment(raw);
            if (!strchr(body, ';')) continue;
            ucd_split(body, ';', fields, 2);
            explicit = ucd_grow(explicit, &cexplicit, nexplicit + 1, sizeof *explicit);
            ucd_range(fields[0], &explicit[nexplicit].lo, &explicit[nexplicit].hi);
            explicit[nexplicit++].value = class_value(fields[1]);
        }
    }
    for (size_t i = 0; i < nmissing; i++)
        memset(values + missing[i].lo, missing[i].value, missing[i].hi - missing[i].lo + 1);
    for (size_t i = 0; i < nexplicit; i++)
        memset(values + explicit[i].lo, explicit[i].value, explicit[i].hi - explicit[i].lo + 1);

    struct pair *brackets = NULL, *mirrors = NULL;
    size_t nb = 0, cb = 0, nm = 0, cm = 0;
    ucd_open(&f, ucd, "BidiBrackets.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 3) != 3 || strchr(fields[2], ';'))
            ucd_die("bad BidiBrackets line");
        brackets = ucd_grow(brackets, &cb, nb + 1, sizeof *brackets);
        brackets[nb++] = (struct pair){ucd_hex(fields[0]), ucd_hex(fields[1]),
                                       strcmp(fields[2], "o") ? 1u : 0u};
    }
    qsort(brackets, nb, sizeof *brackets, by_pair);
    ucd_open(&f, ucd, "BidiMirroring.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 2) != 2 || strchr(fields[1], ';'))
            ucd_die("bad BidiMirroring line");
        mirrors = ucd_grow(mirrors, &cm, nm + 1, sizeof *mirrors);
        mirrors[nm++] = (struct pair){ucd_hex(fields[0]), ucd_hex(fields[1]), 0};
    }
    qsort(mirrors, nm, sizeof *mirrors, by_pair);

    size_t nranges = 1;
    for (uint32_t cp = 1; cp < UCD_CODEPOINTS; cp++) nranges += values[cp] != values[cp - 1];

    FILE *out = ucd_create(output);
    fputs("; Generated from Unicode 18.0.0 UCD: DerivedBidiClass.txt and\n"
          "; BidiBrackets.txt. Do not edit by hand.\n\n", out);
    fprintf(out, "BIDI_RANGE_COUNT = %zu\nalign 16\nbidi_ranges:\n", nranges);
    uint32_t start = 0;
    for (uint32_t cp = 1; cp <= UCD_CODEPOINTS; cp++) {
        if (cp == UCD_CODEPOINTS || values[cp] != values[start]) {
            fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", start, cp - 1, values[start]);
            start = cp;
        }
    }
    fprintf(out, "\nBIDI_BRACKET_COUNT = %zu\nalign 16\nbidi_brackets:\n", nb);
    for (size_t i = 0; i < nb; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", brackets[i].cp, brackets[i].other, brackets[i].kind);
    fprintf(out, "\nBIDI_MIRROR_COUNT = %zu\nalign 16\nbidi_mirror_map:\n", nm);
    for (size_t i = 0; i < nm; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X\n", mirrors[i].cp, mirrors[i].other);
    ucd_close(out, output);
    return 0;
}

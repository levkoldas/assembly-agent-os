/* Generate the Unicode 18 case-mapping and casing-property tables.
 *
 * usage: gen_unicode_case UCD_DIR OUTPUT.inc
 *
 * UCD_DIR must contain UnicodeData.txt, SpecialCasing.txt, CaseFolding.txt and
 * DerivedCoreProperties.txt from the same Unicode release. */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

#define MAX_MAP 3

/* Code point -> full mapping (absent when n == 0 and !set). */
struct mapping {
    unsigned char set, n;
    uint32_t v[MAX_MAP];
};

static void parse_list(struct mapping *m, char *text)
{
    m->set = 1;
    m->n = 0;
    for (char *tok = strtok(text, " "); tok; tok = strtok(NULL, " ")) {
        if (m->n == MAX_MAP) ucd_die("mapping longer than %d code points", MAX_MAP);
        m->v[m->n++] = ucd_hex(tok);
    }
}

static void emit_table(FILE *out, const char *name, const char *upper, const struct mapping *map)
{
    size_t count = 0, pool = 0;
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; cp++) count += map[cp].set;
    fprintf(out, "CASE_%s_COUNT = %zu\nalign 16\ncase_%s_index:\n", upper, count, name);
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; cp++) {
        if (!map[cp].set) continue;
        fprintf(out, "    dd 0x%06X, %zu, %u\n", cp, pool, map[cp].n);
        pool += map[cp].n;
    }
    fprintf(out, "align 16\ncase_%s_pool:\n", name);
    size_t column = 0;
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; cp++) {
        for (unsigned i = 0; i < map[cp].n; i++) {
            fprintf(out, column ? ", 0x%04X" : "    dd 0x%04X", map[cp].v[i]);
            if (++column == 8) {
                fputc('\n', out);
                column = 0;
            }
        }
    }
    if (column) fputc('\n', out);
}

/* Merge overlapping or adjacent property ranges and mark them in flags. */
struct range {
    uint32_t lo, hi;
};

static int by_range(const void *a, const void *b)
{
    const struct range *x = a, *y = b;
    if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
    return (x->hi > y->hi) - (x->hi < y->hi);
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_case";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_unicode_case UCD_DIR OUTPUT.inc\n");
        return 2;
    }
    const char *ucd = argv[1], *output = argv[2];
    struct mapping *lower = ucd_alloc(UCD_CODEPOINTS * sizeof *lower);
    struct mapping *upper = ucd_alloc(UCD_CODEPOINTS * sizeof *upper);
    struct mapping *fold = ucd_alloc(UCD_CODEPOINTS * sizeof *fold);
    struct ucd_file f;
    char *line, *fields[16];

    ucd_open(&f, ucd, "UnicodeData.txt");
    while ((line = ucd_next(&f))) {
        if (ucd_split(line, ';', fields, 16) < 15) ucd_die("bad UnicodeData line");
        uint32_t cp = ucd_hex(fields[0]);
        if (*fields[13]) parse_list(&lower[cp], fields[13]);
        if (*fields[12]) parse_list(&upper[cp], fields[12]);
    }
    ucd_open(&f, ucd, "SpecialCasing.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 16) < 5) ucd_die("bad SpecialCasing line");
        if (*fields[4]) continue; /* Locale/context-specific entries are handled by the caller. */
        uint32_t cp = ucd_hex(fields[0]);
        if (*fields[1]) parse_list(&lower[cp], fields[1]);
        if (*fields[3]) parse_list(&upper[cp], fields[3]);
    }
    ucd_open(&f, ucd, "CaseFolding.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 16) < 3) ucd_die("bad CaseFolding line");
        /* C is common, F is full.  Simple (S) and Turkic (T) are not used by
         * default full case folding. */
        if (strcmp(fields[1], "C") && strcmp(fields[1], "F")) continue;
        parse_list(&fold[ucd_hex(fields[0])], fields[2]);
    }

    struct range *cased = NULL, *ignorable = NULL;
    size_t nc = 0, cc = 0, ni = 0, ci = 0;
    ucd_open(&f, ucd, "DerivedCoreProperties.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw || !strchr(raw, ';')) continue;
        ucd_split(raw, ';', fields, 2);
        struct range r;
        if (!strcmp(fields[1], "Cased")) {
            ucd_range(fields[0], &r.lo, &r.hi);
            cased = ucd_grow(cased, &cc, nc + 1, sizeof r);
            cased[nc++] = r;
        } else if (!strcmp(fields[1], "Case_Ignorable")) {
            ucd_range(fields[0], &r.lo, &r.hi);
            ignorable = ucd_grow(ignorable, &ci, ni + 1, sizeof r);
            ignorable[ni++] = r;
        }
    }
    if (!nc || !ni) ucd_die("Cased or Case_Ignorable not found");
    qsort(cased, nc, sizeof *cased, by_range);
    qsort(ignorable, ni, sizeof *ignorable, by_range);

    /* Property flags: bit 0 = Cased, bit 1 = Case_Ignorable, bit 7 = present. */
    unsigned char *flags = ucd_alloc(UCD_CODEPOINTS);
    for (size_t i = 0; i < nc; i++)
        for (uint32_t cp = cased[i].lo; cp <= cased[i].hi; cp++) flags[cp] = 0x80 | 1;
    for (size_t i = 0; i < ni; i++)
        for (uint32_t cp = ignorable[i].lo; cp <= ignorable[i].hi; cp++) flags[cp] |= 0x80 | 2;

    FILE *out = ucd_create(output);
    fputs("; Generated from Unicode 18.0.0 UCD: UnicodeData.txt,\n"
          "; SpecialCasing.txt, CaseFolding.txt and DerivedCoreProperties.txt.\n"
          "; Do not edit by hand.\n\n", out);
    emit_table(out, "lower", "LOWER", lower);
    emit_table(out, "upper", "UPPER", upper);
    emit_table(out, "fold", "FOLD", fold);

    size_t nranges = 0;
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; cp++)
        nranges += flags[cp] && !(cp && flags[cp - 1] == flags[cp]);
    fprintf(out, "\nCASE_PROP_RANGE_COUNT = %zu\nalign 16\ncase_prop_ranges:\n", nranges);
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; ) {
        if (!flags[cp]) {
            cp++;
            continue;
        }
        uint32_t lo = cp;
        while (cp + 1 < UCD_CODEPOINTS && flags[cp + 1] == flags[lo]) cp++;
        fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", lo, cp, flags[lo] & 3u);
        cp++;
    }
    ucd_close(out, output);
    return 0;
}

/* Generate Unicode 18.0.0 Sentence_Break ranges.
 *
 * usage: gen_unicode_sentence SentenceBreakProperty.txt OUTPUT.inc */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

static const char *const CLASSES[] = {
    NULL, "CR", "LF", "Extend", "Sep", "Format", "Sp", "Lower", "Upper",
    "OLetter", "Numeric", "ATerm", "SContinue", "STerm", "Close",
};

struct entry {
    uint32_t lo, hi, value;
};

static int by_entry(const void *a, const void *b)
{
    const struct entry *x = a, *y = b;
    if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
    if (x->hi != y->hi) return x->hi < y->hi ? -1 : 1;
    return (x->value > y->value) - (x->value < y->value);
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_sentence";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_unicode_sentence SentenceBreakProperty.txt OUTPUT.inc\n");
        return 2;
    }
    struct entry *e = NULL;
    size_t n = 0, cap = 0;
    struct ucd_file f;
    char *line, *fields[2];
    ucd_open(&f, NULL, argv[1]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 2) != 2) ucd_die("bad line in %s", f.path);
        uint32_t value = 0;
        for (uint32_t i = 1; i < sizeof CLASSES / sizeof CLASSES[0]; i++)
            if (!strcmp(fields[1], CLASSES[i])) value = i;
        if (!value) ucd_die("unknown Sentence_Break value '%s'", fields[1]);
        e = ucd_grow(e, &cap, n + 1, sizeof *e);
        ucd_range(fields[0], &e[n].lo, &e[n].hi);
        e[n++].value = value;
    }
    qsort(e, n, sizeof *e, by_entry);
    size_t m = 0;
    for (size_t i = 0; i < n; i++) {
        if (m && e[m - 1].value == e[i].value && e[m - 1].hi + 1 == e[i].lo) e[m - 1].hi = e[i].hi;
        else e[m++] = e[i];
    }
    FILE *out = ucd_create(argv[2]);
    fputs("; Generated from Unicode 18.0.0 SentenceBreakProperty.txt.\n"
          "; Do not edit by hand.\n\n", out);
    fprintf(out, "SB_RANGE_COUNT = %zu\nalign 16\nsb_ranges:\n", m);
    for (size_t i = 0; i < m; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", e[i].lo, e[i].hi, e[i].value);
    ucd_close(out, argv[2]);
    return 0;
}

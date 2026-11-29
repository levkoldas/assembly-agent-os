/* Generate Unicode 18.0.0 identifier-property ranges.
 *
 * usage: gen_unicode_ident DerivedCoreProperties.txt OUTPUT.inc */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

struct range {
    uint32_t lo, hi;
};

static int by_range(const void *a, const void *b)
{
    const struct range *x = a, *y = b;
    if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
    return (x->hi > y->hi) - (x->hi < y->hi);
}

static const struct {
    const char *prop, *name, *upper;
} PROPS[] = {
    {"XID_Start", "xid_start", "XID_START"},
    {"XID_Continue", "xid_continue", "XID_CONTINUE"},
    {"Default_Ignorable_Code_Point", "default_ignorable", "DEFAULT_IGNORABLE"},
};
#define NPROPS (sizeof PROPS / sizeof PROPS[0])

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_ident";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_unicode_ident DerivedCoreProperties.txt OUTPUT.inc\n");
        return 2;
    }
    struct range *items[NPROPS] = {0};
    size_t n[NPROPS] = {0}, cap[NPROPS] = {0};
    struct ucd_file f;
    char *line, *fields[2];
    ucd_open(&f, NULL, argv[1]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw || !strchr(raw, ';')) continue;
        ucd_split(raw, ';', fields, 2);
        for (size_t p = 0; p < NPROPS; p++) {
            if (strcmp(fields[1], PROPS[p].prop)) continue;
            items[p] = ucd_grow(items[p], &cap[p], n[p] + 1, sizeof **items);
            ucd_range(fields[0], &items[p][n[p]].lo, &items[p][n[p]].hi);
            n[p]++;
        }
    }
    FILE *out = ucd_create(argv[2]);
    fputs("; Generated from Unicode 18.0.0 DerivedCoreProperties.txt.\n"
          "; Do not edit by hand.\n\n", out);
    for (size_t p = 0; p < NPROPS; p++) {
        qsort(items[p], n[p], sizeof **items, by_range);
        size_t m = 0;
        for (size_t i = 0; i < n[p]; i++) {
            if (m && items[p][m - 1].hi + 1 == items[p][i].lo) items[p][m - 1].hi = items[p][i].hi;
            else items[p][m++] = items[p][i];
        }
        fprintf(out, "%s_RANGE_COUNT = %zu\nalign 16\n%s_ranges:\n", PROPS[p].upper, m, PROPS[p].name);
        for (size_t i = 0; i < m; i++)
            fprintf(out, "    dd 0x%06X, 0x%06X\n", items[p][i].lo, items[p][i].hi);
        fputc('\n', out);
    }
    ucd_close(out, argv[2]);
    return 0;
}

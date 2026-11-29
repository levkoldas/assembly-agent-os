/* Generate Unicode 18.0.0 line-break, East_Asian_Width and Pi/Pf tables.
 *
 * usage: gen_unicode_linebreak UCD_DIR LineBreak.txt EastAsianWidth.txt OUTPUT.inc
 *
 * UCD_DIR supplies UnicodeData.txt and emoji-data.txt. */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

static const char *const LB[] = {
    NULL, "BK", "CR", "LF", "CM", "NL", "SG", "WJ", "ZW", "GL", "SP", "ZWJ",
    "B2", "BA", "BB", "HY", "HH", "CB", "CL", "CP", "EX", "IN", "NS", "OP",
    "QU", "IS", "NU", "PO", "PR", "SY", "AI", "AK", "AL", "AP", "AS", "CJ",
    "EB", "EM", "H2", "H3", "HL", "ID", "JL", "JV", "JT", "RI", "SA", "VF",
    "VI", "XX",
};
enum { LB_PR = 28, LB_ID = 41, LB_XX = 49 };

static unsigned char lb_value(const char *name)
{
    for (unsigned i = 1; i < sizeof LB / sizeof LB[0]; i++)
        if (!strcmp(name, LB[i])) return (unsigned char)i;
    ucd_die("unknown Line_Break value '%s'", name);
}

struct pair {
    uint32_t lo, hi;
};
struct pairs {
    struct pair *v;
    size_t n, cap;
};

/* Append, merging with the previous range when adjacent. */
static void add_merged(struct pairs *p, uint32_t lo, uint32_t hi)
{
    if (p->n && p->v[p->n - 1].hi + 1 == lo) {
        p->v[p->n - 1].hi = hi;
        return;
    }
    p->v = ucd_grow(p->v, &p->cap, p->n + 1, sizeof *p->v);
    p->v[p->n++] = (struct pair){lo, hi};
}

static void fill(unsigned char *values, uint32_t lo, uint32_t hi, unsigned char v)
{
    memset(values + lo, v, hi - lo + 1);
}

/* Data lines of LineBreak.txt / EastAsianWidth.txt: "range ; value". */
static int next_assignment(struct ucd_file *f, uint32_t *lo, uint32_t *hi, char **value)
{
    char *line, *fields[3];
    while ((line = ucd_next(f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw || *raw == '@') continue;
        if (ucd_split(raw, ';', fields, 3) != 2) ucd_die("bad line in %s", f->path);
        ucd_range(fields[0], lo, hi);
        *value = fields[1];
        return 1;
    }
    return 0;
}

static unsigned char *read_ep(const char *ucd)
{
    unsigned char *ep = ucd_alloc(UCD_CODEPOINTS);
    struct ucd_file f;
    char *line, *fields[3];
    ucd_open(&f, ucd, "emoji-data.txt");
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 3) != 2) ucd_die("bad line in %s", f.path);
        if (strcmp(fields[1], "Extended_Pictographic")) continue;
        uint32_t lo, hi;
        ucd_range(fields[0], &lo, &hi);
        fill(ep, lo, hi, 1);
    }
    return ep;
}

static const struct pair WIDE_DEFAULTS[] = {
    {0x3400, 0x4DBF}, {0x4E00, 0x9FFF}, {0xF900, 0xFAFF},
    {0x20000, 0x2FFFD}, {0x30000, 0x3FFFD},
};
static const struct pair PICTO_DEFAULTS[] = {{0x1F000, 0x1FAFF}, {0x1FC00, 0x1FFFD}};

static void emit_values(FILE *out, const char *upper, const char *lower, const unsigned char *values)
{
    size_t n = 1;
    for (uint32_t cp = 1; cp < UCD_CODEPOINTS; cp++) n += values[cp] != values[cp - 1];
    fprintf(out, "%s_RANGE_COUNT = %zu\nalign 16\n%s_ranges:\n", upper, n, lower);
    uint32_t start = 0;
    for (uint32_t cp = 1; cp <= UCD_CODEPOINTS; cp++) {
        if (cp == UCD_CODEPOINTS || values[cp] != values[start]) {
            fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", start, cp - 1, values[start]);
            start = cp;
        }
    }
}

static void emit_pairs(FILE *out, const char *upper, const char *lower, const struct pairs *p)
{
    fprintf(out, "%s_RANGE_COUNT = %zu\nalign 16\n%s_ranges:\n", upper, p->n, lower);
    for (size_t i = 0; i < p->n; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X\n", p->v[i].lo, p->v[i].hi);
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_linebreak";
    if (argc != 5) {
        fprintf(stderr, "usage: gen_unicode_linebreak UCD_DIR LineBreak.txt EastAsianWidth.txt OUTPUT.inc\n");
        return 2;
    }
    const char *ucd = argv[1], *output = argv[4];
    struct ucd_file f;
    char *line, *fields[16], *value;
    uint32_t lo, hi;

    /* General categories: Pi, Pf, Mn/Mc and assigned code points. */
    struct pairs pi = {0}, pf = {0}, sa_mark = {0}, cnep = {0};
    unsigned char *assigned = ucd_alloc(UCD_CODEPOINTS);
    ucd_open(&f, ucd, "UnicodeData.txt");
    while ((line = ucd_next(&f))) {
        if (ucd_split(line, ';', fields, 16) < 3) ucd_die("bad UnicodeData line");
        uint32_t cp = ucd_hex(fields[0]);
        assigned[cp] = 1;
        if (!strcmp(fields[2], "Pi")) add_merged(&pi, cp, cp);
        else if (!strcmp(fields[2], "Pf")) add_merged(&pf, cp, cp);
        else if (!strcmp(fields[2], "Mn") || !strcmp(fields[2], "Mc")) add_merged(&sa_mark, cp, cp);
    }
    unsigned char *ep = read_ep(ucd);
    for (uint32_t cp = 0; cp < UCD_CODEPOINTS; cp++)
        if (ep[cp] && !assigned[cp]) add_merged(&cnep, cp, cp);

    /* Line_Break with the defaults stated by LineBreak.txt. */
    unsigned char *lb = ucd_alloc(UCD_CODEPOINTS), *explicit = ucd_alloc(UCD_CODEPOINTS);
    memset(lb, LB_XX, UCD_CODEPOINTS);
    for (size_t i = 0; i < sizeof WIDE_DEFAULTS / sizeof WIDE_DEFAULTS[0]; i++)
        fill(lb, WIDE_DEFAULTS[i].lo, WIDE_DEFAULTS[i].hi, LB_ID);
    for (size_t i = 0; i < sizeof PICTO_DEFAULTS / sizeof PICTO_DEFAULTS[0]; i++)
        fill(lb, PICTO_DEFAULTS[i].lo, PICTO_DEFAULTS[i].hi, LB_ID);
    fill(lb, 0x20A0, 0x20CF, LB_PR);
    ucd_open(&f, NULL, argv[2]);
    while (next_assignment(&f, &lo, &hi, &value)) {
        fill(lb, lo, hi, lb_value(value));
        fill(explicit, lo, hi, 1);
    }
    /* Unassigned Extended_Pictographic defaults to XX for LB30b. */
    for (size_t i = 0; i < sizeof PICTO_DEFAULTS / sizeof PICTO_DEFAULTS[0]; i++)
        for (uint32_t cp = PICTO_DEFAULTS[i].lo; cp <= PICTO_DEFAULTS[i].hi; cp++)
            if (lb[cp] == LB_ID && !explicit[cp] && ep[cp]) lb[cp] = LB_XX;

    /* East_Asian_Width flags: A = 1, H = 2, F/W = 4, N/Na = 0. */
    unsigned char *eaw = ucd_alloc(UCD_CODEPOINTS);
    for (size_t i = 0; i < sizeof WIDE_DEFAULTS / sizeof WIDE_DEFAULTS[0]; i++)
        fill(eaw, WIDE_DEFAULTS[i].lo, WIDE_DEFAULTS[i].hi, 4);
    ucd_open(&f, NULL, argv[3]);
    while (next_assignment(&f, &lo, &hi, &value)) {
        unsigned char flag;
        if (!strcmp(value, "A")) flag = 1;
        else if (!strcmp(value, "F") || !strcmp(value, "W")) flag = 4;
        else if (!strcmp(value, "H")) flag = 2;
        else if (!strcmp(value, "N") || !strcmp(value, "Na")) flag = 0;
        else ucd_die("unknown East_Asian_Width value '%s'", value);
        fill(eaw, lo, hi, flag);
    }

    FILE *out = ucd_create(output);
    fputs("; Generated from Unicode 18.0.0 UCD line-break, EAW and category data.\n"
          "; Do not edit by hand.\n\n", out);
    emit_values(out, "LB", "lb", lb);
    emit_values(out, "EAW", "eaw", eaw);
    emit_pairs(out, "PI", "pi", &pi);
    emit_pairs(out, "PF", "pf", &pf);
    emit_pairs(out, "SAMARK", "samark", &sa_mark);
    emit_pairs(out, "CNEP", "cnep", &cnep);
    ucd_close(out, output);
    return 0;
}

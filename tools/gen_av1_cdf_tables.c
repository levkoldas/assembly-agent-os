/* Extract the AV1 specification's normative default CDF tables.
 *
 * usage: gen_av1_cdf_tables SPEC.html OUTPUT.inc
 *
 * The tables in section 9 ("Default CDF tables") are reference data, not an
 * external implementation.  Every Default_*_Cdf initializer is parsed with its
 * declared dimensions, validated, and emitted as unsigned 16-bit FASM words in
 * row-major order.  The spec's cumulative values and the trailing adaptation
 * counter of every CDF row are preserved exactly.
 *
 * The parser is deliberately strict: it fails if the table list, any declared
 * shape, any value count, or the CDF row invariants differ from the expected
 * AV1 shape. */
#include "spec_html.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Value counts of every default CDF table, in specification order.  These are
 * the normative shapes; a mismatch means the HTML shape changed or a table was
 * added/removed, both of which require an explicit review of this tool. */
static const struct {
    const char *name;
    long long count;
} EXPECTED[] = {
    {"Default_Intra_Frame_Y_Mode_Cdf", 350},
    {"Default_Y_Mode_Cdf", 56},
    {"Default_Uv_Mode_Cfl_Not_Allowed_Cdf", 182},
    {"Default_Uv_Mode_Cfl_Allowed_Cdf", 195},
    {"Default_Angle_Delta_Cdf", 64},
    {"Default_Intrabc_Cdf", 3},
    {"Default_Partition_W8_Cdf", 20},
    {"Default_Partition_W16_Cdf", 44},
    {"Default_Partition_W32_Cdf", 44},
    {"Default_Partition_W64_Cdf", 44},
    {"Default_Partition_W128_Cdf", 36},
    {"Default_Tx_8x8_Cdf", 9},
    {"Default_Tx_16x16_Cdf", 12},
    {"Default_Tx_32x32_Cdf", 12},
    {"Default_Tx_64x64_Cdf", 12},
    {"Default_Txfm_Split_Cdf", 63},
    {"Default_Filter_Intra_Mode_Cdf", 6},
    {"Default_Filter_Intra_Cdf", 66},
    {"Default_Segment_Id_Cdf", 27},
    {"Default_Segment_Id_Predicted_Cdf", 9},
    {"Default_Mv_Class0_Hp_Cdf", 3},
    {"Default_Mv_Hp_Cdf", 3},
    {"Default_Mv_Sign_Cdf", 3},
    {"Default_Mv_Bit_Cdf", 30},
    {"Default_Mv_Class0_Bit_Cdf", 3},
    {"Default_New_Mv_Cdf", 18},
    {"Default_Zero_Mv_Cdf", 6},
    {"Default_Ref_Mv_Cdf", 18},
    {"Default_Drl_Mode_Cdf", 9},
    {"Default_Is_Inter_Cdf", 12},
    {"Default_Comp_Mode_Cdf", 15},
    {"Default_Skip_Mode_Cdf", 9},
    {"Default_Skip_Cdf", 9},
    {"Default_Comp_Ref_Cdf", 27},
    {"Default_Comp_Bwd_Ref_Cdf", 18},
    {"Default_Single_Ref_Cdf", 54},
    {"Default_Compound_Mode_Cdf", 72},
    {"Default_Interp_Filter_Cdf", 64},
    {"Default_Motion_Mode_Cdf", 88},
    {"Default_Mv_Joint_Cdf", 5},
    {"Default_Mv_Class_Cdf", 24},
    {"Default_Mv_Class0_Fr_Cdf", 20},
    {"Default_Mv_Fr_Cdf", 10},
    {"Default_Palette_Y_Size_Cdf", 56},
    {"Default_Palette_Uv_Size_Cdf", 56},
    {"Default_Palette_Size_2_Y_Color_Cdf", 15},
    {"Default_Palette_Size_3_Y_Color_Cdf", 20},
    {"Default_Palette_Size_4_Y_Color_Cdf", 25},
    {"Default_Palette_Size_5_Y_Color_Cdf", 30},
    {"Default_Palette_Size_6_Y_Color_Cdf", 35},
    {"Default_Palette_Size_7_Y_Color_Cdf", 40},
    {"Default_Palette_Size_8_Y_Color_Cdf", 45},
    {"Default_Palette_Size_2_Uv_Color_Cdf", 15},
    {"Default_Palette_Size_3_Uv_Color_Cdf", 20},
    {"Default_Palette_Size_4_Uv_Color_Cdf", 25},
    {"Default_Palette_Size_5_Uv_Color_Cdf", 30},
    {"Default_Palette_Size_6_Uv_Color_Cdf", 35},
    {"Default_Palette_Size_7_Uv_Color_Cdf", 40},
    {"Default_Palette_Size_8_Uv_Color_Cdf", 45},
    {"Default_Palette_Y_Mode_Cdf", 63},
    {"Default_Palette_Uv_Mode_Cdf", 6},
    {"Default_Delta_Q_Cdf", 5},
    {"Default_Delta_Lf_Cdf", 5},
    {"Default_Intra_Tx_Type_Set1_Cdf", 208},
    {"Default_Intra_Tx_Type_Set2_Cdf", 234},
    {"Default_Inter_Tx_Type_Set1_Cdf", 34},
    {"Default_Inter_Tx_Type_Set2_Cdf", 13},
    {"Default_Inter_Tx_Type_Set3_Cdf", 12},
    {"Default_Compound_Idx_Cdf", 18},
    {"Default_Comp_Group_Idx_Cdf", 18},
    {"Default_Compound_Type_Cdf", 66},
    {"Default_Inter_Intra_Cdf", 9},
    {"Default_Inter_Intra_Mode_Cdf", 15},
    {"Default_Wedge_Index_Cdf", 374},
    {"Default_Wedge_Inter_Intra_Cdf", 66},
    {"Default_Use_Obmc_Cdf", 66},
    {"Default_Comp_Ref_Type_Cdf", 15},
    {"Default_Uni_Comp_Ref_Cdf", 27},
    {"Default_Cfl_Sign_Cdf", 9},
    {"Default_Cfl_Alpha_Cdf", 102},
    {"Default_Use_Wiener_Cdf", 3},
    {"Default_Use_Sgrproj_Cdf", 3},
    {"Default_Restoration_Type_Cdf", 4},
    {"Default_Txb_Skip_Cdf", 780},
    {"Default_Eob_Pt_16_Cdf", 96},
    {"Default_Eob_Pt_32_Cdf", 112},
    {"Default_Eob_Pt_64_Cdf", 128},
    {"Default_Eob_Pt_128_Cdf", 144},
    {"Default_Eob_Pt_256_Cdf", 160},
    {"Default_Eob_Pt_512_Cdf", 88},
    {"Default_Eob_Pt_1024_Cdf", 96},
    {"Default_Eob_Extra_Cdf", 1080},
    {"Default_Dc_Sign_Cdf", 72},
    {"Default_Coeff_Base_Eob_Cdf", 640},
    {"Default_Coeff_Base_Cdf", 8400},
    {"Default_Coeff_Br_Cdf", 4200},
};
#define EXPECTED_N (sizeof EXPECTED / sizeof EXPECTED[0])

#define CDF_TOP 32768
#define CDF_COUNTER_MAX 32
#define VALUES_PER_LINE 16

static const char *skip_space(const char *p)
{
    while (isspace((unsigned char)*p)) p++;
    return p;
}

static const char *lit(const char *p, const char *s)
{
    size_t n = strlen(s);
    return strncmp(p, s, n) ? NULL : p + n;
}

/* <td[^>]*> */
static const char *td_open(const char *p)
{
    if (!(p = lit(p, "<td"))) return NULL;
    while (*p && *p != '>') p++;
    return *p ? p + 1 : NULL;
}

/* Collect integer constants defined by the specification's tables. */
static void load_constants(const char *text, struct sh_consts *c)
{
    static const char row[] = "<td><code class=\"language-plaintext highlighter-rouge\">";
    for (const char *p = text; (p = strstr(p, row)); ) {
        const char *name = p + strlen(row), *q = name;
        while (isalnum((unsigned char)*q) || *q == '_') q++;
        const char *after;
        if (q == name || !(after = lit(q, "</code></td>")) ||
            !(after = lit(skip_space(after), "<td style=\"text-align: center\">"))) {
            p++;
            continue;
        }
        const char *end = strstr(after, "</td>");
        if (!end) break;
        char *value = sh_strip_tags(after, (size_t)(end - after), 1);
        const char *vs = value, *ve = value + strlen(value);
        sh_trim(&vs, &ve);
        sh_const_setdefault(c, name, (size_t)(q - name), vs, (size_t)(ve - vs));
        free(value);
        p = end + strlen("</td>");
    }
    /* Enum-style tables such as the loop restoration type table give the
     * numeric value in an earlier column and the symbol name in the last. */
    for (const char *p = text; (p = strstr(p, "<tr>")); ) {
        const char *q = td_open(skip_space(p + 4)), *value, *value_end, *name, *name_end;
        if (!q) goto next;
        q = skip_space(q);
        if (!isdigit((unsigned char)*q)) goto next;
        while (isdigit((unsigned char)*q)) q++;
        if (!(q = lit(skip_space(q), "</td>")) || !(q = td_open(skip_space(q)))) goto next;
        value = q = skip_space(q);
        while (isdigit((unsigned char)*q)) q++;
        if (q == value) goto next;
        value_end = q;
        if (!(q = lit(skip_space(q), "</td>")) || !(q = td_open(skip_space(q)))) goto next;
        name = q = skip_space(q);
        if (!isupper((unsigned char)*q)) goto next;
        q++;
        while (isupper((unsigned char)*q) || isdigit((unsigned char)*q) || *q == '_') q++;
        if (q - name < 2) goto next;
        name_end = q;
        if (!(q = lit(skip_space(q), "</td>")) || !(q = lit(skip_space(q), "</tr>"))) goto next;
        sh_const_setdefault(c, name, (size_t)(name_end - name), value, (size_t)(value_end - value));
        p = q;
        continue;
    next:
        p += 4;
    }
}

static int is_word(int ch) { return isalnum(ch) || ch == '_'; }

/* \b(Default_[A-Za-z0-9_]+_Cdf)\s*((?:\[[^\]]*\]\s*)+)=\s*\{ */
static int match_decl(const char *plain, const char *p, const char **name_end,
                      const char **dims, const char **dims_end, const char **brace)
{
    if (p > plain && is_word((unsigned char)p[-1])) return 0;
    const char *q = p + strlen("Default_");
    while (is_word((unsigned char)*q)) q++;
    if (q - p < (long)strlen("Default_") + 5 || strncmp(q - 4, "_Cdf", 4)) return 0;
    *name_end = q;
    q = skip_space(q);
    if (*q != '[') return 0;
    *dims = q;
    while (*q == '[') {
        const char *close = strchr(q, ']');
        if (!close) return 0;
        q = skip_space(close + 1);
    }
    *dims_end = q;
    if (*q != '=') return 0;
    q = skip_space(q + 1);
    if (*q != '{') return 0;
    *brace = q;
    return 1;
}

static void check_rows(const struct sh_table *t)
{
    long long width = t->dims[t->ndims - 1];
    for (size_t r = 0; r * (size_t)width < t->count; r++) {
        const long long *row = t->values + r * (size_t)width;
        if (row[0] <= 0) sh_die("%s: row %zu starts at %lld", t->name, r, row[0]);
        if (width < 2 || row[width - 2] != CDF_TOP || row[width - 1] != 0)
            sh_die("%s: row %zu does not end with [%d, 0]", t->name, r, CDF_TOP);
        if (row[width - 1] > CDF_COUNTER_MAX)
            sh_die("%s: row %zu counter %lld exceeds %d", t->name, r, row[width - 1], CDF_COUNTER_MAX);
        for (long long i = 0; i < width - 3; i++)
            if (row[i] > row[i + 1])
                sh_die("%s: row %zu cumulative values decrease", t->name, r);
        for (long long i = 0; i < width; i++)
            if (row[i] < 0 || row[i] > CDF_TOP)
                sh_die("%s: row %zu has an out-of-range value", t->name, r);
    }
}

static size_t find_tables(const char *plain, const struct sh_consts *c, struct sh_table *tables)
{
    size_t n = 0;
    const char *p = plain;
    while ((p = strstr(p, "Default_"))) {
        const char *name_end, *dims, *dims_end, *brace;
        if (!match_decl(plain, p, &name_end, &dims, &dims_end, &brace)) {
            p++;
            continue;
        }
        if (n == EXPECTED_N) sh_die("%.*s: unexpected table (not in expected list)", (int)(name_end - p), p);
        struct sh_table *t = &tables[n];
        memset(t, 0, sizeof *t);
        t->name = sh_xrealloc(NULL, (size_t)(name_end - p) + 1);
        memcpy(t->name, p, (size_t)(name_end - p));
        t->name[name_end - p] = 0;
        int depth = 0;
        const char *end = brace;
        for (; *end; end++) {
            if (*end == '{') depth++;
            else if (*end == '}' && --depth == 0) break;
        }
        if (!*end) sh_die("%s: unterminated initializer", t->name);
        sh_parse_dims(t, dims, dims_end, c, SH_EXPR_AV1);
        sh_parse_initializer(t, brace, end + 1, c, 0);
        long long count = 1;
        for (int i = 0; i < t->ndims; i++) count *= t->dims[i];
        if ((size_t)count != t->count)
            sh_die("%s: declared shape has %lld entries but initializer has %zu values",
                   t->name, count, t->count);
        size_t k = 0;
        while (k < EXPECTED_N && strcmp(EXPECTED[k].name, t->name)) k++;
        if (k == EXPECTED_N) sh_die("%s: unexpected table (not in expected list)", t->name);
        if (EXPECTED[k].count != count)
            sh_die("%s: value count %lld != expected %lld (spec HTML shape changed?)",
                   t->name, count, EXPECTED[k].count);
        if (k != n) sh_die("tables are not in the expected specification order (%s)", t->name);
        check_rows(t);
        t->expr = sh_squash(dims, dims_end);
        n++;
        p = end + 1;
    }
    if (n != EXPECTED_N) sh_die("missing: %s", EXPECTED[n].name);
    return n;
}

static char *between(const char *text, const char *open, const char *close, int newlines)
{
    const char *s = strstr(text, open);
    if (!s) return NULL;
    s += strlen(open);
    const char *e = strstr(s, close);
    if (!e || (!newlines && memchr(s, '\n', (size_t)(e - s)))) return NULL;
    char *v = sh_strip_tags(s, (size_t)(e - s), 1);
    const char *vs = v, *ve = v + strlen(v);
    sh_trim(&vs, &ve);
    memmove(v, vs, (size_t)(ve - vs));
    v[ve - vs] = 0;
    return v;
}

int main(int argc, char **argv)
{
    sh_prog = "gen_av1_cdf_tables";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_av1_cdf_tables SPEC.html OUTPUT.inc\n");
        return 2;
    }
    size_t len;
    char *text = sh_read(argv[1], &len);
    struct sh_consts consts = {0};
    load_constants(text, &consts);
    const char *heading = "<h3 id=\"default-cdf-tables\">";
    char *start = strstr(text, heading);
    char *end = strstr(text, "<h3 id=\"quantizer-matrix-tables\">");
    if (!start) sh_die("section heading 'Default CDF tables' not found");
    if (!end || end <= start) sh_die("end of the default CDF tables section not found");
    char *plain = sh_strip_tags(start, (size_t)(end - start), 1);
    static struct sh_table tables[EXPECTED_N];
    size_t n = find_tables(plain, &consts, tables);

    char *title = between(text, "<title>", "</title>", 1);
    char *modified = between(text, "<em>Last modified: ", "</em>", 0);
    if (!title || !modified) sh_die("specification title or last-modified line not found");
    size_t section_line = sh_count_newlines(text, (size_t)(start - text)) + 1;
    size_t total = 0;
    for (size_t i = 0; i < n; i++) total += tables[i].count;

    struct sh_buf out = {0};
    sh_printf(&out, "; AV1 default CDF tables (AV1 specification section 9).\n"
                    "; Generated by tools/gen_av1_cdf_tables.c -- do not edit.\n"
                    "; Source title: %s\n"
                    "; Source last modified: %s\n"
                    "; Source section: \"Default CDF tables\" starting at line %zu\n"
                    "; Tables: %zu\n"
                    "; Values: %zu\n"
                    ";\n"
                    "; Each label is followed by unsigned 16-bit words in row-major order\n"
                    "; for the specification's declared dimensions.  Cumulative values are\n"
                    "; preserved exactly; the final word of every CDF row is the adaptation\n"
                    "; counter.  AV1_CDF_<TABLE>_DIM<n> gives each declared dimension and\n"
                    "; AV1_CDF_<TABLE>_COUNT gives the flattened value count.\n"
                    "\n"
                    "AV1_CDF_TABLE_COUNT = %zu\n"
                    "AV1_CDF_VALUE_COUNT = %zu\n"
                    "\n",
              title, modified, section_line, n, total, n, total);
    for (size_t i = 0; i < n; i++) {
        struct sh_table *t = &tables[i];
        char *stem = sh_label_stem(t->name);
        char upper[256];
        size_t sl = strlen(stem);
        if (sl >= sizeof upper) sh_die("%s: label too long", t->name);
        for (size_t k = 0; k <= sl; k++) upper[k] = (char)toupper((unsigned char)stem[k]);
        for (size_t j = 0; j < i; j++) {
            char *other = sh_label_stem(tables[j].name);
            if (!strcmp(other, stem)) sh_die("%s: label collision with %s", t->name, tables[j].name);
            free(other);
        }
        sh_printf(&out, "; ---------------------------------------------------------------------------\n");
        sh_printf(&out, "; %s%s\n;   ", t->name, t->expr);
        for (int d = 0; d < t->ndims; d++) sh_printf(&out, d ? " x %lld" : "%lld", t->dims[d]);
        sh_printf(&out, " = %zu values\n", t->count);
        for (int d = 0; d < t->ndims; d++) sh_printf(&out, "AV1_CDF_%s_DIM%d = %lld\n", upper, d, t->dims[d]);
        sh_printf(&out, "AV1_CDF_%s_COUNT = %zu\nalign 16\nav1_cdf_%s:\n", upper, t->count, stem);
        for (size_t v = 0; v < t->count; v += VALUES_PER_LINE) {
            sh_printf(&out, "    dw ");
            for (size_t k = v; k < t->count && k < v + VALUES_PER_LINE; k++)
                sh_printf(&out, k == v ? "%lld" : ",%lld", t->values[k]);
            sh_printf(&out, "\n");
        }
        sh_printf(&out, "assert ($ - av1_cdf_%s) = AV1_CDF_%s_COUNT * 2\n\n", stem, upper);
        free(stem);
    }
    /* The final table's blank separator is the file's terminating newline. */
    out.len--;
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %zu tables, %zu values\n", argv[2], n, total);
    return 0;
}

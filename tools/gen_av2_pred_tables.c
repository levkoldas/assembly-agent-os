/* Extract the AV2 v1.0.0 prediction tables (section 7.13) used only by
 * lib/media/av2_pred.asm.
 *
 * usage: gen_av2_pred_tables SPEC.html OUTPUT.inc ATTACHMENTS_DIR
 *
 * Dip_Weights (7.13.2.5), Warped_Filters (7.13.3.19) and Ext_Warped_Filters
 * (7.13.3.20) come from the normative attachments the spec links; every other
 * table is an in-text C declaration ("Name[ dims ] = { ... }") inside a code
 * block of the specification HTML.  Symbolic dimensions resolve through the
 * spec's constant table (section 3); the WEDGE_* direction names of
 * Wedge_Codebook resolve through Table 6.25 (wedgeAngle values and names).
 * Every declared shape and value count is checked against the expected count
 * and every value against the range of the emitted element type; any mismatch
 * or a missing/duplicated declaration is fatal. */
#include "spec_html.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum elem { E_I16, E_U16, E_I8, E_U8 };

static const struct {
    const char *name;   /* spec name */
    const char *file;   /* attachment, NULL = in-text declaration */
    const char *label;  /* FASM label */
    long long count;    /* expected value count */
    enum elem type;
} TABLES[] = {
    {"Dip_Weights", "dip_weights.h", "av2p_dip_weights", 6 * 64 * 11, E_I16},
    {"Dr_Interp_Filter", NULL, "av2p_dr_interp_filter", 32 * 4, E_I16},
    {"Mrl_Index_To_Delta", NULL, "av2p_mrl_index_to_delta", 4, E_I8},
    {"Ibp_Weights", NULL, "av2p_ibp_weights", 5 * 16, E_U8},
    {"Intra_Edge_Kernel", NULL, "av2p_intra_edge_kernel", 3 * 5, E_U8},
    {"Refinemv_Neighbors", NULL, "av2p_refinemv_neighbors", 24 * 2, E_I8},
    {"Warped_Filters", "warped_filters.h", "av2p_warped_filters", 449 * 8, E_I16},
    {"Ext_Warped_Filters", "ext_warped_filters.h", "av2p_ext_warped_filters", 65 * 6, E_I16},
    {"Wedge_Cos_Lut", NULL, "av2p_wedge_cos_lut", 20, E_I8},
    {"Wedge_Sin_Lut", NULL, "av2p_wedge_sin_lut", 20, E_I8},
    {"Pos_Dist_2_Bld_Weight", NULL, "av2p_pos_dist_2_bld_weight", 32, E_U8},
    {"Neg_Dist_2_Bld_Weight", NULL, "av2p_neg_dist_2_bld_weight", 32, E_U8},
    {"Wedge_Codebook", NULL, "av2p_wedge_codebook", 68 * 3, E_U8},
    {"Ii_Weights_1d", NULL, "av2p_ii_weights_1d", 128, E_U8},
    {"Cfl_Filters_420", NULL, "av2p_cfl_filters_420", 27, E_U8},
    {"Cfl_Filters_422", NULL, "av2p_cfl_filters_422", 9, E_U8},
    {"Division_Pow2_W", NULL, "av2p_division_pow2_w", 8, E_U16},
    {"Division_Pow2_O", NULL, "av2p_division_pow2_o", 8, E_U16},
    {"Division_Pow2_B", NULL, "av2p_division_pow2_b", 8, E_U16},
};
#define NTABLES (sizeof TABLES / sizeof TABLES[0])
#define VALUES_PER_LINE 16

static const char *skip_space(const char *p)
{
    while (isspace((unsigned char)*p)) p++;
    return p;
}

/* Copy text with C comments replaced by a space. */
static char *strip_comments(const char *s)
{
    size_t n = strlen(s);
    char *out = sh_xrealloc(NULL, n + 1), *o = out;
    while (*s) {
        if (s[0] == '/' && s[1] == '/') {
            while (*s && *s != '\n') s++;
            *o++ = ' ';
        } else if (s[0] == '/' && s[1] == '*') {
            const char *e = strstr(s + 2, "*/");
            if (!e) sh_die("unterminated comment");
            s = e + 2;
            *o++ = ' ';
        } else {
            *o++ = *s++;
        }
    }
    *o = 0;
    return out;
}

/* Parse "NAME [dims] = { ... }" starting at p (NAME already matched at p).
 * Returns 1 and fills t when the declaration is well formed. */
static int parse_decl(struct sh_table *t, const char *p, const struct sh_consts *c, int literal_only)
{
    p = skip_space(p + strlen(t->name));
    if (*p != '[') return 0;
    const char *dims = p;
    while (*p == '[') {
        const char *close = strchr(p, ']');
        if (!close) return 0;
        p = skip_space(close + 1);
    }
    const char *dims_end = p;
    if (*p != '=') return 0;
    p = skip_space(p + 1);
    if (*p != '{') return 0;
    const char *body = p;
    int depth = 0;
    for (; *p; p++) {
        if (*p == '{') depth++;
        else if (*p == '}' && --depth == 0) break;
    }
    if (!*p) sh_die("%s: unterminated initializer", t->name);
    sh_parse_dims(t, dims, dims_end, c, SH_EXPR_AV2);
    sh_parse_initializer(t, body, p + 1, c, literal_only);
    t->expr = sh_squash(dims, dims_end);
    return 1;
}

static void parse_attachment(struct sh_table *t, const char *path, const struct sh_consts *c)
{
    size_t len;
    char *raw = sh_read(path, &len);
    char *text = strip_comments(raw);
    free(raw);
    const char *p = skip_space(text);
    if (strncmp(p, t->name, strlen(t->name)) || !parse_decl(t, p, c, 0))
        sh_die("%s: attachment %s does not contain a matching declaration", t->name, path);
    free(text);
}

/* Find the single in-text declaration of t->name inside <pre> code blocks. */
static void parse_in_text(struct sh_table *t, const char *html, const struct sh_consts *c)
{
    int found = 0;
    for (const char *p = html; (p = strstr(p, "<pre")); p += 4) {
        if (p[4] != ' ' && p[4] != '>') continue;
        const char *e = strstr(p, "</pre>");
        if (!e) break; /* only the page script follows the last code block */
        char *code = sh_strip_tags(p, (size_t)(e - p), 1);
        size_t nl = strlen(t->name);
        for (const char *q = code; (q = strstr(q, t->name)); q += nl) {
            if (q > code && (isalnum((unsigned char)q[-1]) || q[-1] == '_')) continue;
            if (isalnum((unsigned char)q[nl]) || q[nl] == '_') continue;
            const char *r = skip_space(q + nl);
            if (*r != '[') continue;
            /* a declaration, not a use: the dimension groups end at '=' */
            const char *s = r;
            while (*s == '[') {
                const char *close = strchr(s, ']');
                if (!close) break;
                s = skip_space(close + 1);
            }
            if (*s != '=' || s[1] == '=') continue;
            struct sh_table tmp = {0};
            tmp.name = t->name;
            if (!parse_decl(&tmp, q, c, 0)) continue;
            if (found++) sh_die("%s: more than one declaration in the specification", t->name);
            *t = tmp;
        }
        free(code);
        p = e - 4;
    }
    if (!found) sh_die("%s: declaration not found in the specification", t->name);
}

/* Table 6.25 "wedgeAngle values and names": rows of value / WEDGE_* name. */
static void load_wedge_names(const char *html, struct sh_consts *c)
{
    const char *p = strstr(html, "id=\"table-wedge-angle\"");
    if (!p) sh_die("Table 6.25 (wedgeAngle values and names) not found");
    const char *end = strstr(p, "</table>");
    if (!end) sh_die("Table 6.25 is not terminated");
    int rows = 0;
    static const char td[] = "<td style=\"text-align: center\">";
    for (const char *q = p; (q = strstr(q, td)) && q < end; ) {
        const char *v = q + strlen(td), *ve = v;
        while (isdigit((unsigned char)*ve)) ve++;
        const char *n = strstr(ve, td);
        if (ve == v || !n || n > end) sh_die("Table 6.25: malformed row");
        n += strlen(td);
        const char *ne = n;
        while (isalnum((unsigned char)*ne) || *ne == '_') ne++;
        if (ne - n < 7 || strncmp(n, "WEDGE_", 6)) sh_die("Table 6.25: malformed name");
        if (atoi(v) != rows) sh_die("Table 6.25: values are not consecutive");
        sh_const_setdefault(c, n, (size_t)(ne - n), v, (size_t)(ve - v));
        rows++;
        q = ne;
    }
    if (rows != 20) sh_die("Table 6.25: %d rows, expected WEDGE_ANGLES = 20", rows);
}

int main(int argc, char **argv)
{
    sh_prog = "gen_av2_pred_tables";
    if (argc != 4) {
        fprintf(stderr, "usage: gen_av2_pred_tables SPEC.html OUTPUT.inc ATTACHMENTS_DIR\n");
        return 2;
    }
    size_t len;
    char *html = sh_read(argv[1], &len);
    struct sh_consts consts = {0};
    sh_load_av2_constants(html, &consts);
    load_wedge_names(html, &consts);

    struct sh_buf out = {0};
    sh_printf(&out, "; AV2 prediction tables (AV2 v1.0.0 specification section 7.13).\n"
                    "; Generated by tools/gen_av2_pred_tables.c from the specification text\n"
                    "; and its normative attachments -- do not edit.  Single owner:\n"
                    "; av2_pred.asm.  Values are row-major in the declared dimension order;\n"
                    "; element types: dw = i16 or u16, db = i8 or u8 (stated per table).\n");
    for (size_t k = 0; k < NTABLES; k++) {
        struct sh_table t = {0};
        t.name = (char *)TABLES[k].name;
        if (TABLES[k].file) {
            size_t pl = strlen(argv[3]) + 1 + strlen(TABLES[k].file) + 1;
            char *path = sh_xrealloc(NULL, pl);
            snprintf(path, pl, "%s/%s", argv[3], TABLES[k].file);
            parse_attachment(&t, path, &consts);
            free(path);
        } else {
            parse_in_text(&t, html, &consts);
        }
        long long prod = 1;
        for (int d = 0; d < t.ndims; d++) prod *= t.dims[d];
        if (prod != TABLES[k].count || (long long)t.count != TABLES[k].count)
            sh_die("%s: %zu values, declared %lld, expected %lld", t.name, t.count, prod,
                   TABLES[k].count);
        static const long long lo[] = {-32768, 0, -128, 0}, hi[] = {32767, 65535, 127, 255};
        static const char *tn[] = {"i16", "u16", "i8", "u8"};
        enum elem ty = TABLES[k].type;
        for (size_t i = 0; i < t.count; i++)
            if (t.values[i] < lo[ty] || t.values[i] > hi[ty])
                sh_die("%s: value %lld at %zu outside the element range", t.name, t.values[i], i);
        sh_printf(&out, "\n; %s%s %s (%s)\nalign 16\n%s:\n", t.name, t.expr, tn[ty],
                  TABLES[k].file ? TABLES[k].file : "spec text", TABLES[k].label);
        const char *dir = ty == E_I16 || ty == E_U16 ? "dw" : "db";
        for (size_t i = 0; i < t.count; i++) {
            if (i % VALUES_PER_LINE == 0) sh_printf(&out, "    %s ", dir);
            sh_printf(&out, "%lld%s", t.values[i],
                      (i % VALUES_PER_LINE == VALUES_PER_LINE - 1 || i + 1 == t.count) ? "\n" : ", ");
        }
        free(t.values);
        free(t.expr);
    }
    free(html);
    sh_write(argv[2], out.data, out.len);
    printf("%s: %zu tables\n", argv[2], NTABLES);
    return 0;
}

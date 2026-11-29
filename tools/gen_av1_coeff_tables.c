/* Extract the AV1 coefficient-syntax tables owned by lib/media/av1_coeffs.asm.
 *
 * usage: gen_av1_coeff_tables SPEC.html OUTPUT.inc
 *
 * Sources (AV1 Bitstream & Decoding Process Specification):
 *   - section 10.1 "Scan tables": every Default_Scan_*, Mrow_Scan_* and
 *     Mcol_Scan_* table named by get_scan (5.11.41);
 *   - section 8.3.2 CDF selection for coeff_base / coeff_br:
 *     Coeff_Base_Ctx_Offset[TX_SIZES_ALL][5][5], Sig_Ref_Diff_Offset[3][5][2]
 *     and Mag_Ref_Offset_With_Tx_Class[3][3][2].
 *
 * Each scan is validated as a permutation of 0..w*h-1 and every transpose
 * pair listed by the specification's scan-table section is checked with its
 * is_transpose() function.  Scans are emitted as u16 raster positions, the
 * context tables as u8.  The output is assembled by exactly one module. */
#include "spec_html.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct scan {
    const char *kind;   /* Default / Mrow / Mcol */
    int w, h;
    long long *v;
};

static struct scan scans[] = {
    {"Default", 4, 4, 0},  {"Mrow", 4, 4, 0},   {"Mcol", 4, 4, 0},
    {"Default", 4, 8, 0},  {"Mrow", 4, 8, 0},   {"Mcol", 4, 8, 0},
    {"Default", 8, 4, 0},  {"Mrow", 8, 4, 0},   {"Mcol", 8, 4, 0},
    {"Default", 8, 8, 0},  {"Mrow", 8, 8, 0},   {"Mcol", 8, 8, 0},
    {"Default", 8, 16, 0}, {"Mrow", 8, 16, 0},  {"Mcol", 8, 16, 0},
    {"Default", 16, 8, 0}, {"Mrow", 16, 8, 0},  {"Mcol", 16, 8, 0},
    {"Default", 16, 16, 0},{"Mrow", 16, 16, 0}, {"Mcol", 16, 16, 0},
    {"Default", 4, 16, 0}, {"Mrow", 4, 16, 0},  {"Mcol", 4, 16, 0},
    {"Default", 16, 4, 0}, {"Mrow", 16, 4, 0},  {"Mcol", 16, 4, 0},
    {"Default", 16, 32, 0},{"Default", 32, 16, 0},{"Default", 32, 32, 0},
    {"Default", 8, 32, 0}, {"Default", 32, 8, 0},
};
#define NSCANS (sizeof scans / sizeof scans[0])

/* Values of the brace initializer that follows the definition "NAME[ ... ] = {"
 * in the tag-stripped text; the declaration text between NAME and '{' may only
 * hold the dimension list and '='. */
static long long *table_values(const char *text, const char *name, long long expect)
{
    size_t nlen = strlen(name);
    for (const char *p = text; (p = strstr(p, name)); p += nlen) {
        if (p > text && (p[-1] == '_' || (p[-1] >= 'A' && p[-1] <= 'z'))) continue;
        const char *q = p + nlen;
        if (*q != '[') continue;
        const char *brace = strchr(q, '{');
        if (!brace) break;
        const char *eq = NULL;
        int ok = 1;
        for (const char *r = q; r < brace; r++) {
            char ch = *r;
            if (ch == '=') eq = r;
            else if (!(ch == '[' || ch == ']' || ch == ' ' || ch == '_' ||
                       (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z'))) {
                ok = 0;
                break;
            }
        }
        if (!ok || !eq) continue;
        int depth = 0;
        const char *end = brace;
        for (; *end; end++) {
            if (*end == '{') depth++;
            else if (*end == '}' && --depth == 0) break;
        }
        if (depth != 0) sh_die("%s: unterminated initializer", name);
        long long count;
        long long *vals = sh_ints(brace, end, &count);
        if (count != expect) sh_die("%s: %lld values, expected %lld", name, count, expect);
        return vals;
    }
    sh_die("%s: definition not found", name);
}

static struct scan *find_scan(const char *kind, int w, int h)
{
    for (size_t i = 0; i < NSCANS; i++)
        if (!strcmp(scans[i].kind, kind) && scans[i].w == w && scans[i].h == h) return &scans[i];
    sh_die("%s_Scan_%dx%d: not extracted", kind, w, h);
}

/* The specification's is_transpose(): T_wxh against T_hxw. */
static void check_transpose(const char *ka, int w, int h, const char *kb)
{
    const struct scan *a = find_scan(ka, w, h), *b = find_scan(kb, h, w);
    for (int pos = 0; pos < w * h; pos++) {
        long long x1 = a->v[pos] % w, y1 = a->v[pos] / w;
        long long x2 = b->v[pos] % h, y2 = b->v[pos] / h;
        if (x1 != y2 || y1 != x2)
            sh_die("%s_Scan_%dx%d is not the transpose of %s_Scan_%dx%d", ka, w, h, kb, h, w);
    }
}

static void emit_u8(struct sh_buf *out, const char *label, const long long *v, long long n, int row)
{
    sh_printf(out, "align 16\n%s:\n", label);
    for (long long i = 0; i < n; i += row) {
        sh_printf(out, "    db ");
        for (long long k = i; k < i + row && k < n; k++) {
            if (v[k] < 0 || v[k] > 255) sh_die("%s: value %lld out of u8 range", label, v[k]);
            sh_printf(out, k == i ? "%lld" : ",%lld", v[k]);
        }
        sh_printf(out, "\n");
    }
    sh_printf(out, "assert ($ - %s) = %lld\n\n", label, n);
}

int main(int argc, char **argv)
{
    sh_prog = "gen_av1_coeff_tables";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_av1_coeff_tables SPEC.html OUTPUT.inc\n");
        return 2;
    }
    size_t len;
    char *html = sh_read(argv[1], &len);
    char *text = sh_strip_tags(html, len, 1);

    char name[64];
    for (size_t i = 0; i < NSCANS; i++) {
        struct scan *s = &scans[i];
        long long n = (long long)s->w * s->h;
        snprintf(name, sizeof name, "%s_Scan_%dx%d", s->kind, s->w, s->h);
        s->v = table_values(text, name, n);
        char *seen = calloc((size_t)n, 1);
        if (!seen) sh_die("out of memory");
        for (long long k = 0; k < n; k++) {
            if (s->v[k] < 0 || s->v[k] >= n || seen[s->v[k]]) sh_die("%s: not a permutation", name);
            seen[s->v[k]] = 1;
        }
        free(seen);
    }
    /* Transpose pairs listed in the scan-table section. */
    check_transpose("Default", 4, 8, "Default");
    check_transpose("Default", 16, 32, "Default");
    check_transpose("Default", 16, 4, "Default");
    check_transpose("Default", 16, 8, "Default");
    check_transpose("Default", 32, 8, "Default");
    check_transpose("Mcol", 4, 4, "Mrow");
    check_transpose("Mcol", 4, 8, "Mrow");
    check_transpose("Mcol", 8, 8, "Mrow");
    check_transpose("Mcol", 16, 8, "Mrow");
    check_transpose("Mcol", 16, 16, "Mrow");
    check_transpose("Mcol", 16, 4, "Mrow");
    check_transpose("Mrow", 4, 4, "Mcol");
    check_transpose("Mrow", 4, 8, "Mcol");
    check_transpose("Mrow", 8, 8, "Mcol");
    check_transpose("Mrow", 16, 8, "Mcol");
    check_transpose("Mrow", 16, 16, "Mcol");
    check_transpose("Mrow", 16, 4, "Mcol");

    long long *cbco = table_values(text, "Coeff_Base_Ctx_Offset", 19 * 5 * 5);
    long long *srdo = table_values(text, "Sig_Ref_Diff_Offset", 3 * 5 * 2);
    long long *mro = table_values(text, "Mag_Ref_Offset_With_Tx_Class", 3 * 3 * 2);

    struct sh_buf out = {0};
    sh_printf(&out, "; av1_coeff_tables.inc - generated by tools/gen_av1_coeff_tables.c\n"
                    "; Source: AV1 Bitstream & Decoding Process Specification, scan tables\n"
                    "; (Additional tables) used by get_scan (5.11.41), and the coefficient\n"
                    "; context tables of the CDF selection process (8.3.2).  Scans are u16\n"
                    "; raster positions (w * y + x); context tables are u8.  Assembled only by\n"
                    "; lib/media/av1_coeffs.asm.\n\n");
    for (size_t i = 0; i < NSCANS; i++) {
        const struct scan *s = &scans[i];
        long long n = (long long)s->w * s->h;
        char label[48];
        snprintf(label, sizeof label, "av1_scan_%s_%dx%d", s->kind, s->w, s->h);
        for (char *c = label; *c; c++)
            if (*c >= 'A' && *c <= 'Z') *c = (char)(*c - 'A' + 'a');
        sh_printf(&out, "align 16\n%s:\n", label);
        for (long long k = 0; k < n; k += 16) {
            sh_printf(&out, "    dw ");
            for (long long j = k; j < k + 16 && j < n; j++)
                sh_printf(&out, j == k ? "%lld" : ",%lld", s->v[j]);
            sh_printf(&out, "\n");
        }
        sh_printf(&out, "assert ($ - %s) = %lld\n\n", label, n * 2);
    }
    sh_printf(&out, "; Coeff_Base_Ctx_Offset[TX_SIZES_ALL][5][5]\n");
    emit_u8(&out, "av1_coeff_base_ctx_offset", cbco, 19 * 25, 25);
    sh_printf(&out, "; Sig_Ref_Diff_Offset[3][SIG_REF_DIFF_OFFSET_NUM][2] (row, col)\n");
    emit_u8(&out, "av1_sig_ref_diff_offset", srdo, 30, 10);
    sh_printf(&out, "; Mag_Ref_Offset_With_Tx_Class[3][3][2] (row, col)\n");
    emit_u8(&out, "av1_mag_ref_offset", mro, 18, 6);
    out.len--;
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %zu scans\n", argv[2], NSCANS);
    for (size_t i = 0; i < NSCANS; i++) free(scans[i].v);
    free(cbco);
    free(srdo);
    free(mro);
    free(text);
    free(html);
    return 0;
}

/* Extract the AV2 v1.0.0 specification's normative default CDF tables.
 *
 * usage: gen_av2_cdf_tables SPEC.html OUTPUT.inc ATTACHMENTS_DIR
 *
 * Section 9.3 of the AV2 specification lists every Default_*_Cdf variable and
 * links it to a header file under attachments/.  The header files are part of
 * the specification, not an external implementation, so they are the
 * normative source for the values.  Each initializer is parsed with its
 * declared dimensions, validated, and emitted as unsigned 16-bit FASM words in
 * row-major order.  An AV2 row for N symbols (8.2.6) stores the N-1
 * cumulative values, cdf[N-1] = the constant adaptation rate index into
 * Para_Adjustment_List, then cdf[N] = the use counter (0 in every default);
 * all of them are preserved exactly.
 *
 * The parser is deliberately strict: it fails if the table list, any declared
 * shape, any value count, or the CDF row invariants differ from the expected
 * AV2 shape.  A table whose attachment is missing or cannot be parsed is
 * reported and never guessed. */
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
    {"Default_Mv_Joint_Adaptive_Cdf", 5},
    {"Default_Amvd_Indices_Cdf", 18},
    {"Default_Shell_Offset_Low_Class_Cdf", 6},
    {"Default_Shell_Offset_Class2_Cdf", 3},
    {"Default_Shell_Offset_Other_Class_Cdf", 48},
    {"Default_Col_Mv_Greater_Cdf", 6},
    {"Default_Col_Mv_Index_Cdf", 12},
    {"Default_Joint_Shell_Set_Cdf", 3},
    {"Default_Joint_Shell0_Class0_Cdf", 6},
    {"Default_Joint_Shell1_Class0_Cdf", 7},
    {"Default_Joint_Shell3_Class0_Cdf", 8},
    {"Default_Joint_Shell4_Class0_Cdf", 8},
    {"Default_Joint_Shell5_Class0_Cdf", 9},
    {"Default_Joint_Shell6_Class0_Cdf", 9},
    {"Default_Joint_Shell0_Class1_Cdf", 7},
    {"Default_Joint_Shell1_Class1_Cdf", 7},
    {"Default_Joint_Shell3_Class1_Cdf", 8},
    {"Default_Joint_Shell4_Class1_Cdf", 9},
    {"Default_Joint_Shell5_Class1_Cdf", 9},
    {"Default_Joint_Shell6_Class1_Cdf", 9},
    {"Default_Joint_Shell_Last_Two_Classes_Cdf", 3},
    {"Default_Use_Bawp_Cdf", 3},
    {"Default_Use_Bawp_Chroma_Cdf", 3},
    {"Default_Do_Square_Split_Cdf", 48},
    {"Default_Explicit_Bawp_Cdf", 9},
    {"Default_Explicit_Bawp_Scale_Cdf", 3},
    {"Default_Tip_Mode_Cdf", 9},
    {"Default_Most_Probable_Stx_Set_Cdf", 8},
    {"Default_Most_Probable_Stx_Set_Adst_Cdf", 5},
    {"Default_Use_Refinemv_Cdf", 72},
    {"Default_Cctx_Type_Cdf", 8},
    {"Default_Warp_Mv_Cdf", 3},
    {"Default_Is_Warp_Cdf", 15},
    {"Default_Warp_With_Mvd_Cdf", 3},
    {"Default_Warp_Idx_Cdf", 9},
    {"Default_Jmvd_Scale_Mode_Cdf", 6},
    {"Default_Jmvd_Adaptive_Scale_Mode_Cdf", 4},
    {"Default_Cwp_Idx_Cdf", 12},
    {"Default_Fsc_Mode_Cdf", 72},
    {"Default_Y_Mode_Set_Cdf", 5},
    {"Default_Y_Mode_Index_Cdf", 27},
    {"Default_Y_Mode_Offset_Cdf", 21},
    {"Default_Uv_Mode_Cfl_Not_Allowed_Cdf", 18},
    {"Default_Is_Cfl_Cdf", 9},
    {"Default_Mrl_Index_Cdf", 15},
    {"Default_Ccso_Blk_Cdf", 36},
    {"Default_Intrabc_Mode_Cdf", 3},
    {"Default_Intrabc_Precision_Cdf", 3},
    {"Default_Intrabc_Cdf", 9},
    {"Default_Do_Split_Cdf", 384},
    {"Default_Rect_Type_Cdf", 384},
    {"Default_Do_Ext_Partition_Cdf", 384},
    {"Default_Tx_Do_Partition_Cdf", 108},
    {"Default_Tx_Partition_Type_Reduced_Cdf", 448},
    {"Default_Tx_2or3_Partition_Type_Cdf", 24},
    {"Default_Tx_Partition_Type_Cdf", 448},
    {"Default_Segment_Id_Cdf", 27},
    {"Default_Segment_Id_Ext_Cdf", 27},
    {"Default_Seg_Id_Ext_Flag_Cdf", 9},
    {"Default_Segment_Id_Predicted_Cdf", 9},
    {"Default_Skip_Drl_Mode_Cdf", 9},
    {"Default_Tip_Drl_Mode_Cdf", 9},
    {"Default_Single_Mode_Cdf", 20},
    {"Default_Drl_Mode_Cdf", 45},
    {"Default_Comp_Mode_Cdf", 15},
    {"Default_Is_Inter_Cdf", 12},
    {"Default_Skip_Mode_Cdf", 9},
    {"Default_Skip_Cdf", 18},
    {"Default_Single_Ref_Cdf", 54},
    {"Default_Comp_Ref0_Cdf", 54},
    {"Default_Comp_Ref1_Cdf", 108},
    {"Default_Is_Joint_Cdf", 6},
    {"Default_Compound_Mode_Non_Joint_Cdf", 30},
    {"Default_Compound_Mode_Same_Refs_Cdf", 25},
    {"Default_Use_Optflow_Cdf", 6},
    {"Default_Interp_Filter_Cdf", 64},
    {"Default_Use_Most_Probable_Precision_Cdf", 9},
    {"Default_Pb_Mv_Precision_Cdf", 24},
    {"Default_Identity_Row_Y_Cdf", 16},
    {"Default_Palette_Y_Size_Cdf", 8},
    {"Default_Palette_Y_Mode_Cdf", 3},
    {"Default_Palette_Size_2_Y_Color_Cdf", 15},
    {"Default_Palette_Size_3_Y_Color_Cdf", 20},
    {"Default_Palette_Size_4_Y_Color_Cdf", 25},
    {"Default_Palette_Size_5_Y_Color_Cdf", 30},
    {"Default_Palette_Size_6_Y_Color_Cdf", 35},
    {"Default_Palette_Size_7_Y_Color_Cdf", 40},
    {"Default_Palette_Size_8_Y_Color_Cdf", 45},
    {"Default_Delta_Q_Cdf", 9},
    {"Default_Intra_Tx_Type_Set1_Cdf", 24},
    {"Default_Intra_Tx_Type_Set2_Cdf", 9},
    {"Default_Sec_Tx_Type_Cdf", 50},
    {"Default_Inter_Tx_Type_Set1_Cdf", 18},
    {"Default_Inter_Tx_Type_Index_Set1_Cdf", 27},
    {"Default_Inter_Tx_Type_Index_Set2_Cdf", 27},
    {"Default_Inter_Tx_Type_Offset_Set1_Cdf", 27},
    {"Default_Inter_Tx_Type_Offset_Set2_Cdf", 15},
    {"Default_Inter_Tx_Type_Set2_Cdf", 9},
    {"Default_Inter_Tx_Type_Set3_Cdf", 36},
    {"Default_Inter_Tx_Type_Set4_Cdf", 60},
    {"Default_Comp_Group_Idx_Cdf", 36},
    {"Default_Compound_Type_Cdf", 3},
    {"Default_Inter_Intra_Cdf", 12},
    {"Default_Warp_Inter_Intra_Cdf", 12},
    {"Default_Inter_Intra_Mode_Cdf", 20},
    {"Default_Wedge_Quad_Cdf", 5},
    {"Default_Wedge_Angle_Cdf", 24},
    {"Default_Wedge_Dist1_Cdf", 5},
    {"Default_Wedge_Dist2_Cdf", 4},
    {"Default_Wedge_Inter_Intra_Cdf", 3},
    {"Default_Warp_Precision_Cdf", 87},
    {"Default_Warp_Delta_Param_Low_Cdf", 18},
    {"Default_Warp_Delta_Param_High_Cdf", 18},
    {"Default_Warp_Delta_Param_Sign_Cdf", 3},
    {"Default_Use_Local_Warp_Cdf", 12},
    {"Default_Use_Extend_Warp_Cdf", 9},
    {"Default_Cfl_Sign_Cdf", 9},
    {"Default_Cfl_Alpha_Cdf", 54},
    {"Default_Cfl_Mhccp_Cdf", 3},
    {"Default_Cfl_Index_Cdf", 3},
    {"Default_Use_Wiener_Ns_Cdf", 3},
    {"Default_Wiener_Ns_Length_Cdf", 6},
    {"Default_Wiener_Ns_Uv_Sym_Cdf", 3},
    {"Default_Wiener_Ns_Base_Cdf", 5},
    {"Default_Use_Pc_Wiener_Cdf", 3},
    {"Default_Flex_Restoration_Type_Cdf", 27},
    {"Default_Txb_Skip_Cdf", 1200},
    {"Default_V_Txb_Skip_Cdf", 144},
    {"Default_Eob_Pt_16_Cdf", 72},
    {"Default_Eob_Pt_32_Cdf", 84},
    {"Default_Eob_Pt_64_Cdf", 96},
    {"Default_Eob_Pt_128_Cdf", 108},
    {"Default_Eob_Pt_256_Cdf", 108},
    {"Default_Eob_Pt_512_Cdf", 108},
    {"Default_Eob_Pt_1024_Cdf", 108},
    {"Default_Eob_Extra_Cdf", 12},
    {"Default_Idtx_Sign_Cdf", 324},
    {"Default_Coeff_Base_Idtx_Cdf", 420},
    {"Default_Coeff_Br_Idtx_Cdf", 420},
    {"Default_Coeff_Base_Bob_Cdf", 144},
    {"Default_Dc_Sign_Cdf", 144},
    {"Default_Coeff_Base_Ph_Cdf", 100},
    {"Default_Do_Uneven_4way_Partition_Cdf", 384},
    {"Default_Cfl_Mh_Dir_Cdf", 16},
    {"Default_Use_Dip_Cdf", 9},
    {"Default_Dip_Mode_Cdf", 7},
    {"Default_Coeff_Base_Lf_Cdf", 9240},
    {"Default_Coeff_Base_Lf_Uv_Cdf", 336},
    {"Default_Coeff_Base_Cdf", 4000},
    {"Default_Coeff_Base_Uv_Cdf", 240},
    {"Default_Coeff_Br_Cdf", 140},
    {"Default_Coeff_Br_Lf_Cdf", 280},
    {"Default_Coeff_Base_Lf_Eob_Cdf", 480},
    {"Default_Coeff_Base_Eob_Cdf", 320},
    {"Default_Coeff_Br_Uv_Cdf", 80},
    {"Default_Coeff_Base_Lf_Eob_Uv_Cdf", 96},
    {"Default_Coeff_Base_Eob_Uv_Cdf", 64},
    {"Default_Use_Dpcm_Y_Cdf", 3},
    {"Default_Dpcm_Mode_Y_Cdf", 3},
    {"Default_Use_Dpcm_UV_Cdf", 3},
    {"Default_Dpcm_Mode_UV_Cdf", 3},
    {"Default_Morph_Pred_Cdf", 9},
    {"Default_Region_Type_Cdf", 12},
    {"Default_Tip_Pred_Mode_Cdf", 3},
    {"Default_Intra_Tx_Type_Long_Cdf", 20},
    {"Default_Inter_Tx_Type_Long_Cdf", 60},
    {"Default_Is_Long_Side_Dct_Cdf", 6},
    {"Default_Cdef_Index0_Cdf", 12},
    {"Default_Cdef_Index_Minus1_With3_Cdf", 3},
    {"Default_Cdef_Index_Minus1_With4_Cdf", 4},
    {"Default_Cdef_Index_Minus1_With5_Cdf", 5},
    {"Default_Cdef_Index_Minus1_With6_Cdf", 6},
    {"Default_Cdef_Index_Minus1_With7_Cdf", 7},
    {"Default_Cdef_Index_Minus1_With8_Cdf", 8},
    {"Default_Use_Amvd_Cdf", 81},
    {"Default_Mrl_Sec_Index_Cdf", 9},
    {"Default_Lossless_Tx_Size_Cdf", 24},
    {"Default_Lossless_Inter_Tx_Type_Cdf", 3},
    {"Default_Use_Gdf_Cdf", 3},
    {"Default_Bru_Mode_Cdf", 4},
};
#define EXPECTED_N (sizeof EXPECTED / sizeof EXPECTED[0])

#define CDF_TOP 32768
/* Rows of Para_Adjustment_List (attachment para_adjustment_list.h). */
#define NUM_PARA_COMBINATIONS 125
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

static void check_rows(const struct sh_table *t)
{
    long long width = t->dims[t->ndims - 1];
    for (size_t r = 0; r * (size_t)width < t->count; r++) {
        const long long *row = t->values + r * (size_t)width;
        if (width < 3) sh_die("%s: row %zu is too short for a CDF row", t->name, r);
        if (row[width - 1] != 0)
            sh_die("%s: row %zu does not end with a zero use counter", t->name, r);
        if (row[width - 2] < 0 || row[width - 2] >= NUM_PARA_COMBINATIONS)
            sh_die("%s: row %zu has an out-of-range adaptation rate index %lld",
                   t->name, r, row[width - 2]);
        long long ncdf = width - 2;
        if (row[0] <= 0) sh_die("%s: row %zu starts at %lld", t->name, r, row[0]);
        for (long long i = 0; i + 1 < ncdf; i++)
            if (row[i] >= row[i + 1])
                sh_die("%s: row %zu cumulative values are not strictly increasing", t->name, r);
        for (long long i = 0; i < ncdf; i++)
            if (row[i] < 0 || row[i] >= CDF_TOP)
                sh_die("%s: row %zu has a cumulative value outside [1, %d)", t->name, r, CDF_TOP);
    }
}

static size_t find_tables(const char *section, const struct sh_consts *c,
                          const char *attachments, struct sh_table *tables)
{
    static const char code[] = "<code>Default_";
    size_t n = 0;
    for (const char *p = section; (p = strstr(p, code)); p++) {
        const char *name = p + strlen("<code>"), *q = name + strlen("Default_");
        while (isalnum((unsigned char)*q) || *q == '_') q++;
        const char *name_end = q, *file, *file_end;
        if (name_end - name < (long)strlen("Default_") + 5 || strncmp(name_end - 4, "_Cdf", 4)) continue;
        if (!(q = lit(q, "</code>"))) continue;
        if (!(q = lit(skip_space(q), "is defined in the"))) continue;
        if (!(q = lit(skip_space(q), "<a href=\"./attachments/"))) continue;
        file = q;
        while (isalnum((unsigned char)*q) || *q == '_') q++;
        if (q == file || !(file_end = lit(q, ".h")) || !lit(file_end, "\">")) continue;
        if (n == EXPECTED_N)
            sh_die("%.*s: unexpected table (not in expected list)", (int)(name_end - name), name);
        struct sh_table *t = &tables[n];
        memset(t, 0, sizeof *t);
        t->name = sh_xrealloc(NULL, (size_t)(name_end - name) + 1);
        memcpy(t->name, name, (size_t)(name_end - name));
        t->name[name_end - name] = 0;
        size_t path_len = strlen(attachments) + 1 + (size_t)(file_end - file) + 1;
        char *path = sh_xrealloc(NULL, path_len);
        snprintf(path, path_len, "%s/%.*s", attachments, (int)(file_end - file), file);
        sh_parse_attachment(t, path, c);
        free(path);
        long long count = 1;
        for (int i = 0; i < t->ndims; i++) count *= t->dims[i];
        if ((size_t)count != t->count)
            sh_die("%s: declared shape has %lld entries but initializer has %zu values",
                   t->name, count, t->count);
        size_t k = 0;
        while (k < EXPECTED_N && strcmp(EXPECTED[k].name, t->name)) k++;
        if (k == EXPECTED_N) sh_die("%s: unexpected table (not in expected list)", t->name);
        if (EXPECTED[k].count != count)
            sh_die("%s: value count %lld != expected %lld (spec or attachment shape changed?)",
                   t->name, count, EXPECTED[k].count);
        if (k != n) sh_die("tables are not in the expected specification order (%s)", t->name);
        check_rows(t);
        n++;
        p = file_end;
    }
    if (n != EXPECTED_N) sh_die("missing: %s", EXPECTED[n].name);
    return n;
}

static char *clean(const char *s, const char *e)
{
    char *v = sh_strip_tags(s, (size_t)(e - s), 1);
    const char *vs = v, *ve = v + strlen(v);
    sh_trim(&vs, &ve);
    memmove(v, vs, (size_t)(ve - vs));
    v[ve - vs] = 0;
    return v;
}

int main(int argc, char **argv)
{
    sh_prog = "gen_av2_cdf_tables";
    if (argc != 4) {
        fprintf(stderr, "usage: gen_av2_cdf_tables SPEC.html OUTPUT.inc ATTACHMENTS_DIR\n");
        return 2;
    }
    size_t len;
    char *text = sh_read(argv[1], &len);
    struct sh_consts consts = {0};
    sh_load_av2_constants(text, &consts);
    char *start = strstr(text, "id=\"default_cdf_tables\"");
    char *end = strstr(text, "id=\"quantizer_matrix_tables\"");
    if (!start) sh_die("section 'Default CDF tables' not found");
    if (!end || end <= start) sh_die("end of the default CDF tables section not found");
    char saved = *end;
    *end = 0;
    static struct sh_table tables[EXPECTED_N];
    size_t n = find_tables(start, &consts, argv[3], tables);
    *end = saved;

    const char *ts = strstr(text, "<title>"), *te = ts ? strstr(ts, "</title>") : NULL;
    if (!ts || !te) sh_die("specification title not found");
    char *title = clean(ts + strlen("<title>"), te);
    /* Version:\s*<dd><a href="URL">VERSION</a> */
    char *url = NULL, *version = NULL;
    for (const char *p = text; !url && (p = strstr(p, "Version:")); p++) {
        const char *q = lit(skip_space(p + strlen("Version:")), "<dd><a href=\"");
        if (!q) continue;
        const char *us = q;
        while (*q && *q != '"') q++;
        if (q == us || !(q = lit(q, "\">"))) continue;
        const char *vs = q;
        while (*q && *q != '<') q++;
        if (q == vs || !lit(q, "</a>")) continue;
        url = clean(us, strchr(us, '"'));
        version = clean(vs, q);
    }
    if (!url) sh_die("specification version not found");
    size_t section_line = sh_count_newlines(text, (size_t)(start - text)) + 1;
    size_t total = 0;
    for (size_t i = 0; i < n; i++) total += tables[i].count;

    struct sh_buf out = {0};
    sh_printf(&out, "; AV2 default CDF tables (AV2 %s specification section 9.3).\n"
                    "; Generated by tools/gen_av2_cdf_tables.c -- do not edit.\n"
                    "; Source title: %s\n"
                    "; Source version: %s\n"
                    "; Source URL: %s\n"
                    "; Source section: \"Default CDF tables\" starting at line %zu\n"
                    "; Tables: %zu\n"
                    "; Values: %zu\n"
                    ";\n"
                    "; Each label is followed by unsigned 16-bit words in row-major order\n"
                    "; for the specification's declared dimensions.  An AV2 CDF row (8.2.6)\n"
                    "; is the N-1 cumulative values, the adaptation rate index into\n"
                    "; Para_Adjustment_List, then the use counter (0); all of them are\n"
                    "; preserved exactly.  AV2_CDF_<TABLE>_DIM<n>\n"
                    "; gives each declared dimension and AV2_CDF_<TABLE>_COUNT the flattened\n"
                    "; value count.\n"
                    "\n"
                    "AV2_CDF_TABLE_COUNT = %zu\n"
                    "AV2_CDF_VALUE_COUNT = %zu\n"
                    "\n",
              version, title, version, url, section_line, n, total, n, total);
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
        for (int d = 0; d < t->ndims; d++) sh_printf(&out, "AV2_CDF_%s_DIM%d = %lld\n", upper, d, t->dims[d]);
        sh_printf(&out, "AV2_CDF_%s_COUNT = %zu\nalign 16\nav2_cdf_%s:\n", upper, t->count, stem);
        for (size_t v = 0; v < t->count; v += VALUES_PER_LINE) {
            sh_printf(&out, "    dw ");
            for (size_t k = v; k < t->count && k < v + VALUES_PER_LINE; k++)
                sh_printf(&out, k == v ? "%lld" : ",%lld", t->values[k]);
            sh_printf(&out, "\n");
        }
        sh_printf(&out, "assert ($ - av2_cdf_%s) = AV2_CDF_%s_COUNT * 2\n\n", stem, upper);
        free(stem);
    }
    /* The final table's blank separator is the file's terminating newline. */
    out.len--;
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %zu tables, %zu values\n", argv[2], n, total);
    return 0;
}

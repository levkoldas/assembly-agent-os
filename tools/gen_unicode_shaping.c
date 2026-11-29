/* Generate the Unicode 18.0.0 shaping property tables consumed by
 * lib/text/shape.asm:
 *
 *   - General_Category ranges (UnicodeData.txt), numbered in HarfBuzz's
 *     hb_unicode_general_category_t order so the shaper's category tests
 *     (marks, letters, decimal digits, spaces, format characters) read the
 *     same values HarfBuzz's OpenType shaper uses.
 *   - Arabic joining types (ArabicShaping.txt, Unicode chapter 9.2):
 *     U=0 L=1 R=2 D=3 (C folds into D) ALAPH=4 DALATH_RISH=5 T=6.  Code
 *     points absent from ArabicShaping.txt take T when their General_Category
 *     is Mn, Me or Cf and U otherwise (the rule stated in the file header).
 *     Only non-U ranges are emitted.
 *   - OpenType script tag and native horizontal direction per Script id,
 *     indexed exactly like lib/text/unicode_script_ids.inc (Unknown first,
 *     then distinct long names in byte order).  Tags are the lowercased ISO
 *     15924 code with the OpenType registry exceptions kana/lao /yi  /nko /vai;
 *     the right-to-left set is HarfBuzz hb_script_get_horizontal_direction and
 *     the shaper class follows HarfBuzz hb_ot_shaper_categorize.
 *
 * usage: gen_unicode_shaping UnicodeData.txt ArabicShaping.txt
 *            PropertyValueAliases.txt OUTPUT.inc */
#include "ucd.h"

#include <stdlib.h>
#include <string.h>

static const char *const gc_names[30] = {
    "Cc", "Cf", "Cn", "Co", "Cs", "Ll", "Lm", "Lo", "Lt", "Lu",
    "Mc", "Me", "Mn", "Nd", "Nl", "No", "Pc", "Pd", "Pe", "Pf",
    "Pi", "Po", "Ps", "Sc", "Sk", "Sm", "So", "Zl", "Zp", "Zs",
};
#define GC_CN 2
#define GC_CF 1
#define GC_ME 11
#define GC_MN 12

static const char *const rtl_scripts[] = {
    "Arab", "Hebr", "Syrc", "Thaa", "Cprt", "Khar", "Phnx", "Nkoo", "Lydi",
    "Avst", "Armi", "Phli", "Prti", "Sarb", "Orkh", "Samr", "Mand", "Merc",
    "Mero", "Mani", "Mend", "Nbat", "Narb", "Palm", "Phlp", "Hatr", "Adlm",
    "Rohg", "Sogo", "Sogd", "Elym", "Chrs", "Yezi", "Ougr", "Gara", "Sidt",
};

/* HarfBuzz hb_ot_shaper_categorize: scripts outside the default shaper.
 * Class 3: always a complex shaper (Thai/Lao, Hangul, Khmer).  Class 4: a
 * complex shaper unless the chosen GSUB script is DFLT or latn (Indic,
 * Myanmar and the Universal Shaping Engine list). */
static const char *const always_complex[] = { "Thai", "Laoo", "Hang", "Khmr" };
static const char *const complex_unless_default[] = {
    "Beng", "Deva", "Gujr", "Guru", "Knda", "Mlym", "Orya", "Taml", "Telu", "Mymr",
    "Adlm", "Ahom", "Bali", "Batk", "Berf", "Bhks", "Brah", "Bugi", "Buhd", "Cakm",
    "Cham", "Chrs", "Cpmn", "Diak", "Dogr", "Dupl", "Egyp", "Elym", "Gara", "Gran",
    "Gong", "Gukh", "Rohg", "Hano", "Java", "Jurc", "Kthi", "Kawi", "Kali", "Khar",
    "Kits", "Khoj", "Sind", "Krai", "Lepc", "Limb", "Mahj", "Maka", "Mand", "Mani",
    "Marc", "Gonm", "Medf", "Mtei", "Plrd", "Modi", "Mong", "Mult", "Nagm", "Nand",
    "Newa", "Nkoo", "Hmnp", "Sogo", "Ougr", "Onao", "Hmng", "Phag", "Pcun", "Phlp",
    "Rjng", "Saur", "Seal", "Shrd", "Sidd", "Sidt", "Sinh", "Sogd", "Soyo", "Sund",
    "Sunu", "Sylo", "Tglg", "Tagb", "Tale", "Lana", "Tavt", "Tayo", "Takr", "Tnsa",
    "Tibt", "Tfng", "Tirh", "Todr", "Tols", "Toto", "Tutg", "Vith", "Wcho", "Yezi",
    "Zanb",
};

static int in_list(const char *sh, const char *const *list, size_t n)
{
    for (size_t k = 0; k < n; k++)
        if (!strcmp(list[k], sh)) return 1;
    return 0;
}

static uint8_t *gc;
static uint8_t *jt;

struct alias {
    char *short_name, *long_name;
};

static char *dup_underscored(const char *s)
{
    char *r = ucd_alloc(strlen(s) + 1);
    for (size_t i = 0; s[i]; i++) r[i] = s[i] == '-' ? '_' : s[i];
    return r;
}

static int by_name(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static unsigned gc_of(const char *s)
{
    for (unsigned i = 0; i < 30; i++)
        if (!strcmp(gc_names[i], s)) return i;
    ucd_die("unknown General_Category '%s'", s);
}

static void emit_ranges(FILE *out, const char *count, const char *label, const uint8_t *v, int skip, unsigned skipv)
{
    size_t n = 0;
    for (int pass = 0; pass < 2; pass++) {
        if (pass) fprintf(out, "\n%s = %zu\nalign 16\n%s:\n", count, n, label);
        n = 0;
        uint32_t lo = 0;
        for (uint32_t c = 1; c <= UCD_CODEPOINTS; c++) {
            if (c < UCD_CODEPOINTS && v[c] == v[lo]) continue;
            if (!(skip && v[lo] == skipv)) {
                if (pass) fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", lo, c - 1, v[lo]);
                n++;
            }
            lo = c;
        }
    }
}

int main(int argc, char **argv)
{
    ucd_prog = "gen_unicode_shaping";
    if (argc != 5) {
        fprintf(stderr, "usage: gen_unicode_shaping UnicodeData.txt ArabicShaping.txt "
                        "PropertyValueAliases.txt OUTPUT.inc\n");
        return 2;
    }
    struct ucd_file f;
    char *line, *fields[16];

    gc = ucd_alloc(UCD_CODEPOINTS);
    memset(gc, GC_CN, UCD_CODEPOINTS);
    uint32_t first = 0;
    int in_range = 0;
    ucd_open(&f, NULL, argv[1]);
    while ((line = ucd_next(&f))) {
        if (!*line) continue;
        if (ucd_split(line, ';', fields, 15) < 3) ucd_die("bad line in %s", f.path);
        uint32_t cp = ucd_hex(fields[0]);
        unsigned v = gc_of(fields[2]);
        size_t nl = strlen(fields[1]);
        if (nl > 8 && !strcmp(fields[1] + nl - 8, ", First>")) {
            first = cp;
            in_range = 1;
            continue;
        }
        if (in_range) {
            for (uint32_t c = first; c <= cp; c++) gc[c] = (uint8_t)v;
            in_range = 0;
        } else {
            gc[cp] = (uint8_t)v;
        }
    }

    jt = ucd_alloc(UCD_CODEPOINTS);
    for (uint32_t c = 0; c < UCD_CODEPOINTS; c++)
        jt[c] = (gc[c] == GC_MN || gc[c] == GC_ME || gc[c] == GC_CF) ? 6 : 0;
    ucd_open(&f, NULL, argv[2]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 5) != 4) ucd_die("bad line in %s", f.path);
        uint32_t cp = ucd_hex(fields[0]);
        unsigned v;
        if (!strcmp(fields[3], "ALAPH")) v = 4;
        else if (!strcmp(fields[3], "DALATH RISH")) v = 5;
        else if (!strcmp(fields[2], "U")) v = 0;
        else if (!strcmp(fields[2], "L")) v = 1;
        else if (!strcmp(fields[2], "R")) v = 2;
        else if (!strcmp(fields[2], "D") || !strcmp(fields[2], "C")) v = 3;
        else if (!strcmp(fields[2], "T")) v = 6;
        else ucd_die("unknown joining type '%s'", fields[2]);
        jt[cp] = (uint8_t)v;
    }

    struct alias *aliases = NULL;
    size_t naliases = 0, caliases = 0;
    ucd_open(&f, NULL, argv[3]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        int nf = ucd_split(raw, ';', fields, 8);
        if (strcmp(fields[0], "sc") || nf < 3) continue;
        aliases = ucd_grow(aliases, &caliases, naliases + 1, sizeof *aliases);
        aliases[naliases].short_name = fields[1];
        aliases[naliases++].long_name = dup_underscored(fields[2]);
    }
    char **names = ucd_alloc((naliases + 1) * sizeof *names);
    size_t nnames = 0;
    for (size_t i = 0; i < naliases; i++) {
        if (!strcmp(aliases[i].long_name, "Unknown")) continue;
        int seen = 0;
        for (size_t j = 0; j < nnames && !seen; j++) seen = !strcmp(names[j], aliases[i].long_name);
        if (!seen) names[nnames++] = aliases[i].long_name;
    }
    qsort(names, nnames, sizeof *names, by_name);
    memmove(names + 1, names, nnames * sizeof *names);
    names[0] = "Unknown";
    nnames++;

    FILE *out = ucd_create(argv[4]);
    fputs("; Generated from Unicode 18.0.0 UnicodeData.txt, ArabicShaping.txt and\n"
          "; PropertyValueAliases.txt by tools/gen_unicode_shaping. Do not edit by hand.\n", out);
    emit_ranges(out, "SHAPING_GC_RANGE_COUNT", "shaping_gc_ranges", gc, 1, GC_CN);
    emit_ranges(out, "SHAPING_JT_RANGE_COUNT", "shaping_jt_ranges", jt, 1, 0);
    fprintf(out, "\nSHAPING_SCRIPT_COUNT = %zu\nalign 4\nshaping_script_tags:\n", nnames);
    for (size_t i = 0; i < nnames; i++) {
        const char *sh = NULL;
        for (size_t k = 0; k < naliases && !sh; k++)
            if (!strcmp(aliases[k].long_name, names[i])) sh = aliases[k].short_name;
        if (!sh || strlen(sh) != 4) ucd_die("no short alias for script '%s'", names[i]);
        char tag[5] = { (char)(sh[0] | 0x20), sh[1], sh[2], sh[3], 0 };
        if (!strcmp(sh, "Hira") || !strcmp(sh, "Kana")) memcpy(tag, "kana", 4);
        else if (!strcmp(sh, "Laoo")) memcpy(tag, "lao ", 4);
        else if (!strcmp(sh, "Yiii")) memcpy(tag, "yi  ", 4);
        else if (!strcmp(sh, "Nkoo")) memcpy(tag, "nko ", 4);
        else if (!strcmp(sh, "Vaii")) memcpy(tag, "vai ", 4);
        int rtl = in_list(sh, rtl_scripts, sizeof rtl_scripts / sizeof *rtl_scripts);
        /* HarfBuzz reports no horizontal direction for these (issue 1000). */
        if (!strcmp(sh, "Hung") || !strcmp(sh, "Ital") || !strcmp(sh, "Runr") || !strcmp(sh, "Tfng"))
            rtl = 2;
        int cls = 0;
        if (!strcmp(sh, "Arab") || !strcmp(sh, "Syrc")) cls = 1;
        else if (!strcmp(sh, "Hebr")) cls = 2;
        else if (in_list(sh, always_complex, sizeof always_complex / sizeof *always_complex)) cls = 3;
        else if (in_list(sh, complex_unless_default,
                         sizeof complex_unless_default / sizeof *complex_unless_default)) cls = 4;
        /* dd 'tag' stores the bytes in file order, matching font_table tags;
         * then the native direction byte (0 LTR, 1 RTL, 2 none) and the shaper class (0 default, 1 Arabic,
         * 2 Hebrew, 3 always complex, 4 complex unless GSUB DFLT/latn). */
        fprintf(out, "    dd '%s'\n    db %d, %d, 0, 0 ; %s\n", tag, rtl, cls, names[i]);
    }
    ucd_close(out, argv[4]);
    return 0;
}

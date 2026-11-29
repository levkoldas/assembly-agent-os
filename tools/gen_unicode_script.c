/* Generate Unicode 18.0.0 Script and Script_Extensions tables.
 *
 * usage: gen_unicode_script Scripts.txt ScriptExtensions.txt
 *            PropertyValueAliases.txt OUTPUT.inc IDS_OUTPUT.inc */
#include "ucd.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

struct alias {
    char *short_name, *long_name;
};
static struct alias *aliases;
static size_t naliases, caliases;
static char **names; /* index = script id; names[0] = "Unknown" */
static size_t nnames;

static char *dup_underscored(const char *s)
{
    char *r = ucd_alloc(strlen(s) + 1);
    for (size_t i = 0; s[i]; i++) r[i] = s[i] == '-' ? '_' : s[i];
    return r;
}

static const char *long_of(const char *short_name)
{
    for (size_t i = naliases; i-- > 0; )
        if (!strcmp(aliases[i].short_name, short_name)) return aliases[i].long_name;
    ucd_die("unknown script alias '%s'", short_name);
}

static uint32_t id_of(const char *name)
{
    for (size_t i = 0; i < nnames; i++)
        if (!strcmp(names[i], name)) return (uint32_t)i;
    ucd_die("unknown script '%s'", name);
}

static int by_name(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

struct entry {
    uint32_t lo, hi, value, count;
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
    ucd_prog = "gen_unicode_script";
    if (argc != 6) {
        fprintf(stderr, "usage: gen_unicode_script Scripts.txt ScriptExtensions.txt "
                        "PropertyValueAliases.txt OUTPUT.inc IDS_OUTPUT.inc\n");
        return 2;
    }
    struct ucd_file f;
    char *line, *fields[8];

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
    /* Script ids: Unknown first, then every distinct long name in byte order. */
    names = ucd_alloc((naliases + 1) * sizeof *names);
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

    struct entry *scripts = NULL;
    size_t ns = 0, cs = 0;
    ucd_open(&f, NULL, argv[1]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 3) != 2) ucd_die("bad line in %s", f.path);
        scripts = ucd_grow(scripts, &cs, ns + 1, sizeof *scripts);
        ucd_range(fields[0], &scripts[ns].lo, &scripts[ns].hi);
        char *name = dup_underscored(fields[1]);
        scripts[ns++].value = id_of(name);
        free(name);
    }
    qsort(scripts, ns, sizeof *scripts, by_entry);
    size_t m = 0;
    for (size_t i = 0; i < ns; i++) {
        if (m && scripts[m - 1].value == scripts[i].value && scripts[m - 1].hi + 1 == scripts[i].lo)
            scripts[m - 1].hi = scripts[i].hi;
        else
            scripts[m++] = scripts[i];
    }

    struct entry *ext = NULL;
    uint32_t *pool = NULL;
    size_t ne = 0, ce = 0, np = 0, cp = 0;
    ucd_open(&f, NULL, argv[2]);
    while ((line = ucd_next(&f))) {
        char *raw = ucd_strip_comment(line);
        if (!*raw) continue;
        if (ucd_split(raw, ';', fields, 3) != 2) ucd_die("bad line in %s", f.path);
        ext = ucd_grow(ext, &ce, ne + 1, sizeof *ext);
        ucd_range(fields[0], &ext[ne].lo, &ext[ne].hi);
        ext[ne].value = (uint32_t)np;
        uint32_t count = 0;
        for (char *tok = strtok(fields[1], " \t"); tok; tok = strtok(NULL, " \t")) {
            pool = ucd_grow(pool, &cp, np + 1, sizeof *pool);
            pool[np++] = id_of(long_of(tok));
            count++;
        }
        ext[ne++].count = count;
    }

    FILE *out = ucd_create(argv[4]);
    fputs("; Generated from Unicode 18.0.0 Scripts.txt, ScriptExtensions.txt\n"
          "; and PropertyValueAliases.txt. Do not edit by hand.\n\n", out);
    fprintf(out, "SCRIPT_COUNT = %zu\n", nnames);
    fprintf(out, "\nSCRIPT_RANGE_COUNT = %zu\nalign 16\nscript_ranges:\n", m);
    for (size_t i = 0; i < m; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X, %u\n", scripts[i].lo, scripts[i].hi, scripts[i].value);
    fprintf(out, "\nSCRIPT_EXT_COUNT = %zu\nalign 16\nscript_ext_index:\n", ne);
    for (size_t i = 0; i < ne; i++)
        fprintf(out, "    dd 0x%06X, 0x%06X, %u, %u\n", ext[i].lo, ext[i].hi, ext[i].value, ext[i].count);
    fputs("\nalign 16\nscript_ext_pool:\n", out);
    for (size_t i = 0; i < np; i += 16) {
        fputs("    dd ", out);
        for (size_t k = i; k < np && k < i + 16; k++) fprintf(out, k == i ? "%u" : ", %u", pool[k]);
        fputc('\n', out);
    }
    ucd_close(out, argv[4]);

    FILE *ids = ucd_create(argv[5]);
    fprintf(ids, "; Generated Unicode 18.0.0 Script id constants.\nSCRIPT_COUNT = %zu\n", nnames);
    for (size_t i = 0; i < nnames; i++) {
        fputs("SCRIPT_", ids);
        for (const char *c = names[i]; *c; c++) fputc(toupper((unsigned char)*c), ids);
        fprintf(ids, " = %zu\n", i);
    }
    ucd_close(ids, argv[5]);
    return 0;
}

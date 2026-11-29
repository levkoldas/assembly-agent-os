/* font_subset.c - derive a pinned OpenType asset from a pinned source font.
 *
 * Usage: font_subset [--default-features] <source> <output> <range>[,<range>...]
 *   range: HEX or HEX-HEX Unicode scalar values (inclusive).
 *
 * Host development equipment only: the guest never runs this tool.  The
 * subset keeps every glyph reachable from the requested scalars through
 * cmap and the GSUB closure, every script and language system, and the
 * variation tables, and drops hinting programs (the native rasterizer does
 * not execute TrueType or CFF hinting).  By default every layout feature is
 * kept (parser fixtures exercise them all).  --default-features keeps only
 * HarfBuzz's default subset feature set, a superset of the features the
 * shaper (lib/text/shape.asm) applies without caller requests, so default
 * shaping of the kept scalars is unchanged while optional alternates
 * (cvNN, ssNN, salt, ...) and their glyphs are dropped; the production UI
 * faces use it.  Makefile pins each source font's SHA-256 before invoking
 * this tool, so the tracked files in assets/fonts/ are reproducible from the
 * recorded inputs. */
#include <errno.h>
#include <hb-subset.h>
#include <hb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void die(const char *msg, const char *arg)
{
    fprintf(stderr, "font_subset: %s%s%s\n", msg, arg ? ": " : "", arg ? arg : "");
    exit(1);
}

static void add_ranges(hb_set_t *set, const char *spec)
{
    const char *p = spec;
    while (*p) {
        char *end;
        errno = 0;
        unsigned long lo = strtoul(p, &end, 16);
        if (end == p || errno || lo > 0x10FFFF) die("bad range", spec);
        unsigned long hi = lo;
        p = end;
        if (*p == '-') {
            hi = strtoul(p + 1, &end, 16);
            if (end == p + 1 || errno || hi > 0x10FFFF || hi < lo) die("bad range", spec);
            p = end;
        }
        hb_set_add_range(set, (hb_codepoint_t)lo, (hb_codepoint_t)hi);
        if (*p == ',') p++;
        else if (*p) die("bad range separator", spec);
    }
}

int main(int argc, char **argv)
{
    int default_features = argc == 5 && !strcmp(argv[1], "--default-features");
    if (argc != 4 + default_features)
        die("usage: font_subset [--default-features] <source> <output> <ranges>", NULL);
    argv += default_features;
    hb_blob_t *blob = hb_blob_create_from_file_or_fail(argv[1]);
    if (!blob) die("cannot read", argv[1]);
    hb_face_t *face = hb_face_create(blob, 0);
    if (hb_face_get_glyph_count(face) == 0) die("not an OpenType face", argv[1]);

    hb_subset_input_t *input = hb_subset_input_create_or_fail();
    if (!input) die("out of memory", NULL);
    add_ranges(hb_subset_input_unicode_set(input), argv[3]);
    /* Empty inverted sets retain every feature, script and name; the input's
     * initial feature set is HarfBuzz's default subset feature list. */
    if (!default_features) {
        hb_set_t *features = hb_subset_input_set(input, HB_SUBSET_SETS_LAYOUT_FEATURE_TAG);
        hb_set_clear(features);
        hb_set_invert(features);
    }
    hb_set_t *scripts = hb_subset_input_set(input, HB_SUBSET_SETS_LAYOUT_SCRIPT_TAG);
    hb_set_clear(scripts);
    hb_set_invert(scripts);
    hb_subset_input_set_flags(input, HB_SUBSET_FLAGS_NO_HINTING);

    hb_face_t *sub = hb_subset_or_fail(face, input);
    if (!sub) die("subset failed", argv[1]);
    hb_blob_t *out = hb_face_reference_blob(sub);
    unsigned len;
    const char *data = hb_blob_get_data(out, &len);
    if (!len) die("empty subset", argv[1]);
    FILE *f = fopen(argv[2], "wb");
    if (!f) die("cannot write", argv[2]);
    if (fwrite(data, 1, len, f) != len || fclose(f)) die("write failed", argv[2]);
    hb_blob_destroy(out);
    hb_face_destroy(sub);
    hb_subset_input_destroy(input);
    hb_face_destroy(face);
    hb_blob_destroy(blob);
    return 0;
}

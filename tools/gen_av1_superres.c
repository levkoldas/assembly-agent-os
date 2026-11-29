/* Extract the AV1 normative Upscale_Filter table (section 7.11.2).
 *
 * usage: gen_av1_superres SPEC.html OUTPUT.inc */
#include "spec_html.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
    sh_prog = "gen_av1_superres";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_av1_superres SPEC.html OUTPUT.inc\n");
        return 2;
    }
    size_t len;
    char *text = sh_read(argv[1], &len);
    long long *vals = NULL, count = 0;
    for (const char *p = text; (p = strstr(p, "Upscale_Filter</span>")); p++) {
        const char *end = strstr(p, "</code>");
        if (!end) break;
        vals = sh_ints(p, end, &count);
        if (count == 64 * 8) break;
        free(vals);
        vals = NULL;
    }
    if (!vals) sh_die("Upscale_Filter table not found");

    struct sh_buf out = {0};
    sh_printf(&out, "; Generated from AV1 specification section 7.16 (Upscale_Filter).\n"
                    "; 64 phases x 8 signed 16-bit taps (the centre tap reaches 128),\n"
                    "; Q7 coefficients summing to 128.\n"
                    "align 16\n"
                    "av1_superres_filter:\n");
    for (long long i = 0; i < count; i += 8) {
        sh_printf(&out, "    dw ");
        for (long long k = i; k < i + 8; k++) sh_printf(&out, k == i ? "%lld" : ",%lld", vals[k]);
        sh_printf(&out, "\n");
    }
    sh_printf(&out, "AV1_SUPERRES_PHASES = 64\nAV1_SUPERRES_TAPS = 8\n");
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %lld taps\n", argv[2], count);
    free(vals);
    return 0;
}

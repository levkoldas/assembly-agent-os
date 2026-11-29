/* Extract the AV1 normative Gaussian_Sequence table (section 7.18.3).
 *
 * usage: gen_av1_grain SPEC.html OUTPUT.inc */
#include "spec_html.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
    sh_prog = "gen_av1_grain";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_av1_grain SPEC.html OUTPUT.inc\n");
        return 2;
    }
    size_t len;
    char *text = sh_read(argv[1], &len);
    const char *anchor = strstr(text, "Gaussian_Sequence contains");
    const char *start = anchor ? strstr(anchor, "Gaussian_Sequence</span>") : NULL;
    if (!start) {
        anchor = strstr(text, "Gaussian_Sequence");
        start = anchor ? strstr(anchor, "Gaussian_Sequence</span>") : NULL;
    }
    if (!start) sh_die("Gaussian_Sequence not found");
    const char *end = strstr(start, "</code>");
    if (!end) sh_die("table terminator not found");
    long long count;
    long long *vals = sh_ints(start, end, &count);
    long long *v = vals;
    if (count == 2048 + 1) v++, count--;
    if (count != 2048) sh_die("unexpected value count %lld", count);

    struct sh_buf out = {0};
    sh_printf(&out, "; Generated from AV1 specification section 7.18.3 Gaussian_Sequence[2048].\n"
                    "; Signed 16-bit white-noise samples.\n"
                    "align 16\n"
                    "av_gaussian_sequence:\n");
    for (long long i = 0; i < count; i += 16) {
        sh_printf(&out, "    dw ");
        for (long long k = i; k < i + 16; k++) sh_printf(&out, k == i ? "%lld" : ",%lld", v[k]);
        sh_printf(&out, "\n");
    }
    sh_printf(&out, "AV_GAUSSIAN_COUNT = 2048\n");
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %lld samples\n", argv[2], count);
    free(vals);
    return 0;
}

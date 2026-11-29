/* Extract the AV1 Quantizer_Matrix reference table from the specification.
 *
 * usage: gen_av1_qm SPEC.html OUTPUT.inc
 *
 * The table is normative reference data, not an external implementation.
 * This tool verifies the 15 x 2 x 3344 shape and emits 16-bit FASM words. */
#include "spec_html.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define QM_COUNT (15 * 2 * 3344)

int main(int argc, char **argv)
{
    sh_prog = "gen_av1_qm";
    if (argc != 3) {
        fprintf(stderr, "usage: gen_av1_qm SPEC.html OUTPUT.inc\n");
        return 2;
    }
    size_t len;
    char *text = sh_read(argv[1], &len);
    const char *start = strstr(text, "Quantizer_Matrix</span><span class=\"p\">[</span> <span class=\"mi\">15</span>");
    if (!start) start = strstr(text, "Quantizer_Matrix");
    if (!start) sh_die("Quantizer_Matrix not found");
    const char *end = strstr(start, "</code>");
    if (!end) sh_die("table terminator not found");

    /* class="mi">(\d+)</span> */
    static const char mi[] = "class=\"mi\">";
    long long *values = sh_xrealloc(NULL, (QM_COUNT + 2) * sizeof *values);
    size_t n = 0;
    *(char *)end = 0;
    for (const char *p = start; (p = strstr(p, mi)); ) {
        const char *d = p + strlen(mi), *q = d;
        long long v = 0;
        while (isdigit((unsigned char)*q)) v = v * 10 + (*q++ - '0');
        if (q == d || strncmp(q, "</span>", 7)) {
            p++;
            continue;
        }
        if (n == QM_COUNT + 2) sh_die("unexpected value count above %d", QM_COUNT + 2);
        values[n++] = v;
        p = q + 7;
    }
    const long long *v = values;
    if (n == QM_COUNT + 2) v += 2, n -= 2; /* drop the declaration's dimension literals */
    if (n != QM_COUNT) sh_die("unexpected value count %zu", n);

    struct sh_buf out = {0};
    sh_printf(&out, "; Generated from the AV1 specification's normative Quantizer_Matrix table.\n"
                    "; Source: AV1 specification table 9.5.3 (15 x 2 x QM_TOTAL_SIZE).\n"
                    "; Values are unsigned 8-bit matrix entries stored as 16-bit words for\n"
                    "; straightforward indexing by the caller.\n"
                    "align 16\n"
                    "av1_qm_table:\n");
    for (size_t i = 0; i < n; i += 24) {
        sh_printf(&out, "    dw ");
        for (size_t k = i; k < n && k < i + 24; k++) sh_printf(&out, k == i ? "%lld" : ",%lld", v[k]);
        sh_printf(&out, "\n");
    }
    sh_printf(&out, "AV1_QM_LEVELS = 15\nAV1_QM_PLANES = 2\nAV1_QM_TOTAL = 3344\n");
    sh_write(argv[2], out.data, out.len);
    printf("wrote %s: %zu values\n", argv[2], n);
    free(values);
    return 0;
}

/* av1_quant_tables_test.c - shape/value checks for the generated quantizer
 * rows.  The generator itself is verified by `make spec-tables-verify`
 * (regeneration byte-compare); this test independently parses the checked-in
 * FASM data and pins the row endpoints and monotonicity. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define NTAB 6
#define NVAL 256

static const char *labels[NTAB] = {
    "av1_dc_qlookup8", "av1_dc_qlookup10", "av1_dc_qlookup12",
    "av1_ac_qlookup8", "av1_ac_qlookup10", "av1_ac_qlookup12",
};
static const int first[NTAB] = {4, 4, 4, 4, 4, 4};
static const int last[NTAB] = {1336, 5347, 21387, 1828, 7312, 29247};

int main(void)
{
    FILE *f = fopen("lib/media/av1_quant_tables.inc", "rb");
    long size;
    char *text;
    int values[NTAB][NVAL];
    int count[NTAB] = {0};
    int cur = -1, failures = 0;
    char *line;

    if (!f) {
        fprintf(stderr, "av1_quant_tables_test: cannot open include\n");
        return 1;
    }
    fseek(f, 0, SEEK_END);
    size = ftell(f);
    fseek(f, 0, SEEK_SET);
    text = malloc((size_t)size + 1);
    if (!text || fread(text, 1, (size_t)size, f) != (size_t)size) {
        fprintf(stderr, "av1_quant_tables_test: read failed\n");
        fclose(f);
        free(text);
        return 1;
    }
    text[size] = 0;
    fclose(f);

    for (line = strtok(text, "\n"); line; line = strtok(NULL, "\n")) {
        int t;
        char *p;
        for (t = 0; t < NTAB; t++) {
            size_t n = strlen(labels[t]);
            if (strncmp(line, labels[t], n) == 0 && line[n] == ':') {
                if (cur >= 0 && count[cur] != NVAL) {
                    fprintf(stderr, "av1_quant_tables_test: %s has %d values\n",
                            labels[cur], count[cur]);
                    failures++;
                }
                cur = t;
                break;
            }
        }
        if (cur < 0 || strncmp(line, "    dw ", 7) != 0)
            continue;
        p = line + 7;
        while (*p) {
            char *end;
            long v = strtol(p, &end, 10);
            if (end == p)
                break;
            if (count[cur] >= NVAL) {
                fprintf(stderr, "av1_quant_tables_test: %s overflow\n",
                        labels[cur]);
                failures++;
                break;
            }
            values[cur][count[cur]++] = (int)v;
            p = end;
            while (*p == ',' || *p == ' ')
                p++;
        }
    }
    for (int t = 0; t < NTAB; t++) {
        if (count[t] != NVAL) {
            fprintf(stderr, "av1_quant_tables_test: %s count %d\n", labels[t],
                    count[t]);
            failures++;
            continue;
        }
        if (values[t][0] != first[t] || values[t][NVAL - 1] != last[t]) {
            fprintf(stderr, "av1_quant_tables_test: %s endpoints %d..%d\n",
                    labels[t], values[t][0], values[t][NVAL - 1]);
            failures++;
        }
        for (int i = 1; i < NVAL; i++) {
            if (values[t][i] < values[t][i - 1]) {
                fprintf(stderr, "av1_quant_tables_test: %s not monotone at %d\n",
                        labels[t], i);
                failures++;
                break;
            }
        }
    }
    free(text);
    if (failures) {
        fprintf(stderr, "av1_quant_tables_test: %d failure(s)\n", failures);
        return 1;
    }
    puts("av1_quant_tables_test: 6 rows x 256 values OK");
    return 0;
}

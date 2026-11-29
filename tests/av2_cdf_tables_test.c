/* av2_cdf_tables_test.c - host checks for lib/media/av2_cdf_tables.inc.
 *
 * The generated include is FASM data, so this test parses its text form.  It
 * verifies the table set and order, the emission shape (16-byte alignment, one
 * label per table, declared dimensions and word counts), the AV2 CDF row
 * invariants, and a few known heads/checksums that pin the extracted
 * specification values.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TABLES 192
#define MAX_VALUES 30000
#define MAX_LABEL 96
#define MAX_DIMS 8
#define LINE_MAX_LEN 2048
#define EXPECTED_TABLES 180
#define EXPECTED_VALUES 23917
#define CDF_TOP 32768

typedef struct {
    char label[MAX_LABEL];
    size_t offset;
    size_t count;
    size_t declared;
    size_t ndims;
    long dims[MAX_DIMS];
} table_info;

static uint16_t values[MAX_VALUES];
static table_info tables[MAX_TABLES];
static size_t table_count;
static size_t value_count;
static int failures;

static void fail(const char *message, const char *detail)
{
    fprintf(stderr, "av2_cdf_tables_test: %s%s%s\n", message,
            detail ? ": " : "", detail ? detail : "");
    failures++;
}

static void trim(char *line)
{
    size_t len = strlen(line);
    while (len && (line[len - 1] == '\n' || line[len - 1] == '\r' ||
                   line[len - 1] == ' ' || line[len - 1] == '\t'))
        line[--len] = 0;
    while (*line == ' ' || *line == '\t')
        memmove(line, line + 1, strlen(line));
}

static void upper_ident(char *out, size_t cap, const char *in)
{
    size_t i = 0;
    for (; in[i] && i + 1 < cap; i++) {
        char c = in[i];
        out[i] = (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c;
    }
    out[i] = 0;
}

static const table_info *find_table(const char *label)
{
    for (size_t i = 0; i < table_count; i++)
        if (strcmp(tables[i].label, label) == 0)
            return &tables[i];
    return NULL;
}

static uint32_t table_hash(const table_info *table)
{
    uint32_t hash = 2166136261u;
    for (size_t i = 0; i < table->count; i++) {
        uint16_t value = values[table->offset + i];
        hash = (hash ^ (value & 0xffu)) * 16777619u;
        hash = (hash ^ (value >> 8)) * 16777619u;
    }
    return hash;
}

static void check_known(const char *label, size_t count, uint16_t a,
                        uint16_t b, uint16_t c, uint32_t hash)
{
    const table_info *table = find_table(label);
    if (!table) {
        fail("missing known table", label);
        return;
    }
    if (table->count != count) {
        fprintf(stderr, "av2_cdf_tables_test: %s: count %zu, expected %zu\n",
                label, table->count, count);
        failures++;
    }
    if (table->count >= 3) {
        const uint16_t *v = &values[table->offset];
        if (v[0] != a || v[1] != b || v[2] != c) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: head %u,%u,%u, expected "
                    "%u,%u,%u\n",
                    label, v[0], v[1], v[2], a, b, c);
            failures++;
        }
    }
    if (table_hash(table) != hash) {
        fprintf(stderr,
                "av2_cdf_tables_test: %s: checksum %08x, expected %08x\n",
                label, table_hash(table), hash);
        failures++;
    }
}

static void check_rows(const table_info *table)
{
    if (table->ndims == 0) {
        fail("table has no declared dimensions", table->label);
        return;
    }
    long width = table->dims[table->ndims - 1];
    if (width < 3 || table->count % (size_t)width != 0) {
        fprintf(stderr,
                "av2_cdf_tables_test: %s: %zu words is not a whole number "
                "of rows of width %ld\n",
                table->label, table->count, width);
        failures++;
        return;
    }
    size_t rows = table->count / (size_t)width;
    const uint16_t *v = &values[table->offset];
    for (size_t r = 0; r < rows; r++) {
        const uint16_t *row = &v[r * (size_t)width];
        if (row[width - 1] != 0) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: row %zu does not end with a "
                    "zero use counter\n",
                    table->label, r);
            failures++;
        }
        if (row[width - 2] >= CDF_TOP) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: row %zu counter %u out of "
                    "range\n",
                    table->label, r, row[width - 2]);
            failures++;
        }
        if (row[0] == 0) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: row %zu starts at zero\n",
                    table->label, r);
            failures++;
        }
        for (long i = 0; i + 3 < width; i++) {
            if (row[i] >= row[i + 1]) {
                fprintf(stderr,
                        "av2_cdf_tables_test: %s: row %zu cdf not "
                        "increasing\n",
                        table->label, r);
                failures++;
                break;
            }
        }
        for (long i = 0; i + 2 < width; i++) {
            if (row[i] >= CDF_TOP) {
                fprintf(stderr,
                        "av2_cdf_tables_test: %s: row %zu cdf %u out of "
                        "range\n",
                        table->label, r, row[i]);
                failures++;
                break;
            }
        }
    }
}

int main(void)
{
    FILE *file = fopen("lib/media/av2_cdf_tables.inc", "r");
    if (!file) {
        perror("av2_cdf_tables_test: lib/media/av2_cdf_tables.inc");
        return 1;
    }

    char line[LINE_MAX_LEN];
    char last_count_name[160] = "";
    long last_count_value = -1;
    long header_tables = -1;
    long header_values = -1;
    int pending_align = 0;
    long pending_dims[MAX_DIMS];
    size_t pending_ndims = 0;
    table_info *current = NULL;

    while (fgets(line, sizeof line, file)) {
        trim(line);
        if (!*line || line[0] == ';')
            continue;
        if (strcmp(line, "align 16") == 0) {
            pending_align = 1;
            continue;
        }
        if (strncmp(line, "AV2_CDF_TABLE_COUNT = ", 22) == 0) {
            header_tables = strtol(line + 22, NULL, 10);
            continue;
        }
        if (strncmp(line, "AV2_CDF_VALUE_COUNT = ", 22) == 0) {
            header_values = strtol(line + 22, NULL, 10);
            continue;
        }
        if (strncmp(line, "AV2_CDF_", 8) == 0) {
            char *equals = strstr(line, " = ");
            if (!equals) {
                fail("malformed constant", line);
                continue;
            }
            *equals = 0;
            const char *suffix = "_COUNT";
            size_t len = strlen(line);
            size_t slen = strlen(suffix);
            if (len >= slen && strcmp(line + len - slen, suffix) == 0) {
                size_t copy = len < sizeof last_count_name - 1 ?
                              len : sizeof last_count_name - 1;
                memcpy(last_count_name, line, copy);
                last_count_name[copy] = 0;
                last_count_value = strtol(equals + 3, NULL, 10);
            } else {
                char *dim = strstr(line, "_DIM");
                if (dim) {
                    size_t index = (size_t)strtoul(dim + 4, NULL, 10);
                    if (pending_ndims >= MAX_DIMS) {
                        fail("too many dimensions", line);
                    } else {
                        pending_dims[pending_ndims++] =
                            strtol(equals + 3, NULL, 10);
                        (void)index;
                    }
                }
            }
            continue;
        }
        if (strncmp(line, "av2_cdf_", 8) == 0) {
            size_t len = strlen(line);
            if (len < 3 || line[len - 1] != ':') {
                fail("malformed table label", line);
                continue;
            }
            if (table_count >= MAX_TABLES) {
                fail("too many tables", NULL);
                break;
            }
            if (!pending_align) {
                fail("table label missing preceding 'align 16'", line);
            }
            if (current) {
                fail("table label before previous assert", line);
                current = NULL;
            }
            line[len - 1] = 0;
            current = &tables[table_count++];
            memset(current, 0, sizeof *current);
            snprintf(current->label, sizeof current->label, "%s", line);
            current->offset = value_count;
            current->declared = (size_t)(last_count_value < 0 ? 0 :
                                         last_count_value);
            current->ndims = pending_ndims;
            memcpy(current->dims, pending_dims,
                   pending_ndims * sizeof pending_dims[0]);
            char expected[192] = "AV2_CDF_";
            upper_ident(expected + 8, sizeof expected - 8, line + 8);
            strncat(expected, "_COUNT", sizeof expected - strlen(expected) - 1);
            if (strcmp(expected, last_count_name) != 0) {
                fprintf(stderr,
                        "av2_cdf_tables_test: %s: emitted count constant %s, "
                        "expected %s\n",
                        line, last_count_name[0] ? last_count_name : "(none)",
                        expected);
                failures++;
            }
            pending_align = 0;
            pending_ndims = 0;
            last_count_name[0] = 0;
            last_count_value = -1;
            continue;
        }
        if (strncmp(line, "dw ", 3) == 0) {
            if (!current) {
                fail("data outside a table", line);
                continue;
            }
            char *cursor = line + 3;
            while (*cursor) {
                char *end = NULL;
                unsigned long value = strtoul(cursor, &end, 10);
                if (end == cursor) {
                    fail("malformed data word", cursor);
                    break;
                }
                if (value >= CDF_TOP + 1) {
                    fprintf(stderr,
                            "av2_cdf_tables_test: %s: word %lu out of "
                            "range\n", current->label, value);
                    failures++;
                }
                if (value_count >= MAX_VALUES) {
                    fail("too many values", NULL);
                    break;
                }
                values[value_count++] = (uint16_t)value;
                current->count++;
                cursor = end;
                if (*cursor == ',')
                    cursor++;
                else if (*cursor)
                    fail("unexpected data text", cursor);
            }
            continue;
        }
        if (strncmp(line, "assert ", 7) == 0) {
            if (!current) {
                fail("assert outside a table", line);
                continue;
            }
            char expected[256] = "assert ($ - ";
            size_t used = strlen(expected);
            snprintf(expected + used, sizeof expected - used, "%s) = ",
                     current->label);
            used = strlen(expected);
            strncat(expected, "AV2_CDF_",
                    sizeof expected - strlen(expected) - 1);
            used = strlen(expected);
            upper_ident(expected + used, sizeof expected - used,
                        current->label + 8);
            strncat(expected, "_COUNT * 2", sizeof expected - strlen(expected) - 1);
            if (strcmp(line, expected) != 0) {
                fprintf(stderr,
                        "av2_cdf_tables_test: %s: assert is '%s', expected "
                        "'%s'\n",
                        current->label, line, expected);
                failures++;
            }
            check_rows(current);
            current = NULL;
            continue;
        }
        fail("unrecognized include line", line);
    }
    fclose(file);

    if (pending_align)
        fail("dangling 'align 16' at end of include", NULL);
    if (current)
        fail("table without closing assert", current->label);

    if (header_tables != EXPECTED_TABLES) {
        fprintf(stderr, "av2_cdf_tables_test: header table count %ld, "
                "expected %d\n", header_tables, EXPECTED_TABLES);
        failures++;
    }
    if (header_values != EXPECTED_VALUES) {
        fprintf(stderr, "av2_cdf_tables_test: header value count %ld, "
                "expected %d\n", header_values, EXPECTED_VALUES);
        failures++;
    }
    if (table_count != EXPECTED_TABLES) {
        fprintf(stderr, "av2_cdf_tables_test: parsed %zu tables, expected %d\n",
                table_count, EXPECTED_TABLES);
        failures++;
    }
    if (value_count != EXPECTED_VALUES) {
        fprintf(stderr, "av2_cdf_tables_test: parsed %zu values, expected %d\n",
                value_count, EXPECTED_VALUES);
        failures++;
    }

    size_t summed = 0;
    for (size_t i = 0; i < table_count; i++) {
        const table_info *table = &tables[i];
        summed += table->count;
        if (table->count == 0) {
            fail("empty table", table->label);
            continue;
        }
        if (table->count != table->declared) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: %zu words emitted, count "
                    "constant says %zu\n",
                    table->label, table->count, table->declared);
            failures++;
        }
        size_t product = 1;
        for (size_t d = 0; d < table->ndims; d++)
            product *= (size_t)table->dims[d];
        if (product != table->count) {
            fprintf(stderr,
                    "av2_cdf_tables_test: %s: dimension product %zu, "
                    "expected %zu\n", table->label, product, table->count);
            failures++;
        }
        for (size_t j = i + 1; j < table_count; j++) {
            if (strcmp(table->label, tables[j].label) == 0)
                fail("duplicate table label", table->label);
        }
    }
    if (header_values < 0 || summed != (size_t)header_values)
        fail("per-table word counts do not sum to header value count", NULL);

    check_known("av2_cdf_mv_joint_adaptive", 5, 4, 17705, 32748,
                0x0b35abf3u);
    check_known("av2_cdf_amvd_indices", 18, 10549, 15298, 16241,
                0x3f699031u);
    check_known("av2_cdf_tip_pred_mode", 3, 22129, 31, 0, 0x0729eeb1u);
    check_known("av2_cdf_coeff_base", 4000, 12360, 26392, 29943,
                0x62151266u);
    check_known("av2_cdf_coeff_base_lf", 9240, 5461, 10923, 16384,
                0xa464df51u);
    check_known("av2_cdf_txb_skip", 1200, 25759, 31, 0, 0xd8c42204u);
    check_known("av2_cdf_cdef_index_minus1_with3", 3, 17708, 32, 0,
                0x2b3a2f4au);
    check_known("av2_cdf_uv_mode_cfl_not_allowed", 18, 9363, 20957, 22865,
                0xecb1225du);

    if (failures) {
        fprintf(stderr, "av2_cdf_tables_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av2_cdf_tables_test: %zu tables, %zu values, OK\n",
           table_count, value_count);
    return 0;
}

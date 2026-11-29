/* av1_cdf_tables_test.c - host checks for lib/media/av1_cdf_tables.inc.
 *
 * The generated include is FASM data, so this test parses its text form.  It
 * verifies the table set, the emission shape (16-byte alignment, one label per
 * table, declared word counts), the CDF row invariants, and a few known
 * heads/checksums that pin the extracted specification values.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TABLES 128
#define MAX_VALUES 20000
#define MAX_LABEL 64
#define LINE_MAX_LEN 2048
#define EXPECTED_TABLES 96
#define EXPECTED_VALUES 19677

typedef struct {
    char label[MAX_LABEL];
    size_t offset;
    size_t count;
    size_t declared;
} table_info;

static uint16_t values[MAX_VALUES];
static table_info tables[MAX_TABLES];
static size_t table_count;
static size_t value_count;
static int failures;

static void fail(const char *message, const char *detail)
{
    fprintf(stderr, "av1_cdf_tables_test: %s%s%s\n", message,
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
        fprintf(stderr, "av1_cdf_tables_test: %s: count %zu, expected %zu\n",
                label, table->count, count);
        failures++;
    }
    if (table->count >= 3) {
        const uint16_t *v = &values[table->offset];
        if (v[0] != a || v[1] != b || v[2] != c) {
            fprintf(stderr,
                    "av1_cdf_tables_test: %s: head %u,%u,%u, expected "
                    "%u,%u,%u\n",
                    label, v[0], v[1], v[2], a, b, c);
            failures++;
        }
    }
    if (table_hash(table) != hash) {
        fprintf(stderr,
                "av1_cdf_tables_test: %s: checksum %08x, expected %08x\n",
                label, table_hash(table), hash);
        failures++;
    }
}

int main(void)
{
    FILE *file = fopen("lib/media/av1_cdf_tables.inc", "r");
    if (!file) {
        perror("av1_cdf_tables_test: lib/media/av1_cdf_tables.inc");
        return 1;
    }

    char line[LINE_MAX_LEN];
    char last_count_name[128] = "";
    long last_count_value = -1;
    long header_tables = -1;
    long header_values = -1;
    int pending_align = 0;
    table_info *current = NULL;

    while (fgets(line, sizeof line, file)) {
        trim(line);
        if (!*line || line[0] == ';')
            continue;
        if (strcmp(line, "align 16") == 0) {
            pending_align = 1;
            continue;
        }
        if (strncmp(line, "AV1_CDF_TABLE_COUNT = ", 22) == 0) {
            header_tables = strtol(line + 22, NULL, 10);
            continue;
        }
        if (strncmp(line, "AV1_CDF_VALUE_COUNT = ", 22) == 0) {
            header_values = strtol(line + 22, NULL, 10);
            continue;
        }
        if (strncmp(line, "AV1_CDF_", 8) == 0) {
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
            }
            continue;
        }
        if (strncmp(line, "av1_cdf_", 8) == 0) {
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
            char expected[128] = "AV1_CDF_";
            upper_ident(expected + 8, sizeof expected - 8, line + 8);
            strncat(expected, "_COUNT", sizeof expected - strlen(expected) - 1);
            if (strcmp(expected, last_count_name) != 0) {
                fprintf(stderr,
                        "av1_cdf_tables_test: %s: emitted count constant %s, "
                        "expected %s\n",
                        line, last_count_name[0] ? last_count_name : "(none)",
                        expected);
                failures++;
            }
            pending_align = 0;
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
                if (value > 32768) {
                    fprintf(stderr,
                            "av1_cdf_tables_test: %s: word %lu out of range\n",
                            current->label, value);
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
            strncat(expected, "AV1_CDF_",
                    sizeof expected - strlen(expected) - 1);
            used = strlen(expected);
            upper_ident(expected + used, sizeof expected - used,
                        current->label + 8);
            strncat(expected, "_COUNT * 2", sizeof expected - strlen(expected) - 1);
            if (strcmp(line, expected) != 0) {
                fprintf(stderr,
                        "av1_cdf_tables_test: %s: assert is '%s', expected "
                        "'%s'\n",
                        current->label, line, expected);
                failures++;
            }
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
        fprintf(stderr, "av1_cdf_tables_test: header table count %ld, "
                "expected %d\n", header_tables, EXPECTED_TABLES);
        failures++;
    }
    if (header_values != EXPECTED_VALUES) {
        fprintf(stderr, "av1_cdf_tables_test: header value count %ld, "
                "expected %d\n", header_values, EXPECTED_VALUES);
        failures++;
    }
    if (table_count != EXPECTED_TABLES) {
        fprintf(stderr, "av1_cdf_tables_test: parsed %zu tables, expected %d\n",
                table_count, EXPECTED_TABLES);
        failures++;
    }
    if (value_count != EXPECTED_VALUES) {
        fprintf(stderr, "av1_cdf_tables_test: parsed %zu values, expected %d\n",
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
                    "av1_cdf_tables_test: %s: %zu words emitted, count "
                    "constant says %zu\n",
                    table->label, table->count, table->declared);
            failures++;
        }
        for (size_t j = i + 1; j < table_count; j++) {
            if (strcmp(table->label, tables[j].label) == 0)
                fail("duplicate table label", table->label);
        }
        const uint16_t *v = &values[table->offset];
        if (v[0] == 0) {
            fail("table starts with zero cumulative value", table->label);
        }
        if (table->count < 3 || v[table->count - 1] != 0 ||
            v[table->count - 2] != 32768) {
            fail("table does not end with [32768, 0]", table->label);
        }
    }
    if (header_values < 0 || summed != (size_t)header_values)
        fail("per-table word counts do not sum to header value count", NULL);

    check_known("av1_cdf_y_mode", 56, 22801, 23489, 24293, 0x112f1a92u);
    check_known("av1_cdf_intra_frame_y_mode", 350, 15588, 17027, 19338,
                0x4d731224u);
    check_known("av1_cdf_partition_w16", 44, 15597, 20929, 24571, 0x30cc9f39u);
    check_known("av1_cdf_txb_skip", 780, 31849, 32768, 0, 0x9822595bu);
    check_known("av1_cdf_eob_extra", 1080, 16961, 32768, 0, 0x00e445e2u);
    check_known("av1_cdf_coeff_base", 8400, 4034, 8930, 12727, 0xeb9e70c6u);

    if (failures) {
        fprintf(stderr, "av1_cdf_tables_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_cdf_tables_test: %zu tables, %zu values, OK\n",
           table_count, value_count);
    return 0;
}

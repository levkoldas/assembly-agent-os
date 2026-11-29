#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct record { uint64_t base, length; uint32_t type, reserved; };
_Static_assert(sizeof(struct record) == 24, "PVH record stride");
extern int boot_ram_ranges(const struct record *, unsigned, uint64_t,
                           uint64_t *, uint64_t *);

enum { PAGE = 4096, PAGES = 12, LIMIT = PAGES * PAGE, MAX_RECORDS = 32 };

static int check(const struct record *records, unsigned count)
{
    unsigned char flags[LIMIT] = {0};
    uint64_t work[MAX_RECORDS * 2], scratch[MAX_RECORDS * 2];
    for (unsigned i = 0; i < count; ++i) {
        const struct record *r = records + i;
        for (uint64_t j = r->base; j < LIMIT && j - r->base < r->length; ++j)
            flags[j] |= r->type == 1 ? 1 : 2;
    }
    unsigned actual[PAGES] = {0};
    int n = boot_ram_ranges(records, count, LIMIT, work, scratch);
    if (n < 0 || (unsigned)n > count)
        return 0;
    for (int i = 0; i < n; ++i) {
        uint64_t lo = work[2 * i], hi = work[2 * i + 1];
        if (lo >= hi || hi > LIMIT || (lo | hi) % PAGE ||
            (i && lo <= work[2 * i - 1]))
            return 0;
        for (uint64_t p = lo / PAGE; p < hi / PAGE; ++p)
            actual[p] = 1;
    }
    for (unsigned p = 0; p < PAGES; ++p) {
        unsigned expected = 1;
        for (unsigned j = p * PAGE; j < (p + 1) * PAGE; ++j)
            expected &= flags[j] == 1;
        if (actual[p] != expected)
            return 0;
    }
    return 1;
}

static uint32_t sample(void)
{
    static uint32_t state = 0x72616d;
    state = state * UINT32_C(1664525) + UINT32_C(1013904223);
    return state >> 8;
}

int main(void)
{
    const struct record fragments[] = {
        { PAGE + 8, 2 * PAGE, 1, 0 }, { 0, PAGE + 8, 1, 0 },
        { 2 * PAGE - 1, 2, 2, 0 }, { 8 * PAGE, 9 * PAGE, 1, 0 },
        { 6 * PAGE, PAGE, 1, 0 }, { 7 * PAGE, 0, 2, 0 },
    };
    if (!check(fragments, sizeof(fragments) / sizeof(*fragments)) ||
        !check(NULL, 0)) {
        fputs("Fragment, clipping, adjacency or overlap case failed\n", stderr);
        return EXIT_FAILURE;
    }
    struct record bad = { UINT64_MAX - 8, 16, 1, 0 };
    uint64_t work[2], scratch[2];
    if (boot_ram_ranges(&bad, 1, LIMIT, work, scratch) != -1) {
        fputs("Overflowing record was accepted\n", stderr);
        return EXIT_FAILURE;
    }
    for (unsigned i = 0; i < 160; ++i) {
        struct record records[MAX_RECORDS];
        unsigned count = sample() % MAX_RECORDS + 1;
        for (unsigned j = 0; j < count; ++j) {
            uint64_t base = sample() % (LIMIT + PAGE);
            uint64_t length = sample() % (LIMIT / 2);
            uint32_t type = sample() % 5 < 3 ? 1 : 2;
            records[j] = (struct record){ base, length, type, 0 };
        }
        if (!check(records, count)) {
            fprintf(stderr, "Boot memory oracle mismatch on map %u\n", i);
            return EXIT_FAILURE;
        }
    }
    puts("boot memory ranges: PASS");
    return EXIT_SUCCESS;
}

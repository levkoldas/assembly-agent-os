/* Independent Revolve cost and block-size tests. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t n, slots;
    uint64_t *table;
    uint64_t cap;
    uint32_t status, reserved;
    uint32_t *snapshots;
    uint32_t snap_cap, reserved2;
} RV;

typedef struct {
    uint32_t code, n0, n1, slot;
} Act;

_Static_assert(sizeof(RV) == 48, "RV layout");
_Static_assert(offsetof(RV, table) == 8, "table offset");
_Static_assert(offsetof(RV, status) == 24, "status offset");
_Static_assert(offsetof(RV, snapshots) == 32, "snapshots offset");
_Static_assert(sizeof(Act) == 16, "action layout");

extern long revolve_plan(RV *);
extern int64_t revolve_extra_steps(RV *, uint32_t, uint32_t);
extern int64_t revolve_n_advance(uint64_t, uint64_t);
extern int64_t revolve_forward_plan(RV *, uint32_t *, uint32_t);
extern int64_t revolve_schedule(RV *, Act *, uint32_t);

static int check_advance(uint64_t n, uint64_t s, int64_t want)
{
    int64_t got = revolve_n_advance(n, s);
    if (got != want) {
        fprintf(stderr, "n_advance(%llu,%llu)=%lld want %lld\n",
                (unsigned long long)n, (unsigned long long)s,
                (long long)got, (long long)want);
        return 1;
    }
    return 0;
}

int main(void)
{
    enum { N = 10, S = 3 };
    uint64_t *table = calloc((size_t)(N + 1) * (S + 1), sizeof(uint64_t));
    if (!table) return 1;
    uint32_t snaps[8];
    RV c = {N, S, table, (uint64_t)(N + 1) * (S + 1), 0, 0, snaps, 8, 0};
    if (revolve_plan(&c) != 0) {
        fprintf(stderr, "plan failed %u\n", c.status);
        return 1;
    }
    if (revolve_extra_steps(&c, 10, 3) != 15 ||
        revolve_extra_steps(&c, 5, 1) != 10 ||
        revolve_extra_steps(&c, 5, 2) != 6) {
        fprintf(stderr, "costs %lld %lld %lld\n",
                (long long)revolve_extra_steps(&c, 10, 3),
                (long long)revolve_extra_steps(&c, 5, 1),
                (long long)revolve_extra_steps(&c, 5, 2));
        return 1;
    }
    if (check_advance(10, 3, 4) || check_advance(10, 2, 6) ||
        check_advance(5, 1, 4) || check_advance(5, 2, 2) ||
        check_advance(100, 5, 45) || check_advance(7, 3, 2) ||
        check_advance(1, 1, 0)) {
        return 1;
    }

    uint32_t pos[8] = {0};
    int64_t count = revolve_forward_plan(&c, pos, 8);
    if (count != 3 || pos[0] != 0 || pos[1] != 4 || pos[2] != 7) {
        fprintf(stderr, "plan count %lld: %u %u %u\n", (long long)count,
                pos[0], pos[1], pos[2]);
        return 1;
    }
    /* Capacity failure is explicit. */
    if (revolve_forward_plan(&c, pos, 1) != 1) {
        fprintf(stderr, "plan capacity behavior\n");
        return 1;
    }

    /* A second independent context. */
    {
        uint64_t *t2 = calloc((size_t)(6 + 1) * (2 + 1), sizeof(uint64_t));
        RV d = {6, 2, t2, (uint64_t)(6 + 1) * (2 + 1), 0, 0, snaps, 8, 0};
        if (!t2 || revolve_plan(&d) != 0 ||
            revolve_extra_steps(&d, 6, 2) != 8) {
            fprintf(stderr, "second context\n");
            return 1;
        }
        free(t2);
    }


    /* Full schedule for n=10, slots=3. */
    {
        Act acts[48];
        int64_t ac = revolve_schedule(&c, acts, 48);
        static const Act want[] = {
            {1,0,4,0},{1,4,7,1},{1,7,9,2},{1,9,10,0xFFFFFFFF},{2,0,0,0},
            {5,10,9,0},{3,7,0,0},{1,7,8,0xFFFFFFFF},{1,8,9,0xFFFFFFFF},
            {5,9,8,0},{4,7,0,0},{1,7,8,0xFFFFFFFF},{5,8,7,0},
            {3,4,0,0},{1,4,5,0xFFFFFFFF},{1,5,6,2},{1,6,7,0xFFFFFFFF},
            {5,7,6,0},{4,5,0,0},{1,5,6,0xFFFFFFFF},{5,6,5,0},
            {4,4,0,0},{1,4,5,0xFFFFFFFF},{5,5,4,0},{3,0,0,0},
            {1,0,1,0xFFFFFFFF},{1,1,2,1},{1,2,3,2},{1,3,4,0xFFFFFFFF},
            {5,4,3,0},{4,2,0,0},{1,2,3,0xFFFFFFFF},{5,3,2,0},
            {4,1,0,0},{1,1,2,0xFFFFFFFF},{5,2,1,0},{4,0,0,0},
            {1,0,1,0xFFFFFFFF},{5,1,0,0},{6,0,0,0},
        };
        if (ac != (int64_t)(sizeof(want)/sizeof(want[0]))) {
            fprintf(stderr, "schedule count %lld\n", (long long)ac);
            return 1;
        }
        for (size_t i = 0; i < sizeof(want)/sizeof(want[0]); i++) {
            if (acts[i].code != want[i].code || acts[i].n0 != want[i].n0 ||
                acts[i].n1 != want[i].n1 || acts[i].slot != want[i].slot) {
                fprintf(stderr, "action %zu: %u %u %u %u\n", i,
                        acts[i].code, acts[i].n0, acts[i].n1, acts[i].slot);
                return 1;
            }
        }
        int64_t capped = revolve_schedule(&c, acts, 10);
        if (capped != -1) {
            fprintf(stderr, "schedule capacity not rejected: %lld\n", (long long)capped);
            return 1;
        }
    }

    puts("revolve: all tests passed");
    free(table);
    return 0;
}

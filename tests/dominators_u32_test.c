#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t dominators_work_bytes(uint64_t n, uint64_t edges);
extern int dominators_u32(void *ctx);

typedef struct {
    uint64_t n, root;
    const uint32_t *row, *col;
    uint32_t *idom;
    void *work;
    uint64_t work_bytes;
} Dom;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x1234567890abcdefULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static void reachable(const uint32_t *row, const uint32_t *col, uint32_t n,
                      uint32_t root, uint8_t *seen) {
    uint32_t *stack = malloc((n ? n : 1) * sizeof(uint32_t));
    uint32_t sp = 0;
    seen[root] = 1; stack[sp++] = root;
    while (sp) {
        uint32_t u = stack[--sp];
        for (uint32_t i = row[u]; i < row[u+1]; i++) {
            uint32_t v = col[i];
            if (!seen[v]) { seen[v] = 1; stack[sp++] = v; }
        }
    }
    free(stack);
}

/* Brute-force dominance by removing each candidate and testing reachability. */
static int can_reach(const uint32_t *row, const uint32_t *col, uint32_t n,
                     uint32_t root, uint32_t target, int skip) {
    uint8_t *seen = calloc(n, 1);
    uint32_t *stack = malloc((n ? n : 1) * sizeof(uint32_t));
    uint32_t sp = 0;
    if ((int)root != skip) { seen[root] = 1; stack[sp++] = root; }
    while (sp) {
        uint32_t u = stack[--sp];
        if (u == target) break;
        for (uint32_t i = row[u]; i < row[u+1]; i++) {
            uint32_t v = col[i];
            if ((int)v == skip || seen[v]) continue;
            seen[v] = 1; stack[sp++] = v;
        }
    }
    int r = seen[target];
    free(seen); free(stack);
    return r;
}

static void ref_dom(const uint32_t *row, const uint32_t *col, uint32_t n,
                    uint32_t root, uint32_t *idom) {
    uint8_t *dom = calloc((size_t)n * n, 1);
    uint8_t *reach = calloc(n, 1);
    reachable(row, col, n, root, reach);
    for (uint32_t v = 0; v < n; v++) {
        if (!reach[v]) { idom[v] = 0xffffffffu; continue; }
        if (v == root) { idom[v] = root; continue; }
        for (uint32_t d = 0; d < n; d++) {
            if (d == v) dom[v*n+d] = 1;
            else if (d == root) dom[v*n+d] = 1;
            else dom[v*n+d] = !can_reach(row, col, n, root, v, (int)d);
        }
    }
    for (uint32_t v = 0; v < n; v++) {
        if (!reach[v] || v == root) continue;
        uint32_t best = 0xffffffffu;
        for (uint32_t d = 0; d < n; d++) {
            if (d == v || !dom[v*n+d]) continue;
            int closest = 1;
            for (uint32_t e = 0; e < n; e++) {
                if (!reach[e] || e == v || e == d) continue;
                if (dom[v*n+e] && !dom[d*n+e]) { closest = 0; break; }
            }
            if (closest) { best = d; break; }
        }
        idom[v] = best;
    }
    free(dom); free(reach);
}

int main(void) {
    check(dominators_work_bytes(0, 0) == 0, "work zero");
    for (unsigned t = 0; t < 600; t++) {
        uint32_t n = 1 + (rnd() % 12);
        uint32_t root = rnd() % n;
        uint32_t *row = calloc(n + 1, sizeof(uint32_t));
        uint32_t edges = 0;
        /* Random graph, deliberately including unreachable vertices. */
        for (uint32_t u = 0; u < n; u++) {
            row[u] = edges;
            uint32_t deg = (rnd() % 4 == 0) ? 0 : 1 + (rnd() % 3);
            edges += deg;
        }
        row[n] = edges;
        uint32_t *col = malloc((edges ? edges : 1) * sizeof(uint32_t));
        uint32_t e = 0;
        for (uint32_t u = 0; u < n; u++)
            for (uint32_t d = row[u]; d < row[u+1]; d++)
                col[e++] = rnd() % n;
        uint64_t wb = dominators_work_bytes(n, edges);
        uint8_t *work = malloc(wb ? wb : 1);
        uint32_t *idom = malloc(n * sizeof(uint32_t));
        uint32_t *ref = malloc(n * sizeof(uint32_t));
        check(row && col && work && idom && ref, "allocation");
        if (!row || !col || !work || !idom || !ref) return 1;
        Dom c = {n, root, row, col, idom, work, wb};
        check(dominators_u32(&c) == 0, "dominator status");
        ref_dom(row, col, n, root, ref);
        check(memcmp(idom, ref, n * sizeof(uint32_t)) == 0, "dominators match");
        free(row); free(col); free(work); free(idom); free(ref);
    }

    /* Chain 0 -> 1 -> 2; 3 is unreachable. */
    uint32_t row[] = {0,1,2,2,2};
    uint32_t col[] = {1,2};
    uint32_t idom[4];
    uint64_t wb = dominators_work_bytes(4, 2);
    uint8_t *work = malloc(wb);
    Dom c = {4, 0, row, col, idom, work, wb};
    check(dominators_u32(&c) == 0, "chain status");
    check(idom[0] == 0 && idom[1] == 0 && idom[2] == 1, "chain values");
    check(idom[3] == 0xffffffffu, "chain unreachable");
    free(work);

    wb = dominators_work_bytes(4, 2);
    work = malloc(wb);
    Dom small = {4, 0, row, col, idom, work, wb - 1};
    check(dominators_u32(&small) == 2, "short work");
    free(work);
    uint32_t badrow[] = {1,1,2,2,2};
    work = malloc(wb);
    Dom bad = {4, 0, badrow, col, idom, work, wb};
    check(dominators_u32(&bad) == 3, "invalid row");
    free(work);
    uint32_t badcol[] = {1, 99};
    work = malloc(wb);
    Dom badc = {4, 0, row, badcol, idom, work, wb};
    check(dominators_u32(&badc) == 3, "invalid column");
    free(work);
    Dom null = {4, 0, NULL, col, idom, NULL, 0};
    check(dominators_u32(&null) == 1, "null row");
    Dom zero = {0, 0, row, col, idom, NULL, 0};
    check(dominators_u32(&zero) == 1, "zero n");

    if (failures) { printf("dominators_u32: %d failures\n", failures); return 1; }
    printf("dominators_u32: all tests passed\n");
    return 0;
}

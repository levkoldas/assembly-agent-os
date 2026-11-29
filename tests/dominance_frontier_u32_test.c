#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t dominators_work_bytes(uint64_t, uint64_t);
extern int dominators_u32(void *);
extern uint64_t dominance_frontier_work_bytes(uint64_t, uint64_t);
extern int dominance_frontier_u32(void *);

typedef struct {
    uint64_t n, root;
    const uint32_t *row, *col;
    uint32_t *idom;
    void *work;
    uint64_t work_bytes;
} Dom;

typedef struct {
    uint64_t n, root;
    const uint32_t *row, *col;
    const uint32_t *idom;
    uint32_t *df_ptr, *df_idx;
    uint64_t cap;
    void *work;
    uint64_t work_bytes;
} DF;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x1234567890abcdefULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static uint32_t ref_frontier(const uint32_t *row, const uint32_t *col, uint32_t n,
                             const uint32_t *idom, uint32_t *ptr, uint32_t *idx) {
    uint32_t edges = row[n];
    uint32_t *pp = calloc(n + 1, sizeof(uint32_t));
    uint32_t *pi = malloc((edges ? edges : 1) * sizeof(uint32_t));
    for (uint32_t u = 0; u < n; u++)
        for (uint32_t i = row[u]; i < row[u+1]; i++) pp[col[i] + 1]++;
    for (uint32_t i = 1; i <= n; i++) pp[i] += pp[i-1];
    uint32_t *cur = malloc((n ? n : 1) * sizeof(uint32_t));
    memcpy(cur, pp, n * sizeof(uint32_t));
    for (uint32_t u = 0; u < n; u++)
        for (uint32_t i = row[u]; i < row[u+1]; i++) {
            uint32_t v = col[i];
            pi[cur[v]++] = u;
        }
    memset(ptr, 0, (n + 1) * sizeof(uint32_t));
    for (uint32_t b = 0; b < n; b++) {
        uint32_t idb = idom[b];
        if (idb == 0xffffffffu) continue;
        uint32_t count = 0;
        for (uint32_t i = pp[b]; i < pp[b+1]; i++)
            if (idom[pi[i]] != 0xffffffffu) count++;
        if (count < 2) continue;
        for (uint32_t i = pp[b]; i < pp[b+1]; i++) {
            uint32_t p = pi[i];
            if (idom[p] == 0xffffffffu) continue;
            uint32_t r = p;
            while (r != idb && r != 0xffffffffu) {
                ptr[r + 1]++;
                r = idom[r];
            }
        }
    }
    for (uint32_t i = 1; i <= n; i++) ptr[i] += ptr[i-1];
    uint32_t total = ptr[n];
    memcpy(cur, ptr, n * sizeof(uint32_t));
    for (uint32_t b = 0; b < n; b++) {
        uint32_t idb = idom[b];
        if (idb == 0xffffffffu) continue;
        uint32_t count = 0;
        for (uint32_t i = pp[b]; i < pp[b+1]; i++)
            if (idom[pi[i]] != 0xffffffffu) count++;
        if (count < 2) continue;
        for (uint32_t i = pp[b]; i < pp[b+1]; i++) {
            uint32_t p = pi[i];
            if (idom[p] == 0xffffffffu) continue;
            uint32_t r = p;
            while (r != idb && r != 0xffffffffu) {
                idx[cur[r]++] = b;
                r = idom[r];
            }
        }
    }
    free(pp); free(pi); free(cur);
    return total;
}

int main(void) {
    check(dominance_frontier_work_bytes(0, 0) == 0, "work zero");
    check(dominance_frontier_work_bytes(3, 4) == 44, "work three");

    for (unsigned t = 0; t < 500; t++) {
        uint32_t n = 1 + (rnd() % 12);
        uint32_t root = rnd() % n;
        uint32_t *row = calloc(n + 1, sizeof(uint32_t));
        uint32_t edges = 0;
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
        uint32_t *idom = malloc(n * sizeof(uint32_t));
        void *dwork = malloc(dominators_work_bytes(n, edges));
        Dom dc = {n, root, row, col, idom, dwork, dominators_work_bytes(n, edges)};
        check(dominators_u32(&dc) == 0, "dominator precondition");
        uint64_t cap = (edges ? edges : 1) * (uint64_t)n;
        uint32_t *ptr = malloc((n + 1) * sizeof(uint32_t));
        uint32_t *idx = malloc(cap * sizeof(uint32_t));
        uint32_t *rptr = malloc((n + 1) * sizeof(uint32_t));
        uint32_t *ridx = malloc(cap * sizeof(uint32_t));
        void *fwork = malloc(dominance_frontier_work_bytes(n, edges) ? dominance_frontier_work_bytes(n, edges) : 1);
        check(ptr && idx && rptr && ridx && fwork, "allocation");
        if (!ptr || !idx || !rptr || !ridx || !fwork) return 1;
        uint32_t total = ref_frontier(row, col, n, idom, rptr, ridx);
        DF f = {n, root, row, col, idom, ptr, idx, cap, fwork,
                dominance_frontier_work_bytes(n, edges)};
        check(dominance_frontier_u32(&f) == 0, "frontier status");
        check(memcmp(ptr, rptr, (n + 1) * sizeof(uint32_t)) == 0, "frontier offsets");
        check(memcmp(idx, ridx, total * sizeof(uint32_t)) == 0, "frontier edges");
        if (total > 0) {
            DF small = f;
            small.cap = total - 1;
            check(dominance_frontier_u32(&small) == 2, "frontier capacity");
            check(memcmp(ptr, rptr, (n + 1) * sizeof(uint32_t)) == 0,
                  "frontier offsets after capacity");
        }
        free(row); free(col); free(idom); free(dwork); free(ptr); free(idx);
        free(rptr); free(ridx); free(fwork);
    }

    uint32_t row[] = {0,2,4,6,6};
    uint32_t col[] = {1,2,3,3,3,3};
    uint32_t idom[4] = {0,0,0,0};
    uint32_t ptr[5], idx[24], rptr[5], ridx[24];
    void *fw = malloc(dominance_frontier_work_bytes(4, 6));
    DF f = {4, 0, row, col, idom, ptr, idx, 24, fw, dominance_frontier_work_bytes(4, 6)};
    check(dominance_frontier_u32(&f) == 0, "fixed status");
    uint32_t total = ref_frontier(row, col, 4, idom, rptr, ridx);
    check(memcmp(ptr, rptr, 5 * sizeof(uint32_t)) == 0, "fixed offsets");
    check(memcmp(idx, ridx, total * sizeof(uint32_t)) == 0, "fixed edges");
    free(fw);

    DF bad = {4, 0, NULL, col, idom, ptr, idx, 24, NULL, 0};
    check(dominance_frontier_u32(&bad) == 1, "null row");
    DF badw = {4, 0, row, col, idom, ptr, idx, 24, NULL, 0};
    check(dominance_frontier_u32(&badw) == 1, "null work");
    DF badc = {4, 0, row, col, idom, ptr, NULL, 24, (void*)1, 16};
    check(dominance_frontier_u32(&badc) == 1, "null idx");

    if (failures) { printf("dominance_frontier_u32: %d failures\n", failures); return 1; }
    printf("dominance_frontier_u32: all tests passed\n");
    return 0;
}

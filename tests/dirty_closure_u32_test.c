#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t dirty_work_bytes(uint64_t);
extern int dirty_closure_u32(void *);

typedef struct {
    uint64_t n;
    const uint32_t *row, *col;
    const uint8_t *changed;
    uint8_t *dirty;
    uint32_t *work;
    uint64_t work_bytes, bitmap_bytes;
} DC;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x3f84d5b5b5470917ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}
static int bit(const uint8_t *b, uint32_t i) { return (b[i >> 3] >> (i & 7)) & 1; }

int main(void) {
    check(dirty_work_bytes(0) == 0, "zero work");
    check(dirty_work_bytes(7) == 28, "work formula");

    for (unsigned t = 0; t < 2000; t++) {
        uint32_t n = rnd() % 32;
        uint32_t *row = calloc(n + 1, sizeof(uint32_t));
        uint32_t edges = 0;
        for (uint32_t u = 0; u < n; u++) {
            row[u] = edges;
            edges += (rnd() % 4 == 0) ? 0 : 1 + (rnd() % 3);
        }
        row[n] = edges;
        uint32_t *col = malloc((edges ? edges : 1) * 4);
        for (uint32_t e = 0; e < edges; e++) col[e] = rnd() % (n ? n : 1);
        uint64_t bytes = (n + 7) / 8;
        uint8_t *changed = calloc(bytes ? bytes : 1, 1);
        uint8_t *dirty = calloc(bytes ? bytes : 1, 1);
        uint8_t *ref = calloc(bytes ? bytes : 1, 1);
        uint32_t *work = malloc((n ? n : 1) * 4);
        uint32_t *q = malloc((n ? n : 1) * 4);
        check(row && col && changed && dirty && ref && work && q, "allocation");
        if (!row || !col || !changed || !dirty || !ref || !work || !q) return 1;
        for (uint32_t i = 0; i < n; i++)
            if (rnd() % 5 == 0) changed[i >> 3] |= 1u << (i & 7);

        uint32_t qt = 0;
        for (uint32_t i = 0; i < n; i++)
            if (bit(changed, i)) { ref[i >> 3] |= 1u << (i & 7); q[qt++] = i; }
        for (uint32_t qh = 0; qh < qt; qh++) {
            uint32_t u = q[qh];
            for (uint32_t e = row[u]; e < row[u + 1]; e++) {
                uint32_t v = col[e];
                if (bit(ref, v)) continue;
                ref[v >> 3] |= 1u << (v & 7);
                q[qt++] = v;
            }
        }

        DC dc = {n, row, col, changed, dirty, work, dirty_work_bytes(n), bytes};
        check(dirty_closure_u32(&dc) == 0, "status");
        check(memcmp(dirty, ref, bytes) == 0, "closure");
        for (uint32_t i = n; i < bytes * 8; i++)
            check(!bit(dirty, i), "tail bits");
        if (n) {
            DC shortwork = dc;
            shortwork.work_bytes = dirty_work_bytes(n) - 1;
            check(dirty_closure_u32(&shortwork) == 2, "short work");
        }
        if (edges) {
            uint32_t *badcol = malloc(edges * 4);
            memcpy(badcol, col, edges * 4);
            badcol[0] = n + 1;
            uint8_t *badchanged = malloc(bytes ? bytes : 1);
            memset(badchanged, 0xff, bytes ? bytes : 1);
            DC bad = dc;
            bad.col = badcol;
            bad.changed = badchanged;
            check(dirty_closure_u32(&bad) == 1, "edge range");
            free(badcol); free(badchanged);
        }
        free(row); free(col); free(changed); free(dirty); free(ref);
        free(work); free(q);
    }

    DC empty = {0, NULL, NULL, NULL, NULL, NULL, 0, 0};
    check(dirty_closure_u32(&empty) == 0, "empty graph");

    if (failures) { printf("dirty_closure_u32: %d failures\n", failures); return 1; }
    printf("dirty_closure_u32: all tests passed\n");
    return 0;
}

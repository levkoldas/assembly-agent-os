#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t dominators_work_bytes(uint64_t, uint64_t);
extern int dominators_u32(void *);
extern uint64_t natural_loop_work_bytes(uint64_t, uint64_t);
extern int natural_loop_u32(void *, uint32_t, uint32_t);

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
    uint32_t *bitmap;
    void *work;
    uint64_t work_bytes, bitmap_bytes;
} NL;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x6a09e667f3bcc909ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static int ref_back_edge(uint32_t n, uint32_t root, const uint32_t *idom,
                         uint32_t source, uint32_t header) {
    uint32_t x = source;
    for (uint32_t step = 0; step < n; step++) {
        if (x == header) return 1;
        if (x == root || x == 0xffffffffu || x >= n) return 0;
        x = idom[x];
    }
    return 0;
}

static void bit_set(uint8_t *b, uint32_t i) {
    b[i >> 3] |= (uint8_t)(1u << (i & 7));
}
static int bit_test(const uint8_t *b, uint32_t i) {
    return (b[i >> 3] >> (i & 7)) & 1u;
}

static void ref_loop(uint32_t n, const uint32_t *row, const uint32_t *col,
                     uint32_t source, uint32_t header, uint8_t *bits,
                     uint32_t *stack) {
    memset(bits, 0, (n + 7) / 8);
    bit_set(bits, header);
    if (source == header) return;
    bit_set(bits, source);
    uint32_t top = 0;
    stack[top++] = source;
    while (top) {
        uint32_t u = stack[--top];
        for (uint32_t v = 0; v < n; v++) {
            int pred = 0;
            if (bit_test(bits, v)) continue;
            for (uint32_t i = row[v]; i < row[v + 1]; i++)
                if (col[i] == u) { pred = 1; break; }
            if (!pred) continue;
            bit_set(bits, v);
            stack[top++] = v;
        }
    }
}

int main(void) {
    check(natural_loop_work_bytes(0, 0) == 0, "work zero");
    check(natural_loop_work_bytes(3, 4) == 44, "work three");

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
            for (uint32_t d = row[u]; d < row[u + 1]; d++)
                col[e++] = rnd() % n;
        uint32_t *idom = malloc(n * sizeof(uint32_t));
        uint64_t dwb = dominators_work_bytes(n, edges);
        void *dwork = malloc(dwb ? dwb : 1);
        Dom dc = {n, root, row, col, idom, dwork, dwb};
        check(dominators_u32(&dc) == 0, "dominator precondition");

        uint64_t bytes = (n + 7) / 8;
        uint32_t *bitmap = malloc(bytes ? bytes : 1);
        uint32_t *refbits = malloc(bytes ? bytes : 1);
        uint32_t *stack = malloc(n * sizeof(uint32_t));
        uint64_t wb = natural_loop_work_bytes(n, edges);
        void *work = malloc(wb ? wb : 1);
        check(bitmap && refbits && stack && work, "allocation");
        if (!bitmap || !refbits || !stack || !work) return 1;
        NL nl = {n, root, row, col, idom, bitmap, work, wb, bytes};

        for (uint32_t source = 0; source < n; source++) {
            for (uint32_t header = 0; header < n; header++) {
                int is_edge = 0;
                for (uint32_t i = row[header]; i < row[header + 1]; i++)
                    if (col[i] == source) is_edge = 1;
                if (!is_edge) continue;
                int back = ref_back_edge(n, root, idom, source, header);
                if (back) {
                    ref_loop(n, row, col, source, header, (uint8_t *)refbits, stack);
                    memset(bitmap, 0x5a, bytes);
                    check(natural_loop_u32(&nl, source, header) == 0,
                          "back edge status");
                    check(memcmp(bitmap, refbits, bytes) == 0, "loop members");
                } else {
                    memset(bitmap, 0xa5, bytes);
                    check(natural_loop_u32(&nl, source, header) == 4,
                          "non-back status");
                    for (uint64_t i = 0; i < bytes; i++)
                        check(((uint8_t *)bitmap)[i] == 0xa5,
                              "non-back leaves bitmap");
                }
            }
        }

        NL small = nl;
        if (wb) {
            small.work_bytes = wb - 1;
            check(natural_loop_u32(&small, 0, 0) == 2, "small work");
        }
        small = nl;
        if (bytes) {
            small.bitmap_bytes = bytes - 1;
            check(natural_loop_u32(&small, 0, 0) == 3, "small bitmap");
        }
        NL bad = nl;
        bad.work = NULL;
        check(natural_loop_u32(&bad, 0, 0) == 1, "null work");
        bad = nl;
        bad.bitmap = NULL;
        check(natural_loop_u32(&bad, 0, 0) == 1, "null bitmap");
        check(natural_loop_u32(&nl, n, 0) == 1, "source range");
        check(natural_loop_u32(&nl, 0, n) == 1, "header range");

        free(row); free(col); free(idom); free(dwork);
        free(bitmap); free(refbits); free(stack); free(work);
    }

    uint32_t row[] = {0, 1, 3, 4, 4};
    uint32_t col[] = {1, 2, 3, 1};
    uint32_t idom[4] = {0, 0, 1, 1};
    uint8_t bits[1] = {0};
    uint32_t stack[4];
    uint8_t ref[1];
    void *work = malloc(natural_loop_work_bytes(4, 4));
    NL nl = {4, 0, row, col, idom, (uint32_t *)bits, work,
             natural_loop_work_bytes(4, 4), 1};
    check(natural_loop_u32(&nl, 2, 1) == 0, "fixed back edge");
    ref_loop(4, row, col, 2, 1, ref, stack);
    check(memcmp(bits, ref, 1) == 0, "fixed members");
    check(bit_test(bits, 1) && bit_test(bits, 2) &&
          !bit_test(bits, 0) && !bit_test(bits, 3), "fixed exact");
    check(natural_loop_u32(&nl, 2, 2) == 4, "absent self edge");
    free(work);

    uint32_t srow[] = {0, 1};
    uint32_t scol[] = {0};
    uint32_t sidom[1] = {0};
    uint8_t sbits[1] = {0};
    work = malloc(natural_loop_work_bytes(1, 1));
    NL self = {1, 0, srow, scol, sidom, (uint32_t *)sbits, work,
               natural_loop_work_bytes(1, 1), 1};
    check(natural_loop_u32(&self, 0, 0) == 0, "self loop");
    check(sbits[0] == 1, "self members");
    free(work);

    if (failures) { printf("natural_loop_u32: %d failures\n", failures); return 1; }
    printf("natural_loop_u32: all tests passed\n");
    return 0;
}

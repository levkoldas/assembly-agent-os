#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t push_relabel_work_bytes(uint64_t, uint64_t);
extern int push_relabel_u64(void *);
extern int push_relabel_cut_u32(void *, uint8_t *, uint64_t);

typedef struct {
    uint64_t v, e;
    const uint32_t *tails, *heads;
    const uint64_t *cap;
    uint32_t src, pad0;
    uint32_t sink, pad1;
    void *work;
    uint64_t work_bytes, flow;
} PR;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0xbe5466cf34e90c6cULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static uint64_t edmonds_karp(uint32_t v, uint32_t e, const uint32_t *tails,
                             const uint32_t *heads, const uint64_t *cap,
                             uint32_t s, uint32_t t) {
    uint64_t r[64][64];
    memset(r, 0, sizeof(r));
    for (uint32_t i = 0; i < e; i++) r[tails[i]][heads[i]] += cap[i];
    uint64_t flow = 0;
    for (;;) {
        int32_t parent[64];
        uint8_t seen[64];
        memset(parent, -1, sizeof(parent));
        memset(seen, 0, sizeof(seen));
        uint32_t q[64], qh = 0, qt = 0;
        q[qt++] = s;
        seen[s] = 1;
        while (qh < qt && !seen[t]) {
            uint32_t u = q[qh++];
            for (uint32_t x = 0; x < v; x++)
                if (!seen[x] && r[u][x] > 0) {
                    seen[x] = 1;
                    parent[x] = (int32_t)u;
                    q[qt++] = x;
                }
        }
        if (!seen[t]) break;
        uint64_t add = UINT64_MAX;
        for (uint32_t x = t; x != s; x = (uint32_t)parent[x]) {
            uint32_t p = (uint32_t)parent[x];
            if (r[p][x] < add) add = r[p][x];
        }
        for (uint32_t x = t; x != s; x = (uint32_t)parent[x]) {
            uint32_t p = (uint32_t)parent[x];
            r[p][x] -= add;
            r[x][p] += add;
        }
        flow += add;
    }
    return flow;
}

int main(void) {
    check(push_relabel_work_bytes(0, 0) == 0, "zero work");
    check(push_relabel_work_bytes(3, 4) == 175, "work formula");

    for (unsigned t = 0; t < 2000; t++) {
        uint32_t v = 2 + (rnd() % 7);
        uint32_t e = rnd() % 18;
        uint32_t src = rnd() % v;
        uint32_t sink = rnd() % v;
        if (src == sink) sink = (sink + 1) % v;
        uint32_t *tails = malloc((e ? e : 1) * 4);
        uint32_t *heads = malloc((e ? e : 1) * 4);
        uint64_t *cap = malloc((e ? e : 1) * 8);
        for (uint32_t i = 0; i < e; i++) {
            tails[i] = rnd() % v;
            heads[i] = rnd() % v;
            cap[i] = rnd() % 21;
        }
        uint64_t wb = push_relabel_work_bytes(v, e);
        void *work = malloc(wb);
        check(work != NULL, "allocation");
        if (!work) return 1;
        PR pr = {v, e, tails, heads, cap, src, 0, sink, 0, work, wb, 0};
        check(push_relabel_u64(&pr) == 0, "status");
        uint64_t ref = edmonds_karp(v, e, tails, heads, cap, src, sink);
        check(pr.flow == ref, "max flow");
        uint64_t bytes = (v + 7) / 8;
        uint8_t *cut = calloc(bytes ? bytes : 1, 1);
        check(cut != NULL, "cut allocation");
        if (!cut) return 1;
        check(push_relabel_cut_u32(&pr, cut, bytes) == 0, "cut status");
        check((cut[src >> 3] >> (src & 7)) & 1, "source in cut");
        check(!((cut[sink >> 3] >> (sink & 7)) & 1), "sink outside cut");
        uint64_t cutcap = 0;
        for (uint32_t i = 0; i < e; i++) {
            int ts = (cut[tails[i] >> 3] >> (tails[i] & 7)) & 1;
            int hs = (cut[heads[i] >> 3] >> (heads[i] & 7)) & 1;
            if (ts && !hs) cutcap += cap[i];
        }
        check(cutcap == ref, "cut capacity");
        free(cut);
        PR bad = pr;
        bad.work_bytes = wb - 1;
        check(push_relabel_u64(&bad) == 2, "short work");
        free(tails); free(heads); free(cap); free(work);
    }

    uint32_t tails[] = {0, 0, 1, 2};
    uint32_t heads[] = {1, 2, 3, 3};
    uint64_t cap[] = {3, 2, 4, 1};
    uint64_t wb = push_relabel_work_bytes(4, 4);
    void *work = malloc(wb);
    PR pr = {4, 4, tails, heads, cap, 0, 0, 3, 0, work, wb, 0};
    check(push_relabel_u64(&pr) == 0, "fixed status");
    check(pr.flow == 4, "fixed flow");
    uint8_t fcut[1] = {0};
    check(push_relabel_cut_u32(&pr, fcut, 1) == 0, "fixed cut status");
    check(fcut[0] == 0x05, "fixed cut membership");

    PR same = pr;
    same.sink = 0;
    check(push_relabel_u64(&same) == 1, "source equals sink");
    PR range = pr;
    range.src = 4;
    check(push_relabel_u64(&range) == 1, "source range");
    PR zero = {2, 0, NULL, NULL, NULL, 0, 0, 1, 0, work, wb, 0};
    check(push_relabel_u64(&zero) == 0, "empty graph status");
    check(zero.flow == 0, "empty graph flow");
    free(work);

    if (failures) { printf("push_relabel_u64: %d failures\n", failures); return 1; }
    printf("push_relabel_u64: all tests passed\n");
    return 0;
}

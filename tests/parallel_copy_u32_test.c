#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t parallel_copy_work_bytes(uint64_t, uint64_t);
extern int parallel_copy_u32(void *);

typedef struct {
    uint64_t n;
    const uint32_t *src, *dst;
    uint64_t nregs;
    uint32_t scratch;
    uint32_t *out;
    uint64_t cap;
    void *work;
    uint64_t work_bytes, out_count;
} PC;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x243f6a8885a308d3ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static int run_case(uint32_t n, uint32_t nregs, uint32_t scratch,
                    const uint32_t *src, const uint32_t *dst,
                    uint32_t *out, uint64_t cap, uint64_t wb,
                    void *work, uint64_t *count) {
    PC pc = {n, src, dst, nregs, scratch, out, cap, work, wb, 0};
    int e = parallel_copy_u32(&pc);
    *count = pc.out_count;
    return e;
}

int main(void) {
    check(parallel_copy_work_bytes(0, 3) == 0, "zero copies");
    check(parallel_copy_work_bytes(3, 10) == 55, "work formula");

    for (unsigned t = 0; t < 2000; t++) {
        uint32_t nregs = 2 + (rnd() % 9);
        uint32_t scratch = nregs - 1;
        uint32_t limit = nregs - 1;
        uint32_t n = rnd() % (limit + 1);
        uint32_t src[16], dst[16];
        uint32_t pool[16];
        for (uint32_t i = 0; i < limit; i++) pool[i] = i;
        for (uint32_t i = limit; i > 1; i--) {
            uint32_t j = rnd() % i;
            uint32_t z = pool[i - 1]; pool[i - 1] = pool[j]; pool[j] = z;
        }
        for (uint32_t i = 0; i < n; i++) {
            dst[i] = pool[i];
            src[i] = rnd() % limit;
        }
        uint64_t wb = parallel_copy_work_bytes(n, nregs);
        void *work = malloc(wb ? wb : 1);
        uint32_t *out = malloc((n + nregs + 2) * 8);
        uint32_t *out2 = malloc((n + nregs + 2) * 8);
        check(work && out && out2, "allocation");
        if (!work || !out || !out2) return 1;
        uint64_t count = 0;
        int e = run_case(n, nregs, scratch, src, dst, out, n + nregs + 2,
                         wb, work, &count);
        check(e == 0, "status");
        uint32_t init[16], regs[16];
        for (uint32_t i = 0; i < nregs; i++) init[i] = regs[i] = 1000 + i;
        for (uint64_t i = 0; i < count; i++) {
            uint32_t d = out[i * 2], s = out[i * 2 + 1];
            check(d < nregs && s < nregs, "move range");
            regs[d] = regs[s];
        }
        for (uint32_t i = 0; i < n; i++)
            check(regs[dst[i]] == init[src[i]], "copy semantics");

        if (count) {
            uint64_t c2 = 0;
            int e2 = run_case(n, nregs, scratch, src, dst, out2, count - 1,
                              wb, work, &c2);
            check(e2 == 2, "short output status");
            check(c2 == count - 1, "short output count");
        }

        if (n >= 2) {
            uint32_t badsrc[16], baddst[16];
            memcpy(badsrc, src, n * 4);
            memcpy(baddst, dst, n * 4);
            baddst[1 % n] = baddst[0];
            uint64_t c3;
            check(run_case(n, nregs, scratch, badsrc, baddst, out, 100,
                           wb, work, &c3) == 1, "duplicate dst");
            badsrc[0] = scratch;
            check(run_case(n, nregs, scratch, badsrc, dst, out, 100,
                           wb, work, &c3) == 1, "scratch source");
            badsrc[0] = src[0];
            check(run_case(n, nregs, scratch, badsrc, dst, out, 100,
                           wb ? wb - 1 : 0, work, &c3) == 3,
                  "short work");
        }
        free(work); free(out); free(out2);
    }

    uint32_t src[] = {1, 2, 0};
    uint32_t dst[] = {0, 1, 2};
    uint32_t out[8];
    void *work = malloc(parallel_copy_work_bytes(3, 4));
    uint64_t count;
    int e = run_case(3, 4, 3, src, dst, out, 8,
                     parallel_copy_work_bytes(3, 4), work, &count);
    check(e == 0, "cycle status");
    uint32_t regs[4] = {10, 20, 30, 40}, init[4] = {10, 20, 30, 40};
    for (uint64_t i = 0; i < count; i++) regs[out[i * 2]] = regs[out[i * 2 + 1]];
    check(regs[0] == init[1] && regs[1] == init[2] && regs[2] == init[0],
          "cycle semantics");
    free(work);

    uint32_t fan_src[] = {0, 0, 0};
    uint32_t fan_dst[] = {1, 2, 3};
    work = malloc(parallel_copy_work_bytes(3, 5));
    e = run_case(3, 5, 4, fan_src, fan_dst, out, 8,
                 parallel_copy_work_bytes(3, 5), work, &count);
    check(e == 0, "fanout status");
    uint32_t fr[5] = {7, 8, 9, 10, 11};
    for (uint64_t i = 0; i < count; i++) fr[out[i * 2]] = fr[out[i * 2 + 1]];
    check(fr[1] == 7 && fr[2] == 7 && fr[3] == 7, "fanout semantics");
    free(work);

    PC zero = {0, NULL, NULL, 4, 3, NULL, 0, NULL, 0, 0};
    check(parallel_copy_u32(&zero) == 0, "zero with null arrays");
    check(zero.out_count == 0, "zero count");
    if (failures) { printf("parallel_copy_u32: %d failures\n", failures); return 1; }
    printf("parallel_copy_u32: all tests passed\n");
    return 0;
}

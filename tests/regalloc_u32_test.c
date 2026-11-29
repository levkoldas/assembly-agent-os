#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t regalloc_scan_work_bytes(uint64_t n, uint64_t phys);
extern uint64_t regalloc_intervals_build(const void *ranges, uint64_t n,
                                         void *out, uint64_t cap);
extern int regalloc_linear_scan(const void *intervals, uint64_t n,
                                uint64_t phys, uint32_t *out_assignment,
                                uint32_t *out_spills, void *work);
extern uint64_t regalloc_parallel_copy(const void *moves, uint64_t nmoves,
                                       void *out_order, uint64_t out_cap);

#define RA_TEMP   0xfffffffeu
#define RA_SPILL  0xffffffffu
#define RA_NOSLOT 0xffffffffu
#define RA_ERR    ((uint64_t)-1)

#define NV       64
#define NLOC     8
#define MAXN     NV
#define WORKMAX  (8 * 8 + 4 * MAXN + 16)

typedef struct { uint32_t vreg, start, end; } Live;
typedef struct { uint32_t vreg, start, end, index; } Interval;
typedef struct { uint32_t dst, src; } Move;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

/* --------------------------------------------------------- reference build */
static int interval_lt(const Interval *a, const Interval *b) {
    if (a->start != b->start) return a->start < b->start;
    if (a->end != b->end) return a->end < b->end;
    if (a->vreg != b->vreg) return a->vreg < b->vreg;
    return a->index < b->index;
}

static void ref_build(const Live *in, uint32_t n, Interval *out) {
    for (uint32_t i = 0; i < n; i++) {
        out[i].vreg = in[i].vreg;
        out[i].start = in[i].start;
        out[i].end = in[i].end;
        out[i].index = i;
    }
    for (uint32_t i = 1; i < n; i++) {
        Interval key = out[i];
        uint32_t j = i;
        while (j > 0 && interval_lt(&key, &out[j - 1])) {
            out[j] = out[j - 1];
            j--;
        }
        out[j] = key;
    }
}

/* ---------------------------------------------------------- reference scan */
static uint32_t ref_slot(uint32_t vreg, uint32_t *slotv, uint32_t *nslot) {
    for (uint32_t i = 0; i < *nslot; i++)
        if (slotv[i] == vreg) return i;
    slotv[*nslot] = vreg;
    return (*nslot)++;
}

static void ref_scan(const Interval *iv, uint32_t n, uint32_t phys,
                     uint32_t *asg, uint32_t *sp, uint32_t *work) {
    uint32_t *active = work;
    uint32_t *used = work + phys;
    uint32_t *slotv = used + phys;
    uint32_t nact = 0, nslot = 0;
    for (uint32_t r = 0; r < phys; r++) used[r] = RA_NOSLOT;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t s = iv[i].start, e = iv[i].end;
        while (nact && iv[active[0]].end < s) {
            uint32_t v = active[0];
            used[asg[v]] = RA_NOSLOT;
            memmove(active, active + 1, (size_t)(nact - 1) * sizeof(uint32_t));
            nact--;
        }
        if (nact < phys) {
            uint32_t r = 0;
            while (used[r] != RA_NOSLOT) r++;
            asg[i] = r;
            sp[i] = RA_NOSLOT;
            used[r] = i;
            uint32_t p = nact++;
            while (p > 0 && iv[active[p - 1]].end > e) {
                active[p] = active[p - 1];
                p--;
            }
            active[p] = i;
        } else if (phys == 0) {
            asg[i] = RA_SPILL;
            sp[i] = ref_slot(iv[i].vreg, slotv, &nslot);
        } else {
            uint32_t victim = active[nact - 1];
            if (iv[victim].end > e) {
                uint32_t r = asg[victim];
                asg[victim] = RA_SPILL;
                sp[victim] = ref_slot(iv[victim].vreg, slotv, &nslot);
                nact--;
                asg[i] = r;
                sp[i] = RA_NOSLOT;
                used[r] = i;
                uint32_t p = nact++;
                while (p > 0 && iv[active[p - 1]].end > e) {
                    active[p] = active[p - 1];
                    p--;
                }
                active[p] = i;
            } else {
                asg[i] = RA_SPILL;
                sp[i] = ref_slot(iv[i].vreg, slotv, &nslot);
            }
        }
    }
}

/* --------------------------------------------------------- oracle validation */
static int overlap(const Interval *a, const Interval *b) {
    return a->start <= b->end && b->start <= a->end;
}

static int coloring_ok(const Interval *iv, uint32_t n, uint32_t phys,
                       const uint32_t *asg) {
    for (uint32_t i = 0; i < n; i++) {
        if (asg[i] != RA_SPILL && asg[i] >= phys) return 0;
        for (uint32_t j = 0; j < i; j++) {
            if (asg[i] == RA_SPILL || asg[j] == RA_SPILL) continue;
            if (asg[i] == asg[j] && overlap(&iv[i], &iv[j])) return 0;
        }
    }
    return 1;
}

static int spills_ok(const Interval *iv, uint32_t n, const uint32_t *asg,
                     const uint32_t *sp) {
    uint32_t maxslot = 0;
    int any = 0;
    for (uint32_t i = 0; i < n; i++) {
        int spilled = asg[i] == RA_SPILL;
        if (spilled != (sp[i] != RA_NOSLOT)) return 0;
        if (!spilled) continue;
        any = 1;
        if (sp[i] >= n) return 0;
        if (sp[i] > maxslot) maxslot = sp[i];
    }
    if (!any) return 1;
    for (uint32_t s = 0; s <= maxslot; s++) {
        int found = 0;
        for (uint32_t i = 0; i < n; i++)
            if (sp[i] == s) found = 1;
        if (!found) return 0;
    }
    for (uint32_t i = 0; i < n; i++) {
        if (sp[i] == RA_NOSLOT) continue;
        for (uint32_t j = 0; j < i; j++) {
            if (sp[j] == RA_NOSLOT) continue;
            if (iv[i].vreg == iv[j].vreg) {
                if (sp[i] != sp[j]) return 0;
            } else if (sp[i] == sp[j]) {
                return 0;
            }
        }
    }
    return 1;
}

/* --------------------------------------------------------------- scan check */
static void scan_case(const Live *live, uint32_t n, uint32_t phys,
                      const char *tag) {
    static const uint32_t CANARY = 0xa5a5a5a5u;
    Interval got[MAXN + 2], want[MAXN];
    uint32_t asg[MAXN + 2], sp[MAXN + 2];
    uint32_t asg2[MAXN], sp2[MAXN];
    uint32_t refa[MAXN], refs[MAXN];
    uint32_t refwork[2 * 8 + MAXN + 1];
    uint8_t work[WORKMAX], work2[WORKMAX];
    uint64_t wb;

    if (n > MAXN) { check(0, tag); return; }
    (void)tag;

    for (uint32_t i = 0; i < MAXN + 2; i++) {
        got[i].vreg = got[i].start = got[i].end = got[i].index = CANARY;
    }
    check(regalloc_intervals_build(live, n, got, n) == n, "build count");
    ref_build(live, n, want);
    check(memcmp(got, want, (size_t)n * sizeof(Interval)) == 0, "build order");
    check(got[n].vreg == CANARY && got[n + 1].vreg == CANARY,
          "build cap guard");
    if (n > 0) {
        Interval reject[MAXN + 2];
        memset(reject, 0x5a, sizeof(reject));
        check(regalloc_intervals_build(live, n, reject, n - 1) == RA_ERR,
              "build reject cap");
        check(reject[0].vreg == 0x5a5a5a5a, "build reject untouched");
    }

    wb = regalloc_scan_work_bytes(n, phys);
    check(wb == (uint64_t)8 * phys + 4ull * n, "work formula");

    for (uint32_t i = 0; i < MAXN + 2; i++) {
        asg[i] = sp[i] = CANARY;
    }
    memset(work, 0x5a, sizeof(work));
    memset(work + wb, 0xcd, 16);
    check(regalloc_linear_scan(got, n, phys, asg, sp, work) == 0, "scan status");
    check(asg[n] == CANARY && asg[n + 1] == CANARY &&
          sp[n] == CANARY && sp[n + 1] == CANARY, "scan cap guard");
    {
        int clean = 1;
        for (int k = 0; k < 16; k++)
            if (work[wb + k] != 0xcd) clean = 0;
        check(clean, "scan work guard");
    }

    ref_scan(want, n, phys, refa, refs, refwork);
    check(memcmp(asg, refa, (size_t)n * 4) == 0, "scan assignment");
    check(memcmp(sp, refs, (size_t)n * 4) == 0, "scan spills");
    check(coloring_ok(want, n, phys, asg), "scan coloring");
    check(spills_ok(want, n, asg, sp), "scan spill slots");

    memset(work2, 0x33, sizeof(work2));
    check(regalloc_linear_scan(got, n, phys, asg2, sp2, work2) == 0,
          "scan rerun");
    check(memcmp(asg2, asg, (size_t)n * 4) == 0 &&
          memcmp(sp2, sp, (size_t)n * 4) == 0, "scan deterministic");
}

/* ------------------------------------------------------- parallel copy check */
static int sim_ok(const Move *in, uint32_t n, const Move *seq, uint64_t cnt) {
    uint32_t init[NLOC], state[NLOC], expect[NLOC], temp = 0xdeadbeef;
    for (uint32_t k = 0; k < NLOC; k++) init[k] = 1000u + 37u * k;
    memcpy(state, init, sizeof(state));
    memcpy(expect, init, sizeof(expect));
    for (uint32_t i = 0; i < n; i++) {
        if (in[i].dst >= NLOC || in[i].src >= NLOC) return 0;
        if (in[i].dst != in[i].src) expect[in[i].dst] = init[in[i].src];
    }
    for (uint64_t j = 0; j < cnt; j++) {
        Move m = seq[j];
        if (m.dst == RA_TEMP) {
            if (m.src >= NLOC) return 0;
            temp = state[m.src];
        } else if (m.src == RA_TEMP) {
            if (m.dst >= NLOC) return 0;
            state[m.dst] = temp;
        } else {
            if (m.dst >= NLOC || m.src >= NLOC) return 0;
            state[m.dst] = state[m.src];
        }
    }
    return memcmp(state, expect, sizeof(state)) == 0;
}

static int seq_shape_ok(const Move *in, uint32_t n, const Move *seq,
                        uint64_t cnt) {
    for (uint32_t i = 0; i < n; i++) {
        uint32_t writes = 0;
        if (in[i].dst == in[i].src) continue;
        for (uint64_t j = 0; j < cnt; j++)
            if (seq[j].dst == in[i].dst) writes++;
        if (writes != 1) return 0;
    }
    for (uint64_t j = 0; j < cnt; j++) {
        if (seq[j].dst == RA_TEMP && seq[j].src == RA_TEMP) return 0;
        if (seq[j].dst != RA_TEMP && seq[j].dst >= NLOC) return 0;
        if (seq[j].src != RA_TEMP && seq[j].src >= NLOC) return 0;
    }
    return 1;
}

static void copy_case(const Move *in, uint32_t n, const char *tag) {
    static const Move CANARY = {0xdeadbeefu, 0xdeadbeefu};
    Move big[MAXN * 2 + 4], exact[MAXN * 2 + 4];
    uint64_t cap = 2ull * n + 2;
    uint64_t cnt;

    if (n > MAXN) { check(0, tag); return; }
    (void)tag;
    for (uint64_t i = 0; i < MAXN * 2 + 4; i++) big[i] = CANARY;

    cnt = regalloc_parallel_copy(in, n, big, cap);
    check(cnt != RA_ERR, "copy fits");
    if (cnt == RA_ERR) return;
    check(cnt <= cap, "copy count bound");
    check(sim_ok(in, n, big, cnt), "copy semantics");
    check(seq_shape_ok(in, n, big, cnt), "copy shape");
    for (uint64_t i = cap; i < MAXN * 2 + 4; i++)
        check(big[i].dst == CANARY.dst && big[i].src == CANARY.src,
              "copy cap guard");

    for (uint64_t i = 0; i < MAXN * 2 + 4; i++) exact[i] = CANARY;
    check(regalloc_parallel_copy(in, n, exact, cnt) == cnt, "copy exact cap");
    check(sim_ok(in, n, exact, cnt), "copy exact semantics");
    check(memcmp(big, exact, (size_t)cnt * sizeof(Move)) == 0,
          "copy deterministic");
    for (uint64_t i = cnt; i < MAXN * 2 + 4; i++)
        check(exact[i].dst == CANARY.dst && exact[i].src == CANARY.src,
              "copy exact guard");

    if (cnt > 0) {
        Move small[MAXN * 2 + 4];
        for (uint64_t i = 0; i < MAXN * 2 + 4; i++) small[i] = CANARY;
        check(regalloc_parallel_copy(in, n, small, cnt - 1) == RA_ERR,
              "copy reject cap");
        for (uint64_t i = cnt - 1; i < MAXN * 2 + 4; i++)
            check(small[i].dst == CANARY.dst && small[i].src == CANARY.src,
                  "copy reject guard");
        check(regalloc_parallel_copy(in, n, small, 0) == RA_ERR,
              "copy reject zero");
    }
}

/* ---------------------------------------------------------------- hand tests */
static void test_build_errors(void) {
    Live l[3] = {{0, 0, 1}, {1, 2, 3}, {2, 4, 5}};
    Interval out[4];
    Live bad[1] = {{0, 9, 3}};

    check(regalloc_intervals_build(NULL, 0, NULL, 0) == 0, "build empty");
    check(regalloc_intervals_build(l, 0, NULL, 0) == 0, "build zero ranges");
    check(regalloc_intervals_build(l, 3, out, 2) == RA_ERR, "build cap short");
    check(regalloc_intervals_build(NULL, 3, out, 3) == RA_ERR, "build null in");
    check(regalloc_intervals_build(l, 3, NULL, 3) == RA_ERR, "build null out");
    check(regalloc_intervals_build(bad, 1, out, 1) == RA_ERR, "build inverted");
    check(regalloc_intervals_build(l, 3, out, 3) == 3, "build exact cap");
}

static void test_scan_errors(void) {
    Interval iv[2] = {{0, 5, 6, 0}, {1, 2, 3, 1}};
    Interval inv[1] = {{0, 7, 6, 0}};
    Interval ok[1] = {{0, 7, 7, 0}};
    uint32_t asg[2] = {0, 0}, sp[2] = {0, 0};
    uint8_t work[WORKMAX];

    check(regalloc_scan_work_bytes(0, 7) == 0, "work zero intervals");
    check(regalloc_scan_work_bytes(3, 2) == 8 * 2 + 4 * 3, "work exact");
    check(regalloc_scan_work_bytes(5, 0) == 20, "work no registers");
    check(regalloc_scan_work_bytes(UINT64_C(0x4000000000000000), 1) == 0,
          "work overflow");
    check(regalloc_scan_work_bytes(1, UINT64_C(0x8000000000000000)) == 0,
          "work register overflow");

    check(regalloc_linear_scan(NULL, 0, 0, NULL, NULL, NULL) == 0,
          "scan empty");
    check(regalloc_linear_scan(iv, 2, 1, asg, sp, work) == 3, "scan unsorted");
    check(regalloc_linear_scan(inv, 1, 1, asg, sp, work) == 1, "scan inverted");
    check(regalloc_linear_scan(ok, 1, 1, NULL, sp, work) == 1,
          "scan null assign");
    check(regalloc_linear_scan(ok, 1, 1, asg, NULL, work) == 1,
          "scan null spills");
    check(regalloc_linear_scan(ok, 1, 1, asg, sp, NULL) == 2, "scan null work");
    check(regalloc_linear_scan(NULL, 1, 1, asg, sp, work) == 1,
          "scan null intervals");
    check(regalloc_linear_scan(ok, 1, 0xffffffffu, asg, sp, work) == 1,
          "scan oversized registers");
    check(regalloc_linear_scan(ok, UINT64_C(0x100000000), 1, asg, sp, work) == 1,
          "scan oversized count");
    check(regalloc_linear_scan(ok, 1, 0, asg, sp, work) == 0, "scan no registers");
    check(asg[0] == RA_SPILL && sp[0] == 0, "scan no registers spill");
}

static void test_scan_hand(void) {
    {
        Live l[4] = {{0, 0, 1}, {1, 0, 1}, {2, 0, 1}, {3, 0, 1}};
        Interval iv[4];
        uint32_t asg[4], sp[4];
        uint8_t work[WORKMAX];
        scan_case(l, 4, 2, "overlap");
        check(regalloc_intervals_build(l, 4, iv, 4) == 4, "overlap build");
        check(regalloc_linear_scan(iv, 4, 2, asg, sp, work) == 0, "overlap scan");
        check(asg[0] == 0 && asg[1] == 1, "overlap registers");
        check(asg[2] == RA_SPILL && asg[3] == RA_SPILL, "overlap spilled");
        check(sp[2] == 0 && sp[3] == 1, "overlap slots");
    }
    {
        Live l[3] = {{0, 0, 5}, {1, 1, 100}, {2, 2, 10}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 2, "farthest");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "farthest build");
        check(regalloc_linear_scan(iv, 3, 2, asg, sp, work) == 0,
              "farthest scan");
        check(asg[0] == 0 && asg[1] == RA_SPILL && asg[2] == 1,
              "farthest spill");
        check(sp[1] == 0, "farthest slot");
    }
    {
        Live l[2] = {{0, 0, 100}, {1, 10, 20}};
        Interval iv[2];
        uint32_t asg[2], sp[2];
        uint8_t work[WORKMAX];
        scan_case(l, 2, 1, "nested");
        check(regalloc_intervals_build(l, 2, iv, 2) == 2, "nested build");
        check(regalloc_linear_scan(iv, 2, 1, asg, sp, work) == 0, "nested scan");
        check(asg[0] == RA_SPILL && asg[1] == 0, "nested spill outer");
    }
    {
        Live l[3] = {{0, 0, 2}, {1, 5, 7}, {0, 10, 12}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 1, "holes");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "holes build");
        check(regalloc_linear_scan(iv, 3, 1, asg, sp, work) == 0, "holes scan");
        check(asg[0] == 0 && asg[1] == 0 && asg[2] == 0, "holes reuse");
        check(sp[0] == RA_NOSLOT && sp[1] == RA_NOSLOT && sp[2] == RA_NOSLOT,
              "holes no spills");
    }
    {
        Live l[3] = {{5, 0, 100}, {6, 10, 35}, {5, 30, 100}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 1, "reload");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "reload build");
        check(regalloc_linear_scan(iv, 3, 1, asg, sp, work) == 0, "reload scan");
        check(asg[0] == RA_SPILL && asg[1] == 0 && asg[2] == RA_SPILL,
              "reload assignments");
        check(sp[0] == 0 && sp[2] == 0, "reload shared slot");
    }
    {
        Live l[3] = {{5, 0, 100}, {6, 10, 35}, {5, 30, 32}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 1, "reload register");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3,
              "reload register build");
        check(regalloc_linear_scan(iv, 3, 1, asg, sp, work) == 0,
              "reload register scan");
        check(asg[0] == RA_SPILL && asg[1] == RA_SPILL && asg[2] == 0,
              "reload register assignments");
        check(sp[0] == 0 && sp[1] == 1 && sp[2] == RA_NOSLOT,
              "reload register slots");
    }
    {
        Live l[3] = {{0, 0, 10}, {1, 0, 10}, {2, 2, 20}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 2, "tie long");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "tie build");
        check(regalloc_linear_scan(iv, 3, 2, asg, sp, work) == 0, "tie scan");
        check(asg[2] == RA_SPILL, "tie spills newcomer");
    }
    {
        Live l[3] = {{0, 0, 10}, {1, 0, 10}, {2, 2, 5}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 2, "tie short");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "tie2 build");
        check(regalloc_linear_scan(iv, 3, 2, asg, sp, work) == 0, "tie2 scan");
        check(asg[1] == RA_SPILL && asg[2] == 1, "tie2 spills victim");
    }
    {
        Live l[2] = {{4, 1, 1}, {4, 1, 1}};
        Interval iv[2];
        uint32_t asg[2], sp[2];
        uint8_t work[WORKMAX];
        scan_case(l, 2, 1, "duplicate range");
        check(regalloc_intervals_build(l, 2, iv, 2) == 2, "dup build");
        check(iv[0].index == 0 && iv[1].index == 1, "dup order");
        check(regalloc_linear_scan(iv, 2, 1, asg, sp, work) == 0, "dup scan");
        check(asg[0] == 0 && asg[1] == RA_SPILL, "dup conflicts");
        check(sp[1] == 0, "dup slot");
    }
    {
        Live l[3] = {{0, 0, 10}, {1, 5, 20}, {2, 0, 5}};
        Interval iv[3];
        uint32_t asg[3], sp[3];
        uint8_t work[WORKMAX];
        scan_case(l, 3, 0, "no registers");
        check(regalloc_intervals_build(l, 3, iv, 3) == 3, "noreg build");
        check(regalloc_linear_scan(iv, 3, 0, asg, sp, work) == 0, "noreg scan");
        check(asg[0] == RA_SPILL && asg[1] == RA_SPILL && asg[2] == RA_SPILL,
              "noreg assignments");
        check(sp[0] == 0 && sp[1] == 1 && sp[2] == 2, "noreg slots");
    }
}

static void test_copy_hand(void) {
    {
        Move m[1] = {{1, 0}};
        copy_case(m, 1, "copy simple");
        Move out[4];
        check(regalloc_parallel_copy(m, 1, out, 4) == 1, "copy simple count");
        check(out[0].dst == 1 && out[0].src == 0, "copy simple record");
    }
    {
        Move m[1] = {{2, 2}};
        Move out[4];
        check(regalloc_parallel_copy(m, 1, out, 4) == 0, "copy self");
    }
    {
        Move m[2] = {{1, 1}, {1, 2}};
        Move out[4];
        check(regalloc_parallel_copy(m, 2, out, 4) == 1, "copy self beside move");
        check(out[0].dst == 1 && out[0].src == 2, "copy self beside record");
    }
    {
        Move m[2] = {{1, 0}, {1, 0}};
        Move out[4];
        check(regalloc_parallel_copy(m, 2, out, 4) == 1, "copy duplicate");
        check(out[0].dst == 1 && out[0].src == 0, "copy duplicate record");
        copy_case(m, 2, "copy duplicate case");
    }
    {
        Move m[2] = {{1, 0}, {1, 2}};
        Move out[4];
        check(regalloc_parallel_copy(m, 2, out, 4) == RA_ERR,
              "copy conflict");
    }
    {
        Move m[1] = {{RA_TEMP, 0}};
        Move out[4];
        check(regalloc_parallel_copy(m, 1, out, 4) == RA_ERR,
              "copy reserved dst");
        m[0].dst = 1;
        m[0].src = RA_TEMP;
        check(regalloc_parallel_copy(m, 1, out, 4) == RA_ERR,
              "copy reserved src");
        check(regalloc_parallel_copy(m, 1, NULL, 4) == RA_ERR,
              "copy null out");
        check(regalloc_parallel_copy(NULL, 1, out, 4) == RA_ERR,
              "copy null in");
        check(regalloc_parallel_copy(NULL, 0, NULL, 0) == 0, "copy empty");
    }
    {
        Move m[2] = {{1, 0}, {0, 1}};
        Move out[8];
        check(regalloc_parallel_copy(m, 2, out, 8) == 3, "copy 2-cycle count");
        check(sim_ok(m, 2, out, 3), "copy 2-cycle semantics");
        check(sim_ok(m, 2, out, 3), "copy 2-cycle rerun");
        copy_case(m, 2, "copy 2-cycle");
    }
    {
        Move m[3] = {{0, 1}, {1, 2}, {2, 0}};
        Move out[8];
        check(regalloc_parallel_copy(m, 3, out, 8) == 4, "copy 3-cycle count");
        check(sim_ok(m, 3, out, 4), "copy 3-cycle semantics");
        copy_case(m, 3, "copy 3-cycle");
    }
    {
        Move m[3] = {{1, 0}, {2, 1}, {3, 2}};
        Move out[8];
        check(regalloc_parallel_copy(m, 3, out, 8) == 3, "copy chain count");
        check(sim_ok(m, 3, out, 3), "copy chain semantics");
        copy_case(m, 3, "copy chain");
    }
    {
        Move m[3] = {{1, 0}, {2, 0}, {0, 3}};
        Move out[8];
        check(regalloc_parallel_copy(m, 3, out, 8) == 3, "copy fanout count");
        check(sim_ok(m, 3, out, 3), "copy fanout semantics");
        copy_case(m, 3, "copy fanout");
    }
    {
        Move m[5] = {{1, 0}, {0, 1}, {3, 2}, {2, 3}, {4, 1}};
        Move out[16];
        check(regalloc_parallel_copy(m, 5, out, 16) == 7, "copy two cycles");
        check(sim_ok(m, 5, out, 7), "copy two cycles semantics");
        copy_case(m, 5, "copy two cycles case");
    }
}

static void test_two_contexts(void) {
    Live live[6] = {{0, 0, 50}, {1, 5, 60}, {0, 55, 70},
                    {2, 10, 12}, {3, 0, 4}, {1, 58, 65}};
    Interval a[6], b[6], snap[6];
    uint32_t aa[6], as[6], ba[6], bs[6];
    uint32_t asnap[6];
    uint8_t wa[WORKMAX], wb[WORKMAX];

    check(regalloc_intervals_build(live, 6, a, 6) == 6, "ctx a build");
    check(regalloc_intervals_build(live, 6, b, 6) == 6, "ctx b build");
    check(memcmp(a, b, sizeof(a)) == 0, "ctx builds agree");
    memcpy(snap, a, sizeof(a));

    check(regalloc_linear_scan(a, 6, 2, aa, as, wa) == 0, "ctx a scan");
    memcpy(asnap, aa, sizeof(aa));
    check(regalloc_linear_scan(b, 6, 2, ba, bs, wb) == 0, "ctx b scan");
    check(memcmp(snap, a, sizeof(a)) == 0, "ctx a intervals intact");
    check(memcmp(asnap, aa, sizeof(aa)) == 0, "ctx a output intact");
    check(memcmp(aa, ba, sizeof(aa)) == 0, "ctx assignments agree");
    check(memcmp(as, bs, sizeof(as)) == 0, "ctx spills agree");
    check(coloring_ok(a, 6, 2, aa), "ctx coloring");
    check(spills_ok(a, 6, aa, as), "ctx spill slots");
}

/* ------------------------------------------------------------- random tests */
static void random_live(Live *l, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        uint32_t a = rnd() % 41;
        uint32_t b = rnd() % 41;
        l[i].vreg = rnd() % 9;
        l[i].start = a < b ? a : b;
        l[i].end = a < b ? b : a;
    }
}

static uint32_t random_moves(Move *m, uint32_t n) {
    uint32_t cnt = 0;
    while (cnt < n) {
        uint32_t d = rnd() % 6, s = rnd() % 6;
        int valid = 1;
        for (uint32_t i = 0; i < cnt; i++) {
            if (m[i].dst == d && m[i].src != s) { valid = 0; break; }
        }
        if (!valid) {
            int tries = 0;
            while (!valid && tries < 48) {
                d = rnd() % 6;
                s = rnd() % 6;
                valid = 1;
                for (uint32_t i = 0; i < cnt; i++) {
                    if (m[i].dst == d && m[i].src != s) { valid = 0; break; }
                }
                tries++;
            }
            if (!valid) { m[cnt] = m[0]; cnt++; continue; }
        }
        m[cnt].dst = d;
        m[cnt].src = s;
        cnt++;
    }
    return cnt;
}

static void run_intervals(uint64_t seed, const char *tag) {
    Live l[MAXN];
    (void)tag;
    st = seed;
    for (unsigned t = 0; t < 900; t++) {
        uint32_t n = 1 + rnd() % 24;
        uint32_t phys = rnd() % 6;
        random_live(l, n);
        scan_case(l, n, phys, "random intervals");
    }
    {
        Live one[NV];
        for (unsigned t = 0; t < 100; t++) {
            uint32_t n = 1 + rnd() % NV;
            random_live(one, n);
            scan_case(one, n, rnd() % 9, "random wide");
        }
    }
}

static void run_copies(uint64_t seed) {
    Move m[MAXN];
    st = seed;
    for (unsigned t = 0; t < 900; t++) {
        uint32_t n = rnd() % 13;
        uint32_t got = random_moves(m, n);
        copy_case(m, got, "random copies");
    }
}

int main(void) {
    test_build_errors();
    test_scan_errors();
    test_scan_hand();
    test_copy_hand();
    test_two_contexts();
    run_intervals(0x1111222233334444ULL, "context one");
    run_intervals(0x5555666677778888ULL, "context two");
    run_copies(0x9999aaaabbbbccccULL);

    if (failures) { printf("regalloc_u32: %d failures\n", failures); return 1; }
    printf("regalloc_u32: all tests passed\n");
    return 0;
}

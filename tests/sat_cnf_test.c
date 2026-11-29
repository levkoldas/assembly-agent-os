#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Public context layout from lib/optimization/sat_cnf.inc. */
typedef struct {
    uint64_t nvars, nclauses;
    const uint32_t *lits, *offs;
    uint8_t *assign;
    uint32_t *trail;
    uint64_t trailn;
    const int32_t *assump;
    uint64_t assump_n;
    uint32_t status, pad_status;
    uint32_t *arena;
    uint64_t arena_cap;
    uint32_t *off2;
    uint64_t max_clauses;
    uint64_t arena_used, ntotal;
    uint32_t *level, *reason, *activity;
    uint8_t *phase, *seen;
    uint32_t *heap, *hpos, *limits, *whead;
    uint64_t *watch;
    uint8_t *cstate;
    uint32_t *poff, *learn, *hints;
    uint8_t *proof;
    uint64_t proof_cap, proof_used, proof_nrec;
    uint64_t dlevel, qhead, heapsz;
    uint32_t varinc, restart_lim;
    uint64_t conflict_limit, conflicts, ready;
    uint32_t an_n, an_h, an_back, an_uip, an_ok;
    uint64_t proof_base;
} SatCtx;

_Static_assert(sizeof(SatCtx) == 360, "SatCtx size");
_Static_assert(offsetof(SatCtx, nvars) == 0, "nvars");
_Static_assert(offsetof(SatCtx, status) == 72, "status");
_Static_assert(offsetof(SatCtx, arena) == 80, "arena");
_Static_assert(offsetof(SatCtx, watch) == 200, "watch");
_Static_assert(offsetof(SatCtx, proof) == 240, "proof");
_Static_assert(offsetof(SatCtx, conflict_limit) == 304, "conflict_limit");
_Static_assert(offsetof(SatCtx, ready) == 320, "ready");
_Static_assert(offsetof(SatCtx, an_ok) == 344, "an_ok");
_Static_assert(offsetof(SatCtx, proof_base) == 352, "proof_base");

extern int sat_cnf_init(SatCtx *);
extern int sat_cnf_solve(SatCtx *);
extern int sat_cnf_check_proof(SatCtx *);
extern uint64_t sat_cnf_work_bytes(uint64_t, uint64_t, uint64_t, uint64_t);

#define SAT_SAT 1
#define SAT_UNSAT 0
#define SAT_INVALID (-1)
#define SAT_UNKNOWN (-2)

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s (%s:%d)\n", (m), __FILE__, __LINE__); failures++; } } while (0)

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;
static uint32_t rnd(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 32);
}

typedef struct {
    uint8_t *block;
    SatCtx c;
} Solver;

static void *take(uint8_t **p, size_t bytes) {
    uintptr_t x = ((uintptr_t)*p + 7) & ~(uintptr_t)7;
    uint8_t *r = (uint8_t *)x;
    *p = r + bytes;
    memset(r, 0, bytes);
    return r;
}

static int solver_alloc(Solver *s, uint64_t nvars, uint64_t maxcl,
                        uint64_t arena_cap, uint64_t proof_cap) {
    uint64_t wb = sat_cnf_work_bytes(nvars, maxcl, arena_cap, proof_cap);
    if (!wb) return 0;
    s->block = calloc(1, (size_t)wb + 1024);
    if (!s->block) return 0;
    uint8_t *p = s->block;
    memset(&s->c, 0, sizeof(s->c));
    SatCtx *c = &s->c;
    c->nvars = nvars;
    c->max_clauses = maxcl;
    c->arena_cap = arena_cap;
    c->proof_cap = proof_cap;
    c->assign = take(&p, (size_t)nvars);
    c->trail = take(&p, (size_t)nvars * 4);
    c->level = take(&p, (size_t)nvars * 4);
    c->reason = take(&p, (size_t)nvars * 4);
    c->activity = take(&p, (size_t)nvars * 4);
    c->phase = take(&p, (size_t)nvars);
    c->seen = take(&p, (size_t)nvars);
    c->heap = take(&p, (size_t)nvars * 4);
    c->hpos = take(&p, (size_t)nvars * 4);
    c->limits = take(&p, (size_t)(nvars + 1) * 4);
    c->whead = take(&p, (size_t)nvars * 8);
    c->learn = take(&p, (size_t)nvars * 4);
    c->hints = take(&p, (size_t)nvars * 4);
    c->off2 = take(&p, (size_t)(maxcl + 1) * 4);
    c->watch = take(&p, (size_t)maxcl * 16);
    c->cstate = take(&p, (size_t)maxcl);
    c->poff = take(&p, (size_t)maxcl * 4);
    c->arena = take(&p, (size_t)arena_cap * 4);
    c->proof = take(&p, (size_t)proof_cap);
    return 1;
}

static void solver_free(Solver *s) {
    free(s->block);
    s->block = NULL;
}

static int oracle_sat(unsigned nvars, const int32_t *lits, const uint32_t *offs,
                      unsigned nclauses, const int32_t *assump, unsigned nassum) {
    for (uint32_t m = 0; m < (1u << nvars); m++) {
        int ok = 1;
        for (unsigned a = 0; a < nassum && ok; a++) {
            int32_t l = assump[a];
            unsigned v = (unsigned)(l < 0 ? -l : l) - 1;
            int val = (m >> v) & 1;
            if ((l > 0) != (val != 0)) ok = 0;
        }
        for (unsigned c = 0; c < nclauses && ok; c++) {
            int sat = 0;
            for (uint32_t i = offs[c]; i < offs[c + 1]; i++) {
                int32_t l = lits[i];
                unsigned v = (unsigned)(l < 0 ? -l : l) - 1;
                int val = (m >> v) & 1;
                if ((l > 0) == (val != 0)) { sat = 1; break; }
            }
            if (!sat) ok = 0;
        }
        if (ok) return 1;
    }
    return 0;
}

static int check_model(const SatCtx *c, const int32_t *assump, unsigned nassum) {
    for (uint64_t v = 0; v < c->nvars; v++)
        if (c->assign[v] > 1) return 0;
    for (uint64_t cl = 0; cl < c->nclauses; cl++) {
        if (c->cstate[cl] != 1) continue;
        int sat = 0;
        for (uint32_t i = c->off2[cl]; i < c->off2[cl + 1]; i++) {
            int32_t l = (int32_t)c->arena[i];
            uint32_t v = (uint32_t)(l < 0 ? -l : l) - 1;
            if ((l > 0) == (c->assign[v] != 0)) { sat = 1; break; }
        }
        if (!sat) return 0;
    }
    for (unsigned a = 0; a < nassum; a++) {
        int32_t l = assump[a];
        uint32_t v = (uint32_t)(l < 0 ? -l : l) - 1;
        if ((l > 0) != (c->assign[v] != 0)) return 0;
    }
    return 1;
}

static int solve_expect(Solver *s, const int32_t *assump, unsigned nassum,
                        int expect, const char *label) {
    s->c.assump = assump;
    s->c.assump_n = nassum;
    int st = sat_cnf_solve(&s->c);
    if (st != expect) {
        fprintf(stderr, "FAIL: %s status %d expected %d\n", label, st, expect);
        failures++;
        return 0;
    }
    if (st == SAT_SAT) {
        if (!check_model(&s->c, assump, nassum)) {
            fprintf(stderr, "FAIL: %s witness\n", label);
            failures++;
        }
    } else if (st == SAT_UNSAT) {
        int pf = sat_cnf_check_proof(&s->c);
        if (pf != 1) {
            fprintf(stderr, "FAIL: %s proof check %d\n", label, pf);
            failures++;
        }
    }
    return st;
}

static void test_work_bytes(void) {
    CHECK(sat_cnf_work_bytes(0, 1, 1, 1) == 0, "zero nvars work bytes");
    CHECK(sat_cnf_work_bytes(4, 10, 100, 1000) ==
          47u * 4 + 25u * 10 + 8 + 4u * 100 + 1000, "work byte formula");
}

static void test_status_and_init(void) {
    Solver s;
    CHECK(solver_alloc(&s, 2, 8, 64, 4096), "alloc");
    int32_t lits[] = {1, 2, -1, 2, 1, -2};
    uint32_t offs[] = {0, 2, 4, 6};
    s.c.nclauses = 3;
    s.c.lits = (const uint32_t *)lits;
    s.c.offs = offs;
    CHECK(sat_cnf_init(&s.c) == 0, "init");
    CHECK(s.c.ready == 1, "ready");
    CHECK(sat_cnf_solve(&s.c) == SAT_SAT, "solve");
    CHECK(s.c.assign[0] == 1 && s.c.assign[1] == 1, "assignment");
    CHECK(sat_cnf_check_proof(&s.c) == 0, "no empty proof on SAT");

    /* Invalid: no init on a fresh context. */
    SatCtx bad;
    memset(&bad, 0, sizeof(bad));
    CHECK(sat_cnf_solve(&bad) == SAT_INVALID, "uninitialized invalid");
    CHECK(sat_cnf_init(NULL) == SAT_INVALID, "null init");
    CHECK(sat_cnf_solve(NULL) == SAT_INVALID, "null solve");
    CHECK(sat_cnf_check_proof(NULL) == SAT_INVALID, "null proof check");
    solver_free(&s);
}

static void test_random_oracle(void) {
    Solver s;
    const uint64_t nvars_max = 4, maxcl = 512, arena_cap = 8192;
    const uint64_t proof_cap = 1u << 18;
    CHECK(solver_alloc(&s, nvars_max, maxcl, arena_cap, proof_cap), "random alloc");
    int32_t lits[128];
    uint32_t offs[9];
    for (unsigned trial = 0; trial < 6000; trial++) {
        unsigned nvars = 1 + rnd() % 4;
        unsigned nclauses = rnd() % 9;
        unsigned n = 0;
        for (unsigned cl = 0; cl < nclauses; cl++) {
            offs[cl] = n;
            unsigned len;
            unsigned mode = rnd() % 8;
            if (mode == 0) len = 0;
            else if (mode == 1) len = 1;
            else len = rnd() % 5;
            for (unsigned j = 0; j < len; j++) {
                int32_t lit = (int32_t)(rnd() % nvars) + 1;
                if (rnd() & 1) lit = -lit;
                if (j > 0 && (rnd() % 4) == 0) lit = lits[n - 1];
                if (j > 0 && (rnd() % 8) == 0) lit = -lits[n - 1];
                lits[n++] = lit;
            }
        }
        offs[nclauses] = n;
        int32_t assump[4];
        unsigned nassum = rnd() % 4;
        for (unsigned a = 0; a < nassum; a++) {
            int32_t lit = (int32_t)(rnd() % nvars) + 1;
            if (rnd() & 1) lit = -lit;
            assump[a] = lit;
        }
        s.c.nvars = nvars;
        s.c.nclauses = nclauses;
        s.c.lits = (const uint32_t *)lits;
        s.c.offs = offs;
        s.c.assump = assump;
        s.c.assump_n = nassum;
        s.c.conflict_limit = 0;
        CHECK(sat_cnf_init(&s.c) == 0, "random init");
        int expect = oracle_sat(nvars, lits, offs, nclauses, assump, nassum) ? SAT_SAT : SAT_UNSAT;
        (void)solve_expect(&s, assump, nassum, expect, "random formula");
        if (failures) {
            fprintf(stderr, "random trial %u nvars=%u nclauses=%u nassum=%u\n",
                    trial, nvars, nclauses, nassum);
            for (unsigned cl = 0; cl < nclauses; cl++) {
                fprintf(stderr, "  clause %u:", cl);
                for (uint32_t i = offs[cl]; i < offs[cl + 1]; i++)
                    fprintf(stderr, " %d", lits[i]);
                fprintf(stderr, "\n");
            }
            fprintf(stderr, "  assumptions:");
            for (unsigned a = 0; a < nassum; a++) fprintf(stderr, " %d", assump[a]);
            fprintf(stderr, "\n");
            break;
        }
    }
    solver_free(&s);
}

static void test_crafted(void) {
    Solver s;
    CHECK(solver_alloc(&s, 4, 64, 256, 1u << 16), "crafted alloc");

    /* Empty clause: UNSAT, proof is a single empty original clause. */
    int32_t l0[1] = {0};
    uint32_t o0[] = {0, 0};
    s.c.nvars = 4; s.c.nclauses = 1; s.c.lits = (const uint32_t *)l0; s.c.offs = o0;
    s.c.assump = NULL; s.c.assump_n = 0;
    CHECK(sat_cnf_init(&s.c) == 0, "empty clause init");
    solve_expect(&s, NULL, 0, SAT_UNSAT, "empty clause");

    /* Duplicate literal is a unit clause. */
    int32_t l1[] = {3, 3};
    uint32_t o1[] = {0, 2};
    s.c.nvars = 4; s.c.nclauses = 1; s.c.lits = (const uint32_t *)l1; s.c.offs = o1;
    CHECK(sat_cnf_init(&s.c) == 0, "duplicate init");
    solve_expect(&s, NULL, 0, SAT_SAT, "duplicate literal");
    CHECK(s.c.assign[2] == 1, "duplicate unit assigned");

    /* Tautology is satisfiable and carries no constraint. */
    int32_t l2[] = {1, -1, 2};
    uint32_t o2[] = {0, 3};
    s.c.nvars = 4; s.c.nclauses = 1; s.c.lits = (const uint32_t *)l2; s.c.offs = o2;
    CHECK(sat_cnf_init(&s.c) == 0, "tautology init");
    solve_expect(&s, NULL, 0, SAT_SAT, "tautology");
    CHECK(s.c.cstate[0] == 0, "tautology inactive");

    /* Unit contradiction at level 0, with a checkable empty proof. */
    int32_t l3[] = {1, -1};
    uint32_t o3[] = {0, 1, 2};
    s.c.nvars = 4; s.c.nclauses = 2; s.c.lits = (const uint32_t *)l3; s.c.offs = o3;
    CHECK(sat_cnf_init(&s.c) == 0, "unit contradiction init");
    solve_expect(&s, NULL, 0, SAT_UNSAT, "unit contradiction");

    solver_free(&s);
}

static void test_incremental(void) {
    Solver s;
    CHECK(solver_alloc(&s, 3, 128, 512, 1u << 18), "incremental alloc");
    int32_t lits[] = {1, 2, -1, 2, -2, 3};
    uint32_t offs[] = {0, 2, 4, 6};
    s.c.nvars = 3; s.c.nclauses = 3;
    s.c.lits = (const uint32_t *)lits; s.c.offs = offs;
    CHECK(sat_cnf_init(&s.c) == 0, "incremental init");

    int32_t a1[] = {1};
    int32_t a2[] = {-2};
    int32_t a3[] = {1, -1};
    int32_t a4[] = {-3};
    solve_expect(&s, NULL, 0, SAT_SAT, "incremental base");
    solve_expect(&s, a1, 1, SAT_SAT, "assume x1");
    solve_expect(&s, a2, 1, SAT_UNSAT, "assume not x2");
    solve_expect(&s, a2, 1, SAT_UNSAT, "assume not x2 again");
    solve_expect(&s, NULL, 0, SAT_SAT, "base after assumption unsat");
    solve_expect(&s, a3, 2, SAT_UNSAT, "contradictory assumptions");
    solve_expect(&s, a4, 1, SAT_UNSAT, "assume not x3");
    solve_expect(&s, NULL, 0, SAT_SAT, "base final");

    /* An assumption that contradicts a root unit. */
    int32_t ulit[] = {1};
    uint32_t uoff[] = {0, 1};
    s.c.nvars = 2; s.c.nclauses = 1; s.c.lits = (const uint32_t *)ulit; s.c.offs = uoff;
    CHECK(sat_cnf_init(&s.c) == 0, "root unit init");
    int32_t na[] = {-1};
    solve_expect(&s, na, 1, SAT_UNSAT, "assumption false at root");
    solver_free(&s);
}

static void test_budget_and_exhaustion(void) {
    Solver s;
    CHECK(solver_alloc(&s, 12, 512, 4096, 1u << 16), "budget alloc");
    int32_t lits[256];
    uint32_t offs[32];
    unsigned n = 0, nc = 0;
    for (unsigned p = 0; p < 4; p++) {
        offs[nc++] = n;
        for (unsigned h = 0; h < 3; h++) lits[n++] = (int32_t)(p * 3 + h + 1);
    }
    for (unsigned h = 0; h < 3; h++)
        for (unsigned p = 0; p < 4; p++)
            for (unsigned q = p + 1; q < 4; q++) {
                offs[nc++] = n;
                lits[n++] = -(int32_t)(p * 3 + h + 1);
                lits[n++] = -(int32_t)(q * 3 + h + 1);
            }
    offs[nc] = n;
    s.c.nvars = 12; s.c.nclauses = nc;
    s.c.lits = (const uint32_t *)lits; s.c.offs = offs;
    CHECK(sat_cnf_init(&s.c) == 0, "php init");
    s.c.conflict_limit = 1;
    s.c.assump = NULL; s.c.assump_n = 0;
    int st = sat_cnf_solve(&s.c);
    CHECK(st == SAT_UNKNOWN, "conflict budget unknown");
    s.c.conflict_limit = 0;
    solve_expect(&s, NULL, 0, SAT_UNSAT, "php unsat");

    /* Proof capacity exhaustion must be unknown, never UNSAT. */
    Solver t;
    CHECK(solver_alloc(&t, 12, 512, 4096, 64), "short proof alloc");
    t.c.nvars = 12; t.c.nclauses = nc;
    t.c.lits = (const uint32_t *)lits; t.c.offs = offs;
    t.c.assump = NULL; t.c.assump_n = 0;
    CHECK(sat_cnf_init(&t.c) == 0, "short proof init");
    st = sat_cnf_solve(&t.c);
    CHECK(st == SAT_UNKNOWN, "proof capacity unknown");

    /* Arena exhaustion during init. */
    Solver u;
    CHECK(solver_alloc(&u, 12, 512, 1, 4096), "tiny arena alloc");
    u.c.nvars = 12; u.c.nclauses = nc; u.c.lits = (const uint32_t *)lits; u.c.offs = offs;
    CHECK(sat_cnf_init(&u.c) == SAT_UNKNOWN, "arena init unknown");

    solver_free(&u);
    solver_free(&t);
    solver_free(&s);
}

static void test_php(void) {
    Solver s;
    CHECK(solver_alloc(&s, 12, 1024, 8192, 1u << 20), "php alloc");
    int32_t lits[512];
    uint32_t offs[64];
    unsigned n = 0, nc = 0;
    for (unsigned p = 0; p < 4; p++) {
        offs[nc++] = n;
        for (unsigned h = 0; h < 3; h++) lits[n++] = (int32_t)(p * 3 + h + 1);
    }
    for (unsigned h = 0; h < 3; h++)
        for (unsigned p = 0; p < 4; p++)
            for (unsigned q = p + 1; q < 4; q++) {
                offs[nc++] = n;
                lits[n++] = -(int32_t)(p * 3 + h + 1);
                lits[n++] = -(int32_t)(q * 3 + h + 1);
            }
    offs[nc] = n;
    s.c.nvars = 12; s.c.nclauses = nc;
    s.c.lits = (const uint32_t *)lits; s.c.offs = offs;
    s.c.assump = NULL; s.c.assump_n = 0;
    CHECK(sat_cnf_init(&s.c) == 0, "php4x3 init");
    CHECK(oracle_sat(12, lits, offs, nc, NULL, 0) == 0, "php oracle");
    solve_expect(&s, NULL, 0, SAT_UNSAT, "PHP(4,3)");
    CHECK(s.c.proof_nrec > 0, "PHP learned proof records");
    CHECK(s.c.conflicts > 0, "PHP conflicts");

    /* Malformed proof rejection. */
    uint8_t *copy = malloc((size_t)s.c.proof_used);
    CHECK(copy != NULL, "proof copy alloc");
    if (copy) {
        memcpy(copy, s.c.proof, (size_t)s.c.proof_used);
        SatCtx bad = s.c;
        bad.proof = copy;
        CHECK(sat_cnf_check_proof(&bad) == 1, "proof copy valid");
        bad.proof_used = 0;
        CHECK(sat_cnf_check_proof(&bad) == 0, "empty proof rejected");
        bad.proof_used = s.c.proof_used;
        /* Find the final empty record. */
        uint64_t off = 0, final_off = 0;
        int found = 0;
        while (off < s.c.proof_used) {
            uint32_t nl, nh;
            memcpy(&nl, copy + off, 4);
            memcpy(&nh, copy + off + 4, 4);
            if (nl == 0) { final_off = off; found = 1; }
            off += 16u + 4ull * nl + 4ull * nh;
        }
        CHECK(found, "final proof record found");
        if (found) {
            bad.proof_used = final_off;
            CHECK(sat_cnf_check_proof(&bad) == 0, "truncated final record rejected");
            bad.proof_used = s.c.proof_used;
            uint32_t badref = 0x7fffffffu;
            memcpy(copy + final_off + 16, &badref, 4);
            CHECK(sat_cnf_check_proof(&bad) == 0, "bad hint ref rejected");
        }
        free(copy);
    }
    solver_free(&s);
}

static void test_two_contexts(void) {
    Solver a, b;
    CHECK(solver_alloc(&a, 4, 128, 512, 1u << 16), "two ctx alloc a");
    CHECK(solver_alloc(&b, 4, 128, 512, 1u << 16), "two ctx alloc b");
    int32_t la[] = {1, 2};
    uint32_t oa[] = {0, 2};
    int32_t lb[] = {-1, 3, -3, 4};
    uint32_t ob[] = {0, 2, 4};
    a.c.nvars = 4; a.c.nclauses = 1; a.c.lits = (const uint32_t *)la; a.c.offs = oa;
    b.c.nvars = 4; b.c.nclauses = 2; b.c.lits = (const uint32_t *)lb; b.c.offs = ob;
    CHECK(sat_cnf_init(&a.c) == 0, "ctx a init");
    CHECK(sat_cnf_init(&b.c) == 0, "ctx b init");
    int32_t na[] = {-1};
    for (int i = 0; i < 6; i++) {
        int st;
        a.c.assump = (i & 1) ? na : NULL;
        a.c.assump_n = (i & 1) ? 1 : 0;
        st = sat_cnf_solve(&a.c);
        CHECK(st == SAT_SAT, "ctx a solve");
        CHECK(check_model(&a.c, a.c.assump, (unsigned)a.c.assump_n), "ctx a witness");
        b.c.assump = NULL; b.c.assump_n = 0;
        st = sat_cnf_solve(&b.c);
        CHECK(st == SAT_SAT, "ctx b solve");
    }
    solver_free(&a);
    solver_free(&b);
}

int main(void) {
    test_work_bytes();
    test_status_and_init();
    test_crafted();
    test_incremental();
    test_random_oracle();
    test_budget_and_exhaustion();
    test_php();
    test_two_contexts();
    if (failures) {
        printf("sat_cnf_test: %u failure(s)\n", failures);
        return 1;
    }
    printf("sat_cnf_test: PASS\n");
    return 0;
}

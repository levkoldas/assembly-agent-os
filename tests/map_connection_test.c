/* Independent checks for lib/containers/map_connection.asm.
 *
 * Every control, key and value array ends exactly at a PROT_NONE guard page,
 * so a group load or slot access past the array faults.  Probe termination
 * is checked exactly: for each lookup the cursor's candidate slots and group
 * count must equal an oracle walk of the documented sequence over the live
 * control bytes (stop after the first group holding EMPTY), so a lookup that
 * scans past an EMPTY group fails.  Churn and differential runs compare the
 * slot and keyed APIs against plain reference containers. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

typedef struct {
    uint8_t *ctrl;
    uint8_t *keys;
    uint32_t *vals;
    uint32_t cap;
    uint32_t group_mask;
    uint32_t count;
    uint32_t tomb;
    uint8_t seed[16];
} MapConn;

typedef struct {
    uint32_t group;
    uint32_t match;
    uint32_t probes;
    uint8_t h2;
    uint8_t last;
    uint8_t pad[2];
} MapCursor;

_Static_assert(sizeof(MapConn) == 56, "MC_SIZE");
_Static_assert(sizeof(MapCursor) == 16, "MCQ_SIZE");

enum { MC_EMPTY = 0x80, MC_DELETED = 0xFE };
#define MC_NONE 0xFFFFFFFFu

extern uint32_t map_connection_init_slots(MapConn *m, uint8_t *ctrl, uint32_t cap);
extern uint32_t map_connection_find(MapConn *m, uint64_t hash, MapCursor *c);
extern uint32_t map_connection_find_next(MapConn *m, MapCursor *c);
extern uint32_t map_connection_claim(MapConn *m, uint64_t hash);
extern uint32_t map_connection_erase(MapConn *m, uint32_t slot);
extern uint32_t map_connection_count(MapConn *m);
extern uint32_t map_connection_init(MapConn *m, uint8_t *ctrl, uint8_t *keys,
                                   uint32_t *vals, uint32_t cap,
                                   const uint8_t *seed);
extern uint32_t map_connection_get(MapConn *m, const uint8_t *key, uint32_t *out);
extern uint32_t map_connection_put(MapConn *m, const uint8_t *key, uint32_t value);
extern uint32_t map_connection_del(MapConn *m, const uint8_t *key);
extern uint64_t crypto_siphash24(const uint8_t *key, const void *msg, uint64_t len);

static int failures;

#define CHECK(cond, ...)                                                    \
    do {                                                                    \
        if (!(cond)) {                                                      \
            fprintf(stderr, "FAIL %s:%d: ", __func__, __LINE__);            \
            fprintf(stderr, __VA_ARGS__);                                   \
            fputc('\n', stderr);                                            \
            if (++failures > 20)                                            \
                exit(1);                                                    \
        }                                                                   \
    } while (0)

static uint64_t rng_state = 0x243F6A8885A308D3ull;

static uint64_t rng(void)
{
    /* splitmix64 */
    uint64_t z = (rng_state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static uint32_t rng_below(uint32_t n) { return (uint32_t)(rng() % n); }

typedef struct {
    uint8_t *map;
    size_t len;
} Guard;

/* Returns `bytes` (a multiple of 16) ending exactly at a PROT_NONE page. */
static void *guarded(Guard *g, size_t bytes)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    size_t span = (bytes + page - 1) / page * page;
    g->len = span + page;
    g->map = mmap(NULL, g->len, PROT_READ | PROT_WRITE,
                  MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (g->map == MAP_FAILED || mprotect(g->map + span, page, PROT_NONE)) {
        perror("guarded");
        exit(2);
    }
    return g->map + span - bytes;
}

static void unguard(Guard *g) { munmap(g->map, g->len); }

/* ---- oracle over the documented probe sequence ---- */

typedef struct {
    uint32_t slots[4096];
    uint32_t n;
    uint32_t probes;
} Walk;

static void oracle_walk(const MapConn *m, uint64_t hash, Walk *w)
{
    uint32_t groups = m->cap / 16, g = (uint32_t)(hash >> 7) & (groups - 1);
    uint8_t h2 = hash & 0x7F;
    w->n = 0;
    w->probes = 0;
    for (uint32_t i = 0; i < groups; i++) {
        int has_empty = 0;
        g = (g + i) & (groups - 1);
        w->probes++;
        for (uint32_t k = 0; k < 16; k++) {
            uint8_t c = m->ctrl[g * 16 + k];
            if (c == h2 && w->n < 4096)
                w->slots[w->n++] = g * 16 + k;
            has_empty |= c == MC_EMPTY;
        }
        if (has_empty)
            return;
    }
}

/* Slot-API lookup: `eq(slot)` is the caller's key compare.  Checks every
 * candidate against the oracle; on a miss also checks the group count. */
typedef int (*SlotEq)(uint32_t slot, const void *arg);

static uint64_t probe_total, probe_max, probe_lookups;

static uint32_t lookup(MapConn *m, uint64_t hash, SlotEq eq, const void *arg)
{
    static Walk w;
    MapCursor c;
    uint32_t i = 0, slot;
    oracle_walk(m, hash, &w);
    for (slot = map_connection_find(m, hash, &c); slot != MC_NONE;
         slot = map_connection_find_next(m, &c), i++) {
        CHECK(i < w.n && w.slots[i] == slot,
              "candidate %u is slot %u, oracle %u of %u", i, slot,
              i < w.n ? w.slots[i] : MC_NONE, w.n);
        if (eq(slot, arg))
            return slot;
    }
    CHECK(i == w.n, "miss saw %u candidates, oracle %u", i, w.n);
    CHECK(c.probes == w.probes, "miss probed %u groups, oracle %u",
          c.probes, w.probes);
    probe_total += c.probes;
    probe_lookups++;
    if (c.probes > probe_max)
        probe_max = c.probes;
    return MC_NONE;
}

static void scan_ctrl(const MapConn *m, uint32_t *full, uint32_t *deleted,
                      uint32_t *empty)
{
    *full = *deleted = *empty = 0;
    for (uint32_t i = 0; i < m->cap; i++) {
        uint8_t c = m->ctrl[i];
        if (c < 0x80)
            (*full)++;
        else if (c == MC_DELETED)
            (*deleted)++;
        else if (c == MC_EMPTY)
            (*empty)++;
        else
            CHECK(0, "control byte %u = 0x%02x", i, c);
    }
}

static void check_accounting(const MapConn *m)
{
    uint32_t full, deleted, empty;
    scan_ctrl(m, &full, &deleted, &empty);
    CHECK(full == m->count, "count %u, FULL bytes %u", m->count, full);
    CHECK(deleted == m->tomb, "tombstones %u, DELETED bytes %u", m->tomb,
          deleted);
    CHECK(empty >= m->cap / 8, "only %u EMPTY bytes of %u", empty, m->cap);
}

/* ---- validation ---- */

static void test_validation(void)
{
    Guard g;
    uint8_t *ctrl = guarded(&g, 64);
    uint8_t keys[64 * 16] __attribute__((aligned(16)));
    uint32_t vals[64];
    uint8_t seed[16] = {1};
    uint8_t key[16] = {0};
    uint32_t v;
    MapConn m;

    CHECK(map_connection_init_slots(NULL, ctrl, 64) == 1, "NULL ctx");
    CHECK(map_connection_init_slots(&m, NULL, 64) == 1, "NULL ctrl");
    CHECK(map_connection_init_slots(&m, ctrl + 1, 16) == 1, "misaligned");
    CHECK(map_connection_init_slots(&m, ctrl + 8, 16) == 1, "8-aligned");
    CHECK(map_connection_init_slots(&m, ctrl, 0) == 1, "capacity 0");
    CHECK(map_connection_init_slots(&m, ctrl, 8) == 1, "capacity 8");
    CHECK(map_connection_init_slots(&m, ctrl, 48) == 1, "capacity 48");
    CHECK(map_connection_init_slots(&m, ctrl, 64) == 0, "capacity 64");
    CHECK(m.group_mask == 3 && m.cap == 64 && m.count == 0 && m.tomb == 0,
          "fields");
    for (int i = 0; i < 64; i++)
        CHECK(ctrl[i] == MC_EMPTY, "ctrl %d", i);
    /* Keyed calls on a slot-only context are rejected. */
    CHECK(map_connection_put(&m, key, 1) == 1, "keyed put on slot map");
    CHECK(map_connection_get(&m, key, &v) == 0, "keyed get on slot map");
    CHECK(map_connection_del(&m, key) == 1, "keyed del on slot map");
    CHECK(map_connection_erase(&m, 64) == 1, "erase out of range");
    CHECK(map_connection_erase(&m, 3) == 1, "erase EMPTY slot");
    CHECK(map_connection_count(NULL) == 0, "count NULL");

    CHECK(map_connection_init(&m, ctrl, NULL, vals, 64, seed) == 1, "keys");
    CHECK(map_connection_init(&m, ctrl, keys, NULL, 64, seed) == 1, "vals");
    CHECK(map_connection_init(&m, ctrl, keys, vals, 64, NULL) == 1, "seed");
    CHECK(map_connection_init(&m, ctrl + 4, keys, vals, 64, seed) == 1,
          "keyed misaligned");
    CHECK(map_connection_init(&m, ctrl, keys, vals, 64, seed) == 0, "keyed");
    CHECK(map_connection_put(NULL, key, 1) == 1, "put NULL ctx");
    CHECK(map_connection_put(&m, NULL, 1) == 1, "put NULL key");
    CHECK(map_connection_get(&m, key, NULL) == 0, "get NULL out");
    CHECK(map_connection_del(&m, NULL) == 1, "del NULL key");
    unguard(&g);
}

/* ---- keyed API: fixed scenario (former assembly test) ---- */

static void make_key(uint8_t key[16], uint64_t i)
{
    uint64_t hi = i ^ 0x9E3779B97F4A7C15ull;
    memcpy(key, &i, 8);
    memcpy(key + 8, &hi, 8);
}

static void test_keyed_scenario(void)
{
    static const uint8_t seed[16] = {0xEF, 0xCD, 0xAB, 0x89, 0x67, 0x45, 0x23,
                                     0x01, 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA,
                                     0xDC, 0xFE};
    enum { CAP = 256 };
    Guard gc, gk, gv;
    MapConn m;
    uint8_t key[16];
    uint32_t v;
    uint8_t *ctrl = guarded(&gc, CAP);
    uint8_t *keys = guarded(&gk, CAP * 16);
    uint32_t *vals = guarded(&gv, CAP * 4);

    CHECK(map_connection_init(&m, ctrl, keys, vals, CAP, seed) == 0, "init");
    for (uint64_t i = 0; i < 100; i++) {
        make_key(key, i);
        CHECK(map_connection_put(&m, key, (uint32_t)i + 1000) == 0, "put %lu",
              (unsigned long)i);
    }
    CHECK(map_connection_count(&m) == 100, "count 100");
    for (uint64_t i = 0; i < 100; i++) {
        make_key(key, i);
        CHECK(map_connection_get(&m, key, &v) == 1 && v == i + 1000, "get %lu",
              (unsigned long)i);
    }
    make_key(key, 0);
    CHECK(map_connection_put(&m, key, 7777) == 0, "update");
    CHECK(map_connection_get(&m, key, &v) == 1 && v == 7777, "updated value");
    CHECK(map_connection_count(&m) == 100, "update keeps count");
    for (uint64_t i = 0; i < 100; i += 2) {
        make_key(key, i);
        CHECK(map_connection_del(&m, key) == 0, "del %lu", (unsigned long)i);
        CHECK(map_connection_del(&m, key) == 1, "del twice %lu",
              (unsigned long)i);
    }
    for (uint64_t i = 0; i < 100; i++) {
        make_key(key, i);
        CHECK(map_connection_get(&m, key, &v) == (i & 1), "after del %lu",
              (unsigned long)i);
    }
    CHECK(map_connection_count(&m) == 50, "count 50");
    for (uint64_t i = 200; i < 250; i++) {
        make_key(key, i);
        CHECK(map_connection_put(&m, key, (uint32_t)i) == 0, "reinsert");
    }
    CHECK(map_connection_count(&m) == 100, "count after reinsert");
    make_key(key, 999);
    CHECK(map_connection_get(&m, key, &v) == 0, "absent key");
    /* Keys equal in the first 8 bytes stay distinct. */
    make_key(key, 201);
    key[15] ^= 1;
    CHECK(map_connection_get(&m, key, &v) == 0, "second-half compare");
    check_accounting(&m);

    /* Load bound: 7/8 of 16 slots. */
    CHECK(map_connection_init(&m, ctrl + CAP - 16, keys, vals, 16, seed) == 0,
          "small init");
    for (uint64_t i = 0; i < 14; i++) {
        make_key(key, i);
        CHECK(map_connection_put(&m, key, (uint32_t)i) == 0, "small put");
    }
    make_key(key, 14);
    CHECK(map_connection_put(&m, key, 1) == 1, "load bound");
    make_key(key, 3);
    CHECK(map_connection_put(&m, key, 33) == 0, "update at load bound");
    CHECK(map_connection_get(&m, key, &v) == 1 && v == 33, "bound value");
    unguard(&gc);
    unguard(&gk);
    unguard(&gv);
}

/* ---- slot API: probe termination, tombstones, last group ---- */

static uint64_t slot_id[4096];

static int eq_id(uint32_t slot, const void *arg)
{
    return slot_id[slot] == *(const uint64_t *)arg;
}

static uint64_t hash_at(uint32_t group, uint32_t h2)
{
    /* Bits above H1's mask must not influence the group. */
    return (rng() << 20) | ((uint64_t)group << 7) | h2;
}

static void test_probe_termination(void)
{
    enum { CAP = 4096, G = CAP / 16 };
    Guard gc;
    MapConn m;
    MapCursor c;
    uint8_t *ctrl = guarded(&gc, CAP);
    uint64_t id, h, last_h = 0, next_id = 1;
    uint32_t slot;

    CHECK(map_connection_init_slots(&m, ctrl, CAP) == 0, "init");
    for (uint32_t g = 0; g < G; g++) {
        CHECK(map_connection_find(&m, hash_at(g, g & 0x7F), &c) == MC_NONE,
              "empty find");
        CHECK(c.probes == 1, "empty map probed %u groups", c.probes);
    }

    /* Fill the last group (ends at the guard page) with H2 = 3. */
    for (uint32_t k = 0; k < 16; k++) {
        h = hash_at(G - 1, 3);
        slot = map_connection_claim(&m, h);
        CHECK(slot == (G - 1) * 16 + k, "claim %u -> %u", k, slot);
        slot_id[slot] = next_id++;
    }
    /* The next H1 = G-1 entry wraps to group (G-1+1) mod G = 0. */
    last_h = hash_at(G - 1, 3);
    slot = map_connection_claim(&m, last_h);
    CHECK(slot == 0, "overflow claim -> %u", slot);
    id = next_id++;
    slot_id[slot] = id;

    h = hash_at(G - 1, 3);
    id = 0;
    CHECK(lookup(&m, h, eq_id, &id) == MC_NONE, "miss");
    CHECK(map_connection_find(&m, h, &c) != MC_NONE, "candidates");
    while (map_connection_find_next(&m, &c) != MC_NONE)
        ;
    CHECK(c.probes == 2, "miss through full group probed %u groups",
          c.probes);
    CHECK(map_connection_find(&m, hash_at(G - 1, 9), &c) == MC_NONE &&
              c.probes == 2,
          "H2 miss probed %u groups", c.probes);
    CHECK(map_connection_find(&m, hash_at(7, 3), &c) == MC_NONE &&
              c.probes == 1,
          "unrelated miss probed %u groups", c.probes);

    /* A tombstone in the full group keeps the chain open. */
    id = slot_id[0];
    CHECK(map_connection_erase(&m, (G - 1) * 16 + 5) == 0, "erase");
    CHECK(ctrl[(G - 1) * 16 + 5] == MC_DELETED && m.tomb == 1,
          "tombstone in full group");
    CHECK(map_connection_erase(&m, (G - 1) * 16 + 5) == 1, "erase twice");
    CHECK(lookup(&m, last_h, eq_id, &id) == 0, "find past tombstone");
    slot = map_connection_claim(&m, hash_at(G - 1, 5));
    CHECK(slot == (G - 1) * 16 + 5 && m.tomb == 0 && ctrl[slot] == 5,
          "claim reuses tombstone -> %u", slot);
    slot_id[slot] = next_id++;

    /* Erase in a group that has EMPTY bytes restores EMPTY. */
    CHECK(map_connection_erase(&m, 0) == 0 && ctrl[0] == MC_EMPTY &&
              m.tomb == 0,
          "erase to EMPTY");
    CHECK(m.count == 16, "count %u", m.count);
    check_accounting(&m);

    /* Random fill to the 7/8 bound, then measure random misses. */
    CHECK(map_connection_init_slots(&m, ctrl, CAP) == 0, "reinit");
    uint32_t claimed = 0;
    for (;;) {
        h = rng();
        slot = map_connection_claim(&m, h);
        if (slot == MC_NONE)
            break;
        slot_id[slot] = h;
        claimed++;
    }
    CHECK(claimed == CAP - CAP / 8 && m.count == claimed, "filled %u",
          claimed);
    check_accounting(&m);
    probe_total = probe_max = probe_lookups = 0;
    for (int i = 0; i < 20000; i++) {
        h = rng();
        CHECK(lookup(&m, h, eq_id, &h) == MC_NONE, "random miss");
    }
    double mean = (double)probe_total / (double)probe_lookups;
    printf("misses at load 7/8, capacity %u: mean %.3f groups, max %lu of %u\n",
           CAP, mean, (unsigned long)probe_max, G);
    /* A scan of every group would be G = 256 for each miss. */
    CHECK(mean < 3.0, "mean miss probes %.3f", mean);
    CHECK(probe_max < 32, "max miss probes %lu", (unsigned long)probe_max);
    for (uint32_t s = 0; s < CAP; s++)
        if (ctrl[s] < 0x80)
            CHECK(lookup(&m, slot_id[s], eq_id, &slot_id[s]) == s, "hit %u", s);
    unguard(&gc);
}

/* ---- slot API: TCP-shaped churn with tombstones at high load ---- */

typedef struct {
    uint8_t tuple[36]; /* remote addr, local addr, ports: IPv6 4-tuple */
    uint64_t hash;
    uint32_t slot;
    int live;
} Record;

enum { CHURN_CAP = 1024, CHURN_RECORDS = 1400 };

static Record records[CHURN_RECORDS];
static Record **payload; /* caller-owned per-slot storage */

static int eq_tuple(uint32_t slot, const void *arg)
{
    return memcmp(payload[slot]->tuple, ((const Record *)arg)->tuple, 36) == 0;
}

static void churn(int weak_hash)
{
    static const uint8_t sip_key[16] = "tcp-tuple-key-0";
    Guard gc, gp;
    MapConn m;
    uint8_t *ctrl = guarded(&gc, CHURN_CAP);
    uint32_t live[CHURN_RECORDS], nlive = 0;
    uint32_t bound = CHURN_CAP - CHURN_CAP / 8, max_tomb = 0, rebuilds = 0;
    uint32_t reused = 0;

    payload = guarded(&gp, CHURN_CAP * sizeof *payload);
    for (uint32_t i = 0; i < CHURN_RECORDS; i++) {
        Record *r = &records[i];
        for (int b = 0; b < 36; b++)
            r->tuple[b] = (uint8_t)rng();
        /* Pairs that differ only in the last tuple byte. */
        if (i & 1) {
            memcpy(r->tuple, records[i - 1].tuple, 35);
            r->tuple[35] = records[i - 1].tuple[35] ^ 0x80;
        }
        r->hash = crypto_siphash24(sip_key, r->tuple, 36);
        if (weak_hash) /* four H2 values, 8 home groups: dense collisions */
            r->hash = (r->hash & 0x3) | (((r->hash >> 2) & 7) << 7);
        r->live = 0;
    }
    CHECK(map_connection_init_slots(&m, ctrl, CHURN_CAP) == 0,
          "init");
    for (int op = 0; op < 200000; op++) {
        /* Hold the live count near the bound: insert below 95%. */
        int insert = nlive < bound * 19 / 20 ? rng_below(4) != 0
                                              : rng_below(4) == 0;
        if (insert && nlive < CHURN_RECORDS) {
            Record *r;
            do
                r = &records[rng_below(CHURN_RECORDS)];
            while (r->live);
            CHECK(lookup(&m, r->hash, eq_tuple, r) == MC_NONE, "absent");
            uint32_t tomb = m.tomb;
            uint32_t slot = map_connection_claim(&m, r->hash);
            if (slot == MC_NONE) {
                CHECK(m.count + m.tomb >= bound, "spurious full");
                /* Caller rebuild: fresh control bytes, live records reinserted. */
                CHECK(map_connection_init_slots(&m, ctrl, CHURN_CAP) == 0,
                      "rebuild");
                for (uint32_t i = 0; i < nlive; i++) {
                    Record *l = &records[live[i]];
                    l->slot = map_connection_claim(&m, l->hash);
                    CHECK(l->slot != MC_NONE, "rebuild claim");
                    payload[l->slot] = l;
                }
                rebuilds++;
                tomb = m.tomb;
                slot = map_connection_claim(&m, r->hash);
                CHECK(slot != MC_NONE, "claim after rebuild");
            }
            if (m.tomb < tomb)
                reused++;
            CHECK(ctrl[slot] == (r->hash & 0x7F), "claimed H2");
            r->slot = slot;
            r->live = 1;
            payload[slot] = r;
            live[nlive++] = (uint32_t)(r - records);
        } else if (nlive) {
            uint32_t pick = rng_below(nlive);
            Record *r = &records[live[pick]];
            CHECK(lookup(&m, r->hash, eq_tuple, r) == r->slot, "find live");
            CHECK(map_connection_erase(&m, r->slot) == 0, "erase");
            CHECK(map_connection_erase(&m, r->slot) == 1, "erase twice");
            r->live = 0;
            live[pick] = live[--nlive];
            CHECK(lookup(&m, r->hash, eq_tuple, r) == MC_NONE, "erased gone");
        }
        CHECK(map_connection_count(&m) == nlive, "count %u live %u", m.count,
              nlive);
        if (m.tomb > max_tomb)
            max_tomb = m.tomb;
        if ((op & 1023) == 0) {
            check_accounting(&m);
            for (uint32_t i = 0; i < nlive; i++) {
                Record *l = &records[live[i]];
                CHECK(lookup(&m, l->hash, eq_tuple, l) == l->slot, "sweep");
            }
        }
    }
    printf("churn %s: max tombstones %u, tombstone reuses %u, rebuilds %u\n",
           weak_hash ? "weak hash" : "siphash", max_tomb, reused, rebuilds);
    CHECK(max_tomb >= 16, "churn produced only %u tombstones", max_tomb);
    CHECK(reused > 0, "no tombstone was reused");
    unguard(&gc);
    unguard(&gp);
}

/* ---- keyed API: randomized differential against a reference map ---- */

typedef struct {
    uint8_t key[16];
    uint32_t value;
} RefEntry;

static RefEntry ref[512];
static uint32_t nref;

static int ref_find(const uint8_t key[16])
{
    for (uint32_t i = 0; i < nref; i++)
        if (memcmp(ref[i].key, key, 16) == 0)
            return (int)i;
    return -1;
}

static void universe_key(uint8_t key[16], uint32_t i)
{
    /* Pairs share the first 8 bytes, so the second half must be compared. */
    uint64_t lo = (uint64_t)(i >> 1) * 0xD6E8FEB86659FD93ull;
    uint64_t hi = (i & 1) ? 0x1111 : 0x2222;
    memcpy(key, &lo, 8);
    memcpy(key + 8, &hi, 8);
}

static void test_differential(uint32_t cap)
{
    static const uint8_t seed[16] = "differential-sd";
    Guard gc, gk, gv;
    MapConn m;
    uint8_t key[16];
    uint32_t v, bound = cap - cap / 8, universe = cap * 3 / 2, rebuilds = 0;
    uint8_t *ctrl = guarded(&gc, cap);
    uint8_t *keys = guarded(&gk, (size_t)cap * 16);
    uint32_t *vals = guarded(&gv, (size_t)cap * 4);

    nref = 0;
    CHECK(map_connection_init(&m, ctrl, keys, vals, cap, seed) == 0, "init");
    for (int op = 0; op < 300000; op++) {
        uint32_t r = rng_below(10);
        universe_key(key, rng_below(universe));
        int at = ref_find(key);
        if (r < 4) {
            uint32_t got = map_connection_get(&m, key, &v);
            CHECK(got == (at >= 0), "get presence %u vs %d", got, at);
            if (got && at >= 0)
                CHECK(v == ref[at].value, "get value");
        } else if (r < 7) {
            uint32_t value = (uint32_t)rng();
            uint32_t res = map_connection_put(&m, key, value);
            if (res == 1) {
                CHECK(at < 0 && m.count + m.tomb >= bound, "spurious full");
                if (nref < bound) {
                    /* Tombstone saturation: rebuild with live entries. */
                    CHECK(map_connection_init(&m, ctrl, keys, vals, cap,
                                              seed) == 0,
                          "rebuild");
                    for (uint32_t i = 0; i < nref; i++)
                        CHECK(map_connection_put(&m, ref[i].key,
                                                 ref[i].value) == 0,
                              "rebuild put");
                    rebuilds++;
                    res = map_connection_put(&m, key, value);
                    CHECK(res == 0, "put after rebuild");
                }
            }
            if (res == 0) {
                if (at < 0) {
                    at = (int)nref++;
                    memcpy(ref[at].key, key, 16);
                }
                ref[at].value = value;
            }
        } else {
            uint32_t res = map_connection_del(&m, key);
            CHECK(res == (at < 0), "del result %u vs %d", res, at);
            if (at >= 0)
                ref[at] = ref[--nref];
        }
        CHECK(map_connection_count(&m) == nref, "count %u ref %u", m.count,
              nref);
        if ((op & 4095) == 0) {
            check_accounting(&m);
            for (uint32_t i = 0; i < nref; i++)
                CHECK(map_connection_get(&m, ref[i].key, &v) == 1 &&
                          v == ref[i].value,
                      "sweep");
        }
    }
    printf("differential capacity %u: %u live, %u tombstones, %u rebuilds\n",
           cap, nref, m.tomb, rebuilds);
    unguard(&gc);
    unguard(&gk);
    unguard(&gv);
}

int main(void)
{
    test_validation();
    test_keyed_scenario();
    test_probe_termination();
    churn(0);
    churn(1);
    test_differential(16);
    test_differential(64);
    test_differential(256);
    if (failures) {
        fprintf(stderr, "map_connection_test: %d failures\n", failures);
        return 1;
    }
    printf("map_connection_test: ok\n");
    return 0;
}

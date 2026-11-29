/* Host fuzz of the filesystem's copy-on-write B+ trees.
 *
 * Links the BOOT_DIAGNOSTICS build of runtime/fs.asm (tests/fs_boot_checks.o)
 * with tests/fs_host_stubs.asm and drives its RAM volume:
 *   1. the in-guest self-test (format, units, snapshots, crash boundaries);
 *   2. at least FUZZ_OPS random insert/delete operations through fs_create
 *      and fs_delete_name, which insert into and delete from the object and
 *      name trees and, for objects with payload, the extent tree;
 *   3. fs_check every CHECK_EVERY operations and at every phase end.  It
 *      verifies page checksums, levels, key order, separator bounds and the
 *      half-occupancy invariant of every node of every tree; after every
 *      fs_check (passing or rejecting) and every fs_gc no borrowed cache
 *      page may remain pinned;
 *   4. a model comparison of the name set (sampled lookups, full scans),
 *      payload round trips, and tree heights that must reach three levels
 *      and collapse to one empty leaf when the volume empties;
 *   5. every READ_EVERY operations, a read pass over every live object: a
 *      full read and random (offset, length) reads, including reads that
 *      straddle the unit boundary and reads at and past the object end,
 *      compared with the model contents (payload, zero gap, unit-1 bytes);
 *      afterwards no borrowed cache page may remain pinned;
 *   6. corruption cases the checker must reject: an underfull non-root leaf
 *      and a leaf key below its parent separator, each with a valid CRC.
 * Phases cover sequential growth at the right edge, random churn, deletion
 * in ascending and descending object order (left- and right-sibling repair)
 * and random deletion.  The PRNG is fixed, so a failure reproduces exactly.
 */
#define _POSIX_C_SOURCE 200112L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fs_host.h"

/* Executor threads the filesystem's unit graphs run on. */
#define FS_WORKERS 4
static fs_op *op;

#define VOLUME_BLOCKS 1024u

#define KEYS 16384u
#define PEAK 8000u
#define FUZZ_OPS 100000u
#define CHECK_EVERY 1000u
#define READ_EVERY 1000u
#define READ_SAMPLES 4u
#define GC_FREE_FLOOR 48u
#define PAYLOAD_LEN 300u
#define COLLECTION 1u

static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t next_random(void) {
    rng ^= rng >> 12;
    rng ^= rng << 25;
    rng ^= rng >> 27;
    return rng * 0x2545f4914f6cdd1dull;
}

static uint64_t ids[KEYS];          /* 0 = not live */
static uint32_t live_list[KEYS];    /* dense live key indices */
static uint32_t live_pos[KEYS];
static uint32_t live_count;
static uint64_t ops;
static unsigned max_level[2];

static void diagnose(void);
#define FAIL(...) do { fprintf(stderr, "fs-fuzz: op %llu: ", (unsigned long long)ops); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); diagnose(); exit(1); } while (0)

static uint32_t key_name(uint32_t k, char out[8]) {
    return (uint32_t)snprintf(out, 8, "k%05u", k);
}

static int has_payload(uint32_t k) { return k % 64 == 0; }

static void payload(uint32_t k, uint8_t *buf) {
    for (uint32_t i = 0; i < PAYLOAD_LEN; i++)
        buf[i] = (uint8_t)(k * 131u + i * 7u + (i >> 3));
}

static unsigned page_level(uint64_t block) { return *(uint16_t *)(fs_host_page(block) + BT_LEVEL_O); }
static unsigned page_count(uint64_t block) { return *(uint16_t *)(fs_host_page(block) + BT_COUNT_O); }

static void track_heights(void) {
    unsigned lo = page_level(fs_host_root(RS_OBJ)), ln = page_level(fs_host_root(RS_NAME));
    if (lo > max_level[0]) max_level[0] = lo;
    if (ln > max_level[1]) max_level[1] = ln;
}


/* Failure diagnostics: re-walk a tree in C and name the first node that
 * breaks the checker's invariants. */
static int key_less(const uint8_t *a, const uint8_t *b) {
    uint64_t a0, a1, b0, b1;
    memcpy(&a0, a, 8); memcpy(&a1, a + 8, 8); memcpy(&b0, b, 8); memcpy(&b1, b + 8, 8);
    return a0 < b0 || (a0 == b0 && a1 < b1);
}

static int diag_node(const char *tree, uint64_t block, int level, const uint8_t *lo,
                     const uint8_t *hi, int root) {
    uint8_t *p = fs_host_page(block);
    unsigned type = *(uint16_t *)(p + BT_TYPE_O), lvl = page_level(block), n = page_count(block);
    if ((int)lvl != level) {
        fprintf(stderr, "%s block %llu: level %u, expected %d\n", tree, (unsigned long long)block, lvl, level);
        return 1;
    }
    if (type == 1) {
        if (!root && n < FS_LEAF_MIN) {
            fprintf(stderr, "%s leaf %llu: count %u below minimum\n", tree, (unsigned long long)block, n);
            return 1;
        }
        for (unsigned i = 0; i < n; i++) {
            const uint8_t *k = p + BT_DATA_O + i * LEAF_ESZ;
            if ((i && !key_less(k - LEAF_ESZ, k)) || (lo && key_less(k, lo)) || (hi && !key_less(k, hi))) {
                fprintf(stderr, "%s leaf %llu: key %u of %u out of order/bounds\n", tree,
                        (unsigned long long)block, i, n);
                return 1;
            }
        }
        return 0;
    }
    if (n < (root ? 2u : 80u)) {
        fprintf(stderr, "%s internal %llu (level %u): count %u below minimum\n", tree,
                (unsigned long long)block, lvl, n);
        return 1;
    }
    for (unsigned i = 1; i < n; i++) {
        const uint8_t *k = p + BT_DATA_O + i * INT_ESZ;
        if ((i > 1 && !key_less(k - INT_ESZ, k)) || (lo && key_less(k, lo)) || (hi && !key_less(k, hi))) {
            fprintf(stderr, "%s internal %llu: separator %u of %u out of order/bounds\n", tree,
                    (unsigned long long)block, i, n);
            return 1;
        }
    }
    for (unsigned i = 0; i < n; i++) {
        const uint8_t *e = p + BT_DATA_O + i * INT_ESZ;
        uint64_t child;
        memcpy(&child, e + 16, 8);
        if (diag_node(tree, child, level - 1, i ? e : lo, i + 1 < n ? e + INT_ESZ : hi, 0))
            return 1;
    }
    return 0;
}

static void diagnose(void) {
    if (!fs_host_fixture)
        return;
    diag_node("object", fs_host_root(RS_OBJ), (int)page_level(fs_host_root(RS_OBJ)), NULL, NULL, 1);
    diag_node("name", fs_host_root(RS_NAME), (int)page_level(fs_host_root(RS_NAME)), NULL, NULL, 1);
    diag_node("extent", fs_host_root(RS_EXT), (int)page_level(fs_host_root(RS_EXT)), NULL, NULL, 1);
}

/* Every walk (lookups, cursors, GC marking, the checker) releases each
 * page it borrows before returning. */
static void expect_no_pins(const char *after) {
    int s = fs_host_pinned_slot();
    if (s >= 0)
        FAIL("cache slot %d still borrowed (%u) after %s", s, fs_cache_pins[s], after);
}

static void make_room(void) {
    int64_t free_blocks = fs_space();
    if (free_blocks < 0)
        FAIL("fs_space failed");
    if ((uint64_t)free_blocks >= GC_FREE_FLOOR)
        return;
    if (fsh_gc(op) != 0)
        FAIL("fs_gc failed");
    expect_no_pins("fs_gc");
    free_blocks = fs_space();
    if (free_blocks < (int64_t)GC_FREE_FLOOR)
        FAIL("volume full after GC: %lld free", (long long)free_blocks);
}

static void insert_key(uint32_t k) {
    char name[8];
    uint32_t len = key_name(k, name);
    uint64_t id = 0;
    make_room();
    if (ids[k])
        FAIL("insert of live key %u", k);
    if (fsh_create(op, COLLECTION, name, len, 1, &id) != 0 || id == 0)
        FAIL("fs_create %s failed", name);
    ids[k] = id;
    live_pos[k] = live_count;
    live_list[live_count++] = k;
    if (has_payload(k)) {
        uint8_t buf[PAYLOAD_LEN];
        payload(k, buf);
        make_room();
        if (fsh_write(op, id, 0, buf, PAYLOAD_LEN) != (int)PAYLOAD_LEN)
            FAIL("fs_write %s failed", name);
        if (k % 256 == 0) {
            make_room();
            if (fsh_write(op, id, 65536, buf, 64) != 64)
                FAIL("fs_write unit 1 %s failed", name);
        }
    }
    ops++;
    track_heights();
}

static void delete_key(uint32_t k) {
    char name[8];
    uint32_t len = key_name(k, name);
    make_room();
    if (!ids[k])
        FAIL("delete of absent key %u", k);
    if (fsh_delete_name(op, COLLECTION, name, len) != 0)
        FAIL("fs_delete_name %s failed", name);
    ids[k] = 0;
    uint32_t pos = live_pos[k], last = live_list[--live_count];
    live_list[pos] = last;
    live_pos[last] = pos;
    ops++;
    track_heights();
}

static void verify_key(uint32_t k) {
    char name[8];
    uint32_t len = key_name(k, name);
    uint64_t found = fs_find(COLLECTION, name, len);
    if (found != ids[k])
        FAIL("fs_find %s = %llu, model %llu", name, (unsigned long long)found,
             (unsigned long long)ids[k]);
    if (ids[k] && has_payload(k)) {
        uint8_t want[PAYLOAD_LEN], got[PAYLOAD_LEN];
        payload(k, want);
        if (fsh_read(op, ids[k], 0, got, PAYLOAD_LEN) != (int)PAYLOAD_LEN || memcmp(want, got, PAYLOAD_LEN))
            FAIL("payload of %s differs", name);
        if (k % 256 == 0 && (fsh_read(op, ids[k], 65536, got, 64) != 64 || memcmp(want, got, 64)))
            FAIL("unit 1 payload of %s differs", name);
    }
}

/* Model contents of key k: payload bytes at [0, PAYLOAD_LEN); for k % 256
 * == 0 also the first 64 payload bytes at FS_UNIT, zeros between. */
static uint64_t model_len(uint32_t k) {
    if (!has_payload(k))
        return 0;
    return k % 256 == 0 ? FS_UNIT + 64 : PAYLOAD_LEN;
}

static uint8_t model_byte(uint32_t k, uint64_t off) {
    if (off >= PAYLOAD_LEN) {
        if (k % 256 != 0 || off < FS_UNIT || off >= FS_UNIT + 64)
            return 0;
        off -= FS_UNIT;
    }
    uint32_t i = (uint32_t)off;     /* payload()'s formula */
    return (uint8_t)(k * 131u + i * 7u + (i >> 3));
}

static uint8_t read_buf[2 * FS_UNIT];

static void verify_range(uint32_t k, uint64_t off, uint32_t len) {
    uint64_t size = model_len(k);
    uint64_t want = off >= size ? 0 : (size - off < len ? size - off : len);
    memset(read_buf, 0xA5, want + 16 < len ? want + 16 : len);
    int got = fsh_read(op, ids[k], off, read_buf, len);
    if (got < 0 || (uint64_t)got != want)
        FAIL("fs_read key %u off %llu len %u = %d, model %llu", k,
             (unsigned long long)off, len, got, (unsigned long long)want);
    for (uint64_t i = 0; i < want; i++)
        if (read_buf[i] != model_byte(k, off + i))
            FAIL("fs_read key %u off %llu len %u: byte %llu differs", k,
                 (unsigned long long)off, len, (unsigned long long)i);
}

static void read_pass(void) {
    for (uint32_t i = 0; i < live_count; i++) {
        uint32_t k = live_list[i];
        uint64_t size = model_len(k);
        verify_range(k, 0, (uint32_t)size + 17);
        for (uint32_t s = 0; s < READ_SAMPLES; s++) {
            uint64_t r = next_random();
            uint64_t span = size + 256;
            uint64_t off = r % span;
            uint32_t len = 1 + (uint32_t)((r >> 32) % (2 * FS_UNIT));
            verify_range(k, off, len);
        }
        if (size > FS_UNIT) {
            verify_range(k, FS_UNIT - 5, 10);          /* unit straddle */
            verify_range(k, PAYLOAD_LEN - 3, FS_UNIT); /* payload, gap, unit 1 */
        }
        verify_range(k, size, 8);                       /* at the end */
        verify_range(k, size + FS_UNIT, 8);             /* past the end */
    }
    expect_no_pins("reads");
}

static uint32_t scanned;
static int scan_name(const uint8_t *key, const uint8_t *value, void *arg) {
    (void)key;
    (void)arg;
    uint64_t id;
    uint32_t len;
    memcpy(&id, value, 8);
    memcpy(&len, value + 8, 4);
    if (len != 6 || value[16] != 'k')
        FAIL("scan: malformed name record");
    char text[8];
    memcpy(text, value + 16, 6);
    text[6] = 0;
    uint32_t k = (uint32_t)strtoul(text + 1, NULL, 10);
    if (k >= KEYS || ids[k] != id)
        FAIL("scan: %s id %llu not in model", text, (unsigned long long)id);
    scanned++;
    return 0;
}

static void full_check(const char *phase) {
    if (fsh_check(op) != 0)
        FAIL("fs_check failed after %s", phase);
    expect_no_pins("fs_check");
    scanned = 0;
    if (fs_scan_names(scan_name, NULL, NULL, 1) != 0)
        FAIL("fs_scan_names failed after %s", phase);
    if (scanned != live_count)
        FAIL("scan found %u names, model %u, after %s", scanned, live_count, phase);
    for (uint32_t i = 0; i < live_count; i++)
        verify_key(live_list[i]);
    for (uint32_t s = 0; s < 64; s++)
        verify_key((uint32_t)(next_random() % KEYS));
}

static void periodic_check(void) {
    if (ops % CHECK_EVERY)
        return;
    fs_host_op_clear_error(op);
    if (fsh_check(op) != 0)
        FAIL("fs_check failed: stage %#x", fs_host_op_error(op));
    expect_no_pins("fs_check");
    for (uint32_t s = 0; s < 64; s++)
        verify_key((uint32_t)(next_random() % KEYS));
    if (ops % READ_EVERY == 0)
        read_pass();
}

static uint32_t random_absent(void) {
    for (;;) {
        uint32_t k = (uint32_t)(next_random() % KEYS);
        if (!ids[k])
            return k;
    }
}

static void grow_to(uint32_t target) {
    while (live_count < target) {
        insert_key(random_absent());
        periodic_check();
    }
}

static int by_id(const void *a, const void *b) {
    uint64_t x = ids[*(const uint32_t *)a], y = ids[*(const uint32_t *)b];
    return x < y ? -1 : x > y;
}

static void empty_volume(int order, const char *phase) {
    uint32_t n = live_count, *keys = malloc(n * sizeof *keys);
    if (!keys)
        FAIL("out of memory");
    memcpy(keys, live_list, n * sizeof *keys);
    if (order != 0)
        qsort(keys, n, sizeof *keys, by_id);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t k;
        if (order > 0)
            k = keys[i];
        else if (order < 0)
            k = keys[n - 1 - i];
        else
            k = live_list[next_random() % live_count];
        delete_key(k);
        periodic_check();
    }
    free(keys);
    full_check(phase);
    if (page_level(fs_host_root(RS_OBJ)) || page_count(fs_host_root(RS_OBJ)) ||
        page_level(fs_host_root(RS_NAME)) || page_count(fs_host_root(RS_NAME)) ||
        page_level(fs_host_root(RS_EXT)) || page_count(fs_host_root(RS_EXT)))
        FAIL("trees not collapsed to empty root leaves after %s", phase);
}

static void churn_step(void) {
    uint64_t r = next_random();
    int insert = live_count < 5000 || (live_count < 8500 && (r & 1));
    if (insert)
        insert_key(random_absent());
    else
        delete_key(live_list[(r >> 1) % live_count]);
    periodic_check();
}

/* The checker must reject structurally valid, correctly checksummed pages
 * that break the occupancy or separator invariants. */
static void checker_rejects_corruption(void) {
    static uint8_t saved[FS_BLOCK];
    uint64_t root = fs_host_root(RS_OBJ);
    if (page_level(root) == 0 || page_count(root) < 2)
        FAIL("corruption case needs an internal object root");
    uint8_t *rp = fs_host_page(root);
    while (*(uint16_t *)(rp + BT_LEVEL_O) > 1)
        rp = fs_host_page(*(uint64_t *)(rp + BT_DATA_O + 16));
    uint64_t leaf = *(uint64_t *)(rp + BT_DATA_O + INT_ESZ + 16);   /* slot 1 */
    uint8_t *lp = fs_host_page(leaf);
    if (*(uint16_t *)(lp + BT_TYPE_O) != 1)
        FAIL("corruption case did not reach a leaf");
    memcpy(saved, lp, FS_BLOCK);

    *(uint16_t *)(lp + BT_COUNT_O) = FS_LEAF_MIN - 1;
    fs_host_reseal(lp);
    if (fsh_mount(op) != 0)
        FAIL("remount failed");
    if (fsh_check(op) == 0)
        FAIL("checker accepted an underfull leaf");
    expect_no_pins("a rejected fs_check");

    memcpy(lp, saved, FS_BLOCK);
    memset(lp + BT_DATA_O, 0, 16);      /* first key {0,0} is below slot 1's bound */
    fs_host_reseal(lp);
    if (fsh_mount(op) != 0)
        FAIL("remount failed");
    if (fsh_check(op) == 0)
        FAIL("checker accepted a key below its separator");
    expect_no_pins("a rejected fs_check");

    memcpy(lp, saved, FS_BLOCK);
    if (fsh_mount(op) != 0 || fsh_check(op) != 0)
        FAIL("restored volume does not check clean");
}

int main(void) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    int rc = fsh_self_test(op);
    if (rc != 0)
        FAIL("fs_self_test failed: code %#x", fs_test_code);
    if (!fs_host_fixture)
        FAIL("no RAM fixture allocated");
    if (fsh_test_mount_ram(op, VOLUME_BLOCKS) != 0)
        FAIL("fs_test_mount_ram failed");

    grow_to(PEAK);
    full_check("growth");
    checker_rejects_corruption();

    while (ops < 60000)
        churn_step();
    full_check("churn");
    empty_volume(1, "ascending delete");
    grow_to(PEAK);
    empty_volume(-1, "descending delete");
    grow_to(PEAK);
    while (ops + live_count < FUZZ_OPS)
        churn_step();
    empty_volume(0, "random delete");
    if (ops < FUZZ_OPS)
        FAIL("only %llu operations ran", (unsigned long long)ops);
    if (max_level[0] < 2 || max_level[1] < 2)
        FAIL("trees stayed shallow: object level %u, name level %u", max_level[0], max_level[1]);
    if (host_device_calls != 0)
        FAIL("RAM volume reached the block device");
    if (fs_host_live_slab_objects != 0)
        FAIL("%ld transaction records leaked", fs_host_live_slab_objects);
    printf("fs fuzz: %llu operations, peak levels obj %u name %u, checks clean\n",
           (unsigned long long)ops, max_level[0], max_level[1]);
    return 0;
}

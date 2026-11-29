/* Host test of the filesystem's reader/writer protocol (runtime/fs.inc).
 *
 * Links the fs host build (tests/fs_host.h) on the real executor with
 * FS_WORKERS worker threads and a block device double.
 *   1. Readers against a writer.  READERS threads, each with its own FS_OP,
 *      repeatedly read stable objects (whole and random ranges, compared
 *      byte for byte), read churn objects whole (each committed version is
 *      self-describing: a header names its version and length and the rest
 *      is a pattern of both, so a read mixing two generations fails), and
 *      run fs_find, fs_stat, fs_scan_names, fs_space, fs_snapshot_list and
 *      fs_check (which must pass on every pinned root set).  Meanwhile the
 *      writer replaces churn objects, creates objects, writes partial units
 *      into them and deletes them, takes and deletes snapshots and collects garbage.
 *      After every collection the test poisons each block the published
 *      bitmap no longer allocates (0xDB bytes, a poisoned bit); a device
 *      write clears the bit, and a device read of a poisoned block is a
 *      violation: some reader reached a block freed while it could still
 *      be pinned.
 *   2. Serial against parallel.  One deterministic workload (multi-unit
 *      raw and compressible writes, partial-unit edits, replacement,
 *      truncation, reads) runs once with every unit graph serial on its
 *      caller (sched_started() = 0, the boot-context path) and once on the
 *      executor; the device images and every read must be identical.
 */
#define _POSIX_C_SOURCE 200112L
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fs_host.h"
#include "host_exec.h"

#define FS_WORKERS 4
#define READERS 3
#define VOLUME_BLOCKS 8192u
#define STABLE 5
#define CHURN 4
#define CHURN_MAX (3u * FS_UNIT + 5000u)
#define WRITER_ROUNDS 600
#define COLL 1u

#define FAIL(...) do { fprintf(stderr, "fs-concurrency: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint8_t *device;
static _Atomic uint8_t poisoned[VOLUME_BLOCKS];
static _Atomic int violation;
static _Atomic uint64_t violation_block;
static _Atomic int stop;
static _Atomic uint64_t reads_done, checks_done;

static uint64_t stable_id[STABLE], churn_id[CHURN];
static uint32_t stable_len[STABLE] = {300, 70000, 200000, 1u << 20, FS_UNIT};
static uint8_t *stable_data[STABLE];

static uint64_t mix(uint64_t x) {
    x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull;
    return x ^ (x >> 33);
}

/* Half of the content is compressible text, half incompressible, so both
 * representations (and both node paths) occur. */
static void fill(uint8_t *p, uint32_t len, uint64_t seed) {
    for (uint32_t i = 0; i < len; i++) {
        uint64_t unit = i / FS_UNIT;
        if ((unit + seed) & 1)
            p[i] = (uint8_t)mix(seed * 1315423911u + i);
        else
            p[i] = (uint8_t)("unit graph text "[i % 16] + (seed & 3));
    }
}

/* Churn version layout: u64 version, u32 length, u32 object, then fill(). */
static uint32_t churn_len(uint32_t obj, uint32_t version) {
    return 16u + (uint32_t)(mix(obj * 977u + version) % (CHURN_MAX - 16u));
}

static void churn_content(uint8_t *p, uint32_t obj, uint32_t version) {
    uint32_t len = churn_len(obj, version);
    uint64_t v = version;
    memcpy(p, &v, 8);
    memcpy(p + 8, &len, 4);
    memcpy(p + 12, &obj, 4);
    fill(p + 16, len - 16, (uint64_t)obj << 32 | version);
}

static void io_hook(int is_write, uint64_t block, uint64_t count) {
    for (uint64_t b = block; b < block + count && b < VOLUME_BLOCKS; b++) {
        if (is_write) {
            atomic_store(&poisoned[b], 0);
        } else if (atomic_load(&poisoned[b])) {
            atomic_store(&violation_block, b);
            atomic_store(&violation, 1);
        }
    }
}

/* After a collection: every block the published bitmap leaves free is
 * poisoned on the device. */
static void poison_free_blocks(void) {
    const uint8_t *bitmap = device + fs_host_root(RS_BITMAP) * FS_BLOCK;
    for (uint64_t b = 3; b < VOLUME_BLOCKS; b++)
        if (!(bitmap[b / 8] & (1u << (b % 8))) && !atomic_load(&poisoned[b])) {
            memset(device + b * FS_BLOCK, 0xDB, FS_BLOCK);
            atomic_store(&poisoned[b], 1);
        }
}

static int count_name(const uint8_t *key, const uint8_t *value, void *arg) {
    (void)key; (void)value;
    ++*(uint32_t *)arg;
    return 0;
}

struct reader { fs_op *op; uint64_t seed; uint8_t *buf, *want; int index; };

static void *reader_main(void *p) {
    struct reader *r = p;
    host_cpu_bind_thread();
    uint64_t x = r->seed;
    uint32_t round = 0;
    while (!atomic_load(&stop)) {
        x = mix(x + 1);
        uint32_t k = (uint32_t)(x % (STABLE + CHURN));
        if (k < STABLE) {
            uint32_t len = stable_len[k];
            uint32_t off = (uint32_t)(mix(x) % len), n = (uint32_t)(mix(x + 7) % (len - off)) + 1;
            if (round & 1) { off = 0; n = len; }
            int got = fsh_read(r->op, stable_id[k], off, r->buf, n);
            if (got != (int)n || memcmp(r->buf, stable_data[k] + off, n))
                FAIL("reader %d: stable object %u [%u, +%u) read %d (stage %#x)", r->index, k,
                     off, n, got, fs_host_op_error(r->op));
        } else {
            uint32_t c = k - STABLE;
            int got = fsh_read(r->op, churn_id[c], 0, r->buf, CHURN_MAX);
            if (got < 16)
                FAIL("reader %d: churn object %u read %d (stage %#x)", r->index, c, got,
                     fs_host_op_error(r->op));
            uint64_t version;
            uint32_t len, obj;
            memcpy(&version, r->buf, 8);
            memcpy(&len, r->buf + 8, 4);
            memcpy(&obj, r->buf + 12, 4);
            if (obj != c || len != (uint32_t)got || len != churn_len(c, (uint32_t)version))
                FAIL("reader %d: churn object %u: header %u/%u/v%llu, read %d", r->index, c, obj,
                     len, (unsigned long long)version, got);
            churn_content(r->want, c, (uint32_t)version);
            if (memcmp(r->buf, r->want, len))
                FAIL("reader %d: churn object %u version %llu mixes generations", r->index, c,
                     (unsigned long long)version);
        }
        if (fs_find(COLL, "stable0", 7) != stable_id[0])
            FAIL("reader %d: fs_find lost a stable name", r->index);
        uint64_t slen;
        if (fs_stat(stable_id[1], &slen, NULL, NULL) != 0 || slen != stable_len[1])
            FAIL("reader %d: fs_stat", r->index);
        if ((round & 15) == 0) {
            uint32_t names = 0;
            if (fs_scan_names(count_name, &names, NULL, 1) != 0 || names < STABLE + CHURN)
                FAIL("reader %d: fs_scan_names saw %u names", r->index, names);
            if (fs_space() < 0)
                FAIL("reader %d: fs_space", r->index);
            uint8_t snaps[16 * 48];
            if (fs_snapshot_list(snaps, 16) < 0)
                FAIL("reader %d: fs_snapshot_list", r->index);
        }
        if (r->index == 0 && (round & 31) == 0) {
            if (fsh_check(r->op) != 0)
                FAIL("reader %d: fs_check rejected a pinned root set (stage %#x)", r->index,
                     fs_host_op_error(r->op));
            atomic_fetch_add(&checks_done, 1);
        }
        atomic_fetch_add(&reads_done, 1);
        round++;
    }
    return NULL;
}

static uint64_t create(fs_op *op, const char *name) {
    uint64_t id = 0;
    if (fsh_create(op, COLL, name, (uint32_t)strlen(name), 1, &id) != 0 || !id)
        FAIL("fs_create %s", name);
    return id;
}

static void concurrent_phase(void) {
    device = calloc(VOLUME_BLOCKS, FS_BLOCK);
    if (!device)
        FAIL("no device memory");
    fs_host_attach_device(device, VOLUME_BLOCKS);
    fs_op *op = fs_host_op_alloc();
    if (fsh_init(op, FS_WORKERS) != 0)
        FAIL("fs_init could not provision the device");
    fs_host_io_hook = io_hook;

    char name[16];
    for (int i = 0; i < STABLE; i++) {
        stable_data[i] = malloc(stable_len[i]);
        fill(stable_data[i], stable_len[i], 1000u + (uint64_t)i);
        snprintf(name, sizeof name, "stable%d", i);
        stable_id[i] = create(op, name);
        if (fsh_write(op, stable_id[i], 0, stable_data[i], stable_len[i]) != (int)stable_len[i])
            FAIL("stable write %d", i);
    }
    uint8_t *version = malloc(CHURN_MAX);
    uint32_t versions[CHURN] = {0};
    for (int c = 0; c < CHURN; c++) {
        snprintf(name, sizeof name, "churn%d", c);
        churn_id[c] = create(op, name);
        churn_content(version, (uint32_t)c, 0);
        if (fsh_replace(op, churn_id[c], version, churn_len((uint32_t)c, 0)) < 0)
            FAIL("churn create %d", c);
    }

    struct reader readers[READERS];
    pthread_t threads[READERS];
    for (int i = 0; i < READERS; i++) {
        readers[i] = (struct reader){fs_host_op_alloc(), 0x1234567ull * (uint64_t)(i + 1),
                                     malloc(1u << 20), malloc(CHURN_MAX), i};
        if (pthread_create(&threads[i], NULL, reader_main, &readers[i]) != 0)
            FAIL("pthread_create");
    }

    uint32_t snapshots = 0, collections = 0, temps = 0;
    for (int round = 0; round < WRITER_ROUNDS && !atomic_load(&violation); round++) {
        uint32_t c = (uint32_t)round % CHURN;
        versions[c]++;
        churn_content(version, c, versions[c]);
        uint32_t len = churn_len(c, versions[c]);
        if (fsh_replace(op, churn_id[c], version, len) != (int)len)
            FAIL("replace churn %u", c);
        if (round % 4 == 1) {
            snprintf(name, sizeof name, "temp%u", temps++);
            uint64_t id = create(op, name);
            if (fsh_write(op, id, 12345, version, 40000) != 40000)
                FAIL("temp write");
            if (fsh_write(op, id, 12345 + 39000, version + 100, 3000) != 3000)
                FAIL("temp partial write");
            if (fsh_delete_name(op, COLL, name, (uint32_t)strlen(name)) != 0)
                FAIL("temp delete");
        }
        if (round % 5 == 2) {
            if (fsh_snapshot(op) != 0)
                FAIL("fs_snapshot");
            snapshots++;
            uint8_t list[16 * 48];
            if (fs_snapshot_list(list, 16) >= 3 && fsh_snapshot_delete(op, 0) != 0)
                FAIL("fs_snapshot_delete");
        }
        if (round % 6 == 5) {
            if (fsh_gc(op) != 0)
                FAIL("fs_gc");
            poison_free_blocks();
            collections++;
        }
    }
    atomic_store(&stop, 1);
    for (int i = 0; i < READERS; i++)
        pthread_join(threads[i], NULL);
    if (atomic_load(&violation))
        FAIL("a reader read freed block %llu", (unsigned long long)atomic_load(&violation_block));
    if (fsh_check(op) != 0)
        FAIL("final fs_check (stage %#x)", fs_host_op_error(op));
    if (fs_host_pinned_slot() >= 0)
        FAIL("a cache slot is still borrowed");
    if (atomic_load(&checks_done) == 0)
        FAIL("no concurrent fs_check ran");
    printf("readers: %llu reads, %llu checks during %d writer rounds (%u snapshots, %u "
           "collections, %u temporaries)\n",
           (unsigned long long)atomic_load(&reads_done), (unsigned long long)atomic_load(&checks_done),
           WRITER_ROUNDS, snapshots, collections, temps);
    fs_host_io_hook = NULL;
    fs_host_attach_device(NULL, 0);
}

/* ------------------------------------------------- serial vs parallel --- */
#define DET_BLOCKS 4096u
#define DET_OBJECTS 6
#define DET_LEN (5u * FS_UNIT + 777u)

static uint8_t *det_run(int parallel, uint8_t *reads) {
    uint8_t *dev = calloc(DET_BLOCKS, FS_BLOCK);
    if (!dev)
        FAIL("no device memory");
    host_exec_sched_started = parallel;
    fs_host_attach_device(dev, DET_BLOCKS);
    fs_op *op = fs_host_op_alloc();
    if (fsh_init(op, FS_WORKERS) != 0)
        FAIL("fs_init (parallel %d)", parallel);
    uint8_t *buf = malloc(DET_LEN);
    for (int i = 0; i < DET_OBJECTS; i++) {
        char name[16];
        snprintf(name, sizeof name, "det%d", i);
        uint64_t id = create(op, name);
        fill(buf, DET_LEN, 77u + (uint64_t)i);
        if (fsh_write(op, id, 0, buf, DET_LEN) != (int)DET_LEN)
            FAIL("det write %d", i);
        fill(buf, 9000, 500u + (uint64_t)i);
        if (fsh_write(op, id, FS_UNIT - 4000, buf, 9000) != 9000)
            FAIL("det partial write %d", i);
        if (i & 1) {
            if (fsh_replace(op, id, buf, 3u * FS_UNIT / 2u) != (int)(3u * FS_UNIT / 2u))
                FAIL("det replace %d", i);
        } else if (fsh_truncate(op, id, 2u * FS_UNIT + 1234u) != 0) {
            FAIL("det truncate %d", i);
        }
        if (fsh_read(op, id, 0, reads + (size_t)i * DET_LEN, DET_LEN) < 0)
            FAIL("det read %d", i);
        if (fsh_read(op, id, 1000, reads + (size_t)i * DET_LEN + 2000, 70000) < 0)
            FAIL("det partial read %d", i);
    }
    if (fsh_snapshot(op) != 0 || fsh_gc(op) != 0 || fsh_check(op) != 0)
        FAIL("det snapshot/gc/check");
    if (fs_sync() != 0)
        FAIL("det sync");
    fs_host_attach_device(NULL, 0);
    free(buf);
    free(op);
    host_exec_sched_started = 1;
    return dev;
}

static void determinism_phase(void) {
    uint8_t *serial_reads = calloc(DET_OBJECTS, DET_LEN), *parallel_reads = calloc(DET_OBJECTS, DET_LEN);
    uint8_t *serial = det_run(0, serial_reads);
    uint8_t *parallel = det_run(1, parallel_reads);
    if (memcmp(serial_reads, parallel_reads, (size_t)DET_OBJECTS * DET_LEN))
        FAIL("serial and parallel reads differ");
    for (uint64_t b = 0; b < DET_BLOCKS; b++)
        if (memcmp(serial + b * FS_BLOCK, parallel + b * FS_BLOCK, FS_BLOCK))
            FAIL("serial and parallel device images differ at block %llu", (unsigned long long)b);
    printf("serial and parallel unit graphs: identical %u-block images and reads\n", DET_BLOCKS);
}

int main(void) {
    fs_host_start(FS_WORKERS);
    determinism_phase();
    concurrent_phase();
    printf("fs concurrency: PASS\n");
    return 0;
}

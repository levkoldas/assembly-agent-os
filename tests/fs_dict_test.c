/* Host test of filesystem dictionary objects (runtime/fs.asm, BOOT_DIAGNOSTICS
 * build on its RAM volume).
 *
 * A FastCover dictionary trained by lib/compression/zstd_dict.asm on related
 * records is stored as an object and sealed.  Objects bound to it store
 * units of held-out records; for every unit the filesystem must pick the
 * representation with the fewest pages (raw, plain frame, dictionary frame,
 * ties without the dictionary), computed independently here with the same
 * encoders, and at least one size must pick the dictionary frame.  Then:
 * byte-exact reads (also after a remount empties the prepared-dictionary
 * cache), fs_check, sealed-object immutability, invalid seals and binds,
 * deletion refused while a binding or an extent references the dictionary,
 * a snapshot that keeps the dictionary its extents need after both objects
 * are deleted live, and checker rejection of an extent naming a
 * non-dictionary object. */
#define _POSIX_C_SOURCE 200112L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fs_host.h"

/* Executor threads the filesystem's unit graphs run on. */
#define FS_WORKERS 4
static fs_op *op;

/* lib/compression/zstd_dict.inc request layout. */
#define ZDT_SAMPLES 0
#define ZDT_SIZES 8
#define ZDT_COUNT 16
#define ZDT_DICT_ID 20
#define ZDT_OUT 24
#define ZDT_OUT_CAP 32
#define ZDT_WORK 40
#define ZDT_WORK_CAP 48
#define ZDT_D 56
#define ZDT_K 60
#define ZDT_F 64
#define ZDT_CONTENT_CAP 68
#define ZDT_OUT_LEN 72
#define ZDT_SIZE 88
#define ZDT_WORK_BYTES 2175656u
#define ZDT_HEADER_MAX 320u
#define CONTENT_CAP 32768u
#define ZSTD_CWORK_SIZE 1307352u
#define ZSTD_DICT_SIZE 13840u
#define ZSTD_ERR_CAP 2

int zstd_dict_train(void *request);
int zstd_dict_load(void *record, const void *bytes, uint64_t len);
int zstd_compress(const void *src, uint64_t len, void *dst, uint64_t cap, uint64_t *out_len, void *work);
int zstd_compress_dict(const void *src, uint64_t len, void *dst, uint64_t cap, uint64_t *out_len,
                       void *work, const void *dict);

#define VOLUME_BLOCKS 1024u
#define COLLECTION 2u
#define TRAIN_RECORDS 1500u
#define UNIT_SIZES 8u

#define FAIL(...) do { fprintf(stderr, "fs-dict: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint64_t rng;
static uint64_t next_random(void) {
    rng ^= rng >> 12;
    rng ^= rng << 25;
    rng ^= rng >> 27;
    return rng * 0x2545f4914f6cdd1dull;
}

static const char *const users[] = {"alice", "bob", "carol", "dave", "erin", "frank", "grace", "heidi"};
static const char *const actions[] = {"open-document", "save-document", "render-frame", "sync-volume",
                                      "play-audio", "decode-image", "resolve-name", "commit-edit"};

static size_t record(char *out, size_t cap) {
    uint64_t r = next_random();
    return (size_t)snprintf(out, cap,
        "{\"event\":\"%s\",\"user\":\"%s\",\"session\":%llu,\"latency_us\":%llu,"
        "\"status\":\"%s\",\"device\":\"virtio-%s\",\"bytes\":%llu,\"tags\":[\"%s\",\"%s\"],\"trace\":\"%016llx\"}\n",
        actions[r & 7], users[(r >> 3) & 7], (unsigned long long)((r >> 6) & 0xffff),
        (unsigned long long)((r >> 22) & 0x3ff), (r >> 32) & 1 ? "ok" : "retry",
        (r >> 33) & 1 ? "blk" : "net", (unsigned long long)((r >> 34) & 0xfffff),
        users[(r >> 54) & 7], actions[(r >> 57) & 7], (unsigned long long)next_random());
}

static uint8_t *corpus(uint64_t seed, size_t bytes, uint32_t *sizes, uint32_t *count) {
    uint8_t *buf = malloc(bytes + 512);
    size_t used = 0;
    uint32_t n = 0;
    rng = seed;
    if (!buf)
        FAIL("out of memory");
    while (used < bytes) {
        size_t len = record((char *)buf + used, 512);
        if (sizes)
            sizes[n] = (uint32_t)len;
        used += len;
        n++;
    }
    if (count)
        *count = n;
    return buf;
}

static uint32_t pages_of(uint64_t bytes) { return (uint32_t)((bytes + FS_BLOCK - 1) / FS_BLOCK); }

/* Expected representation: fewest pages, ties keep the form without a
 * dictionary, each frame capped one page below the best so far. */
static int expected_repr(const uint8_t *data, uint32_t len, const void *prepared, void *work,
                         uint8_t *scratch) {
    uint32_t best = pages_of(len);
    int repr = REPR_RAW;
    uint64_t out = 0;
    if (best <= 1)
        return repr;
    int rc = zstd_compress(data, len, scratch, (uint64_t)(best - 1) * FS_BLOCK, &out, work);
    if (rc == 0) {
        best = pages_of(out);
        repr = REPR_ZSTD;
    } else if (rc != ZSTD_ERR_CAP) {
        FAIL("zstd_compress failed: %d", rc);
    }
    if (best <= 1)
        return repr;
    rc = zstd_compress_dict(data, len, scratch, (uint64_t)(best - 1) * FS_BLOCK, &out, work, prepared);
    if (rc == 0)
        repr = REPR_ZSTD_DICT;
    else if (rc != ZSTD_ERR_CAP)
        FAIL("zstd_compress_dict failed: %d", rc);
    return repr;
}

static uint64_t create(const char *name) {
    uint64_t id = 0;
    if (fsh_create(op, COLLECTION, name, (uint32_t)strlen(name), 7, &id) != 0 || !id)
        FAIL("create %s failed", name);
    return id;
}

static void expect_read(uint64_t id, const uint8_t *want, uint32_t len, const char *when) {
    uint8_t *got = malloc(len);
    if (!got)
        FAIL("out of memory");
    if (fsh_read(op, id, 0, got, len) != (int)len || memcmp(got, want, len))
        FAIL("object %llu reads back wrong %s", (unsigned long long)id, when);
    free(got);
}

int main(void) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    if (fsh_self_test(op) != 0)
        FAIL("fs_self_test failed: code %#x", fs_test_code);
    if (fsh_test_mount_ram(op, VOLUME_BLOCKS) != 0)
        FAIL("fs_test_mount_ram failed");

    /* Train on one population, store units of another. */
    static uint32_t sizes[TRAIN_RECORDS * 2];
    uint32_t count;
    uint8_t *samples = corpus(0x5eed0001, 400000, sizes, &count);
    uint8_t request[ZDT_SIZE] = {0};
    uint8_t *dict = malloc(ZDT_HEADER_MAX + CONTENT_CAP);
    void *work = malloc(ZDT_WORK_BYTES);
    if (!dict || !work || count > TRAIN_RECORDS * 2)
        FAIL("out of memory");
    uint64_t v64;
    uint32_t v32;
#define SET64(off, v) (v64 = (uint64_t)(v), memcpy(request + (off), &v64, 8))
#define SET32(off, v) (v32 = (uint32_t)(v), memcpy(request + (off), &v32, 4))
    SET64(ZDT_SAMPLES, (uintptr_t)samples);
    SET64(ZDT_SIZES, (uintptr_t)sizes);
    SET32(ZDT_COUNT, count);
    SET32(ZDT_DICT_ID, 0x10203040u);
    SET64(ZDT_OUT, (uintptr_t)dict);
    SET64(ZDT_OUT_CAP, ZDT_HEADER_MAX + CONTENT_CAP);
    SET64(ZDT_WORK, (uintptr_t)work);
    SET64(ZDT_WORK_CAP, ZDT_WORK_BYTES);
    SET32(ZDT_D, 8);
    SET32(ZDT_K, 1024);
    SET32(ZDT_F, 17);
    SET32(ZDT_CONTENT_CAP, CONTENT_CAP);
    if (zstd_dict_train(request) != 0)
        FAIL("zstd_dict_train failed");
    uint64_t dict_len;
    memcpy(&dict_len, request + ZDT_OUT_LEN, 8);
    static uint8_t prepared[ZSTD_DICT_SIZE] __attribute__((aligned(8)));
    if (zstd_dict_load(prepared, dict, dict_len) != 0)
        FAIL("trained dictionary does not load");

    /* A dictionary object, sealed; junk cannot be sealed. */
    uint64_t d = create("dict");
    if (fsh_write(op, d, 0, dict, (uint32_t)dict_len) != (int)dict_len)
        FAIL("dictionary write failed");
    uint64_t junk = create("junk");
    if (fsh_write(op, junk, 0, samples, 4096) != 4096)
        FAIL("junk write failed");
    if (fsh_dict_seal(op, junk) == 0)
        FAIL("sealed a non-dictionary");
    if (fsh_dict_bind(op, junk, junk) == 0)
        FAIL("bound an unsealed dictionary");
    if (fsh_dict_seal(op, d) != 0)
        FAIL("seal failed");
    if (fsh_dict_seal(op, d) == 0)
        FAIL("sealed twice");
    if (fsh_write(op, d, 0, "x", 1) != -1 || fsh_truncate(op, d, 1) != -1 || fsh_replace(op, d, "x", 1) != -1)
        FAIL("sealed dictionary is mutable");
    if (fsh_dict_bind(op, d, d) == 0)
        FAIL("bound a dictionary to itself");
    expect_read(d, dict, (uint32_t)dict_len, "after seal");

    /* Bound objects store units of held-out records. */
    uint8_t *held = corpus(0xfeed0002, FS_UNIT, NULL, NULL);
    uint8_t *scratch = malloc(FS_UNIT + 64);
    void *cwork = malloc(ZSTD_CWORK_SIZE);
    if (!scratch || !cwork)
        FAIL("out of memory");
    /* Unit lengths: the first half are lengths where the dictionary frame
     * needs fewer pages than the plain one (found by sweeping in 512-byte
     * steps with the codec itself), the rest are spread over the unit. */
    uint64_t ids[UNIT_SIZES];
    uint32_t lens[UNIT_SIZES];
    unsigned found = 0;
    for (uint32_t len = 512; len <= FS_UNIT && found < UNIT_SIZES / 2; len += 512)
        if (expected_repr(held, len, prepared, cwork, scratch) == REPR_ZSTD_DICT)
            lens[found++] = len;
    for (unsigned i = found; i < UNIT_SIZES; i++)
        lens[i] = 1000u + i * 8000u;
    int dict_units = 0;
    for (unsigned i = 0; i < UNIT_SIZES; i++) {
        char name[16];
        snprintf(name, sizeof name, "u%u", i);
        ids[i] = create(name);
        if (fsh_dict_bind(op, ids[i], d) != 0)
            FAIL("bind failed");
        if (fsh_write(op, ids[i], 0, held, lens[i]) != (int)lens[i])
            FAIL("bound write of %u bytes failed", lens[i]);
        uint8_t *xv = fs_host_find_value(fs_host_root(RS_EXT), ids[i], 0);
        if (!xv)
            FAIL("no extent for %u bytes", lens[i]);
        uint32_t repr;
        uint64_t xdict;
        memcpy(&repr, xv + XV_REPR, 4);
        memcpy(&xdict, xv + XV_DICT, 8);
        int want = expected_repr(held, lens[i], prepared, cwork, scratch);
        if ((int)repr != want)
            FAIL("%u bytes stored as %u, expected %d", lens[i], repr, want);
        if (xdict != (repr == REPR_ZSTD_DICT ? d : 0))
            FAIL("extent dictionary field %llu", (unsigned long long)xdict);
        dict_units += repr == REPR_ZSTD_DICT;
        expect_read(ids[i], held, lens[i], "after store");
    }
    if (!dict_units)
        FAIL("the dictionary never beat the plain frame");
    if (fsh_check(op) != 0)
        FAIL("fs_check failed: stage %#x", fs_host_op_error(op));
    if (fsh_mount(op) != 0)
        FAIL("remount failed");
    for (unsigned i = 0; i < UNIT_SIZES; i++)
        expect_read(ids[i], held, lens[i], "after remount");

    /* References keep the dictionary. */
    if (fsh_delete_name(op, COLLECTION, "dict", 4) == 0)
        FAIL("deleted a bound dictionary");
    for (unsigned i = 0; i < UNIT_SIZES; i++)
        if (fsh_dict_bind(op, ids[i], 0) != 0)
            FAIL("unbind failed");
    if (fsh_delete_name(op, COLLECTION, "dict", 4) == 0)
        FAIL("deleted a dictionary its extents use");

    /* A snapshot keeps its own dictionary after both go live. */
    if (fsh_snapshot(op) != 0)
        FAIL("snapshot failed");
    for (unsigned i = 0; i < UNIT_SIZES; i++) {
        char name[16];
        snprintf(name, sizeof name, "u%u", i);
        if (fsh_delete_name(op, COLLECTION, name, (uint32_t)strlen(name)) != 0)
            FAIL("delete %s failed", name);
    }
    if (fsh_delete_name(op, COLLECTION, "dict", 4) != 0)
        FAIL("unreferenced dictionary not deletable");
    if (fsh_check(op) != 0)
        FAIL("fs_check with a snapshot-only dictionary failed: stage %#x", fs_host_op_error(op));
    if (fsh_restore(op, 0) != 0 || fsh_mount(op) != 0)
        FAIL("restore failed");
    for (unsigned i = 0; i < UNIT_SIZES; i++)
        expect_read(ids[i], held, lens[i], "after restore");

    /* The checker rejects an extent naming a non-dictionary object. */
    for (unsigned i = 0; i < UNIT_SIZES; i++) {
        uint8_t *xv = fs_host_find_value(fs_host_root(RS_EXT), ids[i], 0);
        uint32_t repr;
        memcpy(&repr, xv + XV_REPR, 4);
        if (repr != REPR_ZSTD_DICT)
            continue;
        uint8_t *leaf = fs_host_fixture + ((size_t)(xv - fs_host_fixture) & ~(size_t)(FS_BLOCK - 1));
        uint8_t saved[FS_BLOCK];
        memcpy(saved, leaf, FS_BLOCK);
        memcpy(xv + XV_DICT, &junk, 8);
        fs_host_reseal(leaf);
        if (fsh_mount(op) != 0)
            FAIL("remount failed");
        fs_host_op_clear_error(op);
        if (fsh_check(op) == 0 || fs_host_op_error(op) != FS_ERR_DICT)
            FAIL("checker: extent naming a non-dictionary not rejected as a dictionary failure"
                 " (stage %#x)", fs_host_op_error(op));
        fs_host_op_clear_error(op);
        if (fsh_read(op, ids[i], 0, scratch, 16) != -1 || fs_host_op_error(op) != FS_ERR_DICT)
            FAIL("read: extent naming a non-dictionary not rejected as a dictionary failure"
                 " (stage %#x)", fs_host_op_error(op));
        memcpy(leaf, saved, FS_BLOCK);
        if (fsh_mount(op) != 0 || fsh_check(op) != 0)
            FAIL("restored volume does not check clean");
        break;
    }
    if (host_device_calls != 0)
        FAIL("RAM volume reached the block device");
    if (fs_host_live_slab_objects != 0)
        FAIL("%ld transaction records leaked", fs_host_live_slab_objects);
    printf("fs dict: %u-byte dictionary, %d of %u units dictionary-encoded\n",
           (unsigned)dict_len, dict_units, UNIT_SIZES);
    return 0;
}

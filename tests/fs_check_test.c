/* Host check of the filesystem garbage collector and checker.
 *
 * Links the BOOT_DIAGNOSTICS build of runtime/fs.asm, whose fs_copy_bytes
 * counts every byte a memory copy of unit payload or of a cached page moves:
 *   1. a tree insert (copy-on-write) is counted in whole pages, so the
 *      counter observes page copies;
 *   2. fs_check and fs_gc over an unchanged tree, with a retained snapshot,
 *      copy no byte (every tree page, the anchor and the allocation bitmap
 *      are borrowed in place) and leave no cache slot pinned;
 *   3. each extent corruption is rejected by exactly the check that owns it,
 *      named by fs_host_op_error(op): a stored-payload CRC mismatch, a stored length
 *      beyond the run, a logical length beyond a unit, a dictionary named by
 *      a non-dictionary extent, a dictionary extent naming a non-dictionary
 *      object, a decoded CRC mismatch and an unallocated payload page.  The
 *      read path shares the owner of every non-allocation check, so fs_read
 *      of the unit fails with the same stage; the allocation check belongs
 *      to the checker alone and the read succeeds.  Every rejection leaves
 *      no page pinned, and the restored volume checks clean. */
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
#define FILE_LEN (2u * FS_UNIT)

#define FAIL(...) do { fprintf(stderr, "fs-check: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint8_t data[FILE_LEN], text[FILE_LEN], got[FS_UNIT];
static uint8_t saved[VOLUME_BLOCKS * FS_BLOCK];
static uint64_t raw_id, packed_id;

static uint64_t create(const char *name, const uint8_t *bytes) {
    uint64_t id = 0;
    if (fsh_create(op, 1, name, (uint32_t)strlen(name), 1, &id) != 0 || !id)
        FAIL("fs_create %s failed", name);
    if (fsh_write(op, id, 0, bytes, FILE_LEN) != (int)FILE_LEN)
        FAIL("fs_write %s failed", name);
    return id;
}

static void expect_no_pins(const char *after) {
    int s = fs_host_pinned_slot();
    if (s >= 0)
        FAIL("cache slot %d still borrowed (%u) after %s", s, fs_cache_pins[s], after);
}

static uint8_t *extent(uint64_t id) {
    uint8_t *xv = fs_host_find_value(fs_host_root(RS_EXT), id, 0);
    if (!xv)
        FAIL("no extent for object %llu unit 0", (unsigned long long)id);
    return xv;
}

static uint8_t *leaf_of(uint8_t *xv) {
    return fs_host_fixture + ((size_t)(xv - fs_host_fixture) & ~(size_t)(FS_BLOCK - 1));
}

static uint32_t get32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t get64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static void put32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

/* Remount the corrupted volume, expect fs_check and (when read_fails) a
 * read of unit 0 of id to fail with stage want, then restore and recheck. */
static void expect_rejected(const char *what, uint64_t id, uint32_t want, int read_fails) {
    if (fsh_mount(op) != 0)
        FAIL("%s: remount failed", what);
    fs_host_op_clear_error(op);
    if (fsh_check(op) == 0)
        FAIL("%s: checker accepted the corruption", what);
    if (fs_host_op_error(op) != want)
        FAIL("%s: checker stage %#x, want %#x", what, fs_host_op_error(op), want);
    expect_no_pins(what);
    fs_host_op_clear_error(op);
    int n = fsh_read(op, id, 0, got, 16);
    if (read_fails) {
        if (n != -1 || fs_host_op_error(op) != want)
            FAIL("%s: read returned %d stage %#x, want -1 stage %#x", what, n, fs_host_op_error(op), want);
    } else if (n != 16 || fs_host_op_error(op) != 0) {
        FAIL("%s: read returned %d stage %#x, want 16 bytes", what, n, fs_host_op_error(op));
    }
    expect_no_pins(what);
    memcpy(fs_host_fixture, saved, sizeof saved);
    if (fsh_mount(op) != 0 || fsh_check(op) != 0)
        FAIL("%s: restored volume does not check clean", what);
    printf("%s: rejected at stage %#x\n", what, want);
}

int main(void) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    if (fsh_self_test(op) != 0)
        FAIL("fs_self_test failed: code %#x", fs_test_code);
    if (fsh_test_mount_ram(op, VOLUME_BLOCKS) != 0 || !fs_host_fixture)
        FAIL("fs_test_mount_ram failed");

    uint64_t x = 0x9e3779b97f4a7c15ull;
    for (uint32_t i = 0; i < FILE_LEN; i += 8) {
        x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
        uint64_t v = x * 0x2545f4914f6cdd1dull;
        memcpy(data + i, &v, 8);
    }
    for (uint32_t i = 0; i < FILE_LEN; i++)
        text[i] = (uint8_t)("garbage collector and checker "[i % 30] + (i / 4096) % 3);
    raw_id = create("raw", data);
    packed_id = create("packed", text);
    if (get32(extent(raw_id) + XV_REPR) != REPR_RAW)
        FAIL("incompressible unit is not stored raw");
    if (get32(extent(packed_id) + XV_REPR) != REPR_ZSTD)
        FAIL("compressible unit is not stored as a Zstandard frame");
    if (fsh_snapshot(op) != 0)
        FAIL("fs_snapshot failed");

    fs_copy_bytes = 0;
    uint64_t probe = 0;
    if (fsh_create(op, 1, "probe", 5, 1, &probe) != 0 || !probe)
        FAIL("fs_create probe failed");
    if (fs_copy_bytes == 0 || fs_copy_bytes % FS_BLOCK)
        FAIL("copy-on-write insert counted %llu bytes, want whole pages",
             (unsigned long long)fs_copy_bytes);
    printf("insert: %llu page bytes copied\n", (unsigned long long)fs_copy_bytes);

    fs_copy_bytes = 0;
    if (fsh_check(op) != 0)
        FAIL("fs_check failed: stage %#x", fs_host_op_error(op));
    if (fs_copy_bytes != 0)
        FAIL("fs_check copied %llu bytes", (unsigned long long)fs_copy_bytes);
    expect_no_pins("fs_check");
    if (fsh_gc(op) != 0)
        FAIL("fs_gc failed");
    if (fs_copy_bytes != 0)
        FAIL("fs_gc copied %llu bytes", (unsigned long long)fs_copy_bytes);
    expect_no_pins("fs_gc");
    if (fsh_check(op) != 0 || fs_copy_bytes != 0)
        FAIL("fs_check after fs_gc failed or copied");
    printf("fs_check, fs_gc: 0 bytes copied, no page pinned\n");

    memcpy(saved, fs_host_fixture, sizeof saved);
    uint8_t *xv, *leaf;

    xv = extent(raw_id);
    fs_host_page(get64(xv + XV_PHYS))[5] ^= 1;
    expect_rejected("stored CRC", raw_id, FS_ERR_STORED_CRC, 1);

    xv = extent(raw_id);
    leaf = leaf_of(xv);
    put32(xv + XV_STORED, get32(xv + XV_PAGES) * FS_BLOCK + 1);
    fs_host_reseal(leaf);
    expect_rejected("stored length", raw_id, FS_ERR_RECORD, 1);

    xv = extent(raw_id);
    leaf = leaf_of(xv);
    put32(xv + XV_LOGICAL, FS_UNIT + 1);
    fs_host_reseal(leaf);
    expect_rejected("logical length", raw_id, FS_ERR_RECORD, 1);

    xv = extent(raw_id);
    leaf = leaf_of(xv);
    put64(xv + XV_DICT, packed_id);
    fs_host_reseal(leaf);
    expect_rejected("dictionary on a plain extent", raw_id, FS_ERR_RECORD, 1);

    xv = extent(packed_id);
    leaf = leaf_of(xv);
    put32(xv + XV_REPR, REPR_ZSTD_DICT);
    put64(xv + XV_DICT, raw_id);
    fs_host_reseal(leaf);
    expect_rejected("non-dictionary reference", packed_id, FS_ERR_DICT, 1);

    xv = extent(packed_id);
    leaf = leaf_of(xv);
    put32(xv + XV_DECODED_CRC, get32(xv + XV_DECODED_CRC) ^ 1);
    fs_host_reseal(leaf);
    expect_rejected("decoded CRC", packed_id, FS_ERR_DECODE, 1);

    xv = extent(raw_id);
    uint64_t phys = get64(xv + XV_PHYS);
    fs_host_page(fs_host_root(RS_BITMAP))[phys / 8] &= (uint8_t)~(1u << (phys % 8));
    expect_rejected("unallocated payload page", raw_id, FS_ERR_ALLOC, 0);

    if (fs_host_live_slab_objects != 0)
        FAIL("%ld transaction records leaked", fs_host_live_slab_objects);
    return 0;
}

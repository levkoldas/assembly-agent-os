/* Host check of the filesystem read path's data movement.
 *
 * Links the BOOT_DIAGNOSTICS build of runtime/fs.asm, whose fs_copy_bytes
 * counts every byte a memory copy of unit payload or of a cached page
 * moves (fs_count_copy):
 *   1. a 1 MiB read of incompressible (raw) data moves exactly 1 MiB: one
 *      copy from the verified stored payload into the caller's buffer;
 *   2. a 1 MiB read of compressible data whose request covers whole units
 *      moves 0 bytes: each unit decodes straight into the caller's buffer;
 *   3. partial reads move exactly the bytes returned (raw: stored -> caller;
 *      compressed: one slice copy out of the decoded unit), including a read
 *      straddling a unit boundary.
 * Contents are compared with the written bytes in every case. */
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
#define FILE_LEN (1u << 20)

#define FAIL(...) do { fprintf(stderr, "fs-copy-count: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint8_t data[FILE_LEN], got[FILE_LEN];

static uint64_t create(const char *name, const uint8_t *bytes) {
    uint64_t id = 0;
    if (fsh_create(op, 1, name, (uint32_t)strlen(name), 1, &id) != 0 || !id)
        FAIL("fs_create %s failed", name);
    if (fsh_write(op, id, 0, bytes, FILE_LEN) != (int)FILE_LEN)
        FAIL("fs_write %s failed", name);
    return id;
}

static void expect_copies(const char *what, uint64_t id, uint64_t off, uint32_t len,
                          uint64_t copies) {
    memset(got, 0, len);
    fs_copy_bytes = 0;
    int n = fsh_read(op, id, off, got, len);
    if (n != (int)len)
        FAIL("%s: fs_read returned %d, want %u", what, n, len);
    if (memcmp(got, data + off, len))
        FAIL("%s: contents differ", what);
    if (fs_copy_bytes != copies)
        FAIL("%s: %llu bytes copied, want %llu", what, (unsigned long long)fs_copy_bytes,
             (unsigned long long)copies);
    printf("%s: %u bytes read, %llu copied\n", what, len, (unsigned long long)copies);
}

int main(void) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    if (fsh_self_test(op) != 0)
        FAIL("fs_self_test failed: code %#x", fs_test_code);
    if (fsh_test_mount_ram(op, VOLUME_BLOCKS) != 0)
        FAIL("fs_test_mount_ram failed");

    uint64_t x = 0x9e3779b97f4a7c15ull;
    for (uint32_t i = 0; i < FILE_LEN; i += 8) {
        x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
        uint64_t v = x * 0x2545f4914f6cdd1dull;
        memcpy(data + i, &v, 8);
    }
    uint64_t raw = create("raw", data);
    expect_copies("raw 1 MiB", raw, 0, FILE_LEN, FILE_LEN);
    expect_copies("raw straddle", raw, FS_UNIT - 100, 300, 300);

    static uint8_t text[FILE_LEN];
    for (uint32_t i = 0; i < FILE_LEN; i++)
        text[i] = (uint8_t)("filesystem read path "[i % 21] + (i / 4096) % 3);
    uint64_t packed = create("packed", text);
    memcpy(data, text, FILE_LEN);
    expect_copies("zstd 1 MiB", packed, 0, FILE_LEN, 0);
    expect_copies("zstd partial", packed, 100, 1000, 1000);
    expect_copies("zstd straddle", packed, 3 * FS_UNIT - 50, 100, 100);
    return 0;
}

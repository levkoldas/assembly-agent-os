/* Host check of a tools/disk_image volume, mounted the way the guest mounts
 * its disk.
 *
 *   disk_image_test <image> <size-MiB> [<name>=<host-file>]...
 *
 *   1. the image is exactly size-MiB, and block 0 is a volume header the
 *      guest accepts: magic, block size, block count min(size / 4096,
 *      FS_VOLUME_MAX_BLOCKS) and its CRC32C, recomputed here;
 *   2. fs_init on the image attached as the block device takes the volume
 *      header path and mounts a generation past the fresh format;
 *   3. every named document is found in collection 1 with type 1 and the
 *      exact length and bytes of its host file, and fs_check passes;
 *   4. mounting, reading and checking wrote no device byte (the image was
 *      neither reformatted nor altered);
 *   5. a copy whose header fails its CRC is refused by fs_init and left
 *      unchanged, not reformatted. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fs_host.h"

/* Executor threads the filesystem's unit graphs run on. */
#define FS_WORKERS 4
static fs_op *op;

#define MIB (1024u * 1024u)

#define FAIL(...) do { fprintf(stderr, "disk-image: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint8_t *load(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb");
    if (!f || fseek(f, 0, SEEK_END) != 0)
        FAIL("cannot open %s: %s", path, strerror(errno));
    long n = ftell(f);
    if (n < 0 || fseek(f, 0, SEEK_SET) != 0)
        FAIL("cannot size %s", path);
    uint8_t *buf = malloc(n ? (size_t)n : 1);
    if (!buf || fread(buf, 1, (size_t)n, f) != (size_t)n)
        FAIL("cannot read %s", path);
    fclose(f);
    *len = (size_t)n;
    return buf;
}

static uint32_t get32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

static void check_header(const uint8_t *h, uint64_t want_blocks) {
    if (get32(h) != FS_VOL_MAGIC)
        FAIL("block 0 magic %#x, want %#x", get32(h), FS_VOL_MAGIC);
    if (get32(h + FS_VOL_BLOCK_SIZE_O) != FS_BLOCK)
        FAIL("block size %u, want %u", get32(h + FS_VOL_BLOCK_SIZE_O), FS_BLOCK);
    if (get32(h + FS_VOL_BLOCKS_O) != want_blocks)
        FAIL("volume blocks %u, want %llu", get32(h + FS_VOL_BLOCKS_O),
             (unsigned long long)want_blocks);
    uint8_t page[FS_BLOCK];
    memcpy(page, h, FS_BLOCK);
    memset(page + FS_VOL_CRC_O, 0, 4);
    if (crc32c(page, FS_BLOCK) != get32(h + FS_VOL_CRC_O))
        FAIL("volume header CRC mismatch");
}

static void check_document(const char *spec) {
    const char *eq = strchr(spec, '=');
    if (!eq || eq == spec)
        FAIL("document '%s' is not <name>=<host-file>", spec);
    uint32_t name_len = (uint32_t)(eq - spec);
    size_t len;
    uint8_t *want = load(eq + 1, &len);
    uint64_t id = fs_find(1, spec, name_len);
    if (!id)
        FAIL("'%.*s' not found", (int)name_len, spec);
    uint64_t got_len, rev;
    uint32_t type;
    if (fs_stat(id, &got_len, &type, &rev) != 0)
        FAIL("fs_stat '%.*s' failed", (int)name_len, spec);
    if (got_len != len || type != 1)
        FAIL("'%.*s' length %llu type %u, want %zu type 1", (int)name_len, spec,
             (unsigned long long)got_len, type, len);
    uint8_t *got = malloc(len ? len : 1);
    if (!got)
        FAIL("out of memory");
    if (fsh_read(op, id, 0, got, (uint32_t)len) != (int)len || memcmp(got, want, len) != 0)
        FAIL("'%.*s' bytes differ from %s", (int)name_len, spec, eq + 1);
    free(got);
    free(want);
}

int main(int argc, char **argv) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    if (argc < 3)
        FAIL("usage: disk_image_test <image> <size-MiB> [<name>=<host-file>]...");
    size_t len;
    uint8_t *image = load(argv[1], &len);
    size_t want_len = (size_t)strtoull(argv[2], NULL, 10) * MIB;
    if (!want_len || len != want_len)
        FAIL("%s is %zu bytes, want %zu", argv[1], len, want_len);
    uint64_t blocks = len / FS_BLOCK;
    uint64_t want_blocks = blocks < FS_VOLUME_MAX_BLOCKS ? blocks : FS_VOLUME_MAX_BLOCKS;
    check_header(image, want_blocks);

    uint8_t *device = malloc(len);
    if (!device)
        FAIL("out of memory");
    memcpy(device, image, len);
    fs_host_attach_device(device, blocks);
    if (fsh_init(op, FS_WORKERS) != 0)
        FAIL("fs_init refused the image");
    if (fs_volume_blocks != want_blocks || fs_generation <= 1)
        FAIL("mounted %llu blocks generation %llu, want %llu blocks past generation 1",
             (unsigned long long)fs_volume_blocks, (unsigned long long)fs_generation,
             (unsigned long long)want_blocks);
    for (int i = 3; i < argc; i++)
        check_document(argv[i]);
    int bad = fsh_check(op);
    if (bad != 0)
        FAIL("fs_check failed: code %d stage %#x", bad, fs_host_op_error(op));
    if (memcmp(device, image, len) != 0)
        FAIL("mounting and reading the image wrote to it");

    /* Byte 16 is the header signature, which only the CRC covers. */
    device[16] ^= 0x01;
    if (fsh_init(op, FS_WORKERS) == 0)
        FAIL("fs_init accepted a header with a bad CRC");
    device[16] ^= 0x01;
    if (memcmp(device, image, len) != 0)
        FAIL("fs_init wrote to a refused image");
    fs_host_attach_device(NULL, 0);

    printf("disk image: %s mounts generation %llu, %d document(s) verified\n", argv[1],
           (unsigned long long)fs_generation, argc - 3);
    free(device);
    free(image);
    return 0;
}

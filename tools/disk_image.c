/* disk_image - host development tool: write a raw disk image that holds a
 * provisioned native filesystem volume with the named documents.
 *
 *   disk_image <out.img> <size-MiB> [<name>=<host-file>]...
 *
 * The image is produced by the guest's own filesystem code, not by a second
 * writer of the on-disk format: the BOOT_DIAGNOSTICS build of runtime/fs.asm
 * runs against the tests/fs_host.c block device double attached to a zeroed
 * size-MiB buffer.  fs_init takes the same blank-media path the guest takes on
 * first boot (every managed block zero -> fs_format of min(size / 4096,
 * FS_VOLUME_MAX_BLOCKS) blocks, header published last), so the bytes are
 * exactly what the guest would have written.  Each document is created in
 * collection 1 with type 1 and its bytes published by fs_replace, as the
 * shell's create-document and save-document do (apps/app.asm).  fs_check
 * must pass and fs_sync must complete before the whole device is written to
 * <out.img>.tmp, synced and renamed over <out.img>; on any failure no image
 * is left at <out.img>.  The guest then mounts it through fs_init's volume
 * header path (checked by tests/disk_image_test.c). */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "fs_host.h"

/* Executor threads the filesystem's unit graphs run on. */
#define FS_WORKERS 4
static fs_op *op;

#define MIB (1024u * 1024u)
#define NAME_MAX_BYTES 24u
#define DOC_COLLECTION 1u
#define DOC_TYPE 1u

#define FAIL(...) do { fprintf(stderr, "disk_image: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

static uint8_t *load_file(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb");
    if (!f)
        FAIL("cannot open %s: %s", path, strerror(errno));
    size_t cap = 4096, n = 0;
    uint8_t *buf = malloc(cap);
    if (!buf)
        FAIL("out of memory reading %s", path);
    for (;;) {
        if (n == cap) {
            if (cap > (size_t)INT_MAX / 2)
                FAIL("%s exceeds %d bytes", path, INT_MAX);
            cap *= 2;
            uint8_t *grown = realloc(buf, cap);
            if (!grown)
                FAIL("out of memory reading %s", path);
            buf = grown;
        }
        size_t got = fread(buf + n, 1, cap - n, f);
        n += got;
        if (got == 0)
            break;
    }
    if (ferror(f))
        FAIL("cannot read %s", path);
    fclose(f);
    if (n > (size_t)INT_MAX)
        FAIL("%s exceeds %d bytes", path, INT_MAX);
    *len = n;
    return buf;
}

static void add_document(const char *spec) {
    const char *eq = strchr(spec, '=');
    if (!eq || eq == spec || !eq[1])
        FAIL("document '%s' is not <name>=<host-file>", spec);
    size_t name_len = (size_t)(eq - spec);
    if (name_len > NAME_MAX_BYTES)
        FAIL("document name '%.*s' exceeds %u bytes", (int)name_len, spec, NAME_MAX_BYTES);
    size_t len;
    uint8_t *bytes = load_file(eq + 1, &len);
    uint64_t id = 0;
    if (fsh_create(op, DOC_COLLECTION, spec, (uint32_t)name_len, DOC_TYPE, &id) != 0 || !id)
        FAIL("cannot create document '%.*s' (duplicate name or full volume)", (int)name_len, spec);
    if (fsh_replace(op, id, bytes, (uint32_t)len) != (int)len)
        FAIL("cannot write %zu bytes to '%.*s' (stage %u)", len, (int)name_len, spec, fs_host_op_error(op));
    free(bytes);
}

static void write_image(const char *out, const uint8_t *bytes, size_t len) {
    size_t tmp_len = strlen(out) + sizeof ".tmp";
    char *tmp = malloc(tmp_len);
    if (!tmp)
        FAIL("out of memory");
    snprintf(tmp, tmp_len, "%s.tmp", out);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0)
        FAIL("cannot create %s: %s", tmp, strerror(errno));
    for (size_t done = 0; done < len;) {
        ssize_t n = write(fd, bytes + done, len - done);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            int err = n < 0 ? errno : EIO;
            unlink(tmp);
            FAIL("cannot write %s: %s", tmp, strerror(err));
        }
        done += (size_t)n;
    }
    if (fsync(fd) != 0 || close(fd) != 0) {
        int err = errno;
        unlink(tmp);
        FAIL("cannot sync %s: %s", tmp, strerror(err));
    }
    if (rename(tmp, out) != 0) {
        int err = errno;
        unlink(tmp);
        FAIL("cannot rename %s to %s: %s", tmp, out, strerror(err));
    }
    free(tmp);
}

int main(int argc, char **argv) {
    fs_host_start(FS_WORKERS);
    op = fs_host_op_alloc();
    if (argc < 3) {
        fprintf(stderr, "usage: disk_image <out.img> <size-MiB> [<name>=<host-file>]...\n");
        return 2;
    }
    char *end;
    errno = 0;
    unsigned long long mib = strtoull(argv[2], &end, 10);
    if (errno || end == argv[2] || *end || argv[2][0] == '-' || mib == 0 ||
        mib > SIZE_MAX / MIB)
        FAIL("size '%s' is not a positive MiB count", argv[2]);
    size_t len = (size_t)mib * MIB;
    uint64_t blocks = len / FS_BLOCK;

    uint8_t *device = calloc(1, len);
    if (!device)
        FAIL("cannot allocate %llu MiB", mib);
    fs_host_attach_device(device, blocks);
    if (fsh_init(op, FS_WORKERS) != 0)
        FAIL("fs_init could not provision the blank device");
    uint64_t want = blocks < FS_VOLUME_MAX_BLOCKS ? blocks : FS_VOLUME_MAX_BLOCKS;
    if (fs_generation != 1 || fs_volume_blocks != want)
        FAIL("fs_init did not format a fresh %llu-block volume", (unsigned long long)want);

    for (int i = 3; i < argc; i++)
        add_document(argv[i]);

    int bad = fsh_check(op);
    if (bad != 0)
        FAIL("fs_check failed: code %d stage %#x", bad, fs_host_op_error(op));
    if (fs_sync() != 0)
        FAIL("fs_sync failed");
    fs_host_attach_device(NULL, 0);

    write_image(argv[1], device, len);
    free(device);
    return 0;
}

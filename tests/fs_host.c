/* fs_host.c - C doubles behind tests/fs_host_stubs.asm (slab, page
 * allocator, clock and block device) and RAM-volume inspection helpers
 * shared by the filesystem host tests and tools/disk_image. */
#define _POSIX_C_SOURCE 200112L
#include "fs_host.h"
#include "host_exec.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

uint8_t *fs_host_fixture;
long fs_host_live_slab_objects;
/* Block device double: blk_blocks/blk_sectors are the capacity fs_init
 * reads, as drivers/blk.asm publishes them at blk_init. */
uint64_t blk_blocks, blk_sectors;
uint64_t host_device_calls;
void (*fs_host_io_hook)(int is_write, uint64_t block, uint64_t count);
static uint8_t *host_device;

/* tests/fs_host_stubs.asm: runtime/fs.inc FS_OP_SIZE and FO_ERR. */
extern const uint32_t fs_host_op_bytes, fs_host_op_err;

/* Reader threads reach the device double concurrently. */
static void count_call(void) {
    __atomic_add_fetch(&host_device_calls, 1, __ATOMIC_RELAXED);
}

void *host_slab_alloc(void *cache) {
    (void)cache;
    void *p = calloc(1, FS_BLOCK);
    if (p)
        __atomic_add_fetch(&fs_host_live_slab_objects, 1, __ATOMIC_RELAXED);
    return p;
}

void host_slab_free(void *cache, void *obj) {
    (void)cache;
    if (!obj) {
        fprintf(stderr, "slab_free(NULL)\n");
        exit(1);
    }
    __atomic_sub_fetch(&fs_host_live_slab_objects, 1, __ATOMIC_RELAXED);
    free(obj);
}

void *host_pmm_alloc(uint64_t pages) {
    void *p = NULL;
    if (posix_memalign(&p, FS_BLOCK, pages * FS_BLOCK))
        return NULL;
    memset(p, 0, pages * FS_BLOCK);
    if (pages == FIXTURE_PAGES)
        fs_host_fixture = p;
    return p;
}

void host_pmm_free(void *p, uint64_t pages) {
    (void)pages;
    if (p == fs_host_fixture)
        fs_host_fixture = NULL;
    free(p);
}

uint64_t host_time_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

void fs_host_attach_device(uint8_t *bytes, uint64_t blocks) {
    host_device = bytes;
    blk_blocks = bytes ? blocks : 0;
    blk_sectors = blk_blocks * (FS_BLOCK / 512u);
}

/* drivers/blk.asm contract: sector and count in 512-byte units, eax 0 on
 * success.  Requests outside the attached device fail. */
static int host_blk_span(uint64_t sector, uint64_t count) {
    count_call();
    return host_device && count && sector <= blk_sectors && count <= blk_sectors - sector;
}

int host_blk_read(uint64_t sector, uint64_t count, void *buf) {
    if (!host_blk_span(sector, count))
        return -1;
    if (fs_host_io_hook)
        fs_host_io_hook(0, sector / 8u, count / 8u);
    memcpy(buf, host_device + sector * 512u, count * 512u);
    return 0;
}

int host_blk_write(uint64_t sector, uint64_t count, const void *buf) {
    if (!host_blk_span(sector, count))
        return -1;
    memcpy(host_device + sector * 512u, buf, count * 512u);
    if (fs_host_io_hook)
        fs_host_io_hook(1, sector / 8u, count / 8u);
    return 0;
}

int host_blk_flush(void) {
    count_call();
    return host_device ? 0 : -1;
}

/* Batched requests (blk_submit_deferred, blk_kick, blk_finish): the double
 * serves a read at publication and keeps its status in the request record;
 * blk_finish returns it and releases the record. */
struct host_blk_req { int status; };

void *host_blk_submit_deferred(uint64_t sector, uint64_t count, void *buf, uint32_t type) {
    struct host_blk_req *r = malloc(sizeof *r);
    if (!r)
        return NULL;
    r->status = type == 0 ? host_blk_read(sector, count, buf) : -1;
    if (r->status)
        r->status = 2;                  /* BLK_EIO */
    return r;
}

void host_blk_kick(void) {}

int host_blk_finish(void *req, uint64_t deadline) {
    (void)deadline;
    struct host_blk_req *r = req;
    int status = r->status;
    free(r);
    return status;
}

void fs_host_start(int workers) {
    host_exec_start(workers);
}

fs_op *fs_host_op_alloc(void) {
    void *p = NULL;
    if (posix_memalign(&p, FS_BLOCK, fs_host_op_bytes)) {
        fprintf(stderr, "fs_host_op_alloc: out of memory\n");
        exit(2);
    }
    memset(p, 0, fs_host_op_bytes);
    return p;
}

uint32_t fs_host_op_error(const fs_op *op) {
    uint32_t v;
    memcpy(&v, (const uint8_t *)op + fs_host_op_err, 4);
    return v;
}

void fs_host_op_clear_error(fs_op *op) {
    memset((uint8_t *)op + fs_host_op_err, 0, 4);
}

uint64_t fs_host_root(unsigned field) {
    uint64_t v;
    memcpy(&v, fs_roots + (fs_generation & 3u) * FS_RS_SIZE + field, 8);
    return v;
}

void fs_host_reseal(uint8_t *p) {
    uint32_t zero = 0;
    memcpy(p + BT_CRC_O, &zero, 4);
    uint32_t crc = crc32c(p, FS_BLOCK);
    memcpy(p + BT_CRC_O, &crc, 4);
}

int fs_host_pinned_slot(void) {
    for (unsigned s = 0; s < FS_CACHE_SLOTS; s++)
        if (fs_cache_pins[s])
            return (int)s;
    return -1;
}

static int key_le(const uint8_t *k, uint64_t a, uint64_t b) {
    uint64_t ka, kb;
    memcpy(&ka, k, 8);
    memcpy(&kb, k + 8, 8);
    return ka < a || (ka == a && kb <= b);
}

uint8_t *fs_host_find_value(uint64_t root, uint64_t a, uint64_t b) {
    uint8_t *p = fs_host_page(root);
    for (;;) {
        uint16_t type, count;
        memcpy(&type, p + BT_TYPE_O, 2);
        memcpy(&count, p + BT_COUNT_O, 2);
        if (type == 1) {
            for (unsigned i = 0; i < count; i++) {
                uint8_t *e = p + BT_DATA_O + i * LEAF_ESZ;
                uint64_t ka, kb;
                memcpy(&ka, e, 8);
                memcpy(&kb, e + 8, 8);
                if (ka == a && kb == b)
                    return e + 16;
            }
            return NULL;
        }
        unsigned slot = 0;
        for (unsigned i = 1; i < count; i++)
            if (key_le(p + BT_DATA_O + i * INT_ESZ, a, b))
                slot = i;
        uint64_t child;
        memcpy(&child, p + BT_DATA_O + slot * INT_ESZ + 16, 8);
        p = fs_host_page(child);
    }
}

/* fs_host.h - host harness contract for the BOOT_DIAGNOSTICS build of
 * runtime/fs.asm (tests/fs_boot_checks.o): the filesystem entry points the
 * host tests and tools call, its on-disk page layout constants, and the C
 * doubles in tests/fs_host.c that tests/fs_host_stubs.asm forwards slab,
 * page and block device requests to.  The filesystem runs on the real
 * executor (runtime/exec.o on host threads, tests/host_exec.h); call
 * fs_host_start before any fs entry.  Layout constants mirror
 * runtime/fs.asm and runtime/fs.inc. */
#ifndef FS_HOST_H
#define FS_HOST_H
#include <stdint.h>

/* Volume header (block 0) written by fs_format and validated by fs_init. */
#define FS_VOL_MAGIC 0x53464141u
#define FS_VOL_BLOCK_SIZE_O 4
#define FS_VOL_BLOCKS_O 8
#define FS_VOL_CRC_O 24
/* fs_init manages at most one allocation-bitmap page of blocks. */
#define FS_VOLUME_MAX_BLOCKS 32768u

#define FS_BLOCK 4096u
#define FS_UNIT 65536u
#define BT_TYPE_O 4
#define BT_LEVEL_O 6
#define BT_COUNT_O 16
#define BT_CRC_O 24
#define BT_DATA_O 32
#define LEAF_ESZ 64
#define INT_ESZ 24
#define FS_LEAF_MIN 31
#define FS_INT_MIN 80
#define XV_PHYS 0
#define XV_LOGICAL 16
#define XV_STORED 20
#define XV_PAGES 24
#define XV_REPR 28
#define XV_STORED_CRC 32
#define XV_DECODED_CRC 36
#define XV_DICT 40
#define REPR_RAW 0
#define REPR_ZSTD 1
#define REPR_ZSTD_DICT 2
/* runtime/fs.asm RAM_FIXTURE_PAGES: the BOOT_DIAGNOSTICS RAM volume. */
#define FIXTURE_PAGES 1664u
#define FS_CACHE_SLOTS 128u
/* Published root set (fs.inc FS_RS): ring slot generation & 3. */
#define FS_RS_SIZE 832u
#define RS_GEN 0
#define RS_OBJ 8
#define RS_NAME 16
#define RS_EXT 24
#define RS_BITMAP 32
#define RS_SNAPC 48
/* FO_ERR values of the extent checks, one per owning check. */
#define FS_ERR_RECORD 0x80
#define FS_ERR_DICT 0x81
#define FS_ERR_READ 0x82
#define FS_ERR_STORED_CRC 0x83
#define FS_ERR_DECODE 0x84
#define FS_ERR_ALLOC 0x85
#define FS_ERR_ENCODE 0x86

/* Caller-owned operation record (fs.inc FS_OP); fs_host_op_alloc. */
typedef struct fs_op fs_op;

/* Entries that need scratch take the FS_OP in R9, the sixth SysV integer
 * argument (fs.inc); the fsh_* wrappers below pass 0 in the unused
 * argument registers before it. */
int fs_self_test(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_test_mount_ram(uint32_t blocks, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
/* Guest boot path: mount the attached device, or format it when every
 * managed block is zero; participants sizes the node scratch. */
int fs_init(uint32_t participants, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_mount(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_create(uint64_t coll, const char *name, uint32_t len, uint32_t type, uint64_t *out_id,
              fs_op *op);
int fs_delete_name(uint64_t coll, const char *name, uint32_t len, uint64_t, uint64_t, fs_op *op);
int fs_check(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_gc(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_write(uint64_t id, uint64_t off, const void *buf, uint32_t len, uint64_t, fs_op *op);
int fs_replace(uint64_t id, const void *buf, uint32_t len, uint64_t, uint64_t, fs_op *op);
int fs_read(uint64_t id, uint64_t off, void *buf, uint32_t len, uint64_t, fs_op *op);
int fs_truncate(uint64_t id, uint64_t len, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_snapshot(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_snapshot_delete(uint32_t index, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_restore(uint32_t index, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_dict_seal(uint64_t id, uint64_t, uint64_t, uint64_t, uint64_t, fs_op *op);
int fs_dict_bind(uint64_t id, uint64_t dict_id, uint64_t, uint64_t, uint64_t, fs_op *op);
/* Reader entries without an FS_OP. */
int fs_sync(void);
uint64_t fs_find(uint64_t coll, const char *name, uint32_t len);
int fs_stat(uint64_t id, uint64_t *len, uint32_t *type, uint64_t *rev);
int64_t fs_space(void);
int fs_scan_names(int (*cb)(const uint8_t *, const uint8_t *, void *), void *arg,
                  const void *key, int dir);
int fs_snapshot_list(void *out, uint32_t capacity);
uint32_t crc32c(const void *data, uint64_t len);

static inline int fsh_self_test(fs_op *op) { return fs_self_test(0, 0, 0, 0, 0, op); }
static inline int fsh_test_mount_ram(fs_op *op, uint32_t blocks) {
    return fs_test_mount_ram(blocks, 0, 0, 0, 0, op);
}
static inline int fsh_init(fs_op *op, uint32_t participants) {
    return fs_init(participants, 0, 0, 0, 0, op);
}
static inline int fsh_mount(fs_op *op) { return fs_mount(0, 0, 0, 0, 0, op); }
static inline int fsh_create(fs_op *op, uint64_t coll, const char *name, uint32_t len,
                             uint32_t type, uint64_t *out_id) {
    return fs_create(coll, name, len, type, out_id, op);
}
static inline int fsh_delete_name(fs_op *op, uint64_t coll, const char *name, uint32_t len) {
    return fs_delete_name(coll, name, len, 0, 0, op);
}
static inline int fsh_check(fs_op *op) { return fs_check(0, 0, 0, 0, 0, op); }
static inline int fsh_gc(fs_op *op) { return fs_gc(0, 0, 0, 0, 0, op); }
static inline int fsh_write(fs_op *op, uint64_t id, uint64_t off, const void *buf, uint32_t len) {
    return fs_write(id, off, buf, len, 0, op);
}
static inline int fsh_replace(fs_op *op, uint64_t id, const void *buf, uint32_t len) {
    return fs_replace(id, buf, len, 0, 0, op);
}
static inline int fsh_read(fs_op *op, uint64_t id, uint64_t off, void *buf, uint32_t len) {
    return fs_read(id, off, buf, len, 0, op);
}
static inline int fsh_truncate(fs_op *op, uint64_t id, uint64_t len) {
    return fs_truncate(id, len, 0, 0, 0, op);
}
static inline int fsh_snapshot(fs_op *op) { return fs_snapshot(0, 0, 0, 0, 0, op); }
static inline int fsh_snapshot_delete(fs_op *op, uint32_t index) {
    return fs_snapshot_delete(index, 0, 0, 0, 0, op);
}
static inline int fsh_restore(fs_op *op, uint32_t index) {
    return fs_restore(index, 0, 0, 0, 0, op);
}
static inline int fsh_dict_seal(fs_op *op, uint64_t id) { return fs_dict_seal(id, 0, 0, 0, 0, op); }
static inline int fsh_dict_bind(fs_op *op, uint64_t id, uint64_t dict_id) {
    return fs_dict_bind(id, dict_id, 0, 0, 0, op);
}

extern uint8_t fs_roots[4 * FS_RS_SIZE];
extern uint64_t fs_generation, fs_volume_blocks;
extern uint32_t fs_test_code;
/* Block device requests that reached the double, attached or not. */
extern uint64_t host_device_calls;
/* Bytes moved by memory copies of unit payload or cached pages. */
extern uint64_t fs_copy_bytes;
/* Borrow count of each cache slot. */
extern uint32_t fs_cache_pins[FS_CACHE_SLOTS];

/* Start `workers` executor threads (tests/host_exec.h) and bind the caller
 * to a host CPU record; once, before the first fs call. */
void fs_host_start(int workers);
/* A zeroed, page-aligned FS_OP; fs_host_op_error reads its FO_ERR and
 * fs_host_op_clear_error zeroes it. */
fs_op *fs_host_op_alloc(void);
uint32_t fs_host_op_error(const fs_op *op);
void fs_host_op_clear_error(fs_op *op);
/* Field of the published root set (RS_*). */
uint64_t fs_host_root(unsigned field);

/* RAM volume of the last fixture-sized page allocation, or NULL. */
extern uint8_t *fs_host_fixture;
/* Live transaction records handed out by the slab double. */
extern long fs_host_live_slab_objects;
/* Serve blk_read/blk_write/blk_flush and the batched read requests from
 * bytes (blocks * FS_BLOCK) and publish its capacity in blk_blocks; NULL
 * detaches, and every device request then fails. */
void fs_host_attach_device(uint8_t *bytes, uint64_t blocks);
/* Device hook (fs-concurrency-test): called with is_write, the first block
 * and the block count of every read before it is served and of every write
 * after it is applied, from any thread. */
extern void (*fs_host_io_hook)(int is_write, uint64_t block, uint64_t count);

static inline uint8_t *fs_host_page(uint64_t block) {
    return fs_host_fixture + block * FS_BLOCK;
}
/* Recompute a tree page's CRC after a deliberate corruption. */
void fs_host_reseal(uint8_t *page);
/* First cache slot still borrowed, or -1 when no page is pinned. */
int fs_host_pinned_slot(void);
/* Leaf value of key {a, b} in the tree rooted at root, or NULL. */
uint8_t *fs_host_find_value(uint64_t root, uint64_t a, uint64_t b);

#endif

/* incremental_backup_app_test.c - host harness for the app-level backup API.
 *
 * The native filesystem is replaced by a bounded in-memory object table so the
 * app module (apps/backup_cmds.asm) and the engine can be exercised on the host
 * with the same deterministic campaign used by the guest self-test:
 * create, incremental create with an insertion, verified restore, corruption,
 * truncation, and snapshot enumeration.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_OBJ 32
#define NAME_MAX 24

typedef struct {
    int used;
    char name[NAME_MAX + 1];
    uint32_t name_len;
    uint8_t *buf;
    size_t size;
    size_t cap;
} Obj;

static Obj objs[MAX_OBJ];
static uint64_t next_id = 1;

uint64_t fs_generation = 1;

static void fs_reset(void)
{
    for (int i = 0; i < MAX_OBJ; i++) {
        free(objs[i].buf);
        memset(&objs[i], 0, sizeof(objs[i]));
    }
    next_id = 1;
    fs_generation = 1;
}

void fs_test_mount_ram(uint64_t blocks)
{
    (void)blocks;
    fs_reset();
}

static Obj *by_id(uint64_t id)
{
    if (id < 1 || id > MAX_OBJ)
        return NULL;
    return objs[id - 1].used ? &objs[id - 1] : NULL;
}

static Obj *by_name(const char *name, uint32_t len)
{
    for (int i = 0; i < MAX_OBJ; i++) {
        if (objs[i].used && objs[i].name_len == len &&
            memcmp(objs[i].name, name, len) == 0)
            return &objs[i];
    }
    return NULL;
}

uint64_t fs_find(uint64_t coll, const char *name, uint32_t len)
{
    (void)coll;
    Obj *o = by_name(name, len);
    return o ? (uint64_t)(o - objs) + 1 : 0;
}

uint64_t fs_create(uint64_t coll, const char *name, uint32_t len,
                   uint32_t type, uint64_t *out)
{
    (void)coll;
    (void)type;
    if (!name || len == 0 || len > NAME_MAX || !out)
        return (uint64_t)-1;
    if (by_name(name, len))
        return (uint64_t)-1;
    for (int i = 0; i < MAX_OBJ; i++) {
        if (!objs[i].used) {
            memset(&objs[i], 0, sizeof(objs[i]));
            objs[i].used = 1;
            memcpy(objs[i].name, name, len);
            objs[i].name[len] = 0;
            objs[i].name_len = len;
            *out = (uint64_t)(i + 1);
            return 0;
        }
    }
    return (uint64_t)-1;
}

uint64_t fs_delete_name(uint64_t coll, const char *name, uint32_t len)
{
    (void)coll;
    Obj *o = by_name(name, len);
    if (!o)
        return (uint64_t)-1;
    free(o->buf);
    memset(o, 0, sizeof(*o));
    return 0;
}

static int ensure_cap(Obj *o, size_t want)
{
    if (o->cap >= want)
        return 0;
    size_t cap = o->cap ? o->cap : 4096;
    while (cap < want) {
        if (cap > (size_t)64 << 20)
            return -1;
        cap *= 2;
    }
    uint8_t *p = realloc(o->buf, cap);
    if (!p)
        return -1;
    o->buf = p;
    o->cap = cap;
    return 0;
}

int64_t fs_read(uint64_t id, uint64_t offset, void *buf, uint32_t len)
{
    Obj *o = by_id(id);
    if (!o || !buf)
        return -1;
    if (offset >= o->size)
        return 0;
    size_t n = o->size - (size_t)offset;
    if (n > len)
        n = len;
    memcpy(buf, o->buf + offset, n);
    return (int64_t)n;
}

int64_t fs_write(uint64_t id, uint64_t offset, const void *buf, uint32_t len)
{
    Obj *o = by_id(id);
    if (!o || (!buf && len))
        return -1;
    if (len == 0)
        return 0;
    size_t end = (size_t)offset + len;
    if (end < offset)
        return -1;
    if (ensure_cap(o, end) != 0)
        return -1;
    if (offset > o->size)
        memset(o->buf + o->size, 0, (size_t)offset - o->size);
    memcpy(o->buf + offset, buf, len);
    if (end > o->size)
        o->size = end;
    fs_generation++;
    return len;
}

uint64_t fs_stat(uint64_t id, uint64_t *out_len, uint32_t *out_type,
                 uint64_t *out_rev)
{
    Obj *o = by_id(id);
    if (!o)
        return (uint64_t)-1;
    if (out_len)
        *out_len = o->size;
    if (out_type)
        *out_type = 1;
    if (out_rev)
        *out_rev = 1;
    return 0;
}

uint64_t fs_truncate(uint64_t id, uint64_t new_len)
{
    Obj *o = by_id(id);
    if (!o)
        return (uint64_t)-1;
    if (new_len < o->size)
        o->size = (size_t)new_len;
    fs_generation++;
    return 0;
}

uint64_t fs_sync(void) { return 0; }
uint64_t fs_gc(void) { return 0; }

static uint32_t snap_count;
static uint64_t snap_gen;

uint64_t fs_snapshot(void)
{
    snap_count++;
    snap_gen = fs_generation;
    return 0;
}

uint64_t fs_snapshot_delete(uint32_t index)
{
    if (index >= snap_count)
        return (uint64_t)-1;
    snap_count--;
    return 0;
}

/*
 * rdi=out, esi=capacity -> eax/rax written count or -1.
 * Records mirror the native layout: generation, obj, name, ext, bitmap, next.
 */
int64_t fs_snapshot_list(uint64_t *out, uint32_t capacity)
{
    uint32_t n = snap_count;
    if (n > capacity)
        n = capacity;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t *r = out + (size_t)i * 6;
        r[0] = snap_gen;
        r[1] = 1;
        r[2] = 2;
        r[3] = 3;
        r[4] = 4;
        r[5] = 1;
    }
    return n;
}

extern uint64_t app_backup_create(const char *path, const char *base);
extern uint64_t app_backup_restore(const char *path);
extern uint64_t app_backup_scrub(const char *path);
extern int64_t app_snaps_list(void);
extern uint8_t app_backup_stats[48];

#define BS_SOURCE_SIZE 0
#define BS_BACKUP_SIZE 8
#define BS_STORED_BYTES 16
#define BS_CHUNKS 24
#define BS_STORED 28
#define BS_REUSED 32
#define BS_BASE_REUSED 36
#define BS_STATUS 40

static uint64_t rd64(int off)
{
    uint64_t v;
    memcpy(&v, app_backup_stats + off, 8);
    return v;
}

static uint32_t rd32(int off)
{
    uint32_t v;
    memcpy(&v, app_backup_stats + off, 4);
    return v;
}

#define V1_LEN 131072
#define INS_START 4096
#define INS_LEN 64
#define V2_LEN (V1_LEN + INS_LEN)

static uint8_t pattern_byte(uint64_t pos)
{
    uint64_t x = pos * 0x9E3779B97F4A7C15ULL;
    x ^= (pos >> 7) * 0xBF58476D1CE4E5B9ULL;
    x ^= x >> 30;
    x *= 0x94D049BB133111EBULL;
    x ^= x >> 31;
    return (uint8_t)x;
}

static void fill_v1(uint8_t *buf, size_t len)
{
    for (size_t i = 0; i < len; i++)
        buf[i] = pattern_byte(i);
}

static void fill_v2(uint8_t *buf)
{
    size_t i = 0;
    for (; i < INS_START; i++)
        buf[i] = pattern_byte(i);
    for (size_t k = 0; k < INS_LEN; k++, i++)
        buf[i] = 0x5A;
    for (; i < V2_LEN; i++)
        buf[i] = pattern_byte(i - INS_LEN);
}

static int write_object(const char *name, const uint8_t *buf, size_t len)
{
    uint64_t id = 0;
    if (fs_create(1, name, (uint32_t)strlen(name), 1, &id) != 0)
        return -1;
    if (len && fs_write(id, 0, buf, (uint32_t)len) != (int64_t)len)
        return -1;
    return 0;
}

static int read_object(const char *name, uint8_t *buf, size_t len)
{
    uint64_t id = fs_find(1, name, (uint32_t)strlen(name));
    if (!id)
        return -1;
    uint64_t size = 0;
    if (fs_stat(id, &size, NULL, NULL) != 0 || size != len)
        return -1;
    return fs_read(id, 0, buf, (uint32_t)len) == (int64_t)len ? 0 : -1;
}

/* platform/cpu.asm capability mask (defs.inc CAP_*): CAP_SHA when the host
 * has the SHA extensions, so the app's backups use them as in the guest */
uint32_t cpu_caps;
/* platform/cpu.asm CPU count: the hash jobs' part budget */
uint32_t cpu_count = 4;

int main(void)
{
    __builtin_cpu_init();
    cpu_caps = __builtin_cpu_supports("sha") ? 8u : 0u;
    static uint8_t v1[V1_LEN];
    static uint8_t v2[V2_LEN];
    static uint8_t out[V2_LEN];

    fill_v1(v1, sizeof(v1));
    fill_v2(v2);

    fs_test_mount_ram(1024);
    if (write_object("bkv1", v1, sizeof(v1)) != 0) {
        fprintf(stderr, "app test: source v1 failed\n");
        return 1;
    }

    uint64_t st = app_backup_create("bkv1", NULL);
    if (st != 0) {
        fprintf(stderr, "app test: full create status %llu\n",
                (unsigned long long)st);
        return 2;
    }
    if (rd32(BS_CHUNKS) == 0 || rd32(BS_STORED) > rd32(BS_CHUNKS) ||
        rd64(BS_SOURCE_SIZE) != V1_LEN || rd64(BS_STORED_BYTES) != V1_LEN) {
        fprintf(stderr, "app test: full create stats bad\n");
        return 3;
    }

    if (app_snaps_list() < 0) {
        fprintf(stderr, "app test: snap list failed\n");
        return 4;
    }
    if (fs_snapshot() != 0 || app_snaps_list() != 1) {
        fprintf(stderr, "app test: snapshot enumeration\n");
        return 5;
    }
    if (fs_snapshot_delete(0) != 0 || app_snaps_list() != 0) {
        fprintf(stderr, "app test: snapshot delete enumeration\n");
        return 6;
    }

    if (write_object("bkv2", v2, sizeof(v2)) != 0) {
        fprintf(stderr, "app test: source v2 failed\n");
        return 7;
    }
    st = app_backup_create("bkv2", "bkv1.abk");
    if (st != 0) {
        fprintf(stderr, "app test: incremental create status %llu\n",
                (unsigned long long)st);
        return 8;
    }
    uint64_t inc_stored_bytes = rd64(BS_STORED_BYTES);
    uint32_t inc_base = rd32(BS_BASE_REUSED);
    uint32_t inc_chunks = rd32(BS_CHUNKS);
    if (inc_base == 0 || inc_stored_bytes >= V1_LEN / 2 ||
        rd32(BS_STORED) > 8) {
        fprintf(stderr, "app test: incremental stats stored=%llu base=%u chunks=%u\n",
                (unsigned long long)rd64(BS_STORED_BYTES), rd32(BS_BASE_REUSED),
                rd32(BS_CHUNKS));
        return 9;
    }

    st = app_backup_restore("bkv2.abk");
    if (st != 0) {
        fprintf(stderr, "app test: restore status %llu\n",
                (unsigned long long)st);
        return 10;
    }
    if (read_object("bkv2", out, sizeof(out)) != 0 ||
        memcmp(out, v2, sizeof(v2)) != 0) {
        fprintf(stderr, "app test: restored bytes differ\n");
        return 11;
    }

    uint64_t bid = fs_find(1, "bkv2.abk", 8);
    uint8_t saved = 0;
    if (!bid || fs_read(bid, 300, &saved, 1) != 1)
        return 12;
    saved ^= 0xFF;
    if (fs_write(bid, 300, &saved, 1) != 1)
        return 13;
    if (app_backup_scrub("bkv2.abk") != 9) {
        fprintf(stderr, "app test: corrupt scrub status %llu\n",
                (unsigned long long)app_backup_scrub("bkv2.abk"));
        return 14;
    }
    if (app_backup_restore("bkv2.abk") != 9) {
        fprintf(stderr, "app test: corrupt restore not rejected\n");
        return 15;
    }
    if (read_object("bkv2", out, sizeof(out)) != 0 ||
        memcmp(out, v2, sizeof(v2)) != 0) {
        fprintf(stderr, "app test: corrupt restore touched destination\n");
        return 16;
    }

    uint64_t size = 0;
    if (fs_stat(bid, &size, NULL, NULL) != 0 ||
        fs_truncate(bid, size - 8) != 0)
        return 17;
    if (app_backup_scrub("bkv2.abk") == 0) {
        fprintf(stderr, "app test: truncated scrub accepted\n");
        return 18;
    }

    printf("app backup test: ok stored=%llu base=%u chunks=%u\n",
           (unsigned long long)inc_stored_bytes, inc_base, inc_chunks);
    return 0;
}

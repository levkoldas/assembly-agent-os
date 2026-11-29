/*
 * catalog_store_test.c - host test for the persistent native asset catalog.
 *
 * The catalog library returns operation requests (CAT_NEED_READ/WRITE/SIZE)
 * instead of calling I/O.  This test services them from a small thread-safe
 * in-memory backing that obeys the same contracts as runtime/fs: reads return
 * a short count past EOF, writes extend the object, every read/write/stat/
 * find/create call is atomic under one mutex, and page bytes at offsets below
 * the committed header are never rewritten by the catalog.  A fault injector
 * turns a chosen request into an I/O error or a short transfer to prove that
 * failures propagate as final statuses.  The app entry points are linked too;
 * they service requests through the fs_* symbols at the bottom of this file.
 */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CTX_SIZE 368
#define CTX_REQ_FILE 128
#define CTX_REQ_OFF 136
#define CTX_REQ_PTR 144
#define CTX_REQ_LEN 152
#define CAT_NEED_READ 0x100
#define CAT_NEED_WRITE 0x101
#define CAT_NEED_SIZE 0x102
#define CAT_OPEN_CREATE 1
#define STATS_SIZE 104
#define CACHE_ENTRY 4128
#define PAGE 4096
#define NAME_MAX 64
#define CAT_OK 0
#define CAT_EINVAL 1
#define CAT_ENOENT 2
#define CAT_ECORRUPT 3
#define CAT_EFULL 4
#define CAT_EWORK 5
#define CAT_EDUP 6
#define CAT_ENAME 7
#define CAT_EIO 8
#define CAT_EPATH 9
#define CAT_ESTATE 10
#define CAT_EART 11
#define CAT_ENOTFOUND 12

typedef struct {
    const uint8_t *name;
    uint32_t len;
    uint32_t flags;
    uint64_t id;
} Record;

typedef struct {
    uint64_t id;
    uint32_t len;
    uint8_t name[NAME_MAX];
} NameRec;

typedef struct {
    uint64_t gen, count, root;
    uint32_t cache_cap, cache_used;
    uint64_t hits, misses, reads, read_bytes;
    uint64_t writes, write_bytes, leaves, pages_total;
    uint32_t levels, flags;
} Stats;

typedef struct {
    uint64_t ctx;
    uint64_t cache;
    uint32_t cache_cap;
    uint32_t pad;
    uint64_t scratch;
    uint64_t scratch_cap;
} Env;

extern int catalog_init(void *ctx, void *cache, uint64_t cap);
extern int catalog_open(void *ctx, uint64_t object_id, uint32_t flags);
extern int catalog_step(void *ctx, int64_t result);
extern int catalog_publish(void *ctx, const Record *recs, uint64_t count,
                           void *work, uint64_t cap);
extern int catalog_lookup(void *ctx, const void *name, uint64_t len,
                          uint64_t *out);
extern int catalog_prefix(void *ctx, const void *prefix, uint64_t plen,
                          void *out, uint64_t cap, uint64_t *count);
extern int catalog_close(void *ctx);
extern int catalog_stats(void *ctx, void *stats);
extern uint64_t catalog_publish_work(uint64_t count);

extern int app_catalog_build(const void *path, uint64_t path_len,
                             const Record *recs, uint64_t count, Env *env);
extern int app_catalog_lookup(const void *path, uint64_t path_len,
                              const void *name, uint64_t name_len,
                              uint64_t *out, Env *env);
extern int app_catalog_prefix(const void *path, uint64_t path_len,
                              const void *prefix, uint64_t plen,
                              void *out, uint64_t cap, uint64_t *count,
                              Env *env);
extern uint64_t app_catalog_work_bytes(uint64_t count);
extern uint32_t crc32c(const void *buf, uint64_t len);

static int failures;
static void check(int cond, const char *what) {
    if (!cond) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

/* ------------------------------------------------------------- sim fs --- */
#define SIM_FILES 24
typedef struct {
    int used;
    uint64_t id;
    char name[32];
    uint8_t *data;
    size_t len, cap;
} SimFile;

static SimFile sim[SIM_FILES];
static uint64_t sim_next_id = 1;
static pthread_mutex_t sim_mu = PTHREAD_MUTEX_INITIALIZER;

static SimFile *sim_by_id(uint64_t id) {
    for (int i = 0; i < SIM_FILES; i++)
        if (sim[i].used && sim[i].id == id) return &sim[i];
    return NULL;
}

static SimFile *sim_by_name(const void *name, uint64_t len) {
    if (!name || len == 0 || len >= sizeof(sim[0].name)) return NULL;
    for (int i = 0; i < SIM_FILES; i++)
        if (sim[i].used && strlen(sim[i].name) == len &&
            memcmp(sim[i].name, name, len) == 0)
            return &sim[i];
    return NULL;
}

static long sim_read(long id, long off, void *buf, long len) {
    if (!buf || len < 0 || off < 0) return -1;
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_id((uint64_t)id);
    long n = -1;
    if (f) {
        if ((size_t)off >= f->len) n = 0;
        else {
            size_t avail = f->len - (size_t)off;
            size_t take = (size_t)len < avail ? (size_t)len : avail;
            memcpy(buf, f->data + off, take);
            n = (long)take;
        }
    }
    pthread_mutex_unlock(&sim_mu);
    return n;
}

static long sim_write(long id, long off, const void *buf, long len) {
    if (!buf || len < 0 || off < 0) return -1;
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_id((uint64_t)id);
    long done = -1;
    if (f) {
        size_t end = (size_t)off + (size_t)len;
        if (end > f->cap) {
            size_t cap = f->cap ? f->cap : PAGE;
            while (cap < end) cap *= 2;
            uint8_t *nd = realloc(f->data, cap);
            if (!nd) { pthread_mutex_unlock(&sim_mu); return -1; }
            f->data = nd;
            f->cap = cap;
        }
        if ((size_t)off > f->len) memset(f->data + f->len, 0, (size_t)off - f->len);
        memcpy(f->data + off, buf, (size_t)len);
        if (end > f->len) f->len = end;
        done = len;
    }
    pthread_mutex_unlock(&sim_mu);
    return done;
}

static long sim_stat(long id, uint64_t *out_len) {
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_id((uint64_t)id);
    long rc = -1;
    if (f) {
        if (out_len) *out_len = f->len;
        rc = 0;
    }
    pthread_mutex_unlock(&sim_mu);
    return rc;
}

static long sim_find(const void *path, uint64_t len) {
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_name(path, len);
    long id = f ? (long)f->id : 0;
    if (!f) {
        /* -1 is reserved for I/O failure; absence is 0. */
        id = 0;
    }
    pthread_mutex_unlock(&sim_mu);
    return id;
}

static long sim_create(const void *path, uint64_t len) {
    if (!path || len == 0 || len >= sizeof(sim[0].name)) return 0;
    pthread_mutex_lock(&sim_mu);
    SimFile *slot = NULL;
    if (sim_by_name(path, len)) {
        pthread_mutex_unlock(&sim_mu);
        return 0;
    }
    for (int i = 0; i < SIM_FILES; i++)
        if (!sim[i].used) { slot = &sim[i]; break; }
    if (!slot) { pthread_mutex_unlock(&sim_mu); return 0; }
    memset(slot, 0, sizeof(*slot));
    slot->used = 1;
    slot->id = sim_next_id++;
    memcpy(slot->name, path, (size_t)len);
    slot->name[len] = 0;
    long id = (long)slot->id;
    pthread_mutex_unlock(&sim_mu);
    return id;
}

/* The FS_OP record apps/catalog_cmds.asm passes in r9 (system/work_dispatch.asm
 * in the image); the fs doubles below never dereference it. */
unsigned char ui_fs_op[4096] __attribute__((aligned(4096)));

/* Native fs_* symbols consumed by apps/catalog_cmds.asm. */
long fs_read(long id, long off, void *buf, long len) {
    return sim_read(id, off, buf, len);
}
long fs_write(long id, long off, const void *buf, long len) {
    return sim_write(id, off, buf, len);
}
long fs_stat(long id, uint64_t *len, uint32_t *type, uint64_t *rev) {
    (void)type;
    if (rev) *rev = 0;
    return sim_stat(id, len);
}
long fs_find(long collection, const void *name, long len) {
    (void)collection;
    return sim_find(name, (uint64_t)len);
}
long fs_create(long collection, const void *name, long len, long type,
               uint64_t *out_id) {
    (void)collection;
    (void)type;
    long id = sim_create(name, (uint64_t)len);
    if (id && out_id) *out_id = (uint64_t)id;
    return id ? 0 : -1;
}

/* ------------------------------------------------------ request loop --- */
enum { FAULT_NONE, FAULT_READ_ERR, FAULT_SHORT_READ, FAULT_WRITE_ERR,
       FAULT_SHORT_WRITE, FAULT_SIZE_ERR };
/* Single-threaded fault plan: the fault_after-th request of the faulted kind
   (0-based) fails; fault_fired records that it happened. */
static int fault_mode;
static int fault_after;
static int fault_seen;
static int fault_fired;

static void fault_arm(int mode, int after) {
    fault_mode = mode;
    fault_after = after;
    fault_seen = 0;
    fault_fired = 0;
}

static int fault_hit(int kind_mode_a, int kind_mode_b) {
    if (fault_mode != kind_mode_a && fault_mode != kind_mode_b) return 0;
    if (fault_fired) return 0;
    if (fault_seen++ != fault_after) return 0;
    fault_fired = 1;
    return 1;
}

static uint64_t rd64(const uint8_t *ctx, int off) {
    uint64_t v;
    memcpy(&v, ctx + off, 8);
    return v;
}

/* Service one request and return what the operation does next. */
static int drive_one(uint8_t *ctx, int rc) {
    uint64_t id = rd64(ctx, CTX_REQ_FILE);
    long off = (long)rd64(ctx, CTX_REQ_OFF);
    void *ptr = (void *)(uintptr_t)rd64(ctx, CTX_REQ_PTR);
    long len = (long)rd64(ctx, CTX_REQ_LEN);
    int64_t result;
    if (rc == CAT_NEED_READ) {
        if (len != PAGE || !ptr) { printf("FAIL malformed read request\n"); failures++; }
        if (fault_hit(FAULT_READ_ERR, FAULT_SHORT_READ)) {
            result = fault_mode == FAULT_READ_ERR ? -1 : sim_read((long)id, off, ptr, len / 2);
        } else {
            result = sim_read((long)id, off, ptr, len);
        }
    } else if (rc == CAT_NEED_WRITE) {
        if (len != PAGE || !ptr) { printf("FAIL malformed write request\n"); failures++; }
        if (fault_hit(FAULT_WRITE_ERR, FAULT_SHORT_WRITE)) {
            result = fault_mode == FAULT_WRITE_ERR ? -1 : sim_write((long)id, off, ptr, len - 1);
        } else {
            result = sim_write((long)id, off, ptr, len);
        }
    } else if (rc == CAT_NEED_SIZE) {
        uint64_t flen = 0;
        if (fault_hit(FAULT_SIZE_ERR, FAULT_SIZE_ERR) || sim_stat((long)id, &flen) != 0)
            result = -1;
        else
            result = (int64_t)flen;
    } else {
        printf("FAIL unknown request %d\n", rc);
        failures++;
        return -1;
    }
    rc = catalog_step(ctx, result);
    return rc;
}

/* Service requests until the operation reports its final status. */
static int drive(uint8_t *ctx, int rc) {
    while (rc >= CAT_NEED_READ)
        rc = drive_one(ctx, rc);
    return rc;
}

static int c_lookup(uint8_t *ctx, const void *name, uint64_t len, uint64_t *out) {
    return drive(ctx, catalog_lookup(ctx, name, len, out));
}

static int c_prefix(uint8_t *ctx, const void *prefix, uint64_t plen,
                    void *out, uint64_t cap, uint64_t *count) {
    return drive(ctx, catalog_prefix(ctx, prefix, plen, out, cap, count));
}

static int c_publish(uint8_t *ctx, const Record *r, uint64_t n, void *work,
                     uint64_t cap) {
    return drive(ctx, catalog_publish(ctx, r, n, work, cap));
}

static void *xalloc(size_t n) {
    void *p = aligned_alloc(16, (n + 15) & ~(size_t)15);
    if (!p) { printf("FAIL allocation\n"); exit(1); }
    memset(p, 0, (n + 15) & ~(size_t)15);
    return p;
}

static uint8_t *new_ctx(void) { return xalloc(CTX_SIZE); }
static uint8_t *new_cache(unsigned slots) { return xalloc((size_t)slots * CACHE_ENTRY); }
static void *new_work(uint64_t bytes) { return xalloc((size_t)bytes); }

static Env make_env(uint8_t *ctx, uint8_t *cache, unsigned slots,
                    void *work, uint64_t work_cap) {
    Env e;
    memset(&e, 0, sizeof(e));
    e.ctx = (uint64_t)(uintptr_t)ctx;
    e.cache = (uint64_t)(uintptr_t)cache;
    e.cache_cap = slots;
    e.scratch = (uint64_t)(uintptr_t)work;
    e.scratch_cap = work_cap;
    return e;
}

/* The caller names objects: resolve (and for a build create) the path, then
   open the catalog object by id. */
static int open_catalog(uint8_t *ctx, uint8_t *cache, unsigned slots,
                        const char *path, int create) {
    int rc = catalog_init(ctx, cache, slots);
    if (rc) return rc;
    long id = sim_find(path, strlen(path));
    if (!id && create) id = sim_create(path, strlen(path));
    if (!id) return CAT_ENOENT;
    return drive(ctx, catalog_open(ctx, (uint64_t)id, create ? CAT_OPEN_CREATE : 0));
}

/* ------------------------------------------------------------ records --- */
#define MAXN 4000
static char namebuf[MAXN][32];
static Record recs[MAXN];

static void make_base(int n) {
    for (int i = 0; i < n; i++) {
        snprintf(namebuf[i], sizeof(namebuf[i]), "asset-%04d", i);
        recs[i].name = (const uint8_t *)namebuf[i];
        recs[i].len = (uint32_t)strlen(namebuf[i]);
        recs[i].flags = 0;
        recs[i].id = 0x100000000ULL + (uint64_t)i;
    }
}

static void shuffled_records(Record *dst, int n) {
    for (int i = 0; i < n; i++) {
        int k = (i * 37 + 11) % n;
        dst[i] = recs[k];
    }
}

static int build_catalog(const char *path, int n, unsigned cache_slots,
                         int verify_close) {
    uint64_t need = catalog_publish_work((uint64_t)n);
    check(need > 0, "publish work size");
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(cache_slots);
    void *work = new_work(need);
    Record *shuf = n ? xalloc(sizeof(Record) * (size_t)n) : NULL;
    if (n) shuffled_records(shuf, n);
    int rc = open_catalog(ctx, cache, cache_slots, path, 1);
    check(rc == CAT_OK, "open/create");
    rc = c_publish(ctx, shuf, (uint64_t)n, work, need);
    check(rc == CAT_OK, "publish");
    if (rc == CAT_OK) {
        Stats st;
        memset(&st, 0, sizeof(st));
        check(catalog_stats(ctx, &st) == CAT_OK, "stats");
        check(st.count == (uint64_t)n, "stats count");
        check(st.gen == 2, "first publish generation");
        if (n > 0) check(st.pages_total > 0, "published pages");
        /* The empty generation-1 header, the published pages, the header. */
        if (n > 0) check(st.write_bytes == (st.pages_total + 2) * PAGE, "measured page bytes");
        check(st.cache_used <= cache_slots, "cache bound after publish");
    }
    if (verify_close) check(catalog_close(ctx) == CAT_OK, "close");
    free(shuf);
    free(work);
    free(cache);
    free(ctx);
    return rc;
}

/* ------------------------------------------------------------- tests ---- */
static int cmp_name_ptr(const void *a, const void *b) {
    const char *const *x = a, *const *y = b;
    return strcmp(*x, *y);
}

static int expected_prefix(const char *prefix, char *out[], int max) {
    int n = 0;
    for (int i = 0; i < MAXN && recs[i].name; i++) {
        if (strncmp((const char *)recs[i].name, prefix, strlen(prefix)) == 0) {
            if (n < max) out[n++] = (char *)recs[i].name;
        }
    }
    qsort(out, (size_t)n, sizeof(char *), cmp_name_ptr);
    return n;
}

static void test_build_lookup_prefix(void) {
    const int n = 600;
    make_base(n);
    check(build_catalog("/catalog", n, 8, 1) == CAT_OK, "build catalog");

    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(8);
    check(open_catalog(ctx, cache, 8, "/catalog", 0) == CAT_OK, "reopen catalog");
    for (int i = 0; i < n; i++) {
        uint64_t id = 0;
        int rc = c_lookup(ctx, recs[i].name, recs[i].len, &id);
        check(rc == CAT_OK && id == recs[i].id, "exact lookup");
    }
    uint64_t out = 0;
    check(c_lookup(ctx, "absent", 6, &out) == CAT_ENOTFOUND, "absent lookup");
    check(c_lookup(ctx, "asset", 5, &out) == CAT_ENOTFOUND, "prefix is not a name");
    check(c_lookup(ctx, "", 0, &out) == CAT_ENAME, "empty lookup name");
    check(c_lookup(ctx, "01234567890123456789012345678901234567890123456789012345678901234",
                         65, &out) == CAT_ENAME, "oversized lookup name");

    /* Prefix enumeration is sorted and exact. */
    const char *pfx[] = { "asset-0", "asset-01", "asset-059", "asset-", "asset-9" };
    for (unsigned p = 0; p < sizeof(pfx) / sizeof(pfx[0]); p++) {
        char *expect[700];
        int want = expected_prefix(pfx[p], expect, 700);
        NameRec got[700];
        uint64_t count = 0;
        int rc = c_prefix(ctx, pfx[p], strlen(pfx[p]), got, 700, &count);
        check(rc == CAT_OK, "prefix status");
        check(count == (uint64_t)want, "prefix count");
        int same = 1;
        for (int i = 0; i < want && i < (int)count; i++) {
            if (strcmp((char *)got[i].name, expect[i]) != 0) same = 0;
            uint64_t id = 0;
            check(c_lookup(ctx, expect[i], strlen(expect[i]), &id) == CAT_OK,
                  "prefix lookup");
            if (got[i].id != id) same = 0;
        }
        check(same, "prefix order and ids");
    }
    NameRec small[3];
    uint64_t count = 0;
    check(c_prefix(ctx, "asset-0", 7, small, 3, &count) == CAT_EFULL,
          "prefix capacity status");
    check(count == 3, "prefix capacity count");
    {
        NameRec all[700];
        uint64_t all_count = 0;
        check(c_prefix(ctx, "", 0, all, 700, &all_count) == CAT_OK &&
              all_count == (uint64_t)n, "empty prefix matches all entries");
    }
    check(catalog_close(ctx) == CAT_OK, "close reopened");
    free(cache);
    free(ctx);
}

static void test_large_and_empty(void) {
    const int n = 3000;
    make_base(n);
    check(build_catalog("/large", n, 6, 1) == CAT_OK, "large build");
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(6);
    check(open_catalog(ctx, cache, 6, "/large", 0) == CAT_OK, "large open");
    Stats st;
    memset(&st, 0, sizeof(st));
    check(catalog_stats(ctx, &st) == CAT_OK, "large stats");
    check(st.levels == 2, "two internal levels");
    check(st.leaves == 60, "large leaf count");
    for (int i = 0; i < n; i += 17) {
        uint64_t id = 0;
        check(c_lookup(ctx, recs[i].name, recs[i].len, &id) == CAT_OK &&
              id == recs[i].id, "large lookup");
    }
    char *expect[4000];
    int want = expected_prefix("asset-2", expect, 4000);
    NameRec *got = xalloc(sizeof(NameRec) * 4000);
    uint64_t count = 0;
    check(c_prefix(ctx, "asset-2", 7, got, 4000, &count) == CAT_OK,
          "large prefix status");
    check(count == (uint64_t)want && want == 1000, "large prefix count");
    int ordered = 1;
    for (int i = 0; i < want && i < (int)count; i++)
        if (strcmp((char *)got[i].name, expect[i]) != 0) ordered = 0;
    check(ordered, "large prefix order");
    check(catalog_close(ctx) == CAT_OK, "large close");
    free(got);
    free(cache);
    free(ctx);

    ctx = new_ctx();
    cache = new_cache(6);
    check(build_catalog("/empty", 0, 4, 1) == CAT_OK, "empty build");
    check(open_catalog(ctx, cache, 6, "/empty", 0) == CAT_OK, "empty open");
    uint64_t id = 7;
    check(c_lookup(ctx, "x", 1, &id) == CAT_ENOTFOUND, "empty lookup");
    check(id == 7, "empty lookup leaves output");
    uint64_t count2 = 9;
    check(c_prefix(ctx, "", 0, NULL, 0, &count2) == CAT_OK &&
          count2 == 0, "empty prefix");
    memset(&st, 0, sizeof(st));
    catalog_stats(ctx, &st);
    check(st.count == 0 && st.root == 0 && st.pages_total == 0, "empty stats");
    check(catalog_close(ctx) == CAT_OK, "empty close");
    free(cache);
    free(ctx);
}

static void test_cache_bound(void) {
    const int n = 600;
    make_base(n);
    check(build_catalog("/cachecat", n, 8, 1) == CAT_OK, "cache catalog");
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(3);
    check(open_catalog(ctx, cache, 3, "/cachecat", 0) == CAT_OK, "open cachecat");
    for (int pass = 0; pass < 4; pass++)
        for (int i = 0; i < n; i += 7) {
            uint64_t id = 0;
            check(c_lookup(ctx, recs[i].name, recs[i].len, &id) == CAT_OK,
                  "bounded lookup");
        }
    Stats st;
    memset(&st, 0, sizeof(st));
    check(catalog_stats(ctx, &st) == CAT_OK, "bounded stats");
    check(st.cache_used <= 3, "resident page bound");
    check(st.cache_used > 0, "resident page present");
    check(st.reads > 3, "page reads exercised");
    check(st.hits > 0, "cache hits");
    check(catalog_close(ctx) == CAT_OK, "close cachecat");
    free(cache);
    free(ctx);
}

static void test_rejects(void) {
    const int n = 60;
    make_base(n);
    uint64_t need = catalog_publish_work((uint64_t)n);
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(8);
    void *work = new_work(need);
    check(open_catalog(ctx, cache, 8, "/reject", 1) == CAT_OK, "open reject");

    char big[65];
    memset(big, 'z', sizeof(big));
    Record bad = { (const uint8_t *)big, 65, 0, 1 };
    check(c_publish(ctx, &bad, 1, work, need) == CAT_ENAME,
          "oversized publish name");
    Record empty = { (const uint8_t *)"", 0, 0, 1 };
    check(c_publish(ctx, &empty, 1, work, need) == CAT_ENAME,
          "empty publish name");
    Record dup[2] = { recs[0], recs[0] };
    check(c_publish(ctx, dup, 2, work, need) == CAT_EDUP,
          "duplicate publish name");
    check(c_publish(ctx, recs, n, work, need / 2) == CAT_EWORK,
          "short publish work");
    check(c_publish(ctx, recs, n, NULL, need) == CAT_EINVAL,
          "null publish work");
    check(catalog_close(ctx) == CAT_OK, "close reject");
    free(work);
    free(cache);
    free(ctx);
}

static void corrupt_byte(const char *path, size_t off, uint8_t val) {
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_name(path, strlen(path));
    if (f && off < f->len) f->data[off] = val;
    pthread_mutex_unlock(&sim_mu);
}

static void truncate_file(const char *path, size_t len) {
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_name(path, strlen(path));
    if (f && len <= f->len) f->len = len;
    pthread_mutex_unlock(&sim_mu);
}

static int page_crc_repair(const char *path, size_t off, size_t len) {
    int ok = 0;
    pthread_mutex_lock(&sim_mu);
    SimFile *f = sim_by_name(path, strlen(path));
    if (f && off + len <= f->len && len >= PAGE) {
        uint32_t c = crc32c(f->data + off, PAGE - 8);
        memcpy(f->data + off + PAGE - 8, &c, 4);
        ok = 1;
    }
    pthread_mutex_unlock(&sim_mu);
    return ok;
}

static void test_corrupt_pages(void) {
    const int n = 60;
    make_base(n);
    check(build_catalog("/badleaf", n, 8, 1) == CAT_OK, "badleaf build");
    /* First leaf starts at page 1; corrupt the first name byte. */
    corrupt_byte("/badleaf", PAGE + 72 + 12, 'Q');
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(8);
    check(open_catalog(ctx, cache, 8, "/badleaf", 0) == CAT_OK, "badleaf open");
    uint64_t id = 0;
    check(c_lookup(ctx, recs[0].name, recs[0].len, &id) == CAT_ECORRUPT,
          "leaf CRC rejection");
    catalog_close(ctx);

    check(build_catalog("/badname", n, 8, 1) == CAT_OK, "badname build");
    /* Store name length 65 in the first entry, then repair the page CRC so
     * the rejection proves the stored-name bound, not just the checksum. */
    {
        uint16_t badlen = 65;
        pthread_mutex_lock(&sim_mu);
        SimFile *f = sim_by_name("/badname", 8);
        memcpy(f->data + PAGE + 72 + 8, &badlen, 2);
        pthread_mutex_unlock(&sim_mu);
    }
    check(page_crc_repair("/badname", PAGE, PAGE), "badname CRC repair");
    memset(cache, 0, 8 * CACHE_ENTRY);
    check(open_catalog(ctx, cache, 8, "/badname", 0) == CAT_OK, "badname open");
    check(c_lookup(ctx, recs[0].name, recs[0].len, &id) == CAT_ECORRUPT,
          "oversized stored name rejection");
    catalog_close(ctx);

    check(build_catalog("/badhdr", n, 8, 1) == CAT_OK, "badhdr build");
    corrupt_byte("/badhdr", 0, 0x7f);
    memset(cache, 0, 8 * CACHE_ENTRY);
    check(open_catalog(ctx, cache, 8, "/badhdr", 0) == CAT_ECORRUPT,
          "header CRC rejection");

    check(build_catalog("/shortcat", n, 8, 1) == CAT_OK, "shortcat build");
    truncate_file("/shortcat", PAGE + 100);
    memset(cache, 0, 8 * CACHE_ENTRY);
    check(open_catalog(ctx, cache, 8, "/shortcat", 0) == CAT_OK, "shortcat open");
    check(c_lookup(ctx, recs[0].name, recs[0].len, &id) == CAT_ECORRUPT,
          "truncated page rejection");
    catalog_close(ctx);

    memset(cache, 0, 8 * CACHE_ENTRY);
    check(open_catalog(ctx, cache, 8, "/missing-catalog", 0) == CAT_ENOENT,
          "missing catalog");
    free(cache);
    free(ctx);
}

/* ------------------------------------------------- failure injection --- */
static void test_faults(void) {
    const int n = 300;
    make_base(n);
    check(build_catalog("/faults", n, 8, 1) == CAT_OK, "faults build");
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(4);
    uint64_t id = 0;

    /* No operation: stepping is a state error. */
    check(catalog_init(ctx, cache, 4) == CAT_OK, "faults init");
    check(catalog_step(ctx, 0) == CAT_ESTATE, "step without operation");

    /* Read error while opening. */
    fault_arm(FAULT_READ_ERR, 0);
    check(open_catalog(ctx, cache, 4, "/faults", 0) == CAT_EIO && fault_fired,
          "open read error propagates");
    fault_arm(FAULT_NONE, 0);
    check(catalog_step(ctx, 0) == CAT_ESTATE, "failed open ends the operation");
    check(open_catalog(ctx, cache, 4, "/faults", 0) == CAT_OK, "open after read error");

    /* Read error and short read inside a lookup descent; the context stays
       usable and the next lookup succeeds. */
    fault_arm(FAULT_READ_ERR, 1);
    check(c_lookup(ctx, recs[5].name, recs[5].len, &id) == CAT_EIO && fault_fired,
          "lookup read error propagates");
    fault_arm(FAULT_SHORT_READ, 0);
    check(c_lookup(ctx, recs[250].name, recs[250].len, &id) == CAT_ECORRUPT && fault_fired,
          "lookup short read is a truncated page");
    fault_arm(FAULT_NONE, 0);
    id = 0;
    check(c_lookup(ctx, recs[250].name, recs[250].len, &id) == CAT_OK &&
          id == recs[250].id, "lookup after read faults");
    {
        NameRec got[400];
        uint64_t count = 0;
        fault_arm(FAULT_READ_ERR, 3);
        check(c_prefix(ctx, "", 0, got, 400, &count) == CAT_EIO && fault_fired,
              "prefix scan read error propagates");
        fault_arm(FAULT_NONE, 0);
        check(c_prefix(ctx, "", 0, got, 400, &count) == CAT_OK &&
              count == (uint64_t)n, "prefix after read fault");
    }

    /* Publish failures: size error, write error on a middle page, short
       write on the header commit.  None may change the committed
       generation. */
    uint64_t need = catalog_publish_work((uint64_t)n);
    void *work = new_work(need);
    Stats before, after;
    memset(&before, 0, sizeof(before));
    catalog_stats(ctx, &before);
    /* 300 names: 6 leaf writes, 1 root write, then the header write. */
    const int modes[3] = { FAULT_SIZE_ERR, FAULT_SHORT_WRITE, FAULT_WRITE_ERR };
    const int afters[3] = { 0, 2, 7 };
    for (int k = 0; k < 3; k++) {
        fault_arm(modes[k], afters[k]);
        check(c_publish(ctx, recs, (uint64_t)n, work, need) == CAT_EIO && fault_fired,
              "publish fault propagates");
        fault_arm(FAULT_NONE, 0);
        uint8_t *rctx = new_ctx();
        uint8_t *rcache = new_cache(4);
        check(open_catalog(rctx, rcache, 4, "/faults", 0) == CAT_OK, "reopen after publish fault");
        memset(&after, 0, sizeof(after));
        catalog_stats(rctx, &after);
        check(after.gen == before.gen && after.count == before.count,
              "publish fault keeps the committed generation");
        id = 0;
        check(c_lookup(rctx, recs[17].name, recs[17].len, &id) == CAT_OK &&
              id == recs[17].id, "old generation readable after publish fault");
        free(rcache);
        free(rctx);
    }

    /* Cancellation: abandon a publish after its first page write, then use
       the same context for a lookup; the old generation is still served. */
    int rc = catalog_publish(ctx, recs, (uint64_t)n, work, need);
    int writes = 0;
    while (rc >= CAT_NEED_READ && writes < 1) {
        if (rc == CAT_NEED_WRITE) writes++;
        rc = drive_one(ctx, rc);
    }
    check(rc >= CAT_NEED_READ, "publish still in progress when abandoned");
    id = 0;
    check(c_lookup(ctx, recs[42].name, recs[42].len, &id) == CAT_OK &&
          id == recs[42].id, "lookup after abandoned publish");
    check(catalog_step(ctx, 0) == CAT_ESTATE, "abandoned operation is gone");

    /* A complete publish on the same context still works afterwards. */
    check(c_publish(ctx, recs, (uint64_t)n, work, need) == CAT_OK, "publish after faults");
    memset(&after, 0, sizeof(after));
    catalog_stats(ctx, &after);
    check(after.gen == before.gen + 1, "publish after faults advances generation");
    check(catalog_close(ctx) == CAT_OK, "faults close");
    free(work);
    free(cache);
    free(ctx);
}

/* -------------------------------------------------------- concurrency --- */
typedef struct {
    uint8_t *ctx;
    uint8_t *cache;
    int base;
    int errors;
    uint64_t pinned_gen;
    volatile int *stop;
} Reader;

static void *reader_main(void *arg) {
    Reader *r = arg;
    uint64_t seen = 0;
    Stats st;
    memset(&st, 0, sizeof(st));
    catalog_stats(r->ctx, &st);
    r->pinned_gen = st.gen;
    while (!*r->stop) {
        for (int i = 0; i < r->base; i++) {
            uint64_t id = 0;
            int rc = c_lookup(r->ctx, recs[i].name, recs[i].len, &id);
            if (rc != CAT_OK || id != recs[i].id) {
                r->errors++;
                return NULL;
            }
        }
        NameRec got[32];
        uint64_t count = 0;
        int rc = c_prefix(r->ctx, "asset-0", 7, got, 32, &count);
        if (rc != CAT_OK && rc != CAT_EFULL) r->errors++;
        if (count == 0) r->errors++;
        seen++;
    }
    (void)seen;
    return NULL;
}

static void test_generation_pin(void) {
    const int base = 600;
    const int gens = 5;
    make_base(base);
    check(build_catalog("/conc", base, 8, 1) == CAT_OK, "conc base build");

    Reader rd[4];
    pthread_t th[4];
    volatile int stop = 0;
    for (int i = 0; i < 4; i++) {
        memset(&rd[i], 0, sizeof(rd[i]));
        rd[i].ctx = new_ctx();
        rd[i].cache = new_cache(8);
        rd[i].base = base;
        rd[i].stop = &stop;
        check(open_catalog(rd[i].ctx, rd[i].cache, 8, "/conc", 0) == CAT_OK,
              "reader open");
    }
    for (int i = 0; i < 4; i++)
        pthread_create(&th[i], NULL, reader_main, &rd[i]);

    uint64_t need = catalog_publish_work((uint64_t)(base + gens * 10));
    uint8_t *wctx = new_ctx();
    uint8_t *wcache = new_cache(8);
    void *work = new_work(need);
    check(open_catalog(wctx, wcache, 8, "/conc", 0) == CAT_OK, "writer open");
    for (int g = 1; g <= gens; g++) {
        int total = base + g * 10;
        for (int i = base + (g - 1) * 10; i < total; i++) {
            snprintf(namebuf[i], sizeof(namebuf[i]), "asset-%04d-extra-%d", i, g);
            recs[i].name = (const uint8_t *)namebuf[i];
            recs[i].len = (uint32_t)strlen(namebuf[i]);
            recs[i].flags = 0;
            recs[i].id = 0x200000000ULL + (uint64_t)i;
        }
        Record *shuf = xalloc(sizeof(Record) * (size_t)total);
        for (int i = 0; i < total; i++) {
            int k = (i * 53 + 7) % total;
            shuf[i] = recs[k];
        }
        int rc = c_publish(wctx, shuf, (uint64_t)total, work, need);
        check(rc == CAT_OK, "concurrent publish");
        Stats st;
        memset(&st, 0, sizeof(st));
        catalog_stats(wctx, &st);
        check(st.gen == (uint64_t)(g + 2), "generation advanced");
        free(shuf);
    }
    stop = 1;
    for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
    for (int i = 0; i < 4; i++) {
        check(rd[i].errors == 0, "reader pinned generation");
        check(rd[i].pinned_gen == 2, "reader saw the original generation");
        catalog_close(rd[i].ctx);
        free(rd[i].cache);
        free(rd[i].ctx);
    }
    catalog_close(wctx);
    free(work);
    free(wcache);
    free(wctx);
}

/* ---------------------------------------------------------- app layer --- */
static void test_app_commands(void) {
    const int n = 120;
    make_base(n);
    uint64_t need = app_catalog_work_bytes((uint64_t)n);
    check(need == catalog_publish_work((uint64_t)n), "app work size matches");
    uint8_t *ctx = new_ctx();
    uint8_t *cache = new_cache(8);
    void *work = new_work(need);
    Env env = make_env(ctx, cache, 8, work, need);
    int rc = app_catalog_build("/appcat", 7, recs, (uint64_t)n, &env);
    check(rc == CAT_OK, "app build");
    uint64_t id = 0;
    rc = app_catalog_lookup("/appcat", 7, recs[7].name, recs[7].len, &id, &env);
    check(rc == CAT_OK && id == recs[7].id, "app lookup");
    NameRec got[8];
    uint64_t count = 0;
    rc = app_catalog_prefix("/appcat", 7, "asset-00", 8, got, 8, &count, &env);
    check(rc == CAT_OK || rc == CAT_EFULL, "app prefix status");
    check(count > 0 && count <= 8, "app prefix count");
    for (uint64_t i = 0; i < count; i++)
        check(strncmp((char *)got[i].name, "asset-00", 8) == 0, "app prefix match");
    rc = app_catalog_lookup("/appcat", 7, "nope", 4, &id, &env);
    check(rc == CAT_ENOTFOUND, "app missing name");
    rc = app_catalog_lookup("/nocat", 6, recs[7].name, recs[7].len, &id, &env);
    check(rc == CAT_ENOENT, "app missing catalog object");
    rc = app_catalog_lookup("/0123456789012345678901234", 26, recs[7].name,
                            recs[7].len, &id, &env);
    check(rc == CAT_EPATH, "app oversized path");
    rc = app_catalog_prefix("", 0, "asset", 5, got, 8, &count, &env);
    check(rc == CAT_EPATH, "app empty path");
    free(work);
    free(cache);
    free(ctx);
}

int main(void) {
    test_build_lookup_prefix();
    test_large_and_empty();
    test_cache_bound();
    test_rejects();
    test_corrupt_pages();
    test_faults();
    test_generation_pin();
    test_app_commands();
    if (failures) {
        printf("catalog store test: FAIL (%d)\n", failures);
        return 1;
    }
    printf("catalog store test: PASS\n");
    return 0;
}

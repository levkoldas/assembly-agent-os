/* debugger_bp_test.c - host test of the debugger breakpoint table and the
 * TCDB symbol lookup (system/toolchain/debugger_bp.asm), checked against an
 * independent model: a byte image whose INT3 patches are tracked separately,
 * and symbols linked by the real toolchain. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { DBG_OK = 0, DBG_E_ADDR = 5, DBG_E_EXISTS = 6, DBG_E_FULL = 7, DBG_E_NOBP = 8,
       DBG_E_NOSYM = 9, BP_MAX = 64 };

struct dbe { uint64_t addr; uint8_t orig, flags, pad[6]; };
struct dbt { uint64_t base, write, len; uint32_t count, pad; struct dbe ent[BP_MAX]; };
struct dby { const char *name; uint64_t len, offset; uint32_t line, pad; };

void dbg_bp_init(struct dbt *, uint64_t, void *, uint64_t);
struct dbe *dbg_bp_find(struct dbt *, uint64_t);
int dbg_bp_insert(struct dbt *, uint64_t);
int dbg_bp_remove(struct dbt *, uint64_t);
void dbg_bp_arm(struct dbt *, struct dbe *, int);
void dbg_bp_clear_all(struct dbt *);
int dbg_symbolize(const void *db, uint64_t addr, struct dby *);
struct res { int status; uint64_t addr; };
struct res dbg_resolve(const void *db, const char *name, uint64_t len);

int toolchain_assemble(void *req);
int toolchain_link(void *req);
extern const uint64_t toolchain_workspace_bytes;

static int fails;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #c); fails++; } } while (0)

static void table_tests(void)
{
    enum { LEN = 512 };
    const uint64_t base = 0x400000;
    static uint8_t img[LEN], ref[LEN];
    static struct dbt t;
    static int set[LEN];
    for (int i = 0; i < LEN; i++) img[i] = ref[i] = (uint8_t)(i * 37 + 11);
    img[3] = ref[3] = 0xCC; /* an INT3 that belongs to the program */
    dbg_bp_init(&t, base, img, LEN);
    CHECK(dbg_bp_insert(&t, base + LEN) == DBG_E_ADDR);
    CHECK(dbg_bp_insert(&t, base - 1) == DBG_E_ADDR);
    CHECK(dbg_bp_remove(&t, base) == DBG_E_NOBP);
    srand(7);
    int count = 0;
    for (int it = 0; it < 20000; it++) {
        int off = rand() % LEN;
        uint64_t a = base + off;
        if (rand() & 1) {
            int r = dbg_bp_insert(&t, a);
            if (set[off]) CHECK(r == DBG_E_EXISTS);
            else if (count == BP_MAX) CHECK(r == DBG_E_FULL);
            else { CHECK(r == DBG_OK); set[off] = 1; count++; }
        } else {
            int r = dbg_bp_remove(&t, a);
            if (set[off]) { CHECK(r == DBG_OK); set[off] = 0; count--; }
            else CHECK(r == DBG_E_NOBP);
        }
        CHECK((int)t.count == count);
        for (uint32_t i = 1; i < t.count; i++) CHECK(t.ent[i - 1].addr < t.ent[i].addr);
        for (int i = 0; i < LEN; i++) {
            CHECK(img[i] == (set[i] ? 0xCC : ref[i]));
            struct dbe *e = dbg_bp_find(&t, base + i);
            CHECK(!!e == set[i]);
            if (e) CHECK(e->orig == ref[i] && e->addr == base + (uint64_t)i);
        }
        if (fails) return;
    }
    /* step-over primitive: lift and re-arm one entry */
    if (t.count) {
        struct dbe *e = &t.ent[0];
        int off = (int)(e->addr - base);
        dbg_bp_arm(&t, e, 0);
        CHECK(img[off] == ref[off] && !(e->flags & 1));
        dbg_bp_arm(&t, e, 0); /* idempotent while lifted */
        CHECK(img[off] == ref[off]);
        dbg_bp_arm(&t, e, 1);
        CHECK(img[off] == 0xCC && (e->flags & 1));
    }
    dbg_bp_clear_all(&t);
    CHECK(t.count == 0);
    CHECK(memcmp(img, ref, LEN) == 0);
}

static void symbol_tests(void)
{
    static const char src[] = "dbg_start:\n    mov rax, 5\n    nop\ndbg_bp:\n    add rax, 7\n"
                              "dbg_after:\n    nop\n    ret\n";
    size_t wsz = (toolchain_workspace_bytes + 63) & ~(size_t)63;
    uint8_t *ws = aligned_alloc(64, wsz);
    static uint8_t obj[16384], ldbg[16384], image[4096], diag[4096];
    uint64_t objsize = 0, ndiag = 0, dbgsize = 0, imgsize = 0;
    uint64_t areq[11] = {0};
    areq[0] = (uint64_t)src; areq[1] = sizeof src - 1; areq[2] = 1; /* rev */
    areq[3] = (uint64_t)obj; areq[4] = sizeof obj; areq[5] = (uint64_t)diag; areq[6] = 64;
    areq[7] = (uint64_t)&objsize; areq[8] = (uint64_t)&ndiag; areq[9] = (uint64_t)ws;
    areq[10] = wsz;
    int r = toolchain_assemble(areq);
    CHECK(r == 0);
    if (r) return;
    const uint64_t base = 0x7000000;
    uint64_t objs[1] = {(uint64_t)obj}, sizes[1] = {objsize};
    uint64_t lreq[16] = {0};
    lreq[0] = (uint64_t)objs; lreq[1] = (uint64_t)sizes; lreq[2] = 1; /* count 1, flags 0 */
    lreq[3] = base; lreq[4] = (uint64_t)image; lreq[5] = sizeof image;
    lreq[6] = (uint64_t)ldbg; lreq[7] = sizeof ldbg; lreq[8] = (uint64_t)diag; lreq[9] = 64;
    lreq[10] = (uint64_t)&imgsize; lreq[11] = (uint64_t)&ndiag; lreq[12] = (uint64_t)&dbgsize;
    lreq[14] = (uint64_t)ws; lreq[15] = wsz;
    r = toolchain_link(lreq);
    CHECK(r == 0);
    if (r) return;
    /* mov rax,5 is 7 bytes (48 C7 C0 imm32), nop 1, add rax,7 is 4 (48 83 C0 07) */
    struct res s = dbg_resolve(ldbg, "dbg_start", 9), b = dbg_resolve(ldbg, "dbg_bp", 6),
               a = dbg_resolve(ldbg, "dbg_after", 9), n = dbg_resolve(ldbg, "dbg_b", 5);
    CHECK(s.status == DBG_OK && s.addr == base);
    CHECK(b.status == DBG_OK && b.addr == base + 8);
    CHECK(a.status == DBG_OK && a.addr == base + 12);
    CHECK(n.status == DBG_E_NOSYM);
    CHECK(image[8] == 0x48 && image[9] == 0x83 && image[10] == 0xC0 && image[11] == 7);
    struct dby y;
    CHECK(dbg_symbolize(ldbg, base + 8, &y) == 1);
    CHECK(y.len == 6 && memcmp(y.name, "dbg_bp", 6) == 0 && y.offset == 0 && y.line == 5);
    CHECK(dbg_symbolize(ldbg, base + 10, &y) == 1);
    CHECK(y.len == 6 && memcmp(y.name, "dbg_bp", 6) == 0 && y.offset == 2);
    CHECK(dbg_symbolize(ldbg, base + 13, &y) == 1);
    CHECK(y.len == 9 && memcmp(y.name, "dbg_after", 9) == 0 && y.offset == 1 && y.line == 8);
    CHECK(dbg_symbolize(ldbg, base - 1, &y) == 0 && y.name == NULL);
    free(ws);
}

int main(void)
{
    table_tests();
    symbol_tests();
    if (fails) { fprintf(stderr, "debugger_bp_test: %d failures\n", fails); return 1; }
    puts("debugger_bp_test: ok");
    return 0;
}

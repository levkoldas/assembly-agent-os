/* Independent checks for asm_reloc_u64. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t offset;
    uint32_t symbol;
    uint32_t kind;
    int64_t addend;
} Ent;

typedef struct {
    uint64_t entries;
    uint64_t count;
    uint64_t capacity;
    uint64_t sorted;
    uint64_t failed;
} Rctx;

_Static_assert(sizeof(Rctx) == 40, "relocation context is 40 bytes");
_Static_assert(sizeof(Ent) == 24, "relocation entry is 24 bytes");

extern uint32_t asm_reloc_init(Rctx *c, Ent *entries, uint64_t capacity);
extern uint32_t asm_reloc_add(Rctx *c, uint64_t offset, uint32_t symbol,
                              uint32_t kind, int64_t addend);
extern uint32_t asm_reloc_sort(Rctx *c);
extern uint32_t asm_reloc_apply(Rctx *c, uint8_t *out, uint64_t out_len,
                                const uint64_t *symbols,
                                uint64_t symbol_count, uint64_t base);

enum { RL_ABS8 = 0, RL_ABS16 = 1, RL_ABS32 = 2, RL_ABS64 = 3,
       RL_PC32 = 4, RL_PC64 = 5, RL_ABS32S = 6 };
enum { RL_OK = 0, RL_EINVAL = 1, RL_EFULL = 2, RL_EOVERFLOW = 3,
       RL_ERANGE = 4, RL_EUNSORTED = 5, RL_EOVERLAP = 6, RL_EBADSYM = 7 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static void put_le64(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static void put_le32(uint8_t *p, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

int main(void)
{
    static const uint64_t syms[] = {
        0x1122334455667788ULL, 0x1000, 0xffff, 0, 0xff,
        0x7fffffffffffffffULL, 0x8000000000000000ULL, 0x100,
        0xffffffffffffffffULL, 0xffffffff80000000ULL
    };
    enum { NSYM = sizeof(syms) / sizeof(syms[0]) };
    Ent e[16];
    Rctx c;

    check(asm_reloc_init(&c, e, 16) == RL_OK, "init");
    check(asm_reloc_add(&c, 16, 1, RL_PC32, 4) == RL_OK, "add pc");
    check(asm_reloc_add(&c, 0, 0, RL_ABS64, 0) == RL_OK, "add abs64");
    check(asm_reloc_add(&c, 20, 3, RL_PC32, 0) == RL_OK, "add neg pc");
    check(asm_reloc_add(&c, 8, 1, RL_ABS32, 0x10) == RL_OK, "add abs32");
    check(asm_reloc_add(&c, 12, 2, RL_ABS16, 0) == RL_OK, "add abs16");
    check(asm_reloc_add(&c, 14, 4, RL_ABS8, 0) == RL_OK, "add abs8");
    check(c.count == 6, "count");
    check(asm_reloc_apply(&c, (uint8_t[32]){0}, 32, syms, NSYM, 0) ==
              RL_EUNSORTED,
          "apply before sort");
    check(asm_reloc_sort(&c) == RL_OK, "sort");
    for (uint64_t i = 1; i < c.count; i++)
        check(e[i - 1].offset < e[i].offset, "sorted order");

    uint8_t out[32];
    memset(out, 0xaa, sizeof(out));
    check(asm_reloc_apply(&c, out, sizeof(out), syms, NSYM, 0) == RL_OK, "apply");
    uint8_t want[32];
    memset(want, 0xaa, sizeof(want));
    put_le64(want + 0, 0x1122334455667788ULL);
    put_le32(want + 8, 0x1010);
    want[12] = 0xff;
    want[13] = 0xff;
    want[14] = 0xff;
    put_le32(want + 16, (uint32_t)(0x1000 + 4 - 16));
    put_le32(want + 20, (uint32_t)-20);
    check(memcmp(out, want, 32) == 0, "output bytes");

    /* Overlapping fields are rejected before writing. */
    Ent oe[4];
    Rctx oc;
    check(asm_reloc_init(&oc, oe, 4) == RL_OK, "overlap init");
    check(asm_reloc_add(&oc, 0, 0, RL_ABS64, 0) == RL_OK, "overlap a");
    check(asm_reloc_add(&oc, 4, 1, RL_ABS32, 0) == RL_OK, "overlap b");
    check(asm_reloc_sort(&oc) == RL_OK, "overlap sort");
    uint8_t keep[16];
    memset(keep, 0x5a, sizeof(keep));
    check(asm_reloc_apply(&oc, keep, sizeof(keep), syms, NSYM, 0) == RL_EOVERLAP,
          "overlap status");
    for (int i = 0; i < 16; i++)
        check(keep[i] == 0x5a, "overlap unchanged");

    /* A range failure in a later field leaves the whole output unchanged. */
    Ent re[4];
    Rctx rc;
    check(asm_reloc_init(&rc, re, 4) == RL_OK, "range init");
    check(asm_reloc_add(&rc, 0, 1, RL_ABS64, 0) == RL_OK, "range abs64");
    check(asm_reloc_add(&rc, 8, 7, RL_ABS8, 0) == RL_OK, "range abs8");
    check(asm_reloc_sort(&rc) == RL_OK, "range sort");
    memset(keep, 0x33, sizeof(keep));
    check(asm_reloc_apply(&rc, keep, sizeof(keep), syms, NSYM, 0) == RL_ERANGE,
          "range status");
    for (int i = 0; i < 16; i++)
        check(keep[i] == 0x33, "range unchanged");

    /* Arithmetic and symbol validation. */
    Ent xe[4];
    Rctx xc;
    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "overflow init");
    /* Symbol values are unsigned addresses: 2^63 - 1 + 1 is representable. */
    check(asm_reloc_add(&xc, 0, 5, RL_ABS64, 1) == RL_OK, "abs carry add");
    check(asm_reloc_sort(&xc) == RL_OK, "abs carry sort");
    memset(keep, 0, sizeof(keep));
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) == RL_OK &&
              keep[7] == 0x80 && keep[0] == 0,
          "abs 2^63");
    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "overflow init");
    check(asm_reloc_add(&xc, 0, 8, RL_ABS64, 1) == RL_OK, "overflow add");
    check(asm_reloc_sort(&xc) == RL_OK, "overflow sort");
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) ==
              RL_EOVERFLOW,
          "abs overflow past 2^64");
    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "negative init");
    check(asm_reloc_add(&xc, 0, 3, RL_ABS64, -1) == RL_OK, "negative add");
    check(asm_reloc_sort(&xc) == RL_OK, "negative sort");
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) == RL_ERANGE,
          "abs negative");

    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "pc overflow init");
    check(asm_reloc_add(&xc, 0, 6, RL_PC64, 0) == RL_OK, "pc overflow add");
    check(asm_reloc_sort(&xc) == RL_OK, "pc overflow sort");
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) ==
              RL_EOVERFLOW,
          "pc overflow");
    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "pc edge init");
    check(asm_reloc_add(&xc, 1, 6, RL_PC64, 0) == RL_OK, "pc edge add");
    check(asm_reloc_sort(&xc) == RL_OK, "pc edge sort");
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) == RL_OK,
          "pc 2^63 - 1");

    /* Signed 32-bit absolute fields and a nonzero base address. */
    {
        Ent se[4];
        Rctx sc;
        uint8_t sb[16];
        check(asm_reloc_init(&sc, se, 4) == RL_OK, "abs32s init");
        check(asm_reloc_add(&sc, 0, 9, RL_ABS32S, 0) == RL_OK, "abs32s low");
        check(asm_reloc_add(&sc, 4, 1, RL_ABS32S, -0x1001) == RL_OK,
              "abs32s neg");
        check(asm_reloc_add(&sc, 8, 1, RL_PC32, 0) == RL_OK, "pc32 base");
        check(asm_reloc_sort(&sc) == RL_OK, "abs32s sort");
        memset(sb, 0, sizeof(sb));
        /* syms[9] = 2^64 - 2^31 is an unsigned address, not -2^31, so a
           sign-extended 32-bit field cannot hold it. */
        check(asm_reloc_apply(&sc, sb, sizeof(sb), syms, NSYM, 0x400000) ==
                  RL_ERANGE && sc.failed == 0,
              "abs32s high address");
        check(asm_reloc_init(&sc, se, 4) == RL_OK, "abs32s init 2");
        check(asm_reloc_add(&sc, 4, 1, RL_ABS32S, -0x1001) == RL_OK,
              "abs32s neg 2");
        check(asm_reloc_add(&sc, 8, 1, RL_PC32, 0) == RL_OK, "pc32 base 2");
        check(asm_reloc_add(&sc, 12, 2, RL_ABS32S, 0x7fff0000) == RL_OK,
              "abs32s max");
        check(asm_reloc_sort(&sc) == RL_OK, "abs32s sort 2");
        check(asm_reloc_apply(&sc, sb, sizeof(sb), syms, NSYM, 0x400000) ==
                  RL_OK,
              "abs32s apply");
        uint8_t w[16] = {0};
        put_le32(w + 4, (uint32_t)-1);
        put_le32(w + 8, (uint32_t)(0x1000 - (0x400000 + 8)));
        put_le32(w + 12, 0x7fffffff);
        check(memcmp(sb, w, 16) == 0, "abs32s bytes");
        check(asm_reloc_init(&sc, se, 4) == RL_OK, "abs32s init 3");
        check(asm_reloc_add(&sc, 0, 4, RL_ABS8, 0) == RL_OK, "fail idx a");
        check(asm_reloc_add(&sc, 4, 2, RL_ABS32S, 0x7fff0001) == RL_OK,
              "fail idx b");
        check(asm_reloc_sort(&sc) == RL_OK, "fail idx sort");
        check(asm_reloc_apply(&sc, sb, sizeof(sb), syms, NSYM, 0) ==
                  RL_ERANGE && sc.failed == 1,
              "abs32s overflow index");
        check(asm_reloc_init(&sc, se, 4) == RL_OK, "pc base wrap init");
        check(asm_reloc_add(&sc, 8, 1, RL_PC32, 0) == RL_OK, "pc base wrap");
        check(asm_reloc_sort(&sc) == RL_OK, "pc base wrap sort");
        check(asm_reloc_apply(&sc, sb, sizeof(sb), syms, NSYM,
                              0xfffffffffffffffcULL) == RL_EOVERFLOW,
              "place wraps address space");
    }

    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "badsym init");
    check(asm_reloc_add(&xc, 0, 99, RL_ABS64, 0) == RL_OK, "badsym add");
    check(asm_reloc_sort(&xc) == RL_OK, "badsym sort");
    check(asm_reloc_apply(&xc, keep, sizeof(keep), syms, NSYM, 0) == RL_EBADSYM,
          "bad symbol");

    check(asm_reloc_init(&xc, xe, 4) == RL_OK, "kind init");
    check(asm_reloc_add(&xc, 0, 0, 7, 0) == RL_EINVAL, "bad kind");

    /* Capacity and header validation. */
    Ent one[1];
    Rctx fc;
    check(asm_reloc_init(&fc, one, 1) == RL_OK, "full init");
    check(asm_reloc_add(&fc, 0, 0, RL_ABS8, 0) == RL_OK, "full first");
    check(asm_reloc_add(&fc, 1, 0, RL_ABS8, 0) == RL_EFULL, "full second");
    check(asm_reloc_init(NULL, one, 1) == RL_EINVAL, "null ctx");
    check(asm_reloc_init(&fc, NULL, 1) == RL_EINVAL, "null entries");
    check(asm_reloc_init(&fc, one, 0) == RL_EINVAL, "zero cap");
    check(asm_reloc_init(&fc, one, 0x10000001) == RL_EINVAL, "large cap");
    fc.count = 2;
    check(asm_reloc_add(&fc, 0, 0, RL_ABS8, 0) == RL_EINVAL,
          "corrupt count");

    printf("asm_reloc_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

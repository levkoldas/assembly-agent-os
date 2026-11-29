/* asm_expr_i64: FASM expression semantics.
 *
 * Three independent checks:
 *   1. known answers recorded from flat assembler 1.73.35;
 *   2. a C reference evaluator (65-bit values in __int128) over random
 *      expressions;
 *   3. the real fasm binary as the oracle: every random expression the
 *      reference accepts is assembled by fasm ("dq (e)" and "dq (e) shr 64"
 *      for the sign word) and every random condition through "if", and the
 *      native evaluator must reproduce fasm's bytes exactly.
 * Plus symbol resolution, relocatable terms, local/anonymous names and
 * error statuses. */
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef __int128 i128;

typedef struct {
    const uint8_t *src;
    uint64_t len, pos, eof;
    void *tokens;
    uint64_t cap, count, mode;
} AL;

typedef struct {
    uint32_t start, length, kind, flags;
} Tok;

typedef struct {
    uint64_t buckets, bucket_count, entries, capacity, count;
} SM;

typedef struct {
    uint64_t hash, key;
    uint32_t length, flags;
    uint64_t value;
} SE;

/* Text view (asm_lex_u8.inc AT_*): offsets below split index src, the rest
   index arena + (offset - split). */
typedef struct {
    const uint8_t *src;
    uint64_t split;
    const uint8_t *arena;
    uint64_t len;
} View;

typedef struct {
    View text;
    const Tok *tokens;
    uint64_t count;
    SM *map;
    const uint8_t *scope;
    uint64_t scope_len;
    uint8_t *keybuf;
    uint64_t keycap;
    uint64_t here;
    uint32_t here_base;
    uint32_t anon;
    uint64_t value;
    uint64_t high;
    uint32_t base;
    uint32_t flags;
    uint32_t undef_tok;
    uint32_t err_tok;
} AX;

_Static_assert(sizeof(AX) == 136, "AX_SIZE");
_Static_assert(sizeof(SE) == 32, "strmap entry");

extern uint32_t asm_lex_u8(AL *ctx);
extern uint32_t asm_expr_eval(AX *ctx);
extern uint32_t asm_expr_cond(AX *ctx);
extern int64_t asm_expr_key(AX *ctx, uint64_t token, const uint8_t **key);
extern int64_t asm_expr_string(const View *text, const Tok *tok,
                               uint8_t *out, uint64_t cap);
extern uint32_t strmap_init(SM *m, uint32_t *buckets, uint64_t bucket_count,
                            SE *entries, uint64_t capacity);
extern uint32_t strmap_put(SM *m, const uint8_t *key, uint64_t length,
                           uint64_t value, uint32_t flags);

enum { EXPR_OK, EXPR_EINVAL, EXPR_ESYNTAX, EXPR_EOVER, EXPR_EDIV0,
       EXPR_EIDENT, EXPR_EDEPTH, EXPR_ERELOC };
enum { AXF_UNDEF = 1 };
enum { AXS_DEFINED = 0x10000, AXS_NEG = 0x20000 };
enum { T_SPACE = 1, T_NEWLINE, T_COMMENT, T_IDENT, T_NUMBER, T_STRING,
       T_PUNCT };

static int failures;

static void check(int ok, const char *what, const char *src)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s: %s\n", what, src);
        failures++;
    }
}

static Tok toks[4096];
static uint8_t keybuf[256];

static uint64_t lex(const char *s)
{
    AL a = {(const uint8_t *)s, strlen(s), 0, 1, toks, 4096, 0, 0};
    if (asm_lex_u8(&a) != 0)
        return 0;
    return a.count;
}

typedef struct {
    uint32_t status;
    i128 value;
    uint32_t base, flags;
} Res;

static Res run(const char *s, SM *map, int cond)
{
    AX x;
    memset(&x, 0, sizeof(x));
    x.text = (View){(const uint8_t *)s, strlen(s), NULL, strlen(s)};
    x.tokens = toks;
    x.count = lex(s);
    x.map = map;
    x.keybuf = keybuf;
    x.keycap = sizeof(keybuf);
    x.scope = (const uint8_t *)"outer";
    x.scope_len = 5;
    x.here = 0x40;
    x.here_base = 1;
    x.anon = 2;
    Res r;
    r.status = cond ? asm_expr_cond(&x) : asm_expr_eval(&x);
    r.value = (i128)(((unsigned __int128)x.high << 64) | x.value);
    r.base = x.base;
    r.flags = x.flags;
    return r;
}

/* ------------------------------------------------------------------ */
/* C reference: the grammar documented in asm_expr_i64.inc.           */

static const char *rp;
static int rerr;
static const i128 LIM = (i128)1 << 64;

static void skip(void)
{
    while (*rp == ' ')
        rp++;
}

static int word(const char *w)
{
    skip();
    size_t n = strlen(w);
    if (strncmp(rp, w, n) == 0 && !((rp[n] >= 'a' && rp[n] <= 'z') ||
                                     (rp[n] >= '0' && rp[n] <= '9'))) {
        rp += n;
        return 1;
    }
    return 0;
}

static int punct(char c)
{
    skip();
    if (*rp == c) {
        rp++;
        return 1;
    }
    return 0;
}

static i128 fit(i128 v)
{
    if (v < -LIM || v >= LIM) {
        if (!rerr)
            rerr = EXPR_EOVER;
        return 0;
    }
    return v;
}

static i128 r_sum(void);
static i128 r_term1(void);
static i128 r_term5(void);

static i128 r_operand(void)
{
    skip();
    if (punct('-'))
        return fit(-r_term1());
    if (punct('+'))
        return r_term5();
    if (punct('(')) {
        i128 v = r_sum();
        if (!punct(')') && !rerr)
            rerr = EXPR_ESYNTAX;
        return v;
    }
    if (*rp >= '0' && *rp <= '9') {
        unsigned __int128 v = 0;
        int base = 10;
        if (rp[0] == '0' && rp[1] == 'x') {
            rp += 2;
            base = 16;
        }
        while ((*rp >= '0' && *rp <= '9') || (*rp >= 'a' && *rp <= 'f')) {
            int d = *rp <= '9' ? *rp - '0' : *rp - 'a' + 10;
            v = v * base + d;
            rp++;
        }
        if (v >= ((unsigned __int128)1 << 64)) {
            if (!rerr)
                rerr = EXPR_EOVER;
            return 0;
        }
        return (i128)v;
    }
    if (!rerr)
        rerr = EXPR_ESYNTAX;
    return 0;
}

static i128 r_term5(void)
{
    if (word("not"))
        return ~r_term5();
    return r_operand();
}

static i128 r_shift(i128 a, i128 n, int left)
{
    if (n < 0) {
        n = -n;
        left = !left;
    }
    if (left) {
        if (a == 0 || n == 0)
            return a;
        i128 v = n < 64 ? (i128)((unsigned __int128)a << n) : 0;
        if (n >= 64 || (v >> n) != a || v <= -LIM || v >= LIM) {
            if (!rerr)
                rerr = EXPR_EOVER;
            return 0;
        }
        return v;
    }
    if (n > 127)
        return a < 0 ? -1 : 0;
    return a >> n;
}

static i128 r_term4(void)
{
    i128 v = r_term5();
    for (;;) {
        if (word("shl"))
            v = r_shift(v, r_term5(), 1);
        else if (word("shr"))
            v = r_shift(v, r_term5(), 0);
        else
            return v;
    }
}

static i128 r_term3(void)
{
    i128 v = r_term4();
    for (;;) {
        if (word("and"))
            v &= r_term4();
        else if (word("or"))
            v |= r_term4();
        else if (word("xor"))
            v ^= r_term4();
        else
            return v;
    }
}

static i128 r_div(i128 a, i128 b, int mod)
{
    if (a == -LIM || b == -LIM) {
        if (!rerr)
            rerr = EXPR_EOVER;
        return 0;
    }
    if (b == 0) {
        if (!rerr)
            rerr = EXPR_EDIV0;
        return 0;
    }
    return fit(mod ? a % b : a / b);
}

static i128 r_term2(void)
{
    i128 v = r_term3();
    while (word("mod"))
        v = r_div(v, r_term3(), 1);
    return v;
}

static i128 r_term1(void)
{
    i128 v = r_term2();
    for (;;) {
        if (punct('*')) {
            i128 b = r_term2();
            /* FASM multiplies 64-bit magnitudes with a separate sign */
            if (v == -LIM || b == -LIM) {
                if (!rerr)
                    rerr = EXPR_EOVER;
                v = 0;
                continue;
            }
            unsigned __int128 ma = v < 0 ? -(unsigned __int128)v : (unsigned __int128)v;
            unsigned __int128 mb = b < 0 ? -(unsigned __int128)b : (unsigned __int128)b;
            unsigned __int128 m = ma * mb;
            if (m >= ((unsigned __int128)1 << 64)) {
                if (!rerr)
                    rerr = EXPR_EOVER;
                v = 0;
            } else {
                v = (v < 0) != (b < 0) ? -(i128)m : (i128)m;
            }
        } else if (punct('/')) {
            v = r_div(v, r_term2(), 0);
        } else {
            return v;
        }
    }
}

static i128 r_sum(void)
{
    i128 v = r_term1();
    for (;;) {
        if (punct('+'))
            v = fit(v + r_term1());
        else if (punct('-'))
            v = fit(v - r_term1());
        else
            return v;
    }
}

static int reference(const char *s, i128 *out)
{
    rp = s;
    rerr = 0;
    i128 v = r_sum();
    skip();
    if (!rerr && *rp)
        rerr = EXPR_ESYNTAX;
    *out = v;
    return rerr;
}

/* ------------------------------------------------------------------ */

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

/* out = a b c, truncated to a literal "1" when it would not fit */
static void cat3(char *out, size_t cap, const char *a, const char *b,
                 const char *c)
{
    size_t la = strlen(a), lb = strlen(b), lc = strlen(c);
    if (la + lb + lc + 1 > cap) {
        memcpy(out, "1", 2);
        return;
    }
    memcpy(out, a, la);
    memcpy(out + la, b, lb);
    memcpy(out + la + lb, c, lc + 1);
}

static void gen(char *out, size_t cap, int depth)
{
    static const char *const big[] = {
        "0xffffffffffffffff", "0x8000000000000000", "0x7fffffffffffffff",
        "0x100000000", "0xffffffff", "18446744073709551615", "4096"};
    static const char *const bin[] = {" + ", " - ", " * ", " / ", " mod ",
                                      " and ", " or ", " xor ", " shl ",
                                      " shr "};
    char a[512], b[512];
    unsigned k = (unsigned)(rnd() % (depth > 3 ? 3 : 9));
    if (k <= 1) {
        if (rnd() % 6 == 0)
            snprintf(out, cap, "%s", big[rnd() % 7]);
        else if (rnd() % 3 == 0)
            snprintf(out, cap, "0x%llx", (unsigned long long)(rnd() % 4096));
        else
            snprintf(out, cap, "%llu", (unsigned long long)(rnd() % 100));
        return;
    }
    if (k == 2) {
        gen(a, sizeof(a), depth + 1);
        cat3(out, cap, "(", a, ")");
        return;
    }
    if (k == 3) {
        gen(a, sizeof(a), depth + 1);
        static const char *const un[] = {"-", "+", "not "};
        cat3(out, cap, un[rnd() % 3], a, "");
        return;
    }
    gen(a, sizeof(a), depth + 1);
    unsigned op = (unsigned)(rnd() % 10);
    if (op >= 8) {
        /* small (possibly negative) shift counts */
        int n = (int)(rnd() % 70) - 4;
        snprintf(b, sizeof(b), n < 0 ? "(%d)" : "%d", n);
    } else {
        gen(b, sizeof(b), depth + 1);
    }
    char ab[1100];
    cat3(ab, sizeof(ab), a, bin[op], "");
    cat3(out, cap, ab, b, "");
}

static void known(const char *s, int status, i128 value)
{
    Res r = run(s, NULL, 0);
    check(r.status == (uint32_t)status, "known status", s);
    if (status == EXPR_OK)
        check(r.value == value && r.base == 0, "known value", s);
    i128 rv;
    int rs = reference(s, &rv);
    check(rs == status && (status != EXPR_OK || rv == value),
          "reference agrees with fasm record", s);
}

/* Run fasm over a source; return the output bytes (malloc) or NULL. */
static uint8_t *fasm_run(const char *src, size_t *out_len)
{
    char dir[] = "/tmp/asm_expr_testXXXXXX";
    if (!mkdtemp(dir))
        return NULL;
    char in[128], outp[128], cmd[512];
    snprintf(in, sizeof(in), "%s/e.asm", dir);
    snprintf(outp, sizeof(outp), "%s/e.bin", dir);
    FILE *f = fopen(in, "w");
    if (!f)
        return NULL;
    fputs(src, f);
    fclose(f);
    snprintf(cmd, sizeof(cmd), "fasm -m 65536 %s %s > %s/log 2>&1", in, outp,
             dir);
    int rc = system(cmd);
    uint8_t *buf = NULL;
    if (rc == 0) {
        f = fopen(outp, "rb");
        if (f) {
            fseek(f, 0, SEEK_END);
            long n = ftell(f);
            fseek(f, 0, SEEK_SET);
            buf = malloc(n ? (size_t)n : 1);
            if (buf && fread(buf, 1, (size_t)n, f) == (size_t)n)
                *out_len = (size_t)n;
            fclose(f);
        }
    } else {
        snprintf(cmd, sizeof(cmd), "cat %s/log >&2", dir);
        if (system(cmd) != 0)
            fprintf(stderr, "fasm failed\n");
    }
    snprintf(cmd, sizeof(cmd), "rm -rf %s", dir);
    if (system(cmd) != 0)
        fprintf(stderr, "cleanup failed\n");
    return buf;
}

int main(void)
{
    /* Known answers recorded from fasm 1.73.35 ("dq e"). */
    known("1 + 2 shl 3", EXPR_OK, 17);
    known("2 * 3 mod 4", EXPR_OK, 6);
    known("7 and 3 + 1", EXPR_OK, 4);
    known("1 shl 2 * 3", EXPR_OK, 12);
    known("not 0 and 0xf", EXPR_OK, 15);
    known("-7 / 2", EXPR_OK, -3);
    known("-7 mod 2", EXPR_OK, -1);
    known("6 xor 3 or 8", EXPR_OK, 13);
    known("1 or 2 and 4", EXPR_OK, 0);
    known("-1 shr 60", EXPR_OK, 0);
    known("-1 and 3", EXPR_OK, -1);
    known("not 1 shl 1", EXPR_OK, -4);
    known("- 1 * 2 + 3", EXPR_OK, 1);
    known("2 * -3 shl 1", EXPR_OK, -12);
    known("(-8) shr 1", EXPR_OK, -4);
    known("0xffffffffffffffff shr 4", EXPR_OK, 0x0fffffffffffffffLL);
    known("0xffffffffffffffff / 2", EXPR_OK, 0x7fffffffffffffffLL);
    known("not 0xffffffffffffffff", EXPR_OK, -LIM);
    known("0x7fffffffffffffff + 1", EXPR_OK, (i128)1 << 63);
    known("1 shl -1", EXPR_OK, 0);
    known("1 shl not -3", EXPR_OK, 4);
    known("0xffffffffffffffff + 1", EXPR_EOVER, 0);
    known("(not 0xffffffffffffffff) shr 1", EXPR_OK, -((i128)1 << 63));
    known("(not 0xffffffffffffffff) shl 0", EXPR_OK, -LIM);
    known("(not 0xffffffffffffffff) * 0", EXPR_EOVER, 0);
    known("5 / (not 0xffffffffffffffff)", EXPR_EOVER, 0);
    known("(not 0xffffffffffffffff) mod 3", EXPR_EOVER, 0);
    known("0x8000000000000000 * -2", EXPR_EOVER, 0);
    known("0xffffffffffffffff * -1", EXPR_OK, -(i128)0xffffffffffffffffULL);
    known("-0xffffffffffffffff mod 7", EXPR_OK, -1);
    known("-1 shl 64", EXPR_EOVER, 0);
    known("-1 shl 63", EXPR_OK, -((i128)1 << 63));
    known("(-1) shr 200", EXPR_OK, -1);
    known("8 / +4 / 2", EXPR_OK, 1);
    known("8 / -4 / 2", EXPR_OK, -4);
    known("not +1 and 3", EXPR_OK, 2);
    known("1 shl -2 shl 1", EXPR_OK, 0);
    known("0 or -2 / 2", EXPR_OK, -1);
    known("5 shl 64", EXPR_EOVER, 0);
    known("1 / 0", EXPR_EDIV0, 0);
    known("1 +", EXPR_ESYNTAX, 0);
    known("(1", EXPR_ESYNTAX, 0);
    known("1 2", EXPR_ESYNTAX, 0);
    known("18446744073709551616", EXPR_EOVER, 0);

    /* Literal forms. */
    static const struct { const char *s; uint64_t v; } lits[] = {
        {"10h", 16}, {"0FFh", 255}, {"1010b", 10}, {"17o", 15}, {"17q", 15},
        {"12d", 12}, {"0x_10", 0}, {"$1f", 31}, {"'ab'", 0x6261},
        {"'it''s'", 0x73277469}, {"\"A\"", 65}};
    for (size_t i = 0; i < sizeof(lits) / sizeof(lits[0]); i++) {
        Res r = run(lits[i].s, NULL, 0);
        if (i == 6)
            check(r.status == EXPR_ESYNTAX, "underscore digits", lits[i].s);
        else
            check(r.status == EXPR_OK && r.value == (i128)lits[i].v,
                  "literal", lits[i].s);
    }
    /* fasm rejects a 0b prefix; it is not a binary literal. */
    check(run("0b101", NULL, 0).status == EXPR_ESYNTAX, "0b prefix", "0b101");
    check(run("'123456789'", NULL, 0).status == EXPR_EOVER, "long string",
          "'123456789'");
    check(run("'open", NULL, 0).status == EXPR_ESYNTAX, "open string",
          "'open");
    check(run("1 2h", NULL, 0).status == EXPR_ESYNTAX, "trailing", "1 2h");
    check(run("1g", NULL, 0).status == EXPR_ESYNTAX, "bad digit", "1g");
    {
        char deep[256];
        int n = 0;
        for (int i = 0; i < 40; i++)
            deep[n++] = '(';
        deep[n++] = '1';
        for (int i = 0; i < 40; i++)
            deep[n++] = ')';
        deep[n] = 0;
        check(run(deep, NULL, 0).status == EXPR_EDEPTH, "depth limit", deep);
    }

    /* Symbols, relocatable terms and names. */
    static uint32_t buckets[64];
    static SE entries[32];
    SM map;
    check(strmap_init(&map, buckets, 64, entries, 32) == 0, "map init", "");
    strmap_put(&map, (const uint8_t *)"lab", 3, 0x100, 1 | AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"lab2", 4, 0x180, 1 | AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"dat", 3, 0x10, 2 | AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"k", 1, 7, AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"neg", 3, (uint64_t)-5,
               AXS_DEFINED | AXS_NEG);
    strmap_put(&map, (const uint8_t *)"fwd", 3, 0, 0);
    strmap_put(&map, (const uint8_t *)"outer.loop", 10, 0x44,
               1 | AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"@@2", 3, 0x30, 1 | AXS_DEFINED);
    strmap_put(&map, (const uint8_t *)"@@3", 3, 0x50, 1 | AXS_DEFINED);
    struct { const char *s; int st; int64_t v; uint32_t base; } sy[] = {
        {"lab2 - lab", EXPR_OK, 0x80, 0},
        {"lab + 4", EXPR_OK, 0x104, 1},
        {"4 + lab - k", EXPR_OK, 0xfd, 1},
        {"lab + lab2 - lab", EXPR_OK, 0x180, 1},
        {"(lab2 - lab) * k", EXPR_OK, 0x380, 0},
        {"lab * 2 - lab2", EXPR_OK, 0x80, 1},
        {"neg", EXPR_OK, -5, 0},
        {"neg * neg", EXPR_OK, 25, 0},
        {"$", EXPR_OK, 0x40, 1},
        {"$ - $$", EXPR_OK, 0x40, 0},
        {"lab - $", EXPR_OK, 0xc0, 0},
        {".loop", EXPR_OK, 0x44, 1},
        {"@b", EXPR_OK, 0x30, 1},
        {"@F - @r", EXPR_OK, 0x20, 0},
        {"lab + dat", EXPR_ERELOC, 0, 0},
        {"lab * 2", EXPR_ERELOC, 0, 0},
        {"lab shl 1", EXPR_ERELOC, 0, 0},
        {"lab / 2", EXPR_ERELOC, 0, 0},
        {"dat - lab", EXPR_ERELOC, 0, 0},
        {"k - lab", EXPR_ERELOC, 0, 0},
    };
    for (size_t i = 0; i < sizeof(sy) / sizeof(sy[0]); i++) {
        Res r = run(sy[i].s, &map, 0);
        check(r.status == (uint32_t)sy[i].st, "symbol status", sy[i].s);
        if (sy[i].st == EXPR_OK)
            check(r.value == sy[i].v && r.base == sy[i].base &&
                      r.flags == 0,
                  "symbol value", sy[i].s);
    }
    Res u = run("fwd + 1 / 0", &map, 0);
    check(u.status == EXPR_OK && (u.flags & AXF_UNDEF), "undefined suppresses",
          "fwd + 1 / 0");
    u = run("missing", &map, 0);
    check(u.status == EXPR_OK && (u.flags & AXF_UNDEF) && u.value == 0,
          "missing symbol", "missing");
    u = run("missing +", &map, 0);
    check(u.status == EXPR_ESYNTAX, "undefined keeps syntax", "missing +");
    check(run("mod", &map, 0).status == EXPR_ESYNTAX, "reserved word", "mod");
    check(run("AND", &map, 0).status == EXPR_ESYNTAX, "reserved uppercase",
          "AND");
    check(run("2 SHL 2", &map, 0).value == 8, "uppercase operator",
          "2 SHL 2");

    /* asm_expr_key: the naming rule shared with label definitions. */
    {
        AX x;
        memset(&x, 0, sizeof(x));
        const char *s = ".x ..g @f plain";
        x.text = (View){(const uint8_t *)s, strlen(s), NULL, strlen(s)};
        x.tokens = toks;
        x.count = lex(s);
        x.scope = (const uint8_t *)"fn";
        x.scope_len = 2;
        x.keybuf = keybuf;
        x.keycap = sizeof(keybuf);
        x.anon = 41;
        const uint8_t *k = NULL;
        int64_t n = asm_expr_key(&x, 0, &k);
        check(n == 4 && memcmp(k, "fn.x", 4) == 0, "key local", s);
        n = asm_expr_key(&x, 2, &k);
        check(n == 3 && memcmp(k, "..g", 3) == 0, "key dotdot", s);
        n = asm_expr_key(&x, 4, &k);
        check(n == 4 && memcmp(k, "@@42", 4) == 0, "key anon fwd", s);
        n = asm_expr_key(&x, 6, &k);
        check(n == 5 && memcmp(k, "plain", 5) == 0, "key plain", s);
        check(asm_expr_key(&x, 1, &k) == -1, "key on space", s);
        x.keycap = 3;
        check(asm_expr_key(&x, 0, &k) == -1, "key buffer", s);
    }

    /* Tokens in the arena half of the text view (generated names): keys,
       local scoping and evaluation read them there, and a span past the
       view's end is refused. */
    {
        static const char src[] = "lab + ";
        static const char arena[] = "pad.y?1F";
        static Tok at[4];
        uint64_t split = sizeof src - 1;
        at[0] = (Tok){0, 3, T_IDENT, 0};
        at[1] = (Tok){3, 1, T_SPACE, 0};
        at[2] = (Tok){4, 1, T_PUNCT, 0};
        at[3] = (Tok){(uint32_t)split + 3, 5, T_IDENT, 0};   /* ".y?1F" */
        AX x;
        memset(&x, 0, sizeof(x));
        x.text = (View){(const uint8_t *)src, split, (const uint8_t *)arena,
                        split + sizeof arena - 1};
        x.tokens = at;
        x.count = 4;
        x.map = &map;
        x.scope = (const uint8_t *)"fn";
        x.scope_len = 2;
        x.keybuf = keybuf;
        x.keycap = sizeof(keybuf);
        strmap_put(&map, (const uint8_t *)"fn.y?1F", 7, 0x30, AXS_DEFINED);
        const uint8_t *k = NULL;
        int64_t n = asm_expr_key(&x, 3, &k);
        check(n == 7 && memcmp(k, "fn.y?1F", 7) == 0, "arena key", arena);
        uint32_t st = asm_expr_eval(&x);
        check(st == EXPR_OK && x.value == 0x100 + 0x30 && x.base == 1,
              "arena eval", arena);
        x.text.len = split + 4;
        check(asm_expr_eval(&x) == EXPR_EINVAL, "arena span past end", arena);
        x.text = (View){(const uint8_t *)src, split, NULL, split + 8};
        check(asm_expr_eval(&x) == EXPR_EINVAL, "null arena", arena);
    }

    /* asm_expr_string */
    {
        const char *s = "'a''b' \"x\" 'bad";
        uint64_t n = lex(s);
        uint8_t out[8];
        View v = {(const uint8_t *)s, strlen(s), NULL, strlen(s)};
        check(n == 5, "string lex", s);
        check(asm_expr_string(&v, &toks[0], out, 8) == 3 &&
                  memcmp(out, "a'b", 3) == 0,
              "string decode", s);
        check(asm_expr_string(&v, &toks[0], out, 2) == -1,
              "string cap", s);
        check(asm_expr_string(&v, &toks[4], out, 8) == -1,
              "string open", s);
        check(asm_expr_string(&v, &toks[1], out, 8) == -1,
              "not a string", s);
    }

    /* Conditions. */
    struct { const char *s; int st; int v; } cs[] = {
        {"1 | 0 & 0", EXPR_OK, 0},
        {"~ 1 = 2", EXPR_OK, 1},
        {"2 >= 2", EXPR_OK, 1},
        {"2 <> 2", EXPR_OK, 0},
        {"1 <> 2", EXPR_OK, 1},
        {"3 <= 2", EXPR_OK, 0},
        {"0xffffffffffffffff > 0", EXPR_OK, 1},
        {"-1 < 0", EXPR_OK, 1},
        {"0xffffffffffffffff = -1", EXPR_OK, 0},
        {"defined lab", EXPR_OK, 1},
        {"defined fwd", EXPR_OK, 0},
        {"defined missing", EXPR_OK, 0},
        {"~defined missing & defined .loop", EXPR_OK, 1},
        {"(1 = 1 | 0) & (2 > 1)", EXPR_OK, 1},
        {"(1 + 1) = 2", EXPR_OK, 1},
        {"lab2 > lab", EXPR_OK, 1},
        {"lab = 0x100", EXPR_ERELOC, 0},
        {"lab", EXPR_ERELOC, 0},
        {"k", EXPR_OK, 1},
        {"k - 7", EXPR_OK, 0},
        {"fwd = 0", EXPR_OK, 0},
        {"1 >< 2", EXPR_ESYNTAX, 0},
        {"1 = = 1", EXPR_ESYNTAX, 0},
        {"(1 = 1", EXPR_ESYNTAX, 0},
        {"defined 1", EXPR_ESYNTAX, 0},
    };
    for (size_t i = 0; i < sizeof(cs) / sizeof(cs[0]); i++) {
        Res r = run(cs[i].s, &map, 1);
        check(r.status == (uint32_t)cs[i].st, "cond status", cs[i].s);
        if (cs[i].st == EXPR_OK)
            check(r.value == cs[i].v, "cond value", cs[i].s);
    }

    /* Random expressions: native vs C reference, then vs real fasm. */
    enum { N = 1500 };
    static char exprs[N][600];
    static Res got[N];
    static i128 refv[N];
    static int refs[N];
    size_t srccap = 64 + (size_t)N * 1300;
    char *fsrc = malloc(srccap);
    size_t flen = 0;
    int ok_count = 0;
    flen += (size_t)snprintf(fsrc + flen, srccap - flen, "use64\n");
    for (int i = 0; i < N; i++) {
        gen(exprs[i], sizeof(exprs[i]), 0);
        refs[i] = reference(exprs[i], &refv[i]);
        got[i] = run(exprs[i], NULL, 0);
        check(got[i].status == (uint32_t)refs[i], "random status", exprs[i]);
        if (refs[i] == EXPR_OK) {
            check(got[i].value == refv[i], "random value", exprs[i]);
            flen += (size_t)snprintf(fsrc + flen, srccap - flen,
                                     "dq (%s)\ndq (%s) shr 64\n", exprs[i],
                                     exprs[i]);
            ok_count++;
        }
    }
    size_t blen = 0;
    uint8_t *bin = fasm_run(fsrc, &blen);
    check(bin != NULL && blen == (size_t)ok_count * 16, "fasm oracle run", "");
    if (bin && blen == (size_t)ok_count * 16) {
        size_t at = 0;
        for (int i = 0; i < N; i++) {
            if (refs[i] != EXPR_OK)
                continue;
            uint64_t lo, hi;
            memcpy(&lo, bin + at, 8);
            memcpy(&hi, bin + at + 8, 8);
            at += 16;
            i128 fv = (i128)(((unsigned __int128)hi << 64) | lo);
            check(got[i].value == fv, "fasm oracle value", exprs[i]);
        }
    }
    free(bin);

    /* Random conditions against fasm "if". */
    flen = (size_t)snprintf(fsrc, srccap, "use64\n");
    static char conds[400][2600];
    static int cval[400];
    int nc = 0;
    static const char *const rel[] = {" = ", " < ", " > ", " <= ", " >= ",
                                      " <> "};
    for (int i = 0; i < N && nc < 400; i++) {
        if (refs[i] != EXPR_OK)
            continue;
        int j = (int)(rnd() % N);
        if (refs[j] != EXPR_OK)
            continue;
        const char *r = rel[rnd() % 6];
        char lhs[1300], rhs[1300];
        cat3(lhs, sizeof(lhs), exprs[i], r, exprs[j]);
        if (rnd() % 3 == 0) {
            cat3(rhs, sizeof(rhs), exprs[j], " = ", exprs[i]);
            char t[2600];
            cat3(t, sizeof(t), "~(", lhs, ") | ");
            cat3(conds[nc], sizeof(conds[nc]), t, rhs, "");
        } else {
            cat3(conds[nc], sizeof(conds[nc]), lhs, "", "");
        }
        Res c = run(conds[nc], NULL, 1);
        check(c.status == EXPR_OK, "random cond status", conds[nc]);
        cval[nc] = (int)c.value;
        flen += (size_t)snprintf(fsrc + flen, srccap - flen,
                                 "if %s\ndb 1\nelse\ndb 0\nend if\n",
                                 conds[nc]);
        nc++;
    }
    bin = fasm_run(fsrc, &blen);
    check(bin != NULL && blen == (size_t)nc, "fasm cond oracle run", "");
    if (bin && blen == (size_t)nc)
        for (int i = 0; i < nc; i++)
            check(bin[i] == cval[i], "fasm cond oracle", conds[i]);
    free(bin);
    free(fsrc);

    printf("asm_expr_i64: %s (%d fasm-checked expressions, %d conditions)\n",
           failures ? "FAIL" : "all tests passed", ok_count, nc);
    return failures ? 1 : 0;
}

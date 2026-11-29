/* layer_audit.c - whole-image ownership and dependency audit.
 *
 * Usage: layer_audit --entry SYMBOL --ldscript FILE [--image OBJ]...
 *                    [--variant VAR=SRC]... <object>...
 *
 * Every object named on the command line is a built prerequisite of the
 * Make rule; nothing is discovered by wildcard. For each object `nm` gives
 * its defined and undefined global symbols. --image names the objects
 * linked into the production image (each must also be an audited object)
 * and --ldscript the image's linker script, whose `NAME = expr;`
 * assignments define symbols for the image;
 * --variant names a tests/ object assembled from the source of SRC with
 * different defines. The audit fails when:
 *
 *  1. an undefined symbol resolves to an object in a layer the importer may
 *     not depend on (docs/architecture.md "Dependency direction");
 *  2. two objects in one link set define the same global symbol;
 *  3. a library module is not linked by any tests/ target (from `make -qp`);
 *  4. an object file anywhere in the tree has no source (.asm or .c);
 *  5. a library object defines writable data (libraries own no mutable
 *     global state);
 *  6. a production image object is not reachable from the image entry
 *     symbol through resolved undefined-symbol references, or an image
 *     object's undefined symbol is defined by no image object.
 *
 * Rule 6 is the static whole-image composition check: kernel.elf links
 * only what kmain's call graph needs, so catalog-only modules are linked by
 * their tests alone. Reachability is a breadth-first search over the
 * object graph, O(objects + references) with binary-searched definitions.
 *
 * Objects under tests/ are test doubles and boot checks: they are excluded
 * from ownership and direction checks but count as test links; a variant
 * test link counts for its source object.
 *
 * IRQ vector-state mode:
 *
 *   layer_audit --irq-sse ELF [--root SYM]... [--allow-indirect SYM]...
 *               [--fpu-switch SYM]...
 *
 * irq_common (platform/cpu.asm) saves no SSE/x87 state, so nothing an IRQ
 * runs may touch it. The audit disassembles the linked image
 * (`objdump -d --no-show-raw-insn -w`) and walks control flow from the
 * root symbols at instruction granularity: fall-through, direct jumps and
 * branches stay in the current function; a direct call starts the callee
 * as a function of its own (attributing instructions to functions and
 * recording the first call chain for the report). Linked addresses make
 * private FASM labels reachable without symbols. It fails on:
 *
 *  7a. a reachable instruction naming an x87/MMX/SSE/AVX register or an
 *      x87/FXSAVE/XSAVE/MXCSR/EMMS mnemonic, except XSAVEOPT64/XRSTOR64/VZERO* in
 *      a --fpu-switch function (ctx_switch saves and loads task state);
 *  7b. a reachable indirect call or jump outside an --allow-indirect
 *      function (its possible targets must themselves be roots);
 *  7c. a branch into a non-instruction address or an undecodable byte;
 *  7d. a root or allowance symbol missing from the image, or an allowance
 *      that matched nothing (stale).
 *
 * The walk is O(instructions) with binary-searched branch targets.
 */
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include <ftw.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

enum layer { L_LIB, L_PLATFORM, L_DRIVER, L_RUNTIME, L_APPS, L_SYSTEM, L_BOOT, L_TEST, L_COUNT };

static const char *layer_name[L_COUNT] = {
    "library", "platform", "driver", "runtime", "apps", "system", "boot", "test",
};

/* allowed[importer][owner]: the downward edges of the dependency graph.
 * system/ and apps/ form the top composition tier: the root composes
 * applications, and applications call whole-image services (lifecycle
 * requests, the toolchain, the HTTPS client) that live beside it. */
static const int allowed[L_COUNT][L_COUNT] = {
    /*            lib plat drv run app sys boot test */
    [L_LIB]      = {1,  0,   0,  0,  0,  0,  0,   0},
    [L_PLATFORM] = {1,  1,   0,  1,  0,  0,  0,   0},
    [L_DRIVER]   = {1,  1,   1,  1,  0,  0,  0,   0},
    [L_RUNTIME]  = {1,  1,   1,  1,  0,  0,  0,   0},
    [L_APPS]     = {1,  1,   1,  1,  1,  1,  0,   0},
    [L_SYSTEM]   = {1,  1,   1,  1,  1,  1,  0,   0},
    [L_BOOT]     = {1,  1,   1,  1,  1,  1,  1,   0},
    [L_TEST]     = {1,  1,   1,  1,  1,  1,  1,   1},
};

static int layer_of(const char *path)
{
    static const struct { const char *prefix; int layer; } map[] = {
        {"lib/", L_LIB},         {"platform/", L_PLATFORM}, {"drivers/", L_DRIVER},
        {"runtime/", L_RUNTIME}, {"apps/", L_APPS},         {"system/", L_SYSTEM},
        {"boot/", L_BOOT},       {"tests/", L_TEST},
    };
    for (size_t i = 0; i < sizeof map / sizeof *map; i++)
        if (strncmp(path, map[i].prefix, strlen(map[i].prefix)) == 0)
            return map[i].layer;
    return -1;
}

static void *xrealloc(void *p, size_t n)
{
    p = realloc(p, n);
    if (!p) {
        perror("layer_audit");
        exit(2);
    }
    return p;
}

static char *xstrdup(const char *s)
{
    char *d = xrealloc(NULL, strlen(s) + 1);
    strcpy(d, s);
    return d;
}

struct sym {
    char *name;
    int obj;
    char type;
};

struct objinfo {
    const char *path;
    int layer;
    int image;
    struct sym *undef;
    size_t nundef;
};

static struct sym *defs;
static size_t ndefs, capdefs;
static struct objinfo *objs;
static int nobjs;
static int failures;

static void fail(const char *fmt, const char *a, const char *b, const char *c)
{
    fprintf(stderr, "FAIL: ");
    fprintf(stderr, fmt, a, b, c);
    fputc('\n', stderr);
    failures++;
}

static void load_nm(int oi)
{
    char cmd[4096];
    snprintf(cmd, sizeof cmd, "nm -P '%s'", objs[oi].path);
    FILE *p = popen(cmd, "r");
    if (!p) {
        perror("popen");
        exit(2);
    }
    char line[4096];
    size_t capu = 0;
    while (fgets(line, sizeof line, p)) {
        char name[2048], type;
        if (sscanf(line, "%2047s %c", name, &type) != 2)
            continue;
        if (type == 'U') {
            if (objs[oi].nundef == capu) {
                capu = capu ? capu * 2 : 32;
                objs[oi].undef = xrealloc(objs[oi].undef, capu * sizeof(struct sym));
            }
            objs[oi].undef[objs[oi].nundef++] = (struct sym){xstrdup(name), oi, type};
        } else if (strchr("TDBRVWG", type) || type == 'A') {
            /* Global definitions only: nm prints local symbols lower case. */
            if (ndefs == capdefs) {
                capdefs = capdefs ? capdefs * 2 : 1024;
                defs = xrealloc(defs, capdefs * sizeof *defs);
            }
            defs[ndefs++] = (struct sym){xstrdup(name), oi, type};
        }
    }
    if (pclose(p) != 0) {
        fprintf(stderr, "layer_audit: nm failed for %s\n", objs[oi].path);
        exit(2);
    }
}

static int cmp_def(const void *a, const void *b)
{
    const struct sym *x = a, *y = b;
    int c = strcmp(x->name, y->name);
    return c ? c : x->obj - y->obj;
}

static const struct sym *find_def(const char *name, size_t *count)
{
    size_t lo = 0, hi = ndefs;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (strcmp(defs[mid].name, name) < 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    size_t n = 0;
    while (lo + n < ndefs && strcmp(defs[lo + n].name, name) == 0)
        n++;
    *count = n;
    return n ? &defs[lo] : NULL;
}

/* Objects linked by some tests/ target, from Make's database. */
static char **tested;
static size_t ntested, captested;

static void load_test_links(void)
{
    FILE *p = popen("env -u MAKEFLAGS -u MFLAGS make -qp -f Makefile Makefile 2>/dev/null", "r");
    if (!p) {
        perror("popen");
        exit(2);
    }
    size_t cap = 1 << 16;
    char *line = xrealloc(NULL, cap);
    ssize_t len;
    while ((len = getline(&line, &cap, p)) > 0) {
        if (strncmp(line, "tests/", 6) != 0)
            continue;
        char *colon = strchr(line, ':');
        if (!colon || colon[1] == '=')
            continue;
        char *bar = strchr(colon, '|');
        if (bar)
            *bar = 0;
        char *save = NULL;
        for (char *t = strtok_r(colon + 1, " \t\n", &save); t; t = strtok_r(NULL, " \t\n", &save)) {
            size_t tl = strlen(t);
            if (tl > 2 && strcmp(t + tl - 2, ".o") == 0) {
                if (ntested == captested) {
                    captested = captested ? captested * 2 : 256;
                    tested = xrealloc(tested, captested * sizeof *tested);
                }
                tested[ntested++] = xstrdup(t);
            }
        }
    }
    free(line);
    /* make -q exits 1 when the goal is out of date; only the database matters. */
    pclose(p);
    if (ntested == 0) {
        fprintf(stderr, "layer_audit: no test links found in make database\n");
        exit(2);
    }
}

/* --variant VAR=SRC pairs: tests/ objects assembled from SRC's source. */
static char **variant_obj, **variant_src;
static int nvariants;

static int is_tested(const char *obj)
{
    for (size_t i = 0; i < ntested; i++) {
        if (strcmp(tested[i], obj) == 0)
            return 1;
        for (int v = 0; v < nvariants; v++)
            if (strcmp(variant_src[v], obj) == 0 && strcmp(variant_obj[v], tested[i]) == 0)
                return 1;
    }
    return 0;
}

/* Symbols assigned by the image linker script (`NAME = expr;`). */
static char **ld_syms;
static size_t nld_syms;

static void load_ldscript(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) {
        perror(path);
        exit(2);
    }
    ld_syms = xrealloc(NULL, 256 * sizeof *ld_syms);
    char line[1024];
    while (fgets(line, sizeof line, f)) {
        char name[256], eq;
        if (sscanf(line, " %255[A-Za-z0-9_.] %c", name, &eq) == 2 && eq == '=' &&
            strcmp(name, ".") != 0) {
            if (nld_syms == 256) {
                fprintf(stderr, "layer_audit: too many linker-script symbols\n");
                exit(2);
            }
            ld_syms[nld_syms++] = xstrdup(name);
        }
    }
    fclose(f);
}

static int is_ld_sym(const char *name)
{
    for (size_t i = 0; i < nld_syms; i++)
        if (strcmp(ld_syms[i], name) == 0)
            return 1;
    return 0;
}

/* 6. every image object is reachable from the entry symbol. */
static size_t check_image(const char *entry, size_t *unresolved)
{
    int *queue = xrealloc(NULL, (size_t)nobjs * sizeof *queue);
    char *seen = xrealloc(NULL, (size_t)nobjs);
    memset(seen, 0, (size_t)nobjs);
    int head = 0, tail = 0;
    size_t n;
    const struct sym *d = find_def(entry, &n);
    for (size_t k = 0; k < n; k++)
        if (objs[d[k].obj].image && !seen[d[k].obj]) {
            seen[d[k].obj] = 1;
            queue[tail++] = d[k].obj;
        }
    if (tail == 0) {
        fail("image entry symbol %s is defined by no image object%s%s", entry, "", "");
        free(queue);
        free(seen);
        return 0;
    }
    *unresolved = 0;
    while (head < tail) {
        int oi = queue[head++];
        for (size_t u = 0; u < objs[oi].nundef; u++) {
            const struct sym *def = find_def(objs[oi].undef[u].name, &n);
            int found = 0;
            for (size_t k = 0; k < n; k++) {
                int to = def[k].obj;
                if (!objs[to].image)
                    continue;
                found = 1;
                if (!seen[to]) {
                    seen[to] = 1;
                    queue[tail++] = to;
                }
            }
            if (!found && !is_ld_sym(objs[oi].undef[u].name)) {
                fail("image object %s imports %s, defined by no image object%s", objs[oi].path,
                     objs[oi].undef[u].name, "");
                (*unresolved)++;
            }
        }
    }
    size_t orphans = 0;
    for (int i = 0; i < nobjs; i++)
        if (objs[i].image && !seen[i]) {
            fail("image object unreachable from %s: %s%s", entry, objs[i].path, "");
            orphans++;
        }
    free(queue);
    free(seen);
    return orphans;
}

static int orphan_cb(const char *path, const struct stat *st, int type, struct FTW *ftw)
{
    (void)st;
    if (type == FTW_D && strcmp(path + ftw->base, ".git") == 0)
        return 0;
    if (type != FTW_F)
        return 0;
    size_t n = strlen(path);
    if (n < 3 || strcmp(path + n - 2, ".o") != 0)
        return 0;
    const char *rel = strncmp(path, "./", 2) == 0 ? path + 2 : path;
    char src[4096];
    snprintf(src, sizeof src, "%.*s.asm", (int)(strlen(rel) - 2), rel);
    if (access(src, F_OK) == 0)
        return 0;
    snprintf(src, sizeof src, "%.*s.c", (int)(strlen(rel) - 2), rel);
    if (access(src, F_OK) == 0)
        return 0;
    /* Variant objects assembled from another source (tile/diagnostic builds)
     * are named by Make; they must appear on the command line. */
    for (int i = 0; i < nobjs; i++)
        if (strcmp(objs[i].path, rel) == 0)
            return 0;
    fail("object without source: %s%s%s", rel, "", "");
    return 0;
}


/* ---- 7. IRQ vector-state audit --------------------------------------- */

struct insn {
    uint64_t addr;
    char *text; /* mnemonic and operands */
    int sym;    /* index of the nearest preceding symbol */
    int func;   /* function that first reached it, -1 unreached */
};

static struct insn *insns;
static size_t ninsns;
static char **isym_name;
static uint64_t *isym_addr;
static size_t nisyms;

static void load_disasm(const char *elf)
{
    char cmd[4096];
    snprintf(cmd, sizeof cmd, "objdump -d --no-show-raw-insn -w '%s'", elf);
    FILE *p = popen(cmd, "r");
    if (!p) {
        perror("popen");
        exit(2);
    }
    size_t capi = 0, caps = 0, cap = 4096;
    char *line = xrealloc(NULL, cap);
    ssize_t len;
    while ((len = getline(&line, &cap, p)) > 0) {
        if (line[len - 1] == '\n')
            line[--len] = 0;
        unsigned long long a;
        char name[1024];
        int n = 0;
        if (sscanf(line, "%llx <%1023[^>]>:%n", &a, name, &n) == 2 && n == len) {
            if (nisyms == caps) {
                caps = caps ? caps * 2 : 4096;
                isym_name = xrealloc(isym_name, caps * sizeof *isym_name);
                isym_addr = xrealloc(isym_addr, caps * sizeof *isym_addr);
            }
            isym_name[nisyms] = xstrdup(name);
            isym_addr[nisyms++] = a;
            continue;
        }
        char *colon = strchr(line, ':');
        if (line[0] != ' ' || !colon || sscanf(line, " %llx:", &a) != 1 || nisyms == 0)
            continue;
        char *t = colon + 1;
        while (*t == ' ' || *t == '\t')
            t++;
        if (!*t)
            continue;
        if (ninsns == capi) {
            capi = capi ? capi * 2 : 1 << 16;
            insns = xrealloc(insns, capi * sizeof *insns);
        }
        insns[ninsns++] = (struct insn){a, xstrdup(t), (int)nisyms - 1, -1};
    }
    free(line);
    if (pclose(p) != 0 || ninsns == 0) {
        fprintf(stderr, "layer_audit: objdump failed for %s\n", elf);
        exit(2);
    }
}

static long find_insn(uint64_t a)
{
    size_t lo = 0, hi = ninsns;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (insns[mid].addr < a)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo < ninsns && insns[lo].addr == a ? (long)lo : -1;
}

static int find_isym(const char *name, uint64_t *addr)
{
    for (size_t i = 0; i < nisyms; i++)
        if (strcmp(isym_name[i], name) == 0) {
            *addr = isym_addr[i];
            return 1;
        }
    return 0;
}

/* Split an instruction into mnemonic (prefixes skipped) and operands. */
static const char *split_insn(const char *t, char *mn, size_t cap)
{
    static const char *const prefixes[] = {
        "rep", "repz", "repnz", "repe", "repne", "lock", "notrack", "bnd", "xacquire",
        "xrelease", "cs", "ds", "es", "fs", "gs", "ss", "data16", "addr32", NULL,
    };
    for (;;) {
        size_t n = strcspn(t, " \t");
        size_t k = n < cap - 1 ? n : cap - 1;
        memcpy(mn, t, k);
        mn[k] = 0;
        const char *rest = t + n;
        while (*rest == ' ' || *rest == '\t')
            rest++;
        int prefix = strncmp(mn, "rex", 3) == 0;
        for (int i = 0; !prefix && prefixes[i]; i++)
            prefix = strcmp(mn, prefixes[i]) == 0;
        if (!prefix || !*rest)
            return rest;
        t = rest;
    }
}

static int is_alnum(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

/* x87, MMX, SSE, AVX or AVX-512 mask register operands. */
static int vector_operand(const char *ops)
{
    for (const char *q = strchr(ops, '%'); q; q = strchr(q + 1, '%')) {
        const char *r = q + 1;
        if ((r[0] == 'x' || r[0] == 'y' || r[0] == 'z') && strncmp(r + 1, "mm", 2) == 0 &&
            r[3] >= '0' && r[3] <= '9')
            return 1;
        if (r[0] == 'm' && r[1] == 'm' && r[2] >= '0' && r[2] <= '9')
            return 1;
        if (r[0] == 's' && r[1] == 't' && !is_alnum(r[2]))
            return 1;
        if (r[0] == 'k' && r[1] >= '0' && r[1] <= '7' && !is_alnum(r[2]))
            return 1;
    }
    return 0;
}

static int vector_mnemonic(const char *mn)
{
    return mn[0] == 'f' || strncmp(mn, "xsave", 5) == 0 || strncmp(mn, "xrstor", 6) == 0 ||
           strcmp(mn, "ldmxcsr") == 0 || strcmp(mn, "stmxcsr") == 0 || strcmp(mn, "emms") == 0 ||
           strncmp(mn, "vzero", 5) == 0;
}

struct allowance {
    const char *name;
    uint64_t addr;
    int used;
};

static int allowed_in(const struct allowance *al, int n, uint64_t entry)
{
    for (int i = 0; i < n; i++)
        if (al[i].addr == entry)
            return i;
    return -1;
}

static void irq_report(const char *what, size_t i, const uint64_t *fentry, const int *fparent)
{
    const struct insn *x = &insns[i];
    fprintf(stderr, "FAIL: IRQ-reachable %s at %llx <%s+0x%llx>: %s\n", what,
            (unsigned long long)x->addr, isym_name[x->sym],
            (unsigned long long)(x->addr - isym_addr[x->sym]), x->text);
    for (int f = x->func; f >= 0; f = fparent[f]) {
        long e = find_insn(fentry[f]);
        const struct insn *y = &insns[e];
        fprintf(stderr, "    in function %llx <%s+0x%llx>\n", (unsigned long long)y->addr,
                isym_name[y->sym], (unsigned long long)(y->addr - isym_addr[y->sym]));
    }
    failures++;
}

static int irq_sse_audit(int argc, char **argv)
{
    const char *elf = argv[2];
    struct allowance *indirect = xrealloc(NULL, (size_t)argc * sizeof *indirect);
    struct allowance *fpu = xrealloc(NULL, (size_t)argc * sizeof *fpu);
    const char **roots = xrealloc(NULL, (size_t)argc * sizeof *roots);
    int nind = 0, nfpu = 0, nroots = 0;
    for (int i = 3; i < argc; i++) {
        if (i + 1 >= argc)
            goto usage;
        if (strcmp(argv[i], "--root") == 0)
            roots[nroots++] = argv[++i];
        else if (strcmp(argv[i], "--allow-indirect") == 0)
            indirect[nind++] = (struct allowance){argv[++i], 0, 0};
        else if (strcmp(argv[i], "--fpu-switch") == 0)
            fpu[nfpu++] = (struct allowance){argv[++i], 0, 0};
        else
            goto usage;
    }
    if (nroots == 0)
        goto usage;
    load_disasm(elf);

    /* Function worklist: entry address, first caller (for the report). */
    uint64_t *fentry = xrealloc(NULL, ninsns * sizeof *fentry);
    int *fparent = xrealloc(NULL, ninsns * sizeof *fparent);
    size_t nfunc = 0;
    size_t *stack = xrealloc(NULL, ninsns * sizeof *stack);
    for (int r = 0; r < nroots; r++) {
        uint64_t a;
        if (!find_isym(roots[r], &a) || find_insn(a) < 0) {
            fail("IRQ root %s is not an instruction symbol in %s%s", roots[r], elf, "");
            continue;
        }
        fentry[nfunc] = a;
        fparent[nfunc++] = -1;
    }
    for (int k = 0; k < nind; k++)
        if (!find_isym(indirect[k].name, &indirect[k].addr))
            fail("--allow-indirect %s is not a symbol in %s%s", indirect[k].name, elf, "");
    for (int k = 0; k < nfpu; k++)
        if (!find_isym(fpu[k].name, &fpu[k].addr))
            fail("--fpu-switch %s is not a symbol in %s%s", fpu[k].name, elf, "");

    size_t reached = 0;
    for (size_t f = 0; f < nfunc; f++) {
        long e = find_insn(fentry[f]);
        if (insns[e].func >= 0)
            continue;
        int ind_ok = allowed_in(indirect, nind, fentry[f]);
        int fpu_ok = allowed_in(fpu, nfpu, fentry[f]);
        size_t sp = 0;
        stack[sp++] = (size_t)e;
        insns[e].func = (int)f;
        while (sp) {
            size_t i = stack[--sp];
            reached++;
            char mn[64];
            const char *ops = split_insn(insns[i].text, mn, sizeof mn);
            if (strcmp(mn, "(bad)") == 0) {
                irq_report("undecodable bytes", i, fentry, fparent);
                continue;
            }
            if (vector_operand(ops) || vector_mnemonic(mn)) {
                if (fpu_ok >= 0 && (strcmp(mn, "xsaveopt64") == 0 || strcmp(mn, "xrstor64") == 0 ||
                                    strncmp(mn, "vzero", 5) == 0))
                    fpu[fpu_ok].used = 1;
                else
                    irq_report("vector-state instruction", i, fentry, fparent);
            }
            int is_call = strncmp(mn, "call", 4) == 0;
            int is_jmp = strncmp(mn, "jmp", 3) == 0;
            int is_branch = mn[0] == 'j' || strncmp(mn, "loop", 4) == 0;
            int ends = is_jmp || strncmp(mn, "ret", 3) == 0 || strncmp(mn, "iret", 4) == 0 ||
                       strcmp(mn, "ud2") == 0 || strncmp(mn, "sysret", 6) == 0;
            if (is_call || is_branch) {
                if (ops[0] == '*') {
                    if (ind_ok >= 0)
                        indirect[ind_ok].used = 1;
                    else
                        irq_report("indirect transfer", i, fentry, fparent);
                } else {
                    unsigned long long t;
                    long ti = sscanf(ops, "%llx", &t) == 1 ? find_insn(t) : -1;
                    if (ti < 0) {
                        irq_report("branch to a non-instruction address", i, fentry, fparent);
                    } else if (is_call) {
                        if (insns[ti].func < 0) {
                            size_t g;
                            for (g = 0; g < nfunc && fentry[g] != t; g++)
                                ;
                            if (g == nfunc) {
                                fentry[nfunc] = t;
                                fparent[nfunc++] = (int)f;
                            }
                        }
                    } else if (insns[ti].func < 0) {
                        insns[ti].func = (int)f;
                        stack[sp++] = (size_t)ti;
                    }
                }
            }
            if (!ends && i + 1 < ninsns && insns[i + 1].func < 0) {
                insns[i + 1].func = (int)f;
                stack[sp++] = i + 1;
            }
        }
    }
    for (int k = 0; k < nind; k++)
        if (indirect[k].addr && !indirect[k].used)
            fail("stale --allow-indirect %s: no reachable indirect transfer in it%s%s",
                 indirect[k].name, "", "");
    for (int k = 0; k < nfpu; k++)
        if (fpu[k].addr && !fpu[k].used)
            fail("stale --fpu-switch %s: no reachable XSAVEOPT64/XRSTOR64 in it%s%s", fpu[k].name,
                 "", "");
    printf("%s: IRQ-reachable functions: %zu, instructions: %zu\n", elf, nfunc, reached);
    if (failures) {
        fprintf(stderr, "irq-sse audit: FAIL (%d)\n", failures);
        return 1;
    }
    printf("irq-sse audit: PASS\n");
    return 0;
usage:
    fprintf(stderr, "usage: layer_audit --irq-sse ELF --root SYM... [--allow-indirect SYM]... "
                    "[--fpu-switch SYM]...\n");
    return 2;
}

int main(int argc, char **argv)
{
    if (argc >= 3 && strcmp(argv[1], "--irq-sse") == 0)
        return irq_sse_audit(argc, argv);
    const char *entry = NULL, *ldscript = NULL;
    const char **image = xrealloc(NULL, (size_t)argc * sizeof *image);
    int nimage = 0;
    variant_obj = xrealloc(NULL, (size_t)argc * sizeof *variant_obj);
    variant_src = xrealloc(NULL, (size_t)argc * sizeof *variant_src);
    objs = xrealloc(NULL, (size_t)argc * sizeof *objs);
    int first = 1;
    for (; first < argc; first++) {
        const char *a = argv[first];
        if (strcmp(a, "--entry") == 0 && first + 1 < argc) {
            entry = argv[++first];
        } else if (strcmp(a, "--ldscript") == 0 && first + 1 < argc) {
            ldscript = argv[++first];
        } else if (strcmp(a, "--image") == 0 && first + 1 < argc) {
            image[nimage++] = argv[++first];
        } else if (strcmp(a, "--variant") == 0 && first + 1 < argc) {
            char *pair = xstrdup(argv[++first]);
            char *eq = strchr(pair, '=');
            if (!eq) {
                fprintf(stderr, "layer_audit: --variant needs VAR=SRC: %s\n", pair);
                return 2;
            }
            *eq = 0;
            variant_obj[nvariants] = pair;
            variant_src[nvariants++] = eq + 1;
        } else {
            break;
        }
    }
    if (!entry || !ldscript || first >= argc) {
        fprintf(stderr, "usage: layer_audit --entry SYMBOL --ldscript FILE [--image OBJ]... "
                        "[--variant VAR=SRC]... <object>...\n");
        return 2;
    }
    load_ldscript(ldscript);
    for (int i = first; i < argc; i++) {
        int dup = 0;
        for (int j = 0; j < nobjs; j++)
            if (strcmp(objs[j].path, argv[i]) == 0)
                dup = 1;
        if (dup)
            continue;
        int layer = layer_of(argv[i]);
        if (layer < 0) {
            fail("object outside every layer directory: %s%s%s", argv[i], "", "");
            continue;
        }
        objs[nobjs] = (struct objinfo){argv[i], layer, 0, NULL, 0};
        load_nm(nobjs);
        nobjs++;
    }
    qsort(defs, ndefs, sizeof *defs, cmp_def);
    for (int m = 0; m < nimage; m++) {
        int found = 0;
        for (int i = 0; i < nobjs; i++)
            if (strcmp(objs[i].path, image[m]) == 0) {
                objs[i].image = 1;
                found = 1;
            }
        if (!found)
            fail("image object is not an audited object: %s%s%s", image[m], "", "");
    }

    /* 2. one owner per global symbol (test doubles excluded). */
    size_t dups = 0;
    for (size_t i = 0; i < ndefs;) {
        size_t j = i, owners = 0;
        while (j < ndefs && strcmp(defs[j].name, defs[i].name) == 0) {
            if (objs[defs[j].obj].layer != L_TEST)
                owners++;
            j++;
        }
        if (owners > 1) {
            for (size_t k = i; k < j; k++)
                if (objs[defs[k].obj].layer != L_TEST)
                    fail("duplicate global %s defined in %s%s", defs[i].name,
                         objs[defs[k].obj].path, "");
            dups++;
        }
        i = j;
    }

    /* 1. dependency direction; 5. library writable data. */
    size_t upward = 0;
    for (int i = 0; i < nobjs; i++) {
        if (objs[i].layer == L_TEST)
            continue;
        for (size_t u = 0; u < objs[i].nundef; u++) {
            size_t n;
            const struct sym *d = find_def(objs[i].undef[u].name, &n);
            for (size_t k = 0; k < n; k++) {
                const struct objinfo *o = &objs[d[k].obj];
                if (o->layer == L_TEST)
                    continue;
                if (!allowed[objs[i].layer][o->layer]) {
                    char what[512];
                    snprintf(what, sizeof what, "%s (%s)", objs[i].path,
                             layer_name[objs[i].layer]);
                    char to[512];
                    snprintf(to, sizeof to, "%s (%s)", o->path, layer_name[o->layer]);
                    fail("upward import %s -> %s: %s", what, to, objs[i].undef[u].name);
                    upward++;
                }
            }
        }
    }
    size_t writable = 0;
    for (size_t i = 0; i < ndefs; i++) {
        if (objs[defs[i].obj].layer == L_LIB && (defs[i].type == 'D' || defs[i].type == 'B')) {
            fail("library writable symbol %s in %s%s", defs[i].name, objs[defs[i].obj].path, "");
            writable++;
        }
    }

    /* 3. every library module has a test link. */
    load_test_links();
    size_t untested = 0, libs = 0;
    for (int i = 0; i < nobjs; i++) {
        if (objs[i].layer != L_LIB)
            continue;
        libs++;
        if (!is_tested(objs[i].path)) {
            fail("library module not linked by any tests/ target: %s%s%s", objs[i].path, "", "");
            untested++;
        }
    }

    /* 4. no object without a source. */
    if (nftw(".", orphan_cb, 32, FTW_PHYS) != 0) {
        perror("nftw");
        return 2;
    }

    /* 6. production image composition. */
    size_t unresolved = 0;
    size_t unreachable = check_image(entry, &unresolved);

    printf("objects: %d, library modules: %zu, image objects: %d\n", nobjs, libs, nimage);
    printf("duplicate globals: %zu, upward imports: %zu, library writable: %zu, untested: %zu\n",
           dups, upward, writable, untested);
    printf("image unreachable: %zu, image unresolved: %zu\n", unreachable, unresolved);
    if (failures) {
        fprintf(stderr, "layer audit: FAIL (%d)\n", failures);
        return 1;
    }
    printf("layer audit: PASS\n");
    return 0;
}

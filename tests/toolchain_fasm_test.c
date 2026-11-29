/* toolchain-fasm-test: the in-guest toolchain against flat assembler.
 *
 * Every source under tests/toolchain_fasm_*.asm is valid FASM 1.73.35 input.
 * Each is assembled twice: by the fasm binary (flat output, origin 0) and by
 * toolchain_assemble + toolchain_link (one object linked at base 0).  The
 * two byte streams must be identical (checked with memcmp and with the
 * cmp(1) tool on the written files).  The relaxation source additionally
 * asserts which branches ended short or near, and every forms chunk is
 * disassembled and re-assembled to the same bytes.  Negative sources check the
 * exact diagnostic (code, line, column, macro site) for the macro recursion
 * and depth limits, undefined symbols, malformed if/end if nesting, an
 * explicit short branch out of range, and a non-monotone layout. */
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <elf.h>

extern const uint64_t toolchain_workspace_bytes;
extern int toolchain_assemble(void *req);
extern int toolchain_link(void *req);
extern int toolchain_disasm(void *req);

typedef struct {
    uint64_t bytes, len, addr, out, out_cap, out_len, consumed, ws, ws_cap;
} dis_req;

enum {
    TC_OK = 0, TC_E_SYNTAX = 1, TC_E_UNSUPPORTED = 2, TC_E_RANGE = 3,
    TC_E_DUP = 4, TC_E_UNDEF = 5, TC_E_FULL = 6, TC_E_RELOC = 14,
    TC_E_SIZE = 15, TC_E_MACRO_DEPTH = 16, TC_E_RECURSE = 17,
    TC_E_EXPAND = 18, TC_E_MACRO_ARGS = 19, TC_E_NESTING = 20,
    TC_E_CONVERGE = 21
};

typedef struct {
    uint32_t code, severity, rev, offset, length, line, column, site;
} diag_t;

typedef struct {
    uint64_t src, len, rev, obj, obj_cap, diag, diag_cap, out_obj, out_diags,
        ws, ws_cap;
} asm_req;

typedef struct {
    uint64_t objects, sizes;
    uint32_t count, flags;
    uint64_t base, image, image_cap, debug, debug_cap, diag, diag_cap,
        out_image, out_diags, out_debug, out_entry, ws, ws_cap;
} link_req;

_Static_assert(sizeof(asm_req) == 88, "TC_ASM_REQ_SIZE");
_Static_assert(sizeof(link_req) == 128, "TC_LINK_REQ_SIZE");

static int failures;
static int roundtrip;  /* also disassemble and re-assemble */
static uint8_t *ws;
static uint8_t obj[1 << 20];
static uint8_t image[1 << 20];
static diag_t diags[64];
static uint64_t ndiag;

#define CHECK(c, ...)                                                        \
    do {                                                                     \
        if (!(c)) {                                                          \
            fprintf(stderr, "FAIL %s:%d: %s: ", __FILE__, __LINE__, #c);     \
            fprintf(stderr, __VA_ARGS__);                                    \
            fputc('\n', stderr);                                             \
            failures++;                                                      \
        }                                                                    \
    } while (0)

static int assemble(const char *src, size_t len, uint64_t *obj_size)
{
    asm_req r = {
        .src = (uintptr_t)src, .len = len, .rev = 7, .obj = (uintptr_t)obj,
        .obj_cap = sizeof obj, .diag = (uintptr_t)diags, .diag_cap = 64,
        .out_obj = (uintptr_t)obj_size, .out_diags = (uintptr_t)&ndiag,
        .ws = (uintptr_t)ws, .ws_cap = toolchain_workspace_bytes,
    };
    return toolchain_assemble(&r);
}

static int link_at0(uint64_t obj_size, uint64_t *img_size)
{
    uint64_t objs[1] = {(uintptr_t)obj}, sizes[1] = {obj_size};
    link_req r = {
        .objects = (uintptr_t)objs, .sizes = (uintptr_t)sizes, .count = 1,
        .base = 0, .image = (uintptr_t)image, .image_cap = sizeof image,
        .diag = (uintptr_t)diags, .diag_cap = 64,
        .out_image = (uintptr_t)img_size, .out_diags = (uintptr_t)&ndiag,
        .ws = (uintptr_t)ws, .ws_cap = toolchain_workspace_bytes,
    };
    return toolchain_link(&r);
}

static char *slurp(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *b = malloc((size_t)n + 1);
    if (b && fread(b, 1, (size_t)n, f) != (size_t)n) {
        free(b);
        b = NULL;
    }
    fclose(f);
    if (b) {
        b[n] = 0;
        *len = (size_t)n;
    }
    return b;
}

static void print_diags(const char *what)
{
    for (uint64_t i = 0; i < ndiag && i < 64; i++)
        fprintf(stderr, "  %s: diag code %u at %u:%u (offset %u len %u site %d)\n",
                what, diags[i].code, diags[i].line, diags[i].column,
                diags[i].offset, diags[i].length, (int)diags[i].site);
}

/* Assemble src (src_len bytes) with fasm and with the toolchain; compare.
 * Returns the image length (image in `image`), or -1. */
static void disasm_roundtrip(const char *name, uint64_t isz);

static long compare_with_fasm(const char *name, const char *src, size_t src_len)
{
    char dir[] = "/tmp/tc_fasm_testXXXXXX";
    if (!mkdtemp(dir)) {
        CHECK(0, "mkdtemp");
        return -1;
    }
    char in[256], ref[256], ours[256], cmd[1024];
    snprintf(in, sizeof in, "%s/src.asm", dir);
    snprintf(ref, sizeof ref, "%s/fasm.bin", dir);
    snprintf(ours, sizeof ours, "%s/toolchain.bin", dir);
    FILE *f = fopen(in, "wb");
    if (f) {
        fwrite(src, 1, src_len, f);
        fclose(f);
    }
    snprintf(cmd, sizeof cmd, "fasm -m 262144 %s %s > %s/fasm.log 2>&1", in,
             ref, dir);
    int rc = system(cmd);
    CHECK(rc == 0, "fasm rejected %s", name);
    size_t ref_len = 0;
    char *refb = rc == 0 ? slurp(ref, &ref_len) : NULL;
    long result = -1;
    if (refb) {
        uint64_t osz = 0, isz = 0;
        int a = assemble(src, src_len, &osz);
        CHECK(a == TC_OK, "%s: toolchain_assemble = %d", name, a);
        if (a != TC_OK)
            print_diags(name);
        if (a == TC_OK) {
            int l = link_at0(osz, &isz);
            CHECK(l == TC_OK, "%s: toolchain_link = %d", name, l);
            if (l == TC_OK) {
                f = fopen(ours, "wb");
                if (f) {
                    fwrite(image, 1, isz, f);
                    fclose(f);
                }
                int same = isz == ref_len && memcmp(image, refb, ref_len) == 0;
                CHECK(same, "%s: %llu toolchain bytes vs %zu fasm bytes differ",
                      name, (unsigned long long)isz, ref_len);
                if (!same) {
                    size_t n = isz < ref_len ? isz : ref_len;
                    for (size_t i = 0; i < n; i++)
                        if (image[i] != (uint8_t)refb[i]) {
                            fprintf(stderr, "  first difference at 0x%zx: "
                                    "toolchain %02x fasm %02x\n", i, image[i],
                                    (uint8_t)refb[i]);
                            break;
                        }
                }
                snprintf(cmd, sizeof cmd, "cmp -s %s %s", ref, ours);
                CHECK(system(cmd) == 0, "cmp %s", name);
                result = (long)isz;
                if (same && roundtrip)
                    disasm_roundtrip(name, isz);
            }
        }
    }
    free(refb);
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd) != 0)
        fprintf(stderr, "cleanup failed\n");
    return result;
}

/* Disassemble the linked image, re-assemble the text and require the same
 * bytes: the disassembler covers every form the assembler emits and prints
 * re-assemblable FASM syntax. */
static char dis_text[1 << 21];
static uint8_t image2[1 << 20];

static void disasm_roundtrip(const char *name, uint64_t isz)
{
    memcpy(image2, image, isz);
    memcpy(dis_text, "use64\n", 6);
    uint64_t out_len = 0, consumed = 0;
    dis_req d = {
        .bytes = (uintptr_t)image2, .len = isz, .addr = 0,
        .out = (uintptr_t)(dis_text + 6), .out_cap = sizeof dis_text - 6,
        .out_len = (uintptr_t)&out_len, .consumed = (uintptr_t)&consumed,
        .ws = (uintptr_t)ws, .ws_cap = toolchain_workspace_bytes,
    };
    int r = toolchain_disasm(&d);
    CHECK(r == TC_OK && consumed == isz, "%s: disasm %d consumed %llu of %llu",
          name, r, (unsigned long long)consumed, (unsigned long long)isz);
    if (r != TC_OK)
        return;
    uint64_t osz = 0, isz2 = 0;
    r = assemble(dis_text, out_len + 6, &osz);
    CHECK(r == TC_OK, "%s: re-assembling the disassembly: %d", name, r);
    if (r != TC_OK) {
        print_diags(name);
        return;
    }
    r = link_at0(osz, &isz2);
    CHECK(r == TC_OK && isz2 == isz && memcmp(image, image2, isz) == 0,
          "%s: disassembly round trip differs", name);
}

/* The forms matrix exceeds one assembly's statement capacity on purpose
 * (it enumerates every form); compare it in chunks of whole lines, each
 * preceded by the file's header up to its first blank line. */
static void compare_forms(const char *path)
{
    size_t len = 0;
    char *text = slurp(path, &len);
    CHECK(text != NULL, "read %s", path);
    if (!text)
        return;
    char *body = strstr(text, "\n\n");
    CHECK(body != NULL, "%s: header", path);
    if (!body) {
        free(text);
        return;
    }
    body += 2;
    size_t hlen = (size_t)(body - text);
    char *chunk = malloc(len + 1);
    int chunks = 0;
    char *p = body;
    while (*p) {
        char *q = p;
        for (int lines = 0; lines < 1000 && *q; lines++) {
            char *nl = strchr(q, '\n');
            q = nl ? nl + 1 : q + strlen(q);
        }
        memcpy(chunk, text, hlen);
        memcpy(chunk + hlen, p, (size_t)(q - p));
        char name[64];
        snprintf(name, sizeof name, "forms chunk %d", chunks);
        CHECK(compare_with_fasm(name, chunk, hlen + (size_t)(q - p)) > 0,
              "%s", name);
        chunks++;
        p = q;
    }
    CHECK(chunks >= 5, "forms: %d chunks", chunks);
    free(chunk);
    free(text);
}

/* Expect assembly of src to fail with `code` reported first at line:col,
 * and the site (if want_site) to be the offset of `site_text` in src. */
static void expect_diag(const char *name, const char *src, int code,
                        unsigned line, unsigned col, const char *site_text)
{
    uint64_t osz = 123;
    int r = assemble(src, strlen(src), &osz);
    CHECK(r == code, "%s: status %d, want %d", name, r, code);
    CHECK(osz == 0, "%s: object size %llu on failure", name,
          (unsigned long long)osz);
    CHECK(ndiag >= 1, "%s: no diagnostic", name);
    if (ndiag >= 1) {
        CHECK(diags[0].code == (uint32_t)code && diags[0].line == line &&
                  diags[0].column == col && diags[0].rev == 7,
              "%s: first diagnostic %u at %u:%u, want %d at %u:%u", name,
              diags[0].code, diags[0].line, diags[0].column, code, line, col);
        if (site_text) {
            /* the site is the last occurrence of site_text (the top-level
               invocation follows the macro definitions) */
            const char *p = NULL;
            for (const char *q = strstr(src, site_text); q;
                 q = strstr(q + 1, site_text))
                p = q;
            CHECK(p && diags[0].site == (uint32_t)(p - src),
                  "%s: site %d, want offset of \"%s\"", name,
                  (int)diags[0].site, site_text);
        } else {
            CHECK(diags[0].site == 0xFFFFFFFFu, "%s: unexpected site %d",
                  name, (int)diags[0].site);
        }
    }
    if (r != code)
        print_diags(name);
}

/* ---- TCOBJ reading (layout from system/toolchain/toolchain.inc) ---- */
enum { OB_SYMBOLS = 12, OB_RELOCS = 16, OB_SEC_OFF = 24, OB_SYM_OFF = 28,
       OB_REL_OFF = 32, OB_STR_OFF = 40, OS_DATA_OFF = 16, OS_DATA_SIZE = 20,
       OY_REC = 32, OR_REC = 24 };
enum { RL_ABS64 = 3, RL_PC32 = 4, RL_ABS32S = 6 };

static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

/* value of a named symbol in the object (UINT64_MAX when absent) */
static uint64_t obj_symbol(const char *name)
{
    uint32_t n = rd32(obj + OB_SYMBOLS), so = rd32(obj + OB_SYM_OFF);
    const char *str = (const char *)obj + rd32(obj + OB_STR_OFF);
    for (uint32_t i = 0; i < n; i++) {
        const uint8_t *y = obj + so + i * OY_REC;
        if (strcmp(str + rd32(y), name) == 0)
            return rd64(y + 8);
    }
    return UINT64_MAX;
}

static const char *obj_symname(uint32_t index)
{
    const char *str = (const char *)obj + rd32(obj + OB_STR_OFF);
    return str + rd32(obj + rd32(obj + OB_SYM_OFF) + index * OY_REC);
}

typedef struct {
    uint64_t offset;
    uint32_t kind;
    char sym[32];
    int64_t addend;
} rel_t;

static int rel_cmp(const void *a, const void *b)
{
    const rel_t *x = a, *y = b;
    return x->offset < y->offset ? -1 : x->offset > y->offset;
}

/* Compare one section of the fasm ELF64 object (named sec) with section
 * index secno of our object: bytes and relocation lists. */
static void compare_elf_section(const uint8_t *elf, size_t elf_len,
                                const char *sec, int secno)
{
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)elf;
    const Elf64_Shdr *sh = (const Elf64_Shdr *)(elf + eh->e_shoff);
    const char *shstr = (const char *)elf + sh[eh->e_shstrndx].sh_offset;
    int target = -1, symtab = -1;
    for (int i = 0; i < eh->e_shnum; i++) {
        if (strcmp(shstr + sh[i].sh_name, sec) == 0)
            target = i;
        if (sh[i].sh_type == SHT_SYMTAB)
            symtab = i;
    }
    CHECK(target >= 0 && symtab >= 0 && sh[target].sh_offset +
              sh[target].sh_size <= elf_len,
          "fasm ELF section %s", sec);
    if (target < 0 || symtab < 0)
        return;
    const uint8_t *orec = obj + rd32(obj + OB_SEC_OFF) + secno * 32;
    uint32_t osize = rd32(orec + OS_DATA_SIZE);
    CHECK(osize == sh[target].sh_size &&
              memcmp(obj + rd32(orec + OS_DATA_OFF), elf + sh[target].sh_offset,
                     osize) == 0,
          "%s bytes: toolchain %u, fasm %llu", sec, osize,
          (unsigned long long)sh[target].sh_size);
    /* fasm's relocations for the section */
    static rel_t want[256], got[256];
    int nw = 0, ng = 0;
    const Elf64_Sym *syms = (const Elf64_Sym *)(elf + sh[symtab].sh_offset);
    const char *symstr = (const char *)elf + sh[sh[symtab].sh_link].sh_offset;
    for (int i = 0; i < eh->e_shnum; i++) {
        if (sh[i].sh_type != SHT_RELA || (int)sh[i].sh_info != target)
            continue;
        const Elf64_Rela *r = (const Elf64_Rela *)(elf + sh[i].sh_offset);
        for (size_t k = 0; k < sh[i].sh_size / sizeof *r && nw < 256; k++) {
            const Elf64_Sym *y = &syms[ELF64_R_SYM(r[k].r_info)];
            rel_t *w = &want[nw++];
            w->offset = r[k].r_offset;
            w->addend = r[k].r_addend;
            uint32_t t = ELF64_R_TYPE(r[k].r_info);
            w->kind = t == R_X86_64_64 ? RL_ABS64 : t == R_X86_64_PC32 ? RL_PC32
                    : t == R_X86_64_32S ? RL_ABS32S : 0xFFFF;
            const char *nm = ELF64_ST_TYPE(y->st_info) == STT_SECTION
                                 ? shstr + sh[y->st_shndx].sh_name
                                 : symstr + y->st_name;
            snprintf(w->sym, sizeof w->sym, "%s", nm);
        }
    }
    uint32_t nrel = rd32(obj + OB_RELOCS), ro = rd32(obj + OB_REL_OFF);
    for (uint32_t k = 0; k < nrel && ng < 256; k++) {
        const uint8_t *r = obj + ro + k * OR_REC;
        if ((int)rd32(r) != secno)
            continue;
        rel_t *g = &got[ng++];
        g->offset = rd32(r + 4);
        g->kind = rd32(r + 12);
        g->addend = (int64_t)rd64(r + 16);
        snprintf(g->sym, sizeof g->sym, "%s", obj_symname(rd32(r + 8)));
    }
    qsort(want, (size_t)nw, sizeof *want, rel_cmp);
    qsort(got, (size_t)ng, sizeof *got, rel_cmp);
    CHECK(nw == ng, "%s: %d fasm relocations, %d toolchain", sec, nw, ng);
    for (int k = 0; k < nw && k < ng; k++)
        CHECK(want[k].offset == got[k].offset && want[k].kind == got[k].kind &&
                  want[k].addend == got[k].addend &&
                  strcmp(want[k].sym, got[k].sym) == 0,
              "%s reloc %d: fasm @%llx kind %u %s%+lld, toolchain @%llx kind "
              "%u %s%+lld",
              sec, k, (unsigned long long)want[k].offset, want[k].kind,
              want[k].sym, (long long)want[k].addend,
              (unsigned long long)got[k].offset, got[k].kind, got[k].sym,
              (long long)got[k].addend);
}

static void compare_elf(const char *path)
{
    char dir[] = "/tmp/tc_fasm_elfXXXXXX";
    if (!mkdtemp(dir))
        return;
    char out[256], cmd[1024];
    snprintf(out, sizeof out, "%s/fasm.o", dir);
    snprintf(cmd, sizeof cmd, "fasm %s %s > %s/log 2>&1", path, out, dir);
    CHECK(system(cmd) == 0, "fasm %s", path);
    size_t elf_len = 0, src_len = 0;
    uint8_t *elf = (uint8_t *)slurp(out, &elf_len);
    char *src = slurp(path, &src_len);
    if (elf && src) {
        uint64_t osz = 0;
        int r = assemble(src, src_len, &osz);
        CHECK(r == TC_OK, "%s: assemble %d", path, r);
        if (r != TC_OK)
            print_diags(path);
        else {
            compare_elf_section(elf, elf_len, ".text", 0);
            compare_elf_section(elf, elf_len, ".data", 1);
        }
    }
    free(elf);
    free(src);
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd) != 0)
        fprintf(stderr, "cleanup failed\n");
}

static void relaxation_outcomes(void)
{
    size_t len = 0;
    char *src = slurp("tests/toolchain_fasm_macro.asm", &len);
    CHECK(src != NULL, "read macro source");
    if (!src)
        return;
    long n = compare_with_fasm("tests/toolchain_fasm_macro.asm", src, len);
    CHECK(n > 0, "macro/relaxation source matches fasm");
    if (n > 0) {
        /* re-assemble to read the symbol table of our object */
        uint64_t osz = 0;
        CHECK(assemble(src, len, &osz) == TC_OK, "re-assemble");
        uint64_t a = obj_symbol("chain_a"), b = obj_symbol("chain_b"),
                 be = obj_symbol("chain_b_end"), ne = obj_symbol("near_end"),
                 bk = obj_symbol("back");
        CHECK(a < (uint64_t)n && b < (uint64_t)n && be < (uint64_t)n &&
                  ne < (uint64_t)n && bk < (uint64_t)n,
              "relaxation labels present");
        if (a < (uint64_t)n && b < (uint64_t)n && be < (uint64_t)n &&
            ne < (uint64_t)n && bk < (uint64_t)n) {
            /* the chain: chain_b near (132 bytes) forces chain_a near */
            CHECK(image[a] == 0x0F && image[a + 1] == 0x84 && b == a + 6,
                  "chain_a lengthened to rel32 by chain_b");
            CHECK(image[b] == 0x0F && image[b + 1] == 0x85,
                  "chain_b rel32");
            CHECK(image[be] == 0xEB && image[ne] == 0x78 && image[ne + 1] == 0xFE,
                  "short branches stay rel8");
            CHECK(image[bk] == 0xE9, "backward jump over 200 bytes is rel32");
        }
    }
    free(src);
}

static void negative_cases(void)
{
    /* recursion: b re-invokes a while a is being expanded (fasm 1.x
       disables an active macro, so the name reaches the assembler) */
    expect_diag("macro recursion",
                "macro a {\n  b\n}\nmacro b {\n  a\n}\nstart:\n  a\n",
                TC_E_RECURSE, 5, 3, "a\n");
    /* depth: m16 -> m15 -> ... -> m0 -> m_last is 18 nested expansions */
    {
        static char buf[4096];
        size_t o = 0;
        o += (size_t)snprintf(buf + o, sizeof buf - o, "macro m0 {\n  nop\n}\n");
        for (int i = 1; i <= 17; i++)
            o += (size_t)snprintf(buf + o, sizeof buf - o,
                                  "macro m%d {\n  m%d\n}\n", i, i - 1);
        o += (size_t)snprintf(buf + o, sizeof buf - o, "use64\nm17\n");
        /* TC_MACRO_DEPTH = 16 expansions: m17 .. m2; the 17th nested
           invocation is "m1" in m2's body (line 8) */
        expect_diag("macro depth", buf, TC_E_MACRO_DEPTH, 8, 3, "m17\n");
    }
    /* size: m13 doubles thirteen times to 8192 statements, past
       TC_LINE_MAX (4096); the overflow is reported at the statement that
       does not fit (m0's "nop") with the outermost invocation as site */
    {
        static char buf[4096];
        size_t o = 0;
        o += (size_t)snprintf(buf + o, sizeof buf - o, "macro m0 {\n  nop\n}\n");
        for (int i = 1; i <= 13; i++)
            o += (size_t)snprintf(buf + o, sizeof buf - o,
                                  "macro m%d {\n  m%d\n  m%d\n}\n", i, i - 1,
                                  i - 1);
        o += (size_t)snprintf(buf + o, sizeof buf - o, "use64\nm13\n");
        expect_diag("macro expansion size", buf, TC_E_EXPAND, 2, 3, "m13\n");
    }
    expect_diag("required macro argument",
                "macro twice a*, b {\n  db a, b\n}\ntwice , 2\n",
                TC_E_MACRO_ARGS, 1, 7, "twice , 2");
    expect_diag("undefined symbol", "use64\nstart:\n  mov rax, missing_value\n",
                TC_E_UNDEF, 3, 12, NULL);
    expect_diag("undefined symbol through a macro argument",
                "macro load r, v {\n  mov r, v\n}\nload rcx, nowhere + 1\n",
                TC_E_UNDEF, 4, 11, "load rcx");
    expect_diag("if without end if", "use64\nif 1\n  nop\n", TC_E_NESTING, 2,
                1, NULL);
    expect_diag("end if without if", "use64\n  nop\nend if\n", TC_E_NESTING, 3,
                1, NULL);
    expect_diag("else after else",
                "use64\nif 1\n nop\nelse\n nop\nelse\n nop\nend if\n",
                TC_E_NESTING, 6, 1, NULL);
    expect_diag("unterminated macro", "macro m {\n  nop\n", TC_E_NESTING, 1, 1,
                NULL);
    expect_diag("unterminated string", "use64\n  db 'abc\n  nop\n",
                TC_E_SYNTAX, 2, 6, NULL);
    /* source tokens: TC_STOK_MAX = 12288 kept tokens (spaces and comments
       are never stored).  "use64\n" holds 2, each "db 1,1,..,1 ; c" line
       201, so token 12288 is line 63's 26th token: the 1 at column 28. */
    {
        static char buf[16384];
        size_t o = 0;
        o += (size_t)snprintf(buf + o, sizeof buf - o, "use64\n");
        for (int l = 0; l < 70; l++) {
            o += (size_t)snprintf(buf + o, sizeof buf - o, "db 1");
            for (int i = 0; i < 99; i++)
                o += (size_t)snprintf(buf + o, sizeof buf - o, ",1");
            o += (size_t)snprintf(buf + o, sizeof buf - o, " ; c\n");
        }
        expect_diag("source token capacity", buf, TC_E_FULL, 63, 28, NULL);
    }
    expect_diag("short branch out of range",
                "use64\nstart:\n  jmp short far_away\n  rb 200\nfar_away:\n  ret\n",
                TC_E_RANGE, 3, 13, NULL);
    expect_diag("short branch to another section",
                "format ELF64\nextrn ext\nsection '.text' executable\n"
                "  jmp short ext\n",
                TC_E_RANGE, 4, 13, NULL);
    /* not monotone: a near jump removes 200 bytes, which makes it short,
       which restores them (fasm: "code cannot be generated") */
    {
        const char *src = "use64\na:\n  jmp b\nif b - a > 127\nelse\n  rb 200\n"
                          "end if\nb:\n  ret\n";
        uint64_t osz = 1;
        int r = assemble(src, strlen(src), &osz);
        CHECK(r == TC_E_CONVERGE && osz == 0 && ndiag >= 1 &&
                  diags[0].code == TC_E_CONVERGE,
              "non-monotone layout: status %d", r);
        if (r != TC_E_CONVERGE)
            print_diags("non-monotone");
    }
}

int main(void)
{
    ws = aligned_alloc(64, (toolchain_workspace_bytes + 63) & ~63ull);
    if (!ws)
        return 1;

    roundtrip = 1;
    compare_forms("tests/toolchain_fasm_forms.asm");
    roundtrip = 0;
    relaxation_outcomes();
    compare_elf("tests/toolchain_fasm_elf.asm");
    negative_cases();

    printf("toolchain_fasm: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

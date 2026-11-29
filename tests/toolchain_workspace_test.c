/* Host-side proof that toolchain state is caller-owned: sequential,
 * interleaved and concurrent requests on distinct workspaces produce
 * identical results and never share scratch; plus linker layout, address
 * wrap, relocation overflow, global resolution and object validation
 * checks, FASM string data, disassembly formatting and the boot self-test
 * (toolchain_boot_checks.o). */
#define _POSIX_C_SOURCE 200112L
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define DIAG_MAX 64
#define WORKSPACE_ALIGN 64
/* TOOLCHAIN_SELFTEST_SCRATCH_BYTES in system/toolchain/toolchain.inc */
#define SELFTEST_SCRATCH_BYTES 299264

#define TC_OK 0
#define TC_E_SYNTAX 1
#define TC_E_RANGE 3
#define TC_E_DUP 4
#define TC_E_INPUT 9
#define TC_E_FORMAT 11
#define TC_E_ALIGN 12

/* Exported read-only constants from toolchain.o. */
extern const uint64_t toolchain_workspace_bytes;
extern const uint64_t toolchain_workspace_align;

typedef struct {
    uint64_t src, len, rev;
    uint64_t obj, obj_cap;
    uint64_t diag, diag_cap;
    uint64_t out_obj_size, out_diag_count;
    uint64_t ws, ws_cap;
} asm_req;

typedef struct {
    uint64_t objects, sizes;
    uint32_t count, flags;
    uint64_t base;
    uint64_t image, image_cap;
    uint64_t debug, debug_cap;
    uint64_t diag, diag_cap;
    uint64_t out_image_size, out_diag_count, out_debug_size, out_entry;
    uint64_t ws, ws_cap;
} link_req;

typedef struct {
    uint64_t bytes, len, addr, out, out_cap;
    uint64_t out_len, consumed;
    uint64_t ws, ws_cap;
} dis_req;

typedef struct {
    uint64_t ws, ws_cap, scratch, scratch_cap;
} self_req;

_Static_assert(sizeof(asm_req) == 88, "asm_req");
_Static_assert(sizeof(link_req) == 128, "link_req");
_Static_assert(sizeof(dis_req) == 72, "dis_req");
_Static_assert(sizeof(self_req) == 32, "self_req");

extern int toolchain_assemble(asm_req *);
extern int toolchain_link(link_req *);
extern int toolchain_disasm(dis_req *);
extern int toolchain_self_test(self_req *);

typedef struct {
    size_t obj_size;
    size_t img_size;
    uint64_t entry;
    size_t dis_len;
    size_t dbg_size;
    size_t diag_count;
    unsigned char image[65536];
    char dis[65536];
} result;

typedef struct {
    unsigned char *ws;
    unsigned char *scratch;
    unsigned char *obj;
    unsigned char *img;
    unsigned char *dbg;
    unsigned char *dis;
    unsigned char *diag;
    const char *src;
    const char *name;
    size_t code_bytes;
    const result *expect;
} task;

static void *xaligned(size_t n)
{
    void *p = NULL;
    if (posix_memalign(&p, WORKSPACE_ALIGN, n) != 0 || p == NULL) {
        perror("posix_memalign");
        exit(2);
    }
    memset(p, 0xa5, n);
    return p;
}

static int assemble_into(task *t, const char *src, uint64_t *obj_size)
{
    uint64_t diag_count = 0;
    asm_req ar = {
        .src = (uintptr_t)src, .len = strlen(src), .rev = 2,
        .obj = (uintptr_t)t->obj, .obj_cap = 65536,
        .diag = (uintptr_t)t->diag, .diag_cap = DIAG_MAX,
        .out_obj_size = (uintptr_t)obj_size,
        .out_diag_count = (uintptr_t)&diag_count,
        .ws = (uintptr_t)t->ws, .ws_cap = toolchain_workspace_bytes,
    };
    return toolchain_assemble(&ar);
}

static int run(task *t, result *out)
{
    uint64_t obj_size = 0, img_size = 0, dbg_size = 0;
    uint64_t diag_count = 0, entry = 0, dis_len = 0, consumed = 0;
    uint64_t objptr = (uint64_t)(uintptr_t)t->obj;
    uint64_t sizes[1];

    memset(out, 0, sizeof(*out));
    if (assemble_into(t, t->src, &obj_size) != TC_OK || obj_size == 0)
        return 12;

    sizes[0] = obj_size;
    link_req lr = {
        .objects = (uintptr_t)&objptr, .sizes = (uintptr_t)sizes,
        .count = 1, .flags = 1, .base = 0,
        .image = (uintptr_t)t->img, .image_cap = 65536,
        .debug = (uintptr_t)t->dbg, .debug_cap = 65536,
        .diag = (uintptr_t)t->diag, .diag_cap = DIAG_MAX,
        .out_image_size = (uintptr_t)&img_size,
        .out_diag_count = (uintptr_t)&diag_count,
        .out_debug_size = (uintptr_t)&dbg_size,
        .out_entry = (uintptr_t)&entry,
        .ws = (uintptr_t)t->ws, .ws_cap = toolchain_workspace_bytes,
    };
    if (toolchain_link(&lr) != TC_OK || img_size == 0)
        return 13;

    dis_req dr = {
        .bytes = (uintptr_t)t->img,
        .len = t->code_bytes ? t->code_bytes : img_size,
        .addr = 0, .out = (uintptr_t)t->dis, .out_cap = 65536,
        .out_len = (uintptr_t)&dis_len, .consumed = (uintptr_t)&consumed,
        .ws = (uintptr_t)t->ws, .ws_cap = toolchain_workspace_bytes,
    };
    if (toolchain_disasm(&dr) != TC_OK || consumed != dr.len)
        return 14;

    out->obj_size = (size_t)obj_size;
    out->img_size = (size_t)img_size;
    out->entry = entry;
    out->dis_len = (size_t)dis_len;
    out->dbg_size = (size_t)dbg_size;
    out->diag_count = (size_t)diag_count;
    memcpy(out->image, t->img, (size_t)img_size);
    memcpy(out->dis, t->dis, (size_t)dis_len);
    return 0;
}

static int check_same(const result *a, const result *b, const char *what)
{
    if (a->obj_size != b->obj_size || a->img_size != b->img_size ||
        a->entry != b->entry || a->dis_len != b->dis_len ||
        a->dbg_size != b->dbg_size || a->diag_count != b->diag_count ||
        memcmp(a->image, b->image, a->img_size) != 0 ||
        memcmp(a->dis, b->dis, a->dis_len) != 0) {
        fprintf(stderr, "%s: result mismatch\n", what);
        return 1;
    }
    return 0;
}

static atomic_int failures;

static void *worker(void *arg)
{
    task *t = arg;
    result got;
    for (int i = 0; i < 64; i++) {
        int rc = run(t, &got);
        if (rc != 0) {
            fprintf(stderr, "%s: run failed %d\n", t->name, rc);
            atomic_fetch_add(&failures, 1);
            return NULL;
        }
        if (check_same(&got, t->expect, t->name)) {
            atomic_fetch_add(&failures, 1);
            return NULL;
        }
    }
    self_req sr = {
        .ws = (uintptr_t)t->ws, .ws_cap = toolchain_workspace_bytes,
        .scratch = (uintptr_t)t->scratch, .scratch_cap = SELFTEST_SCRATCH_BYTES,
    };
    int rc = toolchain_self_test(&sr);
    if (rc != 0) {
        fprintf(stderr, "%s: self-test %d\n", t->name, rc);
        atomic_fetch_add(&failures, 1);
    }
    return NULL;
}

static int check_global_relocations(task *refs, task *defs)
{
    /* Two objects: calls to externs resolve through the global strmap to
       two distinct exports. */
    const char *sources[] = {
        "format ELF64\nentry start\nextrn anchor01240\nextrn anchor02169\n"
        "section '.text' executable\nstart:\ncall anchor01240\n"
        "call anchor02169\nret\n",
        "format ELF64\npublic anchor01240\npublic anchor02169\n"
        "section '.text' executable\nanchor01240:\ndb 0xa1\n"
        "anchor02169:\ndb 0xb2\n",
    };
    task *owners[2] = {refs, defs};
    uint64_t objects[] = {(uintptr_t)refs->obj, (uintptr_t)defs->obj};
    uint64_t sizes[2] = {0}, image_size = 0;
    for (size_t i = 0; i < 2; i++)
        if (assemble_into(owners[i], sources[i], &sizes[i]) != TC_OK ||
            !sizes[i])
            return 1;
    link_req lr = {
        .objects = (uintptr_t)objects, .sizes = (uintptr_t)sizes,
        .count = 2, .flags = 1,
        .image = (uintptr_t)refs->img, .image_cap = 65536,
        .out_image_size = (uintptr_t)&image_size,
        .ws = (uintptr_t)refs->ws, .ws_cap = toolchain_workspace_bytes,
    };
    if (toolchain_link(&lr) != TC_OK || image_size < 11)
        return 1;
    const unsigned char expected[] = {0xa1, 0xb2};
    for (size_t i = 0; i < 2; i++) {
        size_t offset = i * 5;
        int32_t displacement;
        memcpy(&displacement, refs->img + offset + 1, sizeof(displacement));
        int64_t target = (int64_t)offset + 5 + displacement;
        if (refs->img[offset] != 0xe8 || target < 0 ||
            (uint64_t)target >= image_size || refs->img[target] != expected[i])
            return 1;
    }
    /* A duplicate export is rejected before writing the output image. */
    uint64_t reference_size = sizes[0];
    objects[0] = objects[1];
    sizes[0] = sizes[1];
    memset(refs->img, 0xa5, (size_t)image_size);
    size_t previous_size = (size_t)image_size;
    if (toolchain_link(&lr) != TC_E_DUP || image_size != 0)
        return 1;
    for (size_t i = 0; i < previous_size; i++)
        if (refs->img[i] != 0xa5)
            return 1;

    objects[0] = 0;
    if (toolchain_link(&lr) != TC_E_FORMAT || image_size != 0)
        return 1;

    /* Restore a unique definition object, then point a symbol name outside
       the string table, and then break the table's final NUL. */
    objects[0] = (uintptr_t)refs->obj;
    sizes[0] = reference_size;
    uint32_t symbol_offset, string_offset, string_size;
    /* TCOBJ header (system/toolchain/toolchain.inc): OB_SYM_OFF 28,
       OB_STR_OFF 40, OB_STR_SIZE 44. */
    memcpy(&symbol_offset, defs->obj + 28, sizeof(symbol_offset));
    memcpy(&string_offset, defs->obj + 40, sizeof(string_offset));
    memcpy(&string_size, defs->obj + 44, sizeof(string_size));
    memcpy(defs->obj + symbol_offset, &string_size, sizeof(string_size));
    if (toolchain_link(&lr) != TC_E_FORMAT || image_size != 0)
        return 1;
    uint32_t suffix = string_size - 1;
    defs->obj[string_offset + suffix] = 'x';
    memcpy(defs->obj + symbol_offset, &suffix, sizeof(suffix));
    if (toolchain_link(&lr) != TC_E_FORMAT || image_size != 0)
        return 1;
    return 0;
}

static int check_strings_and_hex(task *t, const result *base)
{
    /* FASM strings: no escapes, a doubled quote is one quote. */
    static const struct {
        const char *src;
        int status;
        const char *want;
        size_t want_len;
    } strings[] = {
        {"format ELF64\nsection '.data' writeable\ndb 'A', 0x7f, \"z\", 0\n",
         TC_OK, "A\x7fz\0", 4},
        {"format ELF64\nsection '.data' writeable\ndb 'it''s \\n'\n", TC_OK,
         "it's \\n", 7},
        {"format ELF64\nsection '.data' writeable\ndb 'open\n", TC_E_SYNTAX,
         NULL, 0},
        {"format ELF64\nsection '.data' writeable\ndb 256\n", TC_E_RANGE, NULL,
         0},
    };
    for (size_t i = 0; i < sizeof(strings) / sizeof(strings[0]); i++) {
        uint64_t obj_size = 0;
        int status = assemble_into(t, strings[i].src, &obj_size);
        if (status != strings[i].status) {
            fprintf(stderr, "string case %zu: status %d\n", i, status);
            return 1;
        }
        if (strings[i].want) {
            uint32_t data_off, data_size;
            /* Section record 1 (.data) follows the 64-byte header. */
            memcpy(&data_off, t->obj + 64 + 32 + 16, sizeof(data_off));
            memcpy(&data_size, t->obj + 64 + 32 + 20, sizeof(data_size));
            if (data_size != strings[i].want_len ||
                memcmp(t->obj + data_off, strings[i].want, data_size)) {
                fprintf(stderr, "string case %zu bytes mismatch\n", i);
                return 1;
            }
        }
    }
    /* Disassembly prints immediates as 0x plus minimal lowercase digits. */
    static const char *const hex_text[] = {"0x1122334455667788", "0x5"};
    for (size_t i = 0; i < sizeof(hex_text) / sizeof(hex_text[0]); i++) {
        size_t n = strlen(hex_text[i]);
        int found = 0;
        for (size_t j = 0; j + n <= base->dis_len && !found; j++)
            found = memcmp(base->dis + j, hex_text[i], n) == 0 &&
                    (j + n == base->dis_len ||
                     !memchr("0123456789abcdef", base->dis[j + n], 16));
        if (!found) {
            fprintf(stderr, "disassembly lacks %s: %.*s\n", hex_text[i],
                    (int)base->dis_len, base->dis);
            return 1;
        }
    }
    return 0;
}

int main(void)
{
    static const char src_a[] =
        "use64\nentry start\nstart:\n    mov rax, 0x1122334455667788\n"
        "    add rax, 5\n    ret\n";
    static const char src_layout[] =
        "format ELF64\nentry start\nsection '.text' executable\nstart:\nret\n"
        "section '.data' writeable align 32\ndb 0x12, 0x34, 0x56\n"
        "section '.bss' writeable align 64\nrb 11\n";
    static const char src_b[] =
        "use64\nentry start\nstart:\n    mov r8, 7\n    add r8, 3\n"
        "    mov qword [rbx], r8\n    ret\n";
    task ta = {0}, tb = {0};
    result base_a, base_b, tmp;

    if (toolchain_workspace_align != WORKSPACE_ALIGN ||
        toolchain_workspace_bytes % WORKSPACE_ALIGN != 0) {
        fprintf(stderr, "unexpected workspace constants\n");
        return 1;
    }

    ta.ws = xaligned(toolchain_workspace_bytes);
    tb.ws = xaligned(toolchain_workspace_bytes);
    ta.scratch = xaligned(SELFTEST_SCRATCH_BYTES);
    tb.scratch = xaligned(SELFTEST_SCRATCH_BYTES);
    ta.obj = xaligned(65536);
    tb.obj = xaligned(65536);
    ta.img = xaligned(65536);
    tb.img = xaligned(65536);
    ta.dbg = xaligned(65536);
    tb.dbg = xaligned(65536);
    ta.dis = xaligned(65536);
    tb.dis = xaligned(65536);
    ta.diag = xaligned(DIAG_MAX * 32);
    tb.diag = xaligned(DIAG_MAX * 32);
    ta.src = src_a;
    tb.src = src_b;
    ta.name = "A";
    tb.name = "B";

    /* Kinds grouped, the first writable section on a fresh page after
       code, each at its own alignment; gaps and .bss zero-filled, nothing
       written past the image (the allocation is prefilled with 0xa5). */
    static unsigned char image[4171];
    image[0] = 0xc3;
    image[4096] = 0x12;
    image[4097] = 0x34;
    image[4098] = 0x56;
    task layout = ta;
    layout.src = src_layout;
    layout.code_bytes = 1;
    int rc = run(&layout, &tmp);
    if (rc || tmp.img_size != sizeof(image) ||
        memcmp(tmp.image, image, sizeof(image)) || ta.img[sizeof(image)] != 0xa5) {
        fprintf(stderr, "linker data, gaps or zero-fill bounds mismatch (%d)\n", rc);
        return 1;
    }

    /* An aligned start and an aligned section end must not wrap. */
    uint64_t object = (uint64_t)(uintptr_t)layout.obj;
    uint64_t size = tmp.obj_size, out_size, diagnostics;
    link_req bounds = {
        .objects = (uint64_t)(uintptr_t)&object,
        .sizes = (uint64_t)(uintptr_t)&size,
        .count = 1,
        .flags = 1,
        .image = (uint64_t)(uintptr_t)layout.img,
        .image_cap = 65536,
        .diag = (uint64_t)(uintptr_t)layout.diag,
        .diag_cap = DIAG_MAX,
        .out_image_size = (uint64_t)(uintptr_t)&out_size,
        .out_diag_count = (uint64_t)(uintptr_t)&diagnostics,
        .ws = (uint64_t)(uintptr_t)layout.ws,
        .ws_cap = toolchain_workspace_bytes,
    };
    const uint64_t bases[] = {UINT64_MAX, UINT64_MAX - 63};
    for (size_t i = 0; i < sizeof(bases) / sizeof(bases[0]); i++) {
        memset(layout.img, 0xa5, 65536);
        bounds.base = bases[i];
        if (toolchain_link(&bounds) != TC_E_RANGE || out_size || diagnostics != 1) {
            fprintf(stderr, "wrapped link address accepted (case %zu)\n", i);
            return 1;
        }
        for (size_t j = 0; j < 65536; j++) {
            if (layout.img[j] != 0xa5) {
                fprintf(stderr, "range failure modified the image at %zu\n", j);
                return 1;
            }
        }
    }
    /* Placement fits at either base. Only the relocation value leaves the
       64-bit address space (past 2^64, or below 0). */
    const char *overflow_sources[] = {
        "format ELF64\nentry start\nsection '.text' executable\nstart:\nret\n"
        "section '.data' writeable\ndq start + 0x10000\n",
        "format ELF64\nentry start\nsection '.text' executable\nstart:\nret\n"
        "section '.data' writeable\ndq start - 1\n",
    };
    const uint64_t overflow_bases[] = {UINT64_MAX - 8191, 0};
    for (size_t i = 0; i < 2; i++) {
        if (assemble_into(&layout, overflow_sources[i], &size) != TC_OK || !size) {
            fprintf(stderr, "could not assemble ABS64 overflow case %zu\n", i);
            return 1;
        }
        bounds.base = 128;
        if (toolchain_link(&bounds) != TC_OK || out_size == 0) {
            fprintf(stderr, "ABS64 control link failed (case %zu)\n", i);
            return 1;
        }
        bounds.base = overflow_bases[i];
        if (toolchain_link(&bounds) != TC_E_RANGE || out_size || diagnostics != 1) {
            fprintf(stderr, "ABS64 overflow or underflow accepted (case %zu)\n", i);
            return 1;
        }
    }
    if (check_global_relocations(&ta, &tb)) {
        fprintf(stderr, "global-symbol relocation or object validation failed\n");
        return 1;
    }
    rc = run(&ta, &base_a);
    if (rc) {
        fprintf(stderr, "baseline A failed %d\n", rc);
        return 1;
    }
    rc = run(&tb, &base_b);
    if (rc) {
        fprintf(stderr, "baseline B failed %d\n", rc);
        return 1;
    }
    if (check_strings_and_hex(&ta, &base_a)) {
        fprintf(stderr, "string data or disassembly hex formatting failed\n");
        return 1;
    }
    if (base_a.img_size == base_b.img_size &&
        memcmp(base_a.image, base_b.image, base_a.img_size) == 0) {
        fprintf(stderr, "test inputs produced identical images\n");
        return 1;
    }

    /* Interleave the two requests repeatedly on distinct workspaces. */
    for (int i = 0; i < 32; i++) {
        rc = run(&ta, &tmp);
        if (rc || check_same(&tmp, &base_a, "interleaved A"))
            return 1;
        rc = run(&tb, &tmp);
        if (rc || check_same(&tmp, &base_b, "interleaved B"))
            return 1;
    }

    /* Misaligned and undersized workspaces are rejected before use. */
    {
        unsigned char *bad = xaligned(toolchain_workspace_bytes + WORKSPACE_ALIGN);
        uint64_t obj_size = 0;
        asm_req ar = {
            .src = (uintptr_t)"nop", .len = 3, .rev = 1,
            .obj = (uintptr_t)ta.obj, .obj_cap = 65536,
            .out_obj_size = (uintptr_t)&obj_size,
            .ws = (uintptr_t)bad, .ws_cap = toolchain_workspace_bytes,
        };
        if (toolchain_assemble(&ar) != TC_OK || obj_size == 0)
            return 1;
        ar.ws = (uint64_t)(uintptr_t)(bad + 1);
        if (toolchain_assemble(&ar) != TC_E_ALIGN || obj_size != 0)
            return 1;
        ar.ws = (uint64_t)(uintptr_t)bad;
        ar.ws_cap = toolchain_workspace_bytes - 1;
        if (toolchain_assemble(&ar) != TC_E_INPUT)
            return 1;
        ar.ws_cap = toolchain_workspace_bytes;
        ar.rev = 1ull << 32;
        if (toolchain_assemble(&ar) != TC_E_INPUT)
            return 1;
        free(bad);
    }

    ta.expect = &base_a;
    tb.expect = &base_b;
    pthread_t threads[2];
    atomic_store(&failures, 0);
    if (pthread_create(&threads[0], NULL, worker, &ta) != 0 ||
        pthread_create(&threads[1], NULL, worker, &tb) != 0) {
        perror("pthread_create");
        return 1;
    }
    pthread_join(threads[0], NULL);
    pthread_join(threads[1], NULL);
    if (atomic_load(&failures) != 0) {
        fprintf(stderr, "concurrent workspace test failed\n");
        return 1;
    }

    printf("toolchain workspace test: PASS (ws=%llu, imgA=%zu, imgB=%zu)\n",
           (unsigned long long)toolchain_workspace_bytes,
           base_a.img_size, base_b.img_size);
    free(ta.ws);
    free(tb.ws);
    free(ta.scratch);
    free(tb.scratch);
    free(ta.obj);
    free(tb.obj);
    free(ta.img);
    free(tb.img);
    free(ta.dbg);
    free(tb.dbg);
    free(ta.dis);
    free(tb.dis);
    free(ta.diag);
    free(tb.diag);
    return 0;
}

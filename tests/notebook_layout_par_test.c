/* notebook_layout_par_test.c - the notebook's parallel block layout
 * (apps/notebook_layout.asm nbl_prefetch: plan, one executor node per
 * missed block or per table cell, merge) against its serial layout
 * (nbl_block), byte for byte.
 *
 * 200 random Markdown documents (paragraphs with every inline style, UTF-8
 * from several scripts and NUL bytes, headings, nested lists and quotes,
 * `run` / `output` / plain code fences, HTML blocks, GFM tables of up to 7
 * columns and 16 rows also nested in quotes and lists, thematic breaks,
 * embed lines of missing objects) are each laid out at 5 widths: first
 * serially, every block through nbl_block under one cache tag, then under a
 * second tag through nbl_prefetch over the whole document followed by
 * nbl_block per block.  Every parallel layout must equal the serial one in
 * every byte (header, items, links, data); the readback must not allocate
 * on the calling thread (every block came from the prefetch), and the
 * nodes must have run on the worker threads.  Odd documents run with the
 * WAIT double yielding at random points.  The allocator doubles poison
 * every allocation with a fresh byte, so a layout that depended on stale
 * builder memory would differ between the two builders that made it.
 *
 * The executor is runtime/exec.asm on tests/host_exec.c worker threads;
 * fonts are the image's own faces (runtime/text_faces.o); the filesystem
 * and image-cache entry points are doubles that report every object as
 * missing (embeds are planned and laid out on the calling thread). */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "host_exec.h"

#define FAIL(...) do { fprintf(stderr, "notebook-layout-par-test: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

/* apps/notebook.inc */
enum { MDOC_SIZE = 184, MDOC_NBLOCKS = 120, NBL_RENDERED = 0 };
struct bl {
    uint32_t bytes, height, nitems, nlinks, items, links, flags, role, runcode, width;
};

int text_faces_init(void);
int nbl_init(void);
struct bl *nbl_block(void *doc, uint32_t idx, uint32_t tag, uint32_t width, uint32_t mode, uint32_t piece);
void nbl_prefetch(void *doc, uint32_t first, uint64_t top, uint64_t bottom, uint32_t tag, uint32_t width);
int mdoc_init(void *doc, uint32_t hist, uint64_t budget);
void mdoc_free(void *doc);
int mdoc_edit(void *doc, uint64_t off, uint64_t removed, const void *bytes, uint64_t len);

/* mdoc_sync returns two registers */
__asm__(".globl sync2\nsync2:\n"
        "push %rbx\n mov %rsi, %rbx\n call mdoc_sync\n mov %eax, (%rbx)\n mov %edx, 4(%rbx)\n pop %rbx\n ret\n");
struct sync_result { int status; uint32_t first; };
void sync2(void *doc, struct sync_result *r);

/* ---- doubles ---- */
static _Thread_local int on_main;
static _Atomic uint64_t main_allocs, worker_allocs, poison_seq;

static void poison(void *p, uint64_t n)
{
    memset(p, (int)(atomic_fetch_add(&poison_seq, 1) * 0x9D + 0x5B) & 0xff, n);
}

void *tlsf_alloc(uint64_t n)
{
    if (!n)
        return NULL;
    void *p = NULL;
    if (posix_memalign(&p, 16, (n + 15) & ~15ull))
        return NULL;
    poison(p, n);
    atomic_fetch_add(on_main ? &main_allocs : &worker_allocs, 1);
    return p;
}
void tlsf_free(void *p) { free(p); }
void *vmap_alloc(uint64_t pages)
{
    void *p = mmap(NULL, pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED)
        return NULL;
    poison(p, pages * 4096);
    return p;
}
void vmap_free(void *p, uint64_t pages) { munmap(p, pages * 4096); }

/* every object is missing: lay_embed reports the box without probing */
uint64_t fs_find(uint32_t coll, const void *path, uint32_t len) { (void)coll; (void)path; (void)len; return 0; }
int fs_stat(void) { FAIL("fs_stat called"); }
int fs_read(void) { FAIL("fs_read called"); }
uint32_t media_sniff(void) { FAIL("media_sniff called"); }
int imgc_request(void) { FAIL("imgc_request called"); }
int svg_parse(void) { FAIL("svg_parse called"); }
uint8_t ui_fs_op[4096] __attribute__((aligned(4096)));
uint8_t ui_task_wait[64];

/* ---- random documents ---- */
static uint64_t rng = 0xD1B54A32D192ED03ull;
static uint32_t rnd(uint32_t n)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return n ? (uint32_t)(rng % n) : 0;
}

struct buf { char *p; size_t n, cap; };
static void put(struct buf *b, const char *s, size_t n)
{
    if (b->n + n + 1 > b->cap) {
        b->cap = (b->n + n + 1) * 2;
        b->p = realloc(b->p, b->cap);
    }
    memcpy(b->p + b->n, s, n);
    b->n += n;
}
static void puts_(struct buf *b, const char *s) { put(b, s, strlen(s)); }

static const char *words[] = {
    "notebook", "layout", "the", "of", "parallel", "glyph", "line", "breaking", "a", "is",
    "caf\xC3\xA9", "na\xC3\xAFve", "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E", "\xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7",
    "\xD7\xA9\xD7\x9C\xD7\x95\xD7\x9D", "\xF0\x9F\x98\x80", "\xCE\xB1\xCE\xB2\xCE\xB3", "verylongwordwithoutanybreakopportunityatall",
    "x", "12345", "\xE2\x80\x94", "end.",
};
#define NWORDS (sizeof words / sizeof words[0])

static void inline_text(struct buf *b, int nwords, int allow_links)
{
    for (int i = 0; i < nwords; i++) {
        if (i)
            puts_(b, rnd(9) ? " " : "\n");
        const char *w = words[rnd(NWORDS)];
        switch (rnd(allow_links ? 16 : 11)) {
        case 0: puts_(b, "*"); puts_(b, w); puts_(b, "*"); break;
        case 1: puts_(b, "**"); puts_(b, w); puts_(b, "**"); break;
        case 2: puts_(b, "`"); puts_(b, w); puts_(b, " code`"); break;
        case 3: puts_(b, "~~"); puts_(b, w); puts_(b, "~~"); break;
        case 4: puts_(b, "***"); puts_(b, w); puts_(b, " _in_***"); break;
        case 5: put(b, "nul\0byte", 8); break;
        case 6: puts_(b, w); puts_(b, "  \n"); puts_(b, w); break;
        case 11: puts_(b, "["); puts_(b, w); puts_(b, " *it*](http://example.com/"); puts_(b, w); puts_(b, ")"); break;
        case 12: puts_(b, "<https://a.example/"); puts_(b, w); puts_(b, ">"); break;
        case 13: puts_(b, "www.example.org/p"); break;
        case 14: puts_(b, "mail@example.com"); break;
        case 15: puts_(b, "![alt "); puts_(b, w); puts_(b, "](/img.png) tail"); break;
        default: puts_(b, w); break;
        }
    }
}

static void table(struct buf *b, const char *prefix)
{
    int cols = 1 + (int)rnd(7), rows = (int)rnd(17);
    puts_(b, prefix);
    for (int c = 0; c < cols; c++) {
        puts_(b, "| ");
        inline_text(b, rnd(4), 1);
        puts_(b, " ");
    }
    puts_(b, "|\n");
    puts_(b, prefix);
    static const char *align[] = { "---", ":--", ":-:", "--:" };
    for (int c = 0; c < cols; c++) { puts_(b, "|"); puts_(b, align[rnd(4)]); }
    puts_(b, "|\n");
    for (int r = 0; r < rows; r++) {
        puts_(b, prefix);
        int n = cols - 1 + (int)rnd(3); /* short and long rows */
        for (int c = 0; c < n; c++) {
            puts_(b, "| ");
            inline_text(b, rnd(8) == 0 ? 20 + rnd(20) : rnd(5), 1);
            puts_(b, " ");
        }
        puts_(b, "|\n");
    }
}

static void block(struct buf *b, int depth)
{
    switch (rnd(depth ? 12 : 17)) {
    case 0: case 1: case 2:
        inline_text(b, 1 + rnd(rnd(8) ? 30 : 120), 1);
        puts_(b, "\n");
        break;
    case 3: {
        int level = 1 + rnd(6);
        for (int i = 0; i < level; i++) puts_(b, "#");
        puts_(b, " ");
        inline_text(b, 1 + rnd(8), 1);
        puts_(b, "\n");
        break;
    }
    case 4:
        inline_text(b, 1 + rnd(6), 0);
        puts_(b, rnd(2) ? "\n===\n" : "\n---\n");
        break;
    case 5: {
        int ordered = rnd(2), loose = rnd(3) == 0, items = 1 + rnd(5);
        for (int i = 0; i < items; i++) {
            char m[16];
            snprintf(m, sizeof m, ordered ? "%d. " : "- ", 7 + i);
            puts_(b, m);
            inline_text(b, 1 + rnd(12), 1);
            puts_(b, "\n");
            if (depth < 2 && rnd(4) == 0) {
                puts_(b, "\n   ");
                if (rnd(2))
                    puts_(b, "- nested item\n   - and another\n");
                else
                    table(b, "   ");
            }
            if (loose)
                puts_(b, "\n");
        }
        break;
    }
    case 6:
        puts_(b, "> ");
        inline_text(b, 1 + rnd(20), 1);
        puts_(b, "\n");
        if (rnd(2)) { puts_(b, ">\n> - quoted item\n> - second\n"); }
        if (rnd(3) == 0) { puts_(b, ">\n"); table(b, "> "); }
        if (rnd(3) == 0) puts_(b, "> > nested quote\n");
        break;
    case 7:
        puts_(b, "```run\n");
        inline_text(b, 1 + rnd(6), 0);
        puts_(b, "\n```\n");
        break;
    case 8:
        puts_(b, rnd(2) ? "```run error=3\nfail now\n```\n" : "```output\nline one\n\tline\ttwo\n\n```\n");
        break;
    case 9:
        puts_(b, "```c\nint main(void) { return 0; }\n  indented\n```\n");
        break;
    case 10:
        puts_(b, rnd(2) ? "<div>\nhtml <b>block</b>\n</div>\n" : "    indented code\n    more\n");
        break;
    case 11:
        puts_(b, rnd(2) ? "---\n" : "***\n");
        break;
    case 12: case 13: case 14:
        table(b, "");
        break;
    case 15:
        puts_(b, rnd(2) ? "![image](/missing.png)\n" : "![video](/clip.webm)\n");
        break;
    default:
        puts_(b, rnd(2) ? "![](/unlabelled)\n" : "![audio](/a.ogg)\n");
        break;
    }
}

/* ---- the comparison ---- */
static void *docrec;

int main(void)
{
    static const uint32_t widths[] = { 64, 233, 480, 701, 920 };
    enum { DOCS = 200, WORKERS = 4, TAG_SERIAL = 1, TAG_PARALLEL = 2 };
    on_main = 1;
    if (text_faces_init())
        FAIL("text_faces_init failed");
    host_exec_start(WORKERS);
    if (nbl_init())
        FAIL("nbl_init failed");
    docrec = aligned_alloc(64, 256);
    uint64_t blocks = 0, bytes = 0;
    struct bl **ser = NULL;
    size_t ser_cap = 0;
    for (int d = 0; d < DOCS; d++) {
        struct buf b = { 0 };
        int n = 1 + (int)rnd(d < DOCS / 2 ? 30 : 90);
        for (int i = 0; i < n; i++) {
            block(&b, 0);
            puts_(&b, "\n");
        }
        if (mdoc_init(docrec, 2, 1u << 26))
            FAIL("mdoc_init failed");
        if (mdoc_edit(docrec, 0, 0, b.p, b.n))
            FAIL("mdoc_edit failed");
        struct sync_result sr;
        sync2(docrec, &sr);
        if (sr.status)
            FAIL("doc %d: mdoc_sync status %d", d, sr.status);
        uint32_t nb = *(uint32_t *)((uint8_t *)docrec + MDOC_NBLOCKS);
        if (nb > ser_cap) {
            ser_cap = nb;
            ser = realloc(ser, ser_cap * sizeof *ser);
        }
        atomic_store(&host_exec_yield, d & 1);
        for (size_t w = 0; w < sizeof widths / sizeof widths[0]; w++) {
            for (uint32_t i = 0; i < nb; i++) {
                struct bl *l = nbl_block(docrec, i, TAG_SERIAL, widths[w], NBL_RENDERED, 0);
                if (!l)
                    FAIL("doc %d width %u block %u: serial layout failed", d, widths[w], i);
                ser[i] = malloc(l->bytes);
                memcpy(ser[i], l, l->bytes);
            }
            nbl_prefetch(docrec, 0, 0, UINT64_MAX, TAG_PARALLEL, widths[w]);
            uint64_t before = atomic_load(&main_allocs);
            for (uint32_t i = 0; i < nb; i++) {
                struct bl *l = nbl_block(docrec, i, TAG_PARALLEL, widths[w], NBL_RENDERED, 0);
                if (!l)
                    FAIL("doc %d width %u block %u: parallel layout missing", d, widths[w], i);
                if (l->bytes != ser[i]->bytes || memcmp(l, ser[i], l->bytes)) {
                    uint32_t at = 0, lim = l->bytes < ser[i]->bytes ? l->bytes : ser[i]->bytes;
                    while (at < lim && ((uint8_t *)l)[at] == ((uint8_t *)ser[i])[at])
                        at++;
                    FAIL("doc %d width %u block %u: parallel layout differs at byte %u (%u vs %u bytes, "
                         "%u items, %u links)", d, widths[w], i, at, l->bytes, ser[i]->bytes, l->nitems, l->nlinks);
                }
                bytes += l->bytes;
                free(ser[i]);
            }
            if (atomic_load(&main_allocs) != before)
                FAIL("doc %d width %u: a block was not prefetched", d, widths[w]);
            blocks += nb;
        }
        mdoc_free(docrec);
        free(b.p);
    }
    if (!atomic_load(&worker_allocs))
        FAIL("no layout ran on a worker");
    printf("notebook-layout-par-test: %llu block layouts (%llu bytes) over %d documents x 5 widths: parallel "
           "equals serial\n", (unsigned long long)blocks, (unsigned long long)bytes, DOCS);
    return 0;
}

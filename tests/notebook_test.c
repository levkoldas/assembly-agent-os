/* notebook_test.c - host test of apps/notebook_doc.asm (Markdown document
 * with an incremental top-level block index) and apps/notebook.asm
 * persistence.
 *
 *   1. Incremental reparse equals a full parse: random Markdown documents
 *      (headings, setext underlines, paragraphs with lazy lines, bullet and
 *      ordered lists with blank-line items, block quotes, fenced and indented
 *      code, tables, thematic breaks, link reference definitions) receive
 *      random edits (inserts and deletes at arbitrary bytes and at line
 *      starts, batched between syncs); after every mdoc_sync the block index
 *      must equal the top-level blocks of md_parse over the whole text:
 *      same whole-line ranges, kinds and node-by-node subtrees (kind, aux,
 *      public flags, block-relative ranges, resolved data and title bytes).
 *      Block ids are unique.
 *   2. Fenwick scroll mapping: random heights via mdoc_set_height; for
 *      random y, mdoc_block_at equals a linear prefix scan, and
 *      mdoc_block_top equals the prefix sum.
 *   3. Persistence round trip (apps/notebook.asm): opening a missing notebook
 *      creates "/notebook-<d>.md" holding "# Notebook <d>\n" and stores it;
 *      edits schedule a save that nb_poll performs once its 500 ms deadline
 *      has passed (time_now_ns double), the stored object then holds the
 *      notebook's exact bytes (fs_replace); after the notebook record is
 *      dropped (a reboot) nb_open reloads the same bytes, and its index
 *      equals a full parse.  The fs doubles below keep objects in memory.
 * The allocator, page and filesystem entry points the modules import are
 * C doubles here. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define FAIL(...) do { fprintf(stderr, "notebook-test: "); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } while (0)

/* ---- layouts (apps/notebook.inc, lib/text/markdown.inc) ---- */
enum { MDOC_SIZE = 184, MDOC_NBLOCKS = 120, MB_SIZE = 40 };
enum { MD_NODES = 16, MD_NODE_COUNT = 24, MD_SIDE = 32, MD_NONE = 0xFFFFFFFFu };
enum { MD_CODE_BLOCK = 8, MD_TEXT = 16, MD_CODE = 19, MD_HTML = 20, MD_LINK = 24,
       MD_IMAGE = 25, MD_AUTOLINK = 26 };
enum { MDF_A_SIDE = 1, MDF_C_SIDE = 2, MDF_TITLE = 4, MDF_PUBLIC = 0x0FFF };

struct mdnode {
    uint8_t kind, aux;
    uint16_t flags;
    uint32_t parent, first, last, next, prev, start, end, a, b, c, d;
};
struct mb {
    uint32_t start, end, id, rev;
    struct mbu *unit;
    uint32_t height, hwidth;
    uint8_t kind, defs, pad[6];
};
struct mbu {
    uint8_t *src;
    uint32_t len, count;
    uint8_t *side;
    uint32_t side_len, pad;
    struct mdnode *nodes;
};
_Static_assert(sizeof(struct mdnode) == 48, "node");
_Static_assert(sizeof(struct mb) == MB_SIZE, "mb");

int mdoc_init(void *doc, uint32_t hist, uint64_t budget);
void mdoc_free(void *doc);
uint64_t mdoc_bytes(void *doc);
int mdoc_edit(void *doc, uint64_t off, uint64_t removed, const void *bytes, uint64_t len);
int64_t mdoc_read(void *doc, uint64_t off, uint64_t len, void *dst);
struct sync_result { int status; uint32_t first; };
struct mb *mdoc_block(void *doc, uint32_t idx);
uint64_t mdoc_block_top(void *doc, uint32_t idx);
uint64_t mdoc_total_height(void *doc);
int mdoc_set_height(void *doc, uint32_t idx, uint32_t h, uint32_t width);
int md_parse(const void *src, uint64_t len, void *work, uint64_t bytes);

/* mdoc_sync and mdoc_block_at return two registers. */
__asm__(".globl sync2\nsync2:\n"
        "push %rbx\n mov %rsi, %rbx\n call mdoc_sync\n mov %eax, (%rbx)\n mov %edx, 4(%rbx)\n pop %rbx\n ret\n"
        ".globl at2\nat2:\n"
        "push %rbx\n mov %rdx, %rbx\n call mdoc_block_at\n mov %eax, (%rbx)\n mov %rdx, 8(%rbx)\n pop %rbx\n ret\n");
void sync2(void *doc, struct sync_result *r);
struct at_result { uint32_t idx, pad; uint64_t top; };
void at2(void *doc, uint64_t y, struct at_result *r);

/* ---- doubles ---- */
void *tlsf_alloc(uint64_t n) {
    if (!n) return NULL;
    void *p = NULL;
    if (posix_memalign(&p, 16, n)) return NULL;
    memset(p, 0xA5, n);
    return p;
}
void tlsf_free(void *p) { free(p); }
void *vmap_alloc(uint64_t pages) {
    void *p = mmap(NULL, pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}
void vmap_free(void *p, uint64_t pages) { munmap(p, pages * 4096); }

/* ---- reference ---- */
static uint8_t *ref_work;
static size_t ref_work_size = 256u << 20;
static uint32_t doc_len;
static uint8_t *text;

static uint32_t line_start(const uint8_t *s, uint32_t p) {
    while (p && s[p - 1] != '\n') p--;
    return p;
}
static uint32_t line_end(const uint8_t *s, uint32_t len, const struct mdnode *n) {
    uint32_t a = line_start(s, n->start), e = n->end;
    if (e > a && s[e - 1] == '\n') return e;
    if (e <= a) e = a;
    while (e < len && s[e] != '\n') e++;
    return e < len ? e + 1 : len;
}
static int is_data(int k) {
    return k == MD_CODE_BLOCK || k == MD_TEXT || k == MD_CODE || k == MD_HTML || k == MD_LINK ||
           k == MD_IMAGE || k == MD_AUTOLINK;
}

/* Serialize the subtree of node r of a tree whose source is src (ranges
 * relative to base) into out. */
struct buf { uint8_t *p; size_t n, cap; };
static void put(struct buf *b, const void *d, size_t n) {
    if (b->n + n > b->cap) { b->cap = (b->n + n) * 2 + 64; b->p = realloc(b->p, b->cap); }
    memcpy(b->p + b->n, d, n); b->n += n;
}
static void put32(struct buf *b, uint32_t v) { put(b, &v, 4); }
static void serialize(struct buf *o, const struct mdnode *nodes, uint32_t r, const uint8_t *src,
                      const uint8_t *side, uint32_t base) {
    const struct mdnode *n = &nodes[r];
    put32(o, n->kind | n->aux << 8 | (uint32_t)(n->flags & MDF_PUBLIC & ~(MDF_A_SIDE | MDF_C_SIDE)) << 16);
    put32(o, n->start - base);
    put32(o, n->end - base);
    if (is_data(n->kind)) {
        put32(o, n->b);
        if (n->b) put(o, (n->flags & MDF_A_SIDE ? side : src) + n->a, n->b);
        if (n->flags & MDF_TITLE) {
            put32(o, n->d);
            if (n->d) put(o, (n->flags & MDF_C_SIDE ? side : src) + n->c, n->d);
        }
    } else {
        put32(o, n->a);
        put32(o, n->kind == 7 ? 0 : n->b); /* MD_ITEM B is the parser's line number */
    }
    uint32_t c = n->first, count = 0;
    for (; c != MD_NONE; c = nodes[c].next) count++;
    put32(o, count);
    for (c = n->first; c != MD_NONE; c = nodes[c].next) {
        if (nodes[c].parent != r) FAIL("parent link broken");
        serialize(o, nodes, c, src, side, base);
    }
}

static void check_index(void *doc, const char *when) {
    if (mdoc_bytes(doc) != doc_len) FAIL("%s: length %llu != %u", when, (unsigned long long)mdoc_bytes(doc), doc_len);
    uint8_t *back = malloc(doc_len + 1);
    if (doc_len && mdoc_read(doc, 0, doc_len, back) != (int64_t)doc_len) FAIL("%s: read failed", when);
    if (memcmp(back, text, doc_len)) FAIL("%s: piece tree bytes differ", when);
    free(back);
    if (md_parse(text, doc_len, ref_work, ref_work_size)) FAIL("%s: reference parse failed", when);
    const struct mdnode *nodes = *(struct mdnode **)(ref_work + MD_NODES);
    const uint8_t *side = *(uint8_t **)(ref_work + MD_SIDE);
    uint32_t nb = *(uint32_t *)((uint8_t *)doc + MDOC_NBLOCKS), i = 0;
    struct buf a = {0}, b = {0};
    for (uint32_t c = nodes[0].first; c != MD_NONE; c = nodes[c].next, i++) {
        if (i >= nb) FAIL("%s: index has %u blocks, parse has more", when, nb);
        struct mb *m = mdoc_block(doc, i);
        uint32_t s = line_start(text, nodes[c].start), e = line_end(text, doc_len, &nodes[c]);
        if (m->start != s || m->end != e || m->kind != nodes[c].kind)
            FAIL("%s: block %u [%u,%u) kind %u, expected [%u,%u) kind %u", when, i, m->start, m->end,
                 m->kind, s, e, nodes[c].kind);
        if (m->unit->len != e - s || memcmp(m->unit->src, text + s, e - s))
            FAIL("%s: block %u source copy differs", when, i);
        a.n = b.n = 0;
        serialize(&a, nodes, c, text, side, s);
        serialize(&b, m->unit->nodes, 0, m->unit->src, m->unit->side, 0);
        if (a.n != b.n || memcmp(a.p, b.p, a.n)) {
            if (getenv("NB_DEBUG")) {
                fprintf(stderr, "---- text\n%.*s\n---- block [%u,%u)\n%.*s\n----\n", (int)doc_len, text, s, e, (int)(e - s), text + s);
                fprintf(stderr, "ref %zu bytes, idx %zu bytes\n", a.n, b.n);
                for (size_t q = 0; q < a.n || q < b.n; q += 4) {
                    uint32_t x = q < a.n ? *(uint32_t *)(a.p + q) : 0, y = q < b.n ? *(uint32_t *)(b.p + q) : 0;
                    fprintf(stderr, "%5zu %08x %08x%s\n", q, x, y, x != y ? " <--" : "");
                }
            }
            FAIL("%s: block %u subtree differs (kind %u at %u)", when, i, m->kind, s);
        }
        for (uint32_t j = 0; j < i; j++)
            if (mdoc_block(doc, j)->id == m->id) FAIL("%s: duplicate block id %u", when, m->id);
    }
    if (i != nb) FAIL("%s: index has %u blocks, parse has %u", when, nb, i);
    free(a.p); free(b.p);
}

/* ---- random documents ---- */
static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(uint32_t n) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return n ? (uint32_t)(rng % n) : 0;
}
static const char *snippets[] = {
    "# Heading\n", "## Second *level*\n", "Paragraph text with **bold** and _em_.\n",
    "lazy continuation line\n", "\n", "\n\n", "- item one\n", "- item two\n", "\n  continued item\n",
    "1. first\n", "2) second\n", "> quote line\n", "> > nested\n", "```run\nls /\n```\n",
    "```output\nhello\n```\n", "~~~\ncode ~~~ inside\n", "~~~\n", "    indented code\n", "---\n",
    "***\n", "Setext\n===\n", "Title\n---\n", "| a | b |\n|---|:-:|\n| 1 | 2 |\n", "| x | y |\n",
    "![image](/cat.jpg)\n", "[link](http://example.com \"t\") and <http://a.b>\n",
    "text with `code span` and &amp; entity &#35;\n", "<div>\nhtml\n</div>\n", "[ref]\n",
    "[ref]: /target \"Title\"\n", "www.example.com and a@b.co\n", "\\* escaped\n", "~~strike~~\n",
    "  - nested\n    - deeper\n", "line  \nhard break\n", "* star\n+ plus\n",
};
#define NSNIP (sizeof snippets / sizeof snippets[0])

static void apply(void *doc, uint32_t off, uint32_t del, const char *ins, uint32_t inslen) {
    if (mdoc_edit(doc, off, del, ins, inslen)) FAIL("mdoc_edit failed at %u -%u +%u", off, del, inslen);
    uint8_t *t = malloc(doc_len - del + inslen + 1);
    memcpy(t, text, off);
    memcpy(t + off, ins, inslen);
    memcpy(t + off + inslen, text + off + del, doc_len - off - del);
    free(text);
    text = t;
    doc_len = doc_len - del + inslen;
}

static void sync_check(void *doc, const char *when) {
    struct sync_result r;
    sync2(doc, &r);
    if (r.status) FAIL("%s: mdoc_sync status %d", when, r.status);
    check_index(doc, when);
}

static void incremental(void) {
    static uint8_t docrec[MDOC_SIZE] __attribute__((aligned(16)));
    void *doc = docrec;
    unsigned edits = 0, syncs = 0;
    for (int round = 0; round < 40; round++) {
        if (mdoc_init(doc, 4, 1u << 24)) FAIL("mdoc_init failed");
        free(text); text = malloc(1); doc_len = 0;
        int allow_defs = round % 4 == 3;
        unsigned nsn = allow_defs ? NSNIP : NSNIP - 2; /* the last snippets hold "]:" */
        for (int k = 0; k < 30; k++) {
            const char *s = snippets[rnd(nsn)];
            if (!allow_defs && strstr(s, "]:")) continue;
            apply(doc, doc_len, 0, s, (uint32_t)strlen(s));
        }
        sync_check(doc, "initial");
        for (int e = 0; e < 300; e++) {
            int batch = 1 + rnd(3);
            for (int k = 0; k < batch; k++) {
                uint32_t off = doc_len ? rnd(doc_len + 1) : 0;
                if (rnd(2)) off = line_start(text, off);
                uint32_t del = 0;
                if (rnd(3) == 0 && off < doc_len) del = 1 + rnd(doc_len - off < 40 ? doc_len - off : 40);
                const char *ins = "";
                char one[2] = {0};
                switch (rnd(5)) {
                case 0: ins = ""; break;
                case 1: one[0] = "\n-#>*`|=a 1\t"[rnd(12)]; ins = one; break;
                default: ins = snippets[rnd(nsn)]; break;
                }
                if (!allow_defs && strstr(ins, "]:")) ins = "plain\n";
                apply(doc, off, del, ins, (uint32_t)strlen(ins));
                edits++;
            }
            sync_check(doc, "edit");
            syncs++;
        }
        mdoc_free(doc);
    }
    printf("notebook-test: incremental reparse equals full parse over %u edits, %u syncs\n", edits, syncs);
}

static void fenwick(void) {
    static uint8_t docrec[MDOC_SIZE] __attribute__((aligned(16)));
    void *doc = docrec;
    if (mdoc_init(doc, 2, 1u << 20)) FAIL("mdoc_init failed");
    free(text); text = malloc(1); doc_len = 0;
    for (int k = 0; k < 400; k++) apply(doc, doc_len, 0, "para\n\n", 6);
    sync_check(doc, "fenwick setup");
    uint32_t nb = *(uint32_t *)((uint8_t *)doc + MDOC_NBLOCKS);
    if (nb != 400) FAIL("expected 400 blocks, got %u", nb);
    uint32_t *h = calloc(nb, 4);
    for (uint32_t j = 0; j < nb; j++) h[j] = mdoc_block(doc, j)->height; /* estimates */
    for (int round = 0; round < 2000; round++) {
        uint32_t i = rnd(nb), v = rnd(5) == 0 ? 0 : 1 + rnd(300);
        mdoc_set_height(doc, i, v, 800);
        h[i] = v;
        uint64_t total = 0;
        for (uint32_t j = 0; j < nb; j++) total += h[j];
        if (mdoc_total_height(doc) != total) FAIL("total height %llu != %llu",
                                                 (unsigned long long)mdoc_total_height(doc), (unsigned long long)total);
        uint64_t y = rnd((uint32_t)total + 50), pre = 0;
        uint32_t want = nb;
        for (uint32_t j = 0; j < nb; j++) {
            if (y < pre + h[j]) { want = j; break; }
            pre += h[j];
        }
        struct at_result r;
        at2(doc, y, &r);
        if (r.idx != want || r.top != (want == nb ? total : pre))
            FAIL("block_at(%llu) = %u top %llu, want %u top %llu", (unsigned long long)y, r.idx,
                 (unsigned long long)r.top, want, (unsigned long long)pre);
        uint32_t q = rnd(nb + 1);
        uint64_t p = 0;
        for (uint32_t j = 0; j < q; j++) p += h[j];
        if (mdoc_block_top(doc, q) != p) FAIL("block_top(%u) wrong", q);
    }
    /* an edit in the middle keeps the other blocks' heights and ids */
    uint32_t id_after = mdoc_block(doc, 300)->id;
    apply(doc, 6 * 200, 0, "# x\n\n", 5);
    sync_check(doc, "fenwick edit");
    if (*(uint32_t *)((uint8_t *)doc + MDOC_NBLOCKS) != nb + 1) FAIL("middle insert block count");
    if (mdoc_block(doc, 301)->id != id_after || mdoc_block(doc, 301)->height != h[300])
        FAIL("a block after the edit lost its id or height");
    uint64_t sum = 0;
    for (uint32_t j = 0; j <= nb; j++) sum += mdoc_block(doc, j)->height;
    if (mdoc_total_height(doc) != sum) FAIL("Fenwick tree not rebuilt after a splice");
    free(h);
    mdoc_free(doc);
    printf("notebook-test: Fenwick offset<->block mapping matches a linear scan (2000 cases)\n");
}

/* ---- filesystem and clock doubles for apps/notebook.asm ---- */
#define FS_MAX 16
static struct { char name[32]; uint32_t len; uint8_t *data; uint64_t rev; } fs_objs[FS_MAX];
static uint32_t fs_count;
static uint64_t now_ns = 1000000000ull;
uint64_t time_now_ns(void) { return now_ns; }
/* The FS_OP record apps/notebook.asm passes in r9 (system/work_dispatch.asm in
 * the image); the fs doubles below never dereference it. */
unsigned char ui_fs_op[4096] __attribute__((aligned(4096)));
uint64_t fs_find(uint64_t coll, const char *name, uint32_t len) {
    if (coll != 1) return 0;
    for (uint32_t i = 0; i < fs_count; i++)
        if (strlen(fs_objs[i].name) == len && !memcmp(fs_objs[i].name, name, len)) return i + 1;
    return 0;
}
int fs_create(uint64_t coll, const char *name, uint32_t len, uint32_t type, uint64_t *out) {
    if (coll != 1 || type != 1 || len >= 32 || fs_find(coll, name, len) || fs_count == FS_MAX) return -1;
    memcpy(fs_objs[fs_count].name, name, len);
    fs_objs[fs_count].name[len] = 0;
    *out = ++fs_count;
    return 0;
}
int fs_stat(uint64_t id, uint64_t *len, uint32_t *type, uint64_t *rev) {
    if (!id || id > fs_count) return -1;
    if (len) *len = fs_objs[id - 1].len;
    if (type) *type = 1;
    if (rev) *rev = fs_objs[id - 1].rev;
    return 0;
}
int fs_read(uint64_t id, uint64_t off, void *buf, uint32_t len) {
    if (!id || id > fs_count || off > fs_objs[id - 1].len) return -1;
    uint32_t n = fs_objs[id - 1].len - (uint32_t)off;
    if (n > len) n = len;
    memcpy(buf, fs_objs[id - 1].data + off, n);
    return (int)n;
}
int fs_replace(uint64_t id, const void *buf, uint32_t len) {
    if (!id || id > fs_count) return -1;
    free(fs_objs[id - 1].data);
    fs_objs[id - 1].data = malloc(len + 1);
    memcpy(fs_objs[id - 1].data, buf, len);
    fs_objs[id - 1].len = len;
    fs_objs[id - 1].rev++;
    return (int)len;
}

int nb_open(uint32_t d);
void *nb_record(uint32_t d);
int nb_append(uint32_t d, const void *bytes, uint64_t len);
uint64_t nb_poll(void);
enum { NB_SAVE_DUE = MDOC_SIZE + 16, NB_LOADED = MDOC_SIZE + 24, NB_SIZE_PREFIX = MDOC_SIZE + 26 };

static void persistence(void) {
    if (nb_open(3)) FAIL("nb_open(3) on an empty filesystem failed");
    uint64_t id = fs_find(1, "/notebook-3.md", 14);
    if (!id || fs_objs[id - 1].len != 13 || memcmp(fs_objs[id - 1].data, "# Notebook 3\n", 13))
        FAIL("a new notebook was not stored with its heading");
    const char cell[] = "```run\nls\n```\n```output\nhello\n```\n![image](/cat.png)\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n";
    if (nb_append(3, cell, sizeof cell - 1)) FAIL("nb_append failed");
    uint8_t *rec = nb_record(3);
    if (*(uint64_t *)(rec + NB_SAVE_DUE) == 0) FAIL("an edit scheduled no save");
    if (nb_poll() == (uint64_t)-1) FAIL("nb_poll reported no pending save");
    if (fs_objs[id - 1].len != 13) FAIL("the save ran before its 500 ms debounce");
    now_ns += 600000000ull;
    if (nb_poll() != (uint64_t)-1 || *(uint64_t *)(rec + NB_SAVE_DUE)) FAIL("the due save did not run");
    void *doc = rec;
    uint64_t n = mdoc_bytes(doc);
    uint8_t *mem = malloc(n);
    if (mdoc_read(doc, 0, n, mem) != (int64_t)n) FAIL("mdoc_read failed");
    if (fs_objs[id - 1].len != n || memcmp(fs_objs[id - 1].data, mem, n)) FAIL("stored bytes differ from the notebook");
    /* reboot: the record is dropped, the stored object reloads */
    mdoc_free(doc);
    memset(rec, 0, NB_SIZE_PREFIX);
    if (nb_open(3)) FAIL("reopening the stored notebook failed");
    if (mdoc_bytes(doc) != n) FAIL("reloaded length differs");
    uint8_t *back = malloc(n);
    if (mdoc_read(doc, 0, n, back) != (int64_t)n || memcmp(back, mem, n)) FAIL("reloaded bytes differ");
    free(text);
    text = malloc(n);
    memcpy(text, mem, n);
    doc_len = (uint32_t)n;
    sync_check(doc, "reload");
    free(back);
    free(mem);
    printf("notebook-test: persistence round trip of %llu bytes (create, debounced save, reload)\n",
           (unsigned long long)n);
}

int main(void) {
    ref_work = malloc(ref_work_size);
    incremental();
    fenwick();
    persistence();
    return 0;
}

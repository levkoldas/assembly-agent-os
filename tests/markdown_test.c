/* markdown-test: conformance and robustness of lib/text/markdown.asm.
 *
 * usage: markdown_test spec-0.31.2.json gfm-extensions.json
 *
 * 1. Every CommonMark 0.31.2 example and every GFM table / strikethrough /
 *    autolink extension example is parsed by md_parse, rendered to HTML from
 *    the node records by the renderer below (cmark 0.31.2 html.c with
 *    CMARK_OPT_UNSAFE and cmark-gfm's table/strikethrough HTML), and compared
 *    byte for byte with the expected HTML.  Byte equality implies equality
 *    after the spec's normalize.py rules.  Raw HTML blocks and inline HTML
 *    are emitted verbatim from their MD_HTML_BLOCK / MD_HTML records, so the
 *    raw-HTML examples verify those records too; the OS shows them as code,
 *    which is a display decision, not a parse difference.
 * 2. Work budget: for every example the smallest accepted work size is
 *    found; every smaller size must return MD_E_BUDGET and the minimum must
 *    give the same HTML; bytes past the given size must stay untouched.
 * 3. Differential fuzzing against the host libcmark 0.31.2 on random
 *    documents over an alphabet that cannot trigger the GFM extensions
 *    (no '|', '~', '@', 'w', no "://"), skipping the constructs where this
 *    parser follows the spec text instead of cmark (see markdown.asm).
 * 4. Linear time: pathological inputs (cmark test/pathological_tests.py
 *    shapes) at n and 8n must scale by less than 24x. */
#define _POSIX_C_SOURCE 200809L
#include <cmark.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern int md_parse(const char *src, uint64_t len, void *work, uint64_t bytes);

/* ------------------------------------------------- markdown.inc mirror ---- */
enum { MD_OK = 0, MD_E_BUDGET = 1, MD_E_INPUT = 2 };
#define MD_NONE 0xFFFFFFFFu
enum {
    MD_FREE, MD_DOCUMENT, MD_PARAGRAPH, MD_HEADING, MD_THEMATIC, MD_QUOTE,
    MD_LIST, MD_ITEM, MD_CODE_BLOCK, MD_HTML_BLOCK, MD_TABLE, MD_ROW, MD_CELL,
    MD_LINE,
    MD_TEXT = 16, MD_SOFTBREAK, MD_HARDBREAK, MD_CODE, MD_HTML, MD_EMPH,
    MD_STRONG, MD_STRIKE, MD_LINK, MD_IMAGE, MD_AUTOLINK
};
enum {
    MDF_A_SIDE = 0x1, MDF_C_SIDE = 0x2, MDF_TITLE = 0x4, MDF_SETEXT = 0x8,
    MDF_ORDERED = 0x10, MDF_TIGHT = 0x20, MDF_FENCED = 0x40, MDF_HEADER = 0x80,
    MDF_MAILTO = 0x100, MDF_WWW = 0x200, MDF_EXTENDED = 0x400
};
typedef struct {
    uint8_t kind, aux;
    uint16_t flags;
    uint32_t parent, first, last, next, prev, start, end, a, b, c, d;
} Node;
_Static_assert(sizeof(Node) == 48, "MDN_SIZE");
typedef struct {
    const char *src;
    uint64_t src_len;
    Node *nodes;
    uint32_t node_count, pad;
    const char *side;
    uint64_t side_len;
} Work;
#define MD_WORK_MIN (48 + 528 + 64)

/* ------------------------------------------------------------ buffers ---- */
typedef struct {
    char *p;
    size_t n, cap;
} Buf;
static void put(Buf *b, const char *s, size_t n)
{
    if (b->n + n + 1 > b->cap) {
        b->cap = (b->n + n + 1) * 2;
        b->p = realloc(b->p, b->cap);
        if (!b->p) abort();
    }
    memcpy(b->p + b->n, s, n);
    b->n += n;
    b->p[b->n] = 0;
}
static void puts_(Buf *b, const char *s) { put(b, s, strlen(s)); }
static void putc_(Buf *b, char c) { put(b, &c, 1); }

/* -------------------------------------------------------- HTML render ---- */
static const Work *W;

static const char *data_a(const Node *n)
{
    return (n->flags & MDF_A_SIDE ? W->side : W->src) + n->a;
}
static const char *data_c(const Node *n)
{
    return (n->flags & MDF_C_SIDE ? W->side : W->src) + n->c;
}
static const Node *node(uint32_t i) { return &W->nodes[i]; }

/* A NUL byte stands for U+FFFD. */
static void put_fffd(Buf *b, const char *s, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (s[i]) putc_(b, s[i]);
        else puts_(b, "\xEF\xBF\xBD");
    }
}
static void escape_html(Buf *b, const char *s, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        switch (s[i]) {
        case '&': puts_(b, "&amp;"); break;
        case '<': puts_(b, "&lt;"); break;
        case '>': puts_(b, "&gt;"); break;
        case '"': puts_(b, "&quot;"); break;
        case 0: puts_(b, "\xEF\xBF\xBD"); break;
        default: putc_(b, s[i]);
        }
    }
}
static void escape_href(Buf *b, const char *s, size_t n)
{
    static const char safe[] = "-_.+!*(),%#@?=;:/$~";
    char hex[4];
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == 0) {
            puts_(b, "%EF%BF%BD");
        } else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                   (c < 128 && strchr(safe, c))) {
            putc_(b, (char)c);
        } else if (c == '&') {
            puts_(b, "&amp;");
        } else if (c == '\'') {
            puts_(b, "&#x27;");
        } else {
            snprintf(hex, sizeof hex, "%%%02X", c);
            puts_(b, hex);
        }
    }
}
static void cr(Buf *b)
{
    if (b->n && b->p[b->n - 1] != '\n') putc_(b, '\n');
}
static void render(Buf *b, uint32_t i);
static void children(Buf *b, uint32_t i)
{
    for (uint32_t c = node(i)->first; c != MD_NONE; c = node(c)->next) render(b, c);
}
static void plain(Buf *b, uint32_t i)
{
    for (uint32_t c = node(i)->first; c != MD_NONE; c = node(c)->next) {
        const Node *n = node(c);
        switch (n->kind) {
        case MD_TEXT: case MD_CODE: case MD_HTML: escape_html(b, data_a(n), n->b); break;
        case MD_SOFTBREAK: case MD_HARDBREAK: putc_(b, ' '); break;
        default: plain(b, c);
        }
    }
}
static void lines(Buf *b, uint32_t i, int escape)
{
    for (uint32_t c = node(i)->first; c != MD_NONE; c = node(c)->next) {
        const Node *l = node(c);
        for (uint32_t k = 0; k < l->a; k++) putc_(b, ' ');
        if (escape) escape_html(b, W->src + l->start, l->end - l->start);
        else put_fffd(b, W->src + l->start, l->end - l->start);
        putc_(b, '\n');
    }
}
static void link_dest(Buf *b, const Node *n)
{
    if (n->kind == MD_AUTOLINK) {
        if (n->flags & MDF_MAILTO) puts_(b, "mailto:");
        if (n->flags & MDF_WWW) puts_(b, "http://");
    }
    escape_href(b, data_a(n), n->b);
}
static void cell_open(Buf *b, int header, unsigned align)
{
    static const char *const names[] = {"", " align=\"left\"", " align=\"center\"",
                                        " align=\"right\""};
    cr(b);
    puts_(b, header ? "<th" : "<td");
    puts_(b, names[align & 3]);
    putc_(b, '>');
}
static void render(Buf *b, uint32_t i)
{
    const Node *n = node(i);
    char tmp[64];
    switch (n->kind) {
    case MD_DOCUMENT:
        children(b, i);
        break;
    case MD_QUOTE:
        cr(b);
        puts_(b, "<blockquote>\n");
        children(b, i);
        cr(b);
        puts_(b, "</blockquote>\n");
        break;
    case MD_LIST:
        cr(b);
        if (!(n->flags & MDF_ORDERED)) puts_(b, "<ul>\n");
        else if (n->a == 1) puts_(b, "<ol>\n");
        else {
            snprintf(tmp, sizeof tmp, "<ol start=\"%u\">\n", n->a);
            puts_(b, tmp);
        }
        children(b, i);
        puts_(b, n->flags & MDF_ORDERED ? "</ol>\n" : "</ul>\n");
        break;
    case MD_ITEM:
        cr(b);
        puts_(b, "<li>");
        children(b, i);
        puts_(b, "</li>\n");
        break;
    case MD_HEADING:
        cr(b);
        snprintf(tmp, sizeof tmp, "<h%u>", n->aux);
        puts_(b, tmp);
        children(b, i);
        snprintf(tmp, sizeof tmp, "</h%u>\n", n->aux);
        puts_(b, tmp);
        break;
    case MD_CODE_BLOCK:
        cr(b);
        if (n->b == 0) {
            puts_(b, "<pre><code>");
        } else {
            const char *info = data_a(n);
            size_t w = 0;
            while (w < n->b && !strchr(" \t\n\v\f\r", info[w])) w++;
            puts_(b, "<pre><code class=\"");
            if (n->b < 9 || memcmp(info, "language-", 9)) puts_(b, "language-");
            escape_html(b, info, w);
            puts_(b, "\">");
        }
        lines(b, i, 1);
        puts_(b, "</code></pre>\n");
        break;
    case MD_HTML_BLOCK:
        cr(b);
        lines(b, i, 0);
        cr(b);
        break;
    case MD_THEMATIC:
        cr(b);
        puts_(b, "<hr />\n");
        break;
    case MD_PARAGRAPH: {
        uint32_t gp = n->parent == MD_NONE ? MD_NONE : node(n->parent)->parent;
        int tight = gp != MD_NONE && node(gp)->kind == MD_LIST && (node(gp)->flags & MDF_TIGHT);
        if (!tight) {
            cr(b);
            puts_(b, "<p>");
        }
        children(b, i);
        if (!tight) puts_(b, "</p>\n");
        break;
    }
    case MD_TABLE: {
        cr(b);
        puts_(b, "<table>");
        int body = 0;
        const Node *head = node(n->first);
        for (uint32_t r = n->first; r != MD_NONE; r = node(r)->next) {
            const Node *row = node(r);
            int header = row->flags & MDF_HEADER;
            cr(b);
            if (header) {
                puts_(b, "<thead>");
                cr(b);
            } else if (!body) {
                puts_(b, "<tbody>");
                cr(b);
                body = 1;
            }
            puts_(b, "<tr>");
            uint32_t col = 0, hc = head->first;
            for (uint32_t c = row->first; c != MD_NONE; c = node(c)->next, col++) {
                cell_open(b, header, node(c)->aux);
                children(b, c);
                puts_(b, header ? "</th>" : "</td>");
                hc = node(hc)->next;
            }
            for (; col < n->a; col++, hc = node(hc)->next) {
                cell_open(b, header, node(hc)->aux);
                puts_(b, header ? "</th>" : "</td>");
            }
            cr(b);
            puts_(b, "</tr>");
            if (header) {
                cr(b);
                puts_(b, "</thead>");
            }
        }
        if (body) {
            cr(b);
            puts_(b, "</tbody>");
            cr(b);
        }
        cr(b);
        puts_(b, "</table>");
        cr(b);
        break;
    }
    case MD_TEXT:
        escape_html(b, data_a(n), n->b);
        break;
    case MD_SOFTBREAK:
        putc_(b, '\n');
        break;
    case MD_HARDBREAK:
        puts_(b, "<br />\n");
        break;
    case MD_CODE:
        puts_(b, "<code>");
        escape_html(b, data_a(n), n->b);
        puts_(b, "</code>");
        break;
    case MD_HTML:
        put_fffd(b, data_a(n), n->b);
        break;
    case MD_EMPH:
        puts_(b, "<em>");
        children(b, i);
        puts_(b, "</em>");
        break;
    case MD_STRONG:
        puts_(b, "<strong>");
        children(b, i);
        puts_(b, "</strong>");
        break;
    case MD_STRIKE:
        puts_(b, "<del>");
        children(b, i);
        puts_(b, "</del>");
        break;
    case MD_LINK:
    case MD_AUTOLINK:
        puts_(b, "<a href=\"");
        link_dest(b, n);
        if (n->flags & MDF_TITLE) {
            puts_(b, "\" title=\"");
            escape_html(b, data_c(n), n->d);
        }
        puts_(b, "\">");
        children(b, i);
        puts_(b, "</a>");
        break;
    case MD_IMAGE:
        puts_(b, "<img src=\"");
        link_dest(b, n);
        puts_(b, "\" alt=\"");
        plain(b, i);
        if (n->flags & MDF_TITLE) {
            puts_(b, "\" title=\"");
            escape_html(b, data_c(n), n->d);
        }
        puts_(b, "\" />");
        break;
    default:
        snprintf(tmp, sizeof tmp, "<!-- bad node kind %u -->", n->kind);
        puts_(b, tmp);
    }
}

/* -------------------------------------------------- structure checks ---- */
static int check_tree(const Work *w, uint64_t len)
{
    /* Every reachable node: links consistent, ranges inside the source. */
    uint32_t count = w->node_count;
    if (count == 0 || w->nodes[0].kind != MD_DOCUMENT || w->nodes[0].parent != MD_NONE) return 0;
    for (uint32_t i = 0; i < count; i++) {
        const Node *n = &w->nodes[i];
        if (n->kind == MD_FREE) continue;
        if (n->start > n->end || n->end > len) return 0;
        if (n->flags & 0xF000) return 0;
        uint32_t prev = MD_NONE;
        for (uint32_t c = n->first; c != MD_NONE; c = w->nodes[c].next) {
            if (c >= count || w->nodes[c].parent != i || w->nodes[c].prev != prev) return 0;
            if (w->nodes[c].kind == MD_FREE) return 0;
            prev = c;
        }
        if (n->last != prev) return 0;
        if ((n->kind == MD_TEXT || n->kind == MD_CODE || n->kind == MD_HTML ||
             n->kind == MD_LINK || n->kind == MD_IMAGE || n->kind == MD_AUTOLINK ||
             n->kind == MD_CODE_BLOCK)) {
            uint64_t lim = n->flags & MDF_A_SIDE ? w->side_len : len;
            if ((uint64_t)n->a + n->b > lim) return 0;
        }
        if ((n->flags & MDF_TITLE) &&
            (uint64_t)n->c + n->d > (n->flags & MDF_C_SIDE ? w->side_len : len))
            return 0;
    }
    return 1;
}

/* ------------------------------------------------------------- parsing ---- */
static uint8_t *work_mem;
static size_t work_cap;

static int parse(const char *src, size_t len, size_t bytes, Buf *html)
{
    if (bytes + 4096 > work_cap) {
        free(work_mem);
        work_cap = bytes + 4096;
        work_mem = malloc(work_cap);
        if (!work_mem) abort();
    }
    memset(work_mem + bytes, 0xA5, 4096);
    int r = md_parse(src, len, work_mem, bytes);
    for (size_t i = 0; i < 4096; i++)
        if (work_mem[bytes + i] != 0xA5) {
            printf("FAIL md_parse wrote past the work size %zu\n", bytes);
            exit(1);
        }
    if (r != MD_OK) return r;
    W = (const Work *)work_mem;
    if (W->src != src || W->src_len != len) return -1;
    if (!check_tree(W, len)) return -2;
    html->n = 0;
    puts_(html, "");
    render(html, 0);
    return MD_OK;
}

static size_t ample(size_t len) { return 256 * len + (1u << 20); }

/* ---------------------------------------------------------------- JSON ---- */
typedef struct {
    char *markdown, *html, *section;
    size_t markdown_len;
    long example;
} Example;

static const char *jp;
static void ws(void)
{
    while (*jp == ' ' || *jp == '\n' || *jp == '\r' || *jp == '\t') jp++;
}
static void utf8_put(Buf *b, unsigned cp)
{
    char o[4];
    if (cp < 0x80) { o[0] = (char)cp; put(b, o, 1); }
    else if (cp < 0x800) { o[0] = (char)(0xC0 | cp >> 6); o[1] = (char)(0x80 | (cp & 0x3F)); put(b, o, 2); }
    else if (cp < 0x10000) {
        o[0] = (char)(0xE0 | cp >> 12); o[1] = (char)(0x80 | (cp >> 6 & 0x3F));
        o[2] = (char)(0x80 | (cp & 0x3F)); put(b, o, 3);
    } else {
        o[0] = (char)(0xF0 | cp >> 18); o[1] = (char)(0x80 | (cp >> 12 & 0x3F));
        o[2] = (char)(0x80 | (cp >> 6 & 0x3F)); o[3] = (char)(0x80 | (cp & 0x3F)); put(b, o, 4);
    }
}
static char *jstring(size_t *len)
{
    Buf b = {0};
    puts_(&b, "");
    if (*jp++ != '"') { fprintf(stderr, "bad JSON string\n"); exit(2); }
    while (*jp != '"') {
        if (*jp == '\\') {
            jp++;
            char e = *jp++;
            switch (e) {
            case 'n': putc_(&b, '\n'); break;
            case 't': putc_(&b, '\t'); break;
            case 'r': putc_(&b, '\r'); break;
            case 'b': putc_(&b, '\b'); break;
            case 'f': putc_(&b, '\f'); break;
            case 'u': {
                unsigned cp = (unsigned)strtoul((char[]){jp[0], jp[1], jp[2], jp[3], 0}, NULL, 16);
                jp += 4;
                if (cp >= 0xD800 && cp < 0xDC00 && jp[0] == '\\' && jp[1] == 'u') {
                    unsigned lo = (unsigned)strtoul((char[]){jp[2], jp[3], jp[4], jp[5], 0}, NULL, 16);
                    jp += 6;
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                }
                utf8_put(&b, cp);
                break;
            }
            default: putc_(&b, e);
            }
        } else {
            putc_(&b, *jp++);
        }
    }
    jp++;
    if (len) *len = b.n;
    return b.p;
}
static Example *load(const char *path, size_t *count)
{
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path); exit(2); }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *text = malloc((size_t)size + 1);
    if (fread(text, 1, (size_t)size, f) != (size_t)size) { fprintf(stderr, "read %s\n", path); exit(2); }
    text[size] = 0;
    fclose(f);
    Example *ex = NULL;
    size_t n = 0;
    jp = text;
    ws();
    if (*jp++ != '[') { fprintf(stderr, "%s: not an array\n", path); exit(2); }
    for (;;) {
        ws();
        if (*jp == ']') break;
        if (*jp == ',') { jp++; continue; }
        if (*jp++ != '{') { fprintf(stderr, "%s: bad object\n", path); exit(2); }
        ex = realloc(ex, (n + 1) * sizeof *ex);
        Example *e = &ex[n++];
        memset(e, 0, sizeof *e);
        for (;;) {
            ws();
            if (*jp == '}') { jp++; break; }
            if (*jp == ',') { jp++; continue; }
            char *key = jstring(NULL);
            ws();
            jp++; /* ':' */
            ws();
            if (*jp == '"') {
                size_t l;
                char *v = jstring(&l);
                if (!strcmp(key, "markdown")) { e->markdown = v; e->markdown_len = l; }
                else if (!strcmp(key, "html")) e->html = v;
                else if (!strcmp(key, "section")) e->section = v;
                else free(v);
            } else {
                long v = strtol(jp, (char **)&jp, 10);
                if (!strcmp(key, "example")) e->example = v;
            }
            free(key);
        }
    }
    free(text);
    *count = n;
    return ex;
}

/* ------------------------------------------------------------- checks ---- */
static int failures;

static void show(const char *label, const char *s, size_t n)
{
    printf("  %s: \"", label);
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '\n') printf("\\n");
        else if (c == '\t') printf("\\t");
        else if (c == '"') printf("\\\"");
        else if (c < 32) printf("\\x%02x", c);
        else putchar(c);
    }
    printf("\"\n");
}

/* CommonMark examples whose input contains a GFM literal autolink: with the
 * GFM autolink extension (always on here) they render as cmark-gfm 0.29.0.gfm
 * at commit 828322d1 renders them with -e autolink (output recorded from that
 * build). */
static const struct {
    long example;
    const char *html;
} gfm_superseded[] = {
    {602, "<p>&lt;<a href=\"https://foo.bar/baz\">https://foo.bar/baz</a> bim&gt;</p>\n"},
    {606, "<p>&lt;<a href=\"mailto:foo+@bar.example.com\">foo+@bar.example.com</a>&gt;</p>\n"},
    {608, "<p>&lt; <a href=\"https://foo.bar\">https://foo.bar</a> &gt;</p>\n"},
    {611, "<p><a href=\"https://example.com\">https://example.com</a></p>\n"},
    {612, "<p><a href=\"mailto:foo@bar.example.com\">foo@bar.example.com</a></p>\n"},
};
static int superseded;

static void run_examples(const char *path, const char *name, int *pass, int *total)
{
    size_t n;
    Example *ex = load(path, &n);
    Buf html = {0}, small = {0};
    for (size_t i = 0; i < n; i++) {
        Example *e = &ex[i];
        if (!strcmp(name, "CommonMark"))
            for (size_t k = 0; k < sizeof gfm_superseded / sizeof gfm_superseded[0]; k++)
                if (gfm_superseded[k].example == e->example) {
                    free(e->html);
                    e->html = strdup(gfm_superseded[k].html);
                    superseded++;
                }
        int r = parse(e->markdown, e->markdown_len, ample(e->markdown_len), &html);
        (*total)++;
        if (r != MD_OK) {
            printf("FAIL %s example %ld (%s): md_parse returned %d\n", name, e->example, e->section, r);
            failures++;
            continue;
        }
        if (strcmp(html.p, e->html)) {
            printf("FAIL %s example %ld (%s)\n", name, e->example, e->section);
            show("markdown", e->markdown, e->markdown_len);
            show("expected", e->html, strlen(e->html));
            show("actual  ", html.p, html.n);
            failures++;
            continue;
        }
        /* Minimum work size: smaller sizes report MD_E_BUDGET. */
        size_t lo = MD_WORK_MIN, hi = ample(e->markdown_len);
        while (lo < hi) {
            size_t mid = lo + (hi - lo) / 2;
            if (parse(e->markdown, e->markdown_len, mid, &small) == MD_OK) hi = mid;
            else lo = mid + 1;
        }
        int ok = parse(e->markdown, e->markdown_len, lo, &small) == MD_OK && !strcmp(small.p, html.p);
        for (size_t s = MD_WORK_MIN; ok && s < lo; s += 1 + (lo - s) / 7)
            ok = parse(e->markdown, e->markdown_len, s, &small) == MD_E_BUDGET;
        if (ok && lo > MD_WORK_MIN) ok = parse(e->markdown, e->markdown_len, lo - 1, &small) == MD_E_BUDGET;
        if (!ok) {
            printf("FAIL %s example %ld: work budget behaviour at %zu bytes\n", name, e->example, lo);
            failures++;
            continue;
        }
        (*pass)++;
    }
    free(html.p);
    free(small.p);
}

/* Differential fuzzing against libcmark. */
static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static const char *const tokens[] = {
    "a", "b", "c", "foo", "bar", "baz", "x y", "Q", "ß", "ẞ", "SS", "é", "Σ", "—", "\xC2\xA0",
    "\xE3\x80\x80", " ", " ", "  ", "\t", "\n", "\n", "\n\n", "\n", "\r\n", "\r",
    "*", "**", "***", "_", "__", "`", "``", "```", "\\", "\\*", "\\_", "\\[", "\\`", "&amp;",
    "&copy;", "&#35;", "&#x41;", "&nGt;", "&bogus;", "[", "]", "[foo]", "[Foo]", "[bar]", "(", ")",
    "](/u)", "](</a b>)", "](/u \"t\")", "](/u 't')", "](/u (p))", "![", "<", ">", "<a>", "</a>",
    "<b c=\"d\">", "<ab:cd>", "<span>", "<div>", "</div>", "<pre>", "</pre>", "<script>",
    "# ", "## ", "###### ", "####### ", "#", "> ", ">", "- ", "+ ", "* ", "1. ", "2) ", "10. ",
    "    ", "   ", "---", "***", "___", "===", "-", "=", "~~~", "[foo]: /u\n", "[bar]: /v 't'\n",
    "[Foo]:\n/w\n", "\"", "'", ".", ",", "!", "?", "(x)", "0", "9",
};
static void fuzz(int iterations, int *pass, int *total)
{
    Buf in = {0}, mine = {0};
    size_t ntok = sizeof tokens / sizeof tokens[0];
    for (int it = 0; it < iterations; it++) {
        in.n = 0;
        puts_(&in, "");
        int len = 1 + (int)(rnd() % 40);
        int after_def = 0;
        for (int k = 0; k < len; k++) {
            const char *t = tokens[rnd() % ntok];
            if (!strcmp(t, "~~~")) t = (rnd() & 1) ? "```" : "~~~";
            /* cmark keeps a rejected title when it rewinds to before it
             * (cmark_parse_reference_inline); the spec drops it.  Never let
             * a title-like token follow a definition. */
            if (after_def && strchr("\"'(", t[0])) t = "a";
            if (strstr(t, "]:")) after_def = 1;
            else if (strspn(t, " \t\r\n") != strlen(t)) after_def = 0;
            puts_(&in, t);
        }
        if (strstr(in.p, "<!") || strstr(in.p, "<?") || strstr(in.p, "\\&") || strchr(in.p, '~'))
            continue;
        (*total)++;
        int r = parse(in.p, in.n, ample(in.n), &mine);
        char *ref = cmark_markdown_to_html(in.p, in.n, CMARK_OPT_UNSAFE);
        if (r != MD_OK || strcmp(mine.p, ref)) {
            if (failures < 40) {
                printf("FAIL fuzz iteration %d (md_parse %d)\n", it, r);
                show("markdown", in.p, in.n);
                show("cmark   ", ref, strlen(ref));
                show("actual  ", mine.p, mine.n);
            }
            failures++;
        } else {
            (*pass)++;
        }
        free(ref);
    }
    free(in.p);
    free(mine.p);
}

/* Linear-time checks. */
typedef void (*Gen)(Buf *, int);
static void rep(Buf *b, const char *s, int n) { while (n--) puts_(b, s); }
static void g_brackets(Buf *b, int n) { rep(b, "[", n); puts_(b, "a"); rep(b, "]", n); }
static void g_open_brackets(Buf *b, int n) { rep(b, "[a", n); }
static void g_quotes(Buf *b, int n) { rep(b, "> ", n); puts_(b, "a\n"); }
static void g_emph_open(Buf *b, int n) { rep(b, "*a ", n); }
static void g_emph_close(Buf *b, int n) { rep(b, "a* ", n); }
static void g_emph_mix(Buf *b, int n) { rep(b, "*a **a ", n); }
static void g_underscore(Buf *b, int n) { rep(b, "_a _", n); }
static void g_backticks(Buf *b, int n) { for (int i = 1; i <= n && b->n < (size_t)n * 16; i++) { rep(b, "`", i % 300 + 1); puts_(b, "a"); } }
static void g_lists(Buf *b, int n) { for (int i = 0; i < n; i++) { rep(b, " ", i % 400); puts_(b, "- a\n\n"); } }
static void g_html_comment(Buf *b, int n) { rep(b, "<!-- ", n); }
static void g_pi(Buf *b, int n) { rep(b, "<? ", n); }
static void g_links(Buf *b, int n) { rep(b, "[a](", n); }
static void g_refs(Buf *b, int n) { for (int i = 0; i < n; i++) { char t[64]; snprintf(t, sizeof t, "[l%d]: /u\n", i); puts_(b, t); } rep(b, "[l1] ", n); }
static void g_entities(Buf *b, int n) { rep(b, "&#x1F600;&amp", n); }
static void g_table(Buf *b, int n) { puts_(b, "|a|b|\n|-|-|\n"); rep(b, "|x|y|\n", n); }
static void g_strike(Buf *b, int n) { rep(b, "~a ~~b ", n); }
static void g_autolinks(Buf *b, int n) { rep(b, "www.a.b http://c.d e@f.g ", n); }

static double run_time(Gen g, int n, size_t *bytes)
{
    Buf in = {0}, out = {0};
    puts_(&in, "");
    g(&in, n);
    *bytes = in.n;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    int r = parse(in.p, in.n, ample(in.n), &out);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    if (r != MD_OK) {
        printf("FAIL pathological input returned %d\n", r);
        failures++;
    }
    free(in.p);
    free(out.p);
    return (double)(t1.tv_sec - t0.tv_sec) + 1e-9 * (double)(t1.tv_nsec - t0.tv_nsec);
}

static void linear(void)
{
    static const struct { const char *name; Gen g; } cases[] = {
        {"nested brackets", g_brackets}, {"unclosed brackets", g_open_brackets},
        {"nested block quotes", g_quotes}, {"emphasis openers", g_emph_open},
        {"emphasis closers", g_emph_close}, {"mixed emphasis", g_emph_mix},
        {"underscores", g_underscore}, {"backtick runs", g_backticks},
        {"nested lists", g_lists}, {"unclosed comments", g_html_comment},
        {"unclosed PIs", g_pi}, {"unclosed links", g_links},
        {"reference links", g_refs}, {"entities", g_entities}, {"table rows", g_table},
        {"strikethrough", g_strike}, {"literal autolinks", g_autolinks},
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        size_t b1, b8;
        double t1 = 0, t8 = 0;
        for (int k = 0; k < 3; k++) {
            double a = run_time(cases[i].g, 2000, &b1), c = run_time(cases[i].g, 16000, &b8);
            if (k == 0 || a < t1) t1 = a;
            if (k == 0 || c < t8) t8 = c;
        }
        double ratio = t8 / (t1 > 1e-6 ? t1 : 1e-6);
        printf("linear %-20s %8zu -> %8zu bytes  %.3f -> %.3f ms  x%.1f\n", cases[i].name, b1, b8,
               t1 * 1e3, t8 * 1e3, ratio);
        if (t8 > 1e-3 && ratio > 24.0) {
            printf("FAIL %s: superlinear (x%.1f for 8x input)\n", cases[i].name, ratio);
            failures++;
        }
    }
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: markdown_test spec.json gfm-extensions.json\n");
        return 2;
    }
    int pass = 0, total = 0, gpass = 0, gtotal = 0, fpass = 0, ftotal = 0;
    Buf out = {0};
    if (md_parse("x", 1, work_mem, 10) != MD_E_INPUT) {
        printf("FAIL work below MD_WORK_MIN not rejected\n");
        failures++;
    }
    run_examples(argv[1], "CommonMark", &pass, &total);
    run_examples(argv[2], "GFM", &gpass, &gtotal);
    fuzz(30000, &fpass, &ftotal);
    linear();
    free(out.p);
    printf("markdown-test: CommonMark %d/%d (%d checked against the GFM autolink "
           "rendering), GFM extensions %d/%d, skipped 0, cmark differential %d/%d\n",
           pass, total, superseded, gpass, gtotal, fpass, ftotal);
    if (failures) {
        printf("markdown-test: %d failures\n", failures);
        return 1;
    }
    return 0;
}

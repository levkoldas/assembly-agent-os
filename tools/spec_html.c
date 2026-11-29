/* Shared reader for the AV1/AV2 specification table generators. */
#include "spec_html.h"

#include <ctype.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const char *sh_prog = "spec_html";

_Noreturn void sh_die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", sh_prog);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

void *sh_xrealloc(void *p, size_t size)
{
    void *r = realloc(p, size ? size : 1);
    if (!r) sh_die("out of memory");
    return r;
}

char *sh_read(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) sh_die("cannot read %s: %s", path, strerror(errno));
    char *buf = NULL;
    size_t n = 0, cap = 0, got;
    do {
        if (n + 65537 > cap) {
            cap = (n + 65537) * 2;
            buf = sh_xrealloc(buf, cap);
        }
        got = fread(buf + n, 1, 65536, f);
        n += got;
    } while (got);
    if (ferror(f)) sh_die("cannot read %s", path);
    fclose(f);
    if (memchr(buf, 0, n)) sh_die("%s contains NUL bytes", path);
    buf[n] = 0;
    *len = n;
    return buf;
}

void sh_write(const char *path, const char *data, size_t len)
{
    FILE *f = fopen(path, "wb");
    if (!f) sh_die("cannot write %s: %s", path, strerror(errno));
    if (fwrite(data, 1, len, f) != len || fclose(f))
        sh_die("cannot write %s", path);
}

static void put_utf8(char **o, unsigned long cp)
{
    char *p = *o;
    if (cp < 0x80) *p++ = (char)cp;
    else if (cp < 0x800) { *p++ = (char)(0xC0 | cp >> 6); *p++ = (char)(0x80 | (cp & 0x3F)); }
    else if (cp < 0x10000) {
        *p++ = (char)(0xE0 | cp >> 12); *p++ = (char)(0x80 | ((cp >> 6) & 0x3F));
        *p++ = (char)(0x80 | (cp & 0x3F));
    } else {
        *p++ = (char)(0xF0 | cp >> 18); *p++ = (char)(0x80 | ((cp >> 12) & 0x3F));
        *p++ = (char)(0x80 | ((cp >> 6) & 0x3F)); *p++ = (char)(0x80 | (cp & 0x3F));
    }
    *o = p;
}

char *sh_strip_tags(const char *s, size_t len, int unescape)
{
    char *out = sh_xrealloc(NULL, len + 1), *o = out;
    const char *e = s + len;
    while (s < e) {
        if (*s == '<' && s + 1 < e && s[1] != '>') {
            const char *close = memchr(s + 1, '>', (size_t)(e - s - 1));
            if (close) {
                s = close + 1;
                continue;
            }
        }
        if (unescape && *s == '&') {
            const char *semi = memchr(s, ';', (size_t)(e - s) < 12 ? (size_t)(e - s) : 12);
            if (semi) {
                size_t n = (size_t)(semi - s - 1);
                const char *name = s + 1;
                if (n == 2 && !strncmp(name, "lt", 2)) *o++ = '<';
                else if (n == 2 && !strncmp(name, "gt", 2)) *o++ = '>';
                else if (n == 3 && !strncmp(name, "amp", 3)) *o++ = '&';
                else if (n == 4 && !strncmp(name, "quot", 4)) *o++ = '"';
                else if (n > 1 && name[0] == '#') {
                    char *end;
                    int hex = name[1] == 'x' || name[1] == 'X';
                    unsigned long cp = strtoul(name + 1 + hex, &end, hex ? 16 : 10);
                    if (end != semi || cp > 0x10FFFF) sh_die("bad character reference");
                    put_utf8(&o, cp);
                } else if (n > 0 && isalpha((unsigned char)name[0])) {
                    sh_die("unsupported HTML entity &%.*s;", (int)n, name);
                } else {
                    *o++ = *s++;
                    continue;
                }
                s = semi + 1;
                continue;
            }
        }
        *o++ = *s++;
    }
    *o = 0;
    return out;
}

void sh_trim(const char **s, const char **e)
{
    while (*s < *e && isspace((unsigned char)**s)) (*s)++;
    while (*e > *s && isspace((unsigned char)(*e)[-1])) (*e)--;
}

char *sh_squash(const char *s, const char *e)
{
    sh_trim(&s, &e);
    char *out = sh_xrealloc(NULL, (size_t)(e - s) + 1), *o = out;
    while (s < e) {
        if (isspace((unsigned char)*s)) {
            while (s < e && isspace((unsigned char)*s)) s++;
            *o++ = ' ';
        } else {
            *o++ = *s++;
        }
    }
    *o = 0;
    return out;
}

size_t sh_count_newlines(const char *s, size_t len)
{
    size_t n = 0;
    for (const char *p = s; (p = memchr(p, '\n', len - (size_t)(p - s))); p++) n++;
    return n;
}

void sh_printf(struct sh_buf *b, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int need = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (need < 0) sh_die("format failure");
    if (b->len + (size_t)need + 1 > b->cap) {
        b->cap = (b->len + (size_t)need + 1) * 2;
        b->data = sh_xrealloc(b->data, b->cap);
    }
    va_start(ap, fmt);
    vsnprintf(b->data + b->len, (size_t)need + 1, fmt, ap);
    va_end(ap);
    b->len += (size_t)need;
}

static char *dup_n(const char *s, size_t n)
{
    char *r = sh_xrealloc(NULL, n + 1);
    memcpy(r, s, n);
    r[n] = 0;
    return r;
}

const char *sh_const_get(const struct sh_consts *c, const char *name, size_t len)
{
    for (size_t i = 0; i < c->n; i++)
        if (strlen(c->items[i].name) == len && !memcmp(c->items[i].name, name, len))
            return c->items[i].text;
    return NULL;
}

void sh_const_setdefault(struct sh_consts *c, const char *name, size_t name_len,
                         const char *text, size_t text_len)
{
    if (sh_const_get(c, name, name_len)) return;
    if (c->n == c->cap) {
        c->cap = c->cap ? c->cap * 2 : 256;
        c->items = sh_xrealloc(c->items, c->cap * sizeof *c->items);
    }
    c->items[c->n].name = dup_n(name, name_len);
    c->items[c->n].text = dup_n(text, text_len);
    c->n++;
}

/* Recursive-descent evaluator over the Python integer-expression subset the
 * specification tables use. */
struct expr {
    const char *p, *e, *src, *src_end;
    const struct sh_consts *c;
    enum sh_dialect dialect;
    const char *table;
    int depth;
};

static _Noreturn void expr_fail(struct expr *x, const char *why)
{
    sh_die("%s: %s in expression '%.*s'", x->table, why,
           (int)(x->src_end - x->src), x->src);
}

static void skip_ws(struct expr *x)
{
    while (x->p < x->e && isspace((unsigned char)*x->p)) x->p++;
}

static long long expr_add(struct expr *x);

static int is_ident(int ch) { return isalnum(ch) || ch == '_'; }

static long long floordiv(struct expr *x, long long a, long long b)
{
    if (b == 0) expr_fail(x, "division by zero");
    long long q = a / b;
    if ((a % b != 0) && ((a < 0) != (b < 0))) q--;
    return q;
}

static long long primary(struct expr *x)
{
    skip_ws(x);
    if (x->p >= x->e) expr_fail(x, "unexpected end");
    char ch = *x->p;
    if (ch == '-' || ch == '+') {
        x->p++;
        long long v = primary(x);
        return ch == '-' ? -v : v;
    }
    if (ch == '(') {
        x->p++;
        long long v = expr_add(x);
        skip_ws(x);
        if (x->p >= x->e || *x->p != ')') expr_fail(x, "missing ')'");
        x->p++;
        return v;
    }
    if (isdigit((unsigned char)ch)) {
        const char *start = x->p;
        int base = 10;
        if (ch == '0' && x->p + 1 < x->e && (x->p[1] == 'x' || x->p[1] == 'X')) {
            if (x->dialect != SH_EXPR_AV2) expr_fail(x, "unsupported literal");
            base = 16;
            x->p += 2;
        }
        long long v = 0;
        const char *digits = x->p;
        while (x->p < x->e && isxdigit((unsigned char)*x->p)) {
            int d = isdigit((unsigned char)*x->p) ? *x->p - '0' : (tolower((unsigned char)*x->p) - 'a' + 10);
            if (d >= base) break;
            v = v * base + d;
            x->p++;
        }
        if (x->p == digits || (x->p < x->e && is_ident((unsigned char)*x->p)))
            expr_fail(x, "bad literal");
        if (base == 10 && *start == '0' && x->p - start > 1) {
            for (const char *q = start; q < x->p; q++)
                if (*q != '0') expr_fail(x, "leading zero literal");
        }
        return v;
    }
    if (isalpha((unsigned char)ch) || ch == '_') {
        const char *name = x->p;
        while (x->p < x->e && is_ident((unsigned char)*x->p)) x->p++;
        size_t len = (size_t)(x->p - name);
        if (x->dialect == SH_EXPR_AV1) {
            int symbol = len >= 3 && isupper((unsigned char)name[0]);
            for (size_t i = 1; symbol && i < len; i++)
                symbol = isupper((unsigned char)name[i]) || isdigit((unsigned char)name[i]) || name[i] == '_';
            if (!symbol) expr_fail(x, "unsupported identifier");
        }
        const char *text = sh_const_get(x->c, name, len);
        if (!text)
            sh_die("%s: unresolved symbol %.*s in '%.*s'", x->table, (int)len, name,
                   (int)(x->src_end - x->src), x->src);
        if (x->depth > 32) expr_fail(x, "constant expansion loop");
        struct expr sub = {text, text + strlen(text), text, text + strlen(text),
                           x->c, x->dialect, x->table, x->depth + 1};
        long long v = expr_add(&sub);
        skip_ws(&sub);
        if (sub.p != sub.e) expr_fail(&sub, "trailing data");
        return v;
    }
    expr_fail(x, "unsupported token");
}

static long long expr_mul(struct expr *x)
{
    long long v = primary(x);
    for (;;) {
        skip_ws(x);
        if (x->p >= x->e) return v;
        if (*x->p == '*') {
            x->p++;
            v *= primary(x);
        } else if (*x->p == '/') {
            x->p += (x->p + 1 < x->e && x->p[1] == '/') ? 2 : 1;
            v = floordiv(x, v, primary(x));
        } else if (*x->p == '%' && x->dialect == SH_EXPR_AV2) {
            x->p++;
            long long r = primary(x);
            v = v - floordiv(x, v, r) * r;
        } else {
            return v;
        }
    }
}

static long long expr_sum(struct expr *x)
{
    long long v = expr_mul(x);
    for (;;) {
        skip_ws(x);
        if (x->p < x->e && *x->p == '+') { x->p++; v += expr_mul(x); }
        else if (x->p < x->e && *x->p == '-') { x->p++; v -= expr_mul(x); }
        else return v;
    }
}

static long long expr_add(struct expr *x)
{
    long long v = expr_sum(x);
    for (;;) {
        skip_ws(x);
        if (x->dialect == SH_EXPR_AV2 && x->p + 1 < x->e && x->p[0] == '<' && x->p[1] == '<') {
            x->p += 2;
            v <<= expr_sum(x);
        } else if (x->dialect == SH_EXPR_AV2 && x->p + 1 < x->e && x->p[0] == '>' && x->p[1] == '>') {
            x->p += 2;
            v >>= expr_sum(x);
        } else {
            return v;
        }
    }
}

long long sh_eval(const char *s, const char *e, const struct sh_consts *c,
                  enum sh_dialect dialect, const char *table)
{
    sh_trim(&s, &e);
    struct expr x = {s, e, s, e, c, dialect, table, 0};
    if (s == e) sh_die("%s: empty expression", table);
    long long v = expr_add(&x);
    skip_ws(&x);
    if (x.p != x.e) expr_fail(&x, "trailing data");
    return v;
}

void sh_parse_dims(struct sh_table *t, const char *s, const char *e,
                   const struct sh_consts *c, enum sh_dialect dialect)
{
    t->ndims = 0;
    while (s < e) {
        const char *open = memchr(s, '[', (size_t)(e - s));
        if (!open) break;
        const char *close = memchr(open, ']', (size_t)(e - open));
        if (!close) sh_die("%s: unterminated dimension", t->name);
        if (t->ndims == SH_MAX_DIMS) sh_die("%s: too many dimensions", t->name);
        t->dims[t->ndims++] = sh_eval(open + 1, close, c, dialect, t->name);
        s = close + 1;
    }
    if (!t->ndims) sh_die("%s: no declared dimensions", t->name);
}

struct init {
    struct sh_table *t;
    const char *p, *e;
    const struct sh_consts *c;
    int literal_only;
};

static char peek(struct init *in)
{
    while (in->p < in->e && isspace((unsigned char)*in->p)) in->p++;
    return in->p < in->e ? *in->p : 0;
}

static void push(struct sh_table *t, long long v)
{
    if (t->count == t->cap) {
        t->cap = t->cap ? t->cap * 2 : 1024;
        t->values = sh_xrealloc(t->values, t->cap * sizeof *t->values);
    }
    t->values[t->count++] = v;
}

static void init_value(struct init *in, int depth)
{
    struct sh_table *t = in->t;
    if (peek(in) == '{') {
        if (depth >= t->ndims)
            sh_die("%s: expected a scalar at nesting depth %d", t->name, depth);
        in->p++;
        long long items = 0;
        for (;;) {
            if (peek(in) == '}') { in->p++; break; }
            init_value(in, depth + 1);
            items++;
            char ch = peek(in);
            if (ch == ',') in->p++;
            else if (ch == '}') { in->p++; break; }
            else sh_die("%s: expected ',' or '}' near '%.40s'", t->name, in->p);
        }
        if (items != t->dims[depth])
            sh_die("%s: shape mismatch at dimension %d: got %lld, expected %lld",
                   t->name, depth, items, t->dims[depth]);
        return;
    }
    if (depth != t->ndims)
        sh_die("%s: shape mismatch at dimension %d: got scalar, expected %lld",
               t->name, depth, t->dims[depth]);
    const char *start = in->p;
    while (in->p < in->e && *in->p != ',' && *in->p != '{' && *in->p != '}') in->p++;
    const char *s = start, *e = in->p;
    sh_trim(&s, &e);
    if (in->literal_only) {
        const char *q = s;
        if (q < e && *q == '-') q++;
        if (q == e) sh_die("%s: bad value '%.*s'", t->name, (int)(e - s), s);
        for (; q < e; q++)
            if (!isdigit((unsigned char)*q)) sh_die("%s: bad value '%.*s'", t->name, (int)(e - s), s);
        push(t, strtoll(s, NULL, 10));
    } else {
        push(t, sh_eval(s, e, in->c, SH_EXPR_AV1, t->name));
    }
}

void sh_parse_initializer(struct sh_table *t, const char *s, const char *e,
                          const struct sh_consts *c, int literal_only)
{
    struct init in = {t, s, e, c, literal_only};
    t->count = 0;
    init_value(&in, 0);
    if (peek(&in)) sh_die("%s: trailing initializer data '%.40s'", t->name, in.p);
}

char *sh_label_stem(const char *name)
{
    const char *s = name + strlen("Default_");
    size_t len = strlen(s);
    if (len >= 4 && !strcmp(s + len - 4, "_Cdf")) len -= 4;
    char *out = sh_xrealloc(NULL, len * 2 + 1), *o = out;
    for (size_t i = 0; i < len; i++) {
        unsigned char ch = (unsigned char)s[i];
        if (i && isupper(ch) && (islower((unsigned char)s[i - 1]) || isdigit((unsigned char)s[i - 1])))
            *o++ = '_';
        *o++ = (char)tolower(ch);
    }
    *o = 0;
    return out;
}

long long *sh_ints(const char *s, const char *e, long long *count)
{
    size_t n = (size_t)(e - s);
    char *plain = sh_xrealloc(NULL, n + 1), *o = plain;
    while (s < e) {
        if (*s == '<' && s + 1 < e && s[1] != '>') {
            const char *close = memchr(s + 1, '>', (size_t)(e - s - 1));
            if (close) {
                *o++ = ' ';
                s = close + 1;
                continue;
            }
        }
        *o++ = *s++;
    }
    *o = 0;
    long long *vals = NULL;
    size_t nv = 0, cap = 0;
    for (const char *p = plain; *p; ) {
        /* A unary minus may be separated from its literal by markup (the
         * spec HTML wraps '-' and the digits in separate spans, which the
         * tag stripping above turns into spaces, or line breaks).  It is unary when the
         * previous significant character opens a list or an element. */
        int neg = 0;
        if (*p == '-') {
            const char *d = p + 1;
            while (isspace((unsigned char)*d)) d++;
            const char *b = p;
            while (b > plain && isspace((unsigned char)b[-1])) b--;
            int unary = b == plain || b[-1] == ',' || b[-1] == '{' ||
                        b[-1] == '(' || b[-1] == '=' || b[-1] == '[';
            if (unary && isdigit((unsigned char)*d)) {
                neg = 1;
                p = d;
            }
        }
        if (!neg && !isdigit((unsigned char)*p)) {
            p++;
            continue;
        }
        long long v = 0;
        while (isdigit((unsigned char)*p)) v = v * 10 + (*p++ - '0');
        if (nv == cap) {
            cap = cap ? cap * 2 : 1024;
            vals = sh_xrealloc(vals, cap * sizeof *vals);
        }
        vals[nv++] = neg ? -v : v;
    }
    free(plain);
    *count = (long long)nv;
    return vals;
}

static const char *av2_skip(const char *p)
{
    while (isspace((unsigned char)*p)) p++;
    return p;
}

static const char *av2_lit(const char *p, const char *s)
{
    size_t n = strlen(s);
    return strncmp(p, s, n) ? NULL : p + n;
}

/* <tr>\s*<td>\s*<code>(NAME)</code>\s*<td[^>]*>\s*<code>(.*?)</code> */
void sh_load_av2_constants(const char *text, struct sh_consts *c)
{
    for (const char *p = text; (p = strstr(p, "<tr>")); ) {
        const char *q = av2_lit(av2_skip(p + 4), "<td>"), *name, *name_end, *value, *end;
        if (!q || !(q = av2_lit(av2_skip(q), "<code>"))) goto next;
        name = q;
        while (isalnum((unsigned char)*q) || *q == '_') q++;
        if (q == name || !(name_end = q, q = av2_lit(q, "</code>"))) goto next;
        if (!(q = av2_lit(av2_skip(q), "<td"))) goto next;
        while (*q && *q != '>') q++;
        if (!*q || !(q = av2_lit(av2_skip(q + 1), "<code>"))) goto next;
        value = q;
        if (!(end = strstr(value, "</code>"))) break;
        char *plain = sh_strip_tags(value, (size_t)(end - value), 1);
        const char *vs = plain, *ve = plain + strlen(plain);
        sh_trim(&vs, &ve);
        sh_const_setdefault(c, name, (size_t)(name_end - name), vs, (size_t)(ve - vs));
        free(plain);
        p = end + strlen("</code>");
        continue;
    next:
        p += 4;
    }
}

/* Copy text with C comments replaced by a space. */
static char *strip_comments(const char *s)
{
    size_t n = strlen(s);
    char *out = sh_xrealloc(NULL, n + 1), *o = out;
    while (*s) {
        if (s[0] == '/' && s[1] == '/') {
            while (*s && *s != '\n') s++;
            *o++ = ' ';
        } else if (s[0] == '/' && s[1] == '*') {
            const char *e = strstr(s + 2, "*/");
            if (!e) sh_die("unterminated comment");
            s = e + 2;
            *o++ = ' ';
        } else {
            *o++ = *s++;
        }
    }
    *o = 0;
    return out;
}

static const char *att_skip_space(const char *p)
{
    while (isspace((unsigned char)*p)) p++;
    return p;
}

/* \s*(NAME)\s*((?:\[[^\]]*\]\s*)+)=\s*(\{.*\})\s*$ */
void sh_parse_attachment(struct sh_table *t, const char *path, const struct sh_consts *c)
{
    size_t len;
    char *raw = sh_read(path, &len);
    char *text = strip_comments(raw);
    free(raw);
    len = strlen(text);
    const char *p = att_skip_space(text);
    size_t nl = strlen(t->name);
    if (strncmp(p, t->name, nl)) goto bad;
    p = att_skip_space(p + nl);
    if (*p != '[') goto bad;
    const char *dims = p;
    while (*p == '[') {
        const char *close = strchr(p, ']');
        if (!close) goto bad;
        p = att_skip_space(close + 1);
    }
    const char *dims_end = p;
    if (*p != '=') goto bad;
    p = att_skip_space(p + 1);
    if (*p != '{') goto bad;
    const char *body = p, *end = text + len;
    while (end > body && (isspace((unsigned char)end[-1]) || end[-1] == ';')) end--;
    if (end == body || end[-1] != '}') goto bad;
    sh_parse_dims(t, dims, dims_end, c, SH_EXPR_AV2);
    sh_parse_initializer(t, body, end, c, 1);
    t->expr = sh_squash(dims, dims_end);
    free(text);
    return;
bad:
    sh_die("%s: attachment %s does not contain a single matching declaration", t->name, path);
}

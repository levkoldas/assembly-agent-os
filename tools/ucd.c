/* Shared Unicode Character Database line parsing for the table generators. */
#include "ucd.h"

#include <ctype.h>
#include <errno.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

const char *ucd_prog = "ucd";

_Noreturn void ucd_die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", ucd_prog);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

void *ucd_alloc(size_t size)
{
    void *p = calloc(1, size ? size : 1);
    if (!p) ucd_die("out of memory");
    return p;
}

void *ucd_grow(void *p, size_t *cap, size_t need, size_t elem)
{
    if (need <= *cap) return p;
    size_t n = *cap ? *cap : 256;
    while (n < need) n *= 2;
    p = realloc(p, n * elem);
    if (!p) ucd_die("out of memory");
    *cap = n;
    return p;
}

void ucd_open(struct ucd_file *f, const char *dir, const char *name)
{
    static char path[4096];
    if (dir) snprintf(path, sizeof path, "%s/%s", dir, name);
    else snprintf(path, sizeof path, "%s", name);
    FILE *in = fopen(path, "rb");
    if (!in) ucd_die("cannot read %s: %s", path, strerror(errno));
    size_t n = 0, cap = 0, got;
    char *buf = NULL;
    do {
        buf = ucd_grow(buf, &cap, n + 65537, 1);
        got = fread(buf + n, 1, 65536, in);
        n += got;
    } while (got);
    if (ferror(in)) ucd_die("cannot read %s", path);
    fclose(in);
    if (memchr(buf, 0, n)) ucd_die("%s contains NUL bytes", path);
    buf[n] = 0;
    f->path = path;
    f->data = f->pos = buf;
}

char *ucd_next(struct ucd_file *f)
{
    if (!*f->pos) return NULL;
    char *line = f->pos, *nl = strchr(line, '\n');
    if (nl) {
        *nl = 0;
        f->pos = nl + 1;
    } else {
        f->pos = line + strlen(line);
    }
    return line;
}

char *ucd_trim(char *s)
{
    while (isspace((unsigned char)*s)) s++;
    char *e = s + strlen(s);
    while (e > s && isspace((unsigned char)e[-1])) e--;
    *e = 0;
    return s;
}

char *ucd_strip_comment(char *line)
{
    char *hash = strchr(line, '#');
    if (hash) *hash = 0;
    return ucd_trim(line);
}

int ucd_split(char *s, char sep, char **fields, int max)
{
    int n = 0;
    for (;;) {
        char *at = n + 1 < max ? strchr(s, sep) : NULL;
        if (at) *at = 0;
        fields[n++] = ucd_trim(s);
        if (!at) return n;
        s = at + 1;
    }
}

uint32_t ucd_hex(const char *s)
{
    char *end;
    errno = 0;
    unsigned long v = strtoul(s, &end, 16);
    if (end == s || *end || errno || v >= UCD_CODEPOINTS)
        ucd_die("invalid code point '%s'", s);
    return (uint32_t)v;
}

void ucd_range(const char *s, uint32_t *lo, uint32_t *hi)
{
    char buf[64];
    snprintf(buf, sizeof buf, "%s", s);
    char *t = ucd_trim(buf), *dots = strstr(t, "..");
    if (dots) {
        *dots = 0;
        *lo = ucd_hex(ucd_trim(t));
        *hi = ucd_hex(ucd_trim(dots + 2));
    } else {
        *lo = *hi = ucd_hex(t);
    }
    if (*hi < *lo) ucd_die("inverted range '%s'", s);
}

FILE *ucd_create(const char *path)
{
    FILE *f = fopen(path, "w");
    if (!f) ucd_die("cannot write %s: %s", path, strerror(errno));
    return f;
}

void ucd_close(FILE *f, const char *path)
{
    if (ferror(f) | fclose(f)) ucd_die("cannot write %s", path);
}

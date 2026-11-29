/* fas_deps.c - write a Make dependency file from a flat assembler symbols
 * file (fasm -s). Format: fasm TOOLS/FAS.TXT, tables 1 and 3.
 *
 * Every preprocessed line loaded from a file other than the main input
 * (field +4 high bit clear, field +0 non-zero) names a source dependency
 * at preprocessed-source offset +0. Binary inclusions appear as a `file`
 * symbol token followed by a quoted-text token. Output:
 *
 *   target: main dep...
 *   dep:
 *
 * The empty rules keep Make working after an include is deleted.
 * Usage: fas_deps <file.fas> <target> > <file.d>
 */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static uint8_t *buf;
static size_t len;

static uint32_t rd32(size_t off)
{
    if (off + 4 > len) {
        fprintf(stderr, "fas_deps: truncated file at %zu\n", off);
        exit(1);
    }
    return (uint32_t)buf[off] | (uint32_t)buf[off + 1] << 8 |
           (uint32_t)buf[off + 2] << 16 | (uint32_t)buf[off + 3] << 24;
}

static const char **deps;
static size_t ndeps, capdeps;

static void add_dep(const char *name)
{
    for (size_t i = 0; i < ndeps; i++)
        if (strcmp(deps[i], name) == 0)
            return;
    if (ndeps == capdeps) {
        capdeps = capdeps ? capdeps * 2 : 64;
        deps = realloc(deps, capdeps * sizeof *deps);
        if (!deps) {
            perror("fas_deps");
            exit(1);
        }
    }
    deps[ndeps++] = name;
}

static char *xmalloc(size_t n)
{
    char *s = malloc(n);
    if (!s) {
        perror("fas_deps");
        exit(1);
    }
    return s;
}

/* Collapse "dir/../" and "./" components of a relative path in place. */
static char *normalize(char *path)
{
    char *seg[256];
    size_t n = 0, up = 0;
    char *save = NULL;
    for (char *t = strtok_r(path, "/", &save); t; t = strtok_r(NULL, "/", &save)) {
        if (strcmp(t, ".") == 0)
            continue;
        if (strcmp(t, "..") == 0 && n > up) {
            n--;
            continue;
        }
        if (strcmp(t, "..") == 0)
            up++;
        if (n == sizeof seg / sizeof *seg) {
            fprintf(stderr, "fas_deps: path too deep\n");
            exit(1);
        }
        seg[n++] = t;
    }
    size_t total = 1;
    for (size_t i = 0; i < n; i++)
        total += strlen(seg[i]) + 1;
    char *out = xmalloc(total);
    out[0] = 0;
    for (size_t i = 0; i < n; i++) {
        if (i)
            strcat(out, "/");
        strcat(out, seg[i]);
    }
    return out;
}

static char *dup_norm(const char *s)
{
    char *c = xmalloc(strlen(s) + 1);
    strcpy(c, s);
    return normalize(c);
}

/* fasm resolves `file` paths against the directory of the source that
 * contains the directive first, then against the current directory. */
static char *resolve_file(const char *source, const uint8_t *p, uint32_t n)
{
    const char *slash = strrchr(source, '/');
    size_t dir = slash ? (size_t)(slash - source) + 1 : 0;
    char *cand = xmalloc(dir + n + 1);
    memcpy(cand, source, dir);
    memcpy(cand + dir, p, n);
    cand[dir + n] = 0;
    if (dir && access(cand, F_OK) == 0)
        return normalize(cand);
    memcpy(cand, p, n);
    cand[n] = 0;
    return normalize(cand);
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: fas_deps <file.fas> <target>\n");
        return 2;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) {
        fprintf(stderr, "fas_deps: %s: %s\n", argv[1], strerror(errno));
        return 1;
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        perror("fas_deps");
        return 1;
    }
    long sz = ftell(f);
    if (sz < 0 || fseek(f, 0, SEEK_SET) != 0) {
        perror("fas_deps");
        return 1;
    }
    len = (size_t)sz;
    buf = malloc(len ? len : 1);
    if (!buf || fread(buf, 1, len, f) != len) {
        fprintf(stderr, "fas_deps: cannot read %s\n", argv[1]);
        return 1;
    }
    fclose(f);

    if (rd32(0) != 0x1A736166u) {
        fprintf(stderr, "fas_deps: %s: bad signature\n", argv[1]);
        return 1;
    }
    uint16_t hdr = (uint16_t)(buf[6] | buf[7] << 8);
    if (hdr < 40) {
        fprintf(stderr, "fas_deps: %s: header too short\n", argv[1]);
        return 1;
    }
    uint32_t strtab = rd32(16);
    const char *main_name = (const char *)buf + strtab + rd32(8);
    size_t src = rd32(32), src_len = rd32(36);
    if (src + src_len > len || strtab >= len) {
        fprintf(stderr, "fas_deps: %s: table out of range\n", argv[1]);
        return 1;
    }

    size_t p = src, end = src + src_len;
    while (p < end) {
        if (p + 16 > end) {
            fprintf(stderr, "fas_deps: %s: truncated line\n", argv[1]);
            return 1;
        }
        uint32_t file_off = rd32(p), line_no = rd32(p + 4);
        if (!(line_no & 0x80000000u) && file_off != 0) {
            if (src + file_off >= end) {
                fprintf(stderr, "fas_deps: %s: bad file offset\n", argv[1]);
                return 1;
            }
            add_dep(dup_norm((const char *)buf + src + file_off));
        }
        const char *line_src = main_name;
        if (!(line_no & 0x80000000u) && file_off != 0)
            line_src = (const char *)buf + src + file_off;
        size_t q = p + 16;
        int prev_file = 0;
        for (;;) {
            if (q >= end) {
                fprintf(stderr, "fas_deps: %s: unterminated line\n", argv[1]);
                return 1;
            }
            uint8_t t = buf[q];
            if (t == 0) {
                q++;
                break;
            }
            if (t == 0x1A || t == 0x3B) {
                uint8_t n = buf[q + 1];
                prev_file = t == 0x1A && n == 4 &&
                            memcmp(buf + q + 2, "file", 4) == 0;
                q += 2 + n;
            } else if (t == 0x22) {
                uint32_t n = rd32(q + 1);
                if (prev_file)
                    add_dep(resolve_file(line_src, buf + q + 5, n));
                prev_file = 0;
                q += 5 + n;
            } else {
                prev_file = 0;
                q++;
            }
        }
        p = q;
    }

    printf("%s: %s", argv[2], main_name);
    for (size_t i = 0; i < ndeps; i++)
        printf(" %s", deps[i]);
    printf("\n");
    for (size_t i = 0; i < ndeps; i++)
        printf("%s:\n", deps[i]);
    if (fflush(stdout) != 0 || ferror(stdout)) {
        perror("fas_deps");
        return 1;
    }
    return 0;
}

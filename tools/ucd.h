/* Shared Unicode Character Database line parsing for the tools/gen_unicode_*
 * table generators.  Every failure is fatal and reported through ucd_die. */
#ifndef UCD_H
#define UCD_H

#include <stdint.h>
#include <stdio.h>

#define UCD_CODEPOINTS 0x110000u

extern const char *ucd_prog;

_Noreturn void ucd_die(const char *fmt, ...);
void *ucd_alloc(size_t size); /* zero-filled */
void *ucd_grow(void *p, size_t *cap, size_t need, size_t elem);

/* Iterate the lines of a whole file.  ucd_open loads it; ucd_next returns the
 * next line (modifiable, without its newline) or NULL at the end. */
struct ucd_file {
    const char *path;
    char *data, *pos;
};
void ucd_open(struct ucd_file *f, const char *dir, const char *name);
char *ucd_next(struct ucd_file *f);

/* Remove an optional "# comment" and trim surrounding whitespace in place. */
char *ucd_strip_comment(char *line);
/* Trim surrounding whitespace in place. */
char *ucd_trim(char *s);
/* Split on sep in place, trimming every field; returns the field count
 * (at most max; the remainder stays in the last field). */
int ucd_split(char *s, char sep, char **fields, int max);
/* "XXXX" or "XXXX..YYYY". */
void ucd_range(const char *s, uint32_t *lo, uint32_t *hi);
uint32_t ucd_hex(const char *s);

/* Output file whose write errors are checked on close. */
FILE *ucd_create(const char *path);
void ucd_close(FILE *f, const char *path);

#endif

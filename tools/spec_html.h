/* Shared reader for the AV1/AV2 specification table generators.
 *
 * The generators extract normative reference tables from the published
 * specification HTML (and, for AV2, its attachment headers).  This module
 * supplies the pieces they share: whole-file reads, tag stripping with the
 * HTML entities the specifications use, integer constant expressions, and
 * strict C initializer parsing against declared dimensions.  Every failure is
 * fatal and reported through sh_die. */
#ifndef SPEC_HTML_H
#define SPEC_HTML_H

#include <stddef.h>

#define SH_MAX_DIMS 8

/* Program name used as the prefix of every diagnostic. */
extern const char *sh_prog;

_Noreturn void sh_die(const char *fmt, ...);
void *sh_xrealloc(void *p, size_t size);

/* NUL-terminated file contents; *len excludes the terminator. */
char *sh_read(const char *path, size_t *len);
void sh_write(const char *path, const char *data, size_t len);

/* Remove <...> tags (at least one character between the brackets); when
 * unescape is set, decode &lt; &gt; &amp; &quot; &#39; and numeric
 * references.  Any other entity is rejected. */
char *sh_strip_tags(const char *s, size_t len, int unescape);

/* Replace every <...> tag in [s, e) with a space, then return every integer
 * literal in order (malloc'd array, count in *count).  A '-' separated from
 * its digits only by whitespace or stripped markup is a unary minus when the
 * previous non-space character is ',', '{', '(', '=' or '[' (or none). */
long long *sh_ints(const char *s, const char *e, long long *count);

/* Trim ASCII whitespace from both ends of [*s, *e). */
void sh_trim(const char **s, const char **e);
/* Collapse whitespace runs in a trimmed copy of [s, e) into single spaces. */
char *sh_squash(const char *s, const char *e);
/* Number of '\n' bytes in [s, s + len). */
size_t sh_count_newlines(const char *s, size_t len);

/* Growable output text. */
struct sh_buf {
    char *data;
    size_t len, cap;
};
void sh_printf(struct sh_buf *b, const char *fmt, ...);

/* Integer constant tables keyed by name. */
struct sh_const {
    char *name;
    char *text;
};
struct sh_consts {
    struct sh_const *items;
    size_t n, cap;
};
/* Insert unless the name already exists (first definition wins). */
void sh_const_setdefault(struct sh_consts *c, const char *name, size_t name_len,
                         const char *text, size_t text_len);
/* Load the AV2 specification's constant table rows
 * (<tr><td><code>NAME</code><td ...><code>VALUE</code>) from its HTML. */
void sh_load_av2_constants(const char *html, struct sh_consts *c);
const char *sh_const_get(const struct sh_consts *c, const char *name, size_t len);

/* Expression dialects.  SH_EXPR_AV1 resolves only identifiers that match
 * [A-Z][A-Z0-9_]{2,} and supports + - * / and unary signs.  SH_EXPR_AV2
 * resolves every identifier and also supports % << >>.  Division and modulo
 * floor toward negative infinity. */
enum sh_dialect { SH_EXPR_AV1, SH_EXPR_AV2 };
long long sh_eval(const char *s, const char *e, const struct sh_consts *c,
                  enum sh_dialect dialect, const char *table);

/* Parsed table: declared dimensions and row-major values. */
struct sh_table {
    char *name;
    char *expr;
    long long dims[SH_MAX_DIMS];
    int ndims;
    long long *values;
    size_t count, cap;
};

/* Parse every "[ dim ]" group in [s, e) into t->dims. */
void sh_parse_dims(struct sh_table *t, const char *s, const char *e,
                   const struct sh_consts *c, enum sh_dialect dialect);

/* Parse the brace initializer [s, e) against t->dims.  Scalars are constant
 * expressions (SH_EXPR_AV1) or plain signed decimal integers (literal_only). */
void sh_parse_initializer(struct sh_table *t, const char *s, const char *e,
                          const struct sh_consts *c, int literal_only);

/* Parse an AV2 attachment header holding exactly one declaration
 * "NAME [dim]... = { ... }" (optionally followed by ';'; C comments ignored)
 * into t, whose name must be set.  Dimensions are SH_EXPR_AV2 expressions;
 * scalars are plain signed decimal integers.  t->expr receives the squashed
 * dimension text.  Any other content is fatal. */
void sh_parse_attachment(struct sh_table *t, const char *path, const struct sh_consts *c);

/* "Default_Foo_Bar_Cdf" -> "foo_bar" (camel-case boundaries get '_'). */
char *sh_label_stem(const char *name);

#endif

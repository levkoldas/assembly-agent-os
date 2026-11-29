#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int asm_lex_u8(void *);

typedef struct { uint32_t start, length, kind, flags; } Tok;
typedef struct {
    const uint8_t *src;
    uint64_t len, pos, eof;
    Tok *tokens;
    uint64_t cap, count, mode;
} AL;

enum { M_SKIP_TRIVIA = 1 };

enum { T_END, T_SPACE, T_NEWLINE, T_COMMENT, T_IDENT, T_NUMBER, T_STRING, T_PUNCT, T_INVALID };

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x243f6a8885a308d3ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}
static int is_space(uint8_t c) { return c == ' ' || c == 9 || c == 11 || c == 12; }
static int is_digit(uint8_t c) { return c >= '0' && c <= '9'; }
static int is_ident_start(uint8_t c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
           c == '_' || c == '.' || c == '?' || c == '@' || c == '$';
}
static int is_ident_cont(uint8_t c) { return is_ident_start(c) || is_digit(c); }
static int is_num_cont(uint8_t c) {
    return is_digit(c) || (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z') || c == '_' || c == '.';
}

static uint64_t ref_lex(const uint8_t *s, uint64_t len, Tok *out) {
    uint64_t p = 0, n = 0;
    while (p < len) {
        uint64_t start = p;
        uint32_t kind = T_PUNCT, flags = 0;
        uint8_t c = s[p];
        if (is_space(c)) {
            kind = T_SPACE;
            while (p < len && is_space(s[p])) p++;
        } else if (c == '\n' || c == '\r') {
            kind = T_NEWLINE;
            if (c == '\r' && p + 1 < len && s[p + 1] == '\n') {
                p += 2; flags = 2;
            } else {
                p++;
            }
        } else if (c == ';') {
            kind = T_COMMENT;
            p++;
            while (p < len && s[p] != '\n' && s[p] != '\r') p++;
        } else if (is_digit(c)) {
            kind = T_NUMBER;
            p++;
            while (p < len && is_num_cont(s[p])) p++;
        } else if (is_ident_start(c)) {
            kind = T_IDENT;
            p++;
            while (p < len && is_ident_cont(s[p])) p++;
        } else if (c == '\'' || c == '"') {
            kind = T_STRING;
            uint8_t q = c;
            p++;
            int closed = 0;
            while (p < len) {
                if (s[p] == q) {
                    if (p + 1 < len && s[p + 1] == q) { p += 2; continue; }
                    p++; closed = 1; break;
                }
                if (s[p] == '\n' || s[p] == '\r') break;
                p++;
            }
            if (!closed) flags = 1;
        } else {
            p++;
        }
        out[n++] = (Tok){(uint32_t)start, (uint32_t)(p - start), kind, flags};
    }
    return n;
}

int main(void) {
    const uint8_t fixed[] = "mov rax,1 ;c\n'x'\r\n";
    Tok ft[64];
    AL fl = {fixed, sizeof(fixed) - 1, 0, 1, ft, 64, 0, 0};
    check(asm_lex_u8(&fl) == 0, "fixed status");
    check(fl.count == 10, "fixed count");
    uint32_t ek[] = {T_IDENT, T_SPACE, T_IDENT, T_PUNCT, T_NUMBER, T_SPACE,
                     T_COMMENT, T_NEWLINE, T_STRING, T_NEWLINE};
    uint32_t el[] = {3, 1, 3, 1, 1, 1, 2, 1, 3, 2};
    for (uint32_t i = 0; i < fl.count && i < 10; i++) {
        check(ft[i].kind == ek[i], "fixed kind");
        check(ft[i].length == el[i], "fixed length");
    }
    check(ft[9].flags == 2, "fixed crlf");

    /* Skip mode drops the space and comment tokens at the scan. */
    AL sk = {fixed, sizeof(fixed) - 1, 0, 1, ft, 64, 0, M_SKIP_TRIVIA};
    check(asm_lex_u8(&sk) == 0 && sk.count == 7, "skip count");
    uint32_t sk_kind[] = {T_IDENT, T_IDENT, T_PUNCT, T_NUMBER, T_NEWLINE,
                          T_STRING, T_NEWLINE};
    uint32_t sk_start[] = {0, 4, 7, 8, 12, 13, 16};
    for (uint32_t i = 0; i < sk.count && i < 7; i++) {
        check(ft[i].kind == sk_kind[i], "skip kind");
        check(ft[i].start == sk_start[i], "skip start");
    }

    /* FASM strings: backslash is an ordinary byte, a doubled quote is one
       quote, and a string never continues past the end of its line. */
    const uint8_t fs[] = "'a\\' \"it\"\"s\" 'open\nx";
    Tok st2[16];
    AL sl = {fs, sizeof(fs) - 1, 0, 1, st2, 16, 0, 0};
    check(asm_lex_u8(&sl) == 0 && sl.count == 7, "fasm string count");
    check(st2[0].kind == T_STRING && st2[0].length == 4 && st2[0].flags == 0,
          "backslash is data");
    check(st2[2].kind == T_STRING && st2[2].length == 7 && st2[2].flags == 0,
          "doubled quote");
    check(st2[4].kind == T_STRING && st2[4].length == 5 && st2[4].flags == 1,
          "unterminated at newline");
    check(st2[5].kind == T_NEWLINE, "newline after open string");

    for (unsigned t = 0; t < 1000; t++) {
        uint32_t len = rnd() % 160;
        uint8_t *src = malloc(len ? len : 1);
        Tok *ref = malloc((len + 8) * sizeof(Tok));
        Tok *got = malloc((len + 8) * sizeof(Tok));
        Tok *batch = malloc((len + 8) * sizeof(Tok));
        check(src && ref && got && batch, "allocation");
        if (!src || !ref || !got || !batch) return 1;
        const char *alpha = "mov rax,_.?@$01239xA-F;'\"\\ \t\n\r,[]+-#";
        uint32_t an = (uint32_t)strlen(alpha);
        for (uint32_t i = 0; i < len; i++) src[i] = (uint8_t)alpha[rnd() % an];
        uint64_t rn = ref_lex(src, len, ref);
        /* Each mode runs the same incremental feed; skip mode must yield
           the reference stream with spaces and comments removed. */
        for (uint64_t mode = 0; mode <= M_SKIP_TRIVIA; mode++) {
            uint64_t en = rn;
            Tok *exp = ref;
            Tok *kept = NULL;
            if (mode == M_SKIP_TRIVIA) {
                kept = malloc((len + 8) * sizeof(Tok));
                check(kept != NULL, "allocation");
                if (!kept) return 1;
                en = 0;
                for (uint64_t i = 0; i < rn; i++)
                    if (ref[i].kind != T_SPACE && ref[i].kind != T_COMMENT)
                        kept[en++] = ref[i];
                exp = kept;
            }
            AL al = {src, 0, 0, 0, batch, len + 8, 0, mode};
            uint64_t total = 0;
            uint64_t avail = 0;
            for (;;) {
                if (avail < len) {
                    avail += 1 + rnd() % 7;
                    if (avail > len) avail = len;
                }
                al.len = avail;
                al.eof = (avail == len);
                int e = asm_lex_u8(&al);
                check(e == 0, "incremental status");
                for (uint64_t i = 0; i < al.count; i++) {
                    check(total < len + 8, "token capacity");
                    if (total < len + 8) got[total] = batch[i];
                    total++;
                }
                if (al.eof) break;
            }
            check(total == en, mode ? "skip count" : "incremental count");
            check(memcmp(got, exp, (en < total ? en : total) * sizeof(Tok)) == 0,
                  mode ? "skip tokens" : "incremental tokens");
            if (en > 1) {
                AL small = {src, len, 0, 1, batch, 1, 0, mode};
                check(asm_lex_u8(&small) == 2, "small capacity");
                check(small.count == 1 && small.pos == exp[1].start,
                      "small capacity stops at the unwritten token");
            }
            free(kept);
        }
        AL bad = {src, len, len + 1, 1, batch, len + 8, 0, 0};
        check(asm_lex_u8(&bad) == 1, "position range");
        free(src); free(ref); free(got); free(batch);
    }

    if (failures) { printf("asm_lex_u8: %d failures\n", failures); return 1; }
    printf("asm_lex_u8: all tests passed\n");
    return 0;
}

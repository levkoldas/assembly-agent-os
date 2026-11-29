/* Independent checks for lib/base/str_u8 against libc references. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint64_t str_len(const char *s);
extern uint64_t str_nlen(const char *s, uint64_t cap);
extern int32_t str_eq(const char *a, const char *b);
extern int32_t mem_cmp(const void *a, const void *b, uint64_t n);
extern int32_t str_prefix_ci(const char *s, const char *p);

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static int sign(int v)
{
    return (v > 0) - (v < 0);
}

static int ref_prefix_ci(const char *s, const char *p)
{
    for (; *p; s++, p++) {
        unsigned char a = (unsigned char)*s, b = (unsigned char)*p;
        if (a >= 'A' && a <= 'Z') a = (unsigned char)(a + 32);
        if (b >= 'A' && b <= 'Z') b = (unsigned char)(b + 32);
        if (a != b) return 0;
    }
    return 1;
}

static uint64_t rng_state = 0x243f6a8885a308d3ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

int main(void)
{
    check(str_len("") == 0, "len empty");
    check(str_len("abc") == 3, "len abc");
    check(str_len("\xff\x80z") == 3, "len high bytes");

    /* str_nlen must stop at cap: this array has no terminating zero. */
    char unterminated[4] = {'w', 'x', 'y', 'z'};
    check(str_nlen(unterminated, 4) == 4, "nlen unterminated");
    check(str_nlen(unterminated, 2) == 2, "nlen cap");
    check(str_nlen(NULL, 0) == 0, "nlen zero cap");
    check(str_nlen("ab", 9) == 2, "nlen short");

    check(str_eq("", "") == 1, "eq empty");
    check(str_eq("help", "help") == 1, "eq same");
    check(str_eq("help", "hel") == 0, "eq prefix");
    check(str_eq("hel", "help") == 0, "eq longer");
    check(str_eq("a\x80", "a\x7f") == 0, "eq high byte");

    check(str_prefix_ci("Open File", "") == 1, "prefix empty");
    check(str_prefix_ci("Open File", "oPEN f") == 1, "prefix folded");
    check(str_prefix_ci("open", "open file") == 0, "prefix longer");
    check(str_prefix_ci("[x", "{x") == 0, "prefix non-letter not folded");
    check(str_prefix_ci("@a", "`a") == 0, "prefix bracket bytes exact");
    check(str_prefix_ci("\xC0", "\xE0") == 0, "prefix high bytes exact");

    check(mem_cmp(NULL, NULL, 0) == 0, "cmp zero");
    check(mem_cmp("abc", "abd", 3) == -1, "cmp less");
    check(mem_cmp("abd", "abc", 3) == 1, "cmp greater");
    check(mem_cmp("abd", "abc", 2) == 0, "cmp prefix equal");
    check(mem_cmp("\x80", "\x7f", 1) == 1, "cmp unsigned");
    check(mem_cmp("a\0b", "a\0c", 3) == -1, "cmp past zero byte");

    unsigned char a[64], b[64];
    char s[65], t[65];
    for (int iter = 0; iter < 20000; iter++) {
        uint64_t n = rnd() % 64;
        for (uint64_t i = 0; i < 64; i++) {
            a[i] = (unsigned char)(rnd() % 3);
            b[i] = (rnd() % 4) ? a[i] : (unsigned char)(rnd() % 3);
        }
        check(mem_cmp(a, b, n) == sign(memcmp(a, b, n)), "cmp random");
        for (uint64_t i = 0; i < 64; i++) {
            s[i] = (char)(1 + rnd() % 3);
            t[i] = (rnd() % 5) ? s[i] : (char)(1 + rnd() % 3);
        }
        s[rnd() % 65] = 0;
        t[rnd() % 65] = 0;
        s[64] = t[64] = 0;
        check(str_len(s) == strlen(s), "len random");
        uint64_t cap = rnd() % 70;
        check(str_nlen(s, cap) == strnlen(s, cap), "nlen random");
        check(str_eq(s, t) == (strcmp(s, t) == 0), "eq random");
        for (uint64_t i = 0; i < 64; i++)
            if (rnd() % 3 == 0 && s[i] >= 1 && s[i] <= 3) s[i] = (char)('a' + s[i]);
        t[0] = 0;
        uint64_t pl = rnd() % 8;
        for (uint64_t i = 0; i < pl && s[i]; i++) {
            char c = s[i];
            t[i] = (rnd() & 1 && c >= 'a' && c <= 'z') ? (char)(c - 32) : c;
            t[i + 1] = 0;
        }
        if (rnd() % 4 == 0 && t[0]) t[0] = (char)(t[0] ^ 1);
        check(str_prefix_ci(s, t) == ref_prefix_ci(s, t), "prefix random");
    }

    if (failures) {
        fprintf(stderr, "str_u8: %d failures\n", failures);
        return 1;
    }
    puts("str_u8: PASS");
    return 0;
}

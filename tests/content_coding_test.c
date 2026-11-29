/* Independent checks for Content-Encoding parsing and reversal. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint32_t web_coding_parse(const uint8_t *header, uint64_t len,
                                 uint32_t *out, uint64_t capacity,
                                 uint64_t *count);
extern uint32_t web_coding_reverse(uint32_t *ids, uint64_t count);

enum { WC_OK = 0, WC_EINVAL = 1, WC_EFULL = 2, WC_EUNSUPPORTED = 3 };
enum { WC_IDENTITY = 0, WC_GZIP = 1, WC_BROTLI = 2 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static void parse(const char *s, uint32_t *want, uint64_t want_n, uint32_t st)
{
    uint32_t out[16] = {0};
    uint64_t n = 999;
    uint32_t got = web_coding_parse((const uint8_t *)s, strlen(s), out, 16, &n);
    char msg[256];
    snprintf(msg, sizeof(msg), "parse '%s'", s);
    check(got == st, msg);
    if (st == WC_OK) {
        check(n == want_n, "count");
        for (uint64_t i = 0; i < n; i++)
            check(out[i] == want[i], "coding id");
    }
}

int main(void)
{
    parse("gzip", (uint32_t[]){WC_GZIP}, 1, WC_OK);
    parse("br", (uint32_t[]){WC_BROTLI}, 1, WC_OK);
    parse("identity", (uint32_t[]){WC_IDENTITY}, 1, WC_OK);
    parse("br, gzip", (uint32_t[]){WC_BROTLI, WC_GZIP}, 2, WC_OK);
    parse("  Br \t,  GZip  ", (uint32_t[]){WC_BROTLI, WC_GZIP}, 2, WC_OK);
    parse("gzip,deflate", NULL, 0, WC_EUNSUPPORTED);
    parse("gzip;q=1", NULL, 0, WC_EINVAL);
    parse("gzip,,br", NULL, 0, WC_EINVAL);
    parse(",gzip", NULL, 0, WC_EINVAL);
    parse("gzip,", NULL, 0, WC_EINVAL);
    parse("   ", NULL, 0, WC_EINVAL);
    parse("", NULL, 0, WC_EINVAL);
    parse("g@zip", NULL, 0, WC_EINVAL);

    uint32_t out[2];
    uint64_t n = 0;
    check(web_coding_parse((const uint8_t *)"gzip, br", 8, out, 1, &n) ==
              WC_EFULL,
          "capacity");
    check(web_coding_parse(NULL, 1, out, 2, &n) == WC_EINVAL, "null header");
    check(web_coding_parse((const uint8_t *)"gzip", 4, NULL, 2, &n) ==
              WC_EINVAL,
          "null output");
    check(web_coding_parse((const uint8_t *)"gzip", 4, out, 2, NULL) ==
              WC_EINVAL,
          "null count");
    check(web_coding_parse((const uint8_t *)"gzip", 4, out, 0, &n) ==
              WC_EINVAL,
          "zero capacity");

    uint32_t ids[] = {WC_GZIP, WC_BROTLI, WC_IDENTITY};
    check(web_coding_reverse(ids, 3) == WC_OK, "reverse odd");
    check(ids[0] == WC_IDENTITY && ids[1] == WC_BROTLI &&
              ids[2] == WC_GZIP,
          "reverse odd order");
    check(web_coding_reverse(ids, 3) == WC_OK, "reverse twice");
    check(ids[0] == WC_GZIP && ids[1] == WC_BROTLI &&
              ids[2] == WC_IDENTITY,
          "reverse twice order");
    uint32_t two[] = {WC_GZIP, WC_BROTLI};
    check(web_coding_reverse(two, 2) == WC_OK && two[0] == WC_BROTLI &&
              two[1] == WC_GZIP,
          "reverse even");
    check(web_coding_reverse(NULL, 0) == WC_OK, "reverse empty");
    check(web_coding_reverse(NULL, 1) == WC_EINVAL, "reverse null");

    printf("content_coding: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

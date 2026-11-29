/* Independent checks for checked byte spans. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t base;
    uint64_t len;
    uint64_t size;
} Span;

extern uint32_t span_u8_init(Span *out, const uint8_t *base, uint64_t len);
extern uint32_t span_u8_slice(const Span *s, uint64_t offset, uint64_t len,
                              Span *out);
extern uint32_t span_u8_split(const Span *s, uint64_t split, Span *head,
                              Span *tail);
extern uint32_t span_u8_skip(Span *s, uint64_t count);
extern uint32_t span_u8_equal(const Span *a, const Span *b);
extern uint32_t span_u8_find_byte(const Span *s, uint8_t byte,
                                  uint64_t *index);

enum { SPAN_OK = 0, SPAN_EINVAL = 1, SPAN_ENOTFOUND = 2 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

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
    uint8_t data[64];
    for (unsigned i = 0; i < sizeof(data); i++)
        data[i] = (uint8_t)i;
    Span s;
    check(span_u8_init(&s, data, sizeof(data)) == SPAN_OK, "init");
    check(s.base == (uint64_t)(uintptr_t)data && s.len == 64 && s.size == 16,
          "init fields");
    check(span_u8_init(&s, NULL, 0) == SPAN_OK, "empty init");
    check(s.base == 0 && s.len == 0, "empty fields");
    check(span_u8_init(NULL, data, 1) == SPAN_EINVAL, "null init out");
    check(span_u8_init(&s, NULL, 1) == SPAN_EINVAL, "null init base");

    check(span_u8_init(&s, data, 64) == SPAN_OK, "reinit");
    Span part;
    check(span_u8_slice(&s, 10, 20, &part) == SPAN_OK, "slice");
    check(part.base == (uint64_t)(uintptr_t)(data + 10) && part.len == 20 &&
              part.size == 16,
          "slice fields");
    check(span_u8_slice(&s, 64, 0, &part) == SPAN_OK && part.len == 0,
          "slice end zero");
    check(span_u8_slice(&s, 65, 0, &part) == SPAN_EINVAL, "slice past end");
    check(span_u8_slice(&s, 60, 5, &part) == SPAN_EINVAL, "slice over end");
    check(span_u8_slice(NULL, 0, 0, &part) == SPAN_EINVAL, "slice null");
    check(span_u8_slice(&s, 0, 0, NULL) == SPAN_EINVAL, "slice null out");

    Span h, t;
    check(span_u8_split(&s, 7, &h, &t) == SPAN_OK, "split");
    check(h.base == (uint64_t)(uintptr_t)data && h.len == 7, "split head");
    check(t.base == (uint64_t)(uintptr_t)(data + 7) && t.len == 57,
          "split tail");
    check(span_u8_split(&s, 64, &h, &t) == SPAN_OK && h.len == 64 &&
              t.len == 0,
          "split end");
    check(span_u8_split(&s, 65, &h, &t) == SPAN_EINVAL, "split past end");
    check(span_u8_split(&s, 0, NULL, &t) == SPAN_EINVAL, "split null head");

    check(span_u8_skip(&s, 15) == SPAN_OK, "skip");
    check(s.base == (uint64_t)(uintptr_t)(data + 15) && s.len == 49,
          "skip fields");
    check(span_u8_skip(&s, 50) == SPAN_EINVAL && s.len == 49, "skip over");
    check(span_u8_skip(&s, 49) == SPAN_OK && s.len == 0, "skip all");
    check(span_u8_skip(NULL, 0) == SPAN_EINVAL, "skip null");

    Span a, b;
    check(span_u8_init(&a, data, 10) == SPAN_OK, "eq a");
    check(span_u8_init(&b, data, 10) == SPAN_OK, "eq b");
    check(span_u8_equal(&a, &b) == 1, "equal same");
    check(span_u8_init(&b, data + 1, 10) == SPAN_OK, "eq b2");
    check(span_u8_equal(&a, &b) == 0, "equal different");
    check(span_u8_init(&a, NULL, 0) == SPAN_OK, "eq empty a");
    check(span_u8_init(&b, NULL, 0) == SPAN_OK, "eq empty b");
    check(span_u8_equal(&a, &b) == 1, "empty equal");
    check(span_u8_equal(NULL, &b) == 0, "equal null");
    check(span_u8_init(&a, data, 0) == SPAN_OK, "zero init base");
    check(span_u8_init(&b, data + 5, 0) == SPAN_OK, "zero init other");
    check(span_u8_equal(&a, &b) == 1, "zero len pointers equal");

    uint64_t idx = 999;
    check(span_u8_init(&a, data, 10) == SPAN_OK, "find init");
    check(span_u8_find_byte(&a, 5, &idx) == SPAN_OK && idx == 5, "find");
    check(span_u8_find_byte(&a, 99, &idx) == SPAN_ENOTFOUND, "find miss");
    check(idx == 5, "find miss unchanged");
    check(span_u8_find_byte(NULL, 0, &idx) == SPAN_EINVAL, "find null");
    check(span_u8_find_byte(&a, 0, NULL) == SPAN_EINVAL, "find null out");

    uint8_t buf[256];
    for (unsigned i = 0; i < sizeof(buf); i++)
        buf[i] = (uint8_t)(rnd() & 0xff);
    for (int i = 0; i < 5000; i++) {
        uint64_t len = rnd() % 256;
        Span whole;
        check(span_u8_init(&whole, buf, len) == SPAN_OK, "rand init");
        uint64_t off = len ? rnd() % (len + 1) : 0;
        uint64_t n = (len - off) ? rnd() % (len - off + 1) : 0;
        Span sub;
        check(span_u8_slice(&whole, off, n, &sub) == SPAN_OK, "rand slice");
        check(sub.len == n, "rand len");
        if (n)
            check(memcmp((void *)(uintptr_t)sub.base, buf + off, n) == 0,
                  "rand bytes");
        if (len - off < n)
            check(0, "impossible");
    }

    printf("span_u8: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const uint8_t *data;
    uint64_t len;
    uint32_t *keys;
    int64_t *heads;
    int64_t *next;
    uint64_t cap;
    uint64_t size;
} TI;

extern int trigram_index_build(TI *);
extern int64_t trigram_index_lookup(TI *, uint32_t);

static int failures;
static void check(int c, const char *m)
{
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

int main(void)
{
    uint64_t rng = 0x243f6a8885a308d3ULL;
    for (int t = 0; t < 500; t++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        uint64_t len = rng % 1001;
        uint8_t *text = malloc(len ? len : 1);
        for (uint64_t i = 0; i < len; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            text[i] = (uint8_t)('a' + rng % 5);
        }
        uint64_t cap = 1u << 14;
        uint32_t *keys = malloc(cap * 4);
        int64_t *heads = malloc(cap * 8), *next = malloc((len ? len : 1) * 8);
        TI ti = {text, len, keys, heads, next, cap, sizeof ti};
        check(trigram_index_build(&ti) == 0, "build");
        int64_t seen[1000];
        for (int q = 0; q < 40; q++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint32_t tri = rng & 0xffffff;
            int64_t n = 0;
            int64_t at = trigram_index_lookup(&ti, tri);
            while (at != -1) {
                check(at >= 0 && (uint64_t)at + 2 < len, "posting range");
                uint32_t val = ((uint32_t)text[at] << 16) |
                               ((uint32_t)text[at + 1] << 8) |
                               text[at + 2];
                check(val == tri, "posting key");
                for (int64_t j = 0; j < n; j++) check(seen[j] != at, "no duplicate");
                seen[n++] = at;
                at = next[at];
            }
            int64_t brute = 0;
            for (uint64_t i = 0; i + 2 < len; i++) {
                uint32_t val = ((uint32_t)text[i] << 16) |
                               ((uint32_t)text[i + 1] << 8) |
                               text[i + 2];
                if (val == tri) brute++;
            }
            check(n == brute, "posting coverage");
        }
        free(text); free(keys); free(heads); free(next);
    }

    uint8_t small[2] = {'a', 'b'};
    uint32_t k1[2];
    int64_t h1[2], n1[2];
    TI s = {small, 2, k1, h1, n1, 2, sizeof s};
    check(trigram_index_build(&s) == 0, "short build");
    check(trigram_index_lookup(&s, 0x616263) == -1, "short lookup");

    uint8_t full_text[] = {'a', 'b', 'c', 'a', 'b', 'd'};
    uint32_t fk[1];
    int64_t fh[1], fn[6];
    TI f = {full_text, 6, fk, fh, fn, 1, sizeof f};
    check(trigram_index_build(&f) == 1, "table full");

    TI bad = s;
    bad.cap = 3;
    check(trigram_index_build(&bad) == 1, "non-power capacity");
    check(trigram_index_build(NULL) == 1, "null context");

    printf("trigram_index_u8: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

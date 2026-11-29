#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int zstd_decompress(const void *, uint64_t, void *, uint64_t,
                           uint64_t *, void *);

#define N 6003
#define OUT_CAP 70000
static unsigned char ctx_a[200000], ctx_b[200000];

int main(void) {
    FILE *f = fopen("assets/zstd_mixed_6003.zst", "rb");
    if (!f) { printf("zstd_sequence_test: missing fixture\n"); return 1; }
    if (fseek(f, 0, SEEK_END) || ftell(f) <= 0) return 1;
    long clen = ftell(f);
    rewind(f);
    unsigned char *comp = malloc((size_t)clen);
    if (!comp || fread(comp, 1, (size_t)clen, f) != (size_t)clen) return 1;
    fclose(f);

    unsigned char expected[N], out_a[OUT_CAP], out_b[OUT_CAP];
    for (int i = 0; i < N; i++) expected[i] = (unsigned char)('a' + (i % 7));

    uint64_t olen = 0;
    int e = zstd_decompress(comp, (uint64_t)clen, out_a, OUT_CAP, &olen, ctx_a);
    if (e || olen != N || memcmp(out_a, expected, N)) {
        printf("zstd_sequence_test: decode failed e=%d len=%llu\n", e,
               (unsigned long long)olen);
        return 1;
    }
    olen = 0;
    e = zstd_decompress(comp, (uint64_t)clen, out_b, OUT_CAP, &olen, ctx_b);
    if (e || olen != N || memcmp(out_b, expected, N)) {
        printf("zstd_sequence_test: second context failed e=%d\n", e);
        return 1;
    }
    olen = 0;
    e = zstd_decompress(comp, (uint64_t)clen - 1, out_b, OUT_CAP, &olen, ctx_b);
    if (e == 0) {
        printf("zstd_sequence_test: truncated frame accepted\n");
        return 1;
    }
    free(comp);
    printf("zstd_sequence_test: all tests passed\n");
    return 0;
}

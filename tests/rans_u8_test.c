#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int rans_build_u8(const uint16_t *, const uint16_t *, uint16_t *);
extern int rans_encode_u8(void *);
extern int rans_decode_u8(void *);

typedef struct {
    const uint8_t *src;
    uint64_t length;
    const uint16_t *freq, *cum;
    uint8_t *out;
    uint64_t capacity, start, out_length;
} RE;

typedef struct {
    const uint8_t *src;
    uint64_t length;
    const uint16_t *freq, *cum;
    const uint16_t *table;
    uint8_t *out;
    uint64_t capacity, target, out_length;
} RD;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0xc0ac29b7c97c50ddULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static void make_table(uint16_t *freq, uint16_t *cum) {
    memset(freq, 0, 256 * 2);
    uint32_t nz = 2 + rnd() % 15;
    uint32_t left = 4096;
    for (uint32_t i = 0; i < nz; i++) {
        freq[i] = 1;
        left--;
    }
    while (left) {
        uint32_t i = rnd() % nz;
        uint32_t add = 1 + rnd() % (left < 32 ? left : 32);
        freq[i] += add;
        left -= add;
    }
    uint32_t c = 0;
    for (uint32_t i = 0; i < 256; i++) {
        cum[i] = (uint16_t)c;
        c += freq[i];
    }
}

int main(void) {
    uint16_t freq[256], cum[256], table[4096];
    make_table(freq, cum);
    check(rans_build_u8(freq, cum, table) == 0, "table build");

    for (unsigned t = 0; t < 500; t++) {
        make_table(freq, cum);
        check(rans_build_u8(freq, cum, table) == 0, "table rebuild");
        uint32_t nz = 0;
        for (uint32_t i = 0; i < 256; i++)
            if (freq[i]) nz++;
        uint32_t len = rnd() % 300;
        uint8_t *src = malloc(len ? len : 1);
        uint8_t *dec = malloc(len ? len : 1);
        uint8_t *enc = malloc((uint64_t)len * 4 + 16);
        check(src && dec && enc, "allocation");
        if (!src || !dec || !enc) return 1;
        for (uint32_t i = 0; i < len; i++) {
            uint32_t pick = rnd() % nz;
            uint32_t s = 0;
            while (freq[s] == 0 || pick) {
                if (freq[s]) pick--;
                s++;
            }
            src[i] = (uint8_t)s;
        }
        RE re = {src, len, freq, cum, enc, (uint64_t)len * 4 + 16, 0, 0};
        check(rans_encode_u8(&re) == 0, "encode status");
        check(re.out_length >= 4 && re.out_length <= re.capacity, "encoded size");
        RD rd = {(const uint8_t *)re.start, re.out_length, freq, cum, table,
                 dec, len, len, 0};
        check(rans_decode_u8(&rd) == 0, "decode status");
        check(rd.out_length == len, "decoded count");
        check(memcmp(src, dec, len) == 0, "round trip");

        if (len) {
            RD small = rd;
            small.capacity = len - 1;
            check(rans_decode_u8(&small) == 2, "decode capacity");
            RD trunc = rd;
            trunc.length = re.out_length - 1;
            int te = rans_decode_u8(&trunc);
            check(te == 3 || te == 1, "truncated stream");
            if (re.out_length > 4) {
                RE tight = re;
                tight.capacity = 4;
                check(rans_encode_u8(&tight) == 2, "encode capacity");
            }
        }
        free(src); free(dec); free(enc);
    }

    uint16_t badf[256], badc[256];
    memcpy(badf, freq, 512);
    memcpy(badc, cum, 512);
    badf[0]++;
    check(rans_build_u8(badf, badc, table) == 1, "oversubscribed table");
    memcpy(badf, freq, 512);
    badc[1] = 0;
    check(rans_build_u8(badf, badc, table) == 1, "overlapping table");

    uint8_t empty_enc[8], empty_dec[1];
    RE ee = {NULL, 0, freq, cum, empty_enc, 8, 0, 0};
    check(rans_encode_u8(&ee) == 0, "empty encode");
    check(ee.out_length == 4, "empty length");
    RD ed = {(const uint8_t *)ee.start, 4, freq, cum, table,
             empty_dec, 0, 0, 0};
    check(rans_decode_u8(&ed) == 0, "empty decode");
    check(ed.out_length == 0, "empty count");

    check(rans_build_u8(NULL, cum, table) == 1, "null freq");
    if (failures) { printf("rans_u8: %d failures\n", failures); return 1; }
    printf("rans_u8: all tests passed\n");
    return 0;
}

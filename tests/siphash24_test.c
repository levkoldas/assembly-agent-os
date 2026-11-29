#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint64_t crypto_siphash24(const void *key, const void *msg, uint64_t len);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

int main(void) {
    const uint8_t key[16] = {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15};
    const uint64_t want[] = {
        0x726fdb47dd0e0e31ull, 0x74f839c593dc67fdull, 0x0d6c8009d9a94f5aull,
        0xab0200f58b01d137ull, 0x93f5f5799a932462ull, 0xa129ca6149be45e5ull,
        0x3f2acc7f57c29bdbull, 0x699ae9f52cbe4794ull, 0x7127512f72f27cceull
    };
    const int lens[] = {0, 1, 2, 7, 8, 15, 16, 17, 32};
    uint8_t msg[32];
    for (int i = 0; i < 32; i++) msg[i] = (uint8_t)i;

    for (int i = 0; i < 9; i++) {
        CHECK(crypto_siphash24(key, msg, (uint64_t)lens[i]) == want[i], "siphash vector");
    }
    CHECK(crypto_siphash24(key, NULL, 0) == want[0], "null empty message");

    printf("siphash24: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

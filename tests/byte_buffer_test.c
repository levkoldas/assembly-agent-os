/* Independent checks for fixed-capacity byte_buffer. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t base;
    uint64_t length;
    uint64_t capacity;
    uint64_t size;
} BB;

extern uint32_t asm_bb_init(BB *b, uint8_t *base, uint64_t capacity);
extern uint32_t asm_bb_append(BB *b, const uint8_t *src, uint64_t len);
extern uint32_t asm_bb_fill(BB *b, uint8_t value, uint64_t count);
extern uint32_t asm_bb_align(BB *b, uint64_t alignment);

enum { BB_OK = 0, BB_EINVAL = 1, BB_EFULL = 2 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

int main(void)
{
    uint8_t buf[64];
    memset(buf, 0xee, sizeof(buf));
    BB b;
    check(asm_bb_init(&b, buf, sizeof(buf)) == BB_OK, "init");
    check(b.length == 0 && b.capacity == 64 && b.size == 24, "init fields");
    check(asm_bb_append(&b, (const uint8_t *)"abc", 3) == BB_OK, "append");
    check(b.length == 3 && memcmp(buf, "abc", 3) == 0, "append data");
    check(asm_bb_fill(&b, 'x', 3) == BB_OK, "fill");
    check(b.length == 6 && memcmp(buf, "abcxxx", 6) == 0, "fill data");
    check(asm_bb_align(&b, 8) == BB_OK, "align");
    check(b.length == 8 && buf[6] == 0 && buf[7] == 0, "align zeroes");
    check(asm_bb_align(&b, 8) == BB_OK && b.length == 8, "idempotent align");
    check(asm_bb_align(&b, 1) == BB_OK && b.length == 8, "align one");
    check(asm_bb_align(&b, 3) == BB_EINVAL, "nonpower align");
    check(asm_bb_align(&b, 0) == BB_EINVAL, "zero align");
    check(asm_bb_append(&b, (const uint8_t *)"0123456789", 10) == BB_OK,
          "append two");
    check(b.length == 18 && memcmp(buf + 8, "0123456789", 10) == 0,
          "append two data");
    check(asm_bb_fill(&b, 0xaa, 46) == BB_OK, "fill to cap");
    check(b.length == 64 && buf[63] == 0xaa, "exact cap");
    check(asm_bb_fill(&b, 0xbb, 1) == BB_EFULL, "fill full");
    check(b.length == 64 && buf[63] == 0xaa, "full leaves length/data");
    check(asm_bb_append(&b, (const uint8_t *)"z", 1) == BB_EFULL,
          "append full");
    check(asm_bb_align(&b, 8) == BB_OK && b.length == 64, "align full exact");
    check(asm_bb_align(&b, 128) == BB_EFULL && b.length == 64,
          "align full overflow");
    check(asm_bb_append(&b, NULL, 0) == BB_OK, "zero append");
    check(asm_bb_append(&b, NULL, 1) == BB_EINVAL, "null source");
    check(asm_bb_fill(&b, 0, 0) == BB_OK, "zero fill");

    check(asm_bb_init(NULL, buf, 1) == BB_EINVAL, "null context");
    check(asm_bb_init(&b, NULL, 1) == BB_EINVAL, "null base with cap");
    check(asm_bb_init(&b, NULL, 0) == BB_OK, "empty buffer");
    check(asm_bb_fill(&b, 1, 1) == BB_EFULL, "zero-cap full");

    check(asm_bb_init(&b, buf, 64) == BB_OK, "reinit");
    check(asm_bb_append(&b, (const uint8_t *)"q", 1) == BB_OK, "huge pre");
    check(asm_bb_align(&b, UINT64_C(1) << 63) == BB_EFULL,
          "huge alignment rejected");
    check(b.length == 1, "huge alignment unchanged");

    printf("byte_buffer: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

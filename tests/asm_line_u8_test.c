/* Independent checks for the assembly logical-line splitter. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t src;
    uint64_t len;
    uint64_t pos;
    uint64_t eof;
    uint64_t tokens;
    uint64_t cap;
    uint64_t count;
    uint64_t mode;
} AL;

typedef struct {
    uint32_t start;
    uint32_t length;
    uint32_t kind;
    uint32_t flags;
} Tok;

typedef struct {
    uint32_t kind;
    uint32_t label;
    uint32_t mnemonic;
    uint32_t operands;
    uint32_t operand_count;
    uint32_t next;
    uint32_t flags;
    uint32_t size;
} Line;

extern uint32_t asm_lex_u8(AL *ctx);
/* Text view (asm_lex_u8.inc AT_*). */
typedef struct {
    const uint8_t *src;
    uint64_t split;
    const uint8_t *arena;
    uint64_t len;
} View;

extern uint32_t asm_line_u8(const View *text, const Tok *tokens,
                            uint64_t count, uint64_t start, Line *out);

static View view(const char *s)
{
    return (View){(const uint8_t *)s, strlen(s), NULL, strlen(s)};
}

enum { L_EMPTY = 0, L_LABEL = 1, L_INSTR = 2, L_INVALID = 3 };
enum { L_OK = 0, L_EINVAL = 1 };
#define NO_TOKEN 0xffffffffu

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static uint64_t lex(const char *s, Tok *t, uint64_t cap)
{
    AL a = {(uint64_t)(uintptr_t)s, strlen(s), 0, 1,
            (uint64_t)(uintptr_t)t, cap, 0, 0};
    uint32_t st = asm_lex_u8(&a);
    if (st != 0)
        return 0;
    return a.count;
}

static void one(const char *s, uint64_t start, uint32_t kind, uint32_t label,
                uint32_t mnemonic, uint32_t operands, uint32_t count,
                uint32_t next)
{
    Tok t[128];
    uint64_t n = lex(s, t, 128);
    Line l;
    View v = view(s);
    uint32_t st = asm_line_u8(&v, t, n, start, &l);
    char msg[256];
    snprintf(msg, sizeof(msg), "status '%s' start %llu", s,
             (unsigned long long)start);
    check(st == L_OK, msg);
    if (st != L_OK)
        return;
    snprintf(msg, sizeof(msg), "kind '%s'", s);
    check(l.kind == kind, msg);
    check(l.label == label, "label");
    check(l.mnemonic == mnemonic, "mnemonic");
    check(l.operands == operands, "operands");
    check(l.operand_count == count, "operand count");
    check(l.next == next, "next");
    check(l.size == 32, "size");
}

int main(void)
{
    one("label: mov rax, rbx\n", 0, L_INSTR, 0, 3, 5, 3, 10);
    one("label:\n", 0, L_LABEL, 0, NO_TOKEN, 0, 0, 3);
    one("label:   \n", 0, L_LABEL, 0, NO_TOKEN, 0, 0, 4);
    one("label: ; comment\n", 0, L_LABEL, 0, NO_TOKEN, 0, 0, 5);
    one("ret\n", 0, L_INSTR, NO_TOKEN, 0, 0, 0, 2);
    one("mov ;c\n", 0, L_INSTR, NO_TOKEN, 0, 0, 0, 4);
    one("mov", 0, L_INSTR, NO_TOKEN, 0, 0, 0, 1);
    one("l: nop", 0, L_INSTR, 0, 3, 0, 0, 4);
    one("\n", 0, L_EMPTY, NO_TOKEN, NO_TOKEN, 0, 0, 1);
    one("; comment\n", 0, L_EMPTY, NO_TOKEN, NO_TOKEN, 0, 0, 2);
    one("   \n", 0, L_EMPTY, NO_TOKEN, NO_TOKEN, 0, 0, 2);
    one("", 0, L_EMPTY, NO_TOKEN, NO_TOKEN, 0, 0, 0);
    one("123\n", 0, L_INVALID, NO_TOKEN, NO_TOKEN, 0, 0, 2);
    one("+ x\n", 0, L_INVALID, NO_TOKEN, NO_TOKEN, 0, 0, 4);
    /* FASM accepts whitespace between a label and its colon. */
    one("a : b\n", 0, L_INSTR, 0, 4, 0, 0, 6);
    one("a b : c\n", 0, L_INSTR, NO_TOKEN, 0, 2, 3, 8);
    one("one\ntwo\n", 0, L_INSTR, NO_TOKEN, 0, 0, 0, 2);
    one("one\ntwo\n", 2, L_INSTR, NO_TOKEN, 2, 0, 0, 4);
    one("mov rax, [rbx+4]\n", 0, L_INSTR, NO_TOKEN, 0, 2, 7, 11);

    Tok t[8];
    uint64_t n = lex("ret\n", t, 8);
    Line l;
    View r = view("ret\n");
    check(asm_line_u8(&r, t, n, 0, NULL) ==
              L_EINVAL,
          "null out");
    check(asm_line_u8(&r, NULL, n, 0, &l) ==
              L_EINVAL,
          "null tokens");
    check(asm_line_u8(NULL, t, n, 0, &l) == L_EINVAL, "null view");
    View nosrc = {NULL, 4, NULL, 4};
    check(asm_line_u8(&nosrc, t, n, 0, &l) == L_EINVAL, "null src");
    View noarena = {(const uint8_t *)"ret\n", 4, NULL, 9};
    check(asm_line_u8(&noarena, t, n, 0, &l) == L_EINVAL, "null arena");
    View badsplit = {(const uint8_t *)"ret\n", 5, NULL, 4};
    check(asm_line_u8(&badsplit, t, n, 0, &l) == L_EINVAL, "split past len");
    /* A generated label in the arena: "x?1:" whose ':' is source text. */
    {
        static const char src[] = ": nop\n";
        static const char arena[] = "x?1";
        View a = {(const uint8_t *)src, 6, (const uint8_t *)arena, 9};
        Tok g[5] = {{6, 3, 4, 0}, {0, 1, 7, 0}, {1, 1, 1, 0}, {2, 3, 4, 0},
                    {5, 1, 2, 0}};
        check(asm_line_u8(&a, g, 5, 0, &l) == L_OK && l.kind == L_INSTR &&
                  l.label == 0 && l.mnemonic == 3 && l.next == 5,
              "arena label");
        g[0].length = 4;
        check(asm_line_u8(&a, g, 5, 0, &l) == L_EINVAL, "arena span past end");
    }
    check(asm_line_u8(&r, t, n, n + 1, &l) ==
              L_EINVAL,
          "start past end");
    Tok bad[2] = {{0, 999, 5, 0}, {3, 1, 2, 0}};
    check(asm_line_u8(&r, bad, 2, 0, &l) ==
              L_EINVAL,
          "bad token span");
    /* Validation covers the scanned line only: a corrupt token after the
       newline is not examined, which keeps whole-program splitting linear. */
    Tok tail[3] = {{0, 3, 4, 0}, {3, 1, 2, 0}, {0, 999, 5, 0}};
    check(asm_line_u8(&r, tail, 3, 0, &l) == L_OK &&
              l.next == 2,
          "line-local validation");
    check(asm_line_u8(&r, tail, 3, 2, &l) ==
              L_EINVAL,
          "bad token on scanned line");

    printf("asm_line_u8: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

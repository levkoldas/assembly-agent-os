#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int art_u64_init(void *ctx, void *nodes, uint64_t node_cap,
                        void *prefix, uint64_t prefix_cap);
extern int art_u64_insert(void *ctx, const uint8_t *key, uint64_t len,
                          uint64_t value);
extern int art_u64_lookup(void *ctx, const uint8_t *key, uint64_t len,
                          uint64_t *out);
extern int art_u64_prefix_values(void *ctx, const uint8_t *prefix, uint64_t len,
                                 uint64_t *out, uint64_t cap, uint64_t *count);

typedef struct {
    void *nodes;
    uint64_t node_cap, node_used;
    void *prefix;
    uint64_t prefix_cap, prefix_used, root;
} Art;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0xa5a5a5a5deadbeefULL;
static uint64_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return st;
}

int main(void) {
    const uint64_t node_cap = 4096;
    const uint64_t prefix_cap = 1 << 20;
    Art t;
    void *nodes = calloc(node_cap, 544);
    void *prefix = malloc(prefix_cap);
    check(nodes && prefix, "allocation");
    if (!nodes || !prefix) return 1;
    check(art_u64_init(&t, nodes, node_cap, prefix, prefix_cap) == 0, "init");
    check(t.root == 0 && t.node_used == 0 && t.prefix_used == 0, "init zeros");

    uint64_t val;
    check(art_u64_lookup(&t, (const uint8_t *)"x", 1, &val) == 1, "empty lookup");

    const char *keys[] = {
        "", "a", "b", "ab", "abc", "abd", "foo", "foobar", "food", "z",
        "prefix", "pre", "pref", "p", "pp", "pq", "pr", "ps"
    };
    size_t nkeys = sizeof(keys)/sizeof(keys[0]);
    for (size_t i = 0; i < nkeys; i++) {
        check(art_u64_insert(&t, (const uint8_t *)keys[i], strlen(keys[i]),
                             i + 1) == 0, "insert fixed");
    }
    for (size_t i = 0; i < nkeys; i++) {
        check(art_u64_lookup(&t, (const uint8_t *)keys[i], strlen(keys[i]),
                             &val) == 0, "lookup fixed");
        check(val == i + 1, "value fixed");
    }
    check(art_u64_lookup(&t, (const uint8_t *)"fo", 2, &val) == 1, "absent fo");
    check(art_u64_lookup(&t, (const uint8_t *)"foob", 4, &val) == 1, "absent foob");
    check(art_u64_lookup(&t, (const uint8_t *)"foo", 3, &val) == 0, "foo");
    check(art_u64_insert(&t, (const uint8_t *)"foo", 3, 999) == 0, "update");
    check(art_u64_lookup(&t, (const uint8_t *)"foo", 3, &val) == 0 && val == 999,
          "updated value");

    /* Force Node4 -> Node16 -> Node48 -> Node256 growth on one internal node. */
    uint8_t key[3] = {'k', 0, 0};
    for (unsigned i = 0; i < 256; i++) {
        key[1] = (uint8_t)i;
        check(art_u64_insert(&t, key, 2, 1000 + i) == 0, "node256 insert");
    }
    for (unsigned i = 0; i < 256; i++) {
        key[1] = (uint8_t)i;
        check(art_u64_lookup(&t, key, 2, &val) == 0, "node256 lookup");
        check(val == 1000 + i, "node256 value");
    }
    check(art_u64_insert(&t, (const uint8_t *)"k", 1, 2000) == 0, "terminal insert");
    check(art_u64_lookup(&t, (const uint8_t *)"k", 1, &val) == 0 && val == 2000,
          "terminal lookup");

    /* Random keys, then mutate/free the source buffers to prove key copying. */
    enum { N = 800 };
    uint8_t *stored[N];
    uint64_t values[N];
    size_t lens[N];
    for (int i = 0; i < N; i++) {
        uint64_t r = rnd();
        size_t len = 1 + (r % 14);
        lens[i] = len;
        stored[i] = malloc(len);
        values[i] = rnd();
        for (size_t j = 0; j < len; j++) stored[i][j] = (uint8_t)(rnd() >> 32);
        check(art_u64_insert(&t, stored[i], len, values[i]) == 0, "random insert");
    }
    for (int i = 0; i < N; i++) {
        check(art_u64_lookup(&t, stored[i], lens[i], &val) == 0, "random lookup");
        check(val == values[i], "random value");
        for (size_t j = 0; j < lens[i]; j++) stored[i][j] ^= 0xff;
    }
    for (int i = 0; i < N; i++) {
        size_t len = lens[i];
        for (size_t j = 0; j < len; j++) stored[i][j] ^= 0xff;
        check(art_u64_lookup(&t, stored[i], len, &val) == 0, "copied key lookup");
        check(val == values[i], "copied key value");
        free(stored[i]);
    }

    check(art_u64_lookup(&t, NULL, 0, &val) == 0, "empty key lookup");
    check(art_u64_insert(&t, NULL, 0, 77) == 0, "empty key insert");
    check(art_u64_lookup(&t, NULL, 0, &val) == 0 && val == 77, "empty key value");

    Art pt;
    void *pn = calloc(1024, 544);
    void *pp = malloc(1 << 16);
    check(pn && pp, "prefix allocation");
    check(art_u64_init(&pt, pn, 1024, pp, 1 << 16) == 0, "prefix init");
    const char *pkeys[] = {
        "", "app", "apple", "application", "apply", "apt",
        "banana", "band", "bandana",
        "k", "ka", "k\xff", "k\x80\x01"
    };
    size_t pnkeys = sizeof(pkeys)/sizeof(pkeys[0]);
    for (size_t i = 0; i < pnkeys; i++)
        check(art_u64_insert(&pt, (const uint8_t *)pkeys[i], strlen(pkeys[i]),
                             i + 1) == 0, "prefix insert");
    uint64_t found[64];
    uint64_t count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"app", 3, found, 64,
                                &count) == 0, "prefix app status");
    check(count == 4, "prefix app count");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"appl", 4, found, 64,
                                &count) == 0, "prefix appl status");
    check(count == 3, "prefix appl count");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"b", 1, found, 64,
                                &count) == 0, "prefix b status");
    check(count == 3, "prefix b count");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"ban", 3, found, 64,
                                &count) == 0, "prefix ban status");
    check(count == 3, "prefix ban count");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"k", 1, found, 64,
                                &count) == 0, "prefix k status");
    check(count == 4, "prefix k count");
    count = 0;
    check(art_u64_prefix_values(&pt, NULL, 0, found, 64, &count) == 0,
          "prefix all status");
    check(count == pnkeys, "prefix all count");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"nope", 4, found, 64,
                                &count) == 0 && count == 0, "prefix absent");
    count = 0;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"app", 3, found, 1,
                                &count) == 2, "prefix capacity status");
    check(count == 1, "prefix capacity count");
    count = 9;
    check(art_u64_prefix_values(NULL, (const uint8_t *)"app", 3, found, 10,
                                &count) == 1, "prefix null ctx");
    count = 9;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"app", 3, found, 10,
                                NULL) == 1, "prefix null count");
    count = 9;
    check(art_u64_prefix_values(&pt, (const uint8_t *)"app", 3, NULL, 10,
                                &count) == 1, "prefix null out");
    count = 9;
    check(art_u64_prefix_values(&pt, NULL, 1, found, 10, &count) == 1,
          "prefix null bytes");
    free(pn); free(pp);

    check(art_u64_lookup(NULL, key, 2, &val) == 2, "null ctx lookup");
    check(art_u64_lookup(&t, NULL, 1, &val) == 2, "null key lookup");
    check(art_u64_lookup(&t, key, 2, NULL) == 2, "null out lookup");
    check(art_u64_insert(NULL, key, 2, 1) == 1, "null ctx insert");
    check(art_u64_insert(&t, NULL, 1, 1) == 1, "null key insert");

    Art small;
    void *sn = calloc(4, 544);
    void *sp = malloc(64);
    check(art_u64_init(&small, sn, 4, sp, 64) == 0, "small init");
    int nospace = 0;
    for (unsigned i = 0; i < 40; i++) {
        key[1] = (uint8_t)i;
        int st = art_u64_insert(&small, key, 2, i);
        if (st == 2) { nospace = 1; break; }
        check(st == 0, "small insert");
    }
    check(nospace, "node capacity status");
    Art tiny;
    void *tn = calloc(64, 544);
    void *tp = malloc(4);
    check(art_u64_init(&tiny, tn, 64, tp, 4) == 0, "tiny init");
    const uint8_t longkey[] = {1,2,3,4,5,6,7,8,9};
    check(art_u64_insert(&tiny, longkey, sizeof(longkey), 1) == 3, "prefix capacity status");
    free(tn); free(tp); free(sn); free(sp);
    free(nodes); free(prefix);

    if (failures) { printf("art_u64: %d failures\n", failures); return 1; }
    printf("art_u64: all tests passed\n");
    return 0;
}

// reassembly_test.c - lib/net/reassembly.asm against a byte-map model.
//
// Cases: in-order, reverse and random order; exact duplicates (accepted);
// identical partial overlap (accepted); conflicting overlap (datagram
// dropped, RFC 5722); last fragment contradicting the total or received
// data; ragged non-last fragment; datagrams above the 64 KiB limit; a
// tiny ragged tail; interleaved datagrams; the later-slot match (an active
// datagram in slot 2 with slot 0 free must be found, not re-claimed);
// slot exhaustion and expiry; randomized fragmentations of random sizes.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { RA_SIZE = 72, RA_BUF_OFF = 64, RA_ACTIVE = 40, KEYB = 40,
       BUFB = 65535 + 1 + 8, PENDING = 0, DONE = 1, DROP = -1 };

void *reasm_find(void *slots, uint32_t count, const void *key, uint64_t now);
int reasm_insert(void *slot, const void *data, uint32_t len, uint32_t off, uint32_t more);
void reasm_expire(void *slots, uint32_t count, uint64_t now, uint64_t life);

// reasm_insert returns eax status and edx length; read edx via a wrapper.
uint32_t done_len;
__asm__(".text\n.globl ins\nins:\n"
        "sub $8, %rsp\ncall reasm_insert\nadd $8, %rsp\n"
        "mov %edx, done_len(%rip)\nret\n");
int ins(void *slot, const void *data, uint32_t len, uint32_t off, uint32_t more);

#define SLOTS 4
static _Alignas(8) uint8_t slots[SLOTS][RA_SIZE];
static _Alignas(8) uint8_t bufs[SLOTS][BUFB];
static uint8_t data[70000];
static uint64_t rng = 0x9E3779B97F4A7C15ull;

static uint32_t rnd(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)rng;
}

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "reassembly_test: " __VA_ARGS__); fputc('\n', stderr); exit(1); } } while (0)

static void reset(void)
{
    memset(slots, 0, sizeof slots);
    for (int i = 0; i < SLOTS; i++) *(uint8_t **)(slots[i] + RA_BUF_OFF) = bufs[i];
}

static uint8_t *find(uint32_t id)
{
    uint8_t key[KEYB] = {0};
    memcpy(key, &id, 4);
    return reasm_find(slots, SLOTS, key, 0);
}

static int frag(uint32_t id, uint32_t off, uint32_t len, int more, const uint8_t *src)
{
    uint8_t *s = find(id);
    CHECK(s, "no slot for %u", id);
    return ins(s, src + off, len, off, more);
}

static void expect_done(int r, uint32_t total, const char *what)
{
    CHECK(r == DONE, "%s: status %d", what, r);
    CHECK(done_len == total, "%s: length %u want %u", what, done_len, total);
}

static uint8_t *buf_of(uint32_t id)
{
    for (int i = 0; i < SLOTS; i++)
        if (!memcmp(slots[i], &id, 4)) return bufs[i];
    return NULL;
}

// Random fragmentation of a random datagram in random order with random
// duplicates; returns after checking the result.
static void random_case(uint32_t id)
{
    uint32_t total = 1 + rnd() % 65535;
    for (uint32_t i = 0; i < total; i++) data[i] = (uint8_t)rnd();
    uint32_t offs[9000], lens[9000], n = 0, pos = 0;
    while (pos < total) {
        uint32_t l = 8 * (1 + rnd() % 200);
        if (pos + l >= total) l = total - pos;
        offs[n] = pos; lens[n] = l; n++; pos += l;
    }
    for (uint32_t i = n - 1; i > 0; i--) {
        uint32_t j = rnd() % (i + 1), t;
        t = offs[i]; offs[i] = offs[j]; offs[j] = t;
        t = lens[i]; lens[i] = lens[j]; lens[j] = t;
    }
    int r = PENDING;
    for (uint32_t i = 0; i < n; i++) {
        CHECK(r == PENDING, "random %u: finished early", id);
        if (rnd() % 4 == 0 && i) {  // duplicate of an earlier fragment
            uint32_t j = rnd() % i;
            CHECK(frag(id, offs[j], lens[j], offs[j] + lens[j] < total, data) == PENDING, "dup");
        }
        r = frag(id, offs[i], lens[i], offs[i] + lens[i] < total, data);
    }
    expect_done(r, total, "random");
    CHECK(!memcmp(buf_of(id), data, total), "random %u: payload differs", id);
}

int main(void)
{
    for (uint32_t i = 0; i < sizeof data; i++) data[i] = (uint8_t)(i * 7 + 3);

    // In order.
    reset();
    CHECK(frag(1, 0, 1480, 1, data) == PENDING, "in-order 0");
    CHECK(frag(1, 1480, 1480, 1, data) == PENDING, "in-order 1");
    expect_done(frag(1, 2960, 100, 0, data), 3060, "in-order");
    CHECK(!memcmp(bufs[0], data, 3060), "in-order payload");

    // Reverse order with a 3-byte ragged tail (short final hole).
    reset();
    CHECK(frag(2, 16, 3, 0, data) == PENDING, "reverse tail");
    CHECK(frag(2, 8, 8, 1, data) == PENDING, "reverse mid");
    expect_done(frag(2, 0, 8, 1, data), 19, "reverse");
    CHECK(!memcmp(bufs[0], data, 19), "reverse payload");

    // Middle first: left and right remainders, then exact duplicate and an
    // identical overlapping fragment.
    reset();
    CHECK(frag(3, 800, 800, 1, data) == PENDING, "middle");
    CHECK(frag(3, 800, 800, 1, data) == PENDING, "exact duplicate");
    CHECK(frag(3, 400, 800, 1, data) == PENDING, "identical overlap");
    CHECK(frag(3, 2000, 100, 0, data) == PENDING, "last");
    CHECK(frag(3, 0, 400, 1, data) == PENDING, "head");
    expect_done(frag(3, 1600, 400, 1, data), 2100, "middle");
    CHECK(!memcmp(bufs[0], data, 2100), "middle payload");

    // Conflicting overlap drops the datagram.
    reset();
    static uint8_t other[2000];
    memset(other, 0xEE, sizeof other);
    CHECK(frag(4, 0, 800, 1, data) == PENDING, "conflict a");
    CHECK(frag(4, 400, 800, 1, other) == DROP, "conflicting overlap accepted");
    CHECK(!slots[0][RA_ACTIVE], "dropped slot still active");

    // Last fragment contradicting the total or received data.
    reset();
    CHECK(frag(5, 800, 100, 0, data) == PENDING, "total a");
    CHECK(frag(5, 800, 108, 0, data) == DROP, "second total accepted");
    reset();
    CHECK(frag(6, 800, 800, 1, data) == PENDING, "beyond a");
    CHECK(frag(6, 0, 400, 0, data) == DROP, "end below received data accepted");
    reset();
    CHECK(frag(7, 800, 100, 0, data) == PENDING, "past total a");
    CHECK(frag(7, 800, 800, 1, data) == DROP, "fragment past total accepted");

    // Ragged non-last fragment and misaligned offset.
    reset();
    CHECK(frag(8, 0, 100, 1, data) == DROP, "ragged non-last accepted");
    CHECK(frag(8, 4, 8, 1, data) == DROP, "misaligned offset accepted");

    // Too large: the end may not pass 65535.
    reset();
    CHECK(frag(9, 65528, 8, 1, data) == DROP, "65536-byte datagram accepted");
    CHECK(frag(9, 65000, 1000, 0, data) == DROP, "65 KB+ end accepted");
    reset();
    for (uint32_t off = 0; off < 65528; off += 1480) {
        uint32_t l = 65535 - off < 1480 ? 65535 - off : 1480;
        int r = frag(10, off, l, off + l < 65535, data);
        if (off + l == 65535) expect_done(r, 65535, "64 KiB");
        else CHECK(r == PENDING, "64 KiB pending");
    }

    // Interleaved datagrams and the later-slot match: datagram 13 sits in
    // slot 2 after slots 0 and 1 are freed; its next fragment must find it.
    reset();
    CHECK(frag(11, 0, 8, 1, data) == PENDING, "slot0");
    CHECK(frag(12, 0, 8, 1, data) == PENDING, "slot1");
    CHECK(frag(13, 0, 8, 1, data) == PENDING, "slot2");
    expect_done(frag(11, 8, 8, 0, data), 16, "slot0 done");
    expect_done(frag(12, 8, 8, 0, data), 16, "slot1 done");
    CHECK(find(13) == slots[2], "later-slot match: active slot 2 not found");
    expect_done(frag(13, 8, 8, 0, data), 16, "later-slot done");
    CHECK(!memcmp(bufs[2], data, 16), "later-slot payload");

    // Exhaustion and expiry.
    reset();
    for (uint32_t id = 20; id < 24; id++) CHECK(frag(id, 0, 8, 1, data) == PENDING, "fill");
    uint8_t key[KEYB] = {0};
    uint32_t id = 99;
    memcpy(key, &id, 4);
    CHECK(reasm_find(slots, SLOTS, key, 0) == NULL, "claimed past capacity");
    reasm_expire(slots, SLOTS, 100, 50);
    CHECK(reasm_find(slots, SLOTS, key, 0) == slots[0], "expired slot not reused");

    // Random fragmentations.
    for (uint32_t i = 0; i < 300; i++) {
        reset();
        random_case(1000 + i);
    }
    return 0;
}

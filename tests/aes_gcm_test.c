/* aes_gcm_test - AES block/CBC/CTR and AES-GCM known answers, cross-kernel
 * differential checks and the CPUID-once gate (lib/crypto/aes_gcm.asm).
 *
 * Vectors: FIPS-197 appendix C (block), SP 800-38A F.2.1 / F.5.1 (CBC, CTR),
 * the GCM specification test cases 1-18 (McGrew & Viega, "The Galois/Counter
 * Mode of Operation (GCM)", revised 2005, as used by SP 800-38D validation),
 * plus long-message, counter-carry and odd-nonce vectors produced with
 * OpenSSL (python cryptography 50) when the test was written.
 *
 * Every vector runs on each kernel the CPU offers: AESK_IMPL and AESK_CLMUL
 * are lowered to 0 after expansion to force the table AES and bit-serial
 * GHASH kernels.
 *
 * The CPUID gate uses CPUID faulting (arch_prctl ARCH_SET_CPUID): every
 * CPUID executed in the counted region traps to a SIGSEGV handler that
 * counts and emulates it.  Expanding a GCM key and sealing 1 MiB must
 * execute exactly one CPUID. */
#define _GNU_SOURCE
#include <cpuid.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <ucontext.h>
#include <unistd.h>

#define AESK_SIZE 256
#define AESK_IMPL 244
#define AESK_CLMUL 248
#define GCMK_SIZE 368
#define EXTRA_PRESENT 0x100u

typedef struct {
    const void *key;
    const uint8_t *nonce;
    uint64_t nonce_len;
    const uint8_t *aad;
    uint64_t aad_len;
    const uint8_t *src;
    uint64_t len;
    uint8_t *dst;
    uint64_t extra;
    uint32_t caps; /* defs.inc CAP_* */
} AEAD;

extern uint32_t crypto_aes_expand_key(const void *key, uint32_t bits, void *aesk);
extern uint32_t crypto_aes_encrypt_block(const void *aesk, const void *in, void *out);
extern uint32_t crypto_aes_decrypt_block(const void *aesk, const void *in, void *out);
extern uint32_t crypto_aes_cbc_encrypt(const void *aesk, const void *iv, const void *in, uint64_t len, void *out);
extern uint32_t crypto_aes_cbc_decrypt(const void *aesk, const void *iv, const void *in, uint64_t len, void *out);
extern uint32_t crypto_aes_ctr(const void *aesk, const void *ctr, const void *in, uint64_t len, void *out);
extern uint32_t crypto_aes_gcm_init(const void *key, uint32_t bits, void *gcmk);
extern uint32_t crypto_aes_gcm_seal(AEAD *);
extern uint32_t crypto_aes_gcm_open(AEAD *);

static unsigned failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static size_t unhex(const char *h, uint8_t *o) {
    size_t n = strlen(h) / 2;
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(h + 2 * i, "%2x", &v);
        o[i] = (uint8_t)v;
    }
    return n;
}

static uint32_t rd32(const uint8_t *ctx, size_t off) { uint32_t v; memcpy(&v, ctx + off, 4); return v; }
static void wr32(uint8_t *ctx, size_t off, uint32_t v) { memcpy(ctx + off, &v, 4); }

/* Kernel configurations: bit 0 forces table AES, bit 1 forces bit-serial
 * GHASH.  A configuration is run only when it differs from what the CPU
 * offers (forcing an absent kernel "off" is a no-op, still valid). */
static unsigned native_impl, native_clmul;
static void force(uint8_t *ctx, unsigned cfg) {
    if (cfg & 1) wr32(ctx, AESK_IMPL, 0);
    if (cfg & 2) wr32(ctx, AESK_CLMUL, 0);
}

static void test_block(unsigned cfg) {
    static const struct { unsigned bits; const char *key, *ct; } v[] = {
        {128, "000102030405060708090a0b0c0d0e0f", "69c4e0d86a7b0430d8cdb78070b4c55a"},
        {192, "000102030405060708090a0b0c0d0e0f1011121314151617", "dda97ca4864cdfe06eaf70a0ec0d7191"},
        {256, "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "8ea2b7ca516745bfeafc49904b496089"},
    };
    for (size_t i = 0; i < 3; i++) {
        uint8_t key[32], pt[16], want[16], out[16], back[16];
        uint8_t ctx[AESK_SIZE + 1];
        unhex(v[i].key, key);
        unhex("00112233445566778899aabbccddeeff", pt);
        unhex(v[i].ct, want);
        CHECK(crypto_aes_expand_key(key, v[i].bits, ctx + 1) == 0, "expand %u", v[i].bits);
        CHECK(rd32(ctx + 1, 240) == v[i].bits / 32 + 6, "rounds %u", v[i].bits);
        force(ctx + 1, cfg);
        CHECK(crypto_aes_encrypt_block(ctx + 1, pt, out) == 0, "block status");
        CHECK(!memcmp(out, want, 16), "fips197 aes%u cfg %u", v[i].bits, cfg);
        crypto_aes_decrypt_block(ctx + 1, out, back);
        CHECK(!memcmp(back, pt, 16), "fips197 decrypt aes%u", v[i].bits);
    }
    uint8_t key[16];
    uint8_t ctx[AESK_SIZE];
    CHECK(crypto_aes_expand_key(key, 64, ctx) == 1, "rejects 64-bit key");
    CHECK(crypto_aes_expand_key(NULL, 128, ctx) == 1, "rejects NULL key");
}

static void test_cbc_ctr(unsigned cfg) {
    uint8_t key[16], iv[16], pt[64], ct[64], out[85], want[85], ctx[AESK_SIZE];
    unhex("2b7e151628aed2a6abf7158809cf4f3c", key);
    unhex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
          "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710", pt);
    crypto_aes_expand_key(key, 128, ctx);
    force(ctx, cfg);

    unhex("000102030405060708090a0b0c0d0e0f", iv);
    unhex("7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2"
          "73bed6b8e3c1743b7116e69e222295163ff1caa1681fac09120eca307586e1a7", want);
    CHECK(crypto_aes_cbc_encrypt(ctx, iv, pt, 64, ct) == 0, "cbc encrypt");
    CHECK(!memcmp(ct, want, 64), "sp800-38a cbc cfg %u", cfg);
    CHECK(crypto_aes_cbc_decrypt(ctx, iv, ct, 64, out) == 0, "cbc decrypt");
    CHECK(!memcmp(out, pt, 64), "cbc round trip");
    memcpy(out, ct, 64);
    crypto_aes_cbc_decrypt(ctx, iv, out, 64, out);
    CHECK(!memcmp(out, pt, 64), "cbc in-place decrypt");
    CHECK(crypto_aes_cbc_encrypt(ctx, iv, pt, 15, ct) == 1, "cbc rejects partial block");

    unhex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", iv);
    unhex("874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"
          "5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee", want);
    CHECK(crypto_aes_ctr(ctx, iv, pt, 64, out) == 0, "ctr status");
    CHECK(!memcmp(out, want, 64), "sp800-38a ctr cfg %u", cfg);
    CHECK(crypto_aes_ctr(ctx, iv, pt, 23, out) == 0 && !memcmp(out, want, 23), "ctr partial");

    /* Carry out of the low counter word into byte 10, and a full wrap. */
    uint8_t msg[85];
    for (int i = 0; i < 85; i++) msg[i] = (uint8_t)(i * 11 + 2);
    unhex("000102030405060708090afffffffffd", iv);
    unhex("5aeb56677ced7ed971c0d88e03f7a81eb1a65d8ba2c3b89a2a6fa829795684ed"
          "eb0dc7f642f5726c9330c44b398568dfbf6324c2d396043ee7fd32eb84140844"
          "788ef53eff87f5cc9f06f3a670f04d1e82aa2cb007", want);
    crypto_aes_ctr(ctx, iv, msg, 85, out);
    CHECK(!memcmp(out, want, 85), "ctr carry cfg %u", cfg);
    memset(iv, 0xff, 16);
    unhex("88ff9e226ccec2bb53550c61b9ef360bcf4aa3dfc4516d4c3457d06c8f5a1838"
          "357f05c3ba281a101431b662218393c1", want);
    crypto_aes_ctr(ctx, iv, msg, 48, out);
    CHECK(!memcmp(out, want, 48), "ctr full wrap cfg %u", cfg);
}

static const char *const nist[][6] = {
/* key, nonce, aad, plaintext, ciphertext, tag */
    /* Test Case 1 */
    {"00000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "",
     "",
     "58e2fccefa7e3061367f1d57a4e7455a"},
    /* Test Case 2 */
    {"00000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "00000000000000000000000000000000",
     "0388dace60b6a392f328c2b971b2fe78",
     "ab6e47d42cec13bdf53a67b21257bddf"},
    /* Test Case 3 */
    {"feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbaddecaf888",
     "",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255",
     "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e"
         "21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091473f5985",
     "4d5c2af327cd64a62cf35abd2ba6fab4"},
    /* Test Case 4 */
    {"feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbaddecaf888",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e"
         "21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091",
     "5bc94fbc3221a5db94fae95ae7121a47"},
    /* Test Case 5 */
    {"feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbad",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "61353b4c2806934a777ff51fa22a4755699b2a714fcdc6f83766e5f97b6c7423"
         "73806900e49f24b22b097544d4896b424989b5e1ebac0f07c23f4598",
     "3612d2e79e3b0785561be14aaca2fccb"},
    /* Test Case 6 */
    {"feffe9928665731c6d6a8f9467308308",
     "9313225df88406e555909c5aff5269aa6a7a9538534f7da1e4c303d2a318a728"
         "c3c0c95156809539fcf0e2429a6b525416aedbf5a0de6a57a637b39b",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "8ce24998625615b603a033aca13fb894be9112a5c3a211a8ba262a3cca7e2ca7"
         "01e4a9a4fba43c90ccdcb281d48c7c6fd62875d2aca417034c34aee5",
     "619cc5aefffe0bfa462af43c1699d050"},
    /* Test Case 7 */
    {"000000000000000000000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "",
     "",
     "cd33b28ac773f74ba00ed1f312572435"},
    /* Test Case 8 */
    {"000000000000000000000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "00000000000000000000000000000000",
     "98e7247c07f0fe411c267e4384b0f600",
     "2ff58d80033927ab8ef4d4587514f0fb"},
    /* Test Case 9 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c",
     "cafebabefacedbaddecaf888",
     "",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255",
     "3980ca0b3c00e841eb06fac4872a2757859e1ceaa6efd984628593b40ca1e19c"
         "7d773d00c144c525ac619d18c84a3f4718e2448b2fe324d9ccda2710acade256",
     "9924a7c8587336bfb118024db8674a14"},
    /* Test Case 10 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c",
     "cafebabefacedbaddecaf888",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "3980ca0b3c00e841eb06fac4872a2757859e1ceaa6efd984628593b40ca1e19c"
         "7d773d00c144c525ac619d18c84a3f4718e2448b2fe324d9ccda2710",
     "2519498e80f1478f37ba55bd6d27618c"},
    /* Test Case 11 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c",
     "cafebabefacedbad",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "0f10f599ae14a154ed24b36e25324db8c566632ef2bbb34f8347280fc4507057"
         "fddc29df9a471f75c66541d4d4dad1c9e93a19a58e8b473fa0f062f7",
     "65dcc57fcf623a24094fcca40d3533f8"},
    /* Test Case 12 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c",
     "9313225df88406e555909c5aff5269aa6a7a9538534f7da1e4c303d2a318a728"
         "c3c0c95156809539fcf0e2429a6b525416aedbf5a0de6a57a637b39b",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "d27e88681ce3243c4830165a8fdcf9ff1de9a1d8e6b447ef6ef7b79828666e45"
         "81e79012af34ddd9e2f037589b292db3e67c036745fa22e7e9b7373b",
     "dcf566ff291c25bbb8568fc3d376a6d9"},
    /* Test Case 13 */
    {"0000000000000000000000000000000000000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "",
     "",
     "530f8afbc74536b9a963b4f1c4cb738b"},
    /* Test Case 14 */
    {"0000000000000000000000000000000000000000000000000000000000000000",
     "000000000000000000000000",
     "",
     "00000000000000000000000000000000",
     "cea7403d4d606b6e074ec5d3baf39d18",
     "d0d1c8a799996bf0265b98b5d48ab919"},
    /* Test Case 15 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbaddecaf888",
     "",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255",
     "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
         "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad",
     "b094dac5d93471bdec1a502270e3cc6c"},
    /* Test Case 16 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbaddecaf888",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
         "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662",
     "76fc6ece0f4e1768cddf8853bb2d551b"},
    /* Test Case 17 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308",
     "cafebabefacedbad",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "c3762df1ca787d32ae47c13bf19844cbaf1ae14d0b976afac52ff7d79bba9de0"
         "feb582d33934a4f0954cc2363bc73f7862ac430e64abe499f47c9b1f",
     "3a337dbf46a792c45e454913fe2ea8f2"},
    /* Test Case 18 */
    {"feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308",
     "9313225df88406e555909c5aff5269aa6a7a9538534f7da1e4c303d2a318a728"
         "c3c0c95156809539fcf0e2429a6b525416aedbf5a0de6a57a637b39b",
     "feedfacedeadbeeffeedfacedeadbeefabaddad2",
     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
         "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
     "5a8def2f0c9e53f1f75d7853659e2a20eeb2b22aafde6419a058ab4f6f746bf4"
         "0fc0c3b780f244452da3ebf1c5d82cdea2418997200ef82e44ae7e3f",
     "a44a8266ee1c8eb0c8b5d4cf5ae9f19a"},
};

static void test_nist(unsigned cfg) {
    for (size_t t = 0; t < sizeof nist / sizeof nist[0]; t++) {
        static uint8_t key[32], nonce[64], aad[32], pt[64], ct[64], tag[16];
        static uint8_t ctx[GCMK_SIZE + 3], sealed[96], opened[64];
        size_t kl = unhex(nist[t][0], key), nl = unhex(nist[t][1], nonce);
        size_t al = unhex(nist[t][2], aad), pl = unhex(nist[t][3], pt);
        unhex(nist[t][4], ct);
        unhex(nist[t][5], tag);
        uint8_t *k = ctx + 3; /* deliberately unaligned */
        CHECK(crypto_aes_gcm_init(key, (uint32_t)kl * 8, k) == 0, "gcm init tc%zu", t + 1);
        force(k, cfg);
        AEAD s = {k, nonce, nl, al ? aad : NULL, al, pl ? pt : NULL, pl, sealed, 0};
        CHECK(crypto_aes_gcm_seal(&s) == 0, "seal tc%zu", t + 1);
        CHECK(!memcmp(sealed, ct, pl), "ciphertext tc%zu cfg %u", t + 1, cfg);
        CHECK(!memcmp(sealed + pl, tag, 16), "tag tc%zu cfg %u", t + 1, cfg);
        memset(opened, 0x5a, sizeof opened);
        AEAD o = {k, nonce, nl, al ? aad : NULL, al, sealed, pl, opened, 0};
        CHECK(crypto_aes_gcm_open(&o) == 0, "open tc%zu", t + 1);
        CHECK(!memcmp(opened, pt, pl), "plaintext tc%zu", t + 1);
        sealed[pl] ^= 0x80;
        memset(opened, 0x5a, sizeof opened);
        CHECK(crypto_aes_gcm_open(&o) == 2, "rejects tag tc%zu", t + 1);
        int untouched = 1;
        for (size_t i = 0; i < sizeof opened; i++) untouched &= opened[i] == 0x5a;
        CHECK(untouched, "failed open leaves DST untouched tc%zu", t + 1);
    }
}

/* OpenSSL-produced long messages: 1000 bytes, 13-byte nonce, 77-byte AAD,
 * AES-256; 4133 bytes, 12-byte nonce, no AAD, AES-128. */
static void test_long(unsigned cfg) {
    static uint8_t pt[4133], out[4133 + 16], back[4133], ctx[GCMK_SIZE];
    uint8_t key[32], nonce[13], aad[77], want[16];
    for (int i = 0; i < 32; i++) key[i] = (uint8_t)i;
    for (int i = 0; i < 13; i++) nonce[i] = (uint8_t)(7 * i + 1);
    for (int i = 0; i < 77; i++) aad[i] = (uint8_t)(3 * i + 5);
    for (int i = 0; i < 1000; i++) pt[i] = (uint8_t)(i * 7 + 3);
    crypto_aes_gcm_init(key, 256, ctx);
    force(ctx, cfg);
    AEAD s = {ctx, nonce, 13, aad, 77, pt, 1000, out, 0};
    CHECK(crypto_aes_gcm_seal(&s) == 0, "long seal");
    unhex("f2efe930d28104c0c1df8643d1e1d32e", want);
    CHECK(!memcmp(out, want, 16), "long ciphertext cfg %u", cfg);
    unhex("fa68ebbbe6b811e7ea6a6f275e8f2ac7", want);
    CHECK(!memcmp(out + 1000, want, 16), "long tag cfg %u", cfg);

    for (int i = 0; i < 16; i++) key[i] = (uint8_t)(5 * i + 9);
    for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)i;
    for (int i = 0; i < 4133; i++) pt[i] = (uint8_t)(i * 13 + 1);
    crypto_aes_gcm_init(key, 128, ctx);
    force(ctx, cfg);
    AEAD s2 = {ctx, nonce, 12, NULL, 0, pt, 4133, out, 0};
    CHECK(crypto_aes_gcm_seal(&s2) == 0, "long2 seal");
    unhex("86bf512446c3857373717b5f6152c9b7", want);
    CHECK(!memcmp(out + 4096, want, 16), "long2 ciphertext cfg %u", cfg);
    unhex("4da5db4c5a01fa67e381f7fb910f498d", want);
    CHECK(!memcmp(out + 4133, want, 16), "long2 tag cfg %u", cfg);
    AEAD o = {ctx, nonce, 12, NULL, 0, out, 4133, back, 0};
    CHECK(crypto_aes_gcm_open(&o) == 0 && !memcmp(back, pt, 4133), "long2 open");
}

static uint64_t rng_state = 0x9e3779b97f4a7c15u;
static uint8_t rnd8(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint8_t)rng_state;
}

/* All kernel configurations agree on random inputs; the extra byte equals
 * sealing the plaintext with that byte appended; in-place seal/open. */
static void test_differential(void) {
    static uint8_t pt[2100], ref[2200], out[2200], appended[2101], inplace[2200];
    static uint8_t ctx[4][GCMK_SIZE];
    uint8_t key[32], nonce[40], aad[70];
    static const size_t lens[] = {0, 1, 15, 16, 17, 31, 32, 63, 64, 65, 112, 127, 128,
                                  129, 143, 144, 255, 256, 257, 1000, 2047, 2048, 2099};
    for (int round = 0; round < 40; round++) {
        unsigned bits = round % 3 == 0 ? 128 : round % 3 == 1 ? 192 : 256;
        for (int i = 0; i < 32; i++) key[i] = rnd8();
        for (int i = 0; i < 40; i++) nonce[i] = rnd8();
        for (int i = 0; i < 70; i++) aad[i] = rnd8();
        size_t nl = round % 4 == 0 ? 12 : 1 + rnd8() % 40;
        size_t al = rnd8() % 71;
        for (unsigned c = 0; c < 4; c++) {
            crypto_aes_gcm_init(key, bits, ctx[c]);
            force(ctx[c], c);
        }
        for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
            size_t len = lens[li];
            for (size_t i = 0; i < len; i++) pt[i] = rnd8();
            uint8_t eb = rnd8();
            AEAD s = {ctx[0], nonce, nl, aad, al, pt, len, ref, EXTRA_PRESENT | eb};
            CHECK(crypto_aes_gcm_seal(&s) == 0, "diff seal");
            for (unsigned c = 1; c < 4; c++) {
                s.key = ctx[c];
                s.dst = out;
                crypto_aes_gcm_seal(&s);
                CHECK(!memcmp(out, ref, len + 1 + 16), "kernels agree len %zu cfg %u", len, c);
            }
            memcpy(appended, pt, len);
            appended[len] = eb;
            AEAD a = {ctx[0], nonce, nl, aad, al, appended, len + 1, out, 0};
            crypto_aes_gcm_seal(&a);
            CHECK(!memcmp(out, ref, len + 1 + 16), "extra byte == appended len %zu", len);
            memcpy(inplace, appended, len + 1);
            AEAD ip = {ctx[1], nonce, nl, aad, al, inplace, len + 1, inplace, 0};
            crypto_aes_gcm_seal(&ip);
            CHECK(!memcmp(inplace, ref, len + 1 + 16), "in-place seal len %zu", len);
            AEAD op = {ctx[2], nonce, nl, aad, al, inplace, len + 1, inplace, 0};
            CHECK(crypto_aes_gcm_open(&op) == 0, "in-place open len %zu", len);
            CHECK(!memcmp(inplace, appended, len + 1), "in-place plaintext len %zu", len);
        }
    }
    AEAD bad = {ctx[0], nonce, 12, NULL, 0, pt, 4, out, 0x200};
    CHECK(crypto_aes_gcm_seal(&bad) == 1, "rejects invalid extra");
    AEAD nonce0 = {ctx[0], nonce, 0, NULL, 0, pt, 4, out, 0};
    CHECK(crypto_aes_gcm_seal(&nonce0) == 1, "rejects empty nonce");
}

/* CPUID faulting: count and emulate every CPUID in the counted region. */
#define ARCH_SET_CPUID 0x1012
static volatile unsigned cpuid_count;
static void on_cpuid(int sig, siginfo_t *si, void *uc_) {
    (void)sig;
    (void)si;
    ucontext_t *uc = uc_;
    greg_t *g = uc->uc_mcontext.gregs;
    const uint8_t *ip = (const uint8_t *)g[REG_RIP];
    if (ip[0] != 0x0f || ip[1] != 0xa2) abort();
    unsigned a, b, c, d;
    syscall(SYS_arch_prctl, ARCH_SET_CPUID, 1);
    __cpuid_count((unsigned)g[REG_RAX], (unsigned)g[REG_RCX], a, b, c, d);
    syscall(SYS_arch_prctl, ARCH_SET_CPUID, 0);
    g[REG_RAX] = a;
    g[REG_RBX] = b;
    g[REG_RCX] = c;
    g[REG_RDX] = d;
    g[REG_RIP] += 2;
    cpuid_count++;
}

static void test_cpuid_once(void) {
    static uint8_t buf[1 << 20], ctx[GCMK_SIZE];
    uint8_t key[16] = {1}, nonce[12] = {2}, hdr[5] = {23, 3, 3, 0, 0};
    static uint8_t rec[16384 + 1 + 16];
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_cpuid;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGSEGV, &sa, NULL);
    if (syscall(SYS_arch_prctl, ARCH_SET_CPUID, 0) != 0) {
        CHECK(0, "CPUID faulting (ARCH_SET_CPUID) unavailable: the CPUID-once gate cannot run");
        return;
    }
    cpuid_count = 0;
    crypto_aes_gcm_init(key, 128, ctx);
    for (size_t off = 0; off < sizeof buf; off += 16384) {
        AEAD s = {ctx, nonce, 12, hdr, 5, buf + off, 16384, rec, EXTRA_PRESENT | 23};
        crypto_aes_gcm_seal(&s);
    }
    syscall(SYS_arch_prctl, ARCH_SET_CPUID, 1);
    signal(SIGSEGV, SIG_DFL);
    CHECK(cpuid_count == 1, "1 MiB seal executed %u CPUIDs, want 1", cpuid_count);
    printf("aes_gcm: CPUID count for key setup + 1 MiB seal: %u\n", cpuid_count);
}

int main(void) {
    uint8_t key[16] = {0}, ctx[AESK_SIZE];
    crypto_aes_expand_key(key, 128, ctx);
    native_impl = rd32(ctx, AESK_IMPL);
    native_clmul = rd32(ctx, AESK_CLMUL);
    printf("aes_gcm: native kernels: %s AES, %s GHASH\n",
           native_impl ? "AES-NI" : "table", native_clmul ? "PCLMULQDQ" : "bit-serial");
    for (unsigned cfg = 0; cfg < 4; cfg++) {
        test_block(cfg);
        test_cbc_ctr(cfg);
        test_nist(cfg);
        test_long(cfg);
    }
    test_differential();
    test_cpuid_once();
    printf("aes_gcm: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

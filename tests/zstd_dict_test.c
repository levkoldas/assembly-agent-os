/* zstd_dict_test.c - Zstandard dictionaries: FastCover training, prepared
 * dictionary loading, dictionary compression/decompression and adversarial
 * dictionaries and frames.
 *
 * Trains on 2000 synthetic JSON-like records, then compresses 200 held-out
 * records drawn from a different PRNG seed with and without the dictionary:
 * every frame must round-trip and the dictionary total must be strictly
 * smaller.  Malformed dictionaries and frames must fail with the documented
 * status, never crash or report success.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "zstd_dict_corpus.h"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; \
    printf("zstd_dict_test: FAIL %s:%d: ", __FILE__, __LINE__); \
    printf(__VA_ARGS__); printf("\n"); } } while (0)

static unsigned char *xmalloc(size_t n) {
    unsigned char *p = calloc(1, n);
    if (!p) { printf("zstd_dict_test: allocation failed\n"); exit(1); }
    return p;
}

static void put_le32(unsigned char *p, uint32_t v) { memcpy(p, &v, 4); }

/* Content bytes recorded in a loaded dictionary record. */
static size_t record_content_len(const unsigned char *rec) {
    uint64_t clen;
    memcpy(&clen, rec + ZT(ZT_DICT_CONTENT_LEN), 8);
    return (size_t)clen;
}

/* A one-sequence dictionary frame: no literals, all-RLE tables, LL 0,
 * ML 4 (code 1), the given offset; FCS = 4. */
static size_t craft_frame(unsigned char *f, uint32_t id, uint32_t offset) {
    size_t n = 0;
    put_le32(f, 0xFD2FB528u); n = 4;
    f[n++] = 0x20 | 3;                     /* single segment, 4-byte ID */
    put_le32(f + n, id); n += 4;
    f[n++] = 4;                            /* Frame_Content_Size */
    unsigned char blk[32];
    size_t b = 0;
    blk[b++] = 0x00;                       /* raw literals, size 0 */
    blk[b++] = 1;                          /* one sequence */
    blk[b++] = (1 << 6) | (1 << 4) | (1 << 2);   /* LL, OF, ML RLE */
    uint32_t off_value = offset + 3;
    unsigned code = 31 - (unsigned)__builtin_clz(off_value);
    blk[b++] = 0;                          /* LL code 0 */
    blk[b++] = (unsigned char)code;        /* OF code */
    blk[b++] = 1;                          /* ML code 1 = length 4 */
    /* bitstream: OF extra bits (code bits) then the end mark */
    uint64_t bits = (off_value - (1u << code)) | (1ull << code);
    unsigned nbits = code + 1;
    for (unsigned i = 0; i < (nbits + 7) / 8; i++) blk[b++] = (unsigned char)(bits >> (8 * i));
    uint32_t hdr = (uint32_t)(b << 3) | (2 << 1) | 1;
    f[n++] = (unsigned char)hdr; f[n++] = (unsigned char)(hdr >> 8); f[n++] = (unsigned char)(hdr >> 16);
    memcpy(f + n, blk, b);
    return n + b;
}

int main(void) {
    const size_t ctx_size = ZT(ZT_CTX_SIZE), cwork = ZT(ZT_CWORK_SIZE);
    const size_t rec_size = ZT(ZT_DICT_SIZE), twork = ZT(ZT_WORK_BYTES);
    const int OK = (int)ZT(ZT_OK), EARG = (int)ZT(ZT_ERR_ARG);
    const int ECAP = (int)ZT(ZT_ERR_CAP), EFMT = (int)ZT(ZT_ERR_FMT);
    const size_t content_cap = ZT(ZT_CONTENT_DEFAULT);
    const size_t dict_cap = content_cap + ZT(ZT_HEADER_MAX);

    unsigned char *samples = xmalloc(ZT_TRAIN_COUNT * 512);
    uint32_t *sizes = (uint32_t *)xmalloc(ZT_TRAIN_COUNT * 4);
    size_t train_bytes = zt_corpus(ZT_TRAIN_SEED, ZT_TRAIN_COUNT, samples, sizes);
    unsigned char *held = xmalloc(ZT_HELD_COUNT * 512);
    uint32_t *held_sizes = (uint32_t *)xmalloc(ZT_HELD_COUNT * 4);
    zt_corpus(ZT_HELD_SEED, ZT_HELD_COUNT, held, held_sizes);

    unsigned char *work = xmalloc(twork), *cw = xmalloc(cwork);
    unsigned char *ctx = xmalloc(ctx_size);
    unsigned char *dict = xmalloc(dict_cap), *dict2 = xmalloc(dict_cap);
    unsigned char *rec = xmalloc(rec_size), *rec2 = xmalloc(rec_size);
    unsigned char *req = xmalloc(ZT(ZT_REQ_SIZE));

    /* --- training --- */
    zt_put64(req, ZT_R_SAMPLES, (uint64_t)(uintptr_t)samples);
    zt_put64(req, ZT_R_SIZES, (uint64_t)(uintptr_t)sizes);
    zt_put32(req, ZT_R_COUNT, ZT_TRAIN_COUNT);
    zt_put32(req, ZT_R_DICT_ID, ZT_DICT_ID_VALUE);
    zt_put64(req, ZT_R_OUT, (uint64_t)(uintptr_t)dict);
    zt_put64(req, ZT_R_OUT_CAP, dict_cap);
    zt_put64(req, ZT_R_WORK, (uint64_t)(uintptr_t)work);
    zt_put64(req, ZT_R_WORK_CAP, twork);
    zt_put32(req, ZT_R_D, (uint32_t)ZT(ZT_D_DEFAULT));
    zt_put32(req, ZT_R_K, (uint32_t)ZT(ZT_K_DEFAULT));
    zt_put32(req, ZT_R_F, (uint32_t)ZT(ZT_F_DEFAULT));
    zt_put32(req, ZT_R_CONTENT_CAP, (uint32_t)content_cap);
    int e = zstd_dict_train(req);
    size_t dict_len = (size_t)zt_get64(req, ZT_R_OUT_LEN);
    CHECK(e == OK, "train status %d", e);
    if (e != OK) return 1;
    CHECK(zt_get32(req, ZT_R_SAMPLES_USED) == ZT_TRAIN_COUNT, "samples used %u",
          zt_get32(req, ZT_R_SAMPLES_USED));
    CHECK(zt_get32(req, ZT_R_CONTENT_LEN) >= 8 &&
          zt_get32(req, ZT_R_CONTENT_LEN) <= content_cap, "content %u",
          zt_get32(req, ZT_R_CONTENT_LEN));
    CHECK(dict_len > zt_get32(req, ZT_R_CONTENT_LEN) && dict_len <= dict_cap,
          "dict length %zu", dict_len);

    /* determinism */
    zt_put64(req, ZT_R_OUT, (uint64_t)(uintptr_t)dict2);
    e = zstd_dict_train(req);
    CHECK(e == OK && zt_get64(req, ZT_R_OUT_LEN) == dict_len &&
          memcmp(dict, dict2, dict_len) == 0, "training is not deterministic");

    /* request validation */
    zt_put32(req, ZT_R_D, 7);
    CHECK(zstd_dict_train(req) == EARG, "d = 7 accepted");
    zt_put32(req, ZT_R_D, (uint32_t)ZT(ZT_D_DEFAULT));
    zt_put32(req, ZT_R_DICT_ID, 0);
    CHECK(zstd_dict_train(req) == EARG, "dictionary ID 0 accepted");
    zt_put32(req, ZT_R_DICT_ID, ZT_DICT_ID_VALUE);
    zt_put64(req, ZT_R_WORK_CAP, twork - 8);
    CHECK(zstd_dict_train(req) == EARG, "short work accepted");
    zt_put64(req, ZT_R_WORK_CAP, twork);
    zt_put64(req, ZT_R_OUT_CAP, dict_len - 1);
    CHECK(zstd_dict_train(req) == ECAP, "short dictionary output accepted");
    zt_put64(req, ZT_R_OUT_CAP, dict_cap);

    /* --- prepared dictionary --- */
    e = zstd_dict_load(rec, dict, dict_len);
    CHECK(e == OK, "load status %d", e);
    if (e != OK) return 1;
    uint32_t rid; memcpy(&rid, rec + ZT(ZT_DICT_ID), 4);
    CHECK(rid == ZT_DICT_ID_VALUE, "record ID %08x", rid);
    const size_t content_len = record_content_len(rec);
    const size_t header_len = dict_len - content_len;
    CHECK(content_len == zt_get32(req, ZT_R_CONTENT_LEN), "record content length %zu",
          content_len);

    /* --- held-out records with and without the dictionary --- */
    unsigned char comp[1024], out[1024];
    uint64_t plain_total = 0, dict_total = 0, raw_total = 0;
    unsigned char *keep_frame = xmalloc(1024);
    size_t keep_len = 0, keep_src = 0, keep_n = 0;
    size_t off = 0;
    for (unsigned i = 0; i < ZT_HELD_COUNT; i++) {
        const unsigned char *r = held + off;
        size_t n = held_sizes[i];
        off += n;
        uint64_t cl = 0, dl = 0;
        e = zstd_compress(r, n, comp, sizeof comp, &cl, cw);
        CHECK(e == OK, "plain compress %u status %d", i, e);
        e = zstd_decompress(comp, cl, out, sizeof out, &dl, ctx);
        CHECK(e == OK && dl == n && memcmp(out, r, n) == 0, "plain round trip %u (%d)", i, e);
        plain_total += cl;
        raw_total += n;
        e = zstd_compress_dict(r, n, comp, sizeof comp, &cl, cw, rec);
        CHECK(e == OK, "dict compress %u status %d", i, e);
        dl = 0;
        e = zstd_decompress_dict(comp, cl, out, sizeof out, &dl, ctx, rec);
        CHECK(e == OK && dl == n && memcmp(out, r, n) == 0, "dict round trip %u (%d)", i, e);
        dict_total += cl;
        if (i == 0) { memcpy(keep_frame, comp, cl); keep_len = cl; keep_src = off - n; keep_n = n; }
        /* dictionary frames name their dictionary: plain decoding refuses */
        e = zstd_decompress(comp, cl, out, sizeof out, &dl, ctx);
        CHECK(e == EFMT, "plain decoder accepted a dictionary frame (%d)", e);
    }
    printf("zstd_dict_test: %u held-out records, %llu bytes: plain %llu, dictionary %llu "
           "(dictionary %zu bytes, content %zu)\n", ZT_HELD_COUNT,
           (unsigned long long)raw_total, (unsigned long long)plain_total,
           (unsigned long long)dict_total, dict_len, content_len);
    CHECK(dict_total < plain_total, "dictionary did not reduce the total (%llu >= %llu)",
          (unsigned long long)dict_total, (unsigned long long)plain_total);

    /* --- frame-level failures --- */
    uint64_t dl = 0;
    const unsigned char *r0 = held + keep_src;
    e = zstd_decompress_dict(keep_frame, keep_len, out, keep_n - 1, &dl, ctx, rec);
    CHECK(e == ECAP, "short output capacity gave %d", e);
    uint64_t cl = 7;
    e = zstd_compress_dict(r0, keep_n, comp, keep_len - 1, &cl, cw, rec);
    CHECK(e == ECAP && cl == 0, "short compress capacity gave %d len %llu", e,
          (unsigned long long)cl);
    e = zstd_compress_dict(r0, keep_n, comp, keep_len, &cl, cw, rec);
    CHECK(e == OK && cl == keep_len, "exact compress capacity gave %d", e);
    e = zstd_decompress_dict(keep_frame, keep_len, out, sizeof out, &dl, NULL, rec);
    CHECK(e == EARG, "missing context gave %d", e);
    e = zstd_decompress_dict(keep_frame, keep_len, out, sizeof out, &dl, ctx, NULL);
    CHECK(e == EARG, "missing dictionary gave %d", e);
    e = zstd_compress_dict(r0, keep_n, comp, sizeof comp, &cl, cw, NULL);
    CHECK(e == EARG, "compress without dictionary record gave %d", e);
    for (size_t t = 0; t < keep_len; t++) {
        e = zstd_decompress_dict(keep_frame, t, out, sizeof out, &dl, ctx, rec);
        CHECK(e != OK, "truncated frame (%zu of %zu bytes) accepted", t, keep_len);
    }

    /* wrong Dictionary_ID: the same tables under another ID */
    memcpy(dict2, dict, dict_len);
    put_le32(dict2 + 4, ZT_DICT_ID_VALUE + 1);
    e = zstd_dict_load(rec2, dict2, dict_len);
    CHECK(e == OK, "re-identified dictionary load %d", e);
    e = zstd_decompress_dict(keep_frame, keep_len, out, sizeof out, &dl, ctx, rec2);
    CHECK(e == EFMT, "frame decoded with the wrong dictionary ID (%d)", e);
    memcpy(comp, keep_frame, keep_len);
    put_le32(comp + 5, ZT_DICT_ID_VALUE + 1);
    e = zstd_decompress_dict(comp, keep_len, out, sizeof out, &dl, ctx, rec);
    CHECK(e == EFMT, "frame with a foreign ID accepted (%d)", e);

    /* history boundary: exactly the dictionary start, one byte before it,
     * and a match that runs from the dictionary end into the output */
    const unsigned char *content = dict + header_len;
    size_t flen = craft_frame(comp, ZT_DICT_ID_VALUE, (uint32_t)content_len);
    e = zstd_decompress_dict(comp, flen, out, sizeof out, &dl, ctx, rec);
    CHECK(e == OK && dl == 4 && memcmp(out, content, 4) == 0,
          "offset at the dictionary start (%d, %llu)", e, (unsigned long long)dl);
    flen = craft_frame(comp, ZT_DICT_ID_VALUE, (uint32_t)content_len + 1);
    e = zstd_decompress_dict(comp, flen, out, sizeof out, &dl, ctx, rec);
    CHECK(e == EFMT, "offset before the dictionary start gave %d", e);
    flen = craft_frame(comp, ZT_DICT_ID_VALUE, 2);
    e = zstd_decompress_dict(comp, flen, out, sizeof out, &dl, ctx, rec);
    unsigned char want[4] = { content[content_len - 2], content[content_len - 1],
                              content[content_len - 2], content[content_len - 1] };
    CHECK(e == OK && dl == 4 && memcmp(out, want, 4) == 0,
          "match crossing from the dictionary into the output (%d)", e);
    /* without a dictionary the same history does not exist */
    comp[4] = 0x20;                        /* drop the ID field */
    memmove(comp + 5, comp + 9, flen - 9);
    e = zstd_decompress(comp, flen - 4, out, sizeof out, &dl, ctx);
    CHECK(e == EFMT, "offset before the frame start without a dictionary gave %d", e);

    /* --- malformed dictionaries --- */
    for (size_t t = 0; t < header_len + 8; t++) {
        e = zstd_dict_load(rec2, dict, t);
        CHECK(e == EFMT, "truncated dictionary (%zu bytes) gave %d", t, e);
        CHECK(*(uint32_t *)(rec2 + ZT(ZT_DICT_ID)) == 0, "failed load left an ID");
    }
    memcpy(dict2, dict, dict_len);
    dict2[0] ^= 1;
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "bad magic accepted");
    memcpy(dict2, dict, dict_len);
    put_le32(dict2 + 4, 0);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "dictionary ID 0 accepted");
    /* raw-content dictionary */
    CHECK(zstd_dict_load(rec2, content, content_len) == EFMT, "raw content accepted");
    /* Huffman description: FSE size 0 */
    memcpy(dict2, dict, dict_len);
    dict2[8] = 0;
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "empty Huffman description accepted");
    /* Huffman description: direct weights that cannot complete a code */
    memcpy(dict2, dict, dict_len);
    dict2[8] = 127 + 2;                    /* two weights ... */
    dict2[9] = 0xBB;                       /* ... both 11: sum not a power of 2 */
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "invalid Huffman weights accepted");
    /* OF table: accuracy log 20 */
    size_t huf_len = (size_t)dict[8] + 1;
    memcpy(dict2, dict, dict_len);
    dict2[8 + huf_len] = (unsigned char)((dict2[8 + huf_len] & 0xF0) | 0x0F);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "OF accuracy log 20 accepted");
    /* OF table: accuracy log 5, symbol 0 zero, then zero-run flags that
     * run past the 32 offset codes before the 32 cells are assigned */
    memcpy(dict2, dict, dict_len);
    dict2[8 + huf_len] = 0x10;
    dict2[9 + huf_len] = 0xFE;
    memset(dict2 + 10 + huf_len, 0xFF, 8);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "incomplete OF distribution accepted");
    /* repeat offsets: 0, content + 1, and exactly content (valid) */
    size_t rep_at = header_len - 12;
    memcpy(dict2, dict, dict_len);
    put_le32(dict2 + rep_at + 4, 0);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "repeat offset 0 accepted");
    memcpy(dict2, dict, dict_len);
    put_le32(dict2 + rep_at + 8, (uint32_t)content_len + 1);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == EFMT, "repeat offset beyond content accepted");
    memcpy(dict2, dict, dict_len);
    put_le32(dict2 + rep_at, (uint32_t)content_len);
    CHECK(zstd_dict_load(rec2, dict2, dict_len) == OK, "repeat offset = content refused");

    /* the shared record is read-only: compression and decoding leave it intact */
    unsigned char *snap = xmalloc(rec_size);
    memcpy(snap, rec, rec_size);
    e = zstd_compress_dict(r0, keep_n, comp, sizeof comp, &cl, cw, rec);
    e |= zstd_decompress_dict(comp, cl, out, sizeof out, &dl, ctx, rec);
    CHECK(e == OK && memcmp(snap, rec, rec_size) == 0, "dictionary record was modified");
    (void)train_bytes;

    if (failures) {
        printf("zstd_dict_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("zstd_dict_test: all tests passed\n");
    return 0;
}

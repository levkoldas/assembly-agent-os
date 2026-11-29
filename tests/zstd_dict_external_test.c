/* zstd_dict_external_test.c - helper for the reference-zstd dictionary gate.
 *
 *   emit DIR    trains the native dictionary on the corpus of
 *               tests/zstd_dict_corpus.h and writes DIR/dict, the training
 *               samples DIR/s_NNNN, the held-out records DIR/h_NNN and their
 *               native dictionary frames DIR/h_NNN.zst.
 *   verify DIR  loads DIR/refdict (built by `zstd --train`) and decodes every
 *               DIR/h_NNN.ref and DIR/h_NNN.r19 (reference `zstd -D refdict`
 *               frames) with zstd_decompress_dict, comparing to DIR/h_NNN.
 *
 * The Makefile recipe runs the reference CLI between the two steps.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "zstd_dict_corpus.h"

static unsigned char *xmalloc(size_t n) {
    unsigned char *p = calloc(1, n);
    if (!p) { fprintf(stderr, "zstd_dict_external_test: allocation failed\n"); exit(1); }
    return p;
}

static int write_file(const char *dir, const char *name, const void *p, size_t n) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(p, 1, n, f) != n || fclose(f)) {
        fprintf(stderr, "zstd_dict_external_test: cannot write %s\n", path);
        return 1;
    }
    return 0;
}

static unsigned char *read_file(const char *dir, const char *name, size_t *len) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "zstd_dict_external_test: missing %s\n", path); return NULL; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    rewind(f);
    unsigned char *p = xmalloc((size_t)n + 1);
    if (n < 0 || fread(p, 1, (size_t)n, f) != (size_t)n) {
        fclose(f);
        fprintf(stderr, "zstd_dict_external_test: cannot read %s\n", path);
        return NULL;
    }
    fclose(f);
    *len = (size_t)n;
    return p;
}

static int emit(const char *dir) {
    unsigned char *samples = xmalloc(ZT_TRAIN_COUNT * 512);
    uint32_t *sizes = (uint32_t *)xmalloc(ZT_TRAIN_COUNT * 4);
    zt_corpus(ZT_TRAIN_SEED, ZT_TRAIN_COUNT, samples, sizes);
    unsigned char *held = xmalloc(ZT_HELD_COUNT * 512);
    uint32_t *held_sizes = (uint32_t *)xmalloc(ZT_HELD_COUNT * 4);
    zt_corpus(ZT_HELD_SEED, ZT_HELD_COUNT, held, held_sizes);
    const size_t dict_cap = ZT(ZT_CONTENT_DEFAULT) + ZT(ZT_HEADER_MAX);
    unsigned char *dict = xmalloc(dict_cap), *work = xmalloc(ZT(ZT_WORK_BYTES));
    unsigned char *req = xmalloc(ZT(ZT_REQ_SIZE)), *rec = xmalloc(ZT(ZT_DICT_SIZE));
    unsigned char *cw = xmalloc(ZT(ZT_CWORK_SIZE));
    zt_put64(req, ZT_R_SAMPLES, (uint64_t)(uintptr_t)samples);
    zt_put64(req, ZT_R_SIZES, (uint64_t)(uintptr_t)sizes);
    zt_put32(req, ZT_R_COUNT, ZT_TRAIN_COUNT);
    zt_put32(req, ZT_R_DICT_ID, ZT_DICT_ID_VALUE);
    zt_put64(req, ZT_R_OUT, (uint64_t)(uintptr_t)dict);
    zt_put64(req, ZT_R_OUT_CAP, dict_cap);
    zt_put64(req, ZT_R_WORK, (uint64_t)(uintptr_t)work);
    zt_put64(req, ZT_R_WORK_CAP, ZT(ZT_WORK_BYTES));
    zt_put32(req, ZT_R_D, (uint32_t)ZT(ZT_D_DEFAULT));
    zt_put32(req, ZT_R_K, (uint32_t)ZT(ZT_K_DEFAULT));
    zt_put32(req, ZT_R_F, (uint32_t)ZT(ZT_F_DEFAULT));
    zt_put32(req, ZT_R_CONTENT_CAP, (uint32_t)ZT(ZT_CONTENT_DEFAULT));
    int e = zstd_dict_train(req);
    if (e != (int)ZT(ZT_OK)) { fprintf(stderr, "zstd_dict_external_test: train %d\n", e); return 1; }
    size_t dict_len = (size_t)zt_get64(req, ZT_R_OUT_LEN);
    if (write_file(dir, "dict", dict, dict_len)) return 1;
    e = zstd_dict_load(rec, dict, dict_len);
    if (e != (int)ZT(ZT_OK)) { fprintf(stderr, "zstd_dict_external_test: load %d\n", e); return 1; }
    char name[64];
    size_t off = 0;
    for (unsigned i = 0; i < ZT_TRAIN_COUNT; i++) {
        snprintf(name, sizeof name, "s_%04u", i);
        if (write_file(dir, name, samples + off, sizes[i])) return 1;
        off += sizes[i];
    }
    off = 0;
    unsigned char comp[1024];
    for (unsigned i = 0; i < ZT_HELD_COUNT; i++) {
        uint64_t cl = 0;
        e = zstd_compress_dict(held + off, held_sizes[i], comp, sizeof comp, &cl, cw, rec);
        if (e != (int)ZT(ZT_OK)) { fprintf(stderr, "zstd_dict_external_test: compress %d\n", e); return 1; }
        snprintf(name, sizeof name, "h_%03u", i);
        if (write_file(dir, name, held + off, held_sizes[i])) return 1;
        snprintf(name, sizeof name, "h_%03u.zst", i);
        if (write_file(dir, name, comp, cl)) return 1;
        off += held_sizes[i];
    }
    printf("zstd_dict_external_test: emitted dictionary (%zu bytes) and %u frames\n",
           dict_len, ZT_HELD_COUNT);
    return 0;
}

static int verify(const char *dir) {
    size_t dict_len = 0;
    unsigned char *dict = read_file(dir, "refdict", &dict_len);
    if (!dict) return 1;
    unsigned char *rec = xmalloc(ZT(ZT_DICT_SIZE)), *ctx = xmalloc(ZT(ZT_CTX_SIZE));
    int e = zstd_dict_load(rec, dict, dict_len);
    if (e != (int)ZT(ZT_OK)) {
        fprintf(stderr, "zstd_dict_external_test: reference dictionary load %d\n", e);
        return 1;
    }
    static const char *const kinds[] = { "ref", "r19" };
    unsigned decoded = 0;
    unsigned char out[1024];
    for (unsigned i = 0; i < ZT_HELD_COUNT; i++) {
        char name[64];
        size_t want_len = 0;
        snprintf(name, sizeof name, "h_%03u", i);
        unsigned char *want = read_file(dir, name, &want_len);
        if (!want) return 1;
        for (unsigned k = 0; k < 2; k++) {
            size_t fl = 0;
            snprintf(name, sizeof name, "h_%03u.%s", i, kinds[k]);
            unsigned char *frame = read_file(dir, name, &fl);
            if (!frame) return 1;
            uint64_t dl = 0;
            e = zstd_decompress_dict(frame, fl, out, sizeof out, &dl, ctx, rec);
            if (e != (int)ZT(ZT_OK) || dl != want_len || memcmp(out, want, want_len)) {
                fprintf(stderr, "zstd_dict_external_test: %s decode %d len %llu\n", name, e,
                        (unsigned long long)dl);
                return 1;
            }
            free(frame);
            decoded++;
        }
        free(want);
    }
    printf("zstd_dict_external_test: decoded %u reference dictionary frames\n", decoded);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "emit") == 0) return emit(argv[2]);
    if (argc == 3 && strcmp(argv[1], "verify") == 0) return verify(argv[2]);
    fprintf(stderr, "usage: zstd_dict_external_test emit|verify DIR\n");
    return 2;
}

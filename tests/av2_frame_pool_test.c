/* av2_frame_pool_test - plane buffer sharing of the AV2 frame pool
 * (lib/media/av2_dec.inc FR / FB, owner av2_headers.asm; av2_post.asm
 * bru_alias).
 *
 * Decodes an inter conformance stream once as the control, then once per
 * injection point: after OBU k the first free frame record X is aliased
 * onto a referenced frame's plane buffer by av2_post_frame's bru_inactive
 * step (bru_alias), exactly the state a bru_inactive frame leaves, and the
 * decode continues.  frame_setup must give X a free buffer when X becomes
 * CurrFrame again.  Checked: the alias itself (shared buffer, counts),
 * after every OBU the pool invariant (each FB.refs equals the records
 * naming it, FR.y/u/v equal its FB's planes), the referenced frame's
 * samples unchanged while it is held, X off the shared buffer once taken,
 * and every output frame identical to the control decode.
 *
 * Then the AVM streams with bru_inactive frames (bru_inactive_8b,
 * bru_inactive_alt_10b) are decoded unmodified: the pool invariant holds
 * after every OBU and the bitstream's own inactive frames share a buffer
 * (some FB.refs >= 2) after at least one OBU.  Their output samples are
 * checked against the AVM MD5 lists by av2-conformance-test.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_post_offsets.gen.h"

struct av2_frame {
    uint16_t *y, *u, *v;
    uint32_t stride_y, stride_uv;
    uint32_t width, height, bit_depth, subsampling_x, subsampling_y;
    uint32_t num_planes, order_hint, show_existing, matrix, range;
};
struct av2_probe {
    uint32_t seq_profile_idc, seq_level_idx, seq_tier, bit_depth;
    uint32_t chroma_format_idc, monochrome, max_width, max_height;
    uint32_t still_picture, single_picture_header_flag, max_tlayer_id, max_mlayer_id;
};
_Static_assert(sizeof(struct av2_frame) == 72, "AV2_FRAME_SIZE");
_Static_assert(sizeof(struct av2_probe) == 48, "AV2_PROBE_SIZE");

uint64_t av2_dec_work_size(uint32_t max_w, uint32_t max_h);
int av2_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h);
int av2_dec_decode(void *ctx, const uint8_t *data, uint64_t len);
int av2_dec_frame(void *ctx, struct av2_frame *out);
int av2_probe(const uint8_t *data, uint64_t len, struct av2_probe *out);
extern int av2_post_frame(void);

enum { AV2_OK = 0, AV2_ESTATE = 6, AV2_ENOFRAME = 7, MAX_OUT = 64 };

/* Call an r15-context routine with r15 = ctx. */
static uint8_t *ctx;
extern long tramp(void *fn, long a);
__asm__(".text\n"
        "tramp:\n"
        "  push %r15\n"
        "  mov ctx(%rip), %r15\n"
        "  mov %rdi, %rax\n"
        "  mov %rsi, %rdi\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");

#define I32(off) (*(int32_t *)(ctx + (off)))
#define PTR(off) (*(uint8_t **)(ctx + (off)))
#define FR_AT(i) (PTR(AV2D_pool) + (size_t)(i) * FR_SIZE)
#define FB_AT(i) (PTR(AV2D_fbs) + (size_t)(i) * FB_SIZE)
#define FIELD32(p, off) (*(int32_t *)((p) + (off)))
#define FIELDP(p, off) (*(uint8_t **)((p) + (off)))

static int fails;
#define CHECK(c, ...)                                                            \
    do {                                                                         \
        if (!(c)) {                                                              \
            fails++;                                                             \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                 \
            fprintf(stderr, __VA_ARGS__);                                        \
            fputc('\n', stderr);                                                 \
        }                                                                        \
    } while (0)

static const char *path;
static uint8_t *data;
static size_t size;
static void *work;
static uint64_t work_bytes;
static uint32_t max_w, max_h;
static int obus;

static size_t leb128(const uint8_t *p, size_t avail, uint64_t *value)
{
    uint64_t v = 0;
    for (size_t i = 0; i < 8 && i < avail; i++) {
        v |= (uint64_t)(p[i] & 0x7f) << (7 * i);
        if (!(p[i] & 0x80)) {
            *value = v;
            return i + 1;
        }
    }
    return 0;
}

/* Reads path into data / size, counts its OBUs and sizes work for its
   largest sequence. */
static void load(const char *p)
{
    path = p;
    free(data);
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        exit(1);
    }
    fseek(f, 0, SEEK_END);
    size = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    data = malloc(size);
    if (!data || fread(data, 1, size, f) != size) exit(1);
    fclose(f);
    obus = 0;
    max_w = max_h = 0;
    for (size_t off = 0; off < size; obus++) {
        uint64_t len;
        size_t n = leb128(data + off, size - off, &len);
        if (!n || len > size - off - n) {
            fprintf(stderr, "%s: malformed Annex B obu_length\n", path);
            exit(1);
        }
        struct av2_probe pr;
        if (av2_probe(data + off, n + len, &pr) == AV2_OK) {
            if (pr.max_width > max_w) max_w = pr.max_width;
            if (pr.max_height > max_h) max_h = pr.max_height;
        }
        off += n + len;
    }
    free(work);
    work = NULL;
    work_bytes = av2_dec_work_size(max_w, max_h);
    if (!work_bytes || posix_memalign(&work, 64, work_bytes)) exit(1);
}

static uint64_t fnv_plane(uint64_t h, const uint16_t *p, uint32_t stride, uint32_t w, uint32_t rows)
{
    for (uint32_t y = 0; y < rows; y++) {
        const uint16_t *r = (const uint16_t *)((const uint8_t *)p + (size_t)y * stride);
        for (uint32_t x = 0; x < w; x++) {
            h ^= r[x];
            h *= 0x100000001b3ull;
        }
    }
    return h;
}

static unsigned nout;

static int drain(uint64_t *hashes)
{
    for (;;) {
        struct av2_frame fr;
        int st = av2_dec_frame(work, &fr);
        if (st == AV2_ENOFRAME) return 0;
        if (st != AV2_OK || nout >= MAX_OUT) return 1;
        uint32_t cw = (fr.width + fr.subsampling_x) >> fr.subsampling_x;
        uint32_t ch = (fr.height + fr.subsampling_y) >> fr.subsampling_y;
        uint64_t h = fnv_plane(0xcbf29ce484222325ull, fr.y, fr.stride_y, fr.width, fr.height);
        if (fr.num_planes > 1) {
            h = fnv_plane(h, fr.u, fr.stride_uv, cw, ch);
            h = fnv_plane(h, fr.v, fr.stride_uv, cw, ch);
        }
        hashes[nout++] = h;
    }
}

/* Each FB.refs equals the number of records naming it, and every record's
   plane pointers are its buffer's. */
static void check_pool(const char *when)
{
    for (int b = 0; b < AV2_FRAME_POOL; b++) {
        uint8_t *fb = FB_AT(b);
        int n = 0;
        for (int i = 0; i < AV2_FRAME_POOL; i++) n += FIELDP(FR_AT(i), FR_fb) == fb;
        CHECK(FIELD32(fb, FB_refs) == n, "%s: FB %d refs %d, named by %d records", when, b,
              FIELD32(fb, FB_refs), n);
    }
    for (int i = 0; i < AV2_FRAME_POOL; i++) {
        uint8_t *fr = FR_AT(i), *fb = FIELDP(fr, FR_fb);
        for (int p = 0; p < 3; p++)
            CHECK(FIELDP(fr, FR_y + p * 8) == FIELDP(fb, FB_y + p * 8), "%s: FR %d plane %d not its FB's",
                  when, i, p);
    }
}

static size_t plane_bytes(int p)
{
    size_t luma = (size_t)I32(AV2D_plane_w) * (size_t)I32(AV2D_plane_h);
    return p ? luma / 2 : luma * 2;
}

/* Decodes the stream; inject >= 0 aliases after that OBU.  Returns 1 when
   the aliased record was taken as CurrFrame while the referenced frame was
   still held. */
static int run(int inject, uint64_t *hashes)
{
    memset(work, 0, work_bytes);
    if (av2_dec_init(work, work_bytes, max_w, max_h) != AV2_OK) {
        fprintf(stderr, "av2_dec_init failed\n");
        exit(1);
    }
    ctx = work;
    nout = 0;
    uint8_t *X = NULL, *ref = NULL, *shared = NULL, *snap[3] = {0};
    int taken = 0, obu = 0, alive = 0;
    for (size_t off = 0; off < size; obu++) {
        uint64_t len;
        size_t n = leb128(data + off, size - off, &len);
        if (!n || len > size - off - n) {
            fprintf(stderr, "%s: malformed Annex B obu_length\n", path);
            exit(1);
        }
        CHECK(av2_dec_decode(work, data + off, n + len) == AV2_OK, "decode OBU %d", obu);
        off += n + len;
        CHECK(!drain(hashes), "drain OBU %d", obu);
        if (inject >= 0) check_pool("after OBU");
        if (X) {
            alive = alive && FIELD32(ref, FR_refcnt) > 0;
            if (alive)
                for (int p = 0; p < 3; p++)
                    CHECK(!memcmp(FIELDP(ref, FR_y + p * 8), snap[p], plane_bytes(p)),
                          "inject %d OBU %d: referenced frame plane %d changed", inject, obu, p);
            if (FIELD32(X, FR_refcnt) > 0 && !taken) {
                CHECK(FIELDP(X, FR_fb) != shared, "inject %d: CurrFrame record still on the shared buffer", inject);
                CHECK(FIELD32(shared, FB_refs) == 1, "inject %d: shared buffer refs %d after frame_setup", inject,
                      FIELD32(shared, FB_refs));
                taken = alive;
            }
        }
        if (obu != inject) continue;
        /* alias: X = first free record, ref = a held record on another buffer */
        for (int i = 0; i < AV2_FRAME_POOL && !X; i++)
            if (FIELD32(FR_AT(i), FR_refcnt) == 0) X = FR_AT(i);
        int slot = -1;
        for (int s = 0; s < 8 && slot < 0; s++) {
            uint8_t *r = PTR(AV2D_slot + s * 8);
            if (r && X && FIELDP(r, FR_fb) != FIELDP(X, FR_fb)) slot = s;
        }
        if (!X || slot < 0) {
            X = NULL;
            continue;
        }
        ref = PTR(AV2D_slot + slot * 8);
        shared = FIELDP(ref, FR_fb);
        uint8_t *own = FIELDP(X, FR_fb);
        int shared_refs = FIELD32(shared, FB_refs);
        uint8_t *save_cur = PTR(AV2D_cur);
        int32_t save_bru = I32(AV2D_bru_inactive), save_ref = I32(AV2D_bru_ref);
        int32_t save_idx = I32(AV2D_ref_frame_idx), save_tip = I32(AV2D_TipFrameMode);
        PTR(AV2D_cur) = X;
        I32(AV2D_bru_inactive) = 1;
        I32(AV2D_bru_ref) = 0;
        I32(AV2D_ref_frame_idx) = slot;
        if (save_tip == TIP_FRAME_AS_OUTPUT) I32(AV2D_TipFrameMode) = 0;
        int st = (int)tramp((void *)av2_post_frame, 0);
        PTR(AV2D_cur) = save_cur;
        I32(AV2D_bru_inactive) = save_bru;
        I32(AV2D_bru_ref) = save_ref;
        I32(AV2D_ref_frame_idx) = save_idx;
        I32(AV2D_TipFrameMode) = save_tip;
        CHECK(st == 0, "inject %d: bru_alias status %d", inject, st);
        CHECK(FIELDP(X, FR_fb) == shared && FIELD32(shared, FB_refs) == shared_refs + 1 &&
                  FIELD32(own, FB_refs) == 0,
              "inject %d: alias counts", inject);
        for (int p = 0; p < 3; p++) {
            CHECK(FIELDP(X, FR_y + p * 8) == FIELDP(ref, FR_y + p * 8), "inject %d: plane %d not aliased", inject,
                  p);
            snap[p] = malloc(plane_bytes(p));
            memcpy(snap[p], FIELDP(ref, FR_y + p * 8), plane_bytes(p));
        }
        alive = 1;
        check_pool("after alias");
    }
    CHECK(av2_dec_decode(work, NULL, 0) == AV2_OK, "flush");
    CHECK(!drain(hashes), "final drain");
    for (int p = 0; p < 3; p++) free(snap[p]);
    return taken;
}

/* Decodes the loaded stream unmodified, checking the pool invariant after
   every OBU.  Returns the number of OBUs after which a plane buffer was
   shared by two or more frame records. */
static int shared_after_obus(void)
{
    memset(work, 0, work_bytes);
    if (av2_dec_init(work, work_bytes, max_w, max_h) != AV2_OK) {
        fprintf(stderr, "av2_dec_init failed\n");
        exit(1);
    }
    ctx = work;
    nout = 0;
    uint64_t hashes[MAX_OUT];
    int shared = 0, obu = 0;
    for (size_t off = 0; off < size; obu++) {
        uint64_t len = 0;
        size_t n = leb128(data + off, size - off, &len);
        CHECK(av2_dec_decode(work, data + off, n + len) == AV2_OK, "%s: decode OBU %d", path, obu);
        off += n + len;
        CHECK(!drain(hashes), "%s: drain OBU %d", path, obu);
        check_pool(path);
        int s = 0;
        for (int b = 0; b < AV2_FRAME_POOL; b++) s |= FIELD32(FB_AT(b), FB_refs) >= 2;
        shared += s;
    }
    CHECK(av2_dec_decode(work, NULL, 0) == AV2_OK, "%s: flush", path);
    CHECK(!drain(hashes), "%s: final drain", path);
    return shared;
}

int main(void)
{
    load("assets/spec/av2-conformance/inter_176x144_10b.obu");
    uint64_t control[MAX_OUT], got[MAX_OUT];
    run(-1, control);
    unsigned ncontrol = nout;
    CHECK(ncontrol > 2, "control decode output %u frames", ncontrol);
    int exercised = 0;
    for (int k = 0; k < obus; k++) {
        exercised += run(k, got);
        CHECK(nout == ncontrol && !memcmp(got, control, ncontrol * sizeof got[0]),
              "inject %d: output differs from the control decode", k);
    }
    CHECK(exercised > 0, "no injection point reused the aliased record while its reference was held");
    static const char *const bru_streams[] = {
        "assets/spec/av2-conformance/bru_inactive_8b.obu",
        "assets/spec/av2-conformance/bru_inactive_alt_10b.obu",
    };
    for (size_t i = 0; i < sizeof bru_streams / sizeof bru_streams[0]; i++) {
        load(bru_streams[i]);
        int shared = shared_after_obus();
        CHECK(shared > 0, "%s: no bru_inactive frame shared a plane buffer", path);
        printf("%s: a plane buffer shared after %d of %d OBUs\n", path, shared, obus);
    }
    if (fails) {
        fprintf(stderr, "av2_frame_pool_test: %d failures\n", fails);
        return 1;
    }
    printf("av2_frame_pool_test: ok (%d injection points reassigned a shared buffer)\n", exercised);
    return 0;
}

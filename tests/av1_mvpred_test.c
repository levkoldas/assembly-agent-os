/* av1_mvpred_test.c - known-answer tests for lib/media/av1_mvpred.asm.
 *
 * Every expected value below is derived by hand from the AV1 specification
 * (v1.0.0 with errata) sections 7.9, 7.10.2-7.10.4 and 7.19; the derivation
 * of each case is given in its comment.  Context offsets and enum values
 * come from tests/av1_mvpred_layout.asm, which assembles av1_dec.inc and
 * exports them as data (no hand-copied offsets).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LAYS(X) \
    X(AV1D_SIZE) X(MI_SIZE_BYTES) X(FR_SIZE) X(AV1_MF_ENTRY) \
    X(MI_size) X(MI_y_mode) X(MI_is_inter) X(MI_ref0) X(MI_ref1) X(MI_mv0) X(MI_mv1) \
    X(FR_mf) X(FR_mi_cols) X(FR_mi_rows) X(FR_frame_type) X(FR_saved_order_hints) \
    X(mi_stride) X(slot) X(cur) X(enable_order_hint) X(OrderHintBits) X(FrameIsIntra) \
    X(force_integer_mv) X(OrderHint) X(allow_high_precision_mv) X(use_ref_frame_mvs) \
    X(ref_frame_idx) X(OrderHints) X(RefFrameSignBias) X(MiCols) X(MiRows) X(GmType) \
    X(gm_params) X(MiRowStart) X(MiRowEnd) X(MiColStart) X(MiColEnd) X(MiRow) X(MiCol) \
    X(MiSize) X(AvailU) X(AvailL) X(RefFrame) X(Mv) X(NumMvFound) X(NewMvCount) \
    X(RefStackMv) X(WeightStack) X(GlobalMvs) X(NewMvContext) X(RefMvContext) \
    X(ZeroMvContext) X(DrlCtxStack) X(NumSamples) X(NumSamplesScanned) X(CandList) \
    X(mi) X(mi_gen) X(mi_stamp) X(MotionFieldMvs) X(mf_stride) X(mf_rows_alloc) X(mf_ref_to_dst) X(AV1_MF_PROJ) \
    X(BLOCK_8X8) X(BLOCK_16X16) X(NEARESTMV) X(NEARMV) X(NEWMV) X(NEAREST_NEARESTMV) \
    X(NEW_NEARESTMV) X(GLOBAL_GLOBALMV) X(KEY_FRAME) X(INTER_FRAME) X(ROTZOOM) X(TRANSLATION)
#define DECL(n) extern const uint32_t lay_##n;
LAYS(DECL)

extern int mvp_call(void *ctx, void *fn, int arg);
extern int mvp_call2(void *ctx, void *fn, int a, int b);
extern void av1_find_mv_stack(void);
extern void av1_has_overlappable_candidates(void);
extern void av1_find_warp_samples(void);
extern void av1_motion_field_estimation(void);
extern void av1_motion_field_storage(void);

enum { MIS = 48, MIROWS = 48, W8 = 8, H8 = 8, NONE_REF = -1 };

static uint8_t *ctx;
static uint8_t *mi;
static uint8_t mi_gen[MIS * MIROWS]; /* MI write stamps (av1_dec.inc MI contract) */
static int failures;

#define I32(off) (*(int32_t *)(ctx + (off)))
#define I16(off) (*(int16_t *)(ctx + (off)))
#define PTR(off) (*(void **)(ctx + (off)))

/* Spec 7.12.? get_relative_dist (section 5.9.x helper), test-local
 * definition of the codec_video.asm entry point the module calls. */
int av1_get_relative_dist(int a, int b)
{
    if (!I32(lay_enable_order_hint))
        return 0;
    int bits = I32(lay_OrderHintBits);
    int diff = a - b;
    int m = 1 << (bits - 1);
    return (diff & (m - 1)) - (diff & m);
}

static void check(const char *what, long got, long want)
{
    if (got != want) {
        printf("FAIL %s: got %ld want %ld\n", what, got, want);
        failures++;
    }
}

static uint8_t *mi_at(int r, int c)
{
    return mi + ((size_t)r * MIS + c) * lay_MI_SIZE_BYTES;
}

static void set_block(int r, int c, int w4, int h4, int size, int mode, int inter,
                      int ref0, int ref1, int r0, int c0, int r1, int c1)
{
    for (int y = r; y < r + h4; y++)
        for (int x = c; x < c + w4; x++) {
            uint8_t *m = mi_at(y, x);
            mi_gen[y * MIS + x] = 1;    /* written for this frame */
            m[lay_MI_size] = (uint8_t)size;
            m[lay_MI_y_mode] = (uint8_t)mode;
            m[lay_MI_is_inter] = (uint8_t)inter;
            m[lay_MI_ref0] = (uint8_t)(int8_t)ref0;
            m[lay_MI_ref1] = (uint8_t)(int8_t)ref1;
            int16_t mv[4] = { (int16_t)r0, (int16_t)c0, (int16_t)r1, (int16_t)c1 };
            memcpy(m + lay_MI_mv0, mv, 4);
            memcpy(m + lay_MI_mv1, mv + 2, 4);
        }
}

/* AV1_MF_PROJ records: refOffset 0 = nothing projected (every
 * MotionFieldMvs[dst] plane -1 << 15). */
static void fill_mf_invalid(void)
{
    memset(PTR(lay_MotionFieldMvs), 0, (size_t)H8 * W8 * lay_AV1_MF_PROJ);
}

/* MotionFieldMvs[ref][y8][x8] = (row, col): a record with refOffset 1 and
 * mf_ref_to_dst[ref] = 1, whose get_mv_projection (Div_Mult[1] = 2^14) is
 * the identity. */
static void set_mf(int ref, int y8, int x8, int row, int col)
{
    uint8_t *e = (uint8_t *)PTR(lay_MotionFieldMvs) + ((size_t)y8 * W8 + x8) * lay_AV1_MF_PROJ;
    int16_t v[2] = { (int16_t)row, (int16_t)col };
    int32_t one = 1;
    memcpy(e, v, 4);
    memcpy(e + 4, &one, 4);
    I32(lay_mf_ref_to_dst + ref * 4) = 1;
}

/* Common frame: 16x16 MI, one tile, block at (4, 4).  Decoded area: rows
 * 0..3 (all columns) and rows 4..7 columns 0..3 are intra 8x8 blocks; the
 * rest is unwritten (ref0 = NONE). */
static void reset_frame(int size, int w4, int h4)
{
    memset(ctx, 0, lay_AV1D_SIZE);
    memset(mi, 0, (size_t)MIS * MIROWS * lay_MI_SIZE_BYTES);
    PTR(lay_mi) = mi;
    memset(mi_gen, 0, sizeof mi_gen);
    PTR(lay_mi_gen) = mi_gen;
    I32(lay_mi_stamp) = 1;
    I32(lay_mi_stride) = MIS;
    I32(lay_MiRows) = 16;
    I32(lay_MiCols) = 16;
    I32(lay_MiRowStart) = 0;
    I32(lay_MiRowEnd) = 16;
    I32(lay_MiColStart) = 0;
    I32(lay_MiColEnd) = 16;
    I32(lay_MiRow) = 4;
    I32(lay_MiCol) = 4;
    I32(lay_MiSize) = size;
    (void)w4;
    (void)h4;
    I32(lay_allow_high_precision_mv) = 1;
    I32(lay_enable_order_hint) = 1;
    I32(lay_OrderHintBits) = 7;
    for (int r = 0; r < MIROWS; r++)
        for (int c = 0; c < MIS; c++)
            mi_at(r, c)[lay_MI_ref0] = (uint8_t)(int8_t)NONE_REF;
    for (int r = 0; r < 4; r += 2)
        for (int c = 0; c < 16; c += 2)
            set_block(r, c, 2, 2, lay_BLOCK_8X8, 0, 0, 0, NONE_REF, 0, 0, 0, 0);
    for (int r = 4; r < 8; r += 2)
        for (int c = 0; c < 4; c += 2)
            set_block(r, c, 2, 2, lay_BLOCK_8X8, 0, 0, 0, NONE_REF, 0, 0, 0, 0);
    PTR(lay_MotionFieldMvs) = calloc((size_t)H8 * W8, lay_AV1_MF_PROJ);
    I32(lay_mf_stride) = W8;
    I32(lay_mf_rows_alloc) = H8;
    fill_mf_invalid();
}

static void free_frame(void)
{
    free(PTR(lay_MotionFieldMvs));
}

static void set_refs(int r0, int r1)
{
    I32(lay_RefFrame) = r0;
    I32(lay_RefFrame + 4) = r1;
}

static void check_stack(const char *name, int idx, int list, int row, int col)
{
    char buf[96];
    snprintf(buf, sizeof buf, "%s RefStackMv[%d][%d].row", name, idx, list);
    check(buf, I16(lay_RefStackMv + idx * 8 + list * 4), row);
    snprintf(buf, sizeof buf, "%s RefStackMv[%d][%d].col", name, idx, list);
    check(buf, I16(lay_RefStackMv + idx * 8 + list * 4 + 2), col);
}

static void check_out(const char *name, int n, int newc, int nmc, int rmc, int zmc)
{
    char buf[96];
    snprintf(buf, sizeof buf, "%s NumMvFound", name);
    check(buf, I32(lay_NumMvFound), n);
    snprintf(buf, sizeof buf, "%s NewMvCount", name);
    check(buf, I32(lay_NewMvCount), newc);
    snprintf(buf, sizeof buf, "%s NewMvContext", name);
    check(buf, I32(lay_NewMvContext), nmc);
    snprintf(buf, sizeof buf, "%s RefMvContext", name);
    check(buf, I32(lay_RefMvContext), rmc);
    snprintf(buf, sizeof buf, "%s ZeroMvContext", name);
    check(buf, I32(lay_ZeroMvContext), zmc);
}

static void check_w(const char *name, int idx, int w, int drl)
{
    char buf[96];
    snprintf(buf, sizeof buf, "%s WeightStack[%d]", name, idx);
    check(buf, I32(lay_WeightStack + idx * 4), w);
    snprintf(buf, sizeof buf, "%s DrlCtxStack[%d]", name, idx);
    check(buf, I32(lay_DrlCtxStack + idx * 4), drl);
}

/* Case A, single reference LAST, 8x8 at (4,4), high precision.
 * scan_row(-1): (3,4) above block LAST (4,8) NEARESTMV, len 2, weight 4 ->
 *   stack[0] = (4,8) w4.  scan_col(-1): (4,3) left LAST (-4,12) NEWMV ->
 *   NewMvCount 1, stack[1] w4.  scan_point(-1,2): (3,6) written LAST (4,8)
 *   -> w0 = 8, foundAbove.  CloseMatches 2, numNearest 2, numNew 1 ->
 *   weights 648, 644.  Remaining scans hit intra blocks or leave the tile.
 *   Sort keeps the order; Drl: 648/644 both >= 640 -> 0, last 0.
 *   CloseMatches 2 -> NewMvContext 5 - 1 = 4, RefMvContext 5. */
static void case_single(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, NONE_REF);
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, lay_NEARESTMV, 1, 1, NONE_REF, 4, 8, 0, 0);
    set_block(4, 2, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 1, NONE_REF, -4, 12, 0, 0);
    set_block(2, 6, 2, 2, lay_BLOCK_8X8, lay_NEARMV, 1, 1, NONE_REF, 4, 8, 0, 0);
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_out("single", 2, 1, 4, 5, 0);
    check_stack("single", 0, 0, 4, 8);
    check_stack("single", 1, 0, -4, 12);
    check_w("single", 0, 648, 0);
    check_w("single", 1, 644, 0);
    check("single GlobalMvs[0]", I32(lay_GlobalMvs), 0);
    free_frame();
}

/* Case B, single LAST with no matching neighbour -> extra search.
 * Above (3,4) GOLDEN (5,-7), sign bias GOLDEN 1 vs LAST 0 -> (-5,7);
 * left (4,3) LAST2 (3,6) same bias -> (3,6).  Extra-search mvs are not
 * lowered (allow_high_precision_mv 0 has no effect here).  Weights 2, 2;
 * Drl [2, 0]; CloseMatches = TotalMatches = 0 -> contexts 0, 0. */
static void case_extra_single(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    I32(lay_allow_high_precision_mv) = 0;
    set_refs(1, NONE_REF);
    I32(lay_RefFrameSignBias + 4 * 4) = 1;
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 4, NONE_REF, 5, -7, 0, 0);
    set_block(4, 2, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 2, NONE_REF, 3, 6, 0, 0);
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_out("extra1", 2, 0, 0, 0, 0);
    check_stack("extra1", 0, 0, -5, 7);
    check_stack("extra1", 1, 0, 3, 6);
    check_w("extra1", 0, 2, 2);
    check_w("extra1", 1, 2, 0);
    free_frame();
}

/* Case B2, single LAST, no neighbours at all (only intra) -> NumMvFound 0
 * and RefStackMv[0..1][0] = GlobalMvs[0] (TRANSLATION LAST: gm[0] = 40000,
 * gm[1] = -20000 -> (40000 >> 13, -20000 >> 13) = (4, -3), lowered with
 * allow_high_precision_mv 0: -3 -> -2). */
static void case_global_fill(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    I32(lay_allow_high_precision_mv) = 0;
    set_refs(1, NONE_REF);
    I32(lay_GmType + 4) = lay_TRANSLATION;
    I32(lay_gm_params + 24 + 0) = 40000;
    I32(lay_gm_params + 24 + 4) = -20000;
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_out("gfill", 0, 0, 0, 0, 0);
    check("gfill GlobalMvs row", I16(lay_GlobalMvs), 4);
    check("gfill GlobalMvs col", I16(lay_GlobalMvs + 2), -2);
    check_stack("gfill", 0, 0, 4, -2);
    check_stack("gfill", 1, 0, 4, -2);
    free_frame();
}

/* Case C, compound {LAST, BWDREF}, global motion, low precision.
 * GlobalMvs[0]: LAST ROTZOOM gm = {100000, -50000, 65600, 32, -32, 65600};
 *   x = y = 4*4 + 4 - 1 = 19; xc = 64*19 + 32*19 + 100000 = 101824,
 *   yc = -32*19 + 64*19 - 50000 = -49392; low precision:
 *   Round2Signed(-49392, 14) * 2 = -6, Round2Signed(101824, 14) * 2 = 12.
 * GlobalMvs[1]: BWDREF TRANSLATION gm[0..1] = {40000, -20000} -> (4, -3),
 *   lowered -> (4, -2).
 * Above (3,4) GLOBAL_GLOBALMV {LAST,BWD} mvs (7,7),(9,9): list0 -> global
 *   (-6,12) (ROTZOOM > TRANSLATION), list1 stays (9,9) lowered (8,8); w4.
 * Left (4,3) NEW_NEARESTMV (3,-5),(10,2) lowered (2,-4),(10,2), w4,
 *   NewMvCount 1.  Top-right unwritten.  Nearest weights 644, 644.
 * Top-left (3,3) NEAREST_NEARESTMV (3,-5),(11,2) lowers to the left pair
 *   -> w1 = 648.  Sort swaps: [0] = left pair 648, [1] = above pair 644.
 * Drl [0, 0]; CloseMatches 2, numNew 1 -> NewMvContext 4, RefMvContext 5. */
static void case_compound(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    I32(lay_allow_high_precision_mv) = 0;
    set_refs(1, 5);
    I32(lay_GmType + 4) = lay_ROTZOOM;
    int32_t g1[6] = { 100000, -50000, 65600, 32, -32, 65600 };
    memcpy(ctx + lay_gm_params + 24, g1, sizeof g1);
    I32(lay_GmType + 5 * 4) = lay_TRANSLATION;
    I32(lay_gm_params + 5 * 24 + 0) = 40000;
    I32(lay_gm_params + 5 * 24 + 4) = -20000;
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, lay_GLOBAL_GLOBALMV, 1, 1, 5, 7, 7, 9, 9);
    set_block(4, 2, 2, 2, lay_BLOCK_8X8, lay_NEW_NEARESTMV, 1, 1, 5, 3, -5, 10, 2);
    set_block(2, 2, 2, 2, lay_BLOCK_8X8, lay_NEAREST_NEARESTMV, 1, 1, 5, 3, -5, 11, 2);
    for (int r = 2; r < 4; r++)
        for (int c = 6; c < 8; c++)
            mi_gen[r * MIS + c] = 0;    /* top-right not written this frame */
    mvp_call(ctx, av1_find_mv_stack, 1);
    check("comp GlobalMvs[0].row", I16(lay_GlobalMvs), -6);
    check("comp GlobalMvs[0].col", I16(lay_GlobalMvs + 2), 12);
    check("comp GlobalMvs[1].row", I16(lay_GlobalMvs + 4), 4);
    check("comp GlobalMvs[1].col", I16(lay_GlobalMvs + 6), -2);
    check_out("comp", 2, 1, 4, 5, 0);
    check_stack("comp", 0, 0, 2, -4);
    check_stack("comp", 0, 1, 10, 2);
    check_stack("comp", 1, 0, -6, 12);
    check_stack("comp", 1, 1, 8, 8);
    check_w("comp", 0, 648, 0);
    check_w("comp", 1, 644, 0);
    free_frame();
}

/* Case E, compound {LAST, BWDREF} extra search (sign bias BWDREF 1).
 * Above (3,4) single LAST2 (6,-10): list0 diff, same bias -> (6,-10);
 *   list1 diff, bias differs -> (-6,10).
 * Left (4,3) single BWDREF (4,4): list0 diff, bias differs -> (-4,-4);
 *   list1 id -> (4,4).
 * combined[0] = {(6,-10), (4,4)}, combined[1] = {(-4,-4), (-6,10)};
 * NumMvFound 0 -> both appended with weight 2.  Drl [2, 0]; contexts 0. */
static void case_extra_compound(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, 5);
    I32(lay_RefFrameSignBias + 5 * 4) = 1;
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 2, NONE_REF, 6, -10, 0, 0);
    set_block(4, 2, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 5, NONE_REF, 4, 4, 0, 0);
    mvp_call(ctx, av1_find_mv_stack, 1);
    check_out("extra2", 2, 0, 0, 0, 0);
    check_stack("extra2", 0, 0, 6, -10);
    check_stack("extra2", 0, 1, 4, 4);
    check_stack("extra2", 1, 0, -4, -4);
    check_stack("extra2", 1, 1, -6, 10);
    check_w("extra2", 0, 2, 2);
    check_w("extra2", 1, 2, 0);
    free_frame();
}

/* Case D, temporal candidates, single LAST, no inter neighbours.
 * (0,0): mvRow = mvCol = 5 -> MotionFieldMvs[1][2][2] = (20,-36): far from
 *   GlobalMvs[0] = 0 -> ZeroMvContext 1; stack[0] w2.
 * Extension (bh4,-2) = (2,-2): mv pos (7,3) -> [3][1] = (20,-36) -> w0 = 4.
 * (bh4,bw4) = (2,2): (7,7) -> [3][3] = (-8,600) -> stack[1] w2, col later
 *   clamped to mbToRightEdge + border = (16-2-4)*32 + 128 + 64 = 512.
 * (0,2): (5,7) -> [2][3] invalid.
 * Drl: 4 < 640 -> 2, last 0.  Contexts 0, 0. */
static void case_temporal(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, NONE_REF);
    I32(lay_use_ref_frame_mvs) = 1;
    set_mf(1, 2, 2, 20, -36);
    set_mf(1, 3, 1, 20, -36);
    set_mf(1, 3, 3, -8, 600);
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_out("tpl", 2, 0, 0, 0, 1);
    check_stack("tpl", 0, 0, 20, -36);
    check_stack("tpl", 1, 0, -8, 512);
    check_w("tpl", 0, 4, 2);
    check_w("tpl", 1, 2, 0);
    free_frame();

    /* D2: [2][2] = (10,-15) is within 16 of the global mv -> ZeroMvContext
     * 0; three distinct candidates of weight 2 stay in scan order. */
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, NONE_REF);
    I32(lay_use_ref_frame_mvs) = 1;
    set_mf(1, 2, 2, 10, -15);
    set_mf(1, 3, 1, 20, -36);
    set_mf(1, 3, 3, -8, 4);
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_out("tpl2", 3, 0, 0, 0, 0);
    check_stack("tpl2", 0, 0, 10, -15);
    check_stack("tpl2", 1, 0, 20, -36);
    check_stack("tpl2", 2, 0, -8, 4);
    check_w("tpl2", 0, 2, 2);
    check_w("tpl2", 1, 2, 2);
    check_w("tpl2", 2, 2, 0);
    free_frame();

    /* D3: force_integer_mv: (20,-36) -> ((20+3)>>3)<<3 = 16,
     * -(((36+3)>>3)<<3) = -32. */
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, NONE_REF);
    I32(lay_use_ref_frame_mvs) = 1;
    I32(lay_allow_high_precision_mv) = 0;
    I32(lay_force_integer_mv) = 1;
    set_mf(1, 2, 2, 20, -36);
    mvp_call(ctx, av1_find_mv_stack, 0);
    check_stack("tpl3", 0, 0, 16, -32);
    check("tpl3 ZeroMvContext", I32(lay_ZeroMvContext), 1);
    free_frame();
}

/* has_overlappable_candidates and find_warp_samples, LAST, Mv[0] = (4,8).
 * Above (2..3,4..5) LAST (6,10); left (4..5,2..3) LAST (40,8);
 * top-left (2..3,2..3) compound {LAST, LAST2}; top-right (2..3,6..7) LAST
 * (2,6).
 * Warp: above: srcW 2 >= w4, colOffset 0 -> add_sample(-1,0): cand block
 *   (2,4), midY 11, midX 19, diff 2+2 <= 16 -> [88,152,94,162].
 * Left: add_sample(0,-1): (4,2), diff 36 > 16, scanned 2 -> dropped.
 * Top-left: ref1 != NONE -> ignored.  Top-right add_sample(-1,2): (2,6)
 *   midY 11, midX 27, diff 4 -> [88,216,90,222].
 * NumSamples 2, NumSamplesScanned 3. */
static void case_warp(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    set_refs(1, NONE_REF);
    I16(lay_Mv) = 4;
    I16(lay_Mv + 2) = 8;
    I32(lay_AvailU) = 1;
    I32(lay_AvailL) = 1;
    check("overlap intra-only", mvp_call(ctx, av1_has_overlappable_candidates, 0), 0);
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 1, NONE_REF, 6, 10, 0, 0);
    set_block(4, 2, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 1, NONE_REF, 40, 8, 0, 0);
    set_block(2, 2, 2, 2, lay_BLOCK_8X8, lay_NEAREST_NEARESTMV, 1, 1, 2, 1, 1, 1, 1);
    set_block(2, 6, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 1, NONE_REF, 2, 6, 0, 0);
    check("overlap above", mvp_call(ctx, av1_has_overlappable_candidates, 0), 1);
    mvp_call(ctx, av1_find_warp_samples, 0);
    check("warp NumSamples", I32(lay_NumSamples), 2);
    check("warp NumSamplesScanned", I32(lay_NumSamplesScanned), 3);
    static const int want[2][4] = { { 88, 152, 94, 162 }, { 88, 216, 90, 222 } };
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 4; j++) {
            char buf[64];
            snprintf(buf, sizeof buf, "warp CandList[%d][%d]", i, j);
            check(buf, I32(lay_CandList + (i * 4 + j) * 4), want[i][j]);
        }
    /* Only the left neighbour inter: AvailU 0 -> found through the left. */
    set_block(2, 4, 2, 2, lay_BLOCK_8X8, 0, 0, 0, NONE_REF, 0, 0, 0, 0);
    I32(lay_AvailU) = 0;
    check("overlap left", mvp_call(ctx, av1_has_overlappable_candidates, 0), 1);
    I32(lay_AvailL) = 0;
    check("overlap none avail", mvp_call(ctx, av1_has_overlappable_candidates, 0), 0);
    free_frame();
}

/* get_mv_projection (7.9.3) of one component. */
static int mv_projection(int mv, int numerator, int denominator)
{
    static const int div_mult[32] = { 0,    16384, 8192, 5461, 4096, 3276, 2730, 2340,
                                      2048, 1820,  1638, 1489, 1365, 1260, 1170, 1092,
                                      1024, 963,   910,  862,  819,  780,  744,  712,
                                      682,  655,   630,  606,  585,  564,  546,  528 };
    int d = denominator < 31 ? denominator : 31;
    int nn = numerator > 31 ? 31 : numerator < -31 ? -31 : numerator;
    long long p = (long long)mv * nn * div_mult[d];
    long long r = p >= 0 ? (p + 8192) >> 14 : -((-p + 8192) >> 14);
    return (int)(r < -16383 ? -16383 : r > 16383 ? 16383 : r);
}

/* Motion field estimation (7.9).  OrderHint 8; OrderHints LAST..ALTREF =
 * 7, 6, 5, 4, 10, 12, 16; ref_frame_idx[i] = i.
 * LAST: SavedOrderHints[ALTREF] = 4 == OrderHints[GOLDEN] -> not projected
 *   (its entry at (6,6) must not appear).
 * BWDREF (inter): entry (y8 2, x8 1) srcRef LAST with saved hint 4, mv
 *   (-480, 960): refToCur 2, refOffset 6, projMv (-160, 320) -> PosY8 =
 *   2 - 2 = 0, PosX8 = 1 + 5 = 6.  Per dst (numerators 1,2,3,4,-2,-4,-8,
 *   Div_Mult[6] = 2730): (-80,160) (-160,320) (-240,480) (-320,640)
 *   (160,-320) (320,-640) (640,-1280).  Entry (4,4) srcRef ALTREF2 with
 *   saved hint 12: refOffset -2 -> skipped.  refStamp 1 -> 0.
 * ALTREF2 is a KEY_FRAME -> 0.  ALTREF MiRows 8 != 16 -> 0.
 * refStamp 0 -> LAST2 (dstSign -1): entry (5,2) srcRef GOLDEN saved hint 2,
 *   mv (512,-512): refToCur -2, numerator 2, refOffset 4, projMv
 *   (256,-256) -> PosY8 = 5 - 4 = 1, PosX8 = 2 + 4 = 6; per dst
 *   (128n, -128n) for n = 1,2,3,4,-2,-4,-8. */
static void case_mfe(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    I32(lay_OrderHint) = 8;
    static const int hints[8] = { 0, 7, 6, 5, 4, 10, 12, 16 };
    for (int i = 1; i < 8; i++)
        I32(lay_OrderHints + i * 4) = hints[i];
    uint8_t *fr[7];
    for (int i = 0; i < 7; i++) {
        I32(lay_ref_frame_idx + i * 4) = i;
        fr[i] = calloc(1, lay_FR_SIZE);
        uint8_t *mfb = calloc(W8 * H8, lay_AV1_MF_ENTRY);
        for (int e = 0; e < W8 * H8; e++)
            mfb[e * lay_AV1_MF_ENTRY + 4] = (uint8_t)(int8_t)NONE_REF;
        *(void **)(fr[i] + lay_FR_mf) = mfb;
        *(int32_t *)(fr[i] + lay_FR_mi_rows) = 16;
        *(int32_t *)(fr[i] + lay_FR_mi_cols) = 16;
        *(int32_t *)(fr[i] + lay_FR_frame_type) = lay_INTER_FRAME;
        *(void **)(ctx + lay_slot + i * 8) = fr[i];
    }
#define SOH(f, r, v) (*(int32_t *)(fr[f] + lay_FR_saved_order_hints + (r) * 4) = (v))
#define MFE(f, y, x, ref, row, col) do { \
        uint8_t *e_ = *(uint8_t **)(fr[f] + lay_FR_mf) + ((y) * W8 + (x)) * lay_AV1_MF_ENTRY; \
        int16_t v_[2] = { (int16_t)(row), (int16_t)(col) }; \
        memcpy(e_, v_, 4); e_[4] = (uint8_t)(int8_t)(ref); } while (0)
    SOH(0, 7, 4);
    SOH(0, 1, 3);
    MFE(0, 6, 6, 1, 0, 0);
    SOH(4, 1, 4);
    SOH(4, 6, 12);
    MFE(4, 2, 1, 1, -480, 960);
    MFE(4, 4, 4, 6, 64, 64);
    *(int32_t *)(fr[5] + lay_FR_frame_type) = lay_KEY_FRAME;
    SOH(5, 1, 8);
    MFE(5, 7, 7, 1, 0, 0);
    *(int32_t *)(fr[6] + lay_FR_mi_rows) = 8;
    SOH(1, 4, 2);
    MFE(1, 5, 2, 4, 512, -512);
    check("mfe status", mvp_call(ctx, av1_motion_field_estimation, 0), 0);
    static const int bwd[8][2] = { { 0, 0 }, { -80, 160 }, { -160, 320 }, { -240, 480 },
                                   { -320, 640 }, { 160, -320 }, { 320, -640 }, { 640, -1280 } };
    static const int n[8] = { 0, 1, 2, 3, 4, -2, -4, -8 };
    const uint8_t *mf = PTR(lay_MotionFieldMvs);
    for (int ref = 1; ref < 8; ref++) {
        char buf[64];
        snprintf(buf, sizeof buf, "mfe refToDst[%d]", ref);
        check(buf, I32(lay_mf_ref_to_dst + ref * 4), n[ref]);
    }
    /* MotionFieldMvs[ref][y][x] = get_mv_projection(record mv,
     * refToDst[ref], refOffset) of the record (7.9.3 transcribed here). */
    for (int ref = 1; ref < 8; ref++)
        for (int y = 0; y < H8; y++)
            for (int x = 0; x < W8; x++) {
                int wr = -32768, wc = -32768, gr = -32768, gc = -32768;
                if (y == 0 && x == 6) {
                    wr = bwd[ref][0];
                    wc = bwd[ref][1];
                } else if (y == 1 && x == 6) {
                    wr = 128 * n[ref];
                    wc = -128 * n[ref];
                }
                const uint8_t *e = mf + ((size_t)y * W8 + x) * lay_AV1_MF_PROJ;
                int16_t v[2];
                int32_t off;
                memcpy(v, e, 4);
                memcpy(&off, e + 4, 4);
                if (off) {
                    gr = mv_projection(v[0], I32(lay_mf_ref_to_dst + ref * 4), off);
                    gc = mv_projection(v[1], I32(lay_mf_ref_to_dst + ref * 4), off);
                }
                char buf[64];
                snprintf(buf, sizeof buf, "mfe [%d][%d][%d].row", ref, y, x);
                check(buf, gr, wr);
                snprintf(buf, sizeof buf, "mfe [%d][%d][%d].col", ref, y, x);
                check(buf, gc, wc);
            }
    /* Missing reference slot -> AV1_ESTATE (6). */
    *(void **)(ctx + lay_slot + 3 * 8) = NULL;
    check("mfe missing slot", mvp_call(ctx, av1_motion_field_estimation, 0), 6);
    for (int i = 0; i < 7; i++) {
        free(*(void **)(fr[i] + lay_FR_mf));
        free(fr[i]);
    }
    free_frame();
}

/* Motion field storage (7.19), OrderHint 8, OrderHints LAST=7, LAST2=6,
 * LAST3=5, BWDREF=10.
 * MI (1,1) {LAST (10,20), BWD (30,40)}: LAST dist -1 < 0, BWD dist 2 ->
 *   entry[0][0] = LAST (10,20).
 * MI (1,3) {BWD (7,7), LAST (-4096,0)}: |-4096| > REFMVS_LIMIT -> NONE, 0.
 * MI (3,1) {LAST2 (1,2), LAST3 (-3,-4)}: both qualify, list 1 last ->
 *   LAST3 (-3,-4).
 * Everything else intra or unwritten -> NONE, (0,0). */
static void case_storage(void)
{
    reset_frame(lay_BLOCK_8X8, 2, 2);
    I32(lay_OrderHint) = 8;
    static const int hints[8] = { 0, 7, 6, 5, 4, 10, 12, 16 };
    for (int i = 1; i < 8; i++)
        I32(lay_OrderHints + i * 4) = hints[i];
    uint8_t *fr = calloc(1, lay_FR_SIZE);
    uint8_t *mfb = malloc(W8 * H8 * lay_AV1_MF_ENTRY);
    memset(mfb, 0x5a, W8 * H8 * lay_AV1_MF_ENTRY);
    *(void **)(fr + lay_FR_mf) = mfb;
    PTR(lay_cur) = fr;
    set_block(0, 0, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 1, 5, 10, 20, 30, 40);
    set_block(0, 2, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 5, 1, 7, 7, -4096, 0);
    set_block(2, 0, 2, 2, lay_BLOCK_8X8, lay_NEWMV, 1, 2, 3, 1, 2, -3, -4);
    /* two row ranges (concurrent bands) compose the whole storage */
    mvp_call2(ctx, av1_motion_field_storage, 0, 1);
    mvp_call2(ctx, av1_motion_field_storage, 1, 1 << 20);
    for (int y = 0; y < H8; y++)
        for (int x = 0; x < W8; x++) {
            int wr = 0, wc = 0, wref = NONE_REF;
            if (y == 0 && x == 0) { wr = 10; wc = 20; wref = 1; }
            if (y == 1 && x == 0) { wr = -3; wc = -4; wref = 3; }
            const uint8_t *e = mfb + (y * W8 + x) * lay_AV1_MF_ENTRY;
            int16_t v[2];
            memcpy(v, e, 4);
            char buf[64];
            snprintf(buf, sizeof buf, "store [%d][%d].row", y, x);
            check(buf, v[0], wr);
            snprintf(buf, sizeof buf, "store [%d][%d].col", y, x);
            check(buf, v[1], wc);
            snprintf(buf, sizeof buf, "store [%d][%d].ref", y, x);
            check(buf, (int8_t)e[4], wref);
            snprintf(buf, sizeof buf, "store [%d][%d].pad", y, x);
            check(buf, e[5] | e[6] | e[7], 0);
        }
    free(mfb);
    free(fr);
    free_frame();
}

int main(void)
{
    ctx = aligned_alloc(64, lay_AV1D_SIZE);
    mi = calloc((size_t)MIS * MIROWS, lay_MI_SIZE_BYTES);
    if (!ctx || !mi) {
        printf("FAIL alloc\n");
        return 1;
    }
    case_single();
    case_extra_single();
    case_global_fill();
    case_compound();
    case_extra_compound();
    case_temporal();
    case_warp();
    case_mfe();
    case_storage();
    free(mi);
    free(ctx);
    if (failures) {
        printf("av1_mvpred_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_mvpred_test: all cases passed\n");
    return 0;
}

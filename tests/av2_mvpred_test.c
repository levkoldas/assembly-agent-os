/* av2_mvpred_test - checks lib/media/av2_mvpred.asm (AV2 spec 7.9 motion
 * field estimation, 7.10 TIP motion field and build TIP, 7.11 find mode
 * context, 7.12 MV prediction / warp samples, 7.22 motion field storage).
 *
 * Three kinds of evidence:
 *   1. known answers derived by hand from the spec text (projection,
 *      compression, warp MVs, a hand-traced find_mv_stack, storage);
 *   2. an independent C transcription of the same spec processes (the
 *      "reference" below, written from the spec pseudo code, not from the
 *      assembly) run against the assembly on randomized synthetic contexts:
 *      random reference frames with saved motion fields, random block
 *      tilings of the MI grid with random modes / references / MVs / warp
 *      parameters, random banks and random motion fields; every output
 *      array of each process is compared;
 *   3. the callee-saved register / r15 contract on every call.
 *
 * Processes owned by other modules that av2_mvpred calls are linked here as
 * transcriptions of their spec text: clamp_mv_row / clamp_mv_col
 * (5.20.9.4-5), lower_mv_precision (5.20.7.13), reduce_warp_model
 * (7.13.3.23); predict_inter (7.13.3.1) is a recorder of its arguments.
 * get_relative_dist comes from av2_headers.o (its own test covers it).
 * Layout offsets and spec constants come from the generated
 * tests/av2_mvpred_offsets.gen.h. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_mvpred_offsets.gen.h"

extern const uint8_t av2_num_4x4_blocks_wide[], av2_num_4x4_blocks_high[];
extern const uint8_t av2_mi_width_log2[], av2_mi_height_log2[];
extern int av2_get_relative_dist(int a, int b);

extern char av2_motion_field_estimation[], av2_fill_tpl_mvs_sample_gap[];
extern char av2_setup_tip_motion_field[], av2_build_tip[];
extern char av2_find_mode_ctx[], av2_find_mv_stack[], av2_find_warp_samples[];
extern char av2_get_warp_motion_vector[], av2_get_mv_projection[];
extern char av2_get_tip_cand[], av2_get_sub_block_warp_mv[];
extern char av2_motion_field_storage[];

#define NONE (-1)
#define MV_LOW (-(1 << K_MV_IN_USE_BITS))
#define MV_UPP (1 << K_MV_IN_USE_BITS)

/* ------------------------------------------------------------ harness */
uint8_t *ctx;           /* read by tramp */
long call_args[7];
int regs_clobbered;
extern long tramp(void *fn);
/* tramp(fn): r15 = ctx, rdi..r9 = call_args[0..5], call_args[6] as the
 * first stack argument; checks rbx, rbp, r12-r15 and rsp survive. */
__asm__(".text\n"
        "tramp:\n"
        "  push %rbx\n  push %rbp\n  push %r12\n  push %r13\n  push %r14\n  push %r15\n"
        "  mov ctx(%rip), %r15\n"
        "  mov %rdi, %rax\n"
        "  movabs $0x1111222233334444, %rbx\n"
        "  movabs $0x5555666677778888, %rbp\n"
        "  movabs $0x99990000aaaabbbb, %r12\n"
        "  movabs $0xccccddddeeeeffff, %r13\n"
        "  movabs $0x0123456789abcdef, %r14\n"
        "  sub $24, %rsp\n"
        "  mov %rsp, 16(%rsp)\n"
        "  mov call_args+48(%rip), %rcx\n  mov %rcx, (%rsp)\n"
        "  mov call_args(%rip), %rdi\n  mov call_args+8(%rip), %rsi\n"
        "  mov call_args+16(%rip), %rdx\n  mov call_args+24(%rip), %rcx\n"
        "  mov call_args+32(%rip), %r8\n  mov call_args+40(%rip), %r9\n"
        "  call *%rax\n"
        "  xor %ecx, %ecx\n"
        "  cmp %rsp, 16(%rsp)\n  setne %cl\n"
        "  movabs $0x1111222233334444, %rdx\n  cmp %rdx, %rbx\n  jne 1f\n"
        "  movabs $0x5555666677778888, %rdx\n  cmp %rdx, %rbp\n  jne 1f\n"
        "  movabs $0x99990000aaaabbbb, %rdx\n  cmp %rdx, %r12\n  jne 1f\n"
        "  movabs $0xccccddddeeeeffff, %rdx\n  cmp %rdx, %r13\n  jne 1f\n"
        "  movabs $0x0123456789abcdef, %rdx\n  cmp %rdx, %r14\n  jne 1f\n"
        "  cmp ctx(%rip), %r15\n  jne 1f\n"
        "  jmp 2f\n"
        "1: mov $1, %ecx\n"
        "2: or %ecx, regs_clobbered(%rip)\n"
        "  add $24, %rsp\n"
        "  pop %r15\n  pop %r14\n  pop %r13\n  pop %r12\n  pop %rbp\n  pop %rbx\n"
        "  ret\n");

static long call7(void *fn, long a, long b, long c, long d, long e, long f, long g)
{
    call_args[0] = a; call_args[1] = b; call_args[2] = c; call_args[3] = d;
    call_args[4] = e; call_args[5] = f; call_args[6] = g;
    return tramp(fn);
}

static int fails, checks;
#define CHECK(c, ...)                                                                        \
    do {                                                                                     \
        checks++;                                                                            \
        if (!(c)) {                                                                          \
            if (fails < 30) {                                                                \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                        \
                fprintf(stderr, __VA_ARGS__);                                                \
                fputc('\n', stderr);                                                         \
            }                                                                                \
            fails++;                                                                         \
        }                                                                                    \
    } while (0)

static uint64_t rng = 0x2545F4914F6CDD1Dull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static int rr(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

/* ------------------------------------------------------- context layout */
#define MAXMI 64                      /* MiRows / MiCols limit of the tests */
#define MI_STRIDE (MAXMI + 64)        /* AV2_MI_PAD columns */
#define MI_ROWS_ALLOC (MAXMI + 64)
#define MI_GUARD_ROWS 2               /* rows below index 0 (row -1 reads) */
#define MF_STRIDE (MI_STRIDE / 2)
#define MF_ROWS (MI_ROWS_ALLOC / 2)
#define NSLOTS 8

#define I32(o) (*(int32_t *)(ctx + (o)))
#define F(name) I32(AV2D_##name)
#define FA(name, i) I32(AV2D_##name + 4 * (i))
#define SEQF(name) I32(AV2D_sh + SEQ_##name)

static uint8_t *mi_alloc, *mi_base, *warp_base, *mf_work;
static uint8_t *frs[NSLOTS + 1];      /* [NSLOTS] = current frame */
static uint8_t *fr_mf[NSLOTS + 1];

static void ctx_init(void)
{
    ctx = aligned_alloc(64, (AV2D_SIZE + 63) & ~63u);
    memset(ctx, 0, AV2D_SIZE);
    size_t mis = (size_t)MI_STRIDE * (MI_ROWS_ALLOC + MI_GUARD_ROWS);
    mi_alloc = calloc(mis, MI_SIZE_BYTES);
    mi_base = mi_alloc + (size_t)MI_GUARD_ROWS * MI_STRIDE * MI_SIZE_BYTES;
    warp_base = calloc((size_t)MI_STRIDE * MI_ROWS_ALLOC, WARP_MI_BYTES);
    mf_work = calloc((size_t)MF_STRIDE * MF_ROWS, MFW_SIZE);
    *(uint8_t **)(ctx + AV2D_mi) = mi_base;
    *(uint8_t **)(ctx + AV2D_warp_params) = warp_base;
    *(uint8_t **)(ctx + AV2D_MotionField) = mf_work;
    F(mi_stride) = MI_STRIDE;
    F(mf_stride) = MF_STRIDE;
    for (int i = 0; i <= NSLOTS; i++) {
        frs[i] = aligned_alloc(64, FR_SIZE);
        memset(frs[i], 0, FR_SIZE);
        fr_mf[i] = calloc((size_t)MF_STRIDE * MF_ROWS, AV2_MF_ENTRY);
        *(uint8_t **)(frs[i] + FR_mf) = fr_mf[i];
        if (i < NSLOTS)
            *(uint8_t **)(ctx + AV2D_slot + 8 * i) = frs[i];
    }
    *(uint8_t **)(ctx + AV2D_cur) = frs[NSLOTS];
}

/* MI record fields */
static uint8_t *mip(int r, int c) { return mi_base + ((ptrdiff_t)r * MI_STRIDE + c) * MI_SIZE_BYTES; }
#define MI_RF(r, c, l) (*(int8_t *)(mip(r, c) + MI_RefFrames + (l)))
#define MI_U8(r, c, f) (*(uint8_t *)(mip(r, c) + MI_##f))
#define MI_U16(r, c, f) (*(uint16_t *)(mip(r, c) + MI_##f))
#define MI_MV(r, c, f, l, comp) (*(int32_t *)(mip(r, c) + MI_##f + 8 * (l) + 4 * (comp)))
static int32_t *warp_at(int r, int c, int l)
{
    return (int32_t *)(warp_base + ((size_t)r * MI_STRIDE + c) * WARP_MI_BYTES + 24 * l);
}

/* reference slot header state */
static uint8_t *refs(int slot) { return ctx + AV2D_ref + (size_t)slot * REFS_SIZE; }
#define REFF(slot, f) (*(int32_t *)(refs(slot) + REFS_##f))
#define SAVED_OH(slot, i) (*(int32_t *)(refs(slot) + REFS_SavedOrderHints + 4 * (i)))
static uint8_t *mf_entry(int fr, int y8, int x8) { return fr_mf[fr] + ((size_t)y8 * MF_STRIDE + x8) * AV2_MF_ENTRY; }

/* asm motion field records */
static uint8_t *mfw(int y8, int x8) { return mf_work + ((size_t)y8 * MF_STRIDE + x8) * MFW_SIZE; }
#define W_VALID(y, x) (*(uint8_t *)(mfw(y, x) + MFW_MotionFieldValid))
#define W_OFFSET(y, x) (*(int8_t *)(mfw(y, x) + MFW_MotionFieldOffset))
#define W_MV(y, x, c) (*(int16_t *)(mfw(y, x) + MFW_MotionFieldMvs + 2 * (c)))
#define W_TVALID(s, y, x) (*(uint8_t *)(mfw(y, x) + MFW_TrajValid + (s)))
#define W_TMV(s, y, x, c) (*(int16_t *)(mfw(y, x) + MFW_TrajMv + 4 * (s) + 2 * (c)))
#define W_TPVALID(k, s, y, x) (*(uint8_t *)(mfw(y, x) + MFW_TrajPosValid + 7 * (k) + (s)))
#define W_TPOS(k, s, y, x, c) (*(uint16_t *)(mfw(y, x) + MFW_TrajPos + 4 * (7 * (k) + (s)) + 2 * (c)))

/* ------------------------------------------- spec helpers (reference) */
static int Abs(int v) { return v < 0 ? -v : v; }
static int Min(int a, int b) { return a < b ? a : b; }
static int Max(int a, int b) { return a > b ? a : b; }
static long long Clip3(long long lo, long long hi, long long v) { return v < lo ? lo : v > hi ? hi : v; }
static long long Round2(long long x, int n) { return n == 0 ? x : (x + (1ll << (n - 1))) >> n; }
static long long Round2Signed(long long x, int n) { return x >= 0 ? Round2(x, n) : -Round2(-x, n); }
static int Num4W(int bs) { return av2_num_4x4_blocks_wide[bs]; }
static int Num4H(int bs) { return av2_num_4x4_blocks_high[bs]; }
static int BlockW(int bs) { return 4 * Num4W(bs); }
static int BlockH(int bs) { return 4 * Num4H(bs); }

static int get_relative_dist(int a, int b)
{
    if (a == -1 && b == -1) return 0;
    if (a == -1) return 127;
    if (b == -1) return -127;
    return (int)Clip3(-127, 127, a - b);
}
static int is_inter_ref_frame(int ref) { return ref != K_INTRA_FRAME && ref != NONE; }
static int OrderHints(int i) { return FA(OrderHints, i); }
static int ref_frame_idx(int i) { return FA(ref_frame_idx, i); }

static const int Div_Mult[32] = {0,    16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638,
                                 1489, 1365,  1260, 1170, 1092, 1024, 963,  910,  862,  819,  780,
                                 744,  712,   682,  655,  630,  606,  585,  564,  546,  528};
static const int Weight_Div_Mult[6] = {0, 65536, 32768, 21845, 16384, 13107};
static const int Tip_Dirs[5][2] = {{-1, 0}, {0, -1}, {1, 0}, {0, 1}, {0, 0}};
static const int Tip_Weighting_Factor[8] = {8, 12, 16, 18, 20, 4, 6, -4};
static const int32_t Default_Warp_Params[6] = {0, 0, 1 << 16, 0, 0, 1 << 16};

typedef struct { int v[2]; } MV2;   /* [0] row, [1] col */

/* 7.9.4 */
static MV2 get_mv_projection(MV2 mv, int numerator, int denominator)
{
    int clippedDenominator = Min(K_MAX_FRAME_DISTANCE, denominator);
    int clippedNumerator = (int)Clip3(-K_MAX_FRAME_DISTANCE, K_MAX_FRAME_DISTANCE, numerator);
    MV2 projMv;
    for (int i = 0; i < 2; i++) {
        long long scaled = Round2Signed((long long)mv.v[i] * clippedNumerator * Div_Mult[clippedDenominator], 14);
        projMv.v[i] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, scaled);
    }
    return projMv;
}
/* 7.9.5 */
static MV2 get_mv_projection_clamp(MV2 mv, int numerator, int denominator)
{
    MV2 p = get_mv_projection(mv, numerator, denominator);
    for (int i = 0; i < 2; i++) p.v[i] = (int)Clip3(-K_REFMVS_LIMIT, K_REFMVS_LIMIT, p.v[i]);
    return p;
}
/* 7.22 */
static int GetMsb(int a) { int m = -1; while (a) { m++; a >>= 1; } return m; }
static int compression_mv(int v)
{
    int a = Abs(v);
    int stepLog2 = Max(0, GetMsb(a) - 4);
    int c = (a >> stepLog2) + (stepLog2 << 4);
    return v < 0 ? -c : c;
}
static int uncompression_mv(int v)
{
    int c = Abs(v);
    int stepLog2 = Max(0, (c >> 4) - 1);
    int a = (c - (stepLog2 << 4)) << stepLog2;
    return v < 0 ? -a : a;
}

/* --------------------- external processes linked for the assembly (and
 * used by the reference): transcriptions of their spec text */
int av2_clamp_mv_row(int mvec)
{
    int bh4 = Num4H(F(MiSize));
    int low = -(F(MiRow) + bh4) * 4 * 8 - K_MV_BORDER;
    int high = (F(MiRows) - F(MiRow)) * 4 * 8 + K_MV_BORDER;
    return (int)Clip3(low, high, mvec);
}
int av2_clamp_mv_col(int mvec)
{
    int bw4 = Num4W(F(MiSize));
    int low = -(F(MiCol) + bw4) * 4 * 8 - K_MV_BORDER;
    int high = (F(MiCols) - F(MiCol)) * 4 * 8 + K_MV_BORDER;
    return (int)Clip3(low, high, mvec);
}
void av2_lower_mv_precision(int32_t *candMv, int precision)
{
    int bits = K_MV_PRECISION_EIGHTH_PEL - precision;
    int radix = 1 << bits;
    for (int i = 0; i < 2; i++) {
        int a = Abs(candMv[i]);
        int aInt = (int)Round2(a - 1, bits);
        if (candMv[i] >= 0)
            candMv[i] = aInt << bits;
        else
            candMv[i] = (-aInt) * radix;
        if ((aInt << bits) != a)
            candMv[i] = (int)Clip3(MV_LOW + radix, MV_UPP - radix, candMv[i]);
    }
}
void av2_reduce_warp_model(int32_t *params)
{
    int maxValue = (1 << (K_WARPEDMODEL_PREC_BITS - 1)) - (1 << K_WARP_PARAM_REDUCE_BITS);
    int minValue = -maxValue;
    for (int i = 2; i < 6; i++) {
        int offset = (i == 2 || i == 5) ? (1 << K_WARPEDMODEL_PREC_BITS) : 0;
        int original = params[i] - offset;
        int clamped = (int)Clip3(minValue, maxValue, original);
        int rounded = (int)(Round2Signed(clamped, K_WARP_PARAM_REDUCE_BITS) * (1 << K_WARP_PARAM_REDUCE_BITS));
        params[i] = rounded + offset;
    }
}
/* predict_inter recorder (7.13.3.1 inputs) */
#define MAXPI 4096
static struct { int plane, x, y, w, h, row, col, fromBuildTip, sub8x8; int32_t mvs[4]; int rf[2]; } pi_log[MAXPI];
static int pi_count, pi_status, pi_opfl;
int av2_predict_inter(int plane, int x, int y, int w, int h, int candRow, int candCol, long fromBuildTip,
                      long sub8x8Inter)
{
    if (pi_count < MAXPI) {
        pi_log[pi_count].plane = plane; pi_log[pi_count].x = x; pi_log[pi_count].y = y;
        pi_log[pi_count].w = w; pi_log[pi_count].h = h; pi_log[pi_count].row = candRow;
        pi_log[pi_count].col = candCol; pi_log[pi_count].fromBuildTip = (int)fromBuildTip;
        pi_log[pi_count].sub8x8 = (int)sub8x8Inter;
        for (int l = 0; l < 2; l++) {
            pi_log[pi_count].mvs[2 * l] = MI_MV(candRow, candCol, Mvs, l, 0);
            pi_log[pi_count].mvs[2 * l + 1] = MI_MV(candRow, candCol, Mvs, l, 1);
            pi_log[pi_count].rf[l] = MI_RF(candRow, candCol, l);
        }
    }
    pi_count++;
    if (plane == 0) F(LumaUseOptflowRefinement) = pi_opfl;
    return pi_status;
}

/* coverage of the reference paths exercised by the random tests */
enum { CV_SEARCH_ADD, CV_SEARCH_W, CV_CSEARCH, CV_CDERIV_TRAJ, CV_CDERIV_SINGLE, CV_SDERIV_TRAJ, CV_SDERIV_PROJ,
       CV_TIP_DERIV, CV_TIP_CAND2, CV_TIP_CAND1, CV_TPL1, CV_TPL2, CV_BANK_ADD, CV_MIX_ADD, CV_CORNERS, CV_BV,
       CV_SORT_SWAP, CV_SAMPLES, CV_WEDGE_DROP, CV_OPFL_N4, CV_SUBWARP, CV_PROJ_SET, CV_TRAJ_X, CV_TRAJ_FILL,
       CV_HOLE, CV_DERIVED_FILL, CV_GLOBAL_CAND, CV_N };
static const char *cv_name[CV_N] = {"search add", "search weight", "compound search", "compound derived traj",
                                    "compound derived single", "single derived traj", "single derived proj",
                                    "tip add derived", "tip cand compound", "tip cand single", "temporal single",
                                    "temporal compound", "bank add", "mixed add", "corner warp", "intrabc bv",
                                    "sort swap", "warp samples", "wedge list drop", "opfl n4", "sub-block warp mv",
                                    "projection set", "traj intersect", "traj gap fill", "tip hole fill",
                                    "derived fill", "global mv cand"};
static long cv[CV_N];

/* ======================================== reference: 7.9 / 7.10 (spec) */
#define H8M (MAXMI / 2)
#define W8M (MAXMI / 2)
static int R_Valid[H8M][W8M], R_Off[H8M][W8M], R_Mv[H8M][W8M][2];
static int R_TValid[7][H8M][W8M], R_TMv[7][H8M][W8M][2];
static int R_TPValid[3][7][H8M][W8M], R_TPos[3][7][H8M][W8M][2];
static int R_ClosestPast, R_ClosestFuture;

static int SavedRefFrames(int srcIdx, int y8, int x8, int list) { return *(int8_t *)(mf_entry(srcIdx, y8, x8) + 8 + list); }
static int SavedMvs(int srcIdx, int y8, int x8, int list, int c) { return *(int16_t *)(mf_entry(srcIdx, y8, x8) + 4 * list + 2 * c); }

static int get_tmvp_shift(void) { return (F(SbSize) == K_BLOCK_64X64 || F(ProjStep) == 1) ? 3 : 4; }
static int get_tmvp_unit(int x8) { return x8 >> get_tmvp_shift(); }
static int get_tmvp_phase(int x8) { return get_tmvp_unit(x8) % 3; }
static int tmvp_avail(int base8, int loc8, int max8)
{
    if (loc8 >= max8) return 0;
    return get_tmvp_unit(base8) == get_tmvp_unit(loc8);
}
static int calc_avg(long long n, int d)
{
    if (d == 1) return (int)n;
    if (d == 2) return (int)Round2Signed(n, 1);
    if (d == 3) return (int)Round2Signed(n * 85, 8);
    return (int)Round2Signed(n, 2);
}
static int posValidG;
static int project_no_constraint(int v8, int delta, int dstSign, int max8)
{
    int offset8;
    if (delta >= 0)
        offset8 = delta >> (3 + 1 + 2);
    else
        offset8 = -((-delta) >> (3 + 1 + 2));
    v8 += dstSign * offset8;
    if (v8 < 0 || v8 >= max8) posValidG = 0;
    return v8;
}
static int get_sampled_position(int x8, int y8, int dstSign, MV2 projMv, int *posX8, int *posY8)
{
    posValidG = 1;
    *posY8 = project_no_constraint(y8, projMv.v[0], dstSign, F(MiRows) >> 1);
    *posX8 = project_no_constraint(x8, projMv.v[1], dstSign, F(MiCols) >> 1);
    if (F(ProjStep) == 2) {
        *posX8 -= *posX8 & 1;
        *posY8 -= *posY8 & 1;
    }
    return posValidG;
}
static int check_block_position(int posValid, int posX8, int posY8, int baseX8, int baseY8)
{
    if (!posValid) return 0;
    int shift = get_tmvp_shift();
    for (int ord = 0; ord < 2; ord++) {
        int v8 = ord ? baseX8 : baseY8;
        int sbOff8 = 1 << shift;
        int maxOff8;
        if (F(ProjStep) > 1)
            maxOff8 = ord ? sbOff8 : 0;
        else
            maxOff8 = ord ? sbOff8 >> 1 : 0;
        int base8 = (v8 >> shift) << shift;
        int pos8 = ord ? posX8 : posY8;
        if (pos8 < base8 - maxOff8 || pos8 >= base8 + sbOff8 + maxOff8) return 0;
    }
    return 1;
}
static void check_traj_intersect(int srcFrame, int x8, int y8, int endFrame, MV2 mv)
{
    int posX8, posY8, posValid;
    if (endFrame == NONE) return;
    for (int k = 0; k < 3; k++) {
        if (R_TPValid[k][srcFrame][y8][x8] != 0) {
            int trajY8 = R_TPos[k][srcFrame][y8][x8][0];
            int trajX8 = R_TPos[k][srcFrame][y8][x8][1];
            if (!R_TValid[endFrame][trajY8][trajX8]) {
                MV2 t;
                for (int c = 0; c < 2; c++) {
                    int v = R_TMv[srcFrame][trajY8][trajX8][c] + mv.v[c];
                    R_TMv[endFrame][trajY8][trajX8][c] = (int)Clip3(-K_REFMVS_LIMIT, K_REFMVS_LIMIT, v);
                    t.v[c] = R_TMv[endFrame][trajY8][trajX8][c];
                }
                R_TValid[endFrame][trajY8][trajX8] = 1;
                cv[CV_TRAJ_X]++;
                posValid = get_sampled_position(trajX8, trajY8, 1, t, &posX8, &posY8);
                posValid = check_block_position(posValid, posX8, posY8, trajX8, trajY8);
                if (posValid) {
                    R_TPos[k][endFrame][posY8][posX8][0] = trajY8;
                    R_TPos[k][endFrame][posY8][posX8][1] = trajX8;
                    R_TPValid[k][endFrame][posY8][posX8] = 1;
                }
            }
        }
    }
    int endX8, endY8;
    posValid = get_sampled_position(x8, y8, 1, mv, &endX8, &endY8);
    if (!posValid) return;
    for (int k = 0; k < 3; k++) {
        if (R_TPValid[k][endFrame][endY8][endX8] != 0) {
            int trajY8 = R_TPos[k][endFrame][endY8][endX8][0];
            int trajX8 = R_TPos[k][endFrame][endY8][endX8][1];
            if (check_block_position(1, x8, y8, trajX8, trajY8) && !R_TValid[srcFrame][trajY8][trajX8]) {
                MV2 t;
                for (int c = 0; c < 2; c++) {
                    int v = R_TMv[endFrame][trajY8][trajX8][c] - mv.v[c];
                    R_TMv[srcFrame][trajY8][trajX8][c] = (int)Clip3(-K_REFMVS_LIMIT, K_REFMVS_LIMIT, v);
                    t.v[c] = R_TMv[srcFrame][trajY8][trajX8][c];
                }
                R_TValid[srcFrame][trajY8][trajX8] = 1;
                posValid = get_sampled_position(trajX8, trajY8, 1, t, &posX8, &posY8);
                posValid = check_block_position(posValid, posX8, posY8, trajX8, trajY8);
                if (posValid) {
                    R_TPos[k][srcFrame][posY8][posX8][0] = trajY8;
                    R_TPos[k][srcFrame][posY8][posX8][1] = trajX8;
                    R_TPValid[k][srcFrame][posY8][posX8] = 1;
                }
            }
        }
    }
}
/* 7.9.3 */
static void r_projection(int src, int dstSign, int isBwd, int targetFrame)
{
    int srcIdx = ref_frame_idx(src);
    int refToCur = get_relative_dist(OrderHints(src), F(OrderHint));
    int startRefMap[7];
    for (int k = 0; k < REFF(srcIdx, RefNumTotalRefs); k++) {
        startRefMap[k] = NONE;
        for (int rf = 0; rf < F(NumTotalRefs); rf++) {
            if (SAVED_OH(srcIdx, k) == OrderHints(rf) && OrderHints(rf) != OrderHints(src) &&
                !(SAVED_OH(srcIdx, k) == -1 || OrderHints(rf) == -1)) {
                startRefMap[k] = rf;
                break;
            }
        }
    }
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1;
    for (int y8 = 0; y8 < h8; y8 += F(ProjStep)) {
        for (int x8 = 0; x8 < w8; x8 += F(ProjStep)) {
            int list = isBwd;
            int srcRef = SavedRefFrames(srcIdx, y8, x8, list);
            if (!is_inter_ref_frame(srcRef)) continue;
            if (SEQF(enable_mv_traj)) {
                MV2 mv2 = {{uncompression_mv(SavedMvs(srcIdx, y8, x8, list, 0)),
                            uncompression_mv(SavedMvs(srcIdx, y8, x8, list, 1))}};
                check_traj_intersect(src, x8, y8, startRefMap[srcRef], mv2);
            }
            int refOffset = get_relative_dist(OrderHints(src), SAVED_OH(srcIdx, srcRef));
            if (SAVED_OH(srcIdx, srcRef) == -1) refOffset = 0;
            int posValid = Abs(refOffset) <= K_MAX_FRAME_DISTANCE;
            if (isBwd) refOffset = -refOffset;
            if (posValid && refOffset >= 0) {
                MV2 mv = {{uncompression_mv(SavedMvs(srcIdx, y8, x8, list, 0)),
                           uncompression_mv(SavedMvs(srcIdx, y8, x8, list, 1))}};
                MV2 projMv = get_mv_projection(mv, refToCur * dstSign, refOffset);
                int posX8, posY8;
                if (isBwd)
                    posValid = get_sampled_position(x8, y8, 1, projMv, &posX8, &posY8);
                else
                    posValid = get_sampled_position(x8, y8, dstSign, projMv, &posX8, &posY8);
                posValid = check_block_position(posValid, x8, y8, posX8, posY8);
                if (posValid && (!R_Valid[posY8][posX8] ||
                                 (targetFrame != -1 && targetFrame == startRefMap[srcRef] &&
                                  R_Off[posY8][posX8] != refOffset))) {
                    if (SEQF(enable_mv_traj)) {
                        int k = get_tmvp_phase(posX8);
                        R_TPos[k][src][y8][x8][0] = posY8;
                        R_TPos[k][src][y8][x8][1] = posX8;
                        R_TPValid[k][src][y8][x8] = 1;
                        for (int c = 0; c < 2; c++)
                            R_TMv[src][posY8][posX8][c] = (int)Clip3(-K_REFMVS_LIMIT, K_REFMVS_LIMIT, -projMv.v[c]);
                        R_TValid[src][posY8][posX8] = 1;
                        int endFrame = startRefMap[srcRef];
                        if (endFrame != NONE) {
                            MV2 p2 = get_mv_projection(mv, refOffset - refToCur * dstSign, refOffset);
                            for (int c = 0; c < 2; c++)
                                R_TMv[endFrame][posY8][posX8][c] = (int)Clip3(-K_REFMVS_LIMIT, K_REFMVS_LIMIT, p2.v[c]);
                            R_TValid[endFrame][posY8][posX8] = 1;
                            int targetX8, targetY8;
                            int targetValid = get_sampled_position(x8, y8, 1, mv, &targetX8, &targetY8);
                            targetValid = check_block_position(targetValid, targetX8, targetY8, posX8, posY8);
                            if (targetValid) {
                                R_TPos[k][endFrame][targetY8][targetX8][0] = posY8;
                                R_TPos[k][endFrame][targetY8][targetX8][1] = posX8;
                                R_TPValid[k][endFrame][targetY8][targetX8] = 1;
                            }
                        }
                    }
                    if (isBwd) {
                        mv.v[0] = -mv.v[0];
                        mv.v[1] = -mv.v[1];
                    }
                    R_Valid[posY8][posX8] = 1;
                    R_Mv[posY8][posX8][0] = mv.v[0];
                    cv[CV_PROJ_SET]++;
                    R_Mv[posY8][posX8][1] = mv.v[1];
                    R_Off[posY8][posX8] = refOffset;
                }
            }
        }
    }
}

/* 7.9.1 */
static int MotionFieldVisited[7], MotionFieldDepth[7], MotionFieldChecked[7][2], MotionFieldStack[7];
static int MotionFieldStackCount;
static int MotionFieldRef[16], MotionFieldBwd[16], MotionFieldTargetFrame[16];
static int is_ref_overlay(int ref)
{
    int refIdx = ref_frame_idx(ref);
    for (int i = 0; i < REFF(refIdx, RefNumTotalRefs); i++)
        if (SAVED_OH(refIdx, i) == REFF(refIdx, RefOrderHint)) return 1;
    return 0;
}
static void topo_sort_refs(int rf)
{
    if (MotionFieldVisited[rf]) return;
    MotionFieldVisited[rf] = 1;
    int refIdx = ref_frame_idx(rf);
    if (REFF(refIdx, RefFrameType) == K_INTER_FRAME) {
        for (int i = 0; i < REFF(refIdx, RefNumTotalRefs); i++) {
            if (SAVED_OH(refIdx, i) != -1) {
                for (int j = 0; j < F(NumTotalRefs); j++) {
                    if (OrderHints(j) == SAVED_OH(refIdx, i) && !is_ref_overlay(j)) {
                        topo_sort_refs(j);
                        break;
                    }
                }
            }
        }
    }
    MotionFieldDepth[rf] = MotionFieldStackCount;
    MotionFieldStack[MotionFieldStackCount] = rf;
    MotionFieldStackCount++;
}
static int has_future_ref(int ref)
{
    if (OrderHints(ref) == -1) return 0;
    int refIdx = ref_frame_idx(ref);
    for (int i = 0; i < REFF(refIdx, RefNumTotalRefs); i++)
        if (SAVED_OH(refIdx, i) != -1 && SAVED_OH(refIdx, i) > REFF(refIdx, RefOrderHint)) return 1;
    return 0;
}
static int has_past_ref(int ref)
{
    if (OrderHints(ref) == -1) return 0;
    int refIdx = ref_frame_idx(ref);
    for (int i = 0; i < REFF(refIdx, RefNumTotalRefs); i++)
        if (SAVED_OH(refIdx, i) != -1 && SAVED_OH(refIdx, i) < REFF(refIdx, RefOrderHint)) return 1;
    return 0;
}
static int elig_size(int srcIdx) { return REFF(srcIdx, RefFrameWidth) == F(FrameWidth) && REFF(srcIdx, RefFrameHeight) == F(FrameHeight); }
static int elig_type(int srcIdx) { return REFF(srcIdx, RefFrameType) != K_INTRA_ONLY_FRAME && REFF(srcIdx, RefFrameType) != K_KEY_FRAME; }
static int elig(int srcIdx) { return elig_type(srcIdx) && elig_size(srcIdx); }
static int get_dist_to_closest_interp_ref(int startFrame, int findForwardRef)
{
    int absClosestRefOffset = 0x7fffffff;
    int startIdx = ref_frame_idx(startFrame);
    if (!elig(startIdx)) return 0x7fffffff;
    for (int ref = 0; ref < REFF(startIdx, RefNumTotalRefs); ref++) {
        if (SAVED_OH(startIdx, ref) != -1) {
            int refOffset = SAVED_OH(startIdx, ref);
            int startToRefOffset = get_relative_dist(OrderHints(startFrame), refOffset);
            int curToRefOffset = get_relative_dist(F(OrderHint), refOffset);
            int absStartToRefOffset = Abs(startToRefOffset);
            int isTwoSides = findForwardRef ? (startToRefOffset > 0 && curToRefOffset > 0)
                                            : (startToRefOffset < 0 && curToRefOffset < 0);
            if (isTwoSides) absClosestRefOffset = Min(absClosestRefOffset, absStartToRefOffset);
        }
    }
    return absClosestRefOffset;
}
static int record_projection_with_type(int doingTip, int ref, int isBwd, int targetFrame, int maxCheck,
                                       int processCount)
{
    int refIdx = ref_frame_idx(ref);
    if (!elig(refIdx)) return processCount;
    int refToCur = get_relative_dist(OrderHints(ref), F(OrderHint));
    if (Abs(refToCur) > K_MAX_FRAME_DISTANCE) return processCount;
    if (F(use_bru))
        if (F(bru_ref) == ref || (doingTip && F(bru_ref) == targetFrame)) return processCount;
    if (doingTip) isBwd = OrderHints(ref) < OrderHints(targetFrame);
    if (processCount >= maxCheck || MotionFieldChecked[ref][isBwd]) return processCount;
    MotionFieldChecked[ref][isBwd] = 1;
    MotionFieldRef[processCount] = ref;
    MotionFieldBwd[processCount] = isBwd;
    MotionFieldTargetFrame[processCount] = targetFrame;
    return processCount + 1;
}
static int record_tip_projection(int ref, int isBwd, int targetFrame, int pc)
{
    return record_projection_with_type(1, ref, isBwd, targetFrame, K_TIP_MFMV_STACK_SIZE, pc);
}
static int record_projection(int ref, int isBwd, int pc)
{
    return record_projection_with_type(0, ref, isBwd, -1, K_TIP_MFMV_STACK_SIZE, pc);
}
static void fill_traj_mv(int rf, int y8, int x8, int dy, int dx)
{
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1;
    if (!R_TValid[rf][y8][x8] || y8 + dy == h8 || x8 + dx == w8) return;
    int count = 1;
    long long avgMv[2] = {R_TMv[rf][y8][x8][0], R_TMv[rf][y8][x8][1]};
    int rAvail = dx > 0 && tmvp_avail(x8, x8 + 2, w8) && R_TValid[rf][y8][x8 + 2];
    int bAvail = dy > 0 && tmvp_avail(y8, y8 + 2, h8) && R_TValid[rf][y8 + 2][x8];
    int brAvail = dy > 0 && dx > 0 && tmvp_avail(x8, x8 + 2, w8) && tmvp_avail(y8, y8 + 2, h8) &&
                  R_TValid[rf][y8 + 2][x8 + 2];
    if (rAvail) { count++; for (int c = 0; c < 2; c++) avgMv[c] += R_TMv[rf][y8][x8 + 2][c]; }
    if (bAvail) { count++; for (int c = 0; c < 2; c++) avgMv[c] += R_TMv[rf][y8 + 2][x8][c]; }
    if (brAvail) { count++; for (int c = 0; c < 2; c++) avgMv[c] += R_TMv[rf][y8 + 2][x8 + 2][c]; }
    for (int c = 0; c < 2; c++) R_TMv[rf][y8 + dy][x8 + dx][c] = calc_avg(avgMv[c], count);
    R_TValid[rf][y8 + dy][x8 + dx] = 1;
    cv[CV_TRAJ_FILL]++;
}
static void r_motion_field_estimation(void)
{
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1;
    int n = F(NumTotalRefs);
    for (int y = 0; y < h8; y++)
        for (int x = 0; x < w8; x++) {
            R_Valid[y][x] = 0;
            R_Off[y][x] = 0;
            for (int src = 0; src < n; src++) {
                R_TValid[src][y][x] = 0;
                for (int k = 0; k < 3; k++) R_TPValid[k][src][y][x] = 0;
            }
        }
    int sortRef[7];
    for (int i = 0; i < n; i++) sortRef[i] = i;
    for (int i = 0; i < n; i++)
        for (int j = i + 1; j < n; j++)
            if (get_relative_dist(OrderHints(sortRef[j]), OrderHints(sortRef[i])) < 0) {
                int tmp = sortRef[i];
                sortRef[i] = sortRef[j];
                sortRef[j] = tmp;
            }
    int curIdx = -1;
    for (int i = 0; i < n; i++) {
        if (get_relative_dist(OrderHints(sortRef[i]), F(OrderHint)) < 0)
            curIdx = i;
        else
            break;
    }
    for (int rf = 0; rf < n; rf++) {
        MotionFieldVisited[rf] = 0;
        MotionFieldDepth[rf] = -1;
        MotionFieldChecked[rf][0] = 0;
        MotionFieldChecked[rf][1] = 0;
    }
    MotionFieldStackCount = 0;
    for (int rf = 0; rf < n; rf++)
        if (OrderHints(rf) != -1) topo_sort_refs(rf);
    R_ClosestPast = F(ClosestPast);
    R_ClosestFuture = F(ClosestFuture);
    if (MotionFieldStackCount < 2) return;
    int processCount = 0;
    int nf = F(NumFutureRefs), np = F(NumPastRefs);
    if (SEQF(enable_tip) && ((nf > 0 && np > 0) || np >= 2)) {
        int past = sortRef[curIdx], future;
        if (nf > 0 && np > 0)
            future = sortRef[curIdx + 1];
        else
            future = sortRef[curIdx - 1];
        if (MotionFieldDepth[past] > MotionFieldDepth[future])
            processCount = record_tip_projection(past, 1, future, processCount);
        else
            processCount = record_tip_projection(future, 0, past, processCount);
        R_ClosestPast = past;
        R_ClosestFuture = future;
    } else {
        R_ClosestPast = NONE;
        R_ClosestFuture = NONE;
    }
    for (int groupIdx = 0; groupIdx < 2; groupIdx++) {
        int pastIdx = curIdx >= groupIdx ? curIdx - groupIdx : -1;
        if (pastIdx >= 0 && !has_future_ref(sortRef[pastIdx])) pastIdx = -1;
        int pastDist = pastIdx >= 0 ? get_dist_to_closest_interp_ref(sortRef[pastIdx], 0) : -1;
        int futureIdx = curIdx < n - groupIdx - 1 ? curIdx + 1 + groupIdx : -1;
        if (futureIdx >= 0 && !has_past_ref(sortRef[futureIdx])) futureIdx = -1;
        int futureDist = futureIdx >= 0 ? get_dist_to_closest_interp_ref(sortRef[futureIdx], 1) : -1;
        if (futureDist < pastDist) {
            if (futureIdx >= 0) processCount = record_projection(sortRef[futureIdx], 0, processCount);
            if (pastIdx >= 0) processCount = record_projection(sortRef[pastIdx], 1, processCount);
        } else {
            if (pastIdx >= 0) processCount = record_projection(sortRef[pastIdx], 1, processCount);
            if (futureIdx >= 0) processCount = record_projection(sortRef[futureIdx], 0, processCount);
        }
    }
    if (curIdx >= 0) processCount = record_projection(sortRef[curIdx], 0, processCount);
    if (curIdx >= 1) processCount = record_projection(sortRef[curIdx - 1], 0, processCount);
    for (int ri = MotionFieldStackCount - 1; ri > 0; ri--) {
        int ref = MotionFieldStack[ri];
        int isBwd = OrderHints(ref) < F(OrderHint);
        for (int j = 0; j < 2; j++) {
            if (!MotionFieldChecked[ref][isBwd])
                processCount = record_projection_with_type(0, ref, isBwd, -1, K_MFMV_STACK_SIZE, processCount);
            isBwd = !isBwd;
        }
    }
    if (SEQF(reduced_ref_frame_mvs_mode)) processCount = Min(1, processCount);
    for (int i = 0; i < processCount; i++) {
        int ref = MotionFieldRef[i], isBwd = MotionFieldBwd[i];
        r_projection(ref, isBwd ? -1 : 1, isBwd, MotionFieldTargetFrame[i]);
    }
    if (SEQF(enable_mv_traj) && F(ProjStep) == 2) {
        for (int rf = 0; rf < n; rf++)
            for (int y8 = 0; y8 < h8; y8 += 2)
                for (int x8 = 0; x8 < w8; x8 += 2) {
                    fill_traj_mv(rf, y8, x8, 0, 1);
                    fill_traj_mv(rf, y8, x8, 1, 0);
                    fill_traj_mv(rf, y8, x8, 1, 1);
                }
    }
}

/* 7.22 get_tip_offsets */
static void get_tip_offsets(int *refOffset, int *pastOffset, int *futureOffset)
{
    int cp = F(ClosestPast), cf = F(ClosestFuture);
    if (F(NumFutureRefs) > 0 && F(NumPastRefs) > 0)
        *refOffset = get_relative_dist(OrderHints(cf), OrderHints(cp));
    else
        *refOffset = get_relative_dist(OrderHints(cp), OrderHints(cf));
    *pastOffset = get_relative_dist(F(OrderHint), OrderHints(cp));
    *futureOffset = get_relative_dist(F(OrderHint), OrderHints(cf));
    *refOffset = Min(*refOffset, K_MAX_FRAME_DISTANCE);
}

/* 7.10.2 - 7.10.5 on the R_ arrays */
static void r_fill_tpl(int y8, int x8, int dy, int dx)
{
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1;
    if (!R_Valid[y8][x8] || y8 + dy == h8 || x8 + dx == w8) return;
    int curOffset = R_Off[y8][x8];
    int count = 0;
    long long avgMv[2] = {0, 0};
    for (int i = 0; i < 4; i++) {
        int candX = i & 1, candY = i >> 1;
        int available = dy >= candY && dx >= candX && tmvp_avail(x8, x8 + 2 * candX, w8) &&
                        tmvp_avail(y8, y8 + 2 * candY, h8) && R_Valid[y8 + 2 * candY][x8 + 2 * candX];
        if (available) {
            count++;
            MV2 m = {{R_Mv[y8 + 2 * candY][x8 + 2 * candX][0], R_Mv[y8 + 2 * candY][x8 + 2 * candX][1]}};
            MV2 projMv = i == 0 ? m : get_mv_projection_clamp(m, curOffset, R_Off[y8 + 2 * candY][x8 + 2 * candX]);
            for (int c = 0; c < 2; c++) avgMv[c] += projMv.v[c];
        }
    }
    R_Off[y8 + dy][x8 + dx] = curOffset;
    for (int c = 0; c < 2; c++) R_Mv[y8 + dy][x8 + dx][c] = calc_avg(avgMv[c], count);
    R_Valid[y8 + dy][x8 + dx] = 1;
}
static void r_fill_tpl_mvs_sample_gap(void)
{
    if (F(ProjStep) != 2) return;
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1;
    for (int y8 = 0; y8 < h8; y8 += 2)
        for (int x8 = 0; x8 < w8; x8 += 2) {
            r_fill_tpl(y8, x8, 0, 1);
            r_fill_tpl(y8, x8, 1, 0);
            r_fill_tpl(y8, x8, 1, 1);
        }
}
static int r_setup_tip_motion_field(void)
{
    int cp = F(ClosestPast), cf = F(ClosestFuture);
    if (F(FrameType) == K_SWITCH_FRAME || cp == NONE || cf == NONE || F(TipFrameMode) == K_TIP_FRAME_DISABLED ||
        F(use_ref_frame_mvs) != 1 || !(F(HasBothRefs) == 1 || F(NumPastRefs) >= 2) ||
        !(elig_type(ref_frame_idx(cp)) || elig_type(ref_frame_idx(cf))) ||
        !(elig_size(ref_frame_idx(cp)) && elig_size(ref_frame_idx(cf))))
        return 3; /* AV2_EFORMAT */
    int refOffset, po, fo;
    get_tip_offsets(&refOffset, &po, &fo);
    int w8 = F(MiCols) >> 1, h8 = F(MiRows) >> 1, step = F(ProjStep);
    for (int y8 = 0; y8 < h8; y8 += step)
        for (int x8 = 0; x8 < w8; x8 += step) {
            MV2 mv = {{R_Mv[y8][x8][0], R_Mv[y8][x8][1]}};
            if (R_Valid[y8][x8]) {
                MV2 p = get_mv_projection_clamp(mv, refOffset, R_Off[y8][x8]);
                R_Mv[y8][x8][0] = p.v[0];
                R_Mv[y8][x8][1] = p.v[1];
                R_Valid[y8][x8] = 1;
            }
            R_Off[y8][x8] = refOffset;
        }
    if (F(allow_tip_hole_fill)) {
        int sbSize8 = 1 << get_tmvp_shift();
        for (int y8 = 0; y8 < h8; y8 += sbSize8)
            for (int x8 = 0; x8 < w8; x8 += sbSize8) {
                int endRow8 = Min(y8 + sbSize8, h8), endCol8 = Min(x8 + sbSize8, w8);
                for (int row8 = y8; row8 < endRow8; row8 += step)
                    for (int col8 = x8; col8 < endCol8; col8 += step)
                        for (int dir = 0; dir < 4; dir++) {
                            int dstRow8 = row8 + Tip_Dirs[dir][0] * step;
                            int dstCol8 = col8 + Tip_Dirs[dir][1] * step;
                            if (dstRow8 >= y8 && dstRow8 < endRow8 && dstCol8 >= x8 && dstCol8 < endCol8 &&
                                !R_Valid[dstRow8][dstCol8]) {
                                R_Valid[dstRow8][dstCol8] = R_Valid[row8][col8];
                                cv[CV_HOLE]++;
                                for (int j = 0; j < 2; j++) R_Mv[dstRow8][dstCol8][j] = R_Mv[row8][col8][j];
                                R_Off[dstRow8][dstCol8] = R_Off[row8][col8];
                            }
                        }
            }
        static int avgValid[H8M][W8M], avgMv[H8M][W8M][2];
        for (int y8 = 0; y8 < h8; y8 += sbSize8)
            for (int x8 = 0; x8 < w8; x8 += sbSize8) {
                int endRow8 = Min(y8 + sbSize8, h8), endCol8 = Min(x8 + sbSize8, w8);
                for (int row8 = y8; row8 < endRow8; row8 += step)
                    for (int col8 = x8; col8 < endCol8; col8 += step) {
                        long long mv[2] = {0, 0};
                        int count = 0;
                        for (int dir = 0; dir < 5; dir++) {
                            int dstRow8 = row8 + Tip_Dirs[dir][0] * step;
                            int dstCol8 = col8 + Tip_Dirs[dir][1] * step;
                            if (dstRow8 >= y8 && dstRow8 < endRow8 && dstCol8 >= x8 && dstCol8 < endCol8 &&
                                R_Valid[dstRow8][dstCol8]) {
                                for (int j = 0; j < 2; j++) mv[j] += R_Mv[dstRow8][dstCol8][j];
                                count += 1;
                            }
                        }
                        if (count == 0) {
                            avgValid[row8][col8] = 0;
                            avgMv[row8][col8][0] = -(1 << 15);
                            avgMv[row8][col8][1] = -(1 << 15);
                        } else {
                            avgValid[row8][col8] = 1;
                            for (int j = 0; j < 2; j++)
                                avgMv[row8][col8][j] = (int)Round2Signed(mv[j] * Weight_Div_Mult[count], 16);
                        }
                    }
            }
        for (int y8 = 0; y8 < h8; y8 += step)
            for (int x8 = 0; x8 < w8; x8 += step) {
                for (int c = 0; c < 2; c++) R_Mv[y8][x8][c] = avgMv[y8][x8][c];
                R_Valid[y8][x8] = avgValid[y8][x8];
            }
    }
    r_fill_tpl_mvs_sample_gap();
    return 0;
}

/* ========================== reference: 7.11 / 7.12 / 7.22 / 7.10.6 */
static int is_inside(int r, int c)
{
    return c >= F(MiColStart) && c < F(MiColEnd) && r >= F(MiRowStart) && r < F(MiRowEnd);
}
static int written(int r, int c) { return MI_RF(r, c, 0) != NONE; }
static int RefFrame(int i) { return FA(RefFrame, i); }
static int isSbBorderF(void) { return (F(MiRow) & (Num4H(F(SbSize)) - 1)) == 0; }

/* reference motion field accessors read the (already verified) motion
 * field of the assembly: MotionFieldValid / Mvs / Offset, TrajValid / Mv */
static MV2 mf_mv(int y8, int x8) { MV2 m = {{W_MV(y8, x8, 0), W_MV(y8, x8, 1)}}; return m; }
static MV2 traj_mv(int s, int y8, int x8) { MV2 m = {{W_TMV(s, y8, x8, 0), W_TMV(s, y8, x8, 1)}}; return m; }

static void get_tip_cand(int candRow, int candCol, MV2 candMvs[2])
{
    int baseRow = MI_U16(candRow, candCol, MiRowBase);
    int baseCol = MI_U16(candRow, candCol, MiColBase);
    int shift = 1 + MI_U8(candRow, candCol, TipSizes16x16);
    candRow = baseRow + (((candRow - baseRow) >> shift) << shift);
    candCol = baseCol + (((candCol - baseCol) >> shift) << shift);
    int x8 = candCol >> 1, y8 = candRow >> 1;
    memset(candMvs, 0, 2 * sizeof(MV2));
    int refX8 = (int)Clip3(0, (F(MiCols) >> 1) - 1, x8);
    int refY8 = (int)Clip3(0, (F(MiRows) >> 1) - 1, y8);
    if (W_VALID(refY8, refX8)) {
        int refOffset, pastOffset, futureOffset;
        get_tip_offsets(&refOffset, &pastOffset, &futureOffset);
        candMvs[0] = get_mv_projection(mf_mv(refY8, refX8), pastOffset, refOffset);
        candMvs[1] = get_mv_projection(mf_mv(refY8, refX8), futureOffset, refOffset);
    }
    for (int list = 0; list < 2; list++)
        for (int comp = 0; comp < 2; comp++) {
            candMvs[list].v[comp] += MI_MV(candRow, candCol, Mvs, 0, comp);
            candMvs[list].v[comp] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, candMvs[list].v[comp]);
        }
}
static MV2 get_sub_block_warp_mv(const int32_t *warpParams, int plane, int x, int y, int w, int h, int rnd)
{
    int subX = plane ? SEQF(SubsamplingX) : 0, subY = plane ? SEQF(SubsamplingY) : 0;
    long long srcX = (long long)(x + (w >> 1)) << subX;
    long long srcY = (long long)(y + (h >> 1)) << subY;
    long long dstX = warpParams[2] * srcX + warpParams[3] * srcY + warpParams[0];
    long long dstY = warpParams[4] * srcX + warpParams[5] * srcY + warpParams[1];
    MV2 mv;
    if (rnd) {
        mv.v[0] = (int)Round2Signed(dstY - (srcY << K_WARPEDMODEL_PREC_BITS), K_WARPEDMODEL_PREC_BITS - 3);
        mv.v[1] = (int)Round2Signed(dstX - (srcX << K_WARPEDMODEL_PREC_BITS), K_WARPEDMODEL_PREC_BITS - 3);
    } else {
        mv.v[0] = (int)((dstY - (srcY << K_WARPEDMODEL_PREC_BITS)) >> (K_WARPEDMODEL_PREC_BITS - 3));
        mv.v[1] = (int)((dstX - (srcX << K_WARPEDMODEL_PREC_BITS)) >> (K_WARPEDMODEL_PREC_BITS - 3));
    }
    mv.v[0] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv.v[0]);
    mv.v[1] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv.v[1]);
    return mv;
}
/* 7.12.2.2 */
static MV2 get_warp_motion_vector(const int32_t *params, int precision)
{
    int bw = BlockW(F(MiSize)), bh = BlockH(F(MiSize));
    long long x = F(MiCol) * 4 + bw / 2 - 1;
    long long y = F(MiRow) * 4 + bh / 2 - 1;
    long long xc = (params[2] - (1ll << K_WARPEDMODEL_PREC_BITS)) * x + params[3] * y + params[0];
    long long yc = params[4] * x + (params[5] - (1ll << K_WARPEDMODEL_PREC_BITS)) * y + params[1];
    int32_t mv[2];
    if (precision == K_MV_PRECISION_EIGHTH_PEL) {
        mv[0] = (int)Round2Signed(yc, K_WARPEDMODEL_PREC_BITS - 3);
        mv[1] = (int)Round2Signed(xc, K_WARPEDMODEL_PREC_BITS - 3);
    } else {
        mv[0] = (int)(Round2Signed(yc, K_WARPEDMODEL_PREC_BITS - 2) * 2);
        mv[1] = (int)(Round2Signed(xc, K_WARPEDMODEL_PREC_BITS - 2) * 2);
    }
    mv[0] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv[0]);
    mv[1] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv[1]);
    mv[0] = av2_clamp_mv_row(mv[0]);
    mv[1] = av2_clamp_mv_col(mv[1]);
    if (precision < K_MV_PRECISION_HALF_PEL) av2_lower_mv_precision(mv, precision);
    MV2 r = {{mv[0], mv[1]}};
    return r;
}

/* find_mode_ctx (7.11) */
static int NewMvCount, R_WarpMvCount, R_WarpSampleFound[2], R_ExtendDeltaRow, R_ExtendDeltaCol, R_NewMvContext;
static int has_newmv(int m)
{
    return m == K_NEWMV || m == K_NEW_NEWMV || m == K_NEAR_NEWMV || m == K_NEW_NEARMV || m == K_WARP_NEWMV ||
           m == K_JOINT_NEWMV;
}
static int has_newmv_for_list(int candMode, int refList)
{
    if (candMode == K_NEW_NEWMV || candMode == K_NEWMV) return 1;
    if (refList == 0) return candMode == K_NEW_NEARMV || candMode == K_JOINT_NEWMV;
    return candMode == K_NEAR_NEWMV;
}
static int scan_point_ctx(int deltaRow, int deltaCol, int isCompound)
{
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol;
    int found = 0;
    if (is_inside(mvRow, mvCol)) {
        if (MI_U8(mvRow, mvCol, IsInters)) {
            int candMode = MI_U8(mvRow, mvCol, YModes);
            if (isCompound == 0) {
                for (int candList = 0; candList < 2 - F(use_intrabc); candList++) {
                    if (MI_RF(mvRow, mvCol, candList) == RefFrame(0)) {
                        if (has_newmv_for_list(candMode, candList)) NewMvCount = Min(3, NewMvCount + 1);
                        found = 1;
                        break;
                    }
                }
            } else {
                if (MI_RF(mvRow, mvCol, 0) == K_TIP_FRAME && F(ClosestPast) == RefFrame(0) &&
                    F(ClosestFuture) == RefFrame(1))
                    found = 1;
                if (MI_RF(mvRow, mvCol, 0) == RefFrame(0) && MI_RF(mvRow, mvCol, 1) == RefFrame(1)) found = 1;
                if (found > 0)
                    if (has_newmv(candMode)) NewMvCount = Min(3, NewMvCount + found);
            }
        }
    }
    return found > 0;
}
static void scan_point_warp_ctx(int deltaRow, int deltaCol)
{
    int isSbBorder = isSbBorderF();
    if (deltaRow < 0 && isSbBorder) deltaCol -= F(MiCol) & 1;
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol;
    if (is_inside(mvRow, mvCol) && written(mvRow, mvCol) && MI_U8(mvRow, mvCol, IsInters) == 1) {
        if (MI_RF(mvRow, mvCol, 0) == RefFrame(0) || MI_RF(mvRow, mvCol, 1) == RefFrame(0)) {
            if (!R_WarpSampleFound[0]) {
                R_ExtendDeltaRow = deltaRow;
                R_ExtendDeltaCol = deltaCol;
            }
            R_WarpSampleFound[0] = 1;
            if (MI_U8(mvRow, mvCol, MotionModes) >= K_LOCALWARP) R_WarpMvCount++;
        }
        if (MI_RF(mvRow, mvCol, 0) == RefFrame(1) || MI_RF(mvRow, mvCol, 1) == RefFrame(1)) R_WarpSampleFound[1] = 1;
    }
}
static void r_find_mode_ctx(int isCompound)
{
    NewMvCount = 0;
    R_WarpMvCount = 0;
    R_WarpSampleFound[0] = R_WarpSampleFound[1] = 0;
    R_ExtendDeltaRow = F(ExtendDeltaRow);
    R_ExtendDeltaCol = F(ExtendDeltaCol);
    int bw4 = Num4W(F(MiSize)), bh4 = Num4H(F(MiSize));
    int isSbBorder = isSbBorderF();
    scan_point_warp_ctx(bh4 - 1, -1);
    int leftA = scan_point_ctx(bh4 - 1, -1, isCompound);
    scan_point_warp_ctx(-1, isSbBorder ? Max(0, bw4 - 2) : bw4 - 1);
    int aboveA = scan_point_ctx(-1, bw4 - 1, isCompound);
    scan_point_warp_ctx(0, -1);
    int leftB = scan_point_ctx(0, -1, isCompound);
    if (bw4 >= (isSbBorder ? 4 : 2)) scan_point_warp_ctx(-1, 0);
    int aboveB = scan_point_ctx(-1, 0, isCompound);
    int nearestMatch = ((aboveA || aboveB) ? 1 : 0) + ((leftA || leftB) ? 1 : 0);
    R_NewMvContext = nearestMatch + ((NewMvCount > 0) ? 2 : 0);
}

/* find_mv_stack (7.12.2) */
#define MAXS 6
static MV2 RefStackMv[MAXS][2];
static int WeightStack[MAXS], RefStackCwp[MAXS], RefStackRowOffset[MAXS], RefStackColOffset[MAXS];
static int NumMvFound, NumWarpFound, SingleMvCount, DerivedMvCount, PruneCount, SinglePruneCount,
    DerivedPruneCount;
static MV2 GlobalMvs[2], DerivedStackMv[4][2], SingleMv[4];
static int SingleRefFrame[4];
static int32_t WarpParamStack[4][6];
static int CornersFound, CornerPts[3][2];
static MV2 CornerMvs[3];
static int eqmv(MV2 a, MV2 b) { return a.v[0] == b.v[0] && a.v[1] == b.v[1]; }
static MV2 mi_mv(int r, int c, int sub, int l)
{
    MV2 m;
    if (sub) { m.v[0] = MI_MV(r, c, SubMvs, l, 0); m.v[1] = MI_MV(r, c, SubMvs, l, 1); }
    else { m.v[0] = MI_MV(r, c, Mvs, l, 0); m.v[1] = MI_MV(r, c, Mvs, l, 1); }
    return m;
}
static int GmType(int i) { return FA(GmType, i); }
static const int32_t *gm_params(int i) { return (const int32_t *)(ctx + AV2D_gm_params + 24 * i); }

static void insert_warp_candidate(const int32_t *params)
{
    if (NumWarpFound >= K_MAX_WARP_REF_CANDIDATES) return;
    for (int i = 0; i < 6; i++) WarpParamStack[NumWarpFound][i] = params[i];
    NumWarpFound++;
}
static MV2 get_warp_motion_vector_xy_pos(const int32_t *mat, int posRow, int posCol)
{
    long long y = posRow * 4, x = posCol * 4;
    long long xc = (mat[2] * x + mat[3] * y + mat[0]) - (x << K_WARPEDMODEL_PREC_BITS);
    long long yc = (mat[4] * x + mat[5] * y + mat[1]) - (y << K_WARPEDMODEL_PREC_BITS);
    MV2 mv;
    mv.v[0] = (int)Round2Signed(yc, K_WARPEDMODEL_PREC_BITS - 3);
    mv.v[1] = (int)Round2Signed(xc, K_WARPEDMODEL_PREC_BITS - 3);
    mv.v[0] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv.v[0]);
    mv.v[1] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, mv.v[1]);
    mv.v[0] = av2_clamp_mv_row(mv.v[0]);
    mv.v[1] = av2_clamp_mv_col(mv.v[1]);
    return mv;
}
static void warp_corner(int deltaRow, int deltaCol, int adjustCol)
{
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol, mvCol2;
    int isSbBorder = isSbBorderF();
    deltaCol += adjustCol;
    if (deltaRow < 0 && isSbBorder)
        mvCol2 = (F(MiCol) - (F(MiCol) & 1)) + (deltaCol - (deltaCol & 1));
    else
        mvCol2 = F(MiCol) + deltaCol;
    if (isSbBorder && deltaCol == 0 && Num4W(F(MiSize)) <= 2) return;
    for (int ref = 0; ref < 2; ref++) {
        if (is_inside(mvRow, mvCol2) && written(mvRow, mvCol2) && MI_U8(mvRow, mvCol2, IsInters) == 1 &&
            MI_RF(mvRow, mvCol2, ref) == RefFrame(0)) {
            CornerPts[CornersFound][0] = (mvRow + 1) * 4;
            CornerPts[CornersFound][1] = (mvCol + 1) * 4;
            if (MI_U8(mvRow, mvCol2, MotionModes) >= K_LOCALWARP) {
                if (ref > 0) return;
                CornerMvs[CornersFound] = get_warp_motion_vector_xy_pos(warp_at(mvRow, mvCol2, ref), mvRow + 1, mvCol + 1);
            } else {
                CornerMvs[CornersFound] = mi_mv(mvRow, mvCol2, 1, ref);
            }
            CornersFound++;
            return;
        }
    }
}
static void generate_points_from_corners(int iter)
{
    int bw4 = Num4W(F(MiSize)), bh4 = Num4H(F(MiSize));
    CornersFound = 0;
    warp_corner(-1, -1, iter);
    warp_corner(-1, bw4 - 1, iter);
    warp_corner(bh4 - 1, -1, 0);
    if (CornersFound != 3) return;
    int allMvsSame = 1, neg = 0;
    long long refPts[3][2];
    for (int n = 0; n < CornersFound; n++)
        for (int c = 0; c < 2; c++) {
            refPts[n][c] = ((long long)CornerPts[n][c] << K_WARPEDMODEL_PREC_BITS) +
                           ((long long)CornerMvs[n].v[c] << K_GM_TRANS_ONLY_PREC_DIFF);
            if (CornerMvs[n].v[c] != CornerMvs[0].v[c]) allMvsSame = 0;
            if (refPts[n][c] < 0) neg = 1;
        }
    if (allMvsSame || neg) return;
    int widthLog2 = av2_mi_width_log2[F(MiSize)] + 2, heightLog2 = av2_mi_height_log2[F(MiSize)] + 2;
    long long y0 = CornerPts[0][0], x0 = CornerPts[0][1];
    int32_t wmmat[6] = {0, 0, 0, 0, 0, 0};
    wmmat[2] = (int32_t)((refPts[1][1] - refPts[0][1]) >> widthLog2);
    wmmat[4] = (int32_t)((refPts[1][0] - refPts[0][0]) >> widthLog2);
    wmmat[3] = (int32_t)((refPts[2][1] - refPts[0][1]) >> heightLog2);
    wmmat[5] = (int32_t)((refPts[2][0] - refPts[0][0]) >> heightLog2);
    long long wmmat0 = refPts[0][1] - wmmat[2] * x0 - wmmat[3] * y0;
    long long wmmat1 = refPts[0][0] - wmmat[4] * x0 - wmmat[5] * y0;
    av2_reduce_warp_model(wmmat);
    long long hi = K_WARPEDMODEL_TRANS_CLAMP - (1 << K_WARP_PARAM_REDUCE_BITS);
    wmmat[0] = (int32_t)Clip3(-K_WARPEDMODEL_TRANS_CLAMP, hi, wmmat0);
    wmmat[1] = (int32_t)Clip3(-K_WARPEDMODEL_TRANS_CLAMP, hi, wmmat1);
    cv[CV_CORNERS]++;
    insert_warp_candidate(wmmat);
}
static MV2 get_mv(int mvRow, int mvCol, int refList, int candList)
{
    int candMode = MI_U8(mvRow, mvCol, YModes);
    int candSize = *(uint8_t *)(mip(mvRow, mvCol) + MI_MiSizes + F(PlaneStart));
    int candRefFrame = MI_RF(mvRow, mvCol, candList);
    int large = Min(BlockW(candSize), BlockH(candSize)) >= 8;
    if (refList >= 0 && (candMode == K_GLOBALMV || candMode == K_GLOBAL_GLOBALMV) && candRefFrame != K_TIP_FRAME &&
        GmType(candRefFrame) > K_IDENTITY && large)
        return GlobalMvs[refList];
    return mi_mv(mvRow, mvCol, 1, candList);
}
static int comp_mv_in_stack(MV2 (*mvStack)[2], int count, MV2 l0, MV2 l1)
{
    if (DerivedPruneCount < K_MAX_DR_PR_NUM)
        for (int i = 0; i < count; i++) {
            DerivedPruneCount++;
            if (eqmv(mvStack[i][0], l0) && eqmv(mvStack[i][1], l1)) return 1;
        }
    return 0;
}
static void search_stack(int mvRow, int mvCol, int weight, int candList)
{
    MV2 candMv = get_mv(mvRow, mvCol, 0, candList);
    int candMvFound = 0;
    if (PruneCount < K_MAX_PR_NUM)
        for (int idx = 0; idx < NumMvFound; idx++) {
            PruneCount++;
            if (eqmv(candMv, RefStackMv[idx][0])) {
                WeightStack[idx] += weight;
                cv[CV_SEARCH_W]++;
                candMvFound = 1;
                break;
            }
        }
    if (!candMvFound && NumMvFound < MAXS) {
        RefStackMv[NumMvFound][0] = candMv;
        RefStackRowOffset[NumMvFound] = mvRow - F(MiRow);
        cv[CV_SEARCH_ADD]++;
        RefStackColOffset[NumMvFound] = mvCol - F(MiCol);
        WeightStack[NumMvFound] = weight;
        NumMvFound++;
    }
}
static void compound_search_stack(int mvRow, int mvCol, int weight)
{
    MV2 candMvs[2] = {mi_mv(mvRow, mvCol, 1, 0), mi_mv(mvRow, mvCol, 1, 1)};
    int candCwp = MI_U8(mvRow, mvCol, CwpIdxs);
    int candMode = MI_U8(mvRow, mvCol, YModes);
    int candSize = *(uint8_t *)(mip(mvRow, mvCol) + MI_MiSizes + F(PlaneStart));
    int large = Min(BlockW(candSize), BlockH(candSize)) >= 8;
    if (large && candMode == K_GLOBAL_GLOBALMV)
        for (int refList = 0; refList < 2; refList++)
            if (GmType(RefFrame(refList)) > K_IDENTITY) candMvs[refList] = GlobalMvs[refList];
    int candMvFound = 0;
    if (PruneCount < K_MAX_PR_NUM)
        for (int idx = 0; idx < NumMvFound; idx++) {
            PruneCount++;
            if (eqmv(candMvs[0], RefStackMv[idx][0]) && eqmv(candMvs[1], RefStackMv[idx][1])) {
                WeightStack[idx] += weight;
                candMvFound = 1;
                break;
            }
        }
    if (!candMvFound && NumMvFound < MAXS) {
        RefStackMv[NumMvFound][0] = candMvs[0];

        RefStackMv[NumMvFound][1] = candMvs[1];
        RefStackCwp[NumMvFound] = candCwp;
        cv[CV_CSEARCH]++;
        WeightStack[NumMvFound] = weight;
        RefStackRowOffset[NumMvFound] = mvRow - F(MiRow);
        RefStackColOffset[NumMvFound] = mvCol - F(MiCol);
        NumMvFound++;
    }
}
static MV2 trajdiff(MV2 a, MV2 b, MV2 c)
{
    MV2 r;
    for (int k = 0; k < 2; k++) r.v[k] = (int)Clip3(MV_LOW + 1, MV_UPP - 1, (long long)a.v[k] + b.v[k] - c.v[k]);
    return r;
}
static void compound_add_derived(int mvRow, int mvCol)
{
    if (SEQF(enable_mv_traj) && F(use_ref_frame_mvs) && RefFrame(0) != RefFrame(1)) {
        for (int list = 0; list < 2; list++) {
            int candRef = MI_RF(mvRow, mvCol, list);
            if (is_inter_ref_frame(candRef) && candRef != K_TIP_FRAME) {
                MV2 candMv = get_mv(mvRow, mvCol, -1, list);
                int trajY8 = F(MiRow) >> 1, trajX8 = F(MiCol) >> 1;
                if (W_TVALID(candRef, trajY8, trajX8) && W_TVALID(RefFrame(0), trajY8, trajX8) &&
                    W_TVALID(RefFrame(1), trajY8, trajX8)) {
                    MV2 trajCandMv = traj_mv(candRef, trajY8, trajX8);
                    MV2 t0 = traj_mv(RefFrame(0), trajY8, trajX8), t1 = traj_mv(RefFrame(1), trajY8, trajX8);
                    MV2 c0 = trajdiff(candMv, t0, trajCandMv), c1 = trajdiff(candMv, t1, trajCandMv);
                    if (DerivedMvCount < K_MAX_DR_STACK_SIZE && !comp_mv_in_stack(DerivedStackMv, DerivedMvCount, c0, c1)) {
                        DerivedStackMv[DerivedMvCount][0] = c0;
                        cv[CV_CDERIV_TRAJ]++;
                        DerivedStackMv[DerivedMvCount][1] = c1;
                        DerivedMvCount++;
                    }
                }
            }
        }
    }
    int candRefIdx0, candRefIdx1;
    if (MI_RF(mvRow, mvCol, 0) == RefFrame(0) || MI_RF(mvRow, mvCol, 1) == RefFrame(0)) {
        candRefIdx0 = 0;
        candRefIdx1 = 1;
    } else if (MI_RF(mvRow, mvCol, 0) == RefFrame(1) || MI_RF(mvRow, mvCol, 1) == RefFrame(1)) {
        candRefIdx0 = 1;
        candRefIdx1 = 0;
    } else
        return;
    int candList = MI_RF(mvRow, mvCol, 0) == RefFrame(candRefIdx0) ? 0 : 1;
    MV2 candMv = get_mv(mvRow, mvCol, candRefIdx0, candList);
    for (int candIdx = 0; candIdx < SingleMvCount && DerivedMvCount < K_MAX_DR_STACK_SIZE; candIdx++) {
        if (SingleRefFrame[candIdx] == RefFrame(candRefIdx1)) {
            MV2 l0Mv = candRefIdx0 == 0 ? candMv : SingleMv[candIdx];
            MV2 l1Mv = candRefIdx0 == 1 ? candMv : SingleMv[candIdx];
            if (!comp_mv_in_stack(DerivedStackMv, DerivedMvCount, l0Mv, l1Mv)) {
                DerivedStackMv[DerivedMvCount][0] = l0Mv;
                cv[CV_CDERIV_SINGLE]++;
                DerivedStackMv[DerivedMvCount][1] = l1Mv;
                DerivedMvCount++;
            }
            break;
        }
    }
    if (SinglePruneCount < K_MAX_DR_PR_NUM)
        for (int candIdx = 0; candIdx < SingleMvCount; candIdx++) {
            SinglePruneCount++;
            if (SingleRefFrame[candIdx] == RefFrame(candRefIdx0) && eqmv(SingleMv[candIdx], candMv)) return;
        }
    if (SingleMvCount < K_MAX_DR_STACK_SIZE) {
        SingleRefFrame[SingleMvCount] = RefFrame(candRefIdx0);
        SingleMv[SingleMvCount] = candMv;
        SingleMvCount++;
    }
}
static void derive_ref_mv_candidate_from_tip_mode(int candRow, int candCol, int weight)
{
    cv[CV_TIP_CAND2]++;
    MV2 candMvs[2];
    get_tip_cand(candRow, candCol, candMvs);
    int candMvFound = 0;
    if (PruneCount < K_MAX_PR_NUM)
        for (int idx = 0; idx < NumMvFound; idx++) {
            PruneCount++;
            if (eqmv(candMvs[0], RefStackMv[idx][0]) && eqmv(candMvs[1], RefStackMv[idx][1])) {
                WeightStack[idx] += weight;
                candMvFound = 1;
                break;
            }
        }
    if (!candMvFound && NumMvFound < MAXS) {
        RefStackMv[NumMvFound][0] = candMvs[0];
        RefStackMv[NumMvFound][1] = candMvs[1];
        RefStackCwp[NumMvFound] = K_CWP_EQUAL;
        WeightStack[NumMvFound] = weight;
        NumMvFound++;
    }
}
static void single_add_derived(int mvRow, int mvCol, int candList)
{
    MV2 candMv;
    int candRef;
    if (MI_RF(mvRow, mvCol, 0) == K_TIP_FRAME) {
        MV2 candMvs[2];
        get_tip_cand(mvRow, mvCol, candMvs);
        candMv = candMvs[candList];
        candRef = candList ? F(ClosestFuture) : F(ClosestPast);
    } else {
        candMv = get_mv(mvRow, mvCol, -1, candList);
        candRef = MI_RF(mvRow, mvCol, candList);
    }
    int curDist = FA(FrameDistance, RefFrame(0)), candDist = FA(FrameDistance, candRef);
    int haveProj = 0;
    MV2 projCandMv;
    if (F(use_ref_frame_mvs) && SEQF(enable_mv_traj)) {
        int trajY8 = F(MiRow) >> 1, trajX8 = F(MiCol) >> 1;
        if (W_TVALID(RefFrame(0), trajY8, trajX8) && W_TVALID(candRef, trajY8, trajX8)) {
            projCandMv = trajdiff(candMv, traj_mv(RefFrame(0), trajY8, trajX8), traj_mv(candRef, trajY8, trajX8));
            cv[CV_SDERIV_TRAJ]++;
            haveProj = 1;
        }
    }
    if (!haveProj && ((curDist > 0 && candDist > 0) || (curDist < 0 && candDist < 0))) {
        projCandMv = get_mv_projection(candMv, Abs(curDist), Abs(candDist));
        cv[CV_SDERIV_PROJ]++;
        haveProj = 1;
    }
    if (haveProj) {
        if (DerivedPruneCount < K_MAX_DR_PR_NUM)
            for (int i = 0; i < DerivedMvCount; i++) {
                DerivedPruneCount++;
                if (eqmv(DerivedStackMv[i][0], projCandMv)) return;
            }
        if (DerivedMvCount < K_MAX_DR_STACK_SIZE) {
            DerivedStackMv[DerivedMvCount][0] = projCandMv;
            DerivedMvCount++;
        }
    }
}
static void derive_single_tip(int candRow, int candCol, int weight, int candList)
{
    cv[CV_TIP_CAND1]++;
    MV2 candMvs[2];
    get_tip_cand(candRow, candCol, candMvs);
    int candMvFound = 0;
    if (PruneCount < K_MAX_PR_NUM)
        for (int idx = 0; idx < NumMvFound; idx++) {
            PruneCount++;
            if (eqmv(candMvs[candList], RefStackMv[idx][0])) {
                WeightStack[idx] += weight;
                candMvFound = 1;
                break;
            }
        }
    if (!candMvFound && NumMvFound < MAXS) {
        RefStackMv[NumMvFound][0] = candMvs[candList];
        WeightStack[NumMvFound] = weight;
        NumMvFound++;
    }
}
static void tip_add_derived(int mvRow, int mvCol)
{
    MV2 s0 = mi_mv(mvRow, mvCol, 1, 0), s1 = mi_mv(mvRow, mvCol, 1, 1);
    MV2 linearMv = {{s0.v[0] - s1.v[0], s0.v[1] - s1.v[1]}};
    int refOffset, pastOffset, futureOffset;
    get_tip_offsets(&refOffset, &pastOffset, &futureOffset);
    MV2 projMv = get_mv_projection(linearMv, pastOffset, refOffset);
    cv[CV_TIP_DERIV]++;
    MV2 derivedMv = {{(int)Clip3(MV_LOW + 1, MV_UPP - 1, (long long)s0.v[0] - projMv.v[0]),
                      (int)Clip3(MV_LOW + 1, MV_UPP - 1, (long long)s0.v[1] - projMv.v[1])}};
    if (DerivedPruneCount < K_MAX_DR_PR_NUM)
        for (int i = 0; i < DerivedMvCount; i++) {
            DerivedPruneCount++;
            if (eqmv(DerivedStackMv[i][0], derivedMv)) return;
        }
    if (DerivedMvCount < K_MAX_DR_STACK_SIZE) {
        DerivedStackMv[DerivedMvCount][0] = derivedMv;
        DerivedMvCount++;
    }
}
static int is_derivable_ref_frame(int r0, int rl) { return r0 == K_TIP_FRAME || is_inter_ref_frame(rl); }
static void add_ref_mv(int mvRow, int mvCol, int isCompound, int weight)
{
    if (MI_U8(mvRow, mvCol, IsInters) == 0) return;
    int c0 = MI_RF(mvRow, mvCol, 0), c1 = MI_RF(mvRow, mvCol, 1);
    if (isCompound == 0) {
        for (int candList = 0; candList <= 1 - F(use_intrabc); candList++) {
            int cl = MI_RF(mvRow, mvCol, candList);
            if (cl == RefFrame(0))
                search_stack(mvRow, mvCol, weight, candList);
            else if (c0 == K_TIP_FRAME && RefFrame(0) == (candList ? F(ClosestFuture) : F(ClosestPast)))
                derive_single_tip(mvRow, mvCol, weight, candList);
            else if (candList == 0 && RefFrame(0) == K_TIP_FRAME && F(ClosestPast) == c0 && F(ClosestFuture) == c1)
                tip_add_derived(mvRow, mvCol);
            else if (F(use_intrabc) == 0 && is_derivable_ref_frame(c0, cl) && RefFrame(0) != K_TIP_FRAME)
                single_add_derived(mvRow, mvCol, candList);
        }
    } else {
        if (c0 == K_TIP_FRAME && RefFrame(0) == F(ClosestPast) && RefFrame(1) == F(ClosestFuture))
            derive_ref_mv_candidate_from_tip_mode(mvRow, mvCol, weight);
        else if (c0 == RefFrame(0) && c1 == RefFrame(1))
            compound_search_stack(mvRow, mvCol, weight);
        else
            compound_add_derived(mvRow, mvCol);
    }
}
static void scan_point(int deltaRow, int deltaCol, int isCompound)
{
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol;
    if (deltaRow < 0 && isSbBorderF()) {
        mvCol = (mvCol >> 1) << 1;
        deltaCol = mvCol - F(MiCol);
    }
    int weight;
    if (deltaRow == -1 && deltaCol == -1)
        weight = 0;
    else if (deltaCol < -1)
        weight = 0;
    else
        weight = 1;
    if (is_inside(mvRow, mvCol) && written(mvRow, mvCol)) {
        if (MI_U8(mvRow, mvCol, IsInters) == 1 && F(DeriveWrl) == 1 &&
            MI_U8(mvRow, mvCol, MotionModes) >= K_LOCALWARP && MI_RF(mvRow, mvCol, 0) == RefFrame(0))
            insert_warp_candidate(warp_at(mvRow, mvCol, 0));
        if (NumMvFound >= MAXS) return;
        add_ref_mv(mvRow, mvCol, isCompound, weight);
    }
}
static void scan_point_if_valid(int deltaRow, int deltaCol, int isCompound)
{
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol, mvOtherCol = F(MiCol) - 1;
    if (is_inside(mvRow, mvCol) && MI_U16(mvRow, mvCol, MiColBase) != MI_U16(mvRow, mvOtherCol, MiColBase))
        scan_point(deltaRow, deltaCol, isCompound);
}
static MV2 get_motion_field_mv(int dst, int y8, int x8)
{
    if (W_TVALID(dst, y8, x8)) return traj_mv(dst, y8, x8);
    int refToDst = get_relative_dist(F(OrderHint), OrderHints(dst));
    return get_mv_projection(mf_mv(y8, x8), refToDst, W_OFFSET(y8, x8));
}
static void add_tpl_ref_mv(int deltaRow, int deltaCol, int isCompound)
{
    if (NumMvFound >= MAXS) return;
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol;
    if (!is_inside(mvRow, mvCol)) return;
    int x8 = mvCol >> 1, y8 = mvRow >> 1;
    if (!W_VALID(y8, x8)) return;
    int idx;
    if (!isCompound) {
        MV2 candMv = get_motion_field_mv(RefFrame(0), y8, x8);
        cv[CV_TPL1]++;
        if (PruneCount >= K_MAX_PR_NUM)
            idx = NumMvFound;
        else
            for (idx = 0; idx < NumMvFound; idx++) {
                PruneCount++;
                if (eqmv(candMv, RefStackMv[idx][0])) break;
            }
        int weight = Abs(get_relative_dist(F(OrderHint), OrderHints(RefFrame(0)))) <= 2 ? 2 : 1;
        if (idx < NumMvFound)
            WeightStack[idx] += weight;
        else {
            RefStackMv[NumMvFound][0] = candMv;
            WeightStack[NumMvFound] = weight;
            NumMvFound += 1;
        }
    } else {
        MV2 c0 = get_motion_field_mv(RefFrame(0), y8, x8), c1 = get_motion_field_mv(RefFrame(1), y8, x8);
        cv[CV_TPL2]++;
        if (PruneCount >= K_MAX_PR_NUM)
            idx = NumMvFound;
        else
            for (idx = 0; idx < NumMvFound; idx++) {
                PruneCount++;
                if (eqmv(c0, RefStackMv[idx][0]) && eqmv(c1, RefStackMv[idx][1])) break;
            }
        if (idx < NumMvFound)
            WeightStack[idx] += 1;
        else {
            RefStackMv[NumMvFound][0] = c0;
            RefStackMv[NumMvFound][1] = c1;
            WeightStack[NumMvFound] = 1;
            RefStackCwp[NumMvFound] = K_CWP_EQUAL;

            NumMvFound += 1;
        }
    }
}
static void temporal_scan(int isCompound)
{
    int bw4 = Num4W(F(MiSize)), bh4 = Num4H(F(MiSize));
    int stepW4 = bw4 >= 16 ? 4 : 2, stepH4 = bh4 >= 16 ? 4 : 2;
    int startMvFound = NumMvFound;
    int rowEnd = Min(bh4, 16), colEnd = Min(bw4, 16);
    int deltaRow = rowEnd - stepH4, deltaCol = colEnd - stepW4;
    if (deltaRow >= 0 && deltaCol >= 0) add_tpl_ref_mv(deltaRow, deltaCol, isCompound);
    if ((rowEnd >= 3 * stepH4 || colEnd >= 3 * stepW4) && startMvFound == NumMvFound)
        add_tpl_ref_mv(rowEnd >> 1, colEnd >> 1, isCompound);
}
static void swap_stack(int i, int j, int isCompound)
{
    int t;
    t = WeightStack[i]; WeightStack[i] = WeightStack[j]; WeightStack[j] = t;
    t = RefStackCwp[i]; RefStackCwp[i] = RefStackCwp[j]; RefStackCwp[j] = t;
    t = RefStackRowOffset[i]; RefStackRowOffset[i] = RefStackRowOffset[j]; RefStackRowOffset[j] = t;
    t = RefStackColOffset[i]; RefStackColOffset[i] = RefStackColOffset[j]; RefStackColOffset[j] = t;
    for (int list = 0; list < 1 + isCompound; list++) {
        MV2 m = RefStackMv[i][list];
        RefStackMv[i][list] = RefStackMv[j][list];
        RefStackMv[j][list] = m;
    }
}
static void sorting(int start, int end, int isCompound)
{
    int maxWeight = WeightStack[start], maxWeightIdx = start;
    for (int idx = start + 1; idx < end; idx++)
        if (maxWeight < WeightStack[idx]) {
            maxWeight = WeightStack[idx];
            maxWeightIdx = idx;
        }
    if (maxWeightIdx != start) swap_stack(start, maxWeightIdx, isCompound);
    if (maxWeightIdx != start) cv[CV_SORT_SWAP]++;
}
static void insert_mvp_candidate(int isCompound, int yCand, int xCand)
{
    MV2 candMvs[2];
    candMvs[0].v[0] = RefStackMv[yCand][0].v[0];
    candMvs[0].v[1] = RefStackMv[xCand][0].v[1];
    candMvs[1].v[0] = RefStackMv[yCand][1].v[0];
    candMvs[1].v[1] = RefStackMv[xCand][1].v[1];
    if (NumMvFound < MAXS) {
        if (PruneCount < K_MAX_PR_NUM)
            for (int idx = 0; idx < NumMvFound; idx++) {
                PruneCount++;
                int match = eqmv(candMvs[0], RefStackMv[idx][0]);
                if (!isCompound && match) return;
                if (isCompound && match && eqmv(candMvs[1], RefStackMv[idx][1])) return;
            }
        cv[CV_MIX_ADD]++;
        RefStackMv[NumMvFound][0] = candMvs[0];
        RefStackMv[NumMvFound][1] = candMvs[1];
        NumMvFound++;
    }
}
static void add_to_ref_bv(int dx, int dy)
{
    if (NumMvFound < F(max_bvp_drl_bits_minus_1) + 2) {
        cv[CV_BV]++;
        RefStackMv[NumMvFound][0].v[0] = dy * 8;
        RefStackMv[NumMvFound][0].v[1] = dx * 8;
        NumMvFound++;
    }
}
static MV2 clamp2(MV2 m)
{
    m.v[0] = av2_clamp_mv_row(m.v[0]);
    m.v[1] = av2_clamp_mv_col(m.v[1]);
    return m;
}
static int32_t *warp_bank(int ref, int idx) { return (int32_t *)(ctx + AV2D_WarpBankParams + ((size_t)ref * K_WARP_PARAM_BANK_SIZE + idx) * 24); }
static int32_t *rmv_bank(int ref, int idx) { return (int32_t *)(ctx + AV2D_RefMvBankParams + ((size_t)ref * K_REF_MV_BANK_SIZE + idx) * 24); }
static void extra_search(int isCompound)
{
    for (int idx = 0; idx < NumMvFound; idx++)
        for (int list = 0; list < (isCompound ? 2 : 1); list++) RefStackMv[idx][list] = clamp2(RefStackMv[idx][list]);
    if (NumMvFound < MAXS && !F(use_intrabc)) {
        int found = 0;
        if (PruneCount < K_MAX_PR_NUM)
            for (int idx = 0; idx < NumMvFound; idx++) {
                PruneCount++;
                if (eqmv(GlobalMvs[0], RefStackMv[idx][0]))
                    if (!isCompound || eqmv(GlobalMvs[1], RefStackMv[idx][1])) {
                        found = 1;
                        break;
                    }
            }
        if (!found) {
            for (int list = 0; list < (isCompound ? 2 : 1); list++) RefStackMv[NumMvFound][list] = GlobalMvs[list];
            cv[CV_GLOBAL_CAND]++;
            RefStackCwp[NumMvFound] = K_CWP_EQUAL;
            NumMvFound++;
        }
    }
    if (BlockW(F(MiSize)) > 32 && BlockH(F(MiSize)) > 32) {
        int num = NumMvFound;
        if (num > 1) {
            insert_mvp_candidate(isCompound, 0, 1);
            insert_mvp_candidate(isCompound, 1, 0);
        }
        if (num > 2) {
            insert_mvp_candidate(isCompound, 0, 2);
            insert_mvp_candidate(isCompound, 2, 0);
            insert_mvp_candidate(isCompound, 1, 2);
            insert_mvp_candidate(isCompound, 2, 1);
        }
    }
    if (F(DeriveWrl) == 1) {
        int ref = RefFrame(0);
        int c = FA(WarpBankSize, ref), s = FA(WarpBankStart, ref);
        for (int i = c - 1; i >= 0; i--) insert_warp_candidate(warp_bank(ref, (s + i) % K_WARP_PARAM_BANK_SIZE));
        insert_warp_candidate(gm_params(ref));
        for (int i = 0; i < 2; i++) insert_warp_candidate(Default_Warp_Params);
    }
    if (F(use_intrabc) == 1) {
        int sb = F(SbSize), ms = F(MiSize);
        add_to_ref_bv(0, -BlockH(sb));
        add_to_ref_bv(-BlockW(sb) - K_INTRABC_DELAY_PIXELS, 0);
        add_to_ref_bv(0, -BlockH(ms));
        add_to_ref_bv(-BlockW(ms), 0);
    }
}
static int get_rmb_list_index(int r0, int r1)
{
    if (!is_inter_ref_frame(r1) && r0 <= 5) return r0;
    if (r0 == 0 && r1 == 0) return 6;
    if (r0 == 0 && r1 == 1) return 7;
    return 8;
}
static void check_rmb_cand(MV2 candMvs[2], int isCompound, int cwp)
{
    int bw = BlockW(F(MiSize)), bh = BlockH(F(MiSize));
    if (PruneCount < K_MAX_PR_NUM)
        for (int idx = 0; idx < NumMvFound; idx++) {
            PruneCount++;
            if (eqmv(candMvs[0], RefStackMv[idx][0]) && (!isCompound || eqmv(candMvs[1], RefStackMv[idx][1]))) return;
        }
    for (int i = 0; i < 1 + isCompound; i++) {
        int refY = F(MiRow) * 4 + (candMvs[i].v[0] / 8);
        int refX = F(MiCol) * 4 + (candMvs[i].v[1] / 8);
        if (refX <= -bw || refY <= -bh || refX >= F(MiCols) * 4 || refY >= F(MiRows) * 4) return;
    }
    for (int i = 0; i < 1 + isCompound; i++) {
        RefStackMv[NumMvFound][i] = candMvs[i];
        RefStackCwp[NumMvFound] = cwp;
    }
    cv[CV_BANK_ADD]++;
    NumMvFound++;
}
static void fill_mvp_from_ref_mv_bank(int isCompound)
{
    int ref = get_rmb_list_index(RefFrame(0), RefFrame(1));
    int key = isCompound ? RefFrame(0) + (RefFrame(1) + 1) * K_BANK_REFS_PER_FRAME : RefFrame(0);
    int maxRefMvCount = (F(use_intrabc) ? F(max_bvp_drl_bits_minus_1) : F(max_drl_bits_minus_1)) + 2;
    int c = FA(RefMvBankSize, ref), s = FA(RefMvBankStart, ref);
    for (int i = c - 1; i >= 0 && NumMvFound < maxRefMvCount; i--) {
        int idx = (s + i) % K_REF_MV_BANK_SIZE;
        int32_t *p = rmv_bank(ref, idx);
        if (p[1] == key) {
            MV2 candMvs[2] = {{{p[2], p[3]}}, {{p[4], p[5]}}};
            check_rmb_cand(candMvs, isCompound, p[0]);
        }
    }
}
static void fill_mvp_from_derived_smvp(int isCompound)
{
    int maxRefMvCount = (F(use_intrabc) ? F(max_bvp_drl_bits_minus_1) : F(max_drl_bits_minus_1)) + 2;
    if (NumMvFound >= maxRefMvCount) return;
    for (int derivedIdx = 0; derivedIdx < DerivedMvCount; derivedIdx++) {
        int found = 0;
        if (PruneCount < K_MAX_PR_NUM)
            for (int idx = 0; idx < NumMvFound; idx++) {
                PruneCount++;
                int m = 1;
                for (int lst = 0; lst <= isCompound; lst++)
                    if (!eqmv(DerivedStackMv[derivedIdx][lst], RefStackMv[idx][lst])) m = 0;
                if (m) {
                    found = 1;
                    break;
                }
            }
        if (!found && NumMvFound < maxRefMvCount) {
            for (int i = 0; i < 1 + isCompound; i++) RefStackMv[NumMvFound][i] = DerivedStackMv[derivedIdx][i];
            cv[CV_DERIVED_FILL]++;
            RefStackCwp[NumMvFound] = K_CWP_EQUAL;
            NumMvFound++;
        }
    }
}
static MV2 setup_global_mv(int refList)
{
    MV2 mv = {{0, 0}};
    int ref = RefFrame(refList);
    if (ref != K_INTRA_FRAME && ref != K_TIP_FRAME) mv = get_warp_motion_vector(gm_params(ref), F(FrameMvPrecision));
    return mv;
}
static void r_find_mv_stack(int isCompound)
{
    SingleMvCount = DerivedMvCount = PruneCount = SinglePruneCount = DerivedPruneCount = NumWarpFound = 0;
    for (int i = 0; i < MAXS; i++) {
        RefStackRowOffset[i] = RefStackColOffset[i] = 0;
        memset(RefStackMv[i], 0, sizeof RefStackMv[i]);
        RefStackCwp[i] = K_CWP_EQUAL;
        if (i < K_MAX_WARP_REF_CANDIDATES) memcpy(WarpParamStack[i], Default_Warp_Params, 24);
    }
    int bw4 = Num4W(F(MiSize)), bh4 = Num4H(F(MiSize));
    int useTemporal = F(use_ref_frame_mvs) == 1 && !F(use_intrabc) && RefFrame(0) != K_TIP_FRAME &&
                      (F(skip_mode) || RefFrame(0) != RefFrame(1));
    int useTemporalFirst = SEQF(DrlReorder) != K_DRL_REORDER_ALWAYS && F(use_ref_frame_mvs) &&
                           RefFrame(1) == NONE && is_inter_ref_frame(RefFrame(0)) && RefFrame(0) != K_TIP_FRAME &&
                           (F(OrigClosestFuture) == NONE || F(OrigClosestPast) == NONE) &&
                           Abs(get_relative_dist(F(OrderHint), OrderHints(RefFrame(0)))) <= 2;
    int isSbBorder = isSbBorderF();
    NumMvFound = 0;
    GlobalMvs[0] = setup_global_mv(0);
    if (isCompound) GlobalMvs[1] = setup_global_mv(1);
    if (F(DeriveWrl)) generate_points_from_corners(0);
    if (F(DeriveWrl) && NumWarpFound == 0 && bw4 <= 16) generate_points_from_corners(1);
    if (useTemporal && useTemporalFirst) temporal_scan(isCompound);
    scan_point(bh4 - 1, -1, isCompound);
    scan_point(-1, Max(0, bw4 - 1 - isSbBorder), isCompound);
    if (bh4 >= 2) scan_point(0, -1, isCompound);
    if (bw4 >= (isSbBorder ? 4 : 2)) scan_point(-1, 0, isCompound);
    if (bh4 <= 16) scan_point(bh4, -1, isCompound);
    if (bw4 <= 16) scan_point(-1, isSbBorder ? Max(2, bw4) : bw4, isCompound);
    if (useTemporal && !useTemporalFirst) temporal_scan(isCompound);
    scan_point(-1, -1 - isSbBorder, isCompound);
    int numNearest = NumMvFound;
    {
        int deltaCol = -3;
        if (Num4W(F(MiSize)) == 1) deltaCol += F(MiCol) & 1;
        scan_point_if_valid(bh4 - 1, deltaCol, isCompound);
        if (bh4 > 1) scan_point_if_valid(0, deltaCol, isCompound);
    }
    int useSort = SEQF(DrlReorder) == K_DRL_REORDER_ALWAYS ||
                  (SEQF(DrlReorder) == K_DRL_REORDER_CONSTRAINT && !useTemporalFirst && numNearest >= 4);
    if (useSort) sorting(0, numNearest, isCompound);
    if (isCompound == 1) fill_mvp_from_derived_smvp(isCompound);
    if (SEQF(enable_refmvbank) == 1) fill_mvp_from_ref_mv_bank(isCompound);
    if (isCompound == 0) fill_mvp_from_derived_smvp(isCompound);
    extra_search(isCompound);
    if (F(use_intrabc) == 0)
        for (int list = 0; list < (isCompound ? 2 : 1); list++)
            for (int idx = 0; idx < NumMvFound; idx++) RefStackMv[idx][list] = clamp2(RefStackMv[idx][list]);
}

/* find warp samples (7.12.3) */
static int R_NumSamples, R_CandList[8][4];
static int above_sample_stored(int deltaCol)
{
    if (!is_inside(F(MiRow) - 1, F(MiCol) + deltaCol)) return 0;
    if (!isSbBorderF()) return 1;
    if ((F(MiCol) + deltaCol) % 2 == 0) return 1;
    int srcW4 = Num4W(*(uint8_t *)(mip(F(MiRow) - 1, F(MiCol) + deltaCol) + MI_MiSizes));
    if (srcW4 == 1) return 0;
    return F(MiCol) + deltaCol + 1 < F(MiCols);
}
static void add_sample(int ref, int deltaRow, int deltaCol)
{
    if (R_NumSamples >= K_LEAST_SQUARES_SAMPLES_MAX) return;
    int mvRow = F(MiRow) + deltaRow, mvCol = F(MiCol) + deltaCol;
    if (!written(mvRow, mvCol)) return;
    for (int list = 0; list < 2; list++) {
        if (MI_RF(mvRow, mvCol, list) == RefFrame(ref)) {
            int candSz = *(uint8_t *)(mip(mvRow, mvCol) + MI_MiSizes + F(PlaneStart));
            int candW4 = Num4W(candSz), candH4 = Num4H(candSz);
            int candRow = MI_U16(mvRow, mvCol, MiRowBase), candCol = MI_U16(mvRow, mvCol, MiColBase);
            int midY = candRow * 4 + candH4 * 2 - 1, midX = candCol * 4 + candW4 * 2 - 1;
            R_CandList[R_NumSamples][0] = midY * 8;
            R_CandList[R_NumSamples][1] = midX * 8;
            R_CandList[R_NumSamples][2] = midY * 8 + MI_MV(candRow, candCol, Mvs, list, 0);
            R_CandList[R_NumSamples][3] = midX * 8 + MI_MV(candRow, candCol, Mvs, list, 1);
            R_NumSamples++;
            cv[CV_SAMPLES]++;
            if (R_NumSamples >= K_LEAST_SQUARES_SAMPLES_MAX) return;
        }
    }
}
static void r_find_warp_samples(int ref)
{
    R_NumSamples = 0;
    int w4 = Num4W(F(MiSize)), h4 = Num4H(F(MiSize));
    int doTopLeft = 1, doTopRight = 1, i, srcW, srcH;
    if (F(AvailU)) {
        int colOffset = MI_U16(F(MiRow) - 1, F(MiCol), MiColBase) - F(MiCol);
        if (colOffset < 0) doTopLeft = 0;
        for (i = colOffset; i < Min(w4, F(MiCols) - F(MiCol)); i += srcW) {
            int srcSize = *(uint8_t *)(mip(F(MiRow) - 1, F(MiCol) + i) + MI_MiSizes);
            srcW = Num4W(srcSize);
            if (above_sample_stored(i)) add_sample(ref, -1, i);
        }
        doTopRight = (i == w4) && i < (F(MiCols) - F(MiCol));
    }
    if (F(AvailL)) {
        int rowOffset = MI_U16(F(MiRow), F(MiCol) - 1, MiRowBase) - F(MiRow);
        if (rowOffset < 0) doTopLeft = 0;
        for (i = rowOffset; i < Min(h4, F(MiRows) - F(MiRow)); i += srcH) {
            int srcSize = *(uint8_t *)(mip(F(MiRow) + i, F(MiCol) - 1) + MI_MiSizes);
            srcH = Num4H(srcSize);
            add_sample(ref, i, -1);
        }
    }
    if (doTopLeft && above_sample_stored(-1)) add_sample(ref, -1, -1);
    if (doTopRight && w4 <= 16 && above_sample_stored(w4)) add_sample(ref, -1, w4);
}

/* motion field motion vector storage (7.22) into a C copy of MfMvs /
 * MfRefFrames */
static int16_t R_MfMvs[H8M + 1][W8M + 1][2][2];
static int8_t R_MfRef[H8M + 1][W8M + 1][2];
static uint8_t R_MfTouched[H8M + 1][W8M + 1];
static int is_global_mv_cand(int candMode, int candSize, int candRef)
{
    int large = Min(BlockW(candSize), BlockH(candSize)) >= 8;
    return (candMode == K_GLOBALMV || candMode == K_GLOBAL_GLOBALMV) && GmType(candRef) > K_IDENTITY && large;
}
static int32_t refine_mv(int i4, int j4, int l, int c) { return *(int32_t *)(ctx + AV2D_RefineMvs + (i4 * 64 + j4) * 16 + l * 8 + c * 4); }
static int32_t mv_delta(int i4, int j4, int l, int c) { return *(int32_t *)(ctx + AV2D_MvDeltas + (i4 * 64 + j4) * 16 + l * 8 + c * 4); }
static void r_storage(int r, int c, int bSize, int mvMethod)
{
    if (SEQF(enable_ref_frame_mvs) == 0) return;
    int bw4 = Num4W(bSize), bh4 = Num4H(bSize);
    int n = (bw4 <= 2 && bh4 <= 2 && F(TipFrameMode) != K_TIP_FRAME_AS_OUTPUT) ? 4 : 8;
    bw4 = Min(F(MiCols) - c, bw4);
    bh4 = Min(F(MiRows) - r, bh4);
    int refIdx0 = MI_RF(r, c, 0), refIdx1 = MI_RF(r, c, 1);
    int isWedge = is_inter_ref_frame(refIdx0) && is_inter_ref_frame(refIdx1) && refIdx0 != K_TIP_FRAME &&
                  F(compound_type) == K_COMPOUND_WEDGE;
    int tipPred = refIdx0 == K_TIP_FRAME;
    if (tipPred) {
        refIdx0 = F(ClosestPast);
        refIdx1 = F(ClosestFuture);
    }
    if ((tipPred || F(TipFrameMode) == K_TIP_FRAME_AS_OUTPUT) && Tip_Weighting_Factor[F(tip_global_wtd_index)] == 16)
        refIdx1 = NONE;
    for (int i8 = 0; i8 < (int)Round2(bh4, 1); i8++)
        for (int j8 = 0; j8 < (int)Round2(bw4, 1); j8++) {
            int allowList[2] = {1, 1};
            if (isWedge) {
                int count0 = 0, count1 = 0;
                for (int i = 0; i < 8; i++)
                    for (int j = 0; j < 8; j++) {
                        int m = ctx[AV2D_Mask + (i8 * 8 + i) * 256 + j8 * 8 + j];
                        if (m > 60) count0++;
                        if (m < 4) count1++;
                    }
                if (count0 >= 60)
                    allowList[1] = 0;
                else if (count1 >= 60)
                    allowList[0] = 0;
                if (count0 >= 60 || count1 >= 60) cv[CV_WEDGE_DROP]++;
            }
            int x8 = (c >> 1) + j8, y8 = (r >> 1) + i8, row = r + (i8 << 1), col = c + (j8 << 1);
            int refs[2] = {NONE, NONE};
            int mfmvs[2][2] = {{0, 0}, {0, 0}};
            for (int list = 0; list < 2; list++) {
                int refIdx = list == 0 ? refIdx0 : refIdx1;
                if (!is_inter_ref_frame(refIdx)) continue;
                long long mvRow, mvCol;
                if (mvMethod > 0) {
                    if (F(use_refinemv) || tipPred) {
                        mvRow = refine_mv(i8 << 1, j8 << 1, list, 0);
                        mvCol = refine_mv(i8 << 1, j8 << 1, list, 1);
                    } else {
                        mvRow = MI_MV(row, col, Mvs, list, 0);
                        mvCol = MI_MV(row, col, Mvs, list, 1);
                    }
                    if (mvMethod == 1) {
                        if (n == 4 && !tipPred) {
                            cv[CV_OPFL_N4]++;
                            long long totalRow = 0, totalCol = 0;
                            for (int a = 0; a < 2; a++)
                                for (int b = 0; b < 2; b++) {
                                    totalRow += mv_delta(a, b, list, 0);
                                    totalCol += mv_delta(a, b, list, 1);
                                }
                            mvRow += Round2Signed(totalRow, 1 + 2);
                            mvCol += Round2Signed(totalCol, 1 + 2);
                        } else {
                            mvRow += Round2Signed(mv_delta(i8 << 1, j8 << 1, list, 0), 1);
                            mvCol += Round2Signed(mv_delta(i8 << 1, j8 << 1, list, 1), 1);
                        }
                    }
                } else {
                    MV2 mv;
                    if (tipPred) {
                        MV2 candMvs[2];
                        get_tip_cand(row, col, candMvs);
                        mv = candMvs[list];
                    } else if (F(motion_mode) >= K_LOCALWARP && !F(force_integer_mv)) {
                        cv[CV_SUBWARP]++;
                        mv = get_sub_block_warp_mv((const int32_t *)(ctx + AV2D_LocalWarpParams + 24 * list), 0, col * 4,
                                                   row * 4, 8, 8, 1);
                    } else if (is_global_mv_cand(F(YMode), bSize, refIdx) && !F(force_integer_mv)) {
                        mv = get_sub_block_warp_mv(gm_params(refIdx), 0, col * 4, row * 4, 8, 8, 1);
                    } else {
                        mv = mi_mv(row, col, 0, list);
                    }
                    mvRow = mv.v[0];
                    mvCol = mv.v[1];
                }
                if (llabs(mvRow) <= K_REFMVS_LIMIT && llabs(mvCol) <= K_REFMVS_LIMIT && allowList[list]) {
                    mfmvs[list][0] = (int)mvRow;
                    mfmvs[list][1] = (int)mvCol;
                    refs[list] = refIdx;
                }
            }
            int ref0 = refs[0], mvRow0 = mfmvs[0][0], mvCol0 = mfmvs[0][1];
            int ref1 = refs[1], mvRow1 = mfmvs[1][0], mvCol1 = mfmvs[1][1];
            if (ref0 != NONE && ref1 == NONE) {
                refs[1] = ref0; mfmvs[1][0] = mvRow0; mfmvs[1][1] = mvCol0;
            } else if (ref1 != NONE && ref0 == NONE) {
                refs[0] = ref1; mfmvs[0][0] = mvRow1; mfmvs[0][1] = mvCol1;
            } else if (ref0 != NONE && refs[1] != NONE) {
                int refOrder0 = OrderHints(ref0), refOrder1 = OrderHints(ref1), toSwitch;
                if (get_relative_dist(refOrder0, F(OrderHint)) < 0 && get_relative_dist(refOrder1, F(OrderHint)) < 0)
                    toSwitch = get_relative_dist(refOrder0, refOrder1) < 0;
                else if (get_relative_dist(refOrder0, F(OrderHint)) > 0 && get_relative_dist(refOrder1, F(OrderHint)) > 0)
                    toSwitch = get_relative_dist(refOrder0, refOrder1) < 0;
                else
                    toSwitch = get_relative_dist(refOrder0, F(OrderHint)) > 0 && get_relative_dist(refOrder1, F(OrderHint)) < 0;
                if (toSwitch) {
                    refs[0] = ref1; mfmvs[0][0] = mvRow1; mfmvs[0][1] = mvCol1;
                    refs[1] = ref0; mfmvs[1][0] = mvRow0; mfmvs[1][1] = mvCol0;
                }
            }
            for (int list = 0; list < 2; list++) {
                R_MfRef[y8][x8][list] = (int8_t)refs[list];
                for (int comp = 0; comp < 2; comp++) R_MfMvs[y8][x8][list][comp] = (int16_t)compression_mv(mfmvs[list][comp]);
            }
            R_MfTouched[y8][x8] = 1;
        }
}

/* =========================================================== drivers */
static long pack(MV2 m) { return (long)(uint32_t)m.v[0] | ((long)(uint32_t)m.v[1] << 32); }
static MV2 unpack(long v) { MV2 m = {{(int32_t)(uint32_t)v, (int32_t)(v >> 32)}}; return m; }
static int ASM0(void *fn) { return (int)call7(fn, 0, 0, 0, 0, 0, 0, 0); }
static int ASM1(void *fn, long a) { return (int)call7(fn, a, 0, 0, 0, 0, 0, 0); }

static int bsize_of(int w4, int h4)
{
    for (int bs = 0; bs < K_BLOCK_SIZES; bs++)
        if (Num4W(bs) == w4 && Num4H(bs) == h4) return bs;
    return -1;
}

/* ---- random synthetic state */
static int n_refs;
static MV2 palette[8];
static MV2 rmv(void)
{
    if (rnd() % 4) return palette[rnd() % 8];
    MV2 m = {{rr(-3000, 3000), rr(-3000, 3000)}};
    if (rnd() % 16 == 0) { m.v[0] = rr(-60000, 60000); m.v[1] = rr(-60000, 60000); }
    return m;
}
static void new_palette(void)
{
    for (int i = 0; i < 8; i++) { palette[i].v[0] = rr(-200, 200) & ~1; palette[i].v[1] = rr(-200, 200) & ~1; }
}
static void rand_warp(int32_t *p)
{
    p[0] = rr(-300000, 300000); p[1] = rr(-300000, 300000);
    p[2] = 65536 + rr(-3000, 3000); p[3] = rr(-3000, 3000);
    p[4] = rr(-3000, 3000); p[5] = 65536 + rr(-3000, 3000);
}
static void fill_block(int r, int c, int bs)
{
    int inter = rnd() % 5 != 0;
    int rf0, rf1, ymode;
    if (inter) {
        /* TIP_FRAME blocks exist only when TIP is on, i.e. with both
         * ClosestPast and ClosestFuture (7.10.1 conformance) */
        int tip_ok = F(ClosestPast) != NONE && F(ClosestFuture) != NONE;
        rf0 = (tip_ok && rnd() % 6 == 0) ? K_TIP_FRAME : rr(0, n_refs - 1);
        rf1 = (rnd() % 5 < 3 || rf0 == K_TIP_FRAME) ? NONE : rr(0, n_refs - 1);
        ymode = rr(K_NEARMV, K_JOINT_NEWMV);
    } else {
        rf0 = K_INTRA_FRAME;
        rf1 = NONE;
        ymode = rr(0, K_NEARMV - 1);
    }
    int written = rnd() % 10 != 0;
    MV2 m0 = rmv(), m1 = rmv(), s0 = rnd() % 4 ? m0 : rmv(), s1 = rnd() % 4 ? m1 : rmv();
    int mm = rr(0, 3), cwp = rr(0, 15), tip16 = rr(0, 1);
    int32_t wp[2][6];
    rand_warp(wp[0]);
    rand_warp(wp[1]);
    for (int i = 0; i < Num4H(bs); i++)
        for (int j = 0; j < Num4W(bs); j++) {
            int rr_ = r + i, cc = c + j;
            uint8_t *p = mip(rr_, cc);
            p[MI_MiSizes] = (uint8_t)bs;
            p[MI_MiSizes + 1] = (uint8_t)bs;
            p[MI_YModes] = (uint8_t)ymode;
            p[MI_IsInters] = (uint8_t)inter;
            p[MI_MotionModes] = (uint8_t)mm;
            p[MI_CwpIdxs] = (uint8_t)cwp;
            p[MI_TipSizes16x16] = (uint8_t)tip16;
            MI_RF(rr_, cc, 0) = (int8_t)(written ? rf0 : NONE);
            MI_RF(rr_, cc, 1) = (int8_t)rf1;
            MI_U16(rr_, cc, MiRowBase) = (uint16_t)r;
            MI_U16(rr_, cc, MiColBase) = (uint16_t)c;
            for (int k = 0; k < 2; k++) {
                MI_MV(rr_, cc, Mvs, 0, k) = m0.v[k];
                MI_MV(rr_, cc, Mvs, 1, k) = m1.v[k];
                MI_MV(rr_, cc, SubMvs, 0, k) = s0.v[k];
                MI_MV(rr_, cc, SubMvs, 1, k) = s1.v[k];
            }
            memcpy(warp_at(rr_, cc, 0), wp[0], 24);
            memcpy(warp_at(rr_, cc, 1), wp[1], 24);
        }
}
static void partition(int r, int c, int w4, int h4)
{
    int bs = bsize_of(w4, h4);
    int choice = rr(0, 3);
    if (bs >= 0 && (choice == 0 || (w4 == 1 && h4 == 1))) {
        fill_block(r, c, bs);
        return;
    }
    if (w4 >= 2 && h4 >= 2 && (choice == 1 || bs < 0)) {
        partition(r, c, w4 / 2, h4 / 2);
        partition(r, c + w4 / 2, w4 / 2, h4 / 2);
        partition(r + h4 / 2, c, w4 / 2, h4 / 2);
        partition(r + h4 / 2, c + w4 / 2, w4 / 2, h4 / 2);
    } else if (h4 >= 2 && (choice == 2 || w4 == 1)) {
        partition(r, c, w4, h4 / 2);
        partition(r + h4 / 2, c, w4, h4 / 2);
    } else if (w4 >= 2) {
        partition(r, c, w4 / 2, h4);
        partition(r, c + w4 / 2, w4 / 2, h4);
    } else {
        fill_block(r, c, bs);
    }
}
static void rand_mfw(void)
{
    for (int y = 0; y < H8M; y++)
        for (int x = 0; x < W8M; x++) {
            W_VALID(y, x) = rnd() % 2;
            W_OFFSET(y, x) = (int8_t)rr(0, 31);
            W_MV(y, x, 0) = (int16_t)rr(-2047, 2047);
            W_MV(y, x, 1) = (int16_t)rr(-2047, 2047);
            for (int s = 0; s < 7; s++) {
                W_TVALID(s, y, x) = rnd() % 3 == 0;
                W_TMV(s, y, x, 0) = (int16_t)rr(-2047, 2047);
                W_TMV(s, y, x, 1) = (int16_t)rr(-2047, 2047);
            }
        }
}
/* ClosestPast / ClosestFuture as a conforming stream has them (7.6 and
 * 7.9.1): get_tip_offsets' refOffset is never negative. */
static void fix_closest(void)
{
    int cp = F(ClosestPast), cf = F(ClosestFuture);
    if (cp == NONE || cf == NONE) return;
    int both = F(NumFutureRefs) > 0 && F(NumPastRefs) > 0;
    int d = both ? get_relative_dist(OrderHints(cf), OrderHints(cp)) : get_relative_dist(OrderHints(cp), OrderHints(cf));
    if (d < 0) {
        F(ClosestPast) = cf;
        F(ClosestFuture) = cp;
    }
}
static const int sb_sizes[3] = {K_BLOCK_64X64, K_BLOCK_128X128, K_BLOCK_256X256};
static void rand_frame_refs(void)
{
    n_refs = rr(1, 7);
    F(NumTotalRefs) = n_refs;
    F(OrderHint) = rr(10, 40);
    int np = 0, nf = 0;
    for (int i = 0; i < 7; i++) {
        int oh;
        do oh = rr(0, 50); while (oh == F(OrderHint));
        FA(OrderHints, i) = oh;
        FA(ref_frame_idx, i) = i;
        FA(FrameDistance, i) = get_relative_dist(F(OrderHint), oh);
        FA(GmType, i) = rr(0, 3);
        int32_t *g = (int32_t *)(ctx + AV2D_gm_params + 24 * i);
        rand_warp(g);
        if (i < n_refs) {
            if (oh < F(OrderHint)) np++; else nf++;
        }
    }
    F(NumPastRefs) = np;
    F(NumFutureRefs) = nf;
    F(ClosestPast) = rnd() % 4 ? rr(0, n_refs - 1) : NONE;
    F(ClosestFuture) = rnd() % 4 ? rr(0, n_refs - 1) : NONE;
    F(OrigClosestPast) = rnd() % 3 ? F(ClosestPast) : NONE;
    F(OrigClosestFuture) = rnd() % 3 ? F(ClosestFuture) : NONE;
    fix_closest();
}
static void rand_block_context(void)
{
    new_palette();
    rand_frame_refs();
    F(SbSize) = sb_sizes[rr(0, 2)];
    F(ProjStep) = rr(1, 2);
    F(MiRows) = rr(4, MAXMI);
    F(MiCols) = rr(4, MAXMI);
    F(FrameWidth) = F(MiCols) * 4;
    F(FrameHeight) = F(MiRows) * 4;
    memset(mi_base, 0, (size_t)MI_STRIDE * MI_ROWS_ALLOC * MI_SIZE_BYTES);
    for (int r = 0; r < MAXMI; r += 16)
        for (int c = 0; c < MAXMI + 16; c += 16) partition(r, c, 16, 16);
    int pr = rr(0, F(MiRows) - 1), pc = rr(0, F(MiCols) - 1);
    F(MiRow) = MI_U16(pr, pc, MiRowBase);
    F(MiCol) = MI_U16(pr, pc, MiColBase);
    F(MiSize) = MI_U8(pr, pc, MiSizes);
    for (int i = 0; i < Num4H(F(MiSize)); i++)
        for (int j = 0; j < Num4W(F(MiSize)); j++) MI_RF(F(MiRow) + i, F(MiCol) + j, 0) = NONE;
    F(MiRowStart) = rr(0, F(MiRow));
    F(MiColStart) = rr(0, F(MiCol));
    F(MiRowEnd) = rr(F(MiRow) + 1, F(MiRows));
    F(MiColEnd) = rr(F(MiCol) + 1, F(MiCols));
    if (rnd() % 2) {
        F(MiRowStart) = 0; F(MiColStart) = 0; F(MiRowEnd) = F(MiRows); F(MiColEnd) = F(MiCols);
    }
    F(AvailU) = F(MiRow) > F(MiRowStart);
    F(AvailL) = F(MiCol) > F(MiColStart);
    F(PlaneStart) = rnd() % 8 == 0;
    F(use_ref_frame_mvs) = rnd() % 4 != 0;
    SEQF(enable_mv_traj) = rnd() % 2;
    SEQF(DrlReorder) = rr(0, 2);
    SEQF(enable_refmvbank) = rnd() % 4 != 0;
    F(max_drl_bits_minus_1) = rr(0, 4);
    F(max_bvp_drl_bits_minus_1) = rr(0, 2);
    F(FrameMvPrecision) = rr(0, 6);
    F(DeriveWrl) = rnd() % 3 == 0;
    F(skip_mode) = rnd() % 6 == 0;
    F(use_intrabc) = 0;
    rand_mfw();
    for (int b = 0; b < K_BANK_REFS_PER_FRAME; b++) {
        FA(RefMvBankSize, b) = rr(0, K_REF_MV_BANK_SIZE);
        FA(RefMvBankStart, b) = rr(0, K_REF_MV_BANK_SIZE - 1);
        FA(WarpBankSize, b) = rr(0, K_WARP_PARAM_BANK_SIZE);
        FA(WarpBankStart, b) = rr(0, K_WARP_PARAM_BANK_SIZE - 1);
        for (int i = 0; i < K_REF_MV_BANK_SIZE; i++) {
            int32_t *p = rmv_bank(b, i);
            MV2 a = rmv(), d = rmv();
            p[0] = rr(0, 15); p[1] = rr(0, 80);
            p[2] = a.v[0]; p[3] = a.v[1]; p[4] = d.v[0]; p[5] = d.v[1];
            rand_warp(warp_bank(b, i));
        }
    }
}
/* the block's references: 0 single, 1 compound, 2 intra block copy */
static int rand_refs(void)
{
    int kind = rr(0, 9);
    if (kind == 0) {
        F(use_intrabc) = 1;
        FA(RefFrame, 0) = K_INTRA_FRAME;
        FA(RefFrame, 1) = NONE;
        return 0;
    }
    if (kind <= 5) {
        FA(RefFrame, 0) = rnd() % 6 == 0 ? K_TIP_FRAME : rr(0, n_refs - 1);
        FA(RefFrame, 1) = NONE;
        if (FA(RefFrame, 0) == K_TIP_FRAME) {
            F(ClosestPast) = rr(0, n_refs - 1);
            F(ClosestFuture) = rr(0, n_refs - 1);
            fix_closest();
        }
        return 0;
    }
    FA(RefFrame, 0) = rr(0, n_refs - 1);
    FA(RefFrame, 1) = rr(0, n_refs - 1);
    if (rnd() % 3 == 0) {
        F(ClosestPast) = FA(RefFrame, 0);
        F(ClosestFuture) = FA(RefFrame, 1);
        fix_closest();
    }
    return 1;
}
/* bank keys that match the block now and then */
static void bias_bank_keys(int isCompound)
{
    int key = isCompound ? FA(RefFrame, 0) + (FA(RefFrame, 1) + 1) * K_BANK_REFS_PER_FRAME : FA(RefFrame, 0);
    for (int b = 0; b < K_BANK_REFS_PER_FRAME; b++)
        for (int i = 0; i < K_REF_MV_BANK_SIZE; i++)
            if (rnd() % 2) rmv_bank(b, i)[1] = key;
}
static void garble_outputs(void)
{
    for (int i = 0; i < 4 * MAXS; i++) FA(RefStackMv, i) = (int)rnd();
    for (int i = 0; i < MAXS; i++) {
        FA(RefStackCwp, i) = (int)rnd(); FA(RefStackRowOffset, i) = (int)rnd(); FA(RefStackColOffset, i) = (int)rnd();
    }
    for (int i = 0; i < 24; i++) FA(WarpParamStack, i) = (int)rnd();
    F(NumMvFound) = (int)rnd() % 7;
}
static void cmp_find_mv_stack(int isCompound, int iter)
{
    garble_outputs();
    r_find_mv_stack(isCompound);
    int rc = ASM1(av2_find_mv_stack, isCompound);
    CHECK(rc == 0, "find_mv_stack rc %d", rc);
    CHECK(F(NumMvFound) == NumMvFound, "iter %d NumMvFound %d vs %d", iter, F(NumMvFound), NumMvFound);
    for (int i = 0; i < MAXS; i++) {
        for (int l = 0; l < 2; l++)
            for (int c = 0; c < 2; c++)
                CHECK(FA(RefStackMv, 4 * i + 2 * l + c) == RefStackMv[i][l].v[c],
                      "iter %d RefStackMv[%d][%d][%d] %d vs %d (N %d cmp %d)", iter, i, l, c,
                      FA(RefStackMv, 4 * i + 2 * l + c), RefStackMv[i][l].v[c], NumMvFound, isCompound);
        CHECK(FA(RefStackCwp, i) == RefStackCwp[i], "iter %d Cwp[%d]", iter, i);
        CHECK(FA(RefStackRowOffset, i) == RefStackRowOffset[i], "iter %d RowOffset[%d]", iter, i);
        CHECK(FA(RefStackColOffset, i) == RefStackColOffset[i], "iter %d ColOffset[%d]", iter, i);
        if (i < NumMvFound && i < K_MAX_REF_MV_STACK_SIZE)
            CHECK(I32(MVP_WeightStack + 4 * i) == WeightStack[i], "iter %d WeightStack[%d] %d vs %d", iter, i,
                  I32(MVP_WeightStack + 4 * i), WeightStack[i]);
    }
    CHECK(I32(MVP_NumWarpFound) == NumWarpFound, "iter %d NumWarpFound", iter);
    for (int i = 0; i < 24; i++)
        CHECK(FA(WarpParamStack, i) == WarpParamStack[i / 6][i % 6], "iter %d WarpParamStack[%d]", iter, i);
    for (int l = 0; l <= isCompound; l++)
        for (int c = 0; c < 2; c++) CHECK(FA(GlobalMvs, 2 * l + c) == GlobalMvs[l].v[c], "iter %d GlobalMvs", iter);
}
static void cmp_find_mode_ctx(int isCompound, int iter)
{
    F(ExtendDeltaRow) = rr(-9, 9);
    F(ExtendDeltaCol) = rr(-9, 9);
    r_find_mode_ctx(isCompound);
    ASM1(av2_find_mode_ctx, isCompound);
    CHECK(F(NewMvContext) == R_NewMvContext, "iter %d NewMvContext %d vs %d", iter, F(NewMvContext), R_NewMvContext);
    CHECK(F(WarpMvCount) == R_WarpMvCount, "iter %d WarpMvCount", iter);
    CHECK(FA(WarpSampleFound, 0) == R_WarpSampleFound[0] && FA(WarpSampleFound, 1) == R_WarpSampleFound[1],
          "iter %d WarpSampleFound", iter);
    CHECK(F(ExtendDeltaRow) == R_ExtendDeltaRow && F(ExtendDeltaCol) == R_ExtendDeltaCol, "iter %d ExtendDelta", iter);
}
static void cmp_find_warp_samples(int ref, int iter)
{
    r_find_warp_samples(ref);
    ASM1(av2_find_warp_samples, ref);
    CHECK(F(NumSamples) == R_NumSamples, "iter %d NumSamples %d vs %d", iter, F(NumSamples), R_NumSamples);
    for (int i = 0; i < R_NumSamples; i++)
        for (int k = 0; k < 4; k++) CHECK(FA(CandList, 4 * i + k) == R_CandList[i][k], "iter %d CandList[%d][%d]", iter, i, k);
}
static void test_block_processes_random(int iters)
{
    for (int it = 0; it < iters; it++) {
        rand_block_context();
        int isCompound = rand_refs();
        bias_bank_keys(isCompound);
        cmp_find_mode_ctx(isCompound, it);
        cmp_find_mv_stack(isCompound, it);
        cmp_find_warp_samples(isCompound ? rr(0, 1) : 0, it);
    }
}

/* ---- motion field estimation / TIP */
static void rand_refs_for_mf(void)
{
    /* references with saved motion fields */
    int ohs[8];
    for (int s = 0; s < NSLOTS; s++) {
        REFF(s, RefFrameType) = rnd() % 8 == 0 ? (rnd() % 2 ? K_KEY_FRAME : K_INTRA_ONLY_FRAME) : K_INTER_FRAME;
        REFF(s, RefFrameWidth) = rnd() % 12 == 0 ? F(FrameWidth) + 8 : F(FrameWidth);
        REFF(s, RefFrameHeight) = F(FrameHeight);
        REFF(s, RefOrderHint) = s < 7 ? FA(OrderHints, s) : 0;
        ohs[s] = REFF(s, RefOrderHint);
    }
    for (int s = 0; s < NSLOTS; s++) {
        int nt = rr(1, 7);
        REFF(s, RefNumTotalRefs) = nt;
        for (int i = 0; i < 7; i++) {
            int v;
            int k = rr(0, 9);
            if (k == 0) v = -1;
            else if (k <= 6) v = ohs[rr(0, n_refs - 1)];
            else if (k == 7) v = REFF(s, RefOrderHint);
            else v = rr(0, 50);
            SAVED_OH(s, i) = v;
        }
        for (int y = 0; y < MF_ROWS; y++)
            for (int x = 0; x < MF_STRIDE; x++) {
                uint8_t *e = mf_entry(s, y, x);
                for (int l = 0; l < 2; l++) {
                    int rf = rnd() % 5 == 0 ? NONE : (rnd() % 9 == 0 ? K_INTRA_FRAME : rr(0, nt - 1));
                    e[8 + l] = (uint8_t)rf;
                    int big = rnd() % 4 == 0;
                    for (int c = 0; c < 2; c++) {
                        int v = big ? rr(-2047, 2047) : rr(-300, 300);
                        *(int16_t *)(e + 4 * l + 2 * c) = (int16_t)compression_mv(v);
                    }
                }
            }
    }
}
static void cmp_motion_field(const char *what, int iter, int traj)
{
    int h8 = F(MiRows) >> 1, w8 = F(MiCols) >> 1;
    int bad = 0;
    for (int y = 0; y < h8 && bad < 3; y++)
        for (int x = 0; x < w8 && bad < 3; x++) {
            int ok = W_VALID(y, x) == R_Valid[y][x] && W_OFFSET(y, x) == R_Off[y][x];
            if (R_Valid[y][x]) ok = ok && W_MV(y, x, 0) == R_Mv[y][x][0] && W_MV(y, x, 1) == R_Mv[y][x][1];
            if (traj)
                for (int s = 0; s < F(NumTotalRefs); s++) {
                    ok = ok && W_TVALID(s, y, x) == R_TValid[s][y][x];
                    if (R_TValid[s][y][x])
                        ok = ok && W_TMV(s, y, x, 0) == R_TMv[s][y][x][0] && W_TMV(s, y, x, 1) == R_TMv[s][y][x][1];
                    for (int k = 0; k < 3; k++) {
                        ok = ok && W_TPVALID(k, s, y, x) == R_TPValid[k][s][y][x];
                        if (R_TPValid[k][s][y][x])
                            ok = ok && W_TPOS(k, s, y, x, 0) == R_TPos[k][s][y][x][0] &&
                                 W_TPOS(k, s, y, x, 1) == R_TPos[k][s][y][x][1];
                    }
                }
            if (!ok) bad++;
            CHECK(ok, "%s iter %d (%d,%d): valid %d/%d off %d/%d mv %d,%d / %d,%d", what, iter, y, x, W_VALID(y, x),
                  R_Valid[y][x], W_OFFSET(y, x), R_Off[y][x], W_MV(y, x, 0), W_MV(y, x, 1), R_Mv[y][x][0], R_Mv[y][x][1]);
        }
}
static void copy_mfw_to_ref(void)
{
    for (int y = 0; y < H8M; y++)
        for (int x = 0; x < W8M; x++) {
            R_Valid[y][x] = W_VALID(y, x);
            R_Off[y][x] = W_OFFSET(y, x);
            R_Mv[y][x][0] = W_MV(y, x, 0);
            R_Mv[y][x][1] = W_MV(y, x, 1);
        }
}
static void test_motion_field_random(int iters)
{
    int tip_runs = 0, tip_ok = 0;
    for (int it = 0; it < iters; it++) {
        rand_block_context();
        rand_refs_for_mf();
        SEQF(enable_tip) = rnd() % 2;
        SEQF(enable_mv_traj) = rnd() % 2;
        SEQF(reduced_ref_frame_mvs_mode) = rnd() % 5 == 0;
        F(use_bru) = rnd() % 6 == 0;
        F(bru_ref) = rr(0, n_refs - 1);
        /* garbage in the asm motion field flags must be cleared by 7.9.1 */
        rand_mfw();
        r_motion_field_estimation();
        int rc = ASM0(av2_motion_field_estimation);
        CHECK(rc == 0, "estimation iter %d rc %d", it, rc);
        CHECK(F(ClosestPast) == R_ClosestPast && F(ClosestFuture) == R_ClosestFuture, "estimation iter %d Closest", it);
        cmp_motion_field("estimation", it, 1);
        /* 7.10 setup TIP motion field (conformance failures included) */
        F(TipFrameMode) = rr(1, 2);
        F(use_ref_frame_mvs) = rnd() % 10 != 0;
        F(HasBothRefs) = F(ClosestFuture) != NONE && F(ClosestPast) != NONE && F(NumPastRefs) > 0 && F(NumFutureRefs) > 0;
        F(allow_tip_hole_fill) = rnd() % 2;
        F(FrameType) = rnd() % 10 == 0 ? K_SWITCH_FRAME : K_INTER_FRAME;
        copy_mfw_to_ref();
        int rrc = r_setup_tip_motion_field();
        rc = ASM0(av2_setup_tip_motion_field);
        CHECK(rc == rrc, "setup_tip iter %d rc %d vs %d", it, rc, rrc);
        tip_runs++;
        if (rrc == 0) {
            tip_ok++;
            cmp_motion_field("setup_tip", it, 0);
        }
        /* 7.10.5 alone on a random field */
        rand_mfw();
        copy_mfw_to_ref();
        r_fill_tpl_mvs_sample_gap();
        ASM0(av2_fill_tpl_mvs_sample_gap);
        cmp_motion_field("fill_tpl", it, 0);
    }
    CHECK(tip_ok > tip_runs / 8, "setup_tip coverage %d of %d", tip_ok, tip_runs);
}

/* ---- 7.22 storage */
static void snapshot_mf_cur(void)
{
    for (int y = 0; y <= H8M; y++)
        for (int x = 0; x <= W8M; x++) {
            uint8_t *e = mf_entry(NSLOTS, y, x);
            for (int l = 0; l < 2; l++) {
                R_MfRef[y][x][l] = (int8_t)e[8 + l];
                R_MfMvs[y][x][l][0] = *(int16_t *)(e + 4 * l);
                R_MfMvs[y][x][l][1] = *(int16_t *)(e + 4 * l + 2);
            }
            R_MfTouched[y][x] = 0;
        }
}
static void cmp_mf_cur(const char *what, int iter)
{
    int bad = 0;
    for (int y = 0; y <= H8M; y++)
        for (int x = 0; x <= W8M; x++) {
            uint8_t *e = mf_entry(NSLOTS, y, x);
            int ok = 1;
            for (int l = 0; l < 2; l++)
                ok = ok && (int8_t)e[8 + l] == R_MfRef[y][x][l] && *(int16_t *)(e + 4 * l) == R_MfMvs[y][x][l][0] &&
                     *(int16_t *)(e + 4 * l + 2) == R_MfMvs[y][x][l][1];
            if (!ok && bad++ < 3)
                CHECK(ok, "%s iter %d mf (%d,%d): ref %d,%d/%d,%d mv0 %d,%d/%d,%d mv1 %d,%d/%d,%d", what, iter, y, x,
                      (int8_t)e[8], (int8_t)e[9], R_MfRef[y][x][0], R_MfRef[y][x][1], *(int16_t *)e,
                      *(int16_t *)(e + 2), R_MfMvs[y][x][0][0], R_MfMvs[y][x][0][1], *(int16_t *)(e + 4),
                      *(int16_t *)(e + 6), R_MfMvs[y][x][1][0], R_MfMvs[y][x][1][1]);
            else
                CHECK(ok, "%s", what);
        }
}
static void test_storage_random(int iters)
{
    for (int it = 0; it < iters; it++) {
        rand_block_context();
        SEQF(enable_ref_frame_mvs) = rnd() % 10 != 0;
        F(TipFrameMode) = rr(0, 2);
        F(tip_global_wtd_index) = rr(0, 7);
        F(compound_type) = rr(0, 3);
        F(use_refinemv) = rnd() % 3 == 0;
        F(motion_mode) = rr(0, 3);
        F(force_integer_mv) = rnd() % 4 == 0;
        F(YMode) = rr(K_NEARMV, K_JOINT_NEWMV);
        rand_warp((int32_t *)(ctx + AV2D_LocalWarpParams));
        rand_warp((int32_t *)(ctx + AV2D_LocalWarpParams + 24));
        /* per 8x8: mostly list 0 (> 60), mostly list 1 (< 4) or mixed */
        for (int bi = 0; bi < 8; bi++)
            for (int bj = 0; bj < 32; bj++) {
                int mode = rr(0, 2);
                for (int i = 0; i < 8; i++)
                    for (int j = 0; j < 8; j++)
                        ctx[AV2D_Mask + (bi * 8 + i) * 256 + bj * 8 + j] =
                            (uint8_t)(mode == 0 ? (rnd() % 16 ? 64 : rr(0, 64))
                                                : mode == 1 ? (rnd() % 16 ? 0 : rr(0, 64)) : rr(0, 64));
            }
        for (int i = 0; i < 64 * 64 * 4; i++) {
            ((int32_t *)(ctx + AV2D_RefineMvs))[i] = rnd() % 8 ? rr(-2200, 2200) : rr(-70000, 70000);
            ((int32_t *)(ctx + AV2D_MvDeltas))[i] = rr(-64, 64);
        }
        /* the block: positions of one random block, its RefFrames chosen */
        int r = F(MiRow), c = F(MiCol), bs = F(MiSize);
        int k = rr(0, 4);
        int rf0 = k == 0 ? K_TIP_FRAME : k == 1 ? K_INTRA_FRAME : rr(0, n_refs - 1);
        int rf1 = (rf0 == K_TIP_FRAME || rf0 == K_INTRA_FRAME || rnd() % 2) ? NONE : rr(0, n_refs - 1);
        if (rf0 == K_TIP_FRAME || F(TipFrameMode) == K_TIP_FRAME_AS_OUTPUT) {
            F(ClosestPast) = rr(0, n_refs - 1);
            F(ClosestFuture) = rr(0, n_refs - 1);
            fix_closest();
        }
        for (int i = 0; i < Num4H(bs); i++)
            for (int j = 0; j < Num4W(bs); j++) {
                MI_RF(r + i, c + j, 0) = (int8_t)rf0;
                MI_RF(r + i, c + j, 1) = (int8_t)rf1;
                MV2 m = rmv(), n = rmv();
                if (rnd() % 3 == 0) { m.v[0] = rr(-2100, 2100); n.v[1] = rr(-2100, 2100); }
                MI_MV(r + i, c + j, Mvs, 0, 0) = m.v[0]; MI_MV(r + i, c + j, Mvs, 0, 1) = m.v[1];
                MI_MV(r + i, c + j, Mvs, 1, 0) = n.v[0]; MI_MV(r + i, c + j, Mvs, 1, 1) = n.v[1];
            }
        for (int y = 0; y <= H8M; y++)
            for (int x = 0; x <= W8M; x++)
                for (int b = 0; b < 16; b++) mf_entry(NSLOTS, y, x)[b] = (uint8_t)rnd();
        snapshot_mf_cur();
        int mvMethod = rr(0, 2);
        r_storage(r, c, bs, mvMethod);
        call7(av2_motion_field_storage, r, c, bs, mvMethod, 0, 0, 0);
        cmp_mf_cur("storage", it);
    }
}

/* ---- 7.10.6 build TIP */
static void test_build_tip_random(int iters)
{
    for (int it = 0; it < iters; it++) {
        rand_block_context();
        F(ClosestPast) = rr(0, n_refs - 1);
        F(ClosestFuture) = rr(0, n_refs - 1);
        fix_closest();
        SEQF(enable_ref_frame_mvs) = rnd() % 5 != 0;
        SEQF(enable_tip_refinemv) = rnd() % 2;
        SEQF(NumPlanes) = rnd() % 4 ? 3 : 1;
        SEQF(SubsamplingX) = 1;
        SEQF(SubsamplingY) = 1;
        F(TipFrameMode) = K_TIP_FRAME_AS_OUTPUT;
        F(TipInterpFilter) = rr(0, 3);
        F(opfl_refine_type) = rr(0, 2);
        F(tip_global_wtd_index) = rr(0, 7);
        F(TipGlobalMv) = rr(-64, 64) * 8;
        FA(TipGlobalMv, 1) = rr(-64, 64) * 8;
        for (int i = 0; i < 64 * 64 * 4; i++) ((int32_t *)(ctx + AV2D_MvDeltas))[i] = rr(-64, 64);
        pi_count = 0;
        pi_opfl = rnd() % 2;
        pi_status = 0;
        snapshot_mf_cur();
        int rc = ASM0(av2_build_tip);
        CHECK(rc == 0, "build_tip rc %d", rc);
        /* reference */
        int sharp = F(TipInterpFilter) == K_EIGHTTAP_SHARP;
        CHECK(FA(RefFrame, 0) == F(ClosestPast) && FA(RefFrame, 1) == F(ClosestFuture), "build_tip RefFrame");
        CHECK(F(motion_mode) == K_SIMPLE && F(use_bawp) == 0 && F(compound_type) == K_COMPOUND_AVERAGE &&
                  F(YMode) == K_NEWMV && F(use_intrabc) == 0 && F(DecidedAgainstRefinemv) == 0 && F(use_refinemv) == 0,
              "build_tip block state");
        CHECK(F(CwpIdx) == Tip_Weighting_Factor[F(tip_global_wtd_index)], "build_tip CwpIdx");
        CHECK(F(use_optflow) == (F(opfl_refine_type) != K_REFINE_NONE && sharp && SEQF(enable_tip_refinemv)),
              "build_tip use_optflow");
        int refOffset, pastOffset, futureOffset;
        get_tip_offsets(&refOffset, &pastOffset, &futureOffset);
        int tipSize = (SEQF(enable_tip_refinemv) && sharp) ? K_BLOCK_8X8 : K_BLOCK_16X16;
        int store = Tip_Weighting_Factor[F(tip_global_wtd_index)] == K_CWP_EQUAL && SEQF(enable_tip_refinemv) &&
                    F(NumFutureRefs) > 0 && F(NumPastRefs) > 0;
        int n = 0, ok = 1;
        for (int row = 0; row < F(MiRows); row += Num4H(tipSize))
            for (int col = 0; col < F(MiCols); col += Num4W(tipSize)) {
                int y8 = row >> 1, x8 = col >> 1;
                MV2 l[2] = {{{0, 0}}, {{0, 0}}};
                if (W_VALID(y8, x8)) {
                    l[0] = get_mv_projection(mf_mv(y8, x8), pastOffset, refOffset);
                    l[1] = get_mv_projection(mf_mv(y8, x8), futureOffset, refOffset);
                }
                for (int li = 0; li < 2; li++)
                    for (int comp = 0; comp < 2; comp++) l[li].v[comp] += FA(TipGlobalMv, comp);
                for (int i = 0; i < Num4H(tipSize); i++)
                    for (int j = 0; j < Num4W(tipSize); j++)
                        for (int li = 0; li < 2; li++) {
                            ok = ok && MI_RF(row + i, col + j, li) == (li ? F(ClosestFuture) : F(ClosestPast));
                            ok = ok && MI_MV(row + i, col + j, Mvs, li, 0) == l[li].v[0] &&
                                 MI_MV(row + i, col + j, Mvs, li, 1) == l[li].v[1];
                        }
                for (int plane = 0; plane < SEQF(NumPlanes); plane++) {
                    int sx = plane ? 1 : 0, sy = plane ? 1 : 0;
                    if (n < pi_count && n < MAXPI) {
                        ok = ok && pi_log[n].plane == plane && pi_log[n].x == (col * 4) >> sx &&
                             pi_log[n].y == (row * 4) >> sy && pi_log[n].w == BlockW(tipSize) >> sx &&
                             pi_log[n].h == BlockH(tipSize) >> sy && pi_log[n].row == row && pi_log[n].col == col &&
                             pi_log[n].fromBuildTip == 1 && pi_log[n].sub8x8 == 0 && pi_log[n].mvs[0] == l[0].v[0] &&
                             pi_log[n].mvs[1] == l[0].v[1] && pi_log[n].mvs[2] == l[1].v[0] &&
                             pi_log[n].mvs[3] == l[1].v[1] && pi_log[n].rf[0] == F(ClosestPast) &&
                             pi_log[n].rf[1] == F(ClosestFuture);
                    }
                    n++;
                    if (plane == 0) r_storage(row, col, tipSize, store ? (pi_opfl ? 1 : 2) : 0);
                }
            }
        CHECK(ok, "build_tip iter %d blocks / predict_inter calls", it);
        CHECK(n == pi_count, "build_tip iter %d calls %d vs %d", it, pi_count, n);
        cmp_mf_cur("build_tip storage", it);
        /* a predict_inter failure is returned unchanged */
        pi_status = 6;
        pi_count = 0;
        rc = ASM0(av2_build_tip);
        CHECK(rc == 6 && pi_count == 1, "build_tip error propagation rc %d calls %d", rc, pi_count);
        pi_status = 0;
    }
}

/* ---- leaf functions */
static void test_leaf_random(int iters)
{
    for (int it = 0; it < iters; it++) {
        MV2 mv = {{rr(-65535, 65535), rr(-65535, 65535)}};
        if (rnd() % 2) { mv.v[0] = rr(-3000, 3000); mv.v[1] = rr(-3000, 3000); }
        int num = rr(-40, 40), den = rr(0, 40);
        MV2 a = unpack(call7(av2_get_mv_projection, pack(mv), num, den, 0, 0, 0, 0));
        MV2 r = get_mv_projection(mv, num, den);
        CHECK(eqmv(a, r), "get_mv_projection (%d,%d) %d/%d: %d,%d vs %d,%d", mv.v[0], mv.v[1], num, den, a.v[0], a.v[1],
              r.v[0], r.v[1]);
        int32_t p[6];
        rand_warp(p);
        if (rnd() % 8 == 0) for (int i = 0; i < 6; i++) p[i] = (int32_t)rnd();
        int plane = rr(0, 2), x = rr(0, 2000), y = rr(0, 2000), w = 4 << rr(0, 3), h = 4 << rr(0, 3), rndf = rr(0, 1);
        SEQF(SubsamplingX) = 1; SEQF(SubsamplingY) = 1;
        a = unpack(call7(av2_get_sub_block_warp_mv, (long)p, plane, x, y, w, h, rndf));
        r = get_sub_block_warp_mv(p, plane, x, y, w, h, rndf);
        CHECK(eqmv(a, r), "get_sub_block_warp_mv");
    }
    for (int it = 0; it < iters / 4; it++) {
        rand_block_context();
        int32_t p[6];
        rand_warp(p);
        int prec = rr(0, 6);
        MV2 a = unpack(call7(av2_get_warp_motion_vector, (long)p, prec, 0, 0, 0, 0, 0));
        MV2 r = get_warp_motion_vector(p, prec);
        CHECK(eqmv(a, r), "get_warp_motion_vector prec %d: %d,%d vs %d,%d", prec, a.v[0], a.v[1], r.v[0], r.v[1]);
        int cr = rr(0, F(MiRows) - 1), cc = rr(0, F(MiCols) - 1);
        F(ClosestPast) = rr(0, n_refs - 1); /* TIP candidates exist only with both */
        F(ClosestFuture) = rr(0, n_refs - 1);
        fix_closest();
        MV2 rc_[2];
        int32_t out[4] = {0, 0, 0, 0};
        get_tip_cand(cr, cc, rc_);
        call7(av2_get_tip_cand, cr, cc, (long)out, 0, 0, 0, 0);
        CHECK(out[0] == rc_[0].v[0] && out[1] == rc_[0].v[1] && out[2] == rc_[1].v[0] && out[3] == rc_[1].v[1],
              "get_tip_cand (%d,%d): %d,%d %d,%d vs %d,%d %d,%d", cr, cc, out[0], out[1], out[2], out[3], rc_[0].v[0], rc_[0].v[1], rc_[1].v[0], rc_[1].v[1]);
    }
}

/* ======================================== known answers (hand-derived) */
static void set_block_kat(int r, int c, int bs, int inter, int rf0, int rf1, int ymode, MV2 mv)
{
    for (int i = 0; i < Num4H(bs); i++)
        for (int j = 0; j < Num4W(bs); j++) {
            uint8_t *p = mip(r + i, c + j);
            memset(p, 0, MI_SIZE_BYTES);
            p[MI_MiSizes] = p[MI_MiSizes + 1] = (uint8_t)bs;
            p[MI_YModes] = (uint8_t)ymode;
            p[MI_IsInters] = (uint8_t)inter;
            MI_RF(r + i, c + j, 0) = (int8_t)rf0;
            MI_RF(r + i, c + j, 1) = (int8_t)rf1;
            MI_U16(r + i, c + j, MiRowBase) = (uint16_t)r;
            MI_U16(r + i, c + j, MiColBase) = (uint16_t)c;
            for (int l = 0; l < 2; l++)
                for (int k = 0; k < 2; k++) {
                    MI_MV(r + i, c + j, Mvs, l, k) = mv.v[k];
                    MI_MV(r + i, c + j, SubMvs, l, k) = mv.v[k];
                }
        }
}
static void clear_frame_state(void)
{
    memset(ctx, 0, AV2D_SIZE);
    *(uint8_t **)(ctx + AV2D_mi) = mi_base;
    *(uint8_t **)(ctx + AV2D_warp_params) = warp_base;
    *(uint8_t **)(ctx + AV2D_MotionField) = mf_work;
    F(mi_stride) = MI_STRIDE;
    F(mf_stride) = MF_STRIDE;
    for (int i = 0; i < NSLOTS; i++) *(uint8_t **)(ctx + AV2D_slot + 8 * i) = frs[i];
    *(uint8_t **)(ctx + AV2D_cur) = frs[NSLOTS];
    for (int i = 0; i < 7; i++) {
        int32_t *g = (int32_t *)(ctx + AV2D_gm_params + 24 * i);
        memcpy(g, Default_Warp_Params, 24);
    }
}
static void test_kat(void)
{
    MV2 mv, out;
    /* 7.9.4: (100, -37) * 3 / 2: 100*3*8192 / 2^14 = 150; -37*3*8192 =
     * -909312 -> -((909312 + 8192) >> 14) = -56 */
    mv.v[0] = 100; mv.v[1] = -37;
    out = unpack(call7(av2_get_mv_projection, pack(mv), 3, 2, 0, 0, 0, 0));
    CHECK(out.v[0] == 150 && out.v[1] == -56, "KAT projection %d,%d", out.v[0], out.v[1]);
    /* clipping to MV_UPP - 1 / MV_LOW + 1 and denominator > 31 -> 31 */
    mv.v[0] = 16000; mv.v[1] = -16000;
    out = unpack(call7(av2_get_mv_projection, pack(mv), 31, 1, 0, 0, 0, 0));
    CHECK(out.v[0] == 65535 && out.v[1] == -65535, "KAT projection clip");
    mv.v[0] = 31 * 64; mv.v[1] = 0;
    out = unpack(call7(av2_get_mv_projection, pack(mv), 1, 40, 0, 0, 0, 0));
    CHECK(out.v[0] == 64 && out.v[1] == 0, "KAT projection den 40 -> 31: %d", out.v[0]);

    clear_frame_state();
    memset(mi_base, 0, (size_t)MI_STRIDE * MI_ROWS_ALLOC * MI_SIZE_BYTES);
    /* 7.12.2.2: block 16x16 at MiRow 4, MiCol 8: x = 39, y = 23;
     * params (100000, -2000, 65600, 128, -64, 65536): xc = 64*39 + 128*23 +
     * 100000 = 105440, yc = -64*39 - 2000 = -4496.
     * EIGHTH: (-1, 13); QUARTER: (0, 12); ONE_PEL: lower (0, 12) -> (0, 8). */
    F(MiRows) = 32; F(MiCols) = 32; F(MiRow) = 4; F(MiCol) = 8; F(MiSize) = K_BLOCK_16X16;
    int32_t wp[6] = {100000, -2000, 65600, 128, -64, 65536};
    out = unpack(call7(av2_get_warp_motion_vector, (long)wp, K_MV_PRECISION_EIGHTH_PEL, 0, 0, 0, 0, 0));
    CHECK(out.v[0] == -1 && out.v[1] == 13, "KAT warp mv 1/8: %d,%d", out.v[0], out.v[1]);
    out = unpack(call7(av2_get_warp_motion_vector, (long)wp, K_MV_PRECISION_QUARTER_PEL, 0, 0, 0, 0, 0));
    CHECK(out.v[0] == 0 && out.v[1] == 12, "KAT warp mv 1/4: %d,%d", out.v[0], out.v[1]);
    out = unpack(call7(av2_get_warp_motion_vector, (long)wp, K_MV_PRECISION_ONE_PEL, 0, 0, 0, 0, 0));
    CHECK(out.v[0] == 0 && out.v[1] == 8, "KAT warp mv 1: %d,%d", out.v[0], out.v[1]);

    /* 7.11 / 7.12: hand-traced block 16x16 at (8, 8), 32x32 MI frame,
     * SbSize 128x128 (not a superblock row border), single LAST.  Left
     * neighbour 4x16 at (8, 7) NEARMV mv (8, 16); above neighbour 16x4 at
     * (7, 8) NEWMV mv (8, 16); everything else written intra 4x4. */
    for (int r = 0; r < 32; r++)
        for (int c = 0; c < 32; c++) {
            MV2 z = {{0, 0}};
            set_block_kat(r, c, K_BLOCK_4X4, 0, K_INTRA_FRAME, NONE, 0, z);
        }
    mv.v[0] = 8; mv.v[1] = 16;
    set_block_kat(8, 7, bsize_of(1, 4), 1, 0, NONE, K_NEARMV, mv);
    set_block_kat(7, 8, bsize_of(4, 1), 1, 0, NONE, K_NEWMV, mv);
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) MI_RF(8 + i, 8 + j, 0) = NONE;
    F(MiRows) = 32; F(MiCols) = 32; F(MiRowStart) = 0; F(MiColStart) = 0; F(MiRowEnd) = 32; F(MiColEnd) = 32;
    F(MiRow) = 8; F(MiCol) = 8; F(MiSize) = K_BLOCK_16X16; F(SbSize) = K_BLOCK_128X128;
    F(AvailU) = 1; F(AvailL) = 1;
    FA(RefFrame, 0) = 0; FA(RefFrame, 1) = NONE;
    F(NumTotalRefs) = 2; F(max_drl_bits_minus_1) = 3; F(FrameMvPrecision) = K_MV_PRECISION_EIGHTH_PEL;
    SEQF(DrlReorder) = K_DRL_REORDER_DISABLED;
    F(ClosestPast) = NONE; F(ClosestFuture) = NONE; F(OrigClosestPast) = NONE; F(OrigClosestFuture) = NONE;
    ASM1(av2_find_mode_ctx, 0);
    /* leftA (NEARMV: no NEWMV), aboveA (NEWMV), leftB, aboveB (NEWMV):
     * nearestMatch 2, NewMvCount 2 -> NewMvContext 4; the first warp scan
     * hit is (3, -1); RefFrames[1] == RefFrame[1] == NONE sets
     * WarpSampleFound[1] */
    CHECK(F(NewMvContext) == 4, "KAT NewMvContext %d", F(NewMvContext));
    CHECK(F(WarpMvCount) == 0 && FA(WarpSampleFound, 0) == 1 && FA(WarpSampleFound, 1) == 1, "KAT warp ctx");
    CHECK(F(ExtendDeltaRow) == 3 && F(ExtendDeltaCol) == -1, "KAT ExtendDelta %d,%d", F(ExtendDeltaRow),
          F(ExtendDeltaCol));
    garble_outputs();
    ASM1(av2_find_mv_stack, 0);
    /* (8, 16) found at (11, 7) with weight 1, then matched by (7, 11),
     * (8, 7), (7, 8) -> weight 4; global (0, 0) appended by extra search */
    CHECK(F(NumMvFound) == 2, "KAT NumMvFound %d", F(NumMvFound));
    CHECK(FA(RefStackMv, 0) == 8 && FA(RefStackMv, 1) == 16 && FA(RefStackMv, 4) == 0 && FA(RefStackMv, 5) == 0,
          "KAT RefStackMv");
    CHECK(FA(RefStackRowOffset, 0) == 3 && FA(RefStackColOffset, 0) == -1 && FA(RefStackRowOffset, 1) == 0 &&
              FA(RefStackColOffset, 1) == 0, "KAT offsets");
    CHECK(I32(MVP_WeightStack) == 4, "KAT weight %d", I32(MVP_WeightStack));
    for (int i = 0; i < 6; i++) CHECK(FA(RefStackCwp, i) == K_CWP_EQUAL, "KAT cwp");
    ASM1(av2_find_warp_samples, 0);
    /* above 16x4 at (7, 8): mid (29, 39) -> (232, 312, 240, 328); left 4x16
     * at (8, 7): mid (39, 29) -> (312, 232, 320, 248) */
    CHECK(F(NumSamples) == 2, "KAT NumSamples %d", F(NumSamples));
    int expc[8] = {232, 312, 240, 328, 312, 232, 320, 248};
    for (int i = 0; i < 8; i++) CHECK(FA(CandList, i) == expc[i], "KAT CandList[%d] %d", i, FA(CandList, i));

    /* 7.22: block 8x8 at (8, 8), LAST only, mv (1000, -3), method 0:
     * compression_mv(1000) = (1000 >> 5) + (5 << 4) = 111, -3 stays -3;
     * single list copied into list 1 */
    SEQF(enable_ref_frame_mvs) = 1;
    mv.v[0] = 1000; mv.v[1] = -3;
    set_block_kat(8, 8, K_BLOCK_8X8, 1, 0, NONE, K_NEWMV, mv);
    F(YMode) = K_NEWMV;
    call7(av2_motion_field_storage, 8, 8, K_BLOCK_8X8, 0, 0, 0, 0);
    uint8_t *e = mf_entry(NSLOTS, 4, 4);
    CHECK(*(int16_t *)e == 111 && *(int16_t *)(e + 2) == -3 && *(int16_t *)(e + 4) == 111 &&
              *(int16_t *)(e + 6) == -3 && (int8_t)e[8] == 0 && (int8_t)e[9] == 0,
          "KAT storage %d,%d,%d,%d,%d,%d", *(int16_t *)e, *(int16_t *)(e + 2), *(int16_t *)(e + 4), *(int16_t *)(e + 6),
          (int8_t)e[8], (int8_t)e[9]);

    /* 7.9: 16x16 MI frame, OrderHint 4, LAST = slot 0 at 2 (saves one
     * reference at 0), BWD = slot 1 at 6 (saves LAST's 2).  Projections:
     * (1, fwd) then (0, fwd) then (1, bwd).  Slot 1 at (2, 3): ref 0,
     * mv (-160, 320) -> refOffset 4, projMv (-80, 160) -> (1, 5).  Slot 0 at
     * (6, 6): mv (64, -64), refOffset 2, refToCur -2 -> projMv (-64, 64) ->
     * (5, 7).  The backward pass has refOffset -4 and adds nothing. */
    clear_frame_state();
    F(MiRows) = 16; F(MiCols) = 16; F(FrameWidth) = 64; F(FrameHeight) = 64;
    F(SbSize) = K_BLOCK_64X64; F(ProjStep) = 1; F(OrderHint) = 4;
    F(NumTotalRefs) = 2; F(NumPastRefs) = 1; F(NumFutureRefs) = 1;
    FA(OrderHints, 0) = 2; FA(OrderHints, 1) = 6; FA(ref_frame_idx, 0) = 0; FA(ref_frame_idx, 1) = 1;
    for (int s = 0; s < 2; s++) {
        REFF(s, RefFrameType) = K_INTER_FRAME;
        REFF(s, RefFrameWidth) = 64; REFF(s, RefFrameHeight) = 64;
        REFF(s, RefNumTotalRefs) = 1;
        for (int y = 0; y < 8; y++)
            for (int x = 0; x < 8; x++) { mf_entry(s, y, x)[8] = (uint8_t)NONE; mf_entry(s, y, x)[9] = (uint8_t)NONE; }
    }
    REFF(0, RefOrderHint) = 2; SAVED_OH(0, 0) = 0;
    REFF(1, RefOrderHint) = 6; SAVED_OH(1, 0) = 2;
    e = mf_entry(1, 2, 3);
    e[8] = 0; e[9] = 0;
    *(int16_t *)e = (int16_t)compression_mv(-160); *(int16_t *)(e + 2) = (int16_t)compression_mv(320);
    *(int16_t *)(e + 4) = *(int16_t *)e; *(int16_t *)(e + 6) = *(int16_t *)(e + 2);
    CHECK(*(int16_t *)e == -68 && *(int16_t *)(e + 2) == 84, "KAT compression_mv");
    e = mf_entry(0, 6, 6);
    e[8] = 0;
    *(int16_t *)e = (int16_t)compression_mv(64); *(int16_t *)(e + 2) = (int16_t)compression_mv(-64);
    for (int pass = 0; pass < 2; pass++) {
        SEQF(enable_tip) = pass;
        memset(mf_work, 0xA5, (size_t)MF_STRIDE * MF_ROWS * MFW_SIZE);
        F(ClosestPast) = 5; F(ClosestFuture) = 5;
        int rc = ASM0(av2_motion_field_estimation);
        CHECK(rc == 0, "KAT estimation rc");
        int nvalid = 0;
        for (int y = 0; y < 8; y++)
            for (int x = 0; x < 8; x++) nvalid += W_VALID(y, x);
        CHECK(nvalid == 2, "KAT estimation valid count %d", nvalid);
        CHECK(W_VALID(1, 5) && W_MV(1, 5, 0) == -160 && W_MV(1, 5, 1) == 320 && W_OFFSET(1, 5) == 4, "KAT (1,5)");
        CHECK(W_VALID(5, 7) && W_MV(5, 7, 0) == 64 && W_MV(5, 7, 1) == -64 && W_OFFSET(5, 7) == 2, "KAT (5,7)");
        if (pass == 0)
            CHECK(F(ClosestPast) == NONE && F(ClosestFuture) == NONE, "KAT Closest without TIP");
        else
            CHECK(F(ClosestPast) == 0 && F(ClosestFuture) == 1, "KAT Closest with TIP %d %d", F(ClosestPast),
                  F(ClosestFuture));
    }
    /* 7.10: refOffset rel(6, 2) = 4: (1, 5) stays (-160, 320); (5, 7)
     * becomes (64, -64) * 4 / 2 = (128, -128); every offset becomes 4 */
    F(TipFrameMode) = K_TIP_FRAME_AS_REF; F(use_ref_frame_mvs) = 1; F(HasBothRefs) = 1; F(FrameType) = K_INTER_FRAME;
    int rc = ASM0(av2_setup_tip_motion_field);
    CHECK(rc == 0, "KAT setup tip rc %d", rc);
    CHECK(W_MV(1, 5, 0) == -160 && W_MV(1, 5, 1) == 320 && W_MV(5, 7, 0) == 128 && W_MV(5, 7, 1) == -128 &&
              W_OFFSET(0, 0) == 4 && W_OFFSET(5, 7) == 4 && !W_VALID(0, 0),
          "KAT setup tip field");
    /* get_tip_cand at (10, 14) (8x8 (5, 7)), Mvs[10][14][0] = (8, 8):
     * past 2 / ref 4 -> (64, -64) + (8, 8) = (72, -56); future -2 ->
     * (-64, 64) + (8, 8) = (-56, 72) */
    mv.v[0] = 8; mv.v[1] = 8;
    set_block_kat(10, 14, K_BLOCK_4X4, 1, K_TIP_FRAME, NONE, K_NEARMV, mv);
    int32_t tc[4] = {0, 0, 0, 0};
    call7(av2_get_tip_cand, 10, 14, (long)tc, 0, 0, 0, 0);
    CHECK(tc[0] == 72 && tc[1] == -56 && tc[2] == -56 && tc[3] == 72, "KAT tip cand %d,%d %d,%d", tc[0], tc[1], tc[2],
          tc[3]);
    /* conformance: ClosestPast NONE -> AV2_EFORMAT */
    F(ClosestPast) = NONE;
    CHECK(ASM0(av2_setup_tip_motion_field) == 3, "KAT setup tip conformance");
}

int main(void)
{
    ctx_init();
    test_kat();
    test_leaf_random(20000);
    test_block_processes_random(8000);
    test_storage_random(1500);
    test_motion_field_random(600);
    test_build_tip_random(150);
    CHECK(regs_clobbered == 0, "callee-saved registers / r15 / rsp not preserved");
    for (int i = 0; i < CV_N; i++) {
        CHECK(cv[i] > 0, "coverage: %s never exercised", cv_name[i]);
        if (getenv("AV2_MVPRED_COVERAGE")) fprintf(stderr, "%-24s %ld\n", cv_name[i], cv[i]);
    }
    printf("av2_mvpred_test: %d checks, %d failures\n", checks, fails);
    return fails != 0;
}

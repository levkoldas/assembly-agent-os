/* av2_residual_test.c - host test of lib/media/av2_residual.asm.
 *
 * Reference: a test-local C transcription of the AV2 v1.0.0 specification
 * (5.20.7.22-5.20.7.32 compute_prediction, residual, transform_block,
 * coeffs, read_quant, compute_tx_type, get_scan, read_cfl_alphas,
 * 5.20.8.2-5.20.8.3 transform_type / get_tx_set, the 8.3.2 CDF selection of
 * those elements and the 8.2 symbol decoder), written from the spec text and
 * independent of the assembly.
 *
 * Checks:
 *   1. get_scan known answers (hand-derived 4x4 diagonal) and every
 *      size/class against the spec loops;
 *   2. residual() decoding of random symbol data against the C model:
 *      every Quant of every transform block, eob, TxType / sec_tx_type /
 *      most_probable_stx_set / cctx_type, Above/Left level and DC contexts,
 *      TxTypes, LrTxSkip, DeblockingTxSizes, TxRowBase/TxColBase,
 *      BlockDecoded, the adapted Tile CDF context and the ordered log of
 *      prediction / dequant / reconstruct calls;
 *   3. coefficient round trips: every coeffs() call of check 2 is
 *      re-encoded with av2_enc_coeffs (same block state, fresh CDFs) and the
 *      stream is decoded again by the assembly and by the C model, which
 *      must reproduce the identical results and CDF state;
 *   4. compute_prediction call sequence / IntraPred copy and
 *      read_cfl_alphas against the model;
 *   5. a known-answer all_zero context check and coverage assertions for
 *      every tx size, class, set, TCQ, parity hiding, FSC, Golomb, CCTX
 *      and secondary transform path.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_residual_offsets.gen.h"

/* ------------------------------------------------------------ assembly */
uint64_t res_call(void *ctx, void *fn, uint64_t a, uint64_t b, uint64_t c,
                  uint64_t d, uint64_t e);
__asm__(".text\n"
        ".globl res_call\n"
        "res_call:\n"
        "  push %r15\n"
        "  mov %rdi, %r15\n"
        "  mov %rsi, %rax\n"
        "  mov %rdx, %rdi\n"
        "  mov %rcx, %rsi\n"
        "  mov %r8, %rdx\n"
        "  mov %r9, %rcx\n"
        "  mov 16(%rsp), %r8\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");

extern char av2_compute_prediction[], av2_residual[], av2_read_cfl_alphas[],
    av2_enc_coeffs[], av2_init_symbol[], av2_init_non_coeff_cdfs[],
    av2_init_coeff_cdfs[];
const uint16_t *av2_get_scan(uint32_t txSz, uint32_t txClass);
void av2_se_init(void *se, void *buf, uint64_t cap, uint32_t disable);
int av2_se_finish(void *se);

extern const uint8_t av2_tx_width[], av2_tx_height[], av2_tx_width_log2[],
    av2_tx_height_log2[], av2_tx_size_sqr[], av2_tx_size_sqr_up[],
    av2_adjusted_tx_size[], av2_sig_ref_diff_offset[], av2_size_class[],
    av2_md_idx_to_type[], av_mode_to_angle[], av2_mode_to_txfm[],
    av2_num_4x4_blocks_wide[], av2_num_4x4_blocks_high[],
    av2_mi_width_log2[], av2_mi_height_log2[], av2_max_tx_size_rect[],
    av2_size_group[], av2_prob_inc[];
extern const int8_t av2_para_adjustment_list[];

static int failures;
#define CHECK(c, ...)                                                          \
    do {                                                                       \
        if (!(c)) {                                                            \
            if (failures < 40) {                                               \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);           \
                fprintf(stderr, __VA_ARGS__);                                  \
                fputc('\n', stderr);                                           \
            }                                                                  \
            failures++;                                                        \
        }                                                                      \
    } while (0)

/* ------------------------------------------------------- spec constants */
enum { DCT_DCT = 0, ADST_DCT, DCT_ADST, ADST_ADST, FLIPADST_DCT, DCT_FLIPADST,
       FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST, IDTX, V_DCT, H_DCT,
       V_ADST, H_ADST, V_FLIPADST, H_FLIPADST };
enum { DC_PRED = 0, V_PRED, H_PRED, D45_PRED, D135_PRED, D113_PRED, D157_PRED,
       D203_PRED, D67_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED,
       PAETH_PRED, UV_CFL_PRED };
enum { TX_4X4 = 0, TX_8X8, TX_16X16, TX_32X32, TX_64X64, TX_SIZES_ALL = 25 };
enum { TX_CLASS_2D = 0, TX_CLASS_HORIZ = 1, TX_CLASS_VERT = 2 };
enum { TX_SET_DCTONLY = 0, TX_SET_WIDE_64, TX_SET_HIGH_64, TX_SET_WIDE_32,
       TX_SET_HIGH_32, TX_SET_INTRA_1, TX_SET_INTRA_2, TX_SET_INTER_1 = 5,
       TX_SET_INTER_2 = 6, TX_SET_DCT_IDTX = 7, TX_SET_DCT_IDTX_IDDCT = 8 };
#define NUM_BASE_LEVELS 2
#define COEFF_BASE_RANGE 3
#define LF_NUM_BASE_LEVELS 4
#define MAX_BASE_BR_RANGE (COEFF_BASE_RANGE + NUM_BASE_LEVELS + 1)
#define PHTHRESH 4
#define LF_SIG_COEF_CONTEXTS_2D 21
#define LF_SIG_COEF_CONTEXTS 33
#define LF_SIG_COEF_CONTEXTS_2D_UV 8
#define SIG_COEF_CONTEXTS 20
#define TXB_SKIP_CONTEXTS 10
#define IST_4X4_HEIGHT 8
#define IST_8X8_HEIGHT 32
#define IST_8X8_HEIGHT_RED 20
#define INTRA_FRAME 8
#define BLOCK_4X4 0
#define BLOCK_64X64 12
#define BLOCK_INVALID 29
#define CHROMA_PART 2
#define CFL_MULTI 2

/* ------------------------------------------------------------- context */
#define MAXMI 64
#define MISTRIDE (MAXMI + 64)
#define MIROWS (MAXMI + 64)
static uint8_t *ctx;
static uint8_t *mi_base;
static uint8_t *cdf_frame, *cdf_tile;
static uint8_t ctxarr[4][3][MISTRIDE]; /* above level, above dc, left level, left dc */
static uint16_t *planes[3];
#define PLANE_W 512
#define PLANE_H 512

#define C32(o) (*(int32_t *)(ctx + (o)))
#define C8(o) (*(uint8_t *)(ctx + (o)))
#define C64(o) (*(uint64_t *)(ctx + (o)))
static uint8_t *mi_at(int r, int c) { return mi_base + ((size_t)r * MISTRIDE + c) * MI_SIZE_BYTES; }

/* ----------------------------------------------------------- random */
static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}
static int rn(int n) { return (int)(rnd() % (uint32_t)n); }

/* ------------------------------------------------------- model state */
typedef struct {
    int MiRows, MiCols, MiRow, MiCol, MiSize, ChromaMiRow, ChromaMiCol, ChromaMiSize;
    int HasChroma, AvailU, AvailL, AvailUChroma, AvailLChroma, PlaneStart, TreeType;
    int Lossless, YMode, UVMode, AngleDeltaY, AngleDeltaUV, MrlIndex, PaletteSizeY;
    int RefFrame1, is_inter, skip_flag, fsc_mode, interintra_mode, compound_type;
    int FrameIsIntra, SbSize, reduced_tx_set, allow_tcq, allow_parity_hiding;
    int subX, subY, enable_fsc, enable_chroma_dctonly, enable_inter_ist, enable_intra_ist;
    int enable_cctx, enable_cfl_intra, enable_mhccp, CflAllowedInSdp;
    /* outputs */
    int EobU, cctx_type, TxType, sec_tx_type, mpss, PlaneTxType;
    int cfl_mhccp, cfl_index, cfl_mh_dir, CflAlphaU, CflAlphaV;
} Blk;
static Blk B;

/* input grids (luma MI) */
static uint8_t gFsc[MIROWS][MISTRIDE], gLumaTx[MIROWS][MISTRIDE], gMiddle[MIROWS][MISTRIDE],
    gScanOrder[MIROWS][MISTRIDE], gMiSizes[MIROWS][MISTRIDE];
static uint16_t gRowBase[MIROWS][MISTRIDE], gColBase[MIROWS][MISTRIDE];
/* model output grids */
static uint8_t mTxTypes[MIROWS][MISTRIDE], mLrSkip[MIROWS][MISTRIDE], mDts[3][MIROWS][MISTRIDE];
static uint16_t mTxRowBase[2][MIROWS][MISTRIDE], mTxColBase[2][MIROWS][MISTRIDE];
static uint8_t mCtx[4][3][MISTRIDE];
static uint8_t mBD[3][66][130];
static uint8_t *mCdf;
static int32_t mQuant[1024];
static int8_t mQuantSign[1024];
static int mLevel[32][32];
static int mErr;

/* --------------------------------------------------------- symbol decoder */
typedef struct {
    const uint8_t *data;
    long sz, bitpos;
    int maxBits;
    uint32_t value, range;
} SD;
static SD sd;
static uint32_t f_bits(int n) {
    uint32_t x = 0;
    for (int i = 0; i < n; i++) {
        long p = sd.bitpos++;
        int b = p / 8 < sd.sz ? (sd.data[p / 8] >> (7 - p % 8)) & 1 : 0;
        x = 2 * x + (uint32_t)b;
    }
    return x;
}
static void sd_init(const uint8_t *d, long sz) {
    sd.data = d; sd.sz = sz; sd.bitpos = 0;
    int numBits = sz * 8 < 15 ? (int)(sz * 8) : 15;
    uint32_t buf = f_bits(numBits);
    uint32_t padded = buf << (15 - numBits);
    sd.value = ((1u << 15) - 1) ^ padded;
    sd.range = 1u << 15;
    sd.maxBits = (int)(8 * sz) - 15;
}
static int floorlog2(uint32_t x) { int n = -1; while (x) { x >>= 1; n++; } return n; }
static int clip3(int lo, int hi, int x) { return x < lo ? lo : x > hi ? hi : x; }
static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }
static int read_bool(void) {
    uint32_t cur = sd.range >> 1;
    int symbol = sd.value < cur;
    if (!symbol) sd.value -= cur;
    int numBits = clip3(0, 1, sd.maxBits);
    uint32_t newData = f_bits(numBits);
    sd.value = (sd.value << 1) | (newData ^ 1);
    sd.maxBits -= 1;
    return symbol;
}
static int L(int n) { int x = 0; for (int i = 0; i < n; i++) x = 2 * x + read_bool(); return x; }
static int S(uint16_t *cdf, int N) {
    uint32_t cur = sd.range, prev;
    int symbol = -1;
    do {
        symbol++;
        prev = cur;
        uint32_t f = symbol == N - 1 ? 0 : (1u << 15) - cdf[symbol];
        uint32_t pp = ((f >> 7) << 4) + av2_prob_inc[(N - 2) * 8 + symbol];
        cur = (((sd.range >> 8) * pp) >> 7) << 3;
    } while (sd.value < cur);
    uint32_t newRange = prev - cur, newValue = sd.value - cur;
    int bits = 15 - floorlog2(newRange);
    sd.range = newRange << bits;
    int numBits = clip3(0, bits, sd.maxBits);
    uint32_t newData = f_bits(numBits);
    uint32_t padded = newData << (bits - numBits);
    uint32_t mask = (1u << bits) - 1;
    sd.value = (newValue << bits) | (padded ^ mask);
    sd.maxBits -= bits;
    int ti = cdf[N] > 31 ? 2 : cdf[N] > 15 ? 1 : 0;
    int rate = 3 + ti + imin(floorlog2((uint32_t)N), 2) + av2_para_adjustment_list[cdf[N - 1] * 3 + ti];
    for (int i = 0; i < N - 1; i++) {
        if (i < symbol) cdf[i] -= cdf[i] >> rate;
        else cdf[i] += ((1 << 15) - cdf[i]) >> rate;
    }
    cdf[N] += cdf[N] < 32;
    return symbol;
}
/* CDF row: context base + byte offset, row index idx of N + 1 words */
static uint16_t *row(uint32_t off, int idx, int N) { return (uint16_t *)(mCdf + off) + idx * (N + 1); }

/* ------------------------------------------------------- call logging */
typedef struct { int k, a[10]; } Ev;
#define MAXEV 8192
static Ev evs[2][MAXEV];
static int nev[2];
static int logwho; /* 0 = assembly run, 1 = model */
static void logev(int k, int n, const int *a) {
    if (nev[logwho] >= MAXEV) return;
    Ev *e = &evs[logwho][nev[logwho]++];
    memset(e, 0, sizeof *e);
    e->k = k;
    for (int i = 0; i < n; i++) e->a[i] = a[i];
}
enum { EV_INTRA = 1, EV_INTER, EV_PAL, EV_CFL, EV_WEDGE, EV_IMV, EV_BLEND, EV_DQ,
       EV_SDQ, EV_GDQ, EV_RECON, EV_IBC, EV_COEFFS };

/* stubs called by the assembly (r15 = ctx, preserved by C) */
uint32_t av2_get_plane_residual_size(uint32_t subsize, uint32_t plane);
void av2_update_ibc_buffers(uint32_t r, uint32_t c) { int a[2] = {(int)r, (int)c}; logev(EV_IBC, 2, a); }
int av2_predict_intra(int plane, int x, int y, int hl, int ha, int ur, int bl, int mode, int lw, int lh) {
    int a[9] = {plane, x, y, hl, ha, ur, bl, mode, lw * 16 + lh};
    logev(EV_INTRA, 9, a);
    return 0;
}
int av2_predict_inter(int plane, int x, int y, int w, int h, int r, int c, int tip, int s8) {
    int a[9] = {plane, x, y, w, h, r, c, tip, s8};
    logev(EV_INTER, 9, a);
    return 0;
}
void av2_predict_palette(int x, int y, int bx, int by, int t) { int a[5] = {x, y, bx, by, t}; logev(EV_PAL, 5, a); }
void av2_predict_chroma_from_luma(int p, int x, int y, int t) { int a[4] = {p, x, y, t}; logev(EV_CFL, 4, a); }
void av2_wedge_mask(int w, int h) { int a[2] = {w, h}; logev(EV_WEDGE, 2, a); }
void av2_intra_mode_variant_mask(int w, int h) { int a[2] = {w, h}; logev(EV_IMV, 2, a); }
void av2_mask_blend(int p, int x, int y, int w, int h) { int a[5] = {p, x, y, w, h}; logev(EV_BLEND, 5, a); }
static int32_t asmQ[64][1024];
static int nAsmQ;
void av2_dequant(int p, int t) {
    int a[2] = {p, t};
    logev(EV_DQ, 2, a);
    if (logwho == 0 && nAsmQ < 64) memcpy(asmQ[nAsmQ++], ctx + AV2D_Quant, 4096);
}
void av2_save_dequant(int p, int t) { int a[2] = {p, t}; logev(EV_SDQ, 2, a); }
void av2_get_dequant(int p, int t, int c) { int a[3] = {p, t, c}; logev(EV_GDQ, 3, a); }
int av2_reconstruct(int p, int x, int y, int t) { int a[4] = {p, x, y, t}; logev(EV_RECON, 4, a); return 0; }

/* Subsampled_Size[ BLOCK_SIZES ][ 2 ][ 2 ] (5.20.7.26) */
static const uint8_t subsampled_size[29][2][2] = {
    {{0, 0}, {0, 0}}, {{1, 0}, {29, 0}}, {{2, 29}, {0, 0}}, {{3, 2}, {1, 0}},
    {{4, 3}, {19, 1}}, {{5, 20}, {3, 2}}, {{6, 5}, {4, 3}}, {{7, 6}, {21, 4}},
    {{8, 22}, {6, 5}}, {{9, 8}, {7, 6}}, {{10, 9}, {23, 7}}, {{11, 24}, {9, 8}},
    {{12, 11}, {10, 9}}, {{13, 12}, {29, 10}}, {{14, 29}, {12, 11}},
    {{15, 14}, {13, 12}}, {{16, 15}, {29, 13}}, {{17, 29}, {15, 14}},
    {{18, 17}, {16, 15}}, {{19, 1}, {29, 1}}, {{20, 29}, {2, 2}},
    {{21, 4}, {25, 19}}, {{22, 26}, {5, 20}}, {{23, 7}, {27, 21}},
    {{24, 28}, {8, 22}}, {{25, 19}, {29, 19}}, {{26, 29}, {20, 20}},
    {{27, 21}, {29, 25}}, {{28, 29}, {22, 26}}};
uint32_t av2_get_plane_residual_size(uint32_t subsize, uint32_t plane) {
    int sx = plane ? B.subX : 0, sy = plane ? B.subY : 0;
    return subsampled_size[subsize][sx][sy];
}
static int gprs(int s, int p) { return (int)av2_get_plane_residual_size((uint32_t)s, (uint32_t)p); }
static int bw4(int s) { return av2_num_4x4_blocks_wide[s]; }
static int bh4(int s) { return av2_num_4x4_blocks_high[s]; }
static int TW(int t) { return av2_tx_width[t]; }
static int TH(int t) { return av2_tx_height[t]; }

/* --------------------------------------------------------- spec model */
static int is_directional_mode(int m) { return m >= V_PRED && m <= D67_PRED; }
static int get_tx_class(int t) {
    if (t == V_DCT || t == V_ADST || t == V_FLIPADST) return TX_CLASS_VERT;
    if (t == H_DCT || t == H_ADST || t == H_FLIPADST) return TX_CLASS_HORIZ;
    return TX_CLASS_2D;
}
static int get_tx_set(int txSz, int plane) {
    int sq = av2_tx_size_sqr[txSz], up = av2_tx_size_sqr_up[txSz];
    if (up > TX_32X32) {
        if (sq >= TX_32X32) return TX_SET_DCTONLY;
        return TW(txSz) > TH(txSz) ? TX_SET_WIDE_64 : TX_SET_HIGH_64;
    }
    if (up == TX_32X32 && sq != TX_32X32) return TW(txSz) > TH(txSz) ? TX_SET_WIDE_32 : TX_SET_HIGH_32;
    if (!B.is_inter && up == TX_32X32) return TX_SET_DCTONLY;
    int red = plane == 0 ? B.reduced_tx_set : B.enable_chroma_dctonly;
    if (up == TX_32X32 || red == 1) return B.is_inter ? TX_SET_DCT_IDTX : TX_SET_INTRA_2;
    else if (red == 2) return TX_SET_DCT_IDTX;
    else if (red == 3) return B.is_inter ? TX_SET_DCT_IDTX_IDDCT : TX_SET_INTRA_2;
    if (B.is_inter) return sq == TX_16X16 ? TX_SET_INTER_2 : TX_SET_INTER_1;
    return TX_SET_INTRA_1;
}
static const uint8_t inSetIntra[7][16] = {
    {1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0}, {1,1,0,0,1,0,0,0,0,0,0,1,0,0,0,0},
    {1,0,1,0,0,1,0,0,0,0,1,0,0,0,0,0}, {1,1,0,0,1,0,0,0,0,1,1,1,1,0,1,0},
    {1,0,1,0,0,1,0,0,0,1,1,1,0,1,0,1}, {1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1},
    {1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1}};
static const uint8_t inSetInter[9][16] = {
    {1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0}, {1,1,0,0,1,0,0,0,0,0,0,1,0,0,0,0},
    {1,0,1,0,0,1,0,0,0,0,1,0,0,0,0,0}, {1,1,0,0,1,0,0,0,0,1,1,1,1,0,1,0},
    {1,0,1,0,0,1,0,0,0,1,1,1,0,1,0,1}, {1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1},
    {1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0}, {1,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0},
    {1,0,0,0,0,0,0,0,0,1,1,1,0,0,0,0}};
static int is_tx_type_in_set(int s, int t) { return B.is_inter ? inSetInter[s][t] : inSetIntra[s][t]; }
static int wide_angle_mode(int mode, int w, int h, int pAngle) {
    if ((h == 2 * w && pAngle < 61) || (h == 4 * w && pAngle < 73) || (h == 8 * w && pAngle < 82) ||
        (h == 16 * w && pAngle < 86))
        return D203_PRED;
    if ((w == 2 * h && pAngle > 270 - 61) || (w == 4 * h && pAngle > 270 - 73) ||
        (w == 8 * h && pAngle > 270 - 82) || (w == 16 * h && pAngle > 270 - 86))
        return D45_PRED;
    return mode;
}
static const int mrlDelta[4] = {0, 1, -1, 0};
static int compute_tx_type(int plane, int txSz, int blockX, int blockY) {
    if (B.Lossless && plane == 0 && B.fsc_mode) return IDTX;
    if (B.Lossless) {
        if (!B.is_inter) {
            int fm = B.PlaneStart == 0 ? B.fsc_mode : gFsc[B.ChromaMiRow][B.ChromaMiCol];
            return fm ? IDTX : DCT_DCT;
        }
        if (B.is_inter && txSz != TX_4X4) return IDTX;
        if (plane > 0) {
            int x4 = imax(B.MiCol, blockX << B.subX), y4 = imax(B.MiRow, blockY << B.subY);
            if (B.is_inter && gLumaTx[y4][x4] != TX_4X4) return IDTX;
            if (!B.FrameIsIntra && B.MiRow == B.ChromaMiRow && B.MiCol == B.ChromaMiCol) return mTxTypes[y4][x4];
            return mTxTypes[B.MiRow][B.MiCol];
        }
    }
    int txSet = get_tx_set(txSz, plane);
    if (plane == 0) return mTxTypes[blockY][blockX];
    if (B.enable_chroma_dctonly) return DCT_DCT;
    int txType;
    if (B.is_inter) {
        int x4 = imax(B.MiCol, blockX << B.subX), y4 = imax(B.MiRow, blockY << B.subY);
        txType = mTxTypes[y4][x4];
        if (!is_tx_type_in_set(txSet, txType)) return DCT_DCT;
        return txType;
    }
    if (is_directional_mode(B.UVMode)) {
        int pAngle = av_mode_to_angle[B.UVMode] + B.AngleDeltaUV * 3;
        txType = av2_mode_to_txfm[wide_angle_mode(B.UVMode, TW(txSz), TH(txSz), pAngle)];
    } else
        txType = av2_mode_to_txfm[B.UVMode];
    if (!is_tx_type_in_set(txSet, txType)) return DCT_DCT;
    return txType;
}
static const uint8_t invSet1[16] = {IDTX, V_DCT, H_DCT, V_ADST, H_ADST, V_FLIPADST, H_FLIPADST, DCT_DCT,
    ADST_DCT, DCT_ADST, FLIPADST_DCT, DCT_FLIPADST, ADST_ADST, FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST};
static const uint8_t invSet2[12] = {IDTX, V_DCT, H_DCT, DCT_DCT, ADST_DCT, DCT_ADST, FLIPADST_DCT,
    DCT_FLIPADST, ADST_ADST, FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST};
static const uint8_t invSet3[2] = {IDTX, DCT_DCT};
static const uint8_t invSet4[4] = {DCT_DCT, V_DCT, H_DCT, IDTX};
static const uint8_t invLong[2][2][4] = {{{V_DCT, V_ADST, V_FLIPADST, IDTX}, {H_DCT, H_ADST, H_FLIPADST, IDTX}},
    {{DCT_DCT, ADST_DCT, FLIPADST_DCT, H_DCT}, {DCT_DCT, DCT_ADST, DCT_FLIPADST, V_DCT}}};

/* coverage */
static int cov_txsz[2][25], cov_class[3], cov_set[2][9], cov_tcq, cov_hidden, cov_fsc, cov_golomb,
    cov_cctx, cov_sec, cov_mpss, cov_lossless_inter, cov_eobx, cov_allzero, cov_cfl, cov_mhdir,
    cov_ph_dc_zero_level;

static int tx_ctx(int txSz, int eob, int clamp) {
    int bwl = imin(av2_tx_width_log2[txSz], 5);
    int eoby = (eob - 1) >> bwl, eobx = (eob - 1) - (eoby << bwl), diag = eobx + eoby;
    int lim = clamp ? imin(TW(txSz), 32) + imin(TH(txSz), 32) - 4 : TW(txSz) + TH(txSz) - 4;
    return diag < 2 ? 1 : diag > lim ? 2 : 0;
}
static void transform_type(int x4, int y4, int txSz, int eob) {
    int set = get_tx_set(txSz, 0);
    cov_set[B.is_inter][set]++;
    int T;
    if (B.fsc_mode) T = IDTX;
    else if (!B.is_inter && eob == 1) T = DCT_DCT;
    else if (B.Lossless && B.is_inter) {
        if (txSz == TX_4X4) { T = S(row(CDF_LosslessInterTxTypeCdf, 0, 2), 2) ? IDTX : DCT_DCT; cov_lossless_inter++; }
        else T = IDTX;
    } else if (set > 0 && !B.Lossless && !(B.reduced_tx_set == 2 && B.is_inter == 0)) {
        int lsd = 1;
        if (set == TX_SET_WIDE_32 || set == TX_SET_HIGH_32) lsd = S(row(CDF_IsLongSideDctCdf, B.is_inter, 2), 2);
        int sq = av2_tx_size_sqr[txSz];
        int dir = (set == TX_SET_WIDE_64 || set == TX_SET_WIDE_32) ? 0 : 1;
        if (B.is_inter) {
            int ctx2 = tx_ctx(txSz, eob, 1);
            if (set >= 1 && set <= 4) {
                int s = S(row(CDF_InterTxTypeLongCdf, ctx2 * 4 + sq, 4), 4);
                T = invLong[lsd][dir][s];
            } else if (set == TX_SET_INTER_1) {
                int itt = S(row(CDF_InterTxTypeSet1Cdf, ctx2 * 2 + sq, 2), 2);
                int c3 = tx_ctx(txSz, eob, 0);
                int off = itt == 0 ? S(row(CDF_InterTxTypeIndexSet1Cdf, c3, 8), 8) : S(row(CDF_InterTxTypeOffsetSet1Cdf, c3, 8), 8);
                T = invSet1[itt * 8 + off];
            } else if (set == TX_SET_INTER_2) {
                int itt = S(row(CDF_InterTxTypeSet2Cdf, ctx2, 2), 2);
                int c3 = tx_ctx(txSz, eob, 0);
                int off = itt == 0 ? S(row(CDF_InterTxTypeIndexSet2Cdf, c3, 8), 8) : S(row(CDF_InterTxTypeOffsetSet2Cdf, c3, 4), 4);
                T = invSet2[itt * 8 + off];
            } else if (set == TX_SET_DCT_IDTX) {
                T = invSet3[S(row(CDF_InterTxTypeSet3Cdf, ctx2 * 4 + sq, 2), 2)];
            } else {
                T = invSet4[S(row(CDF_InterTxTypeSet4Cdf, ctx2 * 4 + sq, 4), 4)];
            }
        } else {
            if (set >= 1 && set <= 4) {
                T = invLong[lsd][dir][S(row(CDF_IntraTxTypeLongCdf, sq, 4), 4)];
            } else {
                int s = set == TX_SET_INTRA_1 ? S(row(CDF_IntraTxTypeSet1Cdf, sq, 7), 7) : S(row(CDF_IntraTxTypeSet2Cdf, sq, 2), 2);
                int sizeInfo = av2_size_class[txSz];
                int intraDir = B.YMode;
                if (is_directional_mode(intraDir)) {
                    int pAngle = av_mode_to_angle[intraDir] + B.AngleDeltaY * 3 + mrlDelta[B.MrlIndex];
                    intraDir = wide_angle_mode(intraDir, TW(txSz), TH(txSz), pAngle);
                }
                T = av2_md_idx_to_type[(sizeInfo * 13 + intraDir) * 7 + s];
            }
        }
    } else
        T = DCT_DCT;
    B.TxType = T;
    int large = TW(txSz) >= 8 && TH(txSz) >= 8;
    int eobLim = !large ? IST_4X4_HEIGHT : (txSz == TX_8X8 || T == ADST_ADST) ? IST_8X8_HEIGHT_RED : IST_8X8_HEIGHT;
    int c1 = B.is_inter ? (B.enable_inter_ist && eob > 3 && T == DCT_DCT && TW(txSz) >= 16 && TH(txSz) >= 16)
                        : (B.enable_intra_ist && eob != 1);
    if (c1 && !B.Lossless && (T == ADST_ADST || T == DCT_DCT) && B.YMode != PAETH_PRED && eob <= eobLim) {
        B.sec_tx_type = S(row(CDF_SecTxTypeCdf, B.is_inter * 5 + av2_tx_size_sqr[txSz], 4), 4);
        if (B.sec_tx_type) cov_sec++;
        if (B.sec_tx_type != 0 && !B.is_inter) {
            if (T == ADST_ADST && TW(txSz) >= 8 && TH(txSz) >= 8) B.mpss = S(row(CDF_MostProbableStxSetAdstCdf, 0, 4), 4);
            else B.mpss = S(row(CDF_MostProbableStxSetCdf, 0, 7), 7);
            cov_mpss++;
        }
    } else
        B.sec_tx_type = 0;
    for (int i = 0; i < (TW(txSz) >> 2); i++)
        for (int j = 0; j < (TH(txSz) >> 2); j++) mTxTypes[y4 + j][x4 + i] = (uint8_t)T;
}
static int is_cctx_allowed(void) {
    int is420 = B.subX && B.subY;
    int ps = gprs(B.ChromaMiSize, 1);
    return B.enable_cctx && !B.Lossless && (is420 || bw4(ps) * 4 < 32 || bh4(ps) * 4 < 32);
}
static int get_lf_limits(int r, int c, int cls, int plane) {
    if (cls == TX_CLASS_2D) return plane == 0 ? (r + c) < 4 : (r + c) < 1;
    if (cls == TX_CLASS_HORIZ) return plane == 0 ? c < 2 : c < 1;
    return plane == 0 ? r < 2 : r < 1;
}
static const uint8_t tcqNext[8][2] = {{0, 4}, {4, 0}, {1, 5}, {5, 1}, {6, 2}, {2, 6}, {7, 3}, {3, 7}};
static int hrLevelAvg;
static int read_quant(int level, int pos, int isHidden, int maxLevel, int allowTcq) {
    int quant = level;
    if (quant >= maxLevel - allowTcq) {
        int lvlShift = (pos == 0 && isHidden) ? 1 : 0;
        int predLevel = hrLevelAvg >> lvlShift;
        int m = clip3(1, 6, predLevel ? floorlog2((uint32_t)predLevel) : 0);
        int k = m + 1, cMax = imin(m + 4, 6), q, length;
        long xBase;
        for (q = 0; q < cMax; q++)
            if (L(1)) break;
        if (q == cMax) {
            length = -1;
            int bit;
            do {
                length++;
                bit = L(1);
                if (length == 20 && !bit) { mErr = 1; return 0; }
            } while (!bit);
            length += k;
            xBase = ((long)q << m) + (1L << length) - (1L << k);
            cov_golomb++;
        } else {
            length = m;
            xBase = (long)q << m;
        }
        long x = xBase + L(length);
        hrLevelAvg = (int)(((x << lvlShift) + hrLevelAvg) >> 1);
        quant += (int)(x << (allowTcq ? 1 : 0));
    }
    return quant;
}
static int coeffs(int plane, int startX, int startY, int txSz) {
    int x4 = startX >> 2, y4 = startY >> 2, w4 = TW(txSz) >> 2, h4 = TH(txSz) >> 2;
    int txSzCtx = (av2_tx_size_sqr[txSz] + av2_tx_size_sqr_up[txSz] + 1) >> 1;
    int fctx = imin(TX_16X16, txSzCtx);
    int ptype = plane > 0;
    int segEob = imin(32, TW(txSz)) * imin(TH(txSz), 32);
    int adj = av2_adjusted_tx_size[txSz], bwl = av2_tx_width_log2[adj];
    int width = TW(adj), height = TH(adj);
    for (int c = 0; c < segEob; c++) { mQuant[c] = 0; mQuantSign[c] = 0; }
    memset(mLevel, 0, sizeof mLevel);
    int eob = 0, culLevel = 0, dcCategory = 0;
    cov_txsz[plane > 0][txSz]++;
    /* all_zero */
    int maxX4 = B.MiCols, maxY4 = B.MiRows;
    if (plane > 0) { maxX4 >>= B.subX; maxY4 >>= B.subY; }
    int w = TW(txSz), h = TH(txSz);
    int bsize = gprs(plane > 0 ? B.ChromaMiSize : B.MiSize, plane);
    int bw = bw4(bsize) * 4, bh = bh4(bsize) * 4, actx;
    uint8_t *AL = mCtx[0][plane], *AD = mCtx[1][plane], *LL = mCtx[2][plane], *LD = mCtx[3][plane];
    if (plane == 0) {
        int top = 0, left = 0;
        for (int k = 0; k < w4; k++) if (x4 + k < maxX4) top |= AL[x4 + k];
        for (int k = 0; k < h4; k++) if (y4 + k < maxY4) left |= LL[y4 + k];
        top = imin(top, 4); left = imin(left, 4);
        if (B.fsc_mode && B.enable_fsc) actx = TXB_SKIP_CONTEXTS - 1;
        else if (bw == w && bh == h) actx = 0;
        else actx = (top + left + 3) >> 1;
    } else {
        int above = 0, left = 0;
        for (int i = 0; i < w4; i++) if (x4 + i < maxX4) above |= AL[x4 + i] | AD[x4 + i];
        for (int i = 0; i < h4; i++) if (y4 + i < maxY4) left |= LL[y4 + i] | LD[y4 + i];
        actx = (above != 0) + (left != 0);
        if (plane == 2) { if (bw * bh > w * h) actx += 3; if (B.EobU != 0) actx += 6; }
        else actx += 6;
    }
    int all_zero = plane == 2 ? S(row(CDF_VTxbSkipCdf, actx, 2), 2)
                              : S(row(CDF_TxbSkipCdf, ((B.is_inter || B.fsc_mode) * 5 + txSzCtx) * 10 + actx, 2), 2);
    if (all_zero) {
        cov_allzero++;
        if (plane == 1) { B.EobU = 0; B.cctx_type = 0; }
        if (plane == 0)
            for (int i = 0; i < w4; i++)
                for (int j = 0; j < h4; j++) mTxTypes[y4 + j][x4 + i] = DCT_DCT;
    } else {
        int ms = imin(av2_tx_width_log2[txSz], 5) + imin(av2_tx_height_log2[txSz], 5) - 4;
        int eobCtx = plane > 0 ? 2 : B.is_inter, eobPt;
        static const uint32_t ptoff[7] = {CDF_EobPt16Cdf, CDF_EobPt32Cdf, CDF_EobPt64Cdf, CDF_EobPt128Cdf,
                                          CDF_EobPt256Cdf, CDF_EobPt512Cdf, CDF_EobPt1024Cdf};
        static const int ptN[7] = {5, 6, 7, 8, 8, 8, 8};
        int s = S(row(ptoff[ms], eobCtx, ptN[ms]), ptN[ms]);
        if (ms >= 4 && s == 7) {
            int ex = L(ms == 4 ? 1 : 2);
            if (ms == 5 && ex == 3) mErr = 1;
            eobPt = 8 + ex;
        } else
            eobPt = s + 1;
        eob = eobPt < 2 ? eobPt : (1 << (eobPt - 2)) + 1;
        if (eobPt >= 3) {
            if (S(row(CDF_EobExtraCdf, 0, 2), 2)) eob += 1 << (eobPt - 3);
            for (int i = eobPt - 4; i >= 0; i--) if (L(1)) eob += 1 << i;
            if (eobPt >= 5) cov_eobx++;
        }
        if (plane == 0) transform_type(x4, y4, txSz, eob);
        else if (plane == 1) {
            if ((B.is_inter || eob != 1) && is_cctx_allowed()) { B.cctx_type = S(row(CDF_CctxTypeCdf, 0, 7), 7); if (B.cctx_type) cov_cctx++; }
            else B.cctx_type = 0;
        }
        B.PlaneTxType = compute_tx_type(plane, txSz, x4, y4);
        int txClass = get_tx_class(B.PlaneTxType);
        cov_class[txClass]++;
        const uint16_t *scan = av2_get_scan((uint32_t)txSz, (uint32_t)txClass);
        int useFsc = B.enable_fsc && B.PlaneTxType == IDTX && plane == 0 && (B.fsc_mode || B.is_inter);
        if (plane == 1) B.EobU = eob;
        int parityHiding = B.allow_parity_hiding && !B.Lossless && plane == 0 && B.PlaneTxType != IDTX;
        int numNz = 0, sumAbs1 = 0, isHidden = 0;
        int useTcq = B.allow_tcq && plane == 0 && !B.Lossless && txClass == TX_CLASS_2D && !useFsc;
        int tcqState = 0;
        hrLevelAvg = 0;
        if (useTcq) cov_tcq++;
        if (useFsc) {
            cov_fsc++;
            int bob = segEob - eob;
            eob = segEob;
            for (int c = bob; c < eob; c++) {
                int pos = scan[c], r = pos >> bwl, col = pos - (r << bwl), level;
                if (c == bob) {
                    int bctx = bob <= (segEob >> 3) ? 0 : bob <= (segEob >> 2) ? 1 : 2;
                    level = S(row(CDF_CoeffBaseBobCdf, fctx * 3 + bctx, 3), 3) + 1;
                } else {
                    int mag = 0;
                    if (col > 0) mag += imin(3, mLevel[r][col - 1]);
                    if (r > 0) mag += imin(3, mLevel[r - 1][col]);
                    level = S(row(CDF_CoeffBaseIdtxCdf, fctx * 7 + mag, 4), 4);
                }
                if (level > NUM_BASE_LEVELS) {
                    int mag = 0;
                    if (col > 0) mag += imin(MAX_BASE_BR_RANGE - 1, mLevel[r][col - 1]);
                    if (r > 0) mag += imin(MAX_BASE_BR_RANGE - 1, mLevel[r - 1][col]);
                    mag = imin(mag, 6);
                    level += S(row(CDF_CoeffBrIdtxCdf, fctx * 7 + mag, 4), 4);
                }
                mLevel[r][col] = level;
            }
            for (int c = 0; c < eob; c++) {
                int pos = scan[c], r = pos >> bwl, col = pos - (r << bwl);
                int level = mLevel[r][col], sign = 0;
                if (level != 0) {
                    int txw = TW(adj), signc = 0, sctx;
                    if (col > 0) signc += mQuantSign[r * txw + col - 1];
                    if (r > 0) signc += mQuantSign[(r - 1) * txw + col];
                    if (col > 0 && r > 0) signc += mQuantSign[(r - 1) * txw + col - 1];
                    sctx = signc > 2 ? 5 : signc < -2 ? 6 : signc > 0 ? 1 : signc < 0 ? 2 : 0;
                    if (level > COEFF_BASE_RANGE && sctx != 0) sctx += 2;
                    sign = S(row(CDF_IdtxSignCdf, fctx * 9 + sctx, 2), 2);
                }
                int quant = read_quant(level, pos, 0, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1, 0);
                if (pos == 0 && quant > 0) dcCategory = sign ? 1 : 2;
                culLevel = imin(4, culLevel + quant);
                if (quant >= (1 << 20)) mErr = 1;
                if (sign) quant = -quant;
                mQuant[pos] = quant;
                if (level != 0) mQuantSign[pos] = sign ? -1 : 1;
            }
        } else {
            for (int c = eob - 1; c >= 0; c--) {
                int pos = scan[c], r = pos >> bwl, col = pos - (r << bwl);
                int isLf = get_lf_limits(r, col, txClass, plane), level;
                if (c == eob - 1) {
                    int ectx = c == 0 ? 0 : c <= (height << bwl) / 8 ? 1 : c <= (height << bwl) / 4 ? 2 : 3;
                    if (plane > 0 && isLf) level = S(row(CDF_CoeffBaseLfEobUvCdf, ectx, 5), 5) + 1;
                    else if (plane > 0) level = S(row(CDF_CoeffBaseEobUvCdf, ectx, 3), 3) + 1;
                    else if (isLf) level = S(row(CDF_CoeffBaseLfEobCdf, txSzCtx * 4 + ectx, 5), 5) + 1;
                    else level = S(row(CDF_CoeffBaseEobCdf, txSzCtx * 4 + ectx, 3), 3) + 1;
                } else {
                    int mag = 0, num = 5;
                    if (plane > 0) num = txClass == TX_CLASS_2D ? 3 : 2;
                    for (int idx = 0; idx < num; idx++) {
                        int rr = r + av2_sig_ref_diff_offset[(txClass * 5 + idx) * 2];
                        int cc = col + av2_sig_ref_diff_offset[(txClass * 5 + idx) * 2 + 1];
                        int magLimit = (isLf && (txClass == TX_CLASS_2D || idx < 2) && !(isHidden && c == 0)) ? 5 : 3;
                        if (rr < height && cc < width) mag += imin(mLevel[rr][cc], magLimit);
                    }
                    int bctx = (mag + 1) >> 1, uvCtx = 0, lfCtx = 0, hfCtx = 0;
                    if (plane > 0) {
                        int c2 = imin(bctx, 3);
                        uvCtx = txClass != TX_CLASS_2D ? c2 + LF_SIG_COEF_CONTEXTS_2D_UV : plane == 1 ? c2 : c2 + 4;
                    } else if (isLf) {
                        if (txClass == TX_CLASS_2D) {
                            if (c == 0) lfCtx = imin(bctx, 8);
                            else if (r + col < 2) lfCtx = imin(bctx, 6) + 9;
                            else lfCtx = imin(bctx, 4) + 16;
                        } else {
                            int ix = txClass == TX_CLASS_HORIZ ? col : r;
                            lfCtx = ix == 0 ? LF_SIG_COEF_CONTEXTS_2D + imin(bctx, 6) : LF_SIG_COEF_CONTEXTS_2D + 7 + imin(bctx, 4);
                        }
                    } else {
                        int c2 = imin(bctx, 4);
                        if (txClass == TX_CLASS_2D) hfCtx = r + col < 6 ? c2 : r + col < 8 ? c2 + 5 : c2 + 10;
                        else hfCtx = c2 + 15;
                    }
                    int tq = (tcqState >> 1) & 1;
                    if (isHidden && c == 0) { level = S(row(CDF_CoeffBasePhCdf, imin(bctx, 4), 4), 4); cov_hidden++; }
                    else if (plane > 0 && isLf) level = S(row(CDF_CoeffBaseLfUvCdf, uvCtx, 6), 6);
                    else if (plane > 0) level = S(row(CDF_CoeffBaseUvCdf, uvCtx, 4), 4);
                    else if (isLf) level = S(row(CDF_CoeffBaseLfCdf, (txSzCtx * 33 + lfCtx) * 2 + tq, 6), 6);
                    else level = S(row(CDF_CoeffBaseCdf, (txSzCtx * 20 + hfCtx) * 2 + tq, 4), 4);
                }
                int baseLevels = isLf ? LF_NUM_BASE_LEVELS : NUM_BASE_LEVELS;
                if (level > baseLevels && !(isLf && plane > 0)) {
                    static const int magOff[3][3][2] = {{{0, 1}, {1, 0}, {1, 1}}, {{0, 1}, {1, 0}, {0, 2}}, {{0, 1}, {1, 0}, {2, 0}}};
                    int mag = 0, num = 3;
                    int tt = compute_tx_type(plane, txSz, x4, y4), tc = get_tx_class(tt);
                    if (tc != TX_CLASS_2D && plane > 0) num = 2;
                    for (int idx = 0; idx < num; idx++) {
                        int rr = r + magOff[tc][idx][0], cc = col + magOff[tc][idx][1];
                        if (rr < height && cc < width) mag += imin(mLevel[rr][cc], MAX_BASE_BR_RANGE - 1);
                    }
                    mag = imin((mag + 1) >> 1, 6);
                    int bctx;
                    if (plane > 0) bctx = imin(mag, 3);
                    else if (pos == 0) bctx = tc != 0 ? mag + 7 : mag;
                    else bctx = isLf ? mag + 7 : mag;
                    if (plane > 0) level += S(row(CDF_CoeffBrUvCdf, bctx, 4), 4);
                    else if (isLf) level += S(row(CDF_CoeffBrLfCdf, bctx, 4), 4);
                    else level += S(row(CDF_CoeffBrCdf, bctx, 4), 4);
                }
                if (useTcq) tcqState = tcqNext[tcqState][level & 1];
                if (parityHiding && c > 0) {
                    sumAbs1 ^= imin(level, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1) & 1;
                    if (level != 0) { numNz++; isHidden = numNz >= PHTHRESH; }
                }
                mLevel[r][col] = level;
            }
            tcqState = 0;
            for (int c = eob - 1; c >= 0; c--) {
                int pos = scan[c], r = pos >> bwl, col = pos - (r << bwl);
                int level = mLevel[r][col], sign = 0;
                if (level != 0 || (isHidden && c == 0 && sumAbs1 > 0)) {
                    if (level == 0) cov_ph_dc_zero_level++;
                    int dcs = (r == 0 && col == 0 && plane == 0) ? 1
                              : ((txClass == TX_CLASS_HORIZ && col == 0 && plane == 0) ||
                                 (txClass == TX_CLASS_VERT && r == 0 && plane == 0)) ? 2 : 0;
                    if (dcs == 1) {
                        int dcSign = 0;
                        for (int k = 0; k < w4; k++)
                            if (x4 + k < B.MiCols) { int s2 = AD[x4 + k]; if (s2 == 1) dcSign--; else if (s2 == 2) dcSign++; }
                        for (int k = 0; k < h4; k++)
                            if (y4 + k < B.MiRows) { int s2 = LD[y4 + k]; if (s2 == 1) dcSign--; else if (s2 == 2) dcSign++; }
                        int dctx = dcSign < 0 ? 1 : dcSign > 0 ? 2 : 0;
                        sign = S(row(CDF_DcSignCdf, (ptype * 2 + isHidden) * 3 + dctx, 2), 2);
                    } else if (dcs == 2)
                        sign = S(row(CDF_DcSignCdf, (ptype * 2 + isHidden) * 3, 2), 2);
                    else
                        sign = L(1);
                }
                int maxLevel;
                if (get_lf_limits(r, col, txClass, plane))
                    maxLevel = plane == 0 ? LF_NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1 : LF_NUM_BASE_LEVELS + 1;
                else
                    maxLevel = NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1;
                if (isHidden && c == 0) maxLevel = NUM_BASE_LEVELS + 1;
                int quant = read_quant(level, pos, isHidden, maxLevel, useTcq);
                if (c == 0 && isHidden) quant = 2 * quant + sumAbs1;
                if (pos == 0 && quant > 0) dcCategory = sign ? 1 : 2;
                culLevel = imin(4, culLevel + quant);
                if (!B.Lossless && useTcq) {
                    int q0 = (tcqState >> 1) & 1;
                    tcqState = tcqNext[tcqState][quant & 1];
                    if (quant > 0) quant = quant * 2 - q0;
                }
                if (quant >= (1 << 20)) mErr = 1;
                if (sign) quant = -quant;
                mQuant[pos] = quant;
            }
        }
    }
    for (int i = 0; i < w4; i++) { AL[x4 + i] = (uint8_t)culLevel; AD[x4 + i] = (uint8_t)dcCategory; }
    for (int i = 0; i < h4; i++) { LL[y4 + i] = (uint8_t)culLevel; LD[y4 + i] = (uint8_t)dcCategory; }
    return eob;
}

/* model record of each coeffs() call (for the encoder replay) */
typedef struct {
    int plane, startX, startY, txSz, eob, TxType, sec, mpss, cctx;
    int32_t quant[1024];
} CoefRec;
#define MAXREC 600
static CoefRec recs[MAXREC];
static int nrec;
static int model_coeffs(int plane, int sx, int sy, int txSz) {
    int eob = coeffs(plane, sx, sy, txSz);
    int a[5] = {plane, sx, sy, txSz, eob};
    logev(EV_COEFFS, 5, a);
    if (nrec < MAXREC) {
        CoefRec *r = &recs[nrec++];
        r->plane = plane; r->startX = sx; r->startY = sy; r->txSz = txSz; r->eob = eob;
        r->TxType = B.TxType; r->sec = B.sec_tx_type; r->mpss = B.mpss; r->cctx = B.cctx_type;
        memcpy(r->quant, mQuant, sizeof mQuant);
    }
    return eob;
}

static int count_tr(int plane, int x4, int y4, int w4) {
    int n = 0;
    for (int i = 0; i < w4; i++) { if (mBD[plane][y4 - 1 + 1][x4 + w4 + i + 1]) n = i + 1; else break; }
    return n;
}
static int count_bl(int plane, int x4, int y4, int h4) {
    int n = 0;
    for (int i = 0; i < h4; i++) { if (mBD[plane][y4 + h4 + i + 1][x4 - 1 + 1]) n = i + 1; else break; }
    return n;
}
static int sbmask(void) { return bw4(B.SbSize) - 1; }
static void make_intra_prediction(int plane, int startX, int startY, int txSz, int x, int y, int allowCorners) {
    if (B.is_inter) return;
    int stepX = TW(txSz) >> 2, stepY = TH(txSz) >> 2;
    int subX = plane ? B.subX : 0, subY = plane ? B.subY : 0;
    int r = (startY << subY) >> 2, c = (startX << subX) >> 2;
    int sbr = r & sbmask(), sbc = c & sbmask();
    if (plane == 0 && B.PaletteSizeY) {
        int a[5] = {startX, startY, x, y, txSz};
        logev(EV_PAL, 5, a);
        return;
    }
    int isCfl = plane > 0 && B.UVMode == UV_CFL_PRED;
    int mode = plane == 0 ? B.YMode : isCfl ? DC_PRED : B.UVMode;
    av2_predict_intra(plane, startX, startY, ((plane == 0 ? B.AvailL : B.AvailLChroma) || x > 0),
                      ((plane == 0 ? B.AvailU : B.AvailUChroma) || y > 0),
                      allowCorners ? count_tr(plane, sbc >> subX, sbr >> subY, stepX) : 0,
                      allowCorners ? count_bl(plane, sbc >> subX, sbr >> subY, stepY) : 0, mode,
                      av2_tx_width_log2[txSz], av2_tx_height_log2[txSz]);
    if (isCfl) av2_predict_chroma_from_luma(plane, startX, startY, txSz);
}
static void store_tx_info(int plane, int r, int c, int txSz, int eob, int doParse, int doPred) {
    int subX = plane ? B.subX : 0, subY = plane ? B.subY : 0;
    int sbr = r & sbmask(), sbc = c & sbmask();
    int stepX = TW(txSz) >> 2, stepY = TH(txSz) >> 2;
    for (int i = 0; i < stepY; i++)
        for (int j = 0; j < stepX; j++) {
            if (doParse) {
                if (plane == 0) mLrSkip[r + i][c + j] = B.skip_flag || eob == 0;
                mDts[plane][(r >> subY) + i][(c >> subX) + j] = (uint8_t)txSz;
                mTxColBase[plane > 0][(r >> subY) + i][(c >> subX) + j] = (uint16_t)c;
                mTxRowBase[plane > 0][(r >> subY) + i][(c >> subX) + j] = (uint16_t)r;
            }
            if (doPred) mBD[plane][(sbr >> subY) + i + 1][(sbc >> subX) + j + 1] = 1;
        }
}
static int cctxEobs[3];
static int transform_block(int plane, int baseX, int baseY, int txSz, int x, int y, int allowCorners, int doParse,
                           int doPred, int doRecon, int eob) {
    int startX = baseX + 4 * x, startY = baseY + 4 * y;
    int subX = plane ? B.subX : 0, subY = plane ? B.subY : 0;
    int maxX = (B.MiCols * 4) >> subX, maxY = (B.MiRows * 4) >> subY;
    if (startX >= maxX || startY >= maxY) return 0;
    int r = (startY << subY) >> 2, c = (startX << subX) >> 2;
    if (plane == 0 || !is_cctx_allowed()) {
        if (doPred) make_intra_prediction(plane, startX, startY, txSz, x, y, allowCorners);
        if (!B.skip_flag) {
            if (doParse) eob = model_coeffs(plane, startX, startY, txSz);
            if (mErr) return 0;
            if (doParse && eob > 0) { av2_dequant(plane, txSz); av2_save_dequant(plane, txSz); }
            if (doRecon && eob > 0) { av2_get_dequant(plane, txSz, 0); av2_reconstruct(plane, startX, startY, txSz); }
        }
        store_tx_info(plane, r, c, txSz, eob, doParse, doPred);
        return eob;
    } else if (plane == 1)
        return 0;
    if (doParse && !B.skip_flag)
        for (int p = 1; p <= 2; p++) {
            int e = model_coeffs(p, startX, startY, txSz);
            if (mErr) return 0;
            cctxEobs[p] = e;
            if (e > 0) av2_dequant(p, txSz);
            av2_save_dequant(p, txSz);
        }
    for (int p = 1; p <= 2; p++) {
        if (doPred) make_intra_prediction(p, startX, startY, txSz, x, y, allowCorners);
        if (doRecon && !B.skip_flag && (cctxEobs[p] > 0 || B.cctx_type != 0)) {
            av2_get_dequant(p, txSz, B.cctx_type);
            av2_reconstruct(p, startX, startY, txSz);
        }
        store_tx_info(p, r, c, txSz, 0, doParse, doPred);
    }
    return 0;
}
static int get_tx_size4(int plane) { return plane == 0 ? TX_4X4 : av2_max_tx_size_rect[gprs(B.ChromaMiSize, plane)]; }
static void model_residual(void) {
    int eobs[3] = {0, 0, 0};
    int widthChunks = imax(1, (bw4(B.MiSize) * 4) >> 6), heightChunks = imax(1, (bh4(B.MiSize) * 4) >> 6);
    int miSizeChunk = (widthChunks > 1 || heightChunks > 1) ? BLOCK_64X64 : B.MiSize;
    int dW = B.subX && widthChunks > 1 && !B.Lossless, dH = B.subY && heightChunks > 1 && !B.Lossless;
    for (int scy = 0; scy < heightChunks; scy += 2)
        for (int scx = 0; scx < widthChunks; scx += 2)
            for (int cy = scy; cy < imin(scy + 2, heightChunks); cy++)
                for (int cx = scx; cx < imin(scx + 2, widthChunks); cx++) {
                    int mrc = B.MiRow + (cy << 4), mcc = B.MiCol + (cx << 4);
                    av2_update_ibc_buffers((uint32_t)mrc, (uint32_t)mcc);
                    int isCfl = !B.is_inter && B.UVMode == UV_CFL_PRED;
                    int atStart = (!dW || (cx & 1) == 0) && (!dH || (cy & 1) == 0);
                    int atEnd = (!dW || (cx & 1) == 1) && (!dH || (cy & 1) == 1);
                    int parse, recon, after;
                    if (B.HasChroma && isCfl && (dW || dH)) { parse = atStart; recon = 0; after = atEnd; }
                    else { parse = B.HasChroma && atStart; recon = parse; after = 0; }
                    for (int plane = B.PlaneStart; plane < 1 + parse * 2; plane++) {
                        int ps = (plane > 0 && B.ChromaMiSize != B.MiSize) ? gprs(B.ChromaMiSize, plane) : gprs(miSizeChunk, plane);
                        int n4W = bw4(ps), n4H = bh4(ps);
                        int doRecon = plane == 0 || recon, doPred = doRecon;
                        if (plane > 0 && dW) n4W <<= 1;
                        if (plane > 0 && dH) n4H <<= 1;
                        int subX = plane ? B.subX : 0, subY = plane ? B.subY : 0;
                        if (mrc < B.MiRows && mcc < B.MiCols) {
                            int bx = (plane > 0 ? B.ChromaMiCol >> subX : B.MiCol) * 4;
                            int by = (plane > 0 ? B.ChromaMiRow >> subY : B.MiRow) * 4;
                            int txSz = B.Lossless ? TX_4X4 : get_tx_size4(plane);
                            int stepX = TW(txSz) >> 2, stepY = TH(txSz) >> 2, allowCorners = 1, r = 0, c = 0;
                            if (plane == 0 && gScanOrder[mrc][mcc]) {
                                for (int x4 = 0; x4 < n4W; x4 += stepX) {
                                    c = mcc + x4;
                                    for (int y4 = 0; y4 < n4H; y4 += stepY) {
                                        r = mrc + y4;
                                        if (r >= B.MiRows || c >= B.MiCols) break;
                                        txSz = gLumaTx[r][c];
                                        allowCorners = !gMiddle[r][c];
                                        stepX = TW(txSz) >> 2; stepY = TH(txSz) >> 2;
                                        transform_block(plane, bx, by, txSz, x4 + ((cx << 4) >> subX), y4 + ((cy << 4) >> subY),
                                                        allowCorners, 1, 1, 1, 0);
                                        if (mErr) return;
                                    }
                                    if (c >= B.MiCols) break;
                                }
                            } else {
                                for (int y4 = 0; y4 < n4H; y4 += stepY) {
                                    for (int x4 = 0; x4 < n4W; x4 += stepX) {
                                        if (plane == 0) {
                                            r = mrc + y4; c = mcc + x4;
                                            if (r >= B.MiRows || c >= B.MiCols) break;
                                            txSz = gLumaTx[r][c];
                                            allowCorners = !gMiddle[r][c];
                                            stepX = TW(txSz) >> 2; stepY = TH(txSz) >> 2;
                                        }
                                        eobs[plane] = transform_block(plane, bx, by, txSz, x4 + ((cx << 4) >> subX),
                                                                      y4 + ((cy << 4) >> subY), allowCorners, 1, doPred, doRecon, 0);
                                        if (mErr) return;
                                    }
                                    if (plane == 0 && r >= B.MiRows) break;
                                }
                            }
                        }
                    }
                    if (after)
                        for (int plane = 1; plane < 3; plane++) {
                            int mr = B.MiRow + ((cy - dH) << 4), mc = B.MiCol + ((cx - dW) << 4);
                            if (mr < B.MiRows && mc < B.MiCols) {
                                int bx = (B.ChromaMiCol >> B.subX) * 4, by = (B.ChromaMiRow >> B.subY) * 4;
                                int txSz = get_tx_size4(plane);
                                transform_block(plane, bx, by, txSz, ((cx - dW) << 4) >> B.subX, ((cy - dH) << 4) >> B.subY,
                                                1, 0, 1, 1, eobs[plane]);
                            }
                        }
                }
}

static void model_compute_prediction(void) {
    int sbm = sbmask();
    for (int plane = B.PlaneStart; plane < 1 + B.HasChroma * 2; plane++) {
        int ps = gprs(plane > 0 ? B.ChromaMiSize : B.MiSize, plane);
        int n4W = bw4(ps), n4H = bh4(ps);
        int log2W = 2 + av2_mi_width_log2[ps], log2H = 2 + av2_mi_height_log2[ps];
        int subX = plane ? B.subX : 0, subY = plane ? B.subY : 0;
        int candRow = plane > 0 ? B.ChromaMiRow : B.MiRow, candCol = plane > 0 ? B.ChromaMiCol : B.MiCol;
        int baseX = (candCol >> subX) * 4, baseY = (candRow >> subY) * 4;
        int sbr = candRow & sbm, sbc = candCol & sbm;
        int sub8 = B.FrameIsIntra ? 0 : (plane > 0 && B.MiSize != B.ChromaMiSize);
        int isII = B.is_inter && B.RefFrame1 == INTRA_FRAME && !sub8;
        if (isII) {
            static const int ii[4] = {DC_PRED, V_PRED, H_PRED, SMOOTH_PRED};
            av2_predict_intra(plane, baseX, baseY, plane == 0 ? B.AvailL : B.AvailLChroma,
                              plane == 0 ? B.AvailU : B.AvailUChroma, count_tr(plane, sbc >> subX, sbr >> subY, n4W),
                              count_bl(plane, sbc >> subX, sbr >> subY, n4H), ii[B.interintra_mode], log2W, log2H);
        }
        if (B.is_inter) {
            for (int r = 0; r < n4H << subY; r++)
                for (int c = 0; c < n4W << subX; c++) {
                    int doBlock, predSize, mvRow, mvCol;
                    if (B.FrameIsIntra) {
                        doBlock = r == 0 && c == 0;
                        predSize = plane > 0 ? B.ChromaMiSize : B.MiSize;
                        mvRow = B.MiRow; mvCol = B.MiCol;
                    } else {
                        mvRow = candRow + r; mvCol = candCol + c;
                        doBlock = mvRow < B.MiRows && mvCol < B.MiCols && gRowBase[mvRow][mvCol] == mvRow &&
                                  gColBase[mvRow][mvCol] == mvCol;
                        predSize = doBlock ? gMiSizes[mvRow][mvCol] : 0;
                    }
                    if (doBlock)
                        av2_predict_inter(plane, baseX + ((c * 4) >> subX), baseY + ((r * 4) >> subY),
                                          (bw4(predSize) * 4) >> subX, (bh4(predSize) * 4) >> subY, mvRow, mvCol, 0, sub8);
                }
            if (isII) {
                int h = n4H * 4, w = n4W * 4;
                if (B.compound_type == 0 && plane == 0) av2_wedge_mask(w, h);
                else if (B.compound_type == 3) av2_intra_mode_variant_mask(w, h);
                av2_mask_blend(plane, baseX, baseY, w, h);
            }
        }
    }
}

static int model_mhccp_allowed(void) {
    int ps = gprs(B.ChromaMiSize, 1);
    if (!B.enable_mhccp) return 0;
    if (B.TreeType == CHROMA_PART && B.FrameIsIntra && !B.CflAllowedInSdp) return 0;
    if (B.Lossless) return ps == BLOCK_4X4;
    int w = bw4(ps) * 4, h = bh4(ps) * 4;
    return (w > 4 || h > 4) && w <= 32 && h <= 32;
}
static void model_cfl(void) {
    int mh;
    if (!B.enable_cfl_intra) mh = 1;
    else if (model_mhccp_allowed()) mh = S(row(CDF_CflMhccpCdf, 0, 2), 2);
    else mh = 0;
    B.cfl_mhccp = mh;
    B.cfl_index = mh ? CFL_MULTI : S(row(CDF_CflIndexCdf, 0, 2), 2);
    if (B.cfl_index == CFL_MULTI) { B.cfl_mh_dir = S(row(CDF_CflMhDirCdf, av2_size_group[B.MiSize], 3), 3); cov_mhdir++; }
    if (B.cfl_index != 0) return;
    cov_cfl++;
    int s = S(row(CDF_CflSignCdf, 0, 8), 8);
    int su = (s + 1) / 3, sv = (s + 1) % 3;
    if (su) { B.CflAlphaU = 1 + S(row(CDF_CflAlphaCdf, (su - 1) * 3 + sv, 8), 8); if (su == 1) B.CflAlphaU = -B.CflAlphaU; }
    else B.CflAlphaU = 0;
    if (sv) { B.CflAlphaV = 1 + S(row(CDF_CflAlphaCdf, (sv - 1) * 3 + su, 8), 8); if (sv == 1) B.CflAlphaV = -B.CflAlphaV; }
    else B.CflAlphaV = 0;
}

/* ------------------------------------------------------- set-up / sync */
static uint8_t cdf_init_copy[AV2_CDF_CTX_BYTES];
static uint8_t mcdf_buf[AV2_CDF_CTX_BYTES];

static void put_block_state(void) {
    C32(AV2D_MiRows) = B.MiRows; C32(AV2D_MiCols) = B.MiCols; C32(AV2D_MiRow) = B.MiRow; C32(AV2D_MiCol) = B.MiCol;
    C32(AV2D_MiSize) = B.MiSize; C32(AV2D_ChromaMiRow) = B.ChromaMiRow; C32(AV2D_ChromaMiCol) = B.ChromaMiCol;
    C32(AV2D_ChromaMiSize) = B.ChromaMiSize; C32(AV2D_HasChroma) = B.HasChroma; C32(AV2D_AvailU) = B.AvailU;
    C32(AV2D_AvailL) = B.AvailL; C32(AV2D_AvailUChroma) = B.AvailUChroma; C32(AV2D_AvailLChroma) = B.AvailLChroma;
    C32(AV2D_PlaneStart) = B.PlaneStart; C32(AV2D_TreeType) = B.TreeType; C32(AV2D_Lossless) = B.Lossless;
    C32(AV2D_YMode) = B.YMode; C32(AV2D_UVMode) = B.UVMode; C32(AV2D_AngleDeltaY) = B.AngleDeltaY;
    C32(AV2D_AngleDeltaUV) = B.AngleDeltaUV; C32(AV2D_MrlIndex) = B.MrlIndex; C32(AV2D_PaletteSizeY) = B.PaletteSizeY;
    C32(AV2D_RefFrame + 4) = B.RefFrame1; C32(AV2D_is_inter) = B.is_inter; C32(AV2D_skip_flag) = B.skip_flag;
    C32(AV2D_fsc_mode) = B.fsc_mode; C32(AV2D_interintra_mode) = B.interintra_mode;
    C32(AV2D_compound_type) = B.compound_type; C32(AV2D_FrameIsIntra) = B.FrameIsIntra; C32(AV2D_SbSize) = B.SbSize;
    C32(AV2D_reduced_tx_set) = B.reduced_tx_set; C32(AV2D_allow_tcq) = B.allow_tcq;
    C32(AV2D_allow_parity_hiding) = B.allow_parity_hiding; C32(SEQ_SubsamplingX) = B.subX;
    C32(SEQ_SubsamplingY) = B.subY; C32(SEQ_enable_fsc) = B.enable_fsc;
    C32(SEQ_enable_chroma_dctonly) = B.enable_chroma_dctonly; C32(SEQ_enable_inter_ist) = B.enable_inter_ist;
    C32(SEQ_enable_intra_ist) = B.enable_intra_ist; C32(SEQ_enable_cctx) = B.enable_cctx;
    C32(SEQ_enable_cfl_intra) = B.enable_cfl_intra; C32(SEQ_enable_mhccp) = B.enable_mhccp;
    C32(AV2D_CflAllowedInSdp) = B.CflAllowedInSdp; C32(AV2D_EobU) = B.EobU; C32(AV2D_cctx_type) = B.cctx_type;
}

/* write grids / contexts / BlockDecoded into both the model and the context */
static void put_grids(void) {
    for (int r = 0; r < MIROWS; r++)
        for (int c = 0; c < MISTRIDE; c++) {
            uint8_t *m = mi_at(r, c);
            memset(m, 0, MI_SIZE_BYTES);
            m[MI_FscModes] = gFsc[r][c];
            m[MI_LumaTxSizes] = gLumaTx[r][c];
            m[MI_LumaTxMiddle] = gMiddle[r][c];
            m[MI_LumaTxScanOrder] = gScanOrder[r][c];
            m[MI_MiSizes] = gMiSizes[r][c];
            m[MI_TxTypes] = mTxTypes[r][c];
            memcpy(m + MI_MiRowBase, &gRowBase[r][c], 2);
            memcpy(m + MI_MiColBase, &gColBase[r][c], 2);
            mLrSkip[r][c] = 0;
            for (int p = 0; p < 3; p++) mDts[p][r][c] = 0;
            for (int p = 0; p < 2; p++) mTxRowBase[p][r][c] = mTxColBase[p][r][c] = 0;
        }
    memcpy(ctxarr, mCtx, sizeof ctxarr);
    memcpy(ctx + AV2D_BlockDecoded, mBD, sizeof mBD);
}

static void reset_cdfs(void) {
    memcpy(cdf_frame, cdf_init_copy, AV2_CDF_CTX_BYTES);
    memcpy(mcdf_buf, cdf_init_copy, AV2_CDF_CTX_BYTES);
    mCdf = mcdf_buf;
}

static int asm_init_symbol(const uint8_t *data, long sz) {
    return (int)res_call(ctx, av2_init_symbol, 0, (uint64_t)(uintptr_t)data, (uint64_t)sz, 0, 0);
}

static int first_diff(const uint8_t *a, const uint8_t *b, int n) {
    for (int i = 0; i < n; i++) if (a[i] != b[i]) return i;
    return -1;
}

/* compare the assembly's outputs with the model */
static void compare_outputs(const char *what, int trial) {
    for (int r = 0; r < MIROWS; r++)
        for (int c = 0; c < MISTRIDE; c++) {
            uint8_t *m = mi_at(r, c);
            uint16_t rb0, rb1, cb0, cb1;
            memcpy(&rb0, m + MI_TxRowBase, 2); memcpy(&rb1, m + MI_TxRowBase + 2, 2);
            memcpy(&cb0, m + MI_TxColBase, 2); memcpy(&cb1, m + MI_TxColBase + 2, 2);
            int ok = m[MI_TxTypes] == mTxTypes[r][c] && m[MI_LrTxSkip] == mLrSkip[r][c] &&
                     m[MI_DeblockingTxSizes] == mDts[0][r][c] && m[MI_DeblockingTxSizes + 1] == mDts[1][r][c] &&
                     m[MI_DeblockingTxSizes + 2] == mDts[2][r][c] && rb0 == mTxRowBase[0][r][c] &&
                     rb1 == mTxRowBase[1][r][c] && cb0 == mTxColBase[0][r][c] && cb1 == mTxColBase[1][r][c];
            CHECK(ok, "%s trial %d: MI (%d,%d) txtype %d/%d lrskip %d/%d dts %d,%d,%d/%d,%d,%d", what, trial, r, c,
                  m[MI_TxTypes], mTxTypes[r][c], m[MI_LrTxSkip], mLrSkip[r][c], m[MI_DeblockingTxSizes],
                  m[MI_DeblockingTxSizes + 1], m[MI_DeblockingTxSizes + 2], mDts[0][r][c], mDts[1][r][c], mDts[2][r][c]);
            if (!ok) return;
        }
    {
        int d = first_diff(&ctxarr[0][0][0], &mCtx[0][0][0], (int)sizeof ctxarr);
        CHECK(d < 0, "%s trial %d: above/left contexts: array %d plane %d index %d asm %d model %d", what, trial,
              d / (3 * MISTRIDE), d / MISTRIDE % 3, d % MISTRIDE, d < 0 ? 0 : (&ctxarr[0][0][0])[d],
              d < 0 ? 0 : (&mCtx[0][0][0])[d]);
    }
    CHECK(!memcmp(ctx + AV2D_BlockDecoded, mBD, sizeof mBD), "%s trial %d: BlockDecoded", what, trial);
    CHECK(!memcmp(cdf_tile, mCdf, AV2_CDF_CTX_BYTES), "%s trial %d: CDF state (byte %d)", what, trial,
          first_diff(cdf_tile, mCdf, AV2_CDF_CTX_BYTES));
    /* call logs without the model-only coefficient markers */
    int i = 0, j = 0;
    for (;;) {
        while (j < nev[1] && evs[1][j].k == EV_COEFFS) j++;
        if (i >= nev[0] || j >= nev[1]) break;
        if (memcmp(&evs[0][i], &evs[1][j], sizeof(Ev))) {
            CHECK(0, "%s trial %d: call %d kind %d/%d args %d %d %d %d %d %d %d %d %d / %d %d %d %d %d %d %d %d %d", what,
                  trial, i, evs[0][i].k, evs[1][j].k, evs[0][i].a[0], evs[0][i].a[1], evs[0][i].a[2], evs[0][i].a[3],
                  evs[0][i].a[4], evs[0][i].a[5], evs[0][i].a[6], evs[0][i].a[7], evs[0][i].a[8], evs[1][j].a[0],
                  evs[1][j].a[1], evs[1][j].a[2], evs[1][j].a[3], evs[1][j].a[4], evs[1][j].a[5], evs[1][j].a[6],
                  evs[1][j].a[7], evs[1][j].a[8]);
            return;
        }
        i++; j++;
    }
    CHECK(i == nev[0] && j == nev[1], "%s trial %d: call count %d/%d", what, trial, nev[0], nev[1]);
}

/* ------------------------------------------------------------- configs */
/* Block size (BLOCK_*) whose dimensions equal a transform size, or the
 * smallest block containing it */
static int block_for_tx(int t) {
    int w = TW(t), h = TH(t);
    for (int b = 0; b < 29; b++)
        if (bw4(b) * 4 == w && bh4(b) * 4 == h) return b;
    for (int b = 0; b < 29; b++)
        if (bw4(b) * 4 == (w > h ? w : 2 * w) && bh4(b) * 4 == (h > w ? h : 2 * h)) return b;
    return -1;
}

static void random_config(int txSz, int forceSkip) {
    memset(&B, 0, sizeof B);
    B.subX = B.subY = 1; /* Main_420_10_IP0: 4:2:0 (4:0:0 is HasChroma = 0) */
    B.MiRows = 32 + rn(33);
    B.MiCols = 32 + rn(33);
    int bs = block_for_tx(txSz);
    B.MiSize = bs;
    int w4 = bw4(bs), h4 = bh4(bs);
    int al = 16;
    while (al < w4 || al < h4) al *= 2;
    B.MiRow = rn(imax(1, (B.MiRows + al - 1) / al)) * al;
    B.MiCol = rn(imax(1, (B.MiCols + al - 1) / al)) * al;
    if (B.MiRow >= B.MiRows) B.MiRow = 0;
    if (B.MiCol >= B.MiCols) B.MiCol = 0;
    B.MiRow = (B.MiRow / h4) * h4;
    B.MiCol = (B.MiCol / w4) * w4;
    B.ChromaMiRow = B.MiRow; B.ChromaMiCol = B.MiCol; B.ChromaMiSize = bs;
    if (gprs(bs, 1) == BLOCK_INVALID || bw4(bs) == 1 || bh4(bs) == 1) {
        /* sub-8x8: chroma for the 8x8 area */
        B.ChromaMiSize = 3;
        B.ChromaMiRow = B.MiRow & ~1;
        B.ChromaMiCol = B.MiCol & ~1;
    }
    B.HasChroma = rn(4) != 0;
    B.PlaneStart = 0;
    B.TreeType = rn(3);
    B.AvailU = rn(2); B.AvailL = rn(2); B.AvailUChroma = rn(2); B.AvailLChroma = rn(2);
    B.Lossless = rn(8) == 0;
    B.is_inter = rn(2);
    B.FrameIsIntra = !B.is_inter && rn(2);
    B.YMode = rn(13);
    B.UVMode = rn(14);
    B.AngleDeltaY = rn(7) - 3;
    B.AngleDeltaUV = rn(7) - 3;
    B.MrlIndex = rn(4);
    B.PaletteSizeY = rn(6) == 0 ? 2 : 0;
    B.RefFrame1 = rn(3) == 0 ? INTRA_FRAME : -1;
    B.skip_flag = forceSkip;
    B.enable_fsc = rn(2);
    B.fsc_mode = rn(4) == 0;
    B.interintra_mode = rn(4);
    B.compound_type = rn(4);
    B.SbSize = rn(2) ? 15 : 12;
    B.reduced_tx_set = rn(4);
    B.allow_tcq = rn(2);
    B.allow_parity_hiding = rn(2);
    B.enable_chroma_dctonly = rn(4) == 0;
    B.enable_inter_ist = rn(2);
    B.enable_intra_ist = rn(2);
    B.enable_cctx = rn(2);
    B.enable_cfl_intra = rn(2);
    B.enable_mhccp = rn(2);
    B.CflAllowedInSdp = rn(2);
    B.EobU = rn(2);
    /* grids */
    for (int r = 0; r < MIROWS; r++)
        for (int c = 0; c < MISTRIDE; c++) {
            gFsc[r][c] = (uint8_t)rn(2);
            gLumaTx[r][c] = (uint8_t)txSz;
            gMiddle[r][c] = (uint8_t)(rn(4) == 0);
            gScanOrder[r][c] = (uint8_t)(rn(3) == 0);
            gMiSizes[r][c] = (uint8_t)rn(29);
            gRowBase[r][c] = (uint16_t)(rn(3) ? r : r + 1);
            gColBase[r][c] = (uint16_t)(rn(3) ? c : c + 1);
            mTxTypes[r][c] = (uint8_t)rn(16);
        }
    for (int k = 0; k < 4; k++)
        for (int p = 0; p < 3; p++)
            for (int i = 0; i < MISTRIDE; i++) mCtx[k][p][i] = (uint8_t)(k & 1 ? rn(3) : rn(5));
    for (int p = 0; p < 3; p++)
        for (int y = 0; y < 66; y++)
            for (int x = 0; x < 130; x++) mBD[p][y][x] = (uint8_t)rn(2);
}

static uint8_t stream[1 << 16];
static uint8_t encbuf[1 << 16];

static int run_asm_residual(const uint8_t *data, long sz) {
    put_block_state();
    put_grids();
    CHECK(asm_init_symbol(data, sz) == 0, "init_symbol");
    logwho = 0; nev[0] = 0; nAsmQ = 0;
    return (int)res_call(ctx, av2_residual, 0, 0, 0, 0, 0);
}
static Blk B0;
static uint8_t g0TxTypes[MIROWS][MISTRIDE], g0Ctx[4][3][MISTRIDE], g0BD[3][66][130];
static void save_initial(void) {
    B0 = B;
    memcpy(g0TxTypes, mTxTypes, sizeof mTxTypes);
    memcpy(g0Ctx, mCtx, sizeof mCtx);
    memcpy(g0BD, mBD, sizeof mBD);
}
static void restore_initial(void) {
    B = B0;
    memcpy(mTxTypes, g0TxTypes, sizeof mTxTypes);
    memcpy(mCtx, g0Ctx, sizeof mCtx);
    memcpy(mBD, g0BD, sizeof mBD);
}
static int run_model_residual(const uint8_t *data, long sz) {
    sd_init(data, sz);
    logwho = 1; nev[1] = 0; nrec = 0; mErr = 0;
    model_residual();
    return mErr;
}

static int trials_ok, trials_err, enc_ok;

static void residual_trial(int trial, int txSz, int skip) {
    random_config(txSz, skip);
    long sz = 64 + rn(2048);
    for (long i = 0; i < sz; i++) stream[i] = (uint8_t)rnd();
    if (rn(3) == 0) /* favour small levels: zero-heavy data */
        for (long i = 0; i < sz; i++) stream[i] &= (uint8_t)rnd();
    save_initial();
    reset_cdfs();
    put_block_state();
    put_grids();
    int st = run_asm_residual(stream, sz);
    /* model (TxTypes in the context were seeded from mTxTypes by put_grids) */
    int merr = run_model_residual(stream, sz);
    CHECK((st != 0) == (merr != 0), "trial %d: status asm %d model err %d", trial, st, merr);
    if (merr) { trials_err++; return; }
    {
        int qi = 0;
        for (int k = 0; k < nrec && qi < nAsmQ; k++) {
            if (recs[k].eob == 0) continue;
            int d = -1;
            for (int i = 0; i < 1024; i++) if (asmQ[qi][i] != recs[k].quant[i]) { d = i; break; }
            CHECK(d < 0, "trial %d: coeffs call %d plane %d txSz %d eob %d: Quant[%d] asm %d model %d (txType %d inter %d lossless %d tcq %d ph %d)",
                  trial, k, recs[k].plane, recs[k].txSz, recs[k].eob, d, d < 0 ? 0 : asmQ[qi][d], d < 0 ? 0 : recs[k].quant[d],
                  recs[k].TxType, B.is_inter, B.Lossless, B.allow_tcq, B.allow_parity_hiding);
            qi++;
        }
    }
    compare_outputs("decode", trial);
    if (C32(AV2D_EobU) != B.EobU || C32(AV2D_cctx_type) != B.cctx_type)
        CHECK(0, "trial %d: EobU %d/%d cctx %d/%d", trial, C32(AV2D_EobU), B.EobU, C32(AV2D_cctx_type), B.cctx_type);
    trials_ok++;
    if (skip || nrec == 0 || nrec >= MAXREC) return;
    /* the last coeffs() call's Quant is still in AV2D.Quant */
    int segEob = imin(32, TW(recs[nrec - 1].txSz)) * imin(32, TH(recs[nrec - 1].txSz));
    CHECK(!memcmp(ctx + AV2D_Quant, recs[nrec - 1].quant, (size_t)segEob * 4), "trial %d: final Quant", trial);

    /* ---------------- encoder replay of every coeffs() call */
    static uint8_t decCdf[AV2_CDF_CTX_BYTES];
    memcpy(decCdf, mCdf, AV2_CDF_CTX_BYTES);
    restore_initial();
    reset_cdfs();
    put_block_state();
    put_grids();
    memcpy(cdf_tile, cdf_init_copy, AV2_CDF_CTX_BYTES);
    uint8_t se[AV2SE_SIZE + 64] __attribute__((aligned(16)));
    av2_se_init(se, encbuf, sizeof encbuf, 0);
    for (int k = 0; k < nrec; k++) {
        CoefRec *r = &recs[k];
        memcpy(ctx + AV2D_Quant, r->quant, sizeof r->quant);
        if (r->plane == 0) {
            C32(AV2D_TxType) = r->TxType;
            C32(AV2D_sec_tx_type) = r->sec;
            C32(AV2D_most_probable_stx_set) = r->mpss;
        }
        if (r->plane == 1) C32(AV2D_cctx_type) = r->cctx;
        int e = (int)res_call(ctx, av2_enc_coeffs, (uint64_t)(uintptr_t)se, (uint64_t)r->plane,
                              (uint64_t)r->startX, (uint64_t)r->startY, (uint64_t)r->txSz);
        CHECK(e == r->eob, "trial %d: enc call %d (plane %d txSz %d) returned %d, eob %d", trial, k, r->plane,
              r->txSz, e, r->eob);
        if (e != r->eob) return;
    }
    CHECK(av2_se_finish(se) == 0, "enc_finish");
    uint64_t esz;
    memcpy(&esz, se + AV2SE_size, 8);
    esz &= 0xFFFFFFFFu;
    /* encoder-side CDF state equals the decoder's */
    CHECK(!memcmp(cdf_tile, decCdf, AV2_CDF_CTX_BYTES), "trial %d: encoder CDF state (first difference at byte %d)", trial,
          first_diff(cdf_tile, decCdf, AV2_CDF_CTX_BYTES));
    /* decode the encoded stream: assembly and model */
    int nrec0 = nrec;
    static CoefRec saved[MAXREC];
    memcpy(saved, recs, sizeof(CoefRec) * (size_t)nrec0);
    restore_initial();
    reset_cdfs();
    st = run_asm_residual(encbuf, (long)esz);
    merr = run_model_residual(encbuf, (long)esz);
    CHECK(st == 0 && merr == 0, "trial %d: re-decode status %d/%d", trial, st, merr);
    compare_outputs("re-decode", trial);
    CHECK(nrec == nrec0, "trial %d: re-decode coeffs calls %d/%d", trial, nrec, nrec0);
    for (int k = 0; k < nrec && k < nrec0; k++) {
        int same = recs[k].eob == saved[k].eob && !memcmp(recs[k].quant, saved[k].quant, sizeof saved[k].quant) &&
                   (recs[k].plane != 0 || (recs[k].TxType == saved[k].TxType && recs[k].sec == saved[k].sec));
        CHECK(same, "trial %d: round trip coeffs call %d differs", trial, k);
        if (!same) break;
    }
    enc_ok++;
}

/* compute_prediction / read_cfl_alphas */
static void prediction_trial(int trial) {
    random_config(rn(TX_SIZES_ALL), 1);
    save_initial();
    put_block_state();
    put_grids();
    /* CurrFrame pattern for the IntraPred copy */
    for (int p = 0; p < 3; p++)
        for (int i = 0; i < PLANE_W * PLANE_H; i++) planes[p][i] = (uint16_t)rnd();
    memset(ctx + AV2D_IntraPred, 0, 64 * 64 * 2);
    logwho = 0; nev[0] = 0;
    int st = (int)res_call(ctx, av2_compute_prediction, 0, 0, 0, 0, 0);
    CHECK(st == 0, "compute_prediction status %d", st);
    logwho = 1; nev[1] = 0;
    model_compute_prediction();
    compare_outputs("prediction", trial);
    /* IntraPred of the last plane with an interintra intra part */
    if (B.is_inter && B.RefFrame1 == INTRA_FRAME) {
        int last = -1;
        for (int p = B.PlaneStart; p < 1 + B.HasChroma * 2; p++)
            if (!(B.FrameIsIntra == 0 && p > 0 && B.MiSize != B.ChromaMiSize)) last = p;
        if (last >= 0) {
            int ps = gprs(last ? B.ChromaMiSize : B.MiSize, last);
            int sx = last ? B.subX : 0, sy = last ? B.subY : 0;
            int bx = ((last ? B.ChromaMiCol : B.MiCol) >> sx) * 4, by = ((last ? B.ChromaMiRow : B.MiRow) >> sy) * 4;
            int ok = 1;
            for (int i = 0; i < bh4(ps) * 4; i++)
                for (int j = 0; j < bw4(ps) * 4; j++) {
                    uint16_t v;
                    memcpy(&v, ctx + AV2D_IntraPred + (i * 64 + j) * 2, 2);
                    if (v != planes[last][(by + i) * PLANE_W + bx + j]) ok = 0;
                }
            CHECK(ok, "trial %d: IntraPred copy", trial);
        }
    }
    /* read_cfl_alphas */
    long sz = 64;
    for (long i = 0; i < sz; i++) stream[i] = (uint8_t)rnd();
    reset_cdfs();
    CHECK(asm_init_symbol(stream, sz) == 0, "init_symbol");
    st = (int)res_call(ctx, av2_read_cfl_alphas, 0, 0, 0, 0, 0);
    CHECK(st == 0, "read_cfl_alphas status");
    sd_init(stream, sz);
    model_cfl();
    CHECK(C32(AV2D_cfl_mhccp) == B.cfl_mhccp && C32(AV2D_cfl_index) == B.cfl_index, "trial %d: cfl mhccp/index", trial);
    if (B.cfl_index == CFL_MULTI) CHECK(C32(AV2D_cfl_mh_dir) == B.cfl_mh_dir, "trial %d: cfl_mh_dir", trial);
    if (B.cfl_index == 0)
        CHECK(C32(AV2D_CflAlphaU) == B.CflAlphaU && C32(AV2D_CflAlphaV) == B.CflAlphaV, "trial %d: cfl alphas %d %d / %d %d",
              trial, C32(AV2D_CflAlphaU), C32(AV2D_CflAlphaV), B.CflAlphaU, B.CflAlphaV);
    CHECK(!memcmp(cdf_tile, mCdf, AV2_CDF_CTX_BYTES), "trial %d: cfl CDF state", trial);
}

/* get_scan: known answers and every size / class against the spec loops */
static void scan_tests(void) {
    static const uint16_t diag4x4[16] = {0, 4, 1, 8, 5, 2, 12, 9, 6, 3, 13, 10, 7, 14, 11, 15};
    CHECK(!memcmp(av2_get_scan(TX_4X4, TX_CLASS_2D), diag4x4, sizeof diag4x4), "4x4 diagonal scan known answer");
    const uint16_t *h4 = av2_get_scan(TX_4X4, TX_CLASS_HORIZ);
    CHECK(h4[0] == 0 && h4[1] == 4 && h4[4] == 1 && h4[15] == 15, "4x4 horizontal-class scan known answer");
    const uint16_t *v4 = av2_get_scan(5 /* TX_4X8 */, TX_CLASS_VERT);
    CHECK(v4[0] == 0 && v4[3] == 3 && v4[31] == 31, "4x8 vertical-class scan known answer");
    for (int t = 0; t < TX_SIZES_ALL; t++) {
        int w = imin(TW(t), 32), h = imin(TH(t), 32);
        for (int cls = 0; cls < 3; cls++) {
            uint16_t out[1024];
            int c = 0;
            if (cls == TX_CLASS_VERT) {
                for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) out[c++] = (uint16_t)(y * w + x);
            } else if (cls == TX_CLASS_HORIZ) {
                for (int x = 0; x < w; x++) for (int y = 0; y < h; y++) out[c++] = (uint16_t)(y * w + x);
            } else {
                int x = 0, y = 0;
                for (c = 0; c < w * h; c++) {
                    out[c] = (uint16_t)(y * w + x);
                    x += 1; y -= 1;
                    if (y < 0 || x >= w) { x += 1; int s = imin(x, h - 1 - y); x -= s; y += s; }
                }
            }
            CHECK(!memcmp(av2_get_scan((uint32_t)t, (uint32_t)cls), out, (size_t)(w * h) * 2), "scan txSz %d class %d", t, cls);
        }
    }
}

/* all_zero context known answer: an 8x8 luma intra transform inside a 16x16
 * block, Above level 3 and Left level 1 -> ctx (3 + 1 + 3) >> 1 = 3, so
 * exactly row TxbSkipCdf[0][txSzCtx = 1][3] adapts. */
static void allzero_kat(void) {
    random_config(TX_8X8, 0);
    B.MiSize = 6; /* BLOCK_16X16 */
    B.MiRow = 0; B.MiCol = 0; B.ChromaMiSize = 6; B.HasChroma = 0; B.is_inter = 0; B.fsc_mode = 0;
    B.Lossless = 0;
    for (int r = 0; r < MIROWS; r++) for (int c = 0; c < MISTRIDE; c++) { gLumaTx[r][c] = TX_8X8; gScanOrder[r][c] = 0; }
    memset(mCtx, 0, sizeof mCtx);
    mCtx[0][0][0] = 3; mCtx[0][0][1] = 3; mCtx[2][0][0] = 1;
    reset_cdfs();
    memset(stream, 0xFF, 16);
    put_block_state();
    put_grids();
    CHECK(asm_init_symbol(stream, 16) == 0, "init_symbol");
    logwho = 0; nev[0] = 0;
    (void)res_call(ctx, av2_residual, 0, 0, 0, 0, 0);
    /* first symbol read: all_zero of the first 8x8 transform */
    const uint16_t *init = (const uint16_t *)(cdf_init_copy + CDF_TxbSkipCdf);
    const uint16_t *now = (const uint16_t *)(cdf_tile + CDF_TxbSkipCdf);
    int rowIdx = (0 * 5 + 1) * 10 + 3;
    CHECK(now[rowIdx * 3 + 2] >= 1 && init[rowIdx * 3 + 2] == 0, "all_zero KAT: row [0][1][3] adapted");
    CHECK(now[((0 * 5 + 1) * 10 + 2) * 3 + 2] == init[((0 * 5 + 1) * 10 + 2) * 3 + 2], "all_zero KAT: row [0][1][2] untouched");
}

int main(void) {
    ctx = aligned_alloc(64, (AV2D_SIZE + 63) & ~(size_t)63);
    memset(ctx, 0, AV2D_SIZE);
    mi_base = aligned_alloc(64, (size_t)MIROWS * MISTRIDE * MI_SIZE_BYTES);
    cdf_frame = aligned_alloc(64, AV2_CDF_CTX_BYTES);
    cdf_tile = aligned_alloc(64, AV2_CDF_CTX_BYTES);
    C64(AV2D_mi) = (uint64_t)(uintptr_t)mi_base;
    C32(AV2D_mi_stride) = MISTRIDE;
    C64(AV2D_cdf_frame) = (uint64_t)(uintptr_t)cdf_frame;
    C64(AV2D_cdf_tile) = (uint64_t)(uintptr_t)cdf_tile;
    for (int k = 0; k < 4; k++)
        for (int p = 0; p < 3; p++) {
            static const uint32_t base[4] = {AV2D_AboveLevelContext, AV2D_AboveDcContext, AV2D_LeftLevelContext,
                                             AV2D_LeftDcContext};
            C64(base[k] + p * 8) = (uint64_t)(uintptr_t)ctxarr[k][p];
        }
    static uint8_t fr[FR_SIZE] __attribute__((aligned(64)));
    for (int p = 0; p < 3; p++) planes[p] = calloc((size_t)PLANE_W * PLANE_H, 2);
    memcpy(fr + FR_y, &planes[0], 8);
    memcpy(fr + FR_y + 8, &planes[1], 8);
    memcpy(fr + FR_y + 16, &planes[2], 8);
    *(uint32_t *)(fr + FR_stride_y) = PLANE_W * 2;
    *(uint32_t *)(fr + FR_stride_uv) = PLANE_W * 2;
    C64(AV2D_cur) = (uint64_t)(uintptr_t)fr;
    C32(AV2D_disable_cdf_update) = 0;
    C32(AV2D_base_q_idx) = 100;
    res_call(ctx, av2_init_non_coeff_cdfs, (uint64_t)(uintptr_t)cdf_frame, 0, 0, 0, 0);
    res_call(ctx, av2_init_coeff_cdfs, (uint64_t)(uintptr_t)cdf_frame, 0, 0, 0, 0);
    memcpy(cdf_init_copy, cdf_frame, AV2_CDF_CTX_BYTES);

    scan_tests();
    allzero_kat();
    int trial = 0;
    for (int rep = 0; rep < 40; rep++)
        for (int t = 0; t < TX_SIZES_ALL; t++) {
            residual_trial(trial++, t, 0);
            if (failures) goto done;
        }
    for (int rep = 0; rep < 4; rep++)
        for (int t = 0; t < TX_SIZES_ALL; t++) residual_trial(trial++, t, 1);
    for (int i = 0; i < 400; i++) prediction_trial(trial++);
done:
    /* coverage */
    for (int t = 0; t < TX_SIZES_ALL; t++) CHECK(cov_txsz[0][t] > 0, "coverage: luma txSz %d", t);
    for (int c = 0; c < 3; c++) CHECK(cov_class[c] > 0, "coverage: class %d", c);
    for (int s = 0; s < 7; s++) CHECK(cov_set[0][s] > 0, "coverage: intra set %d", s);
    for (int s = 0; s < 9; s++) CHECK(cov_set[1][s] > 0, "coverage: inter set %d", s);
    CHECK(cov_tcq && cov_hidden && cov_fsc && cov_golomb && cov_cctx && cov_sec && cov_mpss && cov_lossless_inter &&
              cov_eobx && cov_allzero && cov_cfl && cov_mhdir && cov_ph_dc_zero_level,
          "coverage: tcq %d hidden %d fsc %d golomb %d cctx %d sec %d mpss %d llinter %d eobx %d allzero %d cfl %d "
          "mhdir %d phdc0 %d",
          cov_tcq, cov_hidden, cov_fsc, cov_golomb, cov_cctx, cov_sec, cov_mpss, cov_lossless_inter, cov_eobx,
          cov_allzero, cov_cfl, cov_mhdir, cov_ph_dc_zero_level);
    CHECK(enc_ok > 200, "round trips completed: %d", enc_ok);
    printf("av2_residual_test: %d decode trials (%d conformance-rejected), %d round trips, %d failures\n", trials_ok,
           trials_err, enc_ok, failures);
    return failures ? 1 : 0;
}

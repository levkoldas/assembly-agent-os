/* Host test for lib/media/av1_coeffs.asm (AV1 coeffs() syntax, all sizes).
 *
 * 1. get_scan known answers: leading entries of spec scan tables (Additional
 *    tables, "Scan tables"), permutation property for every size/class, the
 *    spec's transpose pairs, and the get_scan mapping of 5.11.41 (64-point
 *    sizes use the 32-point default scans).
 * 2. Context known answers computed by hand from 8.3.2 for a rectangular
 *    (TX_8X16) and a 64-point (TX_64X16) size, checked against the
 *    independent C transcription below.
 * 3. Round trip for all 19 sizes x every transform class x both plane types,
 *    with CDF adaptation on and off: the C reference encoder (a direct
 *    transcription of coeffs() with the 8.3.2 contexts over the av1_entropy
 *    range coder) and the assembly encoder must produce identical bytes and
 *    CDF states; the assembly decoder must return the original Quant values,
 *    eob, neighbour contexts and CDF state.
 *
 * The CDF context layout is read from lib/media/av1_cdf_ctx.inc and the
 * default tables are located inside av1_cdf_defaults from the label layout of
 * lib/media/av1_cdf_tables.inc, so the test also checks the exported base. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int av1_ec_dec_init(void *dec, const uint8_t *buf, uint64_t size);
extern int av1_ec_read_symbol(void *dec, uint16_t *cdf, uint32_t n, uint32_t update, uint32_t *out);
extern int av1_ec_read_bool(void *dec, uint32_t *out);
extern int av1_ec_enc_init(void *enc, uint8_t *buf, uint64_t cap);
extern int av1_ec_write_symbol(void *enc, uint16_t *cdf, uint32_t n, uint32_t symbol,
                               uint32_t update);
extern int av1_ec_write_bool(void *enc, uint32_t bit);
extern int av1_ec_enc_finish(void *enc, uint64_t *out_size);
extern int av1_coeffs_dec_all_zero(void *dec, void *acs);
extern int av1_coeffs_dec_body(void *dec, void *acs);
extern int av1_coeffs_enc_all_zero(void *enc, void *acs);
extern int av1_coeffs_enc_body(void *enc, void *acs);
extern const uint16_t *av1_coeffs_get_scan(uint32_t txsz, uint32_t txtype);
extern const uint16_t av1_cdf_defaults[];

/* av1_coeffs.inc record */
typedef struct {
    uint32_t tx_size, plane, tx_type, update;
    uint32_t x4, y4, max_x4, max_y4, bs_w, bs_h;
    uint8_t *above_level, *above_dc, *left_level, *left_dc;
    int32_t *quant;
    uint16_t *cdf;
    uint32_t eob, all_zero;
    uint8_t levels[36 * 36];
} acs_t;
_Static_assert(offsetof(acs_t, above_level) == 40, "ACS_ABOVE_LEVEL");
_Static_assert(offsetof(acs_t, quant) == 72, "ACS_QUANT");
_Static_assert(offsetof(acs_t, cdf) == 80, "ACS_CDF");
_Static_assert(offsetof(acs_t, eob) == 88, "ACS_EOB");
_Static_assert(offsetof(acs_t, levels) == 96, "ACS_LEVELS");

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; if (failures < 30) { printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } } while (0)

/* ---------------------------------------------------------- spec tables */
static const int Tx_Width_Log2[19] = {2,3,4,5,6,2,3,3,4,4,5,5,6,2,4,3,5,4,6};
static const int Tx_Height_Log2[19] = {2,3,4,5,6,3,2,4,3,5,4,6,5,4,2,5,3,6,4};
static const int Tx_Size_Sqr[19] = {0,1,2,3,4,0,0,1,1,2,2,3,3,0,0,1,1,2,2};
static const int Tx_Size_Sqr_Up[19] = {0,1,2,3,4,1,1,2,2,3,3,4,4,2,2,3,3,4,4};
static const int Adjusted_Tx_Size[19] = {0,1,2,3,3,5,6,7,8,9,10,3,3,13,14,15,16,9,10};
static const int Coeff_Base_Ctx_Offset[19][5][5] = {
  {{0,1,6,6,0},{1,6,6,21,0},{6,6,21,21,0},{6,21,21,21,0},{0,0,0,0,0}},
  {{0,1,6,6,21},{1,6,6,21,21},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,1,6,6,21},{1,6,6,21,21},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,1,6,6,21},{1,6,6,21,21},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,1,6,6,21},{1,6,6,21,21},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,11,11,11,0},{11,11,11,11,0},{6,6,21,21,0},{6,21,21,21,0},{21,21,21,21,0}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{0,0,0,0,0}},
  {{0,11,11,11,11},{11,11,11,11,11},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{16,16,21,21,21}},
  {{0,11,11,11,11},{11,11,11,11,11},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{16,16,21,21,21}},
  {{0,11,11,11,11},{11,11,11,11,11},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{16,16,21,21,21}},
  {{0,11,11,11,0},{11,11,11,11,0},{6,6,21,21,0},{6,21,21,21,0},{21,21,21,21,0}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{0,0,0,0,0}},
  {{0,11,11,11,11},{11,11,11,11,11},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{16,16,21,21,21}},
  {{0,11,11,11,11},{11,11,11,11,11},{6,6,21,21,21},{6,21,21,21,21},{21,21,21,21,21}},
  {{0,16,6,6,21},{16,16,6,21,21},{16,16,21,21,21},{16,16,21,21,21},{16,16,21,21,21}}};
static const int Sig_Ref_Diff_Offset[3][5][2] = {
  {{0,1},{1,0},{1,1},{0,2},{2,0}}, {{0,1},{1,0},{0,2},{0,3},{0,4}}, {{0,1},{1,0},{2,0},{3,0},{4,0}}};
static const int Mag_Ref_Offset_With_Tx_Class[3][3][2] = {
  {{0,1},{1,0},{1,1}}, {{0,1},{1,0},{0,2}}, {{0,1},{1,0},{2,0}}};

static int get_tx_class(int t)
{
    if (t == 10 || t == 12 || t == 14) return 2; /* V_DCT, V_ADST, V_FLIPADST */
    if (t == 11 || t == 13 || t == 15) return 1; /* H_* */
    return 0;
}
static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }

/* ------------------------------------------- CDF layout from the sources */
static long off_txb_skip, off_eob_pt[7], off_eob_extra, off_dc_sign, off_beob, off_base, off_br, ctx_words;
static long def_txb_skip, def_eob_pt[7], def_eob_extra, def_dc_sign, def_beob, def_base, def_br;

static char *slurp(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) { printf("cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *s = malloc((size_t)n + 1);
    if (fread(s, 1, (size_t)n, f) != (size_t)n) exit(1);
    s[n] = 0;
    fclose(f);
    return s;
}

static const char *eob_names[7] = {"eob_pt_16","eob_pt_32","eob_pt_64","eob_pt_128","eob_pt_256","eob_pt_512","eob_pt_1024"};

static void assign(const char *name, long off, long *txb, long *eob, long *extra, long *dc, long *beob, long *base, long *br)
{
    if (!strcmp(name, "txb_skip")) *txb = off;
    for (int i = 0; i < 7; i++) if (!strcmp(name, eob_names[i])) eob[i] = off;
    if (!strcmp(name, "eob_extra")) *extra = off;
    if (!strcmp(name, "dc_sign")) *dc = off;
    if (!strcmp(name, "coeff_base_eob")) *beob = off;
    if (!strcmp(name, "coeff_base")) *base = off;
    if (!strcmp(name, "coeff_br")) *br = off;
}

/* av1_cdf_ctx.inc: ".name rw a * b * c" rows from "CDF:" to ".end:" (words) */
static void load_ctx_layout(void)
{
    char *s = slurp("lib/media/av1_cdf_ctx.inc");
    char *p = strstr(s, "\nCDF:\n");
    long off = 0;
    for (char *line = strtok(p, "\n"); line; line = strtok(NULL, "\n")) {
        if (!strncmp(line, ".end:", 5)) break;
        char name[64];
        int n;
        if (sscanf(line, ".%63s rw %n", name, &n) == 1 && strstr(line, " rw ")) {
            char *e = strstr(line, " rw ") + 4;
            long prod = 1;
            while (*e && *e != ';') {
                if (*e >= '0' && *e <= '9') prod *= strtol(e, &e, 10);
                else e++;
            }
            assign(name, off, &off_txb_skip, off_eob_pt, &off_eob_extra, &off_dc_sign, &off_beob, &off_base, &off_br);
            off += prod;
        }
    }
    ctx_words = off;
    free(s);
}

/* av1_cdf_tables.inc: labels after "align 16", "dw" value counts (words) */
static void load_defaults_layout(void)
{
    char *s = slurp("lib/media/av1_cdf_tables.inc");
    long off = 0;
    for (char *line = strtok(s, "\n"); line; line = strtok(NULL, "\n")) {
        if (!strncmp(line, "align 16", 8)) off = (off + 7) & ~7L;
        else if (!strncmp(line, "av1_cdf_", 8) && line[strlen(line) - 1] == ':') {
            line[strlen(line) - 1] = 0;
            assign(line + 8, off, &def_txb_skip, def_eob_pt, &def_eob_extra, &def_dc_sign, &def_beob, &def_base, &def_br);
        } else if (!strncmp(line, "    dw ", 7)) {
            for (char *c = line; *c; c++) if (*c == ',') off++;
            off++;
        }
    }
    free(s);
}

/* init_coeff_cdfs for one q-context: copy the [qctx] slice of each default */
static void init_coeff_cdfs(uint16_t *ctx, int q)
{
    static const int eobrow[7] = {2 * 2 * 6, 2 * 2 * 7, 2 * 2 * 8, 2 * 2 * 9, 2 * 2 * 10, 2 * 11, 2 * 12};
    memcpy(ctx + off_txb_skip, av1_cdf_defaults + def_txb_skip + q * 195, 195 * 2);
    for (int i = 0; i < 7; i++)
        memcpy(ctx + off_eob_pt[i], av1_cdf_defaults + def_eob_pt[i] + q * eobrow[i], (size_t)eobrow[i] * 2);
    memcpy(ctx + off_eob_extra, av1_cdf_defaults + def_eob_extra + q * 270, 270 * 2);
    memcpy(ctx + off_dc_sign, av1_cdf_defaults + def_dc_sign + q * 18, 18 * 2);
    memcpy(ctx + off_beob, av1_cdf_defaults + def_beob + q * 160, 160 * 2);
    memcpy(ctx + off_base, av1_cdf_defaults + def_base + q * 2100, 2100 * 2);
    memcpy(ctx + off_br, av1_cdf_defaults + def_br + q * 1050, 1050 * 2);
}

/* ------------------------------------------ C reference (spec 5.11.39) */
typedef struct {
    int txSz, plane, txType, update, x4, y4, maxX4, maxY4, bw, bh;
    uint8_t *al, *ad, *ll, *ld;
    uint16_t *cdf;
} ref_t;

static int ref_all_zero_ctx(const ref_t *r)
{
    int w4 = 1 << (Tx_Width_Log2[r->txSz] - 2), h4 = 1 << (Tx_Height_Log2[r->txSz] - 2);
    int w = w4 * 4, h = h4 * 4, ctx;
    if (r->plane == 0) {
        int top = 0, left = 0;
        for (int k = 0; k < w4; k++) if (r->x4 + k < r->maxX4) top = imax(top, r->al[r->x4 + k]);
        for (int k = 0; k < h4; k++) if (r->y4 + k < r->maxY4) left = imax(left, r->ll[r->y4 + k]);
        top = imin(top, 255);
        left = imin(left, 255);
        if (r->bw == w && r->bh == h) ctx = 0;
        else if (top == 0 && left == 0) ctx = 1;
        else if (top == 0 || left == 0) ctx = 2 + (imax(top, left) > 3);
        else if (imax(top, left) <= 3) ctx = 4;
        else if (imin(top, left) <= 3) ctx = 5;
        else ctx = 6;
    } else {
        int above = 0, left = 0;
        for (int i = 0; i < w4; i++) if (r->x4 + i < r->maxX4) above |= r->al[r->x4 + i] | r->ad[r->x4 + i];
        for (int i = 0; i < h4; i++) if (r->y4 + i < r->maxY4) left |= r->ll[r->y4 + i] | r->ld[r->y4 + i];
        ctx = (above != 0) + (left != 0) + 7;
        if (r->bw * r->bh > w * h) ctx += 3;
    }
    return ctx;
}

static int ref_base_ctx(int txSz, int txType, const int32_t *Quant, int pos, int c, int isEob)
{
    int adj = Adjusted_Tx_Size[txSz], bwl = Tx_Width_Log2[adj], width = 1 << bwl;
    int height = 1 << Tx_Height_Log2[adj];
    if (isEob) {
        if (c == 0) return 42 - 4;
        if (c <= (height << bwl) / 8) return 42 - 3;
        if (c <= (height << bwl) / 4) return 42 - 2;
        return 42 - 1;
    }
    int txClass = get_tx_class(txType), row = pos >> bwl, col = pos - (row << bwl), mag = 0;
    for (int idx = 0; idx < 5; idx++) {
        int rr = row + Sig_Ref_Diff_Offset[txClass][idx][0], cc = col + Sig_Ref_Diff_Offset[txClass][idx][1];
        if (rr >= 0 && cc >= 0 && rr < height && cc < width) mag += imin(abs(Quant[(rr << bwl) + cc]), 3);
    }
    int ctx = imin((mag + 1) >> 1, 4);
    if (txClass == 0) {
        if (row == 0 && col == 0) return 0;
        return ctx + Coeff_Base_Ctx_Offset[txSz][imin(row, 4)][imin(col, 4)];
    }
    int idx = txClass == 2 ? row : col;
    static const int pos_off[3] = {26, 31, 36};
    return ctx + pos_off[imin(idx, 2)];
}

static int ref_br_ctx(int txSz, int txType, const int32_t *Quant, int pos)
{
    int adj = Adjusted_Tx_Size[txSz], bwl = Tx_Width_Log2[adj], txw = 1 << bwl, txh = 1 << Tx_Height_Log2[adj];
    int row = pos >> bwl, col = pos - (row << bwl), mag = 0, txClass = get_tx_class(txType);
    for (int idx = 0; idx < 3; idx++) {
        int rr = row + Mag_Ref_Offset_With_Tx_Class[txClass][idx][0];
        int cc = col + Mag_Ref_Offset_With_Tx_Class[txClass][idx][1];
        if (rr >= 0 && cc >= 0 && rr < txh && cc < (1 << bwl)) mag += imin(Quant[rr * txw + cc], 15);
    }
    mag = imin((mag + 1) >> 1, 6);
    if (pos == 0) return mag;
    if (txClass == 0) return (row < 2 && col < 2) ? mag + 7 : mag + 14;
    if (txClass == 1) return col == 0 ? mag + 7 : mag + 14;
    return row == 0 ? mag + 7 : mag + 14;
}

static int eob_multisize(int txSz) { return imin(Tx_Width_Log2[txSz], 5) + imin(Tx_Height_Log2[txSz], 5) - 4; }

static void ref_sym(void *enc, uint16_t *cdf, int n, int v, int update)
{
    uint16_t save[20];
    if (!update) memcpy(save, cdf, (size_t)(n + 1) * 2);
    /* Reference: adapt, then restore the row (independent of the update flag). */
    if (av1_ec_write_symbol(enc, cdf, (uint32_t)n, (uint32_t)v, 1)) { failures++; printf("ref write failed\n"); }
    if (!update) memcpy(cdf, save, (size_t)(n + 1) * 2);
}

/* Encoder transcription of coeffs(): writes the symbols the spec reads for
 * the given signed coefficients (raster, stride adjusted width). */
static int ref_encode(void *enc, ref_t *r, const int32_t *coef)
{
    int txSz = r->txSz, adj = Adjusted_Tx_Size[txSz];
    int w = 1 << Tx_Width_Log2[adj], h = 1 << Tx_Height_Log2[adj];
    int w4 = 1 << (Tx_Width_Log2[txSz] - 2), h4 = 1 << (Tx_Height_Log2[txSz] - 2);
    int txSzCtx = (Tx_Size_Sqr[txSz] + Tx_Size_Sqr_Up[txSz] + 1) >> 1, ptype = r->plane > 0;
    const uint16_t *scan = av1_coeffs_get_scan((uint32_t)txSz, (uint32_t)r->txType);
    int eob = 0;
    for (int c = 0; c < w * h; c++) if (coef[scan[c]]) eob = c + 1;
    int culLevel = 0, dcCategory = 0;
    ref_sym(enc, r->cdf + off_txb_skip + (txSzCtx * 13 + ref_all_zero_ctx(r)) * 3, 2, eob == 0, r->update);
    if (eob) {
        int eobPt = eob < 3 ? eob : 0;
        if (!eobPt) { eobPt = 2; while ((1 << (eobPt - 1)) + 1 <= eob) eobPt++; }
        int ms = eob_multisize(txSz), n = ms + 5, ctx = get_tx_class(r->txType) != 0;
        uint16_t *cdf = r->cdf + off_eob_pt[ms] + (ms < 5 ? (ptype * 2 + ctx) : ptype) * (n + 1);
        ref_sym(enc, cdf, n, eobPt - 1, r->update);
        int base = eobPt < 2 ? eobPt : (1 << (eobPt - 2)) + 1, rest = eob - base;
        int eobShift = imax(-1, eobPt - 3);
        if (eobShift >= 0) {
            ref_sym(enc, r->cdf + off_eob_extra + ((txSzCtx * 2 + ptype) * 9 + eobPt - 3) * 3, 2,
                    (rest >> eobShift) & 1, r->update);
            for (int i = 1; i < imax(0, eobPt - 2); i++) {
                eobShift = imax(0, eobPt - 2) - 1 - i;
                av1_ec_write_bool(enc, (uint32_t)((rest >> eobShift) & 1));
            }
        }
        int32_t Quant[1024];
        memset(Quant, 0, sizeof Quant);
        for (int c = eob - 1; c >= 0; c--) {
            int pos = scan[c], target = imin(abs(coef[pos]), 15), level;
            if (c == eob - 1) {
                int bctx = ref_base_ctx(txSz, r->txType, Quant, pos, c, 1) - 42 + 4;
                ref_sym(enc, r->cdf + off_beob + ((txSzCtx * 2 + ptype) * 4 + bctx) * 4, 3, imin(target, 3) - 1, r->update);
                level = imin(target, 3);
            } else {
                int bctx = ref_base_ctx(txSz, r->txType, Quant, pos, c, 0);
                ref_sym(enc, r->cdf + off_base + ((txSzCtx * 2 + ptype) * 42 + bctx) * 5, 4, imin(target, 3), r->update);
                level = imin(target, 3);
            }
            if (level > 2) {
                for (int idx = 0; idx < 4; idx++) {
                    int bctx = ref_br_ctx(txSz, r->txType, Quant, pos);
                    int br = imin(target - level, 3);
                    ref_sym(enc, r->cdf + off_br + ((imin(txSzCtx, 3) * 2 + ptype) * 21 + bctx) * 5, 4, br, r->update);
                    level += br;
                    if (br < 3) break;
                }
            }
            Quant[pos] = level;
        }
        for (int c = 0; c < eob; c++) {
            int pos = scan[c], v = abs(coef[pos]), sign = coef[pos] < 0;
            if (v) {
                if (c == 0) {
                    int dcSign = 0;
                    for (int k = 0; k < w4; k++) if (r->x4 + k < r->maxX4) dcSign += r->ad[r->x4 + k] == 2 ? 1 : r->ad[r->x4 + k] == 1 ? -1 : 0;
                    for (int k = 0; k < h4; k++) if (r->y4 + k < r->maxY4) dcSign += r->ld[r->y4 + k] == 2 ? 1 : r->ld[r->y4 + k] == 1 ? -1 : 0;
                    int dctx = dcSign < 0 ? 1 : dcSign > 0 ? 2 : 0;
                    ref_sym(enc, r->cdf + off_dc_sign + (ptype * 3 + dctx) * 3, 2, sign, r->update);
                } else
                    av1_ec_write_bool(enc, (uint32_t)sign);
            }
            if (v > 14) {
                int x = v - 14, length = 0;
                while ((x >> length) > 1) length++;
                length++;
                for (int i = 1; i < length; i++) av1_ec_write_bool(enc, 0);
                av1_ec_write_bool(enc, 1);
                for (int i = length - 2; i >= 0; i--) av1_ec_write_bool(enc, (uint32_t)((x >> i) & 1));
            }
            if (pos == 0 && v > 0) dcCategory = sign ? 1 : 2;
            culLevel += v;
        }
        culLevel = imin(63, culLevel);
    }
    for (int i = 0; i < w4; i++) { r->al[r->x4 + i] = (uint8_t)culLevel; r->ad[r->x4 + i] = (uint8_t)dcCategory; }
    for (int i = 0; i < h4; i++) { r->ll[r->y4 + i] = (uint8_t)culLevel; r->ld[r->y4 + i] = (uint8_t)dcCategory; }
    return eob;
}

/* ------------------------------------------------------------- scans */
static void test_scans(void)
{
    static const uint16_t d8x4[32] = {0,8,1,16,9,2,24,17,10,3,25,18,11,4,26,19,12,5,27,20,13,6,28,21,14,7,29,22,15,30,23,31};
    static const uint16_t mcol16x8[16] = {0,16,32,48,64,80,96,112,1,17,33,49,65,81,97,113};
    static const uint16_t d32x8[16] = {0,32,1,64,33,2,96,65,34,3,128,97,66,35,4,160};
    static const uint16_t d16x32[16] = {0,1,16,2,17,32,3,18,33,48,4,19,34,49,64,5};
    static const uint16_t d4x16[16] = {0,1,4,2,5,8,3,6,9,12,7,10,13,16,11,14};
    static const uint16_t d4x4[16] = {0,1,4,8,5,2,3,6,9,12,13,10,7,11,14,15};
    CHECK(!memcmp(av1_coeffs_get_scan(6, 0), d8x4, sizeof d8x4), "Default_Scan_8x4");
    CHECK(!memcmp(av1_coeffs_get_scan(8, 11), mcol16x8, sizeof mcol16x8), "Mcol_Scan_16x8 (H_DCT)");
    CHECK(!memcmp(av1_coeffs_get_scan(16, 0), d32x8, sizeof d32x8), "Default_Scan_32x8");
    CHECK(!memcmp(av1_coeffs_get_scan(9, 9), d16x32, sizeof d16x32), "Default_Scan_16x32 (IDTX)");
    CHECK(!memcmp(av1_coeffs_get_scan(13, 3), d4x16, sizeof d4x16), "Default_Scan_4x16");
    CHECK(!memcmp(av1_coeffs_get_scan(0, 0), d4x4, sizeof d4x4), "Default_Scan_4x4");
    for (int i = 0; i < 64; i++) CHECK(av1_coeffs_get_scan(13, 10)[i] == i, "Mrow_Scan_4x16 is raster");
    /* get_scan special cases */
    CHECK(av1_coeffs_get_scan(17, 0) == av1_coeffs_get_scan(9, 0), "TX_16X64 -> Default_Scan_16x32");
    CHECK(av1_coeffs_get_scan(18, 0) == av1_coeffs_get_scan(10, 0), "TX_64X16 -> Default_Scan_32x16");
    CHECK(av1_coeffs_get_scan(4, 0) == av1_coeffs_get_scan(3, 0), "TX_64X64 -> Default_Scan_32x32");
    CHECK(av1_coeffs_get_scan(11, 0) == av1_coeffs_get_scan(3, 0), "TX_32X64 -> Default_Scan_32x32");
    CHECK(av1_coeffs_get_scan(12, 0) == av1_coeffs_get_scan(3, 0), "TX_64X32 -> Default_Scan_32x32");
    CHECK(av1_coeffs_get_scan(3, 10) == NULL && av1_coeffs_get_scan(15, 11) == NULL, "no 1-D scan at 32 points");
    CHECK(av1_coeffs_get_scan(19, 0) == NULL && av1_coeffs_get_scan(0, 16) == NULL, "range");
    /* permutations; transposes (Default 4x8/8x4 etc., Mrow/Mcol pairs) */
    for (int t = 0; t < 19; t++) {
        int adj = Adjusted_Tx_Size[t], w = 1 << Tx_Width_Log2[adj], h = 1 << Tx_Height_Log2[adj];
        for (int k = 0; k < 3; k++) {
            const uint16_t *s = av1_coeffs_get_scan((uint32_t)t, k == 0 ? 0 : k == 1 ? 10 : 11);
            if (!s) { CHECK(Tx_Size_Sqr_Up[t] == 3, "missing scan %d/%d", t, k); continue; }
            static char seen[1024];
            memset(seen, 0, sizeof seen);
            for (int i = 0; i < w * h; i++) { CHECK(s[i] < w * h && !seen[s[i]], "perm %d/%d", t, k); seen[s[i] & 1023] = 1; }
        }
    }
    static const int pairs[][3] = {{5, 6, 0}, {9, 10, 0}, {14, 13, 0}, {8, 7, 0}, {16, 15, 0}};
    for (unsigned p = 0; p < sizeof pairs / sizeof pairs[0]; p++) {
        int a = pairs[p][0], b = pairs[p][1], w = 1 << Tx_Width_Log2[a], h = 1 << Tx_Height_Log2[a];
        const uint16_t *ta = av1_coeffs_get_scan((uint32_t)a, 0), *tb = av1_coeffs_get_scan((uint32_t)b, 0);
        for (int pos = 0; pos < w * h; pos++)
            CHECK(ta[pos] % w == tb[pos] / h && ta[pos] / w == tb[pos] % h, "transpose %d/%d", a, b);
    }
    /* Mcol_wxh is the transpose of Mrow_hxw */
    static const int mp[][2] = {{0, 0}, {5, 6}, {1, 1}, {8, 7}, {2, 2}, {14, 13}};
    for (unsigned p = 0; p < sizeof mp / sizeof mp[0]; p++) {
        int a = mp[p][0], b = mp[p][1], w = 1 << Tx_Width_Log2[a], h = 1 << Tx_Height_Log2[a];
        const uint16_t *ta = av1_coeffs_get_scan((uint32_t)a, 11), *tb = av1_coeffs_get_scan((uint32_t)b, 10);
        for (int pos = 0; pos < w * h; pos++)
            CHECK(ta[pos] % w == tb[pos] / h && ta[pos] / w == tb[pos] % h, "mcol/mrow transpose %d/%d", a, b);
    }
}

/* ------------------------------------------------- hand known answers */
static void test_known_contexts(void)
{
    int32_t q[1024];
    /* TX_8X16 (bwl 3): pos 9 = (1,1); neighbours (1,2)=1 (2,1)=2 (2,2)=5 (1,3)=0 (3,1)=3:
     * mag = 1+2+3+0+3 = 9 -> Min(5,4) = 4, + Coeff_Base_Ctx_Offset[TX_8X16][1][1] = 11 -> 15 */
    memset(q, 0, sizeof q);
    q[1 * 8 + 2] = 1; q[2 * 8 + 1] = 2; q[2 * 8 + 2] = 5; q[3 * 8 + 1] = 3;
    CHECK(ref_base_ctx(7, 0, q, 9, 5, 0) == 15, "TX_8X16 coeff_base ctx");
    /* H_DCT (class HORIZ) pos 9: refs (1,2)=1 (2,1)=2 (1,3)=0 (1,4)=0 (1,5)=0 -> mag 3 -> 2, + 26 + 5*Min(col,2)=31 -> 33 */
    CHECK(ref_base_ctx(7, 11, q, 9, 5, 0) == 33, "TX_8X16 H_DCT coeff_base ctx");
    /* coeff_base_eob for TX_8X16, area 128: c=0 -> 0, c<=16 -> 1, c<=32 -> 2, else 3 */
    CHECK(ref_base_ctx(7, 0, q, 0, 0, 1) - 38 == 0 && ref_base_ctx(7, 0, q, 0, 16, 1) - 38 == 1 &&
          ref_base_ctx(7, 0, q, 0, 17, 1) - 38 == 2 && ref_base_ctx(7, 0, q, 0, 33, 1) - 38 == 3, "TX_8X16 eob ctx");
    /* TX_64X16: coded 32x16 (bwl 5); pos 33 = (1,1), same neighbours ->
     * 4 + Coeff_Base_Ctx_Offset[TX_64X16][1][1] = 16 -> 20 */
    memset(q, 0, sizeof q);
    q[1 * 32 + 2] = 1; q[2 * 32 + 1] = 2; q[2 * 32 + 2] = 5; q[3 * 32 + 1] = 3;
    CHECK(ref_base_ctx(18, 0, q, 33, 40, 0) == 20, "TX_64X16 coeff_base ctx");
    /* coeff_br: (1,2)=15 (2,1)=4 (2,2)=1 -> mag 20 -> Min(10,6) = 6; row,col < 2 -> 13 */
    q[1 * 32 + 2] = 15; q[2 * 32 + 1] = 4; q[2 * 32 + 2] = 1;
    CHECK(ref_br_ctx(18, 0, q, 33) == 13, "TX_64X16 coeff_br ctx");
    /* coeff_base_eob for TX_64X16, coded area 512: c=64 -> 1, c=65 -> 2, c=129 -> 3 */
    CHECK(ref_base_ctx(18, 0, q, 0, 64, 1) - 38 == 1 && ref_base_ctx(18, 0, q, 0, 65, 1) - 38 == 2 &&
          ref_base_ctx(18, 0, q, 0, 129, 1) - 38 == 3, "TX_64X16 eob ctx");
    /* eobMultisize: TX_4X8 -> eob_pt_32, TX_16X64 -> eob_pt_512, TX_64X64 -> eob_pt_1024 */
    CHECK(eob_multisize(5) == 1 && eob_multisize(17) == 5 && eob_multisize(4) == 6 && eob_multisize(18) == 5, "eobMultisize");
}

/* ------------------------------------------------------------ round trip */
static uint32_t rng = 12345;
static uint32_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }

static int32_t rand_coef(int big)
{
    uint32_t k = rnd() % 100;
    int32_t v;
    if (k < 55) return 0;
    if (k < 80) v = 1 + (int32_t)(rnd() % 2);
    else if (k < 92) v = 3 + (int32_t)(rnd() % 12);
    else if (k < 98 || !big) v = 15 + (int32_t)(rnd() % 200);
    else v = 15 + (int32_t)(rnd() % (0xFFFFF - 14));
    return (rnd() & 1) ? -v : v;
}

enum { NBLK = 6, BUFB = 1 << 20, CTXN = 128 };

static void round_trip(int txSz, int txType, int plane, int update, int q)
{
    static uint16_t cdf_ref[16384], cdf_enc[16384], cdf_dec[16384];
    static uint8_t buf_ref[BUFB], buf_asm[BUFB];
    static uint8_t ctx_ref[4][CTXN], ctx_enc[4][CTXN], ctx_dec[4][CTXN];
    static int32_t coef[NBLK][1024], dq[1024];
    static uint32_t eobs[NBLK];
    static acs_t a __attribute__((aligned(16)));
    uint64_t st_ref[7], st_enc[7], st_dec[7];
    struct { int x4, y4, maxx, maxy, bw, bh; } geo[NBLK];
    int adj = Adjusted_Tx_Size[txSz], w = 1 << Tx_Width_Log2[adj], h = 1 << Tx_Height_Log2[adj];
    int tw = 1 << Tx_Width_Log2[txSz], th = 1 << Tx_Height_Log2[txSz];

    init_coeff_cdfs(cdf_ref, q);
    memcpy(cdf_enc, cdf_ref, sizeof cdf_ref);
    memcpy(cdf_dec, cdf_ref, sizeof cdf_ref);
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < CTXN; k++) ctx_ref[i][k] = (uint8_t)(i & 1 ? rnd() % 3 : rnd() % 64 * (rnd() & 1));
    memcpy(ctx_enc, ctx_ref, sizeof ctx_ref);
    memcpy(ctx_dec, ctx_ref, sizeof ctx_ref);
    for (int b = 0; b < NBLK; b++) {
        memset(coef[b], 0, sizeof coef[b]);
        int mode = (int)(rnd() % 6);
        if (mode != 0) {
            int lim = mode == 1 ? 1 : mode == 2 ? 3 : w * h;
            const uint16_t *s = av1_coeffs_get_scan((uint32_t)txSz, (uint32_t)txType);
            int last = (int)(rnd() % (uint32_t)lim);
            for (int c = 0; c <= last; c++) coef[b][s[c]] = rand_coef(mode == 5);
            if (!coef[b][s[last]]) coef[b][s[last]] = (rnd() & 1) ? 1 : -2;
        }
        geo[b].x4 = (int)(rnd() % 32);
        geo[b].y4 = (int)(rnd() % 32);
        geo[b].maxx = geo[b].x4 + (int)(rnd() % (uint32_t)(tw / 4 + 2));
        geo[b].maxy = geo[b].y4 + (int)(rnd() % (uint32_t)(th / 4 + 2));
        int big = (int)(rnd() % 3);
        geo[b].bw = big ? tw * (1 << (rnd() % 2)) : tw;
        geo[b].bh = big ? th * (1 << (rnd() % 2)) : th;
    }
    /* reference encoder */
    av1_ec_enc_init(st_ref, buf_ref, BUFB);
    for (int b = 0; b < NBLK; b++) {
        ref_t r = {txSz, plane, txType, update, geo[b].x4, geo[b].y4, geo[b].maxx, geo[b].maxy, geo[b].bw, geo[b].bh,
                   ctx_ref[0], ctx_ref[1], ctx_ref[2], ctx_ref[3], cdf_ref};
        eobs[b] = (uint32_t)ref_encode(st_ref, &r, coef[b]);
    }
    uint64_t n_ref = 0, n_asm = 0;
    av1_ec_enc_finish(st_ref, &n_ref);
    /* assembly encoder */
    av1_ec_enc_init(st_enc, buf_asm, BUFB);
    for (int b = 0; b < NBLK; b++) {
        memset(&a, 0, sizeof a);
        a.tx_size = (uint32_t)txSz; a.plane = (uint32_t)plane; a.tx_type = (uint32_t)txType; a.update = (uint32_t)update;
        a.x4 = (uint32_t)geo[b].x4; a.y4 = (uint32_t)geo[b].y4; a.max_x4 = (uint32_t)geo[b].maxx; a.max_y4 = (uint32_t)geo[b].maxy;
        a.bs_w = (uint32_t)geo[b].bw; a.bs_h = (uint32_t)geo[b].bh;
        a.above_level = ctx_enc[0]; a.above_dc = ctx_enc[1]; a.left_level = ctx_enc[2]; a.left_dc = ctx_enc[3];
        a.quant = coef[b]; a.cdf = cdf_enc;
        int e = av1_coeffs_enc_all_zero(st_enc, &a);
        CHECK(e == 0 && a.all_zero == (eobs[b] == 0), "enc all_zero tx %d type %d", txSz, txType);
        if (!a.all_zero) {
            e = av1_coeffs_enc_body(st_enc, &a);
            CHECK(e == 0 && a.eob == eobs[b], "enc body tx %d type %d e %d eob %u/%u", txSz, txType, e, a.eob, eobs[b]);
        }
    }
    av1_ec_enc_finish(st_enc, &n_asm);
    CHECK(n_ref == n_asm && !memcmp(buf_ref, buf_asm, n_ref), "stream tx %d type %d plane %d upd %d", txSz, txType, plane, update);
    CHECK(!memcmp(cdf_ref, cdf_enc, sizeof cdf_ref), "enc cdf tx %d type %d", txSz, txType);
    CHECK(!memcmp(ctx_ref, ctx_enc, sizeof ctx_ref), "enc ctx tx %d type %d", txSz, txType);
    /* assembly decoder */
    av1_ec_dec_init(st_dec, buf_asm, n_asm);
    for (int b = 0; b < NBLK; b++) {
        memset(&a, 0, sizeof a);
        a.tx_size = (uint32_t)txSz; a.plane = (uint32_t)plane; a.tx_type = (uint32_t)txType; a.update = (uint32_t)update;
        a.x4 = (uint32_t)geo[b].x4; a.y4 = (uint32_t)geo[b].y4; a.max_x4 = (uint32_t)geo[b].maxx; a.max_y4 = (uint32_t)geo[b].maxy;
        a.bs_w = (uint32_t)geo[b].bw; a.bs_h = (uint32_t)geo[b].bh;
        a.above_level = ctx_dec[0]; a.above_dc = ctx_dec[1]; a.left_level = ctx_dec[2]; a.left_dc = ctx_dec[3];
        for (int i = 0; i < 1024; i++) dq[i] = 0x5A5A5A5A;
        a.quant = dq; a.cdf = cdf_dec;
        int e = av1_coeffs_dec_all_zero(st_dec, &a);
        CHECK(e == 0 && a.all_zero == (eobs[b] == 0), "dec all_zero tx %d type %d", txSz, txType);
        if (e || a.all_zero) continue;
        e = av1_coeffs_dec_body(st_dec, &a);
        CHECK(e == 0 && a.eob == eobs[b], "dec body tx %d type %d e %d eob %u/%u", txSz, txType, e, a.eob, eobs[b]);
        CHECK(!memcmp(dq, coef[b], (size_t)(w * h) * 4), "dec quant tx %d type %d plane %d blk %d", txSz, txType, plane, b);
    }
    CHECK(!memcmp(cdf_ref, cdf_dec, sizeof cdf_ref), "dec cdf tx %d type %d", txSz, txType);
    CHECK(!memcmp(ctx_ref, ctx_dec, sizeof ctx_ref), "dec ctx tx %d type %d", txSz, txType);
    if (!update) {
        static uint16_t init[16384];
        init_coeff_cdfs(init, q);
        CHECK(!memcmp(init, cdf_dec, sizeof init), "no-update cdf changed tx %d", txSz);
    }
}

static void test_errors(void)
{
    static acs_t a __attribute__((aligned(16)));
    static uint16_t cdf[16384];
    static uint8_t c4[4][CTXN];
    static int32_t qv[1024];
    static uint8_t buf[64];
    uint64_t st[6];
    memset(&a, 0, sizeof a);
    a.above_level = c4[0]; a.above_dc = c4[1]; a.left_level = c4[2]; a.left_dc = c4[3];
    a.quant = qv; a.cdf = cdf; a.bs_w = a.bs_h = 4; a.update = 1;
    init_coeff_cdfs(cdf, 0);
    av1_ec_enc_init(st, buf, sizeof buf);
    a.tx_size = 19;
    CHECK(av1_coeffs_enc_all_zero(st, &a) == 1, "txSz range");
    a.tx_size = 3; a.tx_type = 10; qv[0] = 1;
    CHECK(av1_coeffs_enc_body(st, &a) == 1, "V_DCT at 32x32 rejected");
    a.tx_type = 0; qv[0] = 0x100000;
    av1_ec_enc_init(st, buf, sizeof buf);
    CHECK(av1_coeffs_enc_body(st, &a) == 1, "value above Quant mask rejected");
    CHECK(av1_coeffs_dec_body(NULL, &a) == 1, "null coder");
}

int main(void)
{
    load_ctx_layout();
    load_defaults_layout();
    CHECK(off_br + 1050 == ctx_words, "coefficient CDFs end the context (%ld/%ld)", off_br, ctx_words);
    CHECK(av1_cdf_defaults[def_txb_skip + 2] == 0 && av1_cdf_defaults[def_txb_skip + 1] == 32768, "txb_skip default row");
    CHECK(((uintptr_t)av1_cdf_defaults & 15) == 0, "av1_cdf_defaults 16-aligned");
    test_scans();
    test_known_contexts();
    test_errors();
    int runs = 0;
    for (int t = 0; t < 19; t++) {
        static const int types[] = {0, 9, 3, 5, 10, 11, 12, 15};
        for (unsigned k = 0; k < sizeof types / sizeof types[0]; k++) {
            int ty = types[k];
            if (!av1_coeffs_get_scan((uint32_t)t, (uint32_t)ty)) continue;
            for (int plane = 0; plane < 3; plane += 1)
                for (int upd = 0; upd < 2; upd++) {
                    for (int rep = 0; rep < 3; rep++) round_trip(t, ty, plane, upd, (int)(rnd() % 4));
                    runs++;
                }
        }
    }
    printf("av1_coeffs_test: %d configurations, %d failures\n", runs, failures);
    return failures != 0;
}

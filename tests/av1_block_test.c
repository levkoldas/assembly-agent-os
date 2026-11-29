/* av1_block_test.c - host tests for lib/media/av1_block.asm.
 *
 * 1. CDF context lifecycle: av1_cdf_init_non_coeff / av1_cdf_init_coeff are
 *    compared field by field with the default tables parsed from the text
 *    of lib/media/av1_cdf_tables.inc (replication and COEFF_CDF_Q_CTXS
 *    slicing done here independently), every row is checked to end in
 *    32768 followed by a zero counter; load_cdfs / save_cdfs /
 *    frame_end_update_cdf semantics are checked on random contexts.
 * 2. Mode-info syntax: a C model (written from the spec syntax tables and
 *    the 8.3.2 CDF selection text) chooses pseudo-random but valid syntax
 *    values for whole tiles (intra frame and inter frame configurations),
 *    encodes them with av1_entropy's encoder, terminates the tile with the
 *    spec trailing bit, and av1_decode_sb_row (every superblock row of the
 *    tile in order) must reproduce every MI field,
 *    every block's mode-info variables (sampled at compute_prediction), the
 *    palette colour maps, cdef_idx, loop-restoration units, CurrentQIndex /
 *    DeltaLF and the final adapted tile CDFs bit for bit.
 * Cross-module entry points not linked here (mvpred, residual,
 * get_relative_dist) are test doubles defined below.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- layout exported by tests/av1_block_test_layout.asm ---- */
#define OFF(n) extern const uint32_t off_##n;
OFF(FrameIsIntra) OFF(MiRows) OFF(MiCols) OFF(MiRowStarts) OFF(MiColStarts)
OFF(TileCols) OFF(TileRows) OFF(context_update_tile_id)
OFF(disable_frame_end_update_cdf) OFF(disable_cdf_update) OFF(base_q_idx)
OFF(segmentation_enabled) OFF(segmentation_update_map)
OFF(segmentation_temporal_update) OFF(SegIdPreSkip) OFF(LastActiveSegId)
OFF(FeatureEnabled) OFF(FeatureData) OFF(delta_q_present) OFF(delta_q_res)
OFF(delta_lf_present) OFF(delta_lf_res) OFF(delta_lf_multi) OFF(CodedLossless)
OFF(LosslessArray) OFF(enable_cdef) OFF(cdef_bits) OFF(allow_intrabc)
OFF(allow_screen_content_tools) OFF(enable_filter_intra) OFF(TxMode)
OFF(NumPlanes) OFF(subsampling_x) OFF(subsampling_y) OFF(BitDepth)
OFF(FrameRestorationType) OFF(LoopRestorationSize) OFF(use_128x128_superblock)
OFF(reference_select) OFF(skip_mode_present) OFF(SkipModeFrame)
OFF(enable_dual_filter) OFF(interpolation_filter) OFF(is_motion_mode_switchable)
OFF(force_integer_mv) OFF(allow_high_precision_mv) OFF(allow_warped_motion)
OFF(enable_interintra_compound) OFF(enable_masked_compound) OFF(enable_jnt_comp)
OFF(enable_order_hint) OFF(OrderHintBits) OFF(OrderHint) OFF(OrderHints)
OFF(GmType) OFF(ref_frame_idx) OFF(slot) OFF(FrameWidth) OFF(FrameHeight)
OFF(UpscaledWidth) OFF(use_superres) OFF(SuperresDenom) OFF(PrevSegmentIds)
OFF(mi) OFF(mi_gen) OFF(mi_stamp) OFF(mi_stride) OFF(mi_rows_alloc)
OFF(AboveLevelContext) OFF(AboveDcContext) OFF(AboveSegPredContext)
OFF(LeftLevelContext) OFF(LeftDcContext) OFF(LeftSegPredContext) OFF(cdef_idx)
OFF(cdef_stride) OFF(lr) OFF(lr_stride) OFF(cdf_frame) OFF(cdf_tile)
OFF(cdf_saved) OFF(MiRow) OFF(MiCol) OFF(MiSize) OFF(YMode) OFF(UVMode)
OFF(AngleDeltaY) OFF(AngleDeltaUV) OFF(CflAlphaU) OFF(CflAlphaV)
OFF(use_filter_intra) OFF(filter_intra_mode) OFF(PaletteSizeY)
OFF(PaletteSizeUV) OFF(palette_colors_y) OFF(palette_colors_u)
OFF(palette_colors_v) OFF(skip) OFF(segment_id) OFF(is_inter) OFF(TxSize)
OFF(CurrentQIndex) OFF(DeltaLF) OFF(RefFrame) OFF(Mv) OFF(interp_filter)
OFF(motion_mode) OFF(compound_type) OFF(interintra) OFF(interintra_mode)
OFF(wedge_interintra) OFF(comp_group_idx) OFF(compound_idx) OFF(wedge_index)
OFF(wedge_sign) OFF(mask_type) OFF(NumMvFound) OFF(NewMvContext)
OFF(RefMvContext) OFF(ZeroMvContext) OFF(DrlCtxStack) OFF(RefStackMv)
OFF(GlobalMvs) OFF(NumSamples) OFF(ColorMapY) OFF(ColorMapUV) OFF(Lossless)
OFF(skip_mode) OFF(use_intrabc) OFF(RefMvIdx) OFF(HasChroma) OFF(MiRowStart)
OFF(MiColStart) OFF(MiRowEnd) OFF(MiColEnd) OFF(sbSize) OFF(RefSgrXqd)
OFF(RefLrWiener)
#define MIO(n) extern const uint32_t mi_##n;
MIO(size) MIO(y_mode) MIO(uv_mode) MIO(is_inter) MIO(skip) MIO(skip_mode)
MIO(segment_id) MIO(tx_size) MIO(inter_tx_size) MIO(pal_y) MIO(pal_uv)
MIO(ref0) MIO(ref1) MIO(filt0) MIO(filt1) MIO(comp_group_idx)
MIO(compound_idx) MIO(delta_lf) MIO(mv0) MIO(mv1)
extern const uint32_t av1ts_size, av1ts_cdf, av1ts_above;
extern const uint32_t av1d_size, cdf_ctx_bytes, cdf_end, fr_upscaled_width,
    fr_frame_height, fr_size, lru_size;
extern const uint32_t cdf_field_off[];
extern uint64_t t_call(void *ctx, void *fn, uint64_t a0, uint64_t a1,
                       uint64_t a2, uint32_t *edx_out);

/* ---- av1_block.asm ---- */
extern char av1_decode_sb_row[], av1_cdf_init_non_coeff[], av1_cdf_init_coeff[],
    av1_cdf_load[], av1_cdf_save[],
    av1_cdf_tile_start[];

/* ---- av1_entropy.asm ---- */
extern int av1_ec_enc_init(void *enc, uint8_t *buf, uint64_t cap);
extern int av1_ec_write_symbol(void *enc, uint16_t *cdf, uint32_t n,
                               uint32_t symbol, uint32_t update);
extern int av1_ec_write_bool(void *enc, uint32_t bit);
extern int av1_ec_enc_finish(void *enc, uint64_t *out_size);

/* CDF.* fields in layout order: default table, replication, symbol count,
 * coefficient flag (one COEFF_CDF_Q_CTXS slice). */
struct cdf_field { const char *table; int reps; int n; int coeff; };
static const struct cdf_field cdf_fields[] = {
    { "y_mode", 1, 13, 0 }, /* y_mode */
    { "uv_mode_cfl_not_allowed", 1, 13, 0 }, /* uv_mode_cfl_not_allowed */
    { "uv_mode_cfl_allowed", 1, 14, 0 }, /* uv_mode_cfl_allowed */
    { "angle_delta", 1, 7, 0 }, /* angle_delta */
    { "intrabc", 1, 2, 0 }, /* intrabc */
    { "partition_w8", 1, 4, 0 }, /* partition_w8 */
    { "partition_w16", 1, 10, 0 }, /* partition_w16 */
    { "partition_w32", 1, 10, 0 }, /* partition_w32 */
    { "partition_w64", 1, 10, 0 }, /* partition_w64 */
    { "partition_w128", 1, 8, 0 }, /* partition_w128 */
    { "segment_id", 1, 8, 0 }, /* segment_id */
    { "segment_id_predicted", 1, 2, 0 }, /* segment_id_predicted */
    { "tx_8x8", 1, 2, 0 }, /* tx_8x8 */
    { "tx_16x16", 1, 3, 0 }, /* tx_16x16 */
    { "tx_32x32", 1, 3, 0 }, /* tx_32x32 */
    { "tx_64x64", 1, 3, 0 }, /* tx_64x64 */
    { "txfm_split", 1, 2, 0 }, /* txfm_split */
    { "filter_intra_mode", 1, 5, 0 }, /* filter_intra_mode */
    { "filter_intra", 1, 2, 0 }, /* filter_intra */
    { "interp_filter", 1, 3, 0 }, /* interp_filter */
    { "motion_mode", 1, 3, 0 }, /* motion_mode */
    { "new_mv", 1, 2, 0 }, /* new_mv */
    { "zero_mv", 1, 2, 0 }, /* zero_mv */
    { "ref_mv", 1, 2, 0 }, /* ref_mv */
    { "compound_mode", 1, 8, 0 }, /* compound_mode */
    { "drl_mode", 1, 2, 0 }, /* drl_mode */
    { "is_inter", 1, 2, 0 }, /* is_inter */
    { "comp_mode", 1, 2, 0 }, /* comp_mode */
    { "skip_mode", 1, 2, 0 }, /* skip_mode */
    { "skip", 1, 2, 0 }, /* skip */
    { "comp_ref", 1, 2, 0 }, /* comp_ref */
    { "comp_bwd_ref", 1, 2, 0 }, /* comp_bwd_ref */
    { "single_ref", 1, 2, 0 }, /* single_ref */
    { "mv_joint", 2, 4, 0 }, /* mv_joint */
    { "mv_class", 2, 11, 0 }, /* mv_class */
    { "mv_class0_bit", 4, 2, 0 }, /* mv_class0_bit */
    { "mv_fr", 2, 4, 0 }, /* mv_fr */
    { "mv_class0_fr", 2, 4, 0 }, /* mv_class0_fr */
    { "mv_class0_hp", 4, 2, 0 }, /* mv_class0_hp */
    { "mv_sign", 4, 2, 0 }, /* mv_sign */
    { "mv_bit", 4, 2, 0 }, /* mv_bit */
    { "mv_hp", 4, 2, 0 }, /* mv_hp */
    { "palette_y_mode", 1, 2, 0 }, /* palette_y_mode */
    { "palette_uv_mode", 1, 2, 0 }, /* palette_uv_mode */
    { "palette_y_size", 1, 7, 0 }, /* palette_y_size */
    { "palette_uv_size", 1, 7, 0 }, /* palette_uv_size */
    { "palette_size_2_y_color", 1, 2, 0 }, /* palette_size2_y_color */
    { "palette_size_3_y_color", 1, 3, 0 }, /* palette_size3_y_color */
    { "palette_size_4_y_color", 1, 4, 0 }, /* palette_size4_y_color */
    { "palette_size_5_y_color", 1, 5, 0 }, /* palette_size5_y_color */
    { "palette_size_6_y_color", 1, 6, 0 }, /* palette_size6_y_color */
    { "palette_size_7_y_color", 1, 7, 0 }, /* palette_size7_y_color */
    { "palette_size_8_y_color", 1, 8, 0 }, /* palette_size8_y_color */
    { "palette_size_2_uv_color", 1, 2, 0 }, /* palette_size2_uv_color */
    { "palette_size_3_uv_color", 1, 3, 0 }, /* palette_size3_uv_color */
    { "palette_size_4_uv_color", 1, 4, 0 }, /* palette_size4_uv_color */
    { "palette_size_5_uv_color", 1, 5, 0 }, /* palette_size5_uv_color */
    { "palette_size_6_uv_color", 1, 6, 0 }, /* palette_size6_uv_color */
    { "palette_size_7_uv_color", 1, 7, 0 }, /* palette_size7_uv_color */
    { "palette_size_8_uv_color", 1, 8, 0 }, /* palette_size8_uv_color */
    { "delta_q", 1, 4, 0 }, /* delta_q */
    { "delta_lf", 1, 4, 0 }, /* delta_lf */
    { "delta_lf", 4, 4, 0 }, /* delta_lf_multi */
    { "intra_tx_type_set1", 1, 7, 0 }, /* intra_tx_type_set1 */
    { "intra_tx_type_set2", 1, 5, 0 }, /* intra_tx_type_set2 */
    { "inter_tx_type_set1", 1, 16, 0 }, /* inter_tx_type_set1 */
    { "inter_tx_type_set2", 1, 12, 0 }, /* inter_tx_type_set2 */
    { "inter_tx_type_set3", 1, 2, 0 }, /* inter_tx_type_set3 */
    { "compound_idx", 1, 2, 0 }, /* compound_idx */
    { "comp_group_idx", 1, 2, 0 }, /* comp_group_idx */
    { "compound_type", 1, 2, 0 }, /* compound_type */
    { "inter_intra", 1, 2, 0 }, /* inter_intra */
    { "inter_intra_mode", 1, 4, 0 }, /* inter_intra_mode */
    { "wedge_index", 1, 16, 0 }, /* wedge_index */
    { "wedge_inter_intra", 1, 2, 0 }, /* wedge_inter_intra */
    { "use_obmc", 1, 2, 0 }, /* use_obmc */
    { "comp_ref_type", 1, 2, 0 }, /* comp_ref_type */
    { "uni_comp_ref", 1, 2, 0 }, /* uni_comp_ref */
    { "cfl_sign", 1, 8, 0 }, /* cfl_sign */
    { "cfl_alpha", 1, 16, 0 }, /* cfl_alpha */
    { "use_wiener", 1, 2, 0 }, /* use_wiener */
    { "use_sgrproj", 1, 2, 0 }, /* use_sgrproj */
    { "restoration_type", 1, 3, 0 }, /* restoration_type */
    { "txb_skip", 1, 2, 1 }, /* txb_skip */
    { "eob_pt_16", 1, 5, 1 }, /* eob_pt_16 */
    { "eob_pt_32", 1, 6, 1 }, /* eob_pt_32 */
    { "eob_pt_64", 1, 7, 1 }, /* eob_pt_64 */
    { "eob_pt_128", 1, 8, 1 }, /* eob_pt_128 */
    { "eob_pt_256", 1, 9, 1 }, /* eob_pt_256 */
    { "eob_pt_512", 1, 10, 1 }, /* eob_pt_512 */
    { "eob_pt_1024", 1, 11, 1 }, /* eob_pt_1024 */
    { "eob_extra", 1, 2, 1 }, /* eob_extra */
    { "dc_sign", 1, 2, 1 }, /* dc_sign */
    { "coeff_base_eob", 1, 3, 1 }, /* coeff_base_eob */
    { "coeff_base", 1, 4, 1 }, /* coeff_base */
    { "coeff_br", 1, 4, 1 }, /* coeff_br */
};
#define CDF_FIELDS 96
enum {CF_y_mode, CF_uv_mode_cfl_not_allowed, CF_uv_mode_cfl_allowed, CF_angle_delta, CF_intrabc, CF_partition_w8, CF_partition_w16, CF_partition_w32, CF_partition_w64, CF_partition_w128, CF_segment_id, CF_segment_id_predicted, CF_tx_8x8, CF_tx_16x16, CF_tx_32x32, CF_tx_64x64, CF_txfm_split, CF_filter_intra_mode, CF_filter_intra, CF_interp_filter, CF_motion_mode, CF_new_mv, CF_zero_mv, CF_ref_mv, CF_compound_mode, CF_drl_mode, CF_is_inter, CF_comp_mode, CF_skip_mode, CF_skip, CF_comp_ref, CF_comp_bwd_ref, CF_single_ref, CF_mv_joint, CF_mv_class, CF_mv_class0_bit, CF_mv_fr, CF_mv_class0_fr, CF_mv_class0_hp, CF_mv_sign, CF_mv_bit, CF_mv_hp, CF_palette_y_mode, CF_palette_uv_mode, CF_palette_y_size, CF_palette_uv_size, CF_palette_size2_y_color, CF_palette_size3_y_color, CF_palette_size4_y_color, CF_palette_size5_y_color, CF_palette_size6_y_color, CF_palette_size7_y_color, CF_palette_size8_y_color, CF_palette_size2_uv_color, CF_palette_size3_uv_color, CF_palette_size4_uv_color, CF_palette_size5_uv_color, CF_palette_size6_uv_color, CF_palette_size7_uv_color, CF_palette_size8_uv_color, CF_delta_q, CF_delta_lf, CF_delta_lf_multi, CF_intra_tx_type_set1, CF_intra_tx_type_set2, CF_inter_tx_type_set1, CF_inter_tx_type_set2, CF_inter_tx_type_set3, CF_compound_idx, CF_comp_group_idx, CF_compound_type, CF_inter_intra, CF_inter_intra_mode, CF_wedge_index, CF_wedge_inter_intra, CF_use_obmc, CF_comp_ref_type, CF_uni_comp_ref, CF_cfl_sign, CF_cfl_alpha, CF_use_wiener, CF_use_sgrproj, CF_restoration_type, CF_txb_skip, CF_eob_pt_16, CF_eob_pt_32, CF_eob_pt_64, CF_eob_pt_128, CF_eob_pt_256, CF_eob_pt_512, CF_eob_pt_1024, CF_eob_extra, CF_dc_sign, CF_coeff_base_eob, CF_coeff_base, CF_coeff_br};

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; \
    fprintf(stderr, "av1_block_test:%d: ", __LINE__); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

/* ---------------------------------------------------------------- defaults */
#define MAX_TABLES 128
static struct { char name[64]; uint16_t *v; int count; } dt[MAX_TABLES];
static int ndt;

static void parse_defaults(void)
{
    FILE *f = fopen("lib/media/av1_cdf_tables.inc", "r");
    char line[4096];
    int cur = -1;
    if (!f) { fprintf(stderr, "cannot open av1_cdf_tables.inc\n"); exit(1); }
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "av1_cdf_", 8)) {
            char *colon = strchr(line, ':');
            if (!colon) continue;
            *colon = 0;
            cur = ndt++;
            snprintf(dt[cur].name, sizeof dt[cur].name, "%.63s", line + 8);
            dt[cur].v = malloc(sizeof(uint16_t) * 40000);
            dt[cur].count = 0;
        } else if (cur >= 0 && strstr(line, "    dw ") == line) {
            char *p = line + 7;
            while (*p) {
                char *e;
                long x = strtol(p, &e, 10);
                if (e == p) break;
                dt[cur].v[dt[cur].count++] = (uint16_t)x;
                p = e;
                while (*p == ',' || *p == ' ') p++;
                if (*p == '\n') break;
            }
        } else if (!strncmp(line, "assert", 6)) {
            cur = -1;
        }
    }
    fclose(f);
}

static const uint16_t *deftab(const char *name, int *count)
{
    for (int i = 0; i < ndt; i++)
        if (!strcmp(dt[i].name, name)) { *count = dt[i].count; return dt[i].v; }
    fprintf(stderr, "missing default table %s\n", name);
    exit(1);
}

/* Field size in words (next field offset - this offset). */
static int field_words(int f)
{
    uint32_t end = (f + 1 < CDF_FIELDS) ? cdf_field_off[f + 1] : cdf_end;
    return (int)(end - cdf_field_off[f]) / 2;
}

/* Independent init_non_coeff_cdfs + init_coeff_cdfs into ctx (words). */
static void ref_init_ctx(uint16_t *ctx, int qidx)
{
    int idx = qidx <= 20 ? 0 : qidx <= 60 ? 1 : qidx <= 120 ? 2 : 3;
    memset(ctx, 0, cdf_ctx_bytes);
    for (int f = 0; f < CDF_FIELDS; f++) {
        int cnt;
        const uint16_t *d = deftab(cdf_fields[f].table, &cnt);
        uint16_t *dst = ctx + cdf_field_off[f] / 2;
        if (cdf_fields[f].coeff) {
            int slice = cnt / 4;
            memcpy(dst, d + idx * slice, slice * 2);
        } else {
            for (int r = 0; r < cdf_fields[f].reps; r++)
                memcpy(dst + r * cnt, d, cnt * 2);
        }
    }
}

/* ---------------------------------------------------------------- context */
static uint8_t *g;                       /* AV1D context */
#define P32(n) (*(int32_t *)(g + off_##n))
#define A32(n, i) (((int32_t *)(g + off_##n))[i])
#define P16A(n, i) (((int16_t *)(g + off_##n))[i])
#define PU16A(n, i) (((uint16_t *)(g + off_##n))[i])
#define P8A(n, i) (((uint8_t *)(g + off_##n))[i])
#define PPTR(n) (*(void **)(g + off_##n))
#define PPTRA(n, i) (((void **)(g + off_##n))[i])

static void *xalloc(size_t n)
{
    void *p = aligned_alloc(64, (n + 63) & ~(size_t)63);
    if (!p) { fprintf(stderr, "oom\n"); exit(1); }
    memset(p, 0, (n + 63) & ~(size_t)63);
    return p;
}

static uint16_t *cdf_frame, *cdf_tile, *cdf_saved;

static uint64_t call0(void *fn) { return t_call(g, fn, 0, 0, 0, NULL); }
static uint64_t call1(void *fn, uint64_t a) { return t_call(g, fn, a, 0, 0, NULL); }

static uint32_t rng_state;
static uint32_t rnd(void)
{
    rng_state = rng_state * 1664525u + 1013904223u;
    return rng_state >> 8;
}
static int rndn(int n) { return (int)(rnd() % (uint32_t)n); }

/* ------------------------------------------------- 1. CDF lifecycle tests */
static void test_cdf_lifecycle(void)
{
    uint16_t *ref = xalloc(cdf_ctx_bytes);
    uint16_t *tmp = xalloc(cdf_ctx_bytes);
    static const int qs[] = { 0, 20, 21, 60, 61, 120, 121, 255 };
    /* layout covers the defaults exactly: field size == count * reps */
    for (int f = 0; f < CDF_FIELDS; f++) {
        int cnt;
        deftab(cdf_fields[f].table, &cnt);
        int want = cdf_fields[f].coeff ? cnt / 4 : cnt * cdf_fields[f].reps;
        CHECK(field_words(f) == want, "field %d (%s) has %d words, want %d",
              f, cdf_fields[f].table, field_words(f), want);
    }
    for (unsigned q = 0; q < sizeof qs / sizeof qs[0]; q++) {
        memset(cdf_frame, 0xA5, cdf_ctx_bytes);
        P32(base_q_idx) = qs[q];
        call0(av1_cdf_init_non_coeff);
        call0(av1_cdf_init_coeff);
        ref_init_ctx(ref, qs[q]);
        for (int f = 0; f < CDF_FIELDS; f++) {
            int w = field_words(f), n1 = cdf_fields[f].n + 1;
            const uint16_t *a = cdf_frame + cdf_field_off[f] / 2;
            const uint16_t *b = ref + cdf_field_off[f] / 2;
            CHECK(!memcmp(a, b, w * 2), "q=%d field %s differs", qs[q],
                  cdf_fields[f].table);
            CHECK(w % n1 == 0, "field %s rows", cdf_fields[f].table);
            for (int r = 0; r < w / n1; r++) {
                CHECK(a[r * n1 + n1 - 2] == 32768 && a[r * n1 + n1 - 1] == 0,
                      "q=%d field %s row %d does not end 32768,0", qs[q],
                      cdf_fields[f].table, r);
                for (int i = 0; i + 2 < n1; i++)
                    CHECK(a[r * n1 + i] <= a[r * n1 + i + 1],
                          "field %s row %d not monotone", cdf_fields[f].table, r);
            }
        }
    }
    /* save_cdfs after frame_end_update_cdf: dst = saved, exactly (values
       and counters); with the update disabled: dst = frame */
    for (uint32_t i = 0; i < cdf_ctx_bytes / 2; i++) cdf_saved[i] = (uint16_t)rnd();
    for (uint32_t i = 0; i < cdf_ctx_bytes / 2; i++) cdf_frame[i] = (uint16_t)rnd();
    P32(disable_frame_end_update_cdf) = 0;
    memset(tmp, 0, cdf_ctx_bytes);
    call1(av1_cdf_save, (uint64_t)(uintptr_t)tmp);
    CHECK(!memcmp(tmp, cdf_saved, cdf_end), "frame_end_update save copy");
    P32(disable_frame_end_update_cdf) = 1;
    memset(tmp, 0, cdf_ctx_bytes);
    call1(av1_cdf_save, (uint64_t)(uintptr_t)tmp);
    CHECK(!memcmp(tmp, cdf_frame, cdf_end), "save_cdfs copy");
    P32(disable_frame_end_update_cdf) = 0;
    /* load_cdfs: frame = src with every row's counter zeroed */
    for (uint32_t i = 0; i < cdf_ctx_bytes / 2; i++) tmp[i] = (uint16_t)rnd();
    call1(av1_cdf_load, (uint64_t)(uintptr_t)tmp);
    for (int f = 0; f < CDF_FIELDS; f++) {
        int w = field_words(f), n1 = cdf_fields[f].n + 1;
        const uint16_t *a = cdf_frame + cdf_field_off[f] / 2;
        const uint16_t *b = tmp + cdf_field_off[f] / 2;
        for (int i = 0; i < w; i++) {
            uint16_t want = (i % n1 == n1 - 1) ? 0 : b[i];
            CHECK(a[i] == want, "load_cdfs field %s word %d: %u want %u",
                  cdf_fields[f].table, i, a[i], want);
            if (a[i] != want) break;
        }
    }
    /* init_symbol CDF part: tile = frame */
    memset(cdf_tile, 0, cdf_ctx_bytes);
    call0(av1_cdf_tile_start);
    CHECK(!memcmp(cdf_tile, cdf_frame, cdf_end), "tile start copy");
    free(ref);
    free(tmp);
}

/* ------------------------------------------------ spec tables (9.3 etc.) */
static const uint8_t MiWL2[22] = {0,0,1,1,1,2,2,2,3,3,3,4,4,4,5,5,0,2,1,3,2,4};
static const uint8_t MiHL2[22] = {0,1,0,1,2,1,2,3,2,3,4,3,4,5,4,5,2,0,3,1,4,2};
static const uint8_t N4W[22] = {1,1,2,2,2,4,4,4,8,8,8,16,16,16,32,32,1,4,2,8,4,16};
static const uint8_t N4H[22] = {1,2,1,2,4,2,4,8,4,8,16,8,16,32,16,32,4,1,8,2,16,4};
static const uint8_t SizeGroup[22] = {0,0,0,1,1,1,2,2,2,3,3,3,3,3,3,3,0,0,1,1,2,2};
static const uint8_t MaxTxRect[22] = {0,5,6,1,7,8,2,9,10,3,11,12,4,4,4,4,13,14,15,16,17,18};
static const uint8_t MaxTxDepth[22] = {0,1,1,1,2,2,2,3,3,3,4,4,4,4,4,4,2,2,3,3,4,4};
static const uint8_t SplitTx[19] = {0,0,1,2,3,0,0,1,1,2,2,3,3,5,6,7,8,9,10};
static const uint8_t TxW[19] = {4,8,16,32,64,4,8,8,16,16,32,32,64,4,16,8,32,16,64};
static const uint8_t TxH[19] = {4,8,16,32,64,8,4,16,8,32,16,64,32,16,4,32,8,64,16};
static const uint8_t TxSqrUp[19] = {0,1,2,3,4,1,1,2,2,3,3,4,4,2,2,3,3,4,4};
static const uint8_t WedgeBits[22] = {0,0,0,4,4,4,4,4,4,4,0,0,0,0,0,0,0,0,4,4,0,0};
static const uint8_t IntraModeCtx[13] = {0,1,2,3,4,4,4,4,3,0,1,2,0};
static const int8_t PalColorCtx[9] = {-1,-1,0,-1,-1,4,3,2,1};
static const uint8_t PalHashMul[3] = {1,2,2};
static const uint8_t CompModeCtxMap[3][5] = {{0,1,1,1,1},{1,2,3,4,4},{4,4,5,6,7}};
static const uint8_t SgrRadius[16][2] = {{2,1},{2,1},{2,1},{2,1},{2,1},{2,1},{2,1},
    {2,1},{2,1},{2,1},{0,1},{0,1},{0,1},{0,1},{2,0},{2,0}};
static const int WienerMin[3] = {-5,-23,-17}, WienerMax[3] = {10,8,46},
    WienerK[3] = {1,2,3}, WienerMid[3] = {3,-7,15};
static const int SgrMin[2] = {-96,-32}, SgrMax[2] = {31,95}, SgrMid[2] = {-32,31};
/* Partition_Subsize[10][22] */
static const uint8_t PartSub[10][22] = {
 {0,22,22,3,22,22,6,22,22,9,22,22,12,22,22,15,22,22,22,22,22,22},
 {22,22,22,2,22,22,5,22,22,8,22,22,11,22,22,14,22,22,22,22,22,22},
 {22,22,22,1,22,22,4,22,22,7,22,22,10,22,22,13,22,22,22,22,22,22},
 {22,22,22,0,22,22,3,22,22,6,22,22,9,22,22,12,22,22,22,22,22,22},
 {22,22,22,2,22,22,5,22,22,8,22,22,11,22,22,14,22,22,22,22,22,22},
 {22,22,22,2,22,22,5,22,22,8,22,22,11,22,22,14,22,22,22,22,22,22},
 {22,22,22,1,22,22,4,22,22,7,22,22,10,22,22,13,22,22,22,22,22,22},
 {22,22,22,1,22,22,4,22,22,7,22,22,10,22,22,13,22,22,22,22,22,22},
 {22,22,22,22,22,22,17,22,22,19,22,22,21,22,22,22,22,22,22,22,22,22},
 {22,22,22,22,22,22,16,22,22,18,22,22,20,22,22,22,22,22,22,22,22,22}};
/* Subsampled_Size[22][2][2] */
static const uint8_t SubSz[22][2][2] = {
 {{0,0},{0,0}},{{1,0},{22,0}},{{2,22},{0,0}},{{3,2},{1,0}},{{4,3},{22,1}},
 {{5,22},{3,2}},{{6,5},{4,3}},{{7,6},{22,4}},{{8,22},{6,5}},{{9,8},{7,6}},
 {{10,9},{22,7}},{{11,22},{9,8}},{{12,11},{10,9}},{{13,12},{22,10}},
 {{14,22},{12,11}},{{15,14},{13,12}},{{16,1},{22,1}},{{17,22},{2,2}},
 {{18,4},{22,16}},{{19,22},{5,17}},{{20,7},{22,18}},{{21,22},{8,19}}};

enum { NONE_ = -1, INTRA = 0, LAST = 1, LAST2, LAST3, GOLDEN, BWDREF, ALTREF2, ALTREF };
enum { NEARESTMV = 14, NEARMV, GLOBALMV, NEWMV, NEAREST_NEARESTMV, NEAR_NEARMV,
       NEAREST_NEWMV, NEW_NEARESTMV, NEAR_NEWMV, NEW_NEARMV, GLOBAL_GLOBALMV,
       NEW_NEWMV };

/* ------------------------------------------------------------ the model */
typedef struct {
    int8_t size, ymode, uvmode, is_inter, skip, skip_mode, seg, tx, itx, paly,
        paluv, ref0, ref1, filt0, filt1, cgi, cidx, dlf[4];
    int16_t mv[2][2];
    uint16_t pal[2][8];
} MMI;
#define MMAX 128
static MMI M[MMAX][MMAX];
static uint8_t Mw[MMAX][MMAX];          /* positions written by the model */

/* frame parameters (written into the AV1D context by setup_frame) */
static struct {
    int intra, mi_rows, mi_cols, seg_en, seg_upd, seg_temporal, seg_preskip,
        last_seg, feat_en[8][8], feat[8][8], dq_present, dq_res, dlf_present,
        dlf_res, dlf_multi, coded_lossless, lossless[8], cdef_en, cdef_bits,
        intrabc, sct, filter_intra, tx_mode, planes, bitdepth, frt[3], lrs[3],
        ref_select, skip_mode_present, skip_mode_frame[2], dual, interp,
        mm_switchable, force_int, hp, warped, interintra, masked, jnt,
        order_hint, order_hints[8], gm[8], base_q, superres, denom,
        frame_w, frame_h, up_w;
} fp;
static uint8_t prev_seg[MMAX * 2][MMAX * 2];
static int use_prev_seg;

/* model tile / block state */
static int MRS, MRE, MCS, MCE;          /* tile bounds */
static int CurQ, DLF[4], ReadDeltas, RefSgr[3][2], RefWien[3][2][3];
static int8_t mcdef[16][16];
static uint8_t aSegPred[MMAX], lSegPred[MMAX];
static uint8_t aLevel[3][MMAX], aDc[3][MMAX], lLevel[3][MMAX], lDc[3][MMAX];
typedef struct { uint8_t type, sgr_set; int8_t wiener[6]; int16_t xqd[2]; } MLRU;
static MLRU mlr[3][64][64];

typedef struct {
    int MiRow, MiCol, MiSize, bw4, bh4, HasChroma, AvailU, AvailL;
    int segment_id, skip, skip_mode, is_inter, use_intrabc, Lossless, YMode,
        UVMode, AngleDeltaY, AngleDeltaUV, use_filter_intra, filter_intra_mode,
        CflAlphaU, CflAlphaV, PaletteSizeY, PaletteSizeUV;
    uint16_t pal_y[8], pal_u[8], pal_v[8];
    int RefFrame[2], Mv[2][2], PredMv[2][2], interp_filter[2], motion_mode,
        interintra, interintra_mode, wedge_interintra, wedge_index, wedge_sign,
        mask_type, compound_type, comp_group_idx, compound_idx, TxSize,
        RefMvIdx, MvCtx;
    /* mvpred stand-in outputs */
    int NumMvFound, NewMvContext, RefMvContext, ZeroMvContext, DrlCtx[8],
        RefStackMv[8][2][2], GlobalMvs[2][2], NumSamples, overlappable;
} MB;
static MB b;
static uint8_t mColorMapY[64][64], mColorMapUV[64][64];
static int mColorOrder[8], mColorHash;
static uint16_t mPalCache[16];

/* block snapshot taken at compute_prediction (decoder) / same point (model) */
typedef struct {
    int MiRow, MiCol, MiSize, YMode, UVMode, AngleDeltaY, AngleDeltaUV,
        CflAlphaU, CflAlphaV, use_filter_intra, filter_intra_mode, PaletteSizeY,
        PaletteSizeUV, skip, segment_id, is_inter, TxSize, CurrentQIndex,
        DeltaLF[4], RefFrame[2], Mv[2][2], interp_filter[2], motion_mode,
        compound_type, interintra, interintra_mode, wedge_interintra,
        comp_group_idx, compound_idx, wedge_index, wedge_sign, mask_type,
        Lossless, skip_mode, use_intrabc, RefMvIdx;
    uint16_t pal_y[8], pal_u[8], pal_v[8];
    uint8_t cmy[64][64], cmuv[64][64];
} SNAP;
#define MAXSNAP 4096
static SNAP dsnap[MAXSNAP], msnap[MAXSNAP];
/* coverage over all decoded blocks */
enum { COV_INTRABC, COV_PAL_Y, COV_PAL_UV, COV_CFL, COV_FILTER, COV_ANGLE,
       COV_INTER, COV_COMPOUND, COV_SKIP_MODE, COV_INTERINTRA, COV_OBMC,
       COV_WARP, COV_WEDGE, COV_DIFFWTD, COV_DISTANCE, COV_NEWMV, COV_DUALF,
       COV_LOSSLESS, COV_INTRA_IN_INTER, COV_N };
static int cov[COV_N];
static const char *cov_name[COV_N] = { "intrabc", "palette y", "palette uv",
    "cfl", "filter intra", "angle delta", "inter", "compound", "skip_mode",
    "interintra", "obmc", "localwarp", "wedge", "diffwtd", "distance",
    "newmv", "dual filter", "lossless", "intra in inter frame" };
static int ndsnap, nmsnap, nresidual, mv_calls_d, mv_calls_m;

/* ---------------------------------------------------- encoder plumbing */
static uint8_t enc[64];
static uint8_t ebuf[1 << 20];
static uint16_t *ecdf;                  /* encoder copy of the tile CDFs */
static uint16_t ekf[5 * 5 * 14];        /* TileIntraFrameYModeCdf */

static void wsym(uint16_t *cdf, int n, int s)
{
    if (s < 0 || s >= n) { fprintf(stderr, "model symbol %d/%d\n", s, n); exit(1); }
    if (av1_ec_write_symbol(enc, cdf, (uint32_t)n, (uint32_t)s, 1)) {
        fprintf(stderr, "encoder error\n");
        exit(1);
    }
}
static uint16_t *cdfrow(int field, int row, int n)
{
    return ecdf + cdf_field_off[field] / 2 + row * (n + 1);
}
#define W(field, row, n, s) wsym(cdfrow(CF_##field, (row), (n)), (n), (s))
static void wlit(int n, int v)
{
    for (int i = n - 1; i >= 0; i--) av1_ec_write_bool(enc, (uint32_t)((v >> i) & 1));
}
static int floorlog2(int x) { int s = 0; while (x > 1) { x >>= 1; s++; } return s; }
static void wns(int n, int v)
{
    int w = floorlog2(n) + 1, m = (1 << w) - n;
    if (v < m) { wlit(w - 1, v); return; }
    wlit(w - 1, (v + m) >> 1);
    wlit(1, (v + m) & 1);
}
static int clip3(int lo, int hi, int x) { return x < lo ? lo : x > hi ? hi : x; }
static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }
static int iabs(int a) { return a < 0 ? -a : a; }

static int is_inside(int r, int c)
{
    return c >= MCS && c < MCE && r >= MRS && r < MRE;
}
static int seg_active(int feature)
{
    return fp.seg_en && fp.feat_en[b.segment_id][feature];
}

/* ---------------------------------------------- mvpred / prediction doubles */
static void gen_mvstack(int call, int r, int c0, int isCompound, MB *o)
{
    uint32_t h = (uint32_t)call * 2654435761u + (uint32_t)(r * 977 + c0 * 131) +
                 12345u + (uint32_t)isCompound;
#define HN(n) ((int)((h = h * 1103515245u + 12345u) >> 16) % (n))
    o->NumMvFound = HN(5);
    o->NewMvContext = HN(6);
    o->RefMvContext = HN(6);
    o->ZeroMvContext = HN(2);
    for (int i = 0; i < 8; i++) o->DrlCtx[i] = HN(3);
    for (int i = 0; i < 8; i++)
        for (int l = 0; l < 2; l++)
            for (int c = 0; c < 2; c++)
                o->RefStackMv[i][l][c] = (HN(2) ? 0 : (HN(512) - 256) * 2);
    for (int l = 0; l < 2; l++)
        for (int c = 0; c < 2; c++) o->GlobalMvs[l][c] = (HN(256) - 128) * 8;
    o->NumSamples = HN(3);
    o->overlappable = HN(4) != 0;
#undef HN
}
static MB dstub;            /* decoder-side stand-in outputs */

void av1_find_mv_stack(int isCompound)
{
    gen_mvstack(mv_calls_d++, P32(MiRow), P32(MiCol), isCompound, &dstub);
    P32(NumMvFound) = dstub.NumMvFound;
    P32(NewMvContext) = dstub.NewMvContext;
    P32(RefMvContext) = dstub.RefMvContext;
    P32(ZeroMvContext) = dstub.ZeroMvContext;
    for (int i = 0; i < 8; i++) A32(DrlCtxStack, i) = dstub.DrlCtx[i];
    for (int i = 0; i < 8; i++)
        for (int l = 0; l < 2; l++)
            for (int c = 0; c < 2; c++)
                P16A(RefStackMv, (i * 2 + l) * 2 + c) = (int16_t)dstub.RefStackMv[i][l][c];
    for (int l = 0; l < 2; l++)
        for (int c = 0; c < 2; c++) P16A(GlobalMvs, l * 2 + c) = (int16_t)dstub.GlobalMvs[l][c];
}
int av1_has_overlappable_candidates(void) { return dstub.overlappable; }
void av1_find_warp_samples(void) { P32(NumSamples) = dstub.NumSamples; }

/* get_relative_dist (5.9.3) */
static int rel_dist(int a, int b2)
{
    if (!fp.order_hint) return 0;
    int bits = 7, diff = a - b2, m = 1 << (bits - 1);
    diff = (diff & (m - 1)) - (diff & m);
    return diff;
}
int av1_get_relative_dist(int a, int b2) { return rel_dist(a, b2); }

static void snap_from_ctx(SNAP *s)
{
    s->MiRow = P32(MiRow); s->MiCol = P32(MiCol); s->MiSize = P32(MiSize);
    s->YMode = P32(YMode); s->UVMode = P32(UVMode);
    s->AngleDeltaY = P32(AngleDeltaY); s->AngleDeltaUV = P32(AngleDeltaUV);
    s->CflAlphaU = P32(CflAlphaU); s->CflAlphaV = P32(CflAlphaV);
    s->use_filter_intra = P32(use_filter_intra);
    s->filter_intra_mode = P32(filter_intra_mode);
    s->PaletteSizeY = P32(PaletteSizeY); s->PaletteSizeUV = P32(PaletteSizeUV);
    s->skip = P32(skip); s->segment_id = P32(segment_id);
    s->is_inter = P32(is_inter); s->TxSize = P32(TxSize);
    s->CurrentQIndex = P32(CurrentQIndex);
    for (int i = 0; i < 4; i++) s->DeltaLF[i] = A32(DeltaLF, i);
    s->RefFrame[0] = A32(RefFrame, 0); s->RefFrame[1] = A32(RefFrame, 1);
    for (int i = 0; i < 4; i++) s->Mv[i / 2][i % 2] = P16A(Mv, i);
    s->interp_filter[0] = A32(interp_filter, 0);
    s->interp_filter[1] = A32(interp_filter, 1);
    s->motion_mode = P32(motion_mode); s->compound_type = P32(compound_type);
    s->interintra = P32(interintra); s->interintra_mode = P32(interintra_mode);
    s->wedge_interintra = P32(wedge_interintra);
    s->comp_group_idx = P32(comp_group_idx); s->compound_idx = P32(compound_idx);
    s->wedge_index = P32(wedge_index); s->wedge_sign = P32(wedge_sign);
    s->mask_type = P32(mask_type); s->Lossless = P32(Lossless);
    s->skip_mode = P32(skip_mode); s->use_intrabc = P32(use_intrabc);
    s->RefMvIdx = P32(RefMvIdx);
    for (int i = 0; i < 8; i++) {
        s->pal_y[i] = PU16A(palette_colors_y, i);
        s->pal_u[i] = PU16A(palette_colors_u, i);
        s->pal_v[i] = PU16A(palette_colors_v, i);
    }
    memcpy(s->cmy, g + off_ColorMapY, 64 * 64);
    memcpy(s->cmuv, g + off_ColorMapUV, 64 * 64);
}

int av1_compute_prediction(void)
{
    if (ndsnap < MAXSNAP) snap_from_ctx(&dsnap[ndsnap++]);
    return 0;
}

/* residual double: marks the luma above/left level contexts of coded
 * blocks so reset_block_context is observable */
static uint8_t resid_mark(int r, int c) { return (uint8_t)(((r * 7 + c * 3) & 63) | 1); }
int av1_residual(void)
{
    nresidual++;
    if (!P32(skip)) {
        uint8_t *a = PPTRA(AboveLevelContext, 0), *l = PPTRA(LeftLevelContext, 0);
        int r = P32(MiRow), c = P32(MiCol);
        for (int i = 0; i < N4W[P32(MiSize)]; i++) a[c + i] = resid_mark(r, c);
        for (int i = 0; i < N4H[P32(MiSize)]; i++) l[r + i] = resid_mark(r, c);
    }
    return 0;
}

/* ------------------------------------------------------- model syntax */
static void m_snapshot(void)
{
    SNAP *s = &msnap[nmsnap++];
    memset(s, 0, sizeof *s);
    s->MiRow = b.MiRow; s->MiCol = b.MiCol; s->MiSize = b.MiSize;
    s->YMode = b.YMode; s->UVMode = b.UVMode;
    s->AngleDeltaY = b.AngleDeltaY; s->AngleDeltaUV = b.AngleDeltaUV;
    s->CflAlphaU = b.CflAlphaU; s->CflAlphaV = b.CflAlphaV;
    s->use_filter_intra = b.use_filter_intra;
    s->filter_intra_mode = b.filter_intra_mode;
    s->PaletteSizeY = b.PaletteSizeY; s->PaletteSizeUV = b.PaletteSizeUV;
    s->skip = b.skip; s->segment_id = b.segment_id; s->is_inter = b.is_inter;
    s->TxSize = b.TxSize; s->CurrentQIndex = CurQ;
    for (int i = 0; i < 4; i++) s->DeltaLF[i] = DLF[i];
    s->RefFrame[0] = b.RefFrame[0]; s->RefFrame[1] = b.RefFrame[1];
    memcpy(s->Mv, b.Mv, sizeof s->Mv);
    s->interp_filter[0] = b.interp_filter[0];
    s->interp_filter[1] = b.interp_filter[1];
    s->motion_mode = b.motion_mode; s->compound_type = b.compound_type;
    s->interintra = b.interintra; s->interintra_mode = b.interintra_mode;
    s->wedge_interintra = b.wedge_interintra;
    s->comp_group_idx = b.comp_group_idx; s->compound_idx = b.compound_idx;
    s->wedge_index = b.wedge_index; s->wedge_sign = b.wedge_sign;
    s->mask_type = b.mask_type; s->Lossless = b.Lossless;
    s->skip_mode = b.skip_mode; s->use_intrabc = b.use_intrabc;
    s->RefMvIdx = b.RefMvIdx;
    memcpy(s->pal_y, b.pal_y, 16); memcpy(s->pal_u, b.pal_u, 16);
    memcpy(s->pal_v, b.pal_v, 16);
    memcpy(s->cmy, mColorMapY, sizeof s->cmy);
    memcpy(s->cmuv, mColorMapUV, sizeof s->cmuv);
}

/* segment ids (5.11.9) */
static int neg_deinterleave(int diff, int ref, int max)
{
    if (!ref) return diff;
    if (ref >= max - 1) return max - diff - 1;
    if (2 * ref < max) {
        if (diff <= 2 * ref) {
            if (diff & 1) return ref + ((diff + 1) >> 1);
            return ref - (diff >> 1);
        }
        return diff;
    }
    if (diff <= 2 * (max - ref - 1)) {
        if (diff & 1) return ref + ((diff + 1) >> 1);
        return ref - (diff >> 1);
    }
    return max - (diff + 1);
}
static void m_read_segment_id(void)
{
    int r = b.MiRow, c = b.MiCol;
    int prevUL = (b.AvailU && b.AvailL) ? M[r - 1][c - 1].seg : -1;
    int prevU = b.AvailU ? M[r - 1][c].seg : -1;
    int prevL = b.AvailL ? M[r][c - 1].seg : -1;
    int pred;
    if (prevU == -1) pred = prevL == -1 ? 0 : prevL;
    else if (prevL == -1) pred = prevU;
    else pred = prevUL == prevU ? prevU : prevL;
    if (b.skip) { b.segment_id = pred; return; }
    int ctx;
    if (prevUL < 0) ctx = 0;
    else if (prevUL == prevU && prevUL == prevL) ctx = 2;
    else if (prevUL == prevU || prevUL == prevL || prevU == prevL) ctx = 1;
    else ctx = 0;
    int diff, v;
    do {
        diff = rndn(8);
        v = neg_deinterleave(diff, pred, fp.last_seg + 1);
    } while (v < 0 || v > fp.last_seg);
    W(segment_id, ctx, 8, diff);
    b.segment_id = v;
}
static void m_intra_segment_id(void)
{
    if (fp.seg_en) m_read_segment_id(); else b.segment_id = 0;
    b.Lossless = fp.lossless[b.segment_id];
}
static int m_get_segment_id(void)
{
    int xm = imin(fp.mi_cols - b.MiCol, b.bw4), ym = imin(fp.mi_rows - b.MiRow, b.bh4);
    int seg = 7;
    for (int y = 0; y < ym; y++)
        for (int x = 0; x < xm; x++)
            seg = imin(seg, use_prev_seg ? prev_seg[b.MiRow + y][b.MiCol + x] : 0);
    return seg;
}
static void m_set_segpred(int v)
{
    for (int i = 0; i < b.bw4; i++) aSegPred[b.MiCol + i] = (uint8_t)v;
    for (int i = 0; i < b.bh4; i++) lSegPred[b.MiRow + i] = (uint8_t)v;
}
static void m_inter_segment_id(int preSkip)
{
    if (!fp.seg_en) { b.segment_id = 0; return; }
    int pred = m_get_segment_id();
    if (!fp.seg_upd) { b.segment_id = pred; return; }
    if (preSkip && !fp.seg_preskip) { b.segment_id = 0; return; }
    if (!preSkip && b.skip) {
        m_set_segpred(0);
        m_read_segment_id();
        return;
    }
    if (fp.seg_temporal == 1) {
        int sp = rndn(2);
        W(segment_id_predicted, lSegPred[b.MiRow] + aSegPred[b.MiCol], 2, sp);
        if (sp) b.segment_id = pred; else m_read_segment_id();
        m_set_segpred(sp);
    } else {
        m_read_segment_id();
    }
}

static void m_read_skip_mode(void)
{
    b.skip_mode = 0;
    if (seg_active(6) || seg_active(5) || seg_active(7) || !fp.skip_mode_present ||
        b.bw4 < 2 || b.bh4 < 2)
        return;
    int ctx = (b.AvailU ? M[b.MiRow - 1][b.MiCol].skip_mode : 0) +
              (b.AvailL ? M[b.MiRow][b.MiCol - 1].skip_mode : 0);
    b.skip_mode = rndn(3) == 0;
    W(skip_mode, ctx, 2, b.skip_mode);
}
static void m_read_skip(void)
{
    if (fp.seg_preskip && seg_active(6)) { b.skip = 1; return; }
    int ctx = (b.AvailU ? M[b.MiRow - 1][b.MiCol].skip : 0) +
              (b.AvailL ? M[b.MiRow][b.MiCol - 1].skip : 0);
    b.skip = rndn(2);
    W(skip, ctx, 2, b.skip);
}
static void m_read_cdef(void)
{
    if (b.skip || fp.coded_lossless || !fp.cdef_en || fp.intrabc) return;
    int r = b.MiRow & ~15, c = b.MiCol & ~15;
    if (mcdef[r >> 4][c >> 4] == -1) {
        int v = rndn(1 << fp.cdef_bits);
        wlit(fp.cdef_bits, v);
        for (int i = r; i < r + b.bh4; i += 16)
            for (int j = c; j < c + b.bw4; j += 16) mcdef[i >> 4][j >> 4] = (int8_t)v;
    }
}
static int m_delta_abs(uint16_t *cdf)
{
    int a = rndn(4);
    wsym(cdf, 4, a);
    if (a == 3) {
        int rem = rndn(8);
        wlit(3, rem);
        rem++;
        int bits = rndn(1 << rem);
        wlit(rem, bits);
        a = bits + (1 << rem) + 1;
    }
    return a;
}
static int sb_size(void) { return 12; }   /* BLOCK_64X64 in these tests */
static void m_read_delta_qindex(void)
{
    if (b.MiSize == sb_size() && b.skip) return;
    if (!ReadDeltas) return;
    int a = m_delta_abs(cdfrow(CF_delta_q, 0, 4));
    if (a) {
        int s = rndn(2);
        wlit(1, s);
        int red = s ? -a : a;
        CurQ = clip3(1, 255, CurQ + (red << fp.dq_res));
    }
}
static void m_read_delta_lf(void)
{
    if (b.MiSize == sb_size() && b.skip) return;
    if (!ReadDeltas || !fp.dlf_present) return;
    int cnt = 1;
    if (fp.dlf_multi) cnt = fp.planes > 1 ? 4 : 2;
    for (int i = 0; i < cnt; i++) {
        uint16_t *cdf = fp.dlf_multi ? cdfrow(CF_delta_lf_multi, i, 4) : cdfrow(CF_delta_lf, 0, 4);
        int a = m_delta_abs(cdf);
        if (a) {
            int s = rndn(2);
            wlit(1, s);
            int red = s ? -a : a;
            DLF[i] = clip3(-63, 63, DLF[i] + (red << fp.dlf_res));
        }
    }
}

static int is_directional(int m) { return m >= 1 && m <= 8; }
static void m_angle_y(void)
{
    b.AngleDeltaY = 0;
    if (b.MiSize >= 3 && is_directional(b.YMode)) {
        int a = rndn(7);
        W(angle_delta, b.YMode - 1, 7, a);
        b.AngleDeltaY = a - 3;
    }
}
static void m_angle_uv(void)
{
    b.AngleDeltaUV = 0;
    if (b.MiSize >= 3 && is_directional(b.UVMode)) {
        int a = rndn(7);
        W(angle_delta, b.UVMode - 1, 7, a);
        b.AngleDeltaUV = a - 3;
    }
}
static void m_cfl_alphas(void)
{
    int s = rndn(8);
    W(cfl_sign, 0, 8, s);
    int su = (s + 1) / 3, sv = (s + 1) % 3;
    if (su) {
        int a = rndn(16);
        W(cfl_alpha, (su - 1) * 3 + sv, 16, a);
        b.CflAlphaU = su == 1 ? -(1 + a) : 1 + a;
    } else b.CflAlphaU = 0;
    if (sv) {
        int a = rndn(16);
        W(cfl_alpha, (sv - 1) * 3 + su, 16, a);
        b.CflAlphaV = sv == 1 ? -(1 + a) : 1 + a;
    } else b.CflAlphaV = 0;
}
static int m_palette_cache(int plane)
{
    int r = b.MiRow, c = b.MiCol, aboveN = 0, leftN = 0;
    if ((r * 4) % 64) aboveN = plane ? M[r - 1][c].paluv : M[r - 1][c].paly;
    if (b.AvailL) leftN = plane ? M[r][c - 1].paluv : M[r][c - 1].paly;
    int ai = 0, li = 0, n = 0;
    const uint16_t *A = aboveN ? M[r - 1][c].pal[plane] : NULL;
    const uint16_t *L = leftN ? M[r][c - 1].pal[plane] : NULL;
    while (ai < aboveN && li < leftN) {
        int ac = A[ai], lc = L[li];
        if (lc < ac) {
            if (n == 0 || lc != mPalCache[n - 1]) mPalCache[n++] = (uint16_t)lc;
            li++;
        } else {
            if (n == 0 || ac != mPalCache[n - 1]) mPalCache[n++] = (uint16_t)ac;
            ai++;
            if (lc == ac) li++;
        }
    }
    while (ai < aboveN) { int v = A[ai++]; if (n == 0 || v != mPalCache[n - 1]) mPalCache[n++] = (uint16_t)v; }
    while (li < leftN) { int v = L[li++]; if (n == 0 || v != mPalCache[n - 1]) mPalCache[n++] = (uint16_t)v; }
    return n;
}
static int ceillog2(int x)
{
    if (x < 2) return 0;
    int i = 1, p = 2;
    while (p < x) { i++; p <<= 1; }
    return i;
}
static int clip1(int x) { return clip3(0, (1 << fp.bitdepth) - 1, x); }
static void sort16(uint16_t *a, int n)
{
    for (int i = 1; i < n; i++)
        for (int j = i; j > 0 && a[j - 1] > a[j]; j--) { uint16_t t = a[j]; a[j] = a[j - 1]; a[j - 1] = t; }
}
static void m_pal_colors(uint16_t *col, int size, int plane)
{
    int cacheN = m_palette_cache(plane), idx = 0, bits = 0;
    for (int i = 0; i < cacheN && idx < size; i++) {
        int u = rndn(2);
        wlit(1, u);
        if (u) col[idx++] = mPalCache[i];
    }
    if (idx < size) {
        int v = rndn(1 << fp.bitdepth);
        wlit(fp.bitdepth, v);
        col[idx++] = (uint16_t)v;
    }
    if (idx < size) {
        int e = rndn(4);
        wlit(2, e);
        bits = fp.bitdepth - 3 + e;
    }
    while (idx < size) {
        int d = rndn(1 << bits);
        wlit(bits, d);
        if (!plane) d++;
        col[idx] = (uint16_t)clip1(col[idx - 1] + d);
        int range = (1 << fp.bitdepth) - col[idx] - (plane ? 0 : 1);
        bits = imin(bits, ceillog2(range));
        idx++;
    }
    sort16(col, size);
}
static void m_palette_mode_info(void)
{
    int bctx = MiWL2[b.MiSize] + MiHL2[b.MiSize] - 2;
    if (b.YMode == 0) {
        int ctx = (b.AvailU && M[b.MiRow - 1][b.MiCol].paly > 0) +
                  (b.AvailL && M[b.MiRow][b.MiCol - 1].paly > 0);
        int has = rndn(2);
        W(palette_y_mode, bctx * 3 + ctx, 2, has);
        if (has) {
            int s = rndn(7);
            W(palette_y_size, bctx, 7, s);
            b.PaletteSizeY = s + 2;
            m_pal_colors(b.pal_y, b.PaletteSizeY, 0);
        }
    }
    if (b.HasChroma && b.UVMode == 0) {
        int has = rndn(2);
        W(palette_uv_mode, b.PaletteSizeY > 0, 2, has);
        if (has) {
            int s = rndn(7);
            W(palette_uv_size, bctx, 7, s);
            b.PaletteSizeUV = s + 2;
            m_pal_colors(b.pal_u, b.PaletteSizeUV, 1);
            int de = rndn(2);
            wlit(1, de);
            if (de) {
                int maxv = 1 << fp.bitdepth, e = rndn(4);
                wlit(2, e);
                int bits = fp.bitdepth - 4 + e;
                int v0 = rndn(maxv);
                wlit(fp.bitdepth, v0);
                b.pal_v[0] = (uint16_t)v0;
                for (int i = 1; i < b.PaletteSizeUV; i++) {
                    int d = rndn(1 << bits);
                    wlit(bits, d);
                    if (d) { int sg = rndn(2); wlit(1, sg); if (sg) d = -d; }
                    int val = b.pal_v[i - 1] + d;
                    if (val < 0) val += maxv;
                    if (val >= maxv) val -= maxv;
                    b.pal_v[i] = (uint16_t)clip1(val);
                }
            } else {
                for (int i = 0; i < b.PaletteSizeUV; i++) {
                    int v = rndn(1 << fp.bitdepth);
                    wlit(fp.bitdepth, v);
                    b.pal_v[i] = (uint16_t)v;
                }
            }
        }
    }
}
static void m_filter_intra(void)
{
    b.use_filter_intra = 0;
    if (fp.filter_intra && b.YMode == 0 && b.PaletteSizeY == 0 &&
        imax(N4W[b.MiSize], N4H[b.MiSize]) <= 8) {
        b.use_filter_intra = rndn(2);
        W(filter_intra, b.MiSize, 2, b.use_filter_intra);
        if (b.use_filter_intra) {
            b.filter_intra_mode = rndn(5);
            W(filter_intra_mode, 0, 5, b.filter_intra_mode);
        }
    }
}
static void m_intra_tail(void)
{
    m_angle_y();
    if (b.HasChroma) {
        int allowed;
        if (b.Lossless && SubSz[b.MiSize][fp.planes > 1][fp.planes > 1] == 0) allowed = 1;
        else if (!b.Lossless && imax(N4W[b.MiSize], N4H[b.MiSize]) <= 8) allowed = 1;
        else allowed = 0;
        if (allowed) {
            b.UVMode = rndn(14);
            W(uv_mode_cfl_allowed, b.YMode, 14, b.UVMode);
        } else {
            b.UVMode = rndn(13);
            W(uv_mode_cfl_not_allowed, b.YMode, 13, b.UVMode);
        }
        if (b.UVMode == 13) m_cfl_alphas();
        m_angle_uv();
    }
    b.PaletteSizeY = 0;
    b.PaletteSizeUV = 0;
    if (b.MiSize >= 3 && N4W[b.MiSize] <= 16 && N4H[b.MiSize] <= 16 && fp.sct)
        m_palette_mode_info();
    m_filter_intra();
}

/* palette tokens (5.11.49, 5.11.50) */
static void m_color_context(uint8_t map[64][64], int r, int c, int n)
{
    int scores[8];
    for (int i = 0; i < 8; i++) { scores[i] = 0; mColorOrder[i] = i; }
    if (c > 0) scores[map[r][c - 1]] += 2;
    if (r > 0 && c > 0) scores[map[r - 1][c - 1]] += 1;
    if (r > 0) scores[map[r - 1][c]] += 2;
    for (int i = 0; i < 3; i++) {
        int maxs = scores[i], maxi = i;
        for (int j = i + 1; j < n; j++)
            if (scores[j] > maxs) { maxs = scores[j]; maxi = j; }
        if (maxi != i) {
            maxs = scores[maxi];
            int mco = mColorOrder[maxi];
            for (int k = maxi; k > i; k--) { scores[k] = scores[k - 1]; mColorOrder[k] = mColorOrder[k - 1]; }
            scores[i] = maxs;
            mColorOrder[i] = mco;
        }
    }
    mColorHash = 0;
    for (int i = 0; i < 3; i++) mColorHash += scores[i] * PalHashMul[i];
}
static void m_tokens_plane(uint8_t map[64][64], int n, int bw, int bh, int ow, int oh, int uv)
{
    int v = rndn(n);
    wns(n, v);
    map[0][0] = (uint8_t)v;
    for (int i = 1; i < oh + ow - 1; i++)
        for (int j = imin(i, ow - 1); j >= imax(0, i - oh + 1); j--) {
            m_color_context(map, i - j, j, n);
            int ctx = PalColorCtx[mColorHash], s = rndn(n);
            int f = (uv ? CF_palette_size2_uv_color : CF_palette_size2_y_color) + n - 2;
            wsym(cdfrow(f, ctx, n), n, s);
            map[i - j][j] = (uint8_t)mColorOrder[s];
        }
    for (int i = 0; i < oh; i++)
        for (int j = ow; j < bw; j++) map[i][j] = map[i][ow - 1];
    for (int i = oh; i < bh; i++)
        for (int j = 0; j < bw; j++) map[i][j] = map[oh - 1][j];
}
static void m_palette_tokens(void)
{
    int bh = N4H[b.MiSize] * 4, bw = N4W[b.MiSize] * 4;
    int oh = imin(bh, (fp.mi_rows - b.MiRow) * 4), ow = imin(bw, (fp.mi_cols - b.MiCol) * 4);
    if (b.PaletteSizeY) m_tokens_plane(mColorMapY, b.PaletteSizeY, bw, bh, ow, oh, 0);
    if (b.PaletteSizeUV) {
        bh >>= 1; bw >>= 1; oh >>= 1; ow >>= 1;
        if (bw < 4) { bw += 2; ow += 2; }
        if (bh < 4) { bh += 2; oh += 2; }
        m_tokens_plane(mColorMapUV, b.PaletteSizeUV, bw, bh, ow, oh, 1);
    }
}

/* transform size (5.11.15 - 5.11.17) */
static int above_tx_w(int row, int col)
{
    if (row == b.MiRow) {
        if (!b.AvailU) return 64;
        if (M[row - 1][col].skip && M[row - 1][col].is_inter) return N4W[M[row - 1][col].size] * 4;
    }
    return TxW[M[row - 1][col].itx];
}
static int left_tx_h(int row, int col)
{
    if (col == b.MiCol) {
        if (!b.AvailL) return 64;
        if (M[row][col - 1].skip && M[row][col - 1].is_inter) return N4H[M[row][col - 1].size] * 4;
    }
    return TxH[M[row][col - 1].itx];
}
static void m_read_tx_size(int allowSelect)
{
    if (b.Lossless) { b.TxSize = 0; return; }
    int maxRect = MaxTxRect[b.MiSize], maxDepth = MaxTxDepth[b.MiSize];
    b.TxSize = maxRect;
    if (b.MiSize > 0 && allowSelect && fp.tx_mode == 2) {
        int aw, lh, r = b.MiRow, c = b.MiCol;
        if (b.AvailU && M[r - 1][c].is_inter) aw = N4W[M[r - 1][c].size] * 4;
        else if (b.AvailU) aw = above_tx_w(r, c);
        else aw = 0;
        if (b.AvailL && M[r][c - 1].is_inter) lh = N4H[M[r][c - 1].size] * 4;
        else if (b.AvailL) lh = left_tx_h(r, c);
        else lh = 0;
        int ctx = (aw >= TxW[maxRect]) + (lh >= TxH[maxRect]);
        int d;
        if (maxDepth > 1) {
            d = rndn(3);
            int f = maxDepth == 4 ? CF_tx_64x64 : maxDepth == 3 ? CF_tx_32x32 : CF_tx_16x16;
            wsym(cdfrow(f, ctx, 3), 3, d);
        } else {
            d = rndn(2);
            W(tx_8x8, ctx, 2, d);
        }
        for (int i = 0; i < d; i++) b.TxSize = SplitTx[b.TxSize];
    }
}
static void m_var_tx(int row, int col, int txSz, int depth)
{
    if (row >= fp.mi_rows || col >= fp.mi_cols) return;
    int split = 0;
    if (!(txSz == 0 || depth == 2)) {
        int above = above_tx_w(row, col) < TxW[txSz];
        int left = left_tx_h(row, col) < TxH[txSz];
        int size = imin(64, imax(N4W[b.MiSize], N4H[b.MiSize]) * 4);
        int maxTx = floorlog2(size) - 2;
        int ctx = (TxSqrUp[txSz] != maxTx) * 3 + (4 - maxTx) * 6 + above + left;
        split = rndn(2);
        W(txfm_split, ctx, 2, split);
    }
    int w4 = TxW[txSz] / 4, h4 = TxH[txSz] / 4;
    if (split) {
        int sub = SplitTx[txSz], sw = TxW[sub] / 4, sh = TxH[sub] / 4;
        for (int i = 0; i < h4; i += sh)
            for (int j = 0; j < w4; j += sw) m_var_tx(row + i, col + j, sub, depth + 1);
    } else {
        for (int i = 0; i < h4; i++)
            for (int j = 0; j < w4; j++) M[row + i][col + j].itx = (int8_t)txSz;
        b.TxSize = txSz;
    }
}
static void m_block_tx_size(void)
{
    if (fp.tx_mode == 2 && b.MiSize > 0 && b.is_inter && !b.skip && !b.Lossless) {
        int mt = MaxTxRect[b.MiSize], tw = TxW[mt] / 4, th = TxH[mt] / 4;
        for (int r = b.MiRow; r < b.MiRow + b.bh4; r += th)
            for (int c = b.MiCol; c < b.MiCol + b.bw4; c += tw) m_var_tx(r, c, mt, 0);
    } else {
        m_read_tx_size(!b.skip || !b.is_inter);
        for (int r = b.MiRow; r < b.MiRow + b.bh4; r++)
            for (int c = b.MiCol; c < b.MiCol + b.bw4; c++) M[r][c].itx = (int8_t)b.TxSize;
    }
}

/* inter frame neighbours and reference contexts (8.3.2) */
static int Aref[2], Lref[2];
static void m_ref_nb(void)
{
    int r = b.MiRow, c = b.MiCol;
    Lref[0] = b.AvailL ? M[r][c - 1].ref0 : INTRA;
    Aref[0] = b.AvailU ? M[r - 1][c].ref0 : INTRA;
    Lref[1] = b.AvailL ? M[r][c - 1].ref1 : NONE_;
    Aref[1] = b.AvailU ? M[r - 1][c].ref1 : NONE_;
}
#define AboveIntra (Aref[0] <= INTRA)
#define LeftIntra (Lref[0] <= INTRA)
#define AboveSingle (Aref[1] <= INTRA)
#define LeftSingle (Lref[1] <= INTRA)
static int count_refs(int t)
{
    int c = 0;
    if (b.AvailU) { c += Aref[0] == t; c += Aref[1] == t; }
    if (b.AvailL) { c += Lref[0] == t; c += Lref[1] == t; }
    return c;
}
static int rcc(int a, int c) { return a < c ? 0 : a == c ? 1 : 2; }
static int ctx_comp_ref(void) { return rcc(count_refs(LAST) + count_refs(LAST2), count_refs(LAST3) + count_refs(GOLDEN)); }
static int ctx_comp_ref_p1(void) { return rcc(count_refs(LAST), count_refs(LAST2)); }
static int ctx_comp_ref_p2(void) { return rcc(count_refs(LAST3), count_refs(GOLDEN)); }
static int ctx_comp_bwdref(void) { return rcc(count_refs(BWDREF) + count_refs(ALTREF2), count_refs(ALTREF)); }
static int ctx_comp_bwdref_p1(void) { return rcc(count_refs(BWDREF), count_refs(ALTREF2)); }
static int ctx_single_p1(void)
{
    return rcc(count_refs(LAST) + count_refs(LAST2) + count_refs(LAST3) + count_refs(GOLDEN),
               count_refs(BWDREF) + count_refs(ALTREF2) + count_refs(ALTREF));
}
static int ctx_uni_p1(void) { return rcc(count_refs(LAST2), count_refs(LAST3) + count_refs(GOLDEN)); }
static int check_backward(int r) { return r >= BWDREF && r <= ALTREF; }
static int samedir(int a, int c) { return (a >= BWDREF) == (c >= BWDREF); }
static int ctx_comp_mode(void)
{
    if (b.AvailU && b.AvailL) {
        if (AboveSingle && LeftSingle) return check_backward(Aref[0]) ^ check_backward(Lref[0]);
        if (AboveSingle) return 2 + (check_backward(Aref[0]) || AboveIntra);
        if (LeftSingle) return 2 + (check_backward(Lref[0]) || LeftIntra);
        return 4;
    }
    if (b.AvailU) return AboveSingle ? check_backward(Aref[0]) : 3;
    if (b.AvailL) return LeftSingle ? check_backward(Lref[0]) : 3;
    return 1;
}
static int ctx_comp_ref_type(void)
{
    int a0 = Aref[0], a1 = Aref[1], l0 = Lref[0], l1 = Lref[1];
    int aci = b.AvailU && !AboveIntra && !AboveSingle;
    int lci = b.AvailL && !LeftIntra && !LeftSingle;
    int auc = aci && samedir(a0, a1), luc = lci && samedir(l0, l1);
    if (b.AvailU && !AboveIntra && b.AvailL && !LeftIntra) {
        int sd = samedir(a0, l0);
        if (!aci && !lci) return 1 + 2 * sd;
        if (!aci) return !luc ? 1 : 3 + sd;
        if (!lci) return !auc ? 1 : 3 + sd;
        if (!auc && !luc) return 0;
        if (!auc || !luc) return 2;
        return 3 + ((a0 == BWDREF) == (l0 == BWDREF));
    }
    if (b.AvailU && b.AvailL) {
        if (aci) return 1 + 2 * auc;
        if (lci) return 1 + 2 * luc;
        return 2;
    }
    if (aci) return 4 * auc;
    if (lci) return 4 * luc;
    return 2;
}
static int ctx_is_inter(void)
{
    if (b.AvailU && b.AvailL) return (LeftIntra && AboveIntra) ? 3 : (LeftIntra || AboveIntra);
    if (b.AvailU || b.AvailL) return 2 * (b.AvailU ? AboveIntra : LeftIntra);
    return 0;
}
static void m_read_ref_frames(void)
{
    if (b.skip_mode) {
        b.RefFrame[0] = fp.skip_mode_frame[0];
        b.RefFrame[1] = fp.skip_mode_frame[1];
        return;
    }
    if (seg_active(5)) { b.RefFrame[0] = fp.feat[b.segment_id][5]; b.RefFrame[1] = NONE_; return; }
    if (seg_active(6) || seg_active(7)) { b.RefFrame[0] = LAST; b.RefFrame[1] = NONE_; return; }
    int comp = 0;
    if (fp.ref_select && imin(b.bw4, b.bh4) >= 2) {
        comp = rndn(2);
        W(comp_mode, ctx_comp_mode(), 2, comp);
    }
    if (comp) {
        int t = rndn(2);
        W(comp_ref_type, ctx_comp_ref_type(), 2, t);
        if (t == 0) {
            int u = rndn(2);
            W(uni_comp_ref, ctx_single_p1() * 3 + 0, 2, u);
            if (u) { b.RefFrame[0] = BWDREF; b.RefFrame[1] = ALTREF; }
            else {
                int p1 = rndn(2);
                W(uni_comp_ref, ctx_uni_p1() * 3 + 1, 2, p1);
                b.RefFrame[0] = LAST;
                if (p1) {
                    int p2 = rndn(2);
                    W(uni_comp_ref, ctx_comp_ref_p2() * 3 + 2, 2, p2);
                    b.RefFrame[1] = p2 ? GOLDEN : LAST3;
                } else b.RefFrame[1] = LAST2;
            }
        } else {
            int cr = rndn(2);
            W(comp_ref, ctx_comp_ref() * 3 + 0, 2, cr);
            if (!cr) { int p = rndn(2); W(comp_ref, ctx_comp_ref_p1() * 3 + 1, 2, p); b.RefFrame[0] = p ? LAST2 : LAST; }
            else { int p = rndn(2); W(comp_ref, ctx_comp_ref_p2() * 3 + 2, 2, p); b.RefFrame[0] = p ? GOLDEN : LAST3; }
            int cb = rndn(2);
            W(comp_bwd_ref, ctx_comp_bwdref() * 2 + 0, 2, cb);
            if (!cb) { int p = rndn(2); W(comp_bwd_ref, ctx_comp_bwdref_p1() * 2 + 1, 2, p); b.RefFrame[1] = p ? ALTREF2 : BWDREF; }
            else b.RefFrame[1] = ALTREF;
        }
    } else {
        int p1 = rndn(2);
        W(single_ref, ctx_single_p1() * 6 + 0, 2, p1);
        if (p1) {
            int p2 = rndn(2);
            W(single_ref, ctx_comp_bwdref() * 6 + 1, 2, p2);
            if (!p2) { int p6 = rndn(2); W(single_ref, ctx_comp_bwdref_p1() * 6 + 5, 2, p6); b.RefFrame[0] = p6 ? ALTREF2 : BWDREF; }
            else b.RefFrame[0] = ALTREF;
        } else {
            int p3 = rndn(2);
            W(single_ref, ctx_comp_ref() * 6 + 2, 2, p3);
            if (p3) { int p5 = rndn(2); W(single_ref, ctx_comp_ref_p2() * 6 + 4, 2, p5); b.RefFrame[0] = p5 ? GOLDEN : LAST3; }
            else { int p4 = rndn(2); W(single_ref, ctx_comp_ref_p1() * 6 + 3, 2, p4); b.RefFrame[0] = p4 ? LAST2 : LAST; }
        }
        b.RefFrame[1] = NONE_;
    }
}

static int get_mode(int refList)
{
    int y = b.YMode;
    if (refList == 0) {
        if (y < NEAREST_NEARESTMV) return y;
        if (y == NEW_NEWMV || y == NEW_NEARESTMV || y == NEW_NEARMV) return NEWMV;
        if (y == NEAREST_NEARESTMV || y == NEAREST_NEWMV) return NEARESTMV;
        if (y == NEAR_NEARMV || y == NEAR_NEWMV) return NEARMV;
        return GLOBALMV;
    }
    if (y == NEW_NEWMV || y == NEAREST_NEWMV || y == NEAR_NEWMV) return NEWMV;
    if (y == NEAREST_NEARESTMV || y == NEW_NEARESTMV) return NEARESTMV;
    if (y == NEAR_NEARMV || y == NEW_NEARMV) return NEARMV;
    return GLOBALMV;
}

/* read_mv_component choices; returns the value */
typedef struct { int sign, cls, c0bit, fr, hp, bits[10]; } MVC;
static int mvc_value(const MVC *m)
{
    int mag;
    if (m->cls == 0) mag = ((m->c0bit << 3) | (m->fr << 1) | m->hp) + 1;
    else {
        int d = 0;
        for (int i = 0; i < m->cls; i++) d |= m->bits[i] << i;
        mag = (2 << (m->cls + 2)) + (((d << 3) | (m->fr << 1) | m->hp) + 1);
    }
    return m->sign ? -mag : mag;
}
static void mvc_choose(MVC *m, int maxcls)
{
    m->sign = rndn(2);
    m->cls = rndn(maxcls + 1);
    m->c0bit = rndn(2);
    m->fr = fp.force_int ? 3 : rndn(4);
    m->hp = fp.hp ? rndn(2) : 1;
    for (int i = 0; i < 10; i++) m->bits[i] = rndn(2);
}
static void mvc_write(const MVC *m, int comp)
{
    int ctx = b.MvCtx * 2 + comp;
    W(mv_sign, ctx, 2, m->sign);
    W(mv_class, ctx, 11, m->cls);
    if (m->cls == 0) {
        W(mv_class0_bit, ctx, 2, m->c0bit);
        if (!fp.force_int) W(mv_class0_fr, ctx * 2 + m->c0bit, 4, m->fr);
        if (fp.hp) W(mv_class0_hp, ctx, 2, m->hp);
    } else {
        for (int i = 0; i < m->cls; i++) W(mv_bit, ctx * 10 + i, 2, m->bits[i]);
        if (!fp.force_int) W(mv_fr, ctx, 4, m->fr);
        if (fp.hp) W(mv_hp, ctx, 2, m->hp);
    }
}
static int mv_valid_intrabc(int mvr, int mvc);
/* read_mv(ref): chooses a valid difference, writes it */
static void m_read_mv(int ref)
{
    b.MvCtx = b.use_intrabc ? 1 : 0;
    for (int tries = 0;; tries++) {
        int joint = rndn(4);
        MVC m0, m1;
        int d0 = 0, d1 = 0;
        mvc_choose(&m0, b.use_intrabc ? 6 : 3);
        mvc_choose(&m1, b.use_intrabc ? 6 : 3);
        if (b.use_intrabc) { m0.fr = m1.fr = 3; m0.hp = m1.hp = 1; }
        if (joint == 2 || joint == 3) d0 = mvc_value(&m0);
        if (joint == 1 || joint == 3) d1 = mvc_value(&m1);
        if (tries > 200) { joint = 0; d0 = d1 = 0; }
        int v0 = b.PredMv[ref][0] + d0, v1 = b.PredMv[ref][1] + d1;
        if (iabs(v0) >= (1 << 14) || iabs(v1) >= (1 << 14)) continue;
        if (b.use_intrabc && !mv_valid_intrabc(v0, v1)) continue;
        W(mv_joint, b.MvCtx, 4, joint);
        if (joint == 2 || joint == 3) mvc_write(&m0, 0);
        if (joint == 1 || joint == 3) mvc_write(&m1, 1);
        b.Mv[ref][0] = v0;
        b.Mv[ref][1] = v1;
        return;
    }
}
static int mv_valid_intrabc(int mvr, int mvc)
{
    int bw = N4W[b.MiSize] * 4, bh = N4H[b.MiSize] * 4;
    if ((mvr & 7) || (mvc & 7)) return 0;
    int dr = mvr >> 3, dc = mvc >> 3;
    int top = b.MiRow * 4 + dr, left = b.MiCol * 4 + dc, bottom = top + bh, right = left + bw;
    if (b.HasChroma) { if (bw < 8) left -= 4; if (bh < 8) top -= 4; }
    if (top < MRS * 4 || left < MCS * 4 || bottom > MRE * 4 || right > MCE * 4) return 0;
    int sbH = 64, asr = (b.MiRow * 4) / sbH, asc = (b.MiCol * 4) >> 6;
    int ssr = (bottom - 1) / sbH, ssc = (right - 1) >> 6;
    int tot = ((MCE - MCS - 1) >> 4) + 1;
    if (ssr * tot + ssc >= asr * tot + asc - 4) return 0;
    int wf = (1 + 4 + 0) * (asr - ssr);
    if (ssr > asr || ssc >= asc - 4 + wf) return 0;
    return 1;
}
/* default intrabc PredMv (5.11.26) */
static void m_intrabc_pred(void)
{
    b.PredMv[0][0] = b.RefStackMv[0][0][0];
    b.PredMv[0][1] = b.RefStackMv[0][0][1];
    if (!b.PredMv[0][0] && !b.PredMv[0][1]) {
        b.PredMv[0][0] = b.RefStackMv[1][0][0];
        b.PredMv[0][1] = b.RefStackMv[1][0][1];
    }
    if (!b.PredMv[0][0] && !b.PredMv[0][1]) {
        if (b.MiRow - 16 < MRS) { b.PredMv[0][0] = 0; b.PredMv[0][1] = -(16 * 4 + 256) * 8; }
        else { b.PredMv[0][0] = -(16 * 4 * 8); b.PredMv[0][1] = 0; }
    }
}
static void m_assign_mv(int isCompound)
{
    for (int i = 0; i < 1 + isCompound; i++) {
        int cm = b.use_intrabc ? NEWMV : get_mode(i);
        if (b.use_intrabc) m_intrabc_pred();
        else if (cm == GLOBALMV) { b.PredMv[i][0] = b.GlobalMvs[i][0]; b.PredMv[i][1] = b.GlobalMvs[i][1]; }
        else {
            int pos = cm == NEARESTMV ? 0 : b.RefMvIdx;
            if (cm == NEWMV && b.NumMvFound <= 1) pos = 0;
            b.PredMv[i][0] = b.RefStackMv[pos][i][0];
            b.PredMv[i][1] = b.RefStackMv[pos][i][1];
        }
        if (cm == NEWMV) m_read_mv(i);
        else { b.Mv[i][0] = b.PredMv[i][0]; b.Mv[i][1] = b.PredMv[i][1]; }
    }
}

static int m_is_scaled(int ref) { (void)ref; return 0; }   /* refs match the frame size */
static void m_motion_mode(int isCompound)
{
    b.motion_mode = 0;
    if (b.skip_mode || !fp.mm_switchable) return;
    if (imin(N4W[b.MiSize], N4H[b.MiSize]) < 2) return;
    if (!fp.force_int && (b.YMode == GLOBALMV || b.YMode == GLOBAL_GLOBALMV) &&
        fp.gm[b.RefFrame[0]] > 1)
        return;
    if (isCompound || b.RefFrame[1] == INTRA || !b.overlappable) return;
    /* find_warp_samples double already produced NumSamples */
    if (fp.force_int || b.NumSamples == 0 || !fp.warped || m_is_scaled(b.RefFrame[0])) {
        int u = rndn(2);
        W(use_obmc, b.MiSize, 2, u);
        b.motion_mode = u ? 1 : 0;
    } else {
        b.motion_mode = rndn(3);
        W(motion_mode, b.MiSize, 3, b.motion_mode);
    }
}
static void m_interintra(int isCompound)
{
    if (!b.skip_mode && fp.interintra && !isCompound && b.MiSize >= 3 && b.MiSize <= 9) {
        int ctx = SizeGroup[b.MiSize] - 1;
        b.interintra = rndn(2);
        W(inter_intra, ctx, 2, b.interintra);
        if (b.interintra) {
            b.interintra_mode = rndn(4);
            W(inter_intra_mode, ctx, 4, b.interintra_mode);
            b.RefFrame[1] = INTRA;
            b.AngleDeltaY = b.AngleDeltaUV = 0;
            b.use_filter_intra = 0;
            b.wedge_interintra = rndn(2);
            W(wedge_inter_intra, b.MiSize, 2, b.wedge_interintra);
            if (b.wedge_interintra) {
                b.wedge_index = rndn(16);
                W(wedge_index, b.MiSize, 16, b.wedge_index);
                b.wedge_sign = 0;
            }
        }
    } else b.interintra = 0;
}
static int ctx_comp_group(void)
{
    int ctx = 0, r = b.MiRow, c = b.MiCol;
    if (b.AvailU) { if (!AboveSingle) ctx += M[r - 1][c].cgi; else if (Aref[0] == ALTREF) ctx += 3; }
    if (b.AvailL) { if (!LeftSingle) ctx += M[r][c - 1].cgi; else if (Lref[0] == ALTREF) ctx += 3; }
    return imin(5, ctx);
}
static int ctx_compound_idx(void)
{
    int fwd = iabs(rel_dist(fp.order_hints[b.RefFrame[0]], fp.order_hint));
    int bck = iabs(rel_dist(fp.order_hints[b.RefFrame[1]], fp.order_hint));
    int ctx = fwd == bck ? 3 : 0, r = b.MiRow, c = b.MiCol;
    if (b.AvailU) { if (!AboveSingle) ctx += M[r - 1][c].cidx; else if (Aref[0] == ALTREF) ctx++; }
    if (b.AvailL) { if (!LeftSingle) ctx += M[r][c - 1].cidx; else if (Lref[0] == ALTREF) ctx++; }
    return ctx;
}
static void m_compound_type(int isCompound)
{
    b.comp_group_idx = 0;
    b.compound_idx = 1;
    if (b.skip_mode) { b.compound_type = 2; return; }
    if (isCompound) {
        int n = WedgeBits[b.MiSize];
        if (fp.masked) { b.comp_group_idx = rndn(2); W(comp_group_idx, ctx_comp_group(), 2, b.comp_group_idx); }
        if (b.comp_group_idx == 0) {
            if (fp.jnt) {
                b.compound_idx = rndn(2);
                W(compound_idx, ctx_compound_idx(), 2, b.compound_idx);
                b.compound_type = b.compound_idx ? 2 : 4;
            } else b.compound_type = 2;
        } else {
            if (n == 0) b.compound_type = 1;
            else { b.compound_type = rndn(2); W(compound_type, b.MiSize, 2, b.compound_type); }
        }
        if (b.compound_type == 0) {
            b.wedge_index = rndn(16);
            W(wedge_index, b.MiSize, 16, b.wedge_index);
            b.wedge_sign = rndn(2);
            wlit(1, b.wedge_sign);
        } else if (b.compound_type == 1) {
            b.mask_type = rndn(2);
            wlit(1, b.mask_type);
        }
    } else {
        b.compound_type = b.interintra ? (b.wedge_interintra ? 0 : 3) : 2;
    }
}
static int needs_interp_filter(void)
{
    int large = imin(N4W[b.MiSize], N4H[b.MiSize]) >= 2;
    if (b.skip_mode || b.motion_mode == 2) return 0;
    if (large && b.YMode == GLOBALMV) return fp.gm[b.RefFrame[0]] == 1;
    if (large && b.YMode == GLOBAL_GLOBALMV) return fp.gm[b.RefFrame[0]] == 1 || fp.gm[b.RefFrame[1]] == 1;
    return 1;
}
static int ctx_interp(int dir)
{
    int ctx = ((dir & 1) * 2 + (b.RefFrame[1] > INTRA)) * 4, lt = 3, at = 3, r = b.MiRow, c = b.MiCol;
    if (b.AvailL && (M[r][c - 1].ref0 == b.RefFrame[0] || M[r][c - 1].ref1 == b.RefFrame[0]))
        lt = dir ? M[r][c - 1].filt1 : M[r][c - 1].filt0;
    if (b.AvailU && (M[r - 1][c].ref0 == b.RefFrame[0] || M[r - 1][c].ref1 == b.RefFrame[0]))
        at = dir ? M[r - 1][c].filt1 : M[r - 1][c].filt0;
    if (lt == at) ctx += lt;
    else if (lt == 3) ctx += at;
    else if (at == 3) ctx += lt;
    else ctx += 3;
    return ctx;
}
static int has_nearmv(void)
{
    return b.YMode == NEARMV || b.YMode == NEAR_NEARMV || b.YMode == NEAR_NEWMV || b.YMode == NEW_NEARMV;
}
static void m_inter_block_mode_info(void)
{
    b.PaletteSizeY = b.PaletteSizeUV = 0;
    m_read_ref_frames();
    int isc = b.RefFrame[1] > INTRA;
    gen_mvstack(mv_calls_m++, b.MiRow, b.MiCol, isc, &b);
    if (b.skip_mode) b.YMode = NEAREST_NEARESTMV;
    else if (seg_active(6) || seg_active(7)) b.YMode = GLOBALMV;
    else if (isc) {
        int ctx = CompModeCtxMap[b.RefMvContext >> 1][imin(b.NewMvContext, 4)];
        int cm = rndn(8);
        W(compound_mode, ctx, 8, cm);
        b.YMode = NEAREST_NEARESTMV + cm;
    } else {
        int nm = rndn(2);
        W(new_mv, b.NewMvContext, 2, nm);
        if (nm == 0) b.YMode = NEWMV;
        else {
            int zm = rndn(2);
            W(zero_mv, b.ZeroMvContext, 2, zm);
            if (zm == 0) b.YMode = GLOBALMV;
            else {
                int rm = rndn(2);
                W(ref_mv, b.RefMvContext, 2, rm);
                b.YMode = rm == 0 ? NEARESTMV : NEARMV;
            }
        }
    }
    b.RefMvIdx = 0;
    if (b.YMode == NEWMV || b.YMode == NEW_NEWMV) {
        for (int idx = 0; idx < 2; idx++)
            if (b.NumMvFound > idx + 1) {
                int d = rndn(2);
                W(drl_mode, b.DrlCtx[idx], 2, d);
                if (d == 0) { b.RefMvIdx = idx; break; }
                b.RefMvIdx = idx + 1;
            }
    } else if (has_nearmv()) {
        b.RefMvIdx = 1;
        for (int idx = 1; idx < 3; idx++)
            if (b.NumMvFound > idx + 1) {
                int d = rndn(2);
                W(drl_mode, b.DrlCtx[idx], 2, d);
                if (d == 0) { b.RefMvIdx = idx; break; }
                b.RefMvIdx = idx + 1;
            }
    }
    m_assign_mv(isc);
    m_interintra(isc);
    m_motion_mode(isc);
    m_compound_type(isc);
    if (fp.interp == 4) {
        for (int dir = 0; dir < (fp.dual ? 2 : 1); dir++) {
            if (needs_interp_filter()) {
                b.interp_filter[dir] = rndn(3);
                W(interp_filter, ctx_interp(dir), 3, b.interp_filter[dir]);
            } else b.interp_filter[dir] = 0;
        }
        if (!fp.dual) b.interp_filter[1] = b.interp_filter[0];
    } else b.interp_filter[0] = b.interp_filter[1] = fp.interp;
}

static void m_intra_frame_mode_info(void)
{
    b.skip = 0;
    if (fp.seg_preskip) m_intra_segment_id();
    b.skip_mode = 0;
    m_read_skip();
    if (!fp.seg_preskip) m_intra_segment_id();
    m_read_cdef();
    m_read_delta_qindex();
    m_read_delta_lf();
    ReadDeltas = 0;
    b.RefFrame[0] = INTRA;
    b.RefFrame[1] = NONE_;
    b.use_intrabc = 0;
    if (fp.intrabc) {
        MB t = b;
        gen_mvstack(mv_calls_m, b.MiRow, b.MiCol, 0, &t);
        MB save = b;
        b.RefStackMv[0][0][0] = t.RefStackMv[0][0][0]; b.RefStackMv[0][0][1] = t.RefStackMv[0][0][1];
        b.RefStackMv[1][0][0] = t.RefStackMv[1][0][0]; b.RefStackMv[1][0][1] = t.RefStackMv[1][0][1];
        m_intrabc_pred();
        int ok = mv_valid_intrabc(b.PredMv[0][0], b.PredMv[0][1]);
        b = save;
        b.use_intrabc = ok ? rndn(4) != 0 : 0;
        W(intrabc, 0, 2, b.use_intrabc);
    }
    if (b.use_intrabc) {
        b.is_inter = 1;
        b.YMode = 0; b.UVMode = 0; b.motion_mode = 0; b.compound_type = 2;
        b.PaletteSizeY = b.PaletteSizeUV = 0;
        b.interp_filter[0] = b.interp_filter[1] = 3;
        gen_mvstack(mv_calls_m++, b.MiRow, b.MiCol, 0, &b);
        m_assign_mv(0);
    } else {
        b.is_inter = 0;
        int am = IntraModeCtx[b.AvailU ? M[b.MiRow - 1][b.MiCol].ymode : 0];
        int lm = IntraModeCtx[b.AvailL ? M[b.MiRow][b.MiCol - 1].ymode : 0];
        b.YMode = rndn(13);
        wsym(ekf + (am * 5 + lm) * 14, 13, b.YMode);
        m_intra_tail();
    }
}
static void m_inter_frame_mode_info(void)
{
    b.use_intrabc = 0;
    m_ref_nb();
    b.skip = 0;
    m_inter_segment_id(1);
    m_read_skip_mode();
    if (b.skip_mode) b.skip = 1; else m_read_skip();
    if (!fp.seg_preskip) m_inter_segment_id(0);
    b.Lossless = fp.lossless[b.segment_id];
    m_read_cdef();
    m_read_delta_qindex();
    m_read_delta_lf();
    ReadDeltas = 0;
    if (b.skip_mode) b.is_inter = 1;
    else if (seg_active(5)) b.is_inter = fp.feat[b.segment_id][5] != INTRA;
    else if (seg_active(7)) b.is_inter = 1;
    else { b.is_inter = rndn(2); W(is_inter, ctx_is_inter(), 2, b.is_inter); }
    if (b.is_inter) m_inter_block_mode_info();
    else {
        b.RefFrame[0] = INTRA;
        b.RefFrame[1] = NONE_;
        b.YMode = rndn(13);
        W(y_mode, SizeGroup[b.MiSize], 13, b.YMode);
        m_intra_tail();
    }
}

static void m_decode_block(int r, int c, int subSize)
{
    MB keep = b;
    memset(&b, 0, sizeof b);
    /* spec variables persist across blocks: carry the ones a block may not
     * assign (only those that the decoder also keeps in AV1D) */
    b.filter_intra_mode = keep.filter_intra_mode;
    b.use_filter_intra = keep.use_filter_intra;
    b.CflAlphaU = keep.CflAlphaU; b.CflAlphaV = keep.CflAlphaV;
    b.AngleDeltaY = keep.AngleDeltaY; b.AngleDeltaUV = keep.AngleDeltaUV;
    b.UVMode = keep.UVMode;
    memcpy(b.pal_y, keep.pal_y, 16); memcpy(b.pal_u, keep.pal_u, 16); memcpy(b.pal_v, keep.pal_v, 16);
    memcpy(b.Mv, keep.Mv, sizeof b.Mv); memcpy(b.PredMv, keep.PredMv, sizeof b.PredMv);
    b.interp_filter[0] = keep.interp_filter[0]; b.interp_filter[1] = keep.interp_filter[1];
    b.motion_mode = keep.motion_mode; b.interintra = keep.interintra;
    b.interintra_mode = keep.interintra_mode; b.wedge_interintra = keep.wedge_interintra;
    b.wedge_index = keep.wedge_index; b.wedge_sign = keep.wedge_sign;
    b.mask_type = keep.mask_type; b.compound_type = keep.compound_type;
    b.comp_group_idx = keep.comp_group_idx; b.compound_idx = keep.compound_idx;
    b.RefMvIdx = keep.RefMvIdx; b.TxSize = keep.TxSize; b.MvCtx = keep.MvCtx;
    b.NumMvFound = keep.NumMvFound; b.NewMvContext = keep.NewMvContext;
    b.RefMvContext = keep.RefMvContext; b.ZeroMvContext = keep.ZeroMvContext;
    memcpy(b.DrlCtx, keep.DrlCtx, sizeof b.DrlCtx);
    memcpy(b.RefStackMv, keep.RefStackMv, sizeof b.RefStackMv);
    memcpy(b.GlobalMvs, keep.GlobalMvs, sizeof b.GlobalMvs);
    b.NumSamples = keep.NumSamples; b.overlappable = keep.overlappable;
    b.segment_id = keep.segment_id; b.Lossless = keep.Lossless;

    b.MiRow = r; b.MiCol = c; b.MiSize = subSize;
    b.bw4 = N4W[subSize]; b.bh4 = N4H[subSize];
    if (b.bh4 == 1 && (r & 1) == 0) b.HasChroma = 0;
    else if (b.bw4 == 1 && (c & 1) == 0) b.HasChroma = 0;
    else b.HasChroma = fp.planes > 1;
    b.AvailU = is_inside(r - 1, c);
    b.AvailL = is_inside(r, c - 1);
    if (fp.intra) m_intra_frame_mode_info(); else m_inter_frame_mode_info();
    m_palette_tokens();
    m_block_tx_size();
    if (b.skip) {
        for (int plane = 0; plane < 1 + 2 * b.HasChroma; plane++) {
            int sx = plane ? 1 : 0, sy = plane ? 1 : 0;
            for (int i = c >> sx; i < (c + b.bw4) >> sx; i++) aLevel[plane][i] = aDc[plane][i] = 0;
            for (int i = r >> sy; i < (r + b.bh4) >> sy; i++) lLevel[plane][i] = lDc[plane][i] = 0;
        }
    }
    int isc = b.RefFrame[1] > INTRA;
    for (int y = 0; y < b.bh4; y++)
        for (int x = 0; x < b.bw4; x++) {
            MMI *m = &M[r + y][c + x];
            m->ymode = (int8_t)b.YMode;
            if (b.RefFrame[0] == INTRA && b.HasChroma) m->uvmode = (int8_t)b.UVMode;
            m->ref0 = (int8_t)b.RefFrame[0];
            m->ref1 = (int8_t)b.RefFrame[1];
            if (b.is_inter) {
                if (!b.use_intrabc) { m->cgi = (int8_t)b.comp_group_idx; m->cidx = (int8_t)b.compound_idx; }
                m->filt0 = (int8_t)b.interp_filter[0];
                m->filt1 = (int8_t)b.interp_filter[1];
                for (int l = 0; l < 1 + isc; l++) { m->mv[l][0] = (int16_t)b.Mv[l][0]; m->mv[l][1] = (int16_t)b.Mv[l][1]; }
            }
            Mw[r + y][c + x] = 1;
        }
    m_snapshot();
    if (!b.skip) {
        for (int i = 0; i < b.bw4; i++) aLevel[0][c + i] = resid_mark(r, c);
        for (int i = 0; i < b.bh4; i++) lLevel[0][r + i] = resid_mark(r, c);
    }
    for (int y = 0; y < b.bh4; y++)
        for (int x = 0; x < b.bw4; x++) {
            MMI *m = &M[r + y][c + x];
            m->is_inter = (int8_t)b.is_inter; m->skip_mode = (int8_t)b.skip_mode;
            m->skip = (int8_t)b.skip; m->tx = (int8_t)b.TxSize; m->size = (int8_t)b.MiSize;
            m->seg = (int8_t)b.segment_id;
            m->paly = (int8_t)b.PaletteSizeY; m->paluv = (int8_t)b.PaletteSizeUV;
            for (int i = 0; i < b.PaletteSizeY; i++) m->pal[0][i] = b.pal_y[i];
            for (int i = 0; i < b.PaletteSizeUV; i++) m->pal[1][i] = b.pal_u[i];
            for (int i = 0; i < 4; i++) m->dlf[i] = (int8_t)DLF[i];
        }
}

static int part_ctx(int r, int c, int bSize, int au, int al)
{
    int bsl = MiWL2[bSize];
    int above = au && MiWL2[M[r - 1][c].size] < bsl;
    int left = al && MiHL2[M[r][c - 1].size] < bsl;
    return left * 2 + above;
}
static uint16_t *part_cdf(int bsl, int ctx, int *n)
{
    switch (bsl) {
    case 1: *n = 4; return cdfrow(CF_partition_w8, ctx, 4);
    case 2: *n = 10; return cdfrow(CF_partition_w16, ctx, 10);
    case 3: *n = 10; return cdfrow(CF_partition_w32, ctx, 10);
    case 4: *n = 10; return cdfrow(CF_partition_w64, ctx, 10);
    default: *n = 8; return cdfrow(CF_partition_w128, ctx, 8);
    }
}
static void m_decode_partition(int r, int c, int bSize)
{
    if (r >= fp.mi_rows || c >= fp.mi_cols) return;
    int au = is_inside(r - 1, c), al = is_inside(r, c - 1);
    int half = N4W[bSize] >> 1, q = half >> 1;
    int hasRows = (r + half) < fp.mi_rows, hasCols = (c + half) < fp.mi_cols;
    int p, n;
    if (bSize < 3) p = 0;
    else if (hasRows && hasCols) {
        uint16_t *cdf = part_cdf(MiWL2[bSize], part_ctx(r, c, bSize, au, al), &n);
        p = rndn(3) == 0 ? 3 : rndn(n);
        wsym(cdf, n, p);
    } else if (hasCols || hasRows) {
        uint16_t *pc = part_cdf(MiWL2[bSize], part_ctx(r, c, bSize, au, al), &n);
        static const int hm[] = {2, 3, 4, 6, 7, 9}, vm[] = {1, 3, 4, 5, 6, 8};
        const int *m = hasCols ? hm : vm;
        int psum = 0;
        for (int i = 0; i < 6; i++) {
            if (m[i] >= n) continue;
            psum += pc[m[i]] - pc[m[i] - 1];
        }
        uint16_t tmp[3] = { (uint16_t)(32768 - psum), 32768, 0 };
        int s = rndn(2);
        wsym(tmp, 2, s);
        p = s ? 3 : (hasCols ? 1 : 2);
    } else p = 3;
    int sub = PartSub[p][bSize], spl = PartSub[3][bSize];
    switch (p) {
    case 0: m_decode_block(r, c, sub); break;
    case 1: m_decode_block(r, c, sub); if (hasRows) m_decode_block(r + half, c, sub); break;
    case 2: m_decode_block(r, c, sub); if (hasCols) m_decode_block(r, c + half, sub); break;
    case 3:
        m_decode_partition(r, c, sub); m_decode_partition(r, c + half, sub);
        m_decode_partition(r + half, c, sub); m_decode_partition(r + half, c + half, sub);
        break;
    case 4: m_decode_block(r, c, spl); m_decode_block(r, c + half, spl); m_decode_block(r + half, c, sub); break;
    case 5: m_decode_block(r, c, sub); m_decode_block(r + half, c, spl); m_decode_block(r + half, c + half, spl); break;
    case 6: m_decode_block(r, c, spl); m_decode_block(r + half, c, spl); m_decode_block(r, c + half, sub); break;
    case 7: m_decode_block(r, c, sub); m_decode_block(r, c + half, spl); m_decode_block(r + half, c + half, spl); break;
    case 8:
        for (int i = 0; i < 4; i++)
            if (i < 3 || r + q * 3 < fp.mi_rows) m_decode_block(r + q * i, c, sub);
        break;
    default:
        for (int i = 0; i < 4; i++)
            if (i < 3 || c + q * 3 < fp.mi_cols) m_decode_block(r, c + q * i, sub);
        break;
    }
}

/* loop restoration syntax (5.11.57, 5.11.58) */
static int inverse_recenter(int r, int v)
{
    if (v > 2 * r) return v;
    if (v & 1) return r - ((v + 1) >> 1);
    return r + (v >> 1);
}
static int m_subexp_bool(int numSyms, int k)
{
    int i = 0, mk = 0;
    for (;;) {
        int b2 = i ? k + i - 1 : k, a = 1 << b2;
        if (numSyms <= mk + 3 * a) {
            int v = rndn(numSyms - mk);
            wns(numSyms - mk, v);
            return v + mk;
        }
        int more = rndn(2);
        wlit(1, more);
        if (more) { i++; mk += a; }
        else { int v = rndn(a); wlit(b2, v); return v + mk; }
    }
}
static int m_signed_subexp(int low, int high, int k, int r)
{
    int mx = high - low, rr = r - low;
    int v = m_subexp_bool(mx, k), x;
    if ((rr << 1) <= mx) x = inverse_recenter(rr, v);
    else x = mx - 1 - inverse_recenter(mx - 1 - rr, v);
    return x + low;
}
static int count_units(int unit, int size) { return imax((size + (unit >> 1)) / unit, 1); }
static void m_read_lr_unit(int plane, int ur, int uc)
{
    MLRU *u = &mlr[plane][ur][uc];
    int t;
    if (fp.frt[plane] == 1) { int w = rndn(2); W(use_wiener, 0, 2, w); t = w ? 1 : 0; }
    else if (fp.frt[plane] == 2) { int s = rndn(2); W(use_sgrproj, 0, 2, s); t = s ? 2 : 0; }
    else { t = rndn(3); W(restoration_type, 0, 3, t); }
    u->type = (uint8_t)t;
    if (t == 1) {
        for (int pass = 0; pass < 2; pass++) {
            int first = 0;
            if (plane) { first = 1; u->wiener[pass * 3] = 0; }
            for (int j = first; j < 3; j++) {
                int v = m_signed_subexp(WienerMin[j], WienerMax[j] + 1, WienerK[j], RefWien[plane][pass][j]);
                u->wiener[pass * 3 + j] = (int8_t)v;
                RefWien[plane][pass][j] = v;
            }
        }
    } else if (t == 2) {
        int set = rndn(16);
        wlit(4, set);
        u->sgr_set = (uint8_t)set;
        for (int i = 0; i < 2; i++) {
            int v;
            if (SgrRadius[set][i]) v = m_signed_subexp(SgrMin[i], SgrMax[i] + 1, 4, RefSgr[plane][i]);
            else { v = 0; if (i == 1) v = clip3(SgrMin[i], SgrMax[i], 128 - RefSgr[plane][0]); }
            u->xqd[i] = (int16_t)v;
            RefSgr[plane][i] = v;
        }
    }
}
static void m_read_lr(int r, int c, int bSize)
{
    if (fp.intrabc) return;
    int w = N4W[bSize], h = N4H[bSize];
    for (int plane = 0; plane < fp.planes; plane++) {
        if (fp.frt[plane] == 0) continue;
        int sx = plane ? 1 : 0, sy = plane ? 1 : 0, us = fp.lrs[plane];
        int rows = count_units(us, (fp.frame_h + (sy ? 1 : 0)) >> sy);
        int cols = count_units(us, (fp.up_w + (sx ? 1 : 0)) >> sx);
        int rs = (r * (4 >> sy) + us - 1) / us;
        int re = imin(rows, ((r + h) * (4 >> sy) + us - 1) / us);
        int num, den;
        if (fp.superres) { num = (4 >> sx) * fp.denom; den = us * 8; }
        else { num = 4 >> sx; den = us; }
        int cs = (c * num + den - 1) / den;
        int ce = imin(cols, ((c + w) * num + den - 1) / den);
        for (int ur = rs; ur < re; ur++)
            for (int uc = cs; uc < ce; uc++) m_read_lr_unit(plane, ur, uc);
    }
}

/* ------------------------------------------------------- tile driver */
static void m_encode_tile(int tr0, int tr1, int tc0, int tc1)
{
    MRS = tr0; MRE = tr1; MCS = tc0; MCE = tc1;
    CurQ = fp.base_q;
    int cnt;
    const uint16_t *kf = deftab("intra_frame_y_mode", &cnt);
    memcpy(ekf, kf, sizeof ekf);
    ref_init_ctx(ecdf, fp.base_q);
    memset(aLevel, 0, sizeof aLevel); memset(aDc, 0, sizeof aDc);
    memset(aSegPred, 0, sizeof aSegPred);
    for (int i = 0; i < 4; i++) DLF[i] = 0;
    for (int p = 0; p < fp.planes; p++)
        for (int pass = 0; pass < 2; pass++) {
            RefSgr[p][pass] = SgrMid[pass];
            for (int i = 0; i < 3; i++) RefWien[p][pass][i] = WienerMid[i];
        }
    for (int r = MRS; r < MRE; r += 16) {
        memset(lLevel, 0, sizeof lLevel); memset(lDc, 0, sizeof lDc);
        memset(lSegPred, 0, sizeof lSegPred);
        for (int c = MCS; c < MCE; c += 16) {
            ReadDeltas = fp.dq_present;
            mcdef[r >> 4][c >> 4] = -1;
            m_read_lr(r, c, 12);
            m_decode_partition(r, c, 12);
        }
    }
}

static int dec_mi_rows_alloc, dec_mi_stride, dec_cdef_stride;
static uint8_t *dec_prevseg;
static uint8_t *dec_fr;

static void setup_frame(void)
{
    g = xalloc(av1d_size);
    dec_mi_stride = fp.mi_cols + 32;
    dec_mi_rows_alloc = fp.mi_rows + 32;
    P32(mi_stride) = dec_mi_stride;
    P32(mi_rows_alloc) = dec_mi_rows_alloc;
    PPTR(mi) = xalloc((size_t)dec_mi_stride * dec_mi_rows_alloc * 32);
    PPTR(mi_gen) = xalloc((size_t)dec_mi_stride * dec_mi_rows_alloc); /* MI write stamps */
    P32(mi_stamp) = 1;
    for (int p = 0; p < 3; p++) {
        PPTRA(AboveLevelContext, p) = xalloc(dec_mi_stride);
        PPTRA(AboveDcContext, p) = xalloc(dec_mi_stride);
        PPTRA(LeftLevelContext, p) = xalloc(dec_mi_rows_alloc);
        PPTRA(LeftDcContext, p) = xalloc(dec_mi_rows_alloc);
    }
    PPTR(AboveSegPredContext) = xalloc(dec_mi_stride);
    PPTR(LeftSegPredContext) = xalloc(dec_mi_rows_alloc);
    dec_cdef_stride = (fp.mi_cols + 15) / 16 + 2;
    P32(cdef_stride) = dec_cdef_stride;
    PPTR(cdef_idx) = xalloc((size_t)dec_cdef_stride * ((fp.mi_rows + 15) / 16 + 2));
    for (int p = 0; p < 3; p++) {
        A32(lr_stride, p) = 64;
        PPTRA(lr, p) = xalloc(64 * 64 * lru_size);
    }
    cdf_frame = xalloc(cdf_ctx_bytes);
    cdf_tile = xalloc(cdf_ctx_bytes);
    cdf_saved = xalloc(cdf_ctx_bytes);
    PPTR(cdf_frame) = cdf_frame;
    PPTR(cdf_tile) = cdf_tile;
    PPTR(cdf_saved) = cdf_saved;
    ref_init_ctx(cdf_frame, fp.base_q);

    P32(FrameIsIntra) = fp.intra;
    P32(MiRows) = fp.mi_rows; P32(MiCols) = fp.mi_cols;
    P32(base_q_idx) = fp.base_q;
    P32(segmentation_enabled) = fp.seg_en;
    P32(segmentation_update_map) = fp.seg_upd;
    P32(segmentation_temporal_update) = fp.seg_temporal;
    P32(SegIdPreSkip) = fp.seg_preskip;
    P32(LastActiveSegId) = fp.last_seg;
    for (int s = 0; s < 8; s++)
        for (int f = 0; f < 8; f++) {
            P8A(FeatureEnabled, s * 8 + f) = (uint8_t)fp.feat_en[s][f];
            P16A(FeatureData, s * 8 + f) = (int16_t)fp.feat[s][f];
        }
    P32(delta_q_present) = fp.dq_present; P32(delta_q_res) = fp.dq_res;
    P32(delta_lf_present) = fp.dlf_present; P32(delta_lf_res) = fp.dlf_res;
    P32(delta_lf_multi) = fp.dlf_multi;
    P32(CodedLossless) = fp.coded_lossless;
    for (int s = 0; s < 8; s++) P8A(LosslessArray, s) = (uint8_t)fp.lossless[s];
    P32(enable_cdef) = fp.cdef_en; P32(cdef_bits) = fp.cdef_bits;
    P32(allow_intrabc) = fp.intrabc;
    P32(allow_screen_content_tools) = fp.sct;
    P32(enable_filter_intra) = fp.filter_intra;
    P32(TxMode) = fp.tx_mode;
    P32(NumPlanes) = fp.planes;
    P32(subsampling_x) = 1; P32(subsampling_y) = 1;
    P32(BitDepth) = fp.bitdepth;
    for (int p = 0; p < 3; p++) {
        A32(FrameRestorationType, p) = fp.frt[p];
        A32(LoopRestorationSize, p) = fp.lrs[p];
    }
    P32(use_128x128_superblock) = 0;
    P32(reference_select) = fp.ref_select;
    P32(skip_mode_present) = fp.skip_mode_present;
    A32(SkipModeFrame, 0) = fp.skip_mode_frame[0];
    A32(SkipModeFrame, 1) = fp.skip_mode_frame[1];
    P32(enable_dual_filter) = fp.dual;
    P32(interpolation_filter) = fp.interp;
    P32(is_motion_mode_switchable) = fp.mm_switchable;
    P32(force_integer_mv) = fp.force_int;
    P32(allow_high_precision_mv) = fp.hp;
    P32(allow_warped_motion) = fp.warped;
    P32(enable_interintra_compound) = fp.interintra;
    P32(enable_masked_compound) = fp.masked;
    P32(enable_jnt_comp) = fp.jnt;
    P32(enable_order_hint) = fp.order_hint;
    P32(OrderHintBits) = 7;
    P32(OrderHint) = fp.order_hint;
    for (int i = 0; i < 8; i++) {
        A32(OrderHints, i) = fp.order_hints[i];
        A32(GmType, i) = fp.gm[i];
    }
    dec_fr = xalloc(fr_size);
    *(int32_t *)(dec_fr + fr_upscaled_width) = fp.up_w;
    *(int32_t *)(dec_fr + fr_frame_height) = fp.frame_h;
    for (int i = 0; i < 7; i++) A32(ref_frame_idx, i) = i;
    for (int i = 0; i < 8; i++) PPTRA(slot, i) = dec_fr;
    P32(FrameWidth) = fp.frame_w; P32(FrameHeight) = fp.frame_h;
    P32(UpscaledWidth) = fp.up_w;
    P32(use_superres) = fp.superres; P32(SuperresDenom) = fp.denom;
    if (use_prev_seg) {
        dec_prevseg = xalloc((size_t)dec_mi_stride * dec_mi_rows_alloc);
        for (int r = 0; r < fp.mi_rows; r++)
            for (int c = 0; c < fp.mi_cols; c++) dec_prevseg[r * dec_mi_stride + c] = prev_seg[r][c];
        PPTR(PrevSegmentIds) = dec_prevseg;
    } else PPTR(PrevSegmentIds) = NULL;
    P32(disable_cdf_update) = 0;
    P32(disable_frame_end_update_cdf) = 0;
}

static uint8_t tilebuf[1 << 20];
/* Terminates the tile the way the spec's exit process (8.2.4) requires and
 * libaom's od_ec_enc_done does: the code value V (the decoder's SymbolValue,
 * the complement of the stream bits) is chosen inside the final interval
 * [low, low + range) such that the stream bit at trailingBitPosition (=
 * sum of renormalisation shifts D, i.e. bit 14 of the 15 + D bit window) is
 * 1 and every later stream bit is 0. */
static size_t finish_tile(void)
{
    uint64_t bitpos = *(uint64_t *)(enc + 16);
    uint64_t low = *(uint64_t *)(enc + 24);
    uint32_t range = *(uint32_t *)(enc + 32);
    uint32_t pending = *(uint32_t *)(enc + 36);
    if (pending < 15) { fprintf(stderr, "encoder window\n"); exit(1); }
    /* X: multiple of 2^15 with X + 2^14 in (low, low + range] */
    uint64_t x = low + 1 >= (1u << 14) ? ((low + 1 - (1u << 14) + (1u << 15) - 1) >> 15) << 15 : 0;
    if (!(x + (1u << 14) > low && x + (1u << 14) <= low + range)) {
        fprintf(stderr, "termination value\n");
        exit(1);
    }
    uint64_t d = bitpos + pending - 15;
    size_t n = (size_t)(d / 8 + 1);
    memcpy(tilebuf, ebuf, (size_t)(bitpos + 7) / 8);
    memset(tilebuf + bitpos / 8 + 1, 0, n + 8 - (bitpos / 8 + 1));
    uint64_t pos = bitpos;
    for (int i = (int)pending - 1; i >= 14; i--, pos++) {
        int bit = i == 14 ? 1 : !((x >> i) & 1);
        uint8_t m = (uint8_t)(0x80u >> (pos & 7));
        if (bit) tilebuf[pos / 8] |= m; else tilebuf[pos / 8] &= (uint8_t)~m;
    }
    if (pos != d + 1) { fprintf(stderr, "termination position\n"); exit(1); }
    /* clear the rest of the final byte */
    if (pos & 7) tilebuf[pos / 8] &= (uint8_t)(0xFF00u >> (pos & 7));
    return n;
}

static void compare_frame(const char *name)
{
    uint8_t *mi = PPTR(mi);
    int bad = 0;
    CHECK(ndsnap == nmsnap, "%s: %d decoded blocks, model %d", name, ndsnap, nmsnap);
    for (int i = 0; i < ndsnap && i < nmsnap && bad < 5; i++)
        if (memcmp(&dsnap[i], &msnap[i], sizeof(SNAP))) {
            const int *x = (const int *)&dsnap[i], *y = (const int *)&msnap[i];
            int k = 0;
            while (x[k] == y[k]) k++;
            CHECK(0, "%s: block %d (r%d c%d size %d) snapshot word %d: dec %d model %d",
                  name, i, msnap[i].MiRow, msnap[i].MiCol, msnap[i].MiSize, k, x[k], y[k]);
            bad++;
        }
    for (int r = 0; r < MMAX && bad < 10; r++)
        for (int c = 0; c < MMAX && bad < 10; c++) {
            if (!Mw[r][c]) continue;
            uint8_t *d = mi + ((size_t)r * dec_mi_stride + c) * 32;
            MMI *m = &M[r][c];
            int ok = d[mi_size] == (uint8_t)m->size && d[mi_y_mode] == (uint8_t)m->ymode &&
                d[mi_uv_mode] == (uint8_t)m->uvmode && d[mi_is_inter] == (uint8_t)m->is_inter &&
                d[mi_skip] == (uint8_t)m->skip && d[mi_skip_mode] == (uint8_t)m->skip_mode &&
                d[mi_segment_id] == (uint8_t)m->seg && d[mi_tx_size] == (uint8_t)m->tx &&
                d[mi_inter_tx_size] == (uint8_t)m->itx && d[mi_pal_y] == (uint8_t)m->paly &&
                d[mi_pal_uv] == (uint8_t)m->paluv && (int8_t)d[mi_ref0] == m->ref0 &&
                (int8_t)d[mi_ref1] == m->ref1 && d[mi_filt0] == (uint8_t)m->filt0 &&
                d[mi_filt1] == (uint8_t)m->filt1 && d[mi_comp_group_idx] == (uint8_t)m->cgi &&
                d[mi_compound_idx] == (uint8_t)m->cidx &&
                !memcmp(d + mi_delta_lf, m->dlf, 4) && !memcmp(d + mi_mv0, m->mv[0], 4) &&
                !memcmp(d + mi_mv1, m->mv[1], 4);
            if (!ok) { CHECK(0, "%s: MI[%d][%d] differs", name, r, c); bad++; }
        }
    int8_t *cd = PPTR(cdef_idx);
    for (int r = 0; r < (fp.mi_rows + 15) / 16; r++)
        for (int c = 0; c < (fp.mi_cols + 15) / 16; c++)
            CHECK(cd[r * dec_cdef_stride + c] == mcdef[r][c], "%s: cdef_idx[%d][%d] %d vs %d",
                  name, r, c, cd[r * dec_cdef_stride + c], mcdef[r][c]);
    for (int p = 0; p < 3; p++) {
        uint8_t *lr = PPTRA(lr, p);
        for (int ur = 0; ur < 64; ur++)
            for (int uc = 0; uc < 64; uc++) {
                uint8_t *d = lr + (ur * 64 + uc) * lru_size;
                MLRU *m = &mlr[p][ur][uc];
                int ok = d[0] == m->type && d[1] == m->sgr_set && !memcmp(d + 2, m->wiener, 6) &&
                         !memcmp(d + 8, m->xqd, 4);
                if (!ok && bad < 12) { CHECK(0, "%s: LR plane %d unit %d,%d", name, p, ur, uc); bad++; }
            }
    }
    CHECK(!memcmp(PPTRA(AboveLevelContext, 0), aLevel[0], fp.mi_cols), "%s: AboveLevelContext", name);
    CHECK(!memcmp(PPTRA(LeftLevelContext, 0), lLevel[0], fp.mi_rows), "%s: LeftLevelContext", name);
    CHECK(!memcmp(PPTR(AboveSegPredContext), aSegPred, fp.mi_cols), "%s: AboveSegPredContext", name);
    CHECK(!memcmp(PPTR(LeftSegPredContext), lSegPred, fp.mi_rows), "%s: LeftSegPredContext", name);
    CHECK(P32(CurrentQIndex) == CurQ, "%s: CurrentQIndex %d vs %d", name, P32(CurrentQIndex), CurQ);
    for (int i = 0; i < 4; i++) CHECK(A32(DeltaLF, i) == DLF[i], "%s: DeltaLF[%d]", name, i);
    for (int p = 0; p < fp.planes; p++)
        for (int i = 0; i < 2; i++) {
            CHECK(A32(RefSgrXqd, p * 2 + i) == RefSgr[p][i], "%s: RefSgrXqd", name);
            for (int j = 0; j < 3; j++)
                CHECK(A32(RefLrWiener, (p * 2 + i) * 3 + j) == RefWien[p][i][j], "%s: RefLrWiener", name);
        }
}

/* tile t (TileNum) of n bytes through av1_decode_sb_row, superblock row by
 * superblock row, in an AV1TS slot holding the context's tile CDFs and
 * above contexts -> the first nonzero status, or 0 */
static uint64_t decode_tile(int t, const uint8_t *data, size_t n)
{
    struct {
        const uint8_t *data;
        uint64_t size;
        uint32_t num, pad;
    } rec = {data, n, (uint32_t)t, 0};
    _Static_assert(sizeof rec == 24, "AV1_TILE_REC");
    uint8_t *ts = xalloc(av1ts_size);
    *(void **)(ts + av1ts_cdf) = PPTR(cdf_tile);
    memcpy(ts + av1ts_above, g + off_AboveLevelContext, 7 * sizeof(void *));
    int sb4 = P32(use_128x128_superblock) ? 32 : 16;
    int tr = t / P32(TileCols);
    uint64_t st = 0;
    for (int r = A32(MiRowStarts, tr); !st && r < A32(MiRowStarts, tr + 1); r += sb4)
        st = t_call(g, av1_decode_sb_row, (uint64_t)(uintptr_t)&rec, (uint64_t)r,
                    (uint64_t)(uintptr_t)ts, NULL);
    free(ts);
    return st;
}

/* run one frame: all tiles (tile columns at tileColStarts) */
static void run_frame(const char *name, int ntc, const int *colStarts, int update_tile)
{
    memset(M, 0, sizeof M); memset(Mw, 0, sizeof Mw);
    memset(mlr, 0, sizeof mlr); memset(mcdef, 0, sizeof mcdef);
    memset(&b, 0, sizeof b);
    memset(mColorMapY, 0, sizeof mColorMapY); memset(mColorMapUV, 0, sizeof mColorMapUV);
    memset(aLevel, 0, sizeof aLevel); memset(lLevel, 0, sizeof lLevel);
    ndsnap = nmsnap = nresidual = mv_calls_d = mv_calls_m = 0;
    setup_frame();
    P32(TileCols) = ntc; P32(TileRows) = 1;
    for (int i = 0; i <= ntc; i++) A32(MiColStarts, i) = colStarts[i];
    A32(MiRowStarts, 0) = 0; A32(MiRowStarts, 1) = fp.mi_rows;
    P32(context_update_tile_id) = update_tile;
    uint16_t *saved_model = xalloc(cdf_ctx_bytes);
    for (int t = 0; t < ntc; t++) {
        av1_ec_enc_init(enc, ebuf, sizeof ebuf);
        m_encode_tile(0, fp.mi_rows, colStarts[t], colStarts[t + 1]);
        size_t n = finish_tile();
        if (t == update_tile) memcpy(saved_model, ecdf, cdf_ctx_bytes);
        uint64_t st = decode_tile(t, tilebuf, n);
        CHECK(st == 0, "%s: tile %d status %d", name, t, (int)st);
        CHECK(!memcmp(cdf_tile, ecdf, cdf_end), "%s: tile %d adapted CDFs differ", name, t);
    }
    CHECK(!memcmp(cdf_saved, saved_model, cdf_end), "%s: saved CDFs differ", name);
    compare_frame(name);
    for (int i = 0; i < nmsnap; i++) {
        const SNAP *m = &msnap[i];
        cov[COV_INTRABC] += m->use_intrabc;
        cov[COV_PAL_Y] += m->PaletteSizeY > 0;
        cov[COV_PAL_UV] += m->PaletteSizeUV > 0;
        cov[COV_CFL] += !m->is_inter && m->UVMode == 13;
        cov[COV_FILTER] += !m->is_inter && m->use_filter_intra;
        cov[COV_ANGLE] += !m->is_inter && m->AngleDeltaY != 0;
        cov[COV_INTER] += m->is_inter && !m->use_intrabc;
        cov[COV_COMPOUND] += m->RefFrame[1] > 0;
        cov[COV_SKIP_MODE] += m->skip_mode;
        cov[COV_INTERINTRA] += m->is_inter && m->RefFrame[1] == 0;
        cov[COV_OBMC] += m->is_inter && m->motion_mode == 1;
        cov[COV_WARP] += m->is_inter && m->motion_mode == 2;
        cov[COV_WEDGE] += m->RefFrame[1] > 0 && m->compound_type == 0;
        cov[COV_DIFFWTD] += m->RefFrame[1] > 0 && m->compound_type == 1;
        cov[COV_DISTANCE] += m->RefFrame[1] > 0 && m->compound_type == 4;
        cov[COV_NEWMV] += m->is_inter && (m->YMode == NEWMV || m->YMode == NEW_NEWMV);
        cov[COV_DUALF] += m->is_inter && m->interp_filter[0] != m->interp_filter[1];
        cov[COV_LOSSLESS] += m->Lossless;
        cov[COV_INTRA_IN_INTER] += !fp.intra && !m->is_inter;
    }
}

/* ------------------------------------------------------------ scenarios */
static void base_intra(int cols, int rows)
{
    memset(&fp, 0, sizeof fp);
    fp.intra = 1; fp.mi_cols = cols; fp.mi_rows = rows;
    fp.frame_w = fp.up_w = cols * 4; fp.frame_h = rows * 4;
    fp.planes = 3; fp.bitdepth = 8; fp.tx_mode = 2; fp.base_q = 100;
    fp.skip_mode_frame[1] = -1;
    use_prev_seg = 0;
}

static void scenario_intra(uint32_t seed)
{
    rng_state = seed;
    base_intra(24, 16);
    fp.seg_en = 1; fp.seg_upd = 1; fp.last_seg = 5; fp.lossless[3] = 1;
    fp.dq_present = 1; fp.dq_res = 1; fp.dlf_present = 1; fp.dlf_multi = 1;
    fp.cdef_en = 1; fp.cdef_bits = 2; fp.sct = 1; fp.filter_intra = 1;
    fp.frt[0] = 3; fp.frt[1] = 1; fp.frt[2] = 2;
    fp.lrs[0] = 64; fp.lrs[1] = 32; fp.lrs[2] = 32;
    static const int cs[] = { 0, 16, 24 };
    run_frame("intra 2 tiles", 2, cs, 1);
}

static void scenario_intra10(uint32_t seed)
{
    rng_state = seed;
    base_intra(20, 12);
    fp.bitdepth = 10; fp.base_q = 10;
    fp.seg_en = 1; fp.seg_upd = 1; fp.seg_preskip = 1; fp.last_seg = 7;
    fp.feat_en[2][6] = 1;                       /* SEG_LVL_SKIP */
    fp.dq_present = 1; fp.dlf_present = 1; fp.dlf_res = 2;
    fp.sct = 1; fp.filter_intra = 1; fp.tx_mode = 1;
    fp.frt[0] = 1; fp.lrs[0] = 32; fp.superres = 0;
    static const int cs[] = { 0, 20 };
    run_frame("intra 10-bit preskip", 1, cs, 0);
}

static void scenario_intrabc(uint32_t seed)
{
    rng_state = seed;
    base_intra(96, 32);
    fp.intrabc = 1; fp.sct = 1; fp.force_int = 1;
    fp.cdef_en = 1; fp.cdef_bits = 3;           /* ignored: allow_intrabc */
    static const int cs[] = { 0, 96 };
    run_frame("intrabc", 1, cs, 0);
}

static void base_inter(int cols, int rows)
{
    memset(&fp, 0, sizeof fp);
    fp.intra = 0; fp.mi_cols = cols; fp.mi_rows = rows;
    fp.frame_w = fp.up_w = cols * 4; fp.frame_h = rows * 4;
    fp.planes = 3; fp.bitdepth = 8; fp.tx_mode = 2; fp.base_q = 140;
    fp.order_hint = 20;
    static const int oh[8] = { 0, 18, 16, 12, 8, 24, 22, 30 };
    for (int i = 0; i < 8; i++) fp.order_hints[i] = oh[i];
    use_prev_seg = 0;
}

static void scenario_inter(uint32_t seed)
{
    rng_state = seed;
    base_inter(32, 24);
    fp.seg_en = 1; fp.seg_upd = 1; fp.seg_temporal = 1; fp.last_seg = 6;
    use_prev_seg = 1;
    for (int r = 0; r < MMAX * 2; r++)
        for (int c = 0; c < MMAX * 2; c++) prev_seg[r][c] = (uint8_t)rndn(7);
    fp.dq_present = 1; fp.dlf_present = 1; fp.dlf_multi = 1;
    fp.cdef_en = 1; fp.cdef_bits = 1;
    fp.ref_select = 1; fp.skip_mode_present = 1;
    fp.skip_mode_frame[0] = LAST; fp.skip_mode_frame[1] = BWDREF;
    fp.interp = 4; fp.dual = 1; fp.mm_switchable = 1; fp.warped = 1;
    fp.interintra = 1; fp.masked = 1; fp.jnt = 1; fp.hp = 1;
    static const int gm[8] = { 0, 2, 1, 0, 1, 0, 3, 1 };
    for (int i = 0; i < 8; i++) fp.gm[i] = gm[i];
    fp.sct = 1; fp.filter_intra = 1;
    static const int cs[] = { 0, 16, 32 };
    run_frame("inter 2 tiles", 2, cs, 0);
}

static void scenario_inter_seg(uint32_t seed)
{
    rng_state = seed;
    base_inter(20, 20);
    fp.seg_en = 1; fp.seg_upd = 1; fp.seg_preskip = 1; fp.last_seg = 3;
    fp.feat_en[1][5] = 1; fp.feat[1][5] = LAST2;      /* SEG_LVL_REF_FRAME */
    fp.feat_en[2][7] = 1;                             /* SEG_LVL_GLOBALMV */
    fp.feat_en[3][5] = 1; fp.feat[3][5] = INTRA;
    fp.interp = 2; fp.force_int = 1; fp.tx_mode = 1;
    fp.mm_switchable = 1; fp.interintra = 1; fp.jnt = 0; fp.masked = 0;
    fp.gm[1] = 1; fp.gm[4] = 2;
    static const int cs[] = { 0, 20 };
    run_frame("inter segment features", 1, cs, 0);
}

static void test_exit_symbol_checks(void)
{
    rng_state = 77;
    base_intra(8, 8);
    memset(M, 0, sizeof M); memset(Mw, 0, sizeof Mw);
    memset(&b, 0, sizeof b);
    setup_frame();
    P32(TileCols) = 1;
    A32(MiColStarts, 0) = 0; A32(MiColStarts, 1) = 8;
    A32(MiRowStarts, 0) = 0; A32(MiRowStarts, 1) = 8;
    av1_ec_enc_init(enc, ebuf, sizeof ebuf);
    m_encode_tile(0, 8, 0, 8);
    size_t n = finish_tile();
    static uint8_t bad[1 << 16];
    /* padding byte after the trailing bit must be zero */
    memcpy(bad, tilebuf, n);
    bad[n] = 0x01;
    uint64_t st = decode_tile(0, bad, n + 1);
    CHECK(st == 3, "nonzero padding: status %d, want AV1_EFORMAT", (int)st);
    /* a valid tile with an extra zero byte of padding is accepted */
    bad[n] = 0;
    st = decode_tile(0, bad, n + 1);
    CHECK(st == 0, "zero padding byte: status %d", (int)st);
    /* the exact tile decodes */
    st = decode_tile(0, tilebuf, n);
    CHECK(st == 0, "exact tile: status %d", (int)st);
    /* truncated tile: bits missing -> AV1_EBOUNDS or a failed trailing check */
    if (n > 4) {
        st = decode_tile(0, tilebuf, n - 3);
        CHECK(st == 2 || st == 3 || st == 8, "truncated tile: status %d", (int)st);
    }
}

int main(void)
{
    parse_defaults();
    g = xalloc(av1d_size);
    cdf_frame = xalloc(cdf_ctx_bytes);
    cdf_tile = xalloc(cdf_ctx_bytes);
    cdf_saved = xalloc(cdf_ctx_bytes);
    PPTR(cdf_frame) = cdf_frame;
    PPTR(cdf_tile) = cdf_tile;
    PPTR(cdf_saved) = cdf_saved;
    rng_state = 1;
    test_cdf_lifecycle();
    ecdf = xalloc(cdf_ctx_bytes);
    for (uint32_t s = 1; s <= 6; s++) {
        scenario_intra(s * 101);
        scenario_intra10(s * 103);
        scenario_intrabc(s * 107);
        scenario_inter(s * 109);
        scenario_inter_seg(s * 113);
    }
    test_exit_symbol_checks();
    for (int i = 0; i < COV_N; i++) {
        CHECK(cov[i] > 0, "no decoded block exercised %s", cov_name[i]);
    }
    if (failures) {
        fprintf(stderr, "av1_block_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av1_block_test: ok\n");
    return 0;
}

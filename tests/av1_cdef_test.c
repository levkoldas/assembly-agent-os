/* av1_cdef_test.c - independent reference check for the AV1 CDEF kernels.
 *
 * The reference is a direct transcription of AV1 sections 7.15.2 (direction
 * search) and 7.15.3 (deringing filter), including the filter-region
 * availability rule.  It shares no code with the assembly.  Randomized
 * planes exercise 8/10-bit, luma/chroma, both subsampling modes, skipped
 * blocks, zero strengths, both tap parities and unavailable border taps;
 * every direction is required to occur.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CDD_SRC 0
#define CDD_STRIDE 8
#define CDD_X0 12
#define CDD_Y0 16
#define CDD_BITDEPTH 20
#define CDD_DIR 24
#define CDD_VAR 32

#define CDF_SRC_Y 0
#define CDF_SRC_U 8
#define CDF_SRC_V 16
#define CDF_DST_Y 24
#define CDF_DST_U 32
#define CDF_DST_V 40
#define CDF_STRIDE_Y 48
#define CDF_STRIDE_U 52
#define CDF_STRIDE_V 56
#define CDF_BITDEPTH 60
#define CDF_SUBX 64
#define CDF_SUBY 68
#define CDF_NUMPLANES 72
#define CDF_R 76
#define CDF_C 80
#define CDF_DIR 84
#define CDF_PRI_Y 88
#define CDF_SEC_Y 92
#define CDF_PRI_UV 96
#define CDF_SEC_UV 100
#define CDF_DAMP_Y 104
#define CDF_DAMP_UV 108
#define CDF_SKIP 112
#define CDF_MI_COL_START 116
#define CDF_MI_ROW_START 120
#define CDF_MI_COL_END 124
#define CDF_MI_ROW_END 128

struct dr {
    uint64_t src;
    uint32_t stride, x0, y0, bitdepth;
    uint64_t dir, var;
};

struct fr {
    uint64_t src_y, src_u, src_v, dst_y, dst_u, dst_v;
    uint32_t stride_y, stride_u, stride_v, bitdepth, subx, suby, numplanes;
    uint32_t r, c, dir;
    int32_t pri_y, sec_y, pri_uv, sec_uv, damp_y, damp_uv;
    uint32_t skip, mi_col_start, mi_row_start, mi_col_end, mi_row_end;
    uint32_t ydir;
};

extern int av1_cdef_direction(struct dr *);
extern int av1_cdef_filter(struct fr *);
extern int av1_cdef_block(void *record);
extern int av1_cdef_frame(void *record);

static int failures;
static int cov_dir[8];
static int cov_nofilter_tap, cov_skip, cov_pri_zero, cov_uv_pri_zero;
static int cov_plane[3], cov_bd[2], cov_sub[2];

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            printf("FAIL: ");                                                  \
            printf(__VA_ARGS__);                                               \
            printf("\n");                                                      \
            failures++;                                                        \
        }                                                                      \
    } while (0)

static int clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static int abs_i(int v)
{
    return v < 0 ? -v : v;
}

static int floor_log2(int v)
{
    int r = 0;
    while (v >>= 1)
        r++;
    return r;
}

static const int uv_dir[2][2][8] = {
    {{0, 1, 2, 3, 4, 5, 6, 7}, {1, 2, 2, 2, 3, 4, 6, 0}},
    {{7, 0, 2, 4, 5, 6, 6, 6}, {0, 1, 2, 3, 4, 5, 6, 7}},
};
static const int directions[8][2][2] = {
    {{-1, 1}, {-2, 2}}, {{0, 1}, {-1, 2}}, {{0, 1}, {0, 2}},
    {{0, 1}, {1, 2}},   {{1, 1}, {2, 2}},  {{1, 0}, {2, 1}},
    {{1, 0}, {2, 0}},   {{1, 0}, {2, -1}},
};
static const int pri_taps[2][2] = {{4, 2}, {3, 3}};
static const int sec_taps[2][2] = {{2, 1}, {2, 1}};
static const int div_table[9] = {0, 840, 420, 280, 210, 168, 140, 120, 105};

static void ref_direction(const uint16_t *src, int stride, int x0, int y0,
                          int bd, int *dir_out, uint32_t *var_out)
{
    int partial[8][15];
    int64_t cost[8];
    int64_t best_cost = 0;
    int ydir = 0;
    int i, j, k;
    int64_t var;

    memset(partial, 0, sizeof(partial));
    memset(cost, 0, sizeof(cost));
    for (i = 0; i < 8; i++) {
        for (j = 0; j < 8; j++) {
            int x = (src[(size_t)(y0 + i) * stride + (size_t)(x0 + j)] >>
                     (bd - 8)) -
                    128;
            partial[0][i + j] += x;
            partial[1][i + j / 2] += x;
            partial[2][i] += x;
            partial[3][3 + i - j / 2] += x;
            partial[4][7 + i - j] += x;
            partial[5][3 - i / 2 + j] += x;
            partial[6][j] += x;
            partial[7][i / 2 + j] += x;
        }
    }
    for (i = 0; i < 8; i++) {
        cost[2] += (int64_t)partial[2][i] * partial[2][i];
        cost[6] += (int64_t)partial[6][i] * partial[6][i];
    }
    cost[2] *= div_table[8];
    cost[6] *= div_table[8];
    for (i = 0; i < 7; i++) {
        cost[0] += ((int64_t)partial[0][i] * partial[0][i] +
                    (int64_t)partial[0][14 - i] * partial[0][14 - i]) *
                   div_table[i + 1];
        cost[4] += ((int64_t)partial[4][i] * partial[4][i] +
                    (int64_t)partial[4][14 - i] * partial[4][14 - i]) *
                   div_table[i + 1];
    }
    cost[0] += (int64_t)partial[0][7] * partial[0][7] * div_table[8];
    cost[4] += (int64_t)partial[4][7] * partial[4][7] * div_table[8];
    for (i = 1; i < 8; i += 2) {
        for (j = 0; j <= 4; j++)
            cost[i] += (int64_t)partial[i][3 + j] * partial[i][3 + j];
        cost[i] *= div_table[8];
        for (j = 0; j < 3; j++)
            cost[i] += ((int64_t)partial[i][j] * partial[i][j] +
                        (int64_t)partial[i][10 - j] * partial[i][10 - j]) *
                       div_table[2 * j + 2];
    }
    for (k = 0; k < 8; k++) {
        if (cost[k] > best_cost) {
            best_cost = cost[k];
            ydir = k;
        }
    }
    var = (best_cost - cost[(ydir + 4) & 7]) >> 10;
    *dir_out = ydir;
    *var_out = (uint32_t)var;
}

struct fetch_ctx {
    const uint16_t *src;
    int stride, subx, suby;
    int row_start, row_end, col_start, col_end;
};

static int cdef_fetch(const struct fetch_ctx *f, int x, int y, int dir, int k,
                      int sign, int *out)
{
    int yy = y + sign * directions[dir][k][0];
    int xx = x + sign * directions[dir][k][1];
    int cr = (yy << f->suby) >> 2;
    int cc = (xx << f->subx) >> 2;
    if (cr < f->row_start || cr >= f->row_end)
        return 0;
    if (cc < f->col_start || cc >= f->col_end)
        return 0;
    *out = f->src[(size_t)yy * f->stride + (size_t)xx];
    return 1;
}

static int constrain(int diff, int threshold, int damping)
{
    int adj, sign, shifted;
    if (!threshold)
        return 0;
    adj = damping - floor_log2(threshold);
    if (adj < 0)
        adj = 0;
    sign = diff < 0 ? -1 : 1;
    shifted = abs_i(diff) >> adj;
    return sign * clip3(0, abs_i(diff), threshold - shifted);
}

static void ref_filter(const struct fr *f)
{
    int plane;
    int coeff_shift = (int)f->bitdepth - 8;
    for (plane = 0; plane < (int)f->numplanes; plane++) {
        const uint16_t *src;
        uint16_t *dst;
        int stride, subx, suby, pri, sec, damp, dir;
        int x0, y0, w, h, i, j, k, sign, off;
        struct fetch_ctx fc;

        if (plane == 0) {
            src = (const uint16_t *)(uintptr_t)f->src_y;
            dst = (uint16_t *)(uintptr_t)f->dst_y;
            stride = (int)f->stride_y;
            subx = suby = 0;
            pri = f->pri_y;
            sec = f->sec_y;
            damp = f->damp_y;
            dir = (int)f->dir;
        } else {
            src = (const uint16_t *)(uintptr_t)(plane == 1 ? f->src_u : f->src_v);
            dst = (uint16_t *)(uintptr_t)(plane == 1 ? f->dst_u : f->dst_v);
            stride = (int)(plane == 1 ? f->stride_u : f->stride_v);
            subx = (int)f->subx;
            suby = (int)f->suby;
            pri = f->pri_uv;
            sec = f->sec_uv;
            damp = f->damp_uv;
            dir = pri == 0 ? 0 : uv_dir[subx][suby][f->ydir];
        }
        cov_plane[plane]++;
        if (pri == 0)
            cov_pri_zero++;
        if (plane > 0 && f->pri_uv == 0)
            cov_uv_pri_zero++;

        x0 = ((int)f->c * 4) >> subx;
        y0 = ((int)f->r * 4) >> suby;
        w = 8 >> subx;
        h = 8 >> suby;
        if (f->skip) {
            cov_skip++;
            for (i = 0; i < h; i++)
                for (j = 0; j < w; j++)
                    dst[(size_t)(y0 + i) * stride + (size_t)(x0 + j)] =
                        src[(size_t)(y0 + i) * stride + (size_t)(x0 + j)];
            continue;
        }
        fc.src = src;
        fc.stride = stride;
        fc.subx = subx;
        fc.suby = suby;
        fc.row_start = (int)f->mi_row_start;
        fc.row_end = (int)f->mi_row_end;
        fc.col_start = (int)f->mi_col_start;
        fc.col_end = (int)f->mi_col_end;

        for (i = 0; i < h; i++) {
            for (j = 0; j < w; j++) {
                int x = src[(size_t)(y0 + i) * stride + (size_t)(x0 + j)];
                int max = x, min = x, sum = 0;
                for (k = 0; k < 2; k++) {
                    for (sign = -1; sign <= 1; sign += 2) {
                        int p;
                        if (cdef_fetch(&fc, x0 + j, y0 + i, dir, k, sign, &p)) {
                            sum += pri_taps[(pri >> coeff_shift) & 1][k] *
                                   constrain(p - x, pri, damp);
                            if (p > max)
                                max = p;
                            if (p < min)
                                min = p;
                        } else {
                            cov_nofilter_tap++;
                        }
                        for (off = -2; off <= 2; off += 4) {
                            int s;
                            if (cdef_fetch(&fc, x0 + j, y0 + i,
                                           (dir + off) & 7, k, sign, &s)) {
                                sum += sec_taps[(pri >> coeff_shift) & 1][k] *
                                       constrain(s - x, sec, damp);
                                if (s > max)
                                    max = s;
                                if (s < min)
                                    min = s;
                            } else {
                                cov_nofilter_tap++;
                            }
                        }
                    }
                }
                dst[(size_t)(y0 + i) * stride + (size_t)(x0 + j)] =
                    (uint16_t)clip3(min, max,
                                    x + ((8 + sum - (sum < 0)) >> 4));
            }
        }
    }
}

static uint32_t rng_state = 0x243f6a88u;

static uint32_t rnd(void)
{
    uint32_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng_state = x;
    return x;
}

static void fill(uint16_t *p, size_t n, int bd)
{
    size_t i;
    int max = (1 << bd) - 1;
    for (i = 0; i < n; i++)
        p[i] = (uint16_t)(rnd() % (uint32_t)(max + 1));
}

static void test_direction(void)
{
    enum { W = 40, H = 40 };
    uint16_t *src = malloc((size_t)W * H * sizeof(uint16_t));
    int n;
    CHECK(src != NULL, "direction allocation");
    if (!src)
        return;
    for (n = 0; n < 400; n++) {
        int bd = (n & 1) ? 10 : 8;
        int x0 = (int)(rnd() % (W - 8));
        int y0 = (int)(rnd() % (H - 8));
        struct dr d;
        int ref_dir = 0, got_dir = -1;
        uint32_t ref_var = 0, got_var = 0xdeadbeefu;

        fill(src, (size_t)W * H, bd);
        if ((n % 5) == 0)
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                    src[y * W + x] = (uint16_t)(((x + y) & 1)
                                                    ? (1 << bd) - 1
                                                    : 0);
        ref_direction(src, W, x0, y0, bd, &ref_dir, &ref_var);

        memset(&d, 0, sizeof(d));
        d.src = (uint64_t)(uintptr_t)src;
        d.stride = W;
        d.x0 = (uint32_t)x0;
        d.y0 = (uint32_t)y0;
        d.bitdepth = (uint32_t)bd;
        d.dir = (uint64_t)(uintptr_t)&got_dir;
        d.var = (uint64_t)(uintptr_t)&got_var;
        CHECK(av1_cdef_direction(&d) == 0, "direction rejected n=%d", n);
        CHECK(got_dir == ref_dir && got_var == ref_var,
              "direction mismatch n=%d bd=%d x=%d y=%d got=(%d,%u) "
              "ref=(%d,%u)",
              n, bd, x0, y0, got_dir, got_var, ref_dir, ref_var);
        if (got_dir >= 0 && got_dir < 8)
            cov_dir[got_dir]++;

        /* Invalid records. */
        d.src = 0;
        CHECK(av1_cdef_direction(&d) == 1, "null source accepted");
        d.src = (uint64_t)(uintptr_t)src;
        d.bitdepth = 12;
        CHECK(av1_cdef_direction(&d) == 1, "bad depth accepted");
        d.bitdepth = (uint32_t)bd;
        d.var = 0;
        CHECK(av1_cdef_direction(&d) == 1, "null var accepted");
        CHECK(av1_cdef_direction(NULL) == 1, "null record accepted");
    }
    free(src);
}

static void test_filter(void)
{
    enum { LW = 48, LH = 48, CW = 24, CH = 24 };
    uint16_t *sy = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *su = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *sv = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *ry = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *ru = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *rv = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *ay = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *au = malloc((size_t)LW * LH * sizeof(uint16_t));
    uint16_t *av = malloc((size_t)LW * LH * sizeof(uint16_t));
    int n;
    CHECK(sy && su && sv && ry && ru && rv && ay && au && av,
          "filter allocation");
    if (!sy || !su || !sv || !ry || !ru || !rv || !ay || !au || !av)
        return;

    for (n = 0; n < 3000; n++) {
        int bd = (n & 1) ? 10 : 8;
        int sub = (n & 2) ? 1 : 0;
        int num = (n % 7 == 0) ? 1 : 3;
        int max = (1 << bd) - 1;
        int coeff_shift = bd - 8;
        struct fr f;
        int r = (int)(rnd() % (LH / 4 - 6));
        int c = (int)(rnd() % (LW / 4 - 6));
        int row_start, row_end, col_start, col_end;
        size_t chroma_n = sub ? (size_t)CW * CH : (size_t)LW * LH;

        fill(sy, (size_t)LW * LH, bd);
        fill(su, chroma_n, bd);
        fill(sv, chroma_n, bd);
        for (size_t i = 0; i < (size_t)LW * LH; i++)
            ry[i] = ay[i] = (uint16_t)max;
        for (size_t i = 0; i < chroma_n; i++) {
            ru[i] = au[i] = (uint16_t)max;
            rv[i] = av[i] = (uint16_t)max;
        }

        /* Region contains the whole 8x8 block, and is inside the frame. */
        row_start = r - (int)(rnd() % 2);
        col_start = c - (int)(rnd() % 2);
        if (row_start < 0)
            row_start = 0;
        if (col_start < 0)
            col_start = 0;
        row_end = r + 2 + (int)(rnd() % 4);
        col_end = c + 2 + (int)(rnd() % 4);
        if (row_end > LH / 4)
            row_end = LH / 4;
        if (col_end > LW / 4)
            col_end = LW / 4;

        memset(&f, 0, sizeof(f));
        f.src_y = (uint64_t)(uintptr_t)sy;
        f.src_u = (uint64_t)(uintptr_t)su;
        f.src_v = (uint64_t)(uintptr_t)sv;
        f.stride_y = LW;
        f.stride_u = f.stride_v = sub ? CW : LW;
        f.bitdepth = (uint32_t)bd;
        f.subx = f.suby = (uint32_t)sub;
        f.numplanes = (uint32_t)num;
        f.r = (uint32_t)r;
        f.c = (uint32_t)c;
        f.dir = rnd() % 8;
        f.ydir = rnd() % 8;
        f.pri_y = (int32_t)((rnd() % 16) << coeff_shift);
        f.sec_y = (int32_t)((rnd() % 5) << coeff_shift);
        f.pri_uv = (int32_t)((rnd() % 16) << coeff_shift);
        f.sec_uv = (int32_t)((rnd() % 5) << coeff_shift);
        f.damp_y = 2 + (int32_t)(rnd() % 5) + coeff_shift;
        f.damp_uv = 2 + (int32_t)(rnd() % 5) + coeff_shift - 1;
        f.skip = (n % 11 == 0) ? 1 : 0;
        if ((n % 13) == 0)
            f.pri_y = f.sec_y = 0;
        f.mi_row_start = (uint32_t)row_start;
        f.mi_row_end = (uint32_t)row_end;
        f.mi_col_start = (uint32_t)col_start;
        f.mi_col_end = (uint32_t)col_end;

        cov_bd[bd == 10]++;
        cov_sub[sub]++;

        /* Reference writes the r* buffers; the kernel writes the a* ones. */
        {
            struct fr rf = f;
            rf.dst_y = (uint64_t)(uintptr_t)ry;
            rf.dst_u = (uint64_t)(uintptr_t)ru;
            rf.dst_v = (uint64_t)(uintptr_t)rv;
            ref_filter(&rf);
        }
        f.dst_y = (uint64_t)(uintptr_t)ay;
        f.dst_u = (uint64_t)(uintptr_t)au;
        f.dst_v = (uint64_t)(uintptr_t)av;
        CHECK(av1_cdef_filter(&f) == 0, "filter rejected n=%d", n);

        {
            size_t i, at = (size_t)-1;
            for (i = 0; i < (size_t)LW * LH; i++) {
                if (ry[i] != ay[i]) {
                    at = i;
                    break;
                }
            }
            CHECK(at == (size_t)-1,
                  "luma mismatch n=%d bd=%d sub=%d num=%d r=%d c=%d dir=%d "
                  "at=%zu asm=%u ref=%u x0=%d y0=%d w=%d h=%d",
                  n, bd, sub, num, r, c, f.dir, at,
                  at == (size_t)-1 ? 0 : ay[at],
                  at == (size_t)-1 ? 0 : ry[at],
                  ((c * 4) >> sub), ((r * 4) >> sub), 8 >> sub, 8 >> sub);
            if (num > 1) {
                for (i = 0; i < chroma_n; i++) {
                    if (ru[i] != au[i] || rv[i] != av[i]) {
                        at = i;
                        break;
                    }
                }
                CHECK(i == chroma_n,
                      "chroma mismatch n=%d bd=%d sub=%d r=%d c=%d dir=%d "
                      "at=%zu U=(%u,%u) V=(%u,%u)",
                      n, bd, sub, r, c, f.dir, i, au[i], ru[i], av[i],
                      rv[i]);
            }
        }
    }
    free(sy);
    free(su);
    free(sv);
    free(ry);
    free(ru);
    free(rv);
    free(ay);
    free(au);
    free(av);
}

struct blk {
    uint32_t r, c;
    uint64_t skip;
    uint32_t skip_stride;
    int32_t y_pri, y_sec, uv_pri, uv_sec, damp;
    uint32_t bd, subx, suby, numplanes;
    uint64_t src_y, src_u, src_v, dst_y, dst_u, dst_v;
    uint32_t stride_y, stride_u, stride_v;
    uint32_t col_start, row_start, col_end, row_end;
    uint64_t dir_out, var_out;
};

static void ref_block(const struct blk *b)
{
    const uint8_t *sk = (const uint8_t *)(uintptr_t)b->skip;
    size_t off = (size_t)b->r * b->skip_stride + b->c;
    int skipped = sk[off] & sk[off + 1] &
                  sk[off + b->skip_stride] & sk[off + b->skip_stride + 1];
    int dir = 0, var = 0;
    int shift = (int)b->bd - 8;
    struct fr f;

    memset(&f, 0, sizeof(f));
    f.src_y = b->src_y; f.src_u = b->src_u; f.src_v = b->src_v;
    f.dst_y = b->dst_y; f.dst_u = b->dst_u; f.dst_v = b->dst_v;
    f.stride_y = b->stride_y; f.stride_u = b->stride_u;
    f.stride_v = b->stride_v;
    f.bitdepth = b->bd; f.subx = b->subx; f.suby = b->suby;
    f.numplanes = b->numplanes; f.r = b->r; f.c = b->c;
    f.mi_col_start = b->col_start; f.mi_row_start = b->row_start;
    f.mi_col_end = b->col_end; f.mi_row_end = b->row_end;
    f.skip = skipped ? 1 : 0;
    if (b->dir_out)
        *(uint32_t *)(uintptr_t)b->dir_out = 0;
    if (b->var_out)
        *(uint32_t *)(uintptr_t)b->var_out = 0;
    if (!skipped) {
        ref_direction((const uint16_t *)(uintptr_t)b->src_y, (int)b->stride_y,
                      (int)b->c * 4, (int)b->r * 4, (int)b->bd, &dir, (uint32_t *)&var);
        if (b->dir_out)
            *(uint32_t *)(uintptr_t)b->dir_out = (uint32_t)dir;
        if (b->var_out)
            *(uint32_t *)(uintptr_t)b->var_out = (uint32_t)var;
    }
    int pri = b->y_pri << shift, sec = b->y_sec << shift;
    int d = pri == 0 ? 0 : dir;
    int v = (unsigned)var >> 6;
    int vstr = v ? floor_log2(v) : 0;
    if (vstr > 12) vstr = 12;
    pri = var ? (pri * (4 + vstr) + 8) >> 4 : 0;
    f.dir = (uint32_t)d;
    f.ydir = (uint32_t)dir;     /* 7.15.1 step 11 maps yDir, not the luma dir */
    f.pri_y = pri; f.sec_y = sec;
    f.pri_uv = b->uv_pri << shift; f.sec_uv = b->uv_sec << shift;
    f.damp_y = b->damp + shift; f.damp_uv = b->damp + shift - 1;
    ref_filter(&f);

}

static void test_block(void)
{
    enum { LW = 64, LH = 64, CW = 32, CH = 32 };
    size_t mw = LW / 4, mh = LH / 4;
    uint8_t *skips = calloc(mw * mh, 1);
    uint16_t *sy = malloc((size_t)LW * LH * 2);
    uint16_t *su = malloc((size_t)LW * LH * 2);
    uint16_t *sv = malloc((size_t)LW * LH * 2);
    uint16_t *ry = malloc((size_t)LW * LH * 2);
    uint16_t *ru = malloc((size_t)LW * LH * 2);
    uint16_t *rv = malloc((size_t)LW * LH * 2);
    uint16_t *ay = malloc((size_t)LW * LH * 2);
    uint16_t *au = malloc((size_t)LW * LH * 2);
    uint16_t *av = malloc((size_t)LW * LH * 2);
    CHECK(skips && sy && su && sv && ry && ru && rv && ay && au && av,
          "block allocation");
    if (!skips || !sy || !su || !sv || !ry || !ru || !rv || !ay || !au || !av)
        return;

    for (int n = 0; n < 1500; n++) {
        int bd = (n & 1) ? 10 : 8;
        int sub = (n & 2) ? 1 : 0;
        int num = (n % 9 == 0) ? 1 : 3;
        int r = 2 + (int)(rnd() % (mh - 6));
        int c = 2 + (int)(rnd() % (mw - 6));
        size_t chroma_n = sub ? (size_t)CW * CH : (size_t)LW * LH;
        struct blk b;
        uint32_t got_dir = 0xdeadbeefu, got_var = 0xdeadbeefu;

        fill(sy, (size_t)LW * LH, bd);
        fill(su, chroma_n, bd);
        fill(sv, chroma_n, bd);
        for (size_t i = 0; i < (size_t)LW * LH; i++)
            ry[i] = ay[i] = (uint16_t)((1 << bd) - 1);
        for (size_t i = 0; i < chroma_n; i++) {
            ru[i] = au[i] = (uint16_t)((1 << bd) - 1);
            rv[i] = av[i] = (uint16_t)((1 << bd) - 1);
        }
        memset(skips, 0, mw * mh);
        if (n % 5 == 0) {
            skips[r * mw + c] = 1;
            skips[r * mw + c + 1] = 1;
            skips[(r + 1) * mw + c] = 1;
            skips[(r + 1) * mw + c + 1] = 1;
        }

        memset(&b, 0, sizeof(b));
        b.r = (uint32_t)r; b.c = (uint32_t)c;
        b.skip = (uint64_t)(uintptr_t)skips;
        b.skip_stride = (uint32_t)mw;
        b.y_pri = (int32_t)(rnd() % 16);
        b.y_sec = (int32_t)(int[]){0, 1, 2, 4}[rnd() % 4];
        b.uv_pri = (int32_t)(rnd() % 16);
        b.uv_sec = (int32_t)(int[]){0, 1, 2, 4}[rnd() % 4];
        b.damp = 3 + (int32_t)(rnd() % 4);
        b.bd = (uint32_t)bd; b.subx = b.suby = (uint32_t)sub;
        b.numplanes = (uint32_t)num;
        b.src_y = (uint64_t)(uintptr_t)sy;
        b.src_u = (uint64_t)(uintptr_t)su;
        b.src_v = (uint64_t)(uintptr_t)sv;
        b.stride_y = LW; b.stride_u = b.stride_v = sub ? CW : LW;
        b.col_start = (uint32_t)(c - 1);
        b.row_start = (uint32_t)(r - 1);
        b.col_end = (uint32_t)(c + 3);
        b.row_end = (uint32_t)(r + 3);
        b.dir_out = (uint64_t)(uintptr_t)&got_dir;
        b.var_out = (uint64_t)(uintptr_t)&got_var;

        struct blk ref = b;
        ref.dst_y = (uint64_t)(uintptr_t)ry;
        ref.dst_u = (uint64_t)(uintptr_t)ru;
        ref.dst_v = (uint64_t)(uintptr_t)rv;
        ref.dir_out = (uint64_t)(uintptr_t)&got_dir;
        ref.var_out = 0;
        uint32_t ref_dir = 0, ref_var = 0;
        ref.dir_out = (uint64_t)(uintptr_t)&ref_dir;
        ref.var_out = (uint64_t)(uintptr_t)&ref_var;
        ref_block(&ref);

        b.dst_y = (uint64_t)(uintptr_t)ay;
        b.dst_u = (uint64_t)(uintptr_t)au;
        b.dst_v = (uint64_t)(uintptr_t)av;
        CHECK(av1_cdef_block(&b) == 0, "block rejected n=%d", n);
        {
            size_t i, at = (size_t)-1;
            for (i = 0; i < (size_t)LW * LH; i++)
                if (ry[i] != ay[i]) { at = i; break; }
            CHECK(at == (size_t)-1,
                  "block luma n=%d bd=%d sub=%d r=%d c=%d at=%zu got=%u ref=%u",
                  n, bd, sub, r, c, at,
                  at == (size_t)-1 ? 0 : ay[at],
                  at == (size_t)-1 ? 0 : ry[at]);
            if (num > 1) {
                for (i = 0; i < chroma_n; i++)
                    if (ru[i] != au[i] || rv[i] != av[i]) { at = i; break; }
                CHECK(i == chroma_n,
                      "block chroma n=%d bd=%d sub=%d r=%d c=%d at=%zu",
                      n, bd, sub, r, c, i);
            }
            CHECK(got_dir == ref_dir && got_var == ref_var,
                  "block dir/var n=%d got=(%u,%u) ref=(%u,%u)", n, got_dir,
                  got_var, ref_dir, ref_var);
        }
    }
    free(skips); free(sy); free(su); free(sv);
    free(ry); free(ru); free(rv); free(ay); free(au); free(av);
}


struct frm {
    uint64_t skip;
    uint32_t skip_stride;
    uint64_t idx;
    uint32_t idx_stride;
    uint32_t bits;
    uint64_t ypri, ysec, uvpri, uvsec;
    int32_t damp;
    uint32_t bd, subx, suby, numplanes;
    uint64_t sy, su, sv, dy, du, dv;
    uint32_t stry, stru, strv, mic, mir;
    uint32_t colstart, rowstart, colend, rowend;
};

static void copy_block_ref(const struct frm *f, int r, int c, int plane)
{
    const uint16_t *src;
    uint16_t *dst;
    int stride, subx, suby, w, h, x0, y0;
    if (plane == 0) {
        src = (const uint16_t *)(uintptr_t)f->sy;
        dst = (uint16_t *)(uintptr_t)f->dy;
        stride = (int)f->stry; subx = suby = 0;
    } else {
        src = (const uint16_t *)(uintptr_t)(plane == 1 ? f->su : f->sv);
        dst = (uint16_t *)(uintptr_t)(plane == 1 ? f->du : f->dv);
        stride = (int)(plane == 1 ? f->stru : f->strv);
        subx = (int)f->subx; suby = (int)f->suby;
    }
    x0 = (c * 4) >> subx; y0 = (r * 4) >> suby;
    w = 8 >> subx; h = 8 >> suby;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            dst[(size_t)(y0 + y) * stride + x0 + x] =
                src[(size_t)(y0 + y) * stride + x0 + x];
}

static void ref_frame(const struct frm *f, uint32_t *ypri, uint32_t *ysec,
                      uint32_t *uvpri, uint32_t *uvsec)
{
    const int8_t *idx = (const int8_t *)(uintptr_t)f->idx;
    for (int r = 0; r < (int)f->mir; r += 2) {
        for (int c = 0; c < (int)f->mic; c += 2) {
            int br = r & ~15, bc = c & ~15;
            int ix = idx[(size_t)br * f->idx_stride + bc];
            if (ix == -1) {
                copy_block_ref(f, r, c, 0);
                if (f->numplanes > 1) {
                    copy_block_ref(f, r, c, 1);
                    copy_block_ref(f, r, c, 2);
                }
                continue;
            }
            struct blk b;
            memset(&b, 0, sizeof(b));
            b.r = (uint32_t)r; b.c = (uint32_t)c;
            b.skip = f->skip; b.skip_stride = f->skip_stride;
            b.y_pri = (int32_t)ypri[ix];
            b.y_sec = (int32_t)ysec[ix];
            b.uv_pri = (int32_t)uvpri[ix];
            b.uv_sec = (int32_t)uvsec[ix];
            b.damp = f->damp;
            b.bd = f->bd; b.subx = f->subx; b.suby = f->suby;
            b.numplanes = f->numplanes;
            b.src_y = f->sy; b.src_u = f->su; b.src_v = f->sv;
            b.dst_y = f->dy; b.dst_u = f->du; b.dst_v = f->dv;
            b.stride_y = f->stry; b.stride_u = f->stru;
            b.stride_v = f->strv;
            b.col_start = f->colstart; b.row_start = f->rowstart;
            b.col_end = f->colend; b.row_end = f->rowend;
            ref_block(&b);
        }
    }
}

static void test_frame(void)
{
    enum { W = 128, H = 128 };
    uint8_t skips[32 * 32];
    int8_t idxmap[32 * 32];
    uint16_t *sy = malloc((size_t)W * H * 2), *su = malloc((size_t)W * H * 2),
             *sv = malloc((size_t)W * H * 2);
    uint16_t *ry = malloc((size_t)W * H * 2), *ru = malloc((size_t)W * H * 2),
             *rv = malloc((size_t)W * H * 2);
    uint16_t *ay = malloc((size_t)W * H * 2), *au = malloc((size_t)W * H * 2),
             *av = malloc((size_t)W * H * 2);
    CHECK(sy && su && sv && ry && ru && rv && ay && au && av, "frame alloc");
    if (!sy || !su || !sv || !ry || !ru || !rv || !ay || !au || !av)
        return;
    for (int n = 0; n < 30; n++) {
        int bd = (n & 1) ? 10 : 8;
        int sub = (n & 2) ? 1 : 0;
        int num = (n % 5 == 0) ? 1 : 3;
        int bits = (int)(rnd() % 3);
        int count = 1 << bits;
        uint32_t ypri[4], ysec[4], uvpri[4], uvsec[4];
        struct frm f;
        size_t cn = sub ? (size_t)W / 2 * (H / 2) : (size_t)W * H;
        fill(sy, (size_t)W * H, bd);
        fill(su, cn, bd);
        fill(sv, cn, bd);
        for (size_t i = 0; i < (size_t)W * H; i++)
            ry[i] = ay[i] = (uint16_t)((1 << bd) - 1);
        for (size_t i = 0; i < cn; i++) {
            ru[i] = au[i] = (uint16_t)((1 << bd) - 1);
            rv[i] = av[i] = (uint16_t)((1 << bd) - 1);
        }
        for (int i = 0; i < 32 * 32; i++)
            skips[i] = (uint8_t)(rnd() & 1);
        memset(idxmap, -1, sizeof(idxmap));
        for (int br = 0; br < 32; br += 16)
            for (int bc = 0; bc < 32; bc += 16)
                idxmap[br * 32 + bc] = (int8_t)((int)(rnd() % (count + 1)) - 1);
        for (int i = 0; i < count; i++) {
            ypri[i] = rnd() % 16;
            ysec[i] = (uint32_t)(int[]){0, 1, 2, 4}[rnd() % 4];
            uvpri[i] = rnd() % 16;
            uvsec[i] = (uint32_t)(int[]){0, 1, 2, 4}[rnd() % 4];
        }
        memset(&f, 0, sizeof(f));
        f.skip = (uint64_t)(uintptr_t)skips;
        f.skip_stride = 32;
        f.idx = (uint64_t)(uintptr_t)idxmap;
        f.idx_stride = 32;
        f.bits = (uint32_t)bits;
        f.ypri = (uint64_t)(uintptr_t)ypri;
        f.ysec = (uint64_t)(uintptr_t)ysec;
        f.uvpri = (uint64_t)(uintptr_t)uvpri;
        f.uvsec = (uint64_t)(uintptr_t)uvsec;
        f.damp = 3 + (int32_t)(rnd() % 4);
        f.bd = (uint32_t)bd;
        f.subx = f.suby = (uint32_t)sub;
        f.numplanes = (uint32_t)num;
        f.sy = (uint64_t)(uintptr_t)sy;
        f.su = (uint64_t)(uintptr_t)su;
        f.sv = (uint64_t)(uintptr_t)sv;
        f.stry = W;
        f.stru = f.strv = sub ? W / 2 : W;
        f.mic = 32; f.mir = 32;
        f.colstart = 0; f.rowstart = 0; f.colend = 32; f.rowend = 32;

        struct frm rf = f;
        rf.dy = (uint64_t)(uintptr_t)ry;
        rf.du = (uint64_t)(uintptr_t)ru;
        rf.dv = (uint64_t)(uintptr_t)rv;
        ref_frame(&rf, ypri, ysec, uvpri, uvsec);

        f.dy = (uint64_t)(uintptr_t)ay;
        f.du = (uint64_t)(uintptr_t)au;
        f.dv = (uint64_t)(uintptr_t)av;
        CHECK(av1_cdef_frame(&f) == 0, "frame rejected n=%d", n);
        {
            size_t i, at = (size_t)-1;
            for (i = 0; i < (size_t)W * H; i++)
                if (ry[i] != ay[i]) { at = i; break; }
            CHECK(at == (size_t)-1,
                  "frame luma n=%d bd=%d sub=%d bits=%d at=%zu got=%u ref=%u",
                  n, bd, sub, bits, at,
                  at == (size_t)-1 ? 0 : ay[at],
                  at == (size_t)-1 ? 0 : ry[at]);
            if (num > 1) {
                size_t k, cat = (size_t)-1;
                for (k = 0; k < cn; k++)
                    if (ru[k] != au[k] || rv[k] != av[k]) { cat = k; break; }
                CHECK(cat == (size_t)-1, "frame chroma n=%d at=%zu", n, cat);
            }
        }
    }
    free(sy); free(su); free(sv); free(ry); free(ru); free(rv);
    free(ay); free(au); free(av);
}

int main(void)
{
    test_direction();
    test_filter();
    test_block();
    test_frame();
    if (failures) {
        printf("av1_cdef_test: %d failure(s)\n", failures);
        return 1;
    }
    for (int i = 0; i < 8; i++)
        CHECK(cov_dir[i] > 0, "direction %d never exercised", i);
    CHECK(cov_nofilter_tap > 0, "no unavailable-tap case");
    CHECK(cov_skip > 0, "no skipped block case");
    CHECK(cov_pri_zero > 0 || cov_uv_pri_zero > 0, "no zero-strength case");
    CHECK(cov_plane[1] > 0 && cov_plane[2] > 0, "chroma planes not covered");
    CHECK(cov_bd[0] > 0 && cov_bd[1] > 0, "bit depths not covered");
    CHECK(cov_sub[0] > 0 && cov_sub[1] > 0, "subsampling modes not covered");
    if (failures)
        return 1;
    printf("av1_cdef_test: direction 400 + filter 3000 cases OK "
           "[taps_unavail=%d skip=%d pri0=%d uvpri0=%d]\n",
           cov_nofilter_tap, cov_skip, cov_pri_zero, cov_uv_pri_zero);
    return 0;
}


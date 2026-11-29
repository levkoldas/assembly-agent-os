#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } HP;
typedef struct { uint32_t a, b, status, reserved; HP p; } Rec;
typedef struct { uint32_t seg, piece, reserved; HP start, end; } Piece;
typedef struct { uint32_t a, b, seg, piece; } Edge;
typedef struct {
    HP *vertices;
    uint32_t vertex_count;
    Edge *edges;
    uint32_t edge_count;
    uint32_t *next;
    uint32_t next_cap;
    uint32_t *face;
    uint32_t face_cap;
    uint8_t *dirs;
    uint32_t dir_cap;
    uint32_t pad;
    uint32_t face_count;
    uint32_t reserved;
} FaceCtx;

typedef struct {
    HP *vertices;
    uint32_t vertex_count;
    Edge *edges;
    uint32_t edge_count;
    uint32_t *next;
    uint32_t *face;
    uint32_t face_count;
    uint8_t *dirs;
    uint32_t *starts;
    uint32_t start_cap;
    int32_t *orient;
    uint32_t orient_cap;
    uint32_t dir_cap;
} OrientCtx;

typedef struct {
    uint32_t *next;
    uint32_t *face;
    uint32_t edge_count;
    uint32_t reserved0;
    uint32_t face_count;
    uint32_t reserved1;
    uint32_t *offsets;
    uint32_t offset_cap;
    uint32_t *halfedges;
    uint32_t halfedge_cap;
    uint32_t *cursor;
    uint32_t cursor_cap;
} CyclesCtx;

typedef struct {
    uint32_t *face;
    uint32_t edge_count;
    uint32_t face_count;
    int32_t *orient;
    uint8_t *edge_mask;
    uint8_t *bits;
    uint32_t bits_cap;
    uint32_t reserved0;
    uint32_t *parent;
    uint8_t *rank;
    uint8_t *parity;
    uint8_t *anchor;
    uint32_t scratch_cap;
    uint32_t reserved1;
} ParityCtx;

typedef struct {
    HP *vertices;
    uint32_t vertex_count;
    uint32_t reserved0;
    Edge *edges;
    uint32_t edge_count;
    uint32_t reserved1;
    uint8_t *edge_mask;
    uint32_t *face;
    uint32_t face_count;
    uint32_t reserved2;
    int32_t *orient;
    uint8_t *bits;
    uint32_t *label;
    uint32_t *roots;
    uint8_t *baseline;
    uint32_t *face_comp;
    uint32_t scratch_cap;
    uint32_t reserved3;
} NestingCtx;

typedef struct {
    Edge *edges;
    uint32_t *rings;
    uint32_t *offsets;
    uint32_t ring_count;
    uint32_t edge_count;
    uint32_t *out;
    uint32_t out_cap;
    uint32_t reserved;
} RingVerticesCtx;

typedef struct {
    HP *vertices;
    Edge *edges;
    uint32_t edge_count;
    uint32_t face_count;
    uint32_t *face;
    uint8_t *dirs;
    uint8_t *bits;
    uint32_t op;
    uint32_t reserved0;
    uint8_t *inside;
    uint32_t inside_cap;
    uint32_t reserved1;
    uint32_t *selected;
    uint32_t selected_cap;
    uint32_t reserved2;
    uint32_t *link;
    uint32_t link_cap;
    uint32_t reserved3;
    uint8_t *seen;
    uint32_t seen_cap;
    uint32_t reserved4;
    uint32_t *rings;
    uint32_t rings_cap;
    uint32_t reserved5;
    uint32_t *offsets;
    uint32_t offsets_cap;
    uint32_t reserved6;
    uint32_t *out_vertices;
    uint32_t out_cap;
    uint32_t ring_count;
} BooleanResultCtx;

typedef struct {
    HP *vertices;
    uint32_t vertex_count;
    uint32_t reserved0;
    uint32_t *ring_vertices;
    uint32_t *offsets;
    uint32_t ring_count;
    uint32_t reserved1;
    int32_t *orient;
    uint32_t orient_cap;
    uint32_t reserved2;
} RingOrientationCtx;

typedef struct {
    const Seg *segments;
    uint64_t segment_count;
    uint32_t op;
    uint32_t reserved0;
    const uint8_t *segment_mask;
    Rec *intersections;
    uint64_t intersection_cap;
    uint64_t intersection_count;
    Piece *pieces;
    uint64_t piece_cap;
    uint64_t piece_count;
    HP *vertices;
    uint64_t vertex_cap;
    uint64_t vertex_count;
    Edge *edges;
    uint64_t edge_cap;
    uint64_t edge_count;
    uint32_t *next;
    uint64_t next_cap;
    uint32_t *face;
    uint64_t face_cap;
    uint8_t *dirs;
    uint64_t dir_cap;
    uint32_t face_count;
    uint32_t reserved1;
    uint32_t *starts;
    uint64_t starts_cap;
    int32_t *orient;
    uint32_t orient_cap;
    uint32_t reserved2;
    uint8_t *bits;
    uint32_t bits_cap;
    uint32_t reserved3;
    uint32_t *parent;
    uint8_t *rank;
    uint8_t *parity;
    uint8_t *anchor;
    uint32_t parity_cap;
    uint32_t reserved4;
    uint32_t *label;
    uint32_t *roots;
    uint8_t *baseline;
    uint32_t *face_comp;
    uint32_t nest_cap;
    uint32_t reserved5;
    uint8_t *inside;
    uint32_t inside_cap;
    uint32_t reserved6;
    uint32_t *selected;
    uint32_t selected_cap;
    uint32_t reserved7;
    uint32_t *link;
    uint32_t link_cap;
    uint32_t reserved8;
    uint8_t *seen;
    uint32_t seen_cap;
    uint32_t reserved9;
    uint32_t *rings;
    uint32_t rings_cap;
    uint32_t reserved10;
    uint32_t *offsets;
    uint32_t offsets_cap;
    uint32_t reserved11;
    uint32_t *out_vertices;
    uint32_t out_cap;
    uint32_t ring_count;
    uint8_t *edge_mask;
    uint64_t edge_mask_cap;
} BuilderCtx;

extern long pairwise_segment_intersections(void *ctx);
extern long segment_split_at_intersections(void *ctx);
extern long segment_arrangement_graph(void *ctx);
extern long segment_arrangement_faces(void *ctx);
extern long segment_arrangement_face_orientation(void *ctx);
extern long segment_arrangement_face_cycles(void *ctx);
extern long segment_arrangement_face_parity(void *ctx);
extern long segment_arrangement_nesting(void *ctx);
extern long segment_arrangement_ring_vertices(void *ctx);
extern long segment_arrangement_ring_orientation(void *ctx);
extern long segment_arrangement_boolean_result(void *ctx);
extern long segment_arrangement_boolean_build(void *ctx);

static int failures;

static void seg_bounds(const Seg *segs, uint32_t start, uint32_t count,
                       long double *x0, long double *y0,
                       long double *x1, long double *y1);
static int ring_set_contains(const FaceCtx *fc, const uint32_t *verts,
                             const uint32_t *offsets, uint32_t ring_count,
                             long double px, long double py);
static long face_orientations(const FaceCtx *fc, int32_t *orient);

#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, msg); failures++; } \
} while (0)

static uint32_t find_root(uint32_t *parent, uint32_t v)
{
    while (parent[v] != v) {
        parent[v] = parent[parent[v]];
        v = parent[v];
    }
    return v;
}

static void unite(uint32_t *parent, uint32_t a, uint32_t b)
{
    a = find_root(parent, a);
    b = find_root(parent, b);
    if (a != b) parent[a] = b;
}

/* Returns 0 on success; fills all outputs. Caller frees. */
static int build_faces(const Seg *segs, uint32_t n, FaceCtx *out,
                       uint32_t **face_store, uint8_t **dir_store)
{
    const uint64_t max_pairs = (uint64_t)n * (n - 1) / 2;
    Rec *recs = calloc(max_pairs ? max_pairs : 1, sizeof(Rec));
    Piece *pieces = calloc(n + 2 * max_pairs + 1, sizeof(Piece));
    if (!recs || !pieces) { free(recs); free(pieces); return -1; }

    struct {
        const Seg *segments;
        uint64_t count;
        Rec *out;
        uint64_t capacity;
        uint64_t result;
    } pw = { segs, n, recs, max_pairs ? max_pairs : 1, 0 };
    long st = pairwise_segment_intersections(&pw);
    if (st != 0) { free(recs); free(pieces); return -2; }

    struct {
        const Seg *segments;
        uint64_t count;
        const Rec *intersections;
        uint64_t int_count;
        Piece *out;
        uint64_t out_cap;
        uint64_t out_count;
    } sp = { segs, n, recs, pw.result, pieces,
             n + 2 * (uint64_t)pw.result + 1, 0 };
    st = segment_split_at_intersections(&sp);
    if (st != 0) { free(recs); free(pieces); return -3; }

    HP *verts = calloc(2 * (uint64_t)sp.out_count + 1, sizeof(HP));
    Edge *edges = calloc((uint64_t)sp.out_count + 1, sizeof(Edge));
    if (!verts || !edges) { free(recs); free(pieces); free(verts); free(edges); return -1; }

    struct {
        const Piece *pieces;
        uint64_t piece_count;
        HP *vertices;
        uint64_t vertex_cap;
        uint64_t vertex_count;
        Edge *edges;
        uint64_t edge_cap;
        uint64_t edge_count;
    } gr = { pieces, sp.out_count, verts, 2 * sp.out_count + 1, 0,
             edges, sp.out_count + 1, 0 };
    st = segment_arrangement_graph(&gr);
    if (st != 0) { free(recs); free(pieces); free(verts); free(edges); return -4; }

    uint32_t halfs = 2 * gr.edge_count;
    uint32_t *next = calloc(halfs ? halfs : 1, sizeof(uint32_t));
    uint32_t *face = calloc(halfs ? halfs : 1, sizeof(uint32_t));
    uint8_t *dirs = calloc(halfs ? (uint64_t)halfs * 64 + 1 : 1, 1);
    if (!next || !face || !dirs) {
        free(recs); free(pieces); free(verts); free(edges);
        free(next); free(face); free(dirs);
        return -1;
    }

    FaceCtx fc = {
        verts, (uint32_t)gr.vertex_count, edges, (uint32_t)gr.edge_count,
        next, halfs, face, halfs, dirs, halfs, 0, 0, 0
    };
    st = segment_arrangement_faces(&fc);
    if (st != 0) {
        free(recs); free(pieces); free(verts); free(edges);
        free(next); free(face); free(dirs);
        return -5;
    }

    free(recs); free(pieces);
    *out = fc;
    *face_store = face;
    *dir_store = dirs;
    return 0;
}

static void free_build(FaceCtx *fc, uint32_t *face_store, uint8_t *dir_store)
{
    free(fc->vertices);
    free(fc->edges);
    free(fc->next);
    free(face_store);
    free(dir_store);
}

static uint32_t edge_origin(const Edge *edges, uint32_t half)
{
    const Edge *e = &edges[half >> 1];
    return (half & 1) ? e->b : e->a;
}

static void check_embedding(const FaceCtx *fc, const char *label)
{
    (void)label;
    uint32_t halves = 2 * fc->edge_count;
    uint32_t seen = 0;
    uint32_t faces = fc->face_count;

    for (uint32_t h = 0; h < halves; h++) {
        CHECK(fc->next[h] < halves, "next index in range");
        uint32_t target = edge_origin(fc->edges, h ^ 1);
        uint32_t next_origin = edge_origin(fc->edges, fc->next[h]);
        CHECK(target == next_origin, "next starts at previous target");
    }

    uint8_t *counted = calloc(halves ? halves : 1, 1);
    CHECK(counted != NULL, "allocation");
    for (uint32_t h = 0; h < halves; h++) {
        uint32_t cur = h;
        uint32_t steps = 0;
        if (counted[h]) continue;
        do {
            CHECK(steps++ < halves, "face cycle terminates");
            CHECK(fc->face[cur] == fc->face[h], "consistent face id");
            CHECK(!counted[cur] || cur == h, "cycle visits each half once");
            counted[cur] = 1;
            seen++;
            cur = fc->next[cur];
        } while (cur != h);
    }
    CHECK(seen == halves, "all half-edges in some cycle");

    uint32_t *parent = malloc((fc->vertex_count ? fc->vertex_count : 1) * sizeof(uint32_t));
    uint8_t *used = calloc(fc->vertex_count ? fc->vertex_count : 1, 1);
    CHECK(parent && used, "allocation");
    for (uint32_t i = 0; i < fc->vertex_count; i++) parent[i] = i;
    for (uint32_t i = 0; i < fc->edge_count; i++) {
        unite(parent, fc->edges[i].a, fc->edges[i].b);
        used[fc->edges[i].a] = used[fc->edges[i].b] = 1;
    }
    uint32_t components = 0;
    for (uint32_t i = 0; i < fc->vertex_count; i++)
        if (used[i] && find_root(parent, i) == i) components++;
    if (fc->vertex_count > 0) {
        long euler = (long)fc->vertex_count - (long)fc->edge_count + (long)faces;
        CHECK(euler == 2L * (long)components, "Euler characteristic");
    }
    free(used);
    free(parent);
    free(counted);
}

static void check_orientation(const FaceCtx *fc, int want_pos, int want_neg,
                              int want_zero)
{
    uint32_t faces = fc->face_count;
    uint32_t *starts = calloc(faces ? faces : 1, sizeof(uint32_t));
    int32_t *orient = calloc(faces ? faces : 1, sizeof(int32_t));
    CHECK(starts && orient, "orientation allocation");
    if (!starts || !orient) {
        free(starts);
        free(orient);
        return;
    }
    OrientCtx oc = {
        fc->vertices, fc->vertex_count, fc->edges, fc->edge_count,
        fc->next, fc->face, faces, fc->dirs,
        starts, faces, orient, faces, 2 * fc->edge_count
    };
    long st = segment_arrangement_face_orientation(&oc);
    CHECK(st == 0, "orientation call");
    int pos = 0, neg = 0, zero = 0;
    for (uint32_t f = 0; f < faces; f++) {
        CHECK(orient[f] >= -1 && orient[f] <= 1, "orientation in range");
        if (orient[f] > 0) pos++;
        else if (orient[f] < 0) neg++;
        else zero++;
    }
    CHECK(pos == want_pos || want_pos < 0, "counter-clockwise face count");
    CHECK(neg == want_neg || want_neg < 0, "clockwise face count");
    CHECK(zero == want_zero || want_zero < 0, "zero-turn face count");
    free(starts);
    free(orient);
}

static void check_cycles(const FaceCtx *fc)
{
    uint32_t faces = fc->face_count;
    uint32_t halves = 2 * fc->edge_count;
    uint32_t *offsets = calloc(faces + 1, sizeof(uint32_t));
    uint32_t *halfedges = calloc(halves ? halves : 1, sizeof(uint32_t));
    uint32_t *cursor = calloc(faces ? faces : 1, sizeof(uint32_t));
    uint8_t *seen = calloc(halves ? halves : 1, 1);
    CHECK(offsets && halfedges && cursor && seen, "cycle allocation");
    if (!offsets || !halfedges || !cursor || !seen) {
        free(offsets); free(halfedges); free(cursor); free(seen);
        return;
    }
    CyclesCtx cc = {
        fc->next, fc->face, fc->edge_count, 0, faces, 0,
        offsets, faces + 1, halfedges, halves, cursor, faces
    };
    long st = segment_arrangement_face_cycles(&cc);
    CHECK(st == 0, "cycle call");
    CHECK(offsets[0] == 0, "cycle offset base");
    CHECK(faces == 0 || offsets[faces] == halves, "cycle offset total");
    uint32_t total = 0;
    for (uint32_t f = 0; f < faces; f++) {
        CHECK(offsets[f] <= offsets[f + 1], "cycle offsets monotonic");
        uint32_t prev = UINT32_MAX;
        for (uint32_t j = offsets[f]; j < offsets[f + 1]; j++) {
            uint32_t h = halfedges[j];
            CHECK(h < halves, "cycle half-edge in range");
            CHECK(fc->face[h] == f, "cycle face matches");
            CHECK(prev == UINT32_MAX || h > prev, "cycle half-edges increasing");
            prev = h;
            CHECK(!seen[h], "cycle half-edge unique");
            seen[h] = 1;
            total++;
        }
    }
    CHECK(total == halves, "cycle half-edge total");
    for (uint32_t h = 0; h < halves; h++)
        CHECK(seen[h], "every half-edge listed");
    free(offsets); free(halfedges); free(cursor); free(seen);
}

static long compute_parity(const FaceCtx *fc, const uint8_t *edge_mask,
                           uint8_t *bits)
{
    uint32_t faces = fc->face_count;
    uint32_t *parent = calloc(faces ? faces : 1, sizeof(uint32_t));
    uint8_t *rank = calloc(faces ? faces : 1, 1);
    uint8_t *parity = calloc(faces ? faces : 1, 1);
    uint8_t *anchor = calloc(faces ? faces : 1, 1);
    int32_t *orient = calloc(faces ? faces : 1, sizeof(int32_t));
    uint32_t *starts = calloc(faces ? faces : 1, sizeof(uint32_t));
    if (!parent || !rank || !parity || !anchor || !orient || !starts) {
        free(parent); free(rank); free(parity); free(anchor);
        free(orient); free(starts);
        return -1;
    }
    OrientCtx oc = {
        fc->vertices, fc->vertex_count, fc->edges, fc->edge_count,
        fc->next, fc->face, faces, fc->dirs,
        starts, faces, orient, faces, 2 * fc->edge_count
    };
    long ost = segment_arrangement_face_orientation(&oc);
    if (ost != 0) {
        free(parent); free(rank); free(parity); free(anchor);
        free(orient); free(starts);
        return -2;
    }
    ParityCtx pc = {
        fc->face, fc->edge_count, faces, orient,
        (uint8_t *)edge_mask, bits, faces, 0,
        parent, rank, parity, anchor, faces, 0
    };
    long st = segment_arrangement_face_parity(&pc);
    free(parent); free(rank); free(parity); free(anchor);
    free(orient); free(starts);
    return st;
}

static void check_parity(const FaceCtx *fc, const uint8_t *edge_mask,
                         int bit, int want_set, int want_clear, int want_status)
{
    uint32_t faces = fc->face_count;
    uint8_t *bits = calloc(faces ? faces : 1, 1);
    CHECK(bits != NULL, "parity allocation");
    if (!bits) return;
    long st = compute_parity(fc, edge_mask, bits);
    if (want_status >= 0)
        CHECK(st == want_status, "parity status");
    else
        CHECK(st == 0 || st == 2, "parity status range");
    if (st == 0) {
        int set = 0, clear = 0;
        for (uint32_t f = 0; f < faces; f++) {
            if ((bits[f] >> bit) & 1) set++;
            else clear++;
        }
        CHECK(want_set < 0 || set == want_set, "parity set face count");
        CHECK(want_clear < 0 || clear == want_clear, "parity clear face count");
    }
    free(bits);
}

static void check_pair_parity(const Seg *segs, uint32_t n, uint32_t n_a,
                              int want00, int want10, int want01, int want11)
{
    FaceCtx fc;
    uint32_t *face_store = NULL;
    uint8_t *dir_store = NULL;
    int rc = build_faces(segs, n, &fc, &face_store, &dir_store);
    CHECK(rc == 0, "pair arrangement build");
    if (rc != 0) return;
    uint8_t *masks = calloc(fc.edge_count ? fc.edge_count : 1, 1);
    uint8_t *bits = calloc(fc.face_count ? fc.face_count : 1, 1);
    CHECK(masks && bits, "pair parity allocation");
    if (!masks || !bits) {
        free(masks); free(bits);
        free_build(&fc, face_store, dir_store);
        return;
    }
    for (uint32_t e = 0; e < fc.edge_count; e++)
        masks[e] = fc.edges[e].seg < n_a ? 1u : 2u;
    long st = compute_parity(&fc, masks, bits);
    CHECK(st == 0, "pair parity status");
    if (st == 0) {
        int combos[4] = {0, 0, 0, 0};
        for (uint32_t f = 0; f < fc.face_count; f++)
            combos[bits[f] & 3]++;
        CHECK(combos[0] == want00, "pair outside-both regions");
        CHECK(combos[1] == want10, "pair A-only regions");
        CHECK(combos[2] == want01, "pair B-only regions");
        CHECK(combos[3] == want11, "pair inside-both regions");
    }
    free(masks); free(bits);
    free_build(&fc, face_store, dir_store);
}

static void check_boolean(const Seg *segs, uint32_t n, uint32_t n_a, int op,
                          int want_rings, int want_edges, int want_cw)
{
    FaceCtx fc;
    uint32_t *face_store = NULL;
    uint8_t *dir_store = NULL;
    int rc = build_faces(segs, n, &fc, &face_store, &dir_store);
    CHECK(rc == 0, "boolean arrangement build");
    if (rc != 0) return;

    uint32_t e_count = fc.edge_count, f_count = fc.face_count;
    uint32_t v_count = fc.vertex_count;
    uint32_t nscratch = v_count > f_count ? v_count : f_count;
    uint8_t *masks = calloc(e_count ? e_count : 1, 1);
    uint8_t *bits = calloc(f_count ? f_count : 1, 1);
    uint8_t *inside = calloc(f_count ? f_count : 1, 1);
    uint32_t *selected = calloc(e_count ? e_count : 1, sizeof(uint32_t));
    uint32_t *offsets = calloc((uint64_t)e_count + 1, sizeof(uint32_t));
    uint32_t *link = calloc(e_count ? e_count : 1, sizeof(uint32_t));
    uint8_t *seen = calloc(e_count ? e_count : 1, 1);
    uint32_t *rings = calloc(e_count ? e_count : 1, sizeof(uint32_t));
    int32_t *orient = calloc(f_count ? f_count : 1, sizeof(int32_t));
    uint32_t *label = calloc(v_count ? v_count : 1, sizeof(uint32_t));
    uint32_t *roots = calloc(v_count ? v_count : 1, sizeof(uint32_t));
    uint8_t *baseline = calloc(v_count ? v_count : 1, 1);
    uint32_t *face_comp = calloc(f_count ? f_count : 1, sizeof(uint32_t));
    CHECK(masks && bits && inside && selected && offsets && link && seen && rings &&
          orient && label && roots && baseline && face_comp, "boolean allocation");
    if (!masks || !bits || !inside || !selected || !offsets || !link || !seen || !rings ||
        !orient || !label || !roots || !baseline || !face_comp) {
        free(masks); free(bits); free(inside); free(selected); free(offsets);
        free(link); free(seen); free(rings); free(orient); free(label);
        free(roots); free(baseline); free(face_comp);
        free_build(&fc, face_store, dir_store);
        return;
    }

    for (uint32_t e = 0; e < e_count; e++)
        masks[e] = fc.edges[e].seg < n_a ? 1u : 2u;
    long st = compute_parity(&fc, masks, bits);
    CHECK(st == 0, "boolean parity status");
    if (st == 0) {
        CHECK(face_orientations(&fc, orient) == 0, "boolean orientation");
        NestingCtx nctx = {
            fc.vertices, v_count, 0, fc.edges, e_count, 0, masks,
            fc.face, f_count, 0, orient, bits,
            label, roots, baseline, face_comp, nscratch, 0
        };
        CHECK(segment_arrangement_nesting(&nctx) == 0, "boolean nesting");
        uint32_t *verts = calloc(e_count ? e_count : 1, sizeof(uint32_t));
        CHECK(verts != NULL, "boolean vertices allocation");
        if (verts) {
            BooleanResultCtx brc = {
                fc.vertices, fc.edges, e_count, f_count, fc.face, fc.dirs,
                bits, (uint32_t)op, 0, inside, f_count, 0,
                selected, e_count, 0, link, e_count, 0,
                seen, e_count, 0, rings, e_count, 0,
                offsets, e_count + 1, 0, verts, e_count, 0
            };
            long rst = segment_arrangement_boolean_result(&brc);
            CHECK(rst == 0, "boolean result status");
            if (rst == 0) {
                uint32_t ring_count = brc.ring_count;
                CHECK((int)ring_count == want_rings, "boolean ring count");
                CHECK((int)offsets[ring_count] == want_edges, "boolean edge count");
                CHECK(offsets[0] == 0, "boolean offset base");
                for (uint32_t r = 0; r < ring_count; r++) {
                    uint32_t s = offsets[r], e = offsets[r + 1];
                    uint32_t len = e - s;
                    CHECK(len >= 3, "boolean ring length");
                    for (uint32_t j = 0; j < len; j++) {
                        uint32_t h = rings[s + j];
                        CHECK(h < 2 * e_count, "boolean half-edge range");
                        CHECK(inside[fc.face[h]] == 1, "boolean interior on left");
                        uint32_t nh = rings[s + (j + 1) % len];
                        CHECK(edge_origin(fc.edges, h ^ 1) == edge_origin(fc.edges, nh),
                              "boolean ring continuity");
                    }
                }
                uint32_t total = offsets[ring_count];
                CHECK(total <= e_count, "boolean vertex capacity");
                for (uint32_t j = 0; j < total; j++)
                    CHECK(verts[j] == edge_origin(fc.edges, rings[j]),
                          "ring vertex origin");
                RingVerticesCtx vctx = {
                    fc.edges, rings, offsets, ring_count, e_count,
                    verts, total, 0
                };
                if (total) {
                    vctx.out_cap = total - 1;
                    CHECK(segment_arrangement_ring_vertices(&vctx) == 1,
                          "short ring vertex capacity");
                }
                int32_t *ring_orient = calloc(ring_count ? ring_count : 1,
                                              sizeof(int32_t));
                CHECK(ring_orient != NULL, "ring orientation allocation");
                if (ring_orient) {
                    RingOrientationCtx roctx = {
                        fc.vertices, v_count, 0, verts, offsets,
                        ring_count, 0, ring_orient, ring_count, 0
                    };
                    CHECK(segment_arrangement_ring_orientation(&roctx) == 0,
                          "ring orientation status");
                    int cw = 0, ccw = 0;
                    for (uint32_t r = 0; r < ring_count; r++) {
                        CHECK(ring_orient[r] >= -1 && ring_orient[r] <= 1,
                              "ring orientation range");
                        if (ring_orient[r] < 0) cw++;
                        else if (ring_orient[r] > 0) ccw++;
                    }
                    CHECK(cw == want_cw, "clockwise result ring count");
                    CHECK(cw + ccw == (int)ring_count, "nonzero ring orientations");
                    free(ring_orient);
                }
                long double ax0, ay0, ax1, ay1, bx0, by0, bx1, by1;
                seg_bounds(segs, 0, n_a, &ax0, &ay0, &ax1, &ay1);
                seg_bounds(segs, n_a, n - n_a, &bx0, &by0, &bx1, &by1);
                long double x0 = ax0 < bx0 ? ax0 : bx0;
                long double y0 = ay0 < by0 ? ay0 : by0;
                long double x1 = ax1 > bx1 ? ax1 : bx1;
                long double y1 = ay1 > by1 ? ay1 : by1;
                for (int xi = (int)x0 - 1; xi <= (int)x1 + 1; xi++) {
                    for (int yi = (int)y0 - 1; yi <= (int)y1 + 1; yi++) {
                        long double px = xi + 0.5L, py = yi + 0.5L;
                        int ina = px > ax0 && px < ax1 && py > ay0 && py < ay1;
                        int inb = px > bx0 && px < bx1 && py > by0 && py < by1;
                        int expected;
                        switch (op) {
                        case 0: expected = ina || inb; break;
                        case 1: expected = ina && inb; break;
                        case 2: expected = ina && !inb; break;
                        default: expected = inb && !ina; break;
                        }
                        int got = ring_set_contains(&fc, verts, offsets,
                                                    ring_count, px, py);
                        CHECK(got == expected, "boolean semantic membership");
                    }
                }
            }
            free(verts);
        }
    }
    free(masks); free(bits); free(inside); free(selected); free(offsets);
    free(link); free(seen); free(rings); free(orient); free(label);
    free(roots); free(baseline); free(face_comp);
    free_build(&fc, face_store, dir_store);
}

static long face_orientations(const FaceCtx *fc, int32_t *orient)
{
    uint32_t faces = fc->face_count;
    uint32_t *starts = calloc(faces ? faces : 1, sizeof(uint32_t));
    if (!starts) return -1;
    OrientCtx oc = {
        fc->vertices, fc->vertex_count, fc->edges, fc->edge_count,
        fc->next, fc->face, faces, fc->dirs,
        starts, faces, orient, faces, 2 * fc->edge_count
    };
    long st = segment_arrangement_face_orientation(&oc);
    free(starts);
    return st;
}

static long long root_min_x(const FaceCtx *fc, const uint32_t *face_comp,
                            uint32_t root)
{
    long long best = 0x7fffffffffffffffLL;
    for (uint32_t h = 0; h < 2 * fc->edge_count; h++) {
        if (face_comp[fc->face[h]] != root) continue;
        uint32_t v = edge_origin(fc->edges, h);
        long long x = (long long)fc->vertices[v].x;
        if (x < best) best = x;
    }
    return best;
}

static void check_nesting(const Seg *segs, uint32_t n, long long inner_min_x)
{
    FaceCtx fc;
    uint32_t *face_store = NULL;
    uint8_t *dir_store = NULL;
    int rc = build_faces(segs, n, &fc, &face_store, &dir_store);
    CHECK(rc == 0, "nesting build");
    if (rc != 0) return;

    uint32_t e_count = fc.edge_count, f_count = fc.face_count;
    uint32_t v_count = fc.vertex_count;
    uint32_t scratch = v_count > f_count ? v_count : f_count;
    uint8_t *masks = calloc(e_count ? e_count : 1, 1);
    uint8_t *bits = calloc(f_count ? f_count : 1, 1);
    int32_t *orient = calloc(f_count ? f_count : 1, sizeof(int32_t));
    uint32_t *label = calloc(v_count ? v_count : 1, sizeof(uint32_t));
    uint32_t *roots = calloc(v_count ? v_count : 1, sizeof(uint32_t));
    uint8_t *baseline = calloc(v_count ? v_count : 1, 1);
    uint32_t *face_comp = calloc(f_count ? f_count : 1, sizeof(uint32_t));

    CHECK(masks && bits && orient && label && roots && baseline && face_comp,
          "nesting allocation");
    if (!masks || !bits || !orient || !label || !roots || !baseline || !face_comp)
        goto done;

    for (uint32_t e = 0; e < e_count; e++) masks[e] = 1;
    CHECK(compute_parity(&fc, masks, bits) == 0, "nesting initial parity");
    CHECK(face_orientations(&fc, orient) == 0, "nesting orientation");

    NestingCtx ctx = {
        fc.vertices, v_count, 0, fc.edges, e_count, 0, masks,
        fc.face, f_count, 0, orient, bits,
        label, roots, baseline, face_comp, scratch, 0
    };
    long st = segment_arrangement_nesting(&ctx);
    CHECK(st == 0, "nesting status");
    if (st == 0) {
        for (uint32_t f = 0; f < f_count; f++) {
            CHECK((bits[f] & ~1u) == 0, "nesting single bit plane");
            long long minx = root_min_x(&fc, face_comp, face_comp[f]);
            int expected;
            if (inner_min_x >= 0 && minx == inner_min_x)
                expected = orient[f] == -1;
            else
                expected = orient[f] == 1;
            CHECK((int)(bits[f] & 1) == expected, "nesting adjusted bit");
        }
    }
done:
    free(masks); free(bits); free(orient); free(label); free(roots);
    free(baseline); free(face_comp);
    free_build(&fc, face_store, dir_store);
}

static void seg_bounds(const Seg *segs, uint32_t start, uint32_t count,
                       long double *x0, long double *y0,
                       long double *x1, long double *y1)
{
    *x0 = *y0 = 1e30L;
    *x1 = *y1 = -1e30L;
    for (uint32_t i = start; i < start + count; i++) {
        long double xs[2] = {segs[i].x0, segs[i].x1};
        long double ys[2] = {segs[i].y0, segs[i].y1};
        for (int k = 0; k < 2; k++) {
            if (xs[k] < *x0) *x0 = xs[k];
            if (xs[k] > *x1) *x1 = xs[k];
            if (ys[k] < *y0) *y0 = ys[k];
            if (ys[k] > *y1) *y1 = ys[k];
        }
    }
}

static long double hp_x(const HP *p) { return (long double)p->x / (long double)p->den; }
static long double hp_y(const HP *p) { return (long double)p->y / (long double)p->den; }

static int ring_set_contains(const FaceCtx *fc, const uint32_t *verts,
                             const uint32_t *offsets, uint32_t ring_count,
                             long double px, long double py)
{
    int inside = 0;
    for (uint32_t r = 0; r < ring_count; r++) {
        uint32_t s = offsets[r], e = offsets[r + 1], len = e - s;
        for (uint32_t j = 0; j < len; j++) {
            const HP *a = &fc->vertices[verts[s + j]];
            const HP *b = &fc->vertices[verts[s + (j + 1) % len]];
            long double x1 = hp_x(a), y1 = hp_y(a);
            long double x2 = hp_x(b), y2 = hp_y(b);
            if ((y1 > py) != (y2 > py)) {
                long double xi = x1 + (py - y1) * (x2 - x1) / (y2 - y1);
                if (px < xi) inside ^= 1;
            }
        }
    }
    return inside;
}

static void run_case(const char *label, const Seg *segs, uint32_t n,
                     uint32_t want_v, uint32_t want_e, uint32_t want_f,
                     int want_pos, int want_neg, int want_zero)
{
    FaceCtx fc;
    uint32_t *face_store = NULL;
    uint8_t *dir_store = NULL;
    int rc = build_faces(segs, n, &fc, &face_store, &dir_store);
    CHECK(rc == 0, "build faces");
    if (rc == 0) {
        CHECK(fc.vertex_count == want_v, label);
        CHECK(fc.edge_count == want_e, label);
        CHECK(fc.face_count == want_f, label);
        check_embedding(&fc, label);
        check_orientation(&fc, want_pos, want_neg, want_zero);
        check_cycles(&fc);
        uint8_t *masks = calloc(fc.edge_count ? fc.edge_count : 1, 1);
        CHECK(masks != NULL, "mask allocation");
        if (masks) {
            for (uint32_t e = 0; e < fc.edge_count; e++) masks[e] = 1;
            if (want_zero)
                check_parity(&fc, masks, 0, -1, -1, 2);
            else
                check_parity(&fc, masks, 0, want_pos, want_neg, 0);
            free(masks);
        }
        free_build(&fc, face_store, dir_store);
    }
}

static int collinear_pair(const Seg *a, const Seg *b)
{
    int64_t ax = (int64_t)a->x1 - a->x0;
    int64_t ay = (int64_t)a->y1 - a->y0;
    int64_t bx = (int64_t)b->x0 - a->x0;
    int64_t by = (int64_t)b->y0 - a->y0;
    int64_t cx = (int64_t)b->x1 - a->x0;
    int64_t cy = (int64_t)b->y1 - a->y0;
    __int128 c1 = (__int128)ax * by - (__int128)ay * bx;
    __int128 c2 = (__int128)ax * cy - (__int128)ay * cx;
    return c1 == 0 && c2 == 0;
}

static uint32_t rng_state = 0x9e3779b9u;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}

static int make_random(Seg *segs, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        segs[i].x0 = (int32_t)(rnd() % 11) - 5;
        segs[i].y0 = (int32_t)(rnd() % 11) - 5;
        do {
            segs[i].x1 = (int32_t)(rnd() % 11) - 5;
            segs[i].y1 = (int32_t)(rnd() % 11) - 5;
        } while (segs[i].x0 == segs[i].x1 && segs[i].y0 == segs[i].y1);
    }
    for (uint32_t i = 0; i < n; i++)
        for (uint32_t j = i + 1; j < n; j++)
            if (collinear_pair(&segs[i], &segs[j])) return 0;
    return 1;
}

static void check_boolean_build(const Seg *segs, uint32_t n, uint32_t n_a,
                                int op, int want_rings, int want_edges,
                                int want_cw)
{
    uint64_t icap = (uint64_t)n * (n - 1) / 2;
    if (!icap) icap = 1;
    uint64_t pcap = n + 2 * icap + 4;
    uint64_t vcap = 2 * pcap + 4;
    uint64_t ecap = pcap + 4;
    uint64_t hcap = 2 * ecap;
    uint64_t nestcap = vcap > hcap ? vcap : hcap;

    uint8_t *mask = calloc(n ? n : 1, 1);
    Rec *recs = calloc(icap, sizeof(Rec));
    Piece *pieces = calloc(pcap, sizeof(Piece));
    HP *verts = calloc(vcap, sizeof(HP));
    Edge *edges = calloc(ecap, sizeof(Edge));
    uint32_t *next = calloc(hcap, sizeof(uint32_t));
    uint32_t *face = calloc(hcap, sizeof(uint32_t));
    uint8_t *dirs = calloc(hcap * 64 + 1, 1);
    uint32_t *starts = calloc(hcap, sizeof(uint32_t));
    int32_t *orient = calloc(hcap, sizeof(int32_t));
    uint8_t *bits = calloc(hcap, 1);
    uint8_t *inside = calloc(hcap, 1);
    uint32_t *parent = calloc(hcap, sizeof(uint32_t));
    uint8_t *rank = calloc(hcap, 1);
    uint8_t *parity = calloc(hcap, 1);
    uint8_t *anchor = calloc(hcap, 1);
    uint32_t *label = calloc(vcap, sizeof(uint32_t));
    uint32_t *roots = calloc(vcap, sizeof(uint32_t));
    uint8_t *baseline = calloc(vcap, 1);
    uint32_t *face_comp = calloc(hcap, sizeof(uint32_t));
    uint32_t *selected = calloc(ecap, sizeof(uint32_t));
    uint32_t *link = calloc(ecap, sizeof(uint32_t));
    uint8_t *seen = calloc(ecap, 1);
    uint32_t *rings = calloc(ecap, sizeof(uint32_t));
    uint32_t *offsets = calloc(ecap + 1, sizeof(uint32_t));
    uint32_t *out = calloc(ecap, sizeof(uint32_t));
    uint8_t *edge_mask = calloc(ecap, 1);
    int32_t *ring_orient = calloc(hcap, sizeof(int32_t));

    CHECK(mask && recs && pieces && verts && edges && next && face && dirs &&
          starts && orient && bits && inside && parent && rank && parity &&
          anchor && label && roots && baseline && face_comp && selected &&
          link && seen && rings && offsets && out && edge_mask && ring_orient,
          "builder allocation");
    if (!mask || !recs || !pieces || !verts || !edges || !next || !face ||
        !dirs || !starts || !orient || !bits || !inside || !parent || !rank ||
        !parity || !anchor || !label || !roots || !baseline || !face_comp ||
        !selected || !link || !seen || !rings || !offsets || !out ||
        !edge_mask || !ring_orient) {
        goto done;
    }

    for (uint32_t i = 0; i < n; i++)
        mask[i] = i < n_a ? 1u : 2u;

    BuilderCtx b = {
        segs, n, (uint32_t)op, 0, mask,
        recs, icap, 0,
        pieces, pcap, 0,
        verts, vcap, 0,
        edges, ecap, 0,
        next, hcap,
        face, hcap,
        dirs, hcap,
        0, 0,
        starts, hcap,
        orient, (uint32_t)hcap, 0,
        bits, (uint32_t)hcap, 0,
        parent, rank, parity, anchor, (uint32_t)hcap, 0,
        label, roots, baseline, face_comp, (uint32_t)nestcap, 0,
        inside, (uint32_t)hcap, 0,
        selected, (uint32_t)ecap, 0,
        link, (uint32_t)ecap, 0,
        seen, (uint32_t)ecap, 0,
        rings, (uint32_t)ecap, 0,
        offsets, (uint32_t)(ecap + 1), 0,
        out, (uint32_t)ecap, 0, edge_mask, ecap
    };
    long st = segment_arrangement_boolean_build(&b);
    CHECK(st == 0, "builder status");
    if (st != 0)
        printf("builder op=%d st=%ld pieces=%llu verts=%llu edges=%llu faces=%u\n",
               op, st, (unsigned long long)b.piece_count,
               (unsigned long long)b.vertex_count,
               (unsigned long long)b.edge_count, b.face_count);
    if (st == 0) {
        uint32_t ring_count = b.ring_count;
        uint32_t e_count = (uint32_t)b.edge_count;
        uint32_t f_count = b.face_count;
        CHECK((int)ring_count == want_rings, "builder ring count");
        CHECK((int)offsets[ring_count] == want_edges, "builder edge count");
        CHECK(offsets[0] == 0, "builder offset base");
        for (uint32_t r = 0; r < ring_count; r++) {
            uint32_t s = offsets[r], e = offsets[r + 1], len = e - s;
            CHECK(len >= 3, "builder ring length");
            for (uint32_t j = 0; j < len; j++) {
                uint32_t h = rings[s + j];
                CHECK(h < 2 * e_count, "builder half-edge range");
                CHECK(face[h] < f_count, "builder face range");
                CHECK(inside[face[h]] == 1, "builder interior on left");
                uint32_t nh = rings[s + (j + 1) % len];
                CHECK(edge_origin(edges, h ^ 1) == edge_origin(edges, nh),
                      "builder ring continuity");
            }
        }
        uint32_t total = offsets[ring_count];
        for (uint32_t j = 0; j < total; j++)
            CHECK(out[j] == edge_origin(edges, rings[j]),
                  "builder vertex origin");

        RingOrientationCtx ro = {
            verts, (uint32_t)b.vertex_count, 0, out, offsets, ring_count, 0,
            ring_orient, (uint32_t)hcap, 0
        };
        CHECK(segment_arrangement_ring_orientation(&ro) == 0,
              "builder ring orientation");
        int cw = 0;
        for (uint32_t r = 0; r < ring_count; r++)
            if (ring_orient[r] < 0) cw++;
        CHECK(cw == want_cw, "builder clockwise ring count");

        FaceCtx tmp;
        memset(&tmp, 0, sizeof(tmp));
        tmp.vertices = verts;
        long double ax0, ay0, ax1, ay1, bx0, by0, bx1, by1;
        seg_bounds(segs, 0, n_a, &ax0, &ay0, &ax1, &ay1);
        seg_bounds(segs, n_a, n - n_a, &bx0, &by0, &bx1, &by1);
        long double x0 = ax0 < bx0 ? ax0 : bx0;
        long double y0 = ay0 < by0 ? ay0 : by0;
        long double x1 = ax1 > bx1 ? ax1 : bx1;
        long double y1 = ay1 > by1 ? ay1 : by1;
        for (int xi = (int)x0 - 1; xi <= (int)x1 + 1; xi++) {
            for (int yi = (int)y0 - 1; yi <= (int)y1 + 1; yi++) {
                long double px = xi + 0.5L, py = yi + 0.5L;
                int ina = px > ax0 && px < ax1 && py > ay0 && py < ay1;
                int inb = px > bx0 && px < bx1 && py > by0 && py < by1;
                int expected;
                switch (op) {
                case 0: expected = ina || inb; break;
                case 1: expected = ina && inb; break;
                case 2: expected = ina && !inb; break;
                default: expected = inb && !ina; break;
                }
                int got = ring_set_contains(&tmp, out, offsets, ring_count,
                                            px, py);
                CHECK(got == expected, "builder semantic membership");
            }
        }
    }

done:
    free(mask); free(recs); free(pieces); free(verts); free(edges);
    free(next); free(face); free(dirs); free(starts); free(orient);
    free(bits); free(inside); free(parent); free(rank); free(parity);
    free(anchor); free(label); free(roots); free(baseline); free(face_comp);
    free(selected); free(link); free(seen); free(rings); free(offsets);
    free(out); free(edge_mask); free(ring_orient);
}

int main(void)
{
    const Seg empty[] = { {0, 0, 0, 0} };
    const Seg one[] = { {0, 0, 7, 3} };
    const Seg cross[] = { {0, 0, 10, 10}, {0, 10, 10, 0} };
    const Seg square[] = {
        {0, 0, 10, 0}, {10, 0, 10, 10}, {10, 10, 0, 10}, {0, 10, 0, 0}
    };
    const Seg triangle[] = { {0, 0, 8, 0}, {8, 0, 0, 8}, {0, 8, 0, 0} };
    const Seg two_triangles[] = {
        {0, 0, 6, 0}, {6, 0, 0, 6}, {0, 6, 0, 0},
        {20, 0, 26, 0}, {26, 0, 20, 6}, {20, 6, 20, 0}
    };
    const Seg bowtie[] = {
        {0, 0, 4, 0}, {4, 0, 0, 4}, {0, 4, 0, 0},
        {0, 0, -4, 0}, {-4, 0, 0, -4}, {0, -4, 0, 0}
    };
    const Seg pair_overlap[] = {
        {0, 0, 10, 0}, {10, 0, 10, 10}, {10, 10, 0, 10}, {0, 10, 0, 0},
        {5, 5, 15, 5}, {15, 5, 15, 15}, {15, 15, 5, 15}, {5, 15, 5, 5}
    };
    const Seg pair_disjoint[] = {
        {0, 0, 4, 0}, {4, 0, 4, 4}, {4, 4, 0, 4}, {0, 4, 0, 0},
        {10, 0, 14, 0}, {14, 0, 14, 4}, {14, 4, 10, 4}, {10, 4, 10, 0}
    };
    const Seg nested_squares[] = {
        {0, 0, 10, 0}, {10, 0, 10, 10}, {10, 10, 0, 10}, {0, 10, 0, 0},
        {2, 2, 8, 2}, {8, 2, 8, 8}, {8, 8, 2, 8}, {2, 8, 2, 2}
    };

    run_case("empty", empty, 0, 0, 0, 0, 0, 0, 0);
    run_case("one segment", one, 1, 2, 1, 1, 0, 0, 1);
    run_case("crossing tree", cross, 2, 5, 4, 1, 0, 0, 1);
    run_case("square", square, 4, 4, 4, 2, 1, 1, 0);
    run_case("triangle", triangle, 3, 3, 3, 2, 1, 1, 0);
    run_case("two triangles", two_triangles, 6, 6, 6, 4, 2, 2, 0);
    run_case("bowtie", bowtie, 6, 5, 6, 3, 2, 1, 0);
    check_pair_parity(pair_overlap, 8, 4, 1, 1, 1, 1);
    check_pair_parity(pair_disjoint, 8, 4, 2, 1, 1, 0);
    check_boolean(pair_overlap, 8, 4, 0, 1, 8, 0);
    check_boolean(pair_overlap, 8, 4, 1, 1, 4, 0);
    check_boolean(pair_overlap, 8, 4, 2, 1, 6, 0);
    check_boolean(pair_overlap, 8, 4, 3, 1, 6, 0);
    check_boolean(pair_disjoint, 8, 4, 0, 2, 8, 0);
    check_boolean(pair_disjoint, 8, 4, 1, 0, 0, 0);
    check_boolean(pair_disjoint, 8, 4, 2, 1, 4, 0);
    check_boolean(pair_disjoint, 8, 4, 3, 1, 4, 0);
    check_boolean(nested_squares, 8, 4, 2, 2, 8, 1);
    check_nesting(nested_squares, 8, 2);
    check_nesting(pair_disjoint, 8, -1);
    check_boolean_build(pair_overlap, 8, 4, 0, 1, 8, 0);
    check_boolean_build(pair_overlap, 8, 4, 1, 1, 4, 0);
    check_boolean_build(pair_overlap, 8, 4, 2, 1, 6, 0);
    check_boolean_build(pair_overlap, 8, 4, 3, 1, 6, 0);
    check_boolean_build(pair_disjoint, 8, 4, 0, 2, 8, 0);
    check_boolean_build(pair_disjoint, 8, 4, 1, 0, 0, 0);
    check_boolean_build(pair_disjoint, 8, 4, 2, 1, 4, 0);
    check_boolean_build(pair_disjoint, 8, 4, 3, 1, 4, 0);
    check_boolean_build(nested_squares, 8, 4, 2, 2, 8, 1);

    /* Random arrangements without collinear overlap. */
    uint32_t valid = 0;
    for (uint32_t iter = 0; iter < 300; iter++) {
        Seg segs[7];
        uint32_t n = 2 + rnd() % 5;
        if (!make_random(segs, n)) continue;
        FaceCtx fc;
        uint32_t *face_store = NULL;
        uint8_t *dir_store = NULL;
        int rc = build_faces(segs, n, &fc, &face_store, &dir_store);
        CHECK(rc == 0, "random build");
        if (rc == 0) {
            check_embedding(&fc, "random");
            check_orientation(&fc, -1, -1, -1);
            check_cycles(&fc);
            uint8_t *masks = calloc(fc.edge_count ? fc.edge_count : 1, 1);
            CHECK(masks != NULL, "random mask allocation");
            if (masks) {
                for (uint32_t e = 0; e < fc.edge_count; e++) masks[e] = 1;
                check_parity(&fc, masks, 0, -1, -1, -1);
                free(masks);
            }
            free_build(&fc, face_store, dir_store);
            valid++;
        }
    }
    CHECK(valid >= 100, "enough random valid arrangements");

    /* Capacity reporting and invalid arguments. */
    {
        FaceCtx fc;
        uint32_t *face_store = NULL;
        uint8_t *dir_store = NULL;
        int rc = build_faces(cross, 2, &fc, &face_store, &dir_store);
        CHECK(rc == 0, "capacity setup");
        if (rc == 0) {
            uint32_t halfs = 2 * fc.edge_count;
            uint32_t original_faces = fc.face_count;
            fc.next_cap = halfs - 1;
            fc.face_count = 123;
            long st = segment_arrangement_faces(&fc);
            CHECK(st == 1, "short next capacity rejected");
            CHECK(fc.face_count == 0, "face count reset on full");
            uint32_t off[2], hh[8], cur[1];
            CyclesCtx cc = { fc.next, fc.face, fc.edge_count, 0,
                             original_faces, 0, off, 1, hh, 8, cur, 1 };
            CHECK(segment_arrangement_face_cycles(&cc) == 1,
                  "short cycle offset capacity rejected");
            free_build(&fc, face_store, dir_store);
        }
    }
    CHECK(segment_arrangement_faces(NULL) == 3, "null context rejected");
    CHECK(segment_arrangement_face_parity(NULL) == 3,
          "null parity context rejected");
    {
        HP verts[2] = { {0, 0, 1}, {1, 0, 1} };
        Edge edges[1] = { {0, 2, 0, 0} };
        uint32_t next[2], face[2];
        uint8_t dirs[128];
        FaceCtx fc = { verts, 2, edges, 1, next, 2, face, 2, dirs, 2, 0, 0, 0 };
        CHECK(segment_arrangement_faces(&fc) == 3, "edge index out of range rejected");
    }

    printf("segment_arrangement_faces: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

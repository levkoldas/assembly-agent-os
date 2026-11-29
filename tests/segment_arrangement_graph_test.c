#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x0, y0, x1, y1; } Seg;
typedef struct { __int128 x, y, den; } HP;
typedef struct { uint32_t a, b, status, reserved; HP p; } Rec;
typedef struct { uint32_t seg, piece, reserved; HP start, end; } Piece;
typedef struct { uint32_t a, b, seg, piece; } Edge;
typedef struct { const Piece *pieces; uint64_t piece_count; HP *verts; uint64_t vcap, vcount; Edge *edges; uint64_t ecap, ecount; } AGR;
typedef struct { const Seg *segments; uint64_t count; Rec *out; uint64_t capacity; uint64_t result; } PWI;
typedef struct { const Seg *segments; uint64_t count; const Rec *ints; uint64_t intcount; Piece *out; uint64_t outcap, outcount; } SPL;

extern uint32_t pairwise_segment_intersections(PWI *);
extern uint32_t segment_split_at_intersections(SPL *);
extern uint32_t segment_arrangement_graph(AGR *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static uint64_t rng = 0xa4093822299f31d0ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static int cmp_hp(HP a, HP b) {
    __int128 l = a.x * b.den, r = b.x * a.den;
    if (l != r) return l < r ? -1 : 1;
    l = a.y * b.den; r = b.y * a.den;
    return l < r ? -1 : l > r;
}

static void run_case(Seg *segs, uint32_t n) {
    Rec ints[512];
    PWI pwi = {segs, n, ints, 512, 0};
    CHECK(pairwise_segment_intersections(&pwi) == 0, "reference");
    Piece pieces[1024];
    SPL spl = {segs, n, ints, pwi.result, pieces, 1024, 0};
    CHECK(segment_split_at_intersections(&spl) == 0, "split");

    HP verts[1024];
    Edge edges[1024];
    AGR agr = {pieces, spl.outcount, verts, 1024, 0, edges, 1024, 0};
    CHECK(segment_arrangement_graph(&agr) == 0, "graph");
    CHECK(agr.ecount == spl.outcount, "edge per piece");
    CHECK(agr.vcount > 0, "vertices");

    for (uint64_t i = 0; i < agr.vcount; i++)
        for (uint64_t j = i + 1; j < agr.vcount; j++)
            CHECK(cmp_hp(verts[i], verts[j]) != 0, "unique vertices");

    for (uint64_t i = 0; i < agr.ecount; i++) {
        CHECK(edges[i].seg == pieces[i].seg && edges[i].piece == pieces[i].piece, "edge source");
        CHECK(cmp_hp(verts[edges[i].a], pieces[i].start) == 0, "edge start");
        CHECK(cmp_hp(verts[edges[i].b], pieces[i].end) == 0, "edge end");
    }
    CHECK(agr.ecount == spl.outcount, "all pieces represented");
}

int main(void) {
    CHECK(sizeof(Edge) == 16, "edge layout");
    {
        Seg s[2] = {{0,0,10,10}, {0,10,10,0}};
        run_case(s, 2);
    }
    {
        Seg s[2] = {{5,0,5,10}, {0,5,10,5}};
        run_case(s, 2);
    }
    for (int t = 0; t < 200; t++) {
        Seg s[10];
        for (int i = 0; i < 10; i++) {
            s[i] = (Seg){(int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100,
                         (int32_t)(rnd() % 201) - 100, (int32_t)(rnd() % 201) - 100};
        }
        run_case(s, 10);
    }
    {
        Seg s[2] = {{0,0,10,10}, {0,10,10,0}};
        Rec ints[4]; PWI pwi = {s, 2, ints, 4, 0};
        CHECK(pairwise_segment_intersections(&pwi) == 0, "full reference");
        Piece pieces[8]; SPL spl = {s, 2, ints, pwi.result, pieces, 8, 0};
        CHECK(segment_split_at_intersections(&spl) == 0, "full split");
        HP verts[2]; Edge edges[8];
        AGR agr = {pieces, spl.outcount, verts, 2, 0, edges, 8, 0};
        CHECK(segment_arrangement_graph(&agr) == 1, "vertex capacity full");
        CHECK(agr.vcount == 2, "vertex partial count");
    }
    {
        HP v[1]; Edge e[1];
        AGR agr = {NULL, 0, v, 1, 0, e, 1, 0};
        CHECK(segment_arrangement_graph(&agr) == 0 && agr.vcount == 0 && agr.ecount == 0, "empty");
        agr.verts = NULL;
        CHECK(segment_arrangement_graph(&agr) == 3, "null vertices");
        CHECK(segment_arrangement_graph(NULL) == 3, "null context");
    }

    printf("segment_arrangement_graph: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

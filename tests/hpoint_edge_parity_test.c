#include <stdint.h>
#include <stdio.h>

typedef struct { __int128 x, y, den; } HP;
typedef struct { uint32_t a, b, seg, piece; } Edge;

typedef struct {
    const HP *query;
    const HP *vertices;
    uint32_t vertex_count;
    uint32_t reserved0;
    const Edge *edges;
    uint32_t edge_count;
    uint32_t reserved1;
    const uint8_t *edge_mask;
} HECtx;

extern int hpoint_edge_parity(const HECtx *ctx);
extern int hpoint_edge_cross(const HP *q, const HP *a, const HP *b);

static int failures;

#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, msg); failures++; } \
} while (0)

static int parity(const HP *q, const HP *v, uint32_t vc, const Edge *e,
                  uint32_t ec, const uint8_t *m)
{
    HECtx c = { q, v, vc, 0, e, ec, 0, m };
    return hpoint_edge_parity(&c);
}

int main(void)
{
    const HP v[4] = {
        {0, 0, 1}, {10, 0, 1}, {10, 10, 1}, {0, 10, 1}
    };
    const Edge e[4] = {
        {0, 1, 0, 0}, {1, 2, 1, 0}, {2, 3, 2, 0}, {3, 0, 3, 0}
    };
    const uint8_t m[4] = {1, 2, 4, 8};
    const uint8_t ones[4] = {1, 1, 1, 1};
    const HP inside = {5, 5, 1};
    const HP outside_right = {15, 5, 1};
    const HP outside_left = {-5, 5, 1};
    const HP on_bottom = {5, 0, 1};
    const HP on_left = {0, 5, 1};
    const HP on_vertex = {0, 0, 1};
    const HP on_right = {10, 5, 1};
    const HP half = {1, 1, 2};
    const HP bad = {1, 1, -1};

    CHECK(parity(&inside, v, 4, e, 4, ones) == 1, "inside parity");
    CHECK(parity(&outside_right, v, 4, e, 4, ones) == 0, "right outside parity");
    CHECK(parity(&outside_left, v, 4, e, 4, ones) == 0, "left outside parity");
    CHECK(parity(&inside, v, 4, e, 4, m) == 2, "inside crossed mask");
    CHECK(parity(&outside_right, v, 4, e, 4, m) == 0, "right crossed mask");
    CHECK(parity(&outside_left, v, 4, e, 4, m) == (2 ^ 8), "left crossed masks");
    CHECK(parity(&half, v, 4, e, 4, ones) == 1, "rational inside");
    CHECK(parity(&on_bottom, v, 4, e, 4, ones) == -2, "horizontal boundary");
    CHECK(parity(&on_left, v, 4, e, 4, ones) == -2, "vertical boundary");
    CHECK(parity(&on_right, v, 4, e, 4, ones) == -2, "right boundary");
    CHECK(parity(&on_vertex, v, 4, e, 4, ones) == -2, "vertex boundary");
    CHECK(parity(&bad, v, 4, e, 4, ones) == -1, "negative query denominator");
    CHECK(hpoint_edge_parity(NULL) == -1, "null context");
    CHECK(hpoint_edge_cross(&inside, &v[0], &v[1]) == 0, "ray misses bottom");
    CHECK(hpoint_edge_cross(&on_bottom, &v[0], &v[1]) == -2, "ray on bottom");
    CHECK(hpoint_edge_cross(&inside, &v[1], &v[2]) == 1, "ray hits right");
    CHECK(hpoint_edge_cross(&outside_left, &v[1], &v[2]) == 1, "left ray hits right");
    CHECK(hpoint_edge_cross(&outside_right, &v[1], &v[2]) == 0, "right ray misses right");
    CHECK(hpoint_edge_cross(&on_right, &v[1], &v[2]) == -2, "ray on right");
    CHECK(hpoint_edge_cross(&inside, &v[2], &v[1]) == 1, "ray hits downward right");
    CHECK(hpoint_edge_cross(&bad, &v[1], &v[2]) == -1, "bad query denominator");
    {
        Edge bad_edges[1] = { {0, 4, 0, 0} };
        CHECK(parity(&inside, v, 4, bad_edges, 1, ones) == -1,
              "out-of-range edge vertex");
    }

    printf("hpoint_edge_parity: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

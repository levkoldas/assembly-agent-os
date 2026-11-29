/* Independent checks for triangle-mesh adjacency and edge flips. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int32_t x, y; } Pt;
typedef struct {
    uint32_t v0, v1, v2;
    int32_t n0, n1, n2;
} Tri;
typedef struct {
    uint64_t tris;
    uint64_t count;
    uint64_t capacity;
    uint64_t size;
} Mesh;

extern uint32_t mesh2d_init(Mesh *m, Tri *t, uint64_t cap);
extern uint32_t mesh2d_add(Mesh *m, uint32_t v0, uint32_t v1, uint32_t v2,
                           uint32_t *index);
extern uint32_t mesh2d_set_neighbor(Mesh *m, uint32_t t, uint32_t edge,
                                    int32_t neighbor);
extern uint32_t mesh2d_flip_illegal(Mesh *m, const Pt *points,
                                    uint64_t point_count, uint32_t t,
                                    uint32_t edge, uint32_t *flipped);

enum { MESH_OK = 0, MESH_EINVAL = 1, MESH_EFULL = 2 };

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static uint32_t add(Mesh *m, Tri *t, uint32_t a, uint32_t b, uint32_t c)
{
    uint32_t idx = 0xffffffff;
    check(mesh2d_add(m, a, b, c, &idx) == MESH_OK, "add");
    check(idx < m->capacity, "add index");
    check(t[idx].v0 == a && t[idx].v1 == b && t[idx].v2 == c, "add verts");
    check(t[idx].n0 == -1 && t[idx].n1 == -1 && t[idx].n2 == -1,
          "add neighbours");
    return idx;
}

int main(void)
{
    Pt p[4] = {{0, 0}, {2, 0}, {0, 2}, {2, 1}};
    Tri t[8];
    Mesh m;
    check(mesh2d_init(&m, t, 8) == MESH_OK, "init");
    check(m.size == 32 && m.count == 0, "init fields");
    uint32_t a = add(&m, t, 0, 1, 2);
    uint32_t b = add(&m, t, 3, 2, 1);
    check(a == 0 && b == 1, "indices");
    check(mesh2d_set_neighbor(&m, a, 0, b) == MESH_OK, "link a");
    check(mesh2d_set_neighbor(&m, b, 0, a) == MESH_OK, "link b");
    uint32_t flipped = 9;
    check(mesh2d_flip_illegal(&m, p, 4, a, 0, &flipped) == MESH_OK,
          "flip status");
    check(flipped == 1, "flip result");
    check(t[a].v0 == 0 && t[a].v1 == 1 && t[a].v2 == 3, "t verts");
    check(t[a].n0 == -1 && t[a].n1 == (int32_t)b && t[a].n2 == -1,
          "t neighbours");
    check(t[b].v0 == 0 && t[b].v1 == 3 && t[b].v2 == 2, "u verts");
    check(t[b].n0 == -1 && t[b].n1 == -1 && t[b].n2 == (int32_t)a,
          "u neighbours");
    check(mesh2d_flip_illegal(&m, p, 4, a, 0, &flipped) == MESH_OK &&
              flipped == 0,
          "boundary no flip");

    /* Legal quadrilateral: d is outside the circumcircle. */
    Pt q[4] = {{0, 0}, {2, 0}, {0, 2}, {3, 3}};
    check(mesh2d_init(&m, t, 8) == MESH_OK, "legal init");
    a = add(&m, t, 0, 1, 2);
    b = add(&m, t, 3, 2, 1);
    check(mesh2d_set_neighbor(&m, a, 0, b) == MESH_OK, "legal link a");
    check(mesh2d_set_neighbor(&m, b, 0, a) == MESH_OK, "legal link b");
    check(mesh2d_flip_illegal(&m, q, 4, a, 0, &flipped) == MESH_OK &&
              flipped == 0,
          "legal no flip");
    check(t[a].v0 == 0 && t[a].v1 == 1 && t[a].v2 == 2, "legal unchanged");

    /* Degenerate convexity: d collinear with a-b. */
    Pt r[4] = {{0, 0}, {2, 0}, {0, 2}, {3, 0}};
    check(mesh2d_init(&m, t, 8) == MESH_OK, "degenerate init");
    a = add(&m, t, 0, 1, 2);
    b = add(&m, t, 3, 2, 1);
    check(mesh2d_set_neighbor(&m, a, 0, b) == MESH_OK, "degenerate link a");
    check(mesh2d_set_neighbor(&m, b, 0, a) == MESH_OK, "degenerate link b");
    check(mesh2d_flip_illegal(&m, r, 4, a, 0, &flipped) == MESH_OK &&
              flipped == 0,
          "nonconvex no flip");

    /* Inconsistent reciprocal adjacency. */
    check(mesh2d_init(&m, t, 8) == MESH_OK, "bad link init");
    a = add(&m, t, 0, 1, 2);
    b = add(&m, t, 3, 2, 1);
    check(mesh2d_set_neighbor(&m, a, 0, b) == MESH_OK, "bad link a");
    check(mesh2d_flip_illegal(&m, p, 4, a, 0, &flipped) == MESH_EINVAL,
          "missing reciprocal");
    check(mesh2d_set_neighbor(&m, b, 0, a) == MESH_OK, "restore link b");
    check(mesh2d_flip_illegal(&m, p, 3, a, 0, &flipped) == MESH_EINVAL,
          "missing point");
    check(mesh2d_flip_illegal(&m, p, 4, a, 9, &flipped) == MESH_EINVAL,
          "bad edge");
    check(mesh2d_set_neighbor(&m, a, 0, 99) == MESH_EINVAL, "bad neighbour");
    check(mesh2d_set_neighbor(&m, a, 3, -1) == MESH_EINVAL, "bad edge set");

    /* Capacity and header errors. */
    Tri one[1];
    check(mesh2d_init(&m, one, 1) == MESH_OK, "full init");
    check(mesh2d_add(&m, 0, 1, 2, &flipped) == MESH_OK, "full first");
    check(mesh2d_add(&m, 0, 1, 3, &flipped) == MESH_EFULL, "full second");
    check(mesh2d_init(NULL, t, 1) == MESH_EINVAL, "null ctx");
    check(mesh2d_init(&m, NULL, 1) == MESH_EINVAL, "null tris");
    check(mesh2d_init(&m, t, 0) == MESH_EINVAL, "zero cap");
    check(mesh2d_add(&m, 0, 1, 2, NULL) == MESH_EINVAL, "null index");

    printf("mesh2d_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}

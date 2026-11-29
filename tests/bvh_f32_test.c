/* bvh_f32_test.c - binned SAH BVH build in parts and ray query: tree
 * validity, traversal against brute force, and a bit-identical tree for
 * every schedule (tests/parts_harness.h) and every parts count. */
#include "parts_harness.h"
#include <stdio.h>
#include <time.h>

extern uint64_t bvh_node_capacity(uint64_t);
extern int bvh_build_f32_plan(void *, uint32_t);
extern int bvh_build_f32_part(void *, uint32_t, void *);
extern int bvh_build_f32_merge(void *);
extern int bvh_ray_query_f32(void *);

typedef struct { float b[6]; uint32_t left, count; } Node;

typedef struct {
    PartsHeader h;
    uint64_t n;
    const float *boxes;
    uint32_t *order;
    Node *nodes;
    uint64_t node_cap;
    uint64_t leaf_size;
    uint32_t root, pad;
    uint64_t nodes_used;
    uint8_t internal[104];
} BV;
_Static_assert(sizeof(BV) == 200, "BV_SIZE");

/* Plans and runs a build; returns the plan or drive status. */
static int build(BV *bv, uint32_t parts, int mode, unsigned threads,
                 uint64_t seed)
{
    int rc = bvh_build_f32_plan(bv, parts);
    if (rc)
        return rc;
    void *shared = aligned_alloc(64, (bv->h.shared_work + 64) & ~63ULL);
    if (!shared)
        abort();
    memset(shared, 0x5A, bv->h.shared_work);
    bv->h.shared = shared;
    rc = parts_drive(bv, bvh_build_f32_part, bvh_build_f32_merge, mode,
                     threads, seed);
    free(shared);
    return rc;
}

static BV bv_make(const float *boxes, uint32_t n, uint32_t *order,
                  Node *nodes, uint64_t nc, uint32_t leaf)
{
    BV bv;
    memset(&bv, 0, sizeof bv);
    bv.n = n;
    bv.boxes = boxes;
    bv.order = order;
    bv.nodes = nodes;
    bv.node_cap = nc;
    bv.leaf_size = leaf;
    return bv;
}

typedef struct {
    const Node *nodes;
    const uint32_t *order;
    const float *boxes;
    uint32_t root, pad;
    uint32_t *stack;
    uint64_t stack_cap;
    const float *origin;
    const float *dir;
    float tmin, tmax;
    uint32_t *out;
    uint64_t cap;
    uint64_t count;
} BQ;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x452821e638d01377ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}
static float frnd(void) { return (float)((int32_t)rnd() / 2147483648.0); }

static int ray_box(const float *o, const float *d, const float *b,
                   float tmin, float tmax) {
    for (int a = 0; a < 3; a++) {
        float lo = b[a], hi = b[a + 3];
        if (d[a] == 0.0f) {
            if (o[a] < lo || o[a] > hi) return 0;
            continue;
        }
        float inv = 1.0f / d[a];
        float t1 = (lo - o[a]) * inv;
        float t2 = (hi - o[a]) * inv;
        if (t1 > t2) { float z = t1; t1 = t2; t2 = z; }
        if (t1 > tmin) tmin = t1;
        if (t2 < tmax) tmax = t2;
        if (tmin > tmax) return 0;
    }
    return 1;
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

static int validate_tree(uint32_t idx, const Node *nodes, uint32_t used,
                         const uint32_t *order, const float *boxes, uint32_t n,
                         uint8_t *seen, uint32_t *leaf_count) {
    if (idx >= used) return 0;
    const Node *nd = &nodes[idx];
    if (nd->count) {
        if (nd->left + nd->count > n) return 0;
        (*leaf_count)++;
        for (uint32_t i = 0; i < nd->count; i++) {
            uint32_t p = order[nd->left + i];
            if (p >= n || seen[p]) return 0;
            seen[p] = 1;
            const float *b = boxes + (uint64_t)p * 6;
            for (int a = 0; a < 3; a++)
                if (b[a] < nd->b[a] || b[a + 3] > nd->b[a + 3]) return 0;
        }
        return 1;
    }
    if (nd->left + 1 >= used) return 0;
    if (!validate_tree(nd->left, nodes, used, order, boxes, n, seen, leaf_count))
        return 0;
    if (!validate_tree(nd->left + 1, nodes, used, order, boxes, n, seen, leaf_count))
        return 0;
    const Node *l = &nodes[nd->left];
    const Node *r = &nodes[nd->left + 1];
    for (int a = 0; a < 3; a++) {
        if (l->b[a] < nd->b[a] || r->b[a] < nd->b[a]) return 0;
        if (l->b[a + 3] > nd->b[a + 3] || r->b[a + 3] > nd->b[a + 3])
            return 0;
    }
    return 1;
}

static void invalid_arguments(void)
{
    float box[6] = {0, 0, 0, 1, 1, 1};
    uint32_t order[1];
    Node nodes[1];
    BV bv = bv_make(box, 1, order, nodes, 1, 1);
    check(bvh_build_f32_plan(NULL, 1) == 1, "null context");
    check(bvh_build_f32_plan(&bv, 0) == 1, "zero parts");
    BV bad = bv;
    bad.leaf_size = 0;
    check(bvh_build_f32_plan(&bad, 1) == 1, "zero leaf size");
    bad = bv;
    bad.boxes = NULL;
    check(bvh_build_f32_plan(&bad, 1) == 1, "null boxes");
    bad = bv;
    bad.order = NULL;
    check(bvh_build_f32_plan(&bad, 1) == 1, "null order");
    bad = bv;
    bad.nodes = NULL;
    check(bvh_build_f32_plan(&bad, 1) == 1, "null nodes");
    bad = bv;
    bad.n = 0x80000000ULL;
    bad.node_cap = ~0ULL;
    check(bvh_build_f32_plan(&bad, 1) == 1, "n too large");
    check(bvh_build_f32_plan(&bv, 1) == 0, "valid plan");
    void *work = malloc(bv.h.part_work);
    check(bvh_build_f32_part(&bv, 1, work) == 1, "part out of range");
    check(bvh_build_f32_part(&bv, 0, NULL) == 1, "null part work");
    bv.h.shared = NULL;
    check(bvh_build_f32_part(&bv, 0, work) == 1, "null shared work");
    free(work);
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

/* Large inputs exercise the horizontal levels: random boxes, clustered
 * boxes, and many identical boxes (unsplittable nodes).  The tree of every
 * schedule and parts count must equal the one-part serial tree. */
static void large_cases(void)
{
    static const uint32_t sizes[3] = {200000, 60000, 40000};
    for (int kind = 0; kind < 3; kind++) {
        uint32_t n = sizes[kind];
        uint32_t leaf = kind == 2 ? 4 : 2;
        float *boxes = malloc((uint64_t)n * 24);
        uint64_t nc = bvh_node_capacity(n);
        uint32_t *o1 = malloc(n * 4), *o2 = malloc(n * 4);
        Node *n1 = malloc(nc * sizeof(Node)), *n2 = malloc(nc * sizeof(Node));
        if (!boxes || !o1 || !o2 || !n1 || !n2) abort();
        for (uint32_t i = 0; i < n; i++) {
            float *b = boxes + (uint64_t)i * 6;
            for (int a = 0; a < 3; a++) {
                float c = frnd() * 100.0f, h = 0.01f + (rnd() % 64) / 128.0f;
                if (kind == 1) c = (float)(rnd() % 4) * 40.0f + frnd();
                if (kind == 2) {
                    c = (i % 3) ? 5.0f : 0.0f;
                    h = 1.0f;
                }
                b[a] = c - h;
                b[a + 3] = c + h;
            }
        }
        BV ref = bv_make(boxes, n, o1, n1, nc, leaf);
        double t0 = now();
        check(build(&ref, 1, PARTS_SERIAL, 1, 1) == 0, "large serial build");
        double t1 = now() - t0;
        check(ref.h.phase == 1, "one part builds one subtree phase");
        uint8_t *seen = calloc(n, 1);
        uint32_t leaves = 0;
        check(validate_tree(ref.root, n1, (uint32_t)ref.nodes_used, o1, boxes,
                            n, seen, &leaves), "large tree structure");
        uint32_t total = 0;
        for (uint32_t i = 0; i < n; i++) total += seen[i];
        check(total == n, "large: all primitives once");
        free(seen);
        static const uint32_t parts[4] = {64, 8, 3, 2};
        for (int pi = 0; pi < 4; pi++) {
            for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
                int full = kind == 0 && pi == 1 && mode == PARTS_THREADS;
                unsigned lo = mode == PARTS_THREADS ? (full ? 1 : 4) : 1;
                unsigned hi = mode == PARTS_THREADS ? (full ? 8 : 4) : 1;
                for (unsigned w = lo; w <= hi; w++) {
                    BV bv = bv_make(boxes, n, o2, n2, nc, leaf);
                    memset(n2, 0xCC, nc * sizeof(Node));
                    memset(o2, 0xCC, n * 4);
                    t0 = now();
                    int rc = build(&bv, parts[pi], mode, w, 977u * w + pi);
                    double t = now() - t0;
                    check(rc == 0, "large parts build");
                    if (kind == 0 && n >= 4096u * parts[pi])
                        check(bv.h.phase > 2, "horizontal levels ran");
                    check(bv.root == ref.root &&
                              bv.nodes_used == ref.nodes_used &&
                              !memcmp(n2, n1, ref.nodes_used * sizeof(Node)) &&
                              !memcmp(o2, o1, (uint64_t)n * 4),
                          "bit-identical tree across parts and schedules");
                    if (full && (w == 1 || w == 8))
                        fprintf(stderr, "bvh_f32: n=%u 8 parts W=%u %.3f s "
                                "(1-part serial %.3f s)\n", n, w, t, t1);
                }
            }
        }
        for (unsigned q = 0; q < 64; q++) {
            float origin[3], dir[3];
            for (int a = 0; a < 3; a++) {
                origin[a] = frnd() * 120.0f;
                dir[a] = (rnd() % 5 == 0) ? 0.0f : frnd();
            }
            uint32_t *out = malloc(n * 4), *refo = malloc(n * 4);
            uint32_t *stack = malloc((n + 4) * 4);
            if (!out || !refo || !stack) abort();
            uint32_t rn = 0;
            for (uint32_t i = 0; i < n; i++)
                if (ray_box(origin, dir, boxes + (uint64_t)i * 6, 0.0f, 1000.0f))
                    refo[rn++] = i;
            BQ bq = {n1, o1, boxes, ref.root, 0, stack, n + 4, origin, dir,
                     0.0f, 1000.0f, out, n, 0};
            check(bvh_ray_query_f32(&bq) == 0, "large query status");
            check(bq.count == rn, "large query count");
            qsort(out, bq.count, 4, cmp_u32);
            check(memcmp(out, refo, (uint64_t)rn * 4) == 0, "large query ids");
            free(out); free(refo); free(stack);
        }
        free(boxes); free(o1); free(o2); free(n1); free(n2);
    }
}

int main(void) {
    check(bvh_node_capacity(0) == 0, "capacity zero");
    check(bvh_node_capacity(5) == 9, "capacity five");

    for (unsigned t = 0; t < 1500; t++) {
        uint32_t n = 1 + (rnd() % 48);
        uint32_t leaf = 1 + (rnd() % 8);
        float *boxes = malloc((uint64_t)n * 6 * sizeof(float));
        uint32_t *order = malloc(n * sizeof(uint32_t));
        uint64_t nc = bvh_node_capacity(n);
        Node *nodes = calloc(nc, sizeof(Node));
        check(boxes && order && nodes, "allocation");
        if (!boxes || !order || !nodes) return 1;
        for (uint32_t i = 0; i < n; i++) {
            float *b = boxes + (uint64_t)i * 6;
            for (int a = 0; a < 3; a++) {
                float c = frnd() * 20.0f;
                float h = 0.05f + (float)(rnd() % 100) / 200.0f;
                b[a] = c - h;
                b[a + 3] = c + h;
            }
        }
        BV bv = bv_make(boxes, n, order, nodes, nc, leaf);
        check(build(&bv, 1 + t % 8, t % 3, 1 + t % 4, t) == 0, "build status");
        check(bv.root == 0, "root");
        check(bv.nodes_used >= 1 && bv.nodes_used <= nc, "node count");
        uint8_t *seen = calloc(n, 1);
        uint32_t leaves = 0;
        check(validate_tree(bv.root, nodes, (uint32_t)bv.nodes_used, order,
                            boxes, n, seen, &leaves), "tree structure");
        uint32_t total = 0;
        for (uint32_t i = 0; i < n; i++) total += seen[i];
        check(total == n, "all primitives once");

        for (unsigned q = 0; q < 12; q++) {
            float origin[3], dir[3];
            for (int a = 0; a < 3; a++) {
                origin[a] = frnd() * 30.0f;
                dir[a] = (rnd() % 5 == 0) ? 0.0f : frnd();
            }
            float tmin = 0.0f, tmax = 1000.0f;
            uint32_t *out = malloc(n * sizeof(uint32_t));
            uint32_t *ref = malloc(n * sizeof(uint32_t));
            uint32_t *stack = malloc((n + 4) * sizeof(uint32_t));
            check(out && ref && stack, "query allocation");
            if (!out || !ref || !stack) return 1;
            uint32_t rn = 0;
            for (uint32_t i = 0; i < n; i++)
                if (ray_box(origin, dir, boxes + (uint64_t)i * 6, tmin, tmax))
                    ref[rn++] = i;
            BQ bq = {nodes, order, boxes, bv.root, 0, stack, n + 4,
                     origin, dir, tmin, tmax, out, n, 0};
            check(bvh_ray_query_f32(&bq) == 0, "query status");
            check(bq.count == rn, "query count");
            qsort(out, bq.count, 4, cmp_u32);
            qsort(ref, rn, 4, cmp_u32);
            check(memcmp(out, ref, bq.count * 4) == 0, "query ids");
            if (rn) {
                bq.cap = rn - 1;
                bq.count = 0;
                check(bvh_ray_query_f32(&bq) == 2, "short output status");
                check(bq.count == rn - 1, "short output count");
            }
            if (bv.nodes_used > 1) {
                float so[3], sd[3] = {0.0f, 0.0f, 0.0f};
                for (int a = 0; a < 3; a++)
                    so[a] = (nodes[0].b[a] + nodes[0].b[a + 3]) * 0.5f;
                BQ sq = bq;
                sq.origin = so;
                sq.dir = sd;
                sq.stack_cap = 1;
                sq.cap = n;
                sq.count = 0;
                check(bvh_ray_query_f32(&sq) == 1, "short stack");
            }
            free(out); free(ref); free(stack);
        }

        BV small = bv;
        small.node_cap = nc - 1;
        check(bvh_build_f32_plan(&small, 1) == 2, "short node array");
        free(boxes); free(order); free(nodes); free(seen);
    }

    BV empty = bv_make(NULL, 0, NULL, NULL, 0, 1);
    check(build(&empty, 4, PARTS_SERIAL, 1, 1) == 0, "empty build");
    check(empty.root == 0xffffffffu && empty.nodes_used == 0, "empty outputs");
    BQ eq = {NULL, NULL, NULL, 0xffffffffu, 0, NULL, 0, NULL, NULL, 0, 1,
             NULL, 0, 0};
    check(bvh_ray_query_f32(&eq) == 1, "empty query validates pointers");

    invalid_arguments();
    large_cases();
    if (failures) { printf("bvh_f32: %d failures\n", failures); return 1; }
    printf("bvh_f32: all tests passed\n");
    return 0;
}

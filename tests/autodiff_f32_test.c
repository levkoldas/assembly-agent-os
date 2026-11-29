/* Independent fixed-graph JVP/VJP tests. */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint16_t op, flags;
    uint32_t a, b, out;
    uint64_t aux;
} Node;

typedef struct {
    Node *nodes;
    uint32_t nvalues, count;
    float *values, *adjoint, *tangent;
    uint32_t status, nodecap;
} AD;

_Static_assert(sizeof(Node) == 24, "node layout");
_Static_assert(offsetof(Node, out) == 12, "node out offset");
_Static_assert(sizeof(AD) == 48, "ctx layout");
_Static_assert(offsetof(AD, values) == 16, "values offset");
_Static_assert(offsetof(AD, status) == 40, "status offset");

extern long ad_init(AD *);
extern long ad_forward(AD *);
extern long ad_reverse(AD *);
extern long ad_jvp(AD *);

#define ADD 0
#define SUB 1
#define MUL 2
#define EXP 3
#define LOG 4
#define RELU 5

static int closef(float got, double want, double tol)
{
    return fabs((double)got - want) <= tol;
}

static double ref_f(double x, double y)
{
    return log(exp(x) * y + 1.0);
}

int main(void)
{
    float vals[8] = {0};
    float adj[8] = {0};
    float tan[8] = {0};
    Node nodes[4] = {
        {EXP, 0, 0, 0, 2, 0},
        {MUL, 0, 2, 1, 3, 0},
        {ADD, 0, 3, 5, 4, 0},
        {LOG, 0, 4, 0, 6, 0},
    };
    AD a = {nodes, 8, 4, vals, adj, tan, 0, 8};
    if (ad_init(&a) != 0) {
        fprintf(stderr, "init\n");
        return 1;
    }
    double x = 1.25, y = 0.7;
    vals[0] = (float)x;
    vals[1] = (float)y;
    vals[5] = 1.0f;
    if (ad_forward(&a) != 0) {
        fprintf(stderr, "forward\n");
        return 1;
    }
    double f = ref_f(x, y);
    if (!closef(vals[6], f, 1e-4)) {
        fprintf(stderr, "value %f vs %f\n", vals[6], f);
        return 1;
    }
    double e = exp(x);
    double den = e * y + 1.0;
    double dx = e * y / den;
    double dy = e / den;

    memset(adj, 0, sizeof adj);
    adj[6] = 1.0f;
    if (ad_reverse(&a) != 0) {
        fprintf(stderr, "reverse\n");
        return 1;
    }
    if (!closef(adj[0], dx, 2e-4) || !closef(adj[1], dy, 2e-4)) {
        fprintf(stderr, "adj %f %f want %f %f\n", adj[0], adj[1], dx, dy);
        return 1;
    }

    memset(tan, 0, sizeof tan);
    tan[0] = 1;
    if (ad_jvp(&a) != 0 || !closef(tan[6], dx, 2e-4)) {
        fprintf(stderr, "jvp dx %f want %f\n", tan[6], dx);
        return 1;
    }
    memset(tan, 0, sizeof tan);
    tan[1] = 1;
    if (ad_jvp(&a) != 0 || !closef(tan[6], dy, 2e-4)) {
        fprintf(stderr, "jvp dy %f want %f\n", tan[6], dy);
        return 1;
    }

    /* Finite-difference check of the reverse pass. */
    {
        double h = 1e-4;
        vals[0] = (float)(x + h);
        ad_forward(&a);
        double fp = vals[6];
        vals[0] = (float)(x - h);
        ad_forward(&a);
        double fm = vals[6];
        double fd = (fp - fm) / (2 * h);
        if (!closef(adj[0], fd, 1e-3)) {
            fprintf(stderr, "fd %f vs %f\n", adj[0], fd);
            return 1;
        }
        vals[0] = (float)x;
        ad_forward(&a);
    }

    /* SUB/RELU/MUL graph. */
    {
        float v2[8] = {0};
        float g2[8] = {0}, t2[8] = {0};
        Node n2[3] = {
            {SUB, 0, 0, 1, 2, 0},
            {RELU, 0, 4, 0, 5, 0},
            {MUL, 0, 2, 5, 6, 0},
        };
        AD b = {n2, 8, 3, v2, g2, t2, 0, 3};
        if (ad_init(&b) != 0) return 1;
        v2[0] = 2; v2[1] = 5; v2[4] = 3;
        if (ad_forward(&b) != 0) return 1;
        if (v2[6] != -9.0f) {
            fprintf(stderr, "sub/relu %f\n", v2[6]);
            return 1;
        }
        g2[6] = 1;
        if (ad_reverse(&b) != 0) return 1;
        if (g2[0] != 3.0f || g2[1] != -3.0f || g2[4] != -3.0f) {
            fprintf(stderr, "sub/relu grads %f %f %f\n", g2[0], g2[1], g2[4]);
            return 1;
        }
        /* Negative RELU has zero derivative. */
        v2[4] = -3;
        g2[6] = 1;
        memset(g2, 0, sizeof g2);
        g2[6] = 1;
        if (ad_forward(&b) != 0 || ad_reverse(&b) != 0) return 1;
        if (g2[4] != 0.0f) {
            fprintf(stderr, "relu negative grad %f\n", g2[4]);
            return 1;
        }
    }

    /* Aliasing an input with the output is rejected. */
    {
        Node bad[1] = {{ADD, 0, 0, 1, 0, 0}};
        float v3[4] = {0}, g3[4] = {0}, t3[4] = {0};
        AD c = {bad, 4, 1, v3, g3, t3, 0, 1};
        if (ad_init(&c) != 1) {
            fprintf(stderr, "alias not rejected\n");
            return 1;
        }
    }

    /* Two independent contexts. */
    {
        Node n3[1] = {{MUL, 0, 0, 1, 2, 0}};
        float v3[4] = {2, 3, 0, 0}, v4[4] = {4, 5, 0, 0};
        float g3[4] = {0}, g4[4] = {0}, t3[4] = {0}, t4[4] = {0};
        AD c = {n3, 4, 1, v3, g3, t3, 0, 1};
        AD d = {n3, 4, 1, v4, g4, t4, 0, 1};
        if (ad_init(&c) || ad_init(&d)) return 1;
        if (ad_forward(&c) || ad_forward(&d)) return 1;
        if (v3[2] != 6 || v4[2] != 20) return 1;
    }

    puts("autodiff: all tests passed");
    return 0;
}

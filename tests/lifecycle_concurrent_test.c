#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_cpu.h"

/* Mirrors runtime/lifecycle.inc.  The runtime owns one static record. */
#define LC_REQ_SUSPEND 3
#define LC_EV_BEGIN 1
#define LC_EV_REOPENED 8

extern int life_init(void);
extern int life_request(int kind);
extern int life_cancel(void);
extern int life_state(void);
extern int life_gate(void);
extern unsigned long long life_generation(void);
extern int life_advance(int event, int arg);

static pthread_barrier_t barrier;

typedef struct {
    int kind;
    int rc;
} request_arg;

static void *request_thread(void *p)
{
    request_arg *a = p;
    host_cpu_bind_thread();
    pthread_barrier_wait(&barrier);
    a->rc = life_request(a->kind);
    return NULL;
}

static void *cancel_thread(void *p)
{
    int *rc = p;
    host_cpu_bind_thread();
    pthread_barrier_wait(&barrier);
    *rc = life_cancel();
    return NULL;
}

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        fprintf(stderr, "FAIL %s\n", msg);
        failures++;
    }
}

static void concurrent_requests(void)
{
    request_arg args[2];
    pthread_t th[2];

    for (int i = 0; i < 2000; i++) {
        check(life_init() == 0, "init concurrent request");
        check(life_state() == 0, "state running before request");
        pthread_barrier_init(&barrier, NULL, 3);
        args[0].kind = LC_REQ_SUSPEND;
        args[1].kind = LC_REQ_SUSPEND;
        args[0].rc = args[1].rc = -1;
        pthread_create(&th[0], NULL, request_thread, &args[0]);
        pthread_create(&th[1], NULL, request_thread, &args[1]);
        pthread_barrier_wait(&barrier);
        pthread_join(th[0], NULL);
        pthread_join(th[1], NULL);
        pthread_barrier_destroy(&barrier);
        int accepted = (args[0].rc == 0) + (args[1].rc == 0);
        int refused = (args[0].rc == 1) + (args[1].rc == 1);
        check(accepted == 1 && refused == 1, "exactly one concurrent request");
        check(life_state() == 0, "state unchanged by pending request");
        check(life_gate() == 0, "gate open while request pending");
        check(life_cancel() == 0, "cancel pending request");
        check(life_cancel() == 1, "second cancel refused");
    }
}

static void concurrent_cancels(void)
{
    enum { THREADS = 8 };
    int rc[THREADS];
    pthread_t th[THREADS];

    for (int i = 0; i < 2000; i++) {
        check(life_init() == 0, "init concurrent cancel");
        check(life_request(LC_REQ_SUSPEND) == 0, "request suspend");
        check(life_advance(LC_EV_BEGIN, 0) == 0, "begin quiesce");
        check(life_state() != 0, "not running while quiescing");
        check(life_gate() == 1, "gate blocked while quiescing");
        pthread_barrier_init(&barrier, NULL, THREADS + 1);
        for (int t = 0; t < THREADS; t++) {
            rc[t] = -1;
            pthread_create(&th[t], NULL, cancel_thread, &rc[t]);
        }
        pthread_barrier_wait(&barrier);
        for (int t = 0; t < THREADS; t++)
            pthread_join(th[t], NULL);
        pthread_barrier_destroy(&barrier);
        int won = 0, refused = 0;
        for (int t = 0; t < THREADS; t++) {
            won += rc[t] == 0;
            refused += rc[t] == 1;
        }
        check(won == 1 && refused == THREADS - 1, "one cancel winner");
        check(life_advance(LC_EV_REOPENED, 0) == 0, "reopen after cancel");
        check(life_state() == 0, "running after cancel reopen");
        check(life_gate() == 0, "gate open after cancel reopen");
        check(life_generation() == 1,
              "generation advanced once per reopen");
    }
}

int main(void)
{
    host_cpu_bind_thread();
    if (life_init() != 0)
        return 1;
    concurrent_requests();
    concurrent_cancels();
    if (failures) {
        printf("lifecycle concurrent: %d failures\n", failures);
        return 1;
    }
    printf("lifecycle concurrent: PASS\n");
    return 0;
}

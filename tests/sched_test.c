/* sched_test.c - host checks of the EEVDF run queue in runtime/sched.asm.
 *
 * Pick order: three fair tasks, weights 2048/1024/1024, 3 ms requests, each
 * run for its full request. Hand-computed from the EEVDF rules (Stoica &
 * Abdel-Wahab 1995): V advances by t*1024/4096 per run; ve += t*1024/w;
 * vd = ve + 3 ms*1024/w; ties on vd break by record address (A<B<C).
 * Expected order A B A C A B A C, giving A twice the service of B and C.
 * Lag clamp: a task waking with lag +100 ms resumes at V - 6 ms.
 *
 * Slice timer: schedule() (entered through sched_irq_exit with the CPU
 * record as the GS base) leaves a still-queued request timer untouched when
 * the same task keeps the CPU (no cancel, arm or re-key), arms a fresh one
 * at RQ_CLOCK + slice when it had expired, and the idle task with no
 * throttled deadline task cancels a queued timer.
 *
 * Steal: update_curr charges the running task the wall interval minus the
 * steal clock's advance over it (10 ms with 4 ms stolen charges 6 ms),
 * clamps steal larger than the interval to it and drops the excess (the
 * next interval is charged in full), and moves the steal mark across an
 * idle interval so steal taken while idle is never billed to a task.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <asm/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

/* offsets from runtime/sched.asm and defs.inc */
enum { T_STATE = 20, T_WEIGHT = 28, T_VE = 32, T_VD = 40, T_LAG = 48, T_SLICE = 56,
       T_PRIO = 80, T_AFFINITY = 96, T_CLASS = 104, T_SIZE = 2304 };
enum { CPU_SELF = 32, CPU_SCHED = 128, RQ_V = CPU_SCHED + 24, RQ_NR = CPU_SCHED + 16,
       RQ_WSUM = CPU_SCHED + 20, RQ_CURR = CPU_SCHED + 32, RQ_IDLE = CPU_SCHED + 40,
       RQ_RESCHED = 76 /* defs.inc CPU_RESCHED */, RQ_STARTED = CPU_SCHED + 49, RQ_CLOCK = CPU_SCHED + 56,
       RQ_SLICE_T = CPU_SCHED + 64, RQ_STEAL = CPU_SCHED + 176, HTIMER_INDEX = 16,
       HTIMER_NONE = -1 };
enum { TS_RUNNING = 2 };

extern void sched_rq_enqueue(void *rq, void *task);
extern void sched_rq_dequeue(void *rq, void *task);
extern void *sched_rq_pick(void *rq);
extern void sched_rq_charge(void *rq, void *task, uint64_t ns);
extern void sched_rq_wake_ve(void *rq, void *task);
extern void sched_irq_exit(void);

/* link-time requirements of sched.o that these entry points never call */
uint8_t cpu_data[16 * 512];
uint32_t cpu_count;
/* sched_spawn_deadline's stack: one live allocation at a time */
static void *vmap_live;
static int n_vmap_free;
void *vmap_alloc(uint32_t pages)
{
    vmap_live = aligned_alloc(4096, (size_t)pages * 4096);
    return vmap_live;
}
void vmap_free(void *va, uint32_t pages)
{
    (void)pages;
    if (va != vmap_live) abort();
    free(va);
    vmap_live = NULL;
    n_vmap_free++;
}
extern void *sched_spawn_deadline(void (*entry)(void *), void *arg, uint64_t budget_ns,
                                  uint64_t period_ns, uint32_t cpu, const char *name);
extern uint32_t sched_cbs_used;
static void never_run(void *arg) { (void)arg; abort(); }

/* schedule()'s clock, steal clock and timer calls, counted */
static uint64_t now_ns;
uint64_t steal_ns;
static int n_arm, n_cancel, n_retime;
static uint64_t arm_deadline;
uint64_t time_now_ns(void) { return now_ns; }
/* time_steal_ns clobbers only rax and rcx (platform/time.inc); update_curr
 * keeps the wall interval in r8 across the call, so the fake is exact asm. */
__asm__(".globl time_steal_ns\n"
        "time_steal_ns:\n"
        "\tmovq steal_ns(%rip), %rax\n"
        "\tret\n");
uint64_t time_ns_to_tsc(uint64_t ns) { return ns; } /* identity: deadlines stay in ns */
int timer_arm(void *t, uint64_t deadline, int kind, uint64_t arg)
{
    (void)t, (void)kind, (void)arg;
    n_arm++;
    arm_deadline = deadline;
    return 0;
}
int timer_cancel(void *t) { (void)t; n_cancel++; return 0; }
int timer_retime(void *t, uint64_t deadline) { (void)t, (void)deadline; n_retime++; return 0; }
void wait_complete(void) { abort(); }
void panic(void) { abort(); }
void serial_line_flush(void) { abort(); } /* no test task leaves blocked */
void serial_lines_start(void) {}

#define F64(p, o) (*(uint64_t *)((uint8_t *)(p) + (o)))
#define F32(p, o) (*(uint32_t *)((uint8_t *)(p) + (o)))

static uint8_t rq[1024];
static uint8_t tasks[3][T_SIZE] __attribute__((aligned(64)));
static uint8_t idle_task[T_SIZE] __attribute__((aligned(64)));

static void init_task(void *t, uint32_t w, uint64_t prio)
{
    memset(t, 0, T_SIZE);
    F32(t, T_WEIGHT) = w;
    F64(t, T_SLICE) = 3000000;
    F64(t, T_PRIO) = prio;
    F32(t, T_AFFINITY) = 0xFFFFFFFF;
    F32(t, T_STATE) = 1;
    sched_rq_wake_ve(rq, t);
}

/* One scheduling pass on CPU 0 (cpu_data) with the given task running. */
static void reschedule(uint8_t *cur, uint32_t slice_index)
{
    uint8_t *cpu = cpu_data;
    F64(cpu, RQ_CURR) = (uint64_t)(uintptr_t)cur;
    F32(cur, T_STATE) = TS_RUNNING;
    F32(cpu, RQ_SLICE_T + HTIMER_INDEX) = slice_index;
    cpu[RQ_RESCHED] = 1;
    n_arm = n_cancel = n_retime = 0;
    now_ns += 1000;
    sched_irq_exit();
}

static int slice_timer_checks(void)
{
    uint8_t *cpu = cpu_data;
    memset(cpu, 0, 512);
    F64(cpu, CPU_SELF) = (uint64_t)(uintptr_t)cpu;
    if (syscall(SYS_arch_prctl, ARCH_SET_GS, (unsigned long)cpu) != 0) return 20;
    F64(cpu, RQ_IDLE) = (uint64_t)(uintptr_t)idle_task;
    cpu[RQ_STARTED] = 1;
    now_ns = 1000000;
    F64(cpu, RQ_CLOCK) = now_ns;
    memset(tasks[0], 0, T_SIZE);
    F32(tasks[0], T_WEIGHT) = 1024;
    F64(tasks[0], T_SLICE) = 3000000;
    F64(tasks[0], T_PRIO) = 1;
    F32(tasks[0], T_AFFINITY) = 0xFFFFFFFF;
    F32(cpu, RQ_WSUM) = 1024;                  /* the running task's weight */
    sched_rq_wake_ve(cpu, tasks[0]);

    /* same task continues, request timer still queued: no timer work */
    reschedule(tasks[0], 0);
    if (F64(cpu, RQ_CURR) != (uint64_t)(uintptr_t)tasks[0]) return 21;
    if (n_cancel || n_arm || n_retime) {
        fprintf(stderr, "continuing task touched its slice timer: cancel %d arm %d retime %d\n",
                n_cancel, n_arm, n_retime);
        return 22;
    }
    /* same task continues after its request timer fired: one fresh arm */
    reschedule(tasks[0], (uint32_t)HTIMER_NONE);
    if (n_cancel || n_retime || n_arm != 1) return 23;
    if (arm_deadline != now_ns + 3000000) return 24;
    /* idle continues with no deadline task: a queued timer is cancelled */
    F32(cpu, RQ_WSUM) = 0;
    F32(cpu, RQ_NR) = 0;
    F64(cpu, CPU_SCHED + 8) = 0;               /* RQ_ROOT: empty run queue */
    reschedule(idle_task, 0);
    if (F64(cpu, RQ_CURR) != (uint64_t)(uintptr_t)idle_task) return 25;
    if (n_cancel != 1 || n_arm || n_retime) return 26;
    return 0;
}

/* One update_curr through schedule(): `cur` keeps the CPU with its request
 * timer queued, after `wall` ns of which `stolen` were steal. */
static void charge_pass(uint8_t *cur, uint64_t wall, uint64_t stolen)
{
    uint8_t *cpu = cpu_data;
    F64(cpu, RQ_CURR) = (uint64_t)(uintptr_t)cur;
    F32(cur, T_STATE) = TS_RUNNING;
    F32(cpu, RQ_SLICE_T + HTIMER_INDEX) = 0;
    cpu[RQ_RESCHED] = 1;
    now_ns += wall;
    steal_ns += stolen;
    sched_irq_exit();
}

/* Admission precedes the first wake: a spawn that would lift the deadline
 * utilisation above CBS_LIMIT (700 per mille) returns 0, frees its stack and
 * leaves the admitted total unchanged.  (The admitted path wakes the task
 * with interrupts disabled; the guest boot check "sched deadline" covers it.) */
static int deadline_spawn_checks(void)
{
    sched_cbs_used = 600;
    if (sched_spawn_deadline(never_run, NULL, 1000000, 5333333, 0, "audio")) return 40;
    if (sched_cbs_used != 600 || n_vmap_free != 1 || vmap_live) return 41;
    sched_cbs_used = 0;
    if (sched_spawn_deadline(never_run, NULL, 5333333, 5333333, 0, "full")) return 42;
    if (sched_cbs_used != 0 || n_vmap_free != 2) return 43;
    return 0;
}

static int steal_checks(void)
{
    uint8_t *cpu = cpu_data;
    memset(cpu, 0, 512);
    F64(cpu, CPU_SELF) = (uint64_t)(uintptr_t)cpu;
    if (syscall(SYS_arch_prctl, ARCH_SET_GS, (unsigned long)cpu) != 0) return 30;
    F64(cpu, RQ_IDLE) = (uint64_t)(uintptr_t)idle_task;
    cpu[RQ_STARTED] = 1;
    now_ns = 1000000;
    steal_ns = 500000;                           /* steal before the queue started */
    F64(cpu, RQ_CLOCK) = now_ns;
    F64(cpu, RQ_STEAL) = steal_ns;
    memset(tasks[0], 0, T_SIZE);
    F32(tasks[0], T_WEIGHT) = 1024;              /* NICE0: ve advances by charged ns */
    F64(tasks[0], T_SLICE) = 3000000;
    F64(tasks[0], T_PRIO) = 1;
    F32(tasks[0], T_AFFINITY) = 0xFFFFFFFF;
    F32(cpu, RQ_WSUM) = 1024;
    sched_rq_wake_ve(cpu, tasks[0]);

    /* 10 ms wall, 4 ms stolen: 6 ms charged */
    uint64_t ve = F64(tasks[0], T_VE);
    charge_pass(tasks[0], 10000000, 4000000);
    if (F64(tasks[0], T_VE) - ve != 6000000) {
        fprintf(stderr, "steal: charged %llu ns, want 6000000\n",
                (unsigned long long)(F64(tasks[0], T_VE) - ve));
        return 31;
    }
    if (F64(cpu, RQ_CLOCK) != now_ns || F64(cpu, RQ_STEAL) != steal_ns) return 32;
    /* steal beyond the interval: nothing charged, the excess dropped */
    ve = F64(tasks[0], T_VE);
    charge_pass(tasks[0], 1000000, 3000000);
    if (F64(tasks[0], T_VE) != ve || F64(cpu, RQ_STEAL) != steal_ns) return 33;
    ve = F64(tasks[0], T_VE);
    charge_pass(tasks[0], 2000000, 0);
    if (F64(tasks[0], T_VE) - ve != 2000000) return 34;
    /* an idle interval with steal moves the mark without charging */
    F32(cpu, RQ_WSUM) = 0;
    F32(cpu, RQ_NR) = 0;
    F64(cpu, CPU_SCHED + 8) = 0;                 /* RQ_ROOT: empty run queue */
    F32(tasks[0], T_STATE) = 3;                  /* blocked: not on the queue */
    ve = F64(tasks[0], T_VE);
    charge_pass(idle_task, 5000000, 2000000);
    if (F64(cpu, RQ_CURR) != (uint64_t)(uintptr_t)idle_task) return 35;
    if (F64(tasks[0], T_VE) != ve || F64(cpu, RQ_STEAL) != steal_ns) return 36;
    F32(cpu, RQ_WSUM) = 1024;
    charge_pass(tasks[0], 1000000, 0);
    if (F64(tasks[0], T_VE) - ve != 1000000) return 37;
    return 0;
}

int main(void)
{
    const char want[] = "ABACABAC";
    char got[sizeof want] = {0};
    uint64_t prios[3][3] = {{1, 2, 3}, {3, 2, 1}, {2, 3, 1}};
    /* the pick order must not depend on the treap's random priorities */
    for (int p = 0; p < 3; p++) {
        memset(rq, 0, sizeof rq);
        for (int i = 0; i < 3; i++) {
            init_task(tasks[i], i == 0 ? 2048 : 1024, prios[p][i]);
            sched_rq_enqueue(rq, tasks[i]);
        }
        for (int step = 0; step < 8; step++) {
            uint8_t *t = sched_rq_pick(rq);
            if (!t) return 1;
            sched_rq_dequeue(rq, t);
            got[step] = (char)('A' + (t - tasks[0]) / T_SIZE);
            sched_rq_charge(rq, t, 3000000);
            /* re-queue a task that is still runnable (weight stays counted) */
            sched_rq_enqueue(rq, t);
            F32(rq, CPU_SCHED + 20) -= F32(t, T_WEIGHT); /* enqueue re-adds weight */
        }
        if (strcmp(got, want) != 0) {
            fprintf(stderr, "prio set %d: pick order %s, want %s\n", p, got, want);
            return 2;
        }
        if (F32(rq, RQ_NR) != 3) return 3;
    }
    /* lag clamp */
    memset(rq, 0, sizeof rq);
    F64(rq, RQ_V) = 50000000;
    init_task(tasks[0], 1024, 7);
    F64(tasks[0], T_LAG) = 100000000;
    sched_rq_wake_ve(rq, tasks[0]);
    if (F64(tasks[0], T_VE) != 50000000 - 6000000) return 4;
    F64(tasks[0], T_LAG) = (uint64_t)-100000000;
    sched_rq_wake_ve(rq, tasks[0]);
    if (F64(tasks[0], T_VE) != 50000000 + 6000000) return 5;
    if (F64(tasks[0], T_VD) != 56000000 + 3000000) return 6;
    int r = slice_timer_checks();
    if (!r) r = steal_checks();
    return r ? r : deadline_spawn_checks();
}

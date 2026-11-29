/* Require the guest boot checks to finish before shutting down QEMU. */
#include "qemu_probe.h"

#include <stdio.h>
#include <string.h>

/* Required ring-0 probes in their dependency order.  Internal diagnostics may
 * appear between a probe's name and its terminal status. */
static const char *const REQUIRED_PROBES[] = {
    "mem", "time", "blk", "fs", "backup", "mem smp", "sched share", "sched ymm", "sched deadline", "time smp", "console lines", "display resize", "display capture",
    "display recovery", "crypto", "codec", "text", "rng", "rtc",
    "sound", "asym", "audio codec", "video", "av2", "tls", "raster",
    "render", "path", "font", "image cache", "toolchain", "debugger", NULL,
};

/* The cross-CPU diagnostics run on the BSP before its run queue starts; on
 * a one-CPU machine nothing else can run then, so the kernel reports each
 * as "SKIP one CPU" (system/kernel.asm BOOT_ONE_CPU), accepted only when
 * the MADT reported exactly one CPU. */
static const char *const SMP_PROBES[] = {"sched share", "sched ymm", "sched deadline", "time smp", "console lines", NULL};

/* boot_console_lines (system/kernel.asm): three tasks each wrote CLINE_LINES
 * lines from several serial calls with yields between them; every line must
 * arrive whole, once, never torn by another task's output. */
enum { CLINE_LINES = 64 };

static const char *console_lines_torn(const char *t, size_t len)
{
    static char why[160];
    size_t total = qp_count(t, len, "console line ");
    if (total != 3 * CLINE_LINES) {
        snprintf(why, sizeof why, "%zu console lines, want %d", total, 3 * CLINE_LINES);
        return why;
    }
    for (char tag = 'A'; tag <= 'C'; tag++)
        for (unsigned i = 0; i < CLINE_LINES; i++) {
            char line[64];
            snprintf(line, sizeof line, "console line %c %08x %08x\n", tag, i, ~i);
            if (qp_count(t, len, line) != 1) {
                snprintf(why, sizeof why, "line '%.30s' not whole exactly once", line);
                return why;
            }
        }
    return NULL;
}

int main(void)
{
    struct qp_guest *g = qp_start("boot", NULL);
    struct qp_serial *s = qp_serial(g, true);
    bool ready = qp_wait(s, "$ ok\n", 45.0, true);
    size_t len;
    const char *t = qp_transcript(s, &len);
    bool one_cpu = qp_contains(t, len, "MADT CPUs=00000001");
    const char *required[sizeof REQUIRED_PROBES / sizeof *REQUIRED_PROBES];
    size_t n = 0;
    for (size_t k = 0; REQUIRED_PROBES[k]; k++) {
        bool smp = false;
        for (size_t m = 0; SMP_PROBES[m]; m++) smp |= !strcmp(REQUIRED_PROBES[k], SMP_PROBES[m]);
        if (!one_cpu || !smp) required[n++] = REQUIRED_PROBES[k];
    }
    required[n] = NULL;
    const char *missing = qp_incomplete_probe(t, len, required, "$ ok\n", "workspace readiness");
    if (one_cpu)
        for (unsigned k = 0; SMP_PROBES[k] && !missing; k++) {
            char line[64];
            snprintf(line, sizeof line, "%s self-test SKIP one CPU\n", SMP_PROBES[k]);
            if (qp_count(t, len, line) != 1) missing = SMP_PROBES[k];
        }
    if (!ready || !qp_contains(t, len, "assembly-agent native workspace") ||
        !qp_contains(t, len, "\nvmgenid 00000000\n") || qp_contains(t, len, "FAIL") || missing ||
        (!one_cpu && qp_contains(t, len, "SKIP one CPU")) ||
        (!one_cpu && !qp_contains(t, len, "AP online")) || qp_contains(t, len, " wp=0\n")) {
        fwrite(t, 1, len, stderr);
        if (missing) qp_fail("guest check: FAIL (missing result for %s)", missing);
        qp_fail("guest check: FAIL (boot checks did not complete cleanly)");
    }
    const char *torn = one_cpu ? NULL : console_lines_torn(t, len);
    if (torn) {
        fwrite(t, 1, len, stderr);
        qp_fail("guest check: FAIL (console lines: %s)", torn);
    }
    qp_stop(g);
    puts("guest check: PASS");
    return 0;
}

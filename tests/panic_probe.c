/* A panic raised while the serial lock is held must still reach the console
 * and the pvpanic device.
 *
 * The boot-check kernel is started with "panic-under-lock" on its command
 * line and QEMU with "-action panic=exit-failure": the injected panic must
 * print its message through the lock-free panic path, and the pvpanic
 * PANICKED event must make QEMU exit with status 1. */
#include "qemu_probe.h"

#include <stdio.h>

int main(void)
{
    struct qp_guest *g = qp_start("panic", NULL);
    struct qp_serial *s = qp_serial(g, true);
    size_t len;
    if (!qp_wait(s, "PANIC injected under serial lock", 45.0, true)) {
        const char *t = qp_transcript(s, &len);
        qp_fail("panic probe: panic message missing: %s", qp_tail(t, len, 2000));
    }
    int status = qp_wait_exit(g, 20.0);
    if (status != 1)
        qp_fail("panic probe: QEMU exit status %d, expected 1 (pvpanic PANICKED)", status);
    puts("panic probe: PASS (message printed under the serial lock; pvpanic event observed)");
    return 0;
}

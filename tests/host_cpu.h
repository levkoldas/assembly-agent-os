/* host_cpu.h - per-thread CPU record for host tests linking kernel objects
 * that take platform/spinlock.inc ticket locks (tests/host_cpu.asm). */
#ifndef HOST_CPU_H
#define HOST_CPU_H
#include <stdint.h>
#include <stdlib.h>

int host_cpu_bind(void *record);
extern const uint32_t host_cpu_record_bytes;

/* Bind the calling thread's GS base to a record of its own; call it in
 * every thread before the first ticket lock. */
static inline void host_cpu_bind_thread(void)
{
    static _Thread_local _Alignas(64) unsigned char record[8192];
    if (host_cpu_record_bytes > sizeof record || host_cpu_bind(record) != 0)
        abort();
}
#endif

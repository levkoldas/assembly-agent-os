; host_cpu.asm - host double of the per-CPU record that platform/spinlock.inc
; ticket locks address through GS (CPU_PREEMPT, CPU_RESCHED), for test
; processes linking kernel objects that take ticket locks.
;
;   host_cpu_bind(rdi = record of CPU_SIZE bytes, 64-byte aligned, or 0 for
;                 the process's static record) -> eax 0 | -errno
;       Points the calling thread's GS base at the record (Linux
;       arch_prctl(ARCH_SET_GS)).  Every thread that takes a ticket lock
;       binds its own record first: CPU_PREEMPT is per CPU.
;   host_cpu_record_bytes (u32): CPU_SIZE, for C callers sizing a record
;       (tests/host_cpu.h host_cpu_bind_thread).
;   sched_preempt_resched
;       Double of runtime/sched.asm: no host thread sets CPU_RESCHED, so it
;       is never reached; it traps if it is.

format ELF64
use64

include '../defs.inc'

public host_cpu_bind
public sched_preempt_resched
public host_cpu_record_bytes

SYS_arch_prctl = 158
ARCH_SET_GS    = 0x1001

section '.text' executable

host_cpu_bind:
    test rdi, rdi
    jnz .set
    mov rdi, host_cpu_record
.set:
    mov rsi, rdi
    mov edi, ARCH_SET_GS
    mov eax, SYS_arch_prctl
    syscall
    ret

sched_preempt_resched:
    ud2

section '.rodata' align 4

host_cpu_record_bytes: dd CPU_SIZE

section '.bss' writeable align 64

host_cpu_record: rb CPU_SIZE

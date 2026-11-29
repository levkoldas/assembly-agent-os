; fs_host_stubs.asm - host doubles for the kernel services that the
; BOOT_DIAGNOSTICS build of runtime/fs.asm imports, so the filesystem runs
; inside a Linux test or tool process.
;
; Serial output is discarded (registers preserved, as the kernel routines
; do).  Slab and page allocations, the clock and the block device forward
; to C (tests/fs_host.c) through thunks that realign the stack for the
; System V ABI.  The device serves the buffer a host tool attaches
; (fs_host_attach_device) and fails closed while none is attached; the
; RAM-volume tests never attach one and require host_device_calls to stay
; zero.  The executor, the WAIT protocol and the CPU records come from
; runtime/exec.o, tests/host_exec.c and tests/host_cpu.asm.  The MUTEX
; double is a real lock (compare-and-swap on MX_HELD, sched_yield while
; held): reader threads never take it, but writers on several threads may.

format ELF64
use64

include '../runtime/wait.inc'
include '../runtime/fs.inc'

public blk_read
public blk_write
public blk_flush
public blk_submit_deferred
public blk_kick
public blk_finish
public time_now_ns
public serial_print
public serial_putc
public serial_hex32
public serial_hex64
public slab_alloc
public slab_free
public pmm_alloc_contig
public pmm_free_contig
public mutex_lock
public mutex_unlock
public cpu_caps
public fs_host_op_bytes
public fs_host_op_err

extrn host_blk_read
extrn host_blk_write
extrn host_blk_flush
extrn host_blk_submit_deferred
extrn host_blk_kick
extrn host_blk_finish
extrn host_time_now_ns
extrn host_slab_alloc
extrn host_slab_free
extrn host_pmm_alloc
extrn host_pmm_free

SYS_sched_yield = 24

macro c_thunk name, target {
name:
    push rbp
    mov rbp, rsp
    and rsp, -16
    call target
    leave
    ret
}

section '.text' executable

c_thunk blk_read, host_blk_read
c_thunk blk_write, host_blk_write
c_thunk blk_flush, host_blk_flush
c_thunk blk_submit_deferred, host_blk_submit_deferred
c_thunk blk_kick, host_blk_kick
c_thunk blk_finish, host_blk_finish
c_thunk time_now_ns, host_time_now_ns

serial_print:
serial_putc:
serial_hex32:
serial_hex64:
    ret

c_thunk slab_alloc, host_slab_alloc
c_thunk slab_free, host_slab_free
c_thunk pmm_alloc_contig, host_pmm_alloc
c_thunk pmm_free_contig, host_pmm_free

mutex_lock:
.try:
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rdi + MX_HELD], ecx
    je .held
    push rdi
    mov eax, SYS_sched_yield
    syscall
    pop rdi
    jmp .try
.held:
    ret

mutex_unlock:
    cmp dword [rdi + MX_HELD], 1
    jne .unheld
    mov dword [rdi + MX_HELD], 0
    ret
.unheld:
    ud2

section '.data' writeable align 4
cpu_caps: dd 0                      ; the portable CRC kernel on the host

section '.rodata' align 4
fs_host_op_bytes: dd FS_OP_SIZE
fs_host_op_err:   dd FO_ERR

; defs.inc - constants shared by all kernel modules.

XEN_MAGIC     = 0x336ec578

MEM_RAM       = 1

; Modifiers captured with the queued action, not read at consumption time.
INPUT_KEY_CTRL = 0x200
INPUT_KEY_SHIFT = 0x400
INPUT_KEY_SUPER = 0x800
INPUT_KEY_PAGE_UP = 0x108
INPUT_KEY_PAGE_DOWN = 0x109

PG_P          = 0x001
PG_RW         = 0x002
PG_PCD        = 0x010
PG_PWT        = 0x008
PG_PS         = 0x080
PG_NX         = 0x8000000000000000

; RAM identity domain ends where the runtime virtual allocation window starts.
PMM_MAX_ORDER = 19
PMM_MAX_PAGES = 1 shl PMM_MAX_ORDER
PMM_RAM_END   = PMM_MAX_PAGES * 4096

; Per-CPU record, cpu_data[id] for the dense logical id assigned at boot
; (BSP 0, then APs in MADT order). GS base points at the running CPU's record.
; cpu_data is 64-byte aligned and CPU_SIZE a multiple of 64, so every record
; and its CPU_STEAL line start on a cache-line boundary.
CPU_ONLINE    = 0
CPU_APIC      = 8                   ; x2APIC id
CPU_STACK     = 16                  ; top of this CPU's boot/idle/IRQ stack
CPU_ID        = 24                  ; dense logical id (dword)
CPU_SELF      = 32                  ; address of this record
CPU_TSS       = 40
CPU_IST1      = 48
CPU_IST2      = 56
CPU_IST3      = 64
CPU_PREEMPT   = 72                  ; dword: open non-preemptible sections on this CPU
                                    ; (platform/spinlock.inc ticket locks); written
                                    ; only by this CPU, IRQ sections balance
CPU_RESCHED   = 76                  ; byte: reschedule pending (runtime/sched.asm)
CPU_LINE      = 80                  ; console line record of the running task, 0 = none
CPU_SCHED     = 128                 ; runtime/sched.asm per-CPU run queue (CPU_SCHED_SIZE)
CPU_SCHED_SIZE = 256
CPU_TIMERS    = CPU_SCHED + CPU_SCHED_SIZE ; platform/time.asm per-CPU timer heap header
CPU_TIMERS_SIZE = 64
; platform/time.asm: the hypervisor's steal-time record for this vCPU
; (struct kvm_steal_time, registered through MSR_KVM_STEAL_TIME; written by
; the host, read by the owning CPU only); stays zero without a steal clock.
CPU_STEAL     = CPU_TIMERS + CPU_TIMERS_SIZE
CPU_STEAL_SIZE = 64
; runtime/exec.asm: this CPU's two bounded Chase-Lev deques of node
; references (frame priority, then bulk).  The owner (the CPU's exec_worker)
; pushes and pops at bottom, thieves claim at top; each counter has its own
; cache line (runtime/exec.inc).
EXQ_TOP       = 0                   ; i64, thieves' end (lock cmpxchg)
EXQ_BOTTOM    = 64                  ; i64, owner's end
EXQ_SLOTS     = 128                 ; EXQ_CAP x u64 EXREF
EXQ_CAP       = 256
EXQ_SIZE      = EXQ_SLOTS + EXQ_CAP * 8
CPU_EXQ_FRAME = CPU_STEAL + CPU_STEAL_SIZE
CPU_EXQ_BULK  = CPU_EXQ_FRAME + EXQ_SIZE
CPU_EXEC_WAIT = CPU_EXQ_BULK + EXQ_SIZE ; WAIT* of this CPU's parked exec_worker
CPU_SIZE      = CPU_EXEC_WAIT + 64
CPU_MAX       = 64
; Boot diagnostic status (BOOT_DIAGNOSTICS): the check needs a task to run
; while it waits, and the machine has one CPU.  The boot checks run on the
; BSP before its run queue starts (workspace_start), so with no AP no task
; runs until they return; cross-CPU behaviour does not exist to test.
; boot_report prints "SKIP one CPU"; tests/boot_probe.c accepts it only
; when the MADT reported one CPU.
BOOT_ONE_CPU  = -2
if CPU_STEAL mod 64 <> 0 | CPU_SIZE mod 64 <> 0 | CPU_EXQ_FRAME mod 64 <> 0 | CPU_EXQ_BULK mod 64 <> 0
    err "CPU_STEAL, the exec deques and every record must start 64-byte lines"
end if

; CPU capability bits (platform/cpu.asm cpu_caps, detected once at boot;
; every enabled bit's instructions are usable with the OS state enabled).
; Libraries never run CPUID: callers pass these bits (or the bit a kernel
; table selects on) down.
CAP_AVX2      = 1                   ; AVX2 with YMM state in XCR0
CAP_SSE42     = 2                   ; SSE4.2 (CRC32)
CAP_PCLMUL    = 4                   ; PCLMULQDQ
CAP_SHA       = 8                   ; SHA extensions
CAP_GFNI      = 16                  ; GF2P8* (SSE forms)
CAP_VAES      = 32                  ; VAES with YMM state
CAP_BMI2      = 64
CAP_FMA       = 128                 ; FMA3 with YMM state (CPUID.1:ECX.12; separate from AVX2)

; Task extended-state image (runtime/sched.asm T_XSAVE): XSAVE standard
; format for XCR0 = x87 | SSE | AVX is 512 legacy + 64 header + 256 YMM_Hi128
; bytes.  platform/cpu.asm panics at boot if CPUID.(0Dh,0).EBX exceeds it.
XSAVE_MAX     = 832

; Console line record (platform/console.asm): one per task (runtime/sched.asm
; T_LINE); bytes of the task's unfinished serial line.
LINE_LEN      = 0                   ; dword
LINE_BUF      = 8
LINE_CAP      = 1016
LINE_SIZE     = LINE_BUF + LINE_CAP

; Unified GDT (platform/cpu.asm): selectors shared by boot, the AP
; trampoline and every CPU; one 16-byte TSS descriptor per logical CPU.
SEL_CODE64    = 0x08
SEL_DATA      = 0x10
SEL_CODE32    = 0x18
SEL_TSS0      = 0x20                ; + 16 * logical id

STACK_PAGES   = 64                  ; 256 KiB per CPU stack: the BSP runs boot,
                                    ; diagnostics and its idle task on it
IST_PAGES     = 2                   ; 8 KiB per IST stack

; Interrupt vectors
IRQ_TIMER     = 0x20
IRQ_SCI       = 0x21
IRQ_WORK_WAKE = 0x22
IRQ_TLB_FLUSH = 0x23
IRQ_SERIAL    = 0x24                ; COM1 receive (IOAPIC, ISA IRQ 4)
; Every virtio queue gets its own MSI-X vector: ring-owner queues wake their
; owner task only through it (drivers/virtio.inc).
MSIX_FIRST    = 0x40
MSIX_LAST     = 0x9F                ; 96 vectors: per-CPU multi-queue devices
IRQ_SPURIOUS  = 0xFF

; PCI device record
PCI_VENDOR        = 0
PCI_DEVICE        = 4
PCI_BUS           = 8
PCI_DEV           = 12
PCI_FUNC          = 16
PCI_BAR0          = 24              ; 6 x u64
PCI_MSIX_CAP      = 72
PCI_MSIX_TABLE    = 80
PCI_MSIX_PBA      = 88
PCI_MSIX_ENTRIES  = 96
PCI_COMMON        = 104
PCI_NOTIFY        = 112
PCI_ISR           = 120
PCI_DEVCFG        = 128
PCI_NOTIFY_MULT   = 136
PCI_QUEUES        = 144             ; eight virtqueue records (drivers/virtio.asm owns them)
VQ_DESC           = 0               ; u64 physical
VQ_AVAIL          = 8               ; u64 physical
VQ_USED           = 16              ; u64 physical
VQ_SIZE           = 24              ; u32
VQ_NOTIFY         = 28              ; u32
VQ_VECTOR         = 32              ; u32 MSI-X vector, 0 = polled queue
VQ_LAST           = 36              ; u32 next used index to consume
VQ_KICKED         = 40              ; u32 avail index at the last notification
VQ_EVENT          = 44              ; u32 EVENT_IDX negotiated
VQ_STATE          = 48              ; u64 queue state page (virtio.asm VQS_*)
VQ_STRIDE         = 56
PCI_FEAT_LO       = PCI_QUEUES + 8 * VQ_STRIDE  ; u32 negotiated features
PCI_FEAT_HI       = PCI_FEAT_LO + 4
PCI_CONFIG_VECTOR = PCI_FEAT_LO + 8
PCI_SIZE          = PCI_FEAT_LO + 16                ; multiple of 8

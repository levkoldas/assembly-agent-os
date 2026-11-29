; time.asm - TSC monotonic time and per-CPU TSC-deadline timers.
;
; The monotonic guest clock is the invariant TSC, converted to nanoseconds
; with fixed-point constants calibrated once against HPET at boot:
;
;   time_now_ns = ns_base + ((rdtsc - tsc_base) * tsc_mul) >> 32
;
; This is the mult/shift conversion of Linux clocks_calc_mult_shift
; (kernel/time/clocksource.c). Linux picks the largest shift whose 64-bit
; product cannot overflow within a bounded span; here MUL forms the full
; 128-bit product and SHRD takes bits 32..95, so no span bound exists and
; the shift is fixed at 32 with a 64-bit multiplier (relative rounding
; error < 2^-32 / (ns per tick), far below the calibration error). Reading
; the clock is LFENCE; RDTSC and integer arithmetic: no MMIO exit. LFENCE
; orders RDTSC after earlier loads (Intel SDM Vol. 2B, RDTSC). The pinned
; target (KVM -cpu host) provides constant_tsc/nonstop_tsc and KVM keeps
; the TSC synchronised across vCPUs; the boot diagnostics check
; cross-CPU ordering (system/kernel.asm boot_time_smp).
;
; Calibration samples HPET bracketed by two RDTSCs and assigns the HPET
; value to the TSC midpoint, cancelling the symmetric part of the MMIO exit
; latency, over a 20 ms window. HPET is read only there and by diagnostics.
;
; Timers: each CPU owns a 4-ary timer heap in its CPU record (CPU_TIMERS,
; lock TH_LOCK, taken with IRQs disabled) keyed by absolute TSC deadlines,
; so the heap minimum is written to IA32_TSC_DEADLINE unchanged. Callers
; convert with time_ns_to_tsc (absolute ns) or time_now_tsc +
; ns_to_tsc_delta (relative). Both inverse multipliers round up, so at any
; TSC >= time_ns_to_tsc(n), time_now_ns >= n: a timer never fires before
; the nanosecond deadline it stands for. TSC-deadline mode is required;
; boot panics without it. Expired timers dispatch by kind in IRQ context
; with bounded work.
;
; Steal clock: under KVM the host counts, per vCPU, the time the vCPU was
; runnable but not running (its host thread's run-queue delay). That time
; passes on the TSC yet executes nothing, so the scheduler subtracts it
; from the time it charges a task (runtime/sched.asm update_curr). Each CPU
; registers its CPU_STEAL line (struct kvm_steal_time, 64-byte aligned)
; with MSR_KVM_STEAL_TIME when CPUID leaf 0x40000001 offers
; KVM_FEATURE_STEAL_TIME (Linux Documentation/virt/kvm/x86/cpuid.rst and
; msr.rst); QEMU places the KVM leaves at 0x40000000 when no Hyper-V
; enlightenments are configured, as on the pinned target. Idle (halted)
; time is not steal. Without the feature the record stays zero.

format ELF64
use64

include 'defs.inc'
include 'time.inc'
include 'platform/spinlock.inc'
include 'lib/containers/heap_timer.inc'

extrn acpi_hpet_addr
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn panic
extrn cpu_data
extrn htimer_init
extrn htimer_insert
extrn htimer_remove
extrn htimer_change
extrn htimer_min
extrn wait_timeout
extrn wait_complete
extrn sched_slice_expired

public time_init
public time_now_ns
public time_now_tsc
public time_ns_to_tsc
public ns_to_tsc_delta
public time_tick
public time_cpu_init
public timer_arm
public timer_cancel
public timer_retime
public time_sleep_ns
public time_steal_ns
if defined BOOT_DIAGNOSTICS
public time_self_test
end if
public time_quiesce
public time_resume
public time_generation

TIMER_CAP      = 1024              ; queued timers per CPU
CAL_NS         = 20000000          ; calibration window
SAMPLE_TRIES   = 16                ; HPET/TSC pair attempts
SAMPLE_MAX_TICKS = 50000           ; accepted pair bracket (Linux SMI_TRESHOLD)
TSC_SHIFT      = 32                ; fixed-point shift of tsc_mul and ns_mul

; CPU_TIMERS header
TH_CTX         = 0                  ; heap_timer context (HT_CTX_SIZE)
TH_LOCK        = 16                 ; ticket lock (platform/spinlock.inc), IRQs disabled
TH_SEQ         = 24                 ; tie sequence
TH_ARMED       = 32                 ; programmed TSC deadline, -1 none

MSR_APIC_LVT_TIMER = 0x832
MSR_TSC_DEADLINE   = 0x6E0
LVT_TSC_DEADLINE   = 2 shl 17

KVM_CPUID_SIGNATURE    = 0x40000000 ; ebx:ecx:edx "KVMKVMKVM\0\0\0", eax max leaf
KVM_CPUID_FEATURES     = 0x40000001
KVM_FEATURE_STEAL_TIME = 5          ; KVM_CPUID_FEATURES eax bit
MSR_KVM_STEAL_TIME     = 0x4b564d03 ; 64-byte aligned GPA | enable (bit 0)
KST_STEAL              = 0          ; struct kvm_steal_time: u64 ns stolen
KST_VERSION            = 8          ; u32, odd while the host updates


section '.text' executable

; ---------------------------------------------------------------- HPET -----
time_init:
    push rbx
    push r12
    push r13
    mov r12, [acpi_hpet_addr]
    test r12, r12
    jz .no_hpet

    mov rax, [r12]                   ; general capabilities
    mov r13, rax
    shr r13, 32                      ; period in femtoseconds
    test r13, r13
    jz .bad_hpet
    mov [hpet_period_fs], r13
    mov rax, r13
    call serial_hex64
    mov al, ' '
    call serial_putc

    ; counter size is capabilities bit 13; QEMU advertises 64-bit.
    mov rax, [r12]
    bt rax, 13
    setc al
    mov [hpet_64bit], al
    movzx eax, al
    call serial_hex32

    ; clear LEG_RT_CNF (no PIT/RTC replacement route), enable the counter
    mov rax, [r12 + 0x10]
    and rax, -4                      ; clear ENABLE and LEG_RT
    or rax, 1
    mov [r12 + 0x10], rax

    mov eax, 1
    cpuid
    test ecx, 1 shl 24               ; TSC-deadline LAPIC timer
    jz .no_deadline
    bt ecx, 31                       ; hypervisor present
    jnc .calibrate
    mov eax, KVM_CPUID_SIGNATURE
    cpuid
    cmp ebx, 'KVMK'
    jne .calibrate
    cmp ecx, 'VMKV'
    jne .calibrate
    cmp edx, 'M'
    jne .calibrate
    cmp eax, KVM_CPUID_FEATURES
    jb .calibrate
    mov eax, KVM_CPUID_FEATURES
    cpuid
    bt eax, KVM_FEATURE_STEAL_TIME
    setc byte [steal_clock]
.calibrate:
    call tsc_calibrate

    mov rsi, msg_time_ready
    call serial_print
    mov rax, [tsc_khz]
    call serial_hex64
    mov rsi, msg_steal_clock
    call serial_print
    movzx eax, byte [steal_clock]
    call serial_hex32
    mov al, 10
    call serial_putc

    call time_cpu_init
    pop r13
    pop r12
    pop rbx
    ret
.no_deadline:
    mov rsi, msg_no_deadline
    call panic
.no_hpet:
    mov rsi, msg_no_hpet
    call panic
.bad_hpet:
    mov rsi, msg_bad_hpet
    call panic

hpet_read_ticks:
    mov rax, [acpi_hpet_addr]
    test rax, rax
    jz .zero
    cmp byte [hpet_64bit], 0
    je .read32
    mov rax, [rax + 0xF0]
    ret
.read32:
    mov eax, [rax + 0xF0]
    ret
.zero:
    xor eax, eax
    ret

; -> rax HPET nanoseconds. Clobbers rcx, rdx.
hpet_now_ns:
    call hpet_read_ticks
    mov rcx, [hpet_period_fs]
    mul rcx                          ; RDX:RAX = ticks * period_fs
    mov rcx, 1000000
    cmp rdx, rcx
    jae .saturate
    div rcx                          ; / 1e6 -> ns
    ret
.saturate:
    mov rax, -1
    ret

; -> rax TSC at the midpoint of an HPET read, rdx that read in ns.
; A vCPU preemption, SMI or slow MMIO exit between the two rdtsc reads
; widens the bracket and skews the midpoint by up to half its width, so
; the pair is retaken until the bracket is at most SAMPLE_MAX_TICKS,
; keeping the narrowest of SAMPLE_TRIES (Linux tsc_read_refs uses the same
; retry-under-threshold rule, arch/x86/kernel/tsc.c). Clobbers rcx, rsi,
; rdi, r8-r11.
hpet_sample:
    mov r10, -1                      ; narrowest bracket so far
    mov edi, SAMPLE_TRIES
.try:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r8, rax
    call hpet_now_ns
    mov r9, rax
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r8                      ; bracket width
    cmp rax, r10
    jae .next
    mov r10, rax
    shr rax, 1
    add rax, r8
    mov r11, rax                     ; midpoint TSC
    mov rsi, r9                      ; HPET ns
    cmp r10, SAMPLE_MAX_TICKS
    jbe .done
.next:
    dec edi
    jnz .try
.done:
    mov rax, r11
    mov rdx, rsi
    ret

; ---------------------------------------------------------------- clock ----
; -> rax monotonic ns. Clobbers rdx. Returns ns_base (0) before calibration.
time_now_ns:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [tsc_base]
    mul qword [tsc_mul]
    shrd rax, rdx, TSC_SHIFT
    add rax, [ns_base]
    ret

; -> rax TSC, the unit of timer deadlines. Clobbers rdx.
time_now_tsc:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    ret

; -> rax ns the executing vCPU has been runnable but kept off a host CPU
; (monotonic; 0 without a steal clock). The host rewrites the record only
; while this vCPU is outside guest mode, so a VM exit can split the reads:
; per msr.rst the version must be even and unchanged around the steal read.
; x86 does not reorder loads with other loads (Intel SDM Vol. 3A, "Memory
; Ordering in P6 and More Recent Processor Families"), so no fence is
; needed between them. Clobbers rcx.
time_steal_ns:
    mov ecx, [gs:CPU_STEAL + KST_VERSION]
    mov rax, [gs:CPU_STEAL + KST_STEAL]
    test ecx, 1
    jnz time_steal_ns
    cmp ecx, [gs:CPU_STEAL + KST_VERSION]
    jne time_steal_ns
    ret

; rdi = ns -> rax TSC ticks, rounded up; saturates at -1. Clobbers rcx, rdx.
ns_to_tsc_delta:
    mov rax, rdi
    mul qword [ns_mul]
    mov ecx, (1 shl TSC_SHIFT) - 1
    add rax, rcx
    adc rdx, 0
    shrd rax, rdx, TSC_SHIFT
    shr rdx, TSC_SHIFT
    jnz .saturate
    ret
.saturate:
    mov rax, -1
    ret

; rdi = absolute ns (time_now_ns domain; -1 never) -> rax absolute TSC
; deadline; a deadline at or before the calibration point maps to tsc_base
; (already due). Saturates at -1. Clobbers rcx, rdx, rdi.
time_ns_to_tsc:
    sub rdi, [ns_base]
    jbe .past
    call ns_to_tsc_delta
    add rax, [tsc_base]
    jc .saturate
    ret
.past:
    mov rax, [tsc_base]
    ret
.saturate:
    mov rax, -1
    ret

; ------------------------------------------------------------ TSC rate ----
; Measure TSC against HPET over CAL_NS and derive
;   tsc_mul = ceil(dns * 2^32 / dtsc)   ns per tick
;   ns_mul  = ceil(dtsc * 2^32 / dns)   ticks per ns
; rounding both up so tsc_mul * ns_mul >= 2^64 (see header). The closing
; sample becomes the conversion base. tsc_khz is reported at boot.
tsc_calibrate:
    push r12
    push r13
    push r14
    push r15
    call hpet_sample
    mov r12, rax                     ; tsc0
    mov r13, rdx                     ; ns0
.wait:
    call hpet_sample
    mov rcx, rdx
    sub rcx, r13
    cmp rcx, CAL_NS
    jb .wait
    mov [tsc_base], rax
    mov [ns_base], rdx
    mov r14, rax
    sub r14, r12                     ; dtsc
    mov r15, rcx                     ; dns
    test r14, r14
    jz .bad
    ; dns < dtsc * 2^32 and dtsc < dns * 2^32 on any real rate, so both
    ; quotients fit 64 bits.
    mov rax, r15
    mov rdx, r15
    shl rax, TSC_SHIFT
    shr rdx, 64 - TSC_SHIFT
    lea rcx, [r14 - 1]
    add rax, rcx
    adc rdx, 0
    cmp rdx, r14
    jae .bad
    div r14
    mov [tsc_mul], rax
    mov rax, r14
    mov rdx, r14
    shl rax, TSC_SHIFT
    shr rdx, 64 - TSC_SHIFT
    lea rcx, [r15 - 1]
    add rax, rcx
    adc rdx, 0
    cmp rdx, r15
    jae .bad
    div r15
    mov [ns_mul], rax
    mov rax, r14
    mov ecx, 1000000
    mul rcx
    div r15
    test rax, rax
    jz .bad
    mov [tsc_khz], rax
    pop r15
    pop r14
    pop r13
    pop r12
    ret
.bad:
    mov rsi, msg_bad_cal
    call panic

; ------------------------------------------------------------- per-CPU heap --
; Initialise the executing CPU's heap and switch its LAPIC timer to
; TSC-deadline mode with no deadline programmed; register its steal-time
; record when the host offers one (the record is zero from cpu_alloc, as
; msr.rst requires; VA == PA under the identity map).
time_cpu_init:
    mov eax, [gs:CPU_ID]
    imul rsi, rax, TIMER_CAP * 8
    add rsi, timer_slots
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    mov edx, TIMER_CAP
    call htimer_init
    mov qword [gs:CPU_TIMERS + TH_LOCK], 0
    mov qword [gs:CPU_TIMERS + TH_ARMED], -1
    mov ecx, MSR_APIC_LVT_TIMER
    mov eax, IRQ_TIMER or LVT_TSC_DEADLINE
    xor edx, edx
    wrmsr
    mov ecx, MSR_TSC_DEADLINE
    xor eax, eax
    xor edx, edx
    wrmsr
    cmp byte [steal_clock], 0
    je .done
    mov rax, [gs:CPU_SELF]
    add rax, CPU_STEAL
    or rax, 1                        ; KVM_MSR_ENABLED
    mov rdx, rax
    shr rdx, 32
    mov ecx, MSR_KVM_STEAL_TIME
    wrmsr
.done:
    ret

; Program this CPU's LAPIC for its heap minimum. Caller holds the lock with
; IRQs disabled. Clobbers rax, rcx, rdx, rsi, rdi, r8. A deadline already
; in the past fires at once (Intel SDM Vol. 3A, TSC-deadline mode); 0
; would disarm the timer, so it is written as 1.
th_program:
    cmp byte [time_gated], 0
    jne .stop
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    call htimer_min
    test rax, rax
    jz .stop
    mov rax, [rax + HTIMER_DEADLINE]
    cmp rax, [gs:CPU_TIMERS + TH_ARMED]
    je .done
    mov [gs:CPU_TIMERS + TH_ARMED], rax
    test rax, rax
    jnz .write
    inc eax
.write:
    mov rdx, rax
    shr rdx, 32
    mov ecx, MSR_TSC_DEADLINE
    wrmsr
.done:
    ret
.stop:
    mov qword [gs:CPU_TIMERS + TH_ARMED], -1
    mov ecx, MSR_TSC_DEADLINE
    xor eax, eax
    xor edx, edx
    wrmsr
    ret

; rdi = TIMER*, rsi = absolute TSC deadline, edx = kind, rcx = arg -> eax 0 / 1
timer_arm:
    push rbx
    pushfq
    cli
    mov rbx, rdi
    mov [rbx + HTIMER_DEADLINE], rsi
    mov [rbx + TMR_KIND], dl
    mov [rbx + TMR_ARG], rcx
    mov eax, [gs:CPU_ID]
    mov [rbx + HTIMER_OWNER], eax
    mov rdi, [gs:CPU_SELF]
    ticket_lock rdi + CPU_TIMERS + TH_LOCK
    mov rax, [gs:CPU_TIMERS + TH_SEQ]
    inc qword [gs:CPU_TIMERS + TH_SEQ]
    mov [rbx + HTIMER_TIE], rax
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    mov rsi, rbx
    call htimer_insert
    test eax, eax
    jnz .out
    cmp dword [rbx + HTIMER_INDEX], 0
    jne .out
    call th_program
    xor eax, eax
.out:
    push rax
    mov rdi, [gs:CPU_SELF]
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    pop rax
    popfq
    pop rbx
    ret

; rdi = TIMER* -> eax 0 removed, 1 not queued. May run on any CPU; a stale
; early interrupt on the owner finds nothing due and reprograms.
timer_cancel:
    push rbx
    push r12
    pushfq
    cli
    mov rbx, rdi
    mov eax, [rbx + HTIMER_OWNER]
    cmp eax, CPU_MAX
    jae .absent
    imul r12, rax, CPU_SIZE
    add r12, cpu_data
    mov rdi, r12
    ticket_lock rdi + CPU_TIMERS + TH_LOCK
    lea rdi, [r12 + CPU_TIMERS + TH_CTX]
    mov rsi, rbx
    call htimer_remove
    push rax
    mov rdi, r12
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    pop rax
    jmp .out
.absent:
    mov eax, 1
.out:
    popfq
    pop r12
    pop rbx
    ret

; rdi = TIMER* queued on the executing CPU's heap or not queued, rsi = new
; absolute TSC deadline -> eax 0 moved, 1 not queued (nothing changed; the
; caller arms it). Re-keys in place (htimer_change, O(log4 n)) instead of a
; remove and insert, and reprograms the LAPIC only when the minimum moved.
timer_retime:
    push rbx
    push r12
    pushfq
    cli
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [gs:CPU_SELF]
    ticket_lock rdi + CPU_TIMERS + TH_LOCK
    mov eax, 1
    cmp dword [rbx + HTIMER_INDEX], HTIMER_NONE
    je .out
    mov [rbx + HTIMER_DEADLINE], r12
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    mov rsi, rbx
    call htimer_change
    call th_program
    xor eax, eax
.out:
    push rax
    mov rdi, [gs:CPU_SELF]
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    pop rax
    popfq
    pop r12
    pop rbx
    ret

; Timer IRQ on the executing CPU: run every due timer, then program the
; next deadline. The heap lock is not held across dispatch.
time_tick:
    cmp byte [time_gated], 0
    jne .gated
    push rbx
    push r12
.next:
    call time_now_tsc
    mov r12, rax
    mov rdi, [gs:CPU_SELF]
    ticket_lock rdi + CPU_TIMERS + TH_LOCK
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    call htimer_min
    test rax, rax
    jz .idle
    cmp [rax + HTIMER_DEADLINE], r12
    ja .idle
    mov rbx, rax
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_TIMERS + TH_CTX
    mov rsi, rbx
    call htimer_remove
    mov rdi, [gs:CPU_SELF]
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    movzx eax, byte [rbx + TMR_KIND]
    cmp eax, TK_WAIT_TIMEOUT
    je .wait_timeout
    cmp eax, TK_SCHED_SLICE
    je .slice
    cmp eax, TK_WAIT_EVENT
    je .event
    jmp .next                        ; TK_WAKE
.wait_timeout:
    mov rdi, [rbx + TMR_ARG]
    call wait_timeout
    jmp .next
.slice:
    call sched_slice_expired
    jmp .next
.event:
    mov rdi, [rbx + TMR_ARG]
    xor esi, esi
    call wait_complete
    jmp .next
.idle:
    mov qword [gs:CPU_TIMERS + TH_ARMED], -1
    call th_program
    mov rdi, [gs:CPU_SELF]
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    pop r12
    pop rbx
    ret
.gated:
    ret

; ------------------------------------------------- suspend clock domain ----
; Close the timer domain: no dispatch and no LAPIC programming may occur.
time_quiesce:
    pushfq
    cli
    mov byte [time_gated], 1
    mov qword [gs:CPU_TIMERS + TH_ARMED], -1
    mov ecx, MSR_TSC_DEADLINE
    xor eax, eax
    xor edx, edx
    wrmsr
    popfq
    xor eax, eax
    ret

; Re-open the clock domain after a resume/clone: program the earliest
; deadline from the current reading and advance the clock generation so
; identity-sensitive consumers observe the discontinuity.
time_resume:
    pushfq
    cli
    mov byte [time_gated], 0
    mov rdi, [gs:CPU_SELF]
    ticket_lock rdi + CPU_TIMERS + TH_LOCK
    mov qword [gs:CPU_TIMERS + TH_ARMED], -1
    call th_program
    mov rdi, [gs:CPU_SELF]
    ticket_unlock rdi + CPU_TIMERS + TH_LOCK
    inc dword [time_generation_count]
    popfq
    xor eax, eax
    ret

time_generation:
    mov eax, [time_generation_count]
    ret

; Wait for a relative duration: returns after at least rdi ns from entry.
; Halts between interrupts with a TK_WAKE timer at the deadline; the
; deadline check and HLT run with IRQs disabled up to STI's one-instruction
; shadow, so the expiry interrupt cannot fall between them. The caller must
; not hold a spinlock; its IF is restored on return.
time_sleep_ns:
    push r12
    pushfq
    cli
    sub rsp, TMR_SIZE + 8
    mov dword [rsp + HTIMER_INDEX], HTIMER_NONE
    call ns_to_tsc_delta
    mov r12, rax
    call time_now_tsc
    add r12, rax
    jnc .arm
    mov r12, -1
.arm:
    mov rdi, rsp
    mov rsi, r12
    mov edx, TK_WAKE
    xor ecx, ecx
    call timer_arm
.loop:
    call time_now_tsc
    cmp rax, r12
    jae .done
    sti
    hlt
    cli
    jmp .loop
.done:
    mov rdi, rsp
    call timer_cancel
    add rsp, TMR_SIZE + 8
    popfq
    pop r12
    ret

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------- self test ---
; eax = 0 pass or failing id. Checks clock progress, per-CPU heap ordering
; and firing, cancellation, re-keying, and the calibrated TSC clock against
; HPET over one second (within +-0.1%).
time_self_test:
    push rbx
    push r12
    push r13
    push r14

    ; 1. monotonic clock
    call time_now_ns
    mov r12, rax
    mov rdi, 1000000
    call time_sleep_ns
    call time_now_ns
    cmp rax, r12
    jbe .f1

    ; 2. heap order and firing: three TK_WAKE timers armed out of order
    ;    all fire; the earliest leaves the heap first.
    mov dword [test_t + HTIMER_INDEX], HTIMER_NONE
    mov dword [test_t + TMR_SIZE + HTIMER_INDEX], HTIMER_NONE
    mov dword [test_t + 2 * TMR_SIZE + HTIMER_INDEX], HTIMER_NONE
    call time_now_ns
    mov r13, rax
    call time_now_tsc
    mov r12, rax
    mov edi, 10000000
    call ns_to_tsc_delta
    mov r14, rax                     ; 10 ms in ticks
    lea rsi, [r14 + 2 * r14]
    add rsi, r12
    lea rdi, [test_t]
    mov edx, TK_WAKE
    xor ecx, ecx
    call timer_arm
    test eax, eax
    jnz .f2
    lea rdi, [test_t + TMR_SIZE]
    lea rsi, [r12 + r14]
    mov edx, TK_WAKE
    xor ecx, ecx
    call timer_arm
    test eax, eax
    jnz .f2
    lea rdi, [test_t + 2 * TMR_SIZE]
    lea rsi, [r12 + 2 * r14]
    mov edx, TK_WAKE
    xor ecx, ecx
    call timer_arm
    test eax, eax
    jnz .f2
.order:
    sti
    hlt
    cmp dword [test_t + TMR_SIZE + HTIMER_INDEX], HTIMER_NONE
    jne .order
    ; the 10 ms timer fired; the 20 and 30 ms ones are still queued
    cmp dword [test_t + HTIMER_INDEX], HTIMER_NONE
    je .f2
    cmp dword [test_t + 2 * TMR_SIZE + HTIMER_INDEX], HTIMER_NONE
    je .f2
    call time_now_ns
    sub rax, r13
    cmp rax, 10000000
    jb .f2

    ; 3. cancellation removes a queued timer; a second cancel reports absent
    lea rdi, [test_t]
    call timer_cancel
    test eax, eax
    jnz .f3
    lea rdi, [test_t]
    call timer_cancel
    test eax, eax
    jz .f3
.drain:
    sti
    hlt
    cmp dword [test_t + 2 * TMR_SIZE + HTIMER_INDEX], HTIMER_NONE
    jne .drain

    ; 4. re-keying: a timer armed 1 s out and moved to 5 ms fires near
    ;    5 ms; re-keying a timer that is not queued reports it.
    call time_now_ns
    mov r13, rax
    lea rdi, [r13 + 1000000000]
    call time_ns_to_tsc
    lea rdi, [test_t]
    mov rsi, rax
    mov edx, TK_WAKE
    xor ecx, ecx
    call timer_arm
    test eax, eax
    jnz .f4
    lea rdi, [r13 + 5000000]
    call time_ns_to_tsc
    lea rdi, [test_t]
    mov rsi, rax
    call timer_retime
    test eax, eax
    jnz .f4
.retimed:
    sti
    hlt
    cmp dword [test_t + HTIMER_INDEX], HTIMER_NONE
    jne .retimed
    call time_now_ns
    sub rax, r13
    cmp rax, 5000000
    jb .f4
    cmp rax, 500000000
    jae .f4
    lea rdi, [test_t]
    xor esi, esi
    call timer_retime
    cmp eax, 1
    jne .f4

    ; 5. the TSC clock tracks HPET over 1 s: |dTSC_ns - dHPET_ns| * 1000
    ;    <= dHPET_ns. Each end is one bracketed HPET/TSC pair, so vCPU
    ;    preemption between the two clock reads cannot fake a drift.
    cmp qword [tsc_khz], 0
    je .f5
    call hpet_sample
    mov r12, rax                     ; TSC
    mov r13, rdx                     ; HPET ns
    mov edi, 1000000000
    call time_sleep_ns
    call hpet_sample
    sub rdx, r13
    mov r13, rdx                     ; dHPET
    sub rax, r12                     ; dTSC ticks
    jbe .f5
    mul qword [tsc_mul]
    shrd rax, rdx, TSC_SHIFT
    mov r14, rax                     ; dTSC ns
    mov rax, r13
    mov rcx, r14
    sub rcx, rax
    jae .abs
    neg rcx
.abs:
    imul rcx, rcx, 1000
    cmp rcx, rax
    ja .f5

    xor eax, eax
    jmp .ret
.f1: mov eax, 1
    jmp .ret
.f2: mov eax, 2
    jmp .ret
.f3: mov eax, 3
    jmp .ret
.f4: mov eax, 4
    jmp .ret
.f5: mov eax, 5
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

section '.rodata'
msg_time_ready: db "TSC kHz ", 0
msg_no_deadline: db "TSC-deadline LAPIC timer required", 10, 0
msg_no_hpet:    db "HPET missing", 10, 0
msg_bad_hpet:   db "HPET invalid", 10, 0
msg_bad_cal:    db "TSC calibration failed", 10, 0
msg_steal_clock: db " steal clock ", 0

section '.bss' writeable align 16
hpet_period_fs:   rq 1
hpet_64bit:       rb 1
tsc_khz:          rq 1               ; reported rate
tsc_base:         rq 1               ; calibration TSC
ns_base:          rq 1               ; time_now_ns at tsc_base
tsc_mul:          rq 1               ; ns per tick << TSC_SHIFT, rounded up
ns_mul:           rq 1               ; ticks per ns << TSC_SHIFT, rounded up
align 16
if defined BOOT_DIAGNOSTICS
test_t:           rb 3 * TMR_SIZE
end if
timer_slots:      rq CPU_MAX * TIMER_CAP
time_gated:       rb 1
steal_clock:      rb 1               ; 1: KVM_FEATURE_STEAL_TIME registered per CPU
align 4
time_generation_count: rd 1


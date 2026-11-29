; cpu.asm - unified GDT, per-CPU TSS/IST and records, IDT, exception and
; IRQ entry, x2APIC enable and MSI-X vector programming.
;
; Logical CPU ids are dense (BSP 0, APs in MADT order); apic_to_cpu maps an
; x2APIC id back to its record for interrupt routing.
;
; IRQ FPU contract: irq_common saves only general registers. Every IRQ
; handler and everything it calls (time_tick, irq_dispatch and the MSI-X
; handlers, sched_irq_exit and the wake/timeout paths) must not execute
; SSE, AVX or x87 instructions; the interrupted task's vector state stays
; in the registers and ctx_switch (runtime/sched.asm) saves it with the
; task when the IRQ exit switches. `make irq-sse-audit` (part of
; layer-audit) disassembles the linked images and fails on any vector
; instruction reachable from these roots.

format ELF64
use64

include 'defs.inc'
include 'runtime/sched.inc'

extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn serial_print_len
extrn serial_print_unlocked
extrn serial_hex32_unlocked
extrn serial_hex64_unlocked
extrn serial_putc_raw
extrn panic
extrn panic_enter
extrn panic_finish
extrn panic_halt
extrn panic_owner
extrn zero_page
extrn pmm_alloc_page
extrn pmm_alloc_contig
extrn acpi_sci_gsi
extrn acpi_sci_flags
extrn acpi_ioapic_addr
extrn acpi_ioapic_gsi
extrn acpi_com1_gsi
extrn acpi_sci_gpe
extrn acpi_com1_flags
extrn acpi_pm1a_evt
extrn map_mmio
extrn time_tick
extrn serial_rx_irq
extrn sched_irq_exit
extrn wait_complete
extrn irq_device
extrn sched_debug_trap
extrn smp_tlb_acks

public cpu_init_bsp
public cpu_xsave_bytes
public cpu_caps
public cpu_alloc
public cpu_load
public idt_init
public cpu_data
public cpu_count
public apic_to_cpu
public cpu_x2apic_id
public gdt_ptr
public bsp_apic_id
public exc_common
public irq_common
public irq_dispatch
public apic_init
public apic_enable_local
public cpu_take_sci_events
public cpu_sci_bind
public msix_alloc
public msix_program

section '.text' executable

; --------------------------------------------------------- exception stubs ---
macro exc_stub name, vec, has_err {
    public name
    name:
        if has_err = 0
            push 0
        end if
        push vec
        jmp exc_common
}

; #DB and #BP enter exc_debug, which offers the trap to a debugger.
macro exc_debug_stub name, vec {
    public name
    name:
        push 0
        push vec
        jmp exc_debug
}

exc_stub exc0,  0,  0
exc_debug_stub exc1, 1
; NMI: once a CPU owns the panic, every NMI is a stop request.
exc2:
    cmp dword [panic_owner], 0
    jne panic_halt
    push 0
    push 2
    jmp exc_common
exc_debug_stub exc3, 3
exc_stub exc4,  4,  0
exc_stub exc5,  5,  0
exc_stub exc6,  6,  0
exc_stub exc7,  7,  0
exc_stub exc8,  8,  1
exc_stub exc9,  9,  0
exc_stub exc10, 10, 1
exc_stub exc11, 11, 1
exc_stub exc12, 12, 1
exc_stub exc13, 13, 1
exc_stub exc14, 14, 1
exc_stub exc15, 15, 0
exc_stub exc16, 16, 0
exc_stub exc17, 17, 1
exc_stub exc18, 18, 0
exc_stub exc19, 19, 0
exc_stub exc20, 20, 0
exc_stub exc21, 21, 1
exc_stub exc22, 22, 0
exc_stub exc23, 23, 0
exc_stub exc24, 24, 0
exc_stub exc25, 25, 0
exc_stub exc26, 26, 0
exc_stub exc27, 27, 0
exc_stub exc28, 28, 0
exc_stub exc29, 29, 1
exc_stub exc30, 30, 1
exc_stub exc31, 31, 0

section '.rodata'
exc_table:
    dq exc0, exc1, exc2, exc3, exc4, exc5, exc6, exc7
    dq exc8, exc9, exc10, exc11, exc12, exc13, exc14, exc15
    dq exc16, exc17, exc18, exc19, exc20, exc21, exc22, exc23
    dq exc24, exc25, exc26, exc27, exc28, exc29, exc30, exc31

msg_exc:  db "EXCEPTION vector=", 0
msg_err:  db " error=", 0
msg_rip:  db " rip=", 0
msg_cs:   db " cs=", 0
msg_rfl:  db " rflags=", 0
msg_cr2:  db " cr2=", 0

section '.text' executable
exc_common:
    call panic_enter
    mov rsi, msg_exc
    call serial_print_unlocked
    mov eax, [rsp]
    call serial_hex32_unlocked
    mov rsi, msg_err
    call serial_print_unlocked
    mov rax, [rsp + 8]
    call serial_hex64_unlocked
    mov rsi, msg_rip
    call serial_print_unlocked
    mov rax, [rsp + 16]
    call serial_hex64_unlocked
    mov rsi, msg_cs
    call serial_print_unlocked
    mov rax, [rsp + 24]
    call serial_hex64_unlocked
    mov rsi, msg_rfl
    call serial_print_unlocked
    mov rax, [rsp + 32]
    call serial_hex64_unlocked
    mov rsi, msg_cr2
    call serial_print_unlocked
    mov rax, cr2
    call serial_hex64_unlocked
    mov al, 10
    call serial_putc_raw
    jmp panic_finish

; #DB / #BP: build the XF trap record (runtime/sched.inc) on the current
; stack, capture and reset DR6, and let sched_debug_trap stop a task with a
; debug attachment.  It returns 0 for any other context, which keeps the
; panic path of exc_common.  The hardware frame, error and vector slots
; leave RSP 8 mod 16 after the GPR pushes; the call adds 8 more.
exc_debug:
    sub rsp, 8                      ; XF_DR6
    push r15
    push r14
    push r13
    push r12
    push r11
    push r10
    push r9
    push r8
    push rbp
    push rdi
    push rsi
    push rdx
    push rcx
    push rbx
    push rax
    mov rax, dr6
    mov [rsp + XF_DR6], rax
    mov eax, DR6_RESET
    mov dr6, rax
    mov rdi, rsp
    sub rsp, 8
    call sched_debug_trap
    add rsp, 8
    mov ecx, eax
    pop rax
    pop rbx
    test ecx, ecx
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    pop rbp
    pop r8
    pop r9
    pop r10
    pop r11
    pop r12
    pop r13
    pop r14
    pop r15
    lea rsp, [rsp + 8]              ; XF_DR6; LEA keeps the test flags
    jz exc_common
    add rsp, 16                     ; vector, error
    iretq

; ------------------------------------------------------------- IRQ stubs ----
macro irq_stub name, vec {
    public name
    name:
        push vec
        jmp irq_common
}

irq_stub irq_timer, IRQ_TIMER
irq_stub irq_sci,   IRQ_SCI
irq_stub irq_serial, IRQ_SERIAL
; rept needs a literal count: one stub per vector MSIX_FIRST..MSIX_LAST.
assert MSIX_LAST - MSIX_FIRST + 1 = 96
rept 96 n:0 {
    irq_stub irq_msix#n, MSIX_FIRST + n
}

; A wake IPI carries no payload: its interrupt exit runs the reschedule the
; waker requested (runtime/sched.asm sched_wake).
irq_stub irq_work_wake, IRQ_WORK_WAKE

; VMAP mappings are non-global. Reloading CR3 invalidates them before
; acknowledging release of their physical frames to the BSP.
irq_tlb_flush:
    push rax
    push rcx
    push rdx
    mov rax, cr3
    mov cr3, rax
    mov ecx, 0x80B
    xor eax, eax
    xor edx, edx
    wrmsr
    lock inc qword [smp_tlb_acks]
    pop rdx
    pop rcx
    pop rax
    iretq

; The local APIC has no in-service entry for a spurious interrupt.
irq_spurious:
    iretq

section '.rodata'
irq_table:
rept 96 n:0 {
    dq irq_msix#n
}

section '.text' executable
irq_common:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    mov rdi, [rsp + 104]
    ; IRQ handlers use no SSE/x87 (contract in the header), so the
    ; interrupted vector state stays live in the registers; ctx_switch
    ; saves it if sched_irq_exit switches tasks. Align RSP for the calls.
    push rbx
    mov rbx, rsp
    and rsp, -16
    ; Handler output is not part of the interrupted task's console line
    ; (platform/console.asm): it goes straight to the UART.
    mov r12, [gs:CPU_LINE]
    mov qword [gs:CPU_LINE], 0
    call irq_dispatch
    mov [gs:CPU_LINE], r12
    mov ecx, 0x80B                  ; x2APIC EOI before any task switch
    xor eax, eax
    xor edx, edx
    wrmsr
    call sched_irq_exit
    mov rsp, rbx
    pop rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    add rsp, 8
    iretq

; rdi = vector. Device vectors go straight to runtime/irq.asm, which routes
; them to their driver with direct calls (platform imports no driver).
irq_dispatch:
    cmp edi, MSIX_FIRST
    jb .timer
    cmp edi, MSIX_LAST
    jbe irq_device
.timer:
    cmp edi, IRQ_TIMER
    jne .sci
    call time_tick
    ret
.sci:
    cmp edi, IRQ_SERIAL
    je serial_rx_irq
    cmp edi, IRQ_SCI
    jne .done
    mov dx, word [acpi_pm1a_evt]
    in ax, dx
    test ax, ax
    jz .sci_flag
    out dx, ax
    test ax, 1 shl 8                ; power button
    jz .sci_flag
    mov byte [power_button], 1
.sci_flag:
    call acpi_sci_gpe               ; mask fired general-purpose events
    mov byte [sci_pending], 1
    mov rdi, [sci_wait]
    test rdi, rdi
    jz .done
    xor esi, esi
    jmp wait_complete
.done:
    ret

; rdi = WAIT the SCI completes (the lifecycle owner task's), or 0.
cpu_sci_bind:
    mov [sci_wait], rdi
    ret

; ------------------------------------------------------------- MSI-X core ---
msix_alloc:                         ; eax = vector, 0 if exhausted
    mov eax, [msix_next]
    test eax, eax
    jnz .have
    mov eax, MSIX_FIRST
    mov [msix_next], eax
.have:
    cmp eax, MSIX_LAST
    ja .fail
    inc dword [msix_next]
    ret
.fail:
    xor eax, eax
    ret

msix_program:                       ; rdi = table entry, esi = vector, edx = dest
    mov eax, 0xFEE00000
    mov ecx, edx
    shl ecx, 12
    or eax, ecx
    mov [rdi], eax
    mov dword [rdi + 4], 0
    mov eax, esi
    mov [rdi + 8], eax
    mov dword [rdi + 12], 0
    ret

; ------------------------------------------------------------------ APIC ---
; Per-CPU x2APIC, spurious vector and TPR. The LAPIC timer belongs to
; platform/time.asm. Returns EAX = x2APIC ID.
apic_enable_local:
    mov eax, 1
    cpuid
    test ecx, 1 shl 21
    jz .no_x2apic

    mov ecx, 0x1B                   ; IA32_APIC_BASE
    rdmsr
    or eax, (1 shl 10) + (1 shl 11) ; x2APIC enable + global enable
    wrmsr

    mov ecx, 0x80F                  ; spurious vector register
    mov eax, 0x1FF                  ; vector 0xFF, APIC enable
    xor edx, edx
    wrmsr

    mov ecx, 0x808                  ; task priority
    xor eax, eax
    xor edx, edx
    wrmsr

    mov ecx, 0x802                  ; x2APIC ID
    rdmsr
    ret
.no_x2apic:
    mov rsi, msg_no_x2apic
    call panic

apic_init:
    push rbx
    push r12
    push r13

    ; Quiesce the 8259 PIC: q35 still models it and the firmware leaves
    ; IRQ0 unmasked. The OS never uses it; mask every line before STI.
    mov al, 0xFF
    out 0x21, al
    out 0xA1, al

    call apic_enable_local
    mov r12d, eax

    ; IOAPIC redirection entries: the SCI and the COM1 receive interrupt.
    mov edi, [acpi_ioapic_addr]
    mov esi, 4096
    call map_mmio

    mov eax, [acpi_sci_gsi]
    sub eax, [acpi_ioapic_gsi]
    js .bad_sci
    mov r13d, eax

    ; Mask every IOAPIC redirection entry, then route the two this OS
    ; uses. Firmware may leave unrelated routes active; this OS owns the
    ; IOAPIC.
    mov edi, [acpi_ioapic_addr]
    mov dword [rdi], 1
    mov eax, [rdi + 0x10]
    shr eax, 16
    and eax, 0xFF
    inc eax
    xor ebx, ebx
.mask_loop:
    cmp ebx, eax
    jae .mask_done
    lea ecx, [0x10 + rbx*2]
    mov [rdi], ecx
    mov dword [rdi + 0x10], 0x00010000
    inc ecx
    mov [rdi], ecx
    mov dword [rdi + 0x10], 0
    inc ebx
    jmp .mask_loop
.mask_done:
    mov edi, r13d
    mov esi, IRQ_SCI
    mov edx, [acpi_sci_flags]
    call ioapic_route
    mov edi, [acpi_com1_gsi]
    sub edi, [acpi_ioapic_gsi]
    js .bad_com1
    mov esi, IRQ_SERIAL
    mov edx, [acpi_com1_flags]
    call ioapic_route

    mov rsi, msg_apic
    call serial_print
    mov eax, r12d
    call serial_hex32
    mov rsi, msg_sci
    call serial_print
    mov eax, [acpi_sci_gsi]
    call serial_hex32
    mov rsi, msg_sciflags
    call serial_print
    mov eax, [acpi_sci_flags]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop r13
    pop r12
    pop rbx
    ret
.no_x2apic:
    mov rsi, msg_no_x2apic
    call panic
.bad_sci:
    mov rsi, msg_bad_sci
    call panic
.bad_com1:
    mov rsi, msg_bad_com1
    call panic

; edi = IOAPIC pin, esi = vector, edx = MADT MPS INTI flags (polarity in
; bits 0-1, trigger in bits 2-3; 3 = active low / level, anything else is
; the ISA default, active high / edge). Routes the pin to the BSP, fixed
; delivery, unmasked: the destination is written before the low half that
; unmasks the entry.
ioapic_route:
    mov eax, esi
    mov ecx, edx
    and ecx, 3
    cmp ecx, 3
    jne .pol
    or eax, 1 shl 13
.pol:
    shr edx, 2
    and edx, 3
    cmp edx, 3
    jne .trig
    or eax, 1 shl 15
.trig:
    mov esi, eax
    mov r8d, [acpi_ioapic_addr]
    lea ecx, [0x11 + rdi*2]
    mov [r8], ecx
    mov eax, [bsp_apic_id]
    shl eax, 24
    mov [r8 + 0x10], eax
    dec ecx
    mov [r8], ecx
    mov [r8 + 0x10], esi
    ret

; -> eax bit 0: SCI raised, bit 1: power button pressed. Clears both.
cpu_take_sci_events:
    xor eax, eax
    xchg al, [sci_pending]
    xor ecx, ecx
    xchg cl, [power_button]
    shl ecx, 1
    or eax, ecx
    ret

; ------------------------------------------------------------- descriptor ---
section '.text' executable
; rdi = dense logical id, esi = x2APIC id -> rax cpu record.
; Allocates the stack, TSS and IST stacks and installs this CPU's TSS
; descriptor in the unified GDT.
cpu_alloc:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi                    ; logical id
    mov ebx, esi                    ; x2APIC id
    cmp r13, CPU_MAX
    jae .range
    cmp ebx, 256
    jae .range
    mov rax, r13
    imul rax, CPU_SIZE
    add rax, cpu_data
    mov r12, rax                    ; cpu record
    mov rdi, r12
    mov ecx, CPU_SIZE / 8
    xor eax, eax
    rep stosq
    mov [apic_to_cpu + rbx], r13b

    mov edi, STACK_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    lea rax, [rax + STACK_PAGES * 4096]
    mov [r12 + CPU_STACK], rax

    call pmm_alloc_page
    test rax, rax
    jz .oom
    mov [r12 + CPU_TSS], rax
    mov rdi, rax
    call zero_page

    mov edi, IST_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    lea rcx, [rax + IST_PAGES * 4096]
    mov [r12 + CPU_IST1], rcx
    mov edi, IST_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    lea rcx, [rax + IST_PAGES * 4096]
    mov [r12 + CPU_IST2], rcx
    mov edi, IST_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .oom
    lea rcx, [rax + IST_PAGES * 4096]
    mov [r12 + CPU_IST3], rcx

    ; 64-bit available TSS descriptor (type 9), limit 0x67.
    mov r14, [r12 + CPU_TSS]
    mov rax, r14
    mov rdx, 0x67
    mov r8, rax
    and r8, 0xFFFFFF
    shl r8, 16
    or rdx, r8
    mov r8, 0x89                    ; present, type 9
    shl r8, 40
    or rdx, r8
    mov r8, rax
    shr r8, 24
    and r8, 0xFF
    shl r8, 56
    or rdx, r8
    mov r15, r13
    shl r15, 4
    mov [gdt + SEL_TSS0 + r15], rdx
    shr rax, 32
    mov [gdt + SEL_TSS0 + r15 + 8], rax

    mov rax, [r12 + CPU_STACK]
    mov [r14 + 4], rax              ; rsp0
    mov rax, [r12 + CPU_IST1]
    mov [r14 + 36], rax
    mov rax, [r12 + CPU_IST2]
    mov [r14 + 44], rax
    mov rax, [r12 + CPU_IST3]
    mov [r14 + 52], rax
    mov word [r14 + 102], 0x68      ; no I/O bitmap

    mov [r12 + CPU_APIC], rbx
    mov [r12 + CPU_ID], r13d
    mov [r12 + CPU_SELF], r12
    cmp r13d, [cpu_count]
    jb .counted
    lea eax, [r13 + 1]
    mov [cpu_count], eax
.counted:
    mov rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.range:
    mov rsi, msg_cpu_range
    call panic
.oom:
    mov rsi, msg_cpu_oom
    call panic

; rdi = cpu record; loads the GDT, this CPU's TSS, the IDT and GS base.
cpu_load:
    push rdi
    ; SSE2 baseline before any vector instruction; WP so ring 0 honours
    ; read-only pages.
    mov rax, cr0
    and rax, -13                      ; clear EM (bit 2) and TS (bit 3)
    or rax, 2 or (1 shl 16)           ; MP, WP
    mov cr0, rax
    mov rax, cr4
    or rax, (1 shl 9) or (1 shl 10)   ; OSFXSR, OSXMMEXCPT
    mov cr4, rax
    mov eax, 0x1F80
    push rax
    ldmxcsr [rsp]
    add rsp, 8
    call cpu_xsave_enable
    lgdt [gdt_ptr]
    mov rdi, [rsp]
    mov eax, [rdi + CPU_ID]
    shl eax, 4
    add eax, SEL_TSS0
    ltr ax
    lidt [idtr]
    mov ax, SEL_DATA
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov fs, ax
    mov gs, ax
    ; All guest code is ring 0; GS points to this CPU's native record.
    mov rax, [rsp]
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0xC0000101             ; IA32_GS_BASE
    wrmsr
    pop rdi
    ret

; Task switches save extended state with XSAVEOPT/XRSTOR (Intel SDM Vol. 1
; ch. 13).  XSAVE and XSAVEOPT are required; XCR0 enables x87 | SSE and AVX
; when CPUID.1:ECX.AVX is set.  Every CPU programs the same XCR0, so the
; recorded image size and AVX2 flag are identical on all of them.
cpu_xsave_enable:
    push rbx
    mov eax, 1
    cpuid
    test ecx, 1 shl 26                ; XSAVE
    jz .no_xsave
    mov r8d, 3                        ; x87 | SSE
    test ecx, 1 shl 28                ; AVX
    jz .xcr0
    or r8d, 4
.xcr0:
    mov eax, 0x0D
    mov ecx, 1
    cpuid
    test eax, 1                       ; XSAVEOPT
    jz .no_xsave
    mov rax, cr4
    or rax, 1 shl 18                  ; OSXSAVE
    mov cr4, rax
    xor ecx, ecx
    mov eax, r8d
    xor edx, edx
    xsetbv
    mov eax, 0x0D
    xor ecx, ecx
    cpuid
    cmp ebx, XSAVE_MAX
    ja .too_big
    mov [cpu_xsave_bytes], ebx
    ; capability bits (defs.inc CAP_*)
    mov eax, 1
    cpuid
    xor r9d, r9d
    bt ecx, 20
    jnc .no_sse42
    or r9d, CAP_SSE42
.no_sse42:
    bt ecx, 1
    jnc .no_pclmul
    or r9d, CAP_PCLMUL
.no_pclmul:
    test r8d, 4                       ; YMM state enabled
    jz .no_fma
    bt ecx, 12
    jnc .no_fma
    or r9d, CAP_FMA
.no_fma:
    mov eax, 7
    xor ecx, ecx
    cpuid
    bt ebx, 29
    jnc .no_sha
    or r9d, CAP_SHA
.no_sha:
    bt ebx, 8
    jnc .no_bmi2
    or r9d, CAP_BMI2
.no_bmi2:
    bt ecx, 8
    jnc .no_gfni
    or r9d, CAP_GFNI
.no_gfni:
    test r8d, 4                       ; YMM state enabled
    jz .caps
    bt ebx, 5
    jnc .no_avx2
    or r9d, CAP_AVX2
.no_avx2:
    bt ecx, 9
    jnc .caps
    or r9d, CAP_VAES
.caps:
    mov [cpu_caps], r9d
    pop rbx
    ret
.no_xsave:
    mov rsi, msg_no_xsave
    call panic
.too_big:
    mov rsi, msg_xsave_size
    call panic

; -> eax x2APIC id of the executing CPU (CPUID leaf 0Bh EDX; leaf 1 EBX
; holds only the low 8 bits).
cpu_x2apic_id:
    push rbx
    mov eax, 0x0B
    xor ecx, ecx
    cpuid
    mov eax, edx
    pop rbx
    ret

; --------------------------------------------------------------- IDT init ---
idt_init:
    push r12
    push r13
    push r14
    mov rdi, idt
    mov ecx, 512
    xor eax, eax
    rep stosq

    ; exceptions
    xor r12d, r12d
.exc:
    cmp r12d, 32
    jae .irq
    mov rax, [exc_table + r12*8]
    xor r13d, r13d
    cmp r12d, 2
    jne .not_nmi
    mov r13d, 2                     ; NMI -> IST2
.not_nmi:
    cmp r12d, 8
    jne .not_df
    mov r13d, 1                     ; #DF -> IST1
.not_df:
    cmp r12d, 18
    jne .not_mce
    mov r13d, 3                     ; #MC -> IST3
.not_mce:
    mov r14, r12
    shl r14, 4
    add r14, idt
    call idt_gate
    inc r12d
    jmp .exc

.irq:
    ; timer, SCI
    mov rax, irq_timer
    mov r14d, IRQ_TIMER
    call idt_gate_irq
    mov rax, irq_sci
    mov r14d, IRQ_SCI
    call idt_gate_irq
    mov rax, irq_work_wake
    mov r14d, IRQ_WORK_WAKE
    call idt_gate_irq
    mov rax, irq_tlb_flush
    mov r14d, IRQ_TLB_FLUSH
    call idt_gate_irq
    mov rax, irq_serial
    mov r14d, IRQ_SERIAL
    call idt_gate_irq
    ; MSI-X MSIX_FIRST..MSIX_LAST
    xor r12d, r12d
.msix:
    cmp r12d, MSIX_LAST - MSIX_FIRST + 1
    jae .spurious
    mov rax, [irq_table + r12*8]
    mov r14d, MSIX_FIRST
    add r14d, r12d
    call idt_gate_irq
    inc r12d
    jmp .msix
.spurious:
    mov rax, irq_spurious
    mov r14d, IRQ_SPURIOUS
    call idt_gate_irq

    mov word [idtr], 0xFFF
    mov rdi, idt
    mov [idtr + 2], rdi
    pop r14
    pop r13
    pop r12
    ret

idt_gate_irq:                       ; rax=handler, r14d=vector
    mov r13d, 0
    mov rcx, r14
    shl rcx, 4
    add rcx, idt
    mov r14, rcx
    ; fall through
idt_gate:                           ; rax=handler, r13d=ist, r14=gate addr
    mov word [r14 + 0], ax
    mov word [r14 + 2], 0x08
    mov byte [r14 + 4], r13b
    mov byte [r14 + 5], 0x8E
    shr rax, 16
    mov word [r14 + 6], ax
    shr rax, 16
    mov dword [r14 + 8], eax
    mov dword [r14 + 12], 0
    ret

; The BSP becomes logical CPU 0 and leaves the boot stack for its own
; CPU_STACK. Called from kmain before kmain has pushed anything.
cpu_init_bsp:
    call cpu_x2apic_id
    mov [bsp_apic_id], eax
    xor edi, edi
    mov esi, eax
    call cpu_alloc
    mov [bsp_cpu], rax
    call idt_init
    mov rdi, [bsp_cpu]
    call cpu_load
    mov rsi, msg_cpu
    call serial_print
    mov eax, [bsp_apic_id]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop rax                         ; return address into kmain
    mov rdi, [bsp_cpu]
    mov rsp, [rdi + CPU_STACK]
    jmp rax

section '.rodata'
msg_cpu:        db "BSP APIC ID ", 0
msg_cpu_range:  db "APIC ID out of range", 10, 0
msg_cpu_oom:    db "cpu alloc failed", 10, 0
msg_apic:       db "x2APIC ID=", 0
msg_sci:        db " SCI=", 0
msg_sciflags:   db " flags=", 0
msg_no_x2apic:  db "x2APIC required", 10, 0
msg_no_xsave:   db "XSAVE and XSAVEOPT required", 10, 0
msg_xsave_size: db "XSAVE image exceeds XSAVE_MAX", 10, 0
msg_bad_sci:    db "SCI GSI below IOAPIC base", 10, 0
msg_bad_com1:   db "COM1 GSI below IOAPIC base", 10, 0

section '.data' writeable align 16
; Unified GDT: null, 64-bit code, data, 32-bit code (AP trampoline), then
; one TSS descriptor per logical CPU. ltr marks descriptors busy: writable.
gdt:
    dq 0
    dq 0x00AF9A000000FFFF
    dq 0x00CF92000000FFFF
    dq 0x00CF9A000000FFFF
    rq 2 * CPU_MAX
gdt_end:
align 16
    dw 0, 0, 0
gdt_ptr:
    dw gdt_end - gdt - 1
    dq gdt

section '.bss' writeable align 64
cpu_data:    rb CPU_SIZE * CPU_MAX   ; first in the section: 64-byte aligned (defs.inc)
cpu_count:   rd 1
cpu_xsave_bytes: rd 1               ; CPUID.(0Dh,0).EBX for the enabled XCR0
cpu_caps:    rd 1                    ; CAP_* (defs.inc)
align 8
apic_to_cpu: rb 256
bsp_cpu:     rq 1
bsp_apic_id: rq 1
sci_wait:    rq 1                ; WAIT completed by every SCI (cpu_sci_bind)
sci_pending: rb 1
power_button: rb 1
msix_next:   rd 1
align 16
idt:         rb 4096
idtr:        rb 10

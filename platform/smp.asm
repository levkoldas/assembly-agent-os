; smp.asm - AP startup via x2APIC INIT-SIPI-SIPI and the 16-bit trampoline.

format ELF64
use64

include 'defs.inc'

extrn acpi_cpu_ids
extrn acpi_cpu_count
extrn bsp_apic_id
extrn cpu_data
extrn cpu_alloc
extrn cpu_count
extrn apic_to_cpu
extrn cpu_x2apic_id
extrn gdt_ptr
extrn cpu_load
extrn apic_enable_local
extrn map_4k_required
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn time_now_ns
extrn panic

public smp_init
public ap_entry
public smp_online
public smp_flush_other_tlbs
public smp_tlb_acks

section '.text' executable
; rdi = AP continuation: each AP jumps there on its own stack, with its
; descriptors, GS record and local APIC loaded, once it is counted online.
smp_init:
    push r12
    push r13
    push r14
    push r15
    mov [smp_ap_main], rdi
    mov eax, [acpi_cpu_count]
    lock inc qword [smp_online]
    cmp eax, 1
    jbe .single

    call smp_prepare

    ; Prepare every AP record before releasing any AP. Logical ids follow
    ; MADT order after the BSP (id 0).
    xor r12d, r12d
    mov r14d, 1                     ; next logical id
.prep:
    cmp r12d, [acpi_cpu_count]
    jae .broadcast
    mov r13d, [acpi_cpu_ids + r12*4]
    cmp r13d, [bsp_apic_id]
    je .prep_next
    mov edi, r14d
    mov esi, r13d
    call cpu_alloc
    inc r14d
.prep_next:
    inc r12d
    jmp .prep

.broadcast:
    ; INIT-SIPI to all APs (shorthand all-excluding-self).
    xor edi, edi
    mov esi, 0xCC500
    call x2apic_send
    mov edi, 10000000              ; Intel INIT-to-SIPI interval
    call smp_delay_ns
    xor edi, edi
    mov esi, 0xC0608
    call x2apic_send
    mov edi, 200000
    call smp_delay_ns
    xor edi, edi
    mov esi, 0xC0608
    call x2apic_send
    mov edi, 200000
    call smp_delay_ns

    ; Wait for every AP (logical ids 1 .. cpu_count-1).
    call time_now_ns
    mov r15, rax                   ; one deadline for the whole AP set
    mov r12d, 1
.wait_all:
    cmp r12d, [cpu_count]
    jae .done
    mov rax, r12
    imul rax, CPU_SIZE
    add rax, cpu_data
    mov r14, rax
    mov r13d, [r14 + CPU_APIC]
.wait:
    cmp qword [r14 + CPU_ONLINE], 0
    jne .wait_next
    pause
    call time_now_ns
    sub rax, r15
    cmp rax, 1000000000
    jb .wait
    mov rsi, msg_timeout
    call serial_print
    mov eax, r13d
    call serial_hex32
    mov al, 10
    call serial_putc
    mov rsi, msg_fail
    call panic
.wait_next:
    inc r12d
    jmp .wait_all

.done:
    mov rsi, msg_smp
    call serial_print
    mov eax, [cpu_count]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop r15
    pop r14
    pop r13
    pop r12
    ret

.single:
    mov rsi, msg_single
    call serial_print
    pop r15
    pop r14
    pop r13
    pop r12
    ret

smp_prepare:
    push r15
    ; zero and copy the code page
    mov rdi, 0x8000
    xor eax, eax
    mov ecx, 512
    rep stosq
    mov rsi, ap_tramp_start
    mov rdi, 0x8000
    mov rcx, ap_tramp_end - ap_tramp_start
    cld
    rep movsb

    ; zero the data page
    mov r15, 0x9000
    mov rdi, r15
    xor eax, eax
    mov ecx, 512
    rep stosq

    ; GDTR of the unified GDT (platform/cpu.asm); the trampoline loads it
    ; with a 32-bit base from real mode.
    mov ax, word [gdt_ptr]
    mov [r15 + 0x180], ax
    mov rax, qword [gdt_ptr + 2]
    mov [r15 + 0x182], eax

    mov rax, cr3
    mov [r15 + 0x190], eax
    mov rax, ap_entry
    mov [r15 + 0x194], rax

    mov edi, 0x8000
    mov esi, 0x8000
    mov edx, PG_P
    call map_4k_required
    mov edi, 0x9000
    mov esi, 0x9000
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k_required
    pop r15
    ret

; The BSP owns VMAP and publishes invalid PTEs before sending this IPI.
; No frames or virtual slots can be reused until every AP acknowledges.
smp_flush_other_tlbs:
    mov rax, [smp_online]
    cmp rax, 1
    jbe .done
    push rbx
    push r12
    lea rbx, [rax - 1]
    mov qword [smp_tlb_acks], 0
    call time_now_ns
    lea r12, [rax + 2000000000]
    xor edi, edi
    mov esi, (3 shl 18) or IRQ_TLB_FLUSH
    call x2apic_send
.wait:
    cmp [smp_tlb_acks], rbx
    je .acked
    pause
    call time_now_ns
    cmp rax, r12
    jb .wait
    lea rsi, [msg_tlb_timeout]
    call panic
.acked:
    pop r12
    pop rbx
.done:
    ret

x2apic_send:                        ; edi = destination, esi = ICR low
    mov rax, rdi
    shl rax, 32
    mov ecx, esi
    or rax, rcx
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0x830
    ; ICR writes are not serializing. Publish records and work before
    ; triggering the remote handler. x2APIC has no delivery-status bit.
    mfence
    lfence
    wrmsr
    ret

; EDI = minimum elapsed nanoseconds, from the calibrated monotonic clock.
smp_delay_ns:
    push r12
    mov r12d, edi
    call time_now_ns
    add r12, rax
.wait:
    pause
    call time_now_ns
    cmp rax, r12
    jb .wait
    pop r12
    ret

; ------------------------------------------------------------------- AP ------
ap_entry:
    cld
    call cpu_x2apic_id
    cmp eax, 256
    jae .bad
    movzx r12d, byte [apic_to_cpu + rax]
    test r12d, r12d                 ; logical 0 is the BSP
    jz .bad
    mov rax, r12
    imul rax, CPU_SIZE
    add rax, cpu_data
    mov r13, rax
    mov rsp, [r13 + CPU_STACK]
    mov rdi, r13
    call cpu_load
    call apic_enable_local
    mov rsi, msg_ap_fmt
    sub rsp, 32
    mov rdi, rsp
    mov ecx, msg_ap_fmt_len
    cld
    rep movsb
    mov eax, r12d                   ; logical id, two decimal digits (CPU_MAX 64)
    xor edx, edx
    mov ecx, 10
    div ecx
    add al, '0'
    add dl, '0'
    mov [rsp + 10], al
    mov [rsp + 11], dl
    mov rax, cr0                    ; report the WP state this AP runs with
    shr eax, 16
    and al, 1
    add al, '0'
    mov [rsp + 16], al
    mov rsi, rsp
    call serial_print
    add rsp, 32
    lock inc qword [smp_online]
    mov qword [r13 + CPU_ONLINE], 1
    jmp qword [smp_ap_main]
.bad:
    mov rsi, msg_bad
    call panic

section '.rodata'
ap_tramp_start:
file 'ap_tramp.bin'
ap_tramp_end:
msg_ap_fmt:       db "AP online 00 wp=0", 10, 0
msg_ap_fmt_len = $ - msg_ap_fmt
msg_smp:          db "SMP CPUs=", 0
msg_single:       db "SMP CPUs=1", 10, 0
msg_timeout:      db "SMP: AP startup timeout ", 0
msg_fail:         db "SMP failed", 10, 0
msg_bad:          db "SMP: bad APIC ID", 10, 0
msg_tlb_timeout: db "SMP: TLB invalidation not acknowledged", 10, 0

section '.bss' writeable align 8
smp_online: rq 1
smp_tlb_acks: rq 1
smp_ap_main: rq 1

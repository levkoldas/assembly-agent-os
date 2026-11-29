; acpi.asm - ACPI 6.x discovery and platform data.
;
; The RSDP is found by the IA-PC scan of the EBDA and the BIOS read-only
; area (ACPI 6.6 section 5.2.5.1).  Its root is the XSDT for revision >= 2
; and the RSDT otherwise; QEMU's x86 tables are revision 0 with an RSDT.
; The tables live in reserved physical memory, so they are mapped on demand
; into the static identity map with 4 KiB pages.

format ELF64
use64

include 'defs.inc'

extrn serial_print
extrn serial_print_len
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn panic
extrn map_4k_range
extrn map_mmio
extrn map_mmio_2m

public acpi_init
public acpi_shutdown
public acpi_reset
public acpi_ok
public acpi_sci_gsi
public acpi_sci_flags
public acpi_pm1a_evt
public acpi_pm1a_cnt
public acpi_pm1_evt_len
public acpi_pm1_cnt_len
public acpi_reset_space
public acpi_reset_width
public acpi_reset_addr
public acpi_reset_value
public acpi_ecam_base
public acpi_ecam_bus_start
public acpi_ecam_bus_end
public acpi_ecam_size
public acpi_cpu_ids
public acpi_cpu_count
public acpi_ioapic_addr
public acpi_ioapic_gsi
public acpi_com1_gsi
public acpi_gpe_enable
public acpi_sci_gpe
public acpi_gpe_take
public acpi_com1_flags
public acpi_hpet_addr
public acpi_hpet_period_fs

RSDP_SIG      = 0x2052545020445352  ; "RSD PTR "
SIG_APIC      = 0x43495041          ; "APIC"
ISA_IRQ_COM1  = 4
SIG_MCFG      = 0x4746434D          ; "MCFG"
SIG_FACP      = 0x50434146          ; "FACP"
SIG_HPET      = 0x54455048          ; "HPET"

section '.text' executable
acpi_init:
    push r12
    push r13
    push r14
    push r15

    call acpi_find_rsdp
    test rax, rax
    jz .no_rsdp
    mov rsi, rax
    mov rdi, acpi_rsdp
    mov ecx, 36
    rep movsb

    mov rax, [acpi_rsdp]
    mov rcx, RSDP_SIG
    cmp rax, rcx
    jne .no_rsdp

    mov rsi, msg_rsdp
    call serial_print
    mov rsi, acpi_rsdp
    mov ecx, 8
    call serial_print_len
    mov rsi, msg_rev
    call serial_print
    movzx eax, byte [acpi_rsdp + 15]
    call serial_hex32
    mov rsi, msg_rsdt_addr
    call serial_print
    mov eax, [acpi_rsdp + 16]
    call serial_hex32
    mov rsi, msg_xsdt_addr
    call serial_print
    mov rax, [acpi_rsdp + 24]
    call serial_hex64
    mov al, 10
    call serial_putc

    cmp byte [acpi_rsdp + 15], 2
    jb .rsdp_check_len
    lea rsi, [rax + 36]
    lea rdi, [acpi_rsdp + 36]
    mov ecx, 28
    rep movsb
.rsdp_check_len:
    ; ACPI 1.0 RSDP checksum covers 20 bytes; 2.0+ covers the full length.
    movzx eax, byte [acpi_rsdp + 15]
    cmp eax, 2
    jb .rsdp20
    mov ecx, [acpi_rsdp + 20]
    cmp ecx, 36
    jb .rsdp_min
    cmp ecx, 64
    jbe .rsdp_len
    mov ecx, 64
    jmp .rsdp_len
.rsdp_min:
    mov ecx, 36
    jmp .rsdp_len
.rsdp20:
    mov ecx, 20
.rsdp_len:
    mov rdi, acpi_rsdp
    call acpi_checksum
    test al, al
    jnz .bad_rsdp

    ; ACPI 6.6 section 5.2.5.3: revision >= 2 roots at the XSDT, earlier
    ; revisions at the 32-bit RSDT (what QEMU's x86 tables provide).
    mov r12, [acpi_rsdp + 24]
    mov dword [acpi_root_esz], 8
    movzx eax, byte [acpi_rsdp + 15]
    cmp eax, 2
    jb .use_rsdt
    test r12, r12
    jnz .have_root
.use_rsdt:
    mov r12d, [acpi_rsdp + 16]
    test r12, r12
    jz .bad_rsdp
    mov dword [acpi_root_esz], 4
.have_root:
    mov rdi, r12
    mov rsi, 4096
    call acpi_map

    mov r13d, [r12 + 4]
    cmp r13d, 36
    jb .bad_root
    cmp r13d, 0x100000
    ja .bad_root
    mov rdi, r12
    mov rsi, r13
    call acpi_map
    mov rdi, r12
    mov ecx, r13d
    call acpi_checksum
    test al, al
    jnz .bad_root

    mov rsi, msg_root
    call serial_print
    mov rax, r12
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov eax, r13d
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [acpi_root_esz]
    call serial_hex32
    mov al, 10
    call serial_putc

    mov eax, r13d
    sub eax, 36
    cmp dword [acpi_root_esz], 8
    jne .cnt4
    shr eax, 3
    jmp .cnt_done
.cnt4:
    shr eax, 2
.cnt_done:
    mov r15d, eax
    mov r14d, 36
.table:
    test r15d, r15d
    jz .discovered
    cmp dword [acpi_root_esz], 8
    jne .load4
    mov rbx, [r12 + r14]
    jmp .loaded
.load4:
    mov ebx, [r12 + r14]
.loaded:
    mov rdi, rbx
    mov rsi, 4096
    call acpi_map
    mov eax, [rbx + 4]
    cmp eax, 0x1000000
    ja .next
    mov rdi, rbx
    mov rsi, rax
    call acpi_map
    mov eax, [rbx]
    cmp eax, SIG_APIC
    je .apic
    cmp eax, SIG_MCFG
    je .mcfg
    cmp eax, SIG_FACP
    je .facp
    cmp eax, SIG_HPET
    je .hpet
    jmp .next
.apic:
    mov [acpi_madt], rbx
    jmp .next
.mcfg:
    mov [acpi_mcfg], rbx
    jmp .next
.facp:
    mov [acpi_fadt], rbx
    jmp .next
.hpet:
    mov [acpi_hpet], rbx
.next:
    add r14d, [acpi_root_esz]
    dec r15d
    jmp .table

.discovered:
    cmp qword [acpi_fadt], 0
    jz .no_fadt
    call acpi_parse_fadt
    call acpi_enable_sci
    cmp qword [acpi_madt], 0
    jz .no_madt
    call acpi_parse_madt
    cmp qword [acpi_mcfg], 0
    jz .no_mcfg
    call acpi_parse_mcfg
    cmp qword [acpi_hpet], 0
    jz .no_hpet
    call acpi_parse_hpet

    mov byte [acpi_ok], 1
    mov rsi, msg_acpi_ok
    call serial_print
    pop r15
    pop r14
    pop r13
    pop r12
    ret

.no_rsdp:
    mov rsi, msg_no_rsdp
    call panic
.bad_rsdp:
    mov rsi, msg_bad_rsdp
    call panic
.bad_root:
    mov rsi, msg_bad_root
    call panic
.no_fadt:
    mov rsi, msg_no_fadt
    call panic
.no_madt:
    mov rsi, msg_no_madt
    call panic
.no_mcfg:
    mov rsi, msg_no_mcfg
    call panic
.no_hpet:
    mov rsi, msg_no_hpet
    call panic

; ------------------------------------------------------------------ helpers --
acpi_find_rsdp:                     ; rax = RSDP physical address or 0
    mov rdi, 0x40E
    movzx eax, word [rdi]           ; EBDA segment
    shl eax, 4
    test eax, eax
    jz .bios
    mov rdi, rax
    mov ecx, 1024
    call acpi_scan
    test rax, rax
    jnz .done
.bios:
    mov rdi, 0xE0000
    mov ecx, 0x20000
    call acpi_scan
.done:
    ret

acpi_scan:                          ; rdi = start, ecx = length, rax = addr/0
    mov r8, rdi
    mov r9d, ecx
.loop:
    cmp r9d, 16
    jb .none
    mov rax, [r8]
    mov rdx, RSDP_SIG
    cmp rax, rdx
    jne .next
    xor eax, eax
    xor ecx, ecx
.sum:
    add al, [r8 + rcx]
    inc ecx
    cmp ecx, 20
    jb .sum
    test al, al
    jz .found
.next:
    add r8, 16
    sub r9d, 16
    jmp .loop
.found:
    mov rax, r8
    ret
.none:
    xor eax, eax
    ret

acpi_map:                           ; rdi = addr, rsi = length
    add rsi, rdi
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k_range
    ret

acpi_checksum:                      ; rdi = addr, ecx = length, al = sum
    xor eax, eax
.loop:
    test ecx, ecx
    jz .done
    add al, [rdi]
    inc rdi
    dec ecx
    jmp .loop
.done:
    ret

acpi_add_cpu:                       ; edi = APIC ID
    mov ecx, [acpi_cpu_count]
    xor edx, edx
.scan:
    cmp edx, ecx
    jae .add
    cmp [acpi_cpu_ids + rdx*4], edi
    je .done
    inc edx
    jmp .scan
.add:
    cmp ecx, CPU_MAX
    jae .done
    mov [acpi_cpu_ids + rcx*4], edi
    inc ecx
    mov [acpi_cpu_count], ecx
.done:
    ret

; --------------------------------------------------------------------- FADT --
acpi_parse_fadt:
    push r12
    mov r12, [acpi_fadt]

    movzx eax, word [r12 + 46]      ; SCI_INT
    mov [acpi_sci_gsi], eax
    mov dword [acpi_sci_flags], 0x0D ; level, active high
    mov eax, [r12 + 56]             ; PM1a_EVT_BLK
    mov [acpi_pm1a_evt], eax
    mov eax, [r12 + 64]             ; PM1a_CNT_BLK
    mov [acpi_pm1a_cnt], eax
    mov eax, [r12 + 68]             ; PM1b_CNT_BLK, 0 when absent
    mov [acpi_pm1b_cnt], eax
    mov eax, [r12 + 80]             ; GPE0_BLK, 0 when absent
    mov [acpi_gpe0_blk], eax
    movzx eax, byte [r12 + 92]      ; GPE0_BLK_LEN: status half, enable half
    shr eax, 1
    mov [acpi_gpe0_half], eax
    movzx eax, byte [r12 + 88]
    mov [acpi_pm1_evt_len], al
    movzx eax, byte [r12 + 89]
    mov [acpi_pm1_cnt_len], al
    mov eax, [r12 + 112]            ; flags
    mov [acpi_flags], eax

    cmp dword [r12 + 4], 132
    jb .no_reset
    movzx eax, byte [r12 + 116]     ; reset GAS space
    mov [acpi_reset_space], al
    movzx eax, byte [r12 + 117]     ; reset GAS width
    mov [acpi_reset_width], al
    mov rax, [r12 + 120]            ; reset GAS address
    mov [acpi_reset_addr], rax
    movzx eax, byte [r12 + 128]     ; reset value
    mov [acpi_reset_value], al
.no_reset:

    mov rsi, msg_fadt
    call serial_print
    mov eax, [acpi_sci_gsi]
    call serial_hex32
    mov rsi, msg_pm1a
    call serial_print
    mov eax, [acpi_pm1a_evt]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [acpi_pm1a_cnt]
    call serial_hex32
    mov rsi, msg_reset
    call serial_print
    movzx eax, byte [acpi_reset_space]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov rax, [acpi_reset_addr]
    call serial_hex64
    mov al, ' '
    call serial_putc
    movzx eax, byte [acpi_reset_value]
    call serial_hex32
    mov al, 10
    call serial_putc
    call acpi_parse_s5
    pop r12
    ret

; Locate the DSDT named object \_S5_ and decode its package:
;   NameOp(0x08) [RootChar] "_S5_" PackageOp(0x12) PkgLength NumElements
;   SLP_TYPa SLP_TYPb ...
; where each element is ZeroOp, OneOp, or BytePrefix/WordPrefix/DWordPrefix
; data (ACPI 6.5 section 20.2). Sets acpi_s5_valid on success; a DSDT
; without a decodable \_S5_ leaves S5 unsupported.
acpi_parse_s5:
    push rbx
    push r12
    push r13
    mov byte [acpi_s5_valid], 0
    mov r12, [acpi_fadt]
    xor eax, eax
    cmp dword [r12 + 4], 148
    jb .dsdt32
    mov rax, [r12 + 140]            ; X_DSDT
.dsdt32:
    test rax, rax
    jnz .have_dsdt
    mov eax, [r12 + 40]             ; DSDT
    test eax, eax
    jz .done
.have_dsdt:
    mov rbx, rax
    mov rdi, rbx
    mov esi, 36
    call acpi_map
    mov r13d, [rbx + 4]             ; table length
    cmp r13d, 36
    jb .done
    mov rdi, rbx
    mov esi, r13d
    call acpi_map
    lea rdi, [rbx + 36]             ; AML byte stream
    lea r13, [rbx + r13]            ; end
.scan:
    lea rax, [rdi + 4 + 1 + 1 + 1 + 2]
    cmp rax, r13
    ja .done
    cmp dword [rdi], '_S5_'
    jne .next
    cmp byte [rdi - 1], 0x08        ; NameOp
    je .name
    cmp byte [rdi - 1], '\'
    jne .next
    cmp byte [rdi - 2], 0x08
    jne .next
.name:
    cmp byte [rdi + 4], 0x12        ; PackageOp
    jne .next
    lea rsi, [rdi + 5]
    movzx eax, byte [rsi]           ; PkgLength lead byte
    shr eax, 6                      ; following byte count
    lea rsi, [rsi + rax + 1]
    cmp byte [rsi], 2               ; NumElements
    jb .done
    inc rsi
    call acpi_aml_int
    jc .done
    mov [acpi_s5_typa], al
    call acpi_aml_int
    jc .done
    mov [acpi_s5_typb], al
    mov byte [acpi_s5_valid], 1
    jmp .done
.next:
    inc rdi
    jmp .scan
.done:
    pop r13
    pop r12
    pop rbx
    ret

; rsi = AML integer term, r13 = stream end -> eax value, rsi advanced;
; CF set when the term is not a constant integer or runs past the end.
acpi_aml_int:
    cmp rsi, r13
    jae .bad
    movzx eax, byte [rsi]
    inc rsi
    cmp eax, 0x00                   ; ZeroOp
    je .zero
    cmp eax, 0x01                   ; OneOp
    je .one
    cmp eax, 0x0A                   ; BytePrefix
    je .byte
    cmp eax, 0x0B                   ; WordPrefix
    je .word
    cmp eax, 0x0C                   ; DWordPrefix
    je .dword
.bad:
    stc
    ret
.zero:
    xor eax, eax
    clc
    ret
.one:
    mov eax, 1
    clc
    ret
.byte:
    lea rax, [rsi + 1]
    cmp rax, r13
    ja .bad
    movzx eax, byte [rsi]
    inc rsi
    clc
    ret
.word:
    lea rax, [rsi + 2]
    cmp rax, r13
    ja .bad
    movzx eax, word [rsi]
    add rsi, 2
    clc
    ret
.dword:
    lea rax, [rsi + 4]
    cmp rax, r13
    ja .bad
    mov eax, [rsi]
    add rsi, 4
    clc
    ret

; Enter ACPI mode (ACPI 6.6 section 16.3.1): write ACPI_ENABLE to SMI_CMD
; and wait for the platform to set SCI_EN, which the OS only preserves
; (section 4.8.3.2.1).  SMI_CMD = 0 means the platform is always in ACPI
; mode.  SCI_EN still clear afterwards is a fatal platform error.
acpi_enable_sci:
    push r12
    mov r12, [acpi_fadt]
    test r12, r12
    jz .done
    mov eax, [r12 + 48]             ; SMI_CMD
    test eax, eax
    jz .check
    mov edx, eax
    mov al, [r12 + 52]              ; ACPI_ENABLE
    out dx, al
.check:
    mov ecx, 1000000
.poll:
    mov dx, word [acpi_pm1a_cnt]
    in ax, dx
    test ax, 1                      ; SCI_EN
    jnz .enabled
    pause
    dec ecx
    jnz .poll
    mov rsi, msg_no_sci
    call panic
.enabled:
    ; Unmask the fixed power-button event (PM1a_EVT_EN bit 8).
    mov dx, word [acpi_pm1a_evt]
    add dx, 2
    mov ax, 1 shl 8
    out dx, ax
    mov rsi, msg_sci_en
    call serial_print
    mov dx, word [acpi_pm1a_cnt]
    in ax, dx
    movzx eax, ax
    call serial_hex32
    mov al, 10
    call serial_putc
.done:
    pop r12
    ret

; ---------------------------------------------------------------------- GPE --
; General-purpose events of the GPE0 block (ACPI 6.5 section 4.8.4.1): the
; first half of the block is the status bits (write 1 to clear), the second
; the enable bits.  The SCI handler masks a fired event that was armed
; (acpi_sci_gpe), so the level-triggered SCI drops; its owner task then
; clears the status and re-arms it (acpi_gpe_take).  acpi_gpe_armed and
; acpi_gpe_fired are bit masks of GPE numbers below 64; the enable byte is
; only written with IRQs disabled on the BSP, where the SCI is routed.

; edi = GPE number: clear its status and enable it.  -> eax 0, 1 when the
; FADT has no GPE0 block that covers it.
acpi_gpe_enable:
    mov eax, 1
    mov ecx, [acpi_gpe0_half]
    shl ecx, 3
    cmp edi, ecx
    jae .out
    cmp edi, 64
    jae .out
    cmp dword [acpi_gpe0_blk], 0
    je .out
    lock bts qword [acpi_gpe_armed], rdi
    pushfq
    cli
    call gpe_clear_status
    call gpe_set_enable
    popfq
    xor eax, eax
.out:
    ret

; SCI handler (IRQ context, no SSE): mask every armed GPE whose status is
; set and record it in acpi_gpe_fired.  -> eax nonzero when one fired.
acpi_sci_gpe:
    push rbx
    xor ebx, ebx
    mov rax, [acpi_gpe_armed]
    test rax, rax
    jz .out
.bit:
    bsf rdi, rax
    jz .out
    btr rax, rdi
    push rax
    mov edx, edi
    shr edx, 3
    add edx, [acpi_gpe0_blk]
    in al, dx
    mov ecx, edi
    and ecx, 7
    bt eax, ecx
    jnc .next
    call gpe_clear_enable
    lock bts qword [acpi_gpe_fired], rdi
    mov ebx, 1
.next:
    pop rax
    test rax, rax
    jnz .bit
.out:
    mov eax, ebx
    pop rbx
    ret

; edi = GPE number (owner task) -> eax 1 when it fired since the last call:
; its status is cleared and it is re-armed; 0 otherwise.
acpi_gpe_take:
    xor eax, eax
    cmp edi, 64
    jae .out
    lock btr qword [acpi_gpe_fired], rdi
    jnc .out
    pushfq
    cli
    call gpe_clear_status
    call gpe_set_enable
    popfq
    mov eax, 1
.out:
    ret

; edi = GPE number: write 1 to its status bit.  Clobbers eax, ecx, edx.
gpe_clear_status:
    mov edx, edi
    shr edx, 3
    add edx, [acpi_gpe0_blk]
    mov ecx, edi
    and ecx, 7
    mov eax, 1
    shl eax, cl
    out dx, al
    ret

; edi = GPE number: set / clear its enable bit (read-modify-write, IRQs
; disabled by the caller).  Clobbers eax, ecx, edx.
gpe_set_enable:
    call gpe_enable_port
    in al, dx
    bts eax, ecx
    out dx, al
    ret

gpe_clear_enable:
    call gpe_enable_port
    in al, dx
    btr eax, ecx
    out dx, al
    ret

; edi = GPE number -> edx enable byte port, ecx bit in it.
gpe_enable_port:
    mov edx, edi
    shr edx, 3
    add edx, [acpi_gpe0_blk]
    add edx, [acpi_gpe0_half]
    mov ecx, edi
    and ecx, 7
    ret

; --------------------------------------------------------------------- MADT --
acpi_parse_madt:
    push r12
    push r13
    push r14
    push r15
    mov r12, [acpi_madt]
    mov r13d, [r12 + 4]
    mov r14d, 44
    ; COM1 is ISA IRQ 4: identity-mapped, ISA polarity and trigger, unless
    ; an interrupt source override says otherwise.
    mov dword [acpi_com1_gsi], ISA_IRQ_COM1
    mov dword [acpi_com1_flags], 0
.entry:
    cmp r14d, r13d
    jae .done
    movzx eax, byte [r12 + r14]
    movzx r10d, byte [r12 + r14 + 1]
    test r10d, r10d
    jz .done
    cmp eax, 0
    je .lapic
    cmp eax, 1
    je .ioapic
    cmp eax, 2
    je .override
    cmp eax, 9
    je .x2apic
    jmp .next
.lapic:
    test dword [r12 + r14 + 4], 1   ; enabled
    jz .next
    movzx edi, byte [r12 + r14 + 3]
    call acpi_add_cpu
    jmp .next
.x2apic:
    test dword [r12 + r14 + 8], 1   ; enabled
    jz .next
    mov edi, [r12 + r14 + 4]
    call acpi_add_cpu
    jmp .next
.ioapic:
    mov eax, [r12 + r14 + 4]
    mov [acpi_ioapic_addr], eax
    mov eax, [r12 + r14 + 8]
    mov [acpi_ioapic_gsi], eax
    jmp .next
.override:
    movzx eax, byte [r12 + r14 + 3] ; source IRQ
    cmp eax, ISA_IRQ_COM1
    jne .override_sci
    mov eax, [r12 + r14 + 4]        ; GSI
    mov [acpi_com1_gsi], eax
    movzx eax, word [r12 + r14 + 8]
    mov [acpi_com1_flags], eax
    jmp .next
.override_sci:
    cmp eax, [acpi_sci_gsi]
    jne .next
    mov eax, [r12 + r14 + 4]        ; GSI
    mov [acpi_sci_gsi], eax
    movzx eax, word [r12 + r14 + 8]
    mov [acpi_sci_flags], eax
.next:
    add r14d, r10d
    jmp .entry
.done:
    mov rsi, msg_cpus
    call serial_print
    mov eax, [acpi_cpu_count]
    call serial_hex32
    mov rsi, msg_ids
    call serial_print
    xor r15d, r15d
.ids:
    cmp r15d, [acpi_cpu_count]
    jae .ids_done
    mov eax, [acpi_cpu_ids + r15*4]
    call serial_hex32
    mov al, ' '
    call serial_putc
    inc r15d
    jmp .ids
.ids_done:
    mov al, 10
    call serial_putc

    mov rsi, msg_ioapic
    call serial_print
    mov eax, [acpi_ioapic_addr]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [acpi_ioapic_gsi]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; --------------------------------------------------------------------- MCFG --
acpi_parse_mcfg:
    push r12
    mov r12, [acpi_mcfg]
    cmp dword [r12 + 4], 60
    jb .done
    mov rax, [r12 + 44]             ; ECAM base
    mov [acpi_ecam_base], rax
    movzx eax, byte [r12 + 54]
    mov [acpi_ecam_bus_start], al
    movzx eax, byte [r12 + 55]
    mov [acpi_ecam_bus_end], al
    movzx eax, byte [r12 + 55]
    movzx edx, byte [r12 + 54]
    sub eax, edx
    inc eax
    shl eax, 20
    mov [acpi_ecam_size], rax
    mov rdi, [acpi_ecam_base]
    mov rsi, [acpi_ecam_size]
    call map_mmio_2m
    mov rsi, msg_mcfg
    call serial_print
    mov rax, [acpi_ecam_base]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [acpi_ecam_size]
    call serial_hex64
    mov al, ' '
    call serial_putc
    movzx eax, byte [acpi_ecam_bus_start]
    call serial_hex32
    mov al, ' '
    call serial_putc
    movzx eax, byte [acpi_ecam_bus_end]
    call serial_hex32
    mov al, 10
    call serial_putc
.done:
    pop r12
    ret

; --------------------------------------------------------------------- HPET --
acpi_parse_hpet:
    push r12
    mov r12, [acpi_hpet]
    cmp dword [r12 + 4], 56
    jb .done
    cmp byte [r12 + 40], 0           ; memory address space
    jne .done
    movzx eax, byte [r12 + 43]       ; access width: 1 byte is required here
    cmp eax, 1
    ja .done
    mov rax, [r12 + 44]
    test rax, rax
    jz .done
    mov [acpi_hpet_addr], rax
    mov rdi, rax
    mov rsi, 1024
    call map_mmio
.done:
    pop r12
    ret

; ------------------------------------------------------------- power actions --
; Enter S5 with the DSDT \_S5_ sleep types: SLP_TYPa to PM1a_CNT and
; SLP_TYPb to PM1b_CNT when present, then SLP_EN on both. Returns only on
; failure: eax = 1 when \_S5_ was not decodable.
acpi_shutdown:
    cmp byte [acpi_s5_valid], 0
    je .unsupported
    cli
    mov dx, word [acpi_pm1a_cnt]
    in ax, dx
    and ax, not (0xF shl 10)        ; clear SLP_TYP and SLP_EN
    movzx ecx, byte [acpi_s5_typa]
    and ecx, 7
    shl ecx, 10
    or eax, ecx
    out dx, ax
    mov ecx, [acpi_pm1b_cnt]
    test ecx, ecx
    jz .enable_a
    mov dx, cx
    in ax, dx
    and ax, not (0xF shl 10)
    movzx ecx, byte [acpi_s5_typb]
    and ecx, 7
    shl ecx, 10
    or eax, ecx
    out dx, ax
    or ax, 1 shl 13                 ; SLP_EN
    out dx, ax
.enable_a:
    mov dx, word [acpi_pm1a_cnt]
    in ax, dx
    or ax, 1 shl 13                 ; SLP_EN
    out dx, ax
.hang:
    hlt
    jmp .hang
.unsupported:
    mov eax, 1
    ret

; Reset through the FADT RESET_REG (system memory, system I/O or PCI
; configuration space on bus 0). Any other address space, or an absent
; register, uses the q35 Reset Control Register (I/O 0xCF9, value 0x06:
; full reset + reset CPU) as the documented next step. Does not return.
acpi_reset:
    cli
    mov rdi, [acpi_reset_addr]
    test rdi, rdi
    jz .cf9
    movzx eax, byte [acpi_reset_space]
    test eax, eax
    jz .memory
    cmp eax, 1
    je .io
    cmp eax, 2
    je .pci
    jmp .cf9
.io:
    mov dx, di
    mov al, [acpi_reset_value]
    out dx, al
    jmp .cf9
.memory:
    mov esi, 1
    call map_mmio
    mov rdi, [acpi_reset_addr]
    mov al, [acpi_reset_value]
    mov [rdi], al
    jmp .cf9
.pci:
    ; GAS PCI address: device [47:32], function [31:16], offset [15:0].
    mov rax, [acpi_ecam_base]
    test rax, rax
    jz .cf9
    mov rcx, rdi
    shr rcx, 32
    and ecx, 0x1F
    shl ecx, 15
    add rax, rcx
    mov ecx, edi
    shr ecx, 16
    and ecx, 7
    shl ecx, 12
    add rax, rcx
    movzx ecx, di
    and ecx, 0xFFF
    add rax, rcx
    mov cl, [acpi_reset_value]
    mov [rax], cl
.cf9:
    mov dx, 0xCF9
    mov al, 0x06
    out dx, al
.hang:
    hlt
    jmp .hang

; ------------------------------------------------------------- read-only ----
section '.rodata'
msg_rsdp:      db "RSDP ", 0
msg_rev:       db " rev=", 0
msg_rsdt_addr: db " rsdt=", 0
msg_xsdt_addr: db " xsdt=", 0
msg_root:      db "ROOT ", 0
msg_fadt:      db "FADT SCI=", 0
msg_pm1a:      db " PM1a=", 0
msg_reset:     db " RESET=", 0
msg_cpus:      db "MADT CPUs=", 0
msg_ids:       db " IDs=", 0
msg_ioapic:    db "IOAPIC ", 0
msg_mcfg:      db "MCFG ECAM ", 0
msg_acpi_ok:   db "ACPI ok", 10, 0
msg_sci_en:    db "SCI_EN ", 0
msg_no_rsdp:   db "ACPI: RSDP missing", 10, 0
msg_bad_rsdp:  db "ACPI: bad RSDP checksum", 10, 0
msg_bad_root:  db "ACPI: bad root table", 10, 0
msg_no_fadt:   db "ACPI: FADT missing", 10, 0
msg_no_madt:   db "ACPI: MADT missing", 10, 0
msg_no_mcfg:   db "ACPI: MCFG missing", 10, 0
msg_no_hpet:   db "ACPI: HPET missing", 10, 0
msg_no_sci:    db "ACPI: SCI_EN not set after ACPI enable", 10, 0

; ------------------------------------------------------------------- BSS ----
section '.bss' writeable align 16
acpi_rsdp:        rb 36
acpi_madt:        rq 1
acpi_mcfg:        rq 1
acpi_fadt:        rq 1
acpi_hpet:        rq 1
acpi_hpet_addr:   rq 1
acpi_hpet_period_fs: rd 1
acpi_root_esz:    rd 1
acpi_ok:          rb 1
acpi_sci_gsi:     rd 1
acpi_sci_flags:   rd 1
acpi_pm1a_evt:    rd 1
acpi_pm1a_cnt:    rd 1
acpi_pm1b_cnt:    rd 1
acpi_s5_valid:    rb 1
acpi_s5_typa:     rb 1
acpi_s5_typb:     rb 1
acpi_pm1_evt_len: rb 1
acpi_pm1_cnt_len: rb 1
acpi_reset_space: rb 1
acpi_reset_width: rb 1
acpi_reset_addr:  rq 1
acpi_reset_value: rb 1
acpi_flags:       rd 1
acpi_ecam_base:   rq 1
acpi_ecam_bus_start: rb 1
acpi_ecam_bus_end:   rb 1
acpi_ecam_size:   rq 1
acpi_ioapic_addr: rd 1
acpi_ioapic_gsi:  rd 1
acpi_gpe0_blk:    rd 1              ; GPE0 block I/O port, 0 when absent
acpi_gpe0_half:   rd 1              ; bytes of status (= of enable) bits
acpi_gpe_armed:   rq 1              ; GPEs enabled by acpi_gpe_enable
acpi_gpe_fired:   rq 1              ; masked by the SCI, awaiting acpi_gpe_take
acpi_com1_gsi:    rd 1              ; COM1 receive GSI (ISA IRQ 4 after overrides)
acpi_com1_flags:  rd 1              ; its MPS INTI flags
acpi_cpu_ids:     rd CPU_MAX
acpi_cpu_count:   rd 1

; pci.asm - PCIe ECAM enumeration and modern virtio-pci capability discovery.
;
; BARs are assigned by QEMU's boot ROM before the OS entry; this module
; validates/uses them, maps them uncached, and records the modern virtio
; capability addresses for the virtio core.

format ELF64
use64

include 'defs.inc'

extrn acpi_ecam_base
extrn acpi_ecam_bus_start
extrn acpi_ecam_bus_end
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn panic
extrn map_mmio

public pci_init
public pci_msix_enable
public pci_blk_dev
public pci_gpu_dev
public pci_net_dev
public pci_found_blk
public pci_found_gpu
public pci_found_net
public pci_in_dev
public pci_in_count
public pci_snd_dev
public pci_rng_dev
public pci_rtc_dev
public pci_found_kbd
public pci_found_ptr
public pci_found_mt
public pci_found_mouse
public pci_found_snd
public pci_found_rng
public pci_found_rtc
public pci_pvpanic_dev
public pci_found_pvpanic

section '.text' executable
pci_init:
    push rbp
    push r11
    push r12
    push r13
    push r14
    push r15

    mov rsi, msg_ecam
    call serial_print
    mov rax, [acpi_ecam_base]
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

    movzx r12d, byte [acpi_ecam_bus_start]
.bus:
    movzx eax, byte [acpi_ecam_bus_end]
    cmp r12d, eax
    ja .scan_done

    xor r13d, r13d
.dev:
    cmp r13d, 32
    jae .next_bus

    mov edi, r12d
    mov esi, r13d
    xor edx, edx
    xor ecx, ecx
    call pci_cfg
    mov eax, [rax]
    cmp ax, 0xFFFF
    je .next_dev

    mov edi, r12d
    mov esi, r13d
    xor edx, edx
    mov ecx, 0x0C
    call pci_cfg
    movzx r11d, byte [rax + 2]      ; header type
    shr r11d, 7                     ; multi-function
    test r11d, r11d
    jz .one_func
    mov r11d, 8
    jmp .funcs
.one_func:
    mov r11d, 1
.funcs:
    xor r14d, r14d
.func:
    cmp r14d, r11d
    jae .next_dev

    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    xor ecx, ecx
    call pci_cfg
    mov ebx, [rax]
    cmp bx, 0xFFFF
    je .next_func
    cmp bx, 0x1B36
    jne .not_pvpanic
    mov eax, ebx
    shr eax, 16
    cmp eax, 0x0011
    jne .next_func
    mov rbp, pci_pvpanic_dev
    mov byte [pci_found_pvpanic], 1
    mov r15, msg_pvpanic
    jmp .fill
.not_pvpanic:
    cmp bx, 0x1AF4
    jne .next_func
    shr ebx, 16
    cmp ebx, 0x1042
    je .blk
    cmp ebx, 0x1050
    je .gpu
    cmp ebx, 0x1041
    je .net
    cmp ebx, 0x1052
    je .input
    cmp ebx, 0x1059
    je .sound
    cmp ebx, 0x1044
    je .rng
    cmp ebx, 0x1051
    je .rtc
    jmp .next_func

.blk:
    mov rbp, pci_blk_dev
    mov byte [pci_found_blk], 1
    mov r15, msg_blk
    jmp .fill
.gpu:
    mov rbp, pci_gpu_dev
    mov byte [pci_found_gpu], 1
    mov r15, msg_gpu
    jmp .fill
.net:
    mov rbp, pci_net_dev
    mov byte [pci_found_net], 1
    mov r15, msg_net
    jmp .fill
.input:
    ; virtio-input devices share one PCI ID and the keyboard/tablet/multitouch
    ; class codes overlap.  Record every candidate here; input_init resolves
    ; identity from the virtio configuration capability bitmaps.
    mov eax, [pci_in_count]
    cmp eax, PCI_IN_MAX
    jae .input_full
    imul eax, PCI_SIZE
    lea rbp, [pci_in_dev]
    add rbp, rax
    inc dword [pci_in_count]
    mov r15, msg_input
    jmp .fill
.input_full:
    mov rsi, msg_input_full
    call serial_print
    jmp .next_func
.sound:
    mov rbp, pci_snd_dev
    mov byte [pci_found_snd], 1
    mov r15, msg_snd
    jmp .fill
.rng:
    mov rbp, pci_rng_dev
    mov byte [pci_found_rng], 1
    mov r15, msg_rng
    jmp .fill
.rtc:
    mov rbp, pci_rtc_dev
    mov byte [pci_found_rtc], 1
    mov r15, msg_rtc
    jmp .fill

.fill:
    push r11                        ; function count
    ; zero record
    mov rdi, rbp
    xor eax, eax
    mov ecx, PCI_SIZE / 8
    rep stosq
    mov eax, ebx
    and eax, 0xFFFF
    mov [rbp + PCI_VENDOR], eax
    mov eax, ebx
    shr eax, 16
    mov [rbp + PCI_DEVICE], eax
    mov [rbp + PCI_BUS], r12d
    mov [rbp + PCI_DEV], r13d
    mov [rbp + PCI_FUNC], r14d

    ; memory BARs: map 64 KiB each, uncached
    xor ebx, ebx
.bar:
    cmp ebx, 6
    jae .bars_done
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 0x10
    mov eax, ebx
    shl eax, 2
    add ecx, eax
    call pci_cfg
    mov eax, [rax]
    mov edx, eax
    test al, 1
    jnz .bar_next
    mov ecx, eax
    and ecx, 6
    cmp ecx, 4
    je .bar64

    and edx, 0xFFFFFFF0
    mov [rbp + PCI_BAR0 + rbx*8], rdx
    test edx, edx
    jz .bar32_done
    mov rdi, rdx
    mov esi, 0x10000
    call map_mmio
.bar32_done:
    inc ebx
    jmp .bar

.bar64:
    mov r10d, edx                   ; low BAR raw
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 0x10
    mov eax, ebx
    inc eax
    shl eax, 2
    add ecx, eax
    call pci_cfg
    mov eax, [rax]
    shl rax, 32
    and r10, 0xFFFFFFFFFFFFFFF0
    or r10, rax
    mov [rbp + PCI_BAR0 + rbx*8], r10
    test r10, r10
    jz .bar64_done
    mov rdi, r10
    mov esi, 0x10000
    call map_mmio
.bar64_done:
    add ebx, 2
    jmp .bar
.bar_next:
    inc ebx
    jmp .bar

.bars_done:
    ; enable memory space + bus master
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 0x04
    call pci_cfg
    mov cx, [rax]
    or cx, 0x0006
    mov [rax], cx

    ; capabilities
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 0x06
    call pci_cfg
    movzx eax, word [rax]
    test eax, 1 shl 4
    jz .caps_done
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, 0x34
    call pci_cfg
    movzx ebx, byte [rax]
    and ebx, 0xFC
    mov r11d, 48                    ; cap walk limit
.cap:
    test ebx, ebx
    jz .caps_done
    test r11d, r11d
    jz .caps_done
    dec r11d
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    mov ecx, ebx
    call pci_cfg
    movzx eax, byte [rax]
    cmp eax, 0x11
    je .msix
    cmp eax, 0x09
    je .virtio
    jmp .cap_next

.msix:
    mov [rbp + PCI_MSIX_CAP], ebx
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 2]
    call pci_cfg
    movzx eax, word [rax]
    and eax, 0x7FF
    inc eax
    mov [rbp + PCI_MSIX_ENTRIES], eax

    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 4]
    call pci_cfg
    mov eax, [rax]
    mov edx, eax
    and eax, 7
    cmp eax, 6
    jae .cap_next
    mov rcx, [rbp + PCI_BAR0 + rax*8]
    and edx, 0xFFFFFFF8
    add rcx, rdx
    mov [rbp + PCI_MSIX_TABLE], rcx

    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 8]
    call pci_cfg
    mov eax, [rax]
    mov edx, eax
    and eax, 7
    cmp eax, 6
    jae .cap_next
    mov rcx, [rbp + PCI_BAR0 + rax*8]
    and edx, 0xFFFFFFF8
    add rcx, rdx
    mov [rbp + PCI_MSIX_PBA], rcx
    jmp .cap_next

.virtio:
    ; cfg_type at +2
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 3]
    call pci_cfg
    movzx r10d, byte [rax]
    ; bar at +4
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 4]
    call pci_cfg
    movzx eax, byte [rax]
    cmp eax, 6
    jae .cap_next
    mov r9, [rbp + PCI_BAR0 + rax*8]
    ; offset at +8
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 8]
    call pci_cfg
    mov eax, [rax]
    add r9, rax
    cmp r10d, 1
    je .vcommon
    cmp r10d, 2
    je .vnotify
    cmp r10d, 3
    je .visr
    cmp r10d, 4
    je .vdev
    jmp .cap_next
.vcommon:
    mov [rbp + PCI_COMMON], r9
    jmp .cap_next
.vnotify:
    mov [rbp + PCI_NOTIFY], r9
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 16]
    call pci_cfg
    mov eax, [rax]
    mov [rbp + PCI_NOTIFY_MULT], eax
    jmp .cap_next
.visr:
    mov [rbp + PCI_ISR], r9
    jmp .cap_next
.vdev:
    mov [rbp + PCI_DEVCFG], r9

.cap_next:
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    lea ecx, [ebx + 1]
    call pci_cfg
    movzx ebx, byte [rax]
    and ebx, 0xFC
    jmp .cap
.caps_done:
    ; print record
    mov rsi, r15
    call serial_print
    mov eax, [rbp + PCI_BUS]
    call serial_hex32
    mov al, ':'
    call serial_putc
    mov eax, [rbp + PCI_DEV]
    call serial_hex32
    mov al, '.'
    call serial_putc
    mov eax, [rbp + PCI_FUNC]
    call serial_hex32
    mov rsi, msg_bar4
    call serial_print
    mov rax, [rbp + PCI_BAR0 + 4*8]
    call serial_hex64
    mov rsi, msg_common
    call serial_print
    mov rax, [rbp + PCI_COMMON]
    call serial_hex64
    mov rsi, msg_msix
    call serial_print
    mov rax, [rbp + PCI_MSIX_TABLE]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov eax, [rbp + PCI_MSIX_ENTRIES]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop r11

.next_func:
    inc r14d
    jmp .func
.next_dev:
    inc r13d
    jmp .dev
.next_bus:
    inc r12d
    jmp .bus

.scan_done:
    cmp byte [pci_found_blk], 0
    je .no_blk
    cmp byte [pci_found_gpu], 0
    je .no_gpu
    mov rsi, msg_pci_ok
    call serial_print
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop rbp
    ret
.no_blk:
    mov rsi, msg_no_blk
    call panic
.no_gpu:
    mov rsi, msg_no_gpu
    call panic

pci_msix_enable:                    ; rdi = PCI record
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov edi, [r12 + PCI_BUS]
    mov esi, [r12 + PCI_DEV]
    mov edx, [r12 + PCI_FUNC]
    mov ebx, [r12 + PCI_MSIX_CAP]
    lea ecx, [ebx + 2]
    call pci_cfg
    mov cx, [rax]
    or cx, 0x8000                   ; MSI-X enable
    and cx, 0xBFFF                  ; clear function mask
    mov [rax], cx
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=bus, esi=dev, edx=func, ecx=offset -> rax = ECAM address
pci_cfg:
    mov rax, [acpi_ecam_base]
    mov r8d, edi
    shl r8, 20
    add rax, r8
    mov r8d, esi
    shl r8, 15
    add rax, r8
    mov r8d, edx
    shl r8, 12
    add rax, r8
    add rax, rcx
    ret

section '.rodata'
msg_ecam:   db "PCIe ECAM ", 0
msg_blk:    db "virtio-blk ", 0
msg_gpu:    db "virtio-gpu ", 0
msg_net:    db "virtio-net ", 0
msg_input:  db "virtio-input ", 0
msg_input_full: db "PCI: input candidate list full", 10, 0
msg_snd:    db "virtio-sound ", 0
msg_rng:    db "virtio-rng ", 0
msg_rtc:        db "virtio-rtc ", 0
msg_pvpanic:    db "pvpanic ", 0
msg_bar4:   db " bar4=", 0
msg_common: db " common=", 0
msg_msix:   db " msix=", 0
msg_pci_ok: db "PCIe ok", 10, 0
msg_no_blk: db "PCI: virtio-blk missing", 10, 0
msg_no_gpu: db "PCI: virtio-gpu missing", 10, 0

PCI_IN_MAX = 4

section '.bss' writeable align 8
pci_blk_dev:   rb PCI_SIZE
pci_gpu_dev:   rb PCI_SIZE
pci_net_dev:   rb PCI_SIZE
pci_in_dev:    rb PCI_SIZE * PCI_IN_MAX
pci_in_count:  rd 1
pci_snd_dev:   rb PCI_SIZE
pci_rng_dev:   rb PCI_SIZE
pci_rtc_dev:   rb PCI_SIZE
pci_pvpanic_dev: rb PCI_SIZE
pci_found_blk: rb 1
pci_found_gpu: rb 1
pci_found_net: rb 1
pci_found_kbd: rb 1
pci_found_ptr: rb 1
pci_found_mt:  rb 1
pci_found_mouse: rb 1
pci_found_snd: rb 1
pci_found_rng: rb 1
pci_found_rtc: rb 1
pci_found_pvpanic: rb 1

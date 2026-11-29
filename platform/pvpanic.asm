; pvpanic.asm - QEMU pvpanic-pci capability and event register.
;
; The device exposes a two-byte MMIO BAR: offset 0 is the event capability
; bitmap (bit 0 panic, bit 1 crash-loaded), offset 1 accepts an event write.
; The PCI record is populated by pci.asm; this module only validates the BAR
; and performs bounded byte accesses.

format ELF64
use64
include 'defs.inc'

extrn pci_pvpanic_dev
extrn pci_found_pvpanic

public pvpanic_init
public pvpanic_capability
public pvpanic_event

PVPANIC_PANICKED     = 1
PVPANIC_CRASH_LOADED = 2

section '.text' executable

pvpanic_init:
    mov byte [pvpanic_cap], 0
    cmp byte [pci_found_pvpanic], 0
    je .absent
    mov rax, [pci_pvpanic_dev + PCI_BAR0]
    test rax, rax
    jz .absent
    mov [pvpanic_bar], rax
    mov al, [rax]
    mov [pvpanic_cap], al
    movzx eax, al
    ret
.absent:
    mov eax, -1
    ret

pvpanic_capability:
    movzx eax, byte [pvpanic_cap]
    ret

; edi = event (1 panic, 2 crash-loaded) -> eax 0 accepted, 1 absent/invalid
pvpanic_event:
    cmp byte [pci_found_pvpanic], 0
    je .bad
    cmp edi, PVPANIC_PANICKED
    je .write
    cmp edi, PVPANIC_CRASH_LOADED
    jne .bad
.write:
    mov rax, [pvpanic_bar]
    test rax, rax
    jz .bad
    mov [rax + 1], dil
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

section '.bss' writeable align 8
pvpanic_bar: rq 1
pvpanic_cap: rb 1

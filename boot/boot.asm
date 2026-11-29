; boot.asm - PVH (Xen hvm_start_info v1) entry and 32-bit -> long mode trampoline.
;
; QEMU -kernel loads this ELF64 image, finds the Xen PHYS32_ENTRY note, and
; enters _start in 32-bit protected mode with EBX = hvm_start_info *.
; The initial page tables identity-map the first 1 GiB with 2 MiB pages so the
; kernel can rebuild its own static identity map from the PVH memory map.

format ELF64
include '../defs.inc'

XENNOTE_PHYS32_ENTRY = 18

extrn kmain
extrn gdt_ptr
public _start

; Xen PVH note: ELF note name "Xen", type 18, descriptor = 32-bit entry point.
section '.note' align 4
    dd 4
    dd 4
    dd XENNOTE_PHYS32_ENTRY
    db 'Xen', 0
    dd _start

section '.bss' writeable align 4096
align 16
stack_bottom: rb 131072
stack_top:
align 4096
pml4_init: rb 4096
pdpt_init: rb 4096
pd_init:   rb PMM_RAM_END / 0x200000 * 8 ; one PD per GiB of 2 MiB pages

section '.text' executable
use32
_start:
    cli
    cld
    mov esp, stack_top
    mov esi, ebx                    ; hvm_start_info physical pointer
    call setup_page_tables
    call enable_paging
    lgdt [gdt_ptr]
    jmp 0x08:long_mode

use64
long_mode:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov fs, ax
    mov gs, ax
    mov rsp, stack_top
    xor ebp, ebp
    mov edi, esi
    call kmain
.hang:
    cli
    hlt
    jmp .hang

use32
setup_page_tables:
    mov eax, pdpt_init
    or eax, 11b
    mov [pml4_init], eax            ; PML4[0] -> PDPT
    xor ecx, ecx
.pdpt:
    mov eax, ecx
    shl eax, 12
    add eax, pd_init
    or eax, 11b
    mov [pdpt_init + ecx*8], eax    ; PDPT[i] -> PD i
    inc ecx
    cmp ecx, PMM_RAM_END / 0x40000000
    jne .pdpt
    xor ecx, ecx
.map:
    mov eax, ecx
    shl eax, 21                     ; ecx * 2 MiB
    or eax, 10000011b               ; present | writable | page size
    mov [pd_init + ecx*8], eax
    mov dword [pd_init + ecx*8 + 4], 0
    inc ecx
    cmp ecx, PMM_RAM_END / 0x200000
    jne .map
    ret

enable_paging:
    mov eax, pml4_init
    mov cr3, eax
    mov eax, cr4
    or eax, 1 shl 5                 ; PAE
    mov cr4, eax
    mov ecx, 0xC0000080             ; IA32_EFER
    rdmsr
    or eax, 1 shl 8                 ; LME
    wrmsr
    mov eax, cr0
    or eax, (1 shl 31) or 1         ; PG | PE
    mov cr0, eax
    ret

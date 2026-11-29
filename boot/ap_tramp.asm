; ap_tramp.asm - 16-bit AP startup trampoline, copied to 0x8000.
;
; The BSP fills the data page at 0x9000 with the GDTR of the unified kernel
; GDT, the shared CR3 and the 64-bit ap_entry address. The AP enters at the
; SIPI vector (8 -> 0x8000).

format binary
org 0x8000
use16
start:
    cli
    cld
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov esp, 0x9F00
    db 0x66                         ; 32-bit GDTR base from real mode
    lgdt [0x9180]
    mov eax, cr0
    or eax, 1
    mov cr0, eax
    jmp 0x18:pm

use32
pm:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov fs, ax
    mov gs, ax
    mov eax, [0x9190]
    mov cr3, eax
    mov eax, cr4
    or eax, 1 shl 5
    mov cr4, eax
    mov ecx, 0xC0000080
    rdmsr
    or eax, (1 shl 8) or (1 shl 11)
    wrmsr
    mov eax, cr0
    or eax, (1 shl 31) or 1
    mov cr0, eax
    jmp 0x08:lm

use64
lm:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov fs, ax
    mov gs, ax
    mov rsp, 0x9F00
    mov rax, [0x9194]
    jmp rax

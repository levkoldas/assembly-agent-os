; vmgenid.asm - VM generation ID discovered through fw_cfg.
;
; Initialize a guest-owned generation slot from fw_cfg, then publish its
; physical address so QEMU updates that slot on restore. The BSP compares
; the live slot against its last observed generation without port I/O.
;
; Change notification: after updating the slot QEMU raises an ACPI event,
; vmgenid_update_guest -> acpi_send_event(ACPI_VMGENID_CHANGE_STATUS),
; which on the ICH9/PIIX4 PM sets GPE0 status bit 5 (status value 32 in
; gpe.sts[0]) and asserts the SCI; QEMU's DSDT handles it in \_GPE._E05
; with Notify(\_SB.VGEN, 0x80) (hw/acpi/vmgenid.c).  vmgenid_init arms that
; GPE once the slot is registered; the SCI handler masks it when it fires
; and vmgenid_event, on the lifecycle owner task, clears and re-arms it.

format ELF64
use64
include 'defs.inc'

extrn fwcfg_find
extrn fwcfg_read
extrn fwcfg_write
extrn fwcfg_sizes

public vmgenid_init
public vmgenid_refresh
public vmgenid_guid
public vmgenid_found
public vmgenid_event

extrn acpi_gpe_enable
extrn acpi_gpe_take

VMGENID_GPE = 5                     ; QEMU: ACPI_VMGENID_CHANGE_STATUS, \_GPE._E05

section '.text' executable

; eax=0 registered, 1 absent or rejected. BSP only.
vmgenid_init:
    mov dword [vmgenid_found], 0
    lea rdi, [vg_name]
    mov esi, vg_name_end - vg_name - 1
    call fwcfg_find
    test eax, eax
    js .absent
    cmp dword [fwcfg_sizes + rax*4], 4096
    jne .absent
    mov edi, eax
    lea rsi, [vm_tmp]
    mov edx, 56
    call fwcfg_read
    cmp eax, 56
    jne .absent
    lea rdi, [vg_addr_name]
    mov esi, vg_addr_end - vg_addr_name - 1
    call fwcfg_find
    test eax, eax
    js .absent
    cmp dword [fwcfg_sizes + rax*4], 8
    jne .absent
    mov edi, eax
    mov rax, [vm_tmp + 40]
    mov rdx, [vm_tmp + 48]
    mov [vm_live], rax
    mov [vm_live + 8], rdx
    mov [vmgenid_guid], rax
    mov [vmgenid_guid + 8], rdx
    lea rax, [vm_live]
    mov rcx, rax
    shr rcx, 32
    jnz .absent
    mov [vm_addr], rax
    lea rsi, [vm_addr]
    mov edx, 8
    call fwcfg_write
    test eax, eax
    jnz .absent
    mov dword [vmgenid_found], 1
    ; Without a GPE0 block (not on q35/i440fx) no change is signalled;
    ; the slot is then read only on other lifecycle wakes.
    mov edi, VMGENID_GPE
    call acpi_gpe_enable
    xor eax, eax
    ret
.absent:
    mov eax, 1
    ret

; Owner task, after an SCI: -> eax 1 when the change GPE fired since the
; last call (cleared and re-armed), else 0.
vmgenid_event:
    mov edi, VMGENID_GPE
    jmp acpi_gpe_take

; eax=1 changed, 0 unchanged, -1 absent
vmgenid_refresh:
    cmp dword [vmgenid_found], 0
    je .absent
    mov rax, [vm_live]
    mov rdx, [vm_live + 8]
    cmp rax, [vmgenid_guid]
    jne .changed
    cmp rdx, [vmgenid_guid + 8]
    je .same
.changed:
    mov [vmgenid_guid], rax
    mov [vmgenid_guid + 8], rdx
    mov eax, 1
    ret
.same:
    xor eax, eax
    ret
.absent:
    mov eax, -1
    ret

section '.rodata'
vg_name: db 'etc/vmgenid_guid', 0
vg_name_end:
vg_addr_name: db 'etc/vmgenid_addr', 0
vg_addr_end:

section '.bss' writeable align 16
vm_tmp: rb 56
vm_addr: rq 1
vmgenid_found: rd 1
align 16
vmgenid_guid: rb 16
vm_live: rb 16

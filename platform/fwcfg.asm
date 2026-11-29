; fwcfg.asm - QEMU firmware configuration (fw_cfg) directory reader.
;
; QEMU exposes the fw_cfg selector at I/O port 0x510 and the data port at
; 0x511.  The signature item (selector 0) is the four bytes "QEMU" and the
; file directory item (selector 0x19) is a count followed by fixed 64-byte
; entries {u32 size, u16 selector, u16 reserved, char name[56]}.  Reads from
; the data port advance the selected item, so the directory is consumed once
; in order.  This module retains a bounded snapshot in static storage.

format ELF64
use64
include 'defs.inc'

public fwcfg_init
public fwcfg_count
public fwcfg_names
public fwcfg_sizes
public fwcfg_selectors
public fwcfg_find
public fwcfg_read
public fwcfg_write

FW_SELECTOR = 0x510
FW_DATA     = 0x511
FW_SIG      = 0x0000
FW_DMA      = 0x514
FW_ID       = 0x0001
FW_ID_DMA   = 1 shl 1
FW_DMA_SELECT_WRITE = (1 shl 3) or (1 shl 4)
FW_DIR      = 0x0019
FW_MAX      = 64
FW_NAME     = 56
FW_ENTRY    = 64

section '.text' executable

; Select an item in AX.
fwcfg_select:
    mov dx, FW_SELECTOR
    out dx, ax
    ret

; Read one byte from the data port into AL.
fwcfg_read8:
    mov dx, FW_DATA
    in al, dx
    ret

; Read a little-endian dword into EAX.
fwcfg_read32:
    call fwcfg_read8
    movzx eax, al
    mov r8d, eax
    call fwcfg_read8
    movzx eax, al
    shl eax, 8
    or r8d, eax
    call fwcfg_read8
    movzx eax, al
    shl eax, 16
    or r8d, eax
    call fwcfg_read8
    movzx eax, al
    shl eax, 24
    or eax, r8d
    ret

; Read a big-endian dword (fw_cfg directory fields) into EAX.
fwcfg_read32be:
    call fwcfg_read8
    movzx r8d, al
    shl r8d, 24
    call fwcfg_read8
    movzx eax, al
    shl eax, 16
    or r8d, eax
    call fwcfg_read8
    movzx eax, al
    shl eax, 8
    or r8d, eax
    call fwcfg_read8
    movzx eax, al
    or eax, r8d
    ret

fwcfg_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov dword [fwcfg_count], 0
    xor eax, eax
    call fwcfg_select
    call fwcfg_read8
    cmp al, 'Q'
    jne .absent
    call fwcfg_read8
    cmp al, 'E'
    jne .absent
    call fwcfg_read8
    cmp al, 'M'
    jne .absent
    call fwcfg_read8
    cmp al, 'U'
    jne .absent
    mov ax, FW_ID
    call fwcfg_select
    call fwcfg_read32
    and eax, FW_ID_DMA
    mov [fwcfg_dma_enabled], eax
    mov ax, FW_DIR
    call fwcfg_select
    call fwcfg_read32be
    cmp eax, FW_MAX
    jbe .count_ok
    mov eax, FW_MAX
.count_ok:
    mov r12d, eax
    xor r13d, r13d
.entry:
    cmp r13d, r12d
    jae .done
    call fwcfg_read32be
    mov r14, r13
    imul r14, 4
    mov [fwcfg_sizes + r14], eax
    call fwcfg_read8
    movzx r8d, al
    shl r8d, 8
    call fwcfg_read8
    movzx eax, al
    or eax, r8d
    mov [fwcfg_selectors + r13*2], ax
    call fwcfg_read8
    call fwcfg_read8
    mov r15, r13
    imul r15, FW_NAME
    xor ecx, ecx
.name:
    cmp ecx, FW_NAME
    jae .entry_done
    call fwcfg_read8
    mov [fwcfg_names + r15 + rcx], al
    inc ecx
    jmp .name
.entry_done:
    mov byte [fwcfg_names + r15 + FW_NAME - 1], 0
    inc r13d
    jmp .entry
.done:
    mov [fwcfg_count], r12d
    mov eax, r12d
    jmp .out
.absent:
    mov eax, -1
    jmp .out
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = name, esi = length -> eax = file index or -1
fwcfg_find:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    xor ebx, ebx
.loop:
    cmp ebx, [fwcfg_count]
    jae .missing
    mov eax, ebx
    imul eax, FW_NAME
    lea rdi, [fwcfg_names + rax]
    mov rsi, r12
    xor ecx, ecx
.compare:
    cmp ecx, r13d
    jae .check_end
    mov al, [rdi + rcx]
    cmp al, [rsi + rcx]
    jne .next
    inc ecx
    jmp .compare
.check_end:
    cmp byte [rdi + r13], 0
    jne .next
    mov eax, ebx
    jmp .out
.next:
    inc ebx
    jmp .loop
.missing:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; edi = file index, rsi = destination, edx = capacity -> eax = bytes read
fwcfg_read:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov r12, rsi
    mov r13d, edx
    cmp ebx, [fwcfg_count]
    jae .bad
    mov eax, [fwcfg_sizes + rbx*4]
    cmp eax, r13d
    jbe .size_ok
    mov eax, r13d
.size_ok:
    mov r14d, eax
    movzx eax, word [fwcfg_selectors + rbx*2]
    call fwcfg_select
    xor r15d, r15d
.copy:
    cmp r15d, r14d
    jae .done
    call fwcfg_read8
    mov [r12 + r15], al
    inc r15d
    jmp .copy
.done:
    mov eax, r14d
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; BSP only. edi = file index, rsi = identity-mapped source, edx = bytes.
; The selected QEMU device completes writes synchronously on the port access.
; Returns 0 on success, -1 on rejection.
fwcfg_write:
    cmp dword [fwcfg_dma_enabled], 0
    je .reject
    cmp edi, [fwcfg_count]
    jae .reject
    cmp edx, [fwcfg_sizes + rdi*4]
    ja .reject
    movzx eax, word [fwcfg_selectors + rdi*2]
    shl eax, 16
    or eax, FW_DMA_SELECT_WRITE
    bswap eax
    mov [fwcfg_dma_req], eax
    mov eax, edx
    bswap eax
    mov [fwcfg_dma_req + 4], eax
    bswap rsi
    mov [fwcfg_dma_req + 8], rsi
    lea rcx, [fwcfg_dma_req]
    mov rax, rcx
    shr rax, 32
    bswap eax
    mov dx, FW_DMA
    out dx, eax
    mov eax, ecx
    bswap eax
    add dx, 4
    out dx, eax
    cmp dword [fwcfg_dma_req], 0
    jne .reject
    xor eax, eax
    ret
.reject:
    mov eax, -1
    ret

section '.bss' writeable align 16
fwcfg_count: rd 1
fwcfg_dma_enabled: rd 1
align 16
fwcfg_dma_req: rb 16
align 16
fwcfg_names: rb FW_MAX * FW_NAME
align 16
fwcfg_sizes: rd FW_MAX
align 16
fwcfg_selectors: rw FW_MAX

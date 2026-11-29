; PVH memory-map record normalization. The loader pointer stays at the boot boundary.
format ELF64
use64
include 'defs.inc'

extrn stable_merge_sort_u64
public boot_ram_ranges

section '.text' executable
; rdi = PVH records, esi = record count, rdx = exclusive ceiling (<= 4 GiB)
; rcx = work/result, r8 = sort scratch, each 16 * count bytes, nonoverlapping.
; Returns eax = count of sorted [start,end) pairs in work, or -1 on malformed
; endpoints. Only complete 4 KiB frames are returned. Non-RAM overrides RAM.
boot_ram_ranges:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rcx
    mov rbp, r8
    xor r12d, r12d
    mov esi, esi
    test rsi, rsi
    jz .empty
.record:
    mov rax, [rdi]
    mov r9, [rdi + 8]
    test r9, r9
    jz .next_record
    add r9, rax
    jc .invalid
    cmp rax, rdx
    jae .next_record
    cmp r9, rdx
    cmova r9, rdx
    xor r10d, r10d
    cmp dword [rdi + 16], MEM_RAM
    sete r10b
    xor r10d, 1
    shl r10d, 1
    lea rax, [rax*4 + r10]
    lea r9, [r9*4 + r10 + 1]
    mov [rbx + r12*8], rax
    mov [rbx + r12*8 + 8], r9
    add r12, 2
.next_record:
    add rdi, 24
    dec rsi
    jnz .record
    test r12, r12
    jz .empty
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rbp
    call stable_merge_sort_u64
    test eax, eax
    jnz .invalid

    xor r13d, r13d                   ; read endpoint index
    xor r14d, r14d                   ; output qword index
    xor r8d, r8d                     ; active RAM intervals
    xor r9d, r9d                     ; active exclusions
    mov r15, -1                     ; open usable start, or unset
.group:
    mov r10, [rbx + r13*8]
    and r10, -4
.delta:
    mov rax, [rbx + r13*8]
    mov ecx, eax
    and ecx, 3
    mov edx, ecx
    and edx, 1
    lea edx, [rdx + rdx - 1]
    neg edx
    test ecx, 2
    jnz .excluded
    add r8d, edx
    jmp .advance
.excluded:
    add r9d, edx
.advance:
    inc r13
    cmp r13, r12
    je .transition
    mov rax, [rbx + r13*8]
    and rax, -4
    cmp rax, r10
    je .delta
.transition:
    shr r10, 2
    test r8d, r8d
    jz .unusable
    test r9d, r9d
    jnz .unusable
    cmp r15, -1
    cmove r15, r10
    jmp .continue
.unusable:
    cmp r15, -1
    je .continue
    add r15, 4095
    and r15, -4096
    and r10, -4096
    cmp r15, r10
    jae .close
    mov [rbx + r14*8], r15
    mov [rbx + r14*8 + 8], r10
    add r14, 2
.close:
    mov r15, -1
.continue:
    cmp r13, r12
    jb .group
    mov rax, r14
    shr rax, 1
    jmp .return
.empty:
    xor eax, eax
    jmp .return
.invalid:
    mov eax, -1
.return:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

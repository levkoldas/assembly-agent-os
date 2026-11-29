; scan_u64.asm - inclusive prefix sums and stable predicate compaction.
;
; Arithmetic is wrapping u64: the contract is the exact two's-complement
; sequence, not an overflow trap. Block scans expose the per-block totals so
; a caller can compute them independently and then run the offset pass.

format ELF64
use64

include 'scan_u64.inc'

public prefix_sum_u64
public scan_blocks_u64
public compact_u64

section '.text' executable

prefix_sum_u64:
    test rdx, rdx
    jz .zero
    xor r8, r8
    xor ecx, ecx
.loop:
    add r8, [rdi + rcx*8]
    mov [rsi + rcx*8], r8
    inc rcx
    cmp rcx, rdx
    jb .loop
    mov rax, r8
    ret
.zero:
    xor eax, eax
    ret

; scan_blocks_u64(rdi=in, rsi=out, rdx=count, rcx=block, r8=totals)
scan_blocks_u64:
    test rdx, rdx
    jz .zero
    test rcx, rcx
    jz .bad
    cmp rcx, SCAN_MAX_BLOCK
    ja .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    ; First pass: local block sums.
    xor r9, r9                      ; block index
    xor r10, r10                    ; input index
.block_sum:
    cmp r10, rdx
    jae .offset_start
    mov r11, rcx
    mov rax, rdx
    sub rax, r10
    cmp rax, r11
    jae .block_len
    mov r11, rax
.block_len:
    xor eax, eax
    xor r12, r12
.sum_loop:
    cmp r12, r11
    jae .sum_done
    add rax, [rdi + r10*8]
    inc r10
    inc r12
    jmp .sum_loop
.sum_done:
    mov [r8 + r9*8], rax
    inc r9
    jmp .block_sum

.offset_start:
    mov r13, r9                     ; block count
    xor r9, r9
.offset_loop:
    cmp r9, r13
    jae .done
    mov r15, r9
    imul r15, rcx                   ; block start index
    mov r11, rcx
    mov rax, rdx
    sub rax, r15
    cmp rax, r11
    jae .len_ok
    mov r11, rax
.len_ok:
    mov r14, [r8 + r9*8]            ; local sum
    xor ebx, ebx
    test r9, r9
    jz .base_ready
    mov rbx, [r8 + r9*8 - 8]        ; previous inclusive total
.base_ready:
    add r14, rbx
    mov [r8 + r9*8], r14            ; totals now inclusive
    xor r12, r12
.emit:
    cmp r12, r11
    jae .next_block
    add rbx, [rdi + r15*8]
    mov [rsi + r15*8], rbx
    inc r15
    inc r12
    jmp .emit
.next_block:
    inc r9
    jmp .offset_loop
.done:
    mov rax, r13
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.zero:
    xor eax, eax
    ret
.bad:
    mov rax, -1
    ret

; compact_u64(rdi=flags bytes, rsi=in, rdx=out, rcx=count) -> rax selected.
compact_u64:
    xor eax, eax
    xor r8, r8
.loop:
    cmp r8, rcx
    jae .done
    cmp byte [rdi + r8], 0
    je .next
    mov r9, [rsi + r8*8]
    mov [rdx + rax*8], r9
    inc rax
.next:
    inc r8
    jmp .loop
.done:
    ret

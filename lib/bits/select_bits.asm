; select_bits.asm - rank-directory select of the k-th set bit.
;
; Pure library: no writable module state.

format ELF64
use64

include 'select_bits.inc'
include 'rank_bits.inc'
extrn rank_bits

public select_bits

section '.text' executable

; select_bits: rdi words, rsi nbits, rdx dir, rcx k -> rax index or -1
select_bits:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    test r12, r12
    jz .none
    test rbx, rbx
    jz .none
    test r13, r13
    jz .none
    ; total population
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r12
    call rank_bits
    cmp rax, -1
    je .none
    mov r15, rax
    cmp r14, r15
    jae .none
    ; blocks64 and binary search for the last block base <= k
    mov rbp, r12
    add rbp, 4095
    shr rbp, 12
    xor eax, eax                     ; lo
    mov rcx, rbp
    dec rcx                          ; hi
.block_search:
    cmp rax, rcx
    jae .block_found
    lea rdx, [rax + rcx + 1]
    shr rdx, 1                       ; mid
    mov rsi, [r13 + rdx*8]
    cmp rsi, r14
    ja .block_lower
    mov rax, rdx
    jmp .block_search
.block_lower:
    lea rcx, [rdx - 1]
    jmp .block_search
.block_found:
    mov r8, rax                      ; block index
    mov r9, [r13 + r8*8]             ; block base
    sub r14, r9                      ; local rank within block
    ; block_total
    lea rax, [r8 + 1]
    cmp rax, rbp
    jae .last_block_total
    mov rax, [r13 + rax*8]
    jmp .have_block_total
.last_block_total:
    mov rax, r15
.have_block_total:
    sub rax, r9
    mov r10, rax                     ; block_total
    ; max_sub = (min(4096, nbits - block*4096) - 1) >> 9
    mov rax, r12
    mov rdx, r8
    shl rdx, 12
    sub rax, rdx
    cmp rax, 4096
    jbe .block_bits_ready
    mov eax, 4096
.block_bits_ready:
    dec rax
    shr rax, 9
    mov r11, rax                     ; max_sub
    ; within base = dir + blocks64*8
    mov rax, rbp
    shl rax, 3
    add r13, rax
    ; sub-block base index = block*8
    mov rax, r8
    shl rax, 3
    mov rdx, rax                     ; sub index
    xor ecx, ecx                     ; sub
.sub_search:
    cmp rcx, r11
    ja .none                         ; should not happen for valid k
    lea rax, [rdx + rcx]
    movzx esi, word [r13 + rax*2]    ; cur
    lea rax, [rcx + 1]
    cmp rax, r11
    ja .use_block_total
    mov rax, rdx
    add rax, rcx
    inc rax
    movzx eax, word [r13 + rax*2]    ; next
    jmp .have_next
.use_block_total:
    mov rax, r10
.have_next:
    sub rax, rsi                     ; sub count
    cmp r14, rax
    jb .sub_found
    sub r14, rax
    inc rcx
    jmp .sub_search
.sub_found:
    ; word range: block*64 + sub*8, up to eight words
    mov rax, r8
    shl rax, 6
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx                     ; first word index
    mov r9, rax
    add r9, 8                        ; exclusive limit
    mov rdx, r12
    add rdx, 63
    shr rdx, 6                       ; end words
    cmp r9, rdx
    jbe .words_ready
    mov r9, rdx
.words_ready:
    ; last partial-word mask
    mov r10, r12
    and r10d, 63
    xor r11d, r11d
    test r10, r10
    jz .word_loop
    mov r11, 1
    mov ecx, r10d
    shl r11, cl
    dec r11
.word_loop:
    cmp rax, r9
    jae .none
    mov rdx, [rbx + rax*8]
    ; mask the final universe word
    mov rcx, r12
    shr rcx, 6
    cmp rax, rcx
    jne .no_tail_mask
    test r10, r10
    jz .no_tail_mask
    and rdx, r11
.no_tail_mask:
    mov rcx, rdx
    popcnt rcx, rcx
    cmp r14, rcx
    jb .word_found
    sub r14, rcx
    inc rax
    jmp .word_loop
.word_found:
    ; clear local complete set bits, then locate the next one
    test r14, r14
    jz .bit_ready
.clear_bits:
    lea rcx, [rdx - 1]
    and rdx, rcx
    dec r14
    jnz .clear_bits
.bit_ready:
    bsf rdx, rdx
    shl rax, 6
    add rax, rdx
    jmp .ret
.none:
    mov rax, -1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

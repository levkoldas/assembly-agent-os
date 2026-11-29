; rank_bits.asm - immutable rank directory over caller-owned u64 words.
;
; Pure library: no writable module state.

format ELF64
use64

include 'rank_bits.inc'

public rank_bits_bytes
public rank_bits_build
public rank_bits

section '.text' executable

; rank_bits_bytes: rdi nbits -> rax bytes or -1
rank_bits_bytes:
    mov rax, rdi
    add rax, 4095
    jc .bad
    shr rax, 12                      ; blocks64
    mov rcx, rax
    shl rax, 3
    jc .bad
    lea rax, [rax + rcx*8]
    lea rax, [rax + rcx*8]
    ret
.bad:
    mov rax, -1
    ret

; rank_bits_build: rdi words, rsi nbits, rdx dir, rcx dir_cap -> eax
rank_bits_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    ; compute directory bytes
    mov rax, r13
    add rax, 4095
    jc .einval
    shr rax, 12
    mov r14, rax                     ; blocks64
    mov r15, rax
    shl r15, 3
    mov rax, r14
    shl rax, 4
    add r15, rax                     ; blocks64 * 24
    jc .einval
    cmp r15, rcx
    ja .overflow
    test r14, r14
    jz .done
    test rbx, rbx
    jz .einval
    test r12, r12
    jz .einval
    ; end word count and mask for the final partial word
    mov rbp, r13
    add rbp, 63
    shr rbp, 6
    mov rdi, r13
    and edi, 63
    jz .mask_zero
    mov rax, 1
    mov ecx, edi
    shl rax, cl
    dec rax
    mov rdi, rax
    jmp .mask_ready
.mask_zero:
    xor edi, edi
.mask_ready:
    ; r15 = dir16 base
    lea r15, [r12 + r14*8]
    xor r8d, r8d                     ; running absolute rank
    xor r9d, r9d                     ; block index
.block:
    cmp r9, r14
    jae .done
    mov [r12 + r9*8], r8
    xor r10d, r10d                   ; within-block rank
    xor r11d, r11d                   ; sub-block index 0..7
.sub:
    cmp r11d, 8
    jae .next_block
    mov rax, r9
    shl rax, 3
    add rax, r11
    mov [r15 + rax*2], r10w
    ; count the words of this sub-block that are below nbits
    mov rsi, r9
    shl rsi, 6
    mov rdx, r11
    shl rdx, 3
    add rsi, rdx                     ; first word
    cmp rsi, rbp
    jae .next_block
    lea rdx, [rsi + 8]
    cmp rdx, rbp
    jbe .count_words
    mov rdx, rbp
.count_words:
    mov rax, rbp
    dec rax                          ; last word index
.word:
    cmp rsi, rdx
    jae .sub_done
    mov rcx, [rbx + rsi*8]
    cmp rsi, rax
    jne .no_mask
    test rdi, rdi
    jz .no_mask
    and rcx, rdi
.no_mask:
    popcnt rcx, rcx
    add r10, rcx
    inc rsi
    jmp .word
.sub_done:
    inc r11d
    jmp .sub
.next_block:
    add r8, r10
    inc r9
    jmp .block
.done:
    xor eax, eax
    jmp .ret
.einval:
    mov eax, 2
    jmp .ret
.overflow:
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rank_bits: rdi words, rsi nbits, rdx dir, rcx pos -> rax rank or -1
rank_bits:
    push rbx
    push rbp
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov rbp, rcx
    cmp rbp, r13
    ja .bad
    test r13, r13
    jz .zero
    test r12, r12
    jz .bad
    test rbx, rbx
    jz .bad
    ; At pos == nbits with nbits a 4096-bit multiple, use the last block's
    ; directory entry; the word loop still ends at pos.
    mov rax, rbp
    cmp rbp, r13
    jne .pos_ready
    test rbp, 4095
    jnz .pos_ready
    dec rax
.pos_ready:
    mov r8, rax
    shr r8, 12                       ; block64 for directory lookup
    mov r9, [r12 + r8*8]             ; absolute base
    mov rcx, rax
    and ecx, 4095
    shr rcx, 9                       ; sub-block
    ; within[] starts after the u64 array
    mov rax, r13
    add rax, 4095
    shr rax, 12
    mov r11, rax
    shl r11, 3
    add r12, r11                     ; r12 = within base
    mov rdx, r8
    shl rdx, 3
    add rdx, rcx
    movzx eax, word [r12 + rdx*2]
    add r9, rax
    ; start word of the sub-block
    mov rax, r8
    shl rax, 6
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx                     ; start word index
    mov rdx, rbp
    shr rdx, 6                       ; end word index (exclusive of partial)
    mov rcx, rax
.wordloop:
    cmp rcx, rdx
    jae .partial
    mov r11, [rbx + rcx*8]
    popcnt r11, r11
    add r9, r11
    inc rcx
    jmp .wordloop
.partial:
    mov ecx, ebp
    and ecx, 63
    jz .done
    mov r11, [rbx + rdx*8]
    mov rax, 1
    shl rax, cl
    dec rax
    and r11, rax
    popcnt r11, r11
    add r9, r11
.done:
    mov rax, r9
    jmp .ret
.zero:
    xor eax, eax
    jmp .ret
.bad:
    mov rax, -1
.ret:
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

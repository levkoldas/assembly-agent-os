; lz4.asm - native LZ4 block format codec.
;
; Formally specified by the LZ4 block format description [R93].  The decoder
; validates every length, input bound and offset before touching output; the
; encoder emits one valid block with a greedy 4-byte hash parse.  Both
; routines are pure: no allocation, no global state, no upward imports.

format ELF64
use64

include 'lz4.inc'

public lz4_decompress
public lz4_compress

section '.text' executable

; lz4_decompress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap)
lz4_decompress:
    test rdx, rdx
    jz .badarg
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdx              ; dst base
    mov r8, rdi               ; ip
    lea r9, [rdi + rsi]       ; iend
    mov r10, rdx              ; op
    lea r11, [rdx + rcx]      ; oend
.loop:
    cmp r8, r9
    jae .done
    movzx eax, byte [r8]
    inc r8
    mov ebx, eax              ; token
    shr eax, 4                ; literal length
    cmp eax, 15
    jne .lit_len
.lit_ext:
    cmp r8, r9
    jae .err_src
    movzx edx, byte [r8]
    inc r8
    add rax, rdx
    cmp edx, 255
    je .lit_ext
.lit_len:
    mov rdx, r9
    sub rdx, r8
    cmp rax, rdx
    ja .err_src
    mov rdx, r11
    sub rdx, r10
    cmp rax, rdx
    ja .err_dst
    mov rcx, rax
    mov rsi, r8
    mov rdi, r10
    rep movsb
    mov r8, rsi
    mov r10, rdi
    cmp r8, r9
    jae .done
    lea rdx, [r8 + 2]
    cmp rdx, r9
    ja .err_malformed
    movzx eax, word [r8]
    add r8, 2
    test eax, eax
    jz .err_malformed
    mov rdx, r10
    sub rdx, r12
    cmp rax, rdx
    ja .err_malformed
    mov r14d, eax             ; offset
    mov edx, ebx
    and edx, 15
    cmp edx, 15
    jne .mlen
.mlen_ext:
    cmp r8, r9
    jae .err_src
    movzx eax, byte [r8]
    inc r8
    add rdx, rax
    cmp eax, 255
    je .mlen_ext
.mlen:
    add rdx, 4
    mov rcx, r11
    sub rcx, r10
    cmp rdx, rcx
    ja .err_dst
    mov rsi, r10
    sub rsi, r14
    mov rcx, rdx
.copy:
    mov al, [rsi]
    mov [r10], al
    inc rsi
    inc r10
    dec rcx
    jnz .copy
    jmp .loop
.done:
    mov rax, r10
    sub rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.err_malformed:
    mov rax, LZ4_ERR_MALFORMED
    jmp .out
.err_dst:
    mov rax, LZ4_ERR_DST
    jmp .out
.err_src:
    mov rax, LZ4_ERR_SRC
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.badarg:
    mov rax, LZ4_ERR_MALFORMED
    ret

; lz4_compress(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap, r8=table, r9d=bits)
lz4_compress:
    test rdx, rdx
    jz .badarg
    test rcx, rcx
    jz .err_small_direct
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi              ; src
    mov r13, rsi              ; length
    mov r14, rdx              ; dst base
    lea rbx, [rdx + rcx]      ; dst end
    mov r10, rdx              ; out
    mov rbp, r8               ; hash table
    mov r15d, r9d             ; hash bits
    xor r8d, r8d              ; anchor
    xor r9d, r9d              ; position
    test r13, r13
    jz .last_literals
    test r12, r12
    jz .bad
    test rbp, rbp
    jz .bad
    test r15d, r15d
    jz .bad
    cmp r15d, 24
    ja .bad
    cmp r13, 13
    jb .last_literals
.search:
    mov rax, r13
    sub rax, 12
    cmp r9, rax
    jae .last_literals
    mov eax, [r12 + r9]
    imul eax, 2654435761
    mov ecx, 32
    sub ecx, r15d
    shr eax, cl
    mov edx, [rbp + rax*4]
    mov ecx, r9d
    inc ecx
    mov [rbp + rax*4], ecx
    test edx, edx
    jz .advance
    dec edx                   ; candidate position
    mov r11, r9
    sub r11, rdx              ; offset
    test r11, r11
    jz .advance
    cmp r11, 65535
    ja .advance
    mov eax, [r12 + rdx]
    cmp eax, [r12 + r9]
    jne .advance
    mov edi, 4
    mov rsi, r13
    sub rsi, 5
.extend:
    lea rax, [r9 + rdi]
    cmp rax, rsi
    jae .ext_done
    lea rax, [rdx + rdi]
    mov al, [r12 + rax]
    lea rcx, [r9 + rdi]
    cmp al, [r12 + rcx]
    jne .ext_done
    inc rdi
    jmp .extend
.ext_done:
    mov rcx, r9
    sub rcx, r8               ; literal length
    mov eax, ecx
    cmp eax, 15
    jb .tok_l
    mov eax, 15
.tok_l:
    shl eax, 4
    mov rdx, rdi
    sub rdx, 4
    cmp edx, 15
    jb .tok_m
    mov edx, 15
.tok_m:
    or eax, edx
    cmp r10, rbx
    jae .err_small
    mov [r10], al
    inc r10
    cmp rcx, 15
    jb .lit_noext
    mov rax, rcx
    sub rax, 15
.lit_ext:
    cmp rax, 255
    jb .lit_tail
    cmp r10, rbx
    jae .err_small
    mov byte [r10], 255
    inc r10
    sub rax, 255
    jmp .lit_ext
.lit_tail:
    cmp r10, rbx
    jae .err_small
    mov [r10], al
    inc r10
.lit_noext:
    mov rax, rbx
    sub rax, r10
    cmp rcx, rax
    ja .err_small
    xor edx, edx
.lit_copy:
    cmp rdx, rcx
    jae .lit_copied
    lea rax, [r8 + rdx]
    mov al, [r12 + rax]
    mov [r10 + rdx], al
    inc rdx
    jmp .lit_copy
.lit_copied:
    add r10, rcx
    mov rax, rbx
    sub rax, r10
    cmp rax, 2
    jb .err_small
    mov [r10], r11w
    add r10, 2
    mov rdx, rdi
    sub rdx, 4
    cmp rdx, 15
    jb .match_done
    sub rdx, 15
.ml_ext:
    cmp rdx, 255
    jb .ml_tail
    cmp r10, rbx
    jae .err_small
    mov byte [r10], 255
    inc r10
    sub rdx, 255
    jmp .ml_ext
.ml_tail:
    cmp r10, rbx
    jae .err_small
    mov [r10], dl
    inc r10
.match_done:
    add r9, rdi
    mov r8, r9
    jmp .search
.advance:
    inc r9
    jmp .search
.last_literals:
    mov rcx, r13
    sub rcx, r8
    mov eax, ecx
    cmp eax, 15
    jb .last_tok
    mov eax, 15
.last_tok:
    shl eax, 4
    cmp r10, rbx
    jae .err_small
    mov [r10], al
    inc r10
    cmp rcx, 15
    jb .last_noext
    mov rax, rcx
    sub rax, 15
.last_ext:
    cmp rax, 255
    jb .last_tail
    cmp r10, rbx
    jae .err_small
    mov byte [r10], 255
    inc r10
    sub rax, 255
    jmp .last_ext
.last_tail:
    cmp r10, rbx
    jae .err_small
    mov [r10], al
    inc r10
.last_noext:
    mov rax, rbx
    sub rax, r10
    cmp rcx, rax
    ja .err_small
    xor edx, edx
.last_copy:
    cmp rdx, rcx
    jae .last_done
    lea rax, [r8 + rdx]
    mov al, [r12 + rax]
    mov [r10 + rdx], al
    inc rdx
    jmp .last_copy
.last_done:
    add r10, rcx
    mov rax, r10
    sub rax, r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.err_small:
    mov rax, LZ4_ERR_DST
    jmp .out
.bad:
    mov rax, LZ4_ERR_MALFORMED
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.err_small_direct:
    mov rax, LZ4_ERR_DST
    ret
.badarg:
    mov rax, LZ4_ERR_MALFORMED
    ret

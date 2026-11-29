include 'roaring_u32.inc'

format ELF64

section '.text' executable

public roaring_select_u32

; roaring_select_u32(rdi=context, rsi=rank) -> rax value, or -1 if out of range
roaring_select_u32:
 test rdi, rdi
 jz .bad
 cmp dword [rdi + RB_VALID], 1
 jne .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov rbp, rsi
 mov r12, [rbx + RB_N]
 mov r13, [rbx + RB_KEYS]
 mov r14, [rbx + RB_CONT]
 xor r15d, r15d
.loop:
 cmp r15, r12
 jae .bad_pop
 mov r11d, [r13 + r15*4]
 shl r11d, 16
 imul rdi, r15, RBT_SIZE
 add rdi, r14
 mov ecx, [rdi + RBT_CARD]
 cmp rbp, rcx
 jb .found
 sub rbp, rcx
 inc r15
 jmp .loop
.found:
 mov eax, [rdi + RBT_TYPE]
 cmp eax, RT_BITMAP
 je .bitmap
 cmp eax, RT_RUN
 je .run
 mov rdx, [rdi + RBT_PTR]
 movzx eax, word [rdx + rbp*2]
 or eax, r11d
 jmp .out

.bitmap:
 mov rdi, [rdi + RBT_PTR]
 xor ecx, ecx
.word:
 mov rdx, [rdi + rcx*8]
.bit:
 test rdx, rdx
 jz .next_word
 bsf r8, rdx
 test rbp, rbp
 jz .bit_found
 dec rbp
 lea r9, [rdx - 1]
 and rdx, r9
 jmp .bit
.next_word:
 inc ecx
 jmp .word
.bit_found:
 mov eax, ecx
 shl eax, 6
 add eax, r8d
 or eax, r11d
 jmp .out

.run:
 mov rdi, [rdi + RBT_PTR]
 xor ecx, ecx
.pair:
 mov edx, [rdi + rcx*8]
 mov r9d, [rdi + rcx*8 + 4]
 lea r10d, [r9 + 1]
 cmp rbp, r10
 jb .pair_found
 sub rbp, r10
 inc ecx
 jmp .pair
.pair_found:
 mov eax, edx
 add eax, ebp
 or eax, r11d
 jmp .out
.bad_pop:
 mov rax, -1
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov rax, -1
 ret

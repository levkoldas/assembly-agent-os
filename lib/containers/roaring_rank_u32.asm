include 'roaring_u32.inc'

format ELF64

section '.text' executable

public roaring_rank_u32

; roaring_rank_u32(rdi=context, esi=key) -> rax number of values <= key
; Returns -1 for a null or unbuilt context.
roaring_rank_u32:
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
 mov r8d, esi
 shr r8d, 16
 mov ebp, esi
 and ebp, 0xFFFF
 mov r12, [rbx + RB_N]
 mov r13, [rbx + RB_KEYS]
 mov r14, [rbx + RB_CONT]
 xor r15d, r15d
 xor r9d, r9d
.loop:
 cmp r15, r12
 jae .done
 mov r10d, [r13 + r15*4]
 imul rdi, r15, RBT_SIZE
 add rdi, r14
 mov ecx, [rdi + RBT_CARD]
 cmp r10d, r8d
 ja .greater
 jb .whole
 jmp .partial
.whole:
 add r9, rcx
 inc r15
 jmp .loop
.greater:
 jmp .done

.partial:
 mov eax, [rdi + RBT_TYPE]
 cmp eax, RT_BITMAP
 je .bitmap
 cmp eax, RT_RUN
 je .run

 ; Array upper bound.
 mov rsi, [rdi + RBT_PTR]
 mov ecx, [rdi + RBT_COUNT]
 xor eax, eax
.array:
 cmp rax, rcx
 jae .array_add
 mov rdx, rax
 add rdx, rcx
 shr rdx, 1
 movzx r11d, word [rsi + rdx*2]
 cmp r11d, ebp
 jbe .array_right
 mov rcx, rdx
 jmp .array
.array_right:
 lea rax, [rdx + 1]
 jmp .array
.array_add:
 add r9, rax
 jmp .done

.bitmap:
 mov rsi, [rdi + RBT_PTR]
 mov r8d, ebp
 shr r8d, 6
 mov ecx, ebp
 and ecx, 63
 xor edx, edx
.bitmap_words:
 cmp edx, r8d
 jae .bitmap_current
 mov r11, [rsi + rdx*8]
.bitmap_pop:
 test r11, r11
 jz .bitmap_next
 inc r9
 lea rax, [r11 - 1]
 and r11, rax
 jmp .bitmap_pop
.bitmap_next:
 inc edx
 jmp .bitmap_words
.bitmap_current:
 mov r11, [rsi + r8*8]
 cmp ecx, 63
 je .bitmap_mask_ready
 mov rax, 1
 inc ecx
 shl rax, cl
 dec rax
 and r11, rax
.bitmap_mask_ready:
.bitmap_pop2:
 test r11, r11
 jz .done
 inc r9
 lea rax, [r11 - 1]
 and r11, rax
 jmp .bitmap_pop2

.run:
 mov rsi, [rdi + RBT_PTR]
 mov ecx, [rdi + RBT_COUNT]
 xor edx, edx
.run_pair:
 cmp edx, ecx
 jae .done
 mov r8d, [rsi + rdx*8]
 mov r11d, [rsi + rdx*8 + 4]
 add r11d, r8d
 cmp r8d, ebp
 ja .done
 cmp r11d, ebp
 ja .run_partial
 mov eax, r11d
 sub eax, r8d
 inc eax
 add r9, rax
 inc edx
 jmp .run_pair
.run_partial:
 mov eax, ebp
 sub eax, r8d
 inc eax
 add r9, rax
 jmp .done

.done:
 mov rax, r9
 jmp .out
.bad:
 mov rax, -1
 jmp .ret
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
.ret:
 ret

include 'roaring_u32.inc'

format ELF64

extrn heapsort_u32

section '.text' executable

public roaring_build_u32
public roaring_contains_u32
public roaring_cardinality_u32
public roaring_to_values_u32
public roaring_union_u32
public roaring_intersection_u32
public roaring_difference_u32

; roaring_build_u32(rdi=context, rsi=values, rdx=count) -> eax 0/1
; The value array is sorted in place. All output pools belong to the caller.
roaring_build_u32:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 88
 mov rbx, rdi
 mov dword [rbx + RB_VALID], 0
 mov r12, rsi
 mov r13, rdx
 mov r14, [rbx + RB_KEYS]
 mov r15, [rbx + RB_CONT]
 mov rbp, [rbx + RB_LOWS]
 mov rax, [rbx + RB_CAP]
 test rax, rax
 jz .bad_pop
 mov [rsp + 0], rax
 mov rax, [rbx + RB_BITS]
 mov [rsp + 8], rax
 mov rax, [rbx + RB_RUNS]
 mov [rsp + 16], rax
 mov qword [rsp + 24], 0
 mov qword [rsp + 64], 0
 mov qword [rsp + 32], 0
 test r13, r13
 jz .empty
 test r12, r12
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop

 mov rdi, r12
 mov rsi, r13
 call heapsort_u32

 xor r8d, r8d
.outer:
 cmp r8, r13
 jae .outer_done
 mov eax, [r12 + r8*4]
 mov edx, eax
 shr edx, 16
 mov [rsp + 72], rdx
 mov dword [rsp + 48], 0
 mov dword [rsp + 56], 0
 mov rax, [rsp + 24]
 mov [rsp + 40], rax
 mov r10d, -1
 xor r11d, r11d
.scan:
 cmp r8, r13
 jae .scan_done
 mov eax, [r12 + r8*4]
 mov edx, eax
 shr edx, 16
 cmp rdx, [rsp + 72]
 jne .scan_done
 movzx eax, ax
 cmp dword [rsp + 48], 0
 je .first_low
 cmp eax, r10d
 je .duplicate
 lea ecx, [r10 + 1]
 cmp eax, ecx
 je .store_low
 inc dword [rsp + 56]
 jmp .store_low
.first_low:
 inc dword [rsp + 56]
 mov r11d, eax
.store_low:
 mov rcx, [rsp + 24]
 mov [rbp + rcx*2], ax
 inc rcx
 mov [rsp + 24], rcx
 inc dword [rsp + 48]
 mov r10d, eax
.duplicate:
 inc r8
 jmp .scan

.scan_done:
 mov rax, [rsp + 32]
 cmp rax, [rsp + 0]
 jae .fail
 mov edx, [rsp + 72]
 mov [r14 + rax*4], edx
 imul rcx, rax, RBT_SIZE
 lea rdx, [r15 + rcx]
 mov [rsp + 80], rdx

 ; Bitmap when dense and a bitmap pool exists.
 cmp dword [rsp + 48], 4096
 jb .try_run
 cmp qword [rsp + 8], 0
 je .try_run
 mov rax, [rsp + 8]
 mov rcx, [rsp + 32]
 shl rcx, 13
 add rax, rcx
 mov rdx, [rsp + 80]
 mov [rdx + RBT_PTR], rax
 mov dword [rdx + RBT_TYPE], RT_BITMAP
 mov ecx, [rsp + 48]
 mov [rdx + RBT_CARD], ecx
 mov dword [rdx + RBT_COUNT], 0
 mov dword [rdx + RBT_CAP], 0
 mov rdi, rax
 mov ecx, 1024
 xor eax, eax
 rep stosq
 mov rax, [rsp + 40]
 mov ecx, [rsp + 48]
 mov r9, [rsp + 80]
.set_bit:
 movzx edi, word [rbp + rax*2]
 mov r11d, edi
 shr r11d, 6
 and edi, 63
 mov rdx, [r9 + RBT_PTR]
 bts qword [rdx + r11*8], rdi
 inc rax
 dec ecx
 jnz .set_bit
 jmp .next

.try_run:
 cmp qword [rsp + 16], 0
 je .array
 mov eax, [rsp + 56]
 add eax, eax
 cmp eax, [rsp + 48]
 jae .array
 mov rdx, [rsp + 80]
 mov dword [rdx + RBT_TYPE], RT_RUN
 mov eax, [rsp + 48]
 mov [rdx + RBT_CARD], eax
 mov eax, [rsp + 56]
 mov [rdx + RBT_COUNT], eax
 mov dword [rdx + RBT_CAP], 0
 mov rax, [rsp + 16]
 mov rcx, [rsp + 64]
 lea rdi, [rax + rcx*4]
 mov [rdx + RBT_PTR], rdi
 mov ecx, [rsp + 40]
 mov r11d, [rsp + 48]
 add r11d, ecx
 movzx edx, word [rbp + rcx*2]
 mov r10d, edx
 inc ecx
.write_run:
 cmp ecx, r11d
 jae .last_run
 movzx r9d, word [rbp + rcx*2]
 lea eax, [r10 + 1]
 cmp r9d, eax
 je .extend_run
 mov eax, edx
 mov [rdi], eax
 mov eax, r10d
 sub eax, edx
 mov [rdi + 4], eax
 add rdi, 8
 mov edx, r9d
.extend_run:
 mov r10d, r9d
 inc ecx
 jmp .write_run
.last_run:
 mov eax, edx
 mov [rdi], eax
 mov eax, r10d
 sub eax, edx
 mov [rdi + 4], eax
 mov eax, [rsp + 56]
 add eax, eax
 add [rsp + 64], rax
 jmp .next

.array:
 mov rdx, [rsp + 80]
 mov dword [rdx + RBT_TYPE], RT_ARRAY
 mov eax, [rsp + 48]
 mov [rdx + RBT_CARD], eax
 mov [rdx + RBT_COUNT], eax
 mov [rdx + RBT_CAP], eax
 mov rax, [rsp + 40]
 lea rax, [rbp + rax*2]
 mov [rdx + RBT_PTR], rax

.next:
 inc dword [rsp + 32]
 jmp .outer

.outer_done:
 mov eax, [rsp + 32]
 mov [rbx + RB_N], rax
 mov dword [rbx + RB_VALID], 1
 xor eax, eax
 jmp .out
.empty:
 mov qword [rbx + RB_N], 0
 mov dword [rbx + RB_VALID], 1
 xor eax, eax
 jmp .out
.fail:
 mov dword [rbx + RB_VALID], 0
 mov eax, 1
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 88
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

; roaring_contains_u32(rdi=context, esi=key) -> eax 1 if present else 0
roaring_contains_u32:
 test rdi, rdi
 jz .miss
 cmp dword [rdi + RB_VALID], 1
 jne .miss
 mov r8, [rdi + RB_N]
 test r8, r8
 jz .miss
 mov r9, [rdi + RB_KEYS]
 mov r10, [rdi + RB_CONT]
 mov r11d, esi
 shr r11d, 16
 xor eax, eax
 mov rcx, r8
.find_container:
 cmp rax, rcx
 jae .miss
 mov rdx, rax
 add rdx, rcx
 shr rdx, 1
 mov edi, [r9 + rdx*4]
 cmp edi, r11d
 jb .right
 ja .left
 imul rdx, rdx, RBT_SIZE
 add r10, rdx
 jmp .container_found
.right:
 lea rax, [rdx + 1]
 jmp .find_container
.left:
 mov rcx, rdx
 jmp .find_container
.container_found:
 movzx r11d, si
 mov eax, [r10 + RBT_TYPE]
 cmp eax, RT_BITMAP
 je .bitmap
 cmp eax, RT_RUN
 je .run

 ; Array: binary search u16 lows.
 mov r9, [r10 + RBT_PTR]
 mov ecx, [r10 + RBT_COUNT]
 xor eax, eax
.array_search:
 cmp rax, rcx
 jae .miss
 mov rdx, rax
 add rdx, rcx
 shr rdx, 1
 movzx edi, word [r9 + rdx*2]
 cmp edi, r11d
 jb .array_right
 ja .array_left
 mov eax, 1
 ret
.array_right:
 lea rax, [rdx + 1]
 jmp .array_search
.array_left:
 mov rcx, rdx
 jmp .array_search

.bitmap:
 mov r9, [r10 + RBT_PTR]
 mov eax, r11d
 shr eax, 6
 mov edi, r11d
 and edi, 63
 mov rdx, [r9 + rax*8]
 bt rdx, rdi
 jnc .miss
 mov eax, 1
 ret

.run:
 mov r9, [r10 + RBT_PTR]
 mov ecx, [r10 + RBT_COUNT]
 xor eax, eax
.run_search:
 cmp rax, rcx
 jae .run_check
 mov rdx, rax
 add rdx, rcx
 shr rdx, 1
 mov edi, [r9 + rdx*8]
 cmp edi, r11d
 jbe .run_right
 mov rcx, rdx
 jmp .run_search
.run_right:
 lea rax, [rdx + 1]
 jmp .run_search
.run_check:
 test rax, rax
 jz .miss
 dec rax
 mov rdx, [r9 + rax*8]
 mov edi, edx
 shr rdx, 32
 add edi, edx
 cmp r11d, edi
 ja .miss
 mov eax, 1
 ret
.miss:
 xor eax, eax
 ret

; roaring_cardinality_u32(rdi=context) -> rax total values
roaring_cardinality_u32:
 test rdi, rdi
 jz .zero
 cmp dword [rdi + RB_VALID], 1
 jne .zero
 mov rcx, [rdi + RB_N]
 mov r8, [rdi + RB_CONT]
 xor eax, eax
 xor edx, edx
.sum:
 cmp rdx, rcx
 jae .done
 imul r9, rdx, RBT_SIZE
 add r9, r8
 mov r9d, [r9 + RBT_CARD]
 add rax, r9
 inc rdx
 jmp .sum
.done:
 ret
.zero:
 xor eax, eax
 ret

; roaring_to_values_u32(rdi=context, rsi=out u32*, rdx=capacity)
; -> rax number of values, or -1 on invalid input/insufficient capacity.
roaring_to_values_u32:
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
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r15, [rbx + RB_KEYS]
 mov rbp, [rbx + RB_CONT]
 mov r14, [rbx + RB_N]
 test r14, r14
 jz .empty
 test r12, r12
 jz .bad_pop
 test r13, r13
 jz .bad_pop
 mov qword [rsp], 0
 xor eax, eax
.loop:
 mov r8, [rsp]
 cmp r8, r14
 jae .out
 mov r9d, [r15 + r8*4]
 shl r9d, 16
 imul r10, r8, RBT_SIZE
 add r10, rbp
 mov ecx, [r10 + RBT_TYPE]
 cmp ecx, RT_ARRAY
 je .array
 cmp ecx, RT_BITMAP
 je .bitmap

 ; Run pairs.
 mov rdi, [r10 + RBT_PTR]
 mov ecx, [r10 + RBT_COUNT]
 xor r8d, r8d
.run_pair:
 cmp r8d, ecx
 jae .next
 mov edx, [rdi + r8*8]
 mov r11d, [rdi + r8*8 + 4]
 add r11d, edx
.run_value:
 cmp edx, r11d
 ja .next_pair
 cmp rax, r13
 jae .bad_pop
 mov r10d, edx
 or r10d, r9d
 mov [r12 + rax*4], r10d
 inc rax
 inc edx
 jmp .run_value
.next_pair:
 inc r8d
 jmp .run_pair

.array:
 mov rdi, [r10 + RBT_PTR]
 mov ecx, [r10 + RBT_COUNT]
 xor r8d, r8d
.array_value:
 cmp r8d, ecx
 jae .next
 cmp rax, r13
 jae .bad_pop
 movzx edx, word [rdi + r8*2]
 or edx, r9d
 mov [r12 + rax*4], edx
 inc rax
 inc r8d
 jmp .array_value

.bitmap:
 mov rdi, [r10 + RBT_PTR]
 xor r8d, r8d
.bitmap_word:
 cmp r8d, 1024
 jae .next
 mov rdx, [rdi + r8*8]
.bitmap_bit:
 test rdx, rdx
 jz .bitmap_next_word
 bsf rcx, rdx
 cmp rax, r13
 jae .bad_pop
 mov r11d, r8d
 shl r11d, 6
 add r11d, ecx
 or r11d, r9d
 mov [r12 + rax*4], r11d
 inc rax
 lea rcx, [rdx - 1]
 and rdx, rcx
 jmp .bitmap_bit
.bitmap_next_word:
 inc r8d
 jmp .bitmap_word

.next:
 inc qword [rsp]
 jmp .loop

.empty:
 xor eax, eax
 jmp .out
.bad_pop:
 mov rax, -1
.out:
 add rsp, 8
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

; roaring_union_u32(rdi=out, rsi=a, rdx=b, rcx=scratch, r8=scratch capacity)
roaring_union_u32:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 mov rdi, r12
 mov rsi, r14
 mov rdx, r15
 call roaring_to_values_u32
 cmp rax, -1
 je .bad_pop
 mov rbp, rax
 mov rdi, r13
 lea rsi, [r14 + rbp*4]
 mov rdx, r15
 sub rdx, rbp
 call roaring_to_values_u32
 cmp rax, -1
 je .bad_pop
 add rbp, rax
 mov rdi, rbx
 mov rsi, r14
 mov rdx, rbp
 call roaring_build_u32
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

; roaring_intersection_u32(rdi=out, rsi=a, rdx=b, rcx=scratch, r8=capacity)
roaring_intersection_u32:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 mov rdi, r12
 mov rsi, r14
 mov rdx, r15
 call roaring_to_values_u32
 cmp rax, -1
 je .bad_pop
 mov r12, rax
 xor ebp, ebp
 xor r15d, r15d
.filter:
 cmp rbp, r12
 jae .build
 mov rdi, r13
 mov esi, [r14 + rbp*4]
 call roaring_contains_u32
 test eax, eax
 jz .skip
 mov eax, [r14 + rbp*4]
 mov [r14 + r15*4], eax
 inc r15
.skip:
 inc rbp
 jmp .filter
.build:
 mov rdi, rbx
 mov rsi, r14
 mov rdx, r15
 call roaring_build_u32
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

; roaring_difference_u32(rdi=out, rsi=a, rdx=b, rcx=scratch, r8=capacity)
roaring_difference_u32:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 mov rdi, r12
 mov rsi, r14
 mov rdx, r15
 call roaring_to_values_u32
 cmp rax, -1
 je .bad_pop
 mov r12, rax
 xor ebp, ebp
 xor r15d, r15d
.filter:
 cmp rbp, r12
 jae .build
 mov rdi, r13
 mov esi, [r14 + rbp*4]
 call roaring_contains_u32
 test eax, eax
 jnz .skip
 mov eax, [r14 + rbp*4]
 mov [r14 + r15*4], eax
 inc r15
.skip:
 inc rbp
 jmp .filter
.build:
 mov rdi, rbx
 mov rsi, r14
 mov rdx, r15
 call roaring_build_u32
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

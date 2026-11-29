include 'suffix_array_u8.inc'
include 'fm_index_u8.inc'

format ELF64

section '.text' executable

public fm_build
public fm_search
public fm_inverse
extrn sa_u8_build

; fm_build(rdi=context) -> eax 0/1
fm_build:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, SA_CTX_SIZE
 mov rbx, rdi
 mov dword [rbx + FM_VALID], 0
 mov r12, [rbx + FM_N]
 mov r13, [rbx + FM_DATA]
 mov r14, [rbx + FM_EXT]
 mov r15, [rbx + FM_BWT]
 mov rbp, [rbx + FM_SA]
 test r12, r12
 jz .bad_pop
 test r13, r13
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop
 mov rax, [rbx + FM_C]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + FM_CK]
 test rax, rax
 jz .bad_pop

 ; ext = text + zero sentinel.
 mov rdi, r14
 mov rsi, r13
 mov rcx, r12
 rep movsb
 mov byte [r14 + r12], 0

 ; Suffix array of ext.
 mov rax, r14
 mov [rsp + SA_DATA], rax
 lea rax, [r12 + 1]
 mov [rsp + SA_N], rax
 mov [rsp + SA_SA], rbp
 mov rax, [rbx + FM_WORK]
 mov [rsp + PT_SHARED], rax
 mov qword [rsp + SA_LCP], 0
 mov rdi, rsp
 call sa_u8_build
 test eax, eax
 jnz .bad_pop

 ; C counts over ext, then cumulative.
 mov rdi, [rbx + FM_C]
 xor eax, eax
 mov ecx, 256
 rep stosd
 xor r8d, r8d
.count:
 lea rax, [r12 + 1]
 cmp r8, rax
 jae .cumulative
 movzx eax, byte [r14 + r8]
 mov rdi, [rbx + FM_C]
 inc dword [rdi + rax*4]
 inc r8
 jmp .count
.cumulative:
 mov rdi, [rbx + FM_C]
 xor ecx, ecx
 xor edx, edx
.cum:
 cmp ecx, 256
 jae .bwt
 mov eax, [rdi + rcx*4]
 mov [rdi + rcx*4], edx
 add edx, eax
 inc ecx
 jmp .cum

 ; BWT: bwt[i] = ext[sa[i]-1], with zero for the sentinel suffix.
.bwt:
 xor r8d, r8d
.bwt_loop:
 lea rax, [r12 + 1]
 cmp r8, rax
 jae .blocks
 mov eax, [rbp + r8*4]
 test eax, eax
 jz .bwt_zero
 dec eax
 movzx eax, byte [r14 + rax]
 mov [r15 + r8], al
 jmp .bwt_next
.bwt_zero:
 mov byte [r15 + r8], 0
.bwt_next:
 inc r8
 jmp .bwt_loop

.blocks:
 lea rax, [r12 + 1]
 shr rax, FM_BLOCK_SHIFT
 inc rax
 mov [rbx + FM_BLOCKS], rax
 ; Block zero prefix is all zeros.
 mov rdi, [rbx + FM_CK]
 xor eax, eax
 mov ecx, 256
 rep stosd
 mov r8d, 1
.block_loop:
 cmp r8, [rbx + FM_BLOCKS]
 jae .success
 ; Copy previous prefix into the current block.
 mov rdi, [rbx + FM_CK]
 mov rax, r8
 shl rax, 10
 add rdi, rax
 mov rsi, [rbx + FM_CK]
 mov rax, r8
 dec rax
 shl rax, 10
 add rsi, rax
 mov rcx, 256
 rep movsd
 ; Add the previous block's bytes.
 mov rdi, [rbx + FM_CK]
 mov rax, r8
 shl rax, 10
 add rdi, rax
 mov r9, r8
 dec r9
 shl r9, FM_BLOCK_SHIFT
 mov r10, r8
 shl r10, FM_BLOCK_SHIFT
.add_block:
 cmp r9, r10
 jae .next_block
 lea rax, [r12 + 1]
 cmp r9, rax
 jae .next_block
 movzx eax, byte [r15 + r9]
 inc dword [rdi + rax*4]
 inc r9
 jmp .add_block
.next_block:
 inc r8
 jmp .block_loop

.success:
 mov dword [rbx + FM_VALID], 1
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, SA_CTX_SIZE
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

; fm_rank(rdi=context, esi=byte, rdx=position) -> rax occurrences before position
fm_rank:
 mov r8, rdx
 shr r8, FM_BLOCK_SHIFT
 mov r9, [rdi + FM_CK]
 shl r8, 10
 lea r11, [r8 + rsi*4]
 mov eax, [r9 + r11]
 mov r9, rdx
 shr r9, FM_BLOCK_SHIFT
 shl r9, FM_BLOCK_SHIFT
 mov r10, [rdi + FM_BWT]
.loop:
 cmp r9, rdx
 jae .done
 cmp byte [r10 + r9], sil
 jne .next
 inc rax
.next:
 inc r9
 jmp .loop
.done:
 ret

; fm_search(rdi=context, rsi=pattern, rdx=length) -> rax count or -1
fm_search:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 cmp dword [rdi + FM_VALID], 1
 jne .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 24
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, [rbx + FM_N]
 xor r15d, r15d
 lea rbp, [r14 + 1]
 lea rax, [r13 - 1]
 mov [rsp], rax
.loop:
 mov rax, [rsp]
 test rax, rax
 js .done
 movzx eax, byte [r12 + rax]
 test eax, eax
 jz .bad_pop
 mov [rsp + 8], rax
 mov rdi, rbx
 mov esi, eax
 mov rdx, r15
 call fm_rank
 mov [rsp + 16], rax
 mov rdi, rbx
 mov esi, [rsp + 8]
 mov rdx, rbp
 call fm_rank
 mov r9, rax
 mov r8, [rsp + 16]
 mov rsi, [rbx + FM_C]
 mov rcx, [rsp + 8]
 mov r10d, [rsi + rcx*4]
 add r8, r10
 add r9, r10
 mov r15, r8
 mov rbp, r9
 cmp r15, rbp
 jae .none
 dec qword [rsp]
 jmp .loop
.done:
 mov rax, rbp
 sub rax, r15
 jmp .out
.none:
 xor eax, eax
 jmp .out
.bad_pop:
 mov rax, -1
.out:
 add rsp, 24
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

; fm_inverse(rdi=context, rsi=out, rdx=capacity, rcx=next u32*, r8=counts u32*256)
; -> rax original text length, or -1
fm_inverse:
 test rdi, rdi
 jz .bad
 cmp dword [rdi + FM_VALID], 1
 jne .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r12, [rbx + FM_N]
 mov r13, [rbx + FM_BWT]
 mov r14, [rbx + FM_SA]
 mov r15, rcx
 mov rbp, r8
 test r13, r13
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop
 test r12, r12
 jz .empty
 test rsi, rsi
 jz .bad_pop
 cmp rdx, r12
 jb .bad_pop
 mov r10, rsi

 ; Count BWT bytes (n+1 positions).
 mov rdi, rbp
 xor eax, eax
 mov ecx, 256
 rep stosd
 lea r9, [r12 + 1]
 xor r8d, r8d
.count:
 cmp r8, r9
 jae .cumulative
 movzx eax, byte [r13 + r8]
 inc dword [rbp + rax*4]
 inc r8
 jmp .count
.cumulative:
 xor ecx, ecx
 xor edx, edx
.cum:
 cmp ecx, 256
 jae .next
 mov eax, [rbp + rcx*4]
 mov [rbp + rcx*4], edx
 add edx, eax
 inc ecx
 jmp .cum
.next:
 lea r9, [r12 + 1]
 xor r8d, r8d
.build_next:
 cmp r8, r9
 jae .find_row
 movzx eax, byte [r13 + r8]
 mov edx, [rbp + rax*4]
 mov [r15 + rdx*4], r8d
 inc dword [rbp + rax*4]
 inc r8
 jmp .build_next
.find_row:
 xor r8d, r8d
.search_row:
 cmp r8, r9
 jae .bad_pop
 cmp dword [r14 + r8*4], 0
 je .row_found
 inc r8
 jmp .search_row
.row_found:
 mov r9, r8
 xor r8d, r8d
.reconstruct:
 cmp r8, r12
 jae .done
 mov r9d, [r15 + r9*4]
 mov al, [r13 + r9]
 mov [r10 + r8], al
 inc r8
 jmp .reconstruct
.done:
 mov rax, r12
 jmp .out
.empty:
 xor eax, eax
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

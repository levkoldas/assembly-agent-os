; Longest strictly increasing subsequence length.
;
;   lis_length_u64(rdi=values, rsi=count, rdx=tails) -> rax length
;
; tails is caller-owned scratch of count u32 indices. The routine maintains the
; classic patience-sorting array of smallest tail indices and returns the LIS
; length in O(n log n) time with O(n) caller scratch. No allocation or global
; state is used. An empty input returns 0.

include 'lis_u64.inc'

format ELF64

section '.text' executable

public lis_length_u64

lis_length_u64:
 test rsi, rsi
 jz .empty
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 xor r15d, r15d
 xor ebx, ebx
.value:
 cmp rbx, r13
 jae .done
 mov r8, [r12 + rbx*8]
 xor eax, eax
 mov rcx, r15
.search:
 cmp rax, rcx
 jae .place
 mov rdx, rax
 add rdx, rcx
 shr rdx, 1
 mov r9d, [r14 + rdx*4]
 cmp [r12 + r9*8], r8
 jae .left
 lea rax, [rdx + 1]
 jmp .search
.left:
 mov rcx, rdx
 jmp .search
.place:
 cmp rax, r15
 jae .append
 mov [r14 + rax*4], ebx
 inc rbx
 jmp .value
.append:
 mov [r14 + r15*4], ebx
 inc r15
 inc rbx
 jmp .value
.done:
 mov rax, r15
 jmp .out
.empty:
 xor eax, eax
 ret
.bad:
 mov rax, -1
 ret
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret

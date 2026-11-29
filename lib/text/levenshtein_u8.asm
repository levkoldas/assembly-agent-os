; Levenshtein edit distance over byte strings.
;
;   levenshtein_u8(rdi=a, rsi=len_a, rdx=b, rcx=len_b, r8=row)
;       -> rax edit distance, or -1 for invalid input
;
; row is caller-owned scratch of min(len_a,len_b)+1 u32 entries. The routine
; swaps its operands so the scratch width is the shorter string, then runs the
; standard single-row dynamic program with insert/delete/substitute costs of 1.
; Time is O(len_a*len_b), auxiliary memory O(min(len_a,len_b)). Strings may
; contain any bytes; no allocation or global state is used.

include 'levenshtein_u8.inc'

format ELF64

section '.text' executable

public levenshtein_u8

levenshtein_u8:
 test rsi, rsi
 jz .empty_a
 test rcx, rcx
 jz .empty_b
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 cmp rsi, rcx
 jae .ordered
 xchg rdi, rdx
 xchg rsi, rcx
.ordered:
 test r8, r8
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
 mov r15, rcx
 mov rbx, r8
 xor r9d, r9d
.init:
 cmp r9, r15
 ja .rows
 mov [rbx + r9*4], r9d
 inc r9
 jmp .init
.rows:
 mov rbp, 1
.row:
 cmp rbp, r13
 ja .done
 mov r8d, ebp
 mov r10d, [rbx]
 mov [rbx], r8d
 mov r9, 1
.col:
 cmp r9, r15
 ja .next_row
 mov r11d, [rbx + r9*4]
 mov eax, r11d
 inc eax
 mov ecx, [rbx + r9*4 - 4]
 inc ecx
 cmp eax, ecx
 jbe .min_ins_del
 mov eax, ecx
.min_ins_del:
 movzx ecx, byte [r12 + rbp - 1]
 movzx edx, byte [r14 + r9 - 1]
 xor ecx, edx
 test ecx, ecx
 setnz cl
 movzx ecx, cl
 add ecx, r10d
 cmp eax, ecx
 jbe .store
 mov eax, ecx
.store:
 mov [rbx + r9*4], eax
 mov r10d, r11d
 inc r9
 jmp .col
.next_row:
 inc rbp
 jmp .row
.done:
 mov eax, [rbx + r15*4]
 jmp .out
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.empty_a:
 mov eax, ecx
 ret
.empty_b:
 mov eax, esi
 ret
.bad:
 mov rax, -1
 ret

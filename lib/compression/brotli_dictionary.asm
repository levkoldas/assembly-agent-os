; brotli_dictionary.asm - Brotli static-dictionary word lookup.
;
; Pure library; caller owns the DICT array and output.

format ELF64
use64

include 'brotli_dictionary.inc'
include 'brotli_transform.inc'

extrn brotli_transform_apply
public brotli_dictionary_lookup

section '.text' executable

brotli_dictionary_lookup:
 test rdi, rdi
 jz .bad
 test r8, r8
 jnz .out_ok
 test r9, r9
 jnz .bad
.out_ok:
 cmp rsi, BROTLI_DICTIONARY_WORD_MIN
 jb .bad
 cmp rsi, BROTLI_DICTIONARY_WORD_MAX
 ja .bad
 cmp rdx, rcx
 jbe .bad
 push rbx
 push r12
 push r13
 push r14
 push r15
 sub rsp, 16
 mov rbx, rdi                    ; dict
 mov r12, rsi                    ; word length
 mov r13, rdx                    ; distance
 mov r14, rcx                    ; max backward
 mov r15, r8                     ; out
 mov [rsp], r9                   ; out capacity
 ; word_id = distance - max_backward - 1
 mov rax, r13
 sub rax, r14
 dec rax
 mov r13, rax
 lea rdx, [dict_ndbits]
 movzx ecx, byte [rdx+r12]
 mov r8, 1
 shl r8, cl                      ; number of base words
 mov r9, r13
 mov r10, r8
 dec r10
 and r9, r10                     ; index
 mov rax, r13
 shr rax, cl                     ; transform id
 cmp rax, BROTLI_TRANSFORM_COUNT
 jae .bad_pop
 mov r13, rax                    ; transform id
 ; offset = DOFFSET[length] + index * length
 lea rdx, [dict_doffset]
 mov r10, r9                    ; index
 mov r9d, [rdx+r12*4]
 imul r10, r12
 add r9, r10                    ; offset
 cmp r9, BROTLI_DICTIONARY_SIZE
 jae .bad_pop
 lea rax, [r9+r12]
 cmp rax, BROTLI_DICTIONARY_SIZE
 ja .bad_pop
 ; transform_apply(dict+offset, length, transform_id, out, cap)
 add rdi, r9
 mov rsi, r12
 mov edx, r13d
 mov rcx, r15
 mov r8, [rsp]
 call brotli_transform_apply
 jmp .out
.bad_pop:
 mov rax, -1
.out:
 add rsp, 16
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov rax, -1
 ret

section '.rodata' align 16
dict_ndbits:
 db 0,0,0,0,10,10,11,11,10,10,10,10,10,9,9,8,7,7,8,7,7,6,6,5,5
dict_doffset:
 dd 0,0,0,0,0,4096,9216,21504,35840,44032,53248,63488,74752
 dd 87040,93696,100864,104704,106752,108928,113536,115968,118528
 dd 119872,121280,122016

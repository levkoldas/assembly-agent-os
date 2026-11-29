; brotli_command.asm - Brotli insert-and-copy length decoding.
;
; Pure library; caller-owned bit reader, prefix table and record.

format ELF64
use64

include 'brotli_command.inc'
include 'brotli_prefix.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
extrn brotli_prefix_decode
public brotli_command_length
public cmd_ins_base
public cmd_copy_base
public cmd_ins_base_values
public cmd_copy_base_values
public cmd_ins_ebits
public cmd_copy_ebits

section '.text' executable

brotli_command_length:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 push rbx
 push r12
 push r13
 sub rsp, 32
 mov rbx, rdi
 mov r12, rdx
 mov r13, rsi
 call brotli_prefix_decode
 cmp rax, 704
 jae .bad_pop
 mov r8, rax                    ; symbol
 mov r9, rax
 shr r9, 6                      ; cell 0..10
 ; Distance-implicit for symbols 0..127.
 xor ecx, ecx
 cmp rax, 128
 jae .implicit_ready
 mov ecx, 1
.implicit_ready:
 mov [r12+BROTLI_CMD_IMPLICIT], ecx
 ; Insert and copy code bases for the cell.
 lea rdx, [cmd_ins_base]
 movzx eax, byte [rdx+r9]
 mov rcx, r8
 shr rcx, 3
 and ecx, 7
 add eax, ecx
 mov [rsp+8], rax               ; insert code
 lea rdx, [cmd_copy_base]
 movzx eax, byte [rdx+r9]
 mov ecx, r8d
 and ecx, 7
 add eax, ecx
 mov r13, rax                   ; copy code
 ; Insert length.
 mov rax, [rsp+8]
 lea rdx, [cmd_ins_base_values]
 movzx ecx, word [rdx+rax*2]
 mov [rsp+16], ecx              ; insert base
 lea rdx, [cmd_ins_ebits]
 movzx ecx, byte [rdx+rax]
 test ecx, ecx
 jz .insert_ready
 mov rdi, rbx
 mov esi, ecx
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov ecx, [rsp+16]
 add ecx, [rsp]
 mov [r12+BROTLI_CMD_INSERT], ecx
 jmp .copy
.insert_ready:
 mov ecx, [rsp+16]
 mov [r12+BROTLI_CMD_INSERT], ecx
.copy:
 ; Copy length.
 lea rdx, [cmd_copy_base_values]
 movzx ecx, word [rdx+r13*2]
 mov [rsp+16], ecx
 lea rdx, [cmd_copy_ebits]
 movzx ecx, byte [rdx+r13]
 test ecx, ecx
 jz .copy_ready
 mov rdi, rbx
 mov esi, ecx
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov ecx, [rsp+16]
 add ecx, [rsp]
 mov [r12+BROTLI_CMD_COPY], ecx
 xor eax, eax
 jmp .out
.copy_ready:
 mov ecx, [rsp+16]
 mov [r12+BROTLI_CMD_COPY], ecx
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 32
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

section '.rodata' align 16
cmd_ins_base: db 0,0,0,0,8,8,0,16,8,16,16
cmd_copy_base: db 0,8,0,8,0,8,16,0,16,8,16
cmd_ins_base_values:
 dw 0,1,2,3,4,5,6,8,10,14,18,26,34,50,66,98
 dw 130,194,322,578,1090,2114,6210,22594
cmd_ins_ebits:
 db 0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,12,14,24
cmd_copy_base_values:
 dw 2,3,4,5,6,7,8,9,10,12,14,18,22,30,38,54
 dw 70,102,134,198,326,582,1094,2118
cmd_copy_ebits:
 db 0,0,0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,24

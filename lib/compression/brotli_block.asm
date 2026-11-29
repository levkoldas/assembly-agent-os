; brotli_block.asm - Brotli block-type and block-count decoding helpers.
;
; Pure library; caller-owned bit reader, prefix tables and record.

format ELF64
use64

include 'brotli_block.inc'
include 'brotli_prefix.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
extrn brotli_prefix_decode
public brotli_nbltypes
public brotli_block_count
public brotli_block_type

section '.text' executable

; brotli_nbltypes(rdi=bit_reader) -> rax 1..256, or -1
brotli_nbltypes:
 test rdi, rdi
 jz .bad
 push rbx
 push r12
 push r13
 sub rsp, 16
 mov rbx, rdi
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 cmp qword [rsp], 0
 jne .long
 mov eax, 1
 jmp .out
.long:
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov r12, [rsp]                  ; b2
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov r13, [rsp]                  ; b3
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov r10, [rsp]                  ; b4
 xor eax, eax                    ; base
 xor ecx, ecx                    ; extra bits
 test r12, r12
 jnz .b2_one
 test r13, r13
 jnz .b2_0_b3_1
 test r10, r10
 jnz .set_17
 mov eax, 2
 jmp .have
.set_17:
 mov eax, 17
 mov ecx, 4
 jmp .have
.b2_0_b3_1:
 test r10, r10
 jnz .set_65
 mov eax, 5
 mov ecx, 2
 jmp .have
.set_65:
 mov eax, 65
 mov ecx, 6
 jmp .have
.b2_one:
 test r13, r13
 jnz .b2_1_b3_1
 test r10, r10
 jnz .set_33
 mov eax, 3
 mov ecx, 1
 jmp .have
.set_33:
 mov eax, 33
 mov ecx, 5
 jmp .have
.b2_1_b3_1:
 test r10, r10
 jnz .set_129
 mov eax, 9
 mov ecx, 3
 jmp .have
.set_129:
 mov eax, 129
 mov ecx, 7
.have:
 mov [rsp+8], rax
 test ecx, ecx
 jz .value_ready
 mov rdi, rbx
 mov esi, ecx
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+8]
 add rax, [rsp]
 cmp rax, 256
 ja .bad_pop
 jmp .out
.value_ready:
 mov rax, [rsp+8]
.out:
 add rsp, 16
 pop r13
 pop r12
 pop rbx
 ret
.bad_pop:
 mov rax, -1
 add rsp, 16
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov rax, -1
 ret

; brotli_block_count(rdi=bit_reader, rsi=count_table) -> rax or -1
brotli_block_count:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 push rbx
 push r12
 push r13
 sub rsp, 16
 mov rbx, rdi
 mov r12, rsi
 call brotli_prefix_decode
 cmp rax, 26
 jae .bad_pop
 mov r13, rax
 lea rdx, [blk_count_base]
 movzx eax, word [rdx+r13*2]
 mov [rsp+8], rax
 lea rdx, [blk_count_ebits]
 movzx ecx, byte [rdx+r13]
 test ecx, ecx
 jz .ready
 mov rdi, rbx
 mov esi, ecx
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+8]
 add rax, [rsp]
 jmp .out
.ready:
 mov rax, [rsp+8]
.out:
 add rsp, 16
 pop r13
 pop r12
 pop rbx
 ret
.bad_pop:
 mov rax, -1
 add rsp, 16
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov rax, -1
 ret

; brotli_block_type(rdi=bit_reader, rsi=type_table, rdx=nbltypes,
;                   rcx=record) -> eax new type or -1
brotli_block_type:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rcx, rcx
 jz .bad
 test rdx, rdx
 jz .bad
 push rbx
 push r12
 push r13
 push r14
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 call brotli_prefix_decode
 cmp rax, -1
 je .bad_pop
 mov rcx, r13
 add rcx, 2
 cmp rax, rcx
 jae .bad_pop
 mov r8d, [r14+BROTLI_BLK_CURRENT]
 mov r9d, [r14+BROTLI_BLK_PREVIOUS]
 test rax, rax
 jz .same_previous
 cmp rax, 1
 je .next_type
 sub eax, 2
 jmp .store
.same_previous:
 mov eax, r9d
 jmp .store
.next_type:
 lea eax, [r8+1]
 cmp eax, r13d
 jb .store
 xor eax, eax
.store:
 mov [r14+BROTLI_BLK_PREVIOUS], r8d
 mov [r14+BROTLI_BLK_CURRENT], eax
 jmp .out
.bad_pop:
 mov eax, -1
.out:
 add rsp, 8
 pop r14
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov eax, -1
 ret

section '.rodata' align 16
blk_count_base:
 dw 1,5,9,13,17,25,33,41,49,65,81,97,113,145,177,209
 dw 241,305,369,497,753,1265,2289,4337,8433,16625
blk_count_ebits:
 db 2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,6,6,7,8,9,10,11,12,13,24

; brotli_context_map.asm - Brotli context-map decoding.
;
; Pure library; caller-owned bit reader, map and work memory.

format ELF64
use64

include 'brotli_context_map.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
extrn brotli_prefix_read
extrn brotli_prefix_decode
public brotli_context_map_read

CM_I = 0
CM_RLE = 8
CM_TEMP = 16
CM_ALPH = 24
CM_LOCAL = 40

section '.text' executable

brotli_context_map_read:
 test rdi, rdi
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 cmp rdx, 256
 ja .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, CM_LOCAL
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 mov rbx, r8
 ; RLEMAX: 0 -> one zero bit; 1..16 -> a one bit and four value bits.
 mov rdi, r12
 mov esi, 1
 lea rdx, [rsp+CM_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+CM_TEMP]
 test rax, rax
 jz .rle_zero
 mov rdi, r12
 mov esi, 4
 lea rdx, [rsp+CM_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+CM_TEMP]
 inc rax
 cmp rax, 16
 ja .bad_pop
 mov [rsp+CM_RLE], rax
 jmp .rle_ready
.rle_zero:
 mov qword [rsp+CM_RLE], 0
.rle_ready:
 mov rax, r14
 add rax, [rsp+CM_RLE]
 cmp rax, 272
 ja .bad_pop
 mov [rsp+CM_ALPH], rax
 ; Prefix code over NTREES + RLEMAX symbols.
 mov rdi, r12
 mov rsi, rax
 lea rdx, [rbx+BROTLI_CM_LENGTHS]
 lea rcx, [rbx+BROTLI_CM_TABLE]
 lea r8, [rbx+BROTLI_CM_SYMBOLS]
 call brotli_prefix_read
 test eax, eax
 jnz .bad_pop
 ; Clear used flags.
 lea rdi, [rbx+BROTLI_CM_USED]
 xor eax, eax
 mov ecx, 256
 rep stosb
 mov qword [rsp+CM_I], 0
.map_loop:
 mov rax, [rsp+CM_I]
 cmp rax, r13
 jae .map_done
 mov rdi, r12
 lea rsi, [rbx+BROTLI_CM_TABLE]
 call brotli_prefix_decode
 cmp rax, -1
 je .bad_pop
 test rax, rax
 jz .map_zero
 mov rcx, [rsp+CM_RLE]
 test rcx, rcx
 jz .map_value
 cmp rax, rcx
 ja .map_value
 ; Zero run 2^s .. 2^(s+1)-1.
 mov [rsp+CM_TEMP], rax
 mov rdi, r12
 mov rsi, rax
 lea rdx, [rsp+CM_TEMP+8]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rcx, [rsp+CM_TEMP]
 mov rax, 1
 shl rax, cl
 add rax, [rsp+CM_TEMP+8]
 mov rdx, [rsp+CM_I]
 mov rcx, r13
 sub rcx, rdx
 cmp rax, rcx
 ja .bad_pop
 ; Fill zeros and account the run.
 mov [rsp+CM_TEMP], rax
 mov rcx, rax
 mov rdi, r15
 add rdi, rdx
 xor eax, eax
 rep stosb
 mov rax, [rsp+CM_TEMP]
 add [rsp+CM_I], rax
 jmp .map_loop
.map_zero:
 mov rdx, [rsp+CM_I]
 mov byte [r15+rdx], 0
 inc qword [rsp+CM_I]
 jmp .map_loop
.map_value:
 sub rax, [rsp+CM_RLE]
 cmp rax, r14
 jae .bad_pop
 mov rdx, [rsp+CM_I]
 mov [r15+rdx], al
 inc qword [rsp+CM_I]
 jmp .map_loop
.map_done:
 ; IMTF flag and inverse move-to-front transform.
 mov rdi, r12
 mov esi, 1
 lea rdx, [rsp+CM_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 cmp qword [rsp+CM_TEMP], 0
 je .validate
 lea rdi, [rbx+BROTLI_CM_MTF]
 xor eax, eax
 mov ecx, 256
.init_mtf:
 mov [rdi+rax], al
 inc eax
 dec ecx
 jnz .init_mtf
 xor r8d, r8d
.mtf_loop:
 cmp r8, r13
 jae .validate
 movzx ecx, byte [r15+r8]
 movzx eax, byte [rbx+BROTLI_CM_MTF+rcx]
 mov [r15+r8], al
.mtf_shift:
 test ecx, ecx
 jz .mtf_front
 mov dl, [rbx+BROTLI_CM_MTF+rcx-1]
 mov [rbx+BROTLI_CM_MTF+rcx], dl
 dec ecx
 jmp .mtf_shift
.mtf_front:
 mov [rbx+BROTLI_CM_MTF], al
 inc r8
 jmp .mtf_loop
.validate:
 xor r8d, r8d
.validate_loop:
 cmp r8, r13
 jae .used_check
 movzx eax, byte [r15+r8]
 cmp rax, r14
 jae .bad_pop
 mov byte [rbx+BROTLI_CM_USED+rax], 1
 inc r8
 jmp .validate_loop
.used_check:
 xor r8d, r8d
.used_loop:
 cmp r8, r14
 jae .ok
 cmp byte [rbx+BROTLI_CM_USED+r8], 0
 je .bad_pop
 inc r8
 jmp .used_loop
.ok:
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, CM_LOCAL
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

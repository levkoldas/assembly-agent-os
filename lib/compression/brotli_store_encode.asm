; brotli_store_encode.asm - Brotli stored-meta-block encoder.
;
; Pure library; caller owns input and output.

format ELF64
use64

include 'brotli_store_encode.inc'

public brotli_encode_store

section '.text' executable

brotli_encode_store:
 test r8, r8
 jz .bad
 test rdx, rdx
 jz .bad
 test rsi, rsi
 jz .src_ok
 test rdi, rdi
 jz .bad
.src_ok:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 ; Empty input: WBITS 16, ISLAST, ISLASTEMPTY.
 test r12, r12
 jnz .sized
 cmp r14, 1
 jb .bad_pop
 mov byte [r13], 0x06
 mov qword [r15], 1
 xor eax, eax
 jmp .out
.sized:
 ; size = 3 * ceil(len / 65536) + len + 1
 mov rax, r12
 add rax, BROTLI_STORE_MAX - 1
 shr rax, 16
 mov rcx, rax
 imul rcx, rcx, 3
 mov rbp, r12
 add rbp, rcx
 jc .bad_pop
 inc rbp
 jc .bad_pop
 cmp rbp, r14
 ja .bad_pop
 mov r11d, 1                    ; first chunk
.chunk_loop:
 test r12, r12
 jz .chunks_done
 mov rcx, r12
 cmp rcx, BROTLI_STORE_MAX
 jbe .chunk_ready
 mov ecx, BROTLI_STORE_MAX
.chunk_ready:
 mov rax, rcx
 dec rax                        ; MLEN - 1
 test r11d, r11d
 jz .later_header
 ; First chunk: WBITS=0, ISLAST=0, MNIBBLES=00, MLEN-1, ISUNCOMPRESSED=1.
 mov rdx, rax
 and edx, 0x0f
 shl edx, 4
 mov [r13], dl
 mov rdx, rax
 shr rdx, 4
 mov [r13+1], dl
 mov rdx, rax
 shr rdx, 12
 and edx, 0x0f
 or edx, 0x10
 mov [r13+2], dl
 xor r11d, r11d
 jmp .header_done
.later_header:
 ; Subsequent chunk: ISLAST=0, MNIBBLES=00, MLEN-1, ISUNCOMPRESSED=1.
 mov rdx, rax
 and edx, 0x1f
 shl edx, 3
 mov [r13], dl
 mov rdx, rax
 shr rdx, 5
 mov [r13+1], dl
 mov rdx, rax
 shr rdx, 13
 and edx, 0x07
 or edx, 0x08
 mov [r13+2], dl
.header_done:
 add r13, 3
 mov rsi, rbx
 mov rdi, r13
 mov rdx, rcx
 rep movsb
 mov r13, rdi
 add rbx, rdx
 sub r12, rdx
 jmp .chunk_loop
.chunks_done:
 mov byte [r13], 0x03          ; ISLAST=1, ISLASTEMPTY=1, zero fill
 mov [r15], rbp
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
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

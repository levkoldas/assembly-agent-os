; UTF-8 to/from u32 code-point arrays.
;
;   utf8_to_u32(rdi=bytes, rsi=byte_count, rdx=out, rcx=code_point_capacity)
;       -> rax code points written, or -1
;   u32_to_utf8(rdi=code_points, rsi=count, rdx=out, rcx=byte_capacity)
;       -> rax bytes written, or -1
;
; The routines reuse the strict UTF-8 scalar validator/encoder, reject invalid
; code points and surfacing capacity correctly. Buffers are caller-owned and
; must be distinct; no allocation or global state is used.

include 'utf32.inc'

format ELF64

section '.text' executable

public utf8_to_u32
public u32_to_utf8
extrn utf8_decode
extrn utf8_encode

utf8_to_u32:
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
 sub rsp, 8
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 xor ebx, ebx
 xor ebp, ebp
.loop:
 cmp rbx, r13
 jae .done
 mov rdi, r12
 add rdi, rbx
 mov rsi, r13
 sub rsi, rbx
 call utf8_decode
 cmp rax, -1
 je .bad_pop
 cmp rbp, r15
 jae .bad_pop
 mov [r14 + rbp*4], eax
 inc rbp
 add rbx, rdx
 jmp .loop
.done:
 mov rax, rbp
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

u32_to_utf8:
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
 sub rsp, 8
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 xor ebx, ebx
 xor ebp, ebp
.loop:
 cmp rbx, r13
 jae .done
 mov edi, [r12 + rbx*4]
 cmp edi, 0xD800
 jb .valid_cp
 cmp edi, 0xDFFF
 jbe .bad_pop
.valid_cp:
 cmp edi, 0x10FFFF
 ja .bad_pop
 mov eax, 1
 cmp edi, 0x80
 jb .need
 mov eax, 2
 cmp edi, 0x800
 jb .need
 mov eax, 3
 cmp edi, 0x10000
 jb .need
 mov eax, 4
.need:
 mov rcx, r15
 sub rcx, rbp
 cmp rcx, rax
 jb .bad_pop
 lea rsi, [r14 + rbp]
 call utf8_encode
 test rax, rax
 jz .bad_pop
 add rbp, rax
 inc rbx
 jmp .loop
.done:
 mov rax, rbp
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

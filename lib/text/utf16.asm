; Strict UTF-16LE conversion against the shared UTF-8 scalar routines.
;
;   utf16le_to_utf8(rdi=units, rsi=unit_count, rdx=out, rcx=out_capacity)
;       -> rax bytes written, or -1 on invalid input/insufficient capacity
;   utf8_to_utf16le(rdi=bytes, rsi=byte_count, rdx=out, rcx=unit_capacity)
;       -> rax units written, or -1 on invalid input/insufficient capacity
;
; UTF-16 input requires well-formed high/low surrogate pairs; lone surrogates
; are rejected. UTF-8 input uses utf8_decode, so overlongs, surrogates and
; truncated sequences are rejected. Output capacities are in bytes or u16
; units as named. The routines are pure and allocation-free.

include 'utf16.inc'

format ELF64

section '.text' executable

public utf16le_to_utf8
public utf8_to_utf16le
extrn utf8_encode
extrn utf8_decode

utf16le_to_utf8:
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
 movzx edi, word [r12 + rbx*2]
 cmp edi, 0xD800
 jb .scalar
 cmp edi, 0xDBFF
 jbe .high
 cmp edi, 0xDFFF
 jbe .bad_pop
.scalar:
 inc rbx
 jmp .encode
.high:
 lea rax, [rbx + 1]
 cmp rax, r13
 jae .bad_pop
 movzx eax, word [r12 + rax*2]
 cmp eax, 0xDC00
 jb .bad_pop
 cmp eax, 0xDFFF
 ja .bad_pop
 sub edi, 0xD800
 shl edi, 10
 sub eax, 0xDC00
 add edi, eax
 add edi, 0x10000
 add rbx, 2
.encode:
 mov eax, 1
 cmp edi, 0x80
 jb .have_need
 mov eax, 2
 cmp edi, 0x800
 jb .have_need
 mov eax, 3
 cmp edi, 0x10000
 jb .have_need
 mov eax, 4
.have_need:
 mov rcx, r15
 sub rcx, rbp
 cmp rcx, rax
 jb .bad_pop
 lea rsi, [r14 + rbp]
 call utf8_encode
 test rax, rax
 jz .bad_pop
 add rbp, rax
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

utf8_to_utf16le:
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
 cmp rax, 0xFFFF
 ja .surrogate
 mov rcx, r15
 sub rcx, rbp
 cmp rcx, 1
 jb .bad_pop
 mov [r14 + rbp*2], ax
 inc rbp
 jmp .advance
.surrogate:
 sub rax, 0x10000
 mov rcx, rax
 shr rcx, 10
 add ecx, 0xD800
 mov r8d, eax
 and r8d, 0x3FF
 add r8d, 0xDC00
 mov r9, r15
 sub r9, rbp
 cmp r9, 2
 jb .bad_pop
 mov [r14 + rbp*2], cx
 mov [r14 + rbp*2 + 2], r8w
 add rbp, 2
.advance:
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

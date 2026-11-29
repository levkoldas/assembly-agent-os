; edt1d_sq_f32.asm - separable 1D squared-distance transform.
;
; Pure library; caller-owned samples, output and scratch.

format ELF64
use64

include 'edt1d_sq_f32.inc'

public edt1d_sq_f32

section '.text' executable

edt1d_sq_f32:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 cmp rdi, rdx
 je .bad
 mov rax, 0xFFFFFFFF
 cmp rsi, rax
 ja .bad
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
 mov rbp, r8
 ; Every sample must be finite and nonnegative.
 xor ebx, ebx
.validate:
 cmp rbx, r13
 jae .validated
 movss xmm0, [r12 + rbx*4]
 ucomiss xmm0, [zero_f32]
 jp .bad_pop
 jb .bad_pop
 ucomiss xmm0, [max_f32]
 jp .bad_pop
 ja .bad_pop
 inc rbx
 jmp .validate
.validated:
 mov dword [r15], 0
 mov eax, EDT_INF_NEG
 mov [rbp], eax
 mov eax, EDT_INF_POS
 mov [rbp + 4], eax
 xor r8d, r8d                    ; envelope size
 mov ebx, 1                      ; q
.build:
 cmp rbx, r13
 jae .build_done
.intersect:
 mov eax, [r15 + r8*4]           ; v[k]
 cvtsi2sd xmm2, rbx
 mulsd xmm2, xmm2
 movss xmm0, [r12 + rbx*4]
 cvtss2sd xmm0, xmm0
 addsd xmm0, xmm2
 movss xmm1, [r12 + rax*4]
 cvtss2sd xmm1, xmm1
 cvtsi2sd xmm3, rax
 mulsd xmm3, xmm3
 addsd xmm1, xmm3
 subsd xmm0, xmm1
 mov r9, rbx
 sub r9, rax
 cvtsi2sd xmm3, r9
 addsd xmm3, xmm3
 divsd xmm0, xmm3
 cvtsd2ss xmm0, xmm0
 ucomiss xmm0, [rbp + r8*4]
 jp .bad_pop
 ja .keep
 dec r8
 jmp .intersect
.keep:
 inc r8
 mov [r15 + r8*4], ebx
 movss [rbp + r8*4], xmm0
 mov eax, EDT_INF_POS
 mov [rbp + r8*4 + 4], eax
 inc rbx
 jmp .build
.build_done:
 xor r8d, r8d                    ; k
 xor ebx, ebx                    ; q
.eval:
 cmp rbx, r13
 jae .ok_pop
 cvtsi2ss xmm2, rbx
.advance:
 movss xmm0, [rbp + r8*4 + 4]
 ucomiss xmm0, xmm2
 jae .advance_done
 inc r8
 jmp .advance
.advance_done:
 mov eax, [r15 + r8*4]
 mov r9, rbx
 sub r9, rax
 cvtsi2ss xmm0, r9
 mulss xmm0, xmm0
 addss xmm0, [r12 + rax*4]
 movss [r14 + rbx*4], xmm0
 inc rbx
 jmp .eval
.ok_pop:
 xor eax, eax
 jmp .pop
.bad_pop:
 mov eax, 1
.pop:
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

section '.rodata' align 16
zero_f32: dd 0.0
max_f32: dd 0x7F7FFFFF

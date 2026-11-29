; resample_poly_f32.asm - rational polyphase FIR sample-rate conversion.
;
; Pure library; caller-owned plan, samples and output.

format ELF64
use64

include 'resample_poly_f32.inc'

public resample_poly_init
public resample_poly_f32

section '.text' executable

; resample_poly_init(rdi=plan, rsi=L, rdx=M, rcx=taps, r8=h) -> eax 0/1
resample_poly_init:
 test rdi, rdi
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 mov rax, 0xFFFFFFFF
 cmp rsi, rax
 ja .bad
 cmp rdx, rax
 ja .bad
 cmp rcx, rax
 ja .bad
 mov [rdi + RP_L], esi
 mov [rdi + RP_M], edx
 mov [rdi + RP_TAPS], ecx
 mov [rdi + RP_H], r8
 xor eax, eax
 ret
.bad:
 mov eax, 1
 ret

; resample_poly_f32(rdi=input, rsi=in_frames, rdx=output,
;                   rcx=out_frames, r8d=channels, r9=plan) -> eax 0/1
resample_poly_f32:
 test r9, r9
 jz .bad
 test r8d, r8d
 jz .bad
 test rsi, rsi
 jz .input_empty
 test rdi, rdi
 jz .bad
.input_empty:
 test rcx, rcx
 jz .output_empty
 test rdx, rdx
 jz .bad
.output_empty:
 test rsi, rsi
 jz .span_check
 test rcx, rcx
 jz .span_check
 cmp rdi, rdx
 je .bad
.span_check:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 96
 mov r12, rdi
 mov r13, rdx
 mov r14, rsi
 mov r15, rcx
 mov rbx, r8
 mov rax, [r9 + RP_H]
 test rax, rax
 jz .bad_pop
 mov rax, r14
 mul rbx
 test rdx, rdx
 jnz .bad_pop
 mov rax, r15
 mul rbx
 test rdx, rdx
 jnz .bad_pop
 mov eax, [r9 + RP_L]
 test eax, eax
 jz .bad_pop
 mov [rsp], rax
 mov eax, [r9 + RP_M]
 test eax, eax
 jz .bad_pop
 mov [rsp + 8], rax
 mov eax, [r9 + RP_TAPS]
 test eax, eax
 jz .bad_pop
 mov [rsp + 16], rax
 mov rax, [r9 + RP_H]
 mov [rsp + 24], rax
 mov qword [rsp + 32], 0        ; channel
.channel:
 mov rax, [rsp + 32]
 cmp rax, rbx
 jae .ok_pop
 mov qword [rsp + 72], 0        ; input frame n
 mov qword [rsp + 80], 0        ; phase p
 mov qword [rsp + 64], 0        ; output frame k
.output:
 mov rax, [rsp + 64]
 cmp rax, r15
 jae .next_channel
 xorps xmm0, xmm0
 mov rax, [rsp + 80]
 mov [rsp + 48], rax            ; prototype index j
 mov qword [rsp + 40], 0        ; q
.tap:
 mov rax, [rsp + 48]
 cmp rax, [rsp + 16]
 jae .store
 mov rcx, [rsp + 40]
 mov rdx, [rsp + 72]
 cmp rdx, rcx
 jb .store
 sub rdx, rcx                   ; idx = n-q
 cmp rdx, r14
 jae .next_tap
 mov rsi, rdx
 imul rsi, rbx
 add rsi, [rsp + 32]
 mov rax, [rsp + 48]
 mov rdi, [rsp + 24]
 movss xmm1, [rdi + rax*4]
 movss xmm2, [r12 + rsi*4]
 mulss xmm1, xmm2
 addss xmm0, xmm1
.next_tap:
 mov rax, [rsp]
 add [rsp + 48], rax
 inc qword [rsp + 40]
 jmp .tap
.store:
 mov rax, [rsp + 64]
 imul rax, rbx
 add rax, [rsp + 32]
 movss [r13 + rax*4], xmm0
 inc qword [rsp + 64]
 mov rax, [rsp + 8]
 add [rsp + 80], rax
.advance:
 mov rax, [rsp + 80]
 cmp rax, [rsp]
 jb .output
 sub rax, [rsp]
 mov [rsp + 80], rax
 inc qword [rsp + 72]
 jmp .advance
.next_channel:
 inc qword [rsp + 32]
 jmp .channel
.ok_pop:
 xor eax, eax
 jmp .pop
.bad_pop:
 mov eax, 1
.pop:
 add rsp, 96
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

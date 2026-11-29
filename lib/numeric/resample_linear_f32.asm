; Linear sample-rate conversion for interleaved f32 audio.
;
;   resample_linear_f32(rdi=input, rsi=input_frames, rdx=output,
;                       rcx=output_frames, r8d=channels) -> eax 0/1
;
; Channels are interleaved; each frame has channels samples. The output frame
; positions span the input from its first to its last frame, so a single output
; frame takes the first input frame. The routine is pure, allocation-free and
; performs linear interpolation per channel. All lengths must be nonzero and all
; buffers distinct. Time is O(output_frames*channels).

include 'resample_linear_f32.inc'

format ELF64

section '.text' executable

public resample_linear_f32

resample_linear_f32:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rsi, rsi
 jz .bad
 test rcx, rcx
 jz .bad
 test r8d, r8d
 jz .bad
 cmp rdi, rdx
 je .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov r12, rdi
 mov r13, rdx
 mov r14, rsi
 mov r15, rcx
 mov ebp, r8d
 xor ebx, ebx
.loop:
 cmp rbx, r15
 jae .done
 xorps xmm0, xmm0
 cmp r15, 1
 je .position_ready
 cvtsi2ss xmm0, rbx
 mov rax, r14
 dec rax
 cvtsi2ss xmm1, rax
 mulss xmm0, xmm1
 mov rax, r15
 dec rax
 cvtsi2ss xmm1, rax
 divss xmm0, xmm1
.position_ready:
 cvttss2si rax, xmm0
 mov r8, rax
 inc rax
 cmp rax, r14
 jb .next_ready
 mov rax, r14
 dec rax
.next_ready:
 mov r9, rax
 cvtsi2ss xmm2, r8
 subss xmm0, xmm2
 xor r10d, r10d
.channel:
 cmp r10d, ebp
 jae .next_frame
 mov rax, r8
 imul rax, rbp
 add rax, r10
 movss xmm1, [r12 + rax*4]
 mov rax, r9
 imul rax, rbp
 add rax, r10
 movss xmm2, [r12 + rax*4]
 subss xmm2, xmm1
 mulss xmm2, xmm0
 addss xmm1, xmm2
 mov rax, rbx
 imul rax, rbp
 add rax, r10
 movss [r13 + rax*4], xmm1
 inc r10d
 jmp .channel
.next_frame:
 inc rbx
 jmp .loop
.done:
 xor eax, eax
 jmp .out
.bad:
 mov eax, 1
 jmp .ret
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
.ret:
 ret

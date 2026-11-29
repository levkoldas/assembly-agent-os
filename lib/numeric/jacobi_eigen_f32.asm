include 'jacobi_eigen_f32.inc'

format ELF64

section '.text' executable

public jacobi_eigen_f32

; jacobi_eigen_f32(rdi=a, rsi=n, rdx=eval, rcx=evec, r8=work)
jacobi_eigen_f32:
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
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 32
 mov r12, rdi
 mov rbx, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 mov qword [rsp], 0
 mov qword [rsp + 8], 0

 ; Copy a into work while building the identity eigenvector matrix.
 xor r8d, r8d
.copy:
 mov rax, rbx
 imul rax, r8
 xor r9d, r9d
.col:
 mov r10, rax
 add r10, r9
 movss xmm0, [r12 + r10*4]
 movss [r15 + r10*4], xmm0
 xorps xmm1, xmm1
 cmp r8, r9
 jne .not_diag
 movss xmm1, [jac_one]
.not_diag:
 movss [r14 + r10*4], xmm1
 inc r9
 cmp r9, rbx
 jb .col
 inc r8
 cmp r8, rbx
 jb .copy

.sweep:
 mov qword [rsp + 8], 0
 mov qword [rsp + 16], 0
.p_loop:
 mov rax, [rsp + 16]
 mov rcx, rbx
 dec rcx
 cmp rax, rcx
 jae .sweep_done
 lea rax, [rax + 1]
 mov [rsp + 24], rax
.q_loop:
 mov rsi, [rsp + 24]
 cmp rsi, rbx
 jae .next_p
 mov rdi, [rsp + 16]

 ; apq and the two diagonal entries.
 mov rax, rdi
 imul rax, rbx
 add rax, rsi
 movss xmm2, [r15 + rax*4]
 mov rax, rdi
 imul rax, rbx
 add rax, rdi
 movss xmm0, [r15 + rax*4]
 mov rax, rsi
 imul rax, rbx
 add rax, rsi
 movss xmm1, [r15 + rax*4]
 movss xmm3, xmm2
 andps xmm3, [jac_abs]
 comiss xmm3, [jac_eps]
 jbe .next_q

 ; tau = (aqq-app)/(2*apq); t = sign(tau)/(|tau|+sqrt(1+tau^2)).
 movss xmm3, xmm1
 subss xmm3, xmm0
 movss xmm4, xmm2
 addss xmm4, xmm4
 divss xmm3, xmm4
 movss xmm5, xmm3
 mulss xmm5, xmm3
 addss xmm5, [jac_one]
 sqrtss xmm5, xmm5
 movss xmm4, xmm3
 andps xmm4, [jac_abs]
 addss xmm4, xmm5
 movss xmm6, [jac_one]
 divss xmm6, xmm4
 movd eax, xmm3
 test eax, 0x80000000
 jz .positive
 xorps xmm6, [jac_sign]
.positive:
 movss xmm7, xmm6
 mulss xmm7, xmm6
 addss xmm7, [jac_one]
 sqrtss xmm7, xmm7
 movss xmm5, [jac_one]
 divss xmm5, xmm7
 movss xmm7, xmm6
 mulss xmm7, xmm5

 ; Rotate rows and columns k != p,q.
 xor r8d, r8d
.k_loop:
 cmp r8, rbx
 jae .k_done
 cmp r8, rdi
 je .next_k
 cmp r8, rsi
 je .next_k
 mov rax, r8
 imul rax, rbx
 add rax, rdi
 movss xmm3, [r15 + rax*4]
 mov rcx, r8
 imul rcx, rbx
 add rcx, rsi
 movss xmm4, [r15 + rcx*4]
 movaps xmm8, xmm3
 mulss xmm8, xmm5
 movaps xmm9, xmm4
 mulss xmm9, xmm7
 subss xmm8, xmm9
 movaps xmm9, xmm3
 mulss xmm9, xmm7
 mulss xmm4, xmm5
 addss xmm9, xmm4
 movss [r15 + rax*4], xmm8
 movss [r15 + rcx*4], xmm9
 ; Symmetric entries [p,k] and [q,k].
 mov rax, rdi
 imul rax, rbx
 add rax, r8
 movss [r15 + rax*4], xmm8
 mov rax, rsi
 imul rax, rbx
 add rax, r8
 movss [r15 + rax*4], xmm9
.next_k:
 inc r8
 jmp .k_loop

.k_done:
 ; Diagonal and zeroed off-diagonal pair.
 movaps xmm8, xmm5
 mulss xmm8, xmm5
 movaps xmm9, xmm7
 mulss xmm9, xmm7
 movaps xmm10, xmm7
 mulss xmm10, xmm5
 addss xmm10, xmm10
 movaps xmm11, xmm8
 mulss xmm11, xmm0
 movaps xmm12, xmm10
 mulss xmm12, xmm2
 subss xmm11, xmm12
 movaps xmm12, xmm9
 mulss xmm12, xmm1
 addss xmm11, xmm12
 movaps xmm12, xmm9
 mulss xmm12, xmm0
 movaps xmm13, xmm10
 mulss xmm13, xmm2
 addss xmm12, xmm13
 movaps xmm13, xmm8
 mulss xmm13, xmm1
 addss xmm12, xmm13
 mov rax, rdi
 imul rax, rbx
 add rax, rdi
 movss [r15 + rax*4], xmm11
 mov rax, rsi
 imul rax, rbx
 add rax, rsi
 movss [r15 + rax*4], xmm12
 mov rax, rdi
 imul rax, rbx
 add rax, rsi
 xorps xmm0, xmm0
 movss [r15 + rax*4], xmm0
 mov rax, rsi
 imul rax, rbx
 add rax, rdi
 movss [r15 + rax*4], xmm0

 ; Accumulate the rotation into the eigenvector columns.
 xor r8d, r8d
.v_loop:
 cmp r8, rbx
 jae .v_done
 mov rax, r8
 imul rax, rbx
 add rax, rdi
 movss xmm3, [r14 + rax*4]
 mov rcx, r8
 imul rcx, rbx
 add rcx, rsi
 movss xmm4, [r14 + rcx*4]
 movaps xmm8, xmm3
 mulss xmm8, xmm5
 movaps xmm9, xmm4
 mulss xmm9, xmm7
 subss xmm8, xmm9
 movaps xmm9, xmm3
 mulss xmm9, xmm7
 mulss xmm4, xmm5
 addss xmm9, xmm4
 movss [r14 + rax*4], xmm8
 movss [r14 + rcx*4], xmm9
 inc r8
 jmp .v_loop
.v_done:
 mov qword [rsp + 8], 1

.next_q:
 inc qword [rsp + 24]
 jmp .q_loop
.next_p:
 inc qword [rsp + 16]
 jmp .p_loop

.sweep_done:
 cmp qword [rsp + 8], 0
 je .converged
 inc qword [rsp]
 cmp qword [rsp], JAC_SWEEPS
 jb .sweep
.converged:
 xor r8d, r8d
.eval_loop:
 cmp r8, rbx
 jae .success
 mov rax, r8
 imul rax, rbx
 add rax, r8
 movss xmm0, [r15 + rax*4]
 movss [r13 + r8*4], xmm0
 inc r8
 jmp .eval_loop
.success:
 xor eax, eax
 jmp .out
.bad:
 mov eax, 1
 jmp .ret
.out:
 add rsp, 32
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
.ret:
 ret

section '.rodata' align 16
jac_one: dd 1.0
jac_eps: dd 1.0e-7
align 16
jac_abs: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
jac_sign: dd 0x80000000, 0, 0, 0

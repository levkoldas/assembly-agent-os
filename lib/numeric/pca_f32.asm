include 'pca_f32.inc'

format ELF64

section '.text' executable

public pca_f32
extrn jacobi_eigen_f32

; pca_f32(rdi=context) -> eax 0/1
pca_f32:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov r12, [rbx + PCA_X]
 mov r13, [rbx + PCA_N]
 mov r14, [rbx + PCA_D]
 mov r15, [rbx + PCA_MEAN]
 mov rbp, [rbx + PCA_COV]
 test r12, r12
 jz .bad_pop
 test r13, r13
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop
 mov rax, [rbx + PCA_EVAL]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + PCA_EVEC]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + PCA_WORK]
 test rax, rax
 jz .bad_pop

 ; Column means.
 xor r8d, r8d
.mean_col:
 cmp r8, r14
 jae .mean_done
 xorps xmm0, xmm0
 xor r9d, r9d
.mean_row:
 cmp r9, r13
 jae .mean_store
 mov rax, r9
 imul rax, r14
 add rax, r8
 addss xmm0, [r12 + rax*4]
 inc r9
 jmp .mean_row
.mean_store:
 cvtsi2ss xmm1, r13
 divss xmm0, xmm1
 movss [r15 + r8*4], xmm0
 inc r8
 jmp .mean_col
.mean_done:

 ; Sample covariance.
 xor r8d, r8d
.cov_i:
 cmp r8, r14
 jae .cov_done
 xor r9d, r9d
.cov_j:
 cmp r9, r14
 jae .next_i
 xorps xmm0, xmm0
 xor r10d, r10d
.cov_k:
 cmp r10, r13
 jae .cov_store
 mov rax, r10
 imul rax, r14
 add rax, r8
 movss xmm1, [r12 + rax*4]
 subss xmm1, [r15 + r8*4]
 mov rax, r10
 imul rax, r14
 add rax, r9
 movss xmm2, [r12 + rax*4]
 subss xmm2, [r15 + r9*4]
 mulss xmm1, xmm2
 addss xmm0, xmm1
 inc r10
 jmp .cov_k
.cov_store:
 mov rax, r13
 cmp rax, 1
 jbe .div_one
 dec rax
.div_one:
 cvtsi2ss xmm1, rax
 divss xmm0, xmm1
 mov rax, r8
 imul rax, r14
 add rax, r9
 movss [rbp + rax*4], xmm0
 inc r9
 jmp .cov_j
.next_i:
 inc r8
 jmp .cov_i
.cov_done:

 mov rdi, rbp
 mov rsi, r14
 mov rdx, [rbx + PCA_EVAL]
 mov rcx, [rbx + PCA_EVEC]
 mov r8, [rbx + PCA_WORK]
 call jacobi_eigen_f32
 jmp .out
.bad_pop:
 mov eax, 1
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
 mov eax, 1
 ret

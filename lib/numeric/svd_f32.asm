include 'svd_f32.inc'

format ELF64

section '.text' executable

public svd_f32
extrn jacobi_eigen_f32

svd_f32:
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
 mov r14, [rbx + SVD_A]
 mov r12, [rbx + SVD_M]
 mov r13, [rbx + SVD_N]
 mov r15, [rbx + SVD_U]
 mov rbp, [rbx + SVD_S]
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop
 test r13, r13
 jz .bad_pop
 cmp r12, r13
 jb .bad_pop
 mov rax, [rbx + SVD_V]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + SVD_COV]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + SVD_WORK]
 test rax, rax
 jz .bad_pop

 ; cov = A^T A.
 xor r8d, r8d
.cov_i:
 cmp r8, r13
 jae .cov_done
 xor r9d, r9d
.cov_j:
 cmp r9, r13
 jae .next_cov_i
 xorps xmm0, xmm0
 xor r10d, r10d
.cov_k:
 cmp r10, r12
 jae .cov_store
 mov rax, r10
 imul rax, r13
 add rax, r8
 movss xmm1, [r14 + rax*4]
 mov rcx, r10
 imul rcx, r13
 add rcx, r9
 mulss xmm1, [r14 + rcx*4]
 addss xmm0, xmm1
 inc r10
 jmp .cov_k
.cov_store:
 mov rax, r8
 imul rax, r13
 add rax, r9
 mov rcx, [rbx + SVD_COV]
 movss [rcx + rax*4], xmm0
 inc r9
 jmp .cov_j
.next_cov_i:
 inc r8
 jmp .cov_i
.cov_done:

 mov rdi, [rbx + SVD_COV]
 mov rsi, r13
 mov rdx, rbp
 mov rcx, [rbx + SVD_V]
 mov r8, [rbx + SVD_WORK]
 call jacobi_eigen_f32
 test eax, eax
 jnz .bad_pop

 ; Singular values are the square roots of the eigenvalues.
 xor r8d, r8d
.sqrt:
 cmp r8, r13
 jae .sqrt_done
 movss xmm0, [rbp + r8*4]
 sqrtss xmm0, xmm0
 movss [rbp + r8*4], xmm0
 inc r8
 jmp .sqrt
.sqrt_done:

 ; U columns are A*V/sigma.
 xor r8d, r8d
.col:
 cmp r8, r13
 jae .done
 mov r11, [rbx + SVD_V]
 movss xmm7, [rbp + r8*4]
 xorps xmm6, xmm6
 comiss xmm7, xmm6
 jne .col_nonzero
 xor r9d, r9d
.col_zero:
 cmp r9, r12
 jae .next_col
 mov rax, r9
 imul rax, r13
 add rax, r8
 movss [r15 + rax*4], xmm6
 inc r9
 jmp .col_zero
.col_nonzero:
 xor r9d, r9d
.row:
 cmp r9, r12
 jae .next_col
 xorps xmm0, xmm0
 xor r10d, r10d
.dot:
 cmp r10, r13
 jae .store_u
 mov rax, r9
 imul rax, r13
 add rax, r10
 mov rdx, r10
 imul rdx, r13
 add rdx, r8
 movss xmm1, [r14 + rax*4]
 mulss xmm1, [r11 + rdx*4]
 addss xmm0, xmm1
 inc r10
 jmp .dot
.store_u:
 divss xmm0, xmm7
 mov rax, r9
 imul rax, r13
 add rax, r8
 movss [r15 + rax*4], xmm0
 inc r9
 jmp .row
.next_col:
 inc r8
 jmp .col
.done:
 xor eax, eax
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

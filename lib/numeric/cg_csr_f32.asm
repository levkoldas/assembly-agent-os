; cg_csr_f32.asm - preconditioned conjugate gradient for canonical CSR SPD.
;
; Pure library; caller-owned matrix, vectors, diagonal and workspace.

format ELF64
use64

include 'cg_csr_f32.inc'
include 'csr_f32.inc'

extrn csr_validate_f32
extrn spmv_csr_f32

public cg_csr_f32

CG_P = 0
CG_X = 8
CG_B = 16
CG_WORK = 24
CG_MAT = 32
CG_N = 40
CG_R = 48
CG_Z = 56
CG_PV = 64
CG_AP = 72
CG_BNORM2 = 80
CG_RZ = 84
CG_ITER = 88
CGL_MAXIT = 96
CGL_TOL = 104
CGL_DIAG = 112
CG_RES = 120
CG_THRESH = 124
CG_LOCAL = 136

section '.text' executable

cg_csr_f32:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 cmp rsi, rdx
 je .bad
 mov rax, [rdi + CG_MATRIX]
 test rax, rax
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, CG_LOCAL
 mov [rsp+CG_P], rdi
 mov [rsp+CG_X], rsi
 mov [rsp+CG_B], rdx
 mov [rsp+CG_WORK], rcx
 mov [rsp+CG_MAT], rax
 mov r8, [rdi + CG_DIAG]
 mov [rsp+CGL_DIAG], r8
 mov r9, [rdi + CG_MAXIT]
 mov [rsp+CGL_MAXIT], r9
 movss xmm0, [rdi + CG_TOL]
 ucomiss xmm0, [zero_f32]
 jp .bad_pop
 jbe .bad_pop
 ucomiss xmm0, [max_f32]
 jp .bad_pop
 ja .bad_pop
 movss [rsp+CGL_TOL], xmm0
 mov r10, [rax + CSR_COLS]
 test r10, r10
 jz .bad_pop
 cmp r10, [rax + CSR_ROWS]
 jne .bad_pop
 mov [rsp+CG_N], r10
 ; Four n-element f32 work vectors with checked addressing.
 mov r11, r10
 shl r11, 2
 jc .bad_pop
 mov rax, rcx
 mov [rsp+CG_R], rax
 add rax, r11
 jc .bad_pop
 mov [rsp+CG_Z], rax
 add rax, r11
 jc .bad_pop
 mov [rsp+CG_PV], rax
 add rax, r11
 jc .bad_pop
 mov [rsp+CG_AP], rax
 ; Validate the matrix once; SpMV revalidates for each product.
 mov rdi, [rsp+CG_MAT]
 call csr_validate_f32
 test eax, eax
 jnz .bad_pop
 ; Validate the optional Jacobi diagonal.
 mov r8, [rsp+CGL_DIAG]
 test r8, r8
 jz .diag_done
 xor r9d, r9d
.diag_loop:
 cmp r9, [rsp+CG_N]
 jae .diag_done
 movss xmm0, [r8 + r9*4]
 ucomiss xmm0, [zero_f32]
 jp .bad_pop
 jbe .bad_pop
 ucomiss xmm0, [max_f32]
 jp .bad_pop
 ja .bad_pop
 inc r9
 jmp .diag_loop
.diag_done:
 ; Ap = A*x, then r = b - Ap.
 mov rdi, [rsp+CG_MAT]
 mov rsi, [rsp+CG_X]
 mov rdx, [rsp+CG_AP]
 call spmv_csr_f32
 test eax, eax
 jnz .bad_pop
 xor r8d, r8d
 mov rsi, [rsp+CG_B]
 mov rdi, [rsp+CG_R]
 mov r9, [rsp+CG_AP]
.residual:
 cmp r8, [rsp+CG_N]
 jae .residual_done
 movss xmm0, [rsi + r8*4]
 subss xmm0, [r9 + r8*4]
 movss [rdi + r8*4], xmm0
 inc r8
 jmp .residual
.residual_done:
 ; z = r/diag or r, and p = z.
 xor r8d, r8d
 mov rdi, [rsp+CG_R]
 mov rsi, [rsp+CG_Z]
 mov r9, [rsp+CGL_DIAG]
 test r9, r9
 jz .z_copy
.z_divide:
 cmp r8, [rsp+CG_N]
 jae .z_done
 movss xmm0, [rdi + r8*4]
 divss xmm0, [r9 + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .z_divide
.z_copy:
 cmp r8, [rsp+CG_N]
 jae .z_done
 movss xmm0, [rdi + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .z_copy
.z_done:
 xor r8d, r8d
 mov rdi, [rsp+CG_Z]
 mov rsi, [rsp+CG_PV]
.p_copy:
 cmp r8, [rsp+CG_N]
 jae .p_done
 movss xmm0, [rdi + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .p_copy
.p_done:
 ; bnorm2 and initial residual threshold.
 xorps xmm0, xmm0
 xor r8d, r8d
 mov rsi, [rsp+CG_B]
.bnorm:
 cmp r8, [rsp+CG_N]
 jae .bnorm_done
 movss xmm1, [rsi + r8*4]
 mulss xmm1, xmm1
 addss xmm0, xmm1
 inc r8
 jmp .bnorm
.bnorm_done:
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 movss [rsp+CG_BNORM2], xmm0
 ucomiss xmm0, [zero_f32]
 jne .threshold_relative
 jp .breakdown_pop
 movss xmm1, [rsp+CGL_TOL]
 jmp .threshold_ready
.threshold_relative:
 sqrtss xmm1, xmm0
 mulss xmm1, [rsp+CGL_TOL]
.threshold_ready:
 movss [rsp+CG_THRESH], xmm1
 ; Initial residual norm and convergence check.
 call .residual_norm
 movss [rsp+CG_RES], xmm0
 mov qword [rsp+CG_ITER], 0
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 ucomiss xmm0, [rsp+CG_THRESH]
 jp .breakdown_pop
 jbe .converged
 cmp qword [rsp+CGL_MAXIT], 0
 jbe .maxiter
 ; rz = dot(r,z).
 call .dot_rz
 ucomiss xmm0, [zero_f32]
 jp .breakdown_pop
 jbe .breakdown_pop
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 movss [rsp+CG_RZ], xmm0
.iterate:
 ; Ap = A*p and pAp = dot(p,Ap).
 mov rdi, [rsp+CG_MAT]
 mov rsi, [rsp+CG_PV]
 mov rdx, [rsp+CG_AP]
 call spmv_csr_f32
 test eax, eax
 jnz .bad_pop
 xorps xmm0, xmm0
 xor r8d, r8d
 mov rsi, [rsp+CG_PV]
 mov rdi, [rsp+CG_AP]
.pap:
 cmp r8, [rsp+CG_N]
 jae .pap_done
 movss xmm1, [rsi + r8*4]
 mulss xmm1, [rdi + r8*4]
 addss xmm0, xmm1
 inc r8
 jmp .pap
.pap_done:
 ucomiss xmm0, [zero_f32]
 jp .breakdown_pop
 jbe .breakdown_pop
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 movss xmm2, [rsp+CG_RZ]       ; alpha
 divss xmm2, xmm0
 ; x += alpha*p
 xor r8d, r8d
 mov rdi, [rsp+CG_X]
 mov rsi, [rsp+CG_PV]
.x_update:
 cmp r8, [rsp+CG_N]
 jae .x_done
 movss xmm0, [rsi + r8*4]
 mulss xmm0, xmm2
 addss xmm0, [rdi + r8*4]
 movss [rdi + r8*4], xmm0
 inc r8
 jmp .x_update
.x_done:
 ; r -= alpha*Ap
 xor r8d, r8d
 mov rdi, [rsp+CG_R]
 mov rsi, [rsp+CG_AP]
.r_update:
 cmp r8, [rsp+CG_N]
 jae .r_done
 movss xmm0, [rsi + r8*4]
 mulss xmm0, xmm2
 movss xmm1, [rdi + r8*4]
 subss xmm1, xmm0
 movss [rdi + r8*4], xmm1
 inc r8
 jmp .r_update
.r_done:
 inc qword [rsp+CG_ITER]
 call .residual_norm
 movss [rsp+CG_RES], xmm0
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 ucomiss xmm0, [rsp+CG_THRESH]
 jp .breakdown_pop
 jbe .converged
 mov rax, [rsp+CG_ITER]
 cmp rax, [rsp+CGL_MAXIT]
 jae .maxiter
 ; z = r/diag or r
 xor r8d, r8d
 mov rdi, [rsp+CG_R]
 mov rsi, [rsp+CG_Z]
 mov r9, [rsp+CGL_DIAG]
 test r9, r9
 jz .z2_copy
.z2_divide:
 cmp r8, [rsp+CG_N]
 jae .z2_done
 movss xmm0, [rdi + r8*4]
 divss xmm0, [r9 + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .z2_divide
.z2_copy:
 cmp r8, [rsp+CG_N]
 jae .z2_done
 movss xmm0, [rdi + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .z2_copy
.z2_done:
 call .dot_rz
 movss xmm1, [rsp+CG_RZ]
 movss [rsp+CG_RZ], xmm0
 ucomiss xmm0, [max_f32]
 jp .breakdown_pop
 ja .breakdown_pop
 ucomiss xmm0, [zero_f32]
 jp .breakdown_pop
 jbe .breakdown_pop
 ucomiss xmm1, [zero_f32]
 jp .breakdown_pop
 jbe .breakdown_pop
 divss xmm0, xmm1               ; beta
 movaps xmm2, xmm0
 xor r8d, r8d
 mov rdi, [rsp+CG_Z]
 mov rsi, [rsp+CG_PV]
.p_update:
 cmp r8, [rsp+CG_N]
 jae .p_update_done
 movss xmm0, [rsi + r8*4]
 mulss xmm0, xmm2
 addss xmm0, [rdi + r8*4]
 movss [rsi + r8*4], xmm0
 inc r8
 jmp .p_update
.p_update_done:
 jmp .iterate

.converged:
 mov rax, [rsp+CG_P]
 mov rcx, [rsp+CG_ITER]
 mov [rax+CG_ITERS], rcx
 movss xmm0, [rsp+CG_RES]
 movss [rax+CG_RESIDUAL], xmm0
 xor eax, eax
 jmp .exit
.maxiter:
 mov rax, [rsp+CG_P]
 mov rcx, [rsp+CG_ITER]
 mov [rax+CG_ITERS], rcx
 movss xmm0, [rsp+CG_RES]
 movss [rax+CG_RESIDUAL], xmm0
 mov eax, CG_EMAXITER
 jmp .exit
.breakdown_pop:
 mov eax, CG_EBREAKDOWN
 jmp .exit
.bad_pop:
 mov eax, CG_EINVAL
.exit:
 add rsp, CG_LOCAL
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, CG_EINVAL
 ret

; xmm0 = sqrt(dot(r,r)); clobbers volatile registers.
.residual_norm:
 xorps xmm0, xmm0
 xor r8d, r8d
 mov r9, [rsp+CG_R+8]          ; adjust for the call return address
.norm_loop:
 cmp r8, [rsp+CG_N+8]
 jae .norm_done
 movss xmm1, [r9 + r8*4]
 mulss xmm1, xmm1
 addss xmm0, xmm1
 inc r8
 jmp .norm_loop
.norm_done:
 sqrtss xmm0, xmm0
 ret

; xmm0 = dot(r,z); clobbers volatile registers.
.dot_rz:
 xorps xmm0, xmm0
 xor r8d, r8d
 mov r9, [rsp+CG_R+8]
 mov r10, [rsp+CG_Z+8]
.dot_loop:
 cmp r8, [rsp+CG_N+8]
 jae .dot_done
 movss xmm1, [r9 + r8*4]
 mulss xmm1, [r10 + r8*4]
 addss xmm0, xmm1
 inc r8
 jmp .dot_loop
.dot_done:
 ret

section '.rodata' align 16
zero_f32: dd 0.0
max_f32: dd 0x7F7FFFFF

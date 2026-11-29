; rsvd_f32.asm - randomized range finder and truncated SVD.

format ELF64
use64

include 'rsvd_f32.inc'
include 'svd_f32.inc'
include 'matrix_f32.inc'

public rsvd_f32

extrn matmul_f32
extrn svd_f32

section '.text' executable

; xmm0 = dot(rdi, rsi) over edx contiguous f32 elements.
rsvd_dot:
    xorps xmm0, xmm0
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movss xmm1, [rdi + rcx*4]
    mulss xmm1, [rsi + rcx*4]
    addss xmm0, xmm1
    inc ecx
    jmp .loop
.done:
    ret

; Thin QR of Y (m*l) into Q (m*l) and R (l*l).
; eax=0/1.  rdi=ctx.
rsvd_qr_thin:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov r12d, [rbx + RSVD_M]
    mov r13d, [rbx + RSVD_L]
    ; Zero R.
    mov rdi, [rbx + RSVD_R]
    mov eax, r13d
    imul eax, r13d
    mov ecx, eax
    xor eax, eax
    rep stosd
    xor r14d, r14d                 ; column j
.col:
    cmp r14d, r13d
    jae .ok
    ; q[:,j] = y[:,j]
    mov rdi, [rbx + RSVD_Q]
    mov rsi, [rbx + RSVD_Y]
    xor ecx, ecx
.copy:
    cmp ecx, r12d
    jae .pass_start
    mov eax, ecx
    imul eax, r13d
    add eax, r14d
    movss xmm0, [rsi + rax*4]
    movss [rdi + rax*4], xmm0
    inc ecx
    jmp .copy
.pass_start:
    xor r15d, r15d                 ; reorthogonalization pass
.pass:
    cmp r15d, 2
    jae .normalize
    xor ebp, ebp                   ; i
.proj:
    cmp ebp, r14d
    jae .next_pass
    ; dot(q_i, q_j)
    mov rdi, [rbx + RSVD_Q]
    mov eax, ebp
    mov ecx, r14d
    mov edx, r12d
    ; Pointers to columns are strided by l; compute manually with a loop.
    xorps xmm0, xmm0
    xor r10d, r10d
.dot:
    cmp r10d, r12d
    jae .dot_done
    mov eax, r10d
    imul eax, r13d
    add eax, ebp
    movss xmm1, [rdi + rax*4]
    mov eax, r10d
    imul eax, r13d
    add eax, r14d
    mulss xmm1, [rdi + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .dot
.dot_done:
    movss [rsp + 0], xmm0          ; coefficient
    ; q[:,j] -= coefficient * q[:,i]
    xor r10d, r10d
.sub:
    cmp r10d, r12d
    jae .proj_next
    mov eax, r10d
    imul eax, r13d
    add eax, ebp
    movss xmm1, [rdi + rax*4]
    mulss xmm1, [rsp + 0]
    mov eax, r10d
    imul eax, r13d
    add eax, r14d
    movss xmm0, [rdi + rax*4]
    subss xmm0, xmm1
    movss [rdi + rax*4], xmm0
    inc r10d
    jmp .sub
.proj_next:
    inc ebp
    jmp .proj
.next_pass:
    inc r15d
    jmp .pass
.normalize:
    ; norm of q_j
    mov rdi, [rbx + RSVD_Q]
    xorps xmm0, xmm0
    xor ecx, ecx
.norm:
    cmp ecx, r12d
    jae .norm_done
    mov eax, ecx
    imul eax, r13d
    add eax, r14d
    movss xmm1, [rdi + rax*4]
    mulss xmm1, xmm1
    addss xmm0, xmm1
    inc ecx
    jmp .norm
.norm_done:
    sqrtss xmm0, xmm0
    comiss xmm0, [rsvd_eps]
    jbe .rank
    movss xmm2, [rsvd_one]
    divss xmm2, xmm0
    xor ecx, ecx
.scale:
    cmp ecx, r12d
    jae .fill_r
    mov eax, ecx
    imul eax, r13d
    add eax, r14d
    movss xmm0, [rdi + rax*4]
    mulss xmm0, xmm2
    movss [rdi + rax*4], xmm0
    inc ecx
    jmp .scale
.fill_r:
    ; r[i][j] = dot(q_i, y_j), i=0..j
    xor ebp, ebp
.rloop:
    cmp ebp, r14d
    ja .next_col
    xorps xmm0, xmm0
    xor r10d, r10d
.rdot:
    cmp r10d, r12d
    jae .rstore
    mov eax, r10d
    imul eax, r13d
    add eax, ebp
    movss xmm1, [rdi + rax*4]
    mov eax, r10d
    imul eax, [rbx + RSVD_L]
    add eax, r14d
    mov rdx, [rbx + RSVD_Y]
    mulss xmm1, [rdx + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .rdot
.rstore:
    mov eax, ebp
    imul eax, r13d
    add eax, r14d
    mov rdx, [rbx + RSVD_R]
    movss [rdx + rax*4], xmm0
    inc ebp
    jmp .rloop
.next_col:
    inc r14d
    jmp .col
.ok:
    xor eax, eax
    jmp .out
.rank:
    mov eax, 1
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax=0/1.  rdi=ctx.
rsvd_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi
    test rbx, rbx
    jz .bad
    mov r12d, [rbx + RSVD_M]
    mov r13d, [rbx + RSVD_N]
    mov r14d, [rbx + RSVD_L]
    test r12d, r12d
    jz .bad
    test r13d, r13d
    jz .bad
    test r14d, r14d
    jz .bad
    cmp r14d, r12d
    ja .bad
    cmp r14d, r13d
    ja .bad
    mov rax, [rbx + RSVD_A]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_OMEGA]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_Y]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_Q]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_R]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_B]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_BT]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_UT]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_S]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_VT]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_COV]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_WORK]
    test rax, rax
    jz .bad
    mov rax, [rbx + RSVD_U]
    test rax, rax
    jz .bad
    ; Y = A*Omega
    mov rdi, [rbx + RSVD_A]
    mov rsi, [rbx + RSVD_OMEGA]
    mov rdx, [rbx + RSVD_Y]
    mov ecx, r12d
    mov r8d, r14d
    mov r9d, r13d
    call matmul_f32
    test eax, eax
    jnz .internal
    ; Thin QR of Y.
    mov rdi, rbx
    call rsvd_qr_thin
    test eax, eax
    jnz .rank
    ; B = Q^T*A (l x n)
    xor r8d, r8d                   ; i
.b_i:
    cmp r8d, r14d
    jae .bt
    xor r9d, r9d                   ; j
.b_j:
    cmp r9d, r13d
    jae .b_next_i
    xorps xmm0, xmm0
    xor r10d, r10d
.b_k:
    cmp r10d, r12d
    jae .b_store
    mov eax, r10d
    imul eax, r14d
    add eax, r8d
    mov rdx, [rbx + RSVD_Q]
    movss xmm1, [rdx + rax*4]
    mov eax, r10d
    imul eax, r13d
    add eax, r9d
    mov rdx, [rbx + RSVD_A]
    mulss xmm1, [rdx + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .b_k
.b_store:
    mov eax, r8d
    imul eax, r13d
    add eax, r9d
    mov rdx, [rbx + RSVD_B]
    movss [rdx + rax*4], xmm0
    inc r9d
    jmp .b_j
.b_next_i:
    inc r8d
    jmp .b_i
.bt:
    ; Transpose B into BT (n x l).
    xor r8d, r8d
.bt_i:
    cmp r8d, r14d
    jae .svd
    xor r9d, r9d
.bt_j:
    cmp r9d, r13d
    jae .bt_next
    mov eax, r8d
    imul eax, r13d
    add eax, r9d
    mov rdx, [rbx + RSVD_B]
    movss xmm0, [rdx + rax*4]
    mov eax, r9d
    imul eax, r14d
    add eax, r8d
    mov rdx, [rbx + RSVD_BT]
    movss [rdx + rax*4], xmm0
    inc r9d
    jmp .bt_j
.bt_next:
    inc r8d
    jmp .bt_i
.svd:
    ; SVD of BT (n x l) using a stack SVD context.
    lea rdi, [rsp + 0]
    mov rax, [rbx + RSVD_BT]
    mov [rdi + SVD_A], rax
    mov [rdi + SVD_M], r13
    mov [rdi + SVD_N], r14
    mov rax, [rbx + RSVD_UT]
    mov [rdi + SVD_U], rax
    mov rax, [rbx + RSVD_S]
    mov [rdi + SVD_S], rax
    mov rax, [rbx + RSVD_VT]
    mov [rdi + SVD_V], rax
    mov rax, [rbx + RSVD_COV]
    mov [rdi + SVD_COV], rax
    mov rax, [rbx + RSVD_WORK]
    mov [rdi + SVD_WORK], rax
    call svd_f32
    test eax, eax
    jnz .internal
    ; Sort singular values descending, permuting UT and VT columns.
    xor r8d, r8d
.sort_i:
    cmp r8d, r14d
    jae .matmul
    mov r9d, r8d
    lea r10d, [r8d + 1]
.sort_j:
    cmp r10d, r14d
    jae .sort_swap
    mov rdx, [rbx + RSVD_S]
    movss xmm0, [rdx + r10*4]
    movss xmm1, [rdx + r9*4]
    comiss xmm0, xmm1
    jbe .sort_next
    mov r9d, r10d
.sort_next:
    inc r10d
    jmp .sort_j
.sort_swap:
    cmp r9d, r8d
    je .sort_done
    mov rdx, [rbx + RSVD_S]
    movss xmm0, [rdx + r8*4]
    movss xmm1, [rdx + r9*4]
    movss [rdx + r8*4], xmm1
    movss [rdx + r9*4], xmm0
    ; Swap UT columns.
    xor r10d, r10d
.ut_swap:
    cmp r10d, r13d
    jae .vt_swap_start
    mov eax, r10d
    imul eax, r14d
    add eax, r8d
    mov rdx, [rbx + RSVD_UT]
    movss xmm0, [rdx + rax*4]
    mov ecx, r10d
    imul ecx, r14d
    add ecx, r9d
    movss xmm1, [rdx + rcx*4]
    movss [rdx + rax*4], xmm1
    movss [rdx + rcx*4], xmm0
    inc r10d
    jmp .ut_swap
.vt_swap_start:
    xor r10d, r10d
.vt_swap:
    cmp r10d, r14d
    jae .sort_done
    mov eax, r10d
    imul eax, r14d
    add eax, r8d
    mov rdx, [rbx + RSVD_VT]
    movss xmm0, [rdx + rax*4]
    mov ecx, r10d
    imul ecx, r14d
    add ecx, r9d
    movss xmm1, [rdx + rcx*4]
    movss [rdx + rax*4], xmm1
    movss [rdx + rcx*4], xmm0
    inc r10d
    jmp .vt_swap
.sort_done:
    inc r8d
    jmp .sort_i
.matmul:
    ; U = Q * VT
    mov rdi, [rbx + RSVD_Q]
    mov rsi, [rbx + RSVD_VT]
    mov rdx, [rbx + RSVD_U]
    mov ecx, r12d
    mov r8d, r14d
    mov r9d, r14d
    call matmul_f32
    test eax, eax
    jnz .internal
    mov dword [rbx + RSVD_STATUS], RSVD_OK
    xor eax, eax
    jmp .out
.rank:
    mov eax, RSVD_ERANK
    jmp .fail
.internal:
    mov eax, RSVD_EINTERNAL
.fail:
    mov [rbx + RSVD_STATUS], eax
    jmp .out
.bad:
    mov eax, RSVD_EINVAL
    test rbx, rbx
    jz .out
    mov [rbx + RSVD_STATUS], eax
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
rsvd_eps: dd 1.0e-12
rsvd_one: dd 1.0

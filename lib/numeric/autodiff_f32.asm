; autodiff_f32.asm - fixed-graph f32 forward/tangent and reverse adjoint passes.

format ELF64
use64

include 'autodiff_f32.inc'

public ad_init
public ad_forward
public ad_reverse
public ad_jvp

extrn f64_exp
extrn f64_ln

section '.text' executable

; eax = 0 or AD_EINVAL.  rdi=ctx.
ad_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    test rbx, rbx
    jz .bad_null
    mov r12, [rbx + AD_NODES]
    test r12, r12
    jz .bad_ctx
    mov r13d, [rbx + AD_NVALUES]
    test r13d, r13d
    jz .bad_ctx
    mov r14d, [rbx + AD_COUNT]
    cmp r14d, [rbx + AD_NODECAP]
    ja .bad_ctx
    mov rax, [rbx + AD_VALUES]
    test rax, rax
    jz .bad_ctx
    mov rax, [rbx + AD_ADJOINT]
    test rax, rax
    jz .bad_ctx
    mov rax, [rbx + AD_TANGENT]
    test rax, rax
    jz .bad_ctx
    xor r15d, r15d
.node:
    cmp r15d, r14d
    jae .ok
    mov rax, r15
    imul rax, AD_NODE_SIZE
    lea rdx, [r12 + rax]
    movzx ecx, word [rdx + 0]
    cmp ecx, AD_OP_MAX
    ja .bad_ctx
    cmp word [rdx + 2], 0
    jne .bad_ctx
    mov eax, [rdx + AD_N_A]
    cmp eax, r13d
    jae .bad_ctx
    mov ecx, [rdx + AD_N_B]
    cmp ecx, r13d
    jae .bad_ctx
    mov r8d, [rdx + AD_N_OUT]
    cmp r8d, r13d
    jae .bad_ctx
    cmp r8d, eax
    je .bad_ctx
    cmp r8d, ecx
    je .bad_ctx
    inc r15d
    jmp .node
.ok:
    mov dword [rbx + AD_STATUS], AD_OK
    xor eax, eax
    jmp .out
.bad_ctx:
    mov dword [rbx + AD_STATUS], AD_EINVAL
    mov eax, AD_EINVAL
    jmp .out
.bad_null:
    mov eax, AD_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = status.  rdi=ctx.
ad_forward:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    test rbx, rbx
    jz .bad_ret
    mov r12, [rbx + AD_NODES]
    mov r13d, [rbx + AD_COUNT]
    mov r14, [rbx + AD_VALUES]
    xor r15d, r15d
.node:
    cmp r15d, r13d
    jae .ok
    mov rax, r15
    imul rax, AD_NODE_SIZE
    lea rdx, [r12 + rax]
    movzx ecx, word [rdx]
    mov eax, [rdx + AD_N_A]
    mov r8d, [rdx + AD_N_B]
    mov r9d, [rdx + AD_N_OUT]
    cmp ecx, AD_EXP
    je .exp
    cmp ecx, AD_LOG
    je .log
    cmp ecx, AD_RELU
    je .relu
    cmp ecx, AD_MUL
    je .mul
    ; ADD or SUB
    movss xmm0, [r14 + rax*4]
    cmp ecx, AD_ADD
    je .add
    subss xmm0, [r14 + r8*4]
    jmp .store
.add:
    addss xmm0, [r14 + r8*4]
    jmp .store
.mul:
    movss xmm0, [r14 + rax*4]
    mulss xmm0, [r14 + r8*4]
    jmp .store
.relu:
    movss xmm0, [r14 + rax*4]
    xorps xmm1, xmm1
    comiss xmm0, xmm1
    jae .store
    movaps xmm0, xmm1
    jmp .store
.exp:
    movss xmm0, [r14 + rax*4]
    cvtss2sd xmm0, xmm0
    call f64_exp
    cvtsd2ss xmm0, xmm0
    jmp .store
.log:
    movss xmm0, [r14 + rax*4]
    cvtss2sd xmm0, xmm0
    call f64_ln
    cvtsd2ss xmm0, xmm0
.store:
    movss [r14 + r9*4], xmm0
    inc r15d
    jmp .node
.ok:
    mov dword [rbx + AD_STATUS], AD_OK
    xor eax, eax
    jmp .out
.bad_ret:
    mov eax, AD_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = status.  rdi=ctx.  Caller seeds adjoints; the pass adds contributions.
ad_reverse:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    test rbx, rbx
    jz .bad_ret
    mov r12, [rbx + AD_NODES]
    mov r13d, [rbx + AD_COUNT]
    mov r14, [rbx + AD_VALUES]
    mov r15, [rbx + AD_ADJOINT]
    mov ecx, r13d
.node:
    test ecx, ecx
    jz .ok
    dec ecx
    mov rax, rcx
    imul rax, AD_NODE_SIZE
    lea rdx, [r12 + rax]
    mov r9d, [rdx + AD_N_OUT]
    movss xmm0, [r15 + r9*4]        ; g
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    jz .next
    movzx r10d, word [rdx]
    mov eax, [rdx + AD_N_A]
    mov r8d, [rdx + AD_N_B]
    cmp r10d, AD_ADD
    je .add
    cmp r10d, AD_SUB
    je .sub
    cmp r10d, AD_MUL
    je .mul
    cmp r10d, AD_EXP
    je .exp
    cmp r10d, AD_LOG
    je .log
    ; RELU
    movss xmm1, [r14 + rax*4]
    xorps xmm2, xmm2
    comiss xmm1, xmm2
    jbe .next
    movss xmm1, [r15 + rax*4]
    addss xmm1, xmm0
    movss [r15 + rax*4], xmm1
    jmp .next
.add:
    movss xmm1, [r15 + rax*4]
    addss xmm1, xmm0
    movss [r15 + rax*4], xmm1
    movss xmm1, [r15 + r8*4]
    addss xmm1, xmm0
    movss [r15 + r8*4], xmm1
    jmp .next
.sub:
    movss xmm1, [r15 + rax*4]
    addss xmm1, xmm0
    movss [r15 + rax*4], xmm1
    movss xmm1, [r15 + r8*4]
    subss xmm1, xmm0
    movss [r15 + r8*4], xmm1
    jmp .next
.mul:
    movss xmm1, [r14 + r8*4]
    mulss xmm1, xmm0
    movss xmm2, [r15 + rax*4]
    addss xmm2, xmm1
    movss [r15 + rax*4], xmm2
    movss xmm1, [r14 + rax*4]
    mulss xmm1, xmm0
    movss xmm2, [r15 + r8*4]
    addss xmm2, xmm1
    movss [r15 + r8*4], xmm2
    jmp .next
.exp:
    mulss xmm0, [r14 + r9*4]
    movss xmm1, [r15 + rax*4]
    addss xmm1, xmm0
    movss [r15 + rax*4], xmm1
    jmp .next
.log:
    movss xmm1, [r14 + rax*4]
    divss xmm0, xmm1
    movss xmm1, [r15 + rax*4]
    addss xmm1, xmm0
    movss [r15 + rax*4], xmm1
.next:
    jmp .node
.ok:
    mov dword [rbx + AD_STATUS], AD_OK
    xor eax, eax
    jmp .out
.bad_ret:
    mov eax, AD_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = status.  rdi=ctx.  Caller supplies input tangents.
ad_jvp:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    test rbx, rbx
    jz .bad_ret
    mov r12, [rbx + AD_NODES]
    mov r13d, [rbx + AD_COUNT]
    mov r14, [rbx + AD_VALUES]
    mov r15, [rbx + AD_TANGENT]
    xor ecx, ecx
.node:
    cmp ecx, r13d
    jae .ok
    mov rax, rcx
    imul rax, AD_NODE_SIZE
    lea rdx, [r12 + rax]
    movzx r10d, word [rdx]
    mov eax, [rdx + AD_N_A]
    mov r8d, [rdx + AD_N_B]
    mov r9d, [rdx + AD_N_OUT]
    movss xmm0, [r15 + rax*4]       ; ta
    cmp r10d, AD_ADD
    je .add
    cmp r10d, AD_SUB
    je .sub
    cmp r10d, AD_MUL
    je .mul
    cmp r10d, AD_EXP
    je .exp
    cmp r10d, AD_LOG
    je .log
    ; RELU
    movss xmm1, [r14 + rax*4]
    xorps xmm2, xmm2
    comiss xmm1, xmm2
    ja .store
    xorps xmm0, xmm0
    jmp .store
.add:
    addss xmm0, [r15 + r8*4]
    jmp .store
.sub:
    subss xmm0, [r15 + r8*4]
    jmp .store
.mul:
    movss xmm1, [r14 + r8*4]
    mulss xmm1, xmm0
    movss xmm2, [r15 + r8*4]
    mulss xmm2, [r14 + rax*4]
    addss xmm1, xmm2
    movaps xmm0, xmm1
    jmp .store
.exp:
    mulss xmm0, [r14 + r9*4]
    jmp .store
.log:
    divss xmm0, [r14 + rax*4]
.store:
    movss [r15 + r9*4], xmm0
    inc ecx
    jmp .node
.ok:
    mov dword [rbx + AD_STATUS], AD_OK
    xor eax, eax
    jmp .out
.bad_ret:
    mov eax, AD_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

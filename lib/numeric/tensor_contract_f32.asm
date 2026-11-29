; tensor_contract_f32.asm - strided two-index f32 contraction.

format ELF64
use64

include 'tensor_contract_f32.inc'

public tensor_contract2_f32
public tensor_contract2_u8_i32

section '.text' executable

; eax = 0 or TC_EINVAL.  rdi=ctx.
tensor_contract2_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    test rbx, rbx
    jz .bad_ret
    mov r12, [rbx + TC_A]
    mov r13, [rbx + TC_B]
    mov r14, [rbx + TC_C]
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    mov r15d, [rbx + TC_I0]
    test r15d, r15d
    jz .bad
    mov ebp, [rbx + TC_I1]
    test ebp, ebp
    jz .bad
    mov r8d, [rbx + TC_K0]
    test r8d, r8d
    jz .bad
    mov r9d, [rbx + TC_K1]
    test r9d, r9d
    jz .bad

    mov dword [rsp + 8], 0          ; i0
.i0_loop:
    mov eax, [rsp + 8]
    cmp eax, r15d
    jae .done
    ; baseA_i = i0 * a_si0 ; baseC_i = i0 * c_si0
    mov ecx, [rbx + TC_ASI0]
    imul rax, rcx
    mov [rsp + 40], rax
    mov eax, [rsp + 8]
    mov ecx, [rbx + TC_CSI0]
    imul rax, rcx
    mov [rsp + 48], rax
    mov dword [rsp + 12], 0         ; i1
.i1_loop:
    mov eax, [rsp + 12]
    cmp eax, ebp
    jae .next_i0
    xorps xmm0, xmm0
    movss [rsp + 0], xmm0           ; sum
    ; baseB_j = i1 * b_si1
    mov ecx, [rbx + TC_BSI1]
    imul rax, rcx
    mov [rsp + 32], rax
    mov dword [rsp + 16], 0         ; k0
.k0_loop:
    mov eax, [rsp + 16]
    cmp eax, r8d
    jae .store
    ; baseA_ik0 = baseA_i + k0*a_sk0
    mov ecx, [rbx + TC_ASK0]
    imul rax, rcx
    add rax, [rsp + 40]
    mov r10, rax                    ; baseA_ik0
    ; baseB_k0j = baseB_j + k0*b_sk0
    mov eax, [rsp + 16]
    mov ecx, [rbx + TC_BSK0]
    imul rax, rcx
    add rax, [rsp + 32]
    mov r11, rax                    ; baseB_k0j
    mov dword [rsp + 20], 0         ; k1
.k1_loop:
    mov eax, [rsp + 20]
    cmp eax, r9d
    jae .next_k0
    mov ecx, [rbx + TC_ASK1]
    imul rax, rcx
    add rax, r10
    mov edx, [rsp + 20]
    mov ecx, [rbx + TC_BSK1]
    imul rdx, rcx
    add rdx, r11
    movss xmm0, [r12 + rax*4]
    movss xmm1, [r13 + rdx*4]
    mulss xmm0, xmm1
    addss xmm0, [rsp + 0]
    movss [rsp + 0], xmm0
    inc dword [rsp + 20]
    jmp .k1_loop
.next_k0:
    inc dword [rsp + 16]
    jmp .k0_loop
.store:
    ; c offset = baseC_i + i1*c_si1
    mov eax, [rsp + 12]
    mov ecx, [rbx + TC_CSI1]
    imul rax, rcx
    add rax, [rsp + 48]
    movss xmm0, [rsp + 0]
    movss [r14 + rax*4], xmm0
    inc dword [rsp + 12]
    jmp .i1_loop
.next_i0:
    inc dword [rsp + 8]
    jmp .i0_loop
.done:
    mov dword [rbx + TC_STATUS], TC_OK
    xor eax, eax
    jmp .out
.bad:
    mov dword [rbx + TC_STATUS], TC_EINVAL
    mov eax, TC_EINVAL
    jmp .out
.bad_ret:
    mov eax, TC_EINVAL
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = 0 or TC_EINVAL.  rdi=ctx.  u8 inputs, i32 output.
tensor_contract2_u8_i32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    test rbx, rbx
    jz .bad_ret
    mov r12, [rbx + TC_A]
    mov r13, [rbx + TC_B]
    mov r14, [rbx + TC_C]
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    mov r15d, [rbx + TC_I0]
    test r15d, r15d
    jz .bad
    mov ebp, [rbx + TC_I1]
    test ebp, ebp
    jz .bad
    mov r8d, [rbx + TC_K0]
    test r8d, r8d
    jz .bad
    mov r9d, [rbx + TC_K1]
    test r9d, r9d
    jz .bad
    mov eax, r8d
    imul rax, r9
    cmp rax, 33025
    ja .bad
    mov dword [rsp + 8], 0
.i0_loop:
    mov eax, [rsp + 8]
    cmp eax, r15d
    jae .done
    mov ecx, [rbx + TC_ASI0]
    imul rax, rcx
    mov [rsp + 40], rax
    mov eax, [rsp + 8]
    mov ecx, [rbx + TC_CSI0]
    imul rax, rcx
    mov [rsp + 48], rax
    mov dword [rsp + 12], 0
.i1_loop:
    mov eax, [rsp + 12]
    cmp eax, ebp
    jae .next_i0
    mov dword [rsp + 0], 0          ; i32 sum
    mov ecx, [rbx + TC_BSI1]
    imul rax, rcx
    mov [rsp + 32], rax
    mov dword [rsp + 16], 0
.k0_loop:
    mov eax, [rsp + 16]
    cmp eax, r8d
    jae .store
    mov ecx, [rbx + TC_ASK0]
    imul rax, rcx
    add rax, [rsp + 40]
    mov r10, rax
    mov eax, [rsp + 16]
    mov ecx, [rbx + TC_BSK0]
    imul rax, rcx
    add rax, [rsp + 32]
    mov r11, rax
    mov dword [rsp + 20], 0
.k1_loop:
    mov eax, [rsp + 20]
    cmp eax, r9d
    jae .next_k0
    mov ecx, [rbx + TC_ASK1]
    imul rax, rcx
    add rax, r10
    mov edx, [rsp + 20]
    mov ecx, [rbx + TC_BSK1]
    imul rdx, rcx
    add rdx, r11
    movzx eax, byte [r12 + rax]
    movzx edx, byte [r13 + rdx]
    imul eax, edx
    add [rsp + 0], eax
    inc dword [rsp + 20]
    jmp .k1_loop
.next_k0:
    inc dword [rsp + 16]
    jmp .k0_loop
.store:
    mov eax, [rsp + 12]
    mov ecx, [rbx + TC_CSI1]
    imul rax, rcx
    add rax, [rsp + 48]
    mov edx, [rsp + 0]
    mov [r14 + rax*4], edx
    inc dword [rsp + 12]
    jmp .i1_loop
.next_i0:
    inc dword [rsp + 8]
    jmp .i0_loop
.done:
    mov dword [rbx + TC_STATUS], TC_OK
    xor eax, eax
    jmp .out
.bad:
    mov dword [rbx + TC_STATUS], TC_EINVAL
    mov eax, TC_EINVAL
    jmp .out
.bad_ret:
    mov eax, TC_EINVAL
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

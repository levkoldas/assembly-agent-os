include 'attention_f32.inc'

format ELF64
use64

extrn f64_exp

section '.text' executable

public attention_f32_plan
public attention_f32_part
public attention_f32_merge

; attention_f32_plan(rdi=ctx, esi=parts) -> EAX
attention_f32_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    cmp qword [rdi + ATTN_Q], 0
    je .bad
    cmp qword [rdi + ATTN_K], 0
    je .bad
    cmp qword [rdi + ATTN_V], 0
    je .bad
    cmp qword [rdi + ATTN_OUT], 0
    je .bad
    cmp qword [rdi + ATTN_M], 0
    je .bad
    mov rax, [rdi + ATTN_D]
    test rax, rax
    jz .bad
    shl rax, 2
    jc .work
    mov rcx, [rdi + ATTN_N]
    test rcx, rcx
    jz .bad
    mov edx, esi
    cmp rcx, rdx
    jae .parts_ok
    mov edx, ecx                    ; parts = min(parts, n)
.parts_ok:
    mov [rdi + PT_PARTS], edx
    mov dword [rdi + PT_PHASE], 0
    mov [rdi + PT_PART_WORK], rax
    mov qword [rdi + PT_SHARED_WORK], 0
    xor eax, eax
    ret
.work:
    mov eax, ATTN_EWORK
    ret
.bad:
    mov eax, ATTN_EINVAL
    ret

; attention_f32_merge(rdi=ctx) -> EAX 0
attention_f32_merge:
    xor eax, eax
    ret

; attention_f32_part(rdi=ctx, esi=part, rdx=part_work) -> EAX
attention_f32_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    test rdx, rdx
    jz .work_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120
    mov rbx, rdx
    mov r12, [rdi + ATTN_Q]
    mov r13, [rdi + ATTN_K]
    mov r14, [rdi + ATTN_V]
    mov r15, [rdi + ATTN_OUT]
    mov ebp, [rdi + ATTN_CAUSAL]
    mov rax, [rdi + ATTN_M]
    mov [rsp + 8], rax
    mov rax, [rdi + ATTN_D]
    mov [rsp + 16], rax
    movss xmm0, [rdi + ATTN_SCALE]
    cvtss2sd xmm0, xmm0
    movsd [rsp + 40], xmm0
    ; queries [part*n/P, (part+1)*n/P)
    mov ecx, [rdi + PT_PARTS]
    mov r8, rdi
    mov eax, esi
    mul qword [r8 + ATTN_N]
    div rcx
    mov [rsp + 24], rax             ; first query
    lea eax, [esi + 1]
    mul qword [r8 + ATTN_N]
    div rcx
    mov [rsp + 0], rax              ; query end

.query:
    mov rax, [rsp + 24]
    cmp rax, [rsp + 0]
    jae .done
    mov rcx, [rsp + 16]
    imul rax, rcx
    shl rax, 2
    lea rdx, [r12 + rax]
    mov [rsp + 64], rdx
    lea rdx, [r15 + rax]
    mov [rsp + 88], rdx
    mov rdi, rbx
    mov rcx, [rsp + 16]
    xor eax, eax
.zero_acc:
    test rcx, rcx
    jz .zero_done
    mov dword [rdi], 0
    add rdi, 4
    dec rcx
    jmp .zero_acc
.zero_done:
    movsd xmm0, [attn_neg_large]
    movsd [rsp + 48], xmm0
    pxor xmm0, xmm0
    movsd [rsp + 56], xmm0
    mov qword [rsp + 32], 0

.key:
    mov rax, [rsp + 32]
    cmp rax, [rsp + 8]
    jae .row_done
    test rbp, rbp
    jz .key_ok
    cmp rax, [rsp + 24]
    ja .key_next
.key_ok:
    mov rcx, [rsp + 16]
    imul rax, rcx
    shl rax, 2
    lea rdx, [r13 + rax]
    mov [rsp + 72], rdx
    lea rdx, [r14 + rax]
    mov [rsp + 80], rdx
    pxor xmm0, xmm0
    xor r8d, r8d
.dot:
    cmp r8, [rsp + 16]
    jae .dot_done
    mov rdx, [rsp + 64]
    movss xmm1, [rdx + r8*4]
    cvtss2sd xmm1, xmm1
    mov rdx, [rsp + 72]
    movss xmm2, [rdx + r8*4]
    cvtss2sd xmm2, xmm2
    mulsd xmm1, xmm2
    addsd xmm0, xmm1
    inc r8
    jmp .dot
.dot_done:
    mulsd xmm0, [rsp + 40]
    movsd xmm1, [rsp + 48]
    ucomisd xmm0, xmm1
    ja .new_max
    subsd xmm0, xmm1
    call f64_exp
    movsd [rsp + 96], xmm0
    jmp .add

.new_max:
    movsd xmm2, xmm1
    movsd [rsp + 48], xmm0
    subsd xmm2, xmm0
    movsd xmm0, xmm2
    call f64_exp
    movsd xmm1, [rsp + 56]
    mulsd xmm1, xmm0
    movsd [rsp + 56], xmm1
    xor r8d, r8d
.scale_acc:
    cmp r8, [rsp + 16]
    jae .scale_done
    movss xmm1, [rbx + r8*4]
    cvtss2sd xmm1, xmm1
    mulsd xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    movss [rbx + r8*4], xmm1
    inc r8
    jmp .scale_acc
.scale_done:
    movsd xmm0, [attn_one]
    movsd [rsp + 96], xmm0

.add:
    movsd xmm1, [rsp + 56]
    addsd xmm1, [rsp + 96]
    movsd [rsp + 56], xmm1
    xor r8d, r8d
.add_acc:
    cmp r8, [rsp + 16]
    jae .add_done
    mov rdx, [rsp + 80]
    movss xmm1, [rdx + r8*4]
    cvtss2sd xmm1, xmm1
    mulsd xmm1, [rsp + 96]
    movss xmm2, [rbx + r8*4]
    cvtss2sd xmm2, xmm2
    addsd xmm1, xmm2
    cvtsd2ss xmm1, xmm1
    movss [rbx + r8*4], xmm1
    inc r8
    jmp .add_acc
.add_done:
.key_next:
    inc qword [rsp + 32]
    jmp .key

.row_done:
    movsd xmm0, [rsp + 56]
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    jne .sum_ok
    movsd xmm0, [attn_one]
.sum_ok:
    xor r8d, r8d
.out_row:
    cmp r8, [rsp + 16]
    jae .out_done
    movss xmm1, [rbx + r8*4]
    cvtss2sd xmm1, xmm1
    divsd xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    mov rdx, [rsp + 88]
    movss [rdx + r8*4], xmm1
    inc r8
    jmp .out_row
.out_done:
    inc qword [rsp + 24]
    jmp .query

.done:
    xor eax, eax
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, ATTN_EINVAL
    ret
.work_early:
    mov eax, ATTN_EWORK
    ret

section '.rodata' align 8
attn_one:       dq 1.0
attn_neg_large: dq -1.0e30

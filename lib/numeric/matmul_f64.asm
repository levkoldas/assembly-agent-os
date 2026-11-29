include 'matmul_f64.inc'

format ELF64
use64

section '.text' executable

public matmul_f64_plan
public matmul_f64_part
public matmul_f64_merge
public matmul_f64

; matmul_f64_plan(rdi=ctx, esi=parts) -> eax status
matmul_f64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov rax, [rdi + MATF64_A]
    test rax, rax
    jz .bad
    mov rcx, [rdi + MATF64_B]
    test rcx, rcx
    jz .bad
    mov rdx, [rdi + MATF64_C]
    test rdx, rdx
    jz .bad
    cmp rdx, rax
    je .bad
    cmp rdx, rcx
    je .bad
    cmp qword [rdi + MATF64_N], 0
    je .bad
    cmp qword [rdi + MATF64_K], 0
    je .bad
    mov rax, [rdi + MATF64_M]
    test rax, rax
    jz .bad
    mov ecx, esi
    cmp rax, rcx
    jae .parts_ok
    mov ecx, eax                    ; parts = min(parts, m)
.parts_ok:
    mov [rdi + PT_PARTS], ecx
    mov dword [rdi + PT_PHASE], 0
    mov qword [rdi + PT_PART_WORK], 0
    mov qword [rdi + PT_SHARED_WORK], 0
    xor eax, eax
    ret
.bad:
    mov eax, MATF64_EINVAL
    ret

; matmul_f64_merge(rdi=ctx) -> eax 0
matmul_f64_merge:
    xor eax, eax
    ret

; matmul_f64(rdi=a, rsi=b, rdx=c, rcx=m, r8=n, r9=k) -> eax status
matmul_f64:
    sub rsp, MATF64_SIZE + 8
    mov [rsp + MATF64_A], rdi
    mov [rsp + MATF64_B], rsi
    mov [rsp + MATF64_C], rdx
    mov [rsp + MATF64_M], rcx
    mov [rsp + MATF64_N], r8
    mov [rsp + MATF64_K], r9
    mov rdi, rsp
    mov esi, 1
    call matmul_f64_plan
    test eax, eax
    jnz .out
    mov rdi, rsp
    xor esi, esi
    xor edx, edx
    call matmul_f64_part
.out:
    add rsp, MATF64_SIZE + 8
    ret

; matmul_f64_part(rdi=ctx, esi=part, rdx=unused) -> eax status
matmul_f64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, [rdi + MATF64_A]
    mov r13, [rdi + MATF64_B]
    mov r14, [rdi + MATF64_C]
    mov rbx, [rdi + MATF64_N]
    mov rbp, [rdi + MATF64_K]
    mov r11, rdi
    mov ecx, [r11 + PT_PARTS]
    mov [rsp + 32], rcx
    ; rows [part*m/P, (part+1)*m/P)
    mov eax, esi
    mul qword [r11 + MATF64_M]
    div qword [rsp + 32]
    mov r8, rax                     ; first row
    lea eax, [esi + 1]
    mul qword [r11 + MATF64_M]
    div qword [rsp + 32]
    mov r15, rax                    ; row end
    mov rax, rbp
    shl rax, 3
    mov [rsp + 0], rax              ; a stride
    mov rax, rbx
    shl rax, 3
    mov [rsp + 8], rax              ; b/c stride
.row:
    cmp r8, r15
    jae .ok
    ; c row pointer
    mov rax, r8
    imul rax, [rsp + 8]
    add rax, r14
    mov [rsp + 16], rax             ; c row
    ; zero the c row, two doubles at a time
    pxor xmm0, xmm0
    mov rdx, rax
    mov rcx, rbx
    shr rcx, 1
    jz .zero_tail
.zero2:
    movupd [rdx], xmm0
    add rdx, 16
    dec rcx
    jnz .zero2
.zero_tail:
    test rbx, 1
    jz .zero_done
    movsd [rdx], xmm0
.zero_done:
    ; a row pointer
    mov rax, r8
    imul rax, [rsp + 0]
    add rax, r12
    mov [rsp + 24], rax             ; a row
    xor r9d, r9d                    ; l
.l_loop:
    cmp r9, rbp
    jae .next_row
    mov rax, [rsp + 24]
    movsd xmm7, [rax + r9*8]
    unpcklpd xmm7, xmm7             ; alpha broadcast
    ; b row pointer
    mov rdx, r9
    imul rdx, [rsp + 8]
    add rdx, r13
    mov rax, [rsp + 16]             ; c row
    mov rcx, rbx
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm0, [rdx]
    mulpd xmm0, xmm7
    movupd xmm1, [rax]
    addpd xmm1, xmm0
    movupd [rax], xmm1
    add rdx, 16
    add rax, 16
    dec rcx
    jnz .v2
.tail:
    test rbx, 1
    jz .next_l
    movsd xmm0, [rdx]
    mulsd xmm0, xmm7
    addsd xmm0, [rax]
    movsd [rax], xmm0
.next_l:
    inc r9
    jmp .l_loop
.next_row:
    inc r8
    jmp .row
.ok:
    xor eax, eax
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, MATF64_EINVAL
    ret

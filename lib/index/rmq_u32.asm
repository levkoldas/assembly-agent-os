; rmq_u32.asm - sparse-table static range minimum and maximum.

format ELF64
use64

include 'rmq_u32.inc'

public rmq_u32_build
public rmq_u32_min
public rmq_u32_max

section '.text' executable

; rmq_u32_build(rdi=ctx, rsi=src, rdx=n, rcx=min_table, r8=max_table)
rmq_u32_build:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    mov dword [rdi + RMQ_U32_VALID], 0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8

    bsr rax, r13
    inc eax
    mov [rbx + RMQ_U32_LEVELS], eax
    mov [rbx + RMQ_U32_N], r13
    mov [rbx + RMQ_U32_MIN], r14
    mov [rbx + RMQ_U32_MAX], r15

    mov rdi, r14
    mov rsi, r12
    mov rcx, r13
    rep movsd
    mov rdi, r15
    mov rsi, r12
    mov rcx, r13
    rep movsd

    mov ebp, 1                     ; k
    mov r8d, 1                     ; half
.level:
    cmp ebp, [rbx + RMQ_U32_LEVELS]
    jae .publish
    lea r9, [r8 + r8]              ; full span
    cmp r9, r13
    ja .publish
    mov r10, r13
    sub r10, r9
    inc r10                        ; count = n - 2*half + 1
    xor edx, edx
.loop:
    cmp rdx, r10
    jae .next_level
    ; previous level base index = (k-1)*n + i
    mov eax, ebp
    dec eax
    imul rax, r13
    add rax, rdx
    mov esi, [r14 + rax*4]
    add rax, r8
    mov edi, [r14 + rax*4]
    cmp esi, edi
    cmova esi, edi
    mov eax, ebp
    imul rax, r13
    add rax, rdx
    mov [r14 + rax*4], esi

    mov eax, ebp
    dec eax
    imul rax, r13
    add rax, rdx
    mov esi, [r15 + rax*4]
    add rax, r8
    mov edi, [r15 + rax*4]
    cmp esi, edi
    cmovb esi, edi
    mov eax, ebp
    imul rax, r13
    add rax, rdx
    mov [r15 + rax*4], esi
    inc rdx
    jmp .loop
.next_level:
    shl r8, 1
    inc ebp
    jmp .level

.publish:
    mov dword [rbx + RMQ_U32_VALID], 1
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rmq_u32_min(rdi=ctx, rsi=begin, rdx=end, rcx=out)
rmq_u32_min:
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .bad
    cmp dword [rdi + RMQ_U32_VALID], 1
    jne .bad
    cmp rsi, rdx
    jae .bad
    cmp rdx, [rdi + RMQ_U32_N]
    ja .bad
    mov r8, rdx
    sub r8, rsi
    bsr r8, r8
    mov eax, [rdi + RMQ_U32_LEVELS]
    cmp r8d, eax
    jae .bad
    mov r9, [rdi + RMQ_U32_MIN]
    mov rax, [rdi + RMQ_U32_N]
    imul rax, r8
    add rax, rsi
    mov r10d, [r9 + rax*4]
    mov r11, rdx
    mov rdx, rcx
    mov rax, 1
    mov ecx, r8d
    shl rax, cl
    sub r11, rax
    mov rax, [rdi + RMQ_U32_N]
    imul rax, r8
    add rax, r11
    mov eax, [r9 + rax*4]
    cmp r10d, eax
    cmova r10d, eax
    mov [rdx], r10d
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; rmq_u32_max(rdi=ctx, rsi=begin, rdx=end, rcx=out)
rmq_u32_max:
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .bad
    cmp dword [rdi + RMQ_U32_VALID], 1
    jne .bad
    cmp rsi, rdx
    jae .bad
    cmp rdx, [rdi + RMQ_U32_N]
    ja .bad
    mov r8, rdx
    sub r8, rsi
    bsr r8, r8
    mov eax, [rdi + RMQ_U32_LEVELS]
    cmp r8d, eax
    jae .bad
    mov r9, [rdi + RMQ_U32_MAX]
    mov rax, [rdi + RMQ_U32_N]
    imul rax, r8
    add rax, rsi
    mov r10d, [r9 + rax*4]
    mov r11, rdx
    mov rdx, rcx
    mov rax, 1
    mov ecx, r8d
    shl rax, cl
    sub r11, rax
    mov rax, [rdi + RMQ_U32_N]
    imul rax, r8
    add rax, r11
    mov eax, [r9 + rax*4]
    cmp r10d, eax
    cmovb r10d, eax
    mov [rdx], r10d
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

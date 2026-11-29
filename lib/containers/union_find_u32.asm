; union_find_u32.asm - dense disjoint sets with path halving and size union.

format ELF64
use64

include 'union_find_u32.inc'

public uf_u32_init
public uf_u32_find
public uf_u32_union
public uf_u32_components

section '.text' executable

uf_u32_init:
    test rdi, rdi
    jz .bad
    mov dword [rdi + UF_U32_VALID], 0
    mov r8, [rdi + UF_U32_N]
    test r8, r8
    jz .bad
    mov rax, 0xFFFFFFFF
    cmp r8, rax
    ja .bad
    mov r9, [rdi + UF_U32_PARENT]
    test r9, r9
    jz .bad
    mov r10, [rdi + UF_U32_SIZE]
    test r10, r10
    jz .bad
    cmp r9, r10
    je .bad
    xor ecx, ecx
.loop:
    cmp rcx, r8
    jae .done
    mov [r9 + rcx*4], ecx
    mov dword [r10 + rcx*4], 1
    inc rcx
    jmp .loop
.done:
    mov [rdi + UF_U32_COMPONENTS], r8
    mov dword [rdi + UF_U32_VALID], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

uf_u32_find:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + UF_U32_VALID], 1
    jne .bad
    cmp rsi, [rdi + UF_U32_N]
    jae .bad
    mov r8, [rdi + UF_U32_PARENT]
    mov r9, [rdi + UF_U32_N]
    mov rax, rsi
    mov r10, r9
.walk:
    mov ecx, [r8 + rax*4]
    cmp rcx, rax
    je .compress
    cmp rcx, r9
    jae .bad
    mov rax, rcx
    dec r10
    jz .bad
    jmp .walk
.compress:
    ; Path halving: parent[x] = parent[parent[x]].
    mov r11, rax
    mov rcx, rsi
.halve:
    mov edx, [r8 + rcx*4]
    cmp rdx, rcx
    je .out
    mov r10d, [r8 + rdx*4]
    mov [r8 + rcx*4], r10d
    mov rcx, rdx
    jmp .halve
.out:
    mov rax, r11
    ret
.bad:
    mov rax, -1
    ret

uf_u32_union:
    test rdi, rdi
    jz .invalid
    cmp dword [rdi + UF_U32_VALID], 1
    jne .invalid
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call uf_u32_find
    cmp rax, -1
    je .bad_pop
    mov rbp, rax
    mov rdi, rbx
    mov rsi, r13
    call uf_u32_find
    cmp rax, -1
    je .bad_pop
    cmp rbp, rax
    je .same
    mov r8, [rbx + UF_U32_SIZE]
    mov r9, [rbx + UF_U32_PARENT]
    mov r10d, [r8 + rbp*4]
    mov r11d, [r8 + rax*4]
    cmp r10d, r11d
    jae .first_bigger
    ; Attach rbp under rax.
    mov [r9 + rbp*4], eax
    add [r8 + rax*4], r10d
    jmp .merged
.first_bigger:
    mov [r9 + rax*4], ebp
    add [r8 + rbp*4], r11d
.merged:
    dec qword [rbx + UF_U32_COMPONENTS]
    xor eax, eax
    jmp .out
.same:
    mov eax, UF_U32_SAME
    jmp .out
.bad_pop:
    mov eax, UF_U32_EINVAL
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, UF_U32_EINVAL
    ret

uf_u32_components:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + UF_U32_VALID], 1
    jne .bad
    mov rax, [rdi + UF_U32_COMPONENTS]
    ret
.bad:
    mov rax, -1
    ret

; Independent union-find tests.
format ELF64
use64
include '../lib/containers/union_find_u32.inc'
extrn uf_u32_init
extrn uf_u32_find
extrn uf_u32_union
extrn uf_u32_components

section '.text' executable
public _start
_start:
    cld
    ; Context fields are caller-owned.
    lea rax, [ctx]
    mov qword [rax + UF_U32_N], 6
    lea rcx, [parent]
    mov [rax + UF_U32_PARENT], rcx
    lea rcx, [sizes]
    mov [rax + UF_U32_SIZE], rcx
    lea rdi, [ctx]
    call uf_u32_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx]
    call uf_u32_components
    cmp rax, 6
    jne fail1

    lea rdi, [ctx]
    xor esi, esi
    mov esi, 0
    mov edx, 1
    call uf_u32_union
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 2
    call uf_u32_union
    test eax, eax
    jnz fail2
    ; Already joined.
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 2
    call uf_u32_union
    cmp eax, UF_U32_SAME
    jne fail2
    lea rdi, [ctx]
    call uf_u32_components
    cmp rax, 4
    jne fail2

    ; Path with three nodes and a compressed find.
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 4
    call uf_u32_union
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    mov esi, 4
    mov edx, 5
    call uf_u32_union
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    mov esi, 5
    call uf_u32_find
    cmp rax, -1
    je fail3
    mov r12, rax
    lea rdi, [ctx]
    mov esi, 3
    call uf_u32_find
    cmp rax, r12
    jne fail3
    lea rdi, [ctx]
    call uf_u32_components
    cmp rax, 2
    jne fail3

    ; Invalid element and null context.
    lea rdi, [ctx]
    mov esi, 6
    call uf_u32_find
    cmp rax, -1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0
    mov edx, 6
    call uf_u32_union
    cmp eax, UF_U32_EINVAL
    jne fail4
    xor edi, edi
    call uf_u32_components
    cmp rax, -1
    jne fail4

    ; Reinitialization resets the structure.
    lea rdi, [ctx]
    call uf_u32_init
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    call uf_u32_components
    cmp rax, 6
    jne fail5

    ; Empty context and aliased arrays are rejected.
    lea rax, [ctx2]
    mov qword [rax + UF_U32_N], 0
    lea rcx, [parent2]
    mov [rax + UF_U32_PARENT], rcx
    lea rcx, [sizes2]
    mov [rax + UF_U32_SIZE], rcx
    lea rdi, [ctx2]
    call uf_u32_init
    test eax, eax
    jz fail6
    lea rax, [ctx2]
    mov qword [rax + UF_U32_N], 2
    lea rcx, [parent2]
    mov [rax + UF_U32_PARENT], rcx
    mov [rax + UF_U32_SIZE], rcx
    lea rdi, [ctx2]
    call uf_u32_init
    test eax, eax
    jz fail6

    mov eax, 60
    xor edi, edi
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 64
ctx:  rb UF_U32_CTX_SIZE
ctx2: rb UF_U32_CTX_SIZE
parent:  rd 6
sizes:   rd 6
parent2: rd 2
sizes2:  rd 2

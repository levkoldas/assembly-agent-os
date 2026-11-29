; indexed_heap_u64.asm - indexed binary min-heap with decrease-key.

format ELF64
use64

include 'indexed_heap_u64.inc'

public indexed_heap_init
public indexed_heap_push
public indexed_heap_pop
public indexed_heap_decrease
public indexed_heap_peek
public indexed_heap_count

section '.text' executable

indexed_heap_init:
    test rdi, rdi
    jz .bad
    mov dword [rdi + IHEAP_U64_VALID], 0
    mov r8, [rdi + IHEAP_U64_CAP]
    test r8, r8
    jz .bad
    mov r9, [rdi + IHEAP_U64_N]
    test r9, r9
    jz .bad
    mov r10, [rdi + IHEAP_U64_KEYS]
    test r10, r10
    jz .bad
    mov r11, [rdi + IHEAP_U64_VALUES]
    test r11, r11
    jz .bad
    mov rax, [rdi + IHEAP_U64_POSITIONS]
    test rax, rax
    jz .bad
    cmp r10, r11
    je .bad
    cmp r10, rax
    je .bad
    cmp r11, rax
    je .bad
    mov qword [rdi + IHEAP_U64_COUNT], 0
    mov dword [rdi + IHEAP_U64_VALID], 1
    mov rdi, rax
    mov rcx, r9
    xor eax, eax
    rep stosd
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; indexed_heap_push(rdi=ctx, rsi=key, edx=value)
indexed_heap_push:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + IHEAP_U64_VALID], 1
    jne .bad
    cmp rdx, [rdi + IHEAP_U64_N]
    jae .bad
    mov r8, [rdi + IHEAP_U64_COUNT]
    cmp r8, [rdi + IHEAP_U64_CAP]
    jae .bad
    mov r9, [rdi + IHEAP_U64_POSITIONS]
    cmp dword [r9 + rdx*4], 0
    jne .bad
    push rbp
    push rbx
    mov rbp, rdi
    mov r10, [rbp + IHEAP_U64_KEYS]
    mov r11, [rbp + IHEAP_U64_VALUES]
    mov rax, r8                     ; insertion index
    mov [r10 + rax*8], rsi
    mov [r11 + rax*4], edx
    lea ecx, [eax + 1]
    mov [r9 + rdx*4], ecx
.sift:
    test rax, rax
    jz .place
    lea rcx, [rax - 1]
    shr rcx, 1
    mov rdi, [r10 + rcx*8]
    cmp rdi, rsi
    jbe .place
    mov [r10 + rax*8], rdi
    mov ebx, [r11 + rcx*4]
    mov [r11 + rax*4], ebx
    lea edi, [eax + 1]
    mov [r9 + rbx*4], edi
    mov rax, rcx
    jmp .sift
.place:
    mov [r10 + rax*8], rsi
    mov [r11 + rax*4], edx
    lea ecx, [eax + 1]
    mov [r9 + rdx*4], ecx
    inc qword [rbp + IHEAP_U64_COUNT]
    xor eax, eax
    pop rbx
    pop rbp
    ret
.bad:
    mov eax, 1
    ret

; indexed_heap_pop(rdi=ctx, rsi=key_out, rdx=value_out)
indexed_heap_pop:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + IHEAP_U64_VALID], 1
    jne .bad
    mov r8, [rdi + IHEAP_U64_COUNT]
    test r8, r8
    jz .bad
    mov r9, [rdi + IHEAP_U64_KEYS]
    mov r10, [rdi + IHEAP_U64_VALUES]
    mov r11, [rdi + IHEAP_U64_POSITIONS]
    mov rax, [r9]
    mov ecx, [r10]
    test rsi, rsi
    jz .no_key_out
    mov [rsi], rax
.no_key_out:
    test rdx, rdx
    jz .no_value_out
    mov [rdx], ecx
.no_value_out:
    mov dword [r11 + rcx*4], 0
    dec r8
    mov [rdi + IHEAP_U64_COUNT], r8
    jz .success
    push rbp
    push rbx
    mov rbp, rdi
    mov rsi, [r9 + r8*8]            ; last key
    mov edx, [r10 + r8*4]           ; last value
    xor eax, eax
.down:
    lea rcx, [rax + rax + 1]
    cmp rcx, r8
    jae .place
    mov ebx, [r10 + rcx*4]
    lea rdi, [rcx + 1]
    cmp rdi, r8
    jae .have_child
    mov edi, [r9 + rdi*8]
    cmp rdi, [r9 + rcx*8]
    jae .have_child
    inc rcx
    mov ebx, [r10 + rcx*4]
.have_child:
    cmp rsi, [r9 + rcx*8]
    jbe .place
    mov rdi, [r9 + rcx*8]
    mov [r9 + rax*8], rdi
    mov [r10 + rax*4], ebx
    lea edi, [eax + 1]
    mov [r11 + rbx*4], edi
    mov rax, rcx
    jmp .down
.place:
    mov [r9 + rax*8], rsi
    mov [r10 + rax*4], edx
    lea ecx, [eax + 1]
    mov [r11 + rdx*4], ecx
    pop rbx
    pop rbp
.success:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; indexed_heap_decrease(rdi=ctx, rsi=new_key, rdx=value)
indexed_heap_decrease:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + IHEAP_U64_VALID], 1
    jne .bad
    cmp rdx, [rdi + IHEAP_U64_N]
    jae .bad
    mov r9, [rdi + IHEAP_U64_POSITIONS]
    mov eax, [r9 + rdx*4]
    test eax, eax
    jz .bad
    dec eax
    push rbp
    push rbx
    mov rbp, rdi
    mov r10, [rbp + IHEAP_U64_KEYS]
    mov r11, [rbp + IHEAP_U64_VALUES]
    cmp rsi, [r10 + rax*8]
    jae .bad_pop
    mov [r10 + rax*8], rsi
.sift:
    test rax, rax
    jz .place
    lea rcx, [rax - 1]
    shr rcx, 1
    mov rdi, [r10 + rcx*8]
    cmp rdi, rsi
    jbe .place
    mov [r10 + rax*8], rdi
    mov ebx, [r11 + rcx*4]
    mov [r11 + rax*4], ebx
    lea edi, [eax + 1]
    mov [r9 + rbx*4], edi
    mov rax, rcx
    jmp .sift
.place:
    mov [r10 + rax*8], rsi
    mov [r11 + rax*4], edx
    lea ecx, [eax + 1]
    mov [r9 + rdx*4], ecx
    xor eax, eax
    pop rbx
    pop rbp
    ret
.bad_pop:
    mov eax, 1
    pop rbx
    pop rbp
    ret
.bad:
    mov eax, 1
    ret

; indexed_heap_peek(rdi=ctx, rsi=key_out, rdx=value_out)
indexed_heap_peek:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + IHEAP_U64_VALID], 1
    jne .bad
    cmp qword [rdi + IHEAP_U64_COUNT], 0
    je .bad
    mov r8, [rdi + IHEAP_U64_KEYS]
    mov r8, [r8]
    test rsi, rsi
    jz .no_key
    mov [rsi], r8
.no_key:
    mov r9, [rdi + IHEAP_U64_VALUES]
    mov r9d, [r9]
    test rdx, rdx
    jz .no_value
    mov [rdx], r9d
.no_value:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

indexed_heap_count:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + IHEAP_U64_VALID], 1
    jne .bad
    mov rax, [rdi + IHEAP_U64_COUNT]
    ret
.bad:
    mov rax, -1
    ret

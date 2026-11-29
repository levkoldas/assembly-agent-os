; Independent indexed min-heap tests.
format ELF64
use64
include '../lib/containers/indexed_heap_u64.inc'
extrn indexed_heap_init
extrn indexed_heap_push
extrn indexed_heap_pop
extrn indexed_heap_decrease
extrn indexed_heap_peek
extrn indexed_heap_count

section '.text' executable
public _start
_start:
    cld
    lea rax, [ctx]
    mov qword [rax + IHEAP_U64_CAP], 8
    mov qword [rax + IHEAP_U64_N], 8
    lea rcx, [keys]
    mov [rax + IHEAP_U64_KEYS], rcx
    lea rcx, [values]
    mov [rax + IHEAP_U64_VALUES], rcx
    lea rcx, [positions]
    mov [rax + IHEAP_U64_POSITIONS], rcx
    lea rdi, [ctx]
    call indexed_heap_init
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    mov esi, 5
    xor edx, edx
    call indexed_heap_push
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 1
    call indexed_heap_push
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 8
    mov edx, 2
    call indexed_heap_push
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 3
    call indexed_heap_push
    test eax, eax
    jnz fail2

    ; Duplicate value is rejected.
    lea rdi, [ctx]
    mov esi, 9
    mov edx, 2
    call indexed_heap_push
    test eax, eax
    jz fail2

    lea rdi, [ctx]
    call indexed_heap_count
    cmp rax, 4
    jne fail2

    ; Ascending extraction: 1/3, 3/1, 5/0, 8/2.
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail3
    cmp qword [out_key], 1
    jne fail3
    cmp dword [out_value], 3
    jne fail3
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail3
    cmp qword [out_key], 3
    jne fail3
    cmp dword [out_value], 1
    jne fail3
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail3
    cmp qword [out_key], 5
    jne fail3
    cmp dword [out_value], 0
    jne fail3
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail3
    cmp qword [out_key], 8
    jne fail3
    cmp dword [out_value], 2
    jne fail3

    ; Empty pop is an error.
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jz fail3

    ; Decrease-key: insert 10/4 and 7/5, lower 7 to 2.
    lea rdi, [ctx]
    mov esi, 10
    mov edx, 4
    call indexed_heap_push
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    mov esi, 7
    mov edx, 5
    call indexed_heap_push
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    mov esi, 2
    mov edx, 5
    call indexed_heap_decrease
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_peek
    test eax, eax
    jnz fail4
    cmp qword [out_key], 2
    jne fail4
    cmp dword [out_value], 5
    jne fail4
    ; Increasing a key through decrease is rejected.
    lea rdi, [ctx]
    mov esi, 9
    mov edx, 5
    call indexed_heap_decrease
    test eax, eax
    jz fail4
    ; Absent value is rejected.
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 7
    call indexed_heap_decrease
    test eax, eax
    jz fail4
    ; Extract 2/5, 7? value5 key2 then 10/4.
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail4
    cmp qword [out_key], 2
    jne fail4
    lea rdi, [ctx]
    lea rsi, [out_key]
    lea rdx, [out_value]
    call indexed_heap_pop
    test eax, eax
    jnz fail4
    cmp qword [out_key], 10
    jne fail4
    cmp dword [out_value], 4
    jne fail4

    ; Capacity exhaustion is explicit.
    lea rax, [ctx2]
    mov qword [rax + IHEAP_U64_CAP], 2
    mov qword [rax + IHEAP_U64_N], 3
    lea rcx, [keys2]
    mov [rax + IHEAP_U64_KEYS], rcx
    lea rcx, [values2]
    mov [rax + IHEAP_U64_VALUES], rcx
    lea rcx, [positions2]
    mov [rax + IHEAP_U64_POSITIONS], rcx
    lea rdi, [ctx2]
    call indexed_heap_init
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov esi, 1
    xor edx, edx
    call indexed_heap_push
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov esi, 2
    mov edx, 1
    call indexed_heap_push
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov esi, 3
    mov edx, 2
    call indexed_heap_push
    test eax, eax
    jz fail5
    lea rdi, [ctx2]
    call indexed_heap_count
    cmp rax, 2
    jne fail5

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 64
ctx:  rb IHEAP_U64_SIZE
ctx2: rb IHEAP_U64_SIZE
keys:    rq 8
values:  rd 8
positions: rd 8
keys2:   rq 2
values2: rd 3
positions2: rd 3
out_key: rq 1
out_value: rd 1

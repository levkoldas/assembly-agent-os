; Independent dynamic segment-tree tests.
format ELF64
use64
include '../lib/sequence/segment_tree_u64.inc'
extrn seg_u64_build
extrn seg_u64_add
extrn seg_u64_sum
extrn seg_u64_min
extrn seg_u64_max

section '.text' executable
public _start
_start:
    cld
    lea rax, [ctx]
    mov qword [rax + SEG_U64_N], 5
    mov qword [rax + SEG_U64_CAP], 8
    lea rcx, [tree_sum]
    mov [rax + SEG_U64_SUM], rcx
    lea rcx, [tree_min]
    mov [rax + SEG_U64_MIN], rcx
    lea rcx, [tree_max]
    mov [rax + SEG_U64_MAX], rcx
    lea rdi, [ctx]
    lea rsi, [input]
    call seg_u64_build
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    xor esi, esi
    mov edx, 5
    lea rcx, [out_value]
    call seg_u64_sum
    test eax, eax
    jnz fail2
    cmp qword [out_value], 14
    jne fail2
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 5
    lea rcx, [out_value]
    call seg_u64_min
    test eax, eax
    jnz fail2
    cmp qword [out_value], 1
    jne fail2
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 5
    lea rcx, [out_value]
    call seg_u64_max
    test eax, eax
    jnz fail2
    cmp qword [out_value], 5
    jne fail2

    ; Subrange [1,4): 1,4,1 -> sum 6, min 1, max 4.
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 4
    lea rcx, [out_value]
    call seg_u64_sum
    test eax, eax
    jnz fail3
    cmp qword [out_value], 6
    jne fail3
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 4
    lea rcx, [out_value]
    call seg_u64_max
    test eax, eax
    jnz fail3
    cmp qword [out_value], 4
    jne fail3

    ; Point add: index 2 becomes 6.
    lea rdi, [ctx]
    mov esi, 2
    mov edx, 2
    call seg_u64_add
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 5
    lea rcx, [out_value]
    call seg_u64_sum
    test eax, eax
    jnz fail4
    cmp qword [out_value], 16
    jne fail4
    lea rdi, [ctx]
    mov esi, 2
    mov edx, 3
    lea rcx, [out_value]
    call seg_u64_min
    test eax, eax
    jnz fail4
    cmp qword [out_value], 6
    jne fail4
    lea rdi, [ctx]
    mov esi, 2
    mov edx, 3
    lea rcx, [out_value]
    call seg_u64_max
    test eax, eax
    jnz fail4
    cmp qword [out_value], 6
    jne fail4

    ; Invalid ranges, index and capacity.
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 3
    lea rcx, [out_value]
    call seg_u64_sum
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 6
    lea rcx, [out_value]
    call seg_u64_max
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    mov esi, 5
    mov edx, 1
    call seg_u64_add
    test eax, eax
    jz fail5

    lea rax, [ctx2]
    mov qword [rax + SEG_U64_N], 9
    mov qword [rax + SEG_U64_CAP], 8
    lea rcx, [tree2]
    mov [rax + SEG_U64_SUM], rcx
    lea rcx, [tree2 + 128]
    mov [rax + SEG_U64_MIN], rcx
    lea rcx, [tree2 + 256]
    mov [rax + SEG_U64_MAX], rcx
    lea rdi, [ctx2]
    lea rsi, [input]
    call seg_u64_build
    test eax, eax
    jz fail5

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

section '.rodata' align 16
input: dq 3,1,4,1,5

section '.bss' writeable align 64
ctx:  rb SEG_U64_SIZE
ctx2: rb SEG_U64_SIZE
tree_sum: rq 16
tree_min: rq 16
tree_max: rq 16
tree2:    rq 48
out_value: rq 1

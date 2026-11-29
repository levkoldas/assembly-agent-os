; Independent Fenwick tree test against a simple array model.
format ELF64
use64
include '../lib/containers/fenwick_u64.inc'
extrn fw_init
extrn fw_add
extrn fw_prefix
extrn fw_find

N = 200
section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [tree]
    mov edx, N
    call fw_init
    test eax, eax
    jnz fail1
    ; add weights 1..N with wrapping values
    xor ebx, ebx
.add:
    cmp ebx, N
    jae .added
    lea eax, [rbx + 1]
    and eax, 7
    inc eax
    movzx eax, al
    mov [ref + rbx*8], rax
    mov rdx, rax
    lea rdi, [ctx]
    mov esi, ebx
    call fw_add
    test eax, eax
    jnz fail2
    inc ebx
    jmp .add
.added:
    ; prefix checks at every boundary
    xor ebx, ebx
    xor r12, r12
.prefix:
    cmp ebx, N + 1
    jae .prefix_done
    lea rdi, [ctx]
    mov esi, ebx
    call fw_prefix
    cmp rax, r12
    jne fail3
    cmp ebx, N
    jae .prefix_next
    add r12, [ref + rbx*8]
.prefix_next:
    inc ebx
    jmp .prefix
.prefix_done:
    ; total and find_by_order boundaries
    mov r13, r12
    mov rdx, 0
    lea rdi, [ctx]
    call fw_find
    test rax, rax
    jnz fail4
    ; target = total-1 -> last index
    mov rdx, r13
    dec rdx
    lea rdi, [ctx]
    call fw_find
    cmp rax, N - 1
    jne fail5
    ; target = total -> n
    mov rdx, r13
    lea rdi, [ctx]
    call fw_find
    cmp rax, N
    jne fail6
    ; out of range add
    lea rdi, [ctx]
    mov esi, N
    mov rdx, 1
    call fw_add
    cmp eax, 1
    jne fail7
    ; spot-check arbitrary prefix
    mov ebx, 137
    xor r12, r12
    xor ecx, ecx
.sum:
    cmp ecx, ebx
    jae .sum_done
    add r12, [ref + rcx*8]
    inc ecx
    jmp .sum
.sum_done:
    lea rdi, [ctx]
    mov esi, ebx
    call fw_prefix
    cmp rax, r12
    jne fail8
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall
section '.bss' writeable align 16
ctx:    rb FW_SIZE
tree:   rb (N + 1) * 8
ref:    rb N * 8
result: rd 1

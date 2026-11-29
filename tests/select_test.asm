; Independent exact-kth tests against stable sorting.

format ELF64
use64

include '../lib/sequence/select_u64.inc'
include '../lib/sequence/sort_u64.inc'
extrn select_u64
extrn stable_merge_sort_u64

MAXN = 256
WORKSPACE_SIZE = 4096

section '.text' executable
public _start
_start:
    cld

    ; Invalid n and k.
    lea rdi, [master]
    xor esi, esi
    xor edx, edx
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    cmp eax, SEL_EINVAL
    jne fail1

    lea rdi, [master]
    mov esi, 4
    mov edx, 4
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    cmp eax, SEL_EINVAL
    jne fail2

    ; Null pointers.
    xor edi, edi
    mov esi, 4
    xor edx, edx
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    cmp eax, SEL_EINVAL
    jne fail3

    ; Insufficient workspace for n > 5.
    lea rdi, [master]
    mov esi, 20
    xor edx, edx
    lea rcx, [selected]
    lea r8, [work]
    xor r9d, r9d
    call select_u64
    cmp eax, SEL_EWORK
    jne fail4

    ; n <= 5 needs no workspace.
    lea rdi, [master]
    mov esi, 5
    mov edx, 2
    lea rcx, [selected]
    xor r8d, r8d
    xor r9d, r9d
    call select_u64
    cmp eax, SEL_OK
    jne fail5

    ; Randomised cases.
    mov rax, 0xa54ff53a5f1d36f1
    mov [seed], rax
    mov r15d, 2000
.random:
    call random_u64
    xor edx, edx
    mov ecx, MAXN
    div rcx
    inc rdx
    mov r12, rdx                  ; n
    call random_u64
    xor edx, edx
    mov rcx, r12
    div rcx
    mov r13, rdx                  ; k

    xor ebx, ebx
.fill_master:
    cmp rbx, r12
    jae .filled
    call random_u64
    mov [master + rbx*8], rax
    inc rbx
    jmp .fill_master
.filled:
    ; Copy master to vals and sortbuf.
    lea rdi, [master]
    lea rsi, [vals]
    lea rdx, [sortbuf]
    mov rcx, r12
.copy:
    test rcx, rcx
    jz .run
    mov rax, [rdi]
    mov [rsi], rax
    mov [rdx], rax
    add rdi, 8
    add rsi, 8
    add rdx, 8
    dec rcx
    jmp .copy
.run:
    lea rdi, [vals]
    mov rsi, r12
    mov rdx, r13
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    test eax, eax
    jnz fail6

    lea rdi, [sortbuf]
    mov rsi, r12
    lea rdx, [scratch]
    call stable_merge_sort_u64
    test eax, eax
    jnz fail7

    mov rax, [selected]
    cmp rax, [sortbuf + r13*8]
    jne fail8
    dec r15
    jnz .random

    ; Duplicate-heavy array: every rank.
    mov r12, 200
    xor ebx, ebx
.dups:
    cmp rbx, r12
    jae .dups_ready
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [master + rbx*8], rdx
    inc rbx
    jmp .dups
.dups_ready:
    xor r13, r13
.dup_k:
    cmp r13, r12
    jae .done
    lea rdi, [master]
    lea rsi, [vals]
    lea rdx, [sortbuf]
    mov rcx, r12
.dup_copy:
    test rcx, rcx
    jz .dup_run
    mov rax, [rdi]
    mov [rsi], rax
    mov [rdx], rax
    add rdi, 8
    add rsi, 8
    add rdx, 8
    dec rcx
    jmp .dup_copy
.dup_run:
    lea rdi, [vals]
    mov rsi, r12
    mov rdx, r13
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    test eax, eax
    jnz fail9
    lea rdi, [sortbuf]
    mov rsi, r12
    lea rdx, [scratch]
    call stable_merge_sort_u64
    test eax, eax
    jnz fail10
    mov rax, [selected]
    cmp rax, [sortbuf + r13*8]
    jne fail11
    inc r13
    jmp .dup_k

.done:
    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
fail9:  mov eax, 9
        jmp exit
fail10: mov eax, 10
        jmp exit
fail11: mov eax, 11
exit:
    mov edi, eax
    mov eax, 60
    syscall

random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
master: rb MAXN*8
vals: rb MAXN*8
sortbuf: rb MAXN*8
scratch: rb MAXN*8
work: rb WORKSPACE_SIZE
selected: rq 1

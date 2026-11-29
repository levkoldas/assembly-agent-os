; Independent galloping-intersection tests against the linear merge form.

format ELF64
use64

include '../lib/sequence/sorted_set_u32.inc'
extrn sorted_intersect_u32
extrn sorted_intersect_gallop_u32

MAXN = 200
CAP = 256

section '.text' executable
public _start
_start:
    cld

    ; Build a sorted odd table for the skewed test.
    xor ebx, ebx
.big_fill:
    cmp ebx, 100
    jae .big_done
    lea eax, [rbx*2 + 1]
    mov [big + rbx*4], eax
    inc ebx
    jmp .big_fill
.big_done:

    ; Fixed overlap.
    lea rdi, [a_fixed]
    mov esi, 4
    lea rdx, [b_fixed]
    mov ecx, 4
    lea r8, [res1]
    mov r9d, CAP
    call sorted_intersect_gallop_u32
    cmp rax, 2
    jne fail1
    cmp dword [res1], 3
    jne fail1
    cmp dword [res1 + 4], 5
    jne fail1

    ; Skewed sets: one large, one tiny.
    lea rdi, [a_fixed]
    mov esi, 4
    lea rdx, [big]
    mov ecx, 100
    lea r8, [res1]
    mov r9d, CAP
    call sorted_intersect_gallop_u32
    mov [count1], rax
    lea rdi, [a_fixed]
    mov esi, 4
    lea rdx, [big]
    mov ecx, 100
    lea r8, [res2]
    mov r9d, CAP
    call sorted_intersect_u32
    cmp rax, [count1]
    jne fail2
    call compare_results
    test eax, eax
    jnz fail2

    ; Capacity failure leaves output untouched.
    mov dword [res1], 0xDEADBEEF
    lea rdi, [a_fixed]
    mov esi, 4
    lea rdx, [b_fixed]
    mov ecx, 4
    lea r8, [res1]
    mov r9d, 1
    call sorted_intersect_gallop_u32
    cmp rax, -1
    jne fail3
    cmp dword [res1], 0xDEADBEEF
    jne fail3

    ; Null output with nonzero capacity.
    lea rdi, [a_fixed]
    mov esi, 4
    lea rdx, [b_fixed]
    mov ecx, 4
    xor r8d, r8d
    mov r9d, 1
    call sorted_intersect_gallop_u32
    cmp rax, -1
    jne fail4

    ; Random increasing sets of varying sizes.
    mov rax, 0x13198a2e03707344
    mov [seed], rax
    mov r15d, 500
.random:
    call random_u64
    xor edx, edx
    mov ecx, MAXN + 1
    div rcx
    mov r12, rdx                  ; na
    call random_u64
    xor edx, edx
    mov ecx, MAXN + 1
    div rcx
    mov r13, rdx                  ; nb
    mov rdi, r12
    lea rsi, [a_set]
    call make_sized
    mov rdi, r13
    lea rsi, [b_set]
    call make_sized
    ; Merge form.
    lea rdi, [a_set]
    mov rsi, r12
    lea rdx, [b_set]
    mov rcx, r13
    lea r8, [res1]
    mov r9d, CAP
    call sorted_intersect_u32
    cmp rax, -1
    je fail5
    mov [count1], rax
    ; Galloping form.
    lea rdi, [a_set]
    mov rsi, r12
    lea rdx, [b_set]
    mov rcx, r13
    lea r8, [res2]
    mov r9d, CAP
    call sorted_intersect_gallop_u32
    cmp rax, -1
    je fail5
    cmp rax, [count1]
    jne fail5
    mov rbp, rax
    xor ebx, ebx
.compare:
    cmp rbx, rbp
    jae .next_trial
    mov eax, [res1 + rbx*4]
    cmp eax, [res2 + rbx*4]
    jne fail5
    inc rbx
    jmp .compare
.next_trial:
    dec r15
    jnz .random

    xor edi, edi
    mov eax, 60
    syscall

; Fill A_set with n values. rdi=n, rsi=array.
make_sized:
    mov rcx, rdi
    xor ebx, ebx
    xor r8d, r8d                  ; value
.loop:
    cmp rbx, rcx
    jae .done
    call random_u64
    xor edx, edx
    mov edi, 9
    div rdi
    add r8d, edx
    inc r8d
    mov [rsi + rbx*4], r8d
    inc rbx
    jmp .loop
.done:
    ret

compare_results:
    mov rcx, rax
    xor ebx, ebx
.loop:
    cmp rbx, rcx
    jae .ok
    mov eax, [res1 + rbx*4]
    cmp eax, [res2 + rbx*4]
    jne .bad
    inc rbx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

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
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata'
a_fixed: dd 1, 3, 5, 7
b_fixed: dd 2, 3, 5, 9

section '.data' writeable
seed: dq 0
count1: rq 1

section '.bss' writeable align 16
a_set: rb MAXN*4
b_set: rb MAXN*4
res1: rb CAP*4
res2: rb CAP*4
big: rb 100*4

; Independent stable u64 sort tests against insertion-sort reference.
format ELF64
use64
include '../lib/sequence/sort_u64.inc'
extrn stable_merge_sort_u64
extrn radix_sort_u64

section '.text' executable
public _start
_start:
    cld
    lea r12, [sizes]
    xor r15d, r15d
.case:
    mov r13, [r12 + r15*8]
    cmp r13, -1
    je .done
    lea rdi, [input]
    mov rsi, r13
    call fill_random
    ; copies for each algorithm and reference
    lea rsi, [input]
    lea rdi, [merge_vals]
    mov rcx, r13
    rep movsq
    lea rsi, [input]
    lea rdi, [radix_vals]
    mov rcx, r13
    rep movsq
    lea rsi, [input]
    lea rdi, [ref_vals]
    mov rcx, r13
    rep movsq
    lea rdi, [merge_vals]
    mov rsi, r13
    lea rdx, [merge_scratch]
    call stable_merge_sort_u64
    test eax, eax
    jnz fail1
    lea rdi, [radix_vals]
    mov rsi, r13
    lea rdx, [radix_scratch]
    call radix_sort_u64
    test eax, eax
    jnz fail2
    lea rdi, [ref_vals]
    mov rsi, r13
    call insertion_sort
    ; compare both
    lea rsi, [merge_vals]
    lea rdi, [ref_vals]
    mov rcx, r13
    xor eax, eax
    repe cmpsq
    jne fail3
    lea rsi, [radix_vals]
    lea rdi, [ref_vals]
    mov rcx, r13
    xor eax, eax
    repe cmpsq
    jne fail4
    inc r15d
    jmp .case
.done:
    ; n = 1 allows a null scratch
    lea rdi, [input]
    mov esi, 1
    xor edx, edx
    call stable_merge_sort_u64
    test eax, eax
    jnz fail5
    lea rdi, [input]
    mov esi, 1
    xor edx, edx
    call radix_sort_u64
    test eax, eax
    jnz fail5
    ; n >= 2 requires a distinct scratch
    lea rdi, [input]
    mov esi, 10
    xor edx, edx
    call stable_merge_sort_u64
    cmp eax, SORT_EINVAL
    jne fail5
    lea rdi, [input]
    mov esi, 10
    lea rdx, [input]
    call radix_sort_u64
    cmp eax, SORT_EINVAL
    jne fail5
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

; fill_random: rdi array, rsi n
fill_random:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rax, 0x123456789ABCDEF1
    xor ecx, ecx
.loop:
    cmp rcx, r12
    jae .done
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov rdx, rax
    test rcx, 3
    jnz .store
    and edx, 0xFFFF                 ; duplicate-friendly small keys
.store:
    mov [rbx + rcx*8], rdx
    inc rcx
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; insertion_sort: rdi array, rsi n
insertion_sort:
    mov rcx, 1
.outer:
    cmp rcx, rsi
    jae .done
    mov rax, [rdi + rcx*8]          ; key
    mov rdx, rcx
.inner:
    test rdx, rdx
    jz .place
    mov r8, [rdi + rdx*8 - 8]
    cmp r8, rax
    jbe .place
    mov [rdi + rdx*8], r8
    dec rdx
    jmp .inner
.place:
    mov [rdi + rdx*8], rax
    inc rcx
    jmp .outer
.done:
    ret

section '.rodata' align 16
sizes: dq 0,1,2,3,10,31,100,257,-1

section '.bss' writeable align 64
input: rb 4096
merge_vals: rb 4096
radix_vals: rb 4096
ref_vals: rb 4096
merge_scratch: rb 4096
radix_scratch: rb 4096
result: rd 1

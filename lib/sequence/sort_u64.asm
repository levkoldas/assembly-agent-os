; sort_u64.asm - stable bottom-up mergesort and LSD radix sort for u64.
;
; Pure library: caller owns the input and scratch arrays.

format ELF64
use64

include 'sort_u64.inc'

public stable_merge_sort_u64
public radix_sort_u64

section '.text' executable

; stable_merge_sort_u64: rdi values, rsi n, rdx scratch -> eax 0/1
stable_merge_sort_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 2
    jb .ok
    test rdx, rdx
    jz .bad
    cmp rdx, rdi
    je .bad
    mov r13, rdx
    mov r14, 1                       ; run width
    mov r15, rbx                     ; source
    mov rbp, r13                     ; destination
.pass:
    cmp r14, r12
    jae .passes_done
    xor r8d, r8d                     ; left
.run:
    cmp r8, r12
    jae .run_done
    mov r9, r8
    add r9, r14                      ; mid
    cmp r9, r12
    jbe .mid_ok
    mov r9, r12
.mid_ok:
    mov r10, r9
    add r10, r14                     ; right
    cmp r10, r12
    jbe .right_ok
    mov r10, r12
.right_ok:
    mov r11, r8                      ; i
    mov rdx, r9                      ; j
    mov rcx, r8                      ; k
.merge:
    cmp r11, r9
    jae .copy_right
    cmp rdx, r10
    jae .copy_left
    mov rax, [r15 + r11*8]
    cmp rax, [r15 + rdx*8]
    ja .take_right
    mov [rbp + rcx*8], rax
    inc r11
    inc rcx
    jmp .merge
.take_right:
    mov rax, [r15 + rdx*8]
    mov [rbp + rcx*8], rax
    inc rdx
    inc rcx
    jmp .merge
.copy_left:
    cmp r11, r9
    jae .run_advance
    mov rax, [r15 + r11*8]
    mov [rbp + rcx*8], rax
    inc r11
    inc rcx
    jmp .copy_left
.copy_right:
    cmp rdx, r10
    jae .run_advance
    mov rax, [r15 + rdx*8]
    mov [rbp + rcx*8], rax
    inc rdx
    inc rcx
    jmp .copy_right
.run_advance:
    mov r8, r10
    jmp .run
.run_done:
    xchg r15, rbp
    shl r14, 1
    jmp .pass
.passes_done:
    cmp r15, rbx
    je .ok
    mov rsi, r15
    mov rdi, rbx
    mov rcx, r12
    rep movsq
.ok:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, SORT_EINVAL
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; radix_sort_u64: rdi values, rsi n, rdx scratch -> eax 0/1
radix_sort_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 1024
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 2
    jb .ok
    test rdx, rdx
    jz .bad
    cmp rdx, rdi
    je .bad
    mov r13, rdx
    mov r15, rbx                     ; source
    mov rbp, r13                     ; destination
    xor r14d, r14d                   ; shift
.pass:
    cmp r14d, 64
    jae .passes_done
    ; zero counts
    mov rdi, rsp
    xor eax, eax
    mov ecx, 256
    rep stosd
    ; count buckets
    xor ecx, ecx
.count:
    cmp rcx, r12
    jae .prefix
    mov rax, [r15 + rcx*8]
    mov edx, ecx
    mov ecx, r14d
    shr rax, cl
    mov ecx, edx
    and eax, 255
    inc dword [rsp + rax*4]
    inc rcx
    jmp .count
.prefix:
    ; exclusive prefix sums in place: counts become offsets
    xor eax, eax
    xor ecx, ecx
.sum:
    cmp ecx, 256
    jae .distribute
    mov edx, [rsp + rcx*4]
    mov [rsp + rcx*4], eax
    add eax, edx
    inc ecx
    jmp .sum
.distribute:
    xor ecx, ecx
.dloop:
    cmp rcx, r12
    jae .pass_done
    mov rax, [r15 + rcx*8]
    mov edx, ecx
    mov ecx, r14d
    shr rax, cl
    mov ecx, edx
    and eax, 255
    mov edx, [rsp + rax*4]
    mov r8, [r15 + rcx*8]
    mov [rbp + rdx*8], r8
    inc dword [rsp + rax*4]
    inc rcx
    jmp .dloop
.pass_done:
    xchg r15, rbp
    add r14d, 8
    jmp .pass
.passes_done:
    cmp r15, rbx
    je .ok
    mov rsi, r15
    mov rdi, rbx
    mov rcx, r12
    rep movsq
.ok:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, SORT_EINVAL
.ret:
    add rsp, 1024
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

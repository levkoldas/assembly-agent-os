; kmp_u8.asm - Knuth-Morris-Pratt exact byte search.

format ELF64
use64

include 'kmp_u8.inc'

public kmp_u8_search

section '.text' executable

kmp_u8_search:
    test rdi, rdi
    jz .bad
    mov r8, [rdi + KMP_LENGTH]
    mov r9, [rdi + KMP_PLEN]
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    cmp qword [rdi + KMP_TEXT], 0
    je .bad
    cmp qword [rdi + KMP_PATTERN], 0
    je .bad
    cmp qword [rdi + KMP_PREFIX], 0
    je .bad
    mov r10, [rdi + KMP_OFFSETS]
    mov r11, [rdi + KMP_CAP]
    test r11, r11
    jz .bad
    test r10, r10
    jz .bad
    cmp r9, r8
    ja .no_match                    ; no match possible

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + KMP_TEXT]
    mov r13, [rbx + KMP_LENGTH]
    mov r14, [rbx + KMP_PATTERN]
    mov r15, [rbx + KMP_PLEN]
    mov rbp, [rbx + KMP_PREFIX]

    ; Prefix table: pi[0] = 0.
    mov dword [rbp], 0
    mov ecx, 1                      ; i
    xor edx, edx                    ; length
.ploop:
    cmp rcx, r15
    jae .scan_start
    movzx eax, byte [r14 + rcx]
    cmp al, [r14 + rdx]
    je .pextend
    test rdx, rdx
    jz .pzero
    mov edx, [rbp + rdx*4 - 4]
    jmp .ploop
.pzero:
    mov dword [rbp + rcx*4], 0
    inc rcx
    jmp .ploop
.pextend:
    inc rdx
    mov [rbp + rcx*4], edx
    inc rcx
    jmp .ploop

.scan_start:
    xor r8d, r8d                    ; text index
    xor r9d, r9d                    ; matched length
    xor r10d, r10d                  ; match count
.sloop:
    cmp r8, r13
    jae .complete
    movzx eax, byte [r12 + r8]
    cmp al, [r14 + r9]
    je .extend
    test r9, r9
    jz .advance
    mov r9d, [rbp + r9*4 - 4]
    jmp .sloop
.extend:
    inc r9
    inc r8
    cmp r9, r15
    jne .sloop
    ; Match ending at r8.
    cmp r10, [rbx + KMP_CAP]
    jae .full
    mov rax, r8
    sub rax, r15
    mov rdx, [rbx + KMP_OFFSETS]
    mov [rdx + r10*8], rax
    inc r10
    mov r9d, [rbp + r15*4 - 4]
    jmp .sloop
.advance:
    inc r8
    jmp .sloop

.complete:
    mov [rbx + KMP_COUNT], r10
    xor eax, eax
    jmp .out
.full:
    mov [rbx + KMP_COUNT], r10
    mov eax, KMP_EFULL
    jmp .out
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, KMP_EINVAL
    ret
.no_match:
    mov qword [rdi + KMP_COUNT], 0
    xor eax, eax
    ret

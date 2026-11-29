include 'sat_u32.inc'

format ELF64
use64

section '.text' executable

public sat_u32_build
public sat_u32_rect

; rdi=src, rsi=w, rdx=h, rcx=dst, r8=stride
sat_u32_build:
    test rdi, rdi
    jz .invalid
    test rcx, rcx
    jz .invalid
    test rsi, rsi
    jz .invalid
    test rdx, rdx
    jz .invalid
    lea rax, [rsi + 1]
    cmp r8, rax
    jb .invalid

    push r12
    push r13
    push r14

    ; Zero the first table row (stride entries).
    xor r9d, r9d
.zero_row:
    cmp r9, r8
    jae .rows
    mov qword [rcx + r9 * 8], 0
    inc r9
    jmp .zero_row

.rows:
    xor r9d, r9d                     ; y
.row:
    cmp r9, rdx
    jae .ok
    mov r11, r9
    imul r11, r8
    shl r11, 3
    add r11, rcx                     ; previous table row
    lea r10, [r9 + 1]
    imul r10, r8
    shl r10, 3
    add r10, rcx                     ; current table row
    mov qword [r10], 0
    xor r12d, r12d                   ; row prefix sum
    xor r13d, r13d                   ; x
.col:
    cmp r13, rsi
    jae .next_row
    mov rax, r9
    imul rax, rsi
    add rax, r13
    mov eax, [rdi + rax * 4]
    add r12, rax
    jc .overflow
    lea r14, [r13 + 1]
    mov rax, [r11 + r14 * 8]
    add rax, r12
    jc .overflow
    mov [r10 + r14 * 8], rax
    inc r13
    jmp .col
.next_row:
    inc r9
    jmp .row

.ok:
    xor eax, eax
    jmp .done
.invalid:
    mov eax, SAT_EINVAL
    ret
.overflow:
    mov eax, SAT_EOVERFLOW
.done:
    pop r14
    pop r13
    pop r12
    ret

; rdi=sat, rsi=stride, rdx=x0, rcx=y0, r8=x1, r9=y1
sat_u32_rect:
    push r12
    mov rax, rcx
    imul rax, rsi
    add rax, rdx
    mov r10, [rdi + rax * 8]         ; A
    mov rax, rcx
    imul rax, rsi
    add rax, r8
    mov r11, [rdi + rax * 8]         ; B
    mov rax, r9
    imul rax, rsi
    add rax, rdx
    mov r12, [rdi + rax * 8]         ; C
    mov rax, r9
    imul rax, rsi
    add rax, r8
    mov rax, [rdi + rax * 8]         ; D
    sub rax, r11
    sub rax, r12
    add rax, r10
    pop r12
    ret

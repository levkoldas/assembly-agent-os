include 'pyramid_f32.inc'
include 'downsample2_f32.inc'

format ELF64
use64

section '.text' executable

public pyramid_build_f32
extrn downsample2_f32

; rdi=ctx
pyramid_build_f32:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + PY_BASE]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + PY_WIDTH]
    test rcx, rcx
    jz .invalid
    mov rdx, [rdi + PY_HEIGHT]
    test rdx, rdx
    jz .invalid
    mov rsi, [rdi + PY_LEVEL_PTRS]
    test rsi, rsi
    jz .invalid
    mov r8, [rdi + PY_LEVEL_CAP]
    test r8, r8
    jz .invalid
    mov r9, [rdi + PY_SCRATCH]
    test r9, r9
    jz .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi                     ; context
    mov r13, rax                     ; previous level data
    mov r14, rcx                     ; current width
    mov r15, rdx                     ; current height
    mov rbp, rsi                     ; level pointers
    mov rbx, r8                      ; capacity
    mov [rbp], r13
    mov qword [r12 + PY_LEVEL_COUNT], 1
    mov rax, [r12 + PY_ARENA]
    mov [rsp + 24], rax               ; next reduced-level storage

.level:
    cmp r14, 1
    jne .reduce
    cmp r15, 1
    je .done
.reduce:
    mov rax, [r12 + PY_LEVEL_COUNT]
    cmp rax, rbx
    jae .done
    mov r10, r14
    inc r10
    shr r10, 1                       ; w2
    mov r11, r15
    inc r11
    shr r11, 1                       ; h2
    mov [rsp + 8], r10
    mov [rsp + 16], r11

    mov rdx, [rsp + 24]
    test rdx, rdx
    jz .invalid_pop
    mov [rsp], rdx                   ; destination data
    mov [rbp + rax * 8], rdx

    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, [rsp]
    mov r8, r10
    mov r9, [r12 + PY_SCRATCH]
    call downsample2_f32
    test eax, eax
    jnz .done

    mov rdx, [rsp]                   ; this level's data
    mov rax, [rsp + 8]
    imul rax, [rsp + 16]
    shl rax, 2
    add rax, rdx
    mov r13, rdx                     ; previous level for next iteration
    mov r14, [rsp + 8]
    mov r15, [rsp + 16]
    mov [rsp + 24], rax               ; advance packed arena
    mov rax, [r12 + PY_LEVEL_COUNT]
    inc rax
    mov [r12 + PY_LEVEL_COUNT], rax
    jmp .level

.invalid_pop:
    mov eax, PY_EINVAL
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.done:
    xor eax, eax
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, PY_EINVAL
    ret

include 'downsample2_f32.inc'

format ELF64
use64

section '.rodata' align 16
ds_w1: dd 0x3d800000
ds_w4: dd 0x3e800000
ds_w6: dd 0x3ec00000

section '.text' executable

public downsample2_f32

macro DS_HORIZ_TAP off, weight {
    mov rax, r10
    add rax, off
    xor edx, edx
    test rax, rax
    cmovs rax, rdx
    mov rdx, r13
    dec rdx
    cmp rax, rdx
    cmovg rax, rdx
    movss xmm1, [r11 + rax * 4]
    mulss xmm1, [weight]
    addss xmm0, xmm1
}

macro DS_VERT_TAP off, weight {
    mov rax, r10
    add rax, off
    xor edx, edx
    test rax, rax
    cmovs rax, rdx
    mov rdx, r14
    dec rdx
    cmp rax, rdx
    cmovg rax, rdx
    mov rdx, [rsp]
    imul rax, rdx
    add rax, r9
    movss xmm1, [rbp + rax * 4]
    mulss xmm1, [weight]
    addss xmm0, xmm1
}

; rdi=src, rsi=w, rdx=h, rcx=dst, r8=dst_stride, r9=scratch
downsample2_f32:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    test rdx, rdx
    jz .invalid
    test rcx, rcx
    jz .invalid
    test r9, r9
    jz .invalid
    mov rax, rsi
    inc rax
    shr rax, 1
    cmp r8, rax
    jb .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    mov rax, r13
    inc rax
    shr rax, 1
    mov [rsp], rax                     ; w2
    mov rax, r14
    inc rax
    shr rax, 1
    mov [rsp + 8], rax                 ; h2

    ; Horizontal pass: src (h rows) -> scratch (h rows of w2).
    xor r8d, r8d
.h_row:
    cmp r8, r14
    jae .v_start
    mov rax, r8
    imul rax, r13
    shl rax, 2
    lea r11, [r12 + rax]               ; source row
    mov rax, r8
    imul rax, [rsp]
    shl rax, 2
    lea rcx, [rbp + rax]               ; scratch row
    xor r9d, r9d
.h_col:
    cmp r9, [rsp]
    jae .h_next
    lea r10, [r9 + r9]                 ; source center
    xorps xmm0, xmm0
    DS_HORIZ_TAP -2, ds_w1
    DS_HORIZ_TAP -1, ds_w4
    DS_HORIZ_TAP 0, ds_w6
    DS_HORIZ_TAP 1, ds_w4
    DS_HORIZ_TAP 2, ds_w1
    movss [rcx + r9 * 4], xmm0
    inc r9
    jmp .h_col
.h_next:
    inc r8
    jmp .h_row

.v_start:
    xor r8d, r8d
.v_row:
    cmp r8, [rsp + 8]
    jae .ok
    mov rax, r8
    imul rax, rbx
    shl rax, 2
    lea r11, [r15 + rax]               ; destination row
    lea r10, [r8 + r8]                 ; scratch center row
    xor r9d, r9d
.v_col:
    cmp r9, [rsp]
    jae .v_next
    xorps xmm0, xmm0
    DS_VERT_TAP -2, ds_w1
    DS_VERT_TAP -1, ds_w4
    DS_VERT_TAP 0, ds_w6
    DS_VERT_TAP 1, ds_w4
    DS_VERT_TAP 2, ds_w1
    movss [r11 + r9 * 4], xmm0
    inc r9
    jmp .v_col
.v_next:
    inc r8
    jmp .v_row

.ok:
    xor eax, eax
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, DS_EINVAL
    ret

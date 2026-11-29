include 'segment_split_i32.inc'
include 'pairwise_segment_intersections.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_split_at_intersections
extrn hpoint_cmp_xy

macro BUILD_PT dst, xoff, yoff {
    movsxd rax, dword [rbx + xoff]
    mov [rsp + dst + 0], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + dst + 8], rdx
    movsxd rax, dword [rbx + yoff]
    mov [rsp + dst + 16], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + dst + 24], rdx
    mov qword [rsp + dst + 32], 1
    mov qword [rsp + dst + 40], 0
}

macro COPY48 dst, src {
    mov rax, [rsp + src + 0]
    mov [rsp + dst + 0], rax
    mov rax, [rsp + src + 8]
    mov [rsp + dst + 8], rax
    mov rax, [rsp + src + 16]
    mov [rsp + dst + 16], rax
    mov rax, [rsp + src + 24]
    mov [rsp + dst + 24], rax
    mov rax, [rsp + src + 32]
    mov [rsp + dst + 32], rax
    mov rax, [rsp + src + 40]
    mov [rsp + dst + 40], rax
}

; u32 segment_split_at_intersections(SPL *ctx)
segment_split_at_intersections:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + SPL_COUNT]
    mov rcx, 0xffffffff
    cmp rax, rcx
    ja .invalid
    test rax, rax
    jz .count_ok
    cmp qword [rdi + SPL_SEGMENTS], 0
    je .invalid
.count_ok:
    mov rax, [rdi + SPL_INT_COUNT]
    cmp rax, rcx
    ja .invalid
    test rax, rax
    jz .ints_ok
    cmp qword [rdi + SPL_INTERSECTIONS], 0
    je .invalid
.ints_ok:
    mov rax, [rdi + SPL_OUT]
    test rax, rax
    jz .invalid
    cmp qword [rdi + SPL_OUT_CAP], 0
    je .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 200
    mov r12, rdi
    mov qword [r12 + SPL_OUT_COUNT], 0
    xor r13d, r13d

.outer:
    cmp r13, [r12 + SPL_COUNT]
    jae .done
    mov rax, r13
    shl rax, 4
    add rax, [r12 + SPL_SEGMENTS]
    mov rbx, rax

    BUILD_PT 0, 0, 4
    BUILD_PT 48, 8, 12
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 48]
    call hpoint_cmp_xy
    test eax, eax
    jz .next_outer
    jl .ordered
    ; swap start/end
    mov rax, [rsp + 0]
    mov rdx, [rsp + 48]
    mov [rsp + 0], rdx
    mov [rsp + 48], rax
    mov rax, [rsp + 8]
    mov rdx, [rsp + 56]
    mov [rsp + 8], rdx
    mov [rsp + 56], rax
    mov rax, [rsp + 16]
    mov rdx, [rsp + 64]
    mov [rsp + 16], rdx
    mov [rsp + 64], rax
    mov rax, [rsp + 24]
    mov rdx, [rsp + 72]
    mov [rsp + 24], rdx
    mov [rsp + 72], rax
    mov rax, [rsp + 32]
    mov rdx, [rsp + 80]
    mov [rsp + 32], rdx
    mov [rsp + 80], rax
    mov rax, [rsp + 40]
    mov rdx, [rsp + 88]
    mov [rsp + 40], rdx
    mov [rsp + 88], rax
.ordered:
    COPY48 96, 0
    xor r14d, r14d

.piece:
    COPY48 144, 48              ; best = end
    xor ebp, ebp                ; changed = false
    xor r15d, r15d
.scan:
    cmp r15, [r12 + SPL_INT_COUNT]
    jae .emit
    mov rax, r15
    shl rax, 6
    add rax, [r12 + SPL_INTERSECTIONS]
    cmp dword [rax + PWI_STATUS], 1
    jne .scan_next
    cmp dword [rax + PWI_A], r13d
    je .belongs
    cmp dword [rax + PWI_B], r13d
    jne .scan_next
.belongs:
    lea rdi, [rax + PWI_POINT]
    lea rsi, [rsp + 96]
    call hpoint_cmp_xy
    test eax, eax
    jle .scan_next
    mov rax, r15
    shl rax, 6
    add rax, [r12 + SPL_INTERSECTIONS]
    lea rdi, [rax + PWI_POINT]
    lea rsi, [rsp + 144]
    call hpoint_cmp_xy
    test eax, eax
    jge .scan_next
    mov rax, r15
    shl rax, 6
    add rax, [r12 + SPL_INTERSECTIONS]
    lea rsi, [rax + PWI_POINT]
    lea rdi, [rsp + 144]
    mov ecx, 6
    rep movsq
    mov ebp, 1
.scan_next:
    inc r15
    jmp .scan

.emit:
    mov rcx, [r12 + SPL_OUT_COUNT]
    cmp rcx, [r12 + SPL_OUT_CAP]
    jae .full
    mov rax, rcx
    imul rax, SS_SIZE
    add rax, [r12 + SPL_OUT]
    mov [rax + SS_SEG], r13d
    mov [rax + SS_PIECE], r14d
    mov dword [rax + SS_RESERVED], 0
    lea rsi, [rsp + 96]
    lea rdi, [rax + SS_START]
    mov ecx, 6
    rep movsq
    lea rsi, [rsp + 144]
    lea rdi, [rax + SS_END]
    mov ecx, 6
    rep movsq
    inc qword [r12 + SPL_OUT_COUNT]
    inc r14
    test ebp, ebp
    jz .next_outer
    COPY48 96, 144
    jmp .piece

.next_outer:
    inc r13
    jmp .outer

.done:
    xor eax, eax
    jmp .exit
.full:
    mov eax, 1
.exit:
    add rsp, 200
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, 3
    ret

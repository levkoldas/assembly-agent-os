include 'natural_loop_u32.inc'

format ELF64
use64

section '.text' executable

public natural_loop_work_bytes
public natural_loop_u32

; natural_loop_work_bytes(rdi=n, rsi=edges) -> rax
natural_loop_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shl rax, 1
    jc .bad
    add rax, rsi
    jc .bad
    inc rax
    jc .bad
    shl rax, 2
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; natural_loop_u32(rdi=ctx, esi=source, edx=header)
natural_loop_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + NL_N]
    test r13, r13
    jz .bad
    mov rax, 0xffffffff
    cmp r13, rax
    ja .bad
    mov rdi, [r12 + NL_ROOT]
    cmp rdi, r13
    jae .bad
    mov r14, [r12 + NL_ROW]
    mov r15, [r12 + NL_COL]
    mov rbx, [r12 + NL_IDOM]
    mov rbp, [r12 + NL_WORK]
    mov r8, [r12 + NL_BITMAP]
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r8, r8
    jz .bad
    mov esi, esi
    mov edx, edx
    mov [rsp + 0], rsi
    mov [rsp + 8], rdx
    mov [rsp + 48], r8
    cmp rsi, r13
    jae .bad
    cmp rdx, r13
    jae .bad

    mov rax, r13
    add rax, 7
    jc .bad
    shr rax, 3
    mov [rsp + 16], rax
    cmp [r12 + NL_BITMAP_BYTES], rax
    jb .ebitmap

    mov eax, [r14 + r13*4]
    mov [rsp + 40], rax
    mov rcx, r13
    shl rcx, 1
    jc .bad
    add rcx, rax
    jc .bad
    inc rcx
    jc .bad
    shl rcx, 2
    jc .bad
    cmp [r12 + NL_WORK_BYTES], rcx
    jb .ework

    ; Follow the immediate-dominator chain from source to header.
    mov rax, [rsp + 0]
    mov r9, r13
.dom:
    cmp rax, [rsp + 8]
    je .back
    cmp rax, rdi
    je .notback
    mov eax, [rbx + rax*4]
    cmp eax, 0xffffffff
    je .notback
    cmp rax, r13
    jae .bad
    dec r9
    jz .bad
    jmp .dom

.back:
    mov rax, [rsp + 8]
    mov r9d, [r14 + rax*4]
    mov r10d, [r14 + rax*4 + 4]
.edge_scan:
    cmp r9d, r10d
    jae .notback
    mov eax, [r15 + r9*4]
    cmp rax, [rsp + 0]
    je .edge_ok
    inc r9d
    jmp .edge_scan
.edge_ok:
    ; pred_ptr = 0
    mov rdi, rbp
    mov rcx, r13
    inc rcx
    xor eax, eax
    cld
    rep stosd

    xor r8d, r8d
.count_u:
    cmp r8, r13
    jae .prefix
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.count_e:
    cmp r9d, r10d
    jae .count_next
    mov eax, [r15 + r9*4]
    cmp rax, r13
    jae .bad
    mov rdx, rbp
    inc dword [rdx + rax*4 + 4]
    inc r9d
    jmp .count_e
.count_next:
    inc r8
    jmp .count_u

.prefix:
    mov r8, 1
.prefix_loop:
    cmp r8, r13
    ja .prefix_done
    mov eax, [rbp + r8*4 - 4]
    add [rbp + r8*4], eax
    inc r8
    jmp .prefix_loop
.prefix_done:
    lea rbx, [rbp + r13*4 + 4]
    mov rax, [rsp + 40]
    lea r12, [rbx + rax*4]
    mov rdi, r12
    mov rsi, rbp
    mov rcx, r13
    rep movsd

    xor r8d, r8d
.fill_u:
    cmp r8, r13
    jae .built
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.fill_e:
    cmp r9d, r10d
    jae .fill_next
    mov eax, [r15 + r9*4]
    cmp rax, r13
    jae .bad
    mov edx, [r12 + rax*4]
    inc dword [r12 + rax*4]
    mov [rbx + rdx*4], r8d
    inc r9d
    jmp .fill_e
.fill_next:
    inc r8
    jmp .fill_u

.built:
    mov rax, [rsp + 40]
    lea r15, [rbx + rax*4]
    mov [rsp + 24], r15
    mov rdi, [rsp + 48]
    mov rcx, [rsp + 16]
    xor eax, eax
    rep stosb

    mov r8, [rsp + 48]
    mov rdi, [rsp + 8]
    call .set_bit
    mov rax, [rsp + 0]
    cmp rax, [rsp + 8]
    je .ok
    mov rdi, rax
    call .set_bit
    mov r15, [rsp + 24]
    xor r14d, r14d
    mov eax, [rsp + 0]
    mov [r15], eax
    mov r14, 1

.traverse:
    test r14, r14
    jz .ok
    dec r14
    mov eax, [r15 + r14*4]
    mov esi, [rbp + rax*4]
    mov r12d, [rbp + rax*4 + 4]
.preds:
    cmp rsi, r12
    jae .traverse
    mov r11d, [rbx + rsi*4]
    inc rsi
    mov rdi, r11
    call .test_bit
    jc .preds
    mov rdi, r11
    call .set_bit
    mov [r15 + r14*4], r11d
    inc r14
    jmp .preds

.set_bit:
    mov rax, rdi
    mov rcx, rdi
    shr rax, 3
    and ecx, 7
    movzx edx, byte [r8 + rax]
    bts edx, ecx
    mov [r8 + rax], dl
    ret

.test_bit:
    mov rax, rdi
    mov rcx, rdi
    shr rax, 3
    and ecx, 7
    movzx edx, byte [r8 + rax]
    bt edx, ecx
    ret

.ok:
    xor eax, eax
    jmp .out
.ework:
    mov eax, NL_EWORK
    jmp .out
.ebitmap:
    mov eax, NL_EBITMAP
    jmp .out
.notback:
    mov eax, NL_ENOTBACK
    jmp .out
.bad:
    mov eax, NL_EINVAL
.out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

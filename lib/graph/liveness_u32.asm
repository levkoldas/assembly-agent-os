include 'liveness_u32.inc'

format ELF64
use64

section '.text' executable

public liveness_work_bytes
public liveness_u32

; liveness_work_bytes(rdi=n, rsi=E) -> rax
liveness_work_bytes:
    test rdi, rdi
    jz .zero
    mov rax, rdi
    mov rcx, rax
    shl rcx, 3
    jc .bad
    add rax, rcx
    jc .bad
    mov rdx, rsi
    shl rdx, 2
    jc .bad
    add rax, rdx
    jc .bad
    add rax, 4
    jc .bad
    ret
.zero:
    xor eax, eax
    ret
.bad:
    xor eax, eax
    ret

; liveness_u32(rdi=context)
liveness_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 136
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + LIVE_N]
    test r13, r13
    jz .ok
    mov rax, 0xffffffff
    cmp r13, rax
    ja .bad
    mov r14, [r12 + LIVE_ROW]
    mov r15, [r12 + LIVE_COL]
    mov rcx, [r12 + LIVE_USE]
    mov [rsp + 56], rcx
    mov rcx, [r12 + LIVE_DEF]
    mov [rsp + 64], rcx
    mov rcx, [r12 + LIVE_IN]
    mov [rsp + 40], rcx
    mov rcx, [r12 + LIVE_OUT]
    mov [rsp + 48], rcx
    mov rbx, [r12 + LIVE_WORK]
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    cmp qword [rsp + 56], 0
    je .bad
    cmp qword [rsp + 64], 0
    je .bad
    cmp qword [rsp + 40], 0
    je .bad
    cmp qword [rsp + 48], 0
    je .bad
    test rbx, rbx
    jz .bad

    mov rax, r13
    add rax, 63
    jc .bad
    shr rax, 6
    mov [rsp + 32], rax

    mov eax, [r14 + r13*4]
    mov [rsp + 128], rax
    mov rcx, r13
    mov rdx, rcx
    shl rdx, 3
    jc .bad
    add rcx, rdx
    jc .bad
    mov rdx, rax
    shl rdx, 2
    jc .bad
    add rcx, rdx
    jc .bad
    add rcx, 4
    jc .bad
    cmp [r12 + LIVE_WORK_BYTES], rcx
    jb .ework

    mov [rsp + 0], rbx
    lea rax, [rbx + r13*4 + 4]
    mov [rsp + 8], rax
    mov rcx, [rsp + 128]
    lea rax, [rax + rcx*4]
    mov [rsp + 16], rax
    lea rax, [rax + r13*4]
    mov [rsp + 24], rax

    mov rdi, rbx
    mov rcx, r13
    inc rcx
    xor eax, eax
    cld
    rep stosd

    xor r9d, r9d
.count_u:
    cmp r9, r13
    jae .prefix
    mov r10d, [r14 + r9*4]
    mov r11d, [r14 + r9*4 + 4]
.count_e:
    cmp r10d, r11d
    jae .count_next
    mov eax, [r15 + r10*4]
    cmp rax, r13
    jae .bad
    mov rdx, [rsp + 0]
    inc dword [rdx + rax*4 + 4]
    inc r10d
    jmp .count_e
.count_next:
    inc r9
    jmp .count_u

.prefix:
    mov rdx, [rsp + 0]
    mov r8, 1
.prefix_loop:
    cmp r8, r13
    ja .prefix_done
    mov eax, [rdx + r8*4 - 4]
    add [rdx + r8*4], eax
    inc r8
    jmp .prefix_loop
.prefix_done:
    mov rdi, [rsp + 16]
    mov rsi, [rsp + 0]
    mov rcx, r13
    rep movsd

    xor r9d, r9d
.fill_u:
    cmp r9, r13
    jae .built
    mov r10d, [r14 + r9*4]
    mov r11d, [r14 + r9*4 + 4]
.fill_e:
    cmp r10d, r11d
    jae .fill_next
    mov eax, [r15 + r10*4]
    mov rdx, [rsp + 16]
    mov ecx, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdx, [rsp + 8]
    mov [rdx + rcx*4], r9d
    inc r10d
    jmp .fill_e
.fill_next:
    inc r9
    jmp .fill_u

.built:
    mov rdi, [rsp + 48]
    mov rcx, r13
    imul rcx, [rsp + 32]
    jo .bad
    xor eax, eax
    rep stosq

    mov rdi, [rsp + 40]
    mov rsi, [rsp + 56]
    mov rcx, r13
    imul rcx, [rsp + 32]
    rep movsq

    mov rdi, [rsp + 16]
    xor ecx, ecx
.init_queue:
    cmp rcx, r13
    jae .queue_done
    mov [rdi + rcx*4], ecx
    mov rdx, [rsp + 24]
    mov byte [rdx + rcx], 1
    inc rcx
    jmp .init_queue
.queue_done:
    mov qword [rsp + 88], 0
    mov qword [rsp + 96], 0
    mov [rsp + 112], r13

.work:
    cmp qword [rsp + 112], 0
    je .mask
    mov rcx, [rsp + 88]
    mov rdx, [rsp + 16]
    mov eax, [rdx + rcx*4]
    mov [rsp + 80], rax
    inc rcx
    cmp rcx, r13
    jb .head_ok
    xor ecx, ecx
.head_ok:
    mov [rsp + 88], rcx
    dec qword [rsp + 112]
    mov rdx, [rsp + 24]
    mov byte [rdx + rax], 0

    mov qword [rsp + 72], 0
    mov eax, [r14 + rax*4]
    mov r12d, eax
    mov ecx, [rsp + 80]
    mov ebp, [r14 + rcx*4 + 4]
    mov rbx, rcx
    imul rbx, [rsp + 32]
    xor esi, esi
.words:
    cmp rsi, [rsp + 32]
    jae .words_done
    xor edi, edi
    mov rcx, r12
.succ:
    cmp rcx, rbp
    jae .succ_done
    mov eax, [r15 + rcx*4]
    mov edx, eax
    imul rdx, [rsp + 32]
    add rdx, rsi
    mov r8, [rsp + 40]
    or rdi, [r8 + rdx*8]
    inc rcx
    jmp .succ
.succ_done:
    mov rdx, rbx
    add rdx, rsi
    mov r8, [rsp + 48]
    cmp rdi, [r8 + rdx*8]
    je .out_same
    mov [r8 + rdx*8], rdi
    mov qword [rsp + 72], 1
.out_same:
    mov r9, [rsp + 56]
    mov r9, [r9 + rdx*8]
    mov r10, [rsp + 64]
    mov r10, [r10 + rdx*8]
    not r10
    and rdi, r10
    or rdi, r9
    mov r8, [rsp + 40]
    cmp rdi, [r8 + rdx*8]
    je .in_same
    mov [r8 + rdx*8], rdi
    mov qword [rsp + 72], 1
.in_same:
    inc rsi
    jmp .words
.words_done:
    cmp qword [rsp + 72], 0
    je .work

    mov rax, [rsp + 80]
    mov rdx, [rsp + 0]
    mov r8d, [rdx + rax*4]
    mov r9d, [rdx + rax*4 + 4]
    mov rcx, r8
.push_preds:
    cmp rcx, r9
    jae .work
    mov rdx, [rsp + 8]
    mov eax, [rdx + rcx*4]
    mov rdx, [rsp + 24]
    cmp byte [rdx + rax], 0
    jne .push_next
    mov byte [rdx + rax], 1
    mov rdx, [rsp + 16]
    mov r8, [rsp + 96]
    mov [rdx + r8*4], eax
    inc r8
    cmp r8, r13
    jb .tail_ok
    xor r8d, r8d
.tail_ok:
    mov [rsp + 96], r8
    inc qword [rsp + 112]
.push_next:
    inc rcx
    jmp .push_preds

.mask:
    mov rcx, r13
    and ecx, 63
    jz .ok
    mov rax, 1
    shl rax, cl
    dec rax
    mov [rsp + 104], rax
    xor esi, esi
.mask_loop:
    cmp rsi, r13
    jae .ok
    mov rdx, rsi
    imul rdx, [rsp + 32]
    add rdx, [rsp + 32]
    dec rdx
    mov r8, [rsp + 40]
    and [r8 + rdx*8], rax
    mov r8, [rsp + 48]
    and [r8 + rdx*8], rax
    inc rsi
    jmp .mask_loop

.ok:
    xor eax, eax
    jmp .out
.ework:
    mov eax, LIVE_EWORK
    jmp .out
.bad:
    mov eax, LIVE_EINVAL
.out:
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

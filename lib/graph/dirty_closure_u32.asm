include 'dirty_closure_u32.inc'

format ELF64
use64

section '.text' executable

public dirty_work_bytes
public dirty_closure_u32

; dirty_work_bytes(rdi=n) -> rax
dirty_work_bytes:
    mov rax, rdi
    shl rax, 2
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; dirty_closure_u32(rdi=context)
dirty_closure_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + DC_N]
    test r13, r13
    jz .ok
    mov rax, 0xffffffff
    cmp r13, rax
    ja .bad
    mov r14, [r12 + DC_ROW]
    mov r15, [r12 + DC_COL]
    mov rbx, [r12 + DC_CHANGED]
    mov rbp, [r12 + DC_DIRTY]
    mov r8, [r12 + DC_WORK]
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
    mov rax, r13
    add rax, 7
    jc .bad
    shr rax, 3
    mov [rsp + 0], rax
    cmp [r12 + DC_BITMAP_BYTES], rax
    jb .bad
    mov rax, r13
    shl rax, 2
    jc .bad
    cmp [r12 + DC_WORK_BYTES], rax
    jb .ework

    mov rdi, rbp
    mov rcx, [rsp + 0]
    xor eax, eax
    cld
    rep stosb

    xor r9d, r9d
    xor r10d, r10d
.scan:
    cmp r9, r13
    jae .bfs_start
    mov rax, r9
    mov rdx, r9
    shr rdx, 3
    mov ecx, eax
    and ecx, 7
    movzx esi, byte [rbx + rdx]
    mov eax, 1
    shl eax, cl
    test esi, eax
    jz .scan_next
    or [rbp + rdx], al
    mov [r8 + r10*4], r9d
    inc r10d
.scan_next:
    inc r9
    jmp .scan

.bfs_start:
    xor r9d, r9d
.bfs:
    cmp r9d, r10d
    jae .ok
    mov eax, [r8 + r9*4]
    mov edx, [r14 + rax*4]
    mov ebx, [r14 + rax*4 + 4]
.edge:
    cmp edx, ebx
    jae .bfs_next
    mov esi, [r15 + rdx*4]
    cmp rsi, r13
    jae .bad
    mov rdi, rsi
    shr rdi, 3
    mov eax, esi
    and eax, 7
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    test [rbp + rdi], al
    jnz .edge_next
    or [rbp + rdi], al
    mov [r8 + r10*4], esi
    inc r10d
.edge_next:
    inc edx
    jmp .edge
.bfs_next:
    inc r9d
    jmp .bfs

.ok:
    xor eax, eax
    jmp .out
.ework:
    mov eax, DC_EWORK
    jmp .out
.bad:
    mov eax, DC_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

include 'parallel_copy_u32.inc'

format ELF64
use64

section '.text' executable

public parallel_copy_work_bytes
public parallel_copy_u32

; parallel_copy_work_bytes(rdi=ncopies, rsi=nregs) -> rax
parallel_copy_work_bytes:
    test rdi, rdi
    jz .zero
    mov rcx, rdi
    shl rcx, 2
    jc .bad
    add rcx, rdi
    jc .bad
    mov rdx, rsi
    shl rdx, 2
    jc .bad
    add rcx, rdx
    jc .bad
    mov rax, rcx
    ret
.zero:
    xor eax, eax
    ret
.bad:
    xor eax, eax
    ret

; parallel_copy_u32(rdi=context)
parallel_copy_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    test r12, r12
    jz .bad0
    mov r13, [r12 + PC_N]
    mov r14, [r12 + PC_NREGS]
    mov r15d, [r12 + PC_SCRATCH]
    mov r8, [r12 + PC_OUT]
    mov r9, [r12 + PC_CAP]
    xor r10d, r10d
    mov qword [r12 + PC_OUT_COUNT], 0
    test r13, r13
    jz .ok
    test r14, r14
    jz .bad
    cmp r13, r14
    ja .bad
    cmp r15, r14
    jae .bad
    mov rax, [r12 + PC_SRC]
    mov [rsp + 8], rax
    test rax, rax
    jz .bad
    mov rax, [r12 + PC_DST]
    mov [rsp + 16], rax
    test rax, rax
    jz .bad
    test r8, r8
    jz .bad
    mov rbx, [r12 + PC_WORK]
    test rbx, rbx
    jz .bad

    mov rax, r13
    shl rax, 2
    jc .bad
    add rax, r13
    jc .bad
    mov rcx, r14
    shl rcx, 2
    jc .bad
    add rax, rcx
    jc .bad
    cmp [r12 + PC_WORK_BYTES], rax
    jb .ework

    lea rbp, [rbx + r13*4]
    lea rax, [rbp + r14*4]
    mov [rsp + 0], rax

    mov rdi, rbp
    mov rcx, r14
    xor eax, eax
    cld
    rep stosd

    mov rdi, rbx
    mov rsi, [rsp + 8]
    mov rcx, r13
    rep movsd

    mov rdi, [rsp + 0]
    mov rcx, r13
    mov al, 1
    rep stosb

    xor edi, edi
.validate:
    cmp rdi, r13
    jae .ready_outer
    mov eax, [rbx + rdi*4]
    cmp rax, r14
    jae .bad
    cmp rax, r15
    je .bad
    mov rcx, [rsp + 16]
    mov esi, [rcx + rdi*4]
    cmp rsi, r14
    jae .bad
    cmp rsi, r15
    je .bad
    xor ecx, ecx
.dup_dst:
    cmp rcx, rdi
    jae .dup_done
    mov rdx, [rsp + 16]
    cmp [rdx + rcx*4], esi
    je .bad
    inc rcx
    jmp .dup_dst
.dup_done:
    inc dword [rbp + rax*4]
    inc rdi
    jmp .validate

.ready_outer:
    xor edx, edx
    xor edi, edi
.ready_loop:
    cmp rdi, r13
    jae .ready_done
    mov rax, [rsp + 0]
    cmp byte [rax + rdi], 0
    je .ready_next
    mov rcx, [rsp + 16]
    mov esi, [rcx + rdi*4]
    cmp dword [rbp + rsi*4], 0
    jne .ready_next
    mov eax, [rbx + rdi*4]
    cmp r10, r9
    jae .ecap
    mov [r8 + r10*8], esi
    mov [r8 + r10*8 + 4], eax
    inc r10
    mov rax, [rsp + 0]
    mov byte [rax + rdi], 0
    mov eax, [rbx + rdi*4]
    dec dword [rbp + rax*4]
    mov edx, 1
.ready_next:
    inc rdi
    jmp .ready_loop
.ready_done:
    test edx, edx
    jnz .ready_outer

    xor edi, edi
.find_cycle:
    cmp rdi, r13
    jae .ok
    mov rax, [rsp + 0]
    cmp byte [rax + rdi], 0
    jne .cycle
    inc rdi
    jmp .find_cycle

.cycle:
    mov rcx, [rsp + 16]
    mov r11d, [rcx + rdi*4]
    mov eax, [rbx + rdi*4]
    cmp eax, r11d
    je .self_copy
    mov [rsp + 24], rax

    cmp r10, r9
    jae .ecap
    mov [r8 + r10*8], r15d
    mov [r8 + r10*8 + 4], r11d
    inc r10

    xor ecx, ecx
.replace:
    cmp rcx, r13
    jae .replaced
    mov rax, [rsp + 0]
    cmp byte [rax + rcx], 0
    je .replace_next
    mov eax, [rbx + rcx*4]
    cmp eax, r11d
    jne .replace_next
    mov [rbx + rcx*4], r15d
    dec dword [rbp + r11*4]
    inc dword [rbp + r15*4]
.replace_next:
    inc rcx
    jmp .replace
.replaced:
    mov eax, [rsp + 24]
    cmp r10, r9
    jae .ecap
    mov [r8 + r10*8], r11d
    mov [r8 + r10*8 + 4], eax
    inc r10
    mov rax, [rsp + 0]
    mov byte [rax + rdi], 0
    mov eax, [rsp + 24]
    dec dword [rbp + rax*4]
    jmp .ready_outer

.self_copy:
    mov rax, [rsp + 0]
    mov byte [rax + rdi], 0
    mov eax, [rbx + rdi*4]
    dec dword [rbp + rax*4]
    jmp .ready_outer

.ok:
    mov [r12 + PC_OUT_COUNT], r10
    xor eax, eax
    jmp .out
.ecap:
    mov [r12 + PC_OUT_COUNT], r10
    mov eax, PC_ECAP
    jmp .out
.ework:
    mov eax, PC_EWORK
    jmp .out
.bad:
    mov eax, PC_EINVAL
    jmp .out
.bad0:
    mov eax, PC_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

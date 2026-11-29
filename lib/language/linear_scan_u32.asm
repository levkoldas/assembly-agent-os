include 'linear_scan_u32.inc'

format ELF64
use64

section '.text' executable

public linear_scan_work_bytes
public linear_scan_u32

; linear_scan_work_bytes(rdi=n, rsi=nregs) -> rax
linear_scan_work_bytes:
    test rdi, rdi
    jz .zero
    mov rax, rdi
    add rax, rsi
    jc .bad
    shl rax, 2
    jc .bad
    ret
.zero:
    xor eax, eax
    ret
.bad:
    xor eax, eax
    ret

; linear_scan_u32(rdi=context)
linear_scan_u32:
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
    mov r13, [r12 + LS_N]
    mov r14, [r12 + LS_NREGS]
    mov qword [r12 + LS_SPILLS], 0
    test r13, r13
    jz .ok
    mov rax, 0x7fffffff
    cmp r14, rax
    ja .bad
    mov r8, [r12 + LS_START]
    mov r9, [r12 + LS_END]
    mov r10, [r12 + LS_COST]
    mov r11, [r12 + LS_ASSIGN]
    mov r15, [r12 + LS_WORK]
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test r10, r10
    jz .bad
    test r11, r11
    jz .bad
    test r15, r15
    jz .bad

    mov rax, r13
    add rax, r14
    jc .bad
    shl rax, 2
    jc .bad
    cmp [r12 + LS_WORK_BYTES], rax
    jb .ework
    lea rbx, [r15 + r13*4]

    xor esi, esi
    xor edx, edx
.validate:
    cmp rsi, r13
    jae .init_free
    mov eax, [r8 + rsi*4]
    mov ecx, [r9 + rsi*4]
    cmp ecx, eax
    jbe .bad
    test rsi, rsi
    jz .order_ok
    cmp eax, edx
    jb .bad
.order_ok:
    mov edx, eax
    inc rsi
    jmp .validate

.init_free:
    xor ecx, ecx
.free_loop:
    cmp rcx, r14
    jae .free_done
    mov [rbx + rcx*4], ecx
    inc rcx
    jmp .free_loop
.free_done:
    mov rbp, r14
    mov qword [rsp + 0], 0
    mov qword [rsp + 32], 0
    xor esi, esi

.interval:
    cmp rsi, r13
    jae .done
    xor edi, edi
.expire:
    cmp rdi, [rsp + 0]
    jae .expire_done
    mov eax, [r15 + rdi*4]
    mov ecx, [r9 + rax*4]
    cmp ecx, [r8 + rsi*4]
    ja .expire_next
    mov ecx, [r11 + rax*4]
    mov [rbx + rbp*4], ecx
    inc rbp
    mov rcx, rdi
.expire_remove:
    mov rax, [rsp + 0]
    dec rax
    cmp rcx, rax
    jae .expire_removed
    mov eax, [r15 + rcx*4 + 4]
    mov [r15 + rcx*4], eax
    inc rcx
    jmp .expire_remove
.expire_removed:
    dec qword [rsp + 0]
    jmp .expire
.expire_next:
    inc rdi
    jmp .expire

.expire_done:
    test rbp, rbp
    jz .pressure
    dec rbp
    mov eax, [rbx + rbp*4]
    mov [r11 + rsi*4], eax
    mov rcx, [rsp + 0]
    mov [r15 + rcx*4], esi
    inc qword [rsp + 0]
    jmp .next

.pressure:
    mov qword [rsp + 8], -1
    mov dword [rsp + 16], 0
    xor edi, edi
.find_best:
    cmp rdi, [rsp + 0]
    jae .best_found
    mov eax, [r15 + rdi*4]
    mov ecx, [r9 + rax*4]
    cmp ecx, [rsp + 16]
    jbe .find_next
    mov [rsp + 16], ecx
    mov [rsp + 8], rdi
.find_next:
    inc rdi
    jmp .find_best
.best_found:
    mov rdi, [rsp + 8]
    cmp rdi, -1
    je .spill_current
    mov eax, [r15 + rdi*4]
    mov ecx, [r9 + rax*4]
    cmp ecx, [r9 + rsi*4]
    jbe .spill_current
    mov rcx, [r10 + rax*8]
    mov rdx, [r10 + rsi*8]
    cmp rcx, rdx
    jae .spill_current

    mov ecx, [r11 + rax*4]
    mov [rsp + 24], rcx
    mov dword [r11 + rax*4], -1
    inc qword [rsp + 32]
    mov rcx, rdi
.spill_remove:
    mov rax, [rsp + 0]
    dec rax
    cmp rcx, rax
    jae .spill_removed
    mov eax, [r15 + rcx*4 + 4]
    mov [r15 + rcx*4], eax
    inc rcx
    jmp .spill_remove
.spill_removed:
    dec qword [rsp + 0]
    mov rax, [rsp + 24]
    mov [r11 + rsi*4], eax
    mov rcx, [rsp + 0]
    mov [r15 + rcx*4], esi
    inc qword [rsp + 0]
    jmp .next

.spill_current:
    mov dword [r11 + rsi*4], -1
    inc qword [rsp + 32]
.next:
    inc rsi
    jmp .interval

.done:
    mov rax, [rsp + 32]
    mov [r12 + LS_SPILLS], rax
.ok:
    xor eax, eax
    jmp .out
.ework:
    mov eax, LS_EWORK
    jmp .out
.bad:
    mov eax, LS_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

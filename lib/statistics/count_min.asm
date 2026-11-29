; count_min.asm - Count-Min sketch.
;
; Pure library: caller owns the context and counters.

format ELF64
use64

include 'count_min.inc'

public cm_init
public cm_clear
public cm_add
public cm_estimate

section '.text' executable

cm_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    cmp edx, CM_MAX_DEPTH
    ja .bad
    test ecx, ecx
    jz .bad
    lea eax, [rcx - 1]
    test eax, ecx
    jnz .bad
    mov [rdi + CM_COUNTERS], rsi
    mov [rdi + CM_DEPTH], edx
    mov [rdi + CM_WIDTH], ecx
    mov [rdi + CM_MASK], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

cm_clear:
    test rdi, rdi
    jz .bad
    mov rsi, [rdi + CM_COUNTERS]
    test rsi, rsi
    jz .bad
    mov eax, [rdi + CM_DEPTH]
    mov ecx, [rdi + CM_WIDTH]
    imul rax, rcx
    mov rcx, rax
    mov rdi, rsi
    xor eax, eax
    rep stosd
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; cm_add: rdi ctx, rsi key, edx amount -> eax 0/1
cm_add:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    test edx, edx
    jz .ok
    mov rbx, rdi
    mov r12, rsi                      ; key
    mov r13d, edx                     ; amount
    mov r14, [rbx + CM_COUNTERS]
    test r14, r14
    jz .bad
    mov r15d, [rbx + CM_DEPTH]
    xor ebp, ebp
    xor r11d, r11d                    ; saturated flag
.row:
    cmp ebp, r15d
    jae .done
    mov rax, rbp
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    add rax, r12
    call cm_mix
    and eax, [rbx + CM_MASK]
    mov ecx, ebp
    imul ecx, [rbx + CM_WIDTH]
    add ecx, eax
    mov r10d, ecx
    mov eax, [r14 + rcx*4]
    add rax, r13
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    jbe .store
    mov eax, 0xFFFFFFFF
    mov r11d, 1
.store:
    mov [r14 + r10*4], eax
    inc ebp
    jmp .row
.done:
    mov eax, r11d
    jmp .ret
.ok:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; cm_estimate: rdi ctx, rsi key -> rax minimum
cm_estimate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov r12, rsi
    mov r14, [rbx + CM_COUNTERS]
    test r14, r14
    jz .bad
    mov r15d, [rbx + CM_DEPTH]
    test r15d, r15d
    jz .bad
    xor ebp, ebp
    mov r13, -1
.row:
    cmp ebp, r15d
    jae .done
    mov rax, rbp
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    add rax, r12
    call cm_mix
    and eax, [rbx + CM_MASK]
    mov ecx, ebp
    imul ecx, [rbx + CM_WIDTH]
    add ecx, eax
    mov eax, [r14 + rcx*4]
    cmp rax, r13
    jae .next
    mov r13, rax
.next:
    inc ebp
    jmp .row
.done:
    mov rax, r13
    jmp .ret
.bad:
    xor eax, eax
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; cm_mix: rax hash -> rax mixed
cm_mix:
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xBF58476D1CE4E5B9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94D049BB133111EB
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

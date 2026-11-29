; checked.asm - checked arithmetic with explicit overflow.
;
; Operations use the carry/overflow flags produced by the arithmetic
; instruction; results are written only after the status is known.

format ELF64
use64

include 'checked.inc'

public ck_add_u64
public ck_sub_u64
public ck_mul_u64
public ck_div_u64
public ck_rem_u64
public ck_shl_u64
public ck_shr_u64
public ck_add_u128
public ck_sub_u128
public ck_mul_u128
public ck_shl_u128
public ck_shr_u128
public ck_divmod_u128_u64
public ck_divmod_u128_u128
public ck_mul_i64_i128
public ck_align_up_u64
public ck_add_u32
public ck_mul_u32

section '.text' executable

ck_add_u64:
    mov rax, rdi
    add rax, rsi
    jc .bad
    mov [rdx], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_sub_u64:
    mov rax, rdi
    sub rax, rsi
    jc .bad
    mov [rdx], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_mul_u64:
    mov r8, rdx
    mov rax, rdi
    mul rsi
    test rdx, rdx
    jnz .bad
    mov [r8], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_div_u64:
    test rsi, rsi
    jz .bad
    mov r8, rdx
    mov rax, rdi
    xor edx, edx
    div rsi
    mov [r8], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_rem_u64:
    test rsi, rsi
    jz .bad
    mov r8, rdx
    mov rax, rdi
    xor edx, edx
    div rsi
    mov [r8], rdx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_shl_u64:
    cmp rsi, 64
    jae .bad
    mov r8, rdx
    mov rcx, rsi
    mov rax, rdi
    shl rax, cl
    mov r9, rax
    shr r9, cl
    cmp r9, rdi
    jne .bad
    mov [r8], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_shr_u64:
    cmp rsi, 64
    jae .bad
    mov r8, rdx
    mov rcx, rsi
    mov rax, rdi
    shr rax, cl
    mov [r8], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_add_u128:
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    mov rax, rdi
    add rax, rdx
    mov r10, rax
    mov rax, rsi
    adc rax, rcx
    jc .bad
    mov [r8], r10
    mov [r9], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_sub_u128:
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    mov rax, rdi
    sub rax, rdx
    mov r10, rax
    mov rax, rsi
    sbb rax, rcx
    jc .bad
    mov [r8], r10
    mov [r9], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_mul_u128:
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12, rdi                    ; a0
    mov r13, rsi                    ; a1
    mov r14, rdx                    ; b0
    mov r15, rcx                    ; b1
    mov rbx, r8                     ; out low
    mov rbp, r9                     ; out high
    mov qword [rsp], 0
    mov qword [rsp + 8], 0
    mov qword [rsp + 16], 0
    mov qword [rsp + 24], 0
    ; a0*b0 at word offset 0
    mov rax, r12
    mul r14
    add [rsp], rax
    adc [rsp + 8], rdx
    adc qword [rsp + 16], 0
    adc qword [rsp + 24], 0
    ; a0*b1 at offset 1
    mov rax, r12
    mul r15
    add [rsp + 8], rax
    adc [rsp + 16], rdx
    adc qword [rsp + 24], 0
    ; a1*b0 at offset 1
    mov rax, r13
    mul r14
    add [rsp + 8], rax
    adc [rsp + 16], rdx
    adc qword [rsp + 24], 0
    ; a1*b1 at offset 2
    mov rax, r13
    mul r15
    add [rsp + 16], rax
    adc [rsp + 24], rdx
    mov rax, [rsp + 16]
    or rax, [rsp + 24]
    jnz .bad_pop
    mov rax, [rsp]
    mov [rbx], rax
    mov rax, [rsp + 8]
    mov [rbp], rax
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

ck_shl_u128:
    test rcx, rcx
    jz .bad_raw
    test r8, r8
    jz .bad_raw
    cmp rdx, 128
    jae .bad_raw
    push rbx
    push r12
    mov rbx, rcx                    ; out low
    mov r12, r8                     ; out high
    test rdx, rdx
    jz .copy
    cmp rdx, 64
    jae .high
    mov rcx, rdx
    mov r10, rdi
    shl r10, cl                     ; out low
    mov r11, rsi
    shl r11, cl
    mov rax, 64
    sub rax, rdx
    mov rcx, rax
    mov rax, rdi
    shr rax, cl
    or r11, rax                     ; out high
    mov rax, rsi
    shr rax, cl                     ; bits lost from high
    test rax, rax
    jnz .bad
    mov [rbx], r10
    mov [r12], r11
    xor eax, eax
    jmp .out
.high:
    test rsi, rsi
    jnz .bad
    mov rax, rdx
    sub rax, 64
    mov rcx, rax
    mov r10, rdi
    shl r10, cl
    test rax, rax
    jz .high_store
    mov rcx, 64
    sub rcx, rax
    mov r11, rdi
    shr r11, cl
    test r11, r11
    jnz .bad
.high_store:
    mov qword [rbx], 0
    mov [r12], r10
    xor eax, eax
    jmp .out
.copy:
    mov [rbx], rdi
    mov [r12], rsi
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r12
    pop rbx
    ret
.bad_raw:
    mov eax, 1
    ret

ck_shr_u128:
    test rcx, rcx
    jz .bad_raw
    test r8, r8
    jz .bad_raw
    cmp rdx, 128
    jae .bad_raw
    push rbx
    push r12
    mov rbx, rcx
    mov r12, r8
    test rdx, rdx
    jz .copy
    cmp rdx, 64
    jae .high
    mov rcx, rdx
    mov r10, rdi
    shr r10, cl
    mov rax, 64
    sub rax, rdx
    mov rcx, rax
    mov r11, rsi
    shl r11, cl
    or r10, r11
    mov rcx, rdx
    mov r11, rsi
    shr r11, cl
    mov [rbx], r10
    mov [r12], r11
    xor eax, eax
    jmp .out
.high:
    mov rax, rdx
    sub rax, 64
    mov rcx, rax
    mov r10, rsi
    shr r10, cl
    mov [rbx], r10
    mov qword [r12], 0
    xor eax, eax
    jmp .out
.copy:
    mov [rbx], rdi
    mov [r12], rsi
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r12
    pop rbx
    ret
.bad_raw:
    mov eax, 1
    ret

ck_divmod_u128_u64:
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rsi, rdx
    jae .bad
    mov r10, rdx
    mov rax, rdi
    mov rdx, rsi
    div r10
    mov [rcx], rax
    mov qword [r8], 0
    mov [r9], rdx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_divmod_u128_u128:
    mov r10, [rsp + 8]
    mov r11, [rsp + 16]
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test r10, r10
    jz .bad
    test r11, r11
    jz .bad
    test rdx, rdx
    jnz .nonzero
    test rcx, rcx
    jz .bad
.nonzero:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov [rsp + 0], r10
    mov [rsp + 8], r11
    mov [rsp + 16], r8
    mov [rsp + 24], r9
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    xor edi, edi
    xor esi, esi
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    mov ecx, 127
.bit_loop:
    cmp rcx, 64
    jb .num_lo
    mov rdx, rcx
    sub rdx, 64
    bt r13, rdx
    jmp .bit_ready
.num_lo:
    bt r12, rcx
.bit_ready:
    setc r11b
    movzx r11d, r11b
    shl r8, 1
    rcl r9, 1
    rcl r10, 1
    or r8, r11
    test r10, r10
    jnz .subtract
    cmp r9, r15
    ja .subtract
    jb .next_bit
    cmp r8, r14
    jb .next_bit
.subtract:
    sub r8, r14
    sbb r9, r15
    xor r10d, r10d
    cmp rcx, 64
    jb .set_lo
    mov rdx, rcx
    sub rdx, 64
    bts rsi, rdx
    jmp .next_bit
.set_lo:
    bts rdi, rcx
.next_bit:
    dec ecx
    jns .bit_loop
    mov rax, [rsp + 16]
    mov [rax], rdi
    mov rax, [rsp + 24]
    mov [rax], rsi
    mov rax, [rsp + 0]
    mov [rax], r8
    mov rax, [rsp + 8]
    mov [rax], r9
    xor eax, eax
    jmp .done
.bad_unwind:
    mov eax, 1
.done:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

ck_mul_i64_i128:
    xor r8d, r8d
    test rdi, rdi
    jns .a_abs
    neg rdi
    xor r8d, 1
.a_abs:
    test rsi, rsi
    jns .b_abs
    neg rsi
    xor r8d, 1
.b_abs:
    mov rax, rdi
    mul rsi
    test r8d, 1
    jz .done
    not rax
    not rdx
    add rax, 1
    adc rdx, 0
.done:
    ret

ck_align_up_u64:
    test rsi, rsi
    jz .bad
    mov rax, rsi
    dec rax
    test rax, rsi
    jnz .bad
    mov r8, rdx
    mov rax, rdi
    add rax, rsi
    jc .bad
    dec rax
    dec rsi
    not rsi
    and rax, rsi
    mov [r8], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_add_u32:
    mov eax, edi
    add eax, esi
    jc .bad
    mov [rdx], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

ck_mul_u32:
    mov r8, rdx
    mov eax, edi
    mul esi
    test edx, edx
    jnz .bad
    mov [r8], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

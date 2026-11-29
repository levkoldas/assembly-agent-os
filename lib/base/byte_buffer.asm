include 'byte_buffer.inc'

format ELF64
use64

section '.text' executable

public asm_bb_init
public asm_bb_append
public asm_bb_fill
public asm_bb_align

; rdi=context, rsi=base, rdx=capacity
asm_bb_init:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .empty
    test rsi, rsi
    jz .bad
.empty:
    mov [rdi + BB_BASE], rsi
    mov qword [rdi + BB_LEN], 0
    mov [rdi + BB_CAPACITY], rdx
    mov qword [rdi + BB_SIZE], BB_SIZE
    xor eax, eax
    ret
.bad:
    mov eax, BB_EINVAL
    ret

; rdi=context, rsi=src, rdx=len
asm_bb_append:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .ok
    test rsi, rsi
    jz .bad
    mov r11, rdi
    mov r9, [r11 + BB_LEN]
    mov rax, r9
    add rax, rdx
    jc .bad
    cmp rax, [r11 + BB_CAPACITY]
    ja .full
    mov r8, [r11 + BB_BASE]
    add r8, r9
    mov r10, rax
    cld
    mov rdi, r8
    mov rcx, rdx
    rep movsb
    mov [r11 + BB_LEN], r10
    xor eax, eax
    ret
.bad:
    mov eax, BB_EINVAL
    ret
.full:
    mov eax, BB_EFULL
    ret
.ok:
    xor eax, eax
    ret

; rdi=context, rsi=byte, rdx=count
asm_bb_fill:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .ok
    mov r11, rdi
    mov r9, [r11 + BB_LEN]
    mov rax, r9
    add rax, rdx
    jc .bad
    cmp rax, [r11 + BB_CAPACITY]
    ja .full
    mov r8, [r11 + BB_BASE]
    add r8, r9
    mov r10, rax
    mov eax, esi
    cld
    mov rdi, r8
    mov rcx, rdx
    rep stosb
    mov [r11 + BB_LEN], r10
    xor eax, eax
    ret
.bad:
    mov eax, BB_EINVAL
    ret
.full:
    mov eax, BB_EFULL
    ret
.ok:
    xor eax, eax
    ret

; rdi=context, rsi=alignment
asm_bb_align:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    lea rax, [rsi - 1]
    test rax, rsi
    jnz .bad
    mov r11, rdi
    mov r9, [r11 + BB_LEN]
    mov rax, r9
    add rax, rsi
    jc .bad
    dec rax
    mov rcx, rsi
    neg rcx
    and rax, rcx
    cmp rax, [r11 + BB_CAPACITY]
    ja .full
    mov r10, rax
    sub rax, r9
    jz .stored
    mov rdi, [r11 + BB_BASE]
    add rdi, r9
    mov rcx, rax
    xor eax, eax
    cld
    rep stosb
.stored:
    mov [r11 + BB_LEN], r10
    xor eax, eax
    ret
.bad:
    mov eax, BB_EINVAL
    ret
.full:
    mov eax, BB_EFULL
    ret

include 'span_u8.inc'

format ELF64
use64

section '.text' executable

public span_u8_init
public span_u8_slice
public span_u8_split
public span_u8_skip
public span_u8_equal
public span_u8_find_byte

; rdi=out, rsi=base, rdx=len
span_u8_init:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .empty
    test rsi, rsi
    jz .bad
.empty:
    mov [rdi + SPAN_BASE], rsi
    mov [rdi + SPAN_LEN], rdx
    mov qword [rdi + SPAN_SIZE], SPAN_SIZE
    xor eax, eax
    ret
.bad:
    mov eax, SPAN_EINVAL
    ret

; rdi=span, rsi=offset, rdx=length, rcx=out
span_u8_slice:
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .bad
    mov r8, [rdi + SPAN_BASE]
    mov r9, [rdi + SPAN_LEN]
    test r9, r9
    jz .base_ok
    test r8, r8
    jz .bad
.base_ok:
    cmp rsi, r9
    ja .bad
    mov rax, r9
    sub rax, rsi
    cmp rdx, rax
    ja .bad
    add r8, rsi
    mov [rcx + SPAN_BASE], r8
    mov [rcx + SPAN_LEN], rdx
    mov qword [rcx + SPAN_SIZE], SPAN_SIZE
    xor eax, eax
    ret
.bad:
    mov eax, SPAN_EINVAL
    ret

; rdi=span, rsi=split, rdx=head, rcx=tail
span_u8_split:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    mov r8, [rdi + SPAN_BASE]
    mov r9, [rdi + SPAN_LEN]
    test r9, r9
    jz .base_ok
    test r8, r8
    jz .bad
.base_ok:
    cmp rsi, r9
    ja .bad
    mov [rdx + SPAN_BASE], r8
    mov [rdx + SPAN_LEN], rsi
    mov qword [rdx + SPAN_SIZE], SPAN_SIZE
    add r8, rsi
    sub r9, rsi
    mov [rcx + SPAN_BASE], r8
    mov [rcx + SPAN_LEN], r9
    mov qword [rcx + SPAN_SIZE], SPAN_SIZE
    xor eax, eax
    ret
.bad:
    mov eax, SPAN_EINVAL
    ret

; rdi=span, rsi=count
span_u8_skip:
    test rdi, rdi
    jz .bad
    mov r8, [rdi + SPAN_BASE]
    mov r9, [rdi + SPAN_LEN]
    test r9, r9
    jz .base_ok
    test r8, r8
    jz .bad
.base_ok:
    cmp rsi, r9
    ja .bad
    add r8, rsi
    sub r9, rsi
    mov [rdi + SPAN_BASE], r8
    mov [rdi + SPAN_LEN], r9
    xor eax, eax
    ret
.bad:
    mov eax, SPAN_EINVAL
    ret

; rdi=a, rsi=b
span_u8_equal:
    test rdi, rdi
    jz .no
    test rsi, rsi
    jz .no
    mov rcx, [rdi + SPAN_LEN]
    cmp rcx, [rsi + SPAN_LEN]
    jne .no
    test rcx, rcx
    jz .yes
    mov r8, [rdi + SPAN_BASE]
    mov r9, [rsi + SPAN_BASE]
    test r8, r8
    jz .no
    test r9, r9
    jz .no
    mov rdi, r8
    mov rsi, r9
    cld
    repe cmpsb
    jne .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; rdi=span, esi=byte, rdx=&index
span_u8_find_byte:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    mov r8, [rdi + SPAN_BASE]
    mov r9, [rdi + SPAN_LEN]
    test r9, r9
    jz .missing
    test r8, r8
    jz .bad
    xor ecx, ecx
.loop:
    cmp rcx, r9
    jae .missing
    cmp byte [r8 + rcx], sil
    je .found
    inc rcx
    jmp .loop
.found:
    mov [rdx], rcx
    xor eax, eax
    ret
.missing:
    mov eax, SPAN_ENOTFOUND
    ret
.bad:
    mov eax, SPAN_EINVAL
    ret

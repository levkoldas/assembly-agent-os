; http_range.asm - single HTTP byte-range parsing.
;
; Pure library: result bounds are caller-owned scalars.

format ELF64
use64

include 'http.inc'

public http_range_parse

section '.text' executable

; http_range_parse(rdi=value, rsi=len, rdx=size, rcx=&start, r8=&end)
http_range_parse:
    test rcx, rcx
    jz .einval
    test r8, r8
    jz .einval
    test rdi, rdi
    jz .einval
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .einval_pop
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
.skip_lead:
    cmp rbx, r12
    jae .malformed_pop
    movzx eax, byte [rbx]
    cmp al, ' '
    je .lead_one
    cmp al, 9
    jne .unit
.lead_one:
    inc rbx
    jmp .skip_lead
.unit:
    lea rax, [rbx + 6]
    cmp rax, r12
    ja .malformed_pop
    mov eax, [rbx]
    or eax, 0x20202020
    cmp eax, 'byte'
    jne .malformed_pop
    movzx eax, byte [rbx + 4]
    or eax, 0x20
    cmp al, 's'
    jne .malformed_pop
    cmp byte [rbx + 5], '='
    jne .malformed_pop
    add rbx, 6
.skip_eq_ows:
    cmp rbx, r12
    jae .malformed_pop
    movzx eax, byte [rbx]
    cmp al, ' '
    je .eq_one
    cmp al, 9
    jne .range_start
.eq_one:
    inc rbx
    jmp .skip_eq_ows
.range_start:
    cmp byte [rbx], '-'
    je .suffix
    mov rdi, rbx
    mov rsi, r12
    call .parse_u64
    cmp rax, -1
    je .malformed_pop
    mov rbx, rdx
    cmp rbx, r12
    jae .malformed_pop
    cmp byte [rbx], '-'
    jne .malformed_pop
    inc rbx
    mov [rsp], rax
    cmp rbx, r12
    jae .open_end
    movzx eax, byte [rbx]
    cmp al, ' '
    je .open_end
    cmp al, 9
    je .open_end
    cmp al, ','
    je .malformed_pop
    mov rdi, rbx
    mov rsi, r12
    call .parse_u64
    cmp rax, -1
    je .malformed_pop
    mov rbx, rdx
    mov rcx, [rsp]
    cmp rax, rcx
    jb .malformed_pop
    mov rdx, rax
    jmp .trailing
.open_end:
    mov rcx, [rsp]
    test r13, r13
    jz .erange_pop
    mov rdx, r13
    dec rdx
    jmp .trailing
.suffix:
    inc rbx
    mov rdi, rbx
    mov rsi, r12
    call .parse_u64
    cmp rax, -1
    je .malformed_pop
    mov rbx, rdx
    test rax, rax
    jz .malformed_pop
    test r13, r13
    jz .erange_pop
    cmp rax, r13
    jae .suffix_all
    mov rcx, r13
    sub rcx, rax
    jmp .suffix_end
.suffix_all:
    xor ecx, ecx
.suffix_end:
    mov rdx, r13
    dec rdx
.trailing:
.trail_loop:
    cmp rbx, r12
    jae .bounds
    movzx eax, byte [rbx]
    cmp al, ' '
    je .trail_one
    cmp al, 9
    je .trail_one
    jmp .malformed_pop
.trail_one:
    inc rbx
    jmp .trail_loop
.bounds:
    cmp rcx, r13
    jae .erange_pop
    cmp rdx, r13
    jb .end_ok
    mov rdx, r13
    dec rdx
.end_ok:
    mov [r14], rcx
    mov [r15], rdx
    xor eax, eax
    jmp .out
.erange_pop:
    mov eax, HTTP_ERANGE
    jmp .out
.einval_pop:
    mov eax, HTTP_EINVAL
    jmp .out
.malformed_pop:
    mov eax, HTTP_EMALFORMED
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.einval:
    mov eax, HTTP_EINVAL
    ret

; parse_u64(rdi=ptr, rsi=end) -> rax value or -1, rdx next pointer
.parse_u64:
    cmp rdi, rsi
    jae .pu_bad
    xor eax, eax
    xor r8d, r8d
    mov r9, 0x1999999999999999
.pu_loop:
    cmp rdi, rsi
    jae .pu_done
    movzx r10d, byte [rdi]
    sub r10d, '0'
    cmp r10d, 9
    ja .pu_done
    cmp rax, r9
    ja .pu_bad
    imul rax, rax, 10
    add rax, r10
    jc .pu_bad
    inc rdi
    inc r8d
    jmp .pu_loop
.pu_done:
    test r8d, r8d
    jz .pu_bad
    mov rdx, rdi
    ret
.pu_bad:
    mov eax, -1
    ret

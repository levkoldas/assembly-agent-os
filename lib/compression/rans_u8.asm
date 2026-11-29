include 'rans_u8.inc'

format ELF64
use64

section '.text' executable

public rans_build_u8
public rans_encode_u8
public rans_decode_u8

; rans_build_u8(rdi=freq, rsi=cum, rdx=table) -> eax 0/1
rans_build_u8:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov r8, rdx
    mov r10, rdi
    mov r11, rsi
    mov rdi, r8
    mov rcx, RANS_TOT
    mov eax, 0xffff
    cld
    rep stosw
    xor r9d, r9d
.symbol:
    cmp r9d, 256
    jae .verify
    movzx eax, word [r10 + r9*2]
    test eax, eax
    jz .next
    movzx ecx, word [r11 + r9*2]
    mov edx, eax
    add edx, ecx
    cmp edx, RANS_TOT
    ja .bad
.fill:
    cmp ecx, edx
    jae .next
    cmp word [r8 + rcx*2], 0xffff
    jne .bad
    mov [r8 + rcx*2], r9w
    inc ecx
    jmp .fill
.next:
    inc r9d
    jmp .symbol
.verify:
    xor ecx, ecx
.verify_loop:
    cmp ecx, RANS_TOT
    jae .ok
    cmp word [r8 + rcx*2], 0xffff
    je .bad
    inc ecx
    jmp .verify_loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; rans_encode_u8(rdi=context)
rans_encode_u8:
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
    mov r13, [r12 + RE_SRC]
    mov r14, [r12 + RE_LEN]
    mov r15, [r12 + RE_FREQ]
    mov rbp, [r12 + RE_CUM]
    mov rbx, [r12 + RE_OUT]
    mov rcx, [r12 + RE_CAP]
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    test rbx, rbx
    jz .bad
    cmp rcx, 4
    jb .bad
    test r14, r14
    jz .empty
    test r13, r13
    jz .bad
    mov [rsp + 0], rbx
    add rbx, rcx
    mov [rsp + 8], rbx

    mov r8d, RANS_L
    mov rsi, r14
.encode:
    test rsi, rsi
    jz .finish
    dec rsi
    movzx r11d, byte [r13 + rsi]
    movzx r9d, word [r15 + r11*2]
    test r9d, r9d
    jz .bad
    movzx r10d, word [rbp + r11*2]
    mov eax, r9d
    add eax, r10d
    cmp eax, RANS_TOT
    ja .bad
    mov eax, r9d
    shl eax, RANS_XMAX_SHIFT
.renorm:
    cmp r8d, eax
    jb .encoded
    cmp rbx, [rsp + 0]
    jbe .ecap
    dec rbx
    mov edx, r8d
    mov [rbx], dl
    shr r8d, 8
    jmp .renorm
.encoded:
    mov eax, r8d
    xor edx, edx
    div r9d
    shl eax, RANS_SCALE
    add eax, edx
    add eax, r10d
    mov r8d, eax
    jmp .encode

.finish:
    mov rax, rbx
    sub rax, 4
    cmp rax, [rsp + 0]
    jb .ecap
    mov [rax], r8d
    mov rdx, [rsp + 8]
    sub rdx, rax
    mov [r12 + RE_START], rax
    mov [r12 + RE_OUT_LEN], rdx
    xor eax, eax
    jmp .out
.empty:
    mov rax, rbx
    add rax, rcx
    sub rax, 4
    mov dword [rax], RANS_L
    mov [r12 + RE_START], rax
    mov qword [r12 + RE_OUT_LEN], 4
    xor eax, eax
    jmp .out
.ecap:
    mov eax, RANS_ECAP
    jmp .out
.bad:
    mov eax, RANS_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rans_decode_u8(rdi=context)
rans_decode_u8:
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
    mov r13, [r12 + RD_SRC]
    mov r14, [r12 + RD_LEN]
    mov r15, [r12 + RD_FREQ]
    mov rbp, [r12 + RD_CUM]
    mov rbx, [r12 + RD_TABLE]
    mov r10, [r12 + RD_OUT]
    mov r11, [r12 + RD_CAP]
    mov r9, [r12 + RD_TARGET]
    mov qword [r12 + RD_OUT_LEN], 0
    test r13, r13
    jz .bad
    cmp r14, 4
    jb .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    test rbx, rbx
    jz .bad
    cmp r11, r9
    jb .ecap
    test r9, r9
    jz .empty_out
    test r10, r10
    jz .bad

    mov r8d, [r13]
    lea rdi, [r13 + 4]
    lea rsi, [r13 + r14]
    xor ecx, ecx
.decode:
    cmp rcx, r9
    jae .finish
    mov eax, r8d
    and eax, RANS_MASK
    movzx edx, word [rbx + rax*2]
    cmp edx, 0xffff
    je .bad
    mov [rsp + 0], rdx
    movzx r11d, word [r15 + rdx*2]
    test r11d, r11d
    jz .bad
    movzx r13d, word [rbp + rdx*2]
    cmp eax, r13d
    jb .bad
    sub eax, r13d
    cmp eax, r11d
    jae .bad
    mov r14d, r8d
    shr r14d, RANS_SCALE
    imul r14d, r11d
    add r14d, eax
    mov r8d, r14d
.renorm:
    cmp r8d, RANS_L
    jae .decoded
    cmp rdi, rsi
    jae .trunc
    shl r8d, 8
    movzx eax, byte [rdi]
    or r8d, eax
    inc rdi
    jmp .renorm
.decoded:
    mov rax, [rsp + 0]
    mov [r10 + rcx], al
    inc rcx
    jmp .decode
.finish:
    cmp rdi, rsi
    jne .bad
    cmp r8d, RANS_L
    jne .bad
    mov [r12 + RD_OUT_LEN], rcx
    xor eax, eax
    jmp .out
.empty_out:
    cmp r14, 4
    jne .bad
    cmp dword [r13], RANS_L
    jne .bad
    xor eax, eax
    jmp .out
.trunc:
    mov eax, RANS_ETRUNC
    jmp .out
.ecap:
    mov eax, RANS_ECAP
    jmp .out
.bad:
    mov eax, RANS_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

include 'segment_y_at_x_i256.inc'

format ELF64
use64

section '.text' executable

public segment_y_at_x_i256

extrn i256_from_i128
extrn i256_add
extrn i256_sub
extrn i256_neg
extrn i256_mul_i128

; u32 segment_y_at_x_i256(i256 out[2], const SegmentI32 *seg, const HPoint128 *x)
segment_y_at_x_i256:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    test rdx, rdx
    jz .invalid

    ; Reject a non-positive rational x denominator.
    mov rax, [rdx + 32]
    mov rcx, [rdx + 40]
    test rcx, rcx
    js .invalid
    test rcx, rcx
    jnz .den_ok
    test rax, rax
    jz .invalid
.den_ok:

    ; A vertical segment has no single y at x.
    movsxd rax, dword [rsi + 8]
    movsxd rcx, dword [rsi]
    sub rax, rcx
    jz .vertical

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 280

    mov r12, rdi                ; out
    mov r13, rsi                ; segment
    mov r14, rdx                ; x point

    ; dx and dy as sign-extended i128 values.
    mov [rsp + SYA_DX], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + SYA_DX + 8], rdx

    movsxd rax, dword [r13 + 12]
    movsxd rcx, dword [r13 + 4]
    sub rax, rcx
    mov [rsp + SYA_DY], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + SYA_DY + 8], rdx

    ; ax and ay as sign-extended i128 values.
    movsxd rax, dword [r13]
    mov [rsp + SYA_AX], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + SYA_AX + 8], rdx

    movsxd rax, dword [r13 + 4]
    mov [rsp + SYA_AY], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + SYA_AY + 8], rdx

    ; X as i256, and the x denominator copy.
    mov rdi, [r14]
    mov rsi, [r14 + 8]
    lea rdx, [rsp + SYA_X]
    call i256_from_i128
    mov rax, [r14 + 32]
    mov [rsp + SYA_DENX], rax
    mov rax, [r14 + 40]
    mov [rsp + SYA_DENX + 8], rax

    ; t1 = ay*dx*den
    lea rdi, [rsp + SYA_AY]
    lea rsi, [rsp + SYA_DX]
    lea rdx, [rsp + SYA_T1]
    call i256_mul_i128
    lea rdi, [rsp + SYA_T1]
    lea rsi, [rsp + SYA_DENX]
    lea rdx, [rsp + SYA_T1]
    call i256_mul_i128

    ; aux = ax*den
    lea rdi, [rsp + SYA_AX]
    lea rsi, [rsp + SYA_DENX]
    lea rdx, [rsp + SYA_AUX]
    call i256_mul_i128

    ; aux = X - ax*den
    lea rdi, [rsp + SYA_X]
    lea rsi, [rsp + SYA_AUX]
    lea rdx, [rsp + SYA_AUX]
    call i256_sub

    ; t2 = (X - ax*den)*dy
    lea rdi, [rsp + SYA_AUX]
    lea rsi, [rsp + SYA_DY]
    lea rdx, [rsp + SYA_T2]
    call i256_mul_i128

    ; numerator = t1 + t2
    lea rdi, [rsp + SYA_T1]
    lea rsi, [rsp + SYA_T2]
    lea rdx, [rsp + SYA_NUM]
    call i256_add

    ; denominator = dx*den
    lea rdi, [rsp + SYA_DX]
    lea rsi, [rsp + SYA_DENX]
    lea rdx, [rsp + SYA_DEN]
    call i256_mul_i128

    ; Normalize the denominator to positive.
    cmp qword [rsp + SYA_DEN + 24], 0
    jns .store
    lea rdi, [rsp + SYA_NUM]
    mov rsi, rdi
    call i256_neg
    lea rdi, [rsp + SYA_DEN]
    mov rsi, rdi
    call i256_neg

.store:
    mov rdi, r12
    lea rsi, [rsp + SYA_NUM]
    mov ecx, 4
    rep movsq
    lea rdi, [r12 + 32]
    lea rsi, [rsp + SYA_DEN]
    mov ecx, 4
    rep movsq

    xor eax, eax
    add rsp, 280
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.vertical:
    mov eax, 2
    ret
.invalid:
    mov eax, 1
    ret

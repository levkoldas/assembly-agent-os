include 'segment_cmp_at_x_i32.inc'
include 'segment_y_at_x_i256.inc'

format ELF64
use64

section '.text' executable

public segment_cmp_at_x_i32

extrn segment_y_at_x_i256
extrn i512_mul_i256
extrn i512_cmp

; int segment_cmp_at_x_i32(const SegmentI32 *a, const SegmentI32 *b, const HPoint128 *x)
segment_cmp_at_x_i32:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    test rdx, rdx
    jz .invalid

    push r12
    push r13
    push r14
    sub rsp, SCX_FRAME

    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    lea rdi, [rsp + SCX_YA]
    mov rsi, r12
    mov rdx, r14
    call segment_y_at_x_i256
    test eax, eax
    jz .b_height
    cmp eax, 2
    je .vertical
    jmp .invalid_frame

.b_height:
    lea rdi, [rsp + SCX_YB]
    mov rsi, r13
    mov rdx, r14
    call segment_y_at_x_i256
    test eax, eax
    jz .compare
    cmp eax, 2
    je .vertical
    jmp .invalid_frame

.compare:
    ; A numerator * B denominator
    lea rdi, [rsp + SCX_YA]
    lea rsi, [rsp + SCX_YB + 32]
    lea rdx, [rsp + SCX_PA]
    call i512_mul_i256

    ; B numerator * A denominator
    lea rdi, [rsp + SCX_YB]
    lea rsi, [rsp + SCX_YA + 32]
    lea rdx, [rsp + SCX_PB]
    call i512_mul_i256

    lea rdi, [rsp + SCX_PA]
    lea rsi, [rsp + SCX_PB]
    call i512_cmp

    add rsp, SCX_FRAME
    pop r14
    pop r13
    pop r12
    ret

.vertical:
    mov eax, 2
    jmp .done
.invalid_frame:
    mov eax, SCX_INVALID
    jmp .done
.done:
    add rsp, SCX_FRAME
    pop r14
    pop r13
    pop r12
    ret
.invalid:
    mov eax, SCX_INVALID
    ret

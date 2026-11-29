; base64_hex.asm - strict RFC 4648 base64 and hexadecimal byte codecs.
;
; Pure library: all state is in the call frame.

format ELF64
use64

include 'base64_hex.inc'

public base64_encode
public base64_decode
public hex_encode
public hex_decode
public hex_parse_u64

section '.text' executable

; ---------------------------------------------------------------- encode ---
; base64_encode: rdi src, rsi len, rdx dst, rcx cap, r8 out_len
base64_encode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    test rsi, rsi
    jz .empty
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .einval
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov r14, rcx
    mov r15, r8
    mov rax, r13
    add rax, 2
    jc .overflow
    xor edx, edx
    mov r10d, 3
    div r10
    mov r10, 0x3FFFFFFFFFFFFFFF
    cmp rax, r10
    ja .overflow
    shl rax, 2
    cmp rax, r14
    ja .overflow
    mov rbp, r12
    lea r9, [b64_alphabet]
    xor r10d, r10d
.loop:
    cmp r10, r13
    jae .done
    mov rax, r13
    sub rax, r10
    cmp rax, 3
    jb .tail
    movzx eax, byte [rbx + r10]
    movzx ecx, byte [rbx + r10 + 1]
    movzx edx, byte [rbx + r10 + 2]
    mov r8d, eax
    shr r8d, 2
    mov r8b, [r9 + r8]
    mov [rbp], r8b
    mov r8d, eax
    and r8d, 3
    shl r8d, 4
    mov r11d, ecx
    shr r11d, 4
    or r8d, r11d
    mov r8b, [r9 + r8]
    mov [rbp + 1], r8b
    mov r8d, ecx
    and r8d, 15
    shl r8d, 2
    mov r11d, edx
    shr r11d, 6
    or r8d, r11d
    mov r8b, [r9 + r8]
    mov [rbp + 2], r8b
    mov r8d, edx
    and r8d, 63
    mov r8b, [r9 + r8]
    mov [rbp + 3], r8b
    add rbp, 4
    add r10, 3
    jmp .loop
.tail:
    mov r11d, eax
    movzx eax, byte [rbx + r10]
    mov r8d, eax
    shr r8d, 2
    mov r8b, [r9 + r8]
    mov [rbp], r8b
    mov r8d, eax
    and r8d, 3
    shl r8d, 4
    cmp r11d, 1
    jne .tail2
    mov r8b, [r9 + r8]
    mov [rbp + 1], r8b
    mov byte [rbp + 2], '='
    mov byte [rbp + 3], '='
    add rbp, 4
    jmp .done
.tail2:
    movzx ecx, byte [rbx + r10 + 1]
    mov r11d, ecx
    shr r11d, 4
    or r8d, r11d
    mov r8b, [r9 + r8]
    mov [rbp + 1], r8b
    mov r8d, ecx
    and r8d, 15
    shl r8d, 2
    mov r8b, [r9 + r8]
    mov [rbp + 2], r8b
    mov byte [rbp + 3], '='
    add rbp, 4
.done:
    mov rax, rbp
    sub rax, r12
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    test r8, r8
    jz .einval
    mov qword [r8], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, BYTECODEC_EINVAL
    jmp .ret
.overflow:
    mov eax, BYTECODEC_EOVERFLOW
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- decode ---
; base64_decode: rdi src, rsi len, rdx dst, rcx cap, r8 out_len
base64_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    mov r15, r8
    test rsi, rsi
    jz .empty
    mov rax, rsi
    and eax, 3
    jnz .malformed
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .einval
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov r14, rcx
    lea r9, [b64_decode_table]
    mov r10, r13
    sub r10, 4
    xor r11d, r11d
    ; validate every non-final quartet
.vloop:
    cmp r11, r10
    jae .vlast
    movzx eax, byte [rbx + r11]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    movzx eax, byte [rbx + r11 + 1]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    movzx eax, byte [rbx + r11 + 2]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    movzx eax, byte [rbx + r11 + 3]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    add r11, 4
    jmp .vloop
.vlast:
    movzx eax, byte [rbx + r10]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    movzx eax, byte [rbx + r10 + 1]
    movzx eax, byte [r9 + rax]
    cmp eax, 64
    jae .malformed
    movzx eax, byte [rbx + r10 + 2]
    movzx eax, byte [r9 + rax]
    movzx ecx, byte [rbx + r10 + 3]
    movzx ecx, byte [r9 + rcx]
    cmp ecx, 255
    je .malformed
    xor ebp, ebp                    ; padding count
    cmp eax, 64
    je .pad2
    cmp eax, 255
    je .malformed
    cmp ecx, 64
    je .pad1
    jmp .pad_ready
.pad1:
    test eax, 3
    jnz .malformed
    mov ebp, 1
    jmp .pad_ready
.pad2:
    cmp ecx, 64
    jne .malformed
    movzx eax, byte [rbx + r10 + 1]
    movzx eax, byte [r9 + rax]
    test eax, 15
    jnz .malformed
    mov ebp, 2
.pad_ready:
    mov r11, r13
    shr r11, 2                      ; group count
    mov rax, r11
    mov r10, 0x5555555555555555
    cmp rax, r10
    ja .overflow
    lea rax, [r11 + r11*2]          ; 3 * groups
    sub rax, rbp                    ; decoded length
    cmp rax, r14
    ja .overflow
    mov rbp, r12
    xor r10d, r10d
    mov r11, r13
    sub r11, 4
.dloop:
    cmp r10, r11
    jae .dlast
    movzx eax, byte [rbx + r10]
    movzx eax, byte [r9 + rax]
    movzx ecx, byte [rbx + r10 + 1]
    movzx ecx, byte [r9 + rcx]
    movzx edx, byte [rbx + r10 + 2]
    movzx edx, byte [r9 + rdx]
    movzx r8d, byte [rbx + r10 + 3]
    movzx r8d, byte [r9 + r8]
    shl eax, 2
    mov r13d, ecx
    shr r13d, 4
    or eax, r13d
    mov [rbp], al
    mov eax, ecx
    and eax, 15
    shl eax, 4
    mov r13d, edx
    shr r13d, 2
    or eax, r13d
    mov [rbp + 1], al
    mov eax, edx
    and eax, 3
    shl eax, 6
    or eax, r8d
    mov [rbp + 2], al
    add rbp, 3
    add r10, 4
    jmp .dloop
.dlast:
    movzx eax, byte [rbx + r10]
    movzx eax, byte [r9 + rax]
    movzx ecx, byte [rbx + r10 + 1]
    movzx ecx, byte [r9 + rcx]
    movzx edx, byte [rbx + r10 + 2]
    movzx edx, byte [r9 + rdx]
    cmp edx, 64
    jne .dlast_v2
    xor edx, edx
.dlast_v2:
    movzx r8d, byte [rbx + r10 + 3]
    movzx r8d, byte [r9 + r8]
    cmp r8d, 64
    jne .dlast_v3
    xor r8d, r8d
.dlast_v3:
    shl eax, 2
    mov r13d, ecx
    shr r13d, 4
    or eax, r13d
    mov [rbp], al
    lea r13, [rbp + 1]
    ; second byte exists unless two padding chars were present
    mov rax, r10
    mov rcx, r13
    ; recompute padding from the last quartet
    movzx edx, byte [rbx + r10 + 3]
    cmp dl, '='
    je .maybe_one
    ; no padding: write both remaining bytes
    mov r13d, ecx                   ; second
    ; b1
    movzx eax, byte [rbx + r10 + 1]
    movzx eax, byte [r9 + rax]
    movzx edx, byte [rbx + r10 + 2]
    movzx edx, byte [r9 + rdx]
    and eax, 15
    shl eax, 4
    mov r13d, edx
    shr r13d, 2
    or eax, r13d
    mov [rbp + 1], al
    ; b2
    movzx edx, byte [rbx + r10 + 2]
    movzx edx, byte [r9 + rdx]
    and edx, 3
    shl edx, 6
    movzx eax, byte [rbx + r10 + 3]
    movzx eax, byte [r9 + rax]
    or edx, eax
    mov [rbp + 2], dl
    add rbp, 3
    jmp .fdone
.maybe_one:
    cmp byte [rbx + r10 + 2], '='
    je .fdone_one
    ; one padding char: second byte only
    movzx eax, byte [rbx + r10 + 1]
    movzx eax, byte [r9 + rax]
    and eax, 15
    shl eax, 4
    movzx edx, byte [rbx + r10 + 2]
    movzx edx, byte [r9 + rdx]
    shr edx, 2
    or eax, edx
    mov [rbp + 1], al
    add rbp, 2
    jmp .fdone
.fdone_one:
    inc rbp
    jmp .fdone
.fdone:
    mov rax, rbp
    sub rax, r12
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    mov qword [r15], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, BYTECODEC_EINVAL
    jmp .ret
.overflow:
    mov eax, BYTECODEC_EOVERFLOW
    jmp .ret
.malformed:
    mov eax, BYTECODEC_EMALFORMED
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------------- hex ---
; hex_encode: rdi src, rsi len, rdx dst, rcx cap, r8 out_len
hex_encode:
    push rbx
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    test rsi, rsi
    jz .empty
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .einval
    mov rax, rsi
    shr rax, 63
    jnz .overflow
    lea rax, [rsi + rsi]
    cmp rax, rcx
    ja .overflow
    mov rbx, rdi
    mov r12, rdx
    mov r13, rsi
    mov r15, r8
    lea r14, [hex_digits]
    xor ecx, ecx
.loop:
    cmp rcx, r13
    jae .done
    movzx eax, byte [rbx + rcx]
    mov edx, eax
    shr edx, 4
    mov dl, [r14 + rdx]
    mov [r12 + rcx*2], dl
    and eax, 15
    mov al, [r14 + rax]
    mov [r12 + rcx*2 + 1], al
    inc rcx
    jmp .loop
.done:
    lea rax, [r13 + r13]
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    mov qword [r8], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, BYTECODEC_EINVAL
    jmp .ret
.overflow:
    mov eax, BYTECODEC_EOVERFLOW
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; hex_decode: rdi src, rsi len, rdx dst, rcx cap, r8 out_len
hex_decode:
    push rbx
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    mov r15, r8
    test rsi, rsi
    jz .empty
    test rsi, 1
    jnz .malformed
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .einval
    mov rax, rsi
    shr rax, 1
    cmp rax, rcx
    ja .overflow
    mov rbx, rdi
    mov r12, rdx
    mov r13, rsi
    lea r14, [hex_decode_table]
    xor ecx, ecx
.loop:
    cmp rcx, r13
    jae .done
    movzx eax, byte [rbx + rcx]
    movzx eax, byte [r14 + rax]
    cmp eax, 255
    je .malformed
    mov edx, eax
    shl edx, 4
    movzx eax, byte [rbx + rcx + 1]
    movzx eax, byte [r14 + rax]
    cmp eax, 255
    je .malformed
    or edx, eax
    mov [r12], dl
    inc r12
    add rcx, 2
    jmp .loop
.done:
    mov rax, r13
    shr rax, 1
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    mov qword [r15], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, BYTECODEC_EINVAL
    jmp .ret
.overflow:
    mov eax, BYTECODEC_EOVERFLOW
    jmp .ret
.malformed:
    mov eax, BYTECODEC_EMALFORMED
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; hex_parse_u64: rdi src, rsi len, rdx out_value
hex_parse_u64:
    test rdx, rdx
    jz .einval
    test rsi, rsi
    jz .malformed
    test rdi, rdi
    jz .einval
    push rbx
    lea r9, [hex_decode_table]
    xor eax, eax
    xor ecx, ecx
.loop:
    movzx ebx, byte [rdi + rcx]
    movzx ebx, byte [r9 + rbx]
    cmp ebx, 255
    je .malformed_pop
    mov r8, rax
    shr r8, 60
    jnz .overflow_pop
    shl rax, 4
    or rax, rbx
    inc rcx
    cmp rcx, rsi
    jb .loop
    mov [rdx], rax
    xor eax, eax
    pop rbx
    ret
.overflow_pop:
    pop rbx
    mov eax, BYTECODEC_EOVERFLOW
    ret
.malformed_pop:
    pop rbx
.malformed:
    mov eax, BYTECODEC_EMALFORMED
    ret
.einval:
    mov eax, BYTECODEC_EINVAL
    ret

; 0..63 values, 64 for '=', 255 invalid.
section '.rodata' align 64
b64_alphabet: db 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
b64_decode_table:
    times 0x2B db 255
    db 62
    times 2 db 255
    db 255
    db 63
    db 52, 53, 54, 55, 56, 57, 58, 59, 60, 61
    times 3 db 255
    db 64
    times 3 db 255
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12
    db 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25
    times 6 db 255
    db 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38
    db 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51
    times 133 db 255

hex_digits: db '0123456789abcdef'
hex_decode_table:
    times 0x30 db 255
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
    times 7 db 255
    db 10, 11, 12, 13, 14, 15
    times 26 db 255
    db 10, 11, 12, 13, 14, 15
    times 153 db 255

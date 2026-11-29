; streamvbyte_u32.asm - Stream VByte u32 encoder/decoder.
;
; Pure library: no writable module state.

format ELF64
use64

include 'streamvbyte_u32.inc'

public streamvbyte_u32_encode
public streamvbyte_u32_decode

section '.text' executable

; streamvbyte_u32_encode: rdi values, rsi count, rdx dst, rcx cap, r8 out_len
streamvbyte_u32_encode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov r14, rcx
    mov r15, r8
    test r13, r13
    jz .empty
    test rbx, rbx
    jz .einval
    test r12, r12
    jz .einval
    ; payload bytes = sum(1..4 per value)
    xor r9d, r9d
    xor ecx, ecx
.size_loop:
    cmp rcx, r13
    jae .size_done
    mov eax, [rbx + rcx*4]
    cmp eax, 0x100
    jb .one
    cmp eax, 0x10000
    jb .two
    cmp eax, 0x1000000
    jb .three
    add r9, 4
    jmp .size_next
.one:
    inc r9
    jmp .size_next
.two:
    add r9, 2
    jmp .size_next
.three:
    add r9, 3
.size_next:
    inc rcx
    jmp .size_loop
.size_done:
    mov rax, r13
    add rax, 3
    jc .overflow
    shr rax, 2                       ; control bytes
    mov rbp, rax
    add rax, r9
    jc .overflow
    cmp rax, r14
    ja .overflow
    ; zero control bytes
    mov rcx, rbp
    mov rdi, r12
    xor eax, eax
    rep stosb
    ; encode groups
    xor r9d, r9d                     ; value index
    xor r10d, r10d                   ; payload offset
.group:
    cmp r9, r13
    jae .done
    mov r11, r9
    shr r11, 2                       ; control index
    xor edx, edx                     ; control byte
    xor ecx, ecx                     ; lane 0..3
.lane:
    cmp ecx, 4
    jae .group_done
    lea rax, [r9 + rcx]
    cmp rax, r13
    jae .group_done
    mov eax, [rbx + rax*4]
    mov esi, 1
    cmp eax, 0x100
    jb .width
    mov esi, 2
    cmp eax, 0x10000
    jb .width
    mov esi, 3
    cmp eax, 0x1000000
    jb .width
    mov esi, 4
.width:
    mov edi, ecx                     ; save lane
    shl edi, 1                       ; 2 * lane
    mov r8d, esi
    dec r8d                          ; 0..3 selector
    mov cl, dil
    shl r8d, cl
    shr edi, 1
    mov ecx, edi                     ; restore lane
    or edx, r8d
    ; write value little-endian
    lea rdi, [r12 + rbp]
    add rdi, r10
    mov [rdi], al
    cmp esi, 1
    je .w_done
    shr eax, 8
    mov [rdi + 1], al
    cmp esi, 2
    je .w_done
    shr eax, 8
    mov [rdi + 2], al
    cmp esi, 3
    je .w_done
    shr eax, 8
    mov [rdi + 3], al
.w_done:
    add r10, rsi
    inc ecx
    jmp .lane
.group_done:
    mov [r12 + r11], dl
    ; r11 is the group index and ecx the emitted lane count
    mov r9, r11
    shl r9, 2
    add r9, rcx
    jmp .group
.done:
    mov rax, rbp
    add rax, r10
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    mov qword [r15], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, SVB_EINVAL
    jmp .ret
.overflow:
    mov eax, SVB_EOVERFLOW
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; streamvbyte_u32_decode: rdi src, rsi len, rdx count, rcx dst, r8 cap,
;                         r9 out_len
streamvbyte_u32_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r9, r9
    jz .einval
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov r14, rcx
    mov r15, r9
    test r12, r12
    jz .empty
    test rbx, rbx
    jz .einval
    test r14, r14
    jz .einval
    ; output cap must hold count u32 values
    mov rax, r12
    shr rax, 62
    jnz .overflow
    mov rax, r12
    shl rax, 2
    cmp rax, r8
    ja .overflow
    ; control bytes
    mov rbp, r12
    add rbp, 3
    jc .malformed
    shr rbp, 2
    cmp rbp, r13
    ja .malformed
    ; payload starts at src + control bytes
    lea rbx, [rbx + rbp]
    mov r10, r13
    sub r10, rbp                     ; payload length
    xor r9d, r9d                     ; value index
    xor r11d, r11d                   ; payload offset
.group:
    cmp r9, r12
    jae .end
    mov rax, r9
    shr rax, 2
    movzx edx, byte [rdi + rax]      ; control byte (rdi still src? saved below)
    ; rdi is caller-clobbered by no calls here; use original source in rdi
    xor ecx, ecx
.lane:
    cmp ecx, 4
    jae .next_group
    cmp r9, r12
    jae .next_group
    mov esi, edx
    mov eax, ecx
    shl eax, 1
    mov cl, al
    shr esi, cl
    and esi, 3
    inc esi                          ; width 1..4
    lea rax, [r11 + rsi]
    cmp rax, r10
    ja .malformed
    ; load little-endian
    xor eax, eax
    movzx eax, byte [rbx + r11]
    cmp esi, 1
    je .store
    movzx ecx, byte [rbx + r11 + 1]
    shl ecx, 8
    or eax, ecx
    cmp esi, 2
    je .store
    movzx ecx, byte [rbx + r11 + 2]
    shl ecx, 16
    or eax, ecx
    cmp esi, 3
    je .store
    movzx ecx, byte [rbx + r11 + 3]
    shl ecx, 24
    or eax, ecx
.store:
    mov [r14 + r9*4], eax
    add r11, rsi
    inc r9
    ; restore lane counter: lane increments must not be confused with cl
    ; Recompute control/lane from r9 below instead of keeping ecx.
    jmp .lane_recompute
.lane_recompute:
    mov ecx, r9d
    and ecx, 3
    jz .group
    jmp .lane
.next_group:
    ; advance to the next group boundary
    mov rax, r9
    add rax, 3
    and rax, -4
    mov r9, rax
    jmp .group
.end:
    cmp r11, r10
    jne .malformed
    mov rax, r12
    shl rax, 2
    mov [r15], rax
    xor eax, eax
    jmp .ret
.empty:
    mov qword [r15], 0
    xor eax, eax
    jmp .ret
.einval:
    mov eax, SVB_EINVAL
    jmp .ret
.overflow:
    mov eax, SVB_EOVERFLOW
    jmp .ret
.malformed:
    mov eax, SVB_EMALFORMED
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

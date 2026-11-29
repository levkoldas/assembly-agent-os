; dct8_f32.asm - direct orthonormal 8-point DCT-II and transpose inverse.

format ELF64
use64

include 'dct8_f32.inc'

public dct8_f32
public idct8_f32

section '.text' executable

dct8_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    lea r8, [dct8_matrix]
    xor eax, eax                    ; k
.row:
    cmp eax, DCT8_N
    jae .done
    mov r9, rax
    shl r9, 5
    add r9, r8
    xorps xmm0, xmm0
    xor ecx, ecx                    ; n
.col:
    cmp ecx, DCT8_N
    jae .store
    movss xmm1, [rdi + rcx*4]
    mulss xmm1, [r9 + rcx*4]
    addss xmm0, xmm1
    inc ecx
    jmp .col
.store:
    movss [rsi + rax*4], xmm0
    inc eax
    jmp .row
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

idct8_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    lea r8, [dct8_matrix]
    xor eax, eax                    ; n
.row:
    cmp eax, DCT8_N
    jae .done
    xorps xmm0, xmm0
    xor ecx, ecx                    ; k
.col:
    cmp ecx, DCT8_N
    jae .store
    mov r9, rcx
    shl r9, 5
    add r9, r8
    movss xmm1, [rdi + rcx*4]
    mulss xmm1, [r9 + rax*4]
    addss xmm0, xmm1
    inc ecx
    jmp .col
.store:
    movss [rsi + rax*4], xmm0
    inc eax
    jmp .row
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 32
dct8_matrix:
    dd 0x3EB504F3, 0x3EB504F3, 0x3EB504F3, 0x3EB504F3, 0x3EB504F3, 0x3EB504F3, 0x3EB504F3, 0x3EB504F3
    dd 0x3EFB14BE, 0x3ED4DB31, 0x3E8E39DA, 0x3DC7C5C2, 0xBDC7C5C2, 0xBE8E39DA, 0xBED4DB31, 0xBEFB14BE
    dd 0x3EEC835E, 0x3E43EF15, 0xBE43EF15, 0xBEEC835E, 0xBEEC835E, 0xBE43EF15, 0x3E43EF15, 0x3EEC835E
    dd 0x3ED4DB31, 0xBDC7C5C2, 0xBEFB14BE, 0xBE8E39DA, 0x3E8E39DA, 0x3EFB14BE, 0x3DC7C5C2, 0xBED4DB31
    dd 0x3EB504F3, 0xBEB504F3, 0xBEB504F3, 0x3EB504F3, 0x3EB504F3, 0xBEB504F3, 0xBEB504F3, 0x3EB504F3
    dd 0x3E8E39DA, 0xBEFB14BE, 0x3DC7C5C2, 0x3ED4DB31, 0xBED4DB31, 0xBDC7C5C2, 0x3EFB14BE, 0xBE8E39DA
    dd 0x3E43EF15, 0xBEEC835E, 0x3EEC835E, 0xBE43EF15, 0xBE43EF15, 0x3EEC835E, 0xBEEC835E, 0x3E43EF15
    dd 0x3DC7C5C2, 0xBE8E39DA, 0x3ED4DB31, 0xBEFB14BE, 0x3EFB14BE, 0xBED4DB31, 0x3E8E39DA, 0xBDC7C5C2

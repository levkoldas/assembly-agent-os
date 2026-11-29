include 'color_srgb.inc'

format ELF64
use64

section '.rodata' align 16
include 'color_srgb_tables.inc'
srgb_one:
    dd SRGB_ONE
srgb_255:
    dd SRGB_255
srgb_65535:
    dd SRGB_65535

section '.text' executable

public color_srgb_decode_u16
public color_srgb_encode_u8
public srgb_rgba_u8_to_linear_f32
public linear_f32_to_srgb_rgba_u8
public blend_premul_f32

; xmm0 = linear value -> eax sRGB code (nearest UNORM16 table entry)
srgb_encode_f32:
    xorps xmm1, xmm1
    maxss xmm0, xmm1
    movss xmm1, [srgb_one]
    minss xmm0, xmm1
    movss xmm1, [srgb_65535]
    mulss xmm0, xmm1
    cvtss2si eax, xmm0
    cmp eax, 65535
    jle .clamped
    mov eax, 65535
.clamped:
    lea r8, [color_srgb_encode_u8]
    movzx eax, byte [r8 + rax]
    ret

; rdi=RGBA8 src, rsi=f32 dst, rdx=pixels
srgb_rgba_u8_to_linear_f32:
    test rdx, rdx
    jz .ok
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    lea r8, [srgb_linear_table]
    lea r9, [srgb_alpha_table]
.loop:
    movzx eax, byte [rdi + 3]
    movss xmm4, [r9 + rax * 4]
    movss [rsi + 12], xmm4
    movzx eax, byte [rdi]
    movss xmm0, [r8 + rax * 4]
    mulss xmm0, xmm4
    movss [rsi], xmm0
    movzx eax, byte [rdi + 1]
    movss xmm0, [r8 + rax * 4]
    mulss xmm0, xmm4
    movss [rsi + 4], xmm0
    movzx eax, byte [rdi + 2]
    movss xmm0, [r8 + rax * 4]
    mulss xmm0, xmm4
    movss [rsi + 8], xmm0
    add rdi, 4
    add rsi, 16
    dec rdx
    jnz .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, COLOR_EINVAL
    ret

; rdi=f32 src, rsi=RGBA8 dst, rdx=pixels
linear_f32_to_srgb_rgba_u8:
    test rdx, rdx
    jz .ok
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    mov rbx, rdx
.loop:
    movss xmm5, [rdi + 12]
    xorps xmm1, xmm1
    maxss xmm5, xmm1
    movss xmm1, [srgb_one]
    minss xmm5, xmm1
    xor r9d, r9d
    xorps xmm1, xmm1
    ucomiss xmm5, xmm1
    jne .nonzero_alpha
    jp .nonzero_alpha
    mov r9d, 1
.nonzero_alpha:
    movss xmm0, [rdi]
    test r9b, r9b
    jnz .zero_r
    divss xmm0, xmm5
.zero_r:
    call srgb_encode_f32
    mov [rsi], al
    movss xmm0, [rdi + 4]
    test r9b, r9b
    jnz .zero_g
    divss xmm0, xmm5
.zero_g:
    call srgb_encode_f32
    mov [rsi + 1], al
    movss xmm0, [rdi + 8]
    test r9b, r9b
    jnz .zero_b
    divss xmm0, xmm5
.zero_b:
    call srgb_encode_f32
    mov [rsi + 2], al

    movss xmm0, xmm5
    movss xmm1, [srgb_255]
    mulss xmm0, xmm1
    cvtss2si eax, xmm0
    mov [rsi + 3], al

    add rdi, 16
    add rsi, 4
    dec rbx
    jnz .loop
    pop rbx
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, COLOR_EINVAL
    ret

; rdi=dst, rsi=src, rdx=pixels
blend_premul_f32:
    test rdx, rdx
    jz .ok
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    movss xmm3, [srgb_one]
.loop:
    movss xmm0, [rsi + 12]
    movss xmm1, xmm3
    subss xmm1, xmm0
    movss xmm2, [rdi]
    mulss xmm2, xmm1
    addss xmm2, [rsi]
    movss [rdi], xmm2
    movss xmm2, [rdi + 4]
    mulss xmm2, xmm1
    addss xmm2, [rsi + 4]
    movss [rdi + 4], xmm2
    movss xmm2, [rdi + 8]
    mulss xmm2, xmm1
    addss xmm2, [rsi + 8]
    movss [rdi + 8], xmm2
    movss xmm2, [rdi + 12]
    mulss xmm2, xmm1
    addss xmm2, xmm0
    movss [rdi + 12], xmm2
    add rdi, 16
    add rsi, 16
    dec rdx
    jnz .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, COLOR_EINVAL
    ret


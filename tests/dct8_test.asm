; Independent 8-point orthonormal DCT tests.
format ELF64
use64
include '../lib/numeric/dct8_f32.inc'
extrn dct8_f32
extrn idct8_f32

section '.text' executable
public _start
_start:
    cld
    ; DC input transforms to sqrt(8) at coefficient 0 and zeros elsewhere.
    lea rdi, [dc_in]
    lea rsi, [work1]
    call dct8_f32
    test eax, eax
    jnz fail1
    movss xmm0, [work1]
    subss xmm0, [sqrt8]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail6
    mov r12d, 1
.dczero:
    cmp r12d, 8
    jae .impulse
    movss xmm0, [work1 + r12*4]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail7
    inc r12d
    jmp .dczero

.impulse:
    lea rdi, [impulse_in]
    lea rsi, [work1]
    call dct8_f32
    test eax, eax
    jnz fail8
    xor r12d, r12d
.imploop:
    cmp r12d, 8
    jae .roundtrip
    movss xmm0, [work1 + r12*4]
    subss xmm0, [impulse_expected + r12*4]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail9
    inc r12d
    jmp .imploop

.roundtrip:
    lea rdi, [ramp]
    lea rsi, [work1]
    call dct8_f32
    test eax, eax
    jnz fail3
    lea rdi, [work1]
    lea rsi, [work2]
    call idct8_f32
    test eax, eax
    jnz fail3
    xor r12d, r12d
.rloop:
    cmp r12d, 8
    jae .errors
    movss xmm0, [work2 + r12*4]
    subss xmm0, [ramp + r12*4]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail3
    inc r12d
    jmp .rloop

.errors:
    xor edi, edi
    lea rsi, [work1]
    call dct8_f32
    test eax, eax
    jz fail4
    lea rdi, [work1]
    mov rsi, rdi
    call dct8_f32
    test eax, eax
    jz fail4
    lea rdi, [work1]
    xor esi, esi
    call idct8_f32
    test eax, eax
    jz fail4

    mov eax, 60
    xor edi, edi
    syscall

; abs_f32(xmm0) -> xmm0 absolute value
abs_f32:
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    movd xmm0, eax
    ret

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
    jmp fail
fail9:
    mov eax, 9
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
dc_in:      dd 0x3F800000, 0x3F800000, 0x3F800000, 0x3F800000, 0x3F800000, 0x3F800000, 0x3F800000, 0x3F800000
impulse_in: dd 0x3F800000, 0, 0, 0, 0, 0, 0, 0
ramp:       dd 0x3F800000, 0x40000000, 0x40400000, 0x40800000, 0x40A00000, 0x40C00000, 0x40E00000, 0x41000000
impulse_expected: dd 0x3EB504F3, 0x3EFB14BE, 0x3EEC835E, 0x3ED4DB31, 0x3EB504F3, 0x3E8E39DA, 0x3E43EF15, 0x3DC7C5C2
sqrt8:      dd 0x403504F3
tol:        dd 0x3727C5AC

section '.bss' writeable align 16
work1: rd 8
work2: rd 8

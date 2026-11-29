format ELF64
use64
include 'layouts.inc'
public cursor_u32_next

section '.text' executable align 16
; rdi -> caller-owned CursorU32; edx = 1/item or 0/end, eax = item or 0.
cursor_u32_next:
    mov rcx, [rdi + CU32.position]
    cmp rcx, [rdi + CU32.count]
    jae .end
    mov r8, [rdi + CU32.data]
    mov eax, [r8 + rcx * 4]
    inc rcx
    mov [rdi + CU32.position], rcx
    mov edx, 1
    ret
.end:
    xor eax, eax
    xor edx, edx
    ret

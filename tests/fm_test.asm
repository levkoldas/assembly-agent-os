; Independent FM-index tests over "banana".
format ELF64
use64
include '../lib/text/suffix_array_u8.inc'
include '../lib/text/fm_index_u8.inc'
extrn fm_build
extrn fm_search
extrn fm_inverse

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call fm_build
    test eax, eax
    jnz fail1
    cmp dword [ctx + FM_VALID], 1
    jne fail1
    cmp qword [ctx + FM_BLOCKS], 1
    jne fail1

    lea rdi, [ctx]
    lea rsi, [pat_ana]
    mov edx, 3
    call fm_search
    cmp rax, 2
    jne fail2
    lea rdi, [ctx]
    lea rsi, [pat_na]
    mov edx, 2
    call fm_search
    cmp rax, 2
    jne fail2
    lea rdi, [ctx]
    lea rsi, [pat_a]
    mov edx, 1
    call fm_search
    cmp rax, 3
    jne fail2
    lea rdi, [ctx]
    lea rsi, [text]
    mov edx, 6
    call fm_search
    cmp rax, 1
    jne fail2
    lea rdi, [ctx]
    lea rsi, [pat_anan]
    mov edx, 4
    call fm_search
    cmp rax, 1
    jne fail2
    lea rdi, [ctx]
    lea rsi, [pat_x]
    mov edx, 1
    call fm_search
    test rax, rax
    jnz fail3

    ; Inverse BWT restores the original bytes.
    lea rdi, [ctx]
    lea rsi, [inverse]
    mov edx, 6
    lea rcx, [next]
    lea r8, [counts2]
    call fm_inverse
    cmp rax, 6
    jne fail5
    lea rdi, [inverse]
    lea rsi, [text]
    mov ecx, 6
.cmp_inv:
    test ecx, ecx
    jz .inv_capacity
    mov al, [rdi]
    cmp al, [rsi]
    jne fail5
    inc rdi
    inc rsi
    dec ecx
    jmp .cmp_inv
.inv_capacity:
    lea rdi, [ctx]
    lea rsi, [inverse]
    mov edx, 5
    lea rcx, [next]
    lea r8, [counts2]
    call fm_inverse
    cmp rax, -1
    jne fail5

    lea rdi, [ctx]
    xor esi, esi
    mov edx, 1
    call fm_search
    cmp rax, -1
    jne fail4
    lea rdi, [ctx]
    lea rsi, [pat_a]
    xor edx, edx
    call fm_search
    cmp rax, -1
    jne fail4

    ; n+1 exactly 256: rank at the final position must use the extra
    ; checkpoint block, not read past the ck array.
    lea rdi, [ctx2]
    call fm_build
    test eax, eax
    jnz fail1
    cmp qword [ctx2 + FM_BLOCKS], 2
    jne fail1
    lea rdi, [ctx2]
    lea rsi, [pat_a]
    mov edx, 1
    call fm_search
    cmp rax, 255
    jne fail2
    lea rdi, [ctx2]
    lea rsi, [pat_x]
    mov edx, 1
    call fm_search
    test rax, rax
    jnz fail3

    xor edi, edi
    mov eax, 60
    syscall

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
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
text: db 'banana'
pat_ana: db 'ana'
pat_na: db 'na'
pat_a: db 'a'
pat_anan: db 'anan'
pat_x: db 'x'
text2: times 255 db 'a'

section '.data' align 16
ctx:
    dq text
    dq 6
    dq ext
    dq bwt
    dq counts
    dq ck
    dq sa
    dq 0
    dq 0
    dd 0
    dd 0
ctx2:
    dq text2
    dq 255
    dq ext2
    dq bwt2
    dq counts
    dq ck2
    dq sa2
    dq fmwork2
    dq 0
    dd 0
    dd 0

section '.bss' writeable align 16
ext: rb 7
bwt: rb 7
counts: rd 256
ck: rd 256
sa: rd 7
next: rd 7
counts2: rd 256
inverse: rb 6
ext2: rb 256
bwt2: rb 256
ck2: rd 512
sa2: rd 256
fmwork2: rb 256 + 8 * 256 + SA_WORK_FIXED + SA_WORK_PART

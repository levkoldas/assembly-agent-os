; Independent u8 GEMM and affine dequantization tests.

format ELF64
use64
include '../lib/numeric/gemm_u8.inc'
extrn gemm_u8_i32
extrn gemm_u8_affine_f32

M = 3
N = 4
K = 5
KMAX = GEM_U8_KMAX

section '.text' executable
public _start
_start:
    cld
    ; Fill A and B deterministically.
    xor ecx, ecx
.fill_ab:
    cmp ecx, M*K
    jae .fill_b
    mov eax, ecx
    imul eax, 37
    add eax, 11
    xor edx, edx
    mov esi, 251
    div esi
    mov [a + rcx], dl
    inc ecx
    jmp .fill_ab
.fill_b:
    xor ecx, ecx
.fill_bb:
    cmp ecx, K*N
    jae .sums
    mov eax, ecx
    imul eax, 53
    add eax, 7
    xor edx, edx
    mov esi, 251
    div esi
    mov [b + rcx], dl
    inc ecx
    jmp .fill_bb
.sums:
    ; Reference row and column sums.
    xor r8d, r8d
.sum_i:
    cmp r8d, M
    jae .sum_cols
    xor r10d, r10d
    xor r11d, r11d
.sum_ik:
    cmp r10d, K
    jae .sum_istore
    mov eax, r8d
    imul eax, K
    add eax, r10d
    movzx edx, byte [a + rax]
    add r11d, edx
    inc r10d
    jmp .sum_ik
.sum_istore:
    mov [rowsum_ref + r8*4], r11d
    inc r8d
    jmp .sum_i
.sum_cols:
    xor r9d, r9d
.sum_j:
    cmp r9d, N
    jae .reference
    xor r10d, r10d
    xor r11d, r11d
.sum_jk:
    cmp r10d, K
    jae .sum_jstore
    mov eax, r10d
    imul eax, N
    add eax, r9d
    movzx edx, byte [b + rax]
    add r11d, edx
    inc r10d
    jmp .sum_jk
.sum_jstore:
    mov [colsum_ref + r9*4], r11d
    inc r9d
    jmp .sum_j
.reference:
    ; Widened reference product.
    xor r8d, r8d
.ref_i:
    cmp r8d, M
    jae .call_raw
    xor r9d, r9d
.ref_j:
    cmp r9d, N
    jae .ref_next_i
    xor r10d, r10d
    xor r11d, r11d
.ref_k:
    cmp r10d, K
    jae .ref_store
    mov eax, r8d
    imul eax, K
    add eax, r10d
    movzx edx, byte [a + rax]
    mov eax, r10d
    imul eax, N
    add eax, r9d
    movzx ecx, byte [b + rax]
    imul edx, ecx
    add r11d, edx
    inc r10d
    jmp .ref_k
.ref_store:
    mov eax, r8d
    imul eax, N
    add eax, r9d
    mov [cref + rax*4], r11d
    inc r9d
    jmp .ref_j
.ref_next_i:
    inc r8d
    jmp .ref_i

.call_raw:
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [c]
    mov ecx, M
    mov r8d, N
    mov r9d, K
    call gemm_u8_i32
    cmp eax, GEM_U8_OK
    jne fail1
    xor ecx, ecx
.cmp_raw:
    cmp ecx, M*N
    jae .affine
    mov eax, [c + rcx*4]
    cmp eax, [cref + rcx*4]
    jne fail1
    inc ecx
    jmp .cmp_raw

.affine:
    ; Zero points and scales.
    mov dword [za], 11
    mov dword [za + 4], 23
    mov dword [za + 8], 37
    mov dword [zb], 5
    mov dword [zb + 4], 17
    mov dword [zb + 8], 29
    mov dword [zb + 12], 41
    mov dword [sa], 0x3F000000       ; 0.5
    mov dword [sa + 4], 0x3E800000   ; 0.25
    mov dword [sa + 8], 0x3E000000   ; 0.125
    mov dword [sb], 0x3F400000       ; 0.75
    mov dword [sb + 4], 0x3FC00000   ; 1.5
    mov dword [sb + 8], 0x40000000   ; 2.0
    mov dword [sb + 12], 0xBE99999A  ; -0.3
    ; Reference centered output.
    xor r8d, r8d
.ar_i:
    cmp r8d, M
    jae .call_aff
    xor r9d, r9d
.ar_j:
    cmp r9d, N
    jae .ar_next_i
    mov eax, r8d
    imul eax, N
    add eax, r9d
    movsxd r11, dword [cref + rax*4]
    movsxd rcx, dword [za + r8*4]
    movsxd rdx, dword [colsum_ref + r9*4]
    imul rcx, rdx
    sub r11, rcx
    movsxd rcx, dword [zb + r9*4]
    movsxd rdx, dword [rowsum_ref + r8*4]
    imul rcx, rdx
    sub r11, rcx
    movsxd rcx, dword [za + r8*4]
    movsxd rdx, dword [zb + r9*4]
    imul rcx, rdx
    imul rcx, K
    add r11, rcx
    cvtsi2ss xmm0, r11
    movss xmm1, [sa + r8*4]
    mulss xmm0, xmm1
    movss xmm1, [sb + r9*4]
    mulss xmm0, xmm1
    mov eax, r8d
    imul eax, N
    add eax, r9d
    movss [aref + rax*4], xmm0
    inc r9d
    jmp .ar_j
.ar_next_i:
    inc r8d
    jmp .ar_i

.call_aff:
    lea rdi, [actx]
    call gemm_u8_affine_f32
    cmp eax, GEM_U8_OK
    jne fail2
    xor ecx, ecx
.cmp_aff:
    cmp ecx, M*N
    jae .kmax
    movss xmm0, [affout + rcx*4]
    movss xmm1, [aref + rcx*4]
    subss xmm0, xmm1
    andps xmm0, [abs_mask]
    comiss xmm0, [tol_aff]
    ja fail2
    inc ecx
    jmp .cmp_aff

.kmax:
    ; Maximum safe K: 33025 products of 255*255.
    mov ecx, KMAX
    lea rdi, [ak]
    lea rsi, [bk]
    mov al, 255
    rep stosb
    mov ecx, KMAX
    lea rdi, [bk]
    rep stosb
    lea rdi, [ak]
    lea rsi, [bk]
    lea rdx, [ck]
    mov ecx, 1
    mov r8d, 1
    mov r9d, KMAX
    call gemm_u8_i32
    cmp eax, GEM_U8_OK
    jne fail3
    cmp dword [ck], 2147450625
    jne fail3
    ; One more element exceeds the proved i32 bound.
    lea rdi, [ak]
    lea rsi, [bk]
    lea rdx, [ck]
    mov ecx, 1
    mov r8d, 1
    mov r9d, KMAX + 1
    call gemm_u8_i32
    cmp eax, GEM_U8_EK
    jne fail3

    ; Affine cancellation at the same bound: 255 zero points cancel the
    ; 65025*K correction exactly.
    mov dword [zaK], 255
    mov dword [zbK], 255
    mov dword [saK], 0x3F800000
    mov dword [sbK], 0x3F800000
    lea rdi, [actxK]
    call gemm_u8_affine_f32
    cmp eax, GEM_U8_OK
    jne fail3
    movss xmm0, [affK]
    xorps xmm1, xmm1
    comiss xmm0, xmm1
    jne fail3

    ; Invalid and null arguments.
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [c]
    xor ecx, ecx
    mov r8d, N
    mov r9d, K
    call gemm_u8_i32
    cmp eax, GEM_U8_EINVAL
    jne fail4
    lea rdi, [actx]
    mov qword [actx + GEM_U8_ZA], 0
    call gemm_u8_affine_f32
    cmp eax, GEM_U8_EINVAL
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
tol_aff:  dd 1.0

section '.data' writeable align 16
actx:
    dq a
    dq b
    dq affout
    dd M
    dd N
    dd K
    dd 0
    dq za
    dq zb
    dq sa
    dq sb
    dq rowsum
    dq colsum

actxK:
    dq ak
    dq bk
    dq affK
    dd 1
    dd 1
    dd KMAX
    dd 0
    dq zaK
    dq zbK
    dq saK
    dq sbK
    dq rowK
    dq colK

section '.bss' writeable align 16
a:      rb M*K
b:      rb K*N
c:      rd M*N
cref:   rd M*N
za:     rd M
zb:     rd N
sa:     rd M
sb:     rd N
rowsum: rd M
colsum: rd N
rowsum_ref: rd M
colsum_ref: rd N
affout: rd M*N
aref:   rd M*N
ak:     rb KMAX
bk:     rb KMAX
ck:     rd 1
zaK:    rd 1
zbK:    rd 1
saK:    rd 1
sbK:    rd 1
rowK:   rd 1
colK:   rd 1
affK:   rd 1

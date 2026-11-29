; Independent wavelet matrix tests against a sorted reference.
format ELF64
use64
include '../lib/index/wavelet_u32.inc'
extrn wavelet_u32_build
extrn wavelet_u32_access
extrn wavelet_u32_rank
extrn wavelet_u32_range
extrn wavelet_u32_quantile

section '.text' executable
public _start
_start:
    cld
    lea rax, [ctx]
    mov qword [rax + WAVELET_U32_N], 8
    mov dword [rax + WAVELET_U32_LEVELS], 4
    lea rcx, [ctx_bits]
    mov [rax + WAVELET_U32_BITS], rcx
    lea rcx, [ctx_prefix]
    mov [rax + WAVELET_U32_PREFIX], rcx
    lea rcx, [ctx_zeros]
    mov [rax + WAVELET_U32_ZEROS], rcx
    lea rcx, [ctx_scratch]
    mov [rax + WAVELET_U32_SCRATCH], rcx
    lea rcx, [ctx_scratch2]
    mov [rax + WAVELET_U32_SCRATCH2], rcx

    lea rax, [ctx2]
    mov qword [rax + WAVELET_U32_N], 3
    mov dword [rax + WAVELET_U32_LEVELS], 4
    lea rcx, [ctx2_bits]
    mov [rax + WAVELET_U32_BITS], rcx
    lea rcx, [ctx2_prefix]
    mov [rax + WAVELET_U32_PREFIX], rcx
    lea rcx, [ctx2_zeros]
    mov [rax + WAVELET_U32_ZEROS], rcx
    lea rcx, [ctx2_scratch]
    mov [rax + WAVELET_U32_SCRATCH], rcx
    lea rcx, [ctx2_scratch2]
    mov [rax + WAVELET_U32_SCRATCH2], rcx

    lea rdi, [ctx]
    lea rsi, [input]
    call wavelet_u32_build
    test eax, eax
    jnz fail1

    ; Access preserves the original order.
    xor r12d, r12d
.access:
    cmp r12d, 8
    jae .rank
    lea rdi, [ctx]
    mov rsi, r12
    lea rdx, [out_value]
    call wavelet_u32_access
    test eax, eax
    jnz fail2
    mov eax, [out_value]
    cmp eax, [input + r12*4]
    jne fail2
    inc r12d
    jmp .access

.rank:
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 8
    lea rcx, [out_count]
    call wavelet_u32_rank
    test eax, eax
    jnz fail3
    cmp qword [out_count], 2
    jne fail3
    lea rdi, [ctx]
    mov esi, 0
    mov edx, 8
    lea rcx, [out_count]
    call wavelet_u32_rank
    test eax, eax
    jnz fail3
    cmp qword [out_count], 1
    jne fail3
    lea rdi, [ctx]
    mov esi, 4
    mov edx, 8
    lea rcx, [out_count]
    call wavelet_u32_rank
    test eax, eax
    jnz fail3
    cmp qword [out_count], 0
    jne fail3

    ; Half-open range [2,7): 7,3,3,9,0 contains two 3s.
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 2
    mov ecx, 7
    lea r8, [out_count]
    call wavelet_u32_range
    test eax, eax
    jnz fail4
    cmp qword [out_count], 2
    jne fail4
    ; Empty interval.
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 4
    mov ecx, 4
    lea r8, [out_count]
    call wavelet_u32_range
    test eax, eax
    jnz fail4
    cmp qword [out_count], 0
    jne fail4

    ; Quantiles reproduce the sorted sequence.
    xor r12d, r12d
.quantile:
    cmp r12d, 8
    jae .invalid
    lea rdi, [ctx]
    mov rsi, r12
    lea rdx, [out_value]
    call wavelet_u32_quantile
    test eax, eax
    jnz fail5
    mov eax, [out_value]
    cmp eax, [sorted + r12*4]
    jne fail5
    inc r12d
    jmp .quantile

.invalid:
    lea rdi, [ctx]
    mov esi, 8
    lea rdx, [out_value]
    call wavelet_u32_access
    test eax, eax
    jz fail6
    lea rdi, [ctx]
    mov esi, 8
    lea rdx, [out_value]
    call wavelet_u32_quantile
    test eax, eax
    jz fail6
    ; A value outside the selected four levels is rejected.
    lea rdi, [ctx]
    mov esi, 16
    mov edx, 8
    lea rcx, [out_count]
    call wavelet_u32_rank
    test eax, eax
    jz fail6
    ; Invalid interval.
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 5
    mov ecx, 4
    lea r8, [out_count]
    call wavelet_u32_range
    test eax, eax
    jz fail6

    ; Building a value that needs more levels is a range error and leaves
    ; the context unusable.
    lea rdi, [ctx2]
    lea rsi, [input_bad]
    call wavelet_u32_build
    cmp eax, 2
    jne fail7
    lea rdi, [ctx2]
    mov esi, 0
    lea rdx, [out_value]
    call wavelet_u32_access
    test eax, eax
    jz fail7

    mov eax, 60
    xor edi, edi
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
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
input:     dd 5,1,7,3,3,9,0,2
input_bad: dd 5,16,7
sorted:    dd 0,1,2,3,3,5,7,9

section '.bss' writeable align 64
ctx:  rb WAVELET_U32_SIZE
ctx2: rb WAVELET_U32_SIZE
out_value: rq 1
out_count: rq 1
ctx_bits:   rq 4
ctx_prefix: rd 8
ctx_zeros:  rd 4
ctx_scratch:  rd 8
ctx_scratch2: rd 8
ctx2_bits:   rq 4
ctx2_prefix: rd 8
ctx2_zeros:  rd 4
ctx2_scratch:  rd 3
ctx2_scratch2: rd 3

; Independent select_bits tests against a bit-by-bit enumeration.
format ELF64
use64
include '../lib/bits/rank_bits.inc'
include '../lib/bits/select_bits.inc'
extrn rank_bits_bytes
extrn rank_bits_build
extrn select_bits

section '.text' executable
public _start
_start:
    cld
    lea r12, [cases]
    xor r15d, r15d
.case:
    mov r13, [r12 + r15*8]
    cmp r13, -1
    je .done
    lea rdi, [words]
    mov rsi, r13
    call fill_bits
    mov rdi, r13
    call rank_bits_bytes
    mov [dirbytes], rax
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, [dirbytes]
    call rank_bits_build
    test eax, eax
    jnz fail1
    ; enumerate every set bit and compare with select
    xor r14d, r14d                   ; k
    xor ebx, ebx                     ; bit
.bit:
    cmp rbx, r13
    jae .end
    bt [words], rbx
    jnc .nextbit
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, r14
    call select_bits
    cmp rax, rbx
    jne fail2
    inc r14d
.nextbit:
    inc rbx
    jmp .bit
.end:
    ; k == total is out of range
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, r14
    call select_bits
    cmp rax, -1
    jne fail3
    ; k beyond total is out of range
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    lea rcx, [r14 + 1]
    call select_bits
    cmp rax, -1
    jne fail3
    ; nbits zero is out of range even with k zero
    cmp r13, 0
    jne .nextcase
    lea rdi, [words]
    xor esi, esi
    lea rdx, [dir]
    xor ecx, ecx
    call select_bits
    cmp rax, -1
    jne fail3
.nextcase:
    inc r15d
    jmp .case
.done:
    ; duplicate directories with different patterns interleaved
    lea rdi, [words2]
    mov esi, 5000
    call fill_bits2
    lea rdi, [words2]
    mov esi, 5000
    lea rdx, [dir2]
    mov ecx, 48
    call rank_bits_build
    test eax, eax
    jnz fail1
    lea rdi, [words]
    mov esi, 5000
    call fill_bits
    lea rdi, [words]
    mov esi, 5000
    lea rdx, [dir]
    mov ecx, 48
    call rank_bits_build
    test eax, eax
    jnz fail1
    ; compare selected indices for both patterns
    xor r14d, r14d
    xor r15d, r15d
    xor ebx, ebx
.two_scan:
    cmp rbx, 5000
    jae .two_done
    bt [words], rbx
    jnc .two_b
    lea rdi, [words]
    mov esi, 5000
    lea rdx, [dir]
    mov rcx, r14
    call select_bits
    cmp rax, rbx
    jne fail4
    inc r14d
.two_b:
    bt [words2], rbx
    jnc .two_b2
    lea rdi, [words2]
    mov esi, 5000
    lea rdx, [dir2]
    mov rcx, r15
    call select_bits
    cmp rax, rbx
    jne fail4
    inc r15d
.two_b2:
    inc rbx
    jmp .two_scan
.two_done:
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

fill_bits:
    mov rax, 0x9E3779B97F4A7C15
    jmp fill_common
fill_bits2:
    mov rax, 0xD1B54A32D192ED03
fill_common:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, r12
    add r13, 63
    shr r13, 6
    xor ecx, ecx
.loop:
    cmp rcx, r13
    jae .tail
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [rbx + rcx*8], rax
    inc rcx
    jmp .loop
.tail:
    mov ecx, r12d
    and ecx, 63
    jz .done
    mov rax, 1
    shl rax, cl
    dec rax
    mov rdx, [rbx + r13*8 - 8]
    and rdx, rax
    not rax
    or rdx, rax
    mov [rbx + r13*8 - 8], rdx
.done:
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 16
cases: dq 0, 1, 63, 64, 65, 511, 512, 513, 1023, 1024, 1025
       dq 4095, 4096, 4097, 5000, 8191, 8192, 10000, 12800, -1

section '.bss' writeable align 64
words: rb 2048
words2: rb 2048
dir: rb 256
dir2: rb 256
dirbytes: rq 1
result: rd 1

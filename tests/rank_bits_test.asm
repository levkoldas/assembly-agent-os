; Independent rank_bits tests against a bit-by-bit reference.
format ELF64
use64
include '../lib/bits/rank_bits.inc'
extrn rank_bits_bytes
extrn rank_bits_build
extrn rank_bits

section '.text' executable
public _start
_start:
    cld
    lea r12, [cases]
    xor r15d, r15d
.case:
    mov r13, [r12 + r15*8]
    cmp r13, -1
    je .cases_done
    ; fill words below nbits with a reproducible pattern and set tail bits
    lea rdi, [words]
    mov rsi, r13
    call fill_bits
    ; expected directory bytes
    mov rax, r13
    add rax, 4095
    shr rax, 12
    imul rax, rax, 24
    cmp rax, 256
    ja fail0
    mov [exp_bytes], rax
    mov rdi, r13
    call rank_bits_bytes
    cmp rax, [exp_bytes]
    jne fail0
    ; capacity one short must be rejected
    cmp qword [exp_bytes], 0
    je .cap_ok
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, [exp_bytes]
    dec rcx
    call rank_bits_build
    cmp eax, 1
    jne fail1
.cap_ok:
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, [exp_bytes]
    call rank_bits_build
    test eax, eax
    jnz fail2
    ; query positions and compare with the bit loop
    xor r14d, r14d
.qloop:
    cmp r14, r13
    ja .qnext
    lea rdi, [words]
    mov rsi, r14
    call naive_rank
    mov [expected], rax
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, r14
    call rank_bits
    cmp rax, [expected]
    jne fail3
    ; advance: every position for small arrays, coarse otherwise
    cmp r13, 2048
    jbe .step1
    add r14, 257
    jmp .qloop
.step1:
    inc r14
    jmp .qloop
.qnext:
    ; query at nbits exactly (already covered by coarse/fine, but ensure)
    lea rdi, [words]
    mov rsi, r13
    call naive_rank
    mov [expected], rax
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov rcx, r13
    call rank_bits
    cmp rax, [expected]
    jne fail3
    ; one past nbits is rejected
    cmp r13, -1
    je .case_next
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    lea rcx, [r13 + 1]
    call rank_bits
    cmp rax, -1
    jne fail4
.case_next:
    inc r15d
    jmp .case
.cases_done:
    ; two independent directories interleaved
    mov r13, 5000
    lea rdi, [words2]
    mov rsi, r13
    call fill_bits
    lea rdi, [words2]
    mov rsi, r13
    lea rdx, [dir2]
    mov ecx, 24 * 2
    call rank_bits_build
    test eax, eax
    jnz fail5
    ; rebuild the first directory for 5000 bits
    mov r13, 5000
    lea rdi, [words]
    mov rsi, r13
    call fill_bits
    lea rdi, [words]
    mov rsi, r13
    lea rdx, [dir]
    mov ecx, 24 * 2
    call rank_bits_build
    test eax, eax
    jnz fail5
    xor r14d, r14d
.two_loop:
    cmp r14, 5001
    ja .two_done
    lea rdi, [words]
    mov rsi, r14
    call naive_rank
    mov [expected], rax
    lea rdi, [words]
    mov rsi, 5000
    lea rdx, [dir]
    mov rcx, r14
    call rank_bits
    cmp rax, [expected]
    jne fail5
    lea rdi, [words2]
    mov rsi, r14
    call naive_rank
    mov [expected], rax
    lea rdi, [words2]
    mov rsi, 5000
    lea rdx, [dir2]
    mov rcx, r14
    call rank_bits
    cmp rax, [expected]
    jne fail5
    add r14, 61
    jmp .two_loop
.two_done:
    xor eax, eax
    jmp report
fail0: mov eax, 1
    jmp report
fail1: mov eax, 2
    jmp report
fail2: mov eax, 3
    jmp report
fail3: mov eax, 4
    jmp report
fail4: mov eax, 5
    jmp report
fail5: mov eax, 6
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

; fill_bits: rdi words, rsi nbits
fill_bits:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rax, 0x123456789ABCDEF1
    mov r13, r12
    add r13, 63
    shr r13, 6
    xor ecx, ecx
.fill:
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
    jmp .fill
.tail:
    mov ecx, r12d
    and ecx, 63
    jz .done
    mov rax, 1
    shl rax, cl
    dec rax
    mov rdx, [rbx + r13*8 - 8]
    mov rcx, r12
    and ecx, 63
    mov r8, 1
    shl r8, cl
    dec r8
    and rdx, r8
    not r8
    or rdx, r8
    mov [rbx + r13*8 - 8], rdx
.done:
    pop r13
    pop r12
    pop rbx
    ret

; naive_rank: rdi words, rsi pos -> rax count
naive_rank:
    xor eax, eax
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .done
    bt [rdi], rcx
    jnc .skip
    inc rax
.skip:
    inc rcx
    jmp .loop
.done:
    ret

section '.rodata' align 16
cases: dq 0, 1, 63, 64, 65, 511, 512, 513, 1023, 1024, 4095, 4096
       dq 4097, 5000, 8191, 8192, 10000, 12800, -1

section '.bss' writeable align 64
words: rb 2048
words2: rb 2048
dir: rb 256
dir2: rb 256
exp_bytes: rq 1
expected: rq 1
result: rd 1

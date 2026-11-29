; Independent bits_u64 tests against bit-by-bit references.
format ELF64
use64
include '../lib/bits/bits_u64.inc'
extrn bits_u64_popcount
extrn bits_u64_set
extrn bits_u64_clear
extrn bits_u64_toggle
extrn bits_u64_test
extrn bits_u64_and
extrn bits_u64_or
extrn bits_u64_xor
extrn bits_u64_andnot
extrn bits_u64_first_set
extrn bits_u64_next_set

section '.text' executable
public _start
_start:
    cld
    ; nbits = 0 behavior
    lea rdi, [a]
    xor esi, esi
    call bits_u64_popcount
    test rax, rax
    jnz fail7
    lea rdi, [a]
    xor esi, esi
    call bits_u64_first_set
    cmp rax, -1
    jne fail7
    lea rdi, [a]
    xor esi, esi
    xor edx, edx
    call bits_u64_next_set
    cmp rax, -1
    jne fail7
    lea rdi, [a]
    xor esi, esi
    xor edx, edx
    call bits_u64_set
    cmp eax, BITS_U64_ERANGE
    jne fail7
    lea rdi, [a]
    xor esi, esi
    xor edx, edx
    call bits_u64_test
    cmp eax, -1
    jne fail7

    ; nbits = 130 with deliberate tail bits set
    lea rdi, [a]
    mov esi, 130
    call fill_set
    lea rdi, [a]
    mov esi, 130
    call naive_popcount
    mov [expected], rax
    lea rdi, [a]
    mov esi, 130
    call bits_u64_popcount
    cmp rax, [expected]
    jne fail1

    ; per-bit set/clear/toggle/test
    xor r12d, r12d
.bitloop:
    cmp r12d, 130
    jae .bitdone
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_test
    mov [expected], rax
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_toggle
    test eax, eax
    jnz fail3
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_test
    mov edx, [expected]
    xor edx, 1
    cmp eax, edx
    jne fail2
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_toggle
    test eax, eax
    jnz fail3
    ; clear then set and verify
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_clear
    test eax, eax
    jnz fail3
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_test
    test eax, eax
    jnz fail2
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_set
    test eax, eax
    jnz fail3
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_test
    cmp eax, 1
    jne fail2
    inc r12d
    jmp .bitloop
.bitdone:
    ; out-of-range operations
    lea rdi, [a]
    mov esi, 130
    mov edx, 130
    call bits_u64_set
    cmp eax, BITS_U64_ERANGE
    jne fail3
    lea rdi, [a]
    mov esi, 130
    mov edx, 130
    call bits_u64_test
    cmp eax, -1
    jne fail3

    ; first/next set for every starting position
    xor r12d, r12d
.search:
    cmp r12d, 131
    ja .search_done
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call naive_next
    mov [expected], rax
    lea rdi, [a]
    mov esi, 130
    mov rdx, r12
    call bits_u64_next_set
    cmp rax, [expected]
    jne fail4
    inc r12d
    jmp .search
.search_done:
    lea rdi, [a]
    mov esi, 130
    xor edx, edx
    call naive_next
    mov [expected], rax
    lea rdi, [a]
    mov esi, 130
    call bits_u64_first_set
    cmp rax, [expected]
    jne fail4

    ; binary operations on 130-bit sets with tail bits set in sources
    lea rdi, [a]
    mov esi, 130
    call fill_set
    lea rdi, [b]
    mov esi, 130
    call fill_set2
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [outbits]
    mov ecx, 130
    call bits_u64_and
    test eax, eax
    jnz fail8
    mov r13d, 0
.bincheck:
    cmp r13d, 130
    jae .bintail
    lea rdi, [a]
    mov esi, 130
    mov rdx, r13
    call bits_u64_test
    mov r14d, eax
    lea rdi, [b]
    mov esi, 130
    mov rdx, r13
    call bits_u64_test
    and r14d, eax
    lea rdi, [outbits]
    mov esi, 130
    mov rdx, r13
    call bits_u64_test
    cmp eax, r14d
    jne fail5
    inc r13d
    jmp .bincheck
.bintail:
    ; all binary variants are exercised for tail clearing
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [outbits]
    mov ecx, 130
    call bits_u64_or
    test eax, eax
    jnz fail8
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [outbits]
    mov ecx, 130
    call bits_u64_xor
    test eax, eax
    jnz fail8
    lea rdi, [a]
    lea rsi, [b]
    lea rdx, [outbits]
    mov ecx, 130
    call bits_u64_andnot
    test eax, eax
    jnz fail8
    mov rax, [outbits + 16]
    mov rcx, 0xFFFFFFFFFFFFFFFC       ; bits 130..191 must be zero
    test rax, rcx
    jnz fail6
    ; invalid binary pointer
    lea rdi, [a]
    lea rsi, [b]
    xor edx, edx
    mov ecx, 130
    call bits_u64_and
    cmp eax, BITS_U64_EINVAL
    jne fail8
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
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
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

; fill_set: rdi words, rsi nbits; tail bits above nbits set
fill_set:
    mov rax, 0x9E3779B97F4A7C15
    jmp fill_common
fill_set2:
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

; naive_popcount: rdi words, rsi nbits -> rax
naive_popcount:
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

; naive_next: rdi words, rsi nbits, rdx from -> rax
naive_next:
    xor eax, eax
    mov rax, rdx
.loop:
    cmp rax, rsi
    jae .none
    bt [rdi], rax
    jc .done
    inc rax
    jmp .loop
.none:
    mov rax, -1
.done:
    ret

section '.bss' writeable align 64
a: rb 64
b: rb 64
outbits: rb 64
expected: rq 1
result: rd 1

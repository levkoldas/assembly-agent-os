; Independent Brotli word-transform tests.
format ELF64
use64
include '../lib/compression/brotli_transform.inc'
extrn brotli_transform_apply

section '.text' executable
public _start
_start:
    cld

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 0
    lea rcx, [exp0]
    mov r8d, 5
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 1
    lea rcx, [exp1]
    mov r8d, 6
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 2
    lea rcx, [exp2]
    mov r8d, 7
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 9
    lea rcx, [exp9]
    mov r8d, 5
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 44
    lea rcx, [exp44]
    mov r8d, 5
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 3
    lea rcx, [exp3]
    mov r8d, 4
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 12
    lea rcx, [exp12]
    mov r8d, 4
    call run_case
    jnz fail

    lea rdi, [word_hello]
    mov esi, 5
    mov edx, 5
    lea rcx, [exp5]
    mov r8d, 10
    call run_case
    jnz fail

    lea rdi, [word_cat]
    mov esi, 3
    mov edx, 73
    lea rcx, [exp73]
    mov r8d, 16
    call run_case
    jnz fail

    lea rdi, [word_x]
    mov esi, 1
    mov edx, 102
    lea rcx, [exp102]
    mov r8d, 3
    call run_case
    jnz fail

    lea rdi, [word_cat]
    mov esi, 3
    mov edx, 120
    lea rcx, [exp120]
    mov r8d, 6
    call run_case
    jnz fail

    ; Invalid transform id.
    lea rdi, [word_cat]
    mov esi, 3
    mov edx, BROTLI_TRANSFORM_COUNT
    lea rcx, [outbuf]
    mov r8d, 64
    call brotli_transform_apply
    cmp rax, -1
    jne fail
    ; Invalid word length.
    lea rdi, [word_cat]
    mov esi, 25
    mov edx, 0
    lea rcx, [outbuf]
    mov r8d, 64
    call brotli_transform_apply
    cmp rax, -1
    jne fail
    ; Insufficient output capacity: the length (" the " + 3 + " of the ")
    ; comes back and nothing is written; a null output works with cap 0.
    mov byte [outbuf], 0xa5
    lea rdi, [word_cat]
    mov esi, 3
    mov edx, 73
    lea rcx, [outbuf]
    mov r8d, 15
    call brotli_transform_apply
    cmp rax, 16
    jne fail
    cmp byte [outbuf], 0xa5
    jne fail
    lea rdi, [word_cat]
    mov esi, 3
    mov edx, 73
    xor ecx, ecx
    xor r8d, r8d
    call brotli_transform_apply
    cmp rax, 16
    jne fail
    ; A null output with a nonzero capacity is rejected.
    lea rdi, [word_cat]
    mov esi, 3
    mov edx, 73
    xor ecx, ecx
    mov r8d, 64
    call brotli_transform_apply
    cmp rax, -1
    jne fail

    xor edi, edi
    mov eax, 60
    syscall

; run_case(rdi=word, rsi=len, edx=id, rcx=expected, r8=expected_len)
run_case:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov r14, r8
    mov edx, edx
    lea rcx, [outbuf]
    mov r8d, 64
    mov rdi, rbx
    mov rsi, r12
    call brotli_transform_apply
    cmp rax, r14
    jne .bad
    lea rdi, [outbuf]
    mov rsi, r13
    mov rcx, r14
    repe cmpsb
    jne .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
word_hello: db 'hello'
word_cat: db 'cat'
word_x: db 'x'
exp0: db 'hello'
exp1: db 'hello '
exp2: db ' hello '
exp9: db 'Hello'
exp44: db 'HELLO'
exp3: db 'ello'
exp12: db 'hell'
exp5: db 'hello the '
exp73: db ' the cat of the '
exp102: db 0xc2,0xa0,'x'
exp120: db ' Cat',0x3d,0x27

section '.bss' writeable align 16
outbuf: rb 64

; Independent Unicode normalization tests.

format ELF64
use64
include '../lib/text/unicode_normalization.inc'
extrn unicode_normalize

section '.text' executable
public _start
_start:
    cld
    lea rdi, [eacute]
    mov esi, eacute_len
    mov edx, UN_NFD
    lea rcx, [expect1]
    mov r8d, 3
    call expect
    test eax, eax
    jnz fail6

    lea rdi, [ecomb]
    mov esi, ecomb_len
    mov edx, UN_NFC
    lea rcx, [expect2]
    mov r8d, 2
    call expect
    test eax, eax
    jnz fail7

    lea rdi, [aring]
    mov esi, aring_len
    mov edx, UN_NFD
    lea rcx, [expect3]
    mov r8d, 3
    call expect
    test eax, eax
    jnz fail8

    lea rdi, [acomb]
    mov esi, acomb_len
    mov edx, UN_NFC
    lea rcx, [expect4]
    mov r8d, 2
    call expect
    test eax, eax
    jnz fail9

    ; Out-of-order combining marks are canonically ordered.
    lea rdi, [order]
    mov esi, order_len
    mov edx, UN_NFD
    lea rcx, [expect5]
    mov r8d, 5
    call expect
    test eax, eax
    jnz fail2

    ; Compatibility ligature.
    lea rdi, [ligature]
    mov esi, ligature_len
    mov edx, UN_NFKD
    lea rcx, [expect6]
    mov r8d, 2
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [ligature]
    mov esi, ligature_len
    mov edx, UN_NFD
    lea rcx, [ligature]
    mov r8d, ligature_len
    call expect
    test eax, eax
    jnz fail2

    ; Hangul syllable decomposition and recomposition.
    lea rdi, [hangul]
    mov esi, hangul_len
    mov edx, UN_NFD
    lea rcx, [expect7]
    mov r8d, 9
    call expect
    test eax, eax
    jnz fail3
    lea rdi, [expect7]
    mov esi, 9
    mov edx, UN_NFC
    lea rcx, [hangul]
    mov r8d, 3
    call expect
    test eax, eax
    jnz fail3

    ; Composition exclusion: QA stays decomposed under NFC.
    lea rdi, [qa]
    mov esi, qa_len
    mov edx, UN_NFD
    lea rcx, [expect8]
    mov r8d, 6
    call expect
    test eax, eax
    jnz fail10
    lea rdi, [expect8]
    mov esi, 6
    mov edx, UN_NFC
    lea rcx, [expect8]
    mov r8d, 6
    call expect
    test eax, eax
    jnz fail11

    ; Output capacity failure.
    lea rdi, [ctx]
    lea rsi, [ecomb]
    mov rdx, ecomb_len
    mov dword [ctx + UN_OUTCAP], 1
    call unicode_normalize
    cmp rax, -1
    jne fail5
    cmp dword [ctx + UN_STATUS], UN_EOUT
    jne fail5
    mov qword [ctx + UN_OUTCAP], 64

    ; Work capacity failure.
    mov dword [ctx + UN_WORKCAP], 0
    lea rdi, [ctx]
    lea rsi, [eacute]
    mov rdx, eacute_len
    call unicode_normalize
    cmp rax, -1
    jne fail5
    cmp dword [ctx + UN_STATUS], UN_EINVAL
    jne fail5
    mov dword [ctx + UN_WORKCAP], 128

    ; Invalid UTF-8.
    lea rdi, [ctx]
    lea rsi, [invalid]
    mov rdx, 2
    call unicode_normalize
    cmp rax, -1
    jne fail5
    cmp dword [ctx + UN_STATUS], UN_EUTF8
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

; rdi=input, rsi=len, edx=mode, rcx=expected bytes, r8d=expected length.
expect:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    mov r13, rcx
    mov r14d, r8d
    mov [ctx + UN_MODE], r12d
    mov dword [ctx + UN_WORKCAP], 128
    mov qword [ctx + UN_OUTCAP], 128
    lea rdi, [ctx]
    mov rsi, rbx
    mov rdx, rbp
    call unicode_normalize
    cmp rax, r14
    jne .bad
    xor ecx, ecx
.cmp:
    cmp ecx, r14d
    jae .ok
    mov al, [outbuf + rcx]
    cmp al, [r13 + rcx]
    jne .bad
    inc ecx
    jmp .cmp
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
        jmp fail
fail5:  mov eax, 5
        jmp fail
fail6:  mov eax, 6
        jmp fail
fail7:  mov eax, 7
        jmp fail
fail8:  mov eax, 8
        jmp fail
fail9:  mov eax, 9
        jmp fail
fail10: mov eax, 10
        jmp fail
fail11: mov eax, 11
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
ctx:
    dq work
    dd 128
    dd 0
    dq outbuf
    dq 128
    dd UN_NFD
    dd 0
    dq 0

section '.rodata' align 16
eacute:   db 0xC3,0xA9
eacute_len = $ - eacute
ecomb:    db 0x65,0xCC,0x81
ecomb_len = $ - ecomb
aring:    db 0xC3,0x85
aring_len = $ - aring
acomb:    db 0x41,0xCC,0x8A
acomb_len = $ - acomb
order:    db 0x61,0xCC,0x95,0xCC,0x80
order_len = $ - order
ligature: db 0xEF,0xAC,0x81
ligature_len = $ - ligature
hangul:   db 0xEA,0xB0,0x81
hangul_len = $ - hangul
qa:       db 0xE0,0xA5,0x98
qa_len = $ - qa
invalid:  db 0xC0,0x80

expect1:  db 0x65,0xCC,0x81
expect2:  db 0xC3,0xA9
expect3:  db 0x41,0xCC,0x8A
expect4:  db 0xC3,0x85
expect5:  db 0x61,0xCC,0x80,0xCC,0x95
expect6:  db 0x66,0x69
expect7:  db 0xE1,0x84,0x80,0xE1,0x85,0xA1,0xE1,0x86,0xA8
expect8:  db 0xE0,0xA4,0x95,0xE0,0xA4,0xBC

section '.bss' writeable align 16
work:   rd 128
outbuf: rb 128

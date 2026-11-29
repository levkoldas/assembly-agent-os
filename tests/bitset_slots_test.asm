; Independent randomized test for the hierarchical slot bitmap.
format ELF64
use64
include '../lib/containers/bitset_slots.inc'
extrn bs_init
extrn bs_test
extrn bs_set
extrn bs_clear
extrn bs_find_first_zero
extrn bs_find_first_set

BITS = 1000
WORDS = (BITS + 63) / 64
SUMW = 1
section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [words]
    mov edx, BITS
    lea rcx, [summary]
    mov r8d, SUMW
    call bs_init
    test eax, eax
    jnz fail1
    ; all clear
    lea rdi, [ctx]
    call bs_find_first_zero
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    call bs_find_first_set
    cmp eax, -1
    jne fail3
    ; out of range
    lea rdi, [ctx]
    mov esi, BITS
    call bs_set
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, BITS + 100
    call bs_test
    test eax, eax
    jnz fail5

    mov dword [seed], 1234567
    mov dword [iter], 0
.step:
    call lcg
    mov eax, [rnd]
    shr eax, 8
    xor edx, edx
    mov ecx, BITS
    div ecx
    mov ebx, edx             ; bit
    mov eax, [rnd]
    test eax, 1
    jz .do_set
    ; clear
    lea rdi, [refmap]
    cmp byte [rdi + rbx], 0
    je .do_set
    mov byte [rdi + rbx], 0
    lea rdi, [ctx]
    mov esi, ebx
    call bs_clear
    test eax, eax
    jnz fail6
    jmp .check
.do_set:
    lea rdi, [refmap]
    mov byte [rdi + rbx], 1
    lea rdi, [ctx]
    mov esi, ebx
    call bs_set
    test eax, eax
    jnz fail7
.check:
    inc dword [iter]
    mov eax, [iter]
    and eax, 7
    jnz .cont
    call verify_all
    test eax, eax
    jnz fail8
.cont:
    cmp dword [iter], 20000
    jb .step

    ; fill everything
    xor ebx, ebx
.fill:
    cmp ebx, BITS
    jae .filled
    lea rdi, [refmap]
    cmp byte [rdi + rbx], 0
    jne .fnext
    mov byte [rdi + rbx], 1
    lea rdi, [ctx]
    mov esi, ebx
    call bs_set
.fnext:
    inc ebx
    jmp .fill
.filled:
    lea rdi, [ctx]
    call bs_find_first_zero
    cmp eax, -1
    jne fail9
    call verify_all
    test eax, eax
    jnz fail10
    xor eax, eax
    jmp report

; lcg
lcg:
    mov eax, [seed]
    imul eax, eax, 1103515245
    add eax, 12345
    mov [seed], eax
    mov [rnd], eax
    ret

; verify_all: compare every bit, first-set and first-zero against refmap.
verify_all:
    push rbx
    push rbp
    push r12
    push r13
    ; bits
    xor ebx, ebx
.bits:
    cmp ebx, BITS
    jae .zero
    lea rdi, [ctx]
    mov esi, ebx
    call bs_test
    lea rdi, [refmap]
    movzx edx, byte [rdi + rbx]
    cmp eax, edx
    jne .bad
    inc ebx
    jmp .bits
.zero:
    ; reference first zero
    xor ebx, ebx
    lea rdi, [refmap]
.rz:
    cmp ebx, BITS
    jae .rz_none
    cmp byte [rdi + rbx], 0
    je .rz_got
    inc ebx
    jmp .rz
.rz_none:
    mov ebp, -1
    jmp .do_fz
.rz_got:
    mov ebp, ebx
.do_fz:
    lea rdi, [ctx]
    call bs_find_first_zero
    cmp eax, ebp
    jne .bad
    ; reference first set
    xor ebx, ebx
    lea rdi, [refmap]
.rs:
    cmp ebx, BITS
    jae .rs_none
    cmp byte [rdi + rbx], 0
    jne .rs_got
    inc ebx
    jmp .rs
.rs_none:
    mov ebp, -1
    jmp .do_fs
.rs_got:
    mov ebp, ebx
.do_fs:
    lea rdi, [ctx]
    call bs_find_first_set
    cmp eax, ebp
    jne .bad
    xor eax, eax
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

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
    jmp report
fail9: mov eax, 9
    jmp report
fail10: mov eax, 10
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

section '.bss' writeable align 16
ctx:     rb BS_SIZE
words:   rb WORDS * 8
summary: rb SUMW * 8
refmap:  rb BITS
seed:    rd 1
rnd:     rd 1
iter:    rd 1
result:  rd 1

; Prefix scan, block scan and stable compaction tests.
format ELF64
use64
extrn prefix_sum_u64
extrn scan_blocks_u64
extrn compact_u64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [input]
    lea rsi, [output]
    mov edx, 5
    call prefix_sum_u64
    cmp rax, 15
    jne fail1
    lea rsi, [expected_prefix]
    lea rdi, [output]
    mov ecx, 5
    call compare5
    test eax, eax
    jnz fail1

    ; In-place scan.
    lea rsi, [input]
    lea rdi, [scratch]
    mov ecx, 5
    rep movsq
    lea rdi, [scratch]
    lea rsi, [scratch]
    mov edx, 5
    call prefix_sum_u64
    cmp rax, 15
    jne fail1
    lea rdi, [scratch]
    lea rsi, [expected_prefix]
    mov ecx, 5
    call compare5
    test eax, eax
    jnz fail1

    ; Block scan with block=2.
    lea rdi, [input]
    lea rsi, [output]
    mov edx, 5
    mov ecx, 2
    lea r8, [totals]
    call scan_blocks_u64
    cmp rax, 3
    jne fail2
    lea rdi, [output]
    lea rsi, [expected_prefix]
    mov ecx, 5
    call compare5
    test eax, eax
    jnz fail2
    cmp qword [totals], 3
    jne fail2
    cmp qword [totals + 8], 10
    jne fail2
    cmp qword [totals + 16], 15
    jne fail2

    ; A block larger than the input is one block.
    lea rdi, [input]
    lea rsi, [output]
    mov edx, 5
    mov ecx, 10
    lea r8, [totals]
    call scan_blocks_u64
    cmp rax, 1
    jne fail2
    cmp qword [totals], 15
    jne fail2

    ; Stable compaction.
    lea rdi, [flags]
    lea rsi, [input]
    lea rdx, [output]
    mov ecx, 5
    call compact_u64
    cmp rax, 3
    jne fail3
    cmp qword [output], 1
    jne fail3
    cmp qword [output + 8], 3
    jne fail3
    cmp qword [output + 16], 5
    jne fail3

    ; Zero lengths and invalid block size.
    lea rdi, [input]
    lea rsi, [output]
    xor edx, edx
    call prefix_sum_u64
    test rax, rax
    jnz fail4
    lea rdi, [input]
    lea rsi, [output]
    mov edx, 5
    xor ecx, ecx
    lea r8, [totals]
    call scan_blocks_u64
    cmp rax, -1
    jne fail4

    mov eax, 60
    xor edi, edi
    syscall

; compare5(rdi=actual, rsi=expected, ecx=count) -> eax 0/1
compare5:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    mov rax, [rdi + rdx*8]
    cmp rax, [rsi + rdx*8]
    jne .bad
    inc edx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
input:   dq 1, 2, 3, 4, 5
flags:   db 1, 0, 1, 0, 1
expected_prefix: dq 1, 3, 6, 10, 15

section '.bss' writeable align 64
output:  rq 5
scratch: rq 5
totals:  rq 3

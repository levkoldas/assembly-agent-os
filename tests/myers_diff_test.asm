; Independent Myers edit-script tests: reconstruction, minimality and errors.

format ELF64
use64

include '../lib/text/myers_diff_u8.inc'
extrn myers_diff_u8

WORKSPACE_SIZE = 32768

section '.text' executable
public _start
_start:
    cld

    ; Identical input produces a single equal span.
    lea rdi, [a_ident]
    mov esi, 6
    lea rdx, [a_ident]
    mov ecx, 6
    lea r8, [records]
    mov r9d, 64
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, 0
    jne fail1
    cmp qword [ctx + DIFF_COUNT], 1
    jne fail1

    ; One substitution is a delete followed by an insert.
    lea rdi, [a_abc]
    mov esi, 3
    lea rdx, [a_abd]
    mov ecx, 3
    lea r8, [records]
    mov r9d, 64
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, 2
    jne fail2
    cmp qword [ctx + DIFF_COUNT], 3
    jne fail2
    lea rdi, [records]
    cmp qword [rdi + DIFF_OP], DIFF_EQUAL
    jne fail2
    cmp qword [rdi + DIFF_LEN], 2
    jne fail2
    add rdi, DIFF_RECSIZE
    cmp qword [rdi + DIFF_OP], DIFF_DELETE
    jne fail2
    add rdi, DIFF_RECSIZE
    cmp qword [rdi + DIFF_OP], DIFF_INSERT
    jne fail2

    ; Common prefix and suffix around a replacement.
    lea rdi, [a_mid1]
    mov esi, 9
    lea rdx, [a_mid2]
    mov ecx, 7
    lea r8, [records]
    mov r9d, 64
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, 4
    jne fail3c

    ; Reversal keeps one common byte.
    lea rdi, [a_rev1]
    mov esi, 3
    lea rdx, [a_rev2]
    mov ecx, 3
    lea r8, [records]
    mov r9d, 64
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, 4
    jne fail4

    ; Disjoint alphabets delete and insert everything.
    lea rdi, [a_aaaa]
    mov esi, 4
    lea rdx, [a_bbbb]
    mov ecx, 4
    lea r8, [records]
    mov r9d, 64
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, 8
    jne fail5

    ; Empty A is a single insert and needs no workspace.
    xor edi, edi
    xor esi, esi
    lea rdx, [a_rev2]
    mov ecx, 3
    lea r8, [records]
    mov r9d, 64
    xor r10d, r10d
    xor r11d, r11d
    call run_case
    cmp rax, 3
    jne fail6
    cmp qword [ctx + DIFF_COUNT], 1
    jne fail6

    ; Empty B is a single delete.
    lea rdi, [a_rev2]
    mov esi, 3
    xor edx, edx
    xor ecx, ecx
    lea r8, [records]
    mov r9d, 64
    xor r10d, r10d
    xor r11d, r11d
    call run_case
    cmp rax, 3
    jne fail7
    cmp qword [ctx + DIFF_COUNT], 1
    jne fail7

    ; Both empty is a successful empty script.
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    lea r8, [records]
    mov r9d, 64
    xor r10d, r10d
    xor r11d, r11d
    call run_case
    cmp rax, 0
    jne fail8
    cmp qword [ctx + DIFF_COUNT], 0
    jne fail8

    ; Capacity exhaustion is reported and never overruns.
    lea rdi, [a_abc]
    mov [ctx + DIFF_A], rdi
    mov qword [ctx + DIFF_ALEN], 3
    lea rdi, [a_abd]
    mov [ctx + DIFF_B], rdi
    mov qword [ctx + DIFF_BLEN], 3
    lea rdi, [records]
    mov [ctx + DIFF_OUT], rdi
    mov qword [ctx + DIFF_CAP], 1
    lea rdi, [workspace]
    mov [ctx + DIFF_WORK], rdi
    mov qword [ctx + DIFF_WORKCAP], WORKSPACE_SIZE
    lea rdi, [ctx]
    call myers_diff_u8
    cmp eax, DIFF_EFULL
    jne fail9
    cmp qword [ctx + DIFF_COUNT], 1
    jne fail9

    ; Insufficient workspace is rejected before writing records.
    lea rdi, [a_abc]
    mov [ctx + DIFF_A], rdi
    mov qword [ctx + DIFF_ALEN], 3
    lea rdi, [a_abd]
    mov [ctx + DIFF_B], rdi
    mov qword [ctx + DIFF_BLEN], 3
    lea rdi, [records]
    mov [ctx + DIFF_OUT], rdi
    mov qword [ctx + DIFF_CAP], 64
    lea rdi, [workspace]
    mov [ctx + DIFF_WORK], rdi
    mov qword [ctx + DIFF_WORKCAP], 16
    lea rdi, [ctx]
    call myers_diff_u8
    cmp eax, DIFF_EWORK
    jne fail10
    cmp qword [ctx + DIFF_COUNT], 0
    jne fail10

    ; A null non-empty input is invalid.
    mov qword [ctx + DIFF_A], 0
    mov qword [ctx + DIFF_ALEN], 1
    lea rdi, [a_abd]
    mov [ctx + DIFF_B], rdi
    mov qword [ctx + DIFF_BLEN], 3
    lea rdi, [records]
    mov [ctx + DIFF_OUT], rdi
    mov qword [ctx + DIFF_CAP], 64
    lea rdi, [workspace]
    mov [ctx + DIFF_WORK], rdi
    mov qword [ctx + DIFF_WORKCAP], WORKSPACE_SIZE
    lea rdi, [ctx]
    call myers_diff_u8
    cmp eax, DIFF_EINVAL
    jne fail11

    ; Randomised minimality against an independent LCS oracle.
    mov rax, 0x9e3779b97f4a7c15
    mov [seed], rax
    mov r15d, 1000
.random_case:
    call random_u64
    xor edx, edx
    mov ecx, 21
    div rcx
    mov r12, rdx                 ; n
    call random_u64
    xor edx, edx
    mov ecx, 21
    div rcx
    mov r13, rdx                 ; m

    xor ebx, ebx
.fill_a:
    cmp rbx, r12
    jae .filled_a
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_a + rbx], dl
    inc rbx
    jmp .fill_a
.filled_a:
    xor ebx, ebx
.fill_b:
    cmp rbx, r13
    jae .filled_b
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_b + rbx], dl
    inc rbx
    jmp .fill_b
.filled_b:
    lea rdi, [rand_a]
    mov rsi, r12
    lea rdx, [rand_b]
    mov rcx, r13
    call lcs_u8
    mov r14, r12
    add r14, r13
    sub r14, rax
    sub r14, rax                 ; expected insert/delete cost

    lea rdi, [rand_a]
    mov rsi, r12
    lea rdx, [rand_b]
    mov rcx, r13
    lea r8, [records]
    mov r9d, 128
    lea r10, [workspace]
    mov r11d, WORKSPACE_SIZE
    call run_case
    cmp rax, r14
    jne fail12

    dec r15
    jnz .random_case

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail3c: mov eax, 31
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
fail9:  mov eax, 9
        jmp exit
fail10: mov eax, 10
        jmp exit
fail11: mov eax, 11
        jmp exit
fail12: mov eax, 12
exit:
    mov edi, eax
    mov eax, 60
    syscall

; rdi=A, rsi=alen, rdx=B, rcx=blen, r8=out, r9=cap, r10=work, r11=workcap
; Returns script cost in rax, or -1 on error/verification failure.
run_case:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov [ctx + DIFF_A], rdi
    mov [ctx + DIFF_ALEN], rsi
    mov [ctx + DIFF_B], rdx
    mov [ctx + DIFF_BLEN], rcx
    mov [ctx + DIFF_OUT], r8
    mov [ctx + DIFF_CAP], r9
    mov [ctx + DIFF_WORK], r10
    mov [ctx + DIFF_WORKCAP], r11
    lea rdi, [ctx]
    call myers_diff_u8
    test eax, eax
    jnz .bad
    lea rdi, [ctx]
    call verify_script
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=context. Returns edit cost, or -1 if the script does not reconstruct
; both inputs or contains an invalid record.
verify_script:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, [rdi + DIFF_A]
    mov r13, [rdi + DIFF_B]
    mov r14, [rdi + DIFF_ALEN]
    mov r15, [rdi + DIFF_BLEN]
    mov rbx, [rdi + DIFF_OUT]
    mov rbp, [rdi + DIFF_COUNT]
    xor r8, r8                   ; a position
    xor r9, r9                   ; b position
    xor r10, r10                 ; cost
    xor rcx, rcx
.loop:
    cmp rcx, rbp
    jae .end
    mov rax, [rbx + DIFF_OP]
    mov rdx, [rbx + DIFF_LEN]
    test rdx, rdx
    jz .bad
    cmp rax, DIFF_EQUAL
    je .equal
    cmp rax, DIFF_DELETE
    je .delete
    cmp rax, DIFF_INSERT
    je .insert
    jmp .bad
.equal:
    cmp [rbx + DIFF_ASTART], r8
    jne .bad
    cmp [rbx + DIFF_BSTART], r9
    jne .bad
    mov rdi, r8
    add rdi, rdx
    cmp rdi, r14
    ja .bad
    mov rdi, r9
    add rdi, rdx
    cmp rdi, r15
    ja .bad
    xor rdi, rdi
.equal_loop:
    cmp rdi, rdx
    jae .equal_done
    mov rsi, r8
    add rsi, rdi
    movzx eax, byte [r12 + rsi]
    mov rsi, r9
    add rsi, rdi
    cmp al, [r13 + rsi]
    jne .bad
    inc rdi
    jmp .equal_loop
.equal_done:
    add r8, rdx
    add r9, rdx
    jmp .next
.delete:
    cmp [rbx + DIFF_ASTART], r8
    jne .bad
    cmp [rbx + DIFF_BSTART], r9
    jne .bad
    mov rdi, r8
    add rdi, rdx
    cmp rdi, r14
    ja .bad
    add r8, rdx
    add r10, rdx
    jmp .next
.insert:
    cmp [rbx + DIFF_ASTART], r8
    jne .bad
    cmp [rbx + DIFF_BSTART], r9
    jne .bad
    mov rdi, r9
    add rdi, rdx
    cmp rdi, r15
    ja .bad
    add r9, rdx
    add r10, rdx
.next:
    add rbx, DIFF_RECSIZE
    inc rcx
    jmp .loop
.end:
    cmp r8, r14
    jne .bad
    cmp r9, r15
    jne .bad
    mov rax, r10
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Longest common subsequence length by O(n*m) dynamic programming.
; rdi=a, rsi=n, rdx=b, rcx=m -> rax
lcs_u8:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    lea rdi, [lcs_prev]
    mov rcx, r15
    inc rcx
    xor eax, eax
    rep stosd
    mov rbx, 1
.outer:
    cmp rbx, r13
    ja .done
    mov dword [lcs_cur], 0
    mov rbp, 1
.inner:
    cmp rbp, r15
    ja .row_done
    mov rax, rbx
    dec rax
    movzx edx, byte [r12 + rax]
    mov rax, rbp
    dec rax
    cmp dl, [r14 + rax]
    jne .different
    mov eax, [lcs_prev + rbp*4 - 4]
    inc eax
    jmp .store
.different:
    mov eax, [lcs_prev + rbp*4]
    mov edx, [lcs_cur + rbp*4 - 4]
    cmp edx, eax
    jbe .store
    mov eax, edx
.store:
    mov [lcs_cur + rbp*4], eax
    inc rbp
    jmp .inner
.row_done:
    xor rcx, rcx
.copy:
    cmp rcx, r15
    ja .copy_done
    mov eax, [lcs_cur + rcx*4]
    mov [lcs_prev + rcx*4], eax
    inc rcx
    jmp .copy
.copy_done:
    inc rbx
    jmp .outer
.done:
    mov eax, [lcs_prev + r15*4]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; xorshift64* generator for the randomised cases.
random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

section '.rodata'
a_ident: db 'abcdef'
a_abc:   db 'abc'
a_abd:   db 'abd'
a_mid1:  db 'abcXYZdef'
a_mid2:  db 'abcQdef'
a_rev1:  db 'abc'
a_rev2:  db 'cba'
a_aaaa:  db 'aaaa'
a_bbbb:  db 'bbbb'

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
ctx: rb DIFF_CONTEXT_SIZE
records: rb 128 * DIFF_RECSIZE
workspace: rb WORKSPACE_SIZE
rand_a: rb 32
rand_b: rb 32
lcs_prev: rb 33*4
lcs_cur:  rb 33*4

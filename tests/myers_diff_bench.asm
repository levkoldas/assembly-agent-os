; Host benchmark for the linear-space Myers byte diff.
; Builds two ~64 KiB documents with scattered deletions and insertions,
; verifies every generated script, and reports cycles per iteration.

format ELF64
use64

include '../lib/text/myers_diff_u8.inc'
extrn myers_diff_u8

DOC_SIZE = 65536
BLOCK = 4096
DELETE_RUN = 8
INSERT_RUN = 5
ITERS = 8

section '.text' executable
public _start
_start:
    cld
    ; A[i] = (i*37 + i/11) & 0xFF, a non-repeating byte stream.
    xor ebx, ebx
.fill_a:
    cmp ebx, DOC_SIZE
    jae .build_b
    mov eax, ebx
    imul eax, 37
    mov ecx, ebx
    mov edx, 0
    mov esi, 11
    div esi
    add eax, edx
    mov [doc_a + rbx], al
    inc ebx
    jmp .fill_a

.build_b:
    xor ebx, ebx                    ; source index
    xor ebp, ebp                    ; destination index
    xor r12d, r12d                  ; next edit boundary
.copy_loop:
    cmp ebx, DOC_SIZE
    jae .built
    cmp r12d, ebx
    ja .copy_one
    mov r12d, ebx
    add r12d, BLOCK
    ; Delete DELETE_RUN bytes at the boundary.
    add ebx, DELETE_RUN
    ; Insert INSERT_RUN 0xEE bytes.
    mov ecx, INSERT_RUN
.insert_loop:
    mov byte [doc_b + rbp], 0xEE
    inc rbp
    dec ecx
    jnz .insert_loop
    jmp .copy_loop
.copy_one:
    mov al, [doc_a + rbx]
    mov [doc_b + rbp], al
    inc ebx
    inc rbp
    jmp .copy_loop
.built:

    ; One warm-up pass.
    call run_diff
    test eax, eax
    jnz fail

    ; Timed passes.
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov r15d, ITERS
.timed:
    call run_diff
    test eax, eax
    jnz fail
    dec r15d
    jnz .timed
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r14
    xor edx, edx
    mov ecx, ITERS
    div rcx
    mov rdi, rax
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

; Returns 0 if the script verifies, 1 otherwise.
run_diff:
    lea rdi, [doc_a]
    mov [ctx + DIFF_A], rdi
    mov qword [ctx + DIFF_ALEN], DOC_SIZE
    lea rdi, [doc_b]
    mov [ctx + DIFF_B], rdi
    mov qword [ctx + DIFF_BLEN], DOC_SIZE - 48
    lea rdi, [records]
    mov [ctx + DIFF_OUT], rdi
    mov qword [ctx + DIFF_CAP], RECORD_CAP
    lea rdi, [workspace]
    mov [ctx + DIFF_WORK], rdi
    mov qword [ctx + DIFF_WORKCAP], WORKSPACE_SIZE
    lea rdi, [ctx]
    call myers_diff_u8
    test eax, eax
    jnz .bad
    lea rdi, [ctx]
    call verify
    ret
.bad:
    mov eax, 1
    ret

; Reconstruct both documents from the script and require exact equality.
verify:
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
    xor r8, r8
    xor r9, r9
.loop:
    cmp rbp, 0
    je .end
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
    lea rax, [r8 + rdx]
    cmp rax, r14
    ja .bad
    lea rax, [r9 + rdx]
    cmp rax, r15
    ja .bad
    mov rcx, rdx
.compare:
    test rcx, rcx
    jz .equal_done
    mov al, [r12 + r8]
    cmp al, [r13 + r9]
    jne .bad
    inc r8
    inc r9
    dec rcx
    jmp .compare
.equal_done:
    jmp .next
.delete:
    cmp [rbx + DIFF_ASTART], r8
    jne .bad
    cmp [rbx + DIFF_BSTART], r9
    jne .bad
    lea rax, [r8 + rdx]
    cmp rax, r14
    ja .bad
    add r8, rdx
    jmp .next
.insert:
    cmp [rbx + DIFF_ASTART], r8
    jne .bad
    cmp [rbx + DIFF_BSTART], r9
    jne .bad
    lea rax, [r9 + rdx]
    cmp rax, r15
    ja .bad
    add r9, rdx
.next:
    add rbx, DIFF_RECSIZE
    dec rbp
    jmp .loop
.end:
    cmp r8, r14
    jne .bad
    cmp r9, r15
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
    pop rbp
    pop rbx
    ret

; Write rdi as lowercase hexadecimal followed by a newline.
print_u64:
    push rbx
    lea rbx, [hexbuf]
    mov rcx, 16
    mov rax, rdi
.digit:
    rol rax, 4
    mov rdx, rax
    and edx, 15
    mov dl, [hexdigits + rdx]
    mov [rbx], dl
    inc rbx
    dec rcx
    jnz .digit
    mov byte [rbx], 10
    inc rbx
    mov eax, 1
    mov edi, 1
    lea rsi, [hexbuf]
    mov rdx, rbx
    sub rdx, rsi
    syscall
    pop rbx
    ret

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
hexdigits: db '0123456789abcdef'

section '.bss' writeable align 16
ctx: rb DIFF_CONTEXT_SIZE
RECORD_CAP = 262144
WORKSPACE_SIZE = 16 * 1024 * 1024
records: rb RECORD_CAP * DIFF_RECSIZE
workspace: rb WORKSPACE_SIZE
hexbuf: rb 32
doc_a: rb DOC_SIZE
doc_b: rb DOC_SIZE

; command_table.asm - prefix search over the shell command table.
;
; See command_table.inc for the table layout and the search contract.

format ELF64
use64
include 'command_table.inc'

extrn str_prefix_ci

public app_command_prefix

section '.text' executable

; rdi table of CMD_* entries, esi count, rdx prefix,
; rcx out of CMDR_* entries, r8d capacity -> eax status, rdx match count.
; ASCII case-insensitive, ascending table index, duplicates retained.
; On CMDT_EFULL no output entries are written; rdx holds the needed count.
; On CMDT_EINVAL output contents are unspecified.
app_command_prefix:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov r14, rcx
    mov r15d, r8d
    test r13, r13
    jz .bad
    test r12d, r12d
    jz .table_ok
    test rbx, rbx
    jz .bad
.table_ok:
    test r15d, r15d
    jz .pass1
    test r14, r14
    jz .bad
    cmp r15d, r12d
    jae .emit                       ; capacity covers even an empty prefix
.pass1:
    xor r9d, r9d
    xor r10d, r10d
.pass1_loop:
    cmp r10d, r12d
    jae .capacity
    mov eax, r10d
    imul rax, CMD_SIZE
    add rax, rbx
    mov rdi, [rax + CMD_NAME]
    test rdi, rdi
    jz .bad
    mov rsi, r13
    call str_prefix_ci
    test eax, eax
    jz .pass1_next
    inc r9d
.pass1_next:
    inc r10d
    jmp .pass1_loop
.capacity:
    cmp r9d, r15d
    ja .full
.emit:
    xor r11d, r11d
    xor r10d, r10d
.pass2_loop:
    cmp r10d, r12d
    jae .done
    mov rdi, [rbx + CMD_NAME]
    test rdi, rdi
    jz .bad
    mov rsi, r13
    call str_prefix_ci
    test eax, eax
    jz .pass2_next
    mov edx, r11d
    shl rdx, 4
    mov [r14 + rdx + CMDR_INDEX], r10d
    mov ecx, [rbx + CMD_ID]
    mov [r14 + rdx + CMDR_ID], ecx
    mov rcx, [rbx + CMD_NAME]
    mov [r14 + rdx + CMDR_NAME], rcx
    inc r11d
.pass2_next:
    add rbx, CMD_SIZE
    inc r10d
    jmp .pass2_loop
.done:
    xor eax, eax
    mov edx, r11d
    jmp .out
.full:
    mov eax, CMDT_EFULL
    mov edx, r9d
    jmp .out
.bad:
    mov eax, CMDT_EINVAL
    xor edx, edx
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

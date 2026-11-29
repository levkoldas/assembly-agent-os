; Host tests for prefix search over a shell command table: ordering,
; duplicates, ASCII case folding, capacity rejection before any write, and
; invalid arguments.
format ELF64
use64
include '../apps/command_table.inc'

extrn app_command_prefix

section '.text' executable
public _start
_start:
    cld
    lea rdi, [cmd_table]
    mov esi, 6
    lea rdx, [p_op]
    lea rcx, [cmd_out]
    mov r8d, 8
    call app_command_prefix
    cmp eax, CMDT_OK
    jne fail1
    cmp edx, 4
    jne fail1
    cmp dword [cmd_out + 0 * CMDR_SIZE + CMDR_INDEX], 0
    jne fail1
    cmp dword [cmd_out + 1 * CMDR_SIZE + CMDR_INDEX], 1
    jne fail1
    cmp dword [cmd_out + 2 * CMDR_SIZE + CMDR_INDEX], 2
    jne fail1
    cmp dword [cmd_out + 3 * CMDR_SIZE + CMDR_INDEX], 5
    jne fail1
    cmp dword [cmd_out + 0 * CMDR_SIZE + CMDR_ID], 10
    jne fail1
    cmp dword [cmd_out + 1 * CMDR_SIZE + CMDR_ID], 11
    jne fail1
    cmp dword [cmd_out + 2 * CMDR_SIZE + CMDR_ID], 12
    jne fail1
    cmp dword [cmd_out + 3 * CMDR_SIZE + CMDR_ID], 15
    jne fail1
    mov rax, [cmd_out + 0 * CMDR_SIZE + CMDR_NAME]
    lea rdx, [c_open]
    cmp rax, rdx
    jne fail1

    ; Capacity rejection is ordered before any write.
    mov dword [cmd_out + CMDR_INDEX], 0xCAFEBABE
    lea rdi, [cmd_table]
    mov esi, 6
    lea rdx, [p_open]
    lea rcx, [cmd_out]
    mov r8d, 2
    call app_command_prefix
    cmp eax, CMDT_EFULL
    jne fail2
    cmp edx, 4
    jne fail2
    cmp dword [cmd_out + CMDR_INDEX], 0xCAFEBABE
    jne fail2

    lea rdi, [cmd_table]
    mov esi, 6
    lea rdx, [p_save]
    lea rcx, [cmd_out]
    mov r8d, 1
    call app_command_prefix
    cmp eax, CMDT_OK
    jne fail3
    cmp edx, 1
    jne fail3
    cmp dword [cmd_out + CMDR_INDEX], 3
    jne fail3
    cmp dword [cmd_out + CMDR_ID], 13
    jne fail3

    lea rdi, [cmd_table]
    mov esi, 6
    lea rdx, [p_empty]
    lea rcx, [cmd_out]
    mov r8d, 8
    call app_command_prefix
    cmp eax, CMDT_OK
    jne fail4
    cmp edx, 6
    jne fail4
    cmp dword [cmd_out + 0 * CMDR_SIZE + CMDR_INDEX], 0
    jne fail4
    cmp dword [cmd_out + 5 * CMDR_SIZE + CMDR_INDEX], 5
    jne fail4

    lea rdi, [cmd_table]
    mov esi, 6
    lea rdx, [p_none]
    lea rcx, [cmd_out]
    mov r8d, 8
    call app_command_prefix
    cmp eax, CMDT_OK
    jne fail5
    cmp edx, 0
    jne fail5
    lea rdi, [cmd_table]
    mov esi, 6
    xor edx, edx
    lea rcx, [cmd_out]
    mov r8d, 8
    call app_command_prefix
    cmp eax, CMDT_EINVAL
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

fail1: mov eax, 1
    jmp fail
fail2: mov eax, 2
    jmp fail
fail3: mov eax, 3
    jmp fail
fail4: mov eax, 4
    jmp fail
fail5: mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
p_open:     db 'open', 0
p_empty:    db 0
p_none:     db 'zzz', 0
p_op:       db 'op', 0
p_save:     db 'save', 0

c_open:     db 'open', 0
c_openfile: db 'Open File', 0
c_save:     db 'save', 0
c_close:    db 'close', 0
c_OPEN:     db 'OPEN', 0

align 8
cmd_table:
    dq c_open
    dd 10, 0
    dq 0
    dq c_open
    dd 11, 0
    dq 0
    dq c_openfile
    dd 12, 0
    dq 0
    dq c_save
    dd 13, 0
    dq 0
    dq c_close
    dd 14, 0
    dq 0
    dq c_OPEN
    dd 15, 0
    dq 0

section '.bss' writeable align 16
cmd_out:    rb CMDR_SIZE * 8

; Independent Argon2id test with caller-owned memory.
; Expected tag generated with the Python argon2 reference implementation:
;   Argon2id v=19, t=3, m=64 KiB, p=2, password "password",
;   salt "somesalt", tag 32 bytes.
format ELF64
use64
extrn argon2id_hash
extrn argon2id_workspace_size

section '.text' executable
public _start
_start:
    cld
    ; required workspace = 64 blocks * 1024
    lea rdi, [params]
    call argon2id_workspace_size
    cmp rax, 65536
    jne fail1

    ; insufficient capacity is a capacity result
    lea rdi, [tag]
    mov esi, 32
    lea rdx, [password]
    mov ecx, 8
    lea r8, [salt]
    mov r9d, 8
    sub rsp, 32
    lea rax, [params]
    mov [rsp], rax
    lea rax, [workspace]
    mov [rsp + 8], rax
    mov qword [rsp + 16], 65535
    call argon2id_hash
    add rsp, 32
    cmp eax, 2
    jne fail2

    ; null workspace is rejected
    lea rdi, [tag]
    mov esi, 32
    lea rdx, [password]
    mov ecx, 8
    lea r8, [salt]
    mov r9d, 8
    sub rsp, 32
    lea rax, [params]
    mov [rsp], rax
    mov qword [rsp + 8], 0
    mov qword [rsp + 16], 65536
    call argon2id_hash
    add rsp, 32
    cmp eax, 2
    jne fail3

    ; real derivation
    lea rdi, [tag]
    mov esi, 32
    lea rdx, [password]
    mov ecx, 8
    lea r8, [salt]
    mov r9d, 8
    sub rsp, 32
    lea rax, [params]
    mov [rsp], rax
    lea rax, [workspace]
    mov [rsp + 8], rax
    mov qword [rsp + 16], 65536
    call argon2id_hash
    add rsp, 32
    test eax, eax
    jnz fail4
    lea rsi, [tag]
    lea rdi, [expected]
    mov ecx, 32
    repe cmpsb
    jne fail5

    ; two independent workspaces can derive concurrently (sequentially here)
    lea rdi, [tag2]
    mov esi, 32
    lea rdx, [password]
    mov ecx, 8
    lea r8, [salt]
    mov r9d, 8
    sub rsp, 32
    lea rax, [params]
    mov [rsp], rax
    lea rax, [workspace2]
    mov [rsp + 8], rax
    mov qword [rsp + 16], 65536
    call argon2id_hash
    add rsp, 32
    test eax, eax
    jnz fail6
    lea rsi, [tag2]
    lea rdi, [expected]
    mov ecx, 32
    repe cmpsb
    jne fail7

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

section '.rodata' align 16
password: db 'password'
salt:     db 'somesalt'
align 16
params:   dd 3, 64, 2, 32
expected: db 0xc7,0x90,0x4b,0x63,0x01,0xd0,0x36,0x76
          db 0xac,0xbd,0x4d,0xd6,0x57,0x48,0x6c,0x42
          db 0x50,0x9c,0xcc,0x6d,0x01,0x13,0xfc,0xe6
          db 0x49,0x5e,0xf4,0xb6,0x93,0x39,0x2f,0xbf

section '.bss' writeable align 16
result:    rd 1
tag:       rb 32
tag2:      rb 32
workspace:  rb 65536
workspace2: rb 65536

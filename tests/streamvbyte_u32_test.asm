; Independent Stream VByte u32 tests.
format ELF64
use64
include '../lib/sequence/streamvbyte_u32.inc'
extrn streamvbyte_u32_encode
extrn streamvbyte_u32_decode

section '.text' executable
public _start
_start:
    cld
    ; fixed vector
    lea rdi, [vals]
    mov esi, 12
    lea rdx, [comp]
    mov ecx, 4096
    lea r8, [clen]
    call streamvbyte_u32_encode
    test eax, eax
    jnz fail1
    cmp qword [clen], 26
    jne fail1
    lea rsi, [comp]
    lea rdi, [expected]
    mov ecx, 26
    repe cmpsb
    jne fail1
    ; fixed decode
    lea rdi, [expected]
    mov esi, 26
    mov edx, 12
    lea rcx, [outbuf]
    mov r8d, 4096
    lea r9, [outlen]
    call streamvbyte_u32_decode
    test eax, eax
    jnz fail2
    cmp qword [outlen], 48
    jne fail2
    lea rsi, [outbuf]
    lea rdi, [vals]
    mov ecx, 48
    repe cmpsb
    jne fail2

    ; round trips over varying widths and partial groups
    mov r12, 0
    mov r13, 1
.rt:
    cmp r13, 258
    ja .rt_done
    lea rdi, [vals2]
    mov rsi, r13
    call fill_values
    lea rdi, [vals2]
    mov rsi, r13
    lea rdx, [comp]
    mov ecx, 4096
    lea r8, [clen]
    call streamvbyte_u32_encode
    test eax, eax
    jnz fail3
    ; encoded length must fit the bound
    lea rax, [r13 + 3]
    shr rax, 2
    mov rdx, r13
    shl rdx, 2
    add rdx, rax
    cmp [clen], rdx
    ja fail3
    lea rdi, [comp]
    mov rsi, [clen]
    mov rdx, r13
    lea rcx, [outbuf]
    mov r8d, 4096
    lea r9, [outlen]
    call streamvbyte_u32_decode
    test eax, eax
    jnz fail3
    mov rax, r13
    shl rax, 2
    cmp [outlen], rax
    jne fail3
    lea rsi, [outbuf]
    lea rdi, [vals2]
    mov rcx, rax
    repe cmpsb
    jne fail3
    inc r13
    jmp .rt
.rt_done:
    ; capacity checks leave out_len untouched
    mov qword [clen], 0x12345678
    lea rdi, [vals]
    mov esi, 12
    lea rdx, [comp]
    mov ecx, 25
    lea r8, [clen]
    call streamvbyte_u32_encode
    cmp eax, SVB_EOVERFLOW
    jne fail4
    cmp qword [clen], 0x12345678
    jne fail4
    lea rdi, [expected]
    mov esi, 26
    mov edx, 12
    lea rcx, [outbuf]
    mov r8d, 47
    lea r9, [outlen]
    call streamvbyte_u32_decode
    cmp eax, SVB_EOVERFLOW
    jne fail4
    ; truncated payload
    lea rdi, [expected]
    mov esi, 25
    mov edx, 12
    lea rcx, [outbuf]
    mov r8d, 4096
    lea r9, [outlen]
    call streamvbyte_u32_decode
    cmp eax, SVB_EMALFORMED
    jne fail5
    ; extra trailing byte
    lea rdi, [expected]
    mov esi, 27
    mov edx, 12
    lea rcx, [outbuf]
    mov r8d, 4096
    lea r9, [outlen]
    call streamvbyte_u32_decode
    cmp eax, SVB_EMALFORMED
    jne fail5
    ; wrong count changes the control/payload split
    lea rdi, [expected]
    mov esi, 26
    mov edx, 13
    lea rcx, [outbuf]
    mov r8d, 4096
    lea r9, [outlen]
    call streamvbyte_u32_decode
    cmp eax, SVB_EMALFORMED
    jne fail5
    ; empty block
    lea rdi, [vals]
    xor esi, esi
    lea rdx, [comp]
    mov ecx, 0
    lea r8, [clen]
    mov qword [clen], 99
    call streamvbyte_u32_encode
    test eax, eax
    jnz fail6
    cmp qword [clen], 0
    jne fail6
    lea rdi, [expected]
    xor esi, esi
    xor edx, edx
    lea rcx, [outbuf]
    xor r8d, r8d
    lea r9, [outlen]
    mov qword [outlen], 99
    call streamvbyte_u32_decode
    test eax, eax
    jnz fail6
    cmp qword [outlen], 0
    jne fail6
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

; fill_values: rdi values, rsi count
fill_values:
    mov rax, 0x123456789ABCDEF1
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .done
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov rdx, rax
    ; mix in every width class
    mov r8, rcx
    and r8d, 3
    cmp r8d, 1
    jne .w2
    and edx, 0xFF
    jmp .store
.w2:
    cmp r8d, 2
    jne .w3
    and edx, 0xFFFF
    jmp .store
.w3:
    cmp r8d, 3
    jne .store
    and edx, 0xFFFFFF
.store:
    mov [rdi + rcx*4], edx
    inc rcx
    jmp .loop
.done:
    ret

section '.rodata' align 16
vals: dd 0,1,127,128,255,256,300,65535,65536,0x1000000,0xFFFFFFFF,42
expected: db 0x00,0x54,0x3E,0x00,0x01,0x7F,0x80,0xFF,0x00,0x01,0x2C,0x01,0xFF,0xFF
          db 0x00,0x00,0x01,0x00,0x00,0x00,0x01,0xFF,0xFF,0xFF,0xFF,0x2A

section '.bss' writeable align 16
vals2: rb 4096
comp: rb 4096
outbuf: rb 4096
clen: rq 1
outlen: rq 1
result: rd 1

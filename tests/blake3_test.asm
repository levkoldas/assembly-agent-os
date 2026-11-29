; Independent BLAKE3 tests: published vectors, streaming equivalence,
; extended output prefix property, and keyed-mode separation.
format ELF64
use64
include '../lib/crypto/blake3.inc'
extrn blake3_hash
extrn blake3_init
extrn blake3_init_keyed
extrn blake3_update
extrn blake3_final
extrn blake3_hash_keyed

section '.text' executable
public _start
_start:
    cld
    ; empty
    lea rdi, [ctx]
    lea rsi, [digest]
    mov edx, 32
    lea rcx, [empty]
    xor r8d, r8d
    xor r9d, r9d
    call blake3_hash
    test eax, eax
    jnz fail1
    lea rsi, [digest]
    lea rdi, [vec_empty]
    mov ecx, 32
    repe cmpsb
    jne fail1
    ; "abc"
    lea rdi, [ctx]
    lea rsi, [digest]
    mov edx, 32
    lea rcx, [abc]
    mov r8d, 3
    xor r9d, r9d
    call blake3_hash
    test eax, eax
    jnz fail2
    lea rsi, [digest]
    lea rdi, [vec_abc]
    mov ecx, 32
    repe cmpsb
    jne fail2

    ; fill 3000-byte pattern
    lea rdi, [buf]
    mov eax, 7
    xor ecx, ecx
.fill:
    cmp ecx, 3000
    jae .oneshot
    imul eax, eax, 1664525
    add eax, 1013904223
    mov edx, eax
    shr edx, 24
    mov [rdi + rcx], dl
    inc ecx
    jmp .fill
.oneshot:
    lea rdi, [ctx]
    lea rsi, [digest]
    mov edx, 32
    lea rcx, [buf]
    mov r8d, 3000
    xor r9d, r9d
    call blake3_hash
    test eax, eax
    jnz fail3
    lea rsi, [digest]
    lea rdi, [vec_3000]
    mov ecx, 32
    repe cmpsb
    jne fail3
    ; streaming in irregular pieces
    lea rdi, [ctx]
    xor esi, esi
    call blake3_init
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [buf]
    mov edx, 1
    call blake3_update
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [buf + 1]
    mov edx, 67
    call blake3_update
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [buf + 68]
    mov edx, 1000
    call blake3_update
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [buf + 1068]
    mov edx, 1932
    call blake3_update
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [digest2]
    mov edx, 32
    call blake3_final
    test eax, eax
    jnz fail4
    lea rsi, [digest]
    lea rdi, [digest2]
    mov ecx, 32
    repe cmpsb
    jne fail5

    ; extended output: first 32 bytes equal the standard digest
    lea rdi, [ctx]
    lea rsi, [digest2]
    mov edx, 96
    lea rcx, [buf]
    mov r8d, 3000
    xor r9d, r9d
    call blake3_hash
    test eax, eax
    jnz fail6
    lea rsi, [digest2]
    lea rdi, [digest]
    mov ecx, 32
    repe cmpsb
    jne fail6
    ; and the 64-byte prefix differs from a zero tail
    xor ebx, ebx
    mov rcx, 32
    lea rsi, [digest2 + 32]
.check_tail:
    cmp rcx, 96
    jae .tail_done
    or bl, [rsi]
    inc rsi
    inc rcx
    jmp .check_tail
.tail_done:
    test bl, bl
    jz fail7

    ; keyed mode differs from unkeyed and is deterministic
    lea rdi, [ctx]
    lea rsi, [digest2]
    mov edx, 32
    lea rcx, [buf]
    mov r8d, 3000
    lea r9, [key]
    sub rsp, 16
    mov qword [rsp], 0
    call blake3_hash_keyed
    add rsp, 16
    test eax, eax
    jnz fail8
    lea rsi, [digest2]
    lea rdi, [vec_keyed]
    mov ecx, 32
    repe cmpsb
    jne fail8
    lea rsi, [digest]
    lea rdi, [digest2]
    mov ecx, 32
    repe cmpsb
    je fail8
    lea rdi, [ctx]
    lea rsi, [digest3]
    mov edx, 32
    lea rcx, [buf]
    mov r8d, 3000
    lea r9, [key]
    sub rsp, 16
    mov qword [rsp], 0
    call blake3_hash_keyed
    add rsp, 16
    test eax, eax
    jnz fail9
    lea rsi, [digest2]
    lea rdi, [digest3]
    mov ecx, 32
    repe cmpsb
    jne fail9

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
    jmp report
fail8: mov eax, 8
    jmp report
fail9: mov eax, 9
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
empty: db 0
abc:   db 'abc'
vec_empty: db 0xaf,0x13,0x49,0xb9,0xf5,0xf9,0xa1,0xa6
           db 0xa0,0x40,0x4d,0xea,0x36,0xdc,0xc9,0x49
           db 0x9b,0xcb,0x25,0xc9,0xad,0xc1,0x12,0xb7
           db 0xcc,0x9a,0x93,0xca,0xe4,0x1f,0x32,0x62
vec_abc:   db 0x64,0x37,0xb3,0xac,0x38,0x46,0x51,0x33
           db 0xff,0xb6,0x3b,0x75,0x27,0x3a,0x8d,0xb5
           db 0x48,0xc5,0x58,0x46,0x5d,0x79,0xdb,0x03
           db 0xfd,0x35,0x9c,0x6c,0xd5,0xbd,0x9d,0x85
vec_3000:  db 0xb3,0xc5,0x2c,0x39,0x4b,0x2f,0x1e,0x60
           db 0xda,0xaa,0x49,0xf1,0x53,0x3b,0x62,0xac
           db 0x47,0xd7,0x75,0x56,0xa7,0x77,0x08,0x69
           db 0x6f,0xf1,0x46,0x0f,0x3d,0xf0,0x7d,0xbc
vec_keyed: db 0x95,0xc2,0xeb,0x29,0x70,0xdc,0xd6,0x7b
           db 0x07,0xcf,0x3a,0xa8,0xa4,0xfd,0x18,0xa0
           db 0x04,0x19,0xca,0xd8,0x19,0x76,0xba,0x45
           db 0x2c,0xc1,0x7b,0xc5,0xd9,0xcf,0x6a,0x68
key:       db 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16
           db 17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32

section '.bss' writeable align 16
result: rd 1
digest:  rb 128
digest2: rb 128
digest3: rb 128
ctx:    rb B3_SIZE
buf:    rb 3000

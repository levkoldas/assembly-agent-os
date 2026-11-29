; Independent checked bit reader/writer tests.
format ELF64
use64
include '../lib/base/bitstream_u8.inc'
extrn bitreader_init
extrn bitreader_read
extrn bitreader_position
extrn bitreader_at_end
extrn bitwriter_init
extrn bitwriter_write
extrn bitwriter_position

section '.text' executable
public _start
_start:
    cld
    ; Setup writer.
    lea rax, [bw]
    lea rcx, [buffer]
    mov [rax + BW_DATA], rcx
    mov qword [rax + BW_CAP], 32
    lea rdi, [bw]
    lea rsi, [buffer]
    mov edx, 32
    call bitwriter_init
    test eax, eax
    jnz fail1

    lea rdi, [bw]
    mov esi, 3
    mov edx, 5
    call bitwriter_write
    test eax, eax
    jnz fail1
    lea rdi, [bw]
    mov esi, 7
    mov edx, 100
    call bitwriter_write
    test eax, eax
    jnz fail1
    lea rdi, [bw]
    mov esi, 8
    mov edx, 0xAB
    call bitwriter_write
    test eax, eax
    jnz fail1
    lea rdi, [bw]
    mov esi, 13
    mov edx, 0x1234
    call bitwriter_write
    test eax, eax
    jnz fail1
    lea rdi, [bw]
    mov esi, 64
    mov rax, 0x0123456789ABCDEF
    mov rdx, rax
    call bitwriter_write
    test eax, eax
    jnz fail1
    lea rdi, [bw]
    call bitwriter_position
    cmp rax, 95
    jne fail1

    ; Read the same fields back.
    lea rdi, [br]
    lea rsi, [buffer]
    mov edx, 32
    call bitreader_init
    test eax, eax
    jnz fail2
    lea rdi, [br]
    mov esi, 3
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail2
    cmp qword [value], 5
    jne fail2
    lea rdi, [br]
    mov esi, 7
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail2
    cmp qword [value], 100
    jne fail2
    lea rdi, [br]
    mov esi, 8
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail2
    cmp qword [value], 0xAB
    jne fail2
    lea rdi, [br]
    mov esi, 13
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail2
    cmp qword [value], 0x1234
    jne fail2
    lea rdi, [br]
    mov esi, 64
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail2
    mov rax, 0x0123456789ABCDEF
    cmp qword [value], rax
    jne fail2
    lea rdi, [br]
    call bitreader_position
    cmp rax, 95
    jne fail2

    ; Reading past the end fails.
    lea rdi, [br]
    lea rsi, [buffer]
    mov rdx, 12
    call bitreader_init
    test eax, eax
    jnz fail3
    lea rdi, [br]
    mov esi, 64
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail3
    lea rdi, [br]
    mov esi, 32
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail3
    lea rdi, [br]
    mov esi, 1
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jz fail3
    ; Running out of input is the terminal exhausted state.
    cmp dword [br + BR_VALID], BR_EXHAUSTED
    jne fail3
    lea rdi, [br]
    call bitreader_at_end
    cmp eax, 1
    jne fail3
    lea rdi, [br]
    mov esi, 65
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jz fail3

    ; Zero-length reads and writes are accepted.
    lea rdi, [br]
    xor esi, esi
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jnz fail4
    cmp qword [value], 0
    jne fail4
    lea rdi, [bw]
    xor esi, esi
    xor edx, edx
    call bitwriter_write
    test eax, eax
    jnz fail4

    ; One-byte capacity rejects the ninth bit.
    lea rax, [bw2]
    mov qword [rax + BW_CAP], 1
    lea rdi, [bw2]
    lea rsi, [buffer2]
    mov edx, 1
    call bitwriter_init
    test eax, eax
    jnz fail5
    lea rdi, [bw2]
    mov esi, 8
    mov edx, 0xFF
    call bitwriter_write
    test eax, eax
    jnz fail5
    lea rdi, [bw2]
    mov esi, 1
    mov edx, 1
    call bitwriter_write
    test eax, eax
    jz fail5

    ; Invalid arguments.
    xor edi, edi
    call bitreader_position
    cmp rax, -1
    jne fail6
    lea rax, [br]
    mov dword [br + BR_VALID], 0
    lea rdi, [br]
    mov esi, 1
    lea rdx, [value]
    call bitreader_read
    test eax, eax
    jz fail6
    lea rax, [bw]
    mov qword [bw + BW_VALID], 0
    lea rdi, [bw]
    mov esi, 1
    mov edx, 1
    call bitwriter_write
    test eax, eax
    jz fail6

    mov eax, 60
    xor edi, edi
    syscall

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
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 64
br:  rb BR_CTX_SIZE
bw:  rb BW_CTX_SIZE
bw2: rb BW_CTX_SIZE
buffer:  rb 32
buffer2: rb 1
value:   rq 1

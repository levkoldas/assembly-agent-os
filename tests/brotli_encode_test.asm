; Independent compressed-Brotli encoder tests.
format ELF64
use64
include '../lib/base/span_iter.inc'
include '../lib/compression/brotli_encode.inc'
include '../lib/compression/brotli_decode.inc'
extrn brotli_encode
extrn brotli_decode
extrn brotli_decode_spans

section '.text' executable
public _start
_start:
    cld
    ; A long constant run must compress and round-trip.
    lea rdi, [src]
    mov ecx, 100000
    mov al, 'A'
.fill_a:
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .fill_a
    lea rdi, [src]
    mov esi, 100000
    mov edx, 1
    call round_trip
    test eax, eax
    jnz fail1
    cmp qword [coded_len], 1000
    jae fail1

    ; A pseudo-random low-byte stream exercises literal and final insert runs.
    lea rdi, [src]
    mov ecx, 1000
    mov eax, 12345
.fill_r:
    imul eax, eax, 1103515245
    add eax, 12345
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .fill_r
    lea rdi, [src]
    mov esi, 1000
    mov edx, 1
    call round_trip
    test eax, eax
    jnz fail2

    ; A four-byte input covers the shortest command path.
    lea rdi, [tiny]
    mov esi, 4
    mov edx, 0
    call round_trip
    test eax, eax
    jnz fail3

    xor edi, edi
    mov eax, 60
    syscall

; round_trip(rdi=src, rsi=len, edx=expect_compressed_flag)
; Encodes into encbuf, decodes into decbuf contiguously and from every split
; mode (span_split.inc), compares the original each time, and stores the
; coded size in coded_len.
round_trip:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    lea rdx, [encbuf]
    mov ecx, 300000
    lea r8, [coded_len]
    lea r9, [enc_ws]
    call brotli_encode
    test eax, eax
    jnz .bad
    lea rdi, [encbuf]
    mov rsi, [coded_len]
    lea rdx, [decbuf]
    mov ecx, 200000
    lea r8, [decoded_len]
    lea r9, [dec_ws]
    call brotli_decode
    test eax, eax
    jnz .bad
    cmp [decoded_len], r13
    jne .bad
    lea rdi, [decbuf]
    mov rsi, r12
    mov rcx, r13
    repe cmpsb
    jne .bad
    mov r14d, 1                     ; split mode
.split:
    lea eax, [r14d - 1]
    mov r8d, eax
    and r8d, 1
    shr eax, 1
    mov rcx, [split_steps + rax*8]
    lea rdi, [iter]
    lea rsi, [encbuf]
    mov rdx, [coded_len]
    call split_init
    lea rdi, [iter]
    lea rsi, [decbuf]
    mov edx, 200000
    lea rcx, [decoded_len]
    lea r8, [dec_ws]
    call brotli_decode_spans
    test eax, eax
    jnz .bad
    cmp [decoded_len], r13
    jne .bad
    lea rdi, [decbuf]
    mov rsi, r12
    mov rcx, r13
    repe cmpsb
    jne .bad
    inc r14d
    cmp r14d, SPLIT_MODES
    jb .split
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

include 'span_split.inc'

fail1:
    mov edi, 1
    jmp report
fail2:
    mov edi, 2
    jmp report
fail3:
    mov edi, 3
report:
    mov eax, 60
    syscall

section '.rodata'
tiny: db 'abcd'

section '.bss' writeable align 16
src: rb 100000
encbuf: rb 300000
decbuf: rb 200000
coded_len: rq 1
decoded_len: rq 1
iter: rb SS_SIZE
align 4
enc_ws: rb BROTLI_ENCODE_WORKSPACE
align 16
dec_ws: rb BROTLI_DECODE_WORKSPACE

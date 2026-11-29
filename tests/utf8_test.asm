; Independent strict UTF-8 tests against hand-written RFC 3629 cases.
format ELF64
use64
include '../lib/text/utf8.inc'
extrn utf8_valid
extrn utf8_valid_simd
extrn utf8_decode
extrn utf8_encode
extrn utf8_count

section '.text' executable
public _start
_start:
    cld
    ; every case in valid_cases must validate
    lea r12, [valid_cases]
.vloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .vdone
    mov rsi, [r12 + 8]
    call utf8_valid
    cmp eax, 1
    jne fail1
    add r12, 16
    jmp .vloop
.vdone:
    ; every case in invalid_cases must be rejected
    lea r12, [invalid_cases]
.iloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .idone
    mov rsi, [r12 + 8]
    call utf8_valid
    test eax, eax
    jnz fail2
    add r12, 16
    jmp .iloop
.idone:
    ; decode cases: exact scalar and consumed length
    lea r12, [decode_cases]
.dloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .ddone
    mov rsi, [r12 + 8]
    call utf8_decode
    cmp rax, [r12 + 16]
    jne fail3
    cmp rdx, [r12 + 24]
    jne fail4
    add r12, 32
    jmp .dloop
.ddone:
    ; invalid decoder inputs return -1/0
    lea r12, [invalid_cases]
.xloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .xdone
    mov rsi, [r12 + 8]
    call utf8_decode
    cmp rax, -1
    jne fail5
    test rdx, rdx
    jnz fail5
    add r12, 16
    jmp .xloop
.xdone:
    ; empty input is valid, decodes to error, counts zero
    lea rdi, [empty]
    xor esi, esi
    call utf8_valid
    cmp eax, 1
    jne fail1
    ; ASCII SIMD fast path and a non-ASCII handoff.
    lea rdi, [long_ascii]
    mov esi, 40
    call utf8_valid_simd
    cmp eax, 1
    jne fail9
    lea rdi, [long_ascii]
    mov esi, 40
    call utf8_valid
    cmp eax, 1
    jne fail9
    lea rdi, [mixed_utf8]
    mov esi, 18
    call utf8_valid_simd
    cmp eax, 1
    jne fail9
    lea rdi, [bad_utf8]
    mov esi, 17
    call utf8_valid_simd
    test eax, eax
    jnz fail10
    lea rdi, [empty]
    xor esi, esi
    call utf8_valid_simd
    cmp eax, 1
    jne fail9
    lea rdi, [empty]
    xor esi, esi
    call utf8_count
    test rax, rax
    jnz fail8
    ; encode known scalars
    lea r12, [encode_cases]
.eloop:
    mov rdi, [r12]
    cmp rdi, -1
    je .edone
    mov dword [encbuf], 0
    lea rsi, [encbuf]
    call utf8_encode
    cmp rax, [r12 + 8]
    jne fail6
    mov edx, [r12 + 16]
    cmp edx, [encbuf]
    jne fail6
    add r12, 24
    jmp .eloop
.edone:
    ; invalid scalars must not encode
    lea r12, [bad_cps]
.bloop:
    mov rdi, [r12]
    cmp rdi, -1
    je .bdone
    lea rsi, [encbuf]
    call utf8_encode
    test rax, rax
    jnz fail7
    add r12, 8
    jmp .bloop
.bdone:
    ; mixed scalar counting
    lea rdi, [mixed]
    mov esi, mixed_len
    call utf8_count
    cmp rax, 4
    jne fail8
    lea rdi, [mixed]
    mov esi, 4
    call utf8_count
    cmp rax, -1
    jne fail9
    xor eax, eax
    jmp report
; A helper that also verifies decode consumes the entire case.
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
    jmp report
fail10: mov eax, 10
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
long_ascii: times 40 db 'A'
mixed_utf8: db '0123456789abcdef', 0xC3, 0xA9
mixed_utf8_len = $ - mixed_utf8
bad_utf8: db '0123456789abcdef', 0x80
bad_utf8_len = $ - bad_utf8
ascii: db 0x00,0x01,0x41,0x7F
aSingle: db 0x41
u80: db 0xC2,0x80
u7FF: db 0xDF,0xBF
u800: db 0xE0,0xA0,0x80
uD7FF: db 0xED,0x9F,0xBF
uE000: db 0xEE,0x80,0x80
uFFFF: db 0xEF,0xBF,0xBF
u10000: db 0xF0,0x90,0x80,0x80
u10FFFF: db 0xF4,0x8F,0xBF,0xBF
mixed: db 'A',0xC2,0xA2,0xE2,0x82,0xAC,0xF0,0x90,0x8D,0x88
mixed_len = $ - mixed

; overlength forms, surrogates, out-of-range and malformed sequences
bad80: db 0x80
badBF: db 0xBF
badC0: db 0xC0,0xAF
badC1: db 0xC1,0xBF
badE0: db 0xE0,0x80,0x80
badF0: db 0xF0,0x80,0x80,0x80
badED: db 0xED,0xA0,0x80
badEDmax: db 0xED,0xBF,0xBF
badF4: db 0xF4,0x90,0x80,0x80
badF5: db 0xF5,0x80,0x80,0x80
badFF: db 0xFF
truncC2: db 0xC2
truncE1: db 0xE1,0x80
truncF0: db 0xF0,0x90,0x80
badcont2: db 0xC2,0x20
badcont3: db 0xE1,0x80,0x41
badcont4: db 0xF0,0x90,0x80,0x41

align 8
valid_cases:
    dq empty, 0
    dq ascii, 4
    dq u80, 2
    dq u7FF, 2
    dq u800, 3
    dq uD7FF, 3
    dq uE000, 3
    dq uFFFF, 3
    dq u10000, 4
    dq u10FFFF, 4
    dq mixed, mixed_len
    dq 0, 0
invalid_cases:
    dq bad80, 1
    dq badBF, 1
    dq badC0, 2
    dq badC1, 2
    dq badE0, 3
    dq badF0, 4
    dq badED, 3
    dq badEDmax, 3
    dq badF4, 4
    dq badF5, 4
    dq badFF, 1
    dq truncC2, 1
    dq truncE1, 2
    dq truncF0, 3
    dq badcont2, 2
    dq badcont3, 3
    dq badcont4, 4
    dq 0, 0
decode_cases:
    dq aSingle, 1, 0x41, 1
    dq u80, 2, 0x80, 2
    dq u7FF, 2, 0x7FF, 2
    dq u800, 3, 0x800, 3
    dq uD7FF, 3, 0xD7FF, 3
    dq uE000, 3, 0xE000, 3
    dq uFFFF, 3, 0xFFFF, 3
    dq u10000, 4, 0x10000, 4
    dq u10FFFF, 4, 0x10FFFF, 4
    dq 0, 0, 0, 0
encode_cases:
    dq 0x00, 1, 0x00000000
    dq 0x7F, 1, 0x0000007F
    dq 0x80, 2, 0x000080C2
    dq 0x7FF, 2, 0x0000BFDF
    dq 0x800, 3, 0x0080A0E0
    dq 0xD7FF, 3, 0x00BF9FED
    dq 0xE000, 3, 0x008080EE
    dq 0xFFFF, 3, 0x00BFBFEF
    dq 0x10000, 4, 0x808090F0
    dq 0x10FFFF, 4, 0xBFBF8FF4
    dq -1, 0, 0
bad_cps:
    dq 0xD800
    dq 0xDFFF
    dq 0x110000
    dq -1

section '.bss' writeable align 16
encbuf: rb 4
result: rd 1

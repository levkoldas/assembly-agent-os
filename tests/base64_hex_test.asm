; Independent RFC 4648 base64 and hexadecimal tests.
format ELF64
use64
include '../lib/coding/base64_hex.inc'
extrn base64_encode
extrn base64_decode
extrn hex_encode
extrn hex_decode
extrn hex_parse_u64

section '.text' executable
public _start
_start:
    cld
    ; encode cases
    lea r12, [enc_cases]
.el:
    mov rdi, [r12]
    test rdi, rdi
    jz .eldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call base64_encode
    test eax, eax
    jnz fail1
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail1
    mov rcx, [outlen]
    lea rsi, [buf]
    mov rdi, [r12 + 16]
    repe cmpsb
    jne fail1
    add r12, 32
    jmp .el
.eldone:
    ; decode valid cases
    lea r12, [dec_cases]
.dl:
    mov rdi, [r12]
    test rdi, rdi
    jz .dldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call base64_decode
    test eax, eax
    jnz fail2
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail2
    mov rcx, [outlen]
    lea rsi, [buf]
    mov rdi, [r12 + 16]
    repe cmpsb
    jne fail2
    add r12, 32
    jmp .dl
.dldone:
    ; malformed base64
    lea r12, [bad_cases]
.bl:
    mov rdi, [r12]
    test rdi, rdi
    jz .bldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call base64_decode
    cmp eax, BYTECODEC_EMALFORMED
    jne fail3
    add r12, 16
    jmp .bl
.bldone:
    ; capacity is checked before output and out_len is untouched
    mov qword [outlen], 0x12345678
    lea rdi, [s_foobar]
    mov esi, 6
    lea rdx, [buf]
    mov ecx, 7
    lea r8, [outlen]
    call base64_encode
    cmp eax, BYTECODEC_EOVERFLOW
    jne fail4
    cmp qword [outlen], 0x12345678
    jne fail4
    lea rdi, [e_foobar]
    mov esi, 8
    lea rdx, [buf]
    mov ecx, 5
    lea r8, [outlen]
    call base64_decode
    cmp eax, BYTECODEC_EOVERFLOW
    jne fail4

    ; hexadecimal encode
    lea r12, [hex_enc_cases]
.hl:
    mov rdi, [r12]
    test rdi, rdi
    jz .hldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call hex_encode
    test eax, eax
    jnz fail5
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail5
    mov rcx, [outlen]
    lea rsi, [buf]
    mov rdi, [r12 + 16]
    repe cmpsb
    jne fail5
    add r12, 32
    jmp .hl
.hldone:
    ; hexadecimal decode
    lea r12, [hex_dec_cases]
.hdl:
    mov rdi, [r12]
    test rdi, rdi
    jz .hdldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call hex_decode
    test eax, eax
    jnz fail6
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail6
    mov rcx, [outlen]
    lea rsi, [buf]
    mov rdi, [r12 + 16]
    repe cmpsb
    jne fail6
    add r12, 32
    jmp .hdl
.hdldone:
    ; malformed hexadecimal
    lea r12, [hex_bad_cases]
.hbl:
    mov rdi, [r12]
    test rdi, rdi
    jz .hbldone
    mov rsi, [r12 + 8]
    lea rdx, [buf]
    mov ecx, 512
    lea r8, [outlen]
    call hex_decode
    cmp eax, BYTECODEC_EMALFORMED
    jne fail7
    add r12, 16
    jmp .hbl
.hbldone:
    ; empty inputs produce empty output
    lea rdi, [s_empty]
    xor esi, esi
    lea rdx, [buf]
    xor ecx, ecx
    lea r8, [outlen]
    mov qword [outlen], 0x1234
    call base64_decode
    test eax, eax
    jnz fail8
    cmp qword [outlen], 0
    jne fail8
    lea rdi, [s_empty]
    xor esi, esi
    lea rdx, [buf]
    xor ecx, ecx
    lea r8, [outlen]
    call hex_decode
    test eax, eax
    jnz fail8
    cmp qword [outlen], 0
    jne fail8
    ; numeric hex: value, status and untouched output on failure
    lea r12, [num_cases]
.nl:
    mov rdi, [r12]
    test rdi, rdi
    jz .nldone
    mov rsi, [r12 + 8]
    lea rdx, [outlen]
    mov qword [outlen], 0x5A5A
    call hex_parse_u64
    cmp rax, [r12 + 16]
    jne fail9
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail9
    add r12, 32
    jmp .nl
.nldone:
    lea rdi, [num_max]
    xor esi, esi
    xor edx, edx
    call hex_parse_u64
    cmp eax, BYTECODEC_EINVAL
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
s_empty: db 0
s_f: db 'f'
s_fo: db 'fo'
s_foo: db 'foo'
s_foob: db 'foob'
s_fooba: db 'fooba'
s_foobar: db 'foobar'
b4: db 0x00,0x0F,0xA5,0xFF
b16: db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
e_f: db 'Zg=='
e_fo: db 'Zm8='
e_foo: db 'Zm9v'
e_foob: db 'Zm9vYg=='
e_fooba: db 'Zm9vYmE='
e_foobar: db 'Zm9vYmFy'
e_b4: db 'AA+l/w=='
e_b16: db 'AAECAwQFBgcICQoLDA0ODw=='

align 8
enc_cases:
    dq s_empty, 0, s_empty, 0
    dq s_f, 1, e_f, 4
    dq s_fo, 2, e_fo, 4
    dq s_foo, 3, e_foo, 4
    dq s_foob, 4, e_foob, 8
    dq s_fooba, 5, e_fooba, 8
    dq s_foobar, 6, e_foobar, 8
    dq b4, 4, e_b4, 8
    dq b16, 16, e_b16, 24
    dq 0, 0, 0, 0
dec_cases:
    dq s_empty, 0, s_empty, 0
    dq e_f, 4, s_f, 1
    dq e_fo, 4, s_fo, 2
    dq e_foo, 4, s_foo, 3
    dq e_foob, 8, s_foob, 4
    dq e_fooba, 8, s_fooba, 5
    dq e_foobar, 8, s_foobar, 6
    dq e_b4, 8, b4, 4
    dq e_b16, 24, b16, 16
    dq 0, 0, 0, 0
bad_cases:
    dq bad_len2, 2
    dq bad_len3, 3
    dq bad_len5, 5
    dq bad_eqfirst, 4
    dq bad_eqmiddle, 4
    dq bad_eq1, 4
    dq bad_eq4, 5
    dq bad_padbits1, 4
    dq bad_padbits2, 4
    dq bad_space, 4
    dq bad_bang, 4
    dq bad_len6, 6
    dq 0, 0
bad_len2: db 'Zg'
bad_len3: db 'Zg='
bad_len5: db 'Zg==='
bad_eqfirst: db '=AAA'
bad_eqmiddle: db 'AA=A'
bad_eq1: db 'A==='
bad_eq4: db 'AAAA='
bad_padbits1: db 'Zh=='
bad_padbits2: db 'Zm9='
bad_space: db 'Z g='
bad_bang: db '!!!!'
bad_len6: db 'Zg==Zg'

hex_src: db 0x00,0x0F,0xA5,0xFF
hex_a5: db 0xA5
hex_chars: db '000fa5ff'
hex_chars2: db 'a57f'
hex_chars_up: db '00A57F'
hex_bad1: db '0'
hex_bad2: db '0g'
hex_bad3: db ' 0f'
hex_bad4: db '0x0f'

align 8
hex_enc_cases:
    dq s_empty, 0, s_empty, 0
    dq hex_src, 4, hex_chars, 8
    dq hex_a5, 1, hex_a5c, 2
    dq 0, 0, 0, 0
hex_dec_cases:
    dq hex_chars, 8, hex_src, 4
    dq hex_chars_up, 6, hex_up, 3
    dq hex_a5c, 2, hex_a5, 1
    dq 0, 0, 0, 0
hex_bad_cases:
    dq hex_bad1, 1
    dq hex_bad2, 2
    dq hex_bad3, 3
    dq hex_bad4, 4
    dq 0, 0
hex_a5c: db 'a5'
num_max: db 'FFFFFFFFffffffff'
num_zeros: db '00000000000000000001aB'
num_over: db '10000000000000000'
num_odd: db 'a'
num_bad: db '1g'
num_space: db '1 '
align 8
; src, len, status, value (0x5A5A when the output must stay untouched)
num_cases:
    dq num_max, 16, 0, 0xFFFFFFFFFFFFFFFF
    dq num_zeros, 22, 0, 0x1AB
    dq num_odd, 1, 0, 10
    dq num_over, 17, BYTECODEC_EOVERFLOW, 0x5A5A
    dq num_bad, 2, BYTECODEC_EMALFORMED, 0x5A5A
    dq num_space, 2, BYTECODEC_EMALFORMED, 0x5A5A
    dq num_odd, 0, BYTECODEC_EMALFORMED, 0x5A5A
    dq 0, 0, 0, 0
hex_up: db 0x00,0xA5,0x7F

section '.bss' writeable align 16
buf: rb 512
outlen: rq 1
result: rd 1

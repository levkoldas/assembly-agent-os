; fixed_div_u64.asm - exact unsigned division by an invariant divisor.
;
; See fixed_div_u64.inc for the parameters and the reciprocal proof sketch.
; prepare performs the only hardware division; the hot routine is a
; multiply, a shift and a multiply-subtract.

format ELF64
use64

include 'fixed_div_u64.inc'

public fixed_div_u64_prepare
public fixed_div_u64

section '.text' executable

; fixed_div_u64_prepare(rdi=divisor, rsi=params) -> eax 0 ok, 1 invalid
fixed_div_u64_prepare:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    mov r8, rdi                     ; d
    cmp rdi, 1
    je .one
    mov rax, rdi
    dec rax                         ; d - 1
    bsr rcx, rax
    inc rcx                         ; l = floor(log2(d-1)) + 1
    jmp .shift_ready
.one:
    xor ecx, ecx                    ; l = 0 for d = 1
.shift_ready:
    ; t = 2^l - d (fits in u64 even when l = 64).
    cmp ecx, 64
    je .pow64
    mov rax, 1
    shl rax, cl
    sub rax, r8
    mov rdx, rax                    ; high half of (2^l - d) * 2^64
    xor eax, eax
    jmp .divide
.pow64:
    xor edx, edx
    sub rdx, r8                     ; 2^64 - d modulo 2^64
    xor eax, eax
.divide:
    ; rax = floor(2^l * (2^64 - d) * 2^64 / d) = m - 2^64 - 1.
    div r8
    inc rax                         ; magic = m - 2^64
    mov [rsi + FIXED_DIV_MAGIC], rax
    mov [rsi + FIXED_DIV_DIVISOR], r8
    mov [rsi + FIXED_DIV_SHIFT], rcx
    xor eax, eax
    ret
.invalid:
    mov eax, FIXED_DIV_EINVAL
    ret

; fixed_div_u64(rdi=dividend, rsi=params) -> rax quotient, rdx remainder
fixed_div_u64:
    mov r8, rdi                     ; dividend
    mov rax, rdi
    mul qword [rsi + FIXED_DIV_MAGIC] ; rdx = mulhi(n, magic)
    mov r9, rdx
    xor edx, edx
    add r9, r8                      ; n + mulhi(n, magic), 65 bits
    adc rdx, 0                      ; rdx = carry out
    mov ecx, [rsi + FIXED_DIV_SHIFT]
    test ecx, ecx
    jz .shift_zero
    cmp ecx, 64
    je .shift_64
    shrd r9, rdx, cl                ; result always fits in 64 bits
    jmp .quotient
.shift_64:
    mov r9, rdx
    jmp .quotient
.shift_zero:
    ; Only d = 1 prepares shift 0; no carry can be pending there.
.quotient:
    mov rax, r9                     ; quotient
    mov rcx, [rsi + FIXED_DIV_DIVISOR]
    imul rcx, rax                   ; q * d <= n, so the low 64 bits are exact
    mov rdx, r8
    sub rdx, rcx                    ; remainder
    ret

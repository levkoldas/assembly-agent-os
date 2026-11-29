; decimal_f64.asm - shortest round-trip formatting and exact parsing for f64.
;
; Formatting follows the Steele-White/Dragon4 digit-generation scheme in
; exact big-integer arithmetic: the value is scaled to a rational r/s with
; s carrying the decimal weight, plus the two half-ulp acceptance bounds
; (mp, mm) scaled the same way. Each digit is the integer quotient of r/s;
; the loop stops at the first digit count whose truncated or rounded-up
; candidate lies inside (v - lo_half, v + hi_half), with endpoints included
; exactly when the round-to-nearest-even midpoint resolves to v. Powers of
; two use the asymmetric lower gap. The scale is chosen with a double
; logarithm estimate and corrected by exact comparisons.
;
; Parsing accumulates the significand in a big integer and converts it
; exactly: for nonnegative decimal exponents N = D * 5^q scaled by 2^q, for
; negative exponents a 56-bit quotient of D * 2^s / 5^b is produced by binary
; long division, and the discarded bits plus the division remainder drive
; round-to-nearest-even. Subnormal rounding shifts by the required amount;
; out-of-range decimal exponents are rejected before any big work.
;
; Scratch is fixed-size stack space (5 bignum records); there are no globals
; and no allocation.

format ELF64
use64

include 'decimal_f64.inc'

public f64_to_shortest
public f64_parse

BN_CAP = 232                    ; magnitude bound for every scratch value

FMT_R    = 0
FMT_S    = 1872
FMT_MM   = 3744
FMT_MP   = 5616
FMT_TMP  = 7488
FMT_DIG  = 9360
FMT_LOC  = 9392
FMT_FRAME = 9488

FMT_K    = FMT_LOC + 0
FMT_P    = FMT_LOC + 8
FMT_T    = FMT_LOC + 16
FMT_PAR  = FMT_LOC + 24
FMT_LOW  = FMT_LOC + 32
FMT_HIGH = FMT_LOC + 40
FMT_D    = FMT_LOC + 48
FMT_B    = FMT_LOC + 56
FMT_ASYM = FMT_LOC + 64
FMT_EXP  = FMT_LOC + 72

P_A      = 0
P_B      = 1872
P_R      = 3744
P_D      = 5616
P_TMP    = 7488
P_LOC    = 9360
P_FRAME  = 9440

P_NDIG   = P_LOC + 0
P_FRAC   = P_LOC + 8
P_EXP    = P_LOC + 16
P_SIGN   = P_LOC + 24
P_FLAGS  = P_LOC + 32
P_OUT    = P_LOC + 40
P_Q      = P_LOC + 48
P_SCALE  = P_LOC + 56
P_RZ     = P_LOC + 64
P_VEXP   = P_LOC + 72

section '.text' executable

; ---------------------------------------------------------------------------
; Bignum records: qword length at offset 0, then BN_CAP u64 limbs little
; endian with no leading zero limbs. All helpers preserve rbp and r12-r15
; unless noted.

bn_zero:
    mov qword [rdi], 0
    ret

bn_from_u64:
    test rsi, rsi
    jz bn_zero
    mov [rdi + 8], rsi
    mov qword [rdi], 1
    ret

bn_copy:
    mov rcx, [rsi]
    mov [rdi], rcx
    lea r8, [rsi + 8]
    lea r9, [rdi + 8]
    xor eax, eax
.l:
    cmp rax, rcx
    jae .d
    mov rdx, [r8 + rax*8]
    mov [r9 + rax*8], rdx
    inc rax
    jmp .l
.d:
    ret

bn_cmp:
    mov rax, [rdi]
    mov rdx, [rsi]
    cmp rax, rdx
    ja .gt
    jb .lt
    test rax, rax
    jz .eq
.l:
    dec rax
    mov rcx, [rdi + 8 + rax*8]
    mov rdx, [rsi + 8 + rax*8]
    cmp rcx, rdx
    ja .gt
    jb .lt
    test rax, rax
    jnz .l
.eq:
    xor eax, eax
    ret
.gt:
    mov eax, 1
    ret
.lt:
    mov eax, -1
    ret

bn_add:
    push rbx
    mov rcx, [rdi]
    mov rdx, [rsi]
    mov r8, rcx
    cmp r8, rdx
    jae .m1
    mov r8, rdx
.m1:
    xor r9, r9
    xor r10, r10
.l:
    cmp r9, r8
    jae .fin
    xor eax, eax
    cmp r9, rcx
    jae .a
    mov rax, [rdi + 8 + r9*8]
.a:
    xor r11, r11
    cmp r9, rdx
    jae .b
    mov r11, [rsi + 8 + r9*8]
.b:
    add rax, r11
    setc bl
    movzx ebx, bl
    add rax, r10
    setc r10b
    movzx r10d, r10b
    or r10, rbx
    mov [rdi + 8 + r9*8], rax
    inc r9
    jmp .l
.fin:
    mov [rdi], r8
    test r10, r10
    jz .ret
    cmp r8, BN_CAP
    jae .ret
    mov [rdi + 8 + r8*8], r10
    inc r8
    mov [rdi], r8
.ret:
    pop rbx
    ret

bn_sub:
    push rbx
    mov rcx, [rdi]
    mov rdx, [rsi]
    xor r8, r8
    xor r9, r9
.l:
    cmp r9, rcx
    jae .fix
    mov rax, [rdi + 8 + r9*8]
    xor r11, r11
    cmp r9, rdx
    jae .nos
    mov r11, [rsi + 8 + r9*8]
.nos:
    sub rax, r11
    setc bl
    movzx ebx, bl
    sub rax, r8
    setc r10b
    movzx r10d, r10b
    or r10, rbx
    mov r8, r10
    mov [rdi + 8 + r9*8], rax
    inc r9
    jmp .l
.fix:
    mov rax, [rdi]
.trim:
    test rax, rax
    jz .store
    cmp qword [rdi + 8 + rax*8 - 8], 0
    jne .store
    dec rax
    jmp .trim
.store:
    mov [rdi], rax
    pop rbx
    ret

bn_add_u64:
    mov rcx, [rdi]
    test rcx, rcx
    jnz .have
    test rsi, rsi
    jz .ret
    mov [rdi + 8], rsi
    mov qword [rdi], 1
    ret
.have:
    xor r9, r9
    mov rax, rsi
.l:
    xor rdx, rdx
    add [rdi + 8 + r9*8], rax
    jnc .ret
    inc r9
    cmp r9, rcx
    jb .carry
    cmp rcx, BN_CAP
    jae .ret
    mov qword [rdi + 8 + rcx*8], 1
    inc rcx
    mov [rdi], rcx
    ret
.carry:
    mov rax, 1
    jmp .l
.ret:
    ret

bn_mul_u64:
    mov rcx, [rdi]
    test rcx, rcx
    jz .ret
    mov r8, rsi
    xor r9, r9
    xor r10, r10
.l:
    mov rax, [rdi + 8 + r9*8]
    mul r8
    add rax, r10
    adc rdx, 0
    mov [rdi + 8 + r9*8], rax
    mov r10, rdx
    inc r9
    cmp r9, rcx
    jb .l
    test r10, r10
    jz .ret
    cmp rcx, BN_CAP
    jae .ret
    mov [rdi + 8 + rcx*8], r10
    inc rcx
    mov [rdi], rcx
.ret:
    ret

bn_shl:
    test rsi, rsi
    jz .plain
    push r12
    push r13
    push r14
    mov r12, [rdi]
    test r12, r12
    jz .out
    mov r8, rsi
    shr r8, 6
    mov r13, rsi
    and r13, 63
    mov rax, r12
    add rax, r8
    test r13, r13
    jz .cap
    inc rax
.cap:
    cmp rax, BN_CAP
    ja .out
    ; move limbs up by w (top down)
    mov r9, r12
.mv:
    test r9, r9
    jz .zmv
    dec r9
    mov rdx, [rdi + 8 + r9*8]
    mov r10, r9
    add r10, r8
    mov [rdi + 8 + r10*8], rdx
    jmp .mv
.zmv:
    xor r9, r9
.zl:
    cmp r9, r8
    jae .zld
    mov qword [rdi + 8 + r9*8], 0
    inc r9
    jmp .zl
.zld:
    mov r12, rax
    test r13, r13
    jz .store
    dec r12
    mov qword [rdi + 8 + r12*8], 0
    xor r9, r9
    xor r10, r10
.sl:
    cmp r9, r12
    jae .sld
    mov rax, [rdi + 8 + r9*8]
    mov rdx, rax
    mov rcx, r13
    shl rax, cl
    or rax, r10
    mov [rdi + 8 + r9*8], rax
    mov rcx, 64
    sub rcx, r13
    shr rdx, cl
    mov r10, rdx
    inc r9
    jmp .sl
.sld:
    test r10, r10
    jz .store
    mov [rdi + 8 + r12*8], r10
    inc r12
.store:
    mov [rdi], r12
.out:
    pop r14
    pop r13
    pop r12
.plain:
    ret

; bn_shr(rdi, rsi=bits) -> rax 1 when any discarded bit was nonzero.
bn_shr:
    push r12
    push r13
    push r14
    push r15
    mov r12, [rdi]
    xor r15, r15
    test r12, r12
    jz .fin
    mov r8, rsi
    shr r8, 6
    mov r13, rsi
    and r13, 63
    cmp r8, r12
    jb .partial
    xor r9, r9
.a:
    cmp r9, r12
    jae .az
    or r15, [rdi + 8 + r9*8]
    inc r9
    jmp .a
.az:
    mov qword [rdi], 0
    jmp .fin
.partial:
    xor r9, r9
.l:
    cmp r9, r8
    jae .ld
    or r15, [rdi + 8 + r9*8]
    inc r9
    jmp .l
.ld:
    test r13, r13
    jz .shift
    mov rax, [rdi + 8 + r8*8]
    mov rcx, r13
    mov rdx, 1
    shl rdx, cl
    dec rdx
    test rax, rdx
    jz .shift
    or r15, 1
.shift:
    mov r9, r12
    sub r9, r8
    xor r10, r10
.sh:
    cmp r10, r9
    jae .shd
    mov r14, r10
    add r14, r8
    mov rax, [rdi + 8 + r14*8]
    test r13, r13
    jz .st
    mov rdx, r14
    inc rdx
    xor r11, r11
    cmp rdx, r12
    jae .nohi
    mov r11, [rdi + 8 + rdx*8]
.nohi:
    mov rcx, r13
    shr rax, cl
    mov rcx, 64
    sub rcx, r13
    shl r11, cl
    or rax, r11
.st:
    mov [rdi + 8 + r10*8], rax
    inc r10
    jmp .sh
.shd:
    mov rax, r9
.trim:
    test rax, rax
    jz .stl
    cmp qword [rdi + 8 + rax*8 - 8], 0
    jne .stl
    dec rax
    jmp .trim
.stl:
    mov [rdi], rax
.fin:
    xor eax, eax
    test r15, r15
    setne al
    pop r15
    pop r14
    pop r13
    pop r12
    ret

bn_bitlen:
    mov rcx, [rdi]
    test rcx, rcx
    jz .z
    mov rax, [rdi + 8 + rcx*8 - 8]
    bsr rdx, rax
    dec rcx
    shl rcx, 6
    lea rax, [rcx + rdx + 1]
    ret
.z:
    xor eax, eax
    ret

; bn_pow5(rdi, rsi=exp): rdi = 5^exp.
bn_pow5:
    push rbx
    push r12
    mov r12, rdi
    mov rbx, rsi
    mov qword [r12], 1
    mov qword [r12 + 8], 1
.l27:
    cmp rbx, 27
    jb .rem
    mov rdi, r12
    mov rsi, 7450580596923828125
    call bn_mul_u64
    sub rbx, 27
    jmp .l27
.rem:
    test rbx, rbx
    jz .done
    mov rdi, r12
    mov rsi, 5
    call bn_mul_u64
    dec rbx
    jmp .rem
.done:
    pop r12
    pop rbx
    ret

; bn_mul(rdi=dst, rsi=a, rdx=b); dst must differ from a and b.
bn_mul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, [r13]
    mov rbp, [r14]
    mov rcx, r15
    add rcx, rbp
    cmp rcx, BN_CAP
    jbe .cap
    mov rcx, BN_CAP
.cap:
    xor r8, r8
.z:
    cmp r8, rcx
    jae .zd
    mov qword [r12 + 8 + r8*8], 0
    inc r8
    jmp .z
.zd:
    xor r8, r8
.iloop:
    cmp r8, r15
    jae .fin
    mov r9, [r13 + 8 + r8*8]
    xor r10, r10
    xor r11, r11
.jloop:
    cmp r10, rbp
    jae .jd
    mov rax, r9
    mov rdx, [r14 + 8 + r10*8]
    mul rdx
    mov rbx, r8
    add rbx, r10
    add rax, [r12 + 8 + rbx*8]
    adc rdx, 0
    add rax, r11
    adc rdx, 0
    mov [r12 + 8 + rbx*8], rax
    mov r11, rdx
    inc r10
    jmp .jloop
.jd:
    mov rbx, r8
    add rbx, rbp
    cmp rbx, BN_CAP
    jae .next
    mov [r12 + 8 + rbx*8], r11
.next:
    inc r8
    jmp .iloop
.fin:
    mov rax, r15
    add rax, rbp
    cmp rax, BN_CAP
    jbe .t
    mov rax, BN_CAP
.t:
    test rax, rax
    jz .st
    cmp qword [r12 + 8 + rax*8 - 8], 0
    jne .st
    dec rax
    jmp .t
.st:
    mov [r12], rax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; bn_div56(rdi=A, rsi=B, rdx=&Q, rcx=&s, r8=&Rzero, r9=bufR, r10=bufD)
; Computes Q = floor(A * 2^s / B) and the remainder flag, where
; s = 55 - (bitlen(A) - bitlen(B)). Q then has 55 or 56 bits.
bn_div56:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov [rsp], rdi
    mov [rsp + 8], rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov rbp, r10
    mov rdi, [rsp]
    call bn_bitlen
    mov rbx, rax
    mov rdi, [rsp + 8]
    call bn_bitlen
    mov rcx, rbx
    sub rcx, rax
    mov rax, 55
    sub rax, rcx
    mov [r13], rax
    mov rdi, r15
    mov rsi, [rsp]
    call bn_copy
    mov rax, [r13]
    test rax, rax
    js .neg
    mov rdi, r15
    mov rsi, [r13]
    call bn_shl
    mov rdi, rbp
    mov rsi, [rsp + 8]
    call bn_copy
    jmp .dsh
.neg:
    mov rdi, rbp
    mov rsi, [rsp + 8]
    call bn_copy
    mov rdi, rbp
    mov rsi, [r13]
    neg rsi
    call bn_shl
.dsh:
    mov rdi, r15
    call bn_bitlen
    mov rbx, rax
    mov rdi, rbp
    call bn_bitlen
    sub rbx, rax
    mov [rsp + 16], rbx
    mov rdi, rbp
    mov rsi, rbx
    call bn_shl
    xor rbx, rbx
.loop:
    mov rdi, r15
    mov rsi, rbp
    call bn_cmp
    test eax, eax
    js .nosub
    mov rdi, r15
    mov rsi, rbp
    call bn_sub
    mov rcx, [rsp + 16]
    mov rax, 1
    shl rax, cl
    or rbx, rax
.nosub:
    mov rcx, [rsp + 16]
    test rcx, rcx
    jz .done
    mov rdi, rbp
    mov rsi, 1
    call bn_shr
    dec qword [rsp + 16]
    jmp .loop
.done:
    mov [r12], rbx
    mov rax, [r15]
    test rax, rax
    setne al
    movzx eax, al
    mov [r14], al
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; f64_to_shortest
; ---------------------------------------------------------------------------
f64_to_shortest:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FMT_FRAME
    test rsi, rsi
    jz .bad
    mov r12, rsi
    mov r13, rdx
    mov rbp, rdi
    shr rbp, 63
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7FF
    mov r8, 0x000FFFFFFFFFFFFF
    mov rdx, rdi
    and rdx, r8
    cmp ecx, 0x7FF
    je .special
    test ecx, ecx
    jz .subnormal
    mov r14, rdx
    mov rax, 0x0010000000000000
    or r14, rax
    lea r15, [rcx - 1075]
    jmp .finite
.subnormal:
    test rdx, rdx
    jz .zero
    mov r14, rdx
    mov r15, -1074
.finite:
    ; asym: m == 2^52 and e2 > -1074
    mov qword [rsp + FMT_ASYM], 0
    mov rax, 0x0010000000000000
    cmp r14, rax
    jne .noasym
    cmp r15, -1074
    jle .noasym
    mov qword [rsp + FMT_ASYM], 1
.noasym:
    ; parity flag: 1 when the mantissa is even (both endpoints accepted)
    mov rax, r14
    and rax, 1
    xor rax, 1
    mov [rsp + FMT_PAR], rax
    ; k estimate: floor((bitlen(m)-1+e2)*log10(2) + log10(2)/2) + 1
    bsr rax, r14
    add rax, r15
    cvtsi2sd xmm0, rax
    mulsd xmm0, [f64_log10_2]
    addsd xmm0, [f64_log10_2_half]
    cvttsd2si rax, xmm0
    cvtsi2sd xmm1, rax
    ucomisd xmm1, xmm0
    jbe .fl_ok
    dec rax
.fl_ok:
    inc rax
    mov [rsp + FMT_K], rax
.build:
    mov rax, [rsp + FMT_K]
    dec rax
    mov [rsp + FMT_T], rax
    test rax, rax
    js .bt_neg
    lea rdi, [rsp + FMT_TMP]
    mov rsi, [rsp + FMT_T]
    call bn_pow5
    mov rax, [rsp + FMT_T]
    cmp r15, rax
    jg .bt_big
    ; e2 <= t
    lea rdi, [rsp + FMT_MP]
    mov rsi, r14
    call bn_from_u64
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_TMP]
    lea rdx, [rsp + FMT_MP]
    call bn_mul
    lea rdi, [rsp + FMT_R]
    mov rsi, [rsp + FMT_T]
    add rsi, 2
    call bn_shl
    lea rdi, [rsp + FMT_S]
    lea rsi, [rsp + FMT_TMP]
    lea rdx, [rsp + FMT_TMP]
    call bn_mul
    lea rdi, [rsp + FMT_S]
    mov rsi, [rsp + FMT_T]
    shl rsi, 1
    sub rsi, r15
    add rsi, 2
    call bn_shl
    ; mm = 10^t, times 2 unless asymmetric
    lea rdi, [rsp + FMT_MM]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    lea rdi, [rsp + FMT_MM]
    mov rsi, [rsp + FMT_T]
    call bn_shl
    cmp qword [rsp + FMT_ASYM], 0
    jne .bg_mp
    lea rdi, [rsp + FMT_MM]
    mov rsi, 1
    call bn_shl
.bg_mp:
    lea rdi, [rsp + FMT_MP]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    lea rdi, [rsp + FMT_MP]
    mov rsi, [rsp + FMT_T]
    call bn_shl
    lea rdi, [rsp + FMT_MP]
    mov rsi, 1
    call bn_shl
    jmp .correct
.bt_big:
    ; e2 > t
    lea rdi, [rsp + FMT_MP]
    mov rsi, r14
    call bn_from_u64
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_TMP]
    lea rdx, [rsp + FMT_MP]
    call bn_mul
    lea rdi, [rsp + FMT_R]
    mov rsi, r15
    add rsi, 2
    call bn_shl
    lea rdi, [rsp + FMT_S]
    lea rsi, [rsp + FMT_TMP]
    lea rdx, [rsp + FMT_TMP]
    call bn_mul
    lea rdi, [rsp + FMT_S]
    mov rsi, [rsp + FMT_T]
    add rsi, 2
    call bn_shl
    lea rdi, [rsp + FMT_MM]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    lea rdi, [rsp + FMT_MM]
    mov rsi, r15
    cmp qword [rsp + FMT_ASYM], 0
    jne .bb_sh
    inc rsi
.bb_sh:
    call bn_shl
    lea rdi, [rsp + FMT_MP]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    lea rdi, [rsp + FMT_MP]
    mov rsi, r15
    inc rsi
    call bn_shl
    jmp .correct
.bt_neg:
    mov rax, [rsp + FMT_T]
    neg rax
    mov [rsp + FMT_B], rax
    lea rdi, [rsp + FMT_TMP]
    mov rsi, rax
    call bn_pow5
    lea rdi, [rsp + FMT_MP]
    mov rsi, r14
    call bn_from_u64
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_TMP]
    lea rdx, [rsp + FMT_MP]
    call bn_mul
    lea rdi, [rsp + FMT_R]
    mov rsi, 2
    call bn_shl
    lea rdi, [rsp + FMT_S]
    mov rsi, 1
    call bn_from_u64
    mov rsi, r15
    neg rsi
    sub rsi, [rsp + FMT_B]
    add rsi, 2
    lea rdi, [rsp + FMT_S]
    call bn_shl
    lea rdi, [rsp + FMT_MM]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    cmp qword [rsp + FMT_ASYM], 0
    jne .bn_mp
    lea rdi, [rsp + FMT_MM]
    mov rsi, 1
    call bn_shl
.bn_mp:
    lea rdi, [rsp + FMT_MP]
    lea rsi, [rsp + FMT_TMP]
    call bn_copy
    lea rdi, [rsp + FMT_MP]
    mov rsi, 1
    call bn_shl
.correct:
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_S]
    call bn_cmp
    test eax, eax
    js .kdec
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_S]
    call bn_copy
    lea rdi, [rsp + FMT_TMP]
    mov rsi, 10
    call bn_mul_u64
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_TMP]
    call bn_cmp
    test eax, eax
    js .ready
    inc qword [rsp + FMT_K]
    jmp .build
.kdec:
    dec qword [rsp + FMT_K]
    jmp .build
.ready:
    mov qword [rsp + FMT_P], 0
.digit:
    mov qword [rsp + FMT_D], 0
.dsubloop:
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_S]
    call bn_cmp
    test eax, eax
    js .subdone
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_S]
    call bn_sub
    inc qword [rsp + FMT_D]
    jmp .dsubloop
.subdone:
    mov rax, [rsp + FMT_P]
    mov rdx, [rsp + FMT_D]
    lea rcx, [rsp + FMT_DIG]
    mov [rcx + rax], dl
    inc rax
    mov [rsp + FMT_P], rax
    mov qword [rsp + FMT_LOW], 0
    lea rdi, [rsp + FMT_R]
    lea rsi, [rsp + FMT_MM]
    call bn_cmp
    test eax, eax
    js .low_set
    jnz .low_done
    cmp qword [rsp + FMT_PAR], 0
    jz .low_done
.low_set:
    mov qword [rsp + FMT_LOW], 1
.low_done:
    mov qword [rsp + FMT_HIGH], 0
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_R]
    call bn_copy
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_MP]
    call bn_add
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_S]
    call bn_cmp
    test eax, eax
    jg .high_set
    js .high_done
    cmp qword [rsp + FMT_PAR], 0
    jz .high_done
.high_set:
    mov qword [rsp + FMT_HIGH], 1
.high_done:
    mov rax, [rsp + FMT_LOW]
    mov rdx, [rsp + FMT_HIGH]
    test rax, rax
    jz .not_low
    test rdx, rdx
    jz .down
    jmp .nearest
.not_low:
    test rdx, rdx
    jz .more
    jmp .up
.down:
    jmp .emit_val
.more:
    cmp qword [rsp + FMT_P], 17
    jae .nearest
    lea rdi, [rsp + FMT_R]
    mov rsi, 10
    call bn_mul_u64
    lea rdi, [rsp + FMT_MM]
    mov rsi, 10
    call bn_mul_u64
    lea rdi, [rsp + FMT_MP]
    mov rsi, 10
    call bn_mul_u64
    jmp .digit
.nearest:
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_R]
    call bn_copy
    lea rdi, [rsp + FMT_TMP]
    mov rsi, 1
    call bn_shl
    lea rdi, [rsp + FMT_TMP]
    lea rsi, [rsp + FMT_S]
    call bn_cmp
    test eax, eax
    js .down
    jmp .up
.up:
    mov rax, [rsp + FMT_P]
    dec rax
.inc_loop:
    test rax, rax
    js .carry_all
    lea rdx, [rsp + FMT_DIG]
    movzx ecx, byte [rdx + rax]
    inc ecx
    cmp ecx, 10
    jb .inc_store
    mov byte [rdx + rax], 0
    dec rax
    jmp .inc_loop
.inc_store:
    mov [rdx + rax], cl
    jmp .strip
.carry_all:
    lea rdx, [rsp + FMT_DIG]
    mov byte [rdx], 1
    mov qword [rsp + FMT_P], 1
    inc qword [rsp + FMT_K]
    jmp .emit_val
.strip:
    mov rax, [rsp + FMT_P]
.strip_loop:
    cmp rax, 1
    jbe .strip_done
    lea rdx, [rsp + FMT_DIG]
    cmp byte [rdx + rax - 1], 0
    jne .strip_done
    dec rax
    jmp .strip_loop
.strip_done:
    mov [rsp + FMT_P], rax
.emit_val:
    mov rcx, [rsp + FMT_P]
    xor rax, rax
.conv:
    cmp rax, rcx
    jae .conv_done
    lea rdx, [rsp + FMT_DIG]
    add byte [rdx + rax], '0'
    inc rax
    jmp .conv
.conv_done:
    mov r8, [rsp + FMT_K]
    dec r8
    mov r9, [rsp + FMT_P]
    cmp r8, -4
    jl .sci
    cmp r8, 16
    jl .pos
.sci:
    mov rax, r8
    test rax, rax
    jns .sabs
    neg rax
.sabs:
    mov ecx, 1
    mov rbx, 10
.scnt:
    cmp rax, 10
    jb .scnt_done
    xor edx, edx
    div rbx
    inc ecx
    jmp .scnt
.scnt_done:
    mov rax, r9
    cmp rax, 1
    jbe .s1
    add rax, 1
.s1:
    add rax, 2
    add rax, rcx
    mov r10, rax
    test rbp, rbp
    jz .scap
    inc r10
.scap:
    cmp r13, r10
    jb .bad
    mov r11, r12
    test rbp, rbp
    jz .snosign
    mov byte [r11], '-'
    inc r11
.snosign:
    lea rdx, [rsp + FMT_DIG]
    mov al, [rdx]
    mov [r11], al
    inc r11
    cmp r9, 1
    jbe .sdot_done
    mov byte [r11], '.'
    inc r11
    mov rax, 1
.sdig:
    cmp rax, r9
    jae .sdot_done
    lea rdx, [rsp + FMT_DIG]
    mov dl, [rdx + rax]
    mov [r11], dl
    inc r11
    inc rax
    jmp .sdig
.sdot_done:
    mov byte [r11], 'e'
    inc r11
    mov rax, r8
    test rax, rax
    jns .spos
    mov byte [r11], '-'
    inc r11
    neg rax
    jmp .snum
.spos:
    mov byte [r11], '+'
    inc r11
.snum:
    lea rcx, [rsp + FMT_EXP + 12]
    mov byte [rcx], 0
.snum_loop:
    xor edx, edx
    mov rsi, 10
    div rsi
    add dl, '0'
    dec rcx
    mov [rcx], dl
    test rax, rax
    jnz .snum_loop
.snum_copy:
    mov al, [rcx]
    test al, al
    jz .sdone
    mov [r11], al
    inc r11
    inc rcx
    jmp .snum_copy
.sdone:
    mov rax, r11
    sub rax, r12
    jmp .ret_fmt
.pos:
    mov rax, r8
    inc rax
    cmp rax, r9
    jl .pos_frac
    mov r10, rax
    jmp .pos_cap
.pos_frac:
    test rax, rax
    jle .pos_small
    lea r10, [r9 + 1]
    jmp .pos_cap
.pos_small:
    mov r10, rax
    neg r10
    add r10, 2
    add r10, r9
.pos_cap:
    test rbp, rbp
    jz .pos_cap2
    inc r10
.pos_cap2:
    cmp r13, r10
    jb .bad
    mov r11, r12
    test rbp, rbp
    jz .pnosign
    mov byte [r11], '-'
    inc r11
.pnosign:
    mov rax, r8
    inc rax
    cmp rax, r9
    jl .p_frac
    xor rcx, rcx
.p_dig:
    cmp rcx, r9
    jae .p_zeros
    lea rdx, [rsp + FMT_DIG]
    mov dl, [rdx + rcx]
    mov [r11], dl
    inc r11
    inc rcx
    jmp .p_dig
.p_zeros:
    mov rdx, rax
    sub rdx, r9
.p_zloop:
    test rdx, rdx
    jz .pdone
    mov byte [r11], '0'
    inc r11
    dec rdx
    jmp .p_zloop
.p_frac:
    test rax, rax
    jle .p_lead
    xor rcx, rcx
.p_fdig:
    cmp rcx, rax
    jae .p_fdot
    lea rdx, [rsp + FMT_DIG]
    mov dl, [rdx + rcx]
    mov [r11], dl
    inc r11
    inc rcx
    jmp .p_fdig
.p_fdot:
    mov byte [r11], '.'
    inc r11
.p_frest:
    cmp rcx, r9
    jae .pdone
    lea rdx, [rsp + FMT_DIG]
    mov dl, [rdx + rcx]
    mov [r11], dl
    inc r11
    inc rcx
    jmp .p_frest
.p_lead:
    mov byte [r11], '0'
    inc r11
    mov byte [r11], '.'
    inc r11
    mov rdx, rax
    neg rdx
.p_lz:
    test rdx, rdx
    jz .p_ldig
    mov byte [r11], '0'
    inc r11
    dec rdx
    jmp .p_lz
.p_ldig:
    xor rcx, rcx
.p_lld:
    cmp rcx, r9
    jae .pdone
    lea rdx, [rsp + FMT_DIG]
    mov dl, [rdx + rcx]
    mov [r11], dl
    inc r11
    inc rcx
    jmp .p_lld
.pdone:
    mov rax, r11
    sub rax, r12
    jmp .ret_fmt
.zero:
    test rbp, rbp
    jnz .negzero
    cmp r13, 1
    jb .bad
    mov byte [r12], '0'
    mov eax, 1
    jmp .ret_fmt
.negzero:
    cmp r13, 2
    jb .bad
    mov byte [r12], '-'
    mov byte [r12 + 1], '0'
    mov eax, 2
    jmp .ret_fmt
.special:
    test rdx, rdx
    jz .inf
    cmp r13, 3
    jb .bad
    mov byte [r12], 'n'
    mov byte [r12 + 1], 'a'
    mov byte [r12 + 2], 'n'
    mov eax, 3
    jmp .ret_fmt
.inf:
    test rbp, rbp
    jz .infpos
    cmp r13, 4
    jb .bad
    mov byte [r12], '-'
    mov dword [r12 + 1], 0x00666E69
    mov eax, 4
    jmp .ret_fmt
.infpos:
    cmp r13, 3
    jb .bad
    mov dword [r12], 0x00666E69
    mov eax, 3
    jmp .ret_fmt
.bad:
    xor eax, eax
.ret_fmt:
    add rsp, FMT_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; f64_parse(rdi=text, rsi=len, rdx=out_bits) -> eax 0 ok / 1 invalid
; ---------------------------------------------------------------------------
f64_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, P_FRAME
    test rdi, rdi
    jz .invalid
    test rdx, rdx
    jz .invalid
    test rsi, rsi
    jz .invalid
    mov [rsp + P_OUT], rdx
    lea r12, [rdi]
    lea r13, [rdi + rsi]
    xor eax, eax
    mov [rsp + P_NDIG], rax
    mov [rsp + P_FRAC], rax
    mov [rsp + P_EXP], rax
    mov [rsp + P_SIGN], rax
    mov [rsp + P_FLAGS], rax
    mov [rsp + P_RZ], rax
    lea rdi, [rsp + P_A]
    call bn_zero
.ws:
    cmp r12, r13
    jae .invalid
    movzx eax, byte [r12]
    cmp al, ' '
    je .wsnext
    cmp al, 9
    je .wsnext
    cmp al, 10
    je .wsnext
    cmp al, 11
    je .wsnext
    cmp al, 12
    je .wsnext
    cmp al, 13
    je .wsnext
    jmp .sign
.wsnext:
    inc r12
    jmp .ws
.sign:
    cmp byte [r12], '+'
    je .plus
    cmp byte [r12], '-'
    jne .mant
    mov qword [rsp + P_SIGN], 1
.plus:
    inc r12
.mant:
    cmp r12, r13
    jae .invalid
.mloop:
    cmp r12, r13
    jae .mdone
    movzx eax, byte [r12]
    cmp al, '.'
    je .dot
    sub eax, '0'
    cmp eax, 9
    ja .mdone
    or qword [rsp + P_FLAGS], 1
    test qword [rsp + P_FLAGS], 2
    jz .nofrac
    inc qword [rsp + P_FRAC]
.nofrac:
    mov rcx, [rsp + P_NDIG]
    test rcx, rcx
    jnz .acc
    test eax, eax
    jz .nextdigit
    or qword [rsp + P_FLAGS], 4
.acc:
    cmp rcx, F64_PARSE_MAX_DIGITS
    jae .invalid
    mov r14d, eax
    inc qword [rsp + P_NDIG]
    lea rdi, [rsp + P_A]
    mov rsi, 10
    call bn_mul_u64
    lea rdi, [rsp + P_A]
    mov rsi, r14
    call bn_add_u64
.nextdigit:
    inc r12
    jmp .mloop
.dot:
    test qword [rsp + P_FLAGS], 2
    jnz .invalid
    or qword [rsp + P_FLAGS], 2
    inc r12
    jmp .mloop
.mdone:
    test qword [rsp + P_FLAGS], 1
    jz .invalid
    cmp r12, r13
    jae .tail
    movzx eax, byte [r12]
    or al, 0x20
    cmp al, 'e'
    jne .tail
    inc r12
    xor r15, r15
    cmp r12, r13
    jae .invalid
    cmp byte [r12], '+'
    je .eplus
    cmp byte [r12], '-'
    jne .edig
    mov r15, 1
.eplus:
    inc r12
.edig:
    xor rbx, rbx
    xor rbp, rbp
.el:
    cmp r12, r13
    jae .edone
    movzx eax, byte [r12]
    sub eax, '0'
    cmp eax, 9
    ja .edone
    inc rbp
    cmp rbx, 2000000000
    jae .eskip
    imul rbx, rbx, 10
    add rbx, rax
    cmp rbx, 2000000000
    jbe .eskip
    mov rbx, 2000000000
.eskip:
    inc r12
    jmp .el
.edone:
    test rbp, rbp
    jz .invalid
    test r15, r15
    jz .epos
    neg rbx
.epos:
    mov [rsp + P_EXP], rbx
.tail:
    cmp r12, r13
    jae .twdone
    movzx eax, byte [r12]
    cmp al, ' '
    je .twnext
    cmp al, 9
    je .twnext
    cmp al, 10
    je .twnext
    cmp al, 11
    je .twnext
    cmp al, 12
    je .twnext
    cmp al, 13
    je .twnext
    jmp .invalid
.twnext:
    inc r12
    jmp .tail
.twdone:
    mov rax, [rsp + P_A]
    test rax, rax
    jnz .nonzero
    mov rax, [rsp + P_SIGN]
    shl rax, 63
    mov r15, [rsp + P_OUT]
    mov [r15], rax
    xor eax, eax
    jmp .ret_parse
.nonzero:
    mov rax, [rsp + P_EXP]
    sub rax, [rsp + P_FRAC]
    mov r14, rax
    mov rcx, [rsp + P_NDIG]
    dec rcx
    add rcx, r14
    cmp rcx, 309
    jg .ovf
    cmp rcx, -325
    jl .unf
    test r14, r14
    js .qneg
    ; ---- q >= 0: N = D * 5^q ----
    lea rdi, [rsp + P_TMP]
    mov rsi, r14
    call bn_pow5
    lea rdi, [rsp + P_B]
    lea rsi, [rsp + P_A]
    lea rdx, [rsp + P_TMP]
    call bn_mul
    lea rdi, [rsp + P_B]
    call bn_bitlen
    lea rcx, [rax - 1]
    add rcx, r14
    mov [rsp + P_VEXP], rcx
    cmp rcx, 1023
    jg .ovf
    mov rbp, rax
    sub rbp, 53
    test rbp, rbp
    jg .qpos_shr
    neg rbp
    lea rdi, [rsp + P_B]
    mov rsi, rbp
    call bn_shl
    mov rax, [rsp + P_B + 8]
    jmp .qpos_glue
.qpos_shr:
    lea rdi, [rsp + P_TMP]
    lea rsi, [rsp + P_B]
    call bn_copy
    lea rdi, [rsp + P_TMP]
    mov rsi, rbp
    dec rsi
    call bn_shr
    mov r10, rax
    mov rax, [rsp + P_TMP + 8]
    mov r11, rax
    and r11, 1
    shr rax, 1
    test r11, r11
    jz .qpos_glue
    test r10, r10
    jnz .qpos_inc
    test rax, 1
    jz .qpos_glue
.qpos_inc:
    inc rax
.qpos_glue:
    mov rcx, [rsp + P_VEXP]
    mov rdx, 0x0020000000000000
    cmp rax, rdx
    jne .qpos_m
    shr rax, 1
    inc rcx
.qpos_m:
    cmp rcx, 1023
    jg .ovf
    add rcx, 1023
    shl rcx, 52
    mov rdx, 0x000FFFFFFFFFFFFF
    and rax, rdx
    or rax, rcx
    mov rdx, [rsp + P_SIGN]
    shl rdx, 63
    or rax, rdx
    mov r15, [rsp + P_OUT]
    mov [r15], rax
    xor eax, eax
    jmp .ret_parse
.qneg:
    ; ---- q < 0: Q = floor(D * 2^s / 5^b), b = -q ----
    mov rbp, r14
    neg rbp
    lea rdi, [rsp + P_B]
    mov rsi, rbp
    call bn_pow5
    lea rdi, [rsp + P_A]
    lea rsi, [rsp + P_B]
    lea rdx, [rsp + P_Q]
    lea rcx, [rsp + P_SCALE]
    lea r8, [rsp + P_RZ]
    lea r9, [rsp + P_R]
    lea r10, [rsp + P_D]
    call bn_div56
    mov rax, [rsp + P_Q]
    bsr r8, rax
    inc r8
    mov r14, r8
    dec r14
    sub r14, [rsp + P_SCALE]
    sub r14, rbp
    mov r9, r8
    sub r9, 53
    mov rcx, r9
    dec rcx
    mov r11, rax
    shr r11, cl
    and r11, 1
    mov rcx, r9
    mov r10, rax
    shr r10, cl
    mov rcx, r9
    dec rcx
    mov rdx, 1
    shl rdx, cl
    dec rdx
    and rdx, rax
    movzx ebx, byte [rsp + P_RZ]
    or rdx, rbx
    test r11, r11
    jz .r1
    test rdx, rdx
    jnz .r2
    test r10, 1
    jz .r1
.r2:
    inc r10
.r1:
    mov rax, 0x0020000000000000
    cmp r10, rax
    jne .r3
    shr r10, 1
    inc r14
.r3:
    mov rcx, r14
    cmp rcx, 1023
    jg .ovf
    cmp rcx, -1022
    jge .qneg_normal
    ; subnormal
    mov r8, [rsp + P_SCALE]
    add r8, rbp
    sub r8, 1074
    lea rcx, [r9 + 53]
    cmp r8, rcx
    jg .sub_zero
    jne .sub_shift
    mov rax, [rsp + P_Q]
    mov rcx, r9
    add rcx, 52
    mov rdx, 1
    shl rdx, cl
    cmp rax, rdx
    jne .sub_one
    cmp byte [rsp + P_RZ], 0
    jne .sub_one
    jmp .sub_zero
.sub_one:
    mov r10, 1
    jmp .sub_fin
.sub_zero:
    xor r10, r10
    jmp .sub_fin
.sub_shift:
    mov rax, [rsp + P_Q]
    mov rcx, r8
    dec rcx
    mov r11, rax
    shr r11, cl
    and r11, 1
    mov rcx, r8
    mov r10, rax
    shr r10, cl
    mov rcx, r8
    dec rcx
    mov rdx, 1
    shl rdx, cl
    dec rdx
    and rdx, rax
    movzx ebx, byte [rsp + P_RZ]
    or rdx, rbx
    test r11, r11
    jz .sub_fin
    test rdx, rdx
    jnz .sub_inc
    test r10, 1
    jz .sub_fin
.sub_inc:
    inc r10
.sub_fin:
    mov rdx, [rsp + P_SIGN]
    shl rdx, 63
    or r10, rdx
    mov r15, [rsp + P_OUT]
    mov [r15], r10
    xor eax, eax
    jmp .ret_parse
.qneg_normal:
    add rcx, 1023
    shl rcx, 52
    mov rax, r10
    mov rdx, 0x000FFFFFFFFFFFFF
    and rax, rdx
    or rax, rcx
    mov rdx, [rsp + P_SIGN]
    shl rdx, 63
    or rax, rdx
    mov r15, [rsp + P_OUT]
    mov [r15], rax
    xor eax, eax
    jmp .ret_parse
.ovf:
    mov rax, [rsp + P_SIGN]
    shl rax, 63
    mov rdx, 0x7FF0000000000000
    or rax, rdx
    mov r15, [rsp + P_OUT]
    mov [r15], rax
    xor eax, eax
    jmp .ret_parse
.unf:
    mov rax, [rsp + P_SIGN]
    shl rax, 63
    mov r15, [rsp + P_OUT]
    mov [r15], rax
    xor eax, eax
    jmp .ret_parse
.invalid:
    mov eax, 1
.ret_parse:
    add rsp, P_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 8
f64_log10_2:      dq 0x3FD34413509F79FF
f64_log10_2_half: dq 0x3FC34413509F79FF

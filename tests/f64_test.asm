; Shared scalar log/exp known-answer tests.
format ELF64
use64
extrn f64_ln
extrn f64_exp

section '.text' executable
public _start
_start:
    cld

    ; ln(1) == 0
    movsd xmm0, [d_one]
    call f64_ln
    movsd xmm1, [d_zero]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_wide]
    ja fail1

    ; ln(2)
    movsd xmm0, [d_two]
    call f64_ln
    movsd xmm1, [d_ln2]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_wide]
    ja fail2

    ; ln(2^-63) == -63*ln2
    movsd xmm0, [d_two_neg63]
    call f64_ln
    movsd xmm1, [d_ln2_neg63]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol]
    ja fail3

    ; exp(0) == 1
    movsd xmm0, [d_zero]
    call f64_exp
    movsd xmm1, [d_one]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_wide]
    ja fail4

    ; exp(1)
    movsd xmm0, [d_one]
    call f64_exp
    movsd xmm1, [d_e]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_exp]
    ja fail5

    ; exp(-1)
    movsd xmm0, [d_neg_one]
    call f64_exp
    movsd xmm1, [d_inv_e]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_exp]
    ja fail6

    ; exp(ln(2.5)) == 2.5
    movsd xmm0, [d_two_point_five]
    call f64_ln
    call f64_exp
    movsd xmm1, [d_two_point_five]
    subsd xmm0, xmm1
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol_exp]
    ja fail7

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
    jmp fail
fail7:
    mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
abs_mask:       dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
tol:            dq 0x3D719799812DEA11   ; 1e-12
tol_wide:       dq 0x3D719799812DEA11
tol_exp:        dq 0x3D719799812DEA11
d_zero:         dq 0x0000000000000000
d_one:          dq 0x3FF0000000000000
d_neg_one:      dq 0xBFF0000000000000
d_two:          dq 0x4000000000000000
d_two_point_five: dq 0x4004000000000000
d_two_neg63:    dq 0x3C00000000000000
d_ln2:          dq 0x3FE62E42FEFA39EF
d_ln2_neg63:    dq 0xC045D589F2FE5107
d_e:            dq 0x4005BF0A8B145769
d_inv_e:        dq 0x3FD78B56362CEF38

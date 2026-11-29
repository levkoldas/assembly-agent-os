; av2_quant.asm - AV2 qlookup, MaxQ and get_q (spec 7.12.2).
;
; Pure arithmetic.  No allocation, no writable module state, no libc.

format ELF64
use64

section '.rodata'
include 'lib/media/av2_quant.inc'

section '.text' executable

public av2_qlookup
public av2_maxq
public av2_get_q

; av2_qlookup(edi=q) -> rax
av2_qlookup:
    mov eax, edi
    cmp eax, 25
    jae .extend
    lea rdx, [AV2_AC_QLOOKUP]
    mov eax, dword [rdx + rax*4]
    ret
.extend:
    mov ecx, eax
    dec ecx                         ; q-1
    xor edx, edx
    mov eax, ecx
    mov esi, 24
    div esi                         ; eax = (q-1)/24, edx = (q-1)%24
    lea ecx, [rdx + 1]
    lea r8, [AV2_AC_QLOOKUP]
    mov edx, dword [r8 + rcx*4]
    mov ecx, eax
    mov eax, edx
    shl rax, cl
    ret

; av2_maxq(edi=bitdepth) -> rax
av2_maxq:
    cmp edi, 8
    je .q8
    cmp edi, 10
    je .q10
    xor eax, eax
    ret
.q8:
    mov eax, AV2_MAXQ_8
    ret
.q10:
    mov eax, AV2_MAXQ_10
    ret

; av2_get_q(edi=qindex, esi=delta, edx=bitdepth) -> rax
; Returns 0 for an unsupported bit depth.
av2_get_q:
    cmp edx, 8
    je .have_max
    cmp edx, 10
    jne .bad
.have_max:
    test edi, edi
    jnz .nonzero
    test esi, esi
    jg .nonzero
    mov eax, 64                     ; Ac_Qlookup[0]
    ret
.nonzero:
    lea eax, [rdi + rsi]            ; qindex + delta
    mov ecx, AV2_MAXQ_8
    cmp edx, 10
    jne .max_ready
    mov ecx, AV2_MAXQ_10
.max_ready:
    cmp eax, 1
    jge .lo_ok
    mov eax, 1
.lo_ok:
    cmp eax, ecx
    jle .hi_ok
    mov eax, ecx
.hi_ok:
    mov edi, eax
    jmp av2_qlookup
.bad:
    xor eax, eax
    ret

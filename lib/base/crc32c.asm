; crc32c.asm - CRC-32C over a fixed immutable table.
;
; The table is computed by the assembler, so there is no initialization
; state, no mutable module storage and no ordering requirement between
; callers.  All routines are pure and retain nothing.

format ELF64
use64

include 'crc32c.inc'
include '../../defs.inc'

public crc32c_update
public crc32c_final
public crc32c

section '.text' executable

; crc32c_update(rdi = running value, rsi = buffer, rdx = length, ecx = caps
; (defs.inc CAP_*)): with CAP_SSE42 the CRC32 instruction, 8 bytes per
; step; with CAP_SSE42 | CAP_PCLMUL, blocks of 3 * CRC3_LANE bytes as three
; independent streams (hiding the instruction's 3-cycle latency) merged by
; carry-less multiplication: the raw CRC is linear, so
;   crc(A B C) = shift(crc_A, 2L) ^ shift(crc_B, L) ^ crc_C,
;   shift(c, n) = crc32_u64(0, clmul(c, reverse32(x^(8n - 33) mod P)))
; (Gopal et al., "Fast CRC Computation for iSCSI Polynomial Using CRC32
; Instruction", Intel, 2011).  Without CAP_SSE42:
; slicing-by-8 (Kounavis & Berry, "A Systematic Approach to Building High
; Performance, Software-based, CRC Generators", ISCC 2005): eight bytes
; per step through eight 1 KiB tables, crc_table + k*1024 giving the CRC of
; a byte followed by k zero bytes; the tail runs bytewise.  O(n), 8 KiB of
; read-only tables, identical results to the bytewise definition.
crc32c_update:
    mov eax, edi
    test rsi, rsi
    jz .done
    test rdx, rdx
    jz .done
    test ecx, CAP_SSE42
    jnz crc32c_hw
.block:
    cmp rdx, 8
    jb .tail
    mov r8d, [rsi]
    xor r8d, eax
    mov r9d, [rsi + 4]
    xor eax, eax
    movzx ecx, r9b
    xor eax, [crc_table + 3*1024 + rcx*4]
    shr r9d, 8
    movzx ecx, r9b
    xor eax, [crc_table + 2*1024 + rcx*4]
    shr r9d, 8
    movzx ecx, r9b
    xor eax, [crc_table + 1*1024 + rcx*4]
    shr r9d, 8
    movzx ecx, r9b
    xor eax, [crc_table + 0*1024 + rcx*4]
    movzx ecx, r8b
    xor eax, [crc_table + 7*1024 + rcx*4]
    shr r8d, 8
    movzx ecx, r8b
    xor eax, [crc_table + 6*1024 + rcx*4]
    shr r8d, 8
    movzx ecx, r8b
    xor eax, [crc_table + 5*1024 + rcx*4]
    shr r8d, 8
    movzx ecx, r8b
    xor eax, [crc_table + 4*1024 + rcx*4]
    add rsi, 8
    sub rdx, 8
    jmp .block
.tail:
    test rdx, rdx
    jz .out
    movzx ecx, byte [rsi]
    xor cl, al
    shr eax, 8
    xor eax, [crc_table + rcx*4]
    inc rsi
    dec rdx
    jmp .tail
.out:
.done:
    ret

; eax = running value, rsi = buffer, rdx = length > 0, ecx = caps with
; CAP_SSE42 -> eax.
crc32c_hw:
    test ecx, CAP_PCLMUL
    jz .single
    cmp rdx, 3 * CRC3_LANE
    jb .single
    push rbx
.three:
    xor r8d, r8d                    ; stream B
    xor r9d, r9d                    ; stream C
    xor ecx, ecx
.lane:
    crc32 rax, qword [rsi + rcx]
    crc32 r8, qword [rsi + rcx + CRC3_LANE]
    crc32 r9, qword [rsi + rcx + 2 * CRC3_LANE]
    add ecx, 8
    cmp ecx, CRC3_LANE
    jb .lane
    ; merge: A shifted by 2L, B by L, then C
    movd xmm0, eax
    movq xmm1, [crc3_k2l]
    pclmulqdq xmm0, xmm1, 0
    movq rbx, xmm0
    xor eax, eax
    crc32 rax, rbx
    movd xmm0, r8d
    movq xmm1, [crc3_kl]
    pclmulqdq xmm0, xmm1, 0
    movq rbx, xmm0
    xor r8d, r8d
    crc32 r8, rbx
    xor eax, r8d
    xor eax, r9d
    add rsi, 3 * CRC3_LANE
    sub rdx, 3 * CRC3_LANE
    cmp rdx, 3 * CRC3_LANE
    jae .three
    pop rbx
    test rdx, rdx
    jz .out
.single:
    cmp rdx, 8
    jb .bytes
    crc32 rax, qword [rsi]
    add rsi, 8
    sub rdx, 8
    jmp .single
.bytes:
    test rdx, rdx
    jz .out
    crc32 eax, byte [rsi]
    inc rsi
    dec rdx
    jmp .bytes
.out:
    ret

; crc32c_final(edi = raw value) -> EAX
crc32c_final:
    mov eax, edi
    not eax
    ret

; crc32c(rdi = buffer, rsi = length, edx = caps) -> EAX
crc32c:
    mov ecx, edx
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 0xFFFFFFFF
    sub rsp, 8
    call crc32c_update
    add rsp, 8
    not eax
    ret

section '.rodata' align 16
crc_table:                          ; [8][256]: table k = byte then k zeros
repeat 256
    val = %-1
    repeat 8
        if val and 1
            val = (val shr 1) xor CRC32C_POLY_REFLECTED
        else
            val = val shr 1
        end if
    end repeat
    dd val
end repeat
repeat 7
    k = %
    repeat 256
        load prev dword from crc_table + ((k-1)*256 + %-1)*4
        load low dword from crc_table + (prev and 0xFF)*4
        dd (prev shr 8) xor low
    end repeat
end repeat

; Merge constants: reverse32(x^(8n - 33) mod P) for n = CRC3_LANE and
; 2 * CRC3_LANE, P the CRC-32C polynomial in normal order, computed here.
CRC3_LANE = 1024
macro crc3_const n {
    local r, k
    r = 1
    repeat 8 * (n) - 33
        r = r shl 1
        if r and 0x100000000
            r = r xor CRC3_POLY_NORMAL
        end if
    end repeat
    k = 0
    repeat 32
        if r and (1 shl (% - 1))
            k = k or (1 shl (32 - %))
        end if
    end repeat
    dq k
}
CRC3_POLY_NORMAL = 0x11EDC6F41
align 8
crc3_kl:  crc3_const CRC3_LANE
crc3_k2l: crc3_const 2 * CRC3_LANE

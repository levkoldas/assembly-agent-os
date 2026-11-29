format ELF64
use64
include 'layouts.inc'

; The macro is instantiated only in this implementation object.
; rdi -> concrete span; rax = sum modulo 2^64. No allocation or globals.
macro emit_sum name, layout, width, reg, kind {
    local scan, done
    public name
    name:
        mov r8, [rdi + layout#.data]
        mov rcx, [rdi + layout#.count]
        xor eax, eax
        test rcx, rcx
        jz done
    scan:
        mov reg, kind [r8]
        add rax, rdx
        add r8, width
        dec rcx
        jnz scan
    done:
        ret
}

section '.text' executable align 16
emit_sum span_sum_u32, SU32, 4, edx, dword
emit_sum span_sum_u64, SU64, 8, rdx, qword
purge emit_sum

; unicode_ident.asm - Unicode identifier-property predicates.

format ELF64
use64

include 'unicode_ident.inc'

public unicode_xid_start
public unicode_xid_continue
public unicode_default_ignorable

section '.text' executable

; eax=1 if edi is in the pair-range table rdi with esi entries.
ident_contains:
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .no
    mov eax, ecx
    add eax, esi
    shr eax, 1
    mov r8d, [rdi + rax*8 + 0]
    cmp edx, r8d
    jb .lower
    mov r8d, [rdi + rax*8 + 4]
    cmp edx, r8d
    ja .higher
    mov eax, 1
    ret
.lower:
    mov esi, eax
    jmp .loop
.higher:
    lea ecx, [eax + 1]
    jmp .loop
.no:
    xor eax, eax
    ret

unicode_xid_start:
    mov edx, edi
    lea rdi, [xid_start_ranges]
    mov esi, XID_START_RANGE_COUNT
    jmp ident_contains

unicode_xid_continue:
    mov edx, edi
    lea rdi, [xid_continue_ranges]
    mov esi, XID_CONTINUE_RANGE_COUNT
    jmp ident_contains

unicode_default_ignorable:
    mov edx, edi
    lea rdi, [default_ignorable_ranges]
    mov esi, DEFAULT_IGNORABLE_RANGE_COUNT
    jmp ident_contains

section '.rodata' align 16
include 'unicode_ident_data.inc'

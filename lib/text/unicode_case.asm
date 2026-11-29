; unicode_case.asm - Unicode 18.0.0 full default case conversion over UTF-8.
;
; Pure library: no writable module state.  The input is decoded once into the
; caller's u32 work array; cased/case-ignorable context bits are then computed
; in a forward and reverse pass, and the mapped scalars are encoded into the
; caller's destination.

format ELF64
use64

include 'unicode_case.inc'

public unicode_case_map_utf8

extrn utf8_decode
extrn utf8_encode

section '.text' executable

; eax = property flags for edi: bit 0 Cased, bit 1 Case_Ignorable.
; Clobbers rax, rcx, rdx, r8-r11.
case_prop:
    mov eax, edi
    xor r8d, r8d
    mov r9d, CASE_PROP_RANGE_COUNT - 1
    lea r10, [case_prop_ranges]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [r10 + rcx + 4]
    cmp eax, edx
    ja .higher
    mov eax, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    xor eax, eax
    ret

; Case-table lookup.  edi=code point, rsi=index, edx=entry count.
; Returns eax=pool offset and ecx=length, or eax=-1.
; Clobbers rax, rcx, rdx, r8-r11.
case_lookup:
    mov eax, edi
    xor r8d, r8d
    mov r9d, edx
    dec r9d
    mov rsi, rsi
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [rsi + rcx + 0]
    cmp eax, edx
    jb .lower
    ja .higher
    mov eax, [rsi + rcx + 4]
    mov ecx, [rsi + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, -1
    xor ecx, ecx
    ret

; unicode_case_map_utf8(rdi=context, rsi=source, rdx=length)
unicode_case_map_utf8:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72

    test rdi, rdi
    jz .no_context
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx

    mov eax, [rbx + UNICASE_MODE]
    cmp eax, UNICASE_FOLD
    ja .einvalid
    mov r15d, eax

    test r12, r12
    jz .empty_input
    test rbp, rbp
    jz .einvalid

    mov r13, [rbx + UNICASE_WORK]
    mov eax, [rbx + UNICASE_WORKCAP]
    test r13, r13
    jz .ework
    cmp rax, r12
    jb .ework

    mov rax, [rbx + UNICASE_OUT]
    mov rcx, [rbx + UNICASE_OUTCAP]
    test rax, rax
    jnz .have_out
    test rcx, rcx
    jnz .einvalid
.have_out:
    mov [rsp + 0], rax             ; destination
    mov [rsp + 8], rcx             ; capacity
    mov qword [rsp + 16], 0        ; output bytes
    mov qword [rsp + 24], 0        ; decode byte offset
    xor r14d, r14d                 ; scalar count

; Decode the complete input before publishing anything.
.decode:
    mov rax, [rsp + 24]
    cmp rax, r12
    jae .decoded
    lea rdi, [rbp + rax]
    mov rsi, r12
    sub rsi, rax
    call utf8_decode
    cmp rax, -1
    je .eutf8
    mov [r13 + r14*4], eax
    inc r14d
    add [rsp + 24], rdx
    jmp .decode
.decoded:

; Forward pass: mark Cased/Case_Ignorable and whether the preceding
; non-case-ignorable character is cased.
    xor ecx, ecx                   ; previous non-ignorable is cased
    xor edx, edx                   ; index
    mov dword [rsp + 32], 0
.forward:
    mov edx, [rsp + 32]
    cmp edx, r14d
    jae .forward_done
    mov edi, [r13 + rdx*4]
    and edi, UNICASE_CP_MASK
    mov [rsp + 36], ecx
    call case_prop
    mov ecx, [rsp + 36]
    mov edx, [rsp + 32]
    test eax, 1
    jz .f_not_cased
    or dword [r13 + rdx*4], UNICASE_F_CASED
.f_not_cased:
    test eax, 2
    jz .f_not_ign
    or dword [r13 + rdx*4], UNICASE_F_IGNORABLE
.f_not_ign:
    test ecx, ecx
    jz .f_no_prev
    or dword [r13 + rdx*4], UNICASE_F_PREV_CASED
.f_no_prev:
    test eax, 2
    jnz .f_keep_prev
    and eax, 1
    mov ecx, eax
.f_keep_prev:
    inc dword [rsp + 32]
    jmp .forward
.forward_done:

; Reverse pass: mark whether the following non-case-ignorable character is
; cased.  This is the After condition of Final_Sigma.
    xor ecx, ecx                   ; next non-ignorable is cased
    mov edx, r14d
    dec edx
.reverse:
    test edx, edx
    js .reverse_done
    test ecx, ecx
    jz .r_no_next
    or dword [r13 + rdx*4], UNICASE_F_NEXT_CASED
.r_no_next:
    mov eax, [r13 + rdx*4]
    test eax, UNICASE_F_IGNORABLE
    jnz .r_keep_next
    xor ecx, ecx
    test eax, UNICASE_F_CASED
    setnz cl
.r_keep_next:
    dec edx
    jmp .reverse
.reverse_done:

; Mapping pass.
    mov dword [rsp + 32], 0
.map:
    mov ecx, [rsp + 32]
    cmp ecx, r14d
    jae .success
    mov eax, [r13 + rcx*4]
    mov edi, eax
    and edi, UNICASE_CP_MASK

    cmp r15d, UNICASE_LOWER
    je .lower_select
    cmp r15d, UNICASE_UPPER
    je .upper_select
    lea rsi, [case_fold_index]
    lea r10, [case_fold_pool]
    mov edx, CASE_FOLD_COUNT
    jmp .lookup

.lower_select:
    ; Final sigma: preceded by a cased letter (skipping case-ignorables)
    ; and not followed by one (skipping case-ignorables).
    cmp edi, 0x03A3
    jne .lower_table
    test eax, UNICASE_F_PREV_CASED
    jz .lower_table
    test eax, UNICASE_F_NEXT_CASED
    jnz .lower_table
    mov edi, 0x03C2
    mov dword [rsp + 52], 0
    jmp .emit_single
.lower_table:
    lea rsi, [case_lower_index]
    lea r10, [case_lower_pool]
    mov edx, CASE_LOWER_COUNT
    jmp .lookup

.upper_select:
    lea rsi, [case_upper_index]
    lea r10, [case_upper_pool]
    mov edx, CASE_UPPER_COUNT
    jmp .lookup

.lookup:
    mov [rsp + 56], r10            ; pool base
    call case_lookup
    cmp eax, -1
    je .emit_identity
    mov [rsp + 48], eax            ; pool offset
    mov [rsp + 52], ecx            ; mapping length
.emit_pool:
    mov edx, [rsp + 52]
    test edx, edx
    jz .next
    mov ecx, [rsp + 48]
    mov rax, [rsp + 56]
    mov edi, [rax + rcx*4]
    inc ecx
    dec edx
    mov [rsp + 48], ecx
    mov [rsp + 52], edx
    jmp .emit_single

.emit_identity:
    mov ecx, [rsp + 32]
    mov edi, [r13 + rcx*4]
    and edi, UNICASE_CP_MASK
    mov dword [rsp + 52], 0
.emit_single:
    lea rsi, [rsp + 64]
    call utf8_encode
    test rax, rax
    jz .einvalid
    mov r8, rax
    mov rax, [rsp + 8]
    sub rax, [rsp + 16]
    cmp rax, r8
    jb .eout
    mov rdi, [rsp + 0]
    add rdi, [rsp + 16]
    lea rsi, [rsp + 64]
    mov rcx, r8
    rep movsb
    add [rsp + 16], r8
    cmp dword [rsp + 52], 0
    jne .emit_pool
.next:
    inc dword [rsp + 32]
    jmp .map

.success:
    mov rax, [rsp + 16]
    mov [rbx + UNICASE_LEN], rax
    mov dword [rbx + UNICASE_STATUS], UNICASE_OK
    jmp .out

.empty_input:
    mov qword [rbx + UNICASE_LEN], 0
    mov dword [rbx + UNICASE_STATUS], UNICASE_OK
    xor eax, eax
    jmp .out

.einvalid:
    mov dword [rbx + UNICASE_STATUS], UNICASE_EINVAL
    jmp .error
.eutf8:
    mov dword [rbx + UNICASE_STATUS], UNICASE_EUTF8
    jmp .error
.eout:
    mov dword [rbx + UNICASE_STATUS], UNICASE_EOUT
    jmp .error
.ework:
    mov dword [rbx + UNICASE_STATUS], UNICASE_EWORK
.error:
    mov qword [rbx + UNICASE_LEN], 0
    mov rax, -1
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.no_context:
    mov rax, -1
    jmp .out

section '.rodata' align 16
include 'unicode_case_data.inc'
